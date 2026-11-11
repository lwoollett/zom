//! JADE method-body tokenizer — shared by the converter's translator
//! (tools/convert/xlate*.zig) and the runtime interpreter
//! (src/scm/interp.zig). ONE tokenizer so a statement the codegen
//! accepts parses identically at runtime. `tokenizeLine` is the
//! line-oriented entry (token text slices borrow the source line);
//! `tokenizeBuffer` is the whole-source entry for the token-stream
//! statement parser (newlines insignificant) — identical literal
//! rules, so one statement tokenizes to the same token sequence under
//! both entry points.

const std = @import("std");

pub const Tok = struct {
    kind: Kind,
    text: []const u8,
    /// 1-based source line the token starts on (0 from tokenizeLine).
    line: u32 = 0,
    pub const Kind = enum { ident, str, int, op };
};

pub fn tokenizeLine(alloc: std.mem.Allocator, line: []const u8) ![]Tok {
    var out: std.ArrayListUnmanaged(Tok) = .empty;
    var i: usize = 0;
    while (i < line.len) {
        const c = line[i];
        // `//` line comment — everything to EOL is ignored.
        if (c == '/' and i + 1 < line.len and line[i + 1] == '/') break;
        if (c == ' ' or c == '\t') {
            i += 1;
            continue;
        }
        // Binary literal #[f0 9f a4 af] — kept RAW (prefix included)
        // so the evaluator can decode the hex bytes.
        if (c == '#' and i + 1 < line.len and line[i + 1] == '[') {
            var j = i + 2;
            while (j < line.len and line[j] != ']') j += 1;
            try out.append(alloc, .{ .kind = .str, .text = line[i..@min(j + 1, line.len)] });
            i = j + 1;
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
        // `$Name` translatable-string reference — carried as an
        // ident INCLUDING the `$` (the interpreter resolves it as a
        // schema constant).
        if (c == '$') {
            var j = i + 1;
            while (j < line.len and (std.ascii.isAlphanumeric(line[j]) or line[j] == '_')) j += 1;
            try out.append(alloc, .{ .kind = .ident, .text = line[i..j] });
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

/// Whole-source tokenization (Stage 5C): newlines are insignificant;
/// each token records its 1-bearing source line for parse-error
/// context. `//` comments run to end-of-line, `/* ... */` comments may
/// span lines. Literal rules (strings, chars, binary `#[..]`, numbers,
/// identifiers, operators) are exactly tokenizeLine's, so a statement
/// embedded in a buffer yields the same token texts a per-line pass
/// would produce. Token text slices borrow `src`.
pub fn tokenizeBuffer(alloc: std.mem.Allocator, src: []const u8) ![]Tok {
    var out: std.ArrayListUnmanaged(Tok) = .empty;
    var i: usize = 0;
    var line: u32 = 1;
    while (i < src.len) {
        const c = src[i];
        if (c == '\n') {
            line += 1;
            i += 1;
            continue;
        }
        if (c == ' ' or c == '\t' or c == '\r') {
            i += 1;
            continue;
        }
        // `//` line comment — everything to EOL is ignored.
        if (c == '/' and i + 1 < src.len and src[i + 1] == '/') {
            while (i < src.len and src[i] != '\n') i += 1;
            continue;
        }
        // `/* ... */` block comment — may span lines (corpus initApp
        // route tables and generated stubs carry them).
        if (c == '/' and i + 1 < src.len and src[i + 1] == '*') {
            i += 2;
            while (i + 1 < src.len and !(src[i] == '*' and src[i + 1] == '/')) {
                if (src[i] == '\n') line += 1;
                i += 1;
            }
            i = @min(i + 2, src.len);
            continue;
        }
        const tok_line = line;
        // Binary literal #[f0 9f a4 af] — kept RAW (prefix included)
        // so the evaluator can decode the hex bytes.
        if (c == '#' and i + 1 < src.len and src[i + 1] == '[') {
            var j = i + 2;
            while (j < src.len and src[j] != ']') {
                if (src[j] == '\n') line += 1;
                j += 1;
            }
            try out.append(alloc, .{ .kind = .str, .text = src[i..@min(j + 1, src.len)], .line = tok_line });
            i = j + 1;
            continue;
        }
        if (c == '"') {
            var j = i + 1;
            while (j < src.len and src[j] != '"') {
                if (src[j] == '\n') line += 1;
                j += 1;
            }
            try out.append(alloc, .{ .kind = .str, .text = src[i + 1 .. @min(j, src.len)], .line = tok_line });
            i = j + 1;
            continue;
        }
        if (c == '\'') {
            // JADE character literal 'x' — a 1-char string for our
            // purposes (reversePos(':') et al)
            var j = i + 1;
            while (j < src.len and src[j] != '\'') {
                if (src[j] == '\n') line += 1;
                j += 1;
            }
            try out.append(alloc, .{ .kind = .str, .text = src[i + 1 .. @min(j, src.len)], .line = tok_line });
            i = j + 1;
            continue;
        }
        if (std.ascii.isDigit(c)) {
            var j = i;
            while (j < src.len and std.ascii.isDigit(src[j])) j += 1;
            try out.append(alloc, .{ .kind = .int, .text = src[i..j], .line = tok_line });
            i = j;
            continue;
        }
        // `$Name` translatable-string reference — carried as an
        // ident INCLUDING the `$` (the interpreter resolves it as a
        // schema constant).
        if (c == '$') {
            var j = i + 1;
            while (j < src.len and (std.ascii.isAlphanumeric(src[j]) or src[j] == '_')) j += 1;
            try out.append(alloc, .{ .kind = .ident, .text = src[i..j], .line = tok_line });
            i = j;
            continue;
        }
        if (std.ascii.isAlphanumeric(c) or c == '_') {
            var j = i;
            while (j < src.len and (std.ascii.isAlphanumeric(src[j]) or src[j] == '_')) j += 1;
            try out.append(alloc, .{ .kind = .ident, .text = src[i..j], .line = tok_line });
            i = j;
            continue;
        }
        // multi-char operators first
        const two = src[i..@min(i + 2, src.len)];
        if (std.mem.eql(u8, two, ":=") or std.mem.eql(u8, two, "<>") or
            std.mem.eql(u8, two, "<=") or std.mem.eql(u8, two, ">=") or
            std.mem.eql(u8, two, "+=") or std.mem.eql(u8, two, "-=") or
            std.mem.eql(u8, two, "*=") or std.mem.eql(u8, two, "/="))
        {
            try out.append(alloc, .{ .kind = .op, .text = two, .line = tok_line });
            i += 2;
            continue;
        }
        try out.append(alloc, .{ .kind = .op, .text = src[i .. i + 1], .line = tok_line });
        i += 1;
    }
    return out.toOwnedSlice(alloc);
}
