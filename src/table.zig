// SPDX-License-Identifier: Apache-2.0
// Holotheca driver plugin: delimited table payload, one row per page.
//
// ABI: holotheca-spec/include/holotheca/plugin.h, reached through the SDK
// module. This file owns only the payload layout: payload/table.json declares
// the file, columns and delimiter; page N is the N-th row (1-based, header is
// page 1), returned as raw bytes without the line terminator.

const std = @import("std");
const sdk = @import("holo_sdk");

const manifest =
    \\{"id":"driver-table","kind":"driver","version":"0.1.0","abi":4,
    \\"capabilities":["object_lookup.v1"],
    \\"query_ops":["get_page","probe","absent"]}
;

export fn holotheca_plugin_abi_version() callconv(.c) u32 {
    return sdk.abi;
}

export fn holotheca_plugin_describe() callconv(.c) [*:0]const u8 {
    return manifest;
}

const TableMeta = struct {
    parsed: std.json.Parsed(std.json.Value),
    delimiter: u8,
};

fn parseMeta(bytes: []const u8, err: *sdk.ErrorInfo) ?TableMeta {
    const parsed = std.json.parseFromSlice(std.json.Value, std.heap.page_allocator, bytes, .{}) catch {
        _ = sdk.fail(err, sdk.INVALID, "payload/table.json is not valid JSON");
        return null;
    };
    if (parsed.value != .object) {
        parsed.deinit();
        _ = sdk.fail(err, sdk.INVALID, "payload/table.json is not an object");
        return null;
    }
    const columns = parsed.value.object.get("columns") orelse {
        parsed.deinit();
        _ = sdk.fail(err, sdk.INVALID, "payload/table.json has no columns");
        return null;
    };
    if (columns != .array) {
        parsed.deinit();
        _ = sdk.fail(err, sdk.INVALID, "payload/table.json columns is not an array");
        return null;
    }
    var delimiter: u8 = ',';
    if (parsed.value.object.get("delimiter")) |value| {
        if (value == .string and value.string.len == 1) {
            delimiter = value.string[0];
        }
    }
    return TableMeta{ .parsed = parsed, .delimiter = delimiter };
}

fn fileName(meta: *const TableMeta) []const u8 {
    if (meta.parsed.value.object.get("file")) |value| {
        if (value == .string) {
            return value.string;
        }
    }
    return "table.csv";
}

/// Returns the [start, end) byte range of row `page` (1-based) excluding CR/LF.
fn locateRow(bytes: []const u8, delimiter: u8, page: usize) ?struct { start: usize, end: usize } {
    _ = delimiter;
    var row: usize = 1;
    var start: usize = 0;
    if (bytes.len >= 3 and bytes[0] == 0xEF and bytes[1] == 0xBB and bytes[2] == 0xBF) {
        start = 3; // skip the UTF-8 BOM so page 1 starts at the header
    }
    var in_quotes = false;
    var i: usize = 0;
    while (i < bytes.len) : (i += 1) {
        const byte = bytes[i];
        if (byte == '"') {
            if (in_quotes and i + 1 < bytes.len and bytes[i + 1] == '"') {
                i += 1;
            } else {
                in_quotes = !in_quotes;
            }
            continue;
        }
        if (byte == '\n' and !in_quotes) {
            if (row == page) {
                var end = i;
                if (end > start and bytes[end - 1] == '\r') {
                    end -= 1;
                }
                return .{ .start = start, .end = end };
            }
            row += 1;
            start = i + 1;
        }
    }
    if (row == page and start < bytes.len) {
        var end = bytes.len;
        if (end > start and bytes[end - 1] == '\r') {
            end -= 1;
        }
        return .{ .start = start, .end = end };
    }
    return null;
}

fn readMeta(h: sdk.Host) ?[]u8 {
    return h.readFile("payload/table.json");
}

/// Resolves `page` to "payload/<file>" (allocated, sentinel-terminated).
fn tablePath(h: sdk.Host, err: *sdk.ErrorInfo) ?[:0]u8 {
    const allocator = std.heap.page_allocator;
    const meta_bytes = readMeta(h) orelse {
        _ = sdk.fail(err, sdk.NOT_FOUND, "payload file not found");
        return null;
    };
    const meta = parseMeta(meta_bytes, err) orelse {
        h.free(@ptrCast(meta_bytes.ptr));
        return null;
    };
    const name = fileName(&meta);
    const full = std.fmt.allocPrint(allocator, "payload/{s}", .{name}) catch {
        meta.parsed.deinit();
        h.free(@ptrCast(meta_bytes.ptr));
        _ = sdk.fail(err, sdk.INTERNAL, "out of memory");
        return null;
    };
    meta.parsed.deinit();
    h.free(@ptrCast(meta_bytes.ptr));
    defer allocator.free(full);
    const path_z = allocator.allocSentinel(u8, full.len, 0) catch {
        _ = sdk.fail(err, sdk.INTERNAL, "out of memory");
        return null;
    };
    @memcpy(path_z[0..full.len], full);
    return path_z;
}

/// Case bytes of a row: the row ends at a newline outside quotes.
const RowScan = struct {
    host: sdk.Host,
    path: [:0]const u8,
    size: u64,
    /// Bit 63 carries the quote state; the low 63 bits are the byte offset.
    const quote_bit: u64 = 1 << 63;

    fn unpack(cursor: u64) struct { position: u64, in_quotes: bool } {
        return .{ .position = cursor & ~quote_bit, .in_quotes = (cursor & quote_bit) != 0 };
    }

    fn pack(position: u64, in_quotes: bool) u64 {
        return position | (if (in_quotes) quote_bit else 0);
    }
};

/// Locates the start of row `page` by scanning from the beginning with quote
/// awareness, skipping a leading UTF-8 BOM.
fn locateRowStart(h: sdk.Host, path: [:0]const u8, size: u64, page: u32, err: *sdk.ErrorInfo) ?u64 {
    var position: u64 = 0;
    if (size >= 3) {
        var bom: [3]u8 = undefined;
        var filled: usize = 0;
        while (filled < 3) {
            const data = h.readAt(path, @intCast(filled), 1) orelse {
                _ = sdk.fail(err, sdk.NOT_FOUND, "payload file not found");
                return null;
            };
            defer h.free(@ptrCast(data.ptr));
            if (data.len != 1) break;
            bom[filled] = data[0];
            filled += 1;
        }
        if (filled == 3 and bom[0] == 0xEF and bom[1] == 0xBB and bom[2] == 0xBF) {
            position = 3;
        }
    }
    if (page == 1) {
        if (position >= size) {
            _ = sdk.fail(err, sdk.NOT_FOUND, "page not found");
            return null;
        }
        return position;
    }
    var row: u64 = 1;
    var in_quotes = false;
    while (position < size) {
        const want: usize = @intCast(@min(1 << 20, size - position));
        const data = h.readAt(path, @intCast(position), want) orelse {
            _ = sdk.fail(err, sdk.NOT_FOUND, "payload file not found");
            return null;
        };
        defer h.free(@ptrCast(data.ptr));
        var index: usize = 0;
        while (index < data.len) : (index += 1) {
            const byte = data[index];
            if (byte == '"') {
                in_quotes = !in_quotes;
                continue;
            }
            if (byte == '\n' and !in_quotes) {
                row += 1;
                if (row == page) {
                    const start = position + index + 1;
                    // A trailing newline does not start another row.
                    if (start >= size) break;
                    return start;
                }
            }
        }
        position += data.len;
    }
    _ = sdk.fail(err, sdk.NOT_FOUND, "page not found");
    return null;
}

/// One row per page, chunked. The cursor packs the quote state in its top bit
/// and the byte offset inside the file in the rest, so a 1 GiB row with quoted
/// newlines still streams in windows without re-scanning the prefix.
fn getPageOp(h: sdk.Host, call: *const sdk.Call, result: *sdk.Result, err: *sdk.ErrorInfo) i32 {
    if (call.args == null or call.args_len != 4) {
        return sdk.fail(err, sdk.INVALID, "get_page expects a 4-byte page");
    }
    const page = sdk.loadU32le(call.args);
    if (page == 0) {
        return sdk.fail(err, sdk.NOT_FOUND, "page not found");
    }
    const allocator = std.heap.page_allocator;
    const path_z = tablePath(h, err) orelse return if (err.code != 0) err.code else sdk.INTERNAL;
    defer allocator.free(path_z);
    const size = h.fileSize(path_z) orelse {
        return sdk.fail(err, sdk.NOT_FOUND, "payload file not found");
    };
    var state = RowScan.unpack(call.cursor);
    if (call.cursor == 0) {
        state.position = locateRowStart(h, path_z, size, page, err) orelse {
            return if (err.code != 0) err.code else sdk.NOT_FOUND;
        };
        state.in_quotes = false;
    }
    if (state.position > size) {
        return sdk.fail(err, sdk.INVALID, "cursor is past the end of the payload");
    }
    if (state.position >= size) {
        const rc = h.setResult(0, result, err, "host alloc failed");
        if (rc != sdk.OK) return rc;
        sdk.markChunk(result, 0, false);
        return sdk.OK;
    }
    const want: usize = @intCast(@min(1 << 20, size - state.position));
    const data = h.readAt(path_z, @intCast(state.position), want) orelse {
        return sdk.fail(err, sdk.NOT_FOUND, "payload file not found");
    };
    defer h.free(@ptrCast(data.ptr));
    var in_quotes = state.in_quotes;
    var end: usize = data.len;
    var final = false;
    for (data, 0..) |byte, index| {
        if (byte == '"') {
            in_quotes = !in_quotes;
            continue;
        }
        if (byte == '\n' and !in_quotes) {
            end = index;
            final = true;
            break;
        }
    }
    if (!final and state.position + data.len >= size) final = true;
    if (end > 0 and data[end - 1] == '\r') end -= 1;
    const rc = h.setResult(end, result, err, "host alloc failed");
    if (rc != sdk.OK) return rc;
    if (end > 0) @memcpy(result.data[0..end], data[0..end]);
    if (final) {
        sdk.markChunk(result, 0, false);
    } else {
        sdk.markChunk(result, RowScan.pack(state.position + data.len, in_quotes), true);
    }
    return sdk.OK;
}

export fn holotheca_plugin_call(
    host: *const sdk.HostApi,
    call: *const sdk.Call,
    result: *sdk.Result,
    err: *sdk.ErrorInfo,
) callconv(.c) i32 {
    sdk.raw.holo_sdk_result_clear(result);
    err.* = .{ .code = 0, .message = null };
    if (call.flags != 0) {
        return sdk.fail(err, sdk.INVALID, "reserved flags must be zero");
    }
    const h = sdk.Host.init(host);

    if (call.op_id == sdk.ops.probe) {
        if (call.args_len != 0) {
            return sdk.fail(err, sdk.INVALID, "probe takes no args");
        }
        if (h.fileSize("payload/table.json") == null) {
            return sdk.fail(err, sdk.NOT_FOUND, "payload file not found");
        }
        return h.writeNames(&.{"object_lookup.v1"}, result, err);
    }
    if (call.op_id == sdk.ops.absent) {
        if (call.args_len != 0) {
            return sdk.fail(err, sdk.INVALID, "absent takes no args");
        }
        return h.writeNames(&.{}, result, err);
    }
    if (call.op_id == sdk.ops.get_page) {
        return getPageOp(h, call, result, err);
    }
    return sdk.fail(err, sdk.UNSUPPORTED, "unsupported op");
}

// ---------------------------------------------------------------- tests
const fixture_table = "id,name\n1,alpha\n2,beta\n";
const fixture_meta = "{\"columns\":[\"id\",\"name\"],\"delimiter\":\",\",\"file\":\"rows.csv\"}";

fn fakeAlloc(ctx: ?*anyopaque, len: usize) callconv(.c) ?*anyopaque {
    _ = ctx;
    return std.c.malloc(if (len == 0) 1 else len);
}

fn fakeFree(ctx: ?*anyopaque, ptr: ?*anyopaque) callconv(.c) void {
    _ = ctx;
    std.c.free(ptr);
}

fn fixtureFor(path: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, path, "payload/table.json")) return fixture_meta;
    if (std.mem.eql(u8, path, "payload/rows.csv")) return fixture_table;
    return null;
}

fn fakeReadFile(ctx: ?*anyopaque, rel_path: [*c]const u8, data: [*c][*c]u8, len: [*c]usize) callconv(.c) i32 {
    _ = ctx;
    const path = std.mem.span(@as([*:0]const u8, @ptrCast(rel_path)));
    const bytes = fixtureFor(path) orelse return sdk.NOT_FOUND;
    const buffer = std.c.malloc(bytes.len) orelse return sdk.INTERNAL;
    @memcpy(@as([*]u8, @ptrCast(buffer))[0..bytes.len], bytes);
    data.* = @ptrCast(buffer);
    len.* = bytes.len;
    return sdk.OK;
}

fn fakeFileSize(ctx: ?*anyopaque, rel_path: [*c]const u8, size: [*c]u64) callconv(.c) i32 {
    _ = ctx;
    const path = std.mem.span(@as([*:0]const u8, @ptrCast(rel_path)));
    const bytes = fixtureFor(path) orelse return sdk.NOT_FOUND;
    size.* = bytes.len;
    return sdk.OK;
}

fn fakeReadAt(ctx: ?*anyopaque, rel_path: [*c]const u8, offset: usize, count: usize, data: [*c][*c]u8, out_len: [*c]usize) callconv(.c) i32 {
    _ = ctx;
    const path = std.mem.span(@as([*:0]const u8, @ptrCast(rel_path)));
    const bytes = fixtureFor(path) orelse return sdk.NOT_FOUND;
    if (offset > bytes.len or count > bytes.len - offset) return sdk.INVALID;
    const buffer = std.c.malloc(if (count == 0) 1 else count) orelse return sdk.INTERNAL;
    @memcpy(@as([*]u8, @ptrCast(buffer))[0..count], bytes[offset .. offset + count]);
    data.* = @ptrCast(buffer);
    out_len.* = count;
    return sdk.OK;
}

fn testHost() sdk.HostApi {
    return .{
        .ctx = null,
        .alloc = fakeAlloc,
        .free = fakeFree,
        .read_file = fakeReadFile,
        .read_at = fakeReadAt,
        .file_size = fakeFileSize,
    };
}

fn callWith(api: *const sdk.HostApi, op: []const u8, args: []const u8, result: *sdk.Result, err: *sdk.ErrorInfo) i32 {
    var request = sdk.Call{
        .op_id = sdk.opIdRuntime(op),
        .flags = 0,
        .args = if (args.len == 0) null else args.ptr,
        .args_len = args.len,
    };
    return holotheca_plugin_call(api, &request, result, err);
}

test "the manifest agrees with the header ABI" {
    const text = std.mem.span(holotheca_plugin_describe());
    try std.testing.expect(std.mem.indexOf(u8, text, "\"abi\":4") != null);
    try std.testing.expectEqual(@as(u32, 4), sdk.abi);
}

test "probe and absent frames" {
    var api = testHost();
    var result = sdk.Result{};
    var err = sdk.ErrorInfo{};
    try std.testing.expectEqual(sdk.OK, callWith(&api, "probe", "", &result, &err));
    defer api.free.?(api.ctx, @ptrCast(result.data));
    var names = sdk.Names.open(result.data[0..result.len]) orelse return error.BadFrame;
    try std.testing.expectEqualStrings("object_lookup.v1", names.next().?);

    try std.testing.expectEqual(sdk.OK, callWith(&api, "absent", "", &result, &err));
    try std.testing.expectEqual(@as(u32, 0), sdk.loadU32le(result.data));
}

test "get_page returns rows, header first, without the terminator" {
    var api = testHost();
    var result = sdk.Result{};
    var err = sdk.ErrorInfo{};
    var page: [4]u8 = undefined;
    sdk.storeU32le(&page, 1);
    try std.testing.expectEqual(sdk.OK, callWith(&api, "get_page", &page, &result, &err));
    defer api.free.?(api.ctx, @ptrCast(result.data));
    try std.testing.expectEqualStrings("id,name", result.data[0..result.len]);

    sdk.storeU32le(&page, 2);
    try std.testing.expectEqual(sdk.OK, callWith(&api, "get_page", &page, &result, &err));
    try std.testing.expectEqualStrings("1,alpha", result.data[0..result.len]);

    sdk.storeU32le(&page, 4);
    try std.testing.expectEqual(sdk.NOT_FOUND, callWith(&api, "get_page", &page, &result, &err));
    try std.testing.expectEqualStrings("page not found", std.mem.span(err.message.?));
}

test "locateRow skips a BOM, honours CRLF and quoted newlines" {
    const with_bom = "\xEF\xBB\xBFid,name\n1,alpha\r\n2,beta";
    const first = locateRow(with_bom, ',', 1).?;
    try std.testing.expectEqualStrings("id,name", with_bom[first.start..first.end]);
    const second = locateRow(with_bom, ',', 2).?;
    try std.testing.expectEqualStrings("1,alpha", with_bom[second.start..second.end]);
    const third = locateRow(with_bom, ',', 3).?;
    try std.testing.expectEqualStrings("2,beta", with_bom[third.start..third.end]);

    const quoted = "id,note\n1,\"a\nb\"\n2,c\n";
    const row_two = locateRow(quoted, ',', 2).?;
    try std.testing.expectEqualStrings("1,\"a\nb\"", quoted[row_two.start..row_two.end]);
    const row_three = locateRow(quoted, ',', 3).?;
    try std.testing.expectEqualStrings("2,c", quoted[row_three.start..row_three.end]);
    try std.testing.expect(locateRow(quoted, ',', 9) == null);
}

test "bad arguments and unknown ops are reported" {
    var api = testHost();
    var result = sdk.Result{};
    var err = sdk.ErrorInfo{};
    try std.testing.expectEqual(sdk.INVALID, callWith(&api, "get_page", &[_]u8{ 0, 0 }, &result, &err));
    try std.testing.expectEqualStrings("get_page expects a 4-byte page", std.mem.span(err.message.?));
    var zero: [4]u8 = undefined;
    sdk.storeU32le(&zero, 0);
    try std.testing.expectEqual(sdk.NOT_FOUND, callWith(&api, "get_page", &zero, &result, &err));
    try std.testing.expectEqual(sdk.UNSUPPORTED, callWith(&api, "search", "", &result, &err));
    try std.testing.expectEqual(sdk.INVALID, callWith(&api, "probe", &[_]u8{1}, &result, &err));
}

test "a missing table file is reported, not returned as empty" {
    var api = testHost();
    api.read_file = null;
    var result = sdk.Result{};
    var err = sdk.ErrorInfo{};
    try std.testing.expectEqual(sdk.NOT_FOUND, callWith(&api, "get_page", &[_]u8{ 1, 0, 0, 0 }, &result, &err));
    try std.testing.expectEqualStrings("payload file not found", std.mem.span(err.message.?));
}

test "a 2 MiB row streams in several blocks with exact bytes" {
    const allocator = std.testing.allocator;
    const Host = struct {
        csv: []const u8,
        meta: []const u8,
        fn alloc(ctx: ?*anyopaque, len: usize) callconv(.c) ?*anyopaque {
            _ = ctx;
            return std.c.malloc(if (len == 0) 1 else len);
        }
        fn freeFn(ctx: ?*anyopaque, ptr: ?*anyopaque) callconv(.c) void {
            _ = ctx;
            std.c.free(ptr);
        }
        fn read(ctx: ?*anyopaque, path: []const u8) ?[]const u8 {
            const self: *const @This() = @ptrCast(@alignCast(ctx.?));
            if (std.mem.eql(u8, path, "payload/table.json")) return self.meta;
            if (std.mem.eql(u8, path, "payload/rows.csv")) return self.csv;
            return null;
        }
        fn readFile(ctx: ?*anyopaque, rel_path: [*c]const u8, data: [*c][*c]u8, len: [*c]usize) callconv(.c) i32 {
            const path = std.mem.span(@as([*:0]const u8, @ptrCast(rel_path)));
            const bytes = read(ctx, path) orelse return sdk.NOT_FOUND;
            const buffer = std.c.malloc(bytes.len) orelse return sdk.INTERNAL;
            @memcpy(@as([*]u8, @ptrCast(buffer))[0..bytes.len], bytes);
            data.* = @ptrCast(buffer);
            len.* = bytes.len;
            return sdk.OK;
        }
        fn readAt(ctx: ?*anyopaque, rel_path: [*c]const u8, offset: usize, count: usize, data: [*c][*c]u8, out_len: [*c]usize) callconv(.c) i32 {
            const path = std.mem.span(@as([*:0]const u8, @ptrCast(rel_path)));
            const bytes = read(ctx, path) orelse return sdk.NOT_FOUND;
            if (offset > bytes.len or count > bytes.len - offset) return sdk.INVALID;
            const buffer = std.c.malloc(if (count == 0) 1 else count) orelse return sdk.INTERNAL;
            @memcpy(@as([*]u8, @ptrCast(buffer))[0..count], bytes[offset .. offset + count]);
            data.* = @ptrCast(buffer);
            out_len.* = count;
            return sdk.OK;
        }
        fn size(ctx: ?*anyopaque, rel_path: [*c]const u8, out: [*c]u64) callconv(.c) i32 {
            const path = std.mem.span(@as([*:0]const u8, @ptrCast(rel_path)));
            const bytes = read(ctx, path) orelse return sdk.NOT_FOUND;
            out.* = bytes.len;
            return sdk.OK;
        }
    };
    const row_len: usize = 2 * 1024 * 1024 + 7;
    const csv = try allocator.alloc(u8, 7 + 1 + row_len + 1);
    defer allocator.free(csv);
    @memcpy(csv[0..7], "id,name");
    csv[7] = '\n';
    @memset(csv[8 .. 8 + row_len], 'b');
    csv[8 + row_len] = '\n';
    var state = Host{
        .csv = csv,
        .meta = "{\"columns\":[\"id\",\"name\"],\"delimiter\":\",\",\"file\":\"rows.csv\"}",
    };
    var api = sdk.HostApi{
        .ctx = &state,
        .alloc = Host.alloc,
        .free = Host.freeFn,
        .read_file = Host.readFile,
        .read_at = Host.readAt,
        .file_size = Host.size,
    };
    var args: [4]u8 = undefined;
    sdk.writeU32le(&args, 2);
    var out = std.ArrayList(u8).empty;
    defer out.deinit(allocator);
    var cursor: u64 = 0;
    var blocks: usize = 0;
    var finished = false;
    while (!finished) {
        var request = sdk.Call{ .op_id = sdk.ops.get_page, .flags = 0, .args = &args, .args_len = 4, .cursor = cursor };
        var result = sdk.Result{};
        var err = sdk.ErrorInfo{};
        try std.testing.expectEqual(sdk.OK, holotheca_plugin_call(&api, &request, &result, &err));
        const more = (result.flags & sdk.raw.HOLO_RESULT_MORE) != 0;
        try out.appendSlice(allocator, result.data[0..result.len]);
        api.free.?(api.ctx, @ptrCast(result.data));
        blocks += 1;
        if (!more) {
            try std.testing.expectEqual(@as(u64, 0), result.cursor);
            finished = true;
        } else {
            try std.testing.expect(result.cursor > cursor);
            cursor = result.cursor;
        }
    }
    try std.testing.expectEqual(@as(usize, 3), blocks);
    try std.testing.expectEqualSlices(u8, csv[8 .. 8 + row_len], out.items);
}
