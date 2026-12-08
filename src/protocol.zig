//! The only wire contract: bridge types (NanoUI generator input) and the POST /mcp envelope.
const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

pub const DocId = u32; // issued by Core per load; never reused within a process
pub const RequestId = u32; // issued by Core per canvas call; never reused within a process

pub const CanvasOp = union(enum) { // ASSUMPTION: generator supports tagged unions; else flat {kind, doc}
    load: DocId,
    flush: DocId,
    apply,
    get_scene,
    screenshot,
};
pub const CanvasRequest = struct { request_id: RequestId, op: CanvasOp }; // Zig -> webview
pub const CanvasReply = struct { request_id: RequestId, err: ?[]const u8 }; // ok <=> err == null

pub const McpMethod = enum { apply_patch, get_scene, screenshot, save, file_open, file_create };
pub const McpCall = struct { method: McpMethod, params: []u8 }; // params is gpa-owned raw JSON

const method_names = [_]struct { []const u8, McpMethod }{
    .{ "canvas.applyPatch", .apply_patch },
    .{ "canvas.getScene", .get_scene },
    .{ "canvas.screenshot", .screenshot },
    .{ "file.save", .save },
    .{ "file.open", .file_open },
    .{ "file.create", .file_create },
};

pub fn parseMcpCall(gpa: Allocator, frame: []const u8) error{ BadEnvelope, OutOfMemory }!McpCall {
    const parsed = std.json.parseFromSlice(std.json.Value, gpa, frame, .{}) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BadEnvelope,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.BadEnvelope;
    const obj = parsed.value.object;
    const id = obj.get("id") orelse return error.BadEnvelope;
    const name = obj.get("method") orelse return error.BadEnvelope;
    if (id != .string or name != .string) return error.BadEnvelope;
    const method = for (method_names) |m| {
        if (std.mem.eql(u8, m[0], name.string)) break m[1];
    } else return error.BadEnvelope;

    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(gpa);
    if (obj.get("params")) |p| try writeValue(&list, gpa, p) else try list.appendSlice(gpa, "{}");
    return .{ .method = method, .params = try list.toOwnedSlice(gpa) };
}

pub fn jsonBytes(gpa: Allocator, v: std.json.Value) ![]u8 {
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(gpa);
    try writeValue(&list, gpa, v);
    return list.toOwnedSlice(gpa);
}

/// A JSON string literal (quoted, escaped). Extra helper for core's `{"path":…}` reply.
pub fn quote(gpa: Allocator, s: []const u8) ![]u8 {
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(gpa);
    try appendQuoted(&list, gpa, s);
    return list.toOwnedSlice(gpa);
}

fn appendQuoted(list: *std.ArrayList(u8), gpa: Allocator, s: []const u8) Allocator.Error!void {
    try list.append(gpa, '"');
    for (s) |ch| switch (ch) {
        '"' => try list.appendSlice(gpa, "\\\""),
        '\\' => try list.appendSlice(gpa, "\\\\"),
        '\n' => try list.appendSlice(gpa, "\\n"),
        '\r' => try list.appendSlice(gpa, "\\r"),
        '\t' => try list.appendSlice(gpa, "\\t"),
        0...8, 11, 12, 14...31 => {
            var b: [6]u8 = undefined;
            // This prong only admits ch <= 0x1f, which prints as "\u" and exactly four hex digits, so all six bytes fit.
            try list.appendSlice(gpa, std.fmt.bufPrint(&b, "\\u{x:0>4}", .{ch}) catch unreachable);
        },
        else => try list.append(gpa, ch),
    };
    try list.append(gpa, '"');
}

fn writeValue(list: *std.ArrayList(u8), gpa: Allocator, v: std.json.Value) Allocator.Error!void {
    switch (v) {
        .null => try list.appendSlice(gpa, "null"),
        .bool => |b| try list.appendSlice(gpa, if (b) "true" else "false"),
        .integer => |i| try list.print(gpa, "{d}", .{i}),
        .float => |f| {
            // JSON has no inf or nan, and std.json keeps such numbers as number_string.
            assert(std.math.isFinite(f));
            // {d} spells a finite f64 out in full decimal, which runs past 300 bytes for 1e308.
            try list.print(gpa, "{d}", .{f});
        },
        .number_string => |s| try list.appendSlice(gpa, s),
        .string => |s| try appendQuoted(list, gpa, s),
        .array => |a| {
            try list.append(gpa, '[');
            for (a.items, 0..) |item, i| {
                if (i > 0) try list.append(gpa, ',');
                try writeValue(list, gpa, item);
            }
            try list.append(gpa, ']');
        },
        .object => |o| {
            try list.append(gpa, '{');
            var it = o.iterator();
            var first = true;
            while (it.next()) |e| {
                if (!first) try list.append(gpa, ',');
                first = false;
                try appendQuoted(list, gpa, e.key_ptr.*);
                try list.append(gpa, ':');
                try writeValue(list, gpa, e.value_ptr.*);
            }
            try list.append(gpa, '}');
        },
    }
}

test "parseMcpCall round trip" {
    const gpa = std.testing.allocator;
    const call = try parseMcpCall(gpa, "{\"id\":\"u-1\",\"method\":\"canvas.applyPatch\",\"params\":{\"create\":[{\"type\":\"rectangle\",\"x\":1.5,\"t\":\"a\\\"b\"}],\"delete\":[]}}");
    defer gpa.free(call.params);
    try std.testing.expectEqual(McpMethod.apply_patch, call.method);
    // re-parse the emitted params: must be valid JSON with the same content
    const re = try std.json.parseFromSlice(std.json.Value, gpa, call.params, .{});
    defer re.deinit();
    const el = re.value.object.get("create").?.array.items[0].object;
    try std.testing.expectEqualStrings("rectangle", el.get("type").?.string);
    try std.testing.expectEqualStrings("a\"b", el.get("t").?.string);

    const q = try quote(gpa, "x\"y");
    defer gpa.free(q);
    try std.testing.expectEqualStrings("\"x\\\"y\"", q);
    const n = try quote(gpa, "bad\nthing");
    defer gpa.free(n);
    try std.testing.expectEqualStrings("\"bad\\nthing\"", n);
}

test "jsonBytes keeps extreme finite floats" {
    const gpa = std.testing.allocator;
    const in = try std.json.parseFromSlice(std.json.Value, gpa, "{\"big\":1e308,\"tiny\":5e-324}", .{});
    defer in.deinit();
    const bytes = try jsonBytes(gpa, in.value);
    defer gpa.free(bytes);
    const re = try std.json.parseFromSlice(std.json.Value, gpa, bytes, .{});
    defer re.deinit();
    // 1e308 comes back as a 309-digit integer, which overflows i64 and so stays a number_string.
    try std.testing.expectEqual(@as(f64, 1e308), try std.fmt.parseFloat(f64, re.value.object.get("big").?.number_string));
    try std.testing.expectEqual(@as(f64, 5e-324), re.value.object.get("tiny").?.float);
}

test "parseMcpCall rejects bad envelopes and defaults params" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.BadEnvelope, parseMcpCall(gpa, "not json"));
    try std.testing.expectError(error.BadEnvelope, parseMcpCall(gpa, "{\"id\":\"1\",\"method\":\"nope\"}"));
    try std.testing.expectError(error.BadEnvelope, parseMcpCall(gpa, "{\"id\":1,\"method\":\"file.save\"}"));
    const c = try parseMcpCall(gpa, "{\"id\":\"1\",\"method\":\"file.save\"}");
    defer gpa.free(c.params);
    try std.testing.expectEqualStrings("{}", c.params);
}
