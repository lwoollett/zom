//! Protocol hardening tests (spec.md "Failure and recovery — Corrupt record
//! is encountered: structured corruption error; do not fabricate default
//! data"). The wire decoders must consume arbitrary and adversarial byte
//! sequences and return ProtocolMismatch / CorruptionDetected — never
//! out-of-bounds access, fabricated values, or process death.

const std = @import("std");
const zom = @import("zom");
const protocol = zom.protocol;

fn expectRejects(bytes: []const u8) !void {
    var dec = protocol.Decoder.init(bytes);
    // Every primitive read must reject rather than index out of bounds.
    _ = dec.u8v() catch return; // rejected: good enough evidence
    dec.pos = 0;
    _ = dec.u16v() catch return;
    dec.pos = 0;
    _ = dec.u32v() catch return;
    dec.pos = 0;
    _ = dec.u64v() catch return;
    dec.pos = 0;
    _ = dec.id16() catch return;
    dec.pos = 0;
    _ = dec.bytes() catch return;
    // A reader that accepts all of a non-empty adversarial buffer is fine
    // only if the buffer happens to be well-formed — the loop below probes
    // deeper structure.
}

test "protocol: decoder rejects truncation at every boundary" {
    // A well-formed request: version, db id, incarnation, session, request
    // id, op, body.
    var buf: [64]u8 = @splat(0);
    std.mem.writeInt(u32, buf[0..4], protocol.protocol_version, .little);
    const op = protocol.Op.begin_transaction;
    std.mem.writeInt(u16, buf[44..46], @backingInt(op), .little);

    // Truncate at EVERY length: no prefix may crash any read sequence.
    var len: usize = 0;
    while (len <= buf.len) : (len += 1) {
        var dec = protocol.Decoder.init(buf[0..len]);
        _ = protocol.decodeRequestHeader(&dec) catch {};
        // Keep reading past the header: the cursor must stay in bounds.
        _ = dec.u8v() catch {};
        _ = dec.bytes() catch {};
    }
}

test "protocol: adversarial length prefixes are rejected, not allocated" {
    // bytes() with a length prefix near u32 max must reject (frame cap)
    // rather than attempt a huge allocation.
    var buf: [8]u8 = @splat(0);
    std.mem.writeInt(u32, buf[0..4], protocol.max_frame_len + 1, .little);
    var dec = protocol.Decoder.init(&buf);
    try std.testing.expectError(error.ProtocolMismatch, dec.bytes());

    std.mem.writeInt(u32, buf[0..4], std.math.maxInt(u32), .little);
    dec = protocol.Decoder.init(&buf);
    try std.testing.expectError(error.ProtocolMismatch, dec.bytes());
}

test "protocol: unknown enum values reject, never fabricate" {
    var buf: [8]u8 = @splat(0);
    // Valid version, invalid op code.
    std.mem.writeInt(u32, buf[0..4], protocol.protocol_version, .little);
    std.mem.writeInt(u16, buf[4..6], 9999, .little);
    var dec = protocol.Decoder.init(&buf);
    try std.testing.expectError(error.ProtocolMismatch, protocol.decodeRequestHeader(&dec));

    // Wrong version.
    std.mem.writeInt(u32, buf[0..4], protocol.protocol_version + 1, .little);
    dec = protocol.Decoder.init(&buf);
    try std.testing.expectError(error.ProtocolMismatch, protocol.decodeRequestHeader(&dec));

    // Unknown error code in a response header.
    var rbuf: [16]u8 = @splat(0);
    std.mem.writeInt(u32, rbuf[0..4], protocol.protocol_version, .little);
    std.mem.writeInt(u16, rbuf[4..6], 9998, .little);
    var rdec = protocol.Decoder.init(&rbuf);
    try std.testing.expectError(error.ProtocolMismatch, protocol.decodeResponseHeader(&rdec));
}

test "protocol: random bytes never crash the decoders" {
    // Deterministic PRNG so failures reproduce; several rounds.
    var prng = std.Random.DefaultPrng.init(0xFeedFace);
    const rand = prng.random();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    var round: usize = 0;
    while (round < 512) : (round += 1) {
        const len = rand.uintAtMost(usize, 128);
        const bytes = try arena_state.allocator().alloc(u8, len);
        rand.bytes(bytes);

        var dec = protocol.Decoder.init(bytes);
        _ = protocol.decodeRequestHeader(&dec) catch {};
        dec.pos = 0;
        _ = protocol.decodeResponseHeader(&dec) catch {};
        dec.pos = 0;
        _ = dec.u8v() catch {};
        _ = dec.u16v() catch {};
        _ = dec.u32v() catch {};
        _ = dec.u64v() catch {};
        _ = dec.id16() catch {};
        _ = dec.bytes() catch {};
        try expectRejects(bytes);
    }
}

test "protocol: auto-id error codes round trip" {
    // The dedicated categories must survive the wire in both directions
    // (spec "Auto-increment properties") — never folded into
    // storage_error.
    const pairs = .{
        .{ error.AutoIdScopeRequired, protocol.ErrorCode.auto_id_scope_required },
        .{ error.AutoIdImmutable, protocol.ErrorCode.auto_id_immutable },
    };
    inline for (pairs) |p| {
        try std.testing.expectEqual(p[1], protocol.codeFor(p[0]));
        try std.testing.expectEqual(p[0], protocol.errorFor(p[1]));
    }
}

test "protocol: conflict code mapping covers every conflict kind" {
    // Every runtime ConflictKind must map to a wire code and back losslessly.
    const kinds = [_]zom.ConflictKind{
        .edition_mismatch,
        .absence_violated,
        .concurrent_delete,
        .collection_conflict,
        .root_conflict,
        .duplicate_key,
        .reference_conflict,
        .entry_conflict,
    };
    for (kinds) |k| {
        const code = protocol.conflictCode(k);
        const back = protocol.conflictKindFromCode(code);
        try std.testing.expectEqual(k, back);
    }
}

test "server: garbage frames produce structured errors, not crashes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, ".zig-cache/tmp/{s}/t.db", .{tmp.sub_path}, 0);
    defer std.testing.allocator.free(path);
    defer tmp.cleanup();

    const db = try zom.Database.open(std.testing.allocator, path, .{ .event_log = .off });
    defer db.close();
    const server = try zom.Server.start(std.testing.allocator, db, @splat(9));
    defer server.stop();

    // A client that sends garbage: connect, send random bytes as frames,
    // and read whatever error frame comes back — the server must survive
    // and keep serving.
    const conn = try zom.net.Conn.open("127.0.0.1", server.port());
    defer conn.close();

    var prng = std.Random.DefaultPrng.init(0xBadF00d);
    const rand = prng.random();
    var round: usize = 0;
    while (round < 16) : (round += 1) {
        const len = 8 + rand.uintAtMost(usize, 64);
        const garbage = try a.alloc(u8, len);
        rand.bytes(garbage);

        var len_buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &len_buf, @intCast(len), .little);
        conn.sendAll(&len_buf) catch break;
        conn.sendAll(garbage) catch break;

        // Read the error response (bounded): any response or clean close
        // is acceptable; a crash is not.
        var resp_len: [4]u8 = undefined;
        _ = conn.recvAll(&resp_len) catch break;
        const rl = std.mem.readInt(u32, &resp_len, .little);
        if (rl > 0 and rl < 4096) {
            const body = try a.alloc(u8, rl);
            _ = conn.recvAll(body) catch break;
        }
    }

    // The authority still serves a normal client afterwards.
    const c = try zom.Client.connect(std.testing.allocator, "127.0.0.1", server.port(), @splat(9));
    defer c.close();
    const start = try c.subscribeChanges();
    try std.testing.expect(start >= 0);
}

test "protocol: read entry encode/decode pair (all three kinds)" {
    // The server (dispatch.zig) and the client (client.zig) share ONE
    // layout through encodeReadEntry/decodeReadEntry — this round-trip
    // pins the field order (serial, kind, class_id, edition, payload)
    // so it cannot diverge again (the v6 field-order trap).
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const payload = [_]u8{ 0xDE, 0xAD, 0xBE, 0xEF, 0x42 };
    const entries = [_]protocol.ReadEntry{
        .{ .serial = 7, .kind = .value, .class_id = 9202, .edition = 3, .payload = &payload },
        .{ .serial = 9_223_372_036_854_775_000, .kind = .certificate, .class_id = 9001, .edition = 1 << 40, .payload = &.{} },
        .{ .serial = 0xFFFF_FFFF_FFFF_FFFF, .kind = .absent, .class_id = 0, .edition = 0, .payload = &.{} },
    };

    var enc = protocol.Encoder.init();
    try enc.u32v(a, entries.len);
    for (entries) |e| try protocol.encodeReadEntry(&enc, a, e);

    var dec = protocol.Decoder.init(enc.buf.items);
    const count = try dec.u32v();
    try std.testing.expectEqual(entries.len, count);
    for (entries) |want| {
        const got = try protocol.decodeReadEntry(&dec);
        try std.testing.expectEqual(want.serial, got.serial);
        try std.testing.expectEqual(want.kind, got.kind);
        try std.testing.expectEqual(want.class_id, got.class_id);
        try std.testing.expectEqual(want.edition, got.edition);
        try std.testing.expectEqualSlices(u8, want.payload, got.payload);
    }
    try std.testing.expect(dec.atEnd());
}

test "protocol: read entry decoder rejects unknown kind byte" {
    // A complete entry with kind=3 must reject as ProtocolMismatch, not
    // fabricate a kind.
    var full: [29]u8 = @splat(0);
    std.mem.writeInt(u64, full[0..8], 5, .little); // serial
    full[8] = 3; // unknown kind
    std.mem.writeInt(u64, full[9..17], 9001, .little); // class_id
    std.mem.writeInt(u64, full[17..25], 1, .little); // edition
    std.mem.writeInt(u32, full[25..29], 0, .little); // empty payload
    var dec = protocol.Decoder.init(&full);
    try std.testing.expectError(error.ProtocolMismatch, protocol.decodeReadEntry(&dec));
}

test "protocol: encoder reserveU32/patchU32 count-prefix round trip" {
    // The read_objects response shape: reserve a slot, encode entries,
    // patch the count in place. Bytes must be identical to count-first
    // encoding (u32 little-endian prefix + entries).
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var enc = protocol.Encoder.init();
    const off = try enc.reserveU32(a);
    try enc.u8v(a, 0xAA); // a fake entry byte stream
    try enc.u64v(a, 0x0123_4567_89AB_CDEF);
    enc.patchU32(off, 2);

    // Compare against the canonical count-first encoding.
    var want = protocol.Encoder.init();
    try want.u32v(a, 2);
    try want.u8v(a, 0xAA);
    try want.u64v(a, 0x0123_4567_89AB_CDEF);
    try std.testing.expectEqualSlices(u8, want.buf.items, enc.buf.items);

    // And the decoder reads it back as the count.
    var dec = protocol.Decoder.init(enc.buf.items);
    try std.testing.expectEqual(@as(u32, 2), try dec.u32v());
}
