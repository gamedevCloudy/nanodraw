//! stdio MCP server (`nanodraw --mcp`). JSON-RPC and the tool results live here.
//! One POST /mcp per tools/call. This process never opens a window, binds the app port, or touches app.log.
const std = @import("std");
const protocol = @import("protocol.zig");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const netio = std.Io.net;

const call_timeout_ms: u32 = 15_000;
const shot_timeout_ms: u32 = 30_000; // render + PNG encode of a large scene
const max_body = 256 * 1024 * 1024;
/// A request line can carry a whole scene, so it gets the same cap as a reply body.
const max_line_bytes = max_body;
/// Every byte of a line is one read, including dropped '\r' bytes and the closing '\n'.
const max_line_reads = max_line_bytes + 1;
/// The app's reply head is a status line and a few headers.
const max_head_bytes = 64 * 1024;
/// Each read adds at least one byte, so the head reaches its byte cap before the reads run out.
const max_head_reads = max_head_bytes + 1;

comptime {
    // Content-Length is parsed into a u32, so every accepted length must fit one.
    assert(max_body <= std.math.maxInt(u32));
}

const tools_json =
    "[{\"name\":\"add_elements\",\"description\":\"Append element skeletons. Each item needs type. A frame may omit children; they default to [] or to ids in this call whose frameId matches. create runs the Excalidraw converter, so a full element can be rewritten. Use open_file to load a file unchanged.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"elements\":{\"type\":\"array\",\"minItems\":1,\"items\":{\"type\":\"object\",\"required\":[\"type\"],\"properties\":{\"type\":{\"type\":\"string\"},\"id\":{\"type\":\"string\"},\"x\":{\"type\":\"number\"},\"y\":{\"type\":\"number\"},\"width\":{\"type\":\"number\"},\"height\":{\"type\":\"number\"},\"text\":{\"type\":\"string\"},\"frameId\":{\"type\":\"string\"},\"children\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}}}}}},\"required\":[\"elements\"]}}," ++
    "{\"name\":\"apply_scene\",\"description\":\"One atomic patch. create runs the converter and follows the same skeleton rules as add_elements, including frame children. update patches fields of an existing id and cannot change type. delete takes ids. An id in more than one list is rejected.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"create\":{\"type\":\"array\",\"items\":{\"type\":\"object\",\"required\":[\"type\"],\"properties\":{\"type\":{\"type\":\"string\"},\"id\":{\"type\":\"string\"},\"children\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}}}}},\"update\":{\"type\":\"array\",\"items\":{\"type\":\"object\",\"required\":[\"id\"],\"properties\":{\"id\":{\"type\":\"string\"}}}},\"delete\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}}}}}," ++
    "{\"name\":\"get_scene\",\"description\":\"Return the current elements and appState.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{}}}," ++
    "{\"name\":\"screenshot\",\"description\":\"Render the open scene to a PNG. The long side is at most 1920. No screen recording permission. An empty scene returns an error.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{}}}," ++
    "{\"name\":\"save_scene\",\"description\":\"Save the active file; returns its path.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{}}}," ++
    "{\"name\":\"open_file\",\"description\":\"Open an existing .excalidraw, .json, or .excalidraw.md file. Elements load unchanged. An Obsidian file is saved back as Markdown.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\",\"description\":\"Absolute path.\"}},\"required\":[\"path\"]}}," ++
    "{\"name\":\"create_file\",\"description\":\"Create an empty .excalidraw at an absolute path and open it. Fails if that file exists.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\",\"description\":\"Absolute path ending in .excalidraw.\"}},\"required\":[\"path\"]}}]";

const Tool = enum { add_elements, apply_scene, get_scene, screenshot, save_scene, open_file, create_file };

const PostError = error{ NotRunning, TimedOut, Disconnected, OutOfMemory, BadResponse };
const Reply = union(enum) { ok: []u8, fail: []u8 };

pub fn run(gpa: Allocator, io: std.Io, port: u16, version: []const u8) !void {
    var in_buf: [4096]u8 = undefined;
    var out_buf: [4096]u8 = undefined;
    var in_r = std.Io.File.stdin().readerStreaming(io, &in_buf);
    var out_w = std.Io.File.stdout().writerStreaming(io, &out_buf);
    try serve(gpa, io, port, version, call_timeout_ms, &in_r.interface, &out_w.interface);
    try out_w.interface.flush();
}

/// One JSON-RPC message from the app's `POST /mcp`. Null when the message is a notification.
/// `tools/call` still reaches the canvas through the loopback POST, including when this is the app itself.
pub fn handleHttp(gpa: Allocator, io: std.Io, port: u16, version: []const u8, body: []const u8) !?[]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    try onLine(gpa, io, port, version, call_timeout_ms, body, &aw.writer);
    try aw.writer.flush();
    if (aw.writer.end == 0) {
        aw.deinit();
        return null;
    }
    return try aw.toOwnedSlice();
}

fn serve(gpa: Allocator, io: std.Io, port: u16, version: []const u8, timeout_ms: u32, in: *std.Io.Reader, out: *std.Io.Writer) !void {
    // A session lasts until the client closes stdin, so this loop has no count cap.
    // It stays live because every pass handles one line that readLine has already capped.
    while (try readLine(gpa, in)) |line| {
        defer gpa.free(line);
        assert(line.len <= max_line_bytes);
        if (line.len == 0) continue;
        try onLine(gpa, io, port, version, timeout_ms, line, out);
    }
}

fn onLine(gpa: Allocator, io: std.Io, port: u16, version: []const u8, timeout_ms: u32, line: []const u8, out: *std.Io.Writer) !void {
    const parsed = std.json.parseFromSlice(std.json.Value, gpa, line, .{}) catch {
        try writeRpcError(gpa, out, "null", -32700, "parse error");
        return;
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        try writeRpcError(gpa, out, "null", -32600, "invalid request");
        return;
    }
    const obj = parsed.value.object;
    const id = if (obj.get("id")) |v| if (v != .null) try protocol.jsonBytes(gpa, v) else null else null;
    defer if (id) |s| gpa.free(s);
    const id_json = id orelse return; // notification: no response
    const method = obj.get("method") orelse {
        try writeRpcError(gpa, out, id_json, -32600, "invalid request");
        return;
    };
    if (method != .string) {
        try writeRpcError(gpa, out, id_json, -32600, "invalid request");
        return;
    }
    if (std.mem.eql(u8, method.string, "initialize")) {
        const ver = protocolVersion(obj.get("params"));
        const qv = try protocol.quote(gpa, ver);
        defer gpa.free(qv);
        const qn = try protocol.quote(gpa, version);
        defer gpa.free(qn);
        const result = try std.fmt.allocPrint(gpa, "{{\"protocolVersion\":{s},\"capabilities\":{{\"tools\":{{}}}},\"serverInfo\":{{\"name\":\"nanodraw\",\"version\":{s}}}}}", .{ qv, qn });
        defer gpa.free(result);
        try writeResult(out, id_json, result);
        return;
    }
    if (std.mem.eql(u8, method.string, "ping")) {
        try writeResult(out, id_json, "{}");
        return;
    }
    if (std.mem.eql(u8, method.string, "tools/list")) {
        const result = "{\"tools\":" ++ tools_json ++ "}";
        try writeResult(out, id_json, result);
        return;
    }
    if (!std.mem.eql(u8, method.string, "tools/call")) {
        try writeRpcError(gpa, out, id_json, -32601, "method not found");
        return;
    }
    const text = try callTool(gpa, io, port, timeout_ms, obj.get("params"));
    switch (text) {
        .image => |data| {
            defer gpa.free(data);
            try replyImage(gpa, out, id_json, data);
        },
        else => {
            const body = try toolBody(gpa, text);
            defer gpa.free(body);
            try replyTool(gpa, out, id_json, body, std.mem.indexOf(u8, body, "\"ok\":false") != null);
        },
    }
}

const ToolText = union(enum) { static: []const u8, alloc: []u8, image: []u8 };

fn toolBody(gpa: Allocator, text: ToolText) ![]u8 {
    switch (text) {
        .alloc => |s| return s,
        .image => |s| {
            gpa.free(s);
            return error.BadResult;
        },
        .static => |s| {
            const q = try protocol.quote(gpa, s);
            defer gpa.free(q);
            return std.fmt.allocPrint(gpa, "{{\"ok\":false,\"error\":{s}}}", .{q});
        },
    }
}

fn callTool(gpa: Allocator, io: std.Io, port: u16, timeout_ms: u32, params: ?std.json.Value) !ToolText {
    const obj = if (params) |p| if (p == .object) p.object else return .{ .static = "params must be an object" } else return .{ .static = "params must be an object" };
    const name_v = obj.get("name") orelse return .{ .static = "missing tool name" };
    if (name_v != .string) return .{ .static = "missing tool name" };
    const tool = toolOf(name_v.string) orelse return .{ .static = "unknown tool" };
    // toolOf is a hand-written table, and the tool names on the wire must match the enum tags.
    assert(std.mem.eql(u8, @tagName(tool), name_v.string));
    const args = obj.get("arguments");
    if (args) |a| {
        if (a != .object) return .{ .static = "arguments must be an object" };
        if (reject(tool, a.object)) |why| return .{ .static = why };
    } else if (tool == .add_elements) return .{ .static = "add_elements: elements must be a non-empty array" } else if (tool == .open_file or tool == .create_file) return .{ .static = "path required" };

    const added: usize = count: {
        if (tool != .add_elements) break :count 0;
        const a = args.?;
        assert(a == .object);
        const els = a.object.get("elements").?;
        assert(els == .array);
        assert(els.array.items.len > 0);
        break :count els.array.items.len;
    };
    const body = try envelope(gpa, tool, args);
    defer gpa.free(body);
    const wait_ms: u32 = if (tool == .screenshot) shot_timeout_ms else timeout_ms;
    const reply = post(gpa, io, port, body, wait_ms) catch |e| return .{ .static = transportError(e) };
    defer switch (reply) {
        .ok => |b| gpa.free(b),
        .fail => |b| gpa.free(b),
    };
    switch (reply) {
        .fail => |b| {
            if (b.len == 0) return .{ .static = "app error" };
            const q = try protocol.quote(gpa, b);
            defer gpa.free(q);
            return .{ .alloc = try std.fmt.allocPrint(gpa, "{{\"ok\":false,\"error\":{s}}}", .{q}) };
        },
        .ok => |b| {
            if (tool == .screenshot) {
                const data = pngData(gpa, b) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return .{ .static = "bad result" },
                };
                return .{ .image = data };
            }
            return .{ .alloc = shape(gpa, tool, added, b) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return .{ .static = "bad result" },
            } };
        },
    }
}

fn reject(tool: Tool, args: std.json.ObjectMap) ?[]const u8 {
    switch (tool) {
        .add_elements => {
            const els = args.get("elements") orelse return "add_elements: elements must be a non-empty array";
            if (els != .array or els.array.items.len == 0) return "add_elements: elements must be a non-empty array";
            for (els.array.items) |el| {
                if (el != .object) return "add_elements: element needs type";
                const t = el.object.get("type") orelse return "add_elements: element needs type";
                if (t != .string) return "add_elements: element needs type";
            }
        },
        .apply_scene => {
            if (args.get("create")) |c| {
                if (c != .array) return "apply_scene: create must be an array";
                for (c.array.items) |el| {
                    if (el != .object) return "apply_scene: create element needs type";
                    const t = el.object.get("type") orelse return "apply_scene: create element needs type";
                    if (t != .string) return "apply_scene: create element needs type";
                }
            }
            if (args.get("update")) |u| {
                if (u != .array) return "apply_scene: update item needs id";
                for (u.array.items) |el| {
                    if (el != .object) return "apply_scene: update item needs id";
                    const id = el.object.get("id") orelse return "apply_scene: update item needs id";
                    if (id != .string) return "apply_scene: update item needs id";
                }
            }
            if (args.get("delete")) |d| {
                if (d != .array) return "apply_scene: delete must be an array of strings";
                for (d.array.items) |el| if (el != .string) return "apply_scene: delete must be an array of strings";
            }
        },
        .open_file, .create_file => {
            const p = args.get("path") orelse return "path required";
            if (p != .string or p.string.len == 0) return "path required";
            if (!std.fs.path.isAbsolute(p.string)) return "path must be absolute";
            if (tool == .create_file and !std.mem.endsWith(u8, p.string, ".excalidraw")) return "path must end in .excalidraw";
            if (tool == .open_file and !std.mem.endsWith(u8, p.string, ".excalidraw.md") and !std.mem.endsWith(u8, p.string, ".excalidraw") and !std.mem.endsWith(u8, p.string, ".json")) return "path must be .excalidraw, .excalidraw.md, or .json";
        },
        else => {},
    }
    return null;
}

fn envelope(gpa: Allocator, tool: Tool, arguments: ?std.json.Value) ![]u8 {
    const params = try paramsJson(gpa, tool, arguments);
    defer gpa.free(params);
    return std.fmt.allocPrint(gpa, "{{\"id\":\"1\",\"method\":\"{s}\",\"params\":{s}}}", .{ wireMethod(tool), params });
}

fn paramsJson(gpa: Allocator, tool: Tool, arguments: ?std.json.Value) ![]u8 {
    if (tool == .add_elements) {
        const args = arguments.?;
        assert(args == .object);
        const els_v = args.object.get("elements").?;
        assert(els_v == .array);
        assert(els_v.array.items.len > 0);
        const els = try protocol.jsonBytes(gpa, els_v);
        defer gpa.free(els);
        return std.fmt.allocPrint(gpa, "{{\"create\":{s}}}", .{els});
    }
    if (tool == .open_file or tool == .create_file) {
        const args = arguments.?;
        assert(args == .object);
        const path_v = args.object.get("path").?;
        assert(path_v == .string);
        assert(std.fs.path.isAbsolute(path_v.string));
        const path = try protocol.jsonBytes(gpa, path_v);
        defer gpa.free(path);
        return std.fmt.allocPrint(gpa, "{{\"path\":{s}}}", .{path});
    }
    if (tool == .apply_scene) {
        if (arguments) |a| {
            assert(a == .object);
            return protocol.jsonBytes(gpa, a);
        }
        return gpa.dupe(u8, "{}");
    }
    return gpa.dupe(u8, "{}");
}

fn shape(gpa: Allocator, tool: Tool, added: usize, raw: []const u8) ![]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, gpa, raw, .{}) catch return error.BadResult;
    defer parsed.deinit();
    switch (tool) {
        .add_elements => return std.fmt.allocPrint(gpa, "{{\"ok\":true,\"added\":{d}}}", .{added}),
        .apply_scene => {
            if (parsed.value == .object) if (parsed.value.object.get("warnings")) |w| if (w == .array and w.array.items.len > 0) {
                const bytes = try protocol.jsonBytes(gpa, w);
                defer gpa.free(bytes);
                return std.fmt.allocPrint(gpa, "{{\"ok\":true,\"warnings\":{s}}}", .{bytes});
            };
            return gpa.dupe(u8, "{\"ok\":true}");
        },
        .get_scene => {
            if (parsed.value != .object) return error.BadResult;
            const el = parsed.value.object.get("elements") orelse return error.BadResult;
            const st = parsed.value.object.get("appState") orelse return error.BadResult;
            const e = try protocol.jsonBytes(gpa, el);
            defer gpa.free(e);
            const a = try protocol.jsonBytes(gpa, st);
            defer gpa.free(a);
            return std.fmt.allocPrint(gpa, "{{\"ok\":true,\"elements\":{s},\"appState\":{s}}}", .{ e, a });
        },
        .screenshot => return error.BadResult,
        .save_scene, .open_file, .create_file => {
            if (parsed.value != .object) return error.BadResult;
            const path = parsed.value.object.get("path") orelse return error.BadResult;
            if (path != .string) return error.BadResult;
            const q = try protocol.quote(gpa, path.string);
            defer gpa.free(q);
            return std.fmt.allocPrint(gpa, "{{\"ok\":true,\"path\":{s}}}", .{q});
        },
    }
}

fn pngData(gpa: Allocator, raw: []const u8) ![]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, gpa, raw, .{}) catch return error.BadResult;
    defer parsed.deinit();
    if (parsed.value != .object) return error.BadResult;
    const png = parsed.value.object.get("png") orelse return error.BadResult;
    if (png != .string or png.string.len == 0) return error.BadResult;
    return gpa.dupe(u8, png.string);
}

fn transportError(e: PostError) []const u8 {
    return switch (e) {
        error.NotRunning => "app not connected",
        error.TimedOut => "timed out; the change may still apply, call get_scene",
        error.Disconnected => "app disconnected",
        error.OutOfMemory => "out of memory",
        error.BadResponse => "bad response",
    };
}

fn toolOf(name: []const u8) ?Tool {
    if (std.mem.eql(u8, name, "add_elements")) return .add_elements;
    if (std.mem.eql(u8, name, "apply_scene")) return .apply_scene;
    if (std.mem.eql(u8, name, "get_scene")) return .get_scene;
    if (std.mem.eql(u8, name, "screenshot")) return .screenshot;
    if (std.mem.eql(u8, name, "save_scene")) return .save_scene;
    if (std.mem.eql(u8, name, "open_file")) return .open_file;
    if (std.mem.eql(u8, name, "create_file")) return .create_file;
    return null;
}

fn wireMethod(tool: Tool) []const u8 {
    return switch (tool) {
        .add_elements, .apply_scene => "canvas.applyPatch",
        .get_scene => "canvas.getScene",
        .screenshot => "canvas.screenshot",
        .save_scene => "file.save",
        .open_file => "file.open",
        .create_file => "file.create",
    };
}

fn protocolVersion(params: ?std.json.Value) []const u8 {
    const p = params orelse return "2024-11-05";
    if (p != .object) return "2024-11-05";
    const v = p.object.get("protocolVersion") orelse return "2024-11-05";
    if (v != .string) return "2024-11-05";
    return v.string;
}

fn replyImage(gpa: Allocator, out: *std.Io.Writer, id_json: []const u8, data: []const u8) !void {
    assert(data.len > 0);
    const q = try protocol.quote(gpa, data);
    defer gpa.free(q);
    const result = try std.fmt.allocPrint(gpa, "{{\"content\":[{{\"type\":\"image\",\"mimeType\":\"image/png\",\"data\":{s}}}],\"isError\":false}}", .{q});
    defer gpa.free(result);
    try writeResult(out, id_json, result);
}

fn replyTool(gpa: Allocator, out: *std.Io.Writer, id_json: []const u8, text: []const u8, is_err: bool) !void {
    const q = try protocol.quote(gpa, text);
    defer gpa.free(q);
    const flag: []const u8 = if (is_err) "true" else "false";
    const result = try std.fmt.allocPrint(gpa, "{{\"content\":[{{\"type\":\"text\",\"text\":{s}}}],\"isError\":{s}}}", .{ q, flag });
    defer gpa.free(result);
    try writeResult(out, id_json, result);
}

fn writeResult(out: *std.Io.Writer, id_json: []const u8, result: []const u8) !void {
    // An empty id or result would put invalid JSON on the wire.
    assert(id_json.len > 0);
    assert(result.len > 0);
    try out.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    try out.writeAll(id_json);
    try out.writeAll(",\"result\":");
    try out.writeAll(result);
    try out.writeAll("}\n");
    try out.flush();
}

fn writeRpcError(gpa: Allocator, out: *std.Io.Writer, id_json: []const u8, code: i32, msg: []const u8) !void {
    assert(id_json.len > 0);
    // Only codes from JSON-RPC's reserved range are sent from here.
    assert(code >= -32768);
    assert(code <= -32000);
    const q = try protocol.quote(gpa, msg);
    defer gpa.free(q);
    try out.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    try out.writeAll(id_json);
    try out.writeAll(",\"error\":{\"code\":");
    try out.print("{d}", .{code});
    try out.writeAll(",\"message\":");
    try out.writeAll(q);
    try out.writeAll("}}\n");
    try out.flush();
}

/// An oversized line ends the session, because skipping its unbounded rest would need an uncapped loop.
fn readLine(gpa: Allocator, r: *std.Io.Reader) !?[]u8 {
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(gpa);
    var reads: usize = 0;
    while (reads < max_line_reads) : (reads += 1) {
        // Dropped '\r' bytes are read but not kept, so the line never outgrows its reads.
        assert(list.items.len <= reads);
        assert(list.items.len <= max_line_bytes);
        const b = r.takeByte() catch |e| switch (e) {
            error.EndOfStream => {
                if (list.items.len == 0) {
                    list.deinit(gpa);
                    return null;
                }
                return try list.toOwnedSlice(gpa);
            },
            else => return e,
        };
        if (b == '\n') return try list.toOwnedSlice(gpa);
        if (reads == max_line_bytes) break;
        if (b != '\r') try list.append(gpa, b);
    }
    return error.LineTooLong;
}

fn post(gpa: Allocator, io: std.Io, port: u16, body: []const u8, timeout_ms: u32) PostError!Reply {
    const timeout: std.Io.Timeout = .{ .deadline = .fromNow(io, .{ .raw = .fromMilliseconds(timeout_ms), .clock = .awake }) };
    const addr: netio.IpAddress = .{ .ip4 = .loopback(port) };
    // Connect has no timeout in Zig 0.17; refusal on loopback returns at once. The deadline is the read.
    const stream = addr.connect(io, .{ .mode = .stream }) catch |e| switch (e) {
        error.SystemResources => return error.OutOfMemory,
        else => return error.NotRunning,
    };
    defer stream.close(io);
    var req_buf: [256]u8 = undefined;
    const head = std.fmt.bufPrint(&req_buf, "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ port, body.len }) catch return error.BadResponse;
    writeAll(io, stream, head, timeout) catch return error.Disconnected;
    writeAll(io, stream, body, timeout) catch return error.Disconnected;

    var head_buf: std.ArrayList(u8) = .empty;
    defer head_buf.deinit(gpa);
    var reads: usize = 0;
    const split = while (reads < max_head_reads) : (reads += 1) {
        assert(head_buf.items.len >= reads);
        assert(head_buf.items.len <= max_head_bytes);
        if (std.mem.indexOf(u8, head_buf.items, "\r\n\r\n")) |i| break i;
        if (head_buf.items.len == max_head_bytes) return error.BadResponse;
        var tmp: [1024]u8 = undefined;
        const room = @min(tmp.len, max_head_bytes - head_buf.items.len);
        const n = try readSome(io, stream, tmp[0..room], timeout);
        if (n == 0) return error.Disconnected;
        head_buf.appendSlice(gpa, tmp[0..n]) catch return error.OutOfMemory;
    } else return error.BadResponse;
    const header = head_buf.items[0..split];
    const rest = head_buf.items[split + 4 ..];
    const status = httpStatus(header) orelse return error.BadResponse;
    const len = contentLength(header) orelse return error.BadResponse;
    assert(len <= max_body);
    const resp = gpa.alloc(u8, len) catch return error.OutOfMemory;
    errdefer gpa.free(resp);
    const ncopy = @min(rest.len, len);
    @memcpy(resp[0..ncopy], rest[0..ncopy]);
    if (ncopy < len) readExact(io, stream, resp[ncopy..], timeout) catch |e| return e;
    if (status >= 200 and status < 300) return .{ .ok = resp };
    if (len == 0) {
        gpa.free(resp);
        return .{ .fail = gpa.dupe(u8, "app error") catch return error.OutOfMemory };
    }
    return .{ .fail = resp };
}

fn httpStatus(header: []const u8) ?u16 {
    const line_end = std.mem.indexOf(u8, header, "\r\n") orelse header.len;
    const line = header[0..line_end];
    const sp = std.mem.indexOfScalar(u8, line, ' ') orelse return null;
    const rest = line[sp + 1 ..];
    const sp2 = std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len;
    return std.fmt.parseInt(u16, rest[0..sp2], 10) catch null;
}

/// The length comes from the peer, so anything above max_body is rejected before it can size an allocation.
fn contentLength(header: []const u8) ?u32 {
    assert(header.len <= max_head_bytes);
    var it = std.mem.splitSequence(u8, header, "\r\n");
    while (it.next()) |line| {
        const i = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(line[0..i], "Content-Length")) continue;
        const v = std.mem.trim(u8, line[i + 1 ..], " \t");
        if (v.len == 0) return null;
        // parseInt also accepts '+' and '_', and HTTP allows only digits here.
        for (v) |c| if (!std.ascii.isDigit(c)) return null;
        const len = std.fmt.parseInt(u64, v, 10) catch return null;
        if (len > max_body) return null;
        return @intCast(len);
    }
    return null;
}

fn writeAll(io: std.Io, stream: netio.Stream, bytes: []const u8, timeout: std.Io.Timeout) !void {
    var off: usize = 0;
    while (off < bytes.len) {
        var chunk = [_][]const u8{bytes[off..]};
        const res = io.operateTimeout(.{ .net_write = .{
            .socket_handle = stream.socket.handle,
            .data = &chunk,
        } }, timeout) catch |e| switch (e) {
            error.Timeout => return error.TimedOut,
            else => return error.Disconnected,
        };
        const n = res.net_write catch return error.Disconnected;
        if (n == 0) return error.Disconnected;
        off += n;
    }
}

fn readSome(io: std.Io, stream: netio.Stream, dst: []u8, timeout: std.Io.Timeout) PostError!usize {
    var iov = [_][]u8{dst};
    const res = io.operateTimeout(.{ .net_read = .{
        .socket_handle = stream.socket.handle,
        .data = &iov,
    } }, timeout) catch |e| switch (e) {
        error.Timeout => return error.TimedOut,
        else => return error.Disconnected,
    };
    const got = res.net_read catch |e| switch (e) {
        error.ConnectionResetByPeer => return error.Disconnected,
        else => return error.Disconnected,
    };
    return got.data_len;
}

fn readExact(io: std.Io, stream: netio.Stream, dst: []u8, timeout: std.Io.Timeout) PostError!void {
    assert(dst.len <= max_body);
    // Each read returns at least one byte, so dst.len reads always fill dst.
    const max_reads = dst.len;
    var got: usize = 0;
    var reads: usize = 0;
    while (got < dst.len) : (reads += 1) {
        assert(reads < max_reads);
        const n = try readSome(io, stream, dst[got..], timeout);
        if (n == 0) return error.Disconnected;
        got += n;
        assert(got <= dst.len);
    }
}

fn testIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn toolText(gpa: Allocator, out: []const u8) ![]u8 {
    const line = std.mem.trim(u8, out, " \t\r\n");
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, line, .{});
    defer parsed.deinit();
    const text = parsed.value.object.get("result").?.object.get("content").?.array.items[0].object.get("text").?.string;
    return gpa.dupe(u8, text);
}

fn exchange(gpa: Allocator, port: u16, timeout_ms: u32, input: []const u8) ![]u8 {
    var r = std.Io.Reader.fixed(input);
    var buf: [8192]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try serve(gpa, testIo(), port, "0.1.0", timeout_ms, &r, &w);
    return gpa.dupe(u8, w.buffered());
}

test "stdio: eof returns, notifications are silent, initialize echoes, unknown method is -32601" {
    const gpa = std.testing.allocator;
    const empty = try exchange(gpa, 1, 1000, "");
    defer gpa.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);

    const note = try exchange(gpa, 1, 1000, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n");
    defer gpa.free(note);
    try std.testing.expectEqual(@as(usize, 0), note.len);

    const init_line = "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\"}}\n";
    const init_out = try exchange(gpa, 1, 1000, init_line);
    defer gpa.free(init_out);
    try std.testing.expect(std.mem.indexOf(u8, init_out, "\"protocolVersion\":\"2025-06-18\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, init_out, "\"name\":\"nanodraw\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, init_out, "\"version\":\"0.1.0\"") != null);

    const ping = try exchange(gpa, 1, 1000, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}\n");
    defer gpa.free(ping);
    try std.testing.expect(std.mem.indexOf(u8, ping, "\"result\":{}") != null);

    const list = try exchange(gpa, 1, 1000, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}\n");
    defer gpa.free(list);
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, list[0 .. list.len - 1], .{});
    defer parsed.deinit();
    const tools = parsed.value.object.get("result").?.object.get("tools").?.array;
    try std.testing.expectEqual(@as(usize, 7), tools.items.len);
    var names: [7][]const u8 = undefined;
    for (tools.items, 0..) |t, i| names[i] = t.object.get("name").?.string;
    std.mem.sort([]const u8, &names, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.less);
    try std.testing.expectEqualStrings("add_elements", names[0]);
    try std.testing.expectEqualStrings("apply_scene", names[1]);
    try std.testing.expectEqualStrings("create_file", names[2]);
    try std.testing.expectEqualStrings("get_scene", names[3]);
    try std.testing.expectEqualStrings("open_file", names[4]);
    try std.testing.expectEqualStrings("save_scene", names[5]);
    try std.testing.expectEqualStrings("screenshot", names[6]);

    const bad = try exchange(gpa, 1, 1000, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"nope\"}\n");
    defer gpa.free(bad);
    try std.testing.expect(std.mem.indexOf(u8, bad, "-32601") != null);
}

test "tools/call rejects bad input without connecting" {
    const gpa = std.testing.allocator;
    const cases = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"add_elements\",\"arguments\":{}}}\n",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"add_elements\",\"arguments\":{\"elements\":[]}}}\n",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"add_elements\",\"arguments\":{\"elements\":[{\"id\":\"x\"}]}}}\n",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"apply_scene\",\"arguments\":{\"update\":[{\"type\":\"rectangle\"}]}}}\n",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"apply_scene\",\"arguments\":{\"delete\":[1]}}}\n",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"open_file\",\"arguments\":{\"path\":\"drawing.excalidraw\"}}}\n",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"create_file\",\"arguments\":{\"path\":\"/tmp/drawing.json\"}}}\n",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"nope\",\"arguments\":{}}}\n",
    };
    for (cases) |line| {
        const out = try exchange(gpa, 1, 50, line);
        defer gpa.free(out);
        const body = try toolText(gpa, out);
        defer gpa.free(body);
        try std.testing.expect(std.mem.indexOf(u8, out, "\"isError\":true") != null);
        try std.testing.expect(std.mem.startsWith(u8, body, "{\"ok\":false"));
        try std.testing.expect(std.mem.indexOf(u8, body, "app not connected") == null);
    }
}

test "contentLength accepts only digits up to max_body" {
    try std.testing.expectEqual(@as(?u32, 10), contentLength("HTTP/1.1 200 OK\r\ncontent-length: 10"));
    try std.testing.expectEqual(@as(?u32, max_body), contentLength("HTTP/1.1 200 OK\r\nContent-Length: 268435456"));
    try std.testing.expectEqual(@as(?u32, null), contentLength("HTTP/1.1 200 OK\r\nContent-Length: 268435457"));
    try std.testing.expectEqual(@as(?u32, null), contentLength("HTTP/1.1 200 OK\r\nContent-Length: 99999999999999999999999"));
    try std.testing.expectEqual(@as(?u32, null), contentLength("HTTP/1.1 200 OK\r\nContent-Length: 1_0"));
    try std.testing.expectEqual(@as(?u32, null), contentLength("HTTP/1.1 200 OK\r\nContent-Length: +5"));
    try std.testing.expectEqual(@as(?u32, null), contentLength("HTTP/1.1 200 OK\r\nContent-Length: "));
    try std.testing.expectEqual(@as(?u32, null), contentLength("HTTP/1.1 200 OK"));
}

test "readLine drops carriage returns and keeps a final unterminated line" {
    const gpa = std.testing.allocator;
    var r = std.Io.Reader.fixed("a\r\nb");
    const first = (try readLine(gpa, &r)).?;
    defer gpa.free(first);
    try std.testing.expectEqualStrings("a", first);
    const second = (try readLine(gpa, &r)).?;
    defer gpa.free(second);
    try std.testing.expectEqualStrings("b", second);
    try std.testing.expectEqual(@as(?[]u8, null), try readLine(gpa, &r));
}

const Once = struct {
    port: std.atomic.Value(u16) = std.atomic.Value(u16).init(0),
    release: std.Io.Event = .unset,
    status: []const u8,
    body: []const u8,
    hang: bool = false,

    fn run(self: *Once) void {
        const i = testIo();
        const addr: netio.IpAddress = .{ .ip4 = .loopback(0) };
        var server = addr.listen(i, .{}) catch return;
        defer server.deinit(i);
        self.port.store(server.socket.address.getPort(), .release);
        const stream = server.accept(i) catch return;
        defer stream.close(i);
        var buf: [4096]u8 = undefined;
        var n: usize = 0;
        while (n < buf.len and std.mem.indexOf(u8, buf[0..n], "\r\n\r\n") == null) {
            var b = [_][]u8{buf[n..]};
            const got = stream.read(i, &b) catch return;
            if (got == 0) return;
            n += got;
        }
        if (std.mem.eql(u8, self.status, "close")) return;
        if (self.hang) {
            self.release.waitUncancelable(i);
            return;
        }
        var hdr: [160]u8 = undefined;
        const h = std.fmt.bufPrint(&hdr, "HTTP/1.1 {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ self.status, self.body.len }) catch return;
        var w = stream.writer(i, &.{});
        w.interface.writeAll(h) catch return;
        w.interface.writeAll(self.body) catch return;
        w.interface.flush() catch {};
        self.release.waitUncancelable(i);
    }
};

fn withApp(gpa: Allocator, status: []const u8, body: []const u8, rpc: []const u8) ![]u8 {
    var once = Once{ .status = status, .body = body };
    const thr = try std.Thread.spawn(.{}, Once.run, .{&once});
    while (once.port.load(.acquire) == 0) std.Thread.yield() catch {};
    defer {
        once.release.set(testIo());
        thr.join();
    }
    return try exchange(gpa, once.port.load(.acquire), 2000, rpc);
}

test "apply_scene warnings and get_scene fields come from the HTTP body" {
    const gpa = std.testing.allocator;
    const apply_rpc = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"apply_scene\",\"arguments\":{}}}\n";
    const warned = try withApp(gpa, "200 OK", "{\"warnings\":[\"w\"]}", apply_rpc);
    defer gpa.free(warned);
    const warned_body = try toolText(gpa, warned);
    defer gpa.free(warned_body);
    try std.testing.expect(std.mem.indexOf(u8, warned, "\"isError\":false") != null);
    try std.testing.expectEqualStrings("{\"ok\":true,\"warnings\":[\"w\"]}", warned_body);

    const scene_rpc = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"get_scene\",\"arguments\":{}}}\n";
    const scene = try withApp(gpa, "200 OK", "{\"elements\":[{\"id\":\"a\"}],\"appState\":{\"zoom\":1},\"files\":{}}", scene_rpc);
    defer gpa.free(scene);
    const scene_body = try toolText(gpa, scene);
    defer gpa.free(scene_body);
    try std.testing.expect(std.mem.indexOf(u8, scene_body, "\"elements\":[{\"id\":\"a\"}]") != null);
    try std.testing.expect(std.mem.indexOf(u8, scene_body, "\"appState\":{\"zoom\":1}") != null);
    try std.testing.expect(std.mem.indexOf(u8, scene_body, "files") == null);

    const shot_rpc = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"screenshot\",\"arguments\":{}}}\n";
    const shot = try withApp(gpa, "200 OK", "{\"png\":\"QUJD\"}", shot_rpc);
    defer gpa.free(shot);
    const shot_parsed = try std.json.parseFromSlice(std.json.Value, gpa, shot[0 .. shot.len - 1], .{});
    defer shot_parsed.deinit();
    const block = shot_parsed.value.object.get("result").?.object.get("content").?.array.items[0];
    try std.testing.expectEqualStrings("image", block.object.get("type").?.string);
    try std.testing.expectEqualStrings("image/png", block.object.get("mimeType").?.string);
    try std.testing.expectEqualStrings("QUJD", block.object.get("data").?.string);
    try std.testing.expect(shot_parsed.value.object.get("result").?.object.get("isError").?.bool == false);

    const save_rpc = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"save_scene\",\"arguments\":{}}}\n";
    const saved = try withApp(gpa, "200 OK", "{\"path\":\"/tmp/x.excalidraw\"}", save_rpc);
    defer gpa.free(saved);
    const saved_body = try toolText(gpa, saved);
    defer gpa.free(saved_body);
    try std.testing.expectEqualStrings("{\"ok\":true,\"path\":\"/tmp/x.excalidraw\"}", saved_body);

    const add_rpc = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"add_elements\",\"arguments\":{\"elements\":[{\"type\":\"rectangle\"}]}}}\n";
    const added = try withApp(gpa, "200 OK", "{}", add_rpc);
    defer gpa.free(added);
    const added_body = try toolText(gpa, added);
    defer gpa.free(added_body);
    try std.testing.expectEqualStrings("{\"ok\":true,\"added\":1}", added_body);

    const err = try withApp(gpa, "500 Error", "canvas not ready", scene_rpc);
    defer gpa.free(err);
    const err_body = try toolText(gpa, err);
    defer gpa.free(err_body);
    try std.testing.expect(std.mem.indexOf(u8, err, "\"isError\":true") != null);
    try std.testing.expectEqualStrings("{\"ok\":false,\"error\":\"canvas not ready\"}", err_body);
}

test "connect refusal and a silent peer use the documented errors" {
    const gpa = std.testing.allocator;
    const i = testIo();
    const addr: netio.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try addr.listen(i, .{});
    const closed = server.socket.address.getPort();
    server.deinit(i);
    const rpc = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"get_scene\",\"arguments\":{}}}\n";
    const down = try exchange(gpa, closed, 200, rpc);
    defer gpa.free(down);
    const down_body = try toolText(gpa, down);
    defer gpa.free(down_body);
    try std.testing.expectEqualStrings("{\"ok\":false,\"error\":\"app not connected\"}", down_body);
    const again = try exchange(gpa, closed, 200, rpc);
    defer gpa.free(again);
    const again_body = try toolText(gpa, again);
    defer gpa.free(again_body);
    try std.testing.expectEqualStrings("{\"ok\":false,\"error\":\"app not connected\"}", again_body);

    var once = Once{ .status = "200 OK", .body = "{}", .hang = true };
    const thr = try std.Thread.spawn(.{}, Once.run, .{&once});
    while (once.port.load(.acquire) == 0) std.Thread.yield() catch {};
    defer {
        once.release.set(i);
        thr.join();
    }
    const slow = try exchange(gpa, once.port.load(.acquire), 50, rpc);
    defer gpa.free(slow);
    const slow_body = try toolText(gpa, slow);
    defer gpa.free(slow_body);
    try std.testing.expectEqualStrings("{\"ok\":false,\"error\":\"timed out; the change may still apply, call get_scene\"}", slow_body);

    var drop = Once{ .status = "close", .body = "" };
    const thr2 = try std.Thread.spawn(.{}, Once.run, .{&drop});
    while (drop.port.load(.acquire) == 0) std.Thread.yield() catch {};
    defer thr2.join();
    const gone = try exchange(gpa, drop.port.load(.acquire), 1000, rpc);
    defer gpa.free(gone);
    const gone_body = try toolText(gpa, gone);
    defer gpa.free(gone_body);
    try std.testing.expectEqualStrings("{\"ok\":false,\"error\":\"app disconnected\"}", gone_body);
}
