//! Integration tests for BusRuntime, DriverLoop, SignalStream, and ObjectStream.
//! Run under dbus-run-session via `zig build test-integration`.
const std = @import("std");
const t = std.testing;
const d = @import("libdbus");

fn connectRuntime(io: std.Io) !*d.BusRuntime {
    var detail = try d.Error.init();
    defer detail.deinit();
    return d.BusRuntime.connect(t.allocator, io, .session, &detail);
}

fn busRequest(member: [:0]const u8) !d.Message {
    return d.Message.methodCall(.{
        .destination = "org.freedesktop.DBus",
        .path = "/org/freedesktop/DBus",
        .interface = "org.freedesktop.DBus",
        .member = member,
    });
}

test "BusRuntime serves concurrent calls from multiple tasks on one shared connection" {
    var threaded = std.Io.Threaded.init(t.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const bus = try connectRuntime(io);
    defer bus.deinit();
    try t.expect(bus.isConnected());
    try t.expect(bus.uniqueName() != null);

    const Worker = struct {
        fn run(runtime: *d.BusRuntime, count: usize) !void {
            for (0..count) |_| {
                var req = try busRequest("GetId");
                defer req.deinit();
                var reply = try runtime.callChecked(&req, .{ .timeout = .{ .milliseconds = 2000 } });
                defer reply.deinit();
                var iter = reply.iter();
                try t.expect((try iter.read(d.String)).bytes.len != 0);
            }
        }
    };

    var f1 = try io.concurrent(Worker.run, .{ bus, 16 });
    var f2 = try io.concurrent(Worker.run, .{ bus, 16 });
    var f3 = try io.concurrent(Worker.run, .{ bus, 16 });
    try f1.await(io);
    try f2.await(io);
    try f3.await(io);
}

test "BusRuntime call supports std.Io cancellation without leaking or breaking the bus" {
    var threaded = std.Io.Threaded.init(t.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const client = try connectRuntime(io);
    defer client.deinit();
    const silent_server = try connectRuntime(io);
    defer silent_server.deinit();
    // Register the object path so libdbus accepts the call instead of auto-replying UnknownMethod,
    // and intentionally never send a reply.
    const sink = try silent_server.registerObject("/test/silent", .{ .queue_capacity = 16 });
    defer sink.deinit();

    const CallTask = struct {
        fn run(bus: *d.BusRuntime, dest: [:0]const u8) !d.Message {
            var req = try d.Message.methodCall(.{
                .destination = dest,
                .path = "/test/silent",
                .interface = "org.example.Silent",
                .member = "NeverReply",
            });
            defer req.deinit();
            return bus.call(&req, .{ .timeout = .{ .milliseconds = 5000 } });
        }
    };

    for (0..8) |_| {
        var future = try io.concurrent(CallTask.run, .{ client, silent_server.uniqueName().? });
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        const res = future.cancel(io);
        if (res) |val| {
            var msg = val;
            msg.deinit();
            return error.ExpectedCancel;
        } else |err| {
            try t.expectEqual(error.Canceled, err);
        }
    }

    // Bus remains healthy after repeated cancellations.
    var req = try busRequest("GetId");
    defer req.deinit();
    var reply = try client.callChecked(&req, .{ .timeout = .{ .milliseconds = 2000 } });
    defer reply.deinit();
}

test "BusRuntime SignalStream receives signals and unblocks on deinit/disconnect" {
    var threaded = std.Io.Threaded.init(t.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const receiver = try connectRuntime(io);
    defer receiver.deinit();
    const sender = try connectRuntime(io);
    defer sender.deinit();

    const stream = try receiver.subscribe(.{
        .sender = .{ .unique = sender.uniqueName().? },
        .path = "/org/example/Sig",
        .interface = "org.example.Sig",
        .member = "Ping",
    }, .{ .timeout = .{ .milliseconds = 2000 }, .queue_capacity = 8 });
    defer stream.deinit();

    for (0..4) |i| {
        var sig = try d.Message.signal("/org/example/Sig", "org.example.Sig", "Ping");
        defer sig.deinit();
        var writer = sig.writer();
        defer writer.deinit();
        try writer.write(@as(u32, @intCast(i)));
        try writer.finish();
        _ = try sender.send(&sig);
    }

    for (0..4) |i| {
        var msg = try stream.next(io);
        defer msg.deinit();
        var iter = msg.iter();
        try t.expectEqual(@as(u32, @intCast(i)), try iter.read(u32));
    }
    try t.expectEqual(@as(u64, 0), stream.droppedCount());
}

test "BusRuntime ObjectStream handles incoming method calls and replies" {
    var threaded = std.Io.Threaded.init(t.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const server = try connectRuntime(io);
    defer server.deinit();
    const client = try connectRuntime(io);
    defer client.deinit();

    const obj = try server.registerObject("/org/example/Echo", .{ .queue_capacity = 8 });
    defer obj.deinit();

    const ServerLoop = struct {
        fn run(bus: *d.BusRuntime, stream: *d.ObjectStream, loop_io: std.Io) !void {
            var req = try stream.next(loop_io);
            defer req.deinit();
            var iter = req.iter();
            const text = try iter.read(d.String);
            var reply = try d.Message.methodReturn(&req);
            defer reply.deinit();
            var writer = reply.writer();
            defer writer.deinit();
            try writer.write(d.String{ .bytes = text.bytes });
            try writer.finish();
            _ = try bus.send(&reply);
        }
    };

    var srv_future = try io.concurrent(ServerLoop.run, .{ server, obj, io });
    errdefer _ = srv_future.cancel(io) catch {};

    var req = try d.Message.methodCall(.{
        .destination = server.uniqueName().?,
        .path = "/org/example/Echo",
        .interface = "org.example.Echo",
        .member = "Say",
    });
    defer req.deinit();
    {
        var writer = req.writer();
        defer writer.deinit();
        try writer.write(d.String{ .bytes = "hello-std-io" });
        try writer.finish();
    }
    var reply = try client.callChecked(&req, .{ .timeout = .{ .milliseconds = 2000 } });
    defer reply.deinit();
    var iter = reply.iter();
    try t.expectEqualStrings("hello-std-io", (try iter.read(d.String)).bytes);
    try srv_future.await(io);
}

test "BusRuntime close wakes waitDisconnected and closes streams" {
    var threaded = std.Io.Threaded.init(t.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const bus = try connectRuntime(io);
    defer bus.deinit();
    const stream = try bus.subscribe(.{
        .path = "/org/example/Unused",
        .interface = "org.example.Unused",
        .member = "Never",
    }, .{ .timeout = .{ .milliseconds = 2000 } });
    defer stream.deinit();

    const Waiter = struct {
        fn waitDisc(runtime: *d.BusRuntime, wait_io: std.Io) !void {
            try runtime.waitDisconnected(wait_io);
        }
        fn waitSig(s: *d.SignalStream, wait_io: std.Io) !void {
            if (s.next(wait_io)) |val| {
                var msg = val;
                msg.deinit();
                return error.UnexpectedMessage;
            } else |err| {
                try t.expectEqual(error.Closed, err);
            }
        }
    };

    var f_disc = try io.concurrent(Waiter.waitDisc, .{ bus, io });
    var f_sig = try io.concurrent(Waiter.waitSig, .{ stream, io });
    try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    bus.close();
    try f_disc.await(io);
    try f_sig.await(io);
    try t.expect(!bus.isConnected());
}
