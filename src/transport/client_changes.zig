//! Client cache coherence over the ordered durable change stream: batch
//! fetch/long-poll decoding, gap and incarnation detection with whole-cache
//! drops (INV-08), and own-commit pruning. The Client keeps thin delegating
//! methods; the state machine lives here.

const std = @import("std");
const protocol = @import("protocol.zig");
const client_mod = @import("client.zig");
const Client = client_mod.Client;
const ChangeBatch = client_mod.ChangeBatch;

pub fn pruneTxn(cl: *Client, txn_id: u64) void {
    // Remove cache entries for writes staged through this transaction.
    // (Serials are tracked in pending_writes.)
    var it = cl.pending_writes.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.* == txn_id) {
            cl.cacheInvalidate(e.key_ptr.*);
        }
    }
}

pub fn applyLocalCommit(cl: *Client, txn_id: u64, seq: u64) void {
    pruneTxn(cl, txn_id);
    if (seq > cl.last_change_seq) cl.last_change_seq = seq;
}

/// Replay page size for `refreshChanges` (kept in lockstep with the page
/// `getChanges` requests from the authority).
const change_page: u32 = 256;

/// Replay the ordered change stream after `last_change_seq`, prune the
/// cache, and detect gaps/incarnation changes (client state machine:
/// Coherent -> GapDetected -> Synchronising -> Coherent).
pub fn refreshChanges(cl: *Client) !void {
    cl.coherent = false; // GapDetected -> Synchronising
    // Page through the backlog until the stream is exhausted: a FULL page
    // may have a successor, and declaring coherence with missed batches
    // outstanding is exactly the T-24 failure (a reconnecting client
    // trusting a stale cache as authoritative). A short page means we
    // are caught up.
    var pages: usize = 0;
    while (true) {
        pages += 1;
        // Bounded: a stream that never exhausts is a protocol failure,
        // not a reason to spin forever.
        if (pages > 4096) return error.ProtocolMismatch;
        const batches = try getChanges(cl, cl.last_change_seq);
        defer batches.deinit(cl.arena_state.allocator());
        for (batches.items) |b| {
            const gap = (cl.last_change_seq != 0 and b.sequence != cl.last_change_seq + 1) or
                (cl.last_change_seq == 0 and b.sequence > 1);
            const incarnation_changed = b.incarnation != cl.incarnation;
            if (gap or incarnation_changed) {
                // Missed invalidations cannot be reconstructed: drop the
                // whole cache (mark untrusted) and resynchronise from
                // authoritative validation.
                const evicted_before = cl.cache.count();
                cl.cacheClear();
                cl.stats.cache_evictions += evicted_before;
                // Adopt a changed incarnation FORWARD-ONLY: batches
                // replayed from BEFORE an authority restart carry the old
                // incarnation (each open bumps it), and adopting that
                // would make every later request header carry a stale
                // value the server rejects (protocol_mismatch). The
                // current authority's incarnation is by definition the
                // newest this stream can describe.
                if (b.incarnation > cl.incarnation) cl.incarnation = b.incarnation;
            }
            cl.last_change_seq = b.sequence;
            for (b.changed_serials) |s| {
                cl.cacheInvalidate(s);
            }
            for (b.deleted_serials) |s| {
                cl.cacheInvalidate(s);
            }
        }
        if (batches.items.len < change_page) break;
    }
    cl.coherent = true; // Coherent again (cache trusted as of last seq)
}

/// Establish this session's change subscription; returns the starting
/// sequence (the current committed sequence).
///
/// The subscription cursor starts at the authority's CURRENT sequence, so
/// batches committed before it are permanently undeliverable via poll —
/// the server skips straight past them on every poll. If the client
/// holds cache entries (or a replay position) older than that point, it
/// would claim coherence over a window it can never see (the poll-side
/// shape of the T-24 half-pruned-cache bug). INV-08 keeps transactional
/// reads authoritative regardless, but the coherency state must be
/// honest: subscribing past unread history is a gap — the whole cache is
/// dropped (the same treatment a replay gap gets) and the replay
/// position adopts the subscription point. Callers that want the missed
/// history replayed call `refreshChanges()` BEFORE subscribing
/// (position-based replay still reaches the skipped batches); the
/// spec's client state machine orders it exactly so ("Clear or mark
/// affected cache contents untrusted. Re-establish subscriptions.").
pub fn subscribeChanges(cl: *Client) !u64 {
    const body = try cl.request(.subscribe_changes, &.{});
    var dec = protocol.Decoder.init(body);
    const current = try dec.u64v();
    if (current > cl.last_change_seq) {
        const evicted_before = cl.cache.count();
        cl.cacheClear();
        cl.stats.cache_evictions += evicted_before;
        cl.last_change_seq = current;
    }
    return current;
}

/// Long-poll the ordered change stream until new batches arrive or the
/// timeout elapses; prunes the client cache from the delivered batches.
pub fn pollChanges(cl: *Client, timeout_ms: u32) !ChangeBatchList {
    const a = cl.arena_state.allocator();
    var enc = protocol.Encoder.init();
    try enc.u32v(a, timeout_ms);
    const body = try cl.request(.poll_changes, enc.buf.items);
    var dec = protocol.Decoder.init(body);
    const count = try dec.u32v();
    const items = try a.alloc(ChangeBatch, count);
    for (0..count) |i| {
        const seq = try dec.u64v();
        const inc = try dec.u64v();
        const epoch = try dec.u64v();
        const changed = try decodeSerialsOwned(a, &dec);
        const deleted = try decodeSerialsOwned(a, &dec);
        const collections = try decodeSerialsOwned(a, &dec);
        const extents = try decodeSerialsOwned(a, &dec);
        const roots = try dec.u8v();
        items[i] = .{
            .sequence = seq,
            .incarnation = inc,
            .schema_epoch = epoch,
            .changed_serials = changed,
            .deleted_serials = deleted,
            .changed_collections = collections,
            .changed_extents = extents,
            .roots_changed = roots != 0,
        };
        if (seq > cl.last_change_seq) cl.last_change_seq = seq;
        for (changed) |sr| {
            cl.cacheInvalidate(sr);
        }
        for (deleted) |sr| {
            cl.cacheInvalidate(sr);
        }
    }
    return .{ .items = items };
}

pub const ChangeBatchList = struct {
    items: []ChangeBatch,
    pub fn deinit(cl: ChangeBatchList, alloc: std.mem.Allocator) void {
        for (cl.items) |b| {
            alloc.free(b.changed_serials);
            alloc.free(b.deleted_serials);
            alloc.free(b.changed_collections);
            alloc.free(b.changed_extents);
        }
        alloc.free(cl.items);
    }
};

pub fn getChanges(cl: *Client, since: u64) !ChangeBatchList {
    const a = cl.arena_state.allocator();
    var enc = protocol.Encoder.init();
    try enc.u64v(a, since);
    try enc.u32v(a, change_page);
    const body = try cl.request(.get_changes, enc.buf.items);
    var dec = protocol.Decoder.init(body);
    const count = try dec.u32v();
    const items = try a.alloc(ChangeBatch, count);
    for (0..count) |i| {
        const seq = try dec.u64v();
        const inc = try dec.u64v();
        const epoch = try dec.u64v();
        const changed = try decodeSerialsOwned(a, &dec);
        const deleted = try decodeSerialsOwned(a, &dec);
        const collections = try decodeSerialsOwned(a, &dec);
        const extents = try decodeSerialsOwned(a, &dec);
        const roots = try dec.u8v();
        items[i] = .{
            .sequence = seq,
            .incarnation = inc,
            .schema_epoch = epoch,
            .changed_serials = changed,
            .deleted_serials = deleted,
            .changed_collections = collections,
            .changed_extents = extents,
            .roots_changed = roots != 0,
        };
    }
    return .{ .items = items };
}

pub fn decodeSerialsOwned(a: std.mem.Allocator, dec: *protocol.Decoder) ![]u64 {
    const count = try dec.u32v();
    const out = try a.alloc(u64, count);
    for (0..count) |i| {
        out[i] = try dec.u64v();
    }
    return out;
}
