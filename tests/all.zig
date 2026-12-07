//! Test-suite root: the acceptance, behaviour, and generative suites
//! (registered here, run by `zig build test`). Tests import the module by
//! its consumer name (`zom`) exactly like applications do.

comptime {
    _ = @import("integration_test.zig");
    _ = @import("auto_id_test.zig");
    _ = @import("auto_increment_test.zig");
    _ = @import("collections_test.zig");
    _ = @import("p0_completion_test.zig");
    _ = @import("generative_test.zig");
    _ = @import("relationships_test.zig");
    _ = @import("inheritance_test.zig");
    _ = @import("p1_completion_test.zig");
    _ = @import("remote_test.zig");
    _ = @import("remote_auto_id_test.zig");
    _ = @import("p2_notifications_test.zig");
    _ = @import("remote_collections_test.zig");
    _ = @import("p3_test.zig");
    _ = @import("sequence_test.zig");
    _ = @import("instance_scan_test.zig");
    _ = @import("event_log_sweep_test.zig");
    _ = @import("remote_parity_test.zig");
    _ = @import("protocol_fuzz_test.zig");
    _ = @import("collection_props_test.zig");
    _ = @import("compound_member_key_test.zig");
    _ = @import("blessed_scalars_test.zig");
    _ = @import("seq_inplace_test.zig");
    _ = @import("dynamic_class_test.zig");
    _ = @import("scm_load_test.zig");
    _ = @import("scm_interp_test.zig");
    _ = @import("reachability_test.zig");
    _ = @import("repair_test.zig");
    _ = @import("remote_repair_test.zig");
    _ = @import("trace_correlation_test.zig");
    _ = @import("wire_notifications_test.zig");
}
