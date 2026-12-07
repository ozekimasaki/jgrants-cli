//! Self-imposed request pacing plus retry/backoff policy. Time is injected so
//! the logic can be tested with a manual clock; the real source is the
//! process's `std.Io` awake clock.

const std = @import("std");

pub const Clock = struct {
    impl: union(enum) {
        real: std.Io,
        manual: *Manual,
    },

    pub fn system(io: std.Io) Clock {
        return .{ .impl = .{ .real = io } };
    }

    pub fn now(self: Clock) i128 {
        return switch (self.impl) {
            .real => |io| @as(i128, std.Io.Timestamp.now(io, .awake).nanoseconds),
            .manual => |m| m.now_ns,
        };
    }

    pub fn sleep(self: Clock, ns: u64) void {
        switch (self.impl) {
            .real => |io| std.Io.sleep(io, .{ .nanoseconds = @intCast(ns) }, .awake) catch {},
            .manual => |m| {
                m.now_ns += @intCast(ns);
                if (m.slept_len < m.slept.len) {
                    m.slept[m.slept_len] = ns;
                    m.slept_len += 1;
                }
            },
        }
    }
};

/// Deterministic clock for tests: `sleep` advances `now_ns` and records the
/// requested duration.
pub const Manual = struct {
    now_ns: i128 = 0,
    slept: [64]u64 = undefined,
    slept_len: usize = 0,

    pub fn clock(self: *Manual) Clock {
        return .{ .impl = .{ .manual = self } };
    }
};

pub const Limiter = struct {
    mutex: std.Io.Mutex = .init,
    io: std.Io,
    next_ns: i128 = 0,
    interval_ns: i128,
    clock: Clock,

    pub fn init(requests_per_second: u32, clock: Clock, io: std.Io) Limiter {
        const rps: i128 = if (requests_per_second == 0) 1 else requests_per_second;
        return .{
            .interval_ns = @divTrunc(@as(i128, std.time.ns_per_s), rps),
            .clock = clock,
            .io = io,
        };
    }

    /// Blocks until the next slot is available. Slots are reserved under the
    /// mutex, so concurrent workers stay spaced apart globally.
    pub fn acquire(self: *Limiter) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const now = self.clock.now();
        if (now < self.next_ns) {
            const wait: u64 = @intCast(self.next_ns - now);
            self.clock.sleep(wait);
            self.next_ns = self.next_ns + self.interval_ns;
        } else {
            self.next_ns = now + self.interval_ns;
        }
    }
};

pub const Policy = struct {
    max_attempts: u32 = 5,
    base_ms: u64 = 1000,
    cap_ms: u64 = 30_000,

    /// attempt starts at 1. `retry_after_s` is the server hint, if any.
    pub fn delayMs(self: Policy, attempt: u32, retry_after_s: ?u32, jitter: u32) u64 {
        const shift: u6 = @intCast(@min(attempt - 1, 5));
        var delay: u64 = self.base_ms * (@as(u64, 1) << shift);
        if (delay > self.cap_ms) delay = self.cap_ms;
        if (retry_after_s) |s| {
            const ra: u64 = @as(u64, s) * 1000;
            if (ra > delay) delay = ra;
        }
        if (delay > self.cap_ms) delay = self.cap_ms;
        return delay + (jitter % 251);
    }

    pub fn shouldRetry(self: Policy, attempt: u32) bool {
        return attempt < self.max_attempts;
    }
};

pub const Pacing = struct {
    limiter: *Limiter,
    policy: Policy,
    clock: Clock,
    pub fn waitBeforeRetry(self: *const Pacing, attempt: u32, retry_after_s: ?u32) void {
        const jitter: u32 = @truncate(@as(u64, @intCast(@mod(self.clock.now(), 251))));
        const ms = self.policy.delayMs(attempt, retry_after_s, jitter);
        self.clock.sleep(ms * std.time.ns_per_ms);
    }
};

// ---------------------------------------------------------------------------
// Tests

test "limiter spaces requests by the interval" {
    var fake: Manual = .{};
    var lim: Limiter = .init(4, fake.clock(), std.testing.io);
    lim.acquire();
    try std.testing.expectEqual(@as(usize, 0), fake.slept_len);
    lim.acquire();
    try std.testing.expectEqual(@as(usize, 1), fake.slept_len);
    try std.testing.expectEqual(@as(u64, 250_000_000), fake.slept[0]);
    lim.acquire();
    try std.testing.expectEqual(@as(usize, 2), fake.slept_len);
    try std.testing.expectEqual(@as(u64, 250_000_000), fake.slept[1]);
}

test "limiter does not accumulate drift after idle time" {
    var fake: Manual = .{};
    var lim: Limiter = .init(2, fake.clock(), std.testing.io);
    lim.acquire();
    fake.now_ns += 10 * std.time.ns_per_s;
    lim.acquire();
    try std.testing.expectEqual(@as(usize, 0), fake.slept_len);
}

test "backoff grows exponentially, caps, and respects retry-after" {
    const p: Policy = .{};
    try std.testing.expectEqual(@as(u64, 1000), p.delayMs(1, null, 0));
    try std.testing.expectEqual(@as(u64, 2000), p.delayMs(2, null, 0));
    try std.testing.expectEqual(@as(u64, 4000), p.delayMs(3, null, 0));
    try std.testing.expectEqual(@as(u64, 30_000), p.delayMs(9, null, 0));
    try std.testing.expectEqual(@as(u64, 5000), p.delayMs(1, 5, 0));
    try std.testing.expectEqual(@as(u64, 30_000), p.delayMs(9, 40, 0));
    try std.testing.expectEqual(@as(u64, 1250), p.delayMs(1, null, 250));
}

test "retry attempt budget" {
    const p: Policy = .{ .max_attempts = 3 };
    try std.testing.expect(p.shouldRetry(1));
    try std.testing.expect(p.shouldRetry(2));
    try std.testing.expect(!p.shouldRetry(3));
}
