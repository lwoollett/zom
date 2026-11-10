//! .scm parser (plan S1): recursive descent over the corpus grammar,
//! producing the IR directly. Fails LOUD on any construct outside the
//! measured surface — unknown sections, modifiers, or statement shapes
//! are parse errors with file line numbers, never silent skips.
//!
//! Two modes: schema sections parse from tokens; typeSources method
//! bodies are scanned at character level (balanced braces, string- and
//! char-aware) because JADE source is a full expression language that
//! the token grammar must not try to own.

const std = @import("std");
const lex = @import("lex.zig");
const ir = @import("ir.zig");

pub const Error = error{
    UnexpectedToken,
    UnterminatedString,
    UnexpectedChar,
    OutOfMemory,
};

/// Human-readable detail for the most recent parse failure (set by
/// fail/failAt; borrowed from the caller's arena).
pub var last_error: []const u8 = "parse failed (no detail)";

const Token = lex.Token;

pub const Parser = struct {
    alloc: std.mem.Allocator,
    src_name: []const u8,
    lx: lex.Lexer,
    tok: Token,
    err_msg: []const u8 = "",

    fn fail(self: *Parser, comptime fmt: []const u8, args: anytype) Error {
        self.err_msg = std.fmt.allocPrint(self.alloc, "{s}:{d}: " ++ fmt, .{ self.src_name, self.tok.line } ++ args) catch "out of memory formatting error";
        last_error = self.err_msg;
        return Error.UnexpectedToken;
    }

    fn failAt(self: *Parser, line: u32, comptime fmt: []const u8, args: anytype) Error {
        self.err_msg = std.fmt.allocPrint(self.alloc, "{s}:{d}: " ++ fmt, .{ self.src_name, line } ++ args) catch "out of memory formatting error";
        last_error = self.err_msg;
        return Error.UnexpectedToken;
    }

    fn advance(self: *Parser) Error!void {
        self.tok = self.lx.next() catch |e| switch (e) {
            error.UnexpectedChar => {
                self.err_msg = std.fmt.allocPrint(self.alloc, "{s}:{d}: unexpected character", .{ self.src_name, self.lx.line }) catch "oom";
                return Error.UnexpectedChar;
            },
            error.UnterminatedString => {
                self.err_msg = std.fmt.allocPrint(self.alloc, "{s}:{d}: unterminated string literal", .{ self.src_name, self.lx.line }) catch "oom";
                return Error.UnterminatedString;
            },
        };
    }

    fn isPunct(self: *const Parser, c: u8) bool {
        return self.tok.kind == .punct and self.tok.punct == c;
    }

    fn isIdent(self: *const Parser, name: []const u8) bool {
        return self.tok.kind == .ident and std.mem.eql(u8, self.tok.text, name);
    }

    fn expectPunct(self: *Parser, c: u8) Error!void {
        if (!self.isPunct(c)) return self.fail("expected '{c}', got {s}", .{ c, tokDesc(self.tok) });
        try self.advance();
    }

    fn expectIdent(self: *Parser) Error!Token {
        if (self.tok.kind != .ident) return self.fail("expected identifier, got {s}", .{tokDesc(self.tok)});
        const t = self.tok;
        try self.advance();
        return t;
    }

    fn expectString(self: *Parser) Error![]const u8 {
        if (self.tok.kind != .string) return self.fail("expected string literal, got {s}", .{tokDesc(self.tok)});
        const s = self.tok.text;
        try self.advance();
        return s;
    }

    fn expectNumber(self: *Parser) Error!i64 {
        if (self.tok.kind != .number) return self.fail("expected number, got {s}", .{tokDesc(self.tok)});
        const v = self.tok.int;
        try self.advance();
        return v;
    }

    /// Skip tokens until a `;` at the same nesting depth (noise lines
    /// like setModifiedTimeStamp).
    fn skipToSemi(self: *Parser) Error!void {
        var depth: usize = 0;
        while (true) {
            if (self.tok.kind == .punct) {
                if (self.tok.punct == '(' or self.tok.punct == '[' or self.tok.punct == '{') depth += 1;
                if (self.tok.punct == ')' or self.tok.punct == ']' or self.tok.punct == '}') {
                    if (depth == 0) return; // caller handles the closer
                    depth -= 1;
                }
                if (self.tok.punct == ';' and depth == 0) {
                    try self.advance();
                    return;
                }
            }
            try self.advance();
        }
    }

    /// Skip a balanced `( ... )` group; the opening `(` is current.
    fn skipBalancedParens(self: *Parser) Error!void {
        try self.expectPunct('(');
        var depth: usize = 1;
        while (depth > 0) {
            if (self.tok.kind != .punct) {
                try self.advance();
                continue;
            }
            switch (self.tok.punct) {
                '(' => depth += 1,
                ')' => depth -= 1,
                else => {},
            }
            try self.advance();
        }
    }

    /// Skip `setModifiedTimeStamp …;` noise statements wherever they
    /// appear (JVSummit litters them at every nesting level).
    fn skipNoise(self: *Parser) Error!void {
        while (self.isIdent("setModifiedTimeStamp")) {
            try self.skipToSemi();
        }
    }

    /// True at the end of a class-block subsection: the closing `)` of
    /// the class block or the next subsection keyword. documentationText
    /// is a keyword; bare backtick docs are handled in-loop.
    fn atSubsectionEnd(self: *const Parser) bool {
        if (self.isPunct(')')) return true;
        if (self.tok.kind == .ident and isSubsectionKeyword(self.tok.text)) return true;
        return false;
    }

    // --- character-level primitives (typeSources mode) -------------

    fn skipWsChars(self: *Parser) void {
        while (self.lx.pos < self.lx.src.len) {
            const c = self.lx.src[self.lx.pos];
            if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
                if (c == '\n') self.lx.line += 1;
                self.lx.pos += 1;
            } else break;
        }
    }

    fn peekChar(self: *Parser) ?u8 {
        if (self.lx.pos >= self.lx.src.len) return null;
        return self.lx.src[self.lx.pos];
    }

    /// Read an identifier at the current character position (borrows src).
    fn readIdentChars(self: *Parser) Error![]const u8 {
        self.skipWsChars();
        const start = self.lx.pos;
        while (self.lx.pos < self.lx.src.len) {
            const c = self.lx.src[self.lx.pos];
            if (std.ascii.isAlphanumeric(c) or c == '_') {
                self.lx.pos += 1;
            } else break;
        }
        if (self.lx.pos == start) return self.fail("expected identifier in typeSources", .{});
        return self.lx.src[start..self.lx.pos];
    }

    /// Read a method body `{ ... }` (string/char aware, brace depth
    /// tracked). Returns the verbatim body and positions past `}`.
    fn readBody(self: *Parser) Error![]const u8 {
        self.skipWsChars();
        if (self.peekChar() != '{') return self.fail("expected '{{' opening a method source", .{});
        self.lx.pos += 1;
        const start = self.lx.pos;
        var depth: usize = 1;
        while (self.lx.pos < self.lx.src.len) {
            const c = self.lx.src[self.lx.pos];
            if (c == '\n') self.lx.line += 1;
            if (c == '/' and self.lx.pos + 1 < self.lx.src.len and self.lx.src[self.lx.pos + 1] == '/') {
                // Line comment — may contain quotes and apostrophes that
                // must not open string/char literals.
                while (self.lx.pos < self.lx.src.len and self.lx.src[self.lx.pos] != '\n') {
                    self.lx.pos += 1;
                }
                continue;
            }
            if (c == '"') {
                self.lx.pos += 1;
                while (self.lx.pos < self.lx.src.len and self.lx.src[self.lx.pos] != '"') {
                    if (self.lx.src[self.lx.pos] == '\n') self.lx.line += 1;
                    self.lx.pos += 1;
                }
                if (self.lx.pos >= self.lx.src.len) return self.fail("unterminated string in method source", .{});
            } else if (c == '\'') {
                self.lx.pos += 1;
                while (self.lx.pos < self.lx.src.len and self.lx.src[self.lx.pos] != '\'') self.lx.pos += 1;
                if (self.lx.pos >= self.lx.src.len) return self.fail("unterminated char literal in method source", .{});
            } else if (c == '{') {
                depth += 1;
            } else if (c == '}') {
                depth -= 1;
                if (depth == 0) {
                    const body = self.lx.src[start..self.lx.pos];
                    self.lx.pos += 1;
                    return body;
                }
            }
            self.lx.pos += 1;
        }
        return self.fail("unterminated method source body", .{});
    }
};

fn tokDesc(t: Token) []const u8 {
    return switch (t.kind) {
        .ident => t.text,
        .string => "<string>",
        .char => "<char>",
        .backtick => "<doc>",
        .number => "<number>",
        .punct => &[_]u8{t.punct},
    };
}

pub const ParseResult = struct {
    schema: ir.Schema,
    err_msg: []const u8 = "",
};

pub fn parse(alloc: std.mem.Allocator, src_name: []const u8, src: []const u8) Error!ir.Schema {
    var p = Parser{
        .alloc = alloc,
        .src_name = src_name,
        .lx = lex.Lexer.init(src),
        .tok = undefined,
    };
    var s = ir.Schema{};
    try p.advance();

    // jadeVersionNumber "25.0.01";
    if (p.isIdent("jadeVersionNumber")) {
        try p.advance();
        s.jade_version = try p.expectString();
        try p.expectPunct(';');
    } else {
        return p.fail("expected 'jadeVersionNumber' header, got {s}", .{tokDesc(p.tok)});
    }

    // schemaDefinition \n Name subschemaOf Parent completeDefinition;
    if (!p.isIdent("schemaDefinition")) return p.fail("expected 'schemaDefinition', got {s}", .{tokDesc(p.tok)});
    try p.advance();
    s.name = (try p.expectIdent()).text;
    if (p.isIdent("subschemaOf")) {
        try p.advance();
        s.parent_schema = (try p.expectIdent()).text;
    }
    if (p.isIdent("completeDefinition")) try p.advance();
    try p.expectPunct(';');

    var classes: std.ArrayListUnmanaged(ir.Class) = .empty;
    var by_name: std.StringHashMapUnmanaged(usize) = .empty;
    var inverses: std.ArrayListUnmanaged(ir.Inverse) = .empty;
    var imports: std.ArrayListUnmanaged([]const u8) = .empty;
    var interfaces: std.ArrayListUnmanaged(ir.Interface) = .empty;
    var routes: std.ArrayListUnmanaged(ir.Route) = .empty;
    var templates: std.ArrayListUnmanaged(ir.Template) = .empty;
    var stylesheets: std.ArrayListUnmanaged(ir.Stylesheet) = .empty;
    var vdirs: std.ArrayListUnmanaged(ir.VirtualDir) = .empty;
    var sources: std.ArrayListUnmanaged(ir.Source) = .empty;

    while (true) {
        try p.skipNoise();
        if (p.tok.kind != .ident) return p.fail("expected section keyword, got {s}", .{tokDesc(p.tok)});
        const sec = p.tok.text;
        try p.advance();

        if (std.mem.eql(u8, sec, "typeSources")) {
            try parseTypeSources(&p, alloc, &classes, &by_name, &routes, &templates, &stylesheets, &vdirs, &sources);
            break; // typeSources is the last section in every corpus file
        }

        if (std.mem.eql(u8, sec, "importedPackageDefinitions")) {
            try parseImports(&p, alloc, &imports);
        } else if (std.mem.eql(u8, sec, "localeDefinitions")) {
            _ = try p.expectNumber();
            s.locale = try p.expectString();
            _ = try p.expectIdent(); // schemaDefaultLocale
            try p.expectPunct(';');
        } else if (std.mem.eql(u8, sec, "translatableStringDefinitions")) {
            _ = try p.expectNumber();
            _ = try p.expectString();
            try p.skipBalancedParens();
        } else if (std.mem.eql(u8, sec, "constantDefinitions")) {
            // Schema-level constants in categoryDefinition groups (the
            // JadeStudio TAF exception/keycode tables).
            var consts: std.ArrayListUnmanaged(ir.Const) = .empty;
            while (true) {
                try p.skipNoise();
                if (p.tok.kind != .ident or isSectionKeyword(p.tok.text)) break;
                if (p.isIdent("categoryDefinition")) {
                    try p.advance();
                    _ = try p.expectIdent();
                    continue;
                }
                try parseOneConst(&p, alloc, &consts);
            }
            s.consts = try consts.toOwnedSlice(alloc);
        } else if (std.mem.eql(u8, sec, "typeHeaders")) {
            try parseTypeHeaders(&p, alloc, &classes, &by_name);
        } else if (std.mem.eql(u8, sec, "interfaceDefs")) {
            try parseInterfaceDefs(&p, &interfaces);
        } else if (std.mem.eql(u8, sec, "membershipDefinitions")) {
            try parseMemberships(&p, alloc, &classes, &by_name);
        } else if (std.mem.eql(u8, sec, "typeDefinitions")) {
            try parseTypeDefinitions(&p, alloc, &classes, &by_name);
        } else if (std.mem.eql(u8, sec, "memberKeyDefinitions")) {
            try parseMemberKeys(&p, alloc, &classes, &by_name);
        } else if (std.mem.eql(u8, sec, "inverseDefinitions")) {
            try parseInverses(&p, &inverses);
        } else if (std.mem.eql(u8, sec, "databaseDefinitions")) {
            // Storage layout — ignored by design (plan S1). The block is
            // a `Name ( ... )` group.
            _ = try p.expectIdent();
            try p.skipBalancedParens();
        } else {
            return p.failAt(p.tok.line, "unknown top-level section '{s}'", .{sec});
        }
    }

    s.imports = try imports.toOwnedSlice(alloc);
    s.interfaces = try interfaces.toOwnedSlice(alloc);
    s.classes = try classes.toOwnedSlice(alloc);
    s.inverses = try inverses.toOwnedSlice(alloc);
    s.routes = try routes.toOwnedSlice(alloc);
    s.templates = try templates.toOwnedSlice(alloc);
    s.stylesheets = try stylesheets.toOwnedSlice(alloc);
    s.virtual_dirs = try vdirs.toOwnedSlice(alloc);
    s.sources = try sources.toOwnedSlice(alloc);
    return s;
}

fn classAt(classes: *std.ArrayListUnmanaged(ir.Class), by_name: *std.StringHashMapUnmanaged(usize), alloc: std.mem.Allocator, name: []const u8) Error!*ir.Class {
    if (by_name.get(name)) |i| return &classes.items[i];
    // Not a fail: referenced-but-unlisted classes shouldn't exist in the
    // corpus, but resolve lazily so forward refs never crash.
    try classes.append(alloc, .{ .name = name });
    try by_name.put(alloc, name, classes.items.len - 1);
    return &classes.items[classes.items.len - 1];
}

fn parseTypeHeaders(p: *Parser, alloc: std.mem.Allocator, classes: *std.ArrayListUnmanaged(ir.Class), by_name: *std.StringHashMapUnmanaged(usize)) Error!void {
    while (p.tok.kind == .ident and !isSectionKeyword(p.tok.text)) {
        try p.skipNoise();
        if (p.isPunct(';')) try p.advance();
        if (isSectionKeyword(p.tok.text)) break;
        if (p.tok.kind != .ident) break;
        var c = ir.Class{ .name = (try p.expectIdent()).text };
        if (p.isIdent("subclassOf")) {
            try p.advance();
            c.parent = (try p.expectIdent()).text;
        } else {
            return p.fail("typeHeaders entry '{s}' missing subclassOf", .{c.name});
        }
        // modifiers: transient, ..., duplicatesAllowed, loadFactor = N, abstract
        while (!p.isPunct(';')) {
            const mod = (try p.expectIdent()).text;
            if (std.mem.eql(u8, mod, "loadFactor")) {
                try p.expectPunct('=');
                c.load_factor = @intCast(try p.expectNumber());
            } else if (std.mem.eql(u8, mod, "transient")) {
                c.transient = true;
            } else if (std.mem.eql(u8, mod, "abstract")) {
                c.abstract = true;
            } else if (std.mem.eql(u8, mod, "duplicatesAllowed")) {
                c.duplicates_allowed = true;
            } else if (std.mem.eql(u8, mod, "final") or
                std.mem.eql(u8, mod, "persistentAllowed") or std.mem.eql(u8, mod, "persistent"))
            {
                // finality/persistence flags: no mapping effect (final →
                // documented engine convention)
            } else if (std.mem.eql(u8, mod, "sharedTransientAllowed") or
                std.mem.eql(u8, mod, "transientAllowed") or
                std.mem.eql(u8, mod, "subclassSharedTransientAllowed") or
                std.mem.eql(u8, mod, "subclassTransientAllowed"))
            {
                // transient-family flags; the base `transient` flag is
                // what the mapping layer reads.
            } else {
                return p.fail("unknown typeHeaders modifier '{s}' on '{s}'", .{ mod, c.name });
            }
            if (p.isPunct(',')) try p.advance();
        }
        try p.expectPunct(';');
        try classes.append(alloc, c);
        try by_name.put(alloc, c.name, classes.items.len - 1);
    }
}

fn isSectionKeyword(name: []const u8) bool {
    const keywords = [_][]const u8{
        "importedPackageDefinitions", "localeDefinitions",    "translatableStringDefinitions",
        "typeHeaders",                "interfaceDefs",        "membershipDefinitions",
        "typeDefinitions",            "memberKeyDefinitions", "inverseDefinitions",
        "databaseDefinitions",        "typeSources",
    };
    for (keywords) |k| {
        if (std.mem.eql(u8, name, k)) return true;
    }
    return false;
}

fn parseImports(p: *Parser, alloc: std.mem.Allocator, imports: *std.ArrayListUnmanaged([]const u8)) Error!void {
    while (p.tok.kind == .ident and !isSectionKeyword(p.tok.text)) {
        try p.skipNoise();
        if (isSectionKeyword(p.tok.text) or p.tok.kind != .ident) break;
        // PackageName is Qualified::Name ( imported*Definitions \n names... )
        _ = try p.expectIdent(); // package local name
        if (!p.isIdent("is")) return p.fail("expected 'is' in importedPackageDefinitions", .{});
        try p.advance();
        _ = try p.expectIdent();
        if (p.isPunct(':')) {
            try p.advance();
            try p.expectPunct(':');
            _ = try p.expectIdent();
        }
        try p.expectPunct('(');
        while (!p.isPunct(')')) {
            try p.skipNoise();
            if (p.isPunct(')')) break;
            if (p.tok.kind != .ident) return p.fail("expected subsection in importedPackageDefinitions, got {s}", .{tokDesc(p.tok)});
            const sub = p.tok.text;
            if (!std.mem.startsWith(u8, sub, "imported")) {
                return p.fail("unknown importedPackageDefinitions subsection '{s}'", .{sub});
            }
            try p.advance();
            while (p.tok.kind == .ident and !std.mem.startsWith(u8, p.tok.text, "imported") and !p.isPunct(')')) {
                try p.skipNoise();
                if (std.mem.startsWith(u8, p.tok.text, "imported") or p.isPunct(')')) break;
                if (p.tok.kind != .ident) break;
                try imports.append(alloc, p.tok.text);
                try p.advance();
            }
        }
        try p.expectPunct(')');
    }
}

fn parseInterfaceDefs(p: *Parser, interfaces: *std.ArrayListUnmanaged(ir.Interface)) Error!void {
    while (p.tok.kind == .ident and !isSectionKeyword(p.tok.text)) {
        try p.skipNoise();
        if (isSectionKeyword(p.tok.text) or p.tok.kind != .ident) break;
        var ifc = ir.Interface{ .name = (try p.expectIdent()).text };
        try p.expectPunct('(');
        while (!p.isPunct(')')) {
            const kw = (try p.expectIdent()).text;
            if (std.mem.eql(u8, kw, "subInterfaceOf")) {
                ifc.parent = (try p.expectIdent()).text;
                if (p.isPunct(':')) {
                    try p.advance();
                    try p.expectPunct(':');
                    const right = (try p.expectIdent()).text;
                    ifc.parent = try std.fmt.allocPrint(p.alloc, "{s}::{s}", .{ ifc.parent, right });
                }
            } else {
                return p.fail("unknown interfaceDefs keyword '{s}'", .{kw});
            }
        }
        try p.expectPunct(')');
        try interfaces.append(p.alloc, ifc);
    }
}

fn parseMemberships(p: *Parser, alloc: std.mem.Allocator, classes: *std.ArrayListUnmanaged(ir.Class), by_name: *std.StringHashMapUnmanaged(usize)) Error!void {
    while (p.tok.kind == .ident and !isSectionKeyword(p.tok.text)) {
        try p.skipNoise();
        if (isSectionKeyword(p.tok.text) or p.tok.kind != .ident) break;
        const coll = (try p.expectIdent()).text;
        if (!p.isIdent("of")) return p.fail("expected 'of' in membershipDefinitions", .{});
        try p.advance();
        const elem = (try p.expectIdent()).text;
        try p.expectPunct(';');
        const c = try classAt(classes, by_name, alloc, coll);
        c.elem_class = elem;
    }
}

fn parseMemberKeys(p: *Parser, alloc: std.mem.Allocator, classes: *std.ArrayListUnmanaged(ir.Class), by_name: *std.StringHashMapUnmanaged(usize)) Error!void {
    while (p.tok.kind == .ident and !isSectionKeyword(p.tok.text)) {
        try p.skipNoise();
        if (isSectionKeyword(p.tok.text) or p.tok.kind != .ident) break;
        const name = (try p.expectIdent()).text;
        if (!p.isIdent("completeDefinition")) return p.fail("expected completeDefinition in memberKeyDefinitions '{s}'", .{name});
        try p.advance();
        var fields: std.ArrayListUnmanaged([]const u8) = .empty;
        try p.expectPunct('(');
        while (!p.isPunct(')')) {
            try p.skipNoise();
            if (p.isPunct(')')) break;
            const field = (try p.expectIdent()).text;
            // Optional type spelling (`name Latin1;`) and/or sort
            // direction (`rank descending;` — key expressions).
            if (p.tok.kind == .ident and !p.isIdent("ascending") and !p.isIdent("descending")) {
                try p.advance();
            }
            if (p.isIdent("ascending") or p.isIdent("descending")) try p.advance();
            try p.expectPunct(';');
            try fields.append(alloc, field);
        }
        try p.expectPunct(')');
        const c = try classAt(classes, by_name, alloc, name);
        c.member_key_fields = try fields.toOwnedSlice(alloc);
    }
}

fn parseInverses(p: *Parser, inverses: *std.ArrayListUnmanaged(ir.Inverse)) Error!void {
    while (p.tok.kind == .ident and !isSectionKeyword(p.tok.text)) {
        try p.skipNoise();
        if (isSectionKeyword(p.tok.text) or p.tok.kind != .ident) break;
        var inv = ir.Inverse{ .kind = .peer_of, .a_class = "", .a_ref = "", .b_class = "", .b_ref = "" };
        inv.a_ref = (try p.expectIdent()).text;
        if (!p.isIdent("of")) return p.fail("expected 'of' in inverseDefinitions", .{});
        try p.advance();
        inv.a_class = (try p.expectIdent()).text;
        var a_auto: ?bool = null;
        if (p.isIdent("automatic") or p.isIdent("manual")) {
            a_auto = p.isIdent("automatic");
            try p.advance();
        }
        const rel = (try p.expectIdent()).text;
        if (std.mem.eql(u8, rel, "peerOf")) {
            inv.kind = .peer_of;
        } else if (std.mem.eql(u8, rel, "parentOf")) {
            inv.kind = .parent_of;
        } else {
            return p.fail("expected peerOf/parentOf, got '{s}'", .{rel});
        }
        inv.b_ref = (try p.expectIdent()).text;
        if (!p.isIdent("of")) return p.fail("expected 'of' (right side) in inverseDefinitions", .{});
        try p.advance();
        inv.b_class = (try p.expectIdent()).text;
        var b_auto: ?bool = null;
        if (p.isIdent("automatic") or p.isIdent("manual")) {
            b_auto = p.isIdent("automatic");
            try p.advance();
        }
        try p.expectPunct(';');
        inv.a_automatic = a_auto orelse (inv.kind == .parent_of); // parentOf: parent side is the automatic collection
        inv.b_automatic = b_auto orelse (inv.kind == .peer_of);
        try inverses.append(p.alloc, inv);
    }
}

// ---------------------------------------------------------------------------
// typeDefinitions
// ---------------------------------------------------------------------------

fn parseTypeDefinitions(p: *Parser, alloc: std.mem.Allocator, classes: *std.ArrayListUnmanaged(ir.Class), by_name: *std.StringHashMapUnmanaged(usize)) Error!void {
    while (p.tok.kind == .ident and !isSectionKeyword(p.tok.text)) {
        try p.skipNoise();
        if (isSectionKeyword(p.tok.text) or p.tok.kind != .ident) break;
        const name_tok = try p.expectIdent();
        var class_name = name_tok.text;
        if (p.isPunct(':')) {
            // Qualified (imported) class: JadeOrbPackage::Orb
            try p.advance();
            try p.expectPunct(':');
            const right = (try p.expectIdent()).text;
            class_name = try std.fmt.allocPrint(alloc, "{s}::{s}", .{ class_name, right });
        }
        const c = try classAt(classes, by_name, alloc, class_name);
        if (c.parent.len == 0) c.parent = "?"; // seen in typeDefinitions but not typeHeaders
        if (!p.isIdent("completeDefinition")) {
            return p.fail("expected completeDefinition on class '{s}' (incompleteDefinition is unmapped)", .{class_name});
        }
        try p.advance();
        try p.expectPunct('(');

        var attrs: std.ArrayListUnmanaged(ir.Attr) = .empty;
        var refs: std.ArrayListUnmanaged(ir.Ref) = .empty;
        var consts: std.ArrayListUnmanaged(ir.Const) = .empty;
        var methods: std.ArrayListUnmanaged(ir.Method) = .empty;
        var ifaces: std.ArrayListUnmanaged([]const u8) = .empty;
        var doc: std.ArrayListUnmanaged(u8) = .empty;

        while (!p.isPunct(')')) {
            if (p.tok.kind == .backtick) {
                try doc.appendSlice(alloc, p.tok.text);
                try doc.append(alloc, '\n');
                try p.advance();
            } else if (p.tok.kind != .ident) {
                return p.fail("expected class subsection, got {s}", .{tokDesc(p.tok)});
            } else if (std.mem.eql(u8, p.tok.text, "setModifiedTimeStamp")) {
                try p.skipToSemi();
            } else if (std.mem.eql(u8, p.tok.text, "attributeDefinitions")) {
                try p.advance();
                try parseAttrs(p, alloc, &attrs, &doc);
            } else if (std.mem.eql(u8, p.tok.text, "referenceDefinitions")) {
                try p.advance();
                try parseRefs(p, alloc, &refs, &doc);
            } else if (std.mem.eql(u8, p.tok.text, "constantDefinitions")) {
                try p.advance();
                try parseConsts(p, alloc, &consts, &doc);
            } else if (std.mem.eql(u8, p.tok.text, "jadeMethodDefinitions")) {
                try p.advance();
                try parseMethods(p, alloc, &methods, &doc);
            } else if (std.mem.eql(u8, p.tok.text, "externalMethodDefinitions")) {
                try p.advance();
                try parseExternalMethods(p, alloc, &methods);
            } else if (std.mem.eql(u8, p.tok.text, "implementInterfaces")) {
                try p.advance();
                try parseImplementInterfaces(p, alloc, &ifaces);
            } else if (std.mem.eql(u8, p.tok.text, "documentationText")) {
                try p.advance();
                // handled by the backtick branch on the next loop pass
            } else {
                return p.fail("unknown subsection '{s}' in class '{s}'", .{ p.tok.text, name_tok.text });
            }
        }
        try p.expectPunct(')');

        c.attrs = try attrs.toOwnedSlice(alloc);
        c.refs = try refs.toOwnedSlice(alloc);
        c.consts = try consts.toOwnedSlice(alloc);
        c.methods = try methods.toOwnedSlice(alloc);
        c.interfaces = try ifaces.toOwnedSlice(alloc);
        if (doc.items.len > 0) c.doc = try doc.toOwnedSlice(alloc);
    }
}

const TypeSpec = struct {
    name: []const u8,
    size: u32,
    precision: u32,
    scale: u32,
    jade_type: ir.JadeType,
};

fn parseTypeSpec(p: *Parser) Error!TypeSpec {
    var spec = TypeSpec{ .name = (try p.expectIdent()).text, .size = 0, .precision = 0, .scale = 0, .jade_type = .class };
    if (p.isPunct('[')) {
        try p.advance();
        spec.precision = @intCast(try p.expectNumber());
        if (p.isPunct(',')) {
            try p.advance();
            spec.scale = @intCast(try p.expectNumber());
        }
        try p.expectPunct(']');
    }
    spec.jade_type = classifyType(spec.name, spec.precision, spec.scale);
    return spec;
}

fn classifyType(name: []const u8, precision: u32, scale: u32) ir.JadeType {
    const eq = std.mem.eql;
    if (eq(u8, name, "StringUtf8")) return if (precision > 0) .string_utf8_sized else .string_utf8;
    if (eq(u8, name, "String")) return if (precision > 0) .string_sized else .string;
    if (eq(u8, name, "Binary")) return if (precision > 0) .binary_sized else .binary;
    if (eq(u8, name, "Integer")) return .integer;
    if (eq(u8, name, "Integer64")) return .integer64;
    if (eq(u8, name, "Boolean")) return .boolean;
    if (eq(u8, name, "Character")) return .character;
    if (eq(u8, name, "Date")) return .date;
    if (eq(u8, name, "Time")) return .time;
    if (eq(u8, name, "TimeStamp")) return .timestamp;
    if (eq(u8, name, "Decimal")) return if (scale > 0) .decimal_scaled else .decimal;
    return .class;
}

fn parseAttrs(p: *Parser, alloc: std.mem.Allocator, attrs: *std.ArrayListUnmanaged(ir.Attr), doc: *std.ArrayListUnmanaged(u8)) Error!void {
    while (!p.atSubsectionEnd()) {
        if (p.tok.kind == .backtick) {
            try doc.appendSlice(alloc, p.tok.text);
            try doc.append(alloc, '\n');
            try p.advance();
            continue;
        }
        if (p.isIdent("setModifiedTimeStamp")) {
            try p.skipToSemi();
            continue;
        }
        if (p.isIdent("documentationText")) {
            try p.advance();
            continue;
        }
        var a = ir.Attr{ .name = (try p.expectIdent()).text, .jade_type = .class, .type_name = "" };
        try p.expectPunct(':');
        const spec = try parseTypeSpec(p);
        a.jade_type = spec.jade_type;
        a.type_name = spec.name;
        // Single-bracket value is the size for sized strings/blobs and
        // the precision for decimals ([p,s]).
        a.size = spec.precision;
        a.precision = spec.precision;
        a.scale = spec.scale;
        while (!p.isPunct(';')) {
            const flag = (try p.expectIdent()).text;
            if (std.mem.eql(u8, flag, "protected")) {
                a.protected = true;
            } else if (std.mem.eql(u8, flag, "readonly")) {
                a.readonly = true;
            } else if (std.mem.eql(u8, flag, "virtual")) {
                a.virtual_ = true;
            } else if (std.mem.eql(u8, flag, "keepLatest")) {
                // load-factor-adjacent modifier; no mapping effect
            } else {
                return p.fail("unknown attribute modifier '{s}' on '{s}'", .{ flag, a.name });
            }
            if (p.isPunct(',')) try p.advance();
        }
        try p.expectPunct(';');
        try attrs.append(alloc, a);
    }
}

fn parseRefs(p: *Parser, alloc: std.mem.Allocator, refs: *std.ArrayListUnmanaged(ir.Ref), doc: *std.ArrayListUnmanaged(u8)) Error!void {
    while (!p.atSubsectionEnd()) {
        if (p.tok.kind == .backtick) {
            try doc.appendSlice(alloc, p.tok.text);
            try doc.append(alloc, '\n');
            try p.advance();
            continue;
        }
        if (p.isIdent("setModifiedTimeStamp")) {
            try p.skipToSemi();
            continue;
        }
        if (p.isIdent("documentationText")) {
            try p.advance();
            continue;
        }
        var r = ir.Ref{ .name = (try p.expectIdent()).text, .target = "" };
        try p.expectPunct(':');
        r.target = (try p.expectIdent()).text;
        if (p.isIdent("where")) {
            try p.advance();
            r.where_class = (try p.expectIdent()).text;
            try p.expectPunct(':');
            try p.expectPunct(':');
            r.where_pred = (try p.expectIdent()).text;
        }
        while (!p.isPunct(';')) {
            const flag = (try p.expectIdent()).text;
            if (std.mem.eql(u8, flag, "explicitInverse")) {
                r.explicit_inverse = true;
            } else if (std.mem.eql(u8, flag, "explicitEmbeddedInverse")) {
                r.explicit_embedded_inverse = true;
            } else if (std.mem.eql(u8, flag, "implicitMemberInverse")) {
                r.implicit_member_inverse = true;
            } else if (std.mem.eql(u8, flag, "protected")) {
                r.protected = true;
            } else if (std.mem.eql(u8, flag, "readonly")) {
                r.readonly = true;
            } else {
                return p.fail("unknown reference modifier '{s}' on '{s}'", .{ flag, r.name });
            }
            if (p.isPunct(',')) try p.advance();
        }
        try p.expectPunct(';');
        try refs.append(alloc, r);
    }
}

/// One `name : Type = value ;` constant (handles negative ints).
fn parseOneConst(p: *Parser, alloc: std.mem.Allocator, consts: *std.ArrayListUnmanaged(ir.Const)) Error!void {
    var c = ir.Const{ .name = (try p.expectIdent()).text, .jade_type = "", .value = .{ .int = 0 } };
    try p.expectPunct(':');
    c.jade_type = (try p.expectIdent()).text;
    try p.expectPunct('=');
    if (p.isPunct('-')) {
        try p.advance();
        c.value = .{ .int = -try p.expectNumber() };
    } else switch (p.tok.kind) {
        .string => c.value = .{ .string = try p.expectString() },
        .number => c.value = .{ .int = try p.expectNumber() },
        .char => {
            const ch = p.tok.text;
            try p.advance();
            c.value = .{ .char = if (ch.len > 0) ch[0] else 0 };
        },
        else => return p.fail("bad constant value for '{s}'", .{c.name}),
    }
    try p.expectPunct(';');
    try consts.append(alloc, c);
}

fn parseConsts(p: *Parser, alloc: std.mem.Allocator, consts: *std.ArrayListUnmanaged(ir.Const), doc: *std.ArrayListUnmanaged(u8)) Error!void {
    while (!p.atSubsectionEnd()) {
        if (p.tok.kind == .backtick) {
            try doc.appendSlice(alloc, p.tok.text);
            try doc.append(alloc, '\n');
            try p.advance();
            continue;
        }
        if (p.isIdent("setModifiedTimeStamp")) {
            try p.skipToSemi();
            continue;
        }
        if (p.isIdent("documentationText")) {
            try p.advance();
            continue;
        }
        try parseOneConst(p, alloc, consts);
    }
}

fn parseParams(p: *Parser, alloc: std.mem.Allocator) Error![]const ir.Param {
    var params: std.ArrayListUnmanaged(ir.Param) = .empty;
    try p.expectPunct('(');
    while (!p.isPunct(')')) {
        var param = ir.Param{ .name = (try p.expectIdent()).text, .jade_type = "" };
        try p.expectPunct(':');
        param.jade_type = (try p.expectIdent()).text;
        if (p.isPunct('[')) {
            try p.advance();
            _ = try p.expectNumber();
            if (p.isPunct(',')) {
                try p.advance();
                _ = try p.expectNumber();
            }
            try p.expectPunct(']');
        }
        if (p.isIdent("io") or p.isIdent("input") or p.isIdent("output")) {
            if (p.isIdent("io")) param.io = true;
            try p.advance();
        }
        try params.append(alloc, param);
        if (p.isPunct(';')) try p.advance();
    }
    try p.expectPunct(')');
    return params.toOwnedSlice(alloc);
}

fn parseMethods(p: *Parser, alloc: std.mem.Allocator, methods: *std.ArrayListUnmanaged(ir.Method), doc: *std.ArrayListUnmanaged(u8)) Error!void {
    while (!p.atSubsectionEnd()) {
        if (p.tok.kind == .backtick) {
            try doc.appendSlice(alloc, p.tok.text);
            try doc.append(alloc, '\n');
            try p.advance();
            continue;
        }
        if (p.isIdent("setModifiedTimeStamp")) {
            try p.skipToSemi();
            continue;
        }
        if (p.isIdent("documentationText")) {
            try p.advance();
            continue;
        }
        var m = ir.Method{ .name = (try p.expectIdent()).text };
        m.params = try parseParams(p, alloc);
        if (p.isPunct(':')) {
            try p.advance();
            m.ret = (try p.expectIdent()).text;
            if (p.isIdent("io")) {
                m.ret_io = true;
                try p.advance();
            }
        }
        while (!p.isPunct(';')) {
            const flag = (try p.expectIdent()).text;
            if (std.mem.eql(u8, flag, "updating")) {
                m.updating = true;
            } else if (std.mem.eql(u8, flag, "condition")) {
                m.condition = true;
            } else if (std.mem.eql(u8, flag, "mapping")) {
                m.mapping = true;
            } else if (std.mem.eql(u8, flag, "typeMethod")) {
                m.type_method = true;
            } else if (std.mem.eql(u8, flag, "lockReceiver")) {
                m.lock_receiver = true;
            } else if (std.mem.eql(u8, flag, "protected") or std.mem.eql(u8, flag, "readonly") or
                std.mem.eql(u8, flag, "final") or std.mem.eql(u8, flag, "separate") or
                std.mem.eql(u8, flag, "abstract") or std.mem.eql(u8, flag, "initialise") or
                std.mem.eql(u8, flag, "subscriberCanUpdate") or std.mem.eql(u8, flag, "bpelNeutral"))
            {
                // visibility/finality flags: recorded nowhere, mapped to
                // engine-enforced conventions (documented divergence)
            } else {
                return p.fail("unknown method modifier '{s}' on '{s}'", .{ flag, m.name });
            }
            if (p.isPunct(',')) try p.advance();
        }
        try p.expectPunct(';');
        try methods.append(alloc, m);
    }
}

fn parseExternalMethods(p: *Parser, alloc: std.mem.Allocator, methods: *std.ArrayListUnmanaged(ir.Method)) Error!void {
    while (!p.atSubsectionEnd()) {
        var m = ir.Method{ .name = (try p.expectIdent()).text };
        m.params = try parseParams(p, alloc);
        if (!p.isIdent("is")) return p.fail("expected 'is' in externalMethodDefinitions '{s}'", .{m.name});
        try p.advance();
        m.external_name = try p.expectString();
        if (!p.isIdent("in")) return p.fail("expected 'in' in externalMethodDefinitions '{s}'", .{m.name});
        try p.advance();
        m.external_lib = try p.expectString();
        // trailing flags (protected, typeMethod) — reuse the known set
        while (!p.isPunct(';')) {
            const flag = (try p.expectIdent()).text;
            if (std.mem.eql(u8, flag, "typeMethod")) {
                m.type_method = true;
            } else if (std.mem.eql(u8, flag, "protected")) {
                // visibility only
            } else {
                return p.fail("unknown external method modifier '{s}'", .{flag});
            }
            if (p.isPunct(',')) try p.advance();
        }
        try p.expectPunct(';');
        try methods.append(alloc, m);
    }
}

fn parseImplementInterfaces(p: *Parser, alloc: std.mem.Allocator, ifaces: *std.ArrayListUnmanaged([]const u8)) Error!void {
    while (p.tok.kind == .ident and !isSubsectionKeyword(p.tok.text) and !p.isPunct(')')) {
        // Qualified::Iface ( member is member; ... )
        var name: std.ArrayListUnmanaged(u8) = .empty;
        try name.appendSlice(alloc, (try p.expectIdent()).text);
        if (p.isPunct(':')) {
            try p.advance();
            try p.expectPunct(':');
            try name.appendSlice(alloc, "::");
            try name.appendSlice(alloc, (try p.expectIdent()).text);
        }
        try ifaces.append(alloc, try name.toOwnedSlice(alloc));
        try p.skipBalancedParens();
    }
}

fn isSubsectionKeyword(name: []const u8) bool {
    // NOTE: documentationText is deliberately NOT a terminator — docs
    // appear mid-section (between attributes) in the corpus; each loop
    // consumes the keyword and captures the following backtick block.
    // setModifiedTimeStamp is likewise handled in-loop as noise.
    const keywords = [_][]const u8{
        "attributeDefinitions",  "referenceDefinitions",      "constantDefinitions",
        "jadeMethodDefinitions", "externalMethodDefinitions", "implementInterfaces",
    };
    for (keywords) |k| {
        if (std.mem.eql(u8, name, k)) return true;
    }
    return false;
}

// ---------------------------------------------------------------------------
// typeSources — char-level: `Class ( jadeMethodSources name { body } ... )`
// Route/template extraction from the bodies (the "routes are schema
// classes" discovery): Orb@add* calls carry the app's route table.
// ---------------------------------------------------------------------------

fn parseTypeSources(
    p: *Parser,
    alloc: std.mem.Allocator,
    classes: *std.ArrayListUnmanaged(ir.Class),
    by_name: *std.StringHashMapUnmanaged(usize),
    routes: *std.ArrayListUnmanaged(ir.Route),
    templates: *std.ArrayListUnmanaged(ir.Template),
    stylesheets: *std.ArrayListUnmanaged(ir.Stylesheet),
    vdirs: *std.ArrayListUnmanaged(ir.VirtualDir),
    sources: *std.ArrayListUnmanaged(ir.Source),
) Error!void {
    var first_class = true;
    while (true) {
        var class: []const u8 = undefined;
        if (first_class) {
            // The token stream already holds the first class name (the
            // main loop advanced past the `typeSources` keyword).
            if (p.tok.kind != .ident) return p.fail("expected class name in typeSources, got {s}", .{tokDesc(p.tok)});
            class = p.tok.text;
            first_class = false;
        } else {
            p.skipWsChars();
            if (p.peekChar() == null) break; // EOF — done
            class = try p.readIdentChars();
        }
        p.skipWsChars();
        if (p.peekChar() != '(') return p.fail("expected '(' after '{s}' in typeSources", .{class});
        p.lx.pos += 1;
        const kw = try p.readIdentChars();
        if (!std.mem.eql(u8, kw, "jadeMethodSources"))
            return p.fail("expected 'jadeMethodSources' in '{s}', got '{s}'", .{ class, kw });
        while (true) {
            p.skipWsChars();
            const c = p.peekChar() orelse return p.fail("unterminated typeSources block for '{s}'", .{class});
            if (c == ')') {
                p.lx.pos += 1;
                break;
            }
            const method = try p.readIdentChars();
            if (std.mem.eql(u8, method, "externalMethodSources")) {
                // Subsection header inside the class block; the entries
                // that follow have the same name+body shape.
                continue;
            }
            const body = try p.readBody();
            try sources.append(alloc, .{ .class = class, .method = method, .body = body });
            try harvestOrbCalls(p, alloc, body, routes, templates, stylesheets, vdirs);
            // Dict create() bodies carry the AUTHORITATIVE membership:
            // `self.setMembership(X)` beats membershipDefinitions `of
            // Object` (which is what the corpus actually declares).
            if (std.mem.eql(u8, method, "create")) {
                if (std.mem.indexOf(u8, body, "setMembership(")) |at| {
                    var m = at + "setMembership(".len;
                    const estart = m;
                    while (m < body.len and (std.ascii.isAlphanumeric(body[m]) or body[m] == '_')) m += 1;
                    if (m > estart) {
                        const elem = body[estart..m];
                        const dc = try classAt(classes, by_name, alloc, class);
                        dc.elem_class = elem;
                    }
                }
            }
        }
    }
}

fn trimWs(s: []const u8) []const u8 {
    var a: usize = 0;
    var b: usize = s.len;
    while (a < b and (s[a] == ' ' or s[a] == '\t' or s[a] == '\r' or s[a] == '\n')) a += 1;
    while (b > a and (s[b - 1] == ' ' or s[b - 1] == '\t' or s[b - 1] == '\r' or s[b - 1] == '\n')) b -= 1;
    return s[a..b];
}

fn unquote(s: []const u8) []const u8 {
    if (s.len >= 2 and s[0] == '"' and s[s.len - 1] == '"') return s[1 .. s.len - 1];
    return s;
}

fn isQuoted(s: []const u8) bool {
    return s.len >= 2 and s[0] == '"' and s[s.len - 1] == '"';
}

/// Split an argument list on top-level commas. Returns the count.
fn splitArgs(text: []const u8, out: [][]const u8) usize {
    var n: usize = 0;
    var depth: usize = 0;
    var start: usize = 0;
    var i: usize = 0;
    while (i <= text.len) : (i += 1) {
        const at_end = i == text.len;
        const c: u8 = if (at_end) ',' else text[i];
        if (!at_end and c == '"') {
            i += 1;
            while (i < text.len and text[i] != '"') i += 1;
            continue;
        }
        if (c == '(') depth += 1;
        if (c == ')') depth -= 1;
        if (c == ',' and depth == 0) {
            if (n < out.len) {
                out[n] = trimWs(text[start..i]);
                n += 1;
            }
            start = i + 1;
        }
    }
    return n;
}

fn harvestOrbCalls(
    p: *Parser,
    alloc: std.mem.Allocator,
    body: []const u8,
    routes: *std.ArrayListUnmanaged(ir.Route),
    templates: *std.ArrayListUnmanaged(ir.Template),
    stylesheets: *std.ArrayListUnmanaged(ir.Stylesheet),
    vdirs: *std.ArrayListUnmanaged(ir.VirtualDir),
) Error!void {
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, body, i, "Orb@")) |at| {
        i = at + 4;
        const nstart = i;
        while (i < body.len and (std.ascii.isAlphanumeric(body[i]) or body[i] == '_')) i += 1;
        const fname = body[nstart..i];
        while (i < body.len and (body[i] == ' ' or body[i] == '\t')) i += 1;
        if (i >= body.len or body[i] != '(') continue;
        i += 1;
        const args_start = i;
        var depth: usize = 1;
        while (i < body.len and depth > 0) {
            const c = body[i];
            if (c == '"') {
                i += 1;
                while (i < body.len and body[i] != '"') i += 1;
            } else if (c == '(') {
                depth += 1;
            } else if (c == ')') {
                depth -= 1;
            }
            i += 1;
        }
        const args_text = if (i > args_start) body[args_start .. i - 1] else "";
        var args: [8][]const u8 = undefined;
        const nargs = splitArgs(args_text, &args);

        if (std.mem.eql(u8, fname, "addView") or std.mem.eql(u8, fname, "addViewWithParameters")) {
            if (nargs < 2) return p.fail("Orb@{s} with {d} args", .{ fname, nargs });
            var params: std.ArrayListUnmanaged([]const u8) = .empty;
            if (nargs > 2) {
                for (args[2..nargs]) |a| try params.append(alloc, unquote(a));
            }
            try routes.append(alloc, .{
                .verb = "VIEW",
                .pattern = unquote(args[0]),
                .handler_class = args[1],
                .params = try params.toOwnedSlice(alloc),
            });
        } else if (std.mem.eql(u8, fname, "addRoute")) {
            if (nargs < 3) return p.fail("Orb@addRoute with {d} args", .{nargs});
            try routes.append(alloc, .{
                .verb = unquote(args[0]),
                .pattern = unquote(args[1]),
                .handler_class = args[2],
            });
        } else if (std.mem.eql(u8, fname, "addRouteWithParameters")) {
            if (nargs < 4) return p.fail("Orb@addRouteWithParameters with {d} args", .{nargs});
            var rparams: std.ArrayListUnmanaged([]const u8) = .empty;
            var ai: usize = 3;
            while (ai < nargs) : (ai += 1) {
                try rparams.append(alloc, unquote(args[ai]));
            }
            try routes.append(alloc, .{
                .verb = unquote(args[0]),
                .pattern = unquote(args[1]),
                .handler_class = args[2],
                .params = try rparams.toOwnedSlice(alloc),
            });
        } else if (std.mem.eql(u8, fname, "addLiveRoute")) {
            if (nargs < 3) return p.fail("Orb@addLiveRoute with {d} args", .{nargs});
            try routes.append(alloc, .{
                .verb = "VIEW",
                .pattern = unquote(args[0]),
                .handler_class = "",
                .live = true,
                .live_expr = args[1],
                .template = if (isQuoted(args[2])) unquote(args[2]) else args[2],
            });
        } else if (std.mem.eql(u8, fname, "addHtmlTemplate")) {
            if (nargs < 2) return p.fail("Orb@addHtmlTemplate with {d} args", .{nargs});
            try templates.append(alloc, .{ .name = unquote(args[0]), .path = args[1] });
        } else if (std.mem.eql(u8, fname, "addDynamicTemplate")) {
            if (nargs < 2) return p.fail("Orb@addDynamicTemplate with {d} args", .{nargs});
            // name → class whose render(object) produces the fragment.
            try templates.append(alloc, .{ .name = unquote(args[0]), .path = args[1], .handler_class = args[1] });
        } else if (std.mem.eql(u8, fname, "addVirtualDirectory")) {
            if (nargs < 2) return p.fail("Orb@addVirtualDirectory with {d} args", .{nargs});
            var cache: u32 = 0;
            if (nargs >= 3) cache = std.fmt.parseInt(u32, std.mem.trim(u8, args[2], " \t"), 10) catch 0;
            try vdirs.append(alloc, .{ .mount = unquote(args[0]), .path = args[1], .cache_seconds = cache });
        } else if (std.mem.eql(u8, fname, "addStylesheet")) {
            if (nargs < 2) return p.fail("Orb@addStylesheet with {d} args", .{nargs});
            try stylesheets.append(alloc, .{ .name = unquote(args[0]), .path = args[1] });
        }
        // Other Orb@ calls (init, setDebug, …) are app runtime, not
        // schema surface — ignored by design.
    }
}
