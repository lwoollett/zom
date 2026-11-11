//! Tokenizer for JADE .scm schema files (corpus grammar, converter
//! plan S1). All token text slices borrow the source. Fails loud on
//! unexpected characters — never skips silently.

const std = @import("std");

pub const TokenKind = enum {
    ident,
    string,
    char,
    backtick,
    number,
    punct,
};

pub const Token = struct {
    kind: TokenKind,
    text: []const u8 = "",
    int: i64 = 0,
    punct: u8 = 0,
    line: u32,
};

pub const Error = error{ UnexpectedChar, UnterminatedString };

const punct_chars = "()[];,=:.&@/{}<>-+*";

pub const Lexer = struct {
    src: []const u8,
    pos: usize = 0,
    line: u32 = 1,

    pub fn init(src: []const u8) Lexer {
        var lx = Lexer{ .src = src };
        // Skip a UTF-8 BOM if present (corpus files carry one).
        if (src.len >= 3 and std.mem.eql(u8, src[0..3], "\xEF\xBB\xBF")) lx.pos = 3;
        return lx;
    }

    fn peek(self: *const Lexer) ?u8 {
        if (self.pos >= self.src.len) return null;
        return self.src[self.pos];
    }

    fn peekAt(self: *const Lexer, off: usize) ?u8 {
        if (self.pos + off >= self.src.len) return null;
        return self.src[self.pos + off];
    }

    fn bump(self: *Lexer) u8 {
        const c = self.src[self.pos];
        self.pos += 1;
        if (c == '\n') self.line += 1;
        return c;
    }

    fn skipWs(self: *Lexer) void {
        while (self.peek()) |c| {
            if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
                _ = self.bump();
            } else if (c == '/' and self.peekAt(1) == '/') {
                // Line comment — skip to end of line.
                while (self.peek()) |ch| {
                    if (ch == '\n') break;
                    _ = self.bump();
                }
            } else if (c == '/' and self.peekAt(1) == '*') {
                // Block comment (the `/* JADE RPS MAPPING FILE … */`
                // headers Erewhon carries) — skip to `*/`.
                _ = self.bump(); // /
                _ = self.bump(); // *
                while (self.peek()) |ch| {
                    if (ch == '*' and self.peekAt(1) == '/') {
                        _ = self.bump(); // *
                        _ = self.bump(); // /
                        break;
                    }
                    _ = self.bump();
                }
            } else break;
        }
    }

    fn isIdentStart(c: u8) bool {
        return std.ascii.isAlphabetic(c) or c == '_';
    }

    fn isIdentCont(c: u8) bool {
        return std.ascii.isAlphanumeric(c) or c == '_';
    }

    pub fn next(self: *Lexer) Error!Token {
        self.skipWs();
        const line = self.line;
        const c = self.peek() orelse return Error.UnexpectedChar;
        const start = self.pos;

        if (isIdentStart(c)) {
            while (self.peek()) |ch| {
                if (!isIdentCont(ch)) break;
                _ = self.bump();
            }
            return .{ .kind = .ident, .text = self.src[start..self.pos], .line = line };
        }
        if (std.ascii.isDigit(c)) {
            while (self.peek()) |ch| {
                if (!std.ascii.isDigit(ch)) break;
                _ = self.bump();
            }
            const text = self.src[start..self.pos];
            const v = std.fmt.parseInt(i64, text, 10) catch 0;
            return .{ .kind = .number, .text = text, .int = v, .line = line };
        }
        // Hex literal: #RRGGBB / #80000000-style constants
        // (SystemColor tables), and #"XX" char codes.
        if (c == '#') {
            _ = self.bump(); // #
            if (self.peek() == '[') {
                // Binary literal: #[hex pairs with spaces] — the RAW
                // text (spaces included), Binary-typed constants.
                _ = self.bump(); // [
                while (self.peek()) |ch| {
                    if (ch == ']') break;
                    _ = self.bump();
                }
                if (self.peek() == null) return Error.UnterminatedString;
                const text = self.src[start..self.pos];
                _ = self.bump(); // ]
                return .{ .kind = .string, .text = text, .line = line };
            }
            if (self.peek() == '"') {
                _ = self.bump(); // "
                const s = self.pos;
                while (self.peek()) |ch| {
                    if (ch == '"') break;
                    _ = self.bump();
                }
                if (self.peek() == null) return Error.UnterminatedString;
                const text = self.src[s..self.pos];
                _ = self.bump(); // closing "
                const v = std.fmt.parseInt(i64, std.mem.trim(u8, text, " \t"), 16) catch 0;
                return .{ .kind = .number, .text = text, .int = v, .line = line };
            }
            while (self.peek()) |ch| {
                if (!std.ascii.isHex(ch)) break;
                _ = self.bump();
            }
            const text = self.src[start..self.pos];
            const v = std.fmt.parseInt(i64, text[1..], 16) catch 0;
            return .{ .kind = .number, .text = text, .int = v, .line = line };
        }
        switch (c) {
            '@' => {
                // Verbatim string literal: @"..." (contents run to the
                // next quote; interior quotes need no escaping).
                if (self.peekAt(1) == '"') {
                    _ = self.bump(); // @
                    _ = self.bump(); // "
                    const s = self.pos;
                    while (self.peek()) |ch| {
                        if (ch == '"') {
                            const text = self.src[s..self.pos];
                            _ = self.bump();
                            return .{ .kind = .string, .text = text, .line = line };
                        }
                        _ = self.bump();
                    }
                    return Error.UnterminatedString;
                }
                _ = self.bump();
                return .{ .kind = .punct, .punct = '@', .line = line };
            },
            '"' => {
                _ = self.bump();
                const s = self.pos;
                while (self.peek()) |ch| {
                    if (ch == '"') {
                        const text = self.src[s..self.pos];
                        _ = self.bump();
                        return .{ .kind = .string, .text = text, .line = line };
                    }
                    _ = self.bump();
                }
                return Error.UnterminatedString;
            },
            '`' => {
                _ = self.bump();
                const s = self.pos;
                while (self.peek()) |ch| {
                    if (ch == '`') {
                        const text = self.src[s..self.pos];
                        _ = self.bump();
                        return .{ .kind = .backtick, .text = text, .line = line };
                    }
                    _ = self.bump();
                }
                return Error.UnterminatedString;
            },
            '\'' => {
                _ = self.bump(); // opening '
                const s = self.pos;
                while (self.peek()) |ch| {
                    if (ch == '\'') break;
                    _ = self.bump();
                }
                if (self.peek() == null) return Error.UnterminatedString;
                const text = self.src[s..self.pos];
                _ = self.bump(); // closing '
                // JADE single-quoted literals: one char is a char
                // literal, more (or none) is a string ('   ', '').
                if (text.len == 1)
                    return .{ .kind = .char, .text = text, .line = line };
                return .{ .kind = .string, .text = text, .line = line };
            },
            else => {
                if (std.mem.indexOfScalar(u8, punct_chars, c) != null) {
                    _ = self.bump();
                    return .{ .kind = .punct, .punct = c, .line = line };
                }
                return Error.UnexpectedChar;
            },
        }
    }
};

test "lexer basics" {
    const src =
        "jadeVersionNumber \"25.0.01\";\n" ++
        "\tname: StringUtf8[36] = 'x';\n" ++
        "`multi\nline doc`\n" ++
        "A::B (66, loadFactor = 66);";
    var lx = Lexer.init(src);
    var toks: [32]Token = undefined;
    var n: usize = 0;
    while (n < toks.len) {
        toks[n] = lx.next() catch break;
        n += 1;
    }
    try std.testing.expect(toks[0].kind == .ident);
    try std.testing.expectEqualStrings("jadeVersionNumber", toks[0].text);
    try std.testing.expect(toks[1].kind == .string);
    try std.testing.expectEqualStrings("25.0.01", toks[1].text);
    try std.testing.expect(toks[2].punct == ';');
    try std.testing.expectEqualStrings("name", toks[3].text);
    try std.testing.expect(toks[4].punct == ':');
    try std.testing.expectEqualStrings("StringUtf8", toks[5].text);
    try std.testing.expect(toks[6].punct == '[');
    try std.testing.expect(toks[7].kind == .number);
    try std.testing.expectEqual(@as(i64, 36), toks[7].int);
    try std.testing.expect(toks[8].punct == ']');
    try std.testing.expect(toks[9].punct == '=');
    try std.testing.expect(toks[10].kind == .char);
    try std.testing.expectEqualStrings("x", toks[10].text);
    try std.testing.expect(toks[11].punct == ';');
    try std.testing.expect(toks[12].kind == .backtick);
    try std.testing.expect(toks[13].kind == .ident);
    try std.testing.expectEqualStrings("A", toks[13].text);
    try std.testing.expect(toks[14].punct == ':');
    try std.testing.expect(toks[15].punct == ':');
    try std.testing.expect(toks[16].kind == .ident);
    try std.testing.expectEqualStrings("B", toks[16].text);
    try std.testing.expect(toks[17].punct == '(');
    try std.testing.expectEqual(@as(i64, 66), toks[18].int);
    try std.testing.expect(toks[19].punct == ',');
    try std.testing.expectEqualStrings("loadFactor", toks[20].text);
    try std.testing.expect(toks[21].punct == '=');
    try std.testing.expectEqual(@as(i64, 66), toks[22].int);
    try std.testing.expect(toks[23].punct == ')');
    try std.testing.expect(toks[24].punct == ';');
}

test "lexer skips BOM" {
    var lx = Lexer.init("\xEF\xBB\xBFabc");
    const t = try lx.next();
    try std.testing.expectEqualStrings("abc", t.text);
}
