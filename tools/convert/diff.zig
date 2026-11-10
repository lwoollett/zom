//! Golden-diff (plan S6): line-level LCS diff between converter output
//! and a hand port, plus the friction report assembled from the
//! mapping decisions. The report's job is to QUANTIFY — every divergent
//! line belongs to a decision or an open friction ticket.

const std = @import("std");
const map = @import("scm").map;

pub const Hunk = struct {
    kind: enum { add, remove },
    line: []const u8,
    lineno: usize, // 1-based in its file
};

pub const Diff = struct {
    adds: []Hunk,
    removes: []Hunk,
    common: usize,

    pub fn totalDelta(self: *const Diff) isize {
        return @as(isize, @intCast(self.adds.len)) - @as(isize, @intCast(self.removes.len));
    }
};

pub fn diffLines(alloc: std.mem.Allocator, a_text: []const u8, b_text: []const u8) !Diff {
    const a = splitLines(alloc, a_text) catch &[_][]const u8{};
    const b = splitLines(alloc, b_text) catch &[_][]const u8{};

    // LCS table (files are small; O(n*m) u32 cells).
    const n = a.len;
    const m = b.len;
    const table = try alloc.alloc(u32, (n + 1) * (m + 1));
    defer alloc.free(table);
    @memset(table, 0);
    const at = struct {
        fn f(t: []const u32, nn: usize, i: usize, j: usize) u32 {
            return t[i * (nn + 1) + j];
        }
    }.f;
    var i: usize = n;
    while (i > 0) {
        i -= 1;
        var j: usize = m;
        while (j > 0) {
            j -= 1;
            if (std.mem.eql(u8, a[i], b[j])) {
                table[i * (m + 1) + j] = at(table, m, i + 1, j + 1) + 1;
            } else {
                table[i * (m + 1) + j] = @max(at(table, m, i + 1, j), at(table, m, i, j + 1));
            }
        }
    }

    var adds: std.ArrayListUnmanaged(Hunk) = .empty;
    var removes: std.ArrayListUnmanaged(Hunk) = .empty;
    var common: usize = 0;
    i = 0;
    var j: usize = 0;
    while (i < n and j < m) {
        if (std.mem.eql(u8, a[i], b[j])) {
            common += 1;
            i += 1;
            j += 1;
        } else if (at(table, m, i + 1, j) >= at(table, m, i, j + 1)) {
            try removes.append(alloc, .{ .kind = .remove, .line = a[i], .lineno = i + 1 });
            i += 1;
        } else {
            try adds.append(alloc, .{ .kind = .add, .line = b[j], .lineno = j + 1 });
            j += 1;
        }
    }
    while (i < n) : (i += 1) try removes.append(alloc, .{ .kind = .remove, .line = a[i], .lineno = i + 1 });
    while (j < m) : (j += 1) try adds.append(alloc, .{ .kind = .add, .line = b[j], .lineno = j + 1 });

    return .{
        .adds = try adds.toOwnedSlice(alloc),
        .removes = try removes.toOwnedSlice(alloc),
        .common = common,
    };
}

fn trimCr(text: []const u8) []const u8 {
    return std.mem.trimEnd(u8, text, "\r");
}

fn splitLines(alloc: std.mem.Allocator, text: []const u8) ![][]const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        try out.append(alloc, trimCr(line));
    }
    // Drop a single trailing empty line from final newline.
    if (out.items.len > 0 and out.items[out.items.len - 1].len == 0) _ = out.pop();
    return out.toOwnedSlice(alloc);
}

pub const ReportOpts = struct {
    app: []const u8 = "",
    scm: []const u8 = "",
    golden: []const u8 = "",
};

/// Assemble the friction report: diff stats + decision groups + friction
/// tickets (entities whose action starts with SKIPPED- or names a zom
/// gap). Written to `out`.
pub fn writeReport(
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(u8),
    opts: ReportOpts,
    d: ?*const Diff,
    decisions: *const map.Decisions,
    ir_hash: u64,
    class_count: usize,
    route_count: usize,
) !void {
    try out.print(alloc, "# zom-convert report — {s}\n\n", .{opts.app});
    try out.print(alloc, "- source: `{s}` (IR hash `{x:0>16}`, {d} classes, {d} routes)\n", .{ opts.scm, ir_hash, class_count, route_count });
    if (opts.golden.len > 0) try out.print(alloc, "- golden: `{s}`\n", .{opts.golden});

    if (d) |dd| {
        const total = dd.common + dd.adds.len + dd.removes.len;
        try out.print(alloc, "- diff: {d} common lines, +{d} golden-only, -{d} converter-only", .{ dd.common, dd.adds.len, dd.removes.len });
        if (total > 0) {
            const pct = @as(u64, dd.common) * 100 / total;
            try out.print(alloc, " ({d}% identical)", .{pct});
        }
        try out.print(alloc, "\n\n", .{});
    } else {
        try out.print(alloc, "\n", .{});
    }

    // Friction: actions that flag unmapped surface.
    try out.print(alloc, "## Friction (zom gaps / pending emission)\n\n", .{});
    var friction: usize = 0;
    for (decisions.list.items) |dec| {
        if (std.mem.startsWith(u8, dec.action, "SKIPPED-") or
            std.mem.indexOf(u8, dec.reason, "friction") != null or
            std.mem.indexOf(u8, dec.reason, "S4.") != null)
        {
            friction += 1;
            try out.print(alloc, "- **{s}** `{s}` — {s}\n", .{ dec.action, dec.entity, dec.reason });
        }
    }
    if (friction == 0) try out.print(alloc, "- none\n", .{});
    try out.print(alloc, "\n", .{});

    try out.print(alloc, "## Mapping decisions\n\n", .{});
    try out.print(alloc, "| entity | action | reason |\n| --- | --- | --- |\n", .{});
    for (decisions.list.items) |dec| {
        try out.print(alloc, "| {s} | {s} | {s} |\n", .{ dec.entity, dec.action, dec.reason });
    }
}
