//! Token-stream statement parser (runtime-facsimile Stage 5C).
//!
//! Replaces the line-oriented `parseBody`/`parseStmts` that lived in
//! interp.zig: statements are parsed from a `jtok.tokenizeBuffer`
//! token stream — newlines are insignificant, statements are delimited
//! by `;` and by the block keywords (`then`/`do`/`else`/`elseif`/
//! `endif`/`endwhile`/`endforeach`/`endswitch`/`end`/`case`/`default`).
//! Closers are TYPE-CHECKED against the block being closed: a dangling
//! or mismatched `end*`/`else` fails LOUDLY with a line number instead
//! of being silently eaten by the enclosing construct (the bug family
//! the line parser could never fully kill — the elseif-chain
//! else-body archetype fixed in 194efcd was one instance).
//!
//! Zero behaviour change is the contract: every statement form the
//! interpreter executed before parses to the same statement tree —
//! plain statements carry the same token slices, block openers carry
//! `[keyword … then/do]` exactly as evalCond/execForeach/execSwitch
//! expect, and bodies that previously parsed keep parsing. Inputs the
//! old parser silently MISPARSED (mismatched closers, trailing content
//! after the final `end;`) now fail LOUDLY; inputs it failed loudly on
//! keep failing (mid-body `vars`/`constants`, statement-opening
//! non-identifiers). The parser is pure: allocator + token stream, no
//! runtime types, so it stays testable without a database.

const std = @import("std");
const jtok = @import("scm").jtok;

pub const Error = error{
    OutOfMemory,
};

/// Internal failure carrier: parse problems ride `ParsedBody.err` (the
/// interpreter prepends the method name), only OOM unwinds for real.
const Fail = error{
    ParseFail,
    OutOfMemory,
};

pub const SwitchCase = struct {
    /// Label tokens (empty for default), between the keyword and the
    /// top-level `:` on the case's own line.
    label: []const jtok.Tok = &.{},
    /// Statement on the case line itself (`default: return "";`).
    inline_stmt: ?*const Stmt = null,
    body: []Stmt = &.{},
    is_default: bool = false,
};

pub const Stmt = struct {
    /// Raw source text of the statement's first line (error context;
    /// the interpreter reports it as `[at: …]`).
    line: []const u8,
    toks: []const jtok.Tok,
    /// Block children (if/while/begin/foreach bodies).
    children: []Stmt = &.{},
    /// else-branch of an if (elseif chains nest here).
    else_children: []Stmt = &.{},
    kind: Kind = .plain,
    /// switch: case list (label tokens + bodies).
    cases: []SwitchCase = &.{},

    pub const Kind = enum { plain, if_blk, while_blk, group, foreach_blk, switch_blk };
};

pub const LocalDecl = struct {
    name: []const u8,
    type_name: []const u8,
    /// `Binary[8]`-style fixed size (0 = unsized); the base type
    /// drives defaults and creates.
    array_size: u32 = 0,
    const_toks: []const jtok.Tok = &.{},
};

pub const ParsedBody = struct {
    vars: []LocalDecl = &.{},
    consts: []LocalDecl = &.{},
    stmts: []Stmt = &.{},
    err: ?[]const u8 = null,
};

/// Keywords that may terminate a plain statement without a `;` — the
/// closers of every block plus the openers and section markers. A
/// member access (`self.default`) is never a boundary; the scan
/// excludes keywords directly after `.`.
const boundary_keywords = [_][]const u8{
    "endif",     "endwhile", "endforeach", "endswitch", "end",
    "else",      "elseif",   "case",       "default",   "if",
    "while",     "foreach",  "switch",     "begin",     "vars",
    "constants", "epilog",   "prolog",
};

const Closer = enum {
    else_kw,
    elseif_kw,
    endif,
    endwhile,
    endforeach,
    endswitch,
    group_end, // `end` — closes a begin group or the method body
    case_kw,
    default_kw,

    fn classify(text: []const u8) ?Closer {
        const pairs = [_]struct { name: []const u8, closer: Closer }{
            .{ .name = "else", .closer = .else_kw },
            .{ .name = "elseif", .closer = .elseif_kw },
            .{ .name = "endif", .closer = .endif },
            .{ .name = "endwhile", .closer = .endwhile },
            .{ .name = "endforeach", .closer = .endforeach },
            .{ .name = "endswitch", .closer = .endswitch },
            .{ .name = "end", .closer = .group_end },
            .{ .name = "case", .closer = .case_kw },
            .{ .name = "default", .closer = .default_kw },
        };
        for (pairs) |pair| {
            if (std.mem.eql(u8, text, pair.name)) return pair.closer;
        }
        return null;
    }
};

fn isBoundaryKeyword(text: []const u8) bool {
    for (boundary_keywords) |kw| {
        if (std.mem.eql(u8, text, kw)) return true;
    }
    return false;
}

const Parser = struct {
    alloc: std.mem.Allocator,
    toks: []const jtok.Tok,
    /// Trimmed source lines (error context; 1-based like Tok.line).
    lines: [][]const u8,
    pos: usize = 0,
    err: ?[]const u8 = null,
    vars: std.ArrayListUnmanaged(LocalDecl) = .empty,
    consts: std.ArrayListUnmanaged(LocalDecl) = .empty,
    stmts: std.ArrayListUnmanaged(Stmt) = .empty,

    fn failTok(self: *Parser, tok_index: usize, comptime fmt: []const u8, args: anytype) Fail {
        if (self.err == null) {
            const line_no = if (tok_index < self.toks.len) self.toks[tok_index].line else self.lastLine();
            const detail = std.fmt.allocPrint(self.alloc, fmt, args) catch "parse failed";
            self.err = std.fmt.allocPrint(self.alloc, "line {d}: {s}", .{ line_no, detail }) catch "parse failed";
        }
        return Fail.ParseFail;
    }

    fn fail(self: *Parser, comptime fmt: []const u8, args: anytype) Fail {
        return self.failTok(self.pos, fmt, args);
    }

    fn lastLine(self: *Parser) u32 {
        if (self.toks.len == 0) return 1;
        return self.toks[self.toks.len - 1].line;
    }

    fn lineTextAt(self: *Parser, tok_index: usize) []const u8 {
        if (tok_index >= self.toks.len) return "";
        const n = self.toks[tok_index].line;
        if (n == 0 or n > self.lines.len) return "";
        return self.lines[n - 1];
    }

    fn cur(self: *Parser) ?jtok.Tok {
        if (self.pos >= self.toks.len) return null;
        return self.toks[self.pos];
    }

    fn isOp(self: *Parser, index: usize, text: []const u8) bool {
        if (index >= self.toks.len) return false;
        const t = self.toks[index];
        return t.kind == .op and std.mem.eql(u8, t.text, text);
    }

    fn isKw(self: *Parser, index: usize, text: []const u8) bool {
        if (index >= self.toks.len) return false;
        const t = self.toks[index];
        return t.kind == .ident and std.mem.eql(u8, t.text, text);
    }

    /// Consume consecutive `;` terminators (noise after closers).
    fn skipSemis(self: *Parser) void {
        while (self.isOp(self.pos, ";")) self.pos += 1;
    }

    /// True when `toks[index]` is the identifier `kw` in an expression
    /// position (not a member access — the token before it is not `.`).
    fn kwAt(self: *Parser, index: usize, kw: []const u8) bool {
        if (!self.isKw(index, kw)) return false;
        if (index > 0) {
            const prev = self.toks[index - 1];
            if (prev.kind == .op and std.mem.eql(u8, prev.text, ".")) return false;
        }
        return true;
    }

    /// Scan from `from` for a depth-0 identifier `kw` (never after
    /// `.`); returns its index or null at EOF. Parens/brackets/braces
    /// are depth-tracked so `then`/`do` inside call arguments or
    /// strings (str tokens are skipped by kind) never match.
    fn scanUntilKw(self: *Parser, from: usize, kw: []const u8) Fail!?usize {
        var depth: usize = 0;
        var i = from;
        while (i < self.toks.len) : (i += 1) {
            const t = self.toks[i];
            if (t.kind == .op) {
                if (t.text.len == 1) {
                    switch (t.text[0]) {
                        '(', '[', '{' => depth += 1,
                        ')', ']', '}' => {
                            if (depth > 0) depth -= 1;
                        },
                        else => {},
                    }
                }
                continue;
            }
            if (depth == 0 and self.kwAt(i, kw)) return i;
        }
        return null;
    }

    /// Depth-0 `:` (switch-case label separator).
    fn scanColonFrom(self: *Parser, from: usize) ?usize {
        var depth: usize = 0;
        var i = from;
        while (i < self.toks.len) : (i += 1) {
            const t = self.toks[i];
            if (t.kind != .op) continue;
            if (t.text.len == 1) {
                switch (t.text[0]) {
                    '(', '[', '{' => depth += 1,
                    ')', ']', '}' => {
                        if (depth > 0) depth -= 1;
                    },
                    ':' => {
                        if (depth == 0) return i;
                    },
                    else => {},
                }
            }
        }
        return null;
    }

    // ------------------------------------------------------------------
    // Statement list
    // ------------------------------------------------------------------

    fn parseStmts(self: *Parser, closers: []const Closer) Fail![]Stmt {
        var out: std.ArrayListUnmanaged(Stmt) = .empty;
        while (self.pos < self.toks.len) {
            const t = self.toks[self.pos];
            // Empty statement.
            if (t.kind == .op and std.mem.eql(u8, t.text, ";")) {
                self.pos += 1;
                continue;
            }
            if (t.kind == .ident) {
                if (Closer.classify(t.text)) |c| {
                    if (std.mem.indexOfScalar(Closer, closers, c) != null) {
                        // The CALLER consumes its own closer after
                        // validating it — return positioned on it.
                        return out.toOwnedSlice(self.alloc);
                    }
                    return self.failTok(self.pos, "unexpected `{s}` — closer does not match an open block", .{t.text});
                }
                if (self.isKw(self.pos, "if")) {
                    try out.append(self.alloc, try self.parseIf());
                    continue;
                }
                if (self.isKw(self.pos, "while")) {
                    try out.append(self.alloc, try self.parseWhile());
                    continue;
                }
                if (self.isKw(self.pos, "foreach")) {
                    try out.append(self.alloc, try self.parseForeach());
                    continue;
                }
                if (self.isKw(self.pos, "switch")) {
                    try out.append(self.alloc, try self.parseSwitch());
                    continue;
                }
                if (self.isKw(self.pos, "begin")) {
                    try out.append(self.alloc, try self.parseGroup());
                    continue;
                }
                if (self.isKw(self.pos, "epilog") or self.isKw(self.pos, "prolog")) {
                    // Section marker inside a body: the marker alone is
                    // a no-op statement (execStmt skips it); the
                    // statements after it parse normally.
                    try out.append(self.alloc, .{
                        .line = self.lineTextAt(self.pos),
                        .toks = self.toks[self.pos .. self.pos + 1],
                    });
                    self.pos += 1;
                    self.skipSemis();
                    continue;
                }
                if (self.isKw(self.pos, "vars") or self.isKw(self.pos, "constants")) {
                    // Mid-body declaration section: JADE hoists
                    // declarations method-wide — parse them into the
                    // body's vars/consts. Lenient: statements resume
                    // as soon as the entry shape stops matching.
                    const is_vars = self.isKw(self.pos, "vars");
                    self.pos += 1;
                    if (is_vars) {
                        try self.parseVarEntries(false);
                    } else {
                        try self.parseConstEntries(false);
                    }
                    continue;
                }
            }
            try out.append(self.alloc, try self.parsePlain());
        }
        return out.toOwnedSlice(self.alloc);
    }

    /// Plain statement: tokens up to a depth-0 `;` (consumed), or up
    /// to a boundary keyword / stray closer (left for the dispatcher),
    /// or EOF. The first token is always consumed so the scan makes
    /// progress on malformed input (e.g. a stray `)` — execStmt fails
    /// loud on it exactly as the line parser did).
    fn parsePlain(self: *Parser) Fail!Stmt {
        const start = self.pos;
        self.pos += 1;
        var depth: usize = 0;
        if (self.toks[start].kind == .op and self.toks[start].text.len == 1) {
            switch (self.toks[start].text[0]) {
                '(', '[', '{' => depth = 1,
                else => {},
            }
        }
        while (self.pos < self.toks.len) {
            const t = self.toks[self.pos];
            if (t.kind == .op) {
                if (t.text.len == 1) {
                    switch (t.text[0]) {
                        '(', '[', '{' => depth += 1,
                        ')', ']', '}' => {
                            if (depth == 0) break; // belongs to an enclosing structure; leave it
                            depth -= 1;
                        },
                        ';' => {
                            if (depth == 0) {
                                self.pos += 1;
                                break;
                            }
                        },
                        else => {},
                    }
                }
                self.pos += 1;
                continue;
            }
            if (t.kind == .ident and depth == 0) {
                // A keyword directly after `.` is a member name, never
                // a boundary.
                const after_dot = self.pos > 0 and
                    self.toks[self.pos - 1].kind == .op and
                    std.mem.eql(u8, self.toks[self.pos - 1].text, ".");
                if (!after_dot and isBoundaryKeyword(t.text)) break;
            }
            self.pos += 1;
        }
        return .{ .line = self.lineTextAt(start), .toks = self.toks[start..self.pos] };
    }

    // ------------------------------------------------------------------
    // Block statements
    // ------------------------------------------------------------------

    const if_body_closers = [_]Closer{ .else_kw, .elseif_kw, .endif };
    const else_body_closers = [_]Closer{.endif};
    const case_body_closers = [_]Closer{ .case_kw, .default_kw, .endswitch };

    fn parseIf(self: *Parser) Fail!Stmt {
        const start = self.pos; // at `if`
        const then_i = (try self.scanUntilKw(start + 1, "then")) orelse
            return self.fail("if without `then`", .{});
        var node = Stmt{
            .line = self.lineTextAt(start),
            .toks = self.toks[start .. then_i + 1],
            .kind = .if_blk,
        };
        self.pos = then_i + 1;
        node.children = try self.parseStmts(&if_body_closers);

        // else / elseif chain: elseif becomes a nested if node; `else`
        // attaches to the LAST chain node. Every closer is validated —
        // nothing is blindly consumed.
        var link: *Stmt = &node;
        while (true) {
            const t = self.cur() orelse return self.fail("if without `endif`", .{});
            if (self.isKw(self.pos, "else")) {
                self.pos += 1;
                link.else_children = try self.parseStmts(&else_body_closers);
                if (!self.isKw(self.pos, "endif")) {
                    return self.fail("expected `endif` after `else` body", .{});
                }
                self.pos += 1;
                self.skipSemis();
                break;
            }
            if (self.isKw(self.pos, "elseif")) {
                self.pos += 1;
                const e_start = self.pos;
                const then2 = (try self.scanUntilKw(e_start, "then")) orelse
                    return self.fail("elseif without `then`", .{});
                var nested = try self.chainNode(e_start, then2);
                self.pos = then2 + 1;
                nested.children = try self.parseStmts(&if_body_closers);
                const one = try self.alloc.alloc(Stmt, 1);
                one[0] = nested;
                link.else_children = one;
                link = &link.else_children[0];
                continue;
            }
            if (self.isKw(self.pos, "endif")) {
                self.pos += 1;
                self.skipSemis();
                break;
            }
            return self.fail("expected `else`/`elseif`/`endif`, got `{s}`", .{t.text});
        }
        return node;
    }

    /// An elseif chain node carries the same token layout as a plain
    /// `if` opener (`if <cond> then` — evalCond skips toks[0]); the
    /// leading token is synthesised so no line-joining is needed.
    fn chainNode(self: *Parser, cond_start: usize, then_i: usize) Fail!Stmt {
        const cond = self.toks[cond_start..then_i];
        var toks = try self.alloc.alloc(jtok.Tok, cond.len + 2);
        toks[0] = .{ .kind = .ident, .text = "if", .line = self.toks[cond_start].line };
        @memcpy(toks[1 .. 1 + cond.len], cond);
        toks[toks.len - 1] = self.toks[then_i];
        return .{
            .line = self.lineTextAt(cond_start),
            .toks = toks,
            .kind = .if_blk,
        };
    }

    fn parseWhile(self: *Parser) Fail!Stmt {
        const start = self.pos; // at `while`
        const do_i = (try self.scanUntilKw(start + 1, "do")) orelse
            return self.fail("while without `do`", .{});
        var node = Stmt{
            .line = self.lineTextAt(start),
            .toks = self.toks[start .. do_i + 1],
            .kind = .while_blk,
        };
        self.pos = do_i + 1;
        node.children = try self.parseStmts(&[_]Closer{.endwhile});
        if (!self.isKw(self.pos, "endwhile")) {
            return self.fail("while without `endwhile`", .{});
        }
        self.pos += 1;
        self.skipSemis();
        return node;
    }

    fn parseForeach(self: *Parser) Fail!Stmt {
        const start = self.pos; // at `foreach`
        const do_i = (try self.scanUntilKw(start + 1, "do")) orelse
            return self.fail("foreach without `do`", .{});
        var node = Stmt{
            .line = self.lineTextAt(start),
            .toks = self.toks[start .. do_i + 1],
            .kind = .foreach_blk,
        };
        self.pos = do_i + 1;
        node.children = try self.parseStmts(&[_]Closer{.endforeach});
        if (!self.isKw(self.pos, "endforeach")) {
            return self.fail("foreach without `endforeach`", .{});
        }
        self.pos += 1;
        self.skipSemis();
        return node;
    }

    fn parseGroup(self: *Parser) Fail!Stmt {
        const start = self.pos; // at `begin`
        var node = Stmt{
            .line = self.lineTextAt(start),
            .toks = self.toks[start .. start + 1],
            .kind = .group,
        };
        self.pos += 1;
        node.children = try self.parseStmts(&[_]Closer{.group_end});
        if (!self.isKw(self.pos, "end")) {
            return self.fail("begin without `end`", .{});
        }
        self.pos += 1;
        self.skipSemis();
        return node;
    }

    fn parseSwitch(self: *Parser) Fail!Stmt {
        const start = self.pos; // at `switch`
        const do_i = (try self.scanUntilKw(start + 1, "do")) orelse
            return self.fail("switch without `do`", .{});
        var node = Stmt{
            .line = self.lineTextAt(start),
            .toks = self.toks[start .. do_i + 1],
            .kind = .switch_blk,
        };
        self.pos = do_i + 1;
        var cases: std.ArrayListUnmanaged(SwitchCase) = .empty;
        while (true) {
            const t = self.cur() orelse return self.fail("switch without `endswitch`", .{});
            if (self.isKw(self.pos, "endswitch")) {
                self.pos += 1;
                self.skipSemis();
                break;
            }
            const is_case = self.isKw(self.pos, "case");
            const is_default = self.isKw(self.pos, "default");
            if (!is_case and !is_default) {
                return self.fail("expected `case`/`default`/`endswitch`, got `{s}`", .{t.text});
            }
            const kw_line = t.line;
            const label_start = self.pos + 1;
            // Label tokens end at a top-level `:` ON THE CASE'S OWN
            // LINE (the old line parser's exact rule); everything
            // after it on that line is an inline statement.
            var colon: ?usize = null;
            var line_end = self.toks.len;
            for (label_start..self.toks.len) |i| {
                if (self.toks[i].line != kw_line) {
                    line_end = i;
                    break;
                }
                if (self.toks[i].kind == .op and std.mem.eql(u8, self.toks[i].text, ":")) colon = i;
            }
            var sc = SwitchCase{ .is_default = is_default };
            if (colon) |ci| {
                sc.label = self.toks[label_start..ci];
                if (ci + 1 < line_end) {
                    const ist = try self.alloc.create(Stmt);
                    ist.* = .{
                        .line = self.lineTextAt(ci + 1),
                        .toks = self.toks[ci + 1 .. line_end],
                    };
                    sc.inline_stmt = ist;
                }
                self.pos = line_end;
            } else {
                sc.label = self.toks[label_start..line_end];
                self.pos = line_end;
            }
            sc.body = try self.parseStmts(&case_body_closers);
            try cases.append(self.alloc, sc);
        }
        node.cases = try cases.toOwnedSlice(self.alloc);
        return node;
    }

    // ------------------------------------------------------------------
    // Body skeleton: signature / epilog / constants / vars / begin … end
    // ------------------------------------------------------------------

    /// vars-section entries: `name : Type;`, comma-separated names
    /// (`a, b : String;`), sized types (`buf : Binary[8];`). Strict
    /// (header): malformed entries fail loud. Lenient (mid-body):
    /// stop at the first shape that is not a declaration — statements
    /// resume right after the section.
    fn parseVarEntries(self: *Parser, strict: bool) Fail!void {
        while (self.cur()) |n| {
            if (n.kind != .ident or self.isKw(self.pos, "begin")) break;
            if (!strict) {
                const decl_shape = self.pos + 1 < self.toks.len and
                    (self.isOp(self.pos + 1, ",") or self.isOp(self.pos + 1, ":"));
                if (!decl_shape) break;
            }
            var names: std.ArrayListUnmanaged([]const u8) = .empty;
            self.pos += 1;
            try names.append(self.alloc, n.text);
            while (self.isOp(self.pos, ",")) {
                self.pos += 1;
                const nn = self.cur() orelse
                    return self.fail("dangling `,` in vars entry `{s}`", .{n.text});
                if (nn.kind != .ident)
                    return self.fail("expected name after `,` in vars entry `{s}`", .{n.text});
                try names.append(self.alloc, nn.text);
                self.pos += 1;
            }
            if (!self.isOp(self.pos, ":"))
                return self.fail("expected `:` in vars entry `{s}`", .{n.text});
            self.pos += 1;
            const ty = self.cur() orelse
                return self.fail("expected type in vars entry `{s}`", .{n.text});
            if (ty.kind != .ident)
                return self.fail("expected type name in vars entry `{s}`", .{n.text});
            self.pos += 1;
            var array_size: u32 = 0;
            if (self.isOp(self.pos, "[")) {
                self.pos += 1;
                const sz = self.cur() orelse
                    return self.fail("unclosed `[` in vars entry `{s}`", .{n.text});
                if (sz.kind == .int) {
                    array_size = std.fmt.parseInt(u32, sz.text, 10) catch
                        return self.fail("bad size `{s}`", .{sz.text});
                    self.pos += 1;
                } else if (sz.kind == .ident) {
                    // Symbolic sizes (`Decimal[DecimalPrecision,
                    // DecimalScaleFactor]` — schema constants).
                    self.pos += 1;
                } else return self.fail("expected size in `{s}[…]`", .{ty.text});
                // Optional second dimension (decimal scale).
                if (self.isOp(self.pos, ",")) {
                    self.pos += 1;
                    const d2 = self.cur() orelse
                        return self.fail("unclosed `[` in vars entry `{s}`", .{n.text});
                    if (d2.kind != .int and d2.kind != .ident)
                        return self.fail("expected scale in `{s}[…]`", .{ty.text});
                    self.pos += 1;
                }
                if (!self.isOp(self.pos, "]"))
                    return self.fail("expected `]` in vars entry `{s}`", .{n.text});
                self.pos += 1;
            }
            if (!self.isOp(self.pos, ";") and !self.isKw(self.pos, "vars") and !self.isKw(self.pos, "begin"))
                return self.fail("expected `;` after vars entry `{s}`", .{n.text});
            if (self.isOp(self.pos, ";")) self.pos += 1;
            for (names.items) |nm| {
                try self.vars.append(self.alloc, .{ .name = nm, .type_name = ty.text, .array_size = array_size });
            }
        }
    }

    /// constants-section entries: `Name [: Type] = value;`. Strict
    /// (header): malformed entries fail loud. Lenient (mid-body):
    /// stop at the first shape that is not a declaration.
    fn parseConstEntries(self: *Parser, strict: bool) Fail!void {
        while (self.pos < self.toks.len) {
            const t = self.toks[self.pos];
            if (t.kind != .ident) break;
            if (self.isKw(self.pos, "vars") or self.isKw(self.pos, "begin")) break;
            if (!strict) {
                const decl_shape = self.pos + 1 < self.toks.len and
                    (self.isOp(self.pos + 1, ":") or self.isOp(self.pos + 1, "="));
                if (!decl_shape) break;
            }
            const name = t.text;
            self.pos += 1;
            var type_name: []const u8 = "";
            if (self.isOp(self.pos, ":")) {
                self.pos += 1;
                if (self.cur()) |ty| {
                    if (ty.kind != .ident) return self.fail("expected constant type after `:`", .{});
                    type_name = ty.text;
                    self.pos += 1;
                }
            }
            if (!self.isOp(self.pos, "=")) {
                return self.fail("expected `=` in constants entry `{s}`", .{name});
            }
            self.pos += 1;
            const vstart = self.pos;
            var vend: usize = self.toks.len;
            var depth: usize = 0;
            var closed = false;
            var i = vstart;
            while (i < self.toks.len) : (i += 1) {
                const vt = self.toks[i];
                if (vt.kind == .op and vt.text.len == 1) {
                    switch (vt.text[0]) {
                        '(', '[', '{' => depth += 1,
                        ')', ']', '}' => {
                            if (depth > 0) depth -= 1;
                        },
                        ';' => {
                            if (depth == 0) {
                                vend = i;
                                self.pos = i + 1;
                                closed = true;
                                break;
                            }
                        },
                        else => {},
                    }
                    continue;
                }
                if (vt.kind == .ident and depth == 0 and
                    (self.isKw(i, "vars") or self.isKw(i, "begin")))
                {
                    // Missing `;` before the next section: stop
                    // without consuming (the section parsers take
                    // over from here).
                    vend = i;
                    self.pos = i;
                    closed = true;
                    break;
                }
            }
            if (!closed) return self.fail("unterminated constants value for `{s}`", .{name});
            try self.consts.append(self.alloc, .{
                .name = name,
                .type_name = type_name,
                .const_toks = self.toks[vstart..vend],
            });
        }
    }

    fn parse(self: *Parser) Fail!void {
        // Signature: everything before the first section marker. The
        // marker must sit at a statement boundary (start of body or
        // right after a depth-0 `;`) so parameter lists that span
        // lines — or contain names like `vars` — never match.
        if (!try self.skipToSection(&[_][]const u8{ "epilog", "constants", "vars", "begin" })) {
            return self.fail("expected `begin`", .{});
        }
        if (self.isKw(self.pos, "epilog")) {
            self.pos += 1;
            // Epilog content is skipped, exactly as the line parser
            // skipped it: statements there never executed.
            if (!try self.skipToSection(&[_][]const u8{ "constants", "vars", "begin" })) {
                return self.fail("expected `begin` after `epilog`", .{});
            }
        }
        // Local constants: `Name [: Type] = value;` entries.
        if (self.isKw(self.pos, "constants")) {
            self.pos += 1;
            try self.parseConstEntries(true);
        }
        // Locals: `name : Type;`, comma-separated names
        // (`a, b : String;`), and sized types (`buf : Binary[8];`).
        if (self.isKw(self.pos, "vars")) {
            self.pos += 1;
            try self.parseVarEntries(true);
        }
        if (!self.isKw(self.pos, "begin")) {
            return self.fail("expected `begin`", .{});
        }
        self.pos += 1;
        // Statements; the final `end`/`end;` at depth 0 closes the
        // METHOD (a `begin`-group inside consumes its own `end`).
        const stmts = try self.parseStmts(&[_]Closer{.group_end});
        try self.stmts.appendSlice(self.alloc, stmts);
        if (self.isKw(self.pos, "end")) {
            self.pos += 1;
            self.skipSemis();
        }
        // Tolerated like the line parser: a body whose final `end;`
        // was already stripped ends at EOF here. Content AFTER the
        // method closer, however, used to be silently dropped — now
        // it fails loud.
        if (self.pos < self.toks.len) {
            return self.fail("statement after the method's final `end`", .{});
        }
    }

    /// Advance over tokens until a SECTION MARKER identifier sits at a
    /// statement boundary (body start or right after a depth-0 `;`).
    /// Returns false at EOF without a match.
    fn skipToSection(self: *Parser, markers: []const []const u8) Fail!bool {
        var depth: usize = 0;
        var at_boundary = true;
        var i = self.pos;
        while (i < self.toks.len) : (i += 1) {
            const t = self.toks[i];
            if (t.kind == .op) {
                if (t.text.len == 1) {
                    switch (t.text[0]) {
                        '(', '[', '{' => depth += 1,
                        ')', ']', '}' => {
                            if (depth > 0) depth -= 1;
                        },
                        ';' => {
                            if (depth == 0) at_boundary = true;
                        },
                        else => {},
                    }
                }
                continue;
            }
            if (t.kind == .ident and depth == 0 and at_boundary) {
                for (markers) |m| {
                    if (std.mem.eql(u8, t.text, m)) {
                        self.pos = i;
                        return true;
                    }
                }
            }
            at_boundary = false;
        }
        self.pos = self.toks.len;
        return false;
    }
};

/// Parse a method body into vars/constants/statements. Structural
/// problems land in `ParsedBody.err` (with `line N:` context) rather
/// than unwinding — the interpreter reports them via its own failure
/// path; only allocation failure unwinds.
pub fn parseBody(alloc: std.mem.Allocator, body: []const u8) Error!ParsedBody {
    const toks = try jtok.tokenizeBuffer(alloc, body);
    var p = Parser{ .alloc = alloc, .toks = toks, .lines = try splitLines(alloc, body) };
    if (p.parse()) |_| {} else |_| {}
    return .{
        .vars = try p.vars.toOwnedSlice(alloc),
        .consts = try p.consts.toOwnedSlice(alloc),
        .stmts = try p.stmts.toOwnedSlice(alloc),
        .err = p.err,
    };
}

fn splitLines(alloc: std.mem.Allocator, body: []const u8) Error![][]const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    var lit = std.mem.splitScalar(u8, body, '\n');
    while (lit.next()) |raw| {
        try out.append(alloc, std.mem.trim(u8, raw, " \t\r"));
    }
    return out.toOwnedSlice(alloc);
}
