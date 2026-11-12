//! JIZZ serve mode (Stage 3): the Orb web host — an HTTP server that
//! routes requests to JADE route classes and executes their methods
//! through the interpreter, with templates bound by evaluating the
//! scm's own expressions. Per request: a transaction owns the route,
//! view-controller, and transient objects; GETs roll back (JADE
//! transient semantics), POSTs delete the route object and commit
//! (domain writes persist, request scaffolding does not).

const std = @import("std");
const zom = @import("zom");
const net = zom.net;

/// Host file reader IO: read_file is a bare fn pointer (no context
/// param), so the handle rides module-level storage set at
/// Server.open (the File facsimile reads binary uploads).
var read_io: ?*std.Io = null;
var read_io_storage: std.Io = undefined;

fn readFileIo(path: []const u8, alloc: std.mem.Allocator) anyerror![]const u8 {
    const io = read_io orelse return error.NoIo;
    return std.Io.Dir.cwd().readFileAlloc(io.*, path, alloc, .limited(16 << 20));
}

pub const Server = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    db: *zom.Database,
    schema: *const zom.scm.ir.Schema,
    classes: []const zom.DynamicClassDesc,
    /// Parsed sibling .ddx form exports (may be empty) — /forms pages.
    ddx_forms: ?*const zom.scm.ddx.Doc = null,
    by_name: std.StringHashMapUnmanaged(u64) = .empty,
    controller: []const u8,
    routes: []const zom.scm.ir.Route,
    templates: std.StringHashMapUnmanaged([]const u8) = .empty,
    assets_dir: []const u8,
    /// session token → user serial (cookie "orbsid").
    sessions: std.StringHashMapUnmanaged(u64) = .empty,
    /// session token → its durable JizzSession row serial (the vc
    /// link lives on that row).
    session_rows: std.StringHashMapUnmanaged(u64) = .empty,
    /// session token → the session's durable ViewController row
    /// (JADE app.viewController: ONE instance per WebSession whose
    /// scalar state persists across its requests — the row is the
    /// resting state; each request materializes a working copy).
    vc_rows: std.StringHashMapUnmanaged(u64) = .empty,
    /// The host-injected JizzSession class (0 = persistence off).
    session_class_id: u64 = 0,
    /// JizzSession.vc property id (the row → session-VC link).
    vc_link_pid: u32 = 0,
    mutex: zom.Mutex = .{},
    listener: net.Listener = undefined,
    cached_root: u64 = 0,
    /// Bumped after every committing request (SSE channels re-render
    /// on change).
    generation: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),

    pub fn open(
        alloc: std.mem.Allocator,
        io: std.Io,
        db: *zom.Database,
        schema: *const zom.scm.ir.Schema,
        classes: []const zom.DynamicClassDesc,
        /// Parsed sibling .ddx form exports (may be empty) — /forms pages.
        controller: []const u8,
        routes: []const zom.scm.ir.Route,
        templates_dir: []const u8,
        port: u16,
        session_class_id: u64,
    ) !*Server {
        const tdir = try std.fmt.allocPrintSentinel(alloc, "{s}", .{templates_dir}, 0);
        const self = try alloc.create(Server);
        self.* = .{
            .alloc = alloc,
            .io = io,
            .db = db,
            .schema = schema,
            .classes = classes,
            .controller = controller,
            .routes = routes,
            .assets_dir = templates_dir,
            .session_class_id = session_class_id,
        };
        for (classes) |c| {
            try self.by_name.put(alloc, c.name, c.class_id);
        }
        read_io_storage = io;
        read_io = &read_io_storage;
        // Boot: reload DURABLE sessions (restart keeps cookies valid)
        // and their session-owned ViewControllers.
        if (session_class_id != 0) {
            self.vc_link_pid = zom.scm.load.hostPropId(alloc, "JizzSession", "vc") catch 0;
            var boot_session = db.session();
            defer boot_session.deinit();
            var boot_tx = try boot_session.begin(.read_only);
            defer boot_tx.deinit();
            const rows = boot_tx.allInstancesRaw(session_class_id, alloc) catch &.{};
            const user_pid = zom.scm.load.hostPropId(alloc, "JizzSession", "user") catch 0;
            const token_pid = zom.scm.load.hostPropId(alloc, "JizzSession", "token") catch 0;
            for (rows) |r| {
                if (token_pid != 0) {
                    if (boot_tx.getDynamic(r, token_pid) catch null) |tv| {
                        if (tv == .text) {
                            try self.session_rows.put(alloc, try alloc.dupe(u8, tv.text), r);
                        }
                    }
                }
                if (readSessionToken(&boot_tx, r, alloc)) |tok| {
                    var user: u64 = 0;
                    if (user_pid != 0) {
                        if (boot_tx.getDynamic(r, user_pid) catch null) |uv| {
                            if (uv == .reference) user = uv.reference.serial;
                        }
                    }
                    if (user != 0) {
                        try self.sessions.put(alloc, try alloc.dupe(u8, tok), user);
                    }
                    if (self.vc_link_pid != 0) {
                        if (boot_tx.getDynamic(r, self.vc_link_pid) catch null) |vv| {
                            if (vv == .reference) {
                                try self.vc_rows.put(alloc, try alloc.dupe(u8, tok), vv.reference.serial);
                            }
                        }
                    }
                }
            }
        }
        // Templates: every *.html under the app dir AND its `new/`
        // subdirectory (the JADE export layout), keyed by stem
        // (Orb@bind("homeLoggedOut", …) → homeLoggedOut.html). The
        // `new/` export takes precedence on name clashes.
        try self.loadTemplates(io, alloc, tdir);
        const new_dir = try std.fmt.allocPrintSentinel(alloc, "{s}/new", .{tdir}, 0);
        try self.loadTemplates(io, alloc, new_dir);
        // JVSummit-style built-output layout keeps templates in dist/.
        const dist_dir = try std.fmt.allocPrintSentinel(alloc, "{s}/dist", .{tdir}, 0);
        try self.loadTemplates(io, alloc, dist_dir);
        // App-named export layouts (AnyList keeps its templates under
        // AnyList/AnyList/): one more discovery level — every
        // immediate subdirectory, both stems and table-relative
        // paths (`new`/`dist` are already loaded).
        if (std.Io.Dir.cwd().openDir(io, tdir, .{ .iterate = true }) catch null) |root_handle| {
            var root_dir = root_handle;
            defer root_dir.close(io);
            var rit = root_dir.iterate();
            while (rit.next(io) catch null) |entry| {
                if (entry.kind != .directory) continue;
                if (std.mem.eql(u8, entry.name, "new") or std.mem.eql(u8, entry.name, "dist")) continue;
                const sub = try std.fmt.allocPrintSentinel(alloc, "{s}/{s}", .{ tdir, entry.name }, 0);
                try self.loadTemplates(io, alloc, sub);
            }
        }
        self.listener = try net.Listener.open(port);
        return self;
    }

    fn loadTemplates(self: *Server, io: std.Io, alloc: std.mem.Allocator, dir_path: [:0]const u8) !void {
        var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |entry| {
            if (entry.kind != .file) continue;
            if (!std.mem.endsWith(u8, entry.name, ".html")) continue;
            // entry.name borrows the iterator buffer — dupe the stem.
            const stem = try alloc.dupe(u8, entry.name[0 .. entry.name.len - 5]);
            const path = try std.fmt.allocPrintSentinel(alloc, "{s}/{s}", .{ dir_path, entry.name }, 0);
            const text = std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(4 << 20)) catch continue;
            try self.templates.put(alloc, stem, text);
        }

        // The schema's addHtmlTemplate table is AUTHORITATIVE for
        // names (bind targets use `album-list-page`, not file stems).
        // `Root & "forms\\login.html"` → <dir>/forms/login.html.
        for (self.schema.templates) |t| {
            var rel: ?[]const u8 = null;
            var rest = t.path;
            if (std.mem.indexOf(u8, rest, "\"")) |q0| {
                const after = rest[q0 + 1 ..];
                if (std.mem.indexOf(u8, after, "\"")) |q1| rel = after[0..q1];
            }
            const r = rel orelse continue;
            var norm_buf: [512]u8 = undefined;
            if (r.len > norm_buf.len) continue;
            var rn: usize = 0;
            for (r) |ch| {
                norm_buf[rn] = if (ch == '\\') '/' else ch;
                rn += 1;
            }
            const norm = norm_buf[0..rn];
            const path = std.fmt.allocPrintSentinel(alloc, "{s}/{s}", .{ dir_path, norm }, 0) catch continue;
            const text = std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(4 << 20)) catch continue;
            try self.templates.put(alloc, t.name, text);
        }
    }

    pub fn run(self: *Server) !void {
        std.debug.print("jizz serve: http://127.0.0.1:{d}/ ({d} routes, {d} templates)\n", .{
            self.listener.port, self.routes.len, self.templates.count(),
        });
        while (true) {
            const conn = self.listener.accept() catch continue;
            const th = std.Thread.spawn(.{ .stack_size = 4 << 20 }, connThread, .{ self, conn }) catch {
                conn.close();
                continue;
            };
            th.detach();
        }
    }

    fn connThread(self: *Server, conn: net.Conn) void {
        defer conn.close();
        self.handleConn(conn) catch {};
    }

    // ------------------------------------------------------------------
    // HTTP plumbing (minimal request parse / response write)
    // ------------------------------------------------------------------

    fn handleConn(self: *Server, conn: net.Conn) !void {
        var buf: [64 << 10]u8 = undefined;
        var len: usize = 0;
        // Read until end of headers.
        var header_end: usize = 0;
        while (len < buf.len) {
            const n = conn.recvPart(buf[len..]) catch return;
            if (n == 0) return;
            len += n;
            if (std.mem.indexOf(u8, buf[0..len], "\r\n\r\n")) |he| {
                header_end = he;
                break;
            }
        }
        if (header_end == 0) return;
        const head = buf[0..header_end];
        var lines = std.mem.splitSequence(u8, head, "\r\n");
        const req_line = lines.next() orelse return;
        var parts = std.mem.tokenizeScalar(u8, req_line, ' ');
        const method = parts.next() orelse return;
        const target = parts.next() orelse return;
        var cookie: []const u8 = "";
        var accept: []const u8 = "";
        var content_length: usize = 0;
        while (lines.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            const k = std.mem.trim(u8, line[0..colon], " ");
            const v = std.mem.trim(u8, line[colon + 1 ..], " ");
            if (std.ascii.eqlIgnoreCase(k, "cookie")) cookie = v;
            if (std.ascii.eqlIgnoreCase(k, "accept")) accept = v;
            if (std.ascii.eqlIgnoreCase(k, "content-length")) {
                content_length = std.fmt.parseInt(usize, v, 10) catch 0;
            }
        }
        // Body.
        var body: []const u8 = "";
        if (content_length > 0 and content_length < buf.len) {
            while (len < header_end + 4 + content_length and len < buf.len) {
                const n = conn.recvPart(buf[len..]) catch break;
                if (n == 0) break;
                len += n;
            }
            const have = len - (header_end + 4);
            body = buf[header_end + 4 .. @min(len, header_end + 4 + content_length)];
            if (have < content_length) body = buf[header_end + 4 .. len];
        }
        // Path / query split.
        var path = target;
        var query: []const u8 = "";
        if (std.mem.indexOfScalar(u8, target, '?')) |q| {
            path = target[0..q];
            query = target[q + 1 ..];
        }
        self.handleRequest(conn, method, path, query, body, cookie, accept) catch |e| {
            std.debug.print("jizz serve: request failed: {any} {s}\n", .{ e, path });
            const msg = std.fmt.allocPrintSentinel(self.alloc, "jizz serve: {any}\n", .{e}, 0) catch return;
            respond(conn, 500, "text/plain", msg, null) catch {};
        };
    }

    /// Percent-decode a form/query value (+ → space, %XX → byte).
    fn percentDecode(alloc: std.mem.Allocator, raw: []const u8) []const u8 {
        if (std.mem.indexOfScalar(u8, raw, '%') == null and std.mem.indexOfScalar(u8, raw, '+') == null) return raw;
        var out: std.ArrayListUnmanaged(u8) = .empty;
        var i: usize = 0;
        while (i < raw.len) {
            if (raw[i] == '+') {
                out.append(alloc, ' ') catch return raw;
                i += 1;
            } else if (raw[i] == '%' and i + 2 < raw.len) {
                const hi = std.fmt.charToDigit(raw[i + 1], 16) catch {
                    out.append(alloc, raw[i]) catch return raw;
                    i += 1;
                    continue;
                };
                const lo = std.fmt.charToDigit(raw[i + 2], 16) catch {
                    out.append(alloc, raw[i]) catch return raw;
                    i += 1;
                    continue;
                };
                out.append(alloc, @intCast(hi * 16 + lo)) catch return raw;
                i += 3;
            } else {
                out.append(alloc, raw[i]) catch return raw;
                i += 1;
            }
        }
        return out.items;
    }

    fn queryValue(query: []const u8, key: []const u8) ?[]const u8 {
        var it = std.mem.splitScalar(u8, query, '&');
        while (it.next()) |pair| {
            const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
            if (std.mem.eql(u8, pair[0..eq], key)) return pair[eq + 1 ..];
        }
        return null;
    }

    fn respond(conn: net.Conn, status: u16, ctype: []const u8, body: []const u8, set_cookie: ?[]const u8) !void {
        return respondLoc(conn, status, ctype, body, set_cookie, null);
    }

    fn respondWithHeaders(conn: net.Conn, status: u16, ctype: []const u8, body: []const u8, extra: []const [2][]const u8) !void {
        var head_buf: [4096]u8 = undefined;
        var fbs = std.Io.Writer.fixed(&head_buf);
        const w = &fbs;
        try w.print("HTTP/1.1 {d} {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n", .{
            status, statusText(status), ctype, body.len,
        });
        for (extra) |h| {
            try w.print("{s}: {s}\r\n", .{ h[0], h[1] });
        }
        try w.print("\r\n", .{});
        try conn.sendAll(fbs.buffered());
        try conn.sendAll(body);
    }

    fn respondLoc(conn: net.Conn, status: u16, ctype: []const u8, body: []const u8, set_cookie: ?[]const u8, location: ?[]const u8) !void {
        var head_buf: [2048]u8 = undefined;
        var fbs = std.Io.Writer.fixed(&head_buf);
        const w = &fbs;
        try w.print("HTTP/1.1 {d} {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n", .{
            status, statusText(status), ctype, body.len,
        });
        if (set_cookie) |c| {
            try w.print("Set-Cookie: {s}\r\n", .{c});
        }
        if (location) |loc| {
            try w.print("Location: {s}\r\n", .{loc});
        }
        try w.print("\r\n", .{});
        try conn.sendAll(fbs.buffered());
        try conn.sendAll(body);
    }

    fn statusText(code: u16) []const u8 {
        return switch (code) {
            200 => "OK",
            204 => "No Content",
            302 => "Found",
            404 => "Not Found",
            500 => "Internal Server Error",
            else => "Status",
        };
    }

    // ------------------------------------------------------------------
    // Request handling: route match → interpreter → response
    // ------------------------------------------------------------------

    const ReqCtx = struct {
        server: *Server,
        route_serial: u64 = 0,
        vc_serial: u64 = 0,
        /// The session's DURABLE ViewController row (0 = anonymous
        /// request: vc_serial is a plain per-request instance).
        vc_session_row: u64 = 0,
        /// vc_serial is a WORKING COPY materialized from the session
        /// row: deleted at request end (with its transient route
        /// edge), scalars copied back to the row on commit.
        vc_working: bool = false,
        /// The session VC row + JizzSession.vc link were created THIS
        /// request (login): cache the token→row map entry only after
        /// the commit succeeded.
        vc_pending_link: bool = false,
        /// Token under which a this-request-created session VC is
        /// cached after commit (login generates a fresh token).
        vc_pending_token: ?[]const u8 = null,
        redirect_url: ?[]const u8 = null,
        session_user: ?u64 = null,
        new_session: ?u64 = null, // sessionStart wants a cookie set
        session_end: bool = false,
        /// The REQUEST's interpreter: template expressions evaluate in
        /// the request transaction so uncommitted objects (route,
        /// error holders, transients) are visible.
        interp: ?*zom.scm.interp.Interp = null,
        /// Last Orb@liveUpdate channel (SSE re-render source).
        live_template: ?[]const u8 = null,
        live_members: [64]u64 = undefined,
        live_n: usize = 0,
    };

    fn orbBind(ctx_ptr: *anyopaque, name: []const u8, serial: u64) anyerror![]const u8 {
        const ctx: *ReqCtx = @ptrCast(@alignCast(ctx_ptr));
        return ctx.server.renderTemplateCtx(ctx, name, serial);
    }

    fn orbSessionUser(ctx_ptr: *anyopaque) ?u64 {
        const ctx: *ReqCtx = @ptrCast(@alignCast(ctx_ptr));
        return ctx.session_user;
    }

    fn orbRedirect(ctx_ptr: *anyopaque, url: []const u8) void {
        const ctx: *ReqCtx = @ptrCast(@alignCast(ctx_ptr));
        if (ctx.redirect_url == null) ctx.redirect_url = url;
    }

    fn orbControllerView(ctx_ptr: *anyopaque) anyerror!u64 {
        const ctx: *ReqCtx = @ptrCast(@alignCast(ctx_ptr));
        return ctx.vc_serial;
    }

    fn orbSessionStart(ctx_ptr: *anyopaque, user_serial: u64) void {
        const ctx: *ReqCtx = @ptrCast(@alignCast(ctx_ptr));
        ctx.new_session = user_serial;
    }

    fn orbSessionEnd(ctx_ptr: *anyopaque) void {
        const ctx: *ReqCtx = @ptrCast(@alignCast(ctx_ptr));
        ctx.session_end = true;
    }

    fn orbLiveUpdate(ctx_ptr: *anyopaque, template: []const u8, members: []const u64) void {
        const ctx: *ReqCtx = @ptrCast(@alignCast(ctx_ptr));
        ctx.live_template = template;
        ctx.live_n = @min(members.len, ctx.live_members.len);
        for (ctx.live_members[0..ctx.live_n], members[0..ctx.live_n]) |*dst, src| dst.* = src;
    }

    const orb_host = zom.scm.interp.OrbHost{
        .ctx = undefined, // patched per request (ReqCtx pointer)
        .bind = orbBind,
        .sessionUser = orbSessionUser,
        .redirect = orbRedirect,
        .controllerView = orbControllerView,
        .sessionStart = orbSessionStart,
        .sessionEnd = orbSessionEnd,
        .liveUpdate = orbLiveUpdate,
    };

    /// JADE primitive type names (the corpus mirrors some as builtin
    /// classes — String/Integer objects must never bind as DTO params).
    fn isScalarTypeName(t: []const u8) bool {
        const names = [_][]const u8{
            "String",  "StringUtf8", "Integer",   "Real",      "Boolean",
            "Decimal", "Date",       "Time",      "TimeStamp", "Timestamp",
            "Binary",  "Blob",       "Character", "Money",     "PriceType",
        };
        for (names) |n| if (std.ascii.eqlIgnoreCase(n, t)) return true;
        return false;
    }

    /// JSON-encode a string (quotes, backslash, control chars).
    fn jsonEscape(arena: std.mem.Allocator, s: []const u8) ![]const u8 {
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        try buf.append(arena, '"');
        for (s) |c| {
            switch (c) {
                '"' => try buf.appendSlice(arena, "\\\""),
                '\\' => try buf.appendSlice(arena, "\\\\"),
                '\n' => try buf.appendSlice(arena, "\\n"),
                '\r' => try buf.appendSlice(arena, "\\r"),
                '\t' => try buf.appendSlice(arena, "\\t"),
                else => {
                    if (c < 0x20) {
                        var hex: [8]u8 = undefined;
                        try buf.appendSlice(arena, std.fmt.bufPrint(&hex, "\\u{x:0>4}", .{c}) catch unreachable);
                    } else {
                        try buf.append(arena, c);
                    }
                },
            }
        }
        try buf.append(arena, '"');
        return buf.items;
    }

    /// JadeRestService dispatch: verb-prefix methods
    /// (getCreateAlbum ← GET /rest/CreateAlbum). Params bind from the
    /// query string + urlencoded body by name; the String return is
    /// the response body; addResponseHeaderField headers apply.
    fn serveRest(
        self: *Server,
        conn: net.Conn,
        method: []const u8,
        rest_name: []const u8,
        query: []const u8,
        body: []const u8,
    ) !void {
        const verb_prefix: []const u8 = if (std.mem.eql(u8, method, "GET"))
            "get"
        else if (std.mem.eql(u8, method, "POST"))
            "post"
        else if (std.mem.eql(u8, method, "PUT"))
            "put"
        else if (std.mem.eql(u8, method, "DELETE"))
            "delete"
        else if (std.mem.eql(u8, method, "OPTIONS"))
            "options"
        else if (std.mem.eql(u8, method, "PATCH"))
            "patch"
        else
            return respond(conn, 405, "text/plain", "method not allowed", null);

        self.mutex.lock();
        defer self.mutex.unlock();

        var arena_state = std.heap.ArenaAllocator.init(self.alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        // Find a JadeRestService subclass with the verb+name method
        // (case-insensitive: /rest/CreateAlbum ≙ postCreateAlbum).
        var want: [128]u8 = undefined;
        const want_name = std.fmt.bufPrint(&want, "{s}{s}", .{ verb_prefix, rest_name }) catch
            return respond(conn, 404, "text/plain", "not found", null);
        var service_cls: ?*const zom.scm.ir.Class = null;
        var service_method: ?zom.scm.interp.Interp.FoundMethod = null;
        var hops: usize = 0;
        outer: for (self.schema.classes) |*c| {
            hops = 0;
            var rc: ?*const zom.scm.ir.Class = c;
            while (rc != null and hops < 128) : (hops += 1) {
                if (std.mem.eql(u8, rc.?.name, "JadeRestService")) {
                    // This is a rest service: check its method chain.
                    var mc: ?*const zom.scm.ir.Class = c;
                    var mhops: usize = 0;
                    while (mc != null and mhops < 128) : (mhops += 1) {
                        for (mc.?.methods) |*m| {
                            if (std.ascii.eqlIgnoreCase(m.name, want_name)) {
                                service_cls = c;
                                service_method = .{ .decl_class = mc.?, .method = m };
                                break :outer;
                            }
                        }
                        if (mc.?.parent.len == 0 or std.mem.eql(u8, mc.?.parent, "?")) break;
                        mc = self.schemaClass(mc.?.parent);
                    }
                    break;
                }
                if (rc.?.parent.len == 0 or std.mem.eql(u8, rc.?.parent, "?")) break;
                rc = self.schemaClass(rc.?.parent);
            }
        }
        if (service_cls == null or service_method == null) {
            return respond(conn, 404, "text/plain", "not found", null);
        }
        const class_id = self.by_name.get(service_cls.?.name) orelse
            return respond(conn, 500, "text/plain", "rest service class not registered", null);

        var session = self.db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();

        const svc_obj = try tx.createRaw(class_id, 1, "");
        var host = try zom.scm.interp.Host.init(arena, self.db, &tx, self.schema, self.classes);
        var interp = zom.scm.interp.Interp{ .arena = arena, .host = &host };

        // Bind params: query string + urlencoded body, by name.
        // Class-typed params (DTOAgent) bind as a transient object
        // with the DTO's props set from matching form fields.
        var args: std.ArrayListUnmanaged(zom.scm.interp.Interp.Arg) = .empty;
        var dto_serials: std.ArrayListUnmanaged(u64) = .empty;
        for (service_method.?.method.params) |p| {
            var val: ?[]const u8 = null;
            var srcs = [_][]const u8{ query, body };
            for (&srcs) |src| {
                var it = std.mem.splitScalar(u8, src, '&');
                while (it.next()) |pair| {
                    const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
                    if (!std.ascii.eqlIgnoreCase(pair[0..eq], p.name)) continue;
                    val = pair[eq + 1 ..];
                    break;
                }
                if (val != null) break;
            }
            if (val) |v| {
                const dv = percentDecode(arena, v);
                // Type-aware scalar binding: Integer/Boolean params
                // parse (JADE is typed; the body compares numerically).
                if (std.ascii.eqlIgnoreCase(p.jade_type, "Integer")) {
                    const n = std.fmt.parseInt(i64, std.mem.trim(u8, dv, " \t"), 10) catch 0;
                    try args.append(arena, .{ .name = p.name, .value = .{ .int = n } });
                } else if (std.ascii.eqlIgnoreCase(p.jade_type, "Boolean")) {
                    try args.append(arena, .{ .name = p.name, .value = .{ .boolean = std.mem.eql(u8, dv, "true") } });
                } else {
                    try args.append(arena, .{ .name = p.name, .value = .{ .text = dv } });
                }
                continue;
            }
            // DTO-typed param: transient instance, props from form
            // fields by prop name. JADE scalar type names (mirrored
            // as builtin classes in the corpus) must NOT become
            // objects — they bind as text above or stay nil.
            const scalar_type = isScalarTypeName(p.jade_type);
            if (!scalar_type) {
                if (self.by_name.get(p.jade_type)) |dto_cid| {
                    const dto = try tx.createRaw(dto_cid, 1, "");
                    try dto_serials.append(arena, dto.serial);
                    for (self.classes) |*desc| {
                        if (desc.class_id != dto_cid) continue;
                        for (desc.properties) |prop| {
                            var pval: ?[]const u8 = null;
                            for (&srcs) |src| {
                                var it = std.mem.splitScalar(u8, src, '&');
                                while (it.next()) |pair| {
                                    const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
                                    if (!std.ascii.eqlIgnoreCase(pair[0..eq], prop.name)) continue;
                                    pval = pair[eq + 1 ..];
                                    break;
                                }
                                if (pval != null) break;
                            }
                            if (pval) |pv| {
                                interp.writeField(dto.serial, prop.name, .{ .text = percentDecode(arena, pv) }) catch {};
                            }
                        }
                        break;
                    }
                    try args.append(arena, .{ .name = p.name, .value = .{ .ref = dto.serial } });
                    continue;
                }
            }
            try args.append(arena, .{ .name = p.name, .value = .nil });
        }

        if (std.c.getenv("ZOM_DEBUG_REST") != null) {
            for (args.items) |a| std.debug.print("[rest-arg {s}={s}]\n", .{ a.name, switch (a.value) {
                .text => |t| t,
                .int => "INT",
                .ref => "REF",
                else => "?",
            } });
        }
        const result = interp.runMethod(service_cls.?.name, service_method.?.method.name, svc_obj.serial, args.items) catch {
            const msg = interp.err orelse "rest method failed";
            const body_out = try std.fmt.allocPrint(arena, "{s}", .{msg});
            // Error path leaks too: kill the service object + DTO
            // params before responding (staged rows die at rollback).
            tx.abort();
            return respond(conn, 500, "text/plain", body_out, null);
        };
        // Serialize BEFORE commit: DTO returns read transient
        // object state through the still-open transaction.
        var content_type: []const u8 = "text/plain";
        const out: []const u8 = switch (result) {
            .text => |t| t,
            .int => |v| try std.fmt.allocPrint(arena, "{d}", .{v}),
            .nil => "",
            .ref => |s| blk: {
                content_type = "application/json";
                break :blk try self.serializeDto(arena, &interp, s, 0);
            },
            else => "",
        };
        const status: u16 = interp.rest_status;
        // Request-scoped cleanup: the service object, DTO params, and
        // the returned DTO graph die with the request (transient in
        // JADE) — delete them before commit or every REST call
        // pollutes the db. Only DTO-prefixed classes in the result
        // graph — a durable object returned by a body stays put.
        var garbage: std.ArrayListUnmanaged(u64) = .empty;
        if (result == .ref) {
            try self.collectDtoGraph(arena, &interp, result.ref, &garbage, 0);
        }
        try garbage.append(arena, svc_obj.serial);
        for (dto_serials.items) |s| try garbage.append(arena, s);
        for (garbage.items) |s| {
            const cname = interp.classNameOf(s) catch continue;
            if (!std.mem.startsWith(u8, cname, "DTO") and s != svc_obj.serial) continue;
            tx.deleteBySerial(s) catch {};
        }
        const r = tx.commit() catch {
            return respond(conn, 500, "text/plain", "commit failed", null);
        };
        _ = r;
        // Extra headers from addResponseHeaderField.
        var extra: [16][2][]const u8 = undefined;
        var nextra: usize = 0;
        for (interp.resp_headers.items) |h| {
            if (nextra >= extra.len) break;
            extra[nextra] = h;
            nextra += 1;
        }
        return respondWithHeaders(conn, status, content_type, out, extra[0..nextra]);
    }

    /// The interactive .ddx form surface. GET /forms/<Form>: create
    /// the transient form (with controls), run `formLoad`, snapshot
    /// control state, render the layout with live options/values.
    /// POST /forms/<Form>/<event>: same re-materialization, posted
    /// control state applied (select index → listObject; fields →
    /// text), then the event method RUNS (btnSave_click → doSave →
    /// CommissionRateTA persists), transient graph deleted, commit,
    /// re-render. Round-trip state travels in the form fields —
    /// stateless, like JADE's client-side form post.
    fn serveForm(self: *Server, conn: net.Conn, fname: []const u8, event: ?[]const u8, body: []const u8) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        var arena_state = std.heap.ArenaAllocator.init(self.alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const class_id = self.by_name.get(fname) orelse
            return respond(conn, 404, "text/plain", "no such form class", null);

        var session = self.db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();

        const form_obj = try tx.createRaw(class_id, 1, "");
        var host = try zom.scm.interp.Host.init(arena, self.db, &tx, self.schema, self.classes);
        host.controller = self.controller;
        host.read_file = readFileIo;
        host.root_serial = self.rootSerialLocked();
        var interp = zom.scm.interp.Interp{ .arena = arena, .host = &host };
        // The form's TA graph lives across formLoad + event calls;
        // request-scoped cleanup (below) replaces the per-call sweep.
        interp.suppress_sweep = true;
        try interp.materializeFormControls(form_obj.serial);

        if (interp.hasMethod(fname, "formLoad")) {
            std.debug.print("[form-req {s} event={?s} form={d}]\n", .{ fname, event, form_obj.serial });
            _ = interp.runMethod(fname, "formLoad", form_obj.serial, &.{}) catch {
                const msg = interp.err orelse "formLoad failed";
                tx.abort();
                return respond(conn, 500, "text/plain", msg, null);
            };
        }

        var redirect_after: ?[]const u8 = null;
        // The page's CLICK HISTORY (`__clicks` — a hidden field the
        // renderer accumulates): each entry is one fired event plus
        // the control state posted with it. A stateless form re-
        // derives BOTH the cascades and the button mutations by
        // replaying exactly that sequence (btnAdd's TA move dies
        // with its request otherwise — the GUI state round-trips,
        // the TA state does not).
        const ClickEntry = struct { event: []const u8, kvs: []const [2][]const u8 };
        var click_history: std.ArrayListUnmanaged(ClickEntry) = .empty;
        {
            var it0 = std.mem.splitScalar(u8, body, '&');
            while (it0.next()) |pair| {
                const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
                if (!std.mem.eql(u8, pair[0..eq], "__clicks")) continue;
                const hist = percentDecode(arena, pair[eq + 1 ..]);
                var hit = std.mem.splitScalar(u8, hist, ';');
                while (hit.next()) |entry| {
                    if (entry.len == 0) continue;
                    var kvs: std.ArrayListUnmanaged([2][]const u8) = .empty;
                    var eit = std.mem.splitScalar(u8, entry, ',');
                    var ev_name: []const u8 = "";
                    while (eit.next()) |kv| {
                        const keq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
                        const k = kv[0..keq];
                        const v = percentDecode(arena, kv[keq + 1 ..]);
                        if (std.mem.eql(u8, k, "event")) {
                            ev_name = v;
                        } else {
                            try kvs.append(arena, .{ k, v });
                        }
                    }
                    if (ev_name.len > 0 and interp.hasMethod(fname, ev_name)) {
                        try click_history.append(arena, .{ .event = ev_name, .kvs = kvs.items });
                    }
                }
            }
        }
        var target_kvs: std.ArrayListUnmanaged([2][]const u8) = .empty;
        {
            var it1 = std.mem.splitScalar(u8, body, '&');
            while (it1.next()) |pair| {
                const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
                if (std.mem.eql(u8, pair[0..eq], "__clicks")) continue;
                try target_kvs.append(arena, .{ pair[0..eq], percentDecode(arena, pair[eq + 1 ..]) });
            }
        }
        if (event) |ev| {
            if (interp.findMethodPub(fname, ev) == null) {
                tx.abort();
                return respond(conn, 404, "text/plain", "no such event", null);
            }
            try click_history.append(arena, .{ .event = ev, .kvs = target_kvs.items });

            // Replay the full click sequence, then the target event
            // (it is the LAST history entry — the append above).
            var history_i: usize = 0;
            while (history_i < click_history.items.len) : (history_i += 1) {
                const entry = click_history.items[history_i];
                const is_target = history_i == click_history.items.len - 1;
                // Posted control state — WORKLIST FIXPOINT: a pending
                // selection applies only when its list EXISTS (formLoad
                // or an earlier replay populated it); each application
                // runs that control's own `_click` (the cascade
                // derivation — cmbCategory click fills lstRates,
                // lstRates click loads the agents), which may populate
                // the next list. Consumption order IS the user's
                // click order.
                {
                    var pending: std.ArrayListUnmanaged([2][]const u8) = .empty;
                    try pending.appendSlice(arena, entry.kvs);
                    var progress = true;
                    // Posted control state — WORKLIST FIXPOINT: a pending
                    // selection applies only when its list EXISTS (formLoad
                    while (progress) {
                        progress = false;
                        for (pending.items) |*pp| {
                            if (pp[0].len == 0) continue; // consumed
                            const cname = pp[0];
                            const cv = interp.readField(form_obj.serial, cname) catch {
                                pp[0] = "";
                                continue;
                            };
                            if (cv != .ref) {
                                pp[0] = "";
                                continue;
                            }
                            if (std.fmt.parseInt(i64, std.mem.trim(u8, pp[1], " \t"), 10)) |n| {
                                const st = interp.controlStateOf(cv.ref) orelse continue;
                                if (st.entries.items.len == 0) continue; // not populated yet
                                st.selected = if (n >= 1 and n <= @as(i64, @intCast(st.entries.items.len)))
                                    @as(?usize, @intCast(n - 1))
                                else
                                    null;
                                pp[0] = "";
                                progress = true;
                            } else |_| {
                                // Non-index value: a field control's text.
                                if (interp.ensureControlStatePub(cv.ref)) |st| {
                                    st.text = pp[1];
                                } else |_| {}
                                pp[0] = "";
                                progress = true;
                            }
                        }
                    }
                }
                if (is_target) {
                    _ = runFormEvent(arena, &interp, fname, form_obj.serial, entry.event) catch {
                        const msg = interp.err orelse "event failed";
                        tx.abort();
                        return respond(conn, 500, "text/plain", msg, null);
                    };
                    if (interp.unloaded_forms.contains(form_obj.serial)) {
                        redirect_after = "/forms";
                    }
                } else {
                    _ = runFormEvent(arena, &interp, fname, form_obj.serial, entry.event) catch {
                        if (std.c.getenv("ZOM_DEBUG_FORM") != null)
                            std.debug.print("[history {s} FAILED: {s}]\n", .{ entry.event, interp.err orelse "?" });
                        interp.err = null;
                        interp.cur_line = "";
                    };
                }
            }
        }

        // Snapshot control state (walk the class chain's control
        // refs; displayEntry methods render entry labels).
        var state_entries: std.ArrayListUnmanaged(zom.scm.ddx.StateEntry) = .empty;
        {
            var cur = self.schemaClass(fname);
            var hops: usize = 0;
            while (cur != null and hops < 128) : (hops += 1) {
                for (cur.?.refs) |r| {
                    const cv = interp.readField(form_obj.serial, r.name) catch continue;
                    if (cv != .ref) continue;
                    const st = interp.controlStateOf(cv.ref) orelse continue;
                    var snap = zom.scm.ddx.ControlSnapshot{
                        .text = st.text,
                        .enabled = st.enabled,
                        .checked = st.checked,
                    };
                    if (st.entries.items.len > 0) {
                        var opts: std.ArrayListUnmanaged(zom.scm.ddx.ControlOption) = .empty;
                        for (st.entries.items, 0..) |e, i| {
                            var label: []const u8 = e.text;
                            if (e.obj) |o| {
                                if (label.len == 0) label = try formEntryLabel(arena, &interp, fname, form_obj.serial, r.name, cv.ref, o, @intCast(i + 1));
                            }
                            try opts.append(arena, .{ .label = label, .selected = st.selected != null and st.selected.? == i });
                        }
                        snap.options = opts.items;
                    }
                    try state_entries.append(arena, .{ .name = r.name, .snap = snap });
                }
                if (cur.?.parent.len == 0 or std.mem.eql(u8, cur.?.parent, "?")) break;
                cur = self.schemaClass(cur.?.parent);
            }
        }
        const layout_form: ?*const zom.scm.ddx.Form = if (self.ddx_forms) |doc| doc.find(fname) else null;
        const state = zom.scm.ddx.FormState{ .controls = state_entries.items };
        // The page's click history (empty on GET; the POST path
        // accumulated it above) rides back as the __clicks field.
        var clicks_serialized: []const u8 = "";
        if (click_history.items.len > 0) {
            var cbuf: std.ArrayListUnmanaged(u8) = .empty;
            for (click_history.items, 0..) |*ce, ci| {
                if (ci > 0) try cbuf.appendSlice(arena, ";");
                try cbuf.appendSlice(arena, "event=");
                try cbuf.appendSlice(arena, ce.event);
                for (ce.kvs) |kv| {
                    try cbuf.appendSlice(arena, ",");
                    try cbuf.appendSlice(arena, kv[0]);
                    try cbuf.appendSlice(arena, "=");
                    try cbuf.appendSlice(arena, kv[1]);
                }
            }
            clicks_serialized = cbuf.items;
        }

        if (redirect_after) |loc| {
            // Transient graph dies at abort — unloadForm discards.
            tx.abort();
            return respondLoc(conn, 302, "text/html", "", null, loc);
        }

        var html: []const u8 = "";
        if (layout_form) |f| {
            html = try zom.scm.ddx.renderFormHtmlState(arena, f, &state, clicks_serialized);
        } else {
            html = try std.fmt.allocPrint(arena, "<!doctype html><html><body><pre>", .{});
            for (state_entries.items) |*e| {
                html = try std.fmt.allocPrint(arena, "{s}{s}: text={s} enabled={} options={d}\n", .{ html, e.name, e.snap.text, e.snap.enabled, e.snap.options.len });
            }
            html = try std.fmt.allocPrint(arena, "{s}</pre></body></html>", .{html});
        }

        if (event != null) {
            // Request-scoped transients die before commit: forms,
            // controls, and the TA graph (JADE transient semantics —
            // doSave's persistent writes stay: only CREATED rows of
            // transient classes are deleted).
            var garbage: std.ArrayListUnmanaged(u64) = .empty;
            var cit = tx.created.iterator();
            while (cit.next()) |ent| {
                const cname = interp.classNameOf(ent.key_ptr.*) catch continue;
                if (std.c.getenv("ZOM_DEBUG_FORM") != null) {
                    std.debug.print("[created {d} {s}]\n", .{ ent.key_ptr.*, cname });
                    if (std.mem.endsWith(u8, cname, "TA")) {
                        if (interp.readField(ent.key_ptr.*, "allErrors") catch null) |ev| {
                            if (ev == .seq) {
                                const ms = interp.collectionMembers(ev) catch &.{};
                                std.debug.print("[ta {d} allErrors: {d}]\n", .{ ent.key_ptr.*, ms.len });
                            }
                        }
                    }
                }
                if (interp.classIsFormControlPub(cname) or
                    std.mem.endsWith(u8, cname, "TA") or std.mem.endsWith(u8, cname, "TI"))
                {
                    try garbage.append(arena, ent.key_ptr.*);
                }
            }
            for (garbage.items) |s| tx.deleteBySerial(s) catch {};
            _ = tx.commit() catch {
                return respond(conn, 500, "text/plain", "commit failed", null);
            };
        } else {
            // GET never persists — formLoad's transient writes die.
            tx.abort();
        }
        return respond(conn, 200, "text/html; charset=utf-8", html, null);
    }

    /// Run one form event method: click handlers name the FIRING
    /// control (`btnAdd_click(btn: ErewhonButton)`,
    /// `cmbCategory_click(combobox: ErewhonComboBox)`) — bound from
    /// the event name's control prefix (cmbCategory_click ←
    /// self.cmbCategory); name-matched form refs win when present.
    fn runFormEvent(
        arena: std.mem.Allocator,
        interp: *zom.scm.interp.Interp,
        fname: []const u8,
        form_serial: u64,
        ev_name: []const u8,
    ) !zom.scm.interp.Value {
        const found = interp.findMethodPub(fname, ev_name) orelse return error.NoSuchEvent;
        var event_ctrl: u64 = 0;
        if (std.mem.lastIndexOfScalar(u8, ev_name, '_')) |us| {
            if (interp.readField(form_serial, ev_name[0..us]) catch null) |cv| {
                if (cv == .ref) event_ctrl = cv.ref;
            }
        }
        var args: std.ArrayListUnmanaged(zom.scm.interp.Interp.Arg) = .empty;
        for (found.method.params) |p| {
            var v: zom.scm.interp.Value = .nil;
            if (interp.readField(form_serial, p.name) catch null) |cv| {
                if (cv == .ref) v = cv;
            } else if (event_ctrl != 0) {
                v = .{ .ref = event_ctrl };
            }
            try args.append(arena, .{ .name = p.name, .value = v });
        }
        return try interp.runMethod(fname, ev_name, form_serial, args.items);
    }

    /// One list/combo entry's display label: the form's
    /// `<control>_displayEntry` method when present (JADE's
    /// per-control rendering), else the object's `name`, else a
    /// serial placeholder.
    fn formEntryLabel(
        arena: std.mem.Allocator,
        interp: *zom.scm.interp.Interp,
        fname: []const u8,
        form_serial: u64,
        ctrl_name: []const u8,
        ctrl_serial: u64,
        obj_serial: u64,
        index: i64,
    ) ![]const u8 {
        const mname = try std.fmt.allocPrint(arena, "{s}_displayEntry", .{ctrl_name});
        if (interp.findMethodPub(fname, mname)) |found| {
            var args: std.ArrayListUnmanaged(zom.scm.interp.Interp.Arg) = .empty;
            for (found.method.params) |p| {
                var v: zom.scm.interp.Value = .nil;
                if (std.ascii.eqlIgnoreCase(p.jade_type, "Integer")) {
                    v = .{ .int = index };
                } else if (std.mem.indexOf(u8, p.name, "obj") != null) {
                    v = .{ .ref = obj_serial };
                } else {
                    v = .{ .ref = ctrl_serial };
                }
                try args.append(arena, .{ .name = p.name, .value = v });
            }
            if (interp.runMethod(fname, mname, form_serial, args.items)) |res| {
                if (res == .text and res.text.len > 0) return res.text;
                if (std.c.getenv("ZOM_DEBUG_FORM") != null)
                    std.debug.print("[displayEntry {s} -> {s}]\n", .{ mname, @tagName(res) });
            } else |_| {
                if (std.c.getenv("ZOM_DEBUG_FORM") != null)
                    std.debug.print("[displayEntry {s} FAILED: {s}]\n", .{ mname, interp.err orelse "?" });
                interp.err = null;
                interp.cur_line = "";
            }
        }
        if (interp.readField(obj_serial, "name")) |nv| {
            if (nv == .text and nv.text.len > 0) return nv.text;
        } else |_| {
            interp.err = null;
            interp.cur_line = "";
        }
        return std.fmt.allocPrint(arena, "object {d}", .{obj_serial});
    }

    /// Collect the returned DTO graph (array members + nested ref
    /// props) for request-scoped cleanup.
    fn collectDtoGraph(
        self: *Server,
        arena: std.mem.Allocator,
        interp: *zom.scm.interp.Interp,
        serial: u64,
        out: *std.ArrayListUnmanaged(u64),
        depth: usize,
    ) !void {
        if (depth > 6) return;
        try out.append(arena, serial);
        if (interp.array_members.get(serial)) |ms| {
            for (ms.items) |m| try self.collectDtoGraph(arena, interp, m, out, depth + 1);
            return;
        }
        const cname = interp.classNameOf(serial) catch return;
        for (self.classes) |*desc| {
            if (!std.mem.eql(u8, desc.name, cname)) continue;
            for (desc.properties) |p| {
                const v = interp.readField(serial, p.name) catch continue;
                if (v == .ref) try self.collectDtoGraph(arena, interp, v.ref, out, depth + 1);
            }
            break;
        }
    }

    /// True when the object's schema class chain roots in an
    /// ObjectArray (JADE Array) — serializes as a JSON array even
    /// when empty.
    fn isArrayClass(self: *Server, cname: []const u8) bool {
        var rc = self.schemaClass(cname);
        var hops: usize = 0;
        while (rc != null and hops < 128) : (hops += 1) {
            if (std.mem.eql(u8, rc.?.name, "ObjectArray") or
                std.mem.eql(u8, rc.?.name, "Array") or
                std.mem.endsWith(u8, rc.?.name, "ObjArray")) return true;
            if (rc.?.parent.len == 0 or std.mem.eql(u8, rc.?.parent, "?")) break;
            rc = self.schemaClass(rc.?.parent);
        }
        return false;
    }

    /// Serialize a DTO return: ObjectArray refs become JSON arrays
    /// (membership from the interpreter's Array map), plain objects
    /// serialize their registered properties. Refs nest up to depth 4.
    fn serializeDto(
        self: *Server,
        arena: std.mem.Allocator,
        interp: *zom.scm.interp.Interp,
        serial: u64,
        depth: usize,
    ) ![]const u8 {
        if (depth > 4) return "null";
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        const cname0 = interp.classNameOf(serial) catch "?";
        const is_arr = self.isArrayClass(cname0);
        if (is_arr or interp.array_members.get(serial) != null) {
            const members: std.ArrayListUnmanaged(u64) =
                if (interp.array_members.get(serial)) |m| m else .empty;
            try buf.append(arena, '[');
            for (members.items, 0..) |m, i| {
                if (i > 0) try buf.append(arena, ',');
                const elem = try self.serializeDto(arena, interp, m, depth + 1);
                try buf.appendSlice(arena, elem);
            }
            try buf.append(arena, ']');
            return buf.items;
        }
        try buf.append(arena, '{');
        const cname = interp.classNameOf(serial) catch "?";
        for (self.classes) |*desc| {
            if (!std.mem.eql(u8, desc.name, cname)) continue;
            var first = true;
            for (desc.properties) |p| {
                const v = interp.readField(serial, p.name) catch continue;
                if (!first) try buf.append(arena, ',');
                first = false;
                const key = try jsonEscape(arena, p.name);
                try buf.appendSlice(arena, key);
                try buf.appendSlice(arena, ":");
                switch (v) {
                    .text => |t| try buf.appendSlice(arena, try jsonEscape(arena, t)),
                    .int => |n| {
                        var nb: [24]u8 = undefined;
                        try buf.appendSlice(arena, std.fmt.bufPrint(&nb, "{d}", .{n}) catch unreachable);
                    },
                    .boolean => |b| try buf.appendSlice(arena, if (b) "true" else "false"),
                    .ref => |s| {
                        const nested = try self.serializeDto(arena, interp, s, depth + 1);
                        try buf.appendSlice(arena, nested);
                    },
                    else => try buf.appendSlice(arena, "null"),
                }
            }
            break;
        }
        try buf.append(arena, '}');
        return buf.items;
    }

    fn schemaClass(self: *Server, name: []const u8) ?*const zom.scm.ir.Class {
        for (self.schema.classes) |*c| {
            if (std.mem.eql(u8, c.name, name)) return c;
        }
        return null;
    }

    fn handleRequest(
        self: *Server,
        conn: net.Conn,
        method: []const u8,
        path: []const u8,
        query: []const u8,
        body: []const u8,
        cookie: []const u8,
        accept: []const u8,
    ) !void {
        // Static assets.
        if (std.mem.startsWith(u8, path, "/assets/")) {
            return self.serveAsset(conn, path);
        }
        // .ddx form pages: /forms (index), /forms/<FormName> (GET:
        // run formLoad + render live state) and /forms/<FormName>/<event>
        // (POST: apply posted control state, run the event method,
        // commit, re-render). Static layout fallback when the form's
        // class is not registered (no sources → no behavior).
        if (self.ddx_forms) |doc| {
            if (std.mem.eql(u8, path, "/forms")) {
                const html = try zom.scm.ddx.renderIndexHtml(self.alloc, doc);
                return respond(conn, 200, "text/html; charset=utf-8", html, null);
            }
            if (std.mem.startsWith(u8, path, "/forms/") and path.len > 7) {
                const rest = path[7..];
                var fname = rest;
                var event: ?[]const u8 = null;
                if (std.mem.indexOfScalar(u8, rest, '/')) |sl| {
                    fname = rest[0..sl];
                    event = rest[sl + 1 ..];
                }
                const has_class = blk: {
                    if (self.schemaClass(fname) == null) break :blk false;
                    break :blk self.by_name.get(fname) != null;
                };
                if (has_class) {
                    return self.serveForm(conn, fname, event, body);
                }
                if (event == null) {
                    if (doc.find(fname)) |f| {
                        const html = try zom.scm.ddx.renderFormHtml(self.alloc, f);
                        return respond(conn, 200, "text/html; charset=utf-8", html, null);
                    }
                }
                return respond(conn, 404, "text/plain", "no such form", null);
            }
        }
        // Route match: JADE "VIEW" ≙ GET; params bind from the query.
        // Parameterized routes (addViewWithParameters("/content", …,
        // "contentID")) match pattern + "/" + one segment per param.
        const is_post = std.mem.eql(u8, method, "POST");
        var matched: ?*const zom.scm.ir.Route = null;
        var path_params: [4][]const u8 = undefined;
        var path_param_names: [4][]const u8 = undefined;
        var n_path_params: usize = 0;
        for (self.routes) |*r| {
            const verb_ok = if (is_post)
                std.mem.eql(u8, r.verb, "POST")
            else
                std.mem.eql(u8, r.verb, "VIEW") or std.mem.eql(u8, r.verb, "GET");
            if (!verb_ok) continue;
            if (std.mem.eql(u8, r.pattern, path)) {
                matched = r;
                break;
            }
        }
        if (matched == null) {
            outer: for (self.routes) |*r| {
                const verb_ok = if (is_post)
                    std.mem.eql(u8, r.verb, "POST")
                else
                    std.mem.eql(u8, r.verb, "VIEW") or std.mem.eql(u8, r.verb, "GET");
                if (!verb_ok) continue;
                if (r.params.len == 0 or r.params.len > path_params.len) continue;
                if (!std.mem.startsWith(u8, path, r.pattern)) continue;
                if (path.len <= r.pattern.len + 1 or path[r.pattern.len] != '/') continue;
                var seg_it = std.mem.splitScalar(u8, path[r.pattern.len + 1 ..], '/');
                var segs: [4][]const u8 = undefined;
                var nseg: usize = 0;
                while (seg_it.next()) |seg| {
                    if (seg.len == 0) continue;
                    if (nseg >= segs.len) continue :outer;
                    segs[nseg] = seg;
                    nseg += 1;
                }
                if (nseg != r.params.len) continue;
                matched = r;
                for (r.params, 0..) |p, pi| {
                    path_param_names[pi] = p;
                    path_params[pi] = segs[pi];
                }
                n_path_params = nseg;
                break;
            }
        }
        const route = matched orelse {
            // JadeRestService surface: /rest/<name> (or a bare
            // /<name> when no Orb route claims it) dispatches to the
            // verb-prefix method (postCreateAlbum ← POST CreateAlbum).
            var rest_name: []const u8 = "";
            if (std.mem.startsWith(u8, path, "/rest/") and path.len > 6) {
                rest_name = path[6..];
            } else if (path.len > 1 and std.mem.indexOfScalar(u8, path[1..], '/') == null) {
                rest_name = path[1..];
            }
            if (rest_name.len > 0) {
                return self.serveRest(conn, method, rest_name, query, body);
            }
            return respond(conn, 404, "text/plain", "not found", null);
        };

        // Session cookie → user.
        var session_token: []const u8 = "";
        {
            var it = std.mem.splitScalar(u8, cookie, ';');
            while (it.next()) |pair| {
                const p = std.mem.trim(u8, pair, " ");
                const eq = std.mem.indexOfScalar(u8, p, '=') orelse continue;
                if (std.mem.eql(u8, p[0..eq], "orbsid")) session_token = p[eq + 1 ..];
            }
        }

        // SSE: live regions upgrade to an event stream (the client
        // EventSource contract). Dispatched BEFORE the request lock —
        // sseRender takes it per re-render (no nesting).
        if (!is_post and std.mem.indexOf(u8, accept, "text/event-stream") != null) {
            var sess_user: ?u64 = null;
            if (session_token.len > 0) {
                self.mutex.lock();
                sess_user = self.sessions.get(session_token);
                self.mutex.unlock();
            }
            return self.sseStream(conn, route, sess_user, session_token);
        }

        // Whole-request lock: the interpreter + one writer tx.
        self.mutex.lock();
        defer self.mutex.unlock();

        var arena_state = std.heap.ArenaAllocator.init(self.alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const handler_class = route.handler_class;
        const class_id = self.by_name.get(handler_class) orelse {
            return respond(conn, 500, "text/plain", "route class not registered", null);
        };

        var session = self.db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();

        var req_ctx = ReqCtx{ .server = self };
        if (session_token.len > 0) {
            req_ctx.session_user = self.sessions.get(session_token);
        }
        // The route object and its ViewController live in this tx.
        const route_obj = try tx.createRaw(class_id, 1, "");
        req_ctx.route_serial = route_obj.serial;
        const vc_class = self.by_name.get("ViewController") orelse 0;
        if (vc_class != 0) {
            // Logged-in requests materialize a WORKING COPY of the
            // session's ViewController (JADE app.viewController: one
            // per WebSession — its scalar state outlives the request
            // via the durable row). Anonymous requests keep the
            // per-request instance.
            if (req_ctx.session_user != null and session_token.len > 0) {
                req_ctx.vc_serial = try self.sessionViewCtrl(&tx, session_token, vc_class, &req_ctx);
            }
            if (req_ctx.vc_serial == 0) {
                req_ctx.vc_serial = (try tx.createRaw(vc_class, 1, "")).serial;
            }
        }

        var host = try zom.scm.interp.Host.init(arena, self.db, &tx, self.schema, self.classes);
        host.controller = self.controller;
        host.read_file = readFileIo;
        host.root_serial = blk: {
            const root_class = self.by_name.get("Root") orelse break :blk 0;
            const existing = try tx.allInstancesRaw(root_class, arena);
            if (existing.len > 0) break :blk existing[0];
            break :blk (try tx.createRaw(root_class, 1, "")).serial;
        };
        var orb = orb_host;
        orb.ctx = &req_ctx;
        host.orb = &orb;

        var interp = zom.scm.interp.Interp{ .arena = arena, .host = &host };
        req_ctx.interp = &interp;

        // Route params AND form fields bind to same-named route
        // attributes (JADE Orb submits every form field by name).
        const param_source = if (is_post) body else query;
        for (route.params) |p| {
            // Path segments take precedence over query values.
            var bound = false;
            for (path_param_names[0..n_path_params], path_params[0..n_path_params]) |pn, pv| {
                if (std.mem.eql(u8, pn, p)) {
                    interp.writeField(route_obj.serial, p, .{ .text = pv }) catch {};
                    bound = true;
                }
            }
            if (bound) continue;
            const v = queryValue(param_source, p) orelse continue;
            interp.writeField(route_obj.serial, p, .{ .text = percentDecode(arena, v) }) catch {};
        }
        if (is_post) {
            var fit = std.mem.splitScalar(u8, body, '&');
            while (fit.next()) |pair| {
                const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
                const key = pair[0..eq];
                const val = pair[eq + 1 ..];
                var known_param = false;
                for (route.params) |p| {
                    if (std.mem.eql(u8, p, key)) known_param = true;
                }
                if (known_param) continue;
                interp.writeField(route_obj.serial, key, .{ .text = percentDecode(arena, val) }) catch {
                    // Unknown fields are ignored (progress forms, CSRF
                    // tokens, client chrome).
                };
            }
        }

        var result: zom.scm.interp.Value = .nil;
        // IOrbRoute phase semantics (verb-independent): execute()
        // runs on EVERY hit (Dealer seats players on GET /); its
        // success COMMITS the request tx (JADE methods are `updating`
        // — the explicit commitTransaction inside is depth-counted).
        // Render-only routes skip straight to render(Success).
        // Execute failures render the error branch (myError) and
        // roll back — partial writes must not persist.
        var commit_request = false;
        if (interp.hasMethod(handler_class, "execute")) {
            const ex = interp.runMethod(handler_class, "execute", route_obj.serial, &.{}) catch |e| blk: {
                std.debug.print("jizz serve: execute() failed: {any}: {s}\n", .{ e, interp.err orelse "?" });
                interp.err = null;
                break :blk zom.scm.interp.Value{ .int = 0 };
            };
            // IOrbRoute: Failure(0) → render the error branch and
            // roll back; anything else (Success(1), the nil returned
            // by `return inheritMethod()`, literal values) COMMITS —
            // JADE `updating` methods commit at method exit.
            commit_request = !(ex == .int and ex.int == 0);
            result = interp.runMethod(handler_class, "render", route_obj.serial, &.{
                .{ .name = "executeResult", .value = ex },
            }) catch |e| {
                return self.fail(conn, e, interp.err);
            };
        } else {
            result = interp.runMethod(handler_class, "render", route_obj.serial, &.{
                .{ .name = "executeResult", .value = .{ .int = 1 } },
            }) catch |e| {
                std.debug.print("jizz serve: render({s}) failed: {any}: {s}\n", .{ handler_class, e, interp.err orelse "?" });
                return self.fail(conn, e, interp.err);
            };
        }

        // Session cookie changes (BEFORE the redirect branch — login
        // redirects must carry Set-Cookie).
        var set_cookie: ?[]const u8 = null;
        if (req_ctx.new_session) |user_serial| {
            // A login REPLACES the request's own cookie session: the
            // old token's rows die now (register → login on one
            // browser must not orphan the register-time session VC
            // row). Other browsers keep their own cookies/sessions.
            if (session_token.len > 0) {
                if (self.vc_rows.get(session_token)) |old_vc| tx.deleteBySerial(old_vc) catch {};
                _ = self.vc_rows.remove(session_token);
                if (self.session_rows.get(session_token)) |old_row| tx.deleteBySerial(old_row) catch {};
                _ = self.session_rows.remove(session_token);
                _ = self.sessions.remove(session_token);
                req_ctx.vc_working = false; // the old session's working copy must not copy onto the new row
            }
            var token_buf: [16]u8 = undefined;
            zom.fillRandomBytes(&token_buf);
            const token = std.fmt.allocPrint(arena, "{x}", .{&token_buf}) catch "";
            if (token.len > 0) {
                try self.sessions.put(self.alloc, try self.alloc.dupe(u8, token), user_serial);
                set_cookie = std.fmt.allocPrint(arena, "orbsid={s}; Path=/; HttpOnly", .{token}) catch null;
                // DURABLE: the row commits with the request (restarts
                // keep the cookie valid).
                if (self.session_class_id != 0) {
                    if (tx.createRaw(self.session_class_id, 1, "") catch null) |row| {
                        setSessionProp(&tx, row.serial, "token", .{ .text = token }) catch {};
                        setSessionProp(&tx, row.serial, "user", .{ .reference = .{ .database_id = self.db.db_id, .serial = user_serial } }) catch {};
                        try self.session_rows.put(self.alloc, try self.alloc.dupe(u8, token), row.serial);
                        // JADE initApp's `create app.viewController
                        // transient`: the session's ViewController is
                        // born WITH the session and dies with it. The
                        // DURABLE row is the resting state; requests
                        // materialize working copies of it. The
                        // pre-render anonymous instance is scaffolding
                        // — discard it with the route.
                        const vc_class0 = self.by_name.get("ViewController") orelse 0;
                        if (vc_class0 != 0) {
                            if (req_ctx.vc_serial != 0 and !req_ctx.vc_working) {
                                tx.deleteBySerial(req_ctx.vc_serial) catch {};
                            }
                            const vc_row = (try tx.createRaw(vc_class0, 1, "")).serial;
                            req_ctx.vc_session_row = vc_row;
                            req_ctx.vc_pending_link = true;
                            req_ctx.vc_pending_token = token;
                            if (self.vc_link_pid != 0) {
                                setSessionProp(&tx, row.serial, "vc", .{ .reference = .{ .database_id = self.db.db_id, .serial = vc_row } }) catch {};
                            }
                        }
                    }
                }
            }
        } else if (req_ctx.session_end and session_token.len > 0) {
            _ = self.sessions.remove(session_token);
            set_cookie = "orbsid=; Path=/; Max-Age=0";
            // The session-owned ViewController dies with the session.
            if (self.vc_rows.get(session_token)) |vc_row| {
                tx.deleteBySerial(vc_row) catch {};
            }
            _ = self.vc_rows.remove(session_token);
            req_ctx.vc_working = false; // nothing to copy back
            // Delete the durable row.
            if (self.session_class_id != 0) {
                if (self.session_rows.get(session_token)) |row_serial| {
                    tx.deleteBySerial(row_serial) catch {};
                }
                _ = self.session_rows.remove(session_token);
                const rows = tx.allInstancesRaw(self.session_class_id, arena) catch &.{};
                for (rows) |r| {
                    if (readSessionToken(&tx, r, arena)) |tok| {
                        if (std.mem.eql(u8, tok, session_token)) {
                            tx.deleteBySerial(r) catch {};
                        }
                    }
                }
            }
        }

        // Response: redirect > body.
        if (req_ctx.redirect_url) |url| {
            try self.finishTx(commit_request, &tx, &req_ctx);
            return respondLoc(conn, 302, "text/plain", "", set_cookie, url);
        }

        try self.finishTx(commit_request, &tx, &req_ctx);

        switch (result) {
            .text => |html| try respond(conn, 200, "text/html; charset=utf-8", html, set_cookie),
            .nil => try respond(conn, 204, "text/html", "", set_cookie),
            else => try respond(conn, 200, "text/html; charset=utf-8", "(non-html render result)", set_cookie),
        }
    }

    /// Transient discipline: non-committing requests need nothing —
    /// the armed `defer tx.deinit()` aborts (rolls back) the request
    /// tx (route/view/transient objects vanish). Committing requests
    /// (execute() returned Success) delete the route object
    /// (cascading its collections) and COMMIT; the defer's deinit on
    /// a committed tx is the documented-safe pattern. NEVER deinit
    /// manually here — the defer is armed.
    ///
    /// Session requests: the bound VC is a WORKING COPY of the
    /// session's durable row. Its scalar state is copied back to the
    /// row BEFORE deletion (setDynamic only — reference props are
    /// never copied, so the resting row never carries an edge into
    /// the deleted route; updateRaw cannot express that clear because
    /// preserveDynamicProps re-splices staged dynamic properties).
    /// The working copy itself is deleted WITH the route: created-
    /// then-deleted objects leave no edges to validate.
    fn finishTx(self: *Server, commit_request: bool, tx: *zom.Transaction, ctx: *ReqCtx) !void {
        if (!commit_request) return;
        if (ctx.vc_working and ctx.vc_serial != 0 and ctx.vc_session_row != 0) {
            self.copyBackSessionVc(tx, ctx.vc_serial, ctx.vc_session_row);
        }
        if (ctx.vc_serial != 0) tx.deleteBySerial(ctx.vc_serial) catch {};
        tx.deleteBySerial(ctx.route_serial) catch {};
        const result = try tx.commit();
        if (ctx.vc_pending_link and result == .committed) {
            if (ctx.vc_pending_token) |tok| {
                try self.vc_rows.put(self.alloc, try self.alloc.dupe(u8, tok), ctx.vc_session_row);
            }
        }
        _ = self.generation.fetchAdd(1, .monotonic);
    }

    /// Copy the working copy's SCALAR dynamic properties onto the
    /// session's durable row (its resting state between requests).
    /// Reference properties are skipped: the resting row must never
    /// hold an edge into a per-request object (the route is deleted
    /// in the same commit; a surviving edge would fail validation).
    /// Collection-valued props are skipped with it — session VC
    /// scalar state only.
    fn copyBackSessionVc(self: *Server, tx: *zom.Transaction, working: u64, row: u64) void {
        _ = self;
        const cls = tx.readRaw(working) catch return;
        const props = tx.db.registry.dynamicPropertiesOf(cls.class_id);
        for (props) |p| {
            if (p.kind == .reference) continue;
            const v = (tx.getDynamic(working, p.property_id) catch null) orelse continue;
            tx.setDynamic(row, p.property_id, v) catch continue;
        }
    }

    /// The session's ViewController for `token` (JADE
    /// app.viewController): resolve the session's DURABLE VC row —
    /// the in-memory map, else the JizzSession.vc link, else a fresh
    /// create linked from the session row — then materialize a
    /// WORKING COPY of it for this request's transaction and return
    /// that serial (the interpreter binds app.viewController to it).
    /// Returns 0 when no VC applies.
    fn sessionViewCtrl(self: *Server, tx: *zom.Transaction, token: []const u8, vc_class: u64, ctx: *ReqCtx) !u64 {
        // 1. In-memory map (verified readable — logout may race).
        var vc_row: u64 = 0;
        if (self.vc_rows.get(token)) |serial| {
            if (tx.readRaw(serial)) |_| {
                vc_row = serial;
            } else |_| {}
        }
        // 2. The durable JizzSession.vc link (an earlier commit or a
        // restart recorded it).
        if (vc_row == 0 and self.vc_link_pid != 0) {
            if (self.session_rows.get(token)) |row_serial| {
                if (tx.getDynamic(row_serial, self.vc_link_pid) catch null) |v| {
                    if (v == .reference and (tx.readRaw(v.reference.serial) catch null) != null) {
                        vc_row = v.reference.serial;
                        try self.vc_rows.put(self.alloc, try self.alloc.dupe(u8, token), vc_row);
                    }
                }
            }
        }
        // 3. Create the session's own durable VC row, linked from its
        // JizzSession row (survives restarts like the token row). The
        // token→row map entry is cached by finishTx after the commit
        // (vc_pending_link) — never here: this tx may roll back.
        if (vc_row == 0) {
            vc_row = (try tx.createRaw(vc_class, 1, "")).serial;
            if (self.vc_link_pid != 0) {
                if (self.session_rows.get(token)) |row_serial| {
                    tx.setDynamic(row_serial, self.vc_link_pid, .{ .reference = .{ .database_id = self.db.db_id, .serial = vc_row } }) catch {};
                }
            }
            ctx.vc_pending_link = true;
            ctx.vc_pending_token = token;
        }
        // Materialize the working copy: a fresh instance carrying the
        // row's scalar state (references are NOT copied — the route
        // it pointed at is gone; the app re-points it per request).
        const working = (try tx.createRaw(vc_class, 1, "")).serial;
        const props = tx.db.registry.dynamicPropertiesOf(vc_class);
        for (props) |p| {
            if (p.kind == .reference) continue;
            const v = (tx.getDynamic(vc_row, p.property_id) catch null) orelse continue;
            tx.setDynamic(working, p.property_id, v) catch {};
        }
        ctx.vc_session_row = vc_row;
        ctx.vc_working = true;
        return working;
    }

    fn fail(self: *Server, conn: net.Conn, e: anyerror, msg: ?[]const u8) !void {
        _ = self;
        std.debug.print("jizz serve: {any}: {s}\n", .{ e, msg orelse "?" });
        const text = std.fmt.allocPrintSentinel(std.heap.page_allocator, "jizz: {any}: {s}", .{ e, msg orelse "?" }, 0) catch "error";
        return respond(conn, 500, "text/plain", text, null);
    }

    // ------------------------------------------------------------------
    // SSE (live channels)
    // ------------------------------------------------------------------

    const MemberFrag = struct { id: u64, html: []const u8 };

    /// Re-render a live route once: run its render method (fresh tx,
    /// rolled back), capture the liveUpdate channel, render each
    /// member fragment into CALLER-OWNED memory.
    fn sseRender(self: *Server, route: *const zom.scm.ir.Route, session_user: ?u64, token: []const u8, out_alloc: std.mem.Allocator) ![]MemberFrag {
        self.mutex.lock();
        defer self.mutex.unlock();
        var arena_state = std.heap.ArenaAllocator.init(self.alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const class_id = self.by_name.get(route.handler_class) orelse return error.RouteClassMissing;
        var session = self.db.session();
        defer session.deinit();
        var tx = try session.begin(.read_write);
        defer tx.deinit();

        var req_ctx = ReqCtx{ .server = self, .session_user = session_user };
        const route_obj = try tx.createRaw(class_id, 1, "");
        req_ctx.route_serial = route_obj.serial;
        if (self.by_name.get("ViewController")) |vc_class| {
            // The session-owned VC when the cookie has one (re-render
            // sees the session's view state); the tx rolls back, so a
            // fresh instance is fine otherwise.
            if (token.len > 0) {
                req_ctx.vc_serial = self.sessionViewCtrl(&tx, token, vc_class, &req_ctx) catch 0;
            }
            if (req_ctx.vc_serial == 0) {
                req_ctx.vc_serial = (try tx.createRaw(vc_class, 1, "")).serial;
            }
        }
        var host = try zom.scm.interp.Host.init(arena, self.db, &tx, self.schema, self.classes);
        host.controller = self.controller;
        host.read_file = readFileIo;
        host.root_serial = self.cached_root;
        var orb = orb_host;
        orb.ctx = &req_ctx;
        host.orb = &orb;
        var interp = zom.scm.interp.Interp{ .arena = arena, .host = &host };
        req_ctx.interp = &interp;

        _ = interp.runMethod(route.handler_class, "render", route_obj.serial, &.{
            .{ .name = "executeResult", .value = .{ .int = 1 } },
        }) catch {
            return error.RenderFailed;
        };
        const tmpl = req_ctx.live_template orelse return error.NoChannel;
        const members = req_ctx.live_members[0..req_ctx.live_n];
        const frags = try out_alloc.alloc(MemberFrag, members.len);
        for (members, 0..) |m, i| {
            const html = try self.renderTemplateCtx(&req_ctx, tmpl, m);
            frags[i] = .{ .id = m, .html = try out_alloc.dupe(u8, html) };
        }
        return frags;
    }

    fn writeEvent(conn: net.Conn, name: []const u8, data: []const u8) !void {
        var head: [64]u8 = undefined;
        const head_str = std.fmt.bufPrint(&head, "event: {s}\ndata: ", .{name}) catch return error.NameTooLong;
        try conn.sendAll(head_str);
        // SSE multi-line data: each line needs its own `data: ` prefix.
        var rest_data = data;
        while (std.mem.indexOfScalar(u8, rest_data, '\n')) |nl| {
            try conn.sendAll(rest_data[0..nl]);
            try conn.sendAll("\ndata: ");
            rest_data = rest_data[nl + 1 ..];
        }
        try conn.sendAll(rest_data);
        try conn.sendAll("\n\n");
    }

    /// The live event stream: initial sync (one add with every member
    /// fragment — SILENT, the page render already has state), then on
    /// every generation bump re-render and diff by member id.
    fn sseStream(self: *Server, conn: net.Conn, route: *const zom.scm.ir.Route, session_user: ?u64, token: []const u8) !void {
        // SSE response headers (before any event data).
        try conn.sendAll("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream; charset=utf-8\r\nCache-Control: no-cache\r\nConnection: keep-alive\r\n\r\n");

        var gen_seen = self.generation.load(.monotonic);
        var last: []MemberFrag = &.{};
        var last_alloc_state: ?std.heap.ArenaAllocator = null;
        defer if (last_alloc_state) |*a| a.deinit();

        // Initial sync is silent: the page's live region already
        // carries the rendered state; only diffs stream from here.
        last = try self.sseRender(route, session_user, token, self.alloc);
        {
            var a = std.heap.ArenaAllocator.init(self.alloc);
            defer a.deinit();
            const init = try a.allocator().alloc(MemberFrag, last.len);
            for (last, 0..) |f, i| init[i] = .{ .id = f.id, .html = try a.allocator().dupe(u8, f.html) };
            last_alloc_state = a;
            last = init;
        }
        _ = &last_alloc_state;

        var beats: usize = 0;
        while (beats < 600) {
            zom.sleepMs(500);
            const gen = self.generation.load(.monotonic);
            if (gen == gen_seen) {
                beats += 1;
                if (beats % 40 == 0) writeEvent(conn, "beat", "") catch return;
                continue;
            }
            gen_seen = gen;
            beats = 0;
            // Re-render into fresh memory, diff, swap.
            var arena_state = std.heap.ArenaAllocator.init(self.alloc);
            const next = self.sseRender(route, session_user, token, arena_state.allocator()) catch |e| {
                std.debug.print("jizz sse: re-render failed: {any}\n", .{e});
                arena_state.deinit();
                continue;
            };
            // Adds + updates.
            for (next) |nf| {
                var found = false;
                for (last) |of| {
                    if (of.id == nf.id) {
                        found = true;
                        if (!std.mem.eql(u8, of.html, nf.html)) {
                            writeEvent(conn, "update", nf.html) catch {
                                arena_state.deinit();
                                return;
                            };
                        }
                        break;
                    }
                }
                if (!found) {
                    writeEvent(conn, "add", nf.html) catch |e| {
                        std.debug.print("jizz sse: write failed: {any}\n", .{e});
                        arena_state.deinit();
                        return;
                    };
                }
            }
            // Removes (id-only payloads).
            for (last) |of| {
                var found = false;
                for (next) |nf| {
                    if (nf.id == of.id) found = true;
                }
                if (!found) {
                    var id_buf: [24]u8 = undefined;
                    const id_str = std.fmt.bufPrint(&id_buf, "{d}", .{of.id}) catch continue;
                    writeEvent(conn, "remove", id_str) catch {
                        arena_state.deinit();
                        return;
                    };
                }
            }
            // Swap ownership.
            if (last_alloc_state) |*a| a.deinit();
            last = self.alloc.dupe(MemberFrag, next) catch next;
            var fresh = std.heap.ArenaAllocator.init(self.alloc);
            // The dupe above made the slice gpa-owned; only the arena
            // html buffers need the arena alive — re-copy into a new
            // arena for uniform lifetime.
            const stable = fresh.allocator().alloc(MemberFrag, last.len) catch {
                arena_state.deinit();
                last_alloc_state = fresh;
                continue;
            };
            for (last, 0..) |f, i| stable[i] = .{ .id = f.id, .html = fresh.allocator().dupe(u8, f.html) catch f.html };
            arena_state.deinit();
            last_alloc_state = fresh;
            last = stable;
        }
    }

    // ------------------------------------------------------------------
    // Templates + assets
    // ------------------------------------------------------------------

    /// Orb binder: `<$$ include $$>` → `<%% method %%>` (raw) →
    /// True when `expr` names a Binary-typed attr on the object's
    /// class chain (pre-rendered fragments render raw).
    fn exprIsBinaryAttr(self: *Server, expr: []const u8, serial: u64, ctx: ?*ReqCtx) bool {
        const c = ctx orelse return false;
        const ip = c.interp orelse return false;
        const schema = self.schema;
        const cname = ip.classNameOf(serial) catch return false;
        var cur = zom.scm.map.findClass(schema, cname);
        var hops: usize = 0;
        while (cur) |cc| : (hops += 1) {
            if (hops > 128) break;
            for (cc.attrs) |at| {
                if (std.mem.eql(u8, at.name, expr) and
                    (at.jade_type == .binary or at.jade_type == .binary_sized)) return true;
            }
            if (cc.parent.len == 0 or std.mem.eql(u8, cc.parent, "?")) break;
            cur = zom.scm.map.findClass(schema, cc.parent);
        }
        return false;
    }

    fn setSessionProp(tx: *zom.Transaction, serial: u64, name: []const u8, dv: zom.Transaction.DynamicValue) !void {
        const pid = try zom.scm.load.hostPropId(std.heap.page_allocator, "JizzSession", name);
        try tx.setDynamic(serial, pid, dv);
    }

    fn readSessionToken(tx: *zom.Transaction, serial: u64, alloc: std.mem.Allocator) ?[]const u8 {
        const pid = zom.scm.load.hostPropId(alloc, "JizzSession", "token") catch return null;
        const v = (tx.getDynamic(serial, pid) catch null) orelse return null;
        return switch (v) {
            .text => |t| t,
            else => null,
        };
    }

    /// `<@@ expr @@>` (escaped), each evaluated against `serial` by
    /// the interpreter itself.
    pub fn renderTemplate(self: *Server, name: []const u8, serial: u64) ![]const u8 {
        const tmpl = self.templates.get(name) orelse {
            return std.fmt.allocPrint(self.alloc, "<!-- jizz: no template {s} -->", .{name});
        };
        var out: std.ArrayListUnmanaged(u8) = .empty;
        try self.substitute(tmpl, serial, &out, null);
        return out.items;
    }

    /// Bind-path render: template expressions evaluate through the
    /// REQUEST interpreter (uncommitted objects visible).
    fn renderTemplateCtx(self: *Server, ctx: *ReqCtx, name: []const u8, serial: u64) ![]const u8 {
        const tmpl = self.templates.get(name) orelse {
            return std.fmt.allocPrint(self.alloc, "<!-- jizz: no template {s} -->", .{name});
        };
        var out: std.ArrayListUnmanaged(u8) = .empty;
        try self.substitute(tmpl, serial, &out, ctx);
        return out.items;
    }

    fn substitute(self: *Server, tmpl: []const u8, serial: u64, out: *std.ArrayListUnmanaged(u8), ctx: ?*ReqCtx) !void {
        var rest = tmpl;
        while (rest.len > 0) {
            const lt = std.mem.indexOf(u8, rest, "<") orelse {
                try out.appendSlice(self.alloc, rest);
                return;
            };
            try out.appendSlice(self.alloc, rest[0..lt]);
            const tail = rest[lt..];
            if (std.mem.startsWith(u8, tail, "<$$")) {
                const close = std.mem.indexOf(u8, tail, "$$>") orelse {
                    try out.appendSlice(self.alloc, tail);
                    return;
                };
                const inner = std.mem.trim(u8, tail[3..close], " \t\r\n");
                // `<$$ template expr $$>` — the first token names the
                // template; the rest evaluates (collection → per
                // member, ref → that object).
                var tmpl_name = inner;
                var expr: []const u8 = "";
                if (std.mem.indexOfAny(u8, inner, " \t")) |sp| {
                    tmpl_name = inner[0..sp];
                    expr = std.mem.trim(u8, inner[sp + 1 ..], " \t");
                }
                // DYNAMIC template (Orb@addDynamicTemplate): the
                // schema binds the name to a class whose render(object)
                // decides the fragment (state- and session-dependent).
                // The include's expr selects the object(s): a
                // collection runs the handler ONCE PER MEMBER
                // (`<$$ dynamicagendaitem allAgendaItemsByTime $$>` —
                // the handler returns empty for out-of-stream items);
                // no expr → the outer bound object.
                var dynamic_done = false;
                if (ctx != null and ctx.?.interp != null) {
                    for (self.schema.templates) |t| {
                        if (t.handler_class.len == 0 or !std.mem.eql(u8, t.name, tmpl_name)) continue;
                        var one = [_]u64{serial};
                        var targets: []u64 = &one;
                        if (expr.len != 0) {
                            const val = ctx.?.interp.?.evalTemplateExpr(serial, expr) catch {
                                try out.appendSlice(self.alloc, "<!-- dynamic template failed -->");
                                dynamic_done = true;
                                break;
                            };
                            switch (val) {
                                .ref => |m| one[0] = m,
                                .coll, .seq, .extent => {
                                    targets = self.evalMembers(val, ctx.?) catch {
                                        try out.appendSlice(self.alloc, "<!-- dynamic template failed -->");
                                        dynamic_done = true;
                                        break;
                                    };
                                },
                                else => {
                                    try out.appendSlice(self.alloc, "<!-- dynamic template: not an object -->");
                                    dynamic_done = true;
                                    break;
                                },
                            }
                        }
                        if (dynamic_done) break;
                        for (targets) |m| {
                            const r = ctx.?.interp.?.runMethod(t.handler_class, "render", null, &.{
                                .{ .name = "object", .value = .{ .ref = m } },
                            }) catch |e| {
                                std.debug.print("jizz serve: dynamic template {s} failed: {any}: {s}\n", .{ tmpl_name, e, ctx.?.interp.?.err orelse "?" });
                                try out.appendSlice(self.alloc, "<!-- dynamic template failed -->");
                                dynamic_done = true;
                                break;
                            };
                            switch (r) {
                                .text => |html| try out.appendSlice(self.alloc, html),
                                .nil => {},
                                else => try out.appendSlice(self.alloc, "(non-html dynamic template)"),
                            }
                        }
                        dynamic_done = true;
                        break;
                    }
                }
                if (dynamic_done) {
                    rest = tail[close + 3 ..];
                    continue;
                }
                const sub = self.templates.get(tmpl_name) orelse {
                    try out.appendSlice(self.alloc, "<!-- include missing -->");
                    rest = tail[close + 3 ..];
                    continue;
                };
                if (expr.len == 0 or ctx == null or ctx.?.interp == null) {
                    try self.substitute(sub, serial, out, ctx);
                } else {
                    const val = ctx.?.interp.?.evalTemplateExpr(serial, expr) catch {
                        try out.appendSlice(self.alloc, "<!-- include expr failed -->");
                        rest = tail[close + 3 ..];
                        continue;
                    };
                    switch (val) {
                        .ref => |m| try self.substitute(sub, m, out, ctx),
                        .coll, .seq, .extent => {
                            const members = self.evalMembers(val, ctx.?) catch {
                                try out.appendSlice(self.alloc, "<!-- include members failed -->");
                                rest = tail[close + 3 ..];
                                continue;
                            };
                            for (members) |m| {
                                try self.substitute(sub, m, out, ctx);
                            }
                        },
                        else => {},
                    }
                }
                rest = tail[close + 3 ..];
                continue;
            }
            if (std.mem.startsWith(u8, tail, "<%%")) {
                const close = std.mem.indexOf(u8, tail, "%%>") orelse {
                    try out.appendSlice(self.alloc, tail);
                    return;
                };
                const inner = std.mem.trim(u8, tail[3..close], " \t\r\n");
                try self.evalInto(inner, serial, out, false, ctx);
                rest = tail[close + 3 ..];
                continue;
            }
            if (std.mem.startsWith(u8, tail, "<@@")) {
                const close = std.mem.indexOf(u8, tail, "@@>") orelse {
                    try out.appendSlice(self.alloc, tail);
                    return;
                };
                const inner = std.mem.trim(u8, tail[3..close], " \t\r\n");
                try self.evalInto(inner, serial, out, true, ctx);
                rest = tail[close + 3 ..];
                continue;
            }
            try out.appendSlice(self.alloc, "<");
            rest = tail[1..];
        }
    }

    fn evalInto(self: *Server, expr: []const u8, serial: u64, out: *std.ArrayListUnmanaged(u8), escape: bool, ctx: ?*ReqCtx) !void {
        if (serial == 0) return; // null binding: shell render
        // With a request context: evaluate through the REQUEST
        // interpreter (same tx — uncommitted objects visible).
        var v: zom.scm.interp.Value = undefined;
        // Host hooks (`orb-headers` — page chrome the host injects):
        // no-op for the facsimile host.
        if (std.mem.startsWith(u8, std.mem.trim(u8, expr, " \t"), "orb-")) {
            return;
        }
        if (ctx) |c| {
            if (c.interp) |ip| {
                v = ip.evalTemplateExpr(serial, expr) catch {
                    try out.appendSlice(self.alloc, "<!-- jizz expr failed -->");
                    return;
                };
                const text0: []const u8 = switch (v) {
                    .text => |t| t,
                    .int => |i| try std.fmt.allocPrint(self.alloc, "{d}", .{i}),
                    .boolean => |b| if (b) "true" else "false",
                    .nil => "",
                    else => "",
                };
                // Orb rule: Binary-typed attrs are PRE-RENDERED
                // fragments — raw even in the escaped `<@@ @@>` form
                // (String stays escaped).
                var is_binary = false;
                if (escape) is_binary = self.exprIsBinaryAttr(expr, serial, ctx);
                if (escape and !is_binary) {
                    for (text0) |ch| {
                        switch (ch) {
                            '<' => try out.appendSlice(self.alloc, "&lt;"),
                            '>' => try out.appendSlice(self.alloc, "&gt;"),
                            '&' => try out.appendSlice(self.alloc, "&amp;"),
                            '"' => try out.appendSlice(self.alloc, "&quot;"),
                            else => try out.append(self.alloc, ch),
                        }
                    }
                } else {
                    try out.appendSlice(self.alloc, text0);
                }
                return;
            }
        }
        var arena_state = std.heap.ArenaAllocator.init(self.alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var session = self.db.session();
        defer session.deinit();
        var tx = try session.begin(.read_only);
        defer tx.deinit();
        var host = try zom.scm.interp.Host.init(arena, self.db, &tx, self.schema, self.classes);
        host.controller = self.controller;
        host.read_file = readFileIo;
        host.root_serial = self.rootSerialLocked();
        var interp = zom.scm.interp.Interp{ .arena = arena, .host = &host };
        const v2 = interp.evalTemplateExpr(serial, expr) catch {
            try out.appendSlice(self.alloc, "<!-- jizz expr failed -->");
            return;
        };
        v = v2;
        const text: []const u8 = switch (v) {
            .text => |t| try self.alloc.dupe(u8, t),
            .int => |i| try std.fmt.allocPrint(self.alloc, "{d}", .{i}),
            .boolean => |b| if (b) "true" else "false",
            .nil => "",
            else => "",
        };
        if (escape) {
            for (text) |ch| {
                switch (ch) {
                    '<' => try out.appendSlice(self.alloc, "&lt;"),
                    '>' => try out.appendSlice(self.alloc, "&gt;"),
                    '&' => try out.appendSlice(self.alloc, "&amp;"),
                    '"' => try out.appendSlice(self.alloc, "&quot;"),
                    else => try out.append(self.alloc, ch),
                }
            }
        } else {
            try out.appendSlice(self.alloc, text);
        }
    }

    /// Resolve a collection/extent VALUE to member serials through the
    /// request interpreter.
    fn evalMembers(self: *Server, val: zom.scm.interp.Value, ctx: *ReqCtx) ![]u64 {
        _ = self;
        if (ctx.interp == null) return error.NoInterp;
        const ip = ctx.interp.?;
        return ip.collectionMembers(val) catch error.MembersFailed;
    }

    fn rootSerialLocked(self: *Server) u64 {
        // cached_root is written once at startup, before any request
        // thread exists — a plain read. NEVER lock here: template
        // evaluation runs INSIDE the request mutex (self-deadlock).
        return self.cached_root;
    }

    fn serveAsset(self: *Server, conn: net.Conn, path: []const u8) !void {
        const rel = path["/assets/".len..];
        if (std.mem.indexOf(u8, rel, "..") != null) return respond(conn, 404, "text/plain", "nope", null);
        const full = std.fmt.allocPrintSentinel(self.alloc, "{s}/assets/{s}", .{ self.assets_dir, rel }, 0) catch return;
        const data: []const u8 = std.Io.Dir.cwd().readFileAlloc(self.io, full, self.alloc, .limited(16 << 20)) catch blk: {
            // The JADE export layout keeps assets under new/assets.
            const alt = std.fmt.allocPrintSentinel(self.alloc, "{s}/new/assets/{s}", .{ self.assets_dir, rel }, 0) catch return respond(conn, 404, "text/plain", "not found", null);
            break :blk std.Io.Dir.cwd().readFileAlloc(self.io, alt, self.alloc, .limited(16 << 20)) catch {
                return respond(conn, 404, "text/plain", "not found", null);
            };
        };
        const ctype: []const u8 = if (std.mem.endsWith(u8, rel, ".css"))
            "text/css"
        else if (std.mem.endsWith(u8, rel, ".js"))
            "text/javascript"
        else if (std.mem.endsWith(u8, rel, ".svg"))
            "image/svg+xml"
        else if (std.mem.endsWith(u8, rel, ".png"))
            "image/png"
        else
            "application/octet-stream";
        return respond(conn, 200, ctype, data, null);
    }
};
