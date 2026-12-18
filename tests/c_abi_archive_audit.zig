const std = @import("std");
const Io = std.Io;

const MAX_ARCHIVE_BYTES: usize = 64 * 1024 * 1024;
const MAX_ARCHIVE_MEMBERS: usize = 4096;
const MAX_ELF_SECTIONS: usize = 131072;

const AR_MAGIC = "!<arch>\n";
const ELF_MAGIC = "\x7fELF";

const ELFCLASS64: u8 = 2;
const ELFDATA2LSB: u8 = 1;
const EM_AARCH64: u16 = 183;

const SHT_NULL: u32 = 0;
const SHT_SYMTAB: u32 = 2;
const SHT_STRTAB: u32 = 3;
const SHT_RELA: u32 = 4;
const SHT_NOBITS: u32 = 8;
const SHT_REL: u32 = 9;

const STB_LOCAL: u8 = 0;
const STB_GLOBAL: u8 = 1;
const STB_WEAK: u8 = 2;
const STV_DEFAULT: u8 = 0;
const STV_HIDDEN: u8 = 2;
const STV_PROTECTED: u8 = 3;
const SHN_UNDEF: u16 = 0;

const R_AARCH64_TLSLE_FIRST: u32 = 544;
const R_AARCH64_TLSLE_LAST: u32 = 559;
const R_AARCH64_TLSLE_LDST128_TPREL_LO12: u32 = 570;
const R_AARCH64_TLSLE_LDST128_TPREL_LO12_NC: u32 = 571;

const R_AARCH64_MOVW_UABS_G0: u32 = 263;
const R_AARCH64_MOVW_UABS_G3: u32 = 269;
const R_AARCH64_MOVW_SABS_G0: u32 = 270;
const R_AARCH64_MOVW_SABS_G2: u32 = 272;

const R_AARCH64_LD_PREL_LO19: u32 = 273;
const R_AARCH64_ADR_PREL_LO21: u32 = 274;
const R_AARCH64_ADR_PREL_PG_HI21: u32 = 275;
const R_AARCH64_ADR_PREL_PG_HI21_NC: u32 = 276;
const R_AARCH64_ADD_ABS_LO12_NC: u32 = 277;
const R_AARCH64_LDST8_ABS_LO12_NC: u32 = 278;
const R_AARCH64_LDST16_ABS_LO12_NC: u32 = 284;
const R_AARCH64_LDST32_ABS_LO12_NC: u32 = 285;
const R_AARCH64_LDST64_ABS_LO12_NC: u32 = 286;
const R_AARCH64_LDST128_ABS_LO12_NC: u32 = 299;

pub const REQUIRED_SYMBOLS = [_][]const u8{
    "burin_kernel_create",
    "burin_kernel_destroy",
    "burin_hit_test_instances",
    "burin_atlas_create",
    "burin_image_atlas_create",
    "burin_image_atlas_destroy",
    "burin_image_atlas_reset",
    "burin_image_atlas_upload_rgba",
    "burin_image_atlas_pixels_rgba",
    "burin_rasterize_instances_rgba_with_atlases",
    "burin_rasterize_instances_rgba_for_display_with_atlases",
    "burin_rasterize_instances_bgra_premul_with_atlases",
    "burin_mobile_create",
    "burin_action_surface_create",
};

pub const AuditSummary = struct {
    elf_objects: usize = 0,
    exported_symbols: usize = 0,
    found_mask: u32 = 0,
    non_pic_relocations: usize = 0,
    first_bad_reloc: u32 = 0,
};

pub const AuditError = error{
    InvalidArchive,
    EmptyArchive,
    InvalidElf,
    NonPicRelocationFound,
    MissingExportedSymbol,
};

fn isUnconditionalNonPicReloc(r_type: u32) bool {
    if (r_type >= R_AARCH64_TLSLE_FIRST and r_type <= R_AARCH64_TLSLE_LAST) return true;
    if (r_type == R_AARCH64_TLSLE_LDST128_TPREL_LO12 or r_type == R_AARCH64_TLSLE_LDST128_TPREL_LO12_NC) return true;
    if (r_type >= R_AARCH64_MOVW_UABS_G0 and r_type <= R_AARCH64_MOVW_UABS_G3) return true;
    if (r_type >= R_AARCH64_MOVW_SABS_G0 and r_type <= R_AARCH64_MOVW_SABS_G2) return true;
    return false;
}

fn isDirectSymbolAddrReloc(r_type: u32) bool {
    return switch (r_type) {
        R_AARCH64_LD_PREL_LO19,
        R_AARCH64_ADR_PREL_LO21,
        R_AARCH64_ADR_PREL_PG_HI21,
        R_AARCH64_ADR_PREL_PG_HI21_NC,
        R_AARCH64_ADD_ABS_LO12_NC,
        R_AARCH64_LDST8_ABS_LO12_NC,
        R_AARCH64_LDST16_ABS_LO12_NC,
        R_AARCH64_LDST32_ABS_LO12_NC,
        R_AARCH64_LDST64_ABS_LO12_NC,
        R_AARCH64_LDST128_ABS_LO12_NC,
        => true,
        else => false,
    };
}

fn readU16(bytes: []const u8, off: usize) AuditError!u16 {
    if (off > bytes.len or bytes.len - off < 2) return error.InvalidElf;
    return std.mem.readInt(u16, bytes[off..][0..2], .little);
}

fn readU32(bytes: []const u8, off: usize) AuditError!u32 {
    if (off > bytes.len or bytes.len - off < 4) return error.InvalidElf;
    return std.mem.readInt(u32, bytes[off..][0..4], .little);
}

fn readU64(bytes: []const u8, off: usize) AuditError!u64 {
    if (off > bytes.len or bytes.len - off < 8) return error.InvalidElf;
    return std.mem.readInt(u64, bytes[off..][0..8], .little);
}

fn cStringAt(strtab: []const u8, off: usize) ?[]const u8 {
    if (off >= strtab.len) return null;
    const end = std.mem.indexOfScalarPos(u8, strtab, off, 0) orelse return null;
    return strtab[off..end];
}

fn sectionSlice(obj: []const u8, sh_offset_u64: u64, sh_size_u64: u64) AuditError![]const u8 {
    const sec_off = std.math.cast(usize, sh_offset_u64) orelse return error.InvalidElf;
    const sec_size = std.math.cast(usize, sh_size_u64) orelse return error.InvalidElf;
    const sec_end = std.math.add(usize, sec_off, sec_size) catch return error.InvalidElf;
    if (sec_end > obj.len) return error.InvalidElf;
    return obj[sec_off..sec_end];
}

fn auditElf64Object(obj: []const u8, summary: *AuditSummary) AuditError!void {
    if (obj.len < 64) return error.InvalidElf;
    if (!std.mem.eql(u8, obj[0..4], ELF_MAGIC)) return error.InvalidElf;
    if (obj[4] != ELFCLASS64 or obj[5] != ELFDATA2LSB) return error.InvalidElf;

    const e_machine = try readU16(obj, 18);
    if (e_machine != EM_AARCH64) return error.InvalidElf;

    const e_shoff_u64 = try readU64(obj, 40);
    const e_shentsize = try readU16(obj, 58);
    const e_shnum_raw = try readU16(obj, 60);

    if (e_shoff_u64 == 0 or e_shentsize < 64) return error.InvalidElf;
    const shoff: usize = std.math.cast(usize, e_shoff_u64) orelse return error.InvalidElf;
    const shentsize: usize = e_shentsize;

    var shnum: usize = e_shnum_raw;
    if (shnum == 0) {
        const sh0_end = std.math.add(usize, shoff, shentsize) catch return error.InvalidElf;
        if (sh0_end > obj.len) return error.InvalidElf;
        const sh0_size = try readU64(obj, shoff + 32);
        shnum = std.math.cast(usize, sh0_size) orelse return error.InvalidElf;
    }
    if (shnum == 0 or shnum > MAX_ELF_SECTIONS) return error.InvalidElf;
    const sh_table_bytes = std.math.mul(usize, shnum, shentsize) catch return error.InvalidElf;
    const sh_table_end = std.math.add(usize, shoff, sh_table_bytes) catch return error.InvalidElf;
    if (sh_table_end > obj.len) return error.InvalidElf;

    summary.elf_objects += 1;

    var idx: usize = 0;
    while (idx < shnum) : (idx += 1) {
        const sh = shoff + idx * shentsize;
        const sh_type = try readU32(obj, sh + 4);
        if (sh_type == SHT_NULL or sh_type == SHT_NOBITS) continue;

        if (sh_type == SHT_SYMTAB) {
            const sec = try sectionSlice(obj, try readU64(obj, sh + 24), try readU64(obj, sh + 32));
            const sh_link = try readU32(obj, sh + 40);
            const entsize = std.math.cast(usize, try readU64(obj, sh + 56)) orelse return error.InvalidElf;
            if (entsize < 24 or sh_link >= shnum) return error.InvalidElf;
            const str_sh = shoff + @as(usize, sh_link) * shentsize;
            if ((try readU32(obj, str_sh + 4)) != SHT_STRTAB) return error.InvalidElf;
            const strtab = try sectionSlice(obj, try readU64(obj, str_sh + 24), try readU64(obj, str_sh + 32));

            const sym_count = sec.len / entsize;
            var s: usize = 0;
            while (s < sym_count) : (s += 1) {
                const sym_off = s * entsize;
                const st_name = try readU32(sec, sym_off);
                const st_info = sec[sym_off + 4];
                const st_other = sec[sym_off + 5];
                const st_shndx = try readU16(sec, sym_off + 6);
                const bind = st_info >> 4;
                const vis = st_other & 0x3;
                if ((bind != STB_GLOBAL and bind != STB_WEAK) or st_shndx == SHN_UNDEF) continue;
                if (vis != STV_DEFAULT and vis != STV_PROTECTED) continue;
                const name = cStringAt(strtab, st_name) orelse continue;
                summary.exported_symbols += 1;
                for (REQUIRED_SYMBOLS, 0..) |req, bit| {
                    if (std.mem.eql(u8, name, req)) {
                        summary.found_mask |= (@as(u32, 1) << @intCast(bit));
                    }
                }
            }
        } else if (sh_type == SHT_RELA or sh_type == SHT_REL) {
            const min_entsize: usize = if (sh_type == SHT_RELA) 24 else 16;
            const sec = try sectionSlice(obj, try readU64(obj, sh + 24), try readU64(obj, sh + 32));
            const entsize = std.math.cast(usize, try readU64(obj, sh + 56)) orelse return error.InvalidElf;
            if (entsize < min_entsize) return error.InvalidElf;

            const sh_link = try readU32(obj, sh + 40);
            var linked_symtab: ?[]const u8 = null;
            var linked_sym_entsize: usize = 0;
            if (sh_link != 0) {
                if (sh_link >= shnum) return error.InvalidElf;
                const sym_sh = shoff + @as(usize, sh_link) * shentsize;
                if ((try readU32(obj, sym_sh + 4)) == SHT_SYMTAB) {
                    const sym_entsize = std.math.cast(usize, try readU64(obj, sym_sh + 56)) orelse return error.InvalidElf;
                    if (sym_entsize < 24) return error.InvalidElf;
                    linked_symtab = try sectionSlice(obj, try readU64(obj, sym_sh + 24), try readU64(obj, sym_sh + 32));
                    linked_sym_entsize = sym_entsize;
                }
            }

            const rel_count = sec.len / entsize;
            var r: usize = 0;
            while (r < rel_count) : (r += 1) {
                const rel_off = r * entsize;
                const r_info = try readU64(sec, rel_off + 8);
                const r_type: u32 = @truncate(r_info);
                const r_sym: u32 = @truncate(r_info >> 32);

                var bad = isUnconditionalNonPicReloc(r_type);
                if (!bad and isDirectSymbolAddrReloc(r_type) and r_sym != 0) {
                    const symtab = linked_symtab orelse return error.InvalidElf;
                    const sym_off = std.math.mul(usize, @as(usize, r_sym), linked_sym_entsize) catch return error.InvalidElf;
                    const sym_end = std.math.add(usize, sym_off, linked_sym_entsize) catch return error.InvalidElf;
                    if (sym_end > symtab.len) return error.InvalidElf;
                    const bind = symtab[sym_off + 4] >> 4;
                    const vis = symtab[sym_off + 5] & 0x3;
                    if ((bind == STB_GLOBAL or bind == STB_WEAK) and vis == STV_DEFAULT) {
                        bad = true;
                    }
                }

                if (bad) {
                    if (summary.non_pic_relocations == 0) summary.first_bad_reloc = r_type;
                    summary.non_pic_relocations += 1;
                }
            }
        }
    }
}

pub fn auditArchive(bytes: []const u8) AuditError!AuditSummary {
    if (bytes.len < AR_MAGIC.len or !std.mem.eql(u8, bytes[0..AR_MAGIC.len], AR_MAGIC)) {
        return error.InvalidArchive;
    }

    var summary: AuditSummary = .{};
    var pos: usize = AR_MAGIC.len;
    var members: usize = 0;

    while (pos < bytes.len) {
        if (members >= MAX_ARCHIVE_MEMBERS) return error.InvalidArchive;
        if (bytes.len - pos < 60) return error.InvalidArchive;
        const hdr = bytes[pos .. pos + 60];
        if (hdr[58] != '`' or hdr[59] != '\n') return error.InvalidArchive;

        const name_field = hdr[0..16];
        const size_str = std.mem.trim(u8, hdr[48..58], " \t");
        const member_size = std.fmt.parseInt(usize, size_str, 10) catch return error.InvalidArchive;

        const data_start = pos + 60;
        const data_end = std.math.add(usize, data_start, member_size) catch return error.InvalidArchive;
        if (data_end > bytes.len) return error.InvalidArchive;

        var payload = bytes[data_start..data_end];
        if (std.mem.startsWith(u8, name_field, "#1/")) {
            const ext_str = std.mem.trim(u8, name_field[3..], " \t");
            const ext_len = std.fmt.parseInt(usize, ext_str, 10) catch return error.InvalidArchive;
            if (ext_len > payload.len) return error.InvalidArchive;
            payload = payload[ext_len..];
        }

        if (payload.len >= ELF_MAGIC.len and std.mem.eql(u8, payload[0..4], ELF_MAGIC)) {
            try auditElf64Object(payload, &summary);
        }

        const pad: usize = member_size & 1;
        pos = std.math.add(usize, data_end, pad) catch return error.InvalidArchive;
        members += 1;
    }

    if (summary.elf_objects == 0) return error.EmptyArchive;
    if (summary.non_pic_relocations > 0) return error.NonPicRelocationFound;

    const full_mask: u32 = (@as(u32, 1) << @intCast(REQUIRED_SYMBOLS.len)) - 1;
    if (summary.found_mask != full_mask) return error.MissingExportedSymbol;

    return summary;
}

fn runAndroidSharedLinkProbe(
    alloc: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    zig_exe: []const u8,
    archive_path: []const u8,
) !void {
    const tmp_dir = environ_map.get("TMPDIR") orelse
        environ_map.get("TEMP") orelse
        environ_map.get("TMP") orelse ".";
    const path_hash = std.hash.Wyhash.hash(0, archive_path);
    const out_name = try std.fmt.allocPrint(alloc, "burin-pic-probe-{x:0>16}.so", .{path_hash});
    const out_path = try std.fs.path.join(alloc, &.{ tmp_dir, out_name });
    defer Io.Dir.cwd().deleteFile(io, out_path) catch {};

    const result = try std.process.run(alloc, io, .{
        .argv = &.{
            zig_exe,
            "cc",
            "-target",
            "aarch64-linux-android",
            "-shared",
            "-nostdlib",
            "-Wl,--whole-archive",
            archive_path,
            "-Wl,--no-whole-archive",
            "-Wl,--allow-shlib-undefined",
            "-o",
            out_path,
        },
        .environ_map = environ_map,
    });
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);

    switch (result.term) {
        .exited => |code| if (code == 0) return,
        else => {},
    }

    var stderr_buf: [4096]u8 = undefined;
    var stderr_writer: Io.File.Writer = .init(.stderr(), io, &stderr_buf);
    try stderr_writer.interface.print(
        "c-abi-archive-audit FAIL ({s}): aarch64-linux-android -shared --whole-archive link probe rejected archive\n{s}\n",
        .{ archive_path, result.stderr },
    );
    try stderr_writer.interface.flush();
    return error.SharedLinkProbeFailed;
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const io = init.io;

    var args_it = try init.minimal.args.iterateAllocator(alloc);
    _ = args_it.next();
    const archive_path = args_it.next() orelse {
        var stderr_buf: [1024]u8 = undefined;
        var stderr_writer: Io.File.Writer = .init(.stderr(), io, &stderr_buf);
        try stderr_writer.interface.print("usage: c-abi-archive-audit <path-to-libburin.a> [path-to-zig]\n", .{});
        try stderr_writer.interface.flush();
        std.process.exit(2);
    };
    const zig_exe = args_it.next() orelse init.environ_map.get("ZIG") orelse "zig";

    const bytes = try Io.Dir.cwd().readFileAlloc(io, archive_path, alloc, .limited(MAX_ARCHIVE_BYTES));
    const summary = auditArchive(bytes) catch |err| {
        var stderr_buf: [2048]u8 = undefined;
        var stderr_writer: Io.File.Writer = .init(.stderr(), io, &stderr_buf);
        try stderr_writer.interface.print("c-abi-archive-audit FAIL ({s}): {s}\n", .{ archive_path, @errorName(err) });
        try stderr_writer.interface.flush();
        std.process.exit(1);
    };

    runAndroidSharedLinkProbe(alloc, io, init.environ_map, zig_exe, archive_path) catch |err| {
        if (err != error.SharedLinkProbeFailed) {
            var stderr_buf: [2048]u8 = undefined;
            var stderr_writer: Io.File.Writer = .init(.stderr(), io, &stderr_buf);
            try stderr_writer.interface.print(
                "c-abi-archive-audit FAIL ({s}): failed to run link probe with '{s}': {s}\n",
                .{ archive_path, zig_exe, @errorName(err) },
            );
            try stderr_writer.interface.flush();
        }
        std.process.exit(1);
    };

    var stdout_buf: [2048]u8 = undefined;
    var stdout_writer: Io.File.Writer = .init(.stdout(), io, &stdout_buf);
    try stdout_writer.interface.print(
        "c-abi-archive-audit: PASS ({d} ELF objects, {d} exported symbols, {d}/{d} required C-ABI symbols, 0 non-PIC relocations, -shared --whole-archive link OK)\n",
        .{ summary.elf_objects, summary.exported_symbols, REQUIRED_SYMBOLS.len, REQUIRED_SYMBOLS.len },
    );
    try stdout_writer.interface.flush();
}

const SyntheticOpts = struct {
    machine: u16 = EM_AARCH64,
    sym_visibility: u8 = STV_DEFAULT,
    nobits_size: u64 = 0,
    reloc_section_type: u32 = SHT_RELA,
    reloc_sym_index: u32 = 0,
    extra_local_sym: bool = false,
};

fn buildSyntheticArchive(
    alloc: std.mem.Allocator,
    symbols: []const []const u8,
    reloc_types: []const u32,
    opts: SyntheticOpts,
) ![]u8 {
    var strtab: std.ArrayList(u8) = .empty;
    defer strtab.deinit(alloc);
    try strtab.append(alloc, 0);

    var sym_offsets: std.ArrayList(u32) = .empty;
    defer sym_offsets.deinit(alloc);
    for (symbols) |sym| {
        try sym_offsets.append(alloc, @intCast(strtab.items.len));
        try strtab.appendSlice(alloc, sym);
        try strtab.append(alloc, 0);
    }

    const extra_count: usize = if (opts.extra_local_sym) 1 else 0;
    const symtab_size: usize = (1 + symbols.len + extra_count) * 24;
    const rel_entsize: usize = if (opts.reloc_section_type == SHT_REL) 16 else 24;
    const rel_size: usize = reloc_types.len * rel_entsize;
    const strtab_off: usize = 64;
    const symtab_off: usize = std.mem.alignForward(usize, strtab_off + strtab.items.len, 8);
    const rel_off: usize = symtab_off + symtab_size;
    const shoff: usize = rel_off + rel_size;
    const shnum: usize = if (opts.nobits_size > 0) 5 else 4;
    const total_elf: usize = shoff + shnum * 64;

    var elf = try alloc.alloc(u8, total_elf);
    defer alloc.free(elf);
    @memset(elf, 0);

    @memcpy(elf[0..4], ELF_MAGIC);
    elf[4] = ELFCLASS64;
    elf[5] = ELFDATA2LSB;
    elf[6] = 1;
    std.mem.writeInt(u16, elf[16..18], 1, .little);
    std.mem.writeInt(u16, elf[18..20], opts.machine, .little);
    std.mem.writeInt(u32, elf[20..24], 1, .little);
    std.mem.writeInt(u64, elf[40..48], shoff, .little);
    std.mem.writeInt(u16, elf[52..54], 64, .little);
    std.mem.writeInt(u16, elf[58..60], 64, .little);
    std.mem.writeInt(u16, elf[60..62], @intCast(shnum), .little);

    @memcpy(elf[strtab_off .. strtab_off + strtab.items.len], strtab.items);

    for (sym_offsets.items, 0..) |name_off, i| {
        const base = symtab_off + (i + 1) * 24;
        std.mem.writeInt(u32, elf[base..][0..4], name_off, .little);
        elf[base + 4] = (STB_GLOBAL << 4) | 2;
        elf[base + 5] = opts.sym_visibility;
        std.mem.writeInt(u16, elf[base + 6 ..][0..2], 1, .little);
    }
    if (opts.extra_local_sym) {
        const base = symtab_off + (symbols.len + 1) * 24;
        elf[base + 4] = (STB_LOCAL << 4) | 1;
        elf[base + 5] = STV_DEFAULT;
        std.mem.writeInt(u16, elf[base + 6 ..][0..2], 1, .little);
    }

    for (reloc_types, 0..) |rtype, i| {
        const base = rel_off + i * rel_entsize;
        const r_info: u64 = (@as(u64, opts.reloc_sym_index) << 32) | @as(u64, rtype);
        std.mem.writeInt(u64, elf[base + 8 ..][0..8], r_info, .little);
    }

    const sh1 = shoff + 64;
    std.mem.writeInt(u32, elf[sh1 + 4 ..][0..4], SHT_STRTAB, .little);
    std.mem.writeInt(u64, elf[sh1 + 24 ..][0..8], strtab_off, .little);
    std.mem.writeInt(u64, elf[sh1 + 32 ..][0..8], strtab.items.len, .little);

    const sh2 = shoff + 128;
    std.mem.writeInt(u32, elf[sh2 + 4 ..][0..4], SHT_SYMTAB, .little);
    std.mem.writeInt(u64, elf[sh2 + 24 ..][0..8], symtab_off, .little);
    std.mem.writeInt(u64, elf[sh2 + 32 ..][0..8], symtab_size, .little);
    std.mem.writeInt(u32, elf[sh2 + 40 ..][0..4], 1, .little);
    std.mem.writeInt(u64, elf[sh2 + 56 ..][0..8], 24, .little);

    const sh3 = shoff + 192;
    std.mem.writeInt(u32, elf[sh3 + 4 ..][0..4], opts.reloc_section_type, .little);
    std.mem.writeInt(u64, elf[sh3 + 24 ..][0..8], rel_off, .little);
    std.mem.writeInt(u64, elf[sh3 + 32 ..][0..8], rel_size, .little);
    std.mem.writeInt(u32, elf[sh3 + 40 ..][0..4], 2, .little);
    std.mem.writeInt(u64, elf[sh3 + 56 ..][0..8], rel_entsize, .little);

    if (opts.nobits_size > 0) {
        const sh4 = shoff + 256;
        std.mem.writeInt(u32, elf[sh4 + 4 ..][0..4], SHT_NOBITS, .little);
        std.mem.writeInt(u64, elf[sh4 + 24 ..][0..8], total_elf, .little);
        std.mem.writeInt(u64, elf[sh4 + 32 ..][0..8], opts.nobits_size, .little);
    }

    var ar: std.ArrayList(u8) = .empty;
    errdefer ar.deinit(alloc);
    try ar.appendSlice(alloc, AR_MAGIC);

    var hdr: [60]u8 = @splat(' ');
    @memcpy(hdr[0..8], "c_api.o/");
    _ = try std.fmt.bufPrint(hdr[48..58], "{d}", .{elf.len});
    hdr[58] = '`';
    hdr[59] = '\n';
    try ar.appendSlice(alloc, &hdr);
    try ar.appendSlice(alloc, elf);
    if ((elf.len & 1) == 1) try ar.append(alloc, '\n');

    return ar.toOwnedSlice(alloc);
}

test "auditArchive accepts valid PIC AArch64 ELF archive with local ADR_PREL, TLSDESC, and large SHT_NOBITS" {
    const alloc = std.testing.allocator;
    const ar = try buildSyntheticArchive(alloc, &REQUIRED_SYMBOLS, &.{ 275, 283, 562, 563, 564, 569 }, .{
        .nobits_size = 16 * 1024 * 1024,
        .extra_local_sym = true,
        .reloc_sym_index = @intCast(REQUIRED_SYMBOLS.len + 1),
    });
    defer alloc.free(ar);

    const summary = try auditArchive(ar);
    try std.testing.expectEqual(@as(usize, 1), summary.elf_objects);
    try std.testing.expectEqual(REQUIRED_SYMBOLS.len, summary.exported_symbols);
    try std.testing.expectEqual(@as(usize, 0), summary.non_pic_relocations);
}

test "auditArchive rejects TLSLE relocations in SHT_RELA and SHT_REL including 128-bit 570/571" {
    const alloc = std.testing.allocator;

    for ([_]u32{ 549, 570, 571 }) |rtype| {
        const ar_rela = try buildSyntheticArchive(alloc, &REQUIRED_SYMBOLS, &.{rtype}, .{});
        defer alloc.free(ar_rela);
        try std.testing.expectError(error.NonPicRelocationFound, auditArchive(ar_rela));
    }

    const ar_rel = try buildSyntheticArchive(alloc, &REQUIRED_SYMBOLS, &.{549}, .{
        .reloc_section_type = SHT_REL,
    });
    defer alloc.free(ar_rel);
    try std.testing.expectError(error.NonPicRelocationFound, auditArchive(ar_rel));
}

test "auditArchive rejects MOVW_UABS and interposable ADR_PREL/LDST32_ABS_LO12_NC non-PIC relocations" {
    const alloc = std.testing.allocator;

    for ([_]u32{ R_AARCH64_MOVW_UABS_G0, R_AARCH64_MOVW_UABS_G3 }) |rtype| {
        const ar_movw = try buildSyntheticArchive(alloc, &REQUIRED_SYMBOLS, &.{rtype}, .{});
        defer alloc.free(ar_movw);
        try std.testing.expectError(error.NonPicRelocationFound, auditArchive(ar_movw));
    }

    for ([_]u32{
        R_AARCH64_LD_PREL_LO19,
        R_AARCH64_ADR_PREL_LO21,
        R_AARCH64_ADR_PREL_PG_HI21,
        R_AARCH64_LDST32_ABS_LO12_NC,
    }) |rtype| {
        const ar_sym = try buildSyntheticArchive(alloc, &REQUIRED_SYMBOLS, &.{rtype}, .{
            .reloc_sym_index = 1,
        });
        defer alloc.free(ar_sym);
        try std.testing.expectError(error.NonPicRelocationFound, auditArchive(ar_sym));
    }
}

test "auditArchive rejects hidden C-ABI symbols and non-AArch64 ELF objects" {
    const alloc = std.testing.allocator;
    const hidden_ar = try buildSyntheticArchive(alloc, &REQUIRED_SYMBOLS, &.{275}, .{
        .sym_visibility = STV_HIDDEN,
    });
    defer alloc.free(hidden_ar);
    try std.testing.expectError(error.MissingExportedSymbol, auditArchive(hidden_ar));

    const x86_ar = try buildSyntheticArchive(alloc, &REQUIRED_SYMBOLS, &.{275}, .{
        .machine = 62,
    });
    defer alloc.free(x86_ar);
    try std.testing.expectError(error.InvalidElf, auditArchive(x86_ar));
}

test "auditArchive rejects archive missing required C-ABI symbol" {
    const alloc = std.testing.allocator;
    const partial = [_][]const u8{
        "burin_kernel_create",
        "burin_kernel_destroy",
    };
    const ar = try buildSyntheticArchive(alloc, &partial, &.{275}, .{});
    defer alloc.free(ar);

    try std.testing.expectError(error.MissingExportedSymbol, auditArchive(ar));
}

test "auditArchive rejects archive with zero ELF objects" {
    try std.testing.expectError(error.EmptyArchive, auditArchive(AR_MAGIC));
}
