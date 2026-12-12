const std = @import("std");
const Io = std.Io;
const pages = @import("pages");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 5) return error.ExpectedFourOutputPaths;
    const storage = try init.gpa.alloc(u8, 8 * 1024 * 1024);
    defer init.gpa.free(storage);
    for (std.enums.values(pages.Page), args[1..4]) |page, path| {
        var out = Io.Writer.fixed(storage);
        try pages.render(init.gpa, page, &out);
        try pages.check(out.buffered());
        if (std.fs.path.dirname(path)) |parent| try Io.Dir.cwd().createDirPath(init.io, parent);
        try Io.Dir.cwd().writeFile(init.io, .{ .sub_path = path, .data = out.buffered() });
    }
    var index = Io.Writer.fixed(storage);
    try pages.inspector(&index);
    if (std.fs.path.dirname(args[4])) |parent| try Io.Dir.cwd().createDirPath(init.io, parent);
    try Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[4], .data = index.buffered() });
}
