//! Minimal blocking mutual-exclusion primitive for the P0 writer
//! coordinator.
//!
//! Zig 0.17 moved the standard mutex behind the `Io` interface
//! (`std.Io.Mutex`); this slice deliberately keeps its public API Io-free,
//! so it ships a small atomic spin+yield mutex instead. Uncontended and
//! lightly contended acquisition — the normal case for a single writer
//! coordinator — costs one atomic swap. Replace with an Io-integrated lock
//! when the P2 transport boundary lands.

const std = @import("std");

pub const Mutex = struct {
    locked: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    pub fn lock(self: *Mutex) void {
        while (self.locked.swap(true, .acquire)) {
            std.Thread.yield() catch {};
        }
    }

    pub fn unlock(self: *Mutex) void {
        self.locked.store(false, .release);
    }
};
