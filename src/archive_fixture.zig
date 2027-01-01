//! Archives a unit test unpacks: a tar written by hold, a zip by hand, and both compressed by std
//! or by hand, never by warp, which reads them: a fault a codec's writer and reader share would
//! pass unseen.
const std = @import("std");
const Io = std.Io;
const flate = std.compress.flate;
const hold = @import("hold");

/// What a test archive holds.
pub const Member = struct {
    name: []const u8,
    kind: enum { file, directory, link, hard_link } = .file,
    data: []const u8 = "",
};

/// A tar of `members`, without the blocks that end an archive.
pub fn tarOf(a: std.mem.Allocator, members: []const Member) ![]u8 {
    var out: Io.Writer.Allocating = .init(a);
    var writer: hold.tar.Writer = .init(&out.writer, &.{}, .{ .format = .gnu });
    for (members) |member| switch (member.kind) {
        .file => try writer.add(.{ .entry = .{ .name = member.name } }, member.data),
        .directory => try writer.add(.{ .entry = .{ .kind = .directory, .name = member.name } }, ""),
        .link => try writer.add(.{ .entry = .{ .kind = .symlink, .name = member.name, .link = member.data } }, ""),
        .hard_link => try writer.add(.{ .entry = .{ .kind = .hardlink, .name = member.name, .link = member.data } }, ""),
    };
    return out.written();
}

/// `data` in gzip, its deflate blocks stored.
pub fn gzipOf(a: std.mem.Allocator, data: []const u8) ![]u8 {
    var out: Io.Writer.Allocating = .init(a);
    const buffer = try a.alloc(u8, flate.max_window_len);
    var compress: flate.Compress.Raw = try .init(&out.writer, buffer, .gzip);
    try compress.writer.writeAll(data);
    try compress.finish();
    return out.written();
}

/// `data` in one zstd frame declaring a window of 2^(10 + `exponent`) bytes, its blocks raw.
pub fn zstdOf(a: std.mem.Allocator, data: []const u8, exponent: u5) ![]u8 {
    var out: Io.Writer.Allocating = .init(a);
    try out.writer.writeAll("\x28\xb5\x2f\xfd\x00");
    try out.writer.writeByte(@as(u8, exponent) << 3);
    var rest = data;
    while (true) {
        const size = @min(rest.len, 1 << 16);
        const last = size == rest.len;
        try out.writer.writeInt(u24, (@as(u24, @intCast(size)) << 3) | @intFromBool(last), .little);
        try out.writer.writeAll(rest[0..size]);
        rest = rest[size..];
        if (last) return out.written();
    }
}

/// What a test zip holds: an entry stored or deflated, or one encrypted, or compressed by
/// a method std does not read; a directory's name ends in a slash.
pub const ZipMember = struct {
    name: []const u8,
    data: []const u8 = "",
    method: std.zip.CompressionMethod = .deflate,
    encrypted: bool = false,
    /// The size both headers declare, when not the data's own.
    declared: ?u32 = null,
};

/// A zip of `members`, written by hand, as std writes none: each entry's header and bytes,
/// then the central directory and its end record. Deflated bytes are deflate's stored blocks.
pub fn zipOf(a: std.mem.Allocator, members: []const ZipMember) ![]u8 {
    var out: Io.Writer.Allocating = .init(a);
    var directory: Io.Writer.Allocating = .init(a);
    for (members) |member| {
        const data = if (member.method == .deflate) deflated: {
            var raw: Io.Writer.Allocating = .init(a);
            var compress: flate.Compress.Raw = try .init(&raw.writer, try a.alloc(u8, flate.max_window_len), .raw);
            try compress.writer.writeAll(member.data);
            try compress.finish();
            break :deflated raw.written();
        } else member.data;
        const offset: u32 = @intCast(out.written().len);
        const flags: u16 = @intFromBool(member.encrypted);
        const crc = std.hash.Crc32.hash(member.data);
        try out.writer.writeStruct(std.zip.LocalFileHeader{
            .signature = std.zip.local_file_header_sig,
            .version_needed_to_extract = 20,
            .flags = @bitCast(flags),
            .compression_method = member.method,
            .last_modification_time = 0,
            .last_modification_date = 0,
            .crc32 = crc,
            .compressed_size = @intCast(data.len),
            .uncompressed_size = member.declared orelse @intCast(member.data.len),
            .filename_len = @intCast(member.name.len),
            .extra_len = 0,
        }, .little);
        try out.writer.writeAll(member.name);
        try out.writer.writeAll(data);
        try directory.writer.writeStruct(std.zip.CentralDirectoryFileHeader{
            .signature = std.zip.central_file_header_sig,
            .version_made_by = 20,
            .version_needed_to_extract = 20,
            .flags = @bitCast(flags),
            .compression_method = member.method,
            .last_modification_time = 0,
            .last_modification_date = 0,
            .crc32 = crc,
            .compressed_size = @intCast(data.len),
            .uncompressed_size = member.declared orelse @intCast(member.data.len),
            .filename_len = @intCast(member.name.len),
            .extra_len = 0,
            .comment_len = 0,
            .disk_number = 0,
            .internal_file_attributes = 0,
            .external_file_attributes = 0,
            .local_file_header_offset = offset,
        }, .little);
        try directory.writer.writeAll(member.name);
    }
    const at: u32 = @intCast(out.written().len);
    try out.writer.writeAll(directory.written());
    try out.writer.writeStruct(std.zip.EndRecord{
        .signature = std.zip.end_record_sig,
        .disk_number = 0,
        .central_directory_disk_number = 0,
        .record_count_disk = @intCast(members.len),
        .record_count_total = @intCast(members.len),
        .central_directory_size = @intCast(directory.written().len),
        .central_directory_offset = at,
        .comment_len = 0,
    }, .little);
    return out.written();
}
