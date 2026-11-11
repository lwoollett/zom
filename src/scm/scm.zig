//! Pure JADE `.scm` front half (runtime-facsimile plan Stage 0):
//! lexer, parser, IR, and the corpus-pinned mapping analysis. This
//! file is the root of the standalone `scm` module (used by
//! tools/convert) and is re-exported as `zom.scm`. It must stay free
//! of zom-runtime imports; anything needing runtime types lives in
//! load.zig, which is re-exported separately from src/root.zig.

pub const lex = @import("lex.zig");
pub const ir = @import("ir.zig");
pub const parse = @import("parse.zig");
pub const map = @import("map.zig");
pub const jtok = @import("jtok.zig");
pub const ddx = @import("ddx.zig");
