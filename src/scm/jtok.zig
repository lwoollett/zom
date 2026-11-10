//! JADE method-body tokenizer — shared by the converter's translator
//! (tools/convert/xlate*.zig) and the runtime interpreter
//! (src/scm/interp.zig). ONE tokenizer so a statement the codegen
//! accepts parses identically at runtime. Line-oriented; token text
//! slices borrow the source line.

const std = @import("std");

pub const Tok = struct {
    kind: Kind,
    text: []const u8,
    pub const Kind = enum { ident, str, int, op };
};

pub fn tokenizeLine(alloc: std.mem.Allocator, line: []const u8) ![]Tok {
    var out: std.ArrayListUnmanaged(Tok) = .empty;
    var i: usize = 0;
    while (i < line.len) {
        const c = line[i];
        if (c == ' ' or c == '\t') {
            i += 1;
            continue;
        }
        if (c == '"') {
            var j = i + 1;
            while (j < line.len and line[j] != '"') j += 1;
            try out.append(alloc, .{ .kind = .str, .text = line[i + 1 .. @min(j, line.len)] });
            i = j + 1;
            continue;
        }
        if (c == '\'') {
            // JADE character literal 'x' — a 1-char string for our
            // purposes (reversePos(':') et al)
            var j = i + 1;
            while (j < line.len and line[j] != '\'') j += 1;
            try out.append(alloc, .{ .kind = .str, .text = line[i + 1 .. @min(j, line.len)] });
            i = j + 1;
            continue;
        }
        if (std.ascii.isDigit(c)) {
            var j = i;
            while (j < line.len and std.ascii.isDigit(line[j])) j += 1;
            try out.append(alloc, .{ .kind = .int, .text = line[i..j] });
            i = j;
            continue;
        }
        if (std.ascii.isAlphanumeric(c) or c == '_') {
            var j = i;
            while (j < line.len and (std.ascii.isAlphanumeric(line[j]) or line[j] == '_')) j += 1;
            try out.append(alloc, .{ .kind = .ident, .text = line[i..j] });
            i = j;
            continue;
        }
        // multi-char operators first
        const two = line[i..@min(i + 2, line.len)];
        if (std.mem.eql(u8, two, ":=") or std.mem.eql(u8, two, "<>") or
            std.mem.eql(u8, two, "<=") or std.mem.eql(u8, two, ">=") or
            std.mem.eql(u8, two, "+=") or std.mem.eql(u8, two, "-=") or
            std.mem.eql(u8, two, "*=") or std.mem.eql(u8, two, "/="))
        {
            try out.append(alloc, .{ .kind = .op, .text = two });
            i += 2;
            continue;
        }
        try out.append(alloc, .{ .kind = .op, .text = line[i .. i + 1] });
        i += 1;
    }
    return out.toOwnedSlice(alloc);
}
