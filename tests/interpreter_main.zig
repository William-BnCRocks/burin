// Run exactly the desktop parity suite with a statically linked interpreter.
pub const use_interpreter = true;
pub const main = @import("replacement_native.zig").main;
