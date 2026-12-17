// Exercise the same Etch receiver on an engine without worker support.
pub const use_interpreter = true;
pub const main = @import("etch_replacement_loopback.zig").main;
