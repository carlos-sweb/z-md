//! Safety limits for z-md.
pub const max_input_bytes: usize = 64 * 1024 * 1024;
pub const max_nesting_depth: usize = 256;
pub const max_nodes: usize = 1_000_000;
