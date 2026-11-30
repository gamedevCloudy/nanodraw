//! The only mutator. Every file-lifecycle and MCP-routing transition lives in `Core.handle` (DESIGN Q2/Q3).
//!
//! Ownership contracts (the dispatcher in main.zig / net.zig / ui.zig must follow these):
//! - `takeEffects()` slice is valid until the next `handle`/`tick` call.
//! - A `view` effect's memory is valid for roughly two further `takeEffects` cycles: `ui.publish` should copy what it keeps.
//! - Event payloads are borrowed for the duration of `handle` (Core dupes what it keeps), EXCEPT `mcp_call.params` and
//!   `rpc_result.bytes`, whose gpa-owned memory transfers to Core. `doc_write.bytes` stays owned by the poster (net).
//! - `deinit()` frees pending calls and completes any MCP slot still waiting, then frees the arenas.
//! - `rpc_params` hands the params (gpa-owned) to net, which frees them. It is one-shot per request.
//! - An MCP slot is completed exactly once. `ok` bytes are gpa-owned by the waiter; `err` is a static string.
const std = @import("std");
const Allocator = std.mem.Allocator;
const protocol = @import("protocol.zig");
const store_mod = @import("store.zig");
const view = @import("view.zig");
const log = std.log.scoped(.core);

pub const DocId = protocol.DocId;
pub const RequestId = protocol.RequestId;
pub const CanvasOp = protocol.CanvasOp;
pub const CanvasReply = protocol.CanvasReply;
pub const CanvasRequest = protocol.CanvasRequest;
pub const McpMethod = protocol.McpMethod;
pub const Path = store_mod.Path;
pub const Doc = store_mod.Doc;
pub const Store = store_mod.Store;

/// `ok` is gpa-owned by whoever waited on the slot. `err` is a static string.
pub const McpOutcome = union(enum) { ok: []u8, err: []const u8 };
pub const Origin = union(enum) { user, quit, mcp: *Slot(McpOutcome) };
const Pending = struct { op: CanvasOp, origin: Origin, params: ?[]u8 = null, result: ?[]u8 = null };
pub const UiError = struct { row: ?Path, msg: []const u8 }; // row = null -> banner
/// One-shot completion flag; std.Thread.ResetEvent is gone in 0.17, so this wraps Io.Event with the process-wide Io.
pub const Done = struct {
    ev: std.Io.Event = .unset,
    pub fn set(d: *Done) void {
        d.ev.set(store_mod.io());
    }
    pub fn wait(d: *Done) void {
        d.ev.waitUncancelable(store_mod.io());
    }
    pub fn isSet(d: *const Done) bool {
        return d.ev.isSet();
    }
};
pub fn Slot(comptime T: type) type {
    return struct { value: T = undefined, done: Done = .{} };
}
pub const DocSource = union(enum) { unknown, blank, file: Path };
pub const WriteOutcome = union(enum) { ok, unknown_doc, failed: []const u8 };
pub const Event = union(enum) {
    new_file,
    open: Path,
    save_as: Path,
    quit, // ui.zig
    canvas_ready,
    canvas_reply: CanvasReply, // ui.zig (bridge)
    doc_read: struct { doc: DocId, out: *Slot(DocSource) }, // net.zig
    doc_write: struct { doc: DocId, bytes: []u8, count: u32, out: *Slot(WriteOutcome) },
    rpc_params: struct { req: RequestId, out: *Slot(?[]u8) },
    rpc_result: struct { req: RequestId, bytes: []u8, out: *Slot(bool) },
    mcp_call: struct { method: McpMethod, params: []u8, out: *Slot(McpOutcome) },
};
pub const Effect = union(enum) {
    canvas: CanvasRequest,
    view: view.ViewModel,
    exit,
};

const max_pending = 64;
const quit_grace_ms = 2_000;

pub const Core = struct {
    gpa: Allocator,
    store: *Store,
    arena: std.heap.ArenaAllocator, // paths and error strings; docs are never pruned
    view_arenas: [2]std.heap.ArenaAllocator, // alternate per takeEffects so a vm outlives its batch by one cycle
    vi: u1 = 0,
    taken: bool = false,
    docs: std.AutoHashMapUnmanaged(DocId, Doc) = .empty,
    active: DocId = 0,
    pending: std.AutoArrayHashMapUnmanaged(RequestId, Pending) = .empty,
    canvas_ready: bool = false,
    err: ?UiError = null,
    quit_at: ?i64 = null,
    next_id: u32 = 1,
    effects: std.ArrayList(Effect) = .empty,

    pub fn init(gpa: Allocator, store: *Store) !Core {
        var self = Core{
            .gpa = gpa,
            .store = store,
            .arena = std.heap.ArenaAllocator.init(gpa),
            .view_arenas = .{ std.heap.ArenaAllocator.init(gpa), std.heap.ArenaAllocator.init(gpa) },
        };
        self.active = try self.issue(.{ .path = null, .row = null });
        return self;
    }

    /// Frees everything Core owns, including pending calls. The owner of `store` closes it.
    pub fn deinit(self: *Core) void {
        for (self.pending.values()) |p| self.freePending(p);
        self.pending.deinit(self.gpa);
        self.effects.deinit(self.gpa);
        self.docs.deinit(self.gpa);
        self.arena.deinit();
        for (&self.view_arenas) |*a| a.deinit();
    }

    pub fn handle(self: *Core, ev: Event) void {
        self.begin();
        self.handleInner(ev) catch |e| log.err("handle failed: {s}", .{@errorName(e)}); // shortcut: OOM may leak an event's payload
    }

    pub fn tick(self: *Core, now_ms: i64) void {
        self.begin();
        if (self.quit_at) |q| if (now_ms >= q) {
            log.warn("quit: flush did not finish in time", .{});
            self.quit_at = null;
            self.push(.exit);
        };
    }

    pub fn takeEffects(self: *Core) []Effect {
        if (self.taken) return &.{}; // already handed out: a second take must not re-deliver (double free of frames)
        self.taken = true;
        const out = self.effects.items;
        self.vi ^= 1; // next batch's views go to the arena that held the batch before this one
        _ = self.view_arenas[self.vi].reset(.retain_capacity);
        return out;
    }

    // ---- internals ----

    fn begin(self: *Core) void {
        if (self.taken) {
            self.effects.clearRetainingCapacity();
            self.taken = false;
        }
    }

    fn push(self: *Core, e: Effect) void {
        self.effects.append(self.gpa, e) catch log.err("effect dropped: out of memory", .{});
    }

    fn nowMs() i64 {
        return std.Io.Clock.real.now(store_mod.io()).toMilliseconds();
    }

    fn issue(self: *Core, doc: Doc) !DocId {
        const id = self.next_id;
        try self.docs.put(self.gpa, id, doc);
        self.next_id += 1;
        return id;
    }

    fn submit(self: *Core, op: CanvasOp, origin: Origin, params: ?[]u8) error{ Busy, OutOfMemory }!RequestId {
        if (self.pending.count() >= max_pending) return error.Busy;
        const rid = self.next_id;
        try self.pending.put(self.gpa, rid, .{ .op = op, .origin = origin, .params = params });
        errdefer _ = self.pending.swapRemove(rid);
        try self.effects.append(self.gpa, .{ .canvas = .{ .request_id = rid, .op = op } });
        self.next_id += 1;
        return rid;
    }

    /// Every error the sidebar shows passes through here, so it is logged here.
    fn setErr(self: *Core, row: ?Path, msg: []const u8) !void {
        if (row) |p| log.warn("row error {s}: {s}", .{ p, msg }) else log.warn("banner: {s}", .{msg});
        const a = self.arena.allocator();
        self.err = .{ .row = if (row) |r| try a.dupe(u8, r) else null, .msg = try a.dupe(u8, msg) };
    }

    fn submitFailed(self: *Core, e: anyerror) void {
        self.setErr(null, if (e == error.Busy) "busy" else "out of memory") catch {};
        self.publish() catch {};
    }

    fn publish(self: *Core) !void {
        const a = self.view_arenas[self.vi].allocator();
        const rows = try self.store.list(a);
        const active = self.docs.get(self.active) orelse Doc{ .path = null, .row = null };
        const vm = try view.build(a, rows, active, self.err, self.canvas_ready, std.Io.Clock.real.now(store_mod.io()).toSeconds());
        try self.effects.append(self.gpa, .{ .view = vm });
    }

    fn freePending(self: *Core, p: Pending) void {
        if (p.origin == .mcp) {
            const slot = p.origin.mcp;
            if (!slot.done.isSet()) {
                slot.value = .{ .err = "shut down" };
                slot.done.set();
            }
        }
        if (p.params) |x| self.gpa.free(x);
        if (p.result) |x| self.gpa.free(x);
    }

    fn finish(self: *Core, slot: *Slot(McpOutcome), outcome: McpOutcome) void {
        if (slot.done.isSet()) {
            if (outcome == .ok) self.gpa.free(outcome.ok);
            return;
        }
        slot.value = outcome;
        slot.done.set();
    }

    /// Deliver a finished (or failed) pending call to whoever asked. Consumes `p`.
    fn route(self: *Core, p: Pending, err: ?[]const u8) !void {
        var pending = p;
        defer self.freePending(pending);
        switch (pending.origin) {
            .quit => {
                if (err) |e| log.warn("quit: flush failed: {s}", .{e}) else log.info("quit: flushed", .{});
                self.push(.exit);
            },
            .user => if (err) |m| try self.setErr(null, m),
            .mcp => |slot| {
                const outcome = self.mcpOutcome(&pending, err);
                switch (outcome) {
                    .err => |e| log.warn("mcp {s}: {s}", .{ @tagName(pending.op), e }),
                    .ok => log.info("mcp {s}: ok", .{@tagName(pending.op)}),
                }
                self.finish(slot, outcome);
            },
        }
    }

    fn mcpOutcome(self: *Core, p: *Pending, err: ?[]const u8) McpOutcome {
        if (err) |e| return .{ .err = e };
        switch (p.op) {
            .apply => return self.takeJson(p),
            .get_scene, .screenshot => {
                const r = p.result orelse return .{ .err = "canvas returned no result" };
                p.result = null;
                return .{ .ok = r };
            },
            .flush => return self.saveJson(p.op.flush),
            else => return .{ .err = "bad op" },
        }
    }

    fn takeJson(self: *Core, p: *Pending) McpOutcome {
        if (p.result) |r| {
            p.result = null;
            return .{ .ok = r };
        }
        const empty = self.gpa.dupe(u8, "{}") catch return .{ .err = "out of memory" };
        return .{ .ok = empty };
    }

    fn saveJson(self: *Core, id: DocId) McpOutcome {
        const path = (self.docs.get(id) orelse Doc{ .path = null, .row = null }).path orelse return .{ .err = "no file path after save" };
        const q = protocol.quote(self.gpa, path) catch return .{ .err = "out of memory" };
        defer self.gpa.free(q);
        const body = std.fmt.allocPrint(self.gpa, "{{\"path\":{s}}}", .{q}) catch return .{ .err = "out of memory" };
        return .{ .ok = body };
    }

    fn failMcp(self: *Core, params: []u8, slot: *Slot(McpOutcome), msg: []const u8) void {
        self.gpa.free(params);
        log.warn("mcp rejected: {s}", .{msg});
        self.finish(slot, .{ .err = msg });
    }

    fn handleInner(self: *Core, ev: Event) !void {
        switch (ev) {
            .new_file => {
                if (!self.canvas_ready) return self.notReady();
                log.info("file new", .{});
                const id = try self.issue(.{ .path = null, .row = null });
                // flush materializes Untitled-N + its row now (FR-F1)
                _ = self.submit(.{ .load = id }, .user, null) catch |e| return self.submitFailed(e);
                _ = self.submit(.{ .flush = id }, .user, null) catch |e| return self.submitFailed(e);
            },
            .open => |p| {
                if (!self.canvas_ready) return self.notReady();
                const cur = self.docs.get(self.active).?;
                if (cur.path != null and std.mem.eql(u8, cur.path.?, p)) { // re-click = touch only
                    try self.store.touch(p, std.Io.Clock.real.now(store_mod.io()).toSeconds());
                    return self.publish();
                }
                log.info("file open: {s}", .{p});
                const path = try self.arena.allocator().dupe(u8, p);
                const id = try self.issue(.{ .path = path, .row = path });
                _ = self.submit(.{ .load = id }, .user, null) catch |e| return self.submitFailed(e);
            },
            .save_as => |p| {
                if (!self.canvas_ready) return self.notReady();
                log.info("file save-as: {s}", .{p});
                const d = self.docs.getPtr(self.active).?;
                d.path = try self.arena.allocator().dupe(u8, p);
                _ = self.submit(.{ .flush = self.active }, .user, null) catch |e| {
                    d.path = d.row;
                    return self.submitFailed(e);
                };
            },
            .quit => {
                log.info("quit: flushing doc {d}", .{self.active});
                self.quit_at = nowMs() + quit_grace_ms;
                if (self.submit(.{ .flush = self.active }, .quit, null)) |_| {} else |_| self.push(.exit);
            },
            .canvas_ready => {
                log.info("canvas ready ({d} calls in flight)", .{self.pending.count()});
                for (self.pending.values()) |p| try self.route(p, "canvas reloaded");
                self.pending.clearRetainingCapacity();
                self.canvas_ready = true;
                self.err = null;
                _ = self.submit(.{ .load = self.active }, .user, null) catch |e| return self.submitFailed(e);
                try self.publish();
            },
            .canvas_reply => |r| {
                const kv = self.pending.fetchSwapRemove(r.request_id) orelse {
                    log.debug("late reply for request {d}", .{r.request_id});
                    return;
                };
                const p = kv.value;
                log.debug("canvas {s} #{d}: {s}", .{ @tagName(p.op), r.request_id, r.err orelse "ok" });
                if (r.err == null) switch (p.op) {
                    .load => |id| {
                        self.active = id;
                        self.err = null;
                        if (self.docs.get(id).?.path) |path| try self.store.touch(path, std.Io.Clock.real.now(store_mod.io()).toSeconds());
                    },
                    else => {},
                };
                try self.route(p, r.err);
                if (r.err) |m| if (p.op == .load) if (self.docs.get(p.op.load).?.path) |path| { // name the file in the banner
                    try self.setErr(null, try std.fmt.allocPrint(self.arena.allocator(), "Couldn't open {s}: {s}", .{ std.fs.path.basename(path), m }));
                };
                try self.publish();
            },
            .doc_read => |r| {
                r.out.value = if (self.docs.get(r.doc)) |d|
                    (if (d.path) |p| DocSource{ .file = p } else DocSource.blank)
                else
                    DocSource.unknown;
                r.out.done.set();
            },
            .doc_write => |w| {
                w.out.value = try self.writeDoc(w.doc, w.bytes, w.count);
                w.out.done.set();
            },
            .rpc_params => |r| {
                r.out.value = null;
                if (self.pending.getPtr(r.req)) |p| {
                    r.out.value = p.params;
                    p.params = null;
                }
                r.out.done.set();
            },
            .rpc_result => |r| {
                if (self.pending.getPtr(r.req)) |p| {
                    if (p.result) |old| self.gpa.free(old);
                    p.result = r.bytes;
                    r.out.value = true;
                } else {
                    self.gpa.free(r.bytes);
                    r.out.value = false;
                }
                r.out.done.set();
            },
            .mcp_call => |m| {
                if (!self.canvas_ready) return self.failMcp(m.params, m.out, "canvas not ready");
                const op: CanvasOp = switch (m.method) {
                    .apply_patch => .apply,
                    .get_scene => .get_scene,
                    .screenshot => .screenshot,
                    .save => .{ .flush = self.active },
                };
                const rid = self.submit(op, .{ .mcp = m.out }, m.params) catch |e| {
                    return self.failMcp(m.params, m.out, if (e == error.Busy) "busy" else "out of memory");
                };
                log.debug("mcp {s} -> canvas #{d}", .{ @tagName(m.method), rid });
            },
        }
    }

    fn notReady(self: *Core) !void {
        try self.setErr(null, "canvas not ready");
        try self.publish();
    }

    fn writeDoc(self: *Core, id: DocId, bytes: []const u8, count: u32) !WriteOutcome {
        const d = self.docs.getPtr(id) orelse {
            log.warn("write for unknown doc {d}", .{id});
            return .unknown_doc;
        };
        const written = self.store.write(d.*, bytes, count, std.Io.Clock.real.now(store_mod.io()).toSeconds()) catch |e| {
            log.err("save {s} failed: {s}", .{ d.path orelse "(new draft)", @errorName(e) });
            d.path = d.row;
            try self.setErr(d.row, @errorName(e));
            try self.publish();
            return .{ .failed = @errorName(e) };
        };
        defer self.gpa.free(written);
        const path = try self.arena.allocator().dupe(u8, written);
        if (d.row != null and std.mem.eql(u8, d.row.?, path)) {
            log.debug("saved {s}: {d} elements, {d} bytes", .{ path, count, bytes.len });
        } else log.info("file saved as {s}", .{path}); // a new draft or a save-as target
        d.path = path;
        d.row = path;
        if (self.err) |e| if (e.row) |r| {
            if (std.mem.eql(u8, r, path)) {
                log.info("save ok again: {s}", .{path});
                self.err = null;
            }
        };
        try self.publish();
        return .ok;
    }
};

pub const Mailbox = struct {
    gpa: Allocator,
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    items: std.ArrayList(Event) = .empty,

    pub fn init(gpa: Allocator) Mailbox {
        return .{ .gpa = gpa };
    }

    pub fn post(self: *Mailbox, ev: Event) void { // any thread, never blocks on core work
        const io = store_mod.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.items.append(self.gpa, ev) catch return log.err("event dropped: out of memory", .{});
        self.cond.signal(io);
    }

    pub fn wait(self: *Mailbox, timeout_ms: u32) ?Event { // core thread
        const io = store_mod.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.items.items.len == 0) {
            self.cond.waitTimeout(io, &self.mutex, .{ .duration = .{ .raw = .fromMilliseconds(timeout_ms), .clock = .awake } }) catch {};
        }
        if (self.items.items.len == 0) return null;
        return self.items.orderedRemove(0);
    }
};

// ---- tests (real Store on a temp dir; std.testing.allocator, so leaks and double frees fail the run) ----

const Fixture = struct {
    tmp: std.testing.TmpDir,
    store: Store,
    core: Core,
    dropped: bool = false,

    fn init(f: *Fixture) !void {
        const gpa = std.testing.allocator;
        std.testing.log_level = .err; // the error paths under test log warnings by design
        f.tmp = std.testing.tmpDir(.{});
        const root = try f.tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
        defer gpa.free(root);
        f.store = try Store.open(gpa, root); // dupes root
        f.core = try Core.init(gpa, &f.store);
    }
    fn deinit(f: *Fixture) void {
        if (!f.dropped) f.core.deinit();
        f.store.close();
        f.tmp.cleanup();
    }
    fn canvasReqs(f: *Fixture) !std.ArrayList(CanvasRequest) {
        var l: std.ArrayList(CanvasRequest) = .empty;
        for (f.core.takeEffects()) |e| if (e == .canvas) try l.append(std.testing.allocator, e.canvas);
        return l;
    }
};

fn mcpCall(gpa: Allocator, c: *Core, json: []const u8, slot: *Slot(McpOutcome)) !void {
    const call = try protocol.parseMcpCall(gpa, json);
    gpa.free(call.ws_id);
    c.handle(.{ .mcp_call = .{ .method = call.method, .params = call.params, .out = slot } });
}

test "core: ready -> new_file -> write -> sidebar row; failed load keeps active" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const c = &f.core;
    const scratch = c.active;

    c.handle(.new_file); // before ready: banner, no canvas call
    var reqs = try f.canvasReqs();
    try std.testing.expectEqual(@as(usize, 0), reqs.items.len);
    reqs.deinit(std.testing.allocator);

    c.handle(.canvas_ready);
    reqs = try f.canvasReqs();
    try std.testing.expectEqual(@as(usize, 1), reqs.items.len);
    try std.testing.expectEqual(scratch, reqs.items[0].op.load);
    c.handle(.{ .canvas_reply = .{ .request_id = reqs.items[0].request_id, .err = null } });
    reqs.deinit(std.testing.allocator);
    try std.testing.expectEqual(scratch, c.active);
    _ = c.takeEffects();

    c.handle(.new_file);
    reqs = try f.canvasReqs();
    defer reqs.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), reqs.items.len);
    const new_id = reqs.items[0].op.load;
    try std.testing.expectEqual(new_id, reqs.items[1].op.flush);
    try std.testing.expect(c.active == scratch); // active only switches on load ok

    c.handle(.{ .canvas_reply = .{ .request_id = reqs.items[0].request_id, .err = null } });
    try std.testing.expectEqual(new_id, c.active);

    var slot = Slot(WriteOutcome){};
    c.handle(.{ .doc_write = .{ .doc = new_id, .bytes = @constCast("{}"), .count = 0, .out = &slot } });
    try std.testing.expect(slot.done.isSet());
    try std.testing.expect(slot.value == .ok);
    var bad = Slot(WriteOutcome){};
    c.handle(.{ .doc_write = .{ .doc = 9999, .bytes = @constCast("{}"), .count = 0, .out = &bad } });
    try std.testing.expect(bad.value == .unknown_doc);

    c.handle(.{ .canvas_reply = .{ .request_id = reqs.items[1].request_id, .err = null } });
    var saw_row = false;
    for (c.takeEffects()) |e| if (e == .view and e.view.sections.len == 1) {
        saw_row = e.view.sections[0].rows.len == 1 and e.view.sections[0].rows[0].active;
    };
    try std.testing.expect(saw_row);

    // failed load: active unchanged, banner shown
    c.handle(.{ .open = "/nope/x.excalidraw" });
    var r2 = try f.canvasReqs();
    defer r2.deinit(std.testing.allocator);
    const before = c.active;
    c.handle(.{ .canvas_reply = .{ .request_id = r2.items[0].request_id, .err = "bad file" } });
    try std.testing.expectEqual(before, c.active);
    try std.testing.expectEqualStrings("Couldn't open x.excalidraw: bad file", c.err.?.msg);
    // a second reply for the same request is consumed once and ignored
    c.handle(.{ .canvas_reply = .{ .request_id = r2.items[0].request_id, .err = null } });
    try std.testing.expectEqual(before, c.active);
}

test "core: mcp slot completes on not-ready, result, warnings, save, and busy" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const c = &f.core;
    const gpa = std.testing.allocator;

    var early = Slot(McpOutcome){};
    try mcpCall(gpa, c, "{\"id\":\"a\",\"method\":\"canvas.getScene\"}", &early);
    try std.testing.expectEqualStrings("canvas not ready", early.value.err);

    c.handle(.canvas_ready);
    var reqs0 = try f.canvasReqs();
    c.handle(.{ .canvas_reply = .{ .request_id = reqs0.items[0].request_id, .err = null } });
    reqs0.deinit(gpa);
    _ = c.takeEffects();

    var got = Slot(McpOutcome){};
    try mcpCall(gpa, c, "{\"id\":\"b\",\"method\":\"canvas.getScene\"}", &got);
    var reqs = try f.canvasReqs();
    defer reqs.deinit(gpa);
    const rid = reqs.items[0].request_id;
    try std.testing.expect(reqs.items[0].op == .get_scene);
    var s = Slot(bool){};
    c.handle(.{ .rpc_result = .{ .req = rid, .bytes = try gpa.dupe(u8, "{\"elements\":[]}"), .out = &s } });
    try std.testing.expect(s.value);
    c.handle(.{ .canvas_reply = .{ .request_id = rid, .err = null } });
    try std.testing.expectEqualStrings("{\"elements\":[]}", got.value.ok);
    gpa.free(got.value.ok);

    var warned = Slot(McpOutcome){};
    try mcpCall(gpa, c, "{\"id\":\"w\",\"method\":\"canvas.applyPatch\",\"params\":{}}", &warned);
    var rw = try f.canvasReqs();
    defer rw.deinit(gpa);
    try std.testing.expect(rw.items[0].op == .apply);
    var sw = Slot(bool){};
    c.handle(.{ .rpc_result = .{ .req = rw.items[0].request_id, .bytes = try gpa.dupe(u8, "{\"warnings\":[\"w\"]}"), .out = &sw } });
    c.handle(.{ .canvas_reply = .{ .request_id = rw.items[0].request_id, .err = null } });
    try std.testing.expectEqualStrings("{\"warnings\":[\"w\"]}", warned.value.ok);
    gpa.free(warned.value.ok);

    var saved = Slot(McpOutcome){};
    try mcpCall(gpa, c, "{\"id\":\"c\",\"method\":\"file.save\"}", &saved);
    var r3 = try f.canvasReqs();
    defer r3.deinit(gpa);
    try std.testing.expectEqual(c.active, r3.items[0].op.flush);
    var w = Slot(WriteOutcome){};
    c.handle(.{ .doc_write = .{ .doc = c.active, .bytes = @constCast("{}"), .count = 0, .out = &w } });
    c.handle(.{ .canvas_reply = .{ .request_id = r3.items[0].request_id, .err = null } });
    try std.testing.expect(std.mem.indexOf(u8, saved.value.ok, "Untitled-1.excalidraw") != null);
    gpa.free(saved.value.ok);

    var slots: [64]Slot(McpOutcome) = undefined;
    for (&slots) |*slot| {
        slot.* = .{};
        try mcpCall(gpa, c, "{\"id\":\"z\",\"method\":\"canvas.getScene\"}", slot);
        try std.testing.expect(!slot.done.isSet());
    }
    var busy = Slot(McpOutcome){};
    try mcpCall(gpa, c, "{\"id\":\"z\",\"method\":\"canvas.getScene\"}", &busy);
    try std.testing.expectEqualStrings("busy", busy.value.err);
}

test "core: pending mcp call completes on reload and on deinit" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const c = &f.core;
    const gpa = std.testing.allocator;
    c.handle(.canvas_ready);
    _ = c.takeEffects();
    var shot = Slot(McpOutcome){};
    try mcpCall(gpa, c, "{\"id\":\"p\",\"method\":\"canvas.screenshot\"}", &shot);
    _ = c.takeEffects();
    c.handle(.canvas_ready);
    try std.testing.expectEqualStrings("canvas reloaded", shot.value.err);
    var left = Slot(McpOutcome){};
    try mcpCall(gpa, c, "{\"id\":\"q\",\"method\":\"canvas.getScene\"}", &left);
    c.deinit();
    f.dropped = true;
    try std.testing.expectEqualStrings("shut down", left.value.err);
}

test "mailbox: post/wait order, timeout" {
    var mb = Mailbox.init(std.testing.allocator);
    defer mb.items.deinit(std.testing.allocator);
    try std.testing.expect(mb.wait(1) == null);
    mb.post(.new_file);
    mb.post(.quit);
    try std.testing.expect(mb.wait(1).? == .new_file);
    try std.testing.expect(mb.wait(1).? == .quit);
}

test "core: tick fires the quit deadline" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const c = &f.core;
    c.handle(.quit); // canvas not ready is fine: flush is still submitted
    _ = c.takeEffects();
    c.tick(Core.nowMs() + 3_000);
    var exited = false;
    for (c.takeEffects()) |e| if (e == .exit) {
        exited = true;
    };
    try std.testing.expect(exited);
}
