//! Concurrency-safe, std.Io-native D-Bus runtime.
//!
//! Owns one Connection and one DriverLoop running in a dedicated `io.concurrent`
//! actor task. All libdbus connection/watch/timeout/filter/registration calls
//! execute strictly on that single actor task, allowing any number of concurrent
//! tasks to share one BusRuntime safely without libdbus threading hazards.
const std = @import("std");
const Connection = @import("Connection.zig");
const DriverLoop = @import("DriverLoop.zig");
const Message = @import("Message.zig");
const PendingCall = @import("PendingCall.zig");
const SignalMatch = @import("SignalMatch.zig");
const Subscription = @import("Subscription.zig");
const ObjectRegistration = @import("ObjectRegistration.zig");
const RemoteError = @import("RemoteError.zig");
const Remote = @import("Remote.zig");
const NativeError = @import("Error.zig");

const Self = @This();
const Allocator = std.mem.Allocator;

pub const SubscribeOptions = struct {
    timeout: Connection.Timeout = .default,
    remote_error: ?*RemoteError = null,
    local_only: bool = false,
    queue_capacity: usize = 64,
};

pub const ObjectOptions = struct {
    queue_capacity: usize = 64,
};

pub const SignalStream = struct {
    runtime: *Self,
    io: std.Io,
    buffer: []Message,
    queue: std.Io.Queue(Message),
    subscription: Subscription = .{},
    dropped: std.atomic.Value(u64) = .init(0),
    node: std.DoublyLinkedList.Node = .{},
    attached: bool = false,

    pub fn next(self: *SignalStream, io: std.Io) (std.Io.QueueClosedError || std.Io.Cancelable)!Message {
        return self.queue.getOne(io);
    }

    pub fn tryNext(self: *SignalStream, io: std.Io) std.Io.QueueClosedError!?Message {
        var one: [1]Message = undefined;
        const n = try self.queue.getUncancelable(io, &one, 0);
        return if (n == 1) one[0] else null;
    }

    pub fn droppedCount(self: *const SignalStream) u64 {
        return self.dropped.load(.monotonic);
    }

    /// Unregisters from the runtime actor, closes the queue, and releases any unread messages.
    pub fn deinit(self: *SignalStream) void {
        const runtime = self.runtime;
        const gpa = runtime.gpa;
        const io = self.io;
        self.queue.close(io);
        var cmd: Command = .{ .kind = .{ .unsubscribe = self } };
        runtime.submitAndWaitUncancelable(&cmd);
        drainMessages(&self.queue, io);
        gpa.free(self.buffer);
        gpa.destroy(self);
    }

    fn deliver(self: *SignalStream, message: *const Message) void {
        var copy = message.ref();
        const pushed = self.queue.putUncancelable(self.io, &.{copy}, 0) catch 0;
        if (pushed == 0) {
            copy.deinit();
            _ = self.dropped.fetchAdd(1, .monotonic);
        }
    }
};

pub const ObjectStream = struct {
    runtime: *Self,
    io: std.Io,
    buffer: []Message,
    queue: std.Io.Queue(Message),
    registration: ObjectRegistration = .{},
    dropped: std.atomic.Value(u64) = .init(0),
    node: std.DoublyLinkedList.Node = .{},
    attached: bool = false,

    pub fn next(self: *ObjectStream, io: std.Io) (std.Io.QueueClosedError || std.Io.Cancelable)!Message {
        return self.queue.getOne(io);
    }

    pub fn tryNext(self: *ObjectStream, io: std.Io) std.Io.QueueClosedError!?Message {
        var one: [1]Message = undefined;
        const n = try self.queue.getUncancelable(io, &one, 0);
        return if (n == 1) one[0] else null;
    }

    pub fn droppedCount(self: *const ObjectStream) u64 {
        return self.dropped.load(.monotonic);
    }

    /// Unregisters the object path on the runtime actor and releases any unread requests.
    pub fn deinit(self: *ObjectStream) void {
        const runtime = self.runtime;
        const gpa = runtime.gpa;
        const io = self.io;
        self.queue.close(io);
        var cmd: Command = .{ .kind = .{ .unregister_object = self } };
        runtime.submitAndWaitUncancelable(&cmd);
        drainMessages(&self.queue, io);
        gpa.free(self.buffer);
        gpa.destroy(self);
    }

    fn handle(self: *ObjectStream, message: *const Message) ObjectRegistration.Result {
        var copy = message.ref();
        const pushed = self.queue.putUncancelable(self.io, &.{copy}, 0) catch 0;
        if (pushed == 0) {
            copy.deinit();
            _ = self.dropped.fetchAdd(1, .monotonic);
            return .not_handled;
        }
        return .handled;
    }
};

const Command = struct {
    node: std.DoublyLinkedList.Node = .{},
    active_node: std.DoublyLinkedList.Node = .{},
    ready: std.Io.Event = .unset,
    done: std.Io.Event = .unset,
    settled: bool = false,
    canceled: bool = false,
    in_active: bool = false,
    kind: Kind,

    const Kind = union(enum) {
        send: struct {
            message: *const Message,
            result: anyerror!u32 = error.Disconnected,
        },
        call: struct {
            request: *const Message,
            options: Connection.CallOptions,
            pending: ?PendingCall = null,
            result: anyerror!Message = error.Disconnected,
        },
        subscribe: struct {
            stream: *SignalStream,
            match: SignalMatch,
            options: SubscribeOptions,
            result: anyerror!void = error.Disconnected,
        },
        unsubscribe: *SignalStream,
        register_object: struct {
            stream: *ObjectStream,
            path: [:0]const u8,
            result: anyerror!void = error.Disconnected,
        },
        unregister_object: *ObjectStream,
        close: void,
    };
};

gpa: Allocator,
io: std.Io,
connection: Connection,
driver: DriverLoop,
unique_name: ?[:0]u8 = null,
mutex: std.Io.Mutex = .init,
mailbox: std.DoublyLinkedList = .{},
active_commands: std.DoublyLinkedList = .{},
signal_streams: std.DoublyLinkedList = .{},
object_streams: std.DoublyLinkedList = .{},
stopping: bool = false,
actor_exited: bool = false,
connected: std.atomic.Value(bool) = .init(false),
disconnected_event: std.Io.Event = .unset,
actor_exited_event: std.Io.Event = .unset,
actor_future: ?std.Io.Future(void) = null,

pub fn connect(gpa: Allocator, io: std.Io, bus: Connection.Bus, detail: *NativeError) !*Self {
    var conn = try Connection.connect(io, bus, detail);
    errdefer conn.deinit();
    return initOwned(gpa, io, conn);
}

pub fn open(gpa: Allocator, io: std.Io, address: [:0]const u8, register_bus: bool, detail: *NativeError) !*Self {
    var conn = try Connection.open(io, address, register_bus, detail);
    errdefer conn.deinit();
    return initOwned(gpa, io, conn);
}

fn initOwned(gpa: Allocator, io: std.Io, conn: Connection) !*Self {
    const self = try gpa.create(Self);
    errdefer gpa.destroy(self);

    const owned_unique: ?[:0]u8 = if (conn.uniqueName()) |name| try gpa.dupeSentinel(u8, name, 0) else null;
    errdefer if (owned_unique) |name| gpa.free(name);

    var driver = try DriverLoop.init(gpa, io);
    errdefer driver.deinit();

    self.* = .{
        .gpa = gpa,
        .io = io,
        .connection = conn,
        .driver = driver,
        .unique_name = owned_unique,
        .connected = .init(conn.isConnected()),
    };
    if (!self.connected.load(.monotonic)) self.disconnected_event.set(io);

    try self.connection.attachDriver(self.driver.hooks());
    errdefer self.connection.detachDriver();
    try self.driver.sync();

    self.actor_future = try io.concurrent(actorMain, .{self});
    return self;
}

/// Request shutdown and close the connection. Safe to call multiple times.
pub fn stop(self: *Self) void {
    self.mutex.lockUncancelable(self.io);
    self.stopping = true;
    self.mutex.unlock(self.io);
    self.driver.triggerWake();
}

/// Close the bus connection without destroying the runtime yet.
pub fn close(self: *Self) void {
    var cmd: Command = .{ .kind = .{ .close = {} } };
    self.submitAndWaitUncancelable(&cmd);
}

/// Stop the actor task, wait for it to exit, and release all resources.
/// All SignalStreams and ObjectStreams created from this runtime must be
/// deinitialized before calling deinit().
pub fn deinit(self: *Self) void {
    self.stop();
    if (self.actor_future) |*future| {
        future.await(self.io);
        self.actor_future = null;
    }
    std.debug.assert(self.signal_streams.first == null);
    std.debug.assert(self.object_streams.first == null);
    self.connection.deinit();
    self.driver.deinit();
    if (self.unique_name) |name| self.gpa.free(name);
    const gpa = self.gpa;
    gpa.destroy(self);
}

pub fn isConnected(self: *const Self) bool {
    return self.connected.load(.acquire);
}

pub fn uniqueName(self: *const Self) ?[:0]const u8 {
    return self.unique_name;
}

/// Suspends until the connection disconnects or the runtime stops.
pub fn waitDisconnected(self: *Self, io: std.Io) std.Io.Cancelable!void {
    try self.disconnected_event.wait(io);
}

/// Enqueue a message for transmission and return its assigned serial.
pub fn send(self: *Self, message: *const Message) !u32 {
    var cmd: Command = .{ .kind = .{ .send = .{ .message = message } } };
    self.submitAndWaitUncancelable(&cmd);
    return cmd.kind.send.result;
}

/// Send a method call and wait for its reply.
/// Supports std.Io cancellation (returns error.Canceled without leaking or racing).
/// Remote D-Bus errors are returned as Message with kind == .error_reply.
pub fn call(self: *Self, request: *const Message, options: Connection.CallOptions) !Message {
    var cmd: Command = .{ .kind = .{ .call = .{ .request = request, .options = options } } };
    if (!self.enqueue(&cmd)) return error.Disconnected;

    cmd.ready.wait(self.io) catch |err| {
        self.cancelCommand(&cmd);
        cmd.done.waitUncancelable(self.io);
        if (cmd.kind.call.result) |value| {
            var reply = value;
            reply.deinit();
        } else |_| {}
        return err;
    };
    cmd.done.waitUncancelable(self.io);
    return cmd.kind.call.result;
}

/// Send a method call and validate that the reply is a method_return.
/// Captures remote D-Bus error replies into options.remote_error and returns error.RemoteError.
pub fn callChecked(self: *Self, request: *const Message, options: Remote.Options) !Message {
    if (options.remote_error) |detail| detail.deinit();
    var reply = try self.call(request, .{ .timeout = options.timeout });
    errdefer reply.deinit();
    if (reply.kind() == .error_reply) {
        if (options.remote_error) |detail| detail.capture(&reply);
        return error.RemoteError;
    }
    if (reply.kind() != .method_return) return error.InvalidReply;
    return reply;
}

/// Subscribe to signals matching `match`. Waits for AddMatch (and NameWatch if needed).
/// Supports std.Io cancellation during setup.
pub fn subscribe(self: *Self, match: SignalMatch, options: SubscribeOptions) !*SignalStream {
    if (options.queue_capacity == 0) return error.InvalidQueueCapacity;
    var stream_owned = true;
    const stream = try self.gpa.create(SignalStream);
    errdefer if (stream_owned) self.gpa.destroy(stream);
    const buffer = try self.gpa.alloc(Message, options.queue_capacity);
    errdefer if (stream_owned) self.gpa.free(buffer);
    stream.* = .{
        .runtime = self,
        .io = self.io,
        .buffer = buffer,
        .queue = .init(buffer),
    };

    var cmd: Command = .{ .kind = .{ .subscribe = .{
        .stream = stream,
        .match = match,
        .options = options,
    } } };
    if (!self.enqueue(&cmd)) return error.Disconnected;

    cmd.ready.wait(self.io) catch |err| {
        self.cancelCommand(&cmd);
        cmd.done.waitUncancelable(self.io);
        if (cmd.kind.subscribe.result) |_| {
            // Setup raced and completed just as we canceled; stream.deinit() frees stream + buffer.
            stream_owned = false;
            stream.deinit();
            return err;
        } else |_| {
            drainMessages(&stream.queue, self.io);
            return err;
        }
    };
    cmd.done.waitUncancelable(self.io);
    cmd.kind.subscribe.result catch |err| {
        drainMessages(&stream.queue, self.io);
        return err;
    };
    return stream;
}

/// Register an exact object path and deliver incoming method calls into an ObjectStream.
pub fn registerObject(self: *Self, path: [:0]const u8, options: ObjectOptions) !*ObjectStream {
    if (options.queue_capacity == 0) return error.InvalidQueueCapacity;
    const stream = try self.gpa.create(ObjectStream);
    errdefer self.gpa.destroy(stream);
    const buffer = try self.gpa.alloc(Message, options.queue_capacity);
    errdefer self.gpa.free(buffer);
    stream.* = .{
        .runtime = self,
        .io = self.io,
        .buffer = buffer,
        .queue = .init(buffer),
    };

    var cmd: Command = .{ .kind = .{ .register_object = .{
        .stream = stream,
        .path = path,
    } } };
    self.submitAndWaitUncancelable(&cmd);
    cmd.kind.register_object.result catch |err| {
        drainMessages(&stream.queue, self.io);
        return err;
    };
    return stream;
}

fn enqueue(self: *Self, cmd: *Command) bool {
    self.mutex.lockUncancelable(self.io);
    if (self.stopping or self.actor_exited) {
        self.mutex.unlock(self.io);
        return false;
    }
    self.mailbox.append(&cmd.node);
    self.mutex.unlock(self.io);
    self.driver.triggerWake();
    return true;
}

fn submitAndWaitUncancelable(self: *Self, cmd: *Command) void {
    if (!self.enqueue(cmd)) {
        switch (cmd.kind) {
            .unsubscribe, .unregister_object => {
                // Wait until shutdownActor() finishes detaching all streams on the actor task
                // so caller-side cleanup cannot race with actor teardown.
                self.actor_exited_event.waitUncancelable(self.io);
            },
            else => {},
        }
        return;
    }
    cmd.done.waitUncancelable(self.io);
}

fn cancelCommand(self: *Self, cmd: *Command) void {
    self.mutex.lockUncancelable(self.io);
    if (!cmd.settled) {
        cmd.canceled = true;
        self.mutex.unlock(self.io);
        self.driver.triggerWake();
        return;
    }
    self.mutex.unlock(self.io);
}

fn settle(self: *Self, cmd: *Command) void {
    if (cmd.in_active) {
        self.active_commands.remove(&cmd.active_node);
        cmd.in_active = false;
    }
    self.mutex.lockUncancelable(self.io);
    cmd.settled = true;
    self.mutex.unlock(self.io);
    // Signal ready first, then done last; callers always wait on done before unwinding.
    cmd.ready.set(self.io);
    cmd.done.set(self.io);
}

fn isCanceled(self: *Self, cmd: *Command) bool {
    self.mutex.lockUncancelable(self.io);
    const value = cmd.canceled;
    self.mutex.unlock(self.io);
    return value;
}

fn actorMain(self: *Self) void {
    defer self.shutdownActor();

    while (true) {
        self.processMailbox();
        if (self.shouldStop()) return;

        var more = false;
        if (self.connection.isConnected()) {
            more = self.driver.drive(&self.connection, 32) catch blk: {
                self.connection.close();
                break :blk false;
            };
        } else {
            // Drain any remaining local Disconnected signals.
            _ = self.connection.dispatch(32);
        }

        self.advanceActive();
        self.checkDisconnected();
        if (self.shouldStop()) return;

        if (!more and !self.hasMailboxWork()) {
            self.driver.wait(null) catch {
                self.connection.close();
                return;
            };
        }
    }
}

fn shouldStop(self: *Self) bool {
    self.mutex.lockUncancelable(self.io);
    const value = self.stopping;
    self.mutex.unlock(self.io);
    return value;
}

fn hasMailboxWork(self: *Self) bool {
    self.mutex.lockUncancelable(self.io);
    const has = self.mailbox.first != null or self.stopping;
    self.mutex.unlock(self.io);
    return has;
}

fn checkDisconnected(self: *Self) void {
    if (!self.connection.isConnected() and self.connected.swap(false, .acq_rel)) {
        self.closeAllStreams();
        self.disconnected_event.set(self.io);
    }
}

fn closeAllStreams(self: *Self) void {
    var sig_node = self.signal_streams.first;
    while (sig_node) |node| : (sig_node = node.next) {
        const stream: *SignalStream = @fieldParentPtr("node", node);
        stream.queue.close(self.io);
    }
    var obj_node = self.object_streams.first;
    while (obj_node) |node| : (obj_node = node.next) {
        const stream: *ObjectStream = @fieldParentPtr("node", node);
        stream.queue.close(self.io);
    }
}

fn shutdownActor(self: *Self) void {
    self.connection.close();
    _ = self.connection.dispatch(32);
    self.connected.store(false, .release);

    // Tear down all active commands.
    while (self.active_commands.first) |node| {
        const cmd: *Command = @fieldParentPtr("active_node", node);
        self.failActiveCommand(cmd, error.Disconnected);
    }

    // Drain any commands still sitting in the mailbox and mark actor exited.
    self.mutex.lockUncancelable(self.io);
    self.actor_exited = true;
    var remaining = self.mailbox;
    self.mailbox = .{};
    self.mutex.unlock(self.io);

    while (remaining.popFirst()) |node| {
        const cmd: *Command = @fieldParentPtr("node", node);
        switch (cmd.kind) {
            .send => |*s| s.result = error.Disconnected,
            .call => |*c| c.result = error.Disconnected,
            .subscribe => |*s| s.result = error.Disconnected,
            .register_object => |*r| r.result = error.Disconnected,
            .unsubscribe => |stream| self.detachSignalStream(stream),
            .unregister_object => |stream| self.detachObjectStream(stream),
            .close => {},
        }
        self.settle(cmd);
    }

    // Detach any streams still attached (caller will still free them).
    while (self.signal_streams.first) |node| {
        const stream: *SignalStream = @fieldParentPtr("node", node);
        self.detachSignalStream(stream);
    }
    while (self.object_streams.first) |node| {
        const stream: *ObjectStream = @fieldParentPtr("node", node);
        self.detachObjectStream(stream);
    }

    self.connection.detachDriver();
    self.disconnected_event.set(self.io);
    self.actor_exited_event.set(self.io);
}

fn detachSignalStream(self: *Self, stream: *SignalStream) void {
    if (stream.attached) {
        self.signal_streams.remove(&stream.node);
        stream.attached = false;
    }
    stream.subscription.deinit();
    stream.queue.close(self.io);
}

fn detachObjectStream(self: *Self, stream: *ObjectStream) void {
    if (stream.attached) {
        self.object_streams.remove(&stream.node);
        stream.attached = false;
    }
    stream.registration.deinit();
    stream.queue.close(self.io);
}

fn processMailbox(self: *Self) void {
    self.mutex.lockUncancelable(self.io);
    var batch = self.mailbox;
    self.mailbox = .{};
    self.mutex.unlock(self.io);

    while (batch.popFirst()) |node| {
        const cmd: *Command = @fieldParentPtr("node", node);
        if (self.isCanceled(cmd)) {
            switch (cmd.kind) {
                .call => |*c| c.result = error.Canceled,
                .subscribe => |*s| s.result = error.Canceled,
                else => {},
            }
            self.settle(cmd);
            continue;
        }
        switch (cmd.kind) {
            .send => |*s| {
                s.result = self.connection.send(s.message);
                self.settle(cmd);
            },
            .call => |*c| {
                if (self.connection.startCall(c.request, c.options)) |pending| {
                    c.pending = pending;
                    self.active_commands.append(&cmd.active_node);
                    cmd.in_active = true;
                } else |err| {
                    c.result = err;
                    self.settle(cmd);
                }
            },
            .subscribe => |*s| {
                const sub = Subscription.begin(
                    self.gpa,
                    &self.connection,
                    s.match,
                    Subscription.handler(s.stream, SignalStream.deliver),
                    .{
                        .timeout = s.options.timeout,
                        .remote_error = s.options.remote_error,
                        .local_only = s.options.local_only,
                    },
                ) catch |err| {
                    s.result = err;
                    self.settle(cmd);
                    continue;
                };
                s.stream.subscription = sub;
                self.signal_streams.append(&s.stream.node);
                s.stream.attached = true;
                self.active_commands.append(&cmd.active_node);
                cmd.in_active = true;
            },
            .unsubscribe => |stream| {
                self.detachSignalStream(stream);
                self.settle(cmd);
            },
            .register_object => |*r| {
                const reg = ObjectRegistration.init(
                    self.gpa,
                    &self.connection,
                    r.path,
                    ObjectRegistration.handler(r.stream, ObjectStream.handle),
                ) catch |err| {
                    r.result = err;
                    self.settle(cmd);
                    continue;
                };
                r.stream.registration = reg;
                self.object_streams.append(&r.stream.node);
                r.stream.attached = true;
                r.result = {};
                self.settle(cmd);
            },
            .unregister_object => |stream| {
                self.detachObjectStream(stream);
                self.settle(cmd);
            },
            .close => {
                self.connection.close();
                self.settle(cmd);
            },
        }
    }
}

fn advanceActive(self: *Self) void {
    var cursor = self.active_commands.first;
    while (cursor) |node| {
        cursor = node.next;
        const cmd: *Command = @fieldParentPtr("active_node", node);
        if (self.isCanceled(cmd)) {
            self.failActiveCommand(cmd, error.Canceled);
            continue;
        }
        switch (cmd.kind) {
            .call => |*c| {
                const reply = c.pending.?.takeReply() catch |err| {
                    c.pending = null;
                    c.result = err;
                    self.settle(cmd);
                    continue;
                };
                if (reply) |msg| {
                    c.pending = null;
                    c.result = msg;
                    self.settle(cmd);
                }
            },
            .subscribe => |*s| {
                const ready = s.stream.subscription.pollReady() catch |err| {
                    self.detachSignalStream(s.stream);
                    s.result = err;
                    self.settle(cmd);
                    continue;
                };
                if (ready) {
                    s.result = {};
                    self.settle(cmd);
                }
            },
            else => unreachable,
        }
    }
}

fn failActiveCommand(self: *Self, cmd: *Command, err: anyerror) void {
    switch (cmd.kind) {
        .call => |*c| {
            if (c.pending) |*p| p.deinit();
            c.pending = null;
            c.result = err;
        },
        .subscribe => |*s| {
            self.detachSignalStream(s.stream);
            s.result = err;
        },
        else => {},
    }
    self.settle(cmd);
}

fn drainMessages(queue: *std.Io.Queue(Message), io: std.Io) void {
    var buf: [16]Message = undefined;
    while (true) {
        const n = queue.getUncancelable(io, &buf, 0) catch break;
        if (n == 0) break;
        for (buf[0..n]) |*msg| msg.deinit();
    }
}
