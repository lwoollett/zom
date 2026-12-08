//! Wire dispatch: the server's op-code switch over the decoded request
//! body, plus the shared response encoders (serial lists, commit results)
//! and transaction lookup. Framing/session policing live in server.zig;
//! this file only executes operations.

const std = @import("std");
const protocol = @import("protocol.zig");
const transaction_mod = @import("../transaction/transaction.zig");
const Transaction = transaction_mod.Transaction;
const server_mod = @import("server.zig");
const Server = server_mod.Server;
const sleepMs = server_mod.sleepMs;

pub fn dispatch(state: *Server.ConnState, hdr: protocol.RequestHeader, dec: *protocol.Decoder, enc: *protocol.Encoder) !void {
    const a = state.arena_state.allocator();
    switch (hdr.op) {
        .open_session => {
            const token = try dec.id16();
            if (!std.mem.eql(u8, &token, &state.server.token)) {
                return error.PermissionDenied;
            }
            var sid: [16]u8 = undefined;
            const n = state.server.next_session.fetchAdd(1, .monotonic);
            std.mem.writeInt(u64, sid[0..8], n, .little);
            @memset(sid[8..], 0);
            state.session_id = sid;

            state.server.mutex.lock();
            defer state.server.mutex.unlock();
            try state.server.sessions.put(state.server.alloc, sid, {});

            try enc.id16(a, sid);
            try enc.id16(a, state.server.db.db_id);
            try enc.u64v(a, state.server.db.incarnation);
            try enc.u64v(a, state.server.db.schema_epoch);
            try enc.u64v(a, state.server.db.commit_seq);
        },
        .close_session => {
            // connThread cleanup handles teardown on disconnect.
        },
        .get_metadata => {
            const info = try state.server.db.inspect();
            try enc.id16(a, state.server.db.db_id);
            try enc.u64v(a, state.server.db.incarnation);
            try enc.u64v(a, state.server.db.commit_seq);
            try enc.u64v(a, state.server.db.schema_epoch);
            try enc.u64v(a, info.objects);
            // Protocol v5: the registered schema — classes (layout,
            // parent) and every dynamic-property descriptor, so remote
            // clients discover ids/kinds instead of hardcoding hashes.
            const reg = &state.server.db.registry;
            try enc.u32v(a, @intCast(reg.by_class.count()));
            var cit = reg.by_class.iterator();
            while (cit.next()) |e| {
                try enc.u64v(a, e.key_ptr.*);
                try enc.u32v(a, e.value_ptr.*.layout_version);
                try enc.u64v(a, reg.parent_of.get(e.key_ptr.*) orelse 0);
            }
            try enc.u32v(a, @intCast(reg.dynamic.items.len));
            for (reg.dynamic.items) |d| {
                try enc.u64v(a, d.class_id);
                try enc.u32v(a, d.property_id);
                try enc.bytes(a, d.name);
                try enc.u8v(a, @backingInt(d.kind));
                try enc.u8v(a, @intFromBool(d.optional));
            }
            // Protocol v7: registered method descriptors (spec "Server
            // execution") — the callable surface is discoverable.
            {
                state.server.mutex.lock();
                defer state.server.mutex.unlock();
                try enc.u32v(a, @intCast(state.server.methods.items.len));
                for (state.server.methods.items) |m| {
                    try enc.u32v(a, m.method_id);
                    try enc.u8v(a, @backingInt(m.transaction_mode));
                    try enc.u32v(a, m.max_input_bytes);
                    try enc.bytes(a, m.input_schema);
                    try enc.bytes(a, m.output_schema);
                    try enc.bytes(a, m.authorisation_policy);
                    // Protocol v8: deterministic descriptor pin — a client
                    // that pinned the surface detects a descriptor changed
                    // under a stable method_id.
                    try enc.u64v(a, server_mod.Method.descriptorHash(m));
                    // Protocol v14: server-execution-time and response-
                    // size limits (spec "Resource controls" MUST-list).
                    try enc.u64v(a, m.max_duration_ms);
                    try enc.u32v(a, m.max_output_bytes);
                }
            }
        },
        .get_status => {
            // Protocol v9: the diagnostic snapshot (spec "Diagnostics —
            // Inspection API"). Read-only, no transaction context.
            const info = try state.server.db.inspect();
            try enc.u64v(a, info.snapshot_seq_current);
            try enc.u64v(a, info.txns_begun);
            try enc.u64v(a, info.txns_completed);
            try enc.u64v(a, info.txns_discarded);
            try enc.u64v(a, info.commits);
            // Conflict histogram: count first, then one u64v per kind in
            // declaration order (the client reconstructs by index).
            try enc.u32v(a, @intCast(info.conflicts.len));
            for (info.conflicts) |n| try enc.u64v(a, n);
            try enc.u64v(a, info.commit_latency_ema_ns);
            try enc.u64v(a, info.commit_latency_samples);
            try enc.u64v(a, info.object_reads);
            try enc.u64v(a, info.collection_reads);
            try enc.u64v(a, info.notification_backlog);
            try enc.u32v(a, info.notification_subscribers);
            try enc.u8v(a, @intFromBool(info.notification_ever_overflowed));
            try enc.u64v(a, info.wal_log_pages);
            try enc.u64v(a, info.wal_checkpointed_pages);
            try enc.u64v(a, info.freelist_pages);
            try enc.u64v(a, info.migration_shadow_rows);
        },
        .begin_transaction => {
            const mode_raw = try dec.u8v();
            const mode: transaction_mod.Mode = switch (mode_raw) {
                0 => .read_only,
                1 => .read_write,
                else => return error.ProtocolMismatch,
            };
            const tx = try state.alloc.create(Transaction);
            errdefer state.alloc.destroy(tx);
            // Server transactions live in the connection's arena memory but
            // use the database allocator for their own arenas.
            tx.* = try Transaction.beginUnowned(state.server.db, mode);
            const txn_id = state.next_txn_id;
            state.next_txn_id += 1;
            try state.txns.put(state.arena_state.allocator(), txn_id, tx);
            try enc.u64v(a, txn_id);
            try enc.u64v(a, tx.snapshot_seq);
        },
        .create_object => {
            const tx = try txnFor(state, try dec.u64v());
            const class_id = try dec.u64v();
            const layout = try dec.u32v();
            const payload = try dec.bytes();
            const result = try tx.createRaw(class_id, layout, payload);
            try enc.u64v(a, result.serial);
            // Assigned auto-increment values (protocol v2): remote
            // read-your-writes without a follow-up read round trip.
            try enc.u32v(a, @intCast(result.assigned.len));
            for (result.assigned) |ap| {
                try enc.u32v(a, ap.property_id);
                try enc.u64v(a, ap.value);
            }
        },
        .update_object => {
            const tx = try txnFor(state, try dec.u64v());
            const serial = try dec.u64v();
            const class_id = try dec.u64v();
            const layout = try dec.u32v();
            const payload = try dec.bytes();
            try tx.updateRaw(serial, class_id, layout, payload);
        },
        .delete_object => {
            const tx = try txnFor(state, try dec.u64v());
            try tx.deleteBySerial(try dec.u64v());
        },
        .read_objects => {
            const tx = try txnFor(state, try dec.u64v());
            const count = try dec.u32v();
            if (count > 4096) return error.ProtocolMismatch;

            // Count is only known after the entries are encoded; reserve a
            // slot and patch it in place (Encoder.reserveU32/patchU32).
            const count_off = try enc.reserveU32(a);
            var n_ok: u32 = 0;
            var i: u32 = 0;
            while (i < count) : (i += 1) {
                const serial = try dec.u64v();
                const has_cached = try dec.u8v();
                const cached_edition: u64 = if (has_cached != 0) try dec.u64v() else 0;

                const raw = tx.readRaw(serial) catch |err| switch (err) {
                    error.NotFound => {
                        // Absent entry; the client raises NotFound.
                        try protocol.encodeReadEntry(enc, a, .{
                            .serial = serial,
                            .kind = .absent,
                            .class_id = 0,
                            .edition = 0,
                            .payload = &.{},
                        });
                        n_ok += 1;
                        continue;
                    },
                    else => return err,
                };
                if (has_cached != 0 and cached_edition == raw.edition) {
                    // Edition certificate: the cached copy is valid for this
                    // snapshot; no payload crosses the wire.
                    try protocol.encodeReadEntry(enc, a, .{
                        .serial = serial,
                        .kind = .certificate,
                        .class_id = raw.class_id,
                        .edition = raw.edition,
                        .payload = &.{},
                    });
                } else {
                    try protocol.encodeReadEntry(enc, a, .{
                        .serial = serial,
                        .kind = .value,
                        .class_id = raw.class_id,
                        .edition = raw.edition,
                        .payload = raw.payload,
                    });
                }
                n_ok += 1;
            }
            enc.patchU32(count_off, n_ok);
        },
        .get_root => {
            const tx = try txnFor(state, try dec.u64v());
            const name = try dec.bytes();
            const rec = try tx.getRootRaw(name);
            try enc.u8v(a, if (rec != null) 1 else 0);
            if (rec) |r| {
                try enc.u64v(a, r.serial);
                try enc.u64v(a, r.class_id);
            }
        },
        .set_root => {
            const tx = try txnFor(state, try dec.u64v());
            const name = try dec.bytes();
            const serial = try dec.u64v();
            const class_id = try dec.u64v();
            try tx.setRootRaw(name, serial, class_id);
        },
        .commit_transaction => {
            const txn_id = try dec.u64v();
            const tx = try txnFor(state, txn_id);
            const has_key = try dec.u8v();
            if (has_key != 0) {
                const client_id = try dec.id16();
                const request_id = try dec.id16();
                const request_seq = try dec.u64v();
                try tx.setRequestKey(.{
                    .client_id = client_id,
                    .request_id = request_id,
                    .request_seq = request_seq,
                });
            }
            const result = try tx.commit();
            _ = state.txns.remove(txn_id);
            // Trace correlation (protocol v18): the traced commit's
            // durable sequence (or conflict value) is the join key
            // back to the reply the caller sees — logged BEFORE the
            // reply is encoded so a crash in between still leaves the
            // trail. Untraced commits log nothing.
            if (hdr.trace_id != 0) switch (result) {
                .committed => |c| state.server.db.event_log.log(
                    "wire_commit",
                    "trace={d} seq={d} outcome=committed",
                    .{ hdr.trace_id, c.commit_sequence },
                ),
                .conflict => |c| state.server.db.event_log.log(
                    "wire_commit",
                    "trace={d} outcome=conflict kind={d} serial={d}",
                    .{ hdr.trace_id, @backingInt(c.kind), c.serial },
                ),
            };
            // Encode the reply BEFORE freeing the transaction: conflict
            // values carry transaction-arena slices (duplicate_key's key
            // bytes are dupe'd into tx.arena()), so deinit-then-encode
            // reads freed memory — found by examples/garage, the first
            // wire path to surface a keyed conflict.
            errdefer {
                tx.deinit();
                state.alloc.destroy(tx);
            }
            try encodeCommitResult(enc, a, result);
            tx.deinit();
            state.alloc.destroy(tx);
        },
        .abort_transaction => {
            const txn_id = try dec.u64v();
            const tx = try txnFor(state, txn_id);
            tx.abort();
            _ = state.txns.remove(txn_id);
            tx.deinit();
            state.alloc.destroy(tx);
        },
        .get_commit_outcome => {
            const client_id = try dec.id16();
            const request_id = try dec.id16();
            const rec = try state.server.db.lookupOutcome(client_id, request_id);
            try enc.u8v(a, if (rec != null) 1 else 0);
            if (rec) |r| try enc.u64v(a, r.commit_sequence);
        },
        .create_collection => {
            const tx = try txnFor(state, try dec.u64v());
            const kind = try dec.u8v(); // 0 = set, 1 = dict, 2 = sequence (v4)
            const element_class_id = try dec.u64v();
            if (kind == 0) {
                const serial = try tx.createSetRaw(element_class_id);
                try enc.u64v(a, serial);
            } else if (kind == 2) {
                const serial = try tx.createSeqRaw(element_class_id);
                try enc.u64v(a, serial);
            } else {
                const key_kind = try dec.u8v();
                const unique_raw = try dec.u8v();
                const serial = try tx.createDictRaw(element_class_id, key_kind, unique_raw != 0);
                try enc.u64v(a, serial);
            }
        },
        .seq_set_at => {
            const tx = try txnFor(state, try dec.u64v());
            const serial = try dec.u64v();
            const position = try dec.u64v();
            const member = try dec.u64v();
            try tx.seqSetAtRaw(serial, position, member);
        },
        .seq_swap => {
            const tx = try txnFor(state, try dec.u64v());
            const serial = try dec.u64v();
            const a_pos = try dec.u64v();
            const b_pos = try dec.u64v();
            try tx.seqSwapRaw(serial, a_pos, b_pos);
        },
        .delete_collection => {
            const tx = try txnFor(state, try dec.u64v());
            try tx.deleteCollectionRaw(try dec.u64v());
        },
        .set_add => {
            const tx = try txnFor(state, try dec.u64v());
            try tx.setAddRaw(try dec.u64v(), try dec.u64v());
        },
        .set_remove => {
            const tx = try txnFor(state, try dec.u64v());
            try tx.setRemoveRaw(try dec.u64v(), try dec.u64v());
        },
        .set_contains => {
            const tx = try txnFor(state, try dec.u64v());
            const present = try tx.setContainsRaw(try dec.u64v(), try dec.u64v());
            try enc.u8v(a, if (present) 1 else 0);
        },
        .set_members => {
            const tx = try txnFor(state, try dec.u64v());
            const members = try tx.setMembersRaw(try dec.u64v(), a);
            try encodeSerialList(enc, a, members);
        },
        .dict_put => {
            const tx = try txnFor(state, try dec.u64v());
            try tx.dictPutRaw(try dec.u64v(), try dec.bytes(), try dec.u64v());
        },
        .dict_remove => {
            const tx = try txnFor(state, try dec.u64v());
            try tx.dictRemoveRaw(try dec.u64v(), try dec.bytes());
        },
        .dict_get => {
            const tx = try txnFor(state, try dec.u64v());
            const member = try tx.dictGetRaw(try dec.u64v(), try dec.bytes());
            try enc.u8v(a, if (member != null) 1 else 0);
            if (member) |m| try enc.u64v(a, m);
        },
        .dict_entries => {
            const tx = try txnFor(state, try dec.u64v());
            const entries = try tx.dictIterRaw(try dec.u64v(), a);
            try enc.u32v(a, @intCast(entries.len));
            for (entries) |e| {
                try enc.bytes(a, e.key);
                try enc.u64v(a, e.member);
            }
        },
        .inverse_of => {
            const tx = try txnFor(state, try dec.u64v());
            const rel_id = try dec.u32v();
            const target = try dec.u64v();
            const members = try tx.inverseOfRaw(target, rel_id, a);
            try encodeSerialList(enc, a, members);
        },
        .all_instances => {
            const tx = try txnFor(state, try dec.u64v());
            const class_id = try dec.u64v();
            const serials = try tx.allInstancesRaw(class_id, a);
            try encodeSerialList(enc, a, serials);
        },
        .mk_entries => {
            const tx = try txnFor(state, try dec.u64v());
            const rel_id = try dec.u32v();
            const owner = try dec.u64v();
            const entries = try tx.mkIterRaw(owner, rel_id, a);
            try enc.u32v(a, @intCast(entries.len));
            for (entries) |e| {
                try enc.bytes(a, e.key);
                try enc.u64v(a, e.member);
            }
        },
        .emit_event => {
            const tx = try txnFor(state, try dec.u64v());
            const topic = try dec.bytes();
            const payload = try dec.bytes();
            try tx.emitEvent(topic, payload);
        },
        .mk_get => {
            const tx = try txnFor(state, try dec.u64v());
            const rel_id = try dec.u32v();
            const owner = try dec.u64v();
            const key = try dec.bytes();
            const member = try tx.mkGetRaw(owner, rel_id, key);
            try enc.u64v(a, member orelse 0); // serial 0 = absent (never valid)
        },
        .mk_count => {
            const tx = try txnFor(state, try dec.u64v());
            const rel_id = try dec.u32v();
            const owner = try dec.u64v();
            try enc.u64v(a, try tx.mkCountRaw(owner, rel_id));
        },

        .subscribe_changes => {
            // Establish (or re-establish) the session's change subscription;
            // the cursor starts at the current committed sequence.
            state.server.mutex.lock();
            state.change_cursor = state.server.db.commit_seq;
            state.server.mutex.unlock();
            try enc.u64v(a, state.change_cursor.?);
        },
        .subscribe_notifications => {
            // Protocol v19: subscribe this CONNECTION to the best-effort
            // notification facility with the wire-carried target (spec
            // "Subscription targets"). The durable change stream is NOT
            // touched — it stays unfiltered by design (INV-08 gap
            // detection requires every batch).
            const target = try protocol.decodeSubscriptionTarget(dec);
            try state.notifSubscribe(target);
        },
        .poll_notifications => {
            // Protocol v19: long-poll the connection's staged hints until
            // one is available, the timeout elapses, or the wire deadline
            // passes. Duplicate delivery is permitted; the staged buffer
            // is bounded and overflow delivers a `resync` indication
            // instead of the dropped hints (best-effort contract — same
            // shape as the embedded queue's per-dispatch resync).
            const timeout_ms = try dec.u32v();
            var deadline = @import("../diagnostics/events.zig").wallClockMillis() + @as(i64, timeout_ms);
            if (hdr.deadline_ms != 0) {
                const wire_dl: i64 = @intCast(hdr.deadline_ms);
                if (wire_dl < deadline) deadline = wire_dl;
            }
            if (!state.notif_subscribed) return error.PermissionDenied;
            // Encode reply body OUTSIDE the staged lock: under the lock,
            // take a snapshot (resync latch + hint batch + counts), then
            // drain.
            var snap_n: usize = 0;
            var staged_buf: [Server.ConnState.notif_capacity]Server.ConnState.StagedNotif = undefined;
            while (true) {
                state.notif_mutex.lock();
                if (state.notif_resync or state.notif_staged.items.len > 0) {
                    var i: usize = 0;
                    if (state.notif_resync) {
                        staged_buf[0] = .{ .kind = .resync };
                        i = 1;
                        snap_n = 1;
                        state.notif_resync = false;
                    }
                    // Take everything staged (the wire client drains all;
                    // duplicate delivery is permitted but pointless here).
                    for (state.notif_staged.items) |s| {
                        if (i >= staged_buf.len) break;
                        staged_buf[i] = s;
                        i += 1;
                    }
                    snap_n = i;
                    state.notif_staged.clearRetainingCapacity();
                    state.notif_mutex.unlock();
                    try enc.u32v(a, @intCast(snap_n));
                    for (staged_buf[0..snap_n]) |s| {
                        try enc.u8v(a, @backingInt(s.kind));
                        try enc.u64v(a, s.serial);
                        try enc.u64v(a, s.commit_sequence);
                        try enc.u64v(a, s.class_id);
                        try enc.bytes(a, s.topic);
                    }
                    // Freed by the caller's drain below, not here.
                    for (staged_buf[0..snap_n]) |s| {
                        if (s.topic.len > 0) state.alloc.free(s.topic);
                    }
                    return;
                }
                state.notif_mutex.unlock();
                const now = @import("../diagnostics/events.zig").wallClockMillis();
                if (now >= deadline) {
                    try enc.u32v(a, 0);
                    return;
                }
                sleepMs(5);
            }
        },
        .poll_changes => {
            // Long-poll: block server-side until batches exist past the
            // subscription cursor, the client timeout elapses, or the max
            // batch count is reached. Duplicate delivery is harmless.
            const timeout_ms = try dec.u32v();
            var deadline = @import("../diagnostics/events.zig").wallClockMillis() + @as(i64, timeout_ms);
            // Wire deadline (protocol v15) also bounds the long-poll:
            // whichever expires first ends the wait with the empty
            // batch, exactly as a client timeout would.
            if (hdr.deadline_ms != 0) {
                const wire_dl: i64 = @intCast(hdr.deadline_ms);
                if (wire_dl < deadline) deadline = wire_dl;
            }
            while (true) {
                const cursor = state.change_cursor orelse return error.PermissionDenied;
                const batches = try state.server.db.getChanges(a, cursor, 256);
                if (batches.len > 0) {
                    var last: u64 = cursor;
                    for (batches) |b| {
                        if (b.sequence > last) last = b.sequence;
                    }
                    state.change_cursor = last;
                    try enc.u32v(a, @intCast(batches.len));
                    for (batches) |b| {
                        try enc.u64v(a, b.sequence);
                        try enc.u64v(a, b.incarnation);
                        try enc.u64v(a, b.schema_epoch);
                        try encodeSerialList(enc, a, b.changed_serials);
                        try encodeSerialList(enc, a, b.deleted_serials);
                        try encodeSerialList(enc, a, b.changed_collections);
                        try encodeSerialList(enc, a, b.changed_extents);
                        try enc.u8v(a, if (b.roots_changed) 1 else 0);
                    }
                    return;
                }
                const now = @import("../diagnostics/events.zig").wallClockMillis();
                if (now >= deadline) {
                    try enc.u32v(a, 0);
                    return;
                }
                sleepMs(5);
            }
        },
        .freeze_object => {
            const tx = try txnFor(state, try dec.u64v());
            const serial = try dec.u64v();
            const flags_before = (try tx.readRaw(serial)).edition;
            try tx.freezeSerial(serial);
            _ = flags_before;
        },
        .thaw_object => {
            // Thaw is an authority-level explicit protocol: it runs in its
            // own durable write transaction, not the caller's transaction.
            const serial = try dec.u64v();
            try state.server.db.thaw(serial);
        },
        .get_dynamic => {
            const tx = try txnFor(state, try dec.u64v());
            const serial = try dec.u64v();
            const property_id = try dec.u32v();
            const value = try tx.getDynamic(serial, property_id);
            try enc.u8v(a, if (value != null) 1 else 0);
            if (value) |v| {
                try encodeDynamicValueWire(a, enc, transaction_mod.Transaction.DynamicValue, v);
            }
        },
        .set_dynamic => {
            const tx = try txnFor(state, try dec.u64v());
            const serial = try dec.u64v();
            const property_id = try dec.u32v();
            const value = try tryDecodeDynamicValueWire(dec);
            try tx.setDynamic(serial, property_id, value);
        },
        .dynamic_member_add => {
            const tx = try txnFor(state, try dec.u64v());
            const serial = try dec.u64v();
            const property_id = try dec.u32v();
            const member = try dec.u64v();
            try tx.dynamicMemberAdd(serial, property_id, member);
        },
        .dynamic_member_remove => {
            const tx = try txnFor(state, try dec.u64v());
            const serial = try dec.u64v();
            const property_id = try dec.u32v();
            const member = try dec.u64v();
            try tx.dynamicMemberRemove(serial, property_id, member);
        },
        .dynamic_member_members => {
            const tx = try txnFor(state, try dec.u64v());
            const serial = try dec.u64v();
            const property_id = try dec.u32v();
            const members = try tx.dynamicMemberMembersRaw(serial, property_id, a);
            try encodeSerialList(enc, a, members);
        },
        .seq_append => {
            // Protocol v12: wire face of Transaction.seqAppendRaw — the
            // same staging path the scm runner drives (member resolved
            // inside the snapshot, overlay append at the next dense
            // position, revision dependency recorded).
            const tx = try txnFor(state, try dec.u64v());
            const serial = try dec.u64v();
            const member = try dec.u64v();
            try tx.seqAppendRaw(serial, member);
        },
        .seq_entries => {
            // Protocol v12: FINAL merged order (committed + staged,
            // read-your-writes) in position order — the same entries
            // tx.seqMembersRaw returns, with the same coarse revision
            // dependency (positions shift on any sequence mutation).
            const tx = try txnFor(state, try dec.u64v());
            const serial = try dec.u64v();
            const members = try tx.seqMembersRaw(serial, a);
            try encodeSerialList(enc, a, members);
        },
        .build_payload => {
            // Protocol v11: canonical payload construction from
            // (name, value) pairs (wire face of buildRawPayload). Pure
            // computation — stages nothing, mutates nothing — but it
            // needs an ACTIVE transaction context like every other op
            // (txnFor enforces that; the session's registry view is
            // what the names resolve against).
            const tx = try txnFor(state, try dec.u64v());
            const class_id = try dec.u64v();
            const count = try dec.u32v();
            // Same per-pair bound as read_objects' batch cap: a count
            // beyond what the frame could hold is corruption, not
            // allocation pressure.
            if (count > 4096) return error.ProtocolMismatch;
            const props = try a.alloc(Transaction.RawProp, count);
            for (props) |*p| {
                p.name = try dec.bytes();
                p.value = try tryDecodeDynamicValueWire(dec);
            }
            const payload = try tx.buildRawPayload(class_id, props);
            try enc.bytes(a, payload);
        },
        .read_outbox => {
            const consumer = try dec.bytes();
            const since_raw = try dec.u64v();
            const since: ?u64 = if (since_raw == 0) null else since_raw;
            const limit = try dec.u32v();
            const events = try state.server.db.readOutbox(a, consumer, since, limit);
            defer state.server.db.freeOutboxEvents(a, events);
            try enc.u32v(a, @intCast(events.len));
            for (events) |e| {
                try enc.u64v(a, e.position);
                try enc.u64v(a, e.commit_sequence);
                try enc.bytes(a, e.topic);
                try enc.bytes(a, e.payload);
            }
        },
        .ack_outbox => {
            const consumer = try dec.bytes();
            const position = try dec.u64v();
            try state.server.db.ackOutbox(consumer, position);
        },
        .allocate_ids => {
            // Reserve a range of persistent serials for the client
            // (spec "Initial operations": AllocateObjectIds).
            const count = try dec.u32v();
            if (count == 0 or count > 4096) return error.ProtocolMismatch;
            const base = state.server.db.allocateSerialRange(count) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.StorageError,
            };
            try enc.u64v(a, base);
            try enc.u32v(a, count);
        },
        .repair_plan => {
            // Protocol v16 (spec "Repairs"): the wire face of the
            // operator dry-run. Same gate + trust rules as
            // repair_apply, minus the write: plan, encode, done.
            const body = try readRepairRequest(dec);
            try gateRemoteRepair(state);
            const plan = try state.server.db.planRepairs(a, .{ .authorized = true });
            var plan_owned = plan;
            defer plan_owned.deinit();
            try encodeRepairPlanReply(enc, a, &plan_owned, body.waiver_hint);
            state.server.db.event_log.log("repair_plan_wire", "actions={d} refusals={d}", .{ plan.actions.len, plan.refusals.len });
        },
        .repair_apply => {
            // Protocol v16 (spec "Repairs"): the wire face of the
            // operator flow. The client sends ONLY the backup
            // decision (waiver bit); the PLAN IS REGENERATED
            // SERVER-SIDE — a client-submitted action list would be
            // exactly the "client-provided deltas MUST NOT be
            // trusted" hazard (spec "Security model"). The backup
            // destination is server-derived from the database path
            // (`<db>.repair.bak`): a remote caller must never aim
            // filesystem writes. applyRepairs runs backup-or-waiver
            // (MUST 4), one transactional apply (MUST 5), audit
            // entries (MUST 6), and returns the fresh full
            // re-certification (MUST 7) in the reply.
            const body = try readRepairRequest(dec);
            try gateRemoteRepair(state);
            const backup_path = try std.fmt.allocPrint(a, "{s}.repair.bak", .{state.server.db.path});
            const plan = try state.server.db.planRepairs(a, .{ .authorized = true });
            var plan_owned = plan;
            defer plan_owned.deinit();
            var outcome = try state.server.db.applyRepairs(a, &plan_owned, .{
                .authorized = true,
                .backup_path = if (body.waiver_hint) null else backup_path,
                .waiver = body.waiver_hint,
            });
            defer outcome.deinit();
            // Protocol v17: echo the server-regenerated plan's ACTION
            // records (same shared layout as repair_plan's reply) so the
            // reply is a replay-proof: WHAT was applied, not just how
            // many. The plan still originates entirely server-side.
            try enc.u8v(a, if (body.waiver_hint) 1 else 0);
            try enc.u64v(a, plan.actions.len); // actions applied
            try enc.u32v(a, @intCast(plan.actions.len));
            for (plan.actions) |action| {
                try protocol.encodeRepairActionRecord(enc, a, action);
            }
            try encodeProblemRecords(enc, a, outcome.report.problems);
            state.server.db.event_log.log("repair_apply_wire", "actions={d} problems={d} waiver={}", .{ plan.actions.len, outcome.report.problems.len, body.waiver_hint });
        },
        .execute_method => {
            // Registered server execution: a pre-registered operation with
            // an id and input payload — no arbitrary code from clients.
            // Descriptor enforcement (spec "Server execution"):
            // transaction_mode and resource_limits.max_input_bytes are
            // checked HERE, before the body runs; both decisions land in
            // the event log so <db>.events.log stays the debugging trail.
            const txn_id = try dec.u64v();
            const tx = try txnFor(state, txn_id);
            const method_id = try dec.u32v();
            const input = try dec.bytes();
            const m = state.server.methodFor(method_id) orelse {
                return error.NotFound;
            };
            // Trace correlation (protocol v18): a traced method call
            // leaves a `method_run` event at entry and a `method_ok`
            // event on success — the join keys connecting an
            // application method to its wire call (spec "Diagnostics —
            // Trace correlation": reads, remote calls, and commit
            // result under one trace id). Untraced success logs
            // nothing; rejections always log `method_reject`, now
            // carrying the trace id (0 = untraced).
            if (hdr.trace_id != 0) {
                state.server.db.event_log.log("method_run", "trace={d} method={d} input_len={d}", .{ hdr.trace_id, method_id, input.len });
            }
            if (m.transaction_mode == .read_write and tx.mode == .read_only) {
                state.server.db.event_log.log("method_reject", "op=execute_method method={d} reason=read_only_context trace={d}", .{ method_id, hdr.trace_id });
                return error.WriteToReadOnly;
            }
            if (input.len > m.max_input_bytes) {
                state.server.db.event_log.log("method_reject", "op=execute_method method={d} reason=input_limit len={d} max={d} trace={d}", .{ method_id, input.len, m.max_input_bytes, hdr.trace_id });
                return error.ResourceLimitExceeded;
            }
            // resource_limits (descriptor field): server-execution time
            // (spec "Resource controls"), bracketed wall-clock. Checked
            // when the body returns — the enforced bound on a HUNG body
            // remains connection teardown (recorded spec divergence:
            // no per-request wire deadline) — but an over-long body's
            // output is refused and the transaction aborted: the caller
            // never receives a result the descriptor promised not to
            // take this long to produce.
            const run_start_ms = @import("../diagnostics/events.zig").wallClockMillis();
            // Cooperative-bail bracket: the body's durationBudgetMs()
            // reports the descriptor budget from inside `run` (minus
            // anything the caller already waited before dispatch), so a
            // budget-aware body finishes INSIDE the bound the
            // post-hoc check enforces instead of being refused after
            // the fact. Cleared as soon as `run` returns. The request's
            // wire deadline (protocol v15) tightens the bracket when it
            // expires first, so a body honoring its budget readings
            // also finishes inside the caller's deadline.
            var method_deadline = run_start_ms + @as(i64, @intCast(m.max_duration_ms));
            if (hdr.deadline_ms != 0) {
                const wire_dl: i64 = @intCast(hdr.deadline_ms);
                if (wire_dl < method_deadline) method_deadline = wire_dl;
            }
            tx.method_deadline_ms = method_deadline;
            const out = try m.run(tx, input, a);
            tx.method_deadline_ms = null;
            const ran_ms: u64 = @intCast(@max(@import("../diagnostics/events.zig").wallClockMillis() - run_start_ms, 0));
            const ran_over_wire = hdr.deadline_ms != 0 and
                @import("../diagnostics/events.zig").wallClockMillis() >= @as(i64, @intCast(hdr.deadline_ms));
            if (ran_ms > m.max_duration_ms or ran_over_wire) {
                state.server.db.event_log.log("method_reject", "op=execute_method method={d} reason=duration ran_ms={d} max={d} wire_deadline={d} trace={d}", .{ method_id, ran_ms, m.max_duration_ms, hdr.deadline_ms, hdr.trace_id });
                tx.abort();
                return error.TransactionExpired;
            }
            if (out.len > m.max_output_bytes) {
                state.server.db.event_log.log("method_reject", "op=execute_method method={d} reason=output_limit len={d} max={d} trace={d}", .{ method_id, out.len, m.max_output_bytes, hdr.trace_id });
                tx.abort();
                return error.ResourceLimitExceeded;
            }
            if (m.transaction_mode == .read_only and tx.hasStagedWrites()) {
                // A declared-pure method staged writes into the caller's
                // transaction: abort the whole transaction — its staged
                // state is now untrusted (it may include writes the
                // caller never asked for).
                state.server.db.event_log.log("method_reject", "op=execute_method method={d} reason=pure_method_staged_writes writes={d} trace={d}", .{ method_id, tx.created.count() + tx.updated.count() + tx.deleted.count(), hdr.trace_id });
                tx.abort();
                return error.LifetimeViolation;
            }
            if (hdr.trace_id != 0) {
                state.server.db.event_log.log("method_ok", "trace={d} method={d} ran_ms={d} out_len={d}", .{ hdr.trace_id, method_id, ran_ms, out.len });
            }
            try enc.bytes(a, out);
        },
        .get_changes => {
            const since = try dec.u64v();
            const max = try dec.u32v();
            const batches = try state.server.db.getChanges(a, since, max);
            defer {
                for (batches) |b| {
                    a.free(b.changed_serials);
                    a.free(b.deleted_serials);
                    a.free(b.changed_collections);
                    a.free(b.changed_extents);
                }
                a.free(batches);
            }
            try enc.u32v(a, @intCast(batches.len));
            for (batches) |b| {
                try enc.u64v(a, b.sequence);
                try enc.u64v(a, b.incarnation);
                try enc.u64v(a, b.schema_epoch);
                try encodeSerialList(enc, a, b.changed_serials);
                try encodeSerialList(enc, a, b.deleted_serials);
                try encodeSerialList(enc, a, b.changed_collections);
                try encodeSerialList(enc, a, b.changed_extents);
                try enc.u8v(a, if (b.roots_changed) 1 else 0);
            }
        },
    }
}

pub fn encodeSerialList(enc: *protocol.Encoder, a: std.mem.Allocator, serials: []const u64) !void {
    try enc.u32v(a, @intCast(serials.len));
    var b8: [8]u8 = undefined;
    for (serials) |s| {
        std.mem.writeInt(u64, &b8, s, .little);
        try enc.buf.appendSlice(a, &b8);
    }
}

/// One shared wire layout for a dynamic VALUE (get_dynamic reply,
/// set_dynamic request, build_payload pairs): a u8 kind code (1..9)
/// followed by the kind's bytes. get_dynamic's server encoder and
/// set_dynamic/build_payload's server decoder live HERE so the field
/// order cannot diverge again (the v6 entry-layout lesson); the client
/// mirrors are RemoteTxn.setDynamic/getDynamic in client.zig, pair-covered
/// by the protocol v11 tests.
pub fn encodeDynamicValueWire(
    a: std.mem.Allocator,
    enc: *protocol.Encoder,
    comptime DynamicValue: type,
    v: DynamicValue,
) !void {
    var b8: [8]u8 = undefined;
    switch (v) {
        .boolean => |b| {
            try enc.u8v(a, 1);
            try enc.u8v(a, @intFromBool(b));
        },
        .int => |i| {
            try enc.u8v(a, 2);
            std.mem.writeInt(u64, &b8, @bitCast(i), .little);
            try enc.buf.appendSlice(a, &b8);
        },
        .uint => |u| {
            try enc.u8v(a, 3);
            std.mem.writeInt(u64, &b8, u, .little);
            try enc.buf.appendSlice(a, &b8);
        },
        .text => |t| {
            try enc.u8v(a, 4);
            try enc.bytes(a, t);
        },
        .reference => |oid| {
            try enc.u8v(a, 5);
            try enc.id16(a, oid.database_id);
            std.mem.writeInt(u64, &b8, oid.serial, .little);
            try enc.buf.appendSlice(a, &b8);
        },
        // S4.3 blessed scalars (protocol v4): 8-byte LE units/ms.
        .decimal, .date, .time, .timestamp => |units| {
            const code: u8 = switch (v) {
                .decimal => 6,
                .date => 7,
                .time => 8,
                .timestamp => 9,
                else => unreachable,
            };
            try enc.u8v(a, code);
            std.mem.writeInt(u64, &b8, @bitCast(units), .little);
            try enc.buf.appendSlice(a, &b8);
        },
    }
}

/// The decode half of the shared dynamic-value layout. Unknown kind codes
/// are ProtocolMismatch — wire decoders never fabricate.
pub fn tryDecodeDynamicValueWire(dec: *protocol.Decoder) !transaction_mod.Transaction.DynamicValue {
    const kind = try dec.u8v();
    return switch (kind) {
        1 => .{ .boolean = (try dec.u8v()) != 0 },
        2 => blk: {
            const b = try dec.bytes();
            if (b.len != 8) return error.ProtocolMismatch;
            break :blk .{ .int = @bitCast(std.mem.readInt(u64, b[0..8], .little)) };
        },
        3 => blk: {
            const b = try dec.bytes();
            if (b.len != 8) return error.ProtocolMismatch;
            break :blk .{ .uint = std.mem.readInt(u64, b[0..8], .little) };
        },
        4 => .{ .text = try dec.bytes() },
        5 => blk: {
            const db_id = try dec.id16();
            const b = try dec.bytes();
            if (b.len != 8) return error.ProtocolMismatch;
            break :blk .{ .reference = .{ .database_id = db_id, .serial = std.mem.readInt(u64, b[0..8], .little) } };
        },
        // S4.3 blessed scalars (protocol v4): 8-byte LE units/ms.
        6, 7, 8, 9 => blk: {
            const b = try dec.bytes();
            if (b.len != 8) return error.ProtocolMismatch;
            const v: i64 = @bitCast(std.mem.readInt(u64, b[0..8], .little));
            break :blk switch (kind) {
                6 => transaction_mod.Transaction.DynamicValue{ .decimal = v },
                7 => transaction_mod.Transaction.DynamicValue{ .date = v },
                8 => transaction_mod.Transaction.DynamicValue{ .time = v },
                9 => transaction_mod.Transaction.DynamicValue{ .timestamp = v },
                else => unreachable,
            };
        },
        else => error.ProtocolMismatch,
    };
}


pub fn encodeCommitResult(enc: *protocol.Encoder, a: std.mem.Allocator, result: transaction_mod.CommitResult) !void {
    switch (result) {
        .committed => |c| {
            try enc.u8v(a, 0);
            try enc.u64v(a, c.commit_sequence);
        },
        .conflict => |c| {
            try enc.u8v(a, 1);
            try enc.u16v(a, @backingInt(protocol.conflictCode(c.kind)));
            try enc.u64v(a, c.serial);
            try enc.u64v(a, c.expected_edition);
            try enc.u64v(a, c.found_edition);
            try enc.u32v(a, c.rel_id);
            try enc.u64v(a, c.owner_serial);
            if (c.key) |k| {
                try enc.u8v(a, 1);
                try enc.bytes(a, k);
            } else {
                try enc.u8v(a, 0);
            }
        },
    }
}

pub fn txnFor(state: *Server.ConnState, txn_id: u64) !*Transaction {
    return state.txns.get(txn_id) orelse error.TransactionClosed;
}

// ---- repair wire face (protocol v16) ----------------------------------------

/// The only client-supplied input to either repair op: the backup
/// decision. Nothing else about the plan travels INBOUND.
const RepairRequestBody = struct {
    /// true = `waiver` (no backup); false = server-managed backup
    /// before apply. Ignored by repair_plan (dry run, no writes).
    waiver_hint: bool,
};

fn readRepairRequest(dec: *protocol.Decoder) !RepairRequestBody {
    const waiver_raw = try dec.u8v();
    if (waiver_raw > 1) return error.ProtocolMismatch;
    return .{ .waiver_hint = waiver_raw == 1 };
}

/// Remote-repair gate: the server-side switch, default closed. The
/// `authorized` option inside the repair flow is the EMBEDDED flow's
/// explicit-authority gate; a remote session must additionally be
/// operating against a server whose operator has opened the door.
/// Audit both the grant and the refusal (event_log stays the trail).
fn gateRemoteRepair(state: *Server.ConnState) !void {
    if (!state.server.allow_remote_repair) {
        state.server.db.event_log.log(
            "repair_rejected",
            "reason=remote_gate_closed op={d}",
            .{@backingInt(protocol.Op.repair_plan)},
        );
        return error.PermissionDenied;
    }
}

fn encodeProblemRecords(
    enc: *protocol.Encoder,
    a: std.mem.Allocator,
    problems: []const @import("../diagnostics/certifier.zig").Problem,
) !void {
    try enc.u32v(a, @intCast(problems.len));
    for (problems) |p| {
        try protocol.encodeProblemRecord(enc, a, p.kind, p.serial, p.detail);
    }
}

/// Shared reply layout for repair_plan (dry run) — and the plan
/// summary portion the client decodes symmetrically from repair_apply's
/// replanned action count. Layout: action count, ACTION records,
/// refusal count, PROBLEM records (refusals are problem-shaped).
fn encodeRepairPlanReply(
    enc: *protocol.Encoder,
    a: std.mem.Allocator,
    plan: *const repair_mod.Plan,
    waiver_hint: bool,
) !void {
    try enc.u8v(a, if (waiver_hint) 1 else 0);
    try enc.u32v(a, @intCast(plan.actions.len));
    for (plan.actions) |action| {
        try protocol.encodeRepairActionRecord(enc, a, action);
    }
    try enc.u32v(a, @intCast(plan.refusals.len));
    for (plan.refusals) |r| {
        try protocol.encodeProblemRecord(enc, a, r.kind, r.serial, r.detail);
    }
}

const repair_mod = @import("../diagnostics/repair.zig");
