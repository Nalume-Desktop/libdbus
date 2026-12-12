//! Single-owner application scheduler over native libdbus handles and libdbus.DriverLoop.
const std = @import("std");
const d = @import("root.zig");
const Driver = d.DriverLoop;
pub const native = d;
pub const Message = d.Message;
pub const Kind = enum { user, system };
pub const PollSource = struct { fd: c_int, events: i16, deadline_ns: ?u64 };
pub const CallResult = union(enum) {
    reply: *const Message,
    local_failure: anyerror,
    pub fn get(self: CallResult) anyerror!*const Message {
        return switch (self) {
            .reply => |message| message,
            .local_failure => |err| err,
        };
    }
};
pub const ReadyResult = union(enum) {
    ready,
    remote_failure: *const Message,
    local_failure: anyerror,
    pub fn get(self: ReadyResult) anyerror!void {
        switch (self) {
            .ready => {},
            .remote_failure => return error.RemoteFailure,
            .local_failure => |err| return err,
        }
    }
};
pub const Completion = *const fn (?*anyopaque, CallResult) anyerror!void;
pub const ReadyCallback = *const fn (?*anyopaque, ReadyResult) anyerror!void;
pub const Handler = *const fn (?*anyopaque, *const Message) anyerror!bool;
/// Completion consumes the handle; cancellation suppresses it.
pub const Request = struct {
    bus: *Bus,
    next: ?*Request = null,
    removed: bool = false,
    pending: ?d.PendingCall = null,
    callback: Completion,
    userdata: ?*anyopaque,
    pub fn cancel(self: *Request) void {
        self.removed = true;
        if (self.pending) |*pending| pending.deinit();
        self.pending = null;
        self.bus.reap();
    }
};
pub const SignalSubscription = struct {
    bus: *Bus,
    next: ?*SignalSubscription = null,
    removed: bool = false,
    subscription: ?d.Subscription = null,
    remote_error: d.RemoteError = .{},
    installation: enum { pending, ready, failed } = .pending,
    handler: Handler,
    installed: ?ReadyCallback,
    userdata: ?*anyopaque,
    pub fn cancel(self: *SignalSubscription) void {
        self.removed = true;
        if (self.subscription) |*subscription| subscription.deinit();
        self.subscription = null;
        self.bus.reap();
    }
};
pub const ObjectHandler = struct {
    bus: *Bus,
    next: ?*ObjectHandler = null,
    removed: bool = false,
    registration: ?d.ObjectRegistration = null,
    handler: Handler,
    userdata: ?*anyopaque,
    pub fn cancel(self: *ObjectHandler) void {
        self.removed = true;
        if (self.registration) |*registration| registration.deinit();
        self.registration = null;
        self.bus.reap();
    }
};
pub const Bus = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    connection: d.Connection,
    driver: Driver,
    requests: ?*Request = null,
    subscriptions: ?*SignalSubscription = null,
    objects: ?*ObjectHandler = null,
    processing: bool = false,
    callback_depth: usize = 0,
    callback_error: ?anyerror = null,
    pub const process_budget: usize = 32;
    pub fn init(gpa: std.mem.Allocator, io: std.Io, kind: Kind) !*Bus {
        const self = try gpa.create(Bus);
        errdefer gpa.destroy(self);
        var detail = try d.Error.init();
        defer detail.deinit();
        var connection = d.Connection.connect(io, if (kind == .user) .session else .system, &detail) catch |err| {
            if (detail.hasName("org.freedesktop.DBus.Error.AccessDenied")) return error.AccessDenied;
            if (err == error.OutOfMemory) return err;
            return error.Unavailable;
        };
        errdefer connection.deinit();
        self.* = .{ .gpa = gpa, .io = io, .connection = connection, .driver = try Driver.init(gpa, io) };
        errdefer self.driver.deinit();
        try self.connection.attachDriver(self.driver.hooks());
        errdefer self.connection.detachDriver();
        try self.driver.sync();
        return self;
    }
    pub fn close(self: *Bus) void {
        self.connection.close();
    }
    pub fn deinit(self: *Bus) void {
        std.debug.assert(!self.processing and self.callback_depth == 0);
        while (self.requests) |request| request.cancel();
        while (self.subscriptions) |subscription| subscription.cancel();
        while (self.objects) |object| object.cancel();
        self.connection.deinit();
        self.driver.deinit();
        self.gpa.destroy(self);
    }
    pub fn pollSource(self: *Bus) !PollSource {
        try self.driver.sync();
        const deadline_ns: ?u64 = if (self.connection.dispatchStatus() == .data_remains)
            0
        else if (self.driver.nextTimeoutMs()) |ms| blk: {
            const now = std.Io.Clock.awake.now(self.io).nanoseconds;
            const now_u64: u64 = if (now > 0) @intCast(now) else 0;
            break :blk now_u64 +| @as(u64, @intCast(ms)) *| std.time.ns_per_ms;
        } else null;
        return .{ .fd = self.driver.epoll_fd, .events = std.posix.POLL.IN, .deadline_ns = deadline_ns };
    }
    /// Deliver replies before the next wire message: a directed completion signal
    /// can follow its acknowledgement immediately. Reclaim callback storage last.
    pub fn process(self: *Bus) !bool {
        if (self.processing) return error.ReentrantProcess;
        self.processing = true;
        defer {
            self.processing = false;
            self.reap();
        }
        try self.driver.step();
        for (0..process_budget) |_| {
            const status = self.connection.dispatch(1);
            if (status == .need_memory) return error.OutOfMemory;
            var current = self.requests;
            while (current) |request| {
                current = request.next;
                if (request.removed) continue;
                const response = request.pending.?.takeReply() catch |err| {
                    request.pending = null;
                    request.removed = true;
                    self.complete(request, .{ .local_failure = err });
                    continue;
                };
                if (response) |value| {
                    request.pending = null;
                    request.removed = true;
                    var message = value;
                    defer message.deinit();
                    self.complete(request, .{ .reply = &message });
                }
            }
            var next_subscription = self.subscriptions;
            while (next_subscription) |subscription| {
                next_subscription = subscription.next;
                if (subscription.removed or subscription.installation != .pending) continue;
                const ready = subscription.subscription.?.pollReady() catch |err| {
                    // Failed registrations remain caller-owned until cancellation.
                    subscription.installation = .failed;
                    subscription.subscription.?.deinit();
                    subscription.subscription = null;
                    const result: ReadyResult = if (subscription.remote_error.reply) |*message| .{ .remote_failure = message } else .{ .local_failure = err };
                    self.installComplete(subscription, result);
                    continue;
                };
                if (ready) {
                    subscription.installation = .ready;
                    self.installComplete(subscription, .ready);
                }
            }
            if (status != .data_remains) break;
        }
        try self.driver.sync();
        if (!self.connection.isConnected()) return error.Disconnected;
        return self.connection.dispatchStatus() == .data_remains;
    }
    fn complete(self: *Bus, request: *Request, result: CallResult) void {
        self.callback_depth += 1;
        defer self.callback_depth -= 1;
        request.callback(request.userdata, result) catch |err| self.noteCallbackError(err);
    }
    fn installComplete(self: *Bus, subscription: *SignalSubscription, result: ReadyResult) void {
        self.callback_depth += 1;
        defer self.callback_depth -= 1;
        if (subscription.installed) |callback| {
            callback(subscription.userdata, result) catch |err| self.noteCallbackError(err);
        } else result.get() catch |err| self.noteCallbackError(err);
    }
    pub fn takeCallbackError(self: *Bus) ?anyerror {
        const err = self.callback_error;
        self.callback_error = null;
        return err;
    }
    fn noteCallbackError(self: *Bus, err: anyerror) void {
        if (self.callback_error == null) self.callback_error = err;
    }
    pub fn uniqueName(self: *Bus) ![:0]const u8 {
        return self.connection.uniqueName() orelse error.Unavailable;
    }
    pub fn callMethodMessage(_: *Bus, destination: [:0]const u8, path: [:0]const u8, interface: [:0]const u8, member: [:0]const u8) !Message {
        return Message.methodCall(.{ .destination = destination, .path = path, .interface = interface, .member = member });
    }
    pub fn signalMessage(_: *Bus, path: [:0]const u8, interface: [:0]const u8, member: [:0]const u8) !Message {
        return Message.signal(path, interface, member);
    }
    pub fn send(self: *Bus, message: *const Message) !void {
        _ = try self.connection.send(message);
    }
    pub fn emitSignal(self: *Bus, message: *const Message) !void {
        try self.send(message);
    }
    pub fn reply(self: *Bus, request: *const Message, response: *const Message) !void {
        if (request.kind() != .method_call or request.serial() == 0 or response.replySerial() != request.serial()) return error.InvalidReply;
        if (response.kind() != .method_return and response.kind() != .error_reply) return error.InvalidReply;
        try self.send(response);
    }
    pub fn replyMethodReturn(self: *Bus, request: *const Message) !void {
        var response = try Message.methodReturn(request);
        defer response.deinit();
        try self.send(&response);
    }
    pub fn replyError(self: *Bus, request: *const Message, name: [:0]const u8, text: [:0]const u8) !void {
        var response = try Message.errorReply(request, name, text);
        defer response.deinit();
        try self.send(&response);
    }
    pub fn callAsync(self: *Bus, message: *const Message, timeout_us: u64, completion: Completion, userdata: ?*anyopaque) !*Request {
        const timeout: d.Connection.Timeout = if (timeout_us == 0) .default else if (timeout_us == std.math.maxInt(u64)) .infinite else blk: {
            const ms = std.math.divCeil(u64, timeout_us, 1000) catch return error.InvalidArgument;
            if (ms >= std.math.maxInt(u31)) return error.InvalidArgument;
            break :blk .{ .milliseconds = @intCast(ms) };
        };
        const request = try self.gpa.create(Request);
        errdefer self.gpa.destroy(request);
        request.* = .{ .bus = self, .callback = completion, .userdata = userdata, .next = self.requests };
        request.pending = try self.connection.startCall(message, .{ .timeout = timeout });
        self.requests = request;
        return request;
    }
    pub fn addMatch(self: *Bus, rule: d.SignalMatch, handler: Handler, installed: ?ReadyCallback, userdata: ?*anyopaque) !*SignalSubscription {
        const subscription = try self.gpa.create(SignalSubscription);
        errdefer self.gpa.destroy(subscription);
        subscription.* = .{ .bus = self, .handler = handler, .installed = installed, .userdata = userdata, .next = self.subscriptions };
        errdefer subscription.remote_error.deinit();
        subscription.subscription = try d.Subscription.begin(self.gpa, &self.connection, rule, .{ .context = subscription, .callback = signalCallback }, .{ .remote_error = &subscription.remote_error });
        self.subscriptions = subscription;
        return subscription;
    }
    pub fn addObject(self: *Bus, path: [:0]const u8, handler: Handler, userdata: ?*anyopaque) !*ObjectHandler {
        const object = try self.gpa.create(ObjectHandler);
        errdefer self.gpa.destroy(object);
        object.* = .{ .bus = self, .handler = handler, .userdata = userdata, .next = self.objects };
        object.registration = try d.ObjectRegistration.init(self.gpa, &self.connection, path, .{ .context = object, .callback = objectCallback });
        self.objects = object;
        return object;
    }
    pub fn requestName(self: *Bus, name: [:0]const u8, completion: Completion, userdata: ?*anyopaque) !*Request {
        if (std.mem.indexOfScalar(u8, name, 0) != null or d.c.dbus_validate_bus_name(name.ptr, null) == 0 or name[0] == ':') return error.InvalidArgument;
        var request = try self.callMethodMessage("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "RequestName");
        defer request.deinit();
        var writer = request.writer();
        defer writer.deinit();
        try writer.write(d.String{ .bytes = name });
        try writer.write(@as(u32, d.c.DBUS_NAME_FLAG_DO_NOT_QUEUE));
        try writer.finish();
        return self.callAsync(&request, 0, completion, userdata);
    }
    fn reap(self: *Bus) void {
        if (self.processing or self.callback_depth != 0) return;
        var request_link = &self.requests;
        while (request_link.*) |request| {
            if (!request.removed) {
                request_link = &request.next;
                continue;
            }
            request_link.* = request.next;
            if (request.pending) |*pending| pending.deinit();
            self.gpa.destroy(request);
        }
        var subscription_link = &self.subscriptions;
        while (subscription_link.*) |subscription| {
            if (!subscription.removed) {
                subscription_link = &subscription.next;
                continue;
            }
            subscription_link.* = subscription.next;
            if (subscription.subscription) |*handle| handle.deinit();
            subscription.remote_error.deinit();
            self.gpa.destroy(subscription);
        }
        var object_link = &self.objects;
        while (object_link.*) |object| {
            if (!object.removed) {
                object_link = &object.next;
                continue;
            }
            object_link.* = object.next;
            if (object.registration) |*registration| registration.deinit();
            self.gpa.destroy(object);
        }
    }
};
fn signalCallback(context: ?*anyopaque, message: *const Message) void {
    const subscription: *SignalSubscription = @ptrCast(@alignCast(context.?));
    if (subscription.removed) return;
    const bus = subscription.bus;
    bus.callback_depth += 1;
    defer bus.callback_depth -= 1;
    _ = subscription.handler(subscription.userdata, message) catch |err| {
        bus.noteCallbackError(err);
        return;
    };
}
fn objectCallback(context: ?*anyopaque, message: *const Message) d.ObjectRegistration.Result {
    const object: *ObjectHandler = @ptrCast(@alignCast(context.?));
    if (object.removed) return .not_handled;
    const bus = object.bus;
    bus.callback_depth += 1;
    defer bus.callback_depth -= 1;
    const handled = object.handler(object.userdata, message) catch |err| {
        bus.noteCallbackError(err);
        bus.replyError(message, "org.freedesktop.DBus.Error.Failed", "D-Bus handler failed") catch |send_err| {
            bus.noteCallbackError(send_err);
            return .need_memory;
        };
        return .handled;
    };
    return if (handled) .handled else .not_handled;
}

extern "c" fn getenv([*:0]const u8) ?[*:0]u8;
const TestResult = struct {
    done: bool = false,
    code: ?u32 = null,
    error_name: [128]u8 = @splat(0),
    fn complete(data: ?*anyopaque, result: CallResult) !void {
        const self: *TestResult = @ptrCast(@alignCast(data.?));
        self.done = true;
        const message = try result.get();
        if (message.errorName()) |name_value| {
            const n = @min(name_value.len, self.error_name.len - 1);
            @memcpy(self.error_name[0..n], name_value[0..n]);
        } else if (std.mem.eql(u8, message.signature().bytes, "u")) {
            var iter = message.iter();
            self.code = try iter.read(u32);
        }
    }
    fn name(self: *const TestResult) []const u8 {
        return std.mem.sliceTo(&self.error_name, 0);
    }
};
fn testPump(io: std.Io, a: *Bus, b: *Bus, done: *const bool) !void {
    const end = std.Io.Clock.awake.now(io).nanoseconds + 3 * std.time.ns_per_s;
    while (!done.*) {
        const again_a = try a.process();
        const again_b = try b.process();
        if (done.*) break;
        const now = std.Io.Clock.awake.now(io).nanoseconds;
        if (now >= end) return error.TestDeadlineExceeded;
        if (again_a or again_b) continue;
        const source_a = try a.pollSource();
        const source_b = try b.pollSource();
        var timeout: c_int = 100;
        const now_u64: u64 = if (now > 0) @intCast(now) else 0;
        for ([_]?u64{ source_a.deadline_ns, source_b.deadline_ns }) |deadline| if (deadline) |ns| {
            const rem_ms = (ns -| now_u64 +| (std.time.ns_per_ms - 1)) / std.time.ns_per_ms;
            timeout = @min(timeout, @as(c_int, @intCast(@min(rem_ms, 100))));
        };
        var fds = [_]std.posix.pollfd{
            .{ .fd = source_a.fd, .events = source_a.events, .revents = 0 },
            .{ .fd = source_b.fd, .events = source_b.events, .revents = 0 },
        };
        switch (std.posix.errno(std.c.poll(&fds, fds.len, timeout))) {
            .SUCCESS, .INTR => {},
            else => return error.SystemCallFailed,
        }
    }
}
test "transport private bus aggregate driver calls cancellation timeout and unknown methods" {
    if (getenv("ZUSHELL_DBUS_TEST") == null) return error.SkipZigTest;
    const io = std.testing.io;
    const a = try Bus.init(std.testing.allocator, io, .user);
    defer a.deinit();
    const b = try Bus.init(std.testing.allocator, io, .user);
    defer b.deinit();
    var owner: TestResult = .{};
    _ = try a.requestName("org.test.ZushellTransport", TestResult.complete, &owner);
    try testPump(io, a, b, &owner.done);
    try std.testing.expectEqual(@as(?u32, 1), owner.code);
    var competitor: TestResult = .{};
    _ = try b.requestName("org.test.ZushellTransport", TestResult.complete, &competitor);
    try testPump(io, a, b, &competitor.done);
    try std.testing.expectEqual(@as(?u32, 3), competitor.code);
    const Server = struct {
        fn handle(_: ?*anyopaque, request: *const Message) !bool {
            if (std.mem.eql(u8, request.member().?, "Hang")) return true;
            return false;
        }
    };
    const registration = try a.addObject("/test", Server.handle, null);
    defer registration.cancel();
    var unknown = try b.callMethodMessage("org.test.ZushellTransport", "/test", "org.test.Transport", "Missing");
    defer unknown.deinit();
    var missing: TestResult = .{};
    _ = try b.callAsync(&unknown, 1_000_000, TestResult.complete, &missing);
    try testPump(io, a, b, &missing.done);
    try std.testing.expectEqualStrings("org.freedesktop.DBus.Error.UnknownMethod", missing.name());
    var hang = try b.callMethodMessage("org.test.ZushellTransport", "/test", "org.test.Transport", "Hang");
    defer hang.deinit();
    var timed: TestResult = .{};
    _ = try b.callAsync(&hang, 20_000, TestResult.complete, &timed);
    try testPump(io, a, b, &timed.done);
    try std.testing.expectEqualStrings("org.freedesktop.DBus.Error.NoReply", timed.name());
    var cancel_request = try b.callMethodMessage("org.test.ZushellTransport", "/test", "org.test.Transport", "Hang");
    defer cancel_request.deinit();
    var canceled: TestResult = .{};
    const canceled_slot = try b.callAsync(&cancel_request, 20_000, TestResult.complete, &canceled);
    canceled_slot.cancel();
    _ = try a.process();
    _ = try b.process();
    try std.testing.expect(!canceled.done);
    try std.testing.expect(b.requests == null);
}

test "transport subscription readiness and self cancellation keep callback storage alive" {
    if (getenv("ZUSHELL_DBUS_TEST") == null) return error.SkipZigTest;
    const io = std.testing.io;
    const a = try Bus.init(std.testing.allocator, io, .user);
    defer a.deinit();
    const b = try Bus.init(std.testing.allocator, io, .user);
    defer b.deinit();
    const Listener = struct {
        slot: ?*SignalSubscription = null,
        installed: bool = false,
        received: bool = false,
        fn ready(data: ?*anyopaque, result: ReadyResult) !void {
            const self: *@This() = @ptrCast(@alignCast(data.?));
            try result.get();
            self.installed = true;
        }
        fn signal(data: ?*anyopaque, message: *const Message) !bool {
            const self: *@This() = @ptrCast(@alignCast(data.?));
            self.slot.?.cancel();
            self.slot = null;
            var iter = message.iter();
            try std.testing.expectEqualStrings("payload", (try iter.read(d.String)).bytes);
            self.received = true;
            return true;
        }
    };
    var listener: Listener = .{};
    listener.slot = try b.addMatch(.{ .interface = "org.test.Transport", .member = "Changed", .path = "/test" }, Listener.signal, Listener.ready, &listener);
    defer if (listener.slot) |slot| slot.cancel();
    try testPump(io, a, b, &listener.installed);
    var signal = try a.signalMessage("/test", "org.test.Transport", "Changed");
    defer signal.deinit();
    var writer = signal.writer();
    defer writer.deinit();
    try writer.write(d.String{ .bytes = "payload" });
    try writer.finish();
    try a.send(&signal);
    try testPump(io, a, b, &listener.received);
    try std.testing.expect(listener.slot == null);
    try std.testing.expect(b.takeCallbackError() == null);
}

test "transport aggregate wake fd returns to idle after drain" {
    var driver = try Driver.init(std.testing.allocator, std.testing.io);
    defer driver.deinit();
    const hooks = driver.hooks();
    hooks.wakeup(hooks.context);
    var fds = [_]std.posix.pollfd{.{ .fd = driver.epoll_fd, .events = std.posix.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(@as(c_int, 1), std.c.poll(&fds, 1, 0));
    try driver.step();
    try driver.sync();
    fds[0].revents = 0;
    try std.testing.expectEqual(@as(c_int, 0), std.c.poll(&fds, 1, 0));
}

test "completion can retain a native reply beyond scheduler dispatch" {
    if (getenv("ZUSHELL_DBUS_TEST") == null) return error.SkipZigTest;
    const io = std.testing.io;
    const a = try Bus.init(std.testing.allocator, io, .user);
    defer a.deinit();
    const b = try Bus.init(std.testing.allocator, io, .user);
    defer b.deinit();
    const Capture = struct {
        done: bool = false,
        message: ?Message = null,
        fn complete(data: ?*anyopaque, result: CallResult) !void {
            const self: *@This() = @ptrCast(@alignCast(data.?));
            self.message = (try result.get()).ref();
            self.done = true;
        }
    };
    var capture: Capture = .{};
    defer if (capture.message) |*message| message.deinit();
    _ = try a.requestName("org.test.ZushellRetainedReply", Capture.complete, &capture);
    try testPump(io, a, b, &capture.done);
    try std.testing.expect(a.requests == null);
    const message = &capture.message.?;
    try std.testing.expectEqual(Message.Kind.method_return, message.kind());
    var iter = message.iter();
    try std.testing.expectEqual(@as(u32, 1), try iter.read(u32));
    try iter.expectEnd();
}
