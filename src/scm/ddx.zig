//! JADE `.ddx` form-definition parsing + HTML rendering.
//!
//! A `.ddx` is the XML form export sitting beside its `.scm` (same
//! basename): `<Form>` blocks carry the form caption/client size and a
//! `<controlList>` of typed controls — name, caption, geometry
//! (PARENT-relative pixels), table column counts and the parent
//! control reference. Behavior lives in the .scm's form-class methods;
//! the .ddx is layout only.
//!
//! Rendering nests child controls inside their parent element, so
//! parent-relative coordinates map directly to CSS
//! `position:absolute` nesting. Captions decode XML entities and drop
//! the JADE `&X` mnemonic marker.

const std = @import("std");

pub const Control = struct {
    tag: []const u8 = "",
    name: []const u8 = "",
    caption: []const u8 = "",
    left: i32 = 0,
    top: i32 = 0,
    width: i32 = 0,
    height: i32 = 0,
    columns: u32 = 0,
    /// Parent control name; "" = direct child of the form.
    parent: []const u8 = "",
    /// parentAspect anchor bits (4 = right, 8 = bottom) with the
    /// offsets the dock position derives from.
    aspect: u32 = 0,
    bottom_offset: i32 = 0,
    right_offset: i32 = 0,
    /// Indices into Form.controls (built by link()).
    children: std.ArrayListUnmanaged(u32) = .empty,
};

pub const Form = struct {
    name: []const u8 = "",
    caption: []const u8 = "",
    client_width: i32 = 0,
    client_height: i32 = 0,
    controls: std.ArrayListUnmanaged(Control) = .empty,
    /// Indices of form-level controls (parent == "").
    children: std.ArrayListUnmanaged(u32) = .empty,
};

pub const Doc = struct {
    forms: std.ArrayListUnmanaged(Form) = .empty,

    pub fn find(self: *const Doc, name: []const u8) ?*const Form {
        for (self.forms.items) |*f| {
            if (std.mem.eql(u8, f.name, name)) return f;
        }
        return null;
    }

    /// Append with locale-variant dedupe: same-name forms collapse
    /// to the instance carrying the MOST controls (the empty locale
    /// placeholder never overwrites a populated layout).
    pub fn appendForm(self: *Doc, alloc: std.mem.Allocator, f: Form) !void {
        for (self.forms.items) |*e| {
            if (!std.mem.eql(u8, e.name, f.name)) continue;
            if (f.controls.items.len > e.controls.items.len) e.* = f;
            return;
        }
        try self.forms.append(alloc, f);
    }

    /// JADE form inheritance: a subclass form with an empty
    /// controlList renders its PARENT form's layout (the schema
    /// carries the subclassOf chain). Walk `parentOf(name)` upward
    /// until a form with controls is found and adopt its controls
    /// (shallow copy: indices/children already resolved).
    pub fn inheritControls(self: *Doc, alloc: std.mem.Allocator, parentOf: *const fn (ctx: ?*anyopaque, name: []const u8) ?[]const u8, ctx: ?*anyopaque) !void {
        // Empty subclass forms ADOPT their ancestor's whole layout.
        for (self.forms.items) |*f| {
            if (f.controls.items.len > 0) continue;
            var cur = parentOf(ctx, f.name);
            var hops: usize = 0;
            while (cur != null and hops < 32) : (hops += 1) {
                if (self.find(cur.?)) |p| {
                    if (p.controls.items.len > 0) {
                        f.controls = p.controls;
                        f.children = p.children;
                        if (f.client_width == 0) f.client_width = p.client_width;
                        if (f.client_height == 0) f.client_height = p.client_height;
                        break;
                    }
                }
                cur = parentOf(ctx, cur.?);
            }
        }
        // UNION inheritance: a control's parent may live in an
        // ancestor form's layout (MDI button bars). Pull missing
        // parents — and their parents — from the ancestor chain;
        // aspect-anchored controls re-dock to THIS form's client box
        // at render time.
        for (self.forms.items) |*f| {
            if (f.controls.items.len == 0) continue;
            var appended = false;
            var pulling = true;
            while (pulling) {
                pulling = false;
                var want: ?[]const u8 = null;
                resolve: for (f.controls.items) |*c| {
                    if (c.parent.len == 0) continue;
                    if (std.mem.eql(u8, c.parent, f.name)) continue;
                    if (self.find(c.parent) != null) continue :resolve; // names a FORM
                    for (f.controls.items) |*p| {
                        if (std.mem.eql(u8, p.name, c.parent)) continue :resolve;
                    }
                    want = c.parent;
                    break;
                }
                const wname = want orelse break;
                var cur = parentOf(ctx, f.name);
                var hops: usize = 0;
                while (cur != null and hops < 32) : (hops += 1) {
                    const pf = self.find(cur.?) orelse {
                        cur = parentOf(ctx, cur.?);
                        continue;
                    };
                    var got = false;
                    for (pf.controls.items) |*pc| {
                        if (!std.mem.eql(u8, pc.name, wname)) continue;
                        try f.controls.append(alloc, pc.*);
                        appended = true;
                        got = true;
                        break;
                    }
                    if (got) {
                        pulling = true;
                        break;
                    }
                    cur = parentOf(ctx, cur.?);
                }
            }
            if (appended) {
                f.children = .empty;
                for (f.controls.items) |*c| c.children = .empty;
                try link(alloc, f);
            }
        }
    }
};

const Tag = struct {
    name: []const u8,
    /// value of the name="…" attribute, "" when absent
    attr_name: []const u8 = "",
    text: []const u8 = "",
    self_close: bool = false,
    closing: bool = false,
    /// byte index just past the '>'
    end: usize = 0,
};

fn nextTag(src: []const u8, from: usize) ?Tag {
    const open = std.mem.indexOfScalarPos(u8, src, from, '<') orelse return null;
    if (open + 1 >= src.len) return null;
    const close = std.mem.indexOfScalarPos(u8, src, open, '>') orelse return null;
    var inner = src[open + 1 .. close];
    var t = Tag{ .name = "", .end = close + 1 };
    if (inner.len > 0 and inner[0] == '/') {
        t.closing = true;
        inner = inner[1..];
    }
    if (inner.len > 0 and inner[inner.len - 1] == '/') {
        t.self_close = true;
        inner = inner[0 .. inner.len - 1];
    }
    // Tag name = leading run of name chars.
    var n: usize = 0;
    while (n < inner.len and (std.ascii.isAlphanumeric(inner[n]) or inner[n] == '_')) n += 1;
    t.name = inner[0..n];
    if (std.mem.indexOf(u8, inner, "name=\"")) |i| {
        const rest = inner[i + 6 ..];
        if (std.mem.indexOfScalar(u8, rest, '"')) |j| t.attr_name = rest[0..j];
    }
    return t;
}

/// Decode the XML entities the .ddx captions use; then drop a JADE
/// mnemonic `&X` (the raw text arrives as `&amp;Save`).
fn decodeCaption(alloc: std.mem.Allocator, raw: []const u8) ![]const u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '&') {
            if (std.mem.startsWith(u8, raw[i..], "&amp;")) {
                try buf.append(alloc, '&');
                i += 5;
                continue;
            }
            if (std.mem.startsWith(u8, raw[i..], "&lt;")) {
                try buf.append(alloc, '<');
                i += 4;
                continue;
            }
            if (std.mem.startsWith(u8, raw[i..], "&gt;")) {
                try buf.append(alloc, '>');
                i += 4;
                continue;
            }
            if (std.mem.startsWith(u8, raw[i..], "&quot;")) {
                try buf.append(alloc, '"');
                i += 6;
                continue;
            }
            if (std.mem.startsWith(u8, raw[i..], "&apos;")) {
                try buf.append(alloc, '\'');
                i += 6;
                continue;
            }
        }
        try buf.append(alloc, raw[i]);
        i += 1;
    }
    // Mnemonic: '&' followed by a word char marks the access key.
    var out: std.ArrayListUnmanaged(u8) = .empty;
    i = 0;
    const s = buf.items;
    while (i < s.len) : (i += 1) {
        if (s[i] == '&' and i + 1 < s.len and
            (std.ascii.isAlphanumeric(s[i + 1]) or s[i + 1] == ' '))
        {
            continue;
        }
        try out.append(alloc, s[i]);
    }
    return out.items;
}

fn tagText(src: []const u8, tag: Tag) []const u8 {
    // `<k>v</k>` — text between this open tag and its close.
    const close_start = std.mem.indexOfPos(u8, src, tag.end, "</") orelse return "";
    return std.mem.trim(u8, src[tag.end..close_start], " \t\r\n");
}

fn parseNum(s: []const u8) i32 {
    return std.fmt.parseInt(i32, std.mem.trim(u8, s, " \t\r\n"), 10) catch 0;
}

/// Parse a `.ddx` document. Unknown elements are skipped; parse never
/// fails on content (only on allocation).
pub fn parse(alloc: std.mem.Allocator, src: []const u8) !Doc {
    var doc = Doc{};
    var i: usize = 0;
    while (nextTag(src, i)) |t| {
        i = t.end;
        if (t.closing or t.self_close) continue;
        if (std.mem.eql(u8, t.name, "Form") and t.attr_name.len > 0) {
            var form = Form{ .name = try alloc.dupe(u8, t.attr_name) };
            try parseFormBlock(alloc, src, &i, &form);
            try link(alloc, &form);
            try doc.forms.append(alloc, form);
        }
    }
    return doc;
}

fn parseFormBlock(alloc: std.mem.Allocator, src: []const u8, ip: *usize, form: *Form) !void {
    var in_controls = false;
    while (nextTag(src, ip.*)) |t| {
        ip.* = t.end;
        if (t.closing) {
            if (std.mem.eql(u8, t.name, "Form") or std.mem.eql(u8, t.name, "controlList")) {
                if (std.mem.eql(u8, t.name, "Form")) return;
                in_controls = false;
            }
            continue;
        }
        if (std.mem.eql(u8, t.name, "controlList") and !t.self_close) {
            in_controls = true;
            if (std.c.getenv("ZOM_DEBUG_DDX") != null)
                std.debug.print("[ddx controlList {s}]\n", .{form.name});
            continue;
        }
        if (t.self_close) continue;
        if (in_controls and t.attr_name.len > 0) {
            // A typed control block: <ErewhonButton name="btnSave"> …
            var c = Control{ .tag = try alloc.dupe(u8, t.name), .name = try alloc.dupe(u8, t.attr_name) };
            try parseControlBlock(alloc, src, ip, &c);
            if (std.c.getenv("ZOM_DEBUG_DDX") != null)
                std.debug.print("[ddx ctrl {s}.{s}]\n", .{ form.name, c.name });
            try form.controls.append(alloc, c);
            continue;
        }
        if (!in_controls) {
            // Form-level property.
            const val = tagText(src, t);
            if (std.mem.eql(u8, t.name, "caption")) {
                form.caption = try decodeCaption(alloc, val);
            } else if (std.mem.eql(u8, t.name, "clientWidth")) {
                form.client_width = parseNum(val);
            } else if (std.mem.eql(u8, t.name, "clientHeight")) {
                form.client_height = parseNum(val);
            } else if (std.mem.eql(u8, t.name, "width") and form.client_width == 0) {
                form.client_width = parseNum(val);
            } else if (std.mem.eql(u8, t.name, "height") and form.client_height == 0) {
                form.client_height = parseNum(val);
            }
        }
    }
}

fn parseControlBlock(alloc: std.mem.Allocator, src: []const u8, ip: *usize, c: *Control) !void {
    while (nextTag(src, ip.*)) |t| {
        ip.* = t.end;
        if (t.closing) {
            if (std.mem.eql(u8, t.name, c.tag)) return;
            continue;
        }
        if (t.self_close) {
            // <parent name="ccButtonBar" /> — the nesting reference.
            if (std.mem.eql(u8, t.name, "parent") and t.attr_name.len > 0) {
                c.parent = try alloc.dupe(u8, t.attr_name);
            }
            continue;
        }
        const val = tagText(src, t);
        if (std.mem.eql(u8, t.name, "caption")) {
            c.caption = try decodeCaption(alloc, val);
        } else if (std.mem.eql(u8, t.name, "left")) {
            c.left = parseNum(val);
        } else if (std.mem.eql(u8, t.name, "top")) {
            c.top = parseNum(val);
        } else if (std.mem.eql(u8, t.name, "width")) {
            c.width = parseNum(val);
        } else if (std.mem.eql(u8, t.name, "height")) {
            c.height = parseNum(val);
        } else if (std.mem.eql(u8, t.name, "columns")) {
            c.columns = @intCast(@max(parseNum(val), 0));
        } else if (std.mem.eql(u8, t.name, "parentAspect")) {
            c.aspect = @intCast(@max(parseNum(val), 0));
        } else if (std.mem.eql(u8, t.name, "parentBottomOffset")) {
            c.bottom_offset = parseNum(val);
        } else if (std.mem.eql(u8, t.name, "parentRightOffset")) {
            c.right_offset = parseNum(val);
        }
    }
}

/// Resolve parent references into child index lists. A missing parent
/// name falls back to form level (never orphan a control).
fn link(alloc: std.mem.Allocator, form: *Form) !void {
    for (form.controls.items, 0..) |*c, idx| {
        if (c.parent.len == 0) {
            try form.children.append(alloc, @intCast(idx));
            continue;
        }
        var placed = false;
        for (form.controls.items) |*p| {
            if (!std.mem.eql(u8, p.name, c.parent)) continue;
            try p.children.append(alloc, @intCast(idx));
            placed = true;
            break;
        }
        if (!placed) try form.children.append(alloc, @intCast(idx));
    }
}

fn esc(alloc: std.mem.Allocator, s: []const u8) ![]const u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    for (s) |ch| {
        switch (ch) {
            '&' => try buf.appendSlice(alloc, "&amp;"),
            '<' => try buf.appendSlice(alloc, "&lt;"),
            '>' => try buf.appendSlice(alloc, "&gt;"),
            '"' => try buf.appendSlice(alloc, "&quot;"),
            else => try buf.append(alloc, ch),
        }
    }
    return buf.items;
}

/// Dock-anchored position: aspect bit 4 (right) / 8 (bottom) derive
/// the coordinate from the parent box and offsets — the stored
/// left/top equal these at the ORIGINAL canvas size and re-dock
/// correctly when an inherited control lands in a smaller form.
const Box = struct { left: i32, top: i32, width: i32, height: i32 };

/// Dock-anchored effective geometry: aspect bit 4 (right) / 8
/// (bottom) derive the coordinate from the parent box and offsets;
/// containers exported on a larger canvas (MDI parent) keep their
/// dock FILL — clamped to the parent box when they would overflow.
fn effectiveBox(c: *const Control, parent_w: i32, parent_h: i32) Box {
    var b = Box{ .left = c.left, .top = c.top, .width = c.width, .height = c.height };
    if (c.aspect & 4 != 0 and c.right_offset >= 0)
        b.left = parent_w - b.width - c.right_offset;
    if (c.aspect & 8 != 0 and c.bottom_offset >= 0)
        b.top = parent_h - b.height - c.bottom_offset;
    if (b.left + b.width > parent_w and c.right_offset >= 0)
        b.width = @max(parent_w - b.left - c.right_offset, 1);
    if (b.top + b.height > parent_h and c.bottom_offset > 0)
        b.height = @max(parent_h - b.top - c.bottom_offset, 1);
    return b;
}

fn boxStyle(alloc: std.mem.Allocator, c: *const Control, parent_w: i32, parent_h: i32) ![]const u8 {
    const b = effectiveBox(c, parent_w, parent_h);
    return std.fmt.allocPrint(alloc, "position:absolute;left:{d}px;top:{d}px;width:{d}px;height:{d}px", .{
        b.left, b.top, @max(b.width, 1), @max(b.height, 1),
    });
}

fn endsWithTag(tag: []const u8, suffix: []const u8) bool {
    return std.mem.endsWith(u8, tag, suffix);
}

fn renderControl(alloc: std.mem.Allocator, w: *std.Io.Writer, form: *const Form, c: *const Control, parent_w: i32, parent_h: i32, state: ?*const FormState) anyerror!void {
    const style = try boxStyle(alloc, c, parent_w, parent_h);
    const box = effectiveBox(c, parent_w, parent_h);
    const cap = try esc(alloc, c.caption);
    const snap: ?*const ControlSnapshot = if (state) |st| st.find(c.name) else null;
    const value: []const u8 = if (snap) |s| (if (s.text.len > 0) try esc(alloc, s.text) else cap) else cap;
    const dis: []const u8 = if (snap) |s| (if (!s.enabled) " disabled" else "") else "";
    if (endsWithTag(c.tag, "Button")) {
        if (state != null) {
            // Interactive: submit to the button's click handler.
            try w.print("<button type=\"submit\" class=\"jc jc-btn\" data-name=\"{s}\" formaction=\"/forms/{s}/{s}_click\" style=\"{s}\"{s}>{s}</button>", .{ c.name, form.name, c.name, style, dis, cap });
            return;
        }
        try w.print("<button type=\"button\" class=\"jc jc-btn\" data-name=\"{s}\" style=\"{s}\">{s}</button>", .{ c.name, style, cap });
        return;
    }
    if (endsWithTag(c.tag, "TextBox")) {
        try w.print("<input class=\"jc jc-txt\" name=\"{s}\" data-name=\"{s}\" style=\"{s}\" value=\"{s}\"{s}\">", .{ c.name, c.name, style, value, dis });
        return;
    }
    if (endsWithTag(c.tag, "ComboBox") or endsWithTag(c.tag, "ListBox")) {
        const multi: []const u8 = if (state == null and endsWithTag(c.tag, "ListBox")) " multiple" else "";
        const size: []const u8 = if (endsWithTag(c.tag, "ListBox")) " size=\"5\"" else "";
        // A selection IS a JADE click: auto-submit so every real
        // click lands in the form's __clicks history (the replay
        // then runs only events the user actually fired).
        const chg: []const u8 = if (snap != null) " onchange=\"this.form.submit()\"" else "";
        try w.print("<select class=\"jc jc-{s}\" name=\"{s}\" data-name=\"{s}\" style=\"{s}\"{s}{s}{s}{s}>", .{
            if (endsWithTag(c.tag, "ListBox")) "lst" else "cmb",
            c.name,
            c.name,
            style,
            size,
            multi,
            chg,
            dis,
        });
        if (snap) |s| {
            if (s.options.len == 0) {
                try w.print("<option value=\"0\"></option>", .{});
            }
            for (s.options, 0..) |o, i| {
                try w.print("<option value=\"{d}\"{s}>{s}</option>", .{ i + 1, if (o.selected) " selected" else "", try esc(alloc, o.label) });
            }
        }
        try w.writeAll("</select>");
        return;
    }
    if (endsWithTag(c.tag, "CheckBox")) {
        const ck: []const u8 = if (snap) |s| (if (s.checked) " checked" else "") else "";
        try w.print("<label class=\"jc jc-chk\" data-name=\"{s}\" style=\"{s}\"><input type=\"checkbox\" name=\"{s}\"{s}{s}> {s}</label>", .{ c.name, style, c.name, ck, dis, cap });
        return;
    }
    if (endsWithTag(c.tag, "OptionButton")) {
        const ck: []const u8 = if (snap) |s| (if (s.checked) " checked" else "") else "";
        try w.print("<label class=\"jc jc-opt\" data-name=\"{s}\" style=\"{s}\"><input type=\"radio\" name=\"{s}\"{s}{s}> {s}</label>", .{ c.name, style, c.name, ck, dis, cap });
        return;
    }
    if (endsWithTag(c.tag, "Table")) {
        var t: std.ArrayListUnmanaged(u8) = .empty;
        try t.appendSlice(alloc, "<table class=\"jc jc-table\" data-name=\"");
        try t.appendSlice(alloc, c.name);
        try t.appendSlice(alloc, "\" style=\"");
        try t.appendSlice(alloc, style);
        try t.appendSlice(alloc, "\"><thead><tr>");
        var n: u32 = 0;
        while (n < @max(c.columns, 1)) : (n += 1) {
            try t.appendSlice(alloc, "<th></th>");
        }
        try t.appendSlice(alloc, "</tr></thead><tbody></tbody></table>");
        try w.writeAll(t.items);
        return;
    }
    if (endsWithTag(c.tag, "Picture")) {
        try w.print("<div class=\"jc jc-pic\" data-name=\"{s}\" style=\"{s}\"></div>", .{ c.name, style });
        return;
    }
    if (endsWithTag(c.tag, "Label")) {
        try w.print("<span class=\"jc jc-lbl\" data-name=\"{s}\" style=\"{s}\">{s}</span>", .{ c.name, style, cap });
        return;
    }
    if (endsWithTag(c.tag, "GroupBox") or endsWithTag(c.tag, "Frame")) {
        // Thin frames are 3D separator lines, not captioned boxes.
        if (c.caption.len == 0 and c.height > 0 and c.height <= 6) {
            try w.print("<div class=\"jc jc-line\" data-name=\"{s}\" style=\"{s}\"></div>", .{ c.name, style });
            return;
        }
        // Children coordinates are measured from the group's
        // top-left with the caption OVERLAYING the top edge — the
        // legend floats on the border, padding stays zero.
        try w.print("<fieldset class=\"jc jc-grp\" data-name=\"{s}\" style=\"{s}\"><legend>{s}</legend>", .{ c.name, style, cap });
        try renderChildList(alloc, w, form, c.children.items, box.width, box.height, state);
        try w.writeAll("</fieldset>");
        return;
    }
    // Containers and unknown typed controls: a positioned div that
    // carries its children (coordinates are parent-relative).
    try w.print("<div class=\"jc jc-cc\" data-name=\"{s}\" style=\"{s}\">", .{ c.name, style });
    try renderChildList(alloc, w, form, c.children.items, box.width, box.height, state);
    try w.writeAll("</div>");
}

fn renderChildList(alloc: std.mem.Allocator, w: *std.Io.Writer, form: *const Form, children: []const u32, parent_w: i32, parent_h: i32, state: ?*const FormState) anyerror!void {
    for (children) |idx| {
        try renderControl(alloc, w, form, &form.controls.items[idx], parent_w, parent_h, state);
    }
}

/// Interactive-form runtime snapshot: one control's live state as
/// captured by the HTTP host after running the form's methods.
pub const ControlOption = struct { label: []const u8, selected: bool = false };

pub const ControlSnapshot = struct {
    text: []const u8 = "",
    enabled: bool = true,
    checked: bool = false,
    options: []const ControlOption = &.{},
};

pub const StateEntry = struct { name: []const u8, snap: ControlSnapshot };

pub const FormState = struct {
    controls: []const StateEntry = &.{},

    pub fn find(self: *const FormState, name: []const u8) ?*const ControlSnapshot {
        for (self.controls) |*e| {
            if (std.mem.eql(u8, e.name, name)) return &e.snap;
        }
        return null;
    }
};

const page_css =
    \\body{margin:0;background:#3a6ea5;font:11px Tahoma,"MS Sans Serif",sans-serif}
    \\*{box-sizing:border-box}
    \\.jade-form{background:#d4d0c8;border:2px outset #fff;margin:16px auto}
    \\.jade-titlebar{background:#0a246a;color:#fff;padding:3px 8px;font-weight:bold}
    \\.jade-client{position:relative;overflow:hidden}
    \\.jc{position:absolute;box-sizing:border-box;font:inherit}
    \\.jc-btn{background:#d4d0c8;border:2px outset #fff;padding:0 3px;display:flex;align-items:center;justify-content:center;white-space:nowrap;overflow:hidden}
    \\.jc-btn:active{border-style:inset}
    \\.jc-txt,.jc-cmb,.jc-lst{background:#fff;border:2px inset #d4d0c8;padding:0 2px}
    \\.jc-lbl{color:#000;display:flex;align-items:center}
    \\.jc-chk,.jc-opt{display:flex;align-items:center;gap:4px}
    \\fieldset.jc-grp{border:1px solid #808080;margin:0;padding:0}
    \\fieldset.jc-grp>legend{position:absolute;top:-8px;left:8px;background:#d4d0c8;padding:0 4px;font:inherit;width:auto}
    \\.jc-line{border-top:1px solid #808080;border-bottom:1px solid #fff}
    \\.jc-table{background:#fff;border:2px inset #d4d0c8;border-collapse:collapse}
    \\.jc-table th,.jc-table td{border:1px solid #d4d0c8;padding:1px 4px;text-align:left}
    \\.jc-pic{background:#fff;border:1px solid #808080}
;

/// One self-contained HTML page per form.
pub fn renderFormHtml(alloc: std.mem.Allocator, form: *const Form) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    const w = &aw.writer;
    const title = if (form.caption.len > 0) form.caption else form.name;
    try w.print("<!doctype html><html><head><meta charset=\"utf-8\"><title>{s}</title><style>{s}</style></head><body>", .{ try esc(alloc, title), page_css });
    const cw = @max(form.client_width, 200);
    try w.print("<div class=\"jade-form\" data-form=\"{s}\" style=\"width:{d}px\"><div class=\"jade-titlebar\">{s}</div>", .{
        form.name, cw + 4, try esc(alloc, title),
    });
    try w.print("<div class=\"jade-client\" style=\"width:{d}px;height:{d}px\">", .{
        @max(form.client_width, 200), @max(form.client_height, 100),
    });
    try renderChildList(alloc, w, form, form.children.items, form.client_width, form.client_height, null);
    try w.writeAll("</div></div></body></html>");
    return try aw.toOwnedSlice();
}

/// Interactive form page: the same layout, but controls carry the
/// RUNTIME state captured after the host ran the form's methods —
/// selects populated (listCollection + displayEntry), inputs valued,
/// buttons submitting to their click handlers.
pub fn renderFormHtmlState(alloc: std.mem.Allocator, form: *const Form, state: *const FormState, clicks: []const u8) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    const w = &aw.writer;
    const title = if (form.caption.len > 0) form.caption else form.name;
    try w.print("<!doctype html><html><head><meta charset=\"utf-8\"><title>{s}</title><style>{s}</style></head><body>", .{ try esc(alloc, title), page_css });
    const cw = @max(form.client_width, 200);
    try w.print("<div class=\"jade-form\" data-form=\"{s}\" style=\"width:{d}px\"><div class=\"jade-titlebar\">{s}</div>", .{
        form.name, cw + 4, try esc(alloc, title),
    });
    try w.print("<form method=\"post\" action=\"/forms/{s}\"><input type=\"hidden\" name=\"__clicks\" value=\"{s}\"><div class=\"jade-client\" style=\"width:{d}px;height:{d}px\">", .{
        form.name, try esc(alloc, clicks), @max(form.client_width, 200), @max(form.client_height, 100),
    });
    try renderChildList(alloc, w, form, form.children.items, form.client_width, form.client_height, state);
    try w.writeAll("</div></form></div></body></html>");
    return try aw.toOwnedSlice();
}

/// The /forms index: one link per form.
pub fn renderIndexHtml(alloc: std.mem.Allocator, doc: *const Doc) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    const w = &aw.writer;
    try w.print("<!doctype html><html><head><meta charset=\"utf-8\"><title>JADE forms</title><style>{s}</style></head><body>", .{page_css});
    try w.writeAll("<div class=\"jade-form\" style=\"width:420px\"><div class=\"jade-titlebar\">Forms</div><div class=\"jade-client\" style=\"padding:8px;position:static\">");
    for (doc.forms.items) |*f| {
        const label = if (f.caption.len > 0) f.caption else f.name;
        try w.print("<div style=\"position:static;padding:2px\"><a href=\"/forms/{s}\">{s}</a></div>", .{ f.name, try esc(alloc, label) });
    }
    try w.writeAll("</div></div></body></html>");
    return try aw.toOwnedSlice();
}

test "ddx: form parse + render" {
    const alloc = std.testing.allocator;
    const src =
        \\<Form locale="5129" name="DemoForm">
        \\  <caption>Demo &amp;Form</caption>
        \\  <clientWidth>400</clientWidth>
        \\  <clientHeight>300</clientHeight>
        \\  <controlList>
        \\    <ErewhonLabel name="lblName">
        \\      <caption>&amp;Name:</caption>
        \\      <left>10</left><top>12</top><width>60</width><height>16</height>
        \\      <parent name="ccBody" />
        \\      <form name="DemoForm" />
        \\    </ErewhonLabel>
        \\    <ErewhonTextBox name="txtName">
        \\      <left>80</left><top>10</top><width>200</width><height>20</height>
        \\      <parent name="ccBody" />
        \\    </ErewhonTextBox>
        \\    <ErewhonContainerControl name="ccBody">
        \\      <left>0</left><top>0</top><width>400</width><height>260</height>
        \\    </ErewhonContainerControl>
        \\    <ErewhonButton name="btnSave">
        \\      <caption>&amp;Save</caption>
        \\      <left>10</left><top>268</top><width>80</width><height>24</height>
        \\    </ErewhonButton>
        \\  </controlList>
        \\</Form>
    ;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const doc = try parse(arena_state.allocator(), src);
    try std.testing.expectEqual(@as(usize, 1), doc.forms.items.len);
    const f = doc.find("DemoForm").?;
    try std.testing.expectEqualStrings("Demo Form", f.caption);
    try std.testing.expectEqual(@as(i32, 400), f.client_width);
    try std.testing.expectEqual(@as(usize, 4), f.controls.items.len);
    // btnSave parents at form level; lblName/txtName under ccBody.
    try std.testing.expectEqual(@as(usize, 2), f.children.items.len);
    const cc = &f.controls.items[2];
    try std.testing.expectEqualStrings("ccBody", cc.name);
    try std.testing.expectEqual(@as(usize, 2), cc.children.items.len);
    const html = try renderFormHtml(arena_state.allocator(), f);
    try std.testing.expect(std.mem.indexOf(u8, html, "<button") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, ">Save</button>") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "Name:") != null);
    // Children nested inside the container element.
    const cc_at = std.mem.indexOf(u8, html, "data-name=\"ccBody\"").?;
    const txt_at = std.mem.indexOf(u8, html, "data-name=\"txtName\"").?;
    try std.testing.expect(cc_at < txt_at);
}
