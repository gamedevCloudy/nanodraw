//! Loopback listener: embedded assets, /doc/:id, /rpc/:id, /logs, and POST /mcp.
//! Hand-rolled HTTP/1.1 over std.Io.net (std.http moves between Zig releases).
//! shortcut: one request per connection (Connection: close); upgrade if a slow peer matters.
const std = @import("std");
const core = @import("core.zig");
const protocol = @import("protocol.zig");
const store = @import("store.zig");
const assets = @import("assets");
const applog = @import("log.zig");
const mcp = @import("mcp.zig");
const transfer = @import("transfer.zig");

const log = std.log.scoped(.net);
const netio = std.Io.net;
const assert = std.debug.assert;
const max_head = 16 * 1024;
const max_body = 256 * 1024 * 1024; // scenes with embedded images
/// Loopback clients write the head in one or two segments, so a peer still trickling past this is holding a thread.
const max_head_reads = 64;
/// A max-size body averaging under 1 KiB per read is a peer trickling bytes, not an upload.
const max_body_reads = max_body / 1024;
comptime {
    // Every read that does not end the stream adds at least one byte, so a larger cap could never be reached.
    assert(max_head_reads <= max_head);
    assert(max_body_reads <= max_body);
}
const blank_scene = "{\"type\":\"excalidraw\",\"version\":2,\"source\":\"nanodraw\",\"elements\":[],\"appState\":{},\"files\":{}}";

pub const Net = struct {
    gpa: std.mem.Allocator,
    server: netio.Server,
    port: u16,
    mailbox: *core.Mailbox,
    token: [32]u8, // per-boot bearer token; main.zig puts it in the page URL hash
    version: []const u8 = "0.1.0",

    pub fn listen(gpa: std.mem.Allocator, port: u16, mailbox: *core.Mailbox) !Net {
        const addr: netio.IpAddress = .{ .ip4 = .loopback(port) };
        // reuse_address also sets SO_REUSEPORT on macOS, which lets a second instance bind, so the
        // single-instance lock is a connect probe instead. Without reuse a restart hits TIME_WAIT.
        if (addr.connect(io(), .{ .mode = .stream })) |s| {
            s.close(io());
            return error.AddressInUse;
        } else |_| {}
        const server = try addr.listen(io(), .{ .reuse_address = true });
        var raw: [16]u8 = undefined;
        try io().randomSecure(&raw);
        return .{ .gpa = gpa, .server = server, .port = port, .mailbox = mailbox, .token = std.fmt.bytesToHex(raw, .lower) };
    }

    pub fn serve(self: *Net) void {
        // The listener serves for the life of the app and returns only once the socket stops listening.
        while (true) {
            // A port of zero means the listener was never bound, and accept would fail on every turn.
            assert(self.server.socket.address.getPort() > 0);
            const stream = self.server.accept(io()) catch |e| {
                log.err("accept: {s}", .{@errorName(e)});
                if (e == error.SocketNotListening or e == error.Canceled) return;
                continue;
            };
            const t = std.Thread.spawn(.{}, handleConn, .{ self, stream }) catch |e| {
                log.err("spawn: {s}", .{@errorName(e)});
                stream.close(io());
                continue;
            };
            t.detach();
        }
    }

    fn handleConn(self: *Net, stream: netio.Stream) void {
        defer stream.close(io());
        const buf = self.gpa.alloc(u8, max_head) catch return;
        defer self.gpa.free(buf);
        var r = Reader{ .stream = stream, .buf = buf };
        self.request(&r) catch |e| log.debug("conn: {s}", .{@errorName(e)});
    }

    fn request(self: *Net, r: *Reader) !void {
        const head = try r.readHead();
        const line = head[0 .. std.mem.indexOf(u8, head, "\r\n") orelse head.len];
        var parts = std.mem.splitScalar(u8, line, ' ');
        const method = parts.next() orelse return error.BadRequest;
        const target = parts.next() orelse return error.BadRequest;
        const path = target[0 .. std.mem.indexOfScalar(u8, target, '?') orelse target.len];
        log.debug("{s} {s}", .{ method, path });

        if (!self.hostOk(head)) return respond(r.stream, 403, "text/plain", "bad host");
        if (std.mem.eql(u8, path, "/mcp")) return self.mcpPost(r, head, method);
        if (std.mem.eql(u8, path, "/xfer/save") or std.mem.eql(u8, path, "/xfer/pick")) {
            if (!self.authOk(head)) return respond(r.stream, 403, "text/plain", "forbidden");
            return self.xfer(r, head, method, path);
        }
        if (std.mem.startsWith(u8, path, "/doc/") or std.mem.startsWith(u8, path, "/rpc/")) {
            if (!self.authOk(head)) return respond(r.stream, 403, "text/plain", "forbidden");
            return self.data(r, head, method, path);
        }
        if (std.mem.eql(u8, path, "/logs")) {
            if (!self.authOk(head)) return respond(r.stream, 403, "text/plain", "forbidden");
            if (!std.mem.eql(u8, method, "GET")) return respond(r.stream, 405, "text/plain", "method not allowed");
            const text = applog.readAll(self.gpa) catch |e| return respond(r.stream, 500, "text/plain", @errorName(e));
            defer self.gpa.free(text);
            return respond(r.stream, 200, "text/plain; charset=utf-8", text);
        }
        if (!std.mem.eql(u8, method, "GET")) return respond(r.stream, 405, "text/plain", "method not allowed");
        const want = if (std.mem.eql(u8, path, "/")) "/index.html" else path;
        for (assets.files) |f| {
            if (std.mem.eql(u8, f.path, want)) return respond(r.stream, 200, mime(want), f.data);
        }
        return respond(r.stream, 404, "text/plain", "not found");
    }

    /// guard(): Host must be 127.0.0.1:<port> (blocks DNS rebinding).
    fn hostOk(self: *Net, head: []const u8) bool {
        var buf: [32]u8 = undefined;
        const want = std.fmt.bufPrint(&buf, "127.0.0.1:{d}", .{self.port}) catch return false;
        return std.mem.eql(u8, header(head, "Host") orelse return false, want);
    }

    /// guard() for /doc, /rpc and /logs: X-Nanodraw: 1 (needs a CORS preflight we never grant) plus the bearer token.
    fn authOk(self: *Net, head: []const u8) bool {
        const x = header(head, "X-Nanodraw") orelse return false;
        if (!std.mem.eql(u8, x, "1")) return false;
        const a = header(head, "Authorization") orelse return false;
        const pre = "Bearer ";
        return std.mem.startsWith(u8, a, pre) and std.mem.eql(u8, a[pre.len..], &self.token);
    }

    /// PUT /xfer/save stashes the page's file bytes for the save dialog; GET /xfer/pick serves the file the user just
    /// chose, once. No path ever comes from the request.
    fn xfer(self: *Net, r: *Reader, head: []const u8, method: []const u8, path: []const u8) !void {
        const s = r.stream;
        if (path[6] == 'p') {
            if (!std.mem.eql(u8, method, "GET")) return respond(s, 405, "text/plain", "method not allowed");
            const p = transfer.takePick() orelse return respond(s, 404, "text/plain", "nothing picked");
            defer self.gpa.free(p);
            const bytes = std.Io.Dir.cwd().readFileAlloc(io(), p, self.gpa, .limited(max_body)) catch |e| {
                log.warn("pick read: {s}", .{@errorName(e)});
                return respond(s, 404, "text/plain", unreadableMsg(e));
            };
            defer self.gpa.free(bytes);
            return respond(s, 200, "application/octet-stream", bytes);
        }
        if (!std.mem.eql(u8, method, "PUT")) return respond(s, 405, "text/plain", "method not allowed");
        const len = contentLength(head) orelse return respond(s, 411, "text/plain", "length required");
        if (len > max_body) return respond(s, 413, "text/plain", "too large");
        const body = try self.gpa.alloc(u8, len);
        r.readExact(body) catch |e| {
            self.gpa.free(body);
            return e;
        };
        transfer.stashSave(self.gpa, body); // ownership passes
        return respond(s, 204, "text/plain", "");
    }

    fn data(self: *Net, r: *Reader, head: []const u8, method: []const u8, path: []const u8) !void {
        const s = r.stream;
        // request routes only "/doc/" and "/rpc/" here; a shorter path would index past the end.
        assert(path.len >= "/doc/".len);
        const is_doc = path[1] == 'd';
        const id = std.fmt.parseInt(u32, path[5..], 10) catch return respond(s, 404, "text/plain", "bad id");
        if (std.mem.eql(u8, method, "GET")) {
            if (is_doc) {
                var slot = core.Slot(core.DocSource){};
                self.mailbox.post(.{ .doc_read = .{ .doc = id, .out = &slot } });
                slot.done.wait();
                switch (slot.value) {
                    .unknown => return respond(s, 404, "text/plain", "unknown doc"),
                    .blank => return respond(s, 200, "application/json", blank_scene),
                    .file => |p| {
                        const bytes = store.Store.readDrawing(self.gpa, p) catch |e| {
                            log.warn("read {s}: {s}", .{ p, @errorName(e) });
                            return respond(s, 404, "text/plain", unreadableMsg(e));
                        };
                        defer self.gpa.free(bytes);
                        return respond(s, 200, "application/json", bytes);
                    },
                }
            }
            var slot = core.Slot(?[]u8){};
            self.mailbox.post(.{ .rpc_params = .{ .req = id, .out = &slot } });
            slot.done.wait();
            const bytes = slot.value orelse return respond(s, 404, "text/plain", "no such request");
            defer self.gpa.free(bytes);
            return respond(s, 200, "application/json", bytes);
        }
        if (!std.mem.eql(u8, method, "PUT")) return respond(s, 405, "text/plain", "method not allowed");
        const len = contentLength(head) orelse return respond(s, 411, "text/plain", "length required");
        if (len > max_body) return respond(s, 413, "text/plain", "too large");
        const body = try self.gpa.alloc(u8, len);
        r.readExact(body) catch |e| {
            self.gpa.free(body);
            return e;
        };
        // body ownership passes to core on post
        if (is_doc) {
            const count = std.fmt.parseInt(u32, header(head, "X-Element-Count") orelse "0", 10) catch 0;
            var slot = core.Slot(core.WriteOutcome){};
            self.mailbox.post(.{ .doc_write = .{ .doc = id, .bytes = body, .count = count, .out = &slot } });
            slot.done.wait();
            switch (slot.value) {
                .ok => return respond(s, 204, "text/plain", ""),
                .unknown_doc => return respond(s, 409, "text/plain", "unknown doc"),
                .failed => |m| return respond(s, 500, "text/plain", m),
            }
        }
        var slot = core.Slot(bool){};
        self.mailbox.post(.{ .rpc_result = .{ .req = id, .bytes = body, .out = &slot } });
        slot.done.wait();
        return respond(s, if (slot.value) 204 else 404, "text/plain", "");
    }

    fn mcpPost(self: *Net, r: *Reader, head: []const u8, method: []const u8) !void {
        const s = r.stream;
        // Browsers send Origin. --mcp does not, and it does not know the bearer token.
        if (header(head, "Origin") != null) return respond(s, 403, "text/plain", "origin not allowed");
        if (!std.mem.eql(u8, method, "POST")) return respond(s, 405, "text/plain", "method not allowed");
        const len = contentLength(head) orelse return respond(s, 411, "text/plain", "length required");
        if (len > max_body) return respond(s, 413, "text/plain", "too large");
        const body = try self.gpa.alloc(u8, len);
        r.readExact(body) catch |e| {
            self.gpa.free(body);
            return e;
        };
        // The running app is the MCP server. A JSON-RPC body is a client; anything else is the --mcp hop.
        if (std.mem.indexOf(u8, body, "\"jsonrpc\"") != null) {
            defer self.gpa.free(body);
            const resp = mcp.handleHttp(self.gpa, io(), self.port, self.version, body) catch |e| {
                log.warn("mcp: {s}", .{@errorName(e)});
                return respond(s, 500, "text/plain", @errorName(e));
            };
            if (resp) |bytes| {
                defer self.gpa.free(bytes);
                return respond(s, 200, "application/json", bytes);
            }
            return respond(s, 202, "text/plain", "");
        }
        const call = protocol.parseMcpCall(self.gpa, body) catch |e| {
            self.gpa.free(body);
            log.warn("mcp: {s}", .{@errorName(e)});
            return respond(s, 400, "text/plain", @errorName(e));
        };
        self.gpa.free(body);
        var slot = core.Slot(core.McpOutcome){};
        self.mailbox.post(.{ .mcp_call = .{ .method = call.method, .params = call.params, .out = &slot } });
        slot.done.wait();
        switch (slot.value) {
            .ok => |bytes| {
                defer self.gpa.free(bytes);
                return respond(s, 200, "application/json", bytes);
            },
            .err => |msg| return respond(s, 500, "text/plain", msg),
        }
    }
};

fn unreadableMsg(e: anyerror) []const u8 {
    return switch (e) {
        error.FileNotFound => "the file was moved or deleted",
        error.AccessDenied, error.PermissionDenied => "you don't have permission to read it",
        else => "the file couldn't be read",
    };
}

fn header(head: []const u8, name: []const u8) ?[]const u8 {
    var it = std.mem.splitSequence(u8, head, "\r\n");
    _ = it.next(); // request line
    while (it.next()) |line| {
        const i = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(line[0..i], name)) return std.mem.trim(u8, line[i + 1 ..], " \t");
    }
    return null;
}

/// The header is untrusted and parseInt also takes `+` and `_`, so only plain digits pass. Callers still check max_body.
fn contentLength(head: []const u8) ?usize {
    const value = header(head, "Content-Length") orelse return null;
    if (value.len == 0) return null;
    for (value) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(usize, value, 10) catch null;
}

fn respond(s: netio.Stream, code: u16, ctype: []const u8, body: []const u8) !void {
    const reason = switch (code) {
        200 => "OK",
        202 => "Accepted",
        204 => "No Content",
        400 => "Bad Request",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        409 => "Conflict",
        411 => "Length Required",
        413 => "Payload Too Large",
        else => "Error",
    };
    var hdr: [256]u8 = undefined;
    const h = try std.fmt.bufPrint(&hdr, "HTTP/1.1 {d} {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ code, reason, ctype, body.len });
    try writeAll(s, h);
    try writeAll(s, body);
}

fn io() std.Io {
    return store.io();
}

fn readSome(s: netio.Stream, dst: []u8) !usize {
    // An empty read returns 0, which every caller takes as the peer closing the stream.
    assert(dst.len > 0);
    var v = [1][]u8{dst};
    return s.read(io(), &v);
}

fn writeAll(s: netio.Stream, bytes: []const u8) !void {
    var w = s.writer(io(), &.{});
    try w.interface.writeAll(bytes);
    try w.interface.flush();
}

fn mime(path: []const u8) []const u8 {
    const ext = std.fs.path.extension(path);
    const table = [_][2][]const u8{
        .{ ".html", "text/html; charset=utf-8" }, .{ ".js", "text/javascript" },
        .{ ".mjs", "text/javascript" },           .{ ".css", "text/css" },
        .{ ".json", "application/json" },         .{ ".svg", "image/svg+xml" },
        .{ ".png", "image/png" },                 .{ ".woff2", "font/woff2" },
        .{ ".woff", "font/woff" },                .{ ".ttf", "font/ttf" },
        .{ ".wasm", "application/wasm" },         .{ ".map", "application/json" },
    };
    for (table) |e| if (std.mem.eql(u8, ext, e[0])) return e[1];
    return "application/octet-stream";
}

/// Buffered reader: the head and any bytes that arrived with it feed later body/frame reads.
const Reader = struct {
    stream: netio.Stream,
    buf: []u8,
    pos: usize = 0,
    end: usize = 0,

    fn readHead(r: *Reader) ![]const u8 {
        // The buffer is the head's byte cap, and the search below assumes it starts empty.
        assert(r.buf.len > 0);
        assert(r.buf.len <= max_head);
        assert(r.end == 0);
        var reads: u32 = 0;
        while (reads < max_head_reads) : (reads += 1) {
            if (r.end == r.buf.len) return error.HeadTooLarge;
            const n = try readSome(r.stream, r.buf[r.end..]);
            if (n == 0) return error.EndOfStream;
            r.end += n;
            if (std.mem.indexOf(u8, r.buf[0..r.end], "\r\n\r\n")) |i| {
                r.pos = i + 4;
                return r.buf[0..i];
            }
        }
        return error.HeadTooManyReads;
    }

    fn readExact(r: *Reader, dst: []u8) !void {
        // The caller checked Content-Length against max_body; past it the read cap below no longer holds.
        assert(dst.len <= max_body);
        assert(r.pos <= r.end);
        assert(r.end <= r.buf.len);
        // Bytes that arrived with the head come first; nothing refills the buffer, so this copies once.
        const buffered = @min(r.end - r.pos, dst.len);
        @memcpy(dst[0..buffered], r.buf[r.pos..][0..buffered]);
        r.pos += buffered;
        var got: usize = buffered;
        var reads: u32 = 0;
        while (got < dst.len) : (reads += 1) {
            if (reads == max_body_reads) return error.BodyTooManyReads;
            const n = try readSome(r.stream, dst[got..]);
            if (n == 0) return error.EndOfStream;
            got += n;
        }
    }
};

test "header lookup is case-insensitive and skips the request line" {
    const head = "GET /x HTTP/1.1\r\nhost: 127.0.0.1:7411\r\nX-Nanodraw:  1";
    try std.testing.expectEqualStrings("127.0.0.1:7411", header(head, "Host").?);
    try std.testing.expectEqualStrings("1", header(head, "x-nanodraw").?);
    try std.testing.expect(header(head, "Origin") == null);
}

test "POST /mcp rejects Origin and non-POST" {
    const gpa = std.testing.allocator;
    var mb = core.Mailbox.init(gpa);
    var n = try Net.listen(gpa, 0, &mb);
    defer n.server.deinit(io());
    n.port = n.server.socket.address.getPort();
    var buf: [512]u8 = undefined;
    var req: [256]u8 = undefined;
    const origin = try std.fmt.bufPrint(&req, "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nOrigin: http://evil\r\nContent-Length: 2\r\n\r\n{{}}", .{n.port});
    try std.testing.expect(std.mem.startsWith(u8, try testRequest(&n, origin, &buf), "HTTP/1.1 403"));
    const get = try std.fmt.bufPrint(&req, "GET /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n", .{n.port});
    try std.testing.expect(std.mem.startsWith(u8, try testRequest(&n, get, &buf), "HTTP/1.1 405"));
}

fn serveOne(n: *Net) void {
    const s = n.server.accept(io()) catch return;
    n.handleConn(s);
}

test "POST /mcp returns the slot body" {
    const gpa = std.heap.smp_allocator;
    var mb = core.Mailbox.init(gpa);
    var n = try Net.listen(gpa, 0, &mb);
    defer n.server.deinit(io());
    n.port = n.server.socket.address.getPort();
    const payload = "{\"id\":\"1\",\"method\":\"canvas.getScene\",\"params\":{}}";
    const req = try std.fmt.allocPrint(gpa, "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Length: {d}\r\n\r\n{s}", .{ n.port, payload.len, payload });
    defer gpa.free(req);
    const addr: netio.IpAddress = .{ .ip4 = .loopback(n.port) };
    const c = try addr.connect(io(), .{ .mode = .stream });
    defer c.close(io());
    try writeAll(c, req);
    const thr = try std.Thread.spawn(.{}, serveOne, .{&n});
    const ev = mb.wait(2000) orelse return error.Timeout;
    const m = ev.mcp_call;
    try std.testing.expect(m.method == .get_scene);
    try std.testing.expectEqualStrings("{}", m.params);
    gpa.free(m.params);
    m.out.value = .{ .ok = try gpa.dupe(u8, "{\"elements\":[]}") };
    m.out.done.set();
    thr.join();
    var buf: [512]u8 = undefined;
    const resp = try readResponse(c, &buf);
    try std.testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 200"));
    try std.testing.expect(std.mem.indexOf(u8, resp, "{\"elements\":[]}") != null);
}

test "the running app answers MCP JSON-RPC on POST /mcp" {
    const gpa = std.testing.allocator;
    var mb = core.Mailbox.init(gpa);
    var n = try Net.listen(gpa, 0, &mb);
    defer n.server.deinit(io());
    n.port = n.server.socket.address.getPort();
    var buf: [8192]u8 = undefined;
    var req: [512]u8 = undefined;
    const list = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}";
    const list_req = try std.fmt.bufPrint(&req, "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Length: {d}\r\n\r\n{s}", .{ n.port, list.len, list });
    const listed = try testRequest(&n, list_req, &buf);
    try std.testing.expect(std.mem.startsWith(u8, listed, "HTTP/1.1 200"));
    try std.testing.expect(std.mem.indexOf(u8, listed, "add_elements") != null);
    const note = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}";
    const note_req = try std.fmt.bufPrint(&req, "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Length: {d}\r\n\r\n{s}", .{ n.port, note.len, note });
    try std.testing.expect(std.mem.startsWith(u8, try testRequest(&n, note_req, &buf), "HTTP/1.1 202"));
}

test "a JSON-RPC tool call reaches core while the app is up" {
    const gpa = std.heap.smp_allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);
    var st = try store.Store.open(gpa, root);
    defer st.close();
    var mb = core.Mailbox.init(gpa);
    var c = try core.Core.init(gpa, &st);
    defer c.deinit();
    var n = try Net.listen(gpa, 0, &mb);
    defer n.server.deinit(io());
    n.port = n.server.socket.address.getPort();
    const payload = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"get_scene\",\"arguments\":{}}}";
    const req = try std.fmt.allocPrint(gpa, "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Length: {d}\r\n\r\n{s}", .{ n.port, payload.len, payload });
    defer gpa.free(req);
    const addr: netio.IpAddress = .{ .ip4 = .loopback(n.port) };
    const client = try addr.connect(io(), .{ .mode = .stream });
    defer client.close(io());
    try writeAll(client, req);
    const outer = try std.Thread.spawn(.{}, serveOne, .{&n});
    const inner = try std.Thread.spawn(.{}, serveOne, .{&n});
    const ev = mb.wait(2000) orelse return error.Timeout;
    c.handle(ev);
    inner.join();
    outer.join();
    var buf: [1024]u8 = undefined;
    const resp = try readResponse(client, &buf);
    try std.testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 200"));
    try std.testing.expect(std.mem.indexOf(u8, resp, "canvas not ready") != null);
}

/// One request over a real socket: the kernel queues the client side, then the test thread serves it.
fn testRequest(n: *Net, req: []const u8, out: []u8) ![]const u8 {
    const addr: netio.IpAddress = .{ .ip4 = .loopback(n.port) };
    const c = try addr.connect(io(), .{ .mode = .stream });
    defer c.close(io());
    try writeAll(c, req);
    n.handleConn(try n.server.accept(io()));
    return readResponse(c, out);
}

/// The largest buffer a test hands readResponse.
const max_response = 8192;
/// Test responses are a few KiB on loopback; more reads than this means the server is misbehaving.
const max_response_reads = 64;

/// Reads until the server closes the connection, which it does after every response.
fn readResponse(c: netio.Stream, out: []u8) ![]const u8 {
    assert(out.len > 0);
    assert(out.len <= max_response);
    var got: usize = 0;
    var reads: u32 = 0;
    while (reads < max_response_reads) : (reads += 1) {
        if (got == out.len) return error.ResponseTooLarge;
        const k = try readSome(c, out[got..]);
        if (k == 0) return out[0..got];
        got += k;
    }
    return error.ResponseTooManyReads;
}

test "Content-Length accepts plain digits only" {
    try std.testing.expectEqual(@as(?usize, 42), contentLength("POST / HTTP/1.1\r\nContent-Length: 42"));
    try std.testing.expectEqual(@as(?usize, null), contentLength("POST / HTTP/1.1\r\nContent-Length: +42"));
    try std.testing.expectEqual(@as(?usize, null), contentLength("POST / HTTP/1.1\r\nContent-Length: 4_2"));
    try std.testing.expectEqual(@as(?usize, null), contentLength("POST / HTTP/1.1\r\nContent-Length: "));
    try std.testing.expectEqual(@as(?usize, null), contentLength("POST / HTTP/1.1\r\nContent-Length: 99999999999999999999999"));
    try std.testing.expectEqual(@as(?usize, null), contentLength("POST / HTTP/1.1\r\nHost: x"));
}

test "POST /mcp rejects a Content-Length above the body cap before reading the body" {
    const gpa = std.testing.allocator;
    var mb = core.Mailbox.init(gpa);
    var n = try Net.listen(gpa, 0, &mb);
    defer n.server.deinit(io());
    n.port = n.server.socket.address.getPort();
    var buf: [512]u8 = undefined;
    var req: [256]u8 = undefined;
    const big = try std.fmt.bufPrint(&req, "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Length: {d}\r\n\r\n", .{ n.port, max_body + 1 });
    try std.testing.expect(std.mem.startsWith(u8, try testRequest(&n, big, &buf), "HTTP/1.1 413"));
}

test "/logs requires the bearer token and returns both sessions" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);
    applog.init(root);
    var mb = core.Mailbox.init(gpa);
    var n = try Net.listen(gpa, 0, &mb);
    defer n.server.deinit(io());
    n.port = n.server.socket.address.getPort();
    var buf: [4096]u8 = undefined;
    var req: [256]u8 = undefined;

    const host = try std.fmt.bufPrint(&req, "GET /logs HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n", .{n.port});
    try std.testing.expect(std.mem.startsWith(u8, try testRequest(&n, host, &buf), "HTTP/1.1 403"));
    const wrong = try std.fmt.bufPrint(&req, "GET /logs HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nX-Nanodraw: 1\r\nAuthorization: Bearer nope\r\n\r\n", .{n.port});
    try std.testing.expect(std.mem.startsWith(u8, try testRequest(&n, wrong, &buf), "HTTP/1.1 403"));
    const ok = try std.fmt.bufPrint(&req, "GET /logs HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nX-Nanodraw: 1\r\nAuthorization: Bearer {s}\r\n\r\n", .{ n.port, n.token });
    const resp = try testRequest(&n, ok, &buf);
    try std.testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 200"));
    try std.testing.expect(std.mem.indexOf(u8, resp, "===== previous session (app.prev.log) =====\n(none)\n===== current session (app.log) =====\n") != null);
}

test "/xfer needs the token, save is stashed, pick is one-shot" {
    const gpa = std.heap.smp_allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "p.png", .data = "PNGDATA" });
    const file = try std.fs.path.join(gpa, &.{ root, "p.png" });
    defer gpa.free(file);
    var mb = core.Mailbox.init(gpa);
    var n = try Net.listen(gpa, 0, &mb);
    defer n.server.deinit(io());
    n.port = n.server.socket.address.getPort();
    var buf: [1024]u8 = undefined;
    var req: [256]u8 = undefined;
    const anon = try std.fmt.bufPrint(&req, "GET /xfer/pick HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n", .{n.port});
    try std.testing.expect(std.mem.startsWith(u8, try testRequest(&n, anon, &buf), "HTTP/1.1 403"));
    const get = try std.fmt.bufPrint(&req, "GET /xfer/pick HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nX-Nanodraw: 1\r\nAuthorization: Bearer {s}\r\n\r\n", .{ n.port, n.token });
    try std.testing.expect(std.mem.startsWith(u8, try testRequest(&n, get, &buf), "HTTP/1.1 404"));
    _ = try transfer.stashPick(gpa, file);
    const ok = try testRequest(&n, get, &buf);
    try std.testing.expect(std.mem.startsWith(u8, ok, "HTTP/1.1 200"));
    try std.testing.expect(std.mem.endsWith(u8, ok, "PNGDATA"));
    try std.testing.expect(std.mem.startsWith(u8, try testRequest(&n, get, &buf), "HTTP/1.1 404"));
    const put = try std.fmt.bufPrint(&req, "PUT /xfer/save HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nX-Nanodraw: 1\r\nAuthorization: Bearer {s}\r\nContent-Length: 3\r\n\r\nabc", .{ n.port, n.token });
    try std.testing.expect(std.mem.startsWith(u8, try testRequest(&n, put, &buf), "HTTP/1.1 204"));
    const saved = transfer.takeSave().?;
    defer gpa.free(saved);
    try std.testing.expectEqualStrings("abc", saved);
}
