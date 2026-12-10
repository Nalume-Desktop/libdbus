//! Linux epoll + eventfd driver for a single libdbus.Connection using std.Io.Clock.
//! Single-owner: all methods except triggerWake() run on the owning driver task.
const std = @import("std");
const c = @import("dbus_c");
const Connection = @import("Connection.zig");
const Driver = @import("Driver.zig");

const Self = @This();
const linux = std.os.linux;

extern "c" fn epoll_create1(c_int) c_int;
extern "c" fn epoll_ctl(c_int, c_int, c_int, ?*linux.epoll_event) c_int;
extern "c" fn epoll_wait(c_int, [*]linux.epoll_event, c_int, c_int) c_int;
extern "c" fn eventfd(c_uint, c_int) c_int;
extern "c" fn read(c_int, [*]u8, usize) isize;
extern "c" fn write(c_int, [*]const u8, usize) isize;
extern "c" fn close(c_int) c_int;

const WatchEntry = struct { raw: *c.DBusWatch, generation: u64 };
const TimerEntry = struct { raw: *c.DBusTimeout, generation: u64, due_ns: ?i96 };

gpa: std.mem.Allocator,
io: std.Io,
epoll_fd: c_int,
wake_fd: c_int,
watches: std.ArrayList(WatchEntry) = .empty,
timers: std.ArrayList(TimerEntry) = .empty,
registered: std.ArrayList(c_int) = .empty,
watch_snapshot: std.ArrayList(WatchEntry) = .empty,
timer_snapshot: std.ArrayList(TimerEntry) = .empty,
poll_fds: std.ArrayList(std.posix.pollfd) = .empty,
ready_events: std.ArrayList(linux.epoll_event) = .empty,
watches_dirty: bool = true,
generation: u64 = 0,
failure: ?anyerror = null,

pub fn init(gpa: std.mem.Allocator, io: std.Io) !Self {
    const epoll_fd = epoll_create1(linux.EPOLL.CLOEXEC);
    if (epoll_fd < 0) return error.SystemCallFailed;
    errdefer _ = close(epoll_fd);
    const wake_fd = eventfd(0, linux.EFD.NONBLOCK | linux.EFD.CLOEXEC);
    if (wake_fd < 0) return error.SystemCallFailed;
    errdefer _ = close(wake_fd);
    var self: Self = .{ .gpa = gpa, .io = io, .epoll_fd = epoll_fd, .wake_fd = wake_fd };
    try self.addFd(wake_fd, linux.EPOLL.IN);
    return self;
}

pub fn deinit(self: *Self) void {
    _ = close(self.epoll_fd);
    _ = close(self.wake_fd);
    self.watches.deinit(self.gpa);
    self.timers.deinit(self.gpa);
    self.registered.deinit(self.gpa);
    self.watch_snapshot.deinit(self.gpa);
    self.timer_snapshot.deinit(self.gpa);
    self.poll_fds.deinit(self.gpa);
    self.ready_events.deinit(self.gpa);
}

/// Thread-safe wakeup for wait(). Safe to call from any thread or libdbus hook.
pub fn triggerWake(self: *const Self) void {
    const one: u64 = 1;
    while (true) {
        const n = write(self.wake_fd, std.mem.asBytes(&one).ptr, @sizeOf(u64));
        if (n >= 0) return;
        switch (std.posix.errno(n)) {
            .INTR => continue,
            .AGAIN => return,
            else => return,
        }
    }
}

pub fn hooks(self: *Self) Driver.Hooks {
    return .{
        .context = self,
        .add_watch = addWatch,
        .remove_watch = removeWatch,
        .toggle_watch = toggleWatch,
        .add_timeout = addTimer,
        .remove_timeout = removeTimer,
        .toggle_timeout = toggleTimer,
        .wakeup = wakeupHook,
        .dispatch_status = statusHook,
    };
}

/// Synchronize epoll watch registrations after hooks have run.
pub fn sync(self: *Self) !void {
    if (self.failure) |err| return err;
    if (!self.watches_dirty) return;
    for (self.registered.items) |fd| {
        if (epoll_ctl(self.epoll_fd, linux.EPOLL.CTL_DEL, fd, null) != 0) switch (std.posix.errno(-1)) {
            .NOENT, .BADF => {},
            else => return error.SystemCallFailed,
        };
    }
    self.registered.clearRetainingCapacity();
    for (self.watches.items) |item| {
        const watch: Driver.Watch = .{ .raw = item.raw };
        if (!watch.enabled()) continue;
        const fd = watch.fd();
        if (std.mem.indexOfScalar(c_int, self.registered.items, fd) != null) continue;
        var flags: u32 = 0;
        for (self.watches.items) |other| {
            const w: Driver.Watch = .{ .raw = other.raw };
            if (w.enabled() and w.fd() == fd) {
                if (w.flags() & c.DBUS_WATCH_READABLE != 0) flags |= linux.EPOLL.IN;
                if (w.flags() & c.DBUS_WATCH_WRITABLE != 0) flags |= linux.EPOLL.OUT;
            }
        }
        try self.registered.ensureUnusedCapacity(self.gpa, 1);
        try self.addFd(fd, flags);
        self.registered.appendAssumeCapacity(fd);
    }
    self.watches_dirty = false;
}

/// Compute remaining milliseconds until the earliest libdbus timeout, or null if none.
pub fn nextTimeoutMs(self: *const Self) ?i32 {
    var earliest: ?i96 = null;
    for (self.timers.items) |timer| if (timer.due_ns) |due| {
        earliest = @min(earliest orelse due, due);
    };
    const due = earliest orelse return null;
    const now_ns = self.nowNs();
    if (due <= now_ns) return 0;
    const rem = due - now_ns;
    const ms = @divTrunc(rem + std.time.ns_per_ms - 1, std.time.ns_per_ms);
    return @intCast(@min(ms, std.math.maxInt(i32)));
}

/// Block in epoll_wait until any watch, libdbus timeout, max_wait_ms, or triggerWake fires.
pub fn wait(self: *Self, max_wait_ms: ?i32) !void {
    try self.sync();
    var timeout: i32 = max_wait_ms orelse -1;
    if (self.nextTimeoutMs()) |timer_ms| {
        timeout = if (timeout < 0) timer_ms else @min(timeout, timer_ms);
    }
    try self.ready_events.resize(self.gpa, self.registered.items.len + 1);
    const events = self.ready_events.items;
    const rc = epoll_wait(self.epoll_fd, events.ptr, @intCast(events.len), timeout);
    if (rc < 0) switch (std.posix.errno(rc)) {
        .INTR => return,
        else => return error.SystemCallFailed,
    };
}

/// Nonblocking turn: drains wake_fd, dispatches ready watches, and fires due timers.
pub fn step(self: *Self) !void {
    if (self.failure) |err| return err;
    try drainFd(self.wake_fd);

    try self.watch_snapshot.resize(self.gpa, self.watches.items.len);
    @memcpy(self.watch_snapshot.items, self.watches.items);
    const snapshot = self.watch_snapshot.items;
    if (snapshot.len != 0) {
        try self.poll_fds.resize(self.gpa, snapshot.len);
        const fds = self.poll_fds.items;
        for (snapshot, fds) |item, *fd| {
            const watch: Driver.Watch = .{ .raw = item.raw };
            fd.* = .{ .fd = if (watch.enabled()) watch.fd() else -1, .events = 0, .revents = 0 };
            if (watch.flags() & c.DBUS_WATCH_READABLE != 0) fd.events |= std.posix.POLL.IN;
            if (watch.flags() & c.DBUS_WATCH_WRITABLE != 0) fd.events |= std.posix.POLL.OUT;
        }
        const rc = std.c.poll(fds.ptr, fds.len, 0);
        if (rc < 0) switch (std.posix.errno(rc)) {
            .INTR => return,
            else => return error.SystemCallFailed,
        };
        for (snapshot, fds) |item, fd| {
            if (fd.revents == 0) continue;
            const valid = for (self.watches.items) |current| {
                if (current.generation == item.generation) break true;
            } else false;
            if (!valid) continue;
            if (fd.revents & std.posix.POLL.NVAL != 0) return error.SystemCallFailed;
            var flags: c_uint = 0;
            if (fd.revents & std.posix.POLL.IN != 0) flags |= c.DBUS_WATCH_READABLE;
            if (fd.revents & std.posix.POLL.OUT != 0) flags |= c.DBUS_WATCH_WRITABLE;
            if (fd.revents & std.posix.POLL.HUP != 0) flags |= c.DBUS_WATCH_HANGUP;
            if (fd.revents & std.posix.POLL.ERR != 0) flags |= c.DBUS_WATCH_ERROR;
            try (Driver.Watch{ .raw = item.raw }).handle(flags);
        }
    }

    // Watch callbacks may add/remove/toggle timers; snapshot timers after watches.
    try self.timer_snapshot.resize(self.gpa, self.timers.items.len);
    @memcpy(self.timer_snapshot.items, self.timers.items);
    const timers = self.timer_snapshot.items;
    const now_ns = self.nowNs();
    for (timers) |timer| if (timer.due_ns) |due| {
        if (due > now_ns) continue;
        const valid = for (self.timers.items) |*current| {
            if (current.generation == timer.generation) {
                current.due_ns = self.scheduleDue(current.raw);
                break true;
            }
        } else false;
        if (valid) try (Driver.Timeout{ .raw = timer.raw }).handle();
    };
}

/// Process I/O, timers, and dispatch up to `budget` incoming messages.
/// Returns true if more messages remain queued for dispatch.
pub fn drive(self: *Self, conn: *Connection, budget: usize) !bool {
    try self.step();
    const status = conn.dispatch(budget);
    if (status == .need_memory) return error.OutOfMemory;
    try self.sync();
    return status == .data_remains;
}

fn nowNs(self: *const Self) i96 {
    return std.Io.Clock.awake.now(self.io).nanoseconds;
}

fn scheduleDue(self: *const Self, raw: *c.DBusTimeout) ?i96 {
    const timer: Driver.Timeout = .{ .raw = raw };
    if (!timer.enabled()) return null;
    const ms: i96 = @max(0, timer.intervalMs());
    return self.nowNs() + ms * std.time.ns_per_ms;
}

fn addFd(self: *Self, fd: c_int, events: u32) !void {
    var event: linux.epoll_event = .{ .events = events, .data = .{ .fd = fd } };
    if (epoll_ctl(self.epoll_fd, linux.EPOLL.CTL_ADD, fd, &event) != 0) return error.SystemCallFailed;
}

fn drainFd(fd: c_int) !void {
    var value: u64 = 0;
    while (true) {
        const n = read(fd, std.mem.asBytes(&value).ptr, @sizeOf(u64));
        if (n == @sizeOf(u64)) continue;
        if (n < 0) switch (std.posix.errno(n)) {
            .INTR => continue,
            .AGAIN => return,
            else => return error.SystemCallFailed,
        };
        return error.SystemCallFailed;
    }
}

fn fromData(data: ?*anyopaque) *Self {
    return @ptrCast(@alignCast(data.?));
}

fn wakeupHook(data: ?*anyopaque) callconv(.c) void {
    fromData(data).triggerWake();
}

fn statusHook(_: ?*c.DBusConnection, _: c.DBusDispatchStatus, data: ?*anyopaque) callconv(.c) void {
    fromData(data).triggerWake();
}

fn addWatch(raw: ?*c.DBusWatch, data: ?*anyopaque) callconv(.c) c.dbus_bool_t {
    const self = fromData(data);
    self.generation +%= 1;
    self.watches.append(self.gpa, .{ .raw = raw.?, .generation = self.generation }) catch return 0;
    self.watches_dirty = true;
    self.triggerWake();
    return 1;
}

fn removeWatch(raw: ?*c.DBusWatch, data: ?*anyopaque) callconv(.c) void {
    const self = fromData(data);
    for (self.watches.items, 0..) |item, i| if (item.raw == raw) {
        _ = self.watches.swapRemove(i);
        self.watches_dirty = true;
        break;
    };
    self.triggerWake();
}

fn toggleWatch(raw: ?*c.DBusWatch, data: ?*anyopaque) callconv(.c) void {
    const self = fromData(data);
    self.generation +%= 1;
    for (self.watches.items) |*item| if (item.raw == raw) {
        item.generation = self.generation;
        self.watches_dirty = true;
    };
    self.triggerWake();
}

fn addTimer(raw: ?*c.DBusTimeout, data: ?*anyopaque) callconv(.c) c.dbus_bool_t {
    const self = fromData(data);
    self.generation +%= 1;
    self.timers.append(self.gpa, .{
        .raw = raw.?,
        .generation = self.generation,
        .due_ns = self.scheduleDue(raw.?),
    }) catch return 0;
    self.triggerWake();
    return 1;
}

fn removeTimer(raw: ?*c.DBusTimeout, data: ?*anyopaque) callconv(.c) void {
    const self = fromData(data);
    for (self.timers.items, 0..) |item, i| if (item.raw == raw) {
        _ = self.timers.swapRemove(i);
        break;
    };
    self.triggerWake();
}

fn toggleTimer(raw: ?*c.DBusTimeout, data: ?*anyopaque) callconv(.c) void {
    const self = fromData(data);
    self.generation +%= 1;
    for (self.timers.items) |*item| if (item.raw == raw) {
        item.generation = self.generation;
        item.due_ns = self.scheduleDue(raw.?);
    };
    self.triggerWake();
}

test "DriverLoop idle turns reuse scratch storage without allocating" {
    const t = std.testing;
    var driver = try Self.init(t.allocator, t.io);
    defer {
        driver.gpa = t.allocator;
        driver.deinit();
    }
    try driver.sync();
    try driver.step();
    var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    driver.gpa = failing.allocator();
    for (0..16) |_| {
        try driver.sync();
        try driver.step();
    }
    try t.expectEqual(@as(?i32, null), driver.nextTimeoutMs());
}
