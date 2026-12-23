//! The only mutator. Every file-lifecycle and MCP-routing transition lives in `Core.handle`
//! (DESIGN Q2/Q3).
//!
//! Ownership contracts (the dispatcher in main.zig / net.zig / ui.zig must follow these):
//! - `takeEffects()` slice is valid until the next `handle`/`tick` call.
//! - A `view` effect's memory is valid for roughly two further `takeEffects` cycles: `ui.publish`
//!   should copy what it keeps.
//! - Event payloads are borrowed for the duration of `handle` (Core dupes what it keeps), EXCEPT
//!   `mcp_call.params` and `rpc_result.bytes`, whose gpa-owned memory transfers to Core.
//!   `doc_write.bytes` stays owned by the poster (net).
//! - `deinit()` frees pending calls and completes any MCP slot still waiting, then frees the
//!   arenas.
//! - `rpc_params` hands the params (gpa-owned) to net, which frees them. It is one-shot per
//!   request.
//! - An MCP slot is completed exactly once. `ok` bytes are gpa-owned by the waiter; `err` is a
//!   static string.
const std = @import("std");
const assert = std.debug.assert;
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
const Pending = struct {
    op: CanvasOp,
    origin: Origin,
    params: ?[]u8 = null,
    result: ?[]u8 = null,
};
/// A null `row` puts the message in the banner instead of beside a sidebar row.
pub const UiError = struct { row: ?Path, msg: []const u8 };
/// One-shot completion flag. std.Thread.ResetEvent is gone in 0.17, so this wraps Io.Event with
/// the process-wide Io.
pub const Done = struct {
    ev: std.Io.Event = .unset,
    pub fn set(d: *Done) void {
        // The waiter may return as soon as the flag is set, so a second set touches a dead slot.
        assert(!d.ev.isSet());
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
pub const OpenVia = enum { sidebar, picker, finder, mcp };
pub const Event = union(enum) {
    // Posted by ui.zig from the menus, the sidebar, and window close.
    new_file,
    open: struct { path: Path, via: OpenVia },
    save_as: Path,
    rename: struct { path: Path, name: []const u8 },
    trash: Path,
    quit,
    // Posted by the ui.zig bridge when the canvas page calls back.
    canvas_ready,
    canvas_reply: CanvasReply,
    // Posted by net.zig, which blocks on `out` until Core sets it.
    doc_read: struct { doc: DocId, out: *Slot(DocSource) },
    doc_write: struct { doc: DocId, bytes: []u8, count: u32, out: *Slot(WriteOutcome) },
    rpc_params: struct { req: RequestId, out: *Slot(?[]u8) },
    rpc_result: struct { req: RequestId, bytes: []u8, out: *Slot(bool) },
    mcp_call: struct { method: McpMethod, params: []u8, out: *Slot(McpOutcome) },
};
pub const Effect = union(enum) {
    canvas: CanvasRequest,
    view: view.ViewModel,
    // The last save failed while quitting: ask before the edits are gone. The answer is `.quit` again or an exit.
    quit_unsaved,
    exit,
};

const max_pending = 64;
const quit_grace_ms = 2_000;

pub const Core = struct {
    gpa: Allocator,
    store: *Store,
    // Paths and error strings live here. Docs are never pruned, so neither is this arena.
    arena: std.heap.ArenaAllocator,
    // Views alternate arenas per takeEffects, so a view outlives its batch by one cycle.
    view_arenas: [2]std.heap.ArenaAllocator,
    vi: u1 = 0,
    taken: bool = false,
    docs: std.AutoHashMapUnmanaged(DocId, Doc) = .empty,
    active: DocId = 0,
    pending: std.AutoArrayHashMapUnmanaged(RequestId, Pending) = .empty,
    canvas_ready: bool = false,
    // A file Finder launched the app with, held until the canvas can load it. Lives in `arena`.
    launch_path: ?Path = null,
    // The open file, to be trashed once blank doc `id` has replaced it: autosave would bring it back otherwise.
    trash_next: ?struct { id: DocId, path: Path } = null,
    // main.zig sets this to the system Trash; core itself never touches NanoUI.
    trashFile: *const fn (path: []const u8) bool = noTrash,
    err: ?UiError = null,
    quit_at: ?i64 = null,
    save_failed: bool = false, // the newest write did not reach the disk
    next_id: u32 = 1,
    effects: std.ArrayList(Effect) = .empty,

    pub fn init(gpa: Allocator, store: *Store) !Core {
        var self = Core{
            .gpa = gpa,
            .store = store,
            .arena = std.heap.ArenaAllocator.init(gpa),
            .view_arenas = .{
                std.heap.ArenaAllocator.init(gpa),
                std.heap.ArenaAllocator.init(gpa),
            },
        };
        self.active = try self.issue(.{ .path = null, .row = null });
        self.assertInvariants();
        return self;
    }

    /// Frees everything Core owns, including pending calls. The owner of `store` closes it.
    pub fn deinit(self: *Core) void {
        assert(self.pending.count() <= max_pending);
        for (self.pending.values()) |p| {
            if (p.origin == .mcp) finish(p.origin.mcp, .{ .err = "shut down" });
            self.freePending(p);
        }
        self.pending.deinit(self.gpa);
        self.effects.deinit(self.gpa);
        self.docs.deinit(self.gpa);
        self.arena.deinit();
        for (&self.view_arenas) |*a| a.deinit();
    }

    pub fn handle(self: *Core, ev: Event) void {
        self.assertInvariants();
        defer self.assertInvariants();
        self.begin();
        // shortcut: OOM may leak an event's payload.
        self.handleInner(ev) catch |e| {
            log.err("handle failed: {s}", .{@errorName(e)});
            const what = switch (ev) {
                .new_file => "create a new file",
                .open => "open that file",
                .save_as => "save that file",
                else => return,
            };
            // Out of memory may fail this too; the log line above is then all there is.
            const msg = std.fmt.allocPrint(self.arena.allocator(), "Couldn't {s}. Try again, and if it keeps failing, restart Nanodraw.", .{what}) catch return;
            self.setErr(null, msg) catch return;
            self.publish() catch {};
        };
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
        // A second take must not re-deliver the batch, or the dispatcher frees its frames twice.
        if (self.taken) return &.{};
        self.taken = true;
        const out = self.effects.items;
        // The next batch's views go to the arena that held the batch before this one.
        self.vi ^= 1;
        _ = self.view_arenas[self.vi].reset(.retain_capacity);
        return out;
    }

    // Everything below is internal to Core and runs on the core thread.

    /// Ids come from one counter and docs are never pruned, so these hold between any two events.
    fn assertInvariants(self: *const Core) void {
        assert(self.docs.contains(self.active));
        assert(self.docs.count() < self.next_id);
        assert(self.pending.count() <= max_pending);
    }

    fn begin(self: *Core) void {
        if (self.taken) {
            self.effects.clearRetainingCapacity();
            self.taken = false;
        }
    }

    fn push(self: *Core, e: Effect) void {
        // The dispatcher may still hold the taken slice, and an append could move it.
        assert(!self.taken);
        self.effects.append(self.gpa, e) catch log.err("effect dropped: out of memory", .{});
    }

    fn nowMs() i64 {
        return std.Io.Clock.real.now(store_mod.io()).toMilliseconds();
    }

    fn nowSeconds() i64 {
        return std.Io.Clock.real.now(store_mod.io()).toSeconds();
    }

    fn issue(self: *Core, doc: Doc) !DocId {
        if (doc.row != null) assert(doc.path != null);
        const id = self.next_id;
        // Ids are never reused within a process, so the map must not hold this one yet.
        try self.docs.putNoClobber(self.gpa, id, doc);
        self.next_id += 1;
        return id;
    }

    fn submit(
        self: *Core,
        op: CanvasOp,
        origin: Origin,
        params: ?[]u8,
    ) error{ Busy, OutOfMemory }!RequestId {
        assert(!self.taken);
        if (origin == .quit) assert(op == .flush);
        if (params != null) assert(origin == .mcp);
        switch (op) {
            .load, .flush => |id| assert(self.docs.contains(id)),
            .apply, .get_scene, .screenshot => {},
        }
        if (self.pending.count() >= max_pending) return error.Busy;
        const rid = self.next_id;
        const entry: Pending = .{ .op = op, .origin = origin, .params = params };
        try self.pending.putNoClobber(self.gpa, rid, entry);
        errdefer _ = self.pending.swapRemove(rid);
        try self.effects.append(self.gpa, .{ .canvas = .{ .request_id = rid, .op = op } });
        self.next_id += 1;
        assert(self.pending.count() <= max_pending);
        return rid;
    }

    /// Every error the sidebar shows passes through here, so it is logged here.
    fn setErr(self: *Core, row: ?Path, msg: []const u8) !void {
        if (row) |p| {
            log.warn("row error {s}: {s}", .{ p, msg });
        } else {
            log.warn("banner: {s}", .{msg});
        }
        const a = self.arena.allocator();
        self.err = .{ .row = if (row) |r| try a.dupe(u8, r) else null, .msg = try a.dupe(u8, msg) };
    }

    fn submitFailed(self: *Core, e: anyerror) void {
        self.setErr(null, if (e == error.Busy) "Still busy. Try again in a moment." else "Not enough memory to do that.") catch {};
        self.publish() catch {};
    }

    fn publish(self: *Core) !void {
        assert(!self.taken);
        const a = self.view_arenas[self.vi].allocator();
        const active = self.docs.get(self.active).?;
        var err = self.err;
        const rows = self.store.list(a) catch |e| blk: {
            // An unreadable history must not freeze the sidebar: show no rows and say so.
            log.err("history list failed: {s}", .{@errorName(e)});
            if (err == null) err = .{ .row = null, .msg = "Couldn't read the file history. Your drawings are safe." };
            break :blk &[_]store_mod.FileRecord{};
        };
        const vm = try view.build(a, rows, active, err, self.canvas_ready, nowSeconds());
        try self.effects.append(self.gpa, .{ .view = vm });
    }

    /// Frees only the buffers Core holds. A completed slot may already be gone with its waiter.
    fn freePending(self: *Core, p: Pending) void {
        if (p.params) |x| self.gpa.free(x);
        if (p.result) |x| self.gpa.free(x);
    }

    fn finish(slot: *Slot(McpOutcome), outcome: McpOutcome) void {
        slot.value = outcome;
        slot.done.set();
    }

    /// Deliver a finished (or failed) pending call to whoever asked. Consumes `p`.
    fn route(self: *Core, p: Pending, err: ?[]const u8) !void {
        if (p.origin == .quit) assert(p.op == .flush);
        if (p.params != null) assert(p.origin == .mcp);
        var pending = p;
        defer self.freePending(pending);
        switch (pending.origin) {
            .quit => {
                if (err) |e| {
                    log.warn("quit: flush failed: {s}", .{e});
                    if (self.save_failed) {
                        self.quit_at = null; // the user decides now, not the clock
                        return self.push(.quit_unsaved);
                    }
                } else {
                    log.info("quit: flushed", .{});
                }
                self.push(.exit);
            },
            // canvasReply words the banner, since only it knows which file failed.
            .user => if (err) |m| log.warn("canvas call failed: {s}", .{m}),
            .mcp => |slot| {
                const outcome = self.mcpOutcome(&pending, err);
                switch (outcome) {
                    .err => |e| log.warn("mcp {s}: {s}", .{ @tagName(pending.op), e }),
                    .ok => log.info("mcp {s}: ok", .{@tagName(pending.op)}),
                }
                finish(slot, outcome);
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
            .load => |id| return self.saveJson(id),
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
        const path = self.docs.get(id).?.path orelse return .{ .err = "no file path after save" };
        const q = protocol.quote(self.gpa, path) catch return .{ .err = "out of memory" };
        defer self.gpa.free(q);
        const body = std.fmt.allocPrint(self.gpa, "{{\"path\":{s}}}", .{q}) catch
            return .{ .err = "out of memory" };
        return .{ .ok = body };
    }

    fn failMcp(self: *Core, params: []u8, slot: *Slot(McpOutcome), msg: []const u8) void {
        self.gpa.free(params);
        log.warn("mcp rejected: {s}", .{msg});
        finish(slot, .{ .err = msg });
    }

    fn handleInner(self: *Core, ev: Event) !void {
        switch (ev) {
            .new_file => {
                if (!self.canvas_ready) return self.notReady();
                try self.newFile();
            },
            .open => |o| {
                if (!self.canvas_ready and o.via == .finder) {
                    self.launch_path = try self.arena.allocator().dupe(u8, o.path);
                    return;
                }
                if (!self.canvas_ready) return self.notReady();
                try self.openFile(o.path, o.via);
            },
            .save_as => |p| {
                if (!self.canvas_ready) return self.notReady();
                try self.saveAs(p);
            },
            .rename => |r| self.renameTo(r.path, r.name) catch |e| self.renameFailed(r.path, e),
            .trash => |p| try self.trash(p),
            .quit => self.quit(),
            .canvas_ready => try self.canvasReady(),
            .canvas_reply => |r| {
                const kv = self.pending.fetchSwapRemove(r.request_id) orelse {
                    log.debug("late reply for request {d}", .{r.request_id});
                    return;
                };
                try self.canvasReply(r, kv.value);
            },
            .doc_read => |r| {
                r.out.value = self.docSource(r.doc);
                r.out.done.set();
            },
            .doc_write => |w| {
                w.out.value = try self.writeDoc(w.doc, w.bytes, w.count);
                w.out.done.set();
            },
            .rpc_params => |r| {
                r.out.value = self.takeParams(r.req);
                r.out.done.set();
            },
            .rpc_result => |r| {
                r.out.value = self.keepResult(r.req, r.bytes);
                r.out.done.set();
            },
            .mcp_call => |m| {
                if (!self.canvas_ready) return self.failMcp(m.params, m.out, "canvas not ready");
                if (m.method == .file_open or m.method == .file_create) return self.openFromMcp(m);
                self.submitMcp(m);
            },
        }
    }

    fn newFile(self: *Core) !void {
        log.info("file new", .{});
        const id = try self.issue(.{ .path = null, .row = null });
        // The flush materializes Untitled-N and its row now, not on the first edit (FR-F1).
        _ = self.submit(.{ .load = id }, .user, null) catch |e| return self.submitFailed(e);
        _ = self.submit(.{ .flush = id }, .user, null) catch |e| return self.submitFailed(e);
    }

    fn openFile(self: *Core, path: Path, via: OpenVia) !void {
        const cur = self.docs.get(self.active).?;
        // The file is already loaded, so a re-click only refreshes its place in the history.
        if (cur.path != null and std.mem.eql(u8, cur.path.?, path)) {
            try self.store.touch(path, nowSeconds());
            return self.publish();
        }
        log.info("file open ({s}): {s}", .{ @tagName(via), path });
        const kept = try self.arena.allocator().dupe(u8, path);
        const id = try self.issue(.{ .path = kept, .row = kept });
        _ = self.submit(.{ .load = id }, .user, null) catch |e| return self.submitFailed(e);
    }

    fn saveAs(self: *Core, path: Path) !void {
        log.info("file save-as: {s}", .{path});
        const d = self.docs.getPtr(self.active).?;
        d.path = try self.arena.allocator().dupe(u8, path);
        _ = self.submit(.{ .flush = self.active }, .user, null) catch |e| {
            d.path = d.row;
            return self.submitFailed(e);
        };
    }

    fn trash(self: *Core, path: Path) !void {
        const cur = self.docs.get(self.active).?;
        if (cur.path == null or !std.mem.eql(u8, cur.path.?, path)) {
            try self.trashNow(path);
            return self.publish();
        }
        if (!self.canvas_ready) return self.notReady();
        const kept = try self.arena.allocator().dupe(u8, path);
        const id = try self.issue(.{ .path = null, .row = null });
        _ = self.submit(.{ .load = id }, .user, null) catch |e| return self.submitFailed(e);
        self.trash_next = .{ .id = id, .path = kept };
    }

    fn trashNow(self: *Core, path: Path) !void {
        // A file that is already gone only needs its row removed.
        if (!self.trashFile(path) and store_mod.exists(path)) {
            return self.bannerFor("delete", std.fs.path.basename(path), "macOS didn't move it to the Trash. Check that you can write to its folder.");
        }
        self.err = null;
        log.info("file trashed: {s}", .{path});
        try self.store.forget(path);
    }

    fn noTrash(_: []const u8) bool {
        return false;
    }

    fn renameFailed(self: *Core, from: []const u8, e: anyerror) void {
        log.warn("rename {s} failed: {s}", .{ from, @errorName(e) });
        const why: []const u8 = switch (e) {
            error.BadName => "use a file name, not a path.",
            error.PathAlreadyExists => "a file with that name already exists.",
            error.FileNotFound => "it was moved or deleted.",
            else => "something went wrong.",
        };
        var buf: [std.fs.max_path_bytes + 64]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "Couldn't rename {s}: {s}", .{ std.fs.path.basename(from), why }) catch "Couldn't rename the file.";
        self.setErr(null, msg) catch {};
        self.publish() catch {};
    }

    fn quit(self: *Core) void {
        log.info("quit: flushing doc {d}", .{self.active});
        self.quit_at = nowMs() + quit_grace_ms;
        if (self.submit(.{ .flush = self.active }, .quit, null)) |_| {} else |_| self.push(.exit);
    }

    fn canvasReady(self: *Core) !void {
        log.info("canvas ready ({d} calls in flight)", .{self.pending.count()});
        if (self.docs.get(self.active).?.path) |p| log.info("file open (startup): {s}", .{p});
        // Calls in flight died with the old page, so each waiter hears that before the reload.
        assert(self.pending.count() <= max_pending);
        for (self.pending.values()) |p| try self.route(p, "canvas reloaded");
        self.pending.clearRetainingCapacity();
        self.canvas_ready = true;
        self.err = null;
        const load: CanvasOp = .{ .load = self.active };
        _ = self.submit(load, .user, null) catch |e| return self.submitFailed(e);
        if (self.launch_path) |p| {
            self.launch_path = null;
            try self.openFile(p, .finder);
        }
        try self.publish();
    }

    /// Consumes `p`, which the caller has already removed from `pending`.
    fn canvasReply(self: *Core, r: CanvasReply, p: Pending) !void {
        log.debug("canvas {s} #{d}: {s}", .{ @tagName(p.op), r.request_id, r.err orelse "ok" });
        if (r.err == null) switch (p.op) {
            .load => |id| {
                self.active = id;
                self.err = null;
                if (self.docs.get(id).?.path) |path| try self.store.touch(path, nowSeconds());
            },
            else => {},
        };
        if (self.trash_next) |t| if (p.op == .load and p.op.load == t.id) {
            self.trash_next = null;
            if (r.err == null) try self.trashNow(t.path); // else the open file could not be saved, so it stays
        };
        try self.route(p, r.err);
        // The canvas error does not say which file failed, so the banner names it.
        if (r.err) |m| switch (p.op) {
            .load => |id| {
                const path = self.docs.get(id).?.path;
                const name = if (path) |x| std.fs.path.basename(x) else "a new file";
                try self.bannerFor("open", name, m);
            },
            .flush => |id| if (p.origin == .user) {
                // writeDoc already reported a failed write and put the path back, so a leftover
                // save-as path means the canvas never wrote.
                const d = self.docs.getPtr(id).?;
                if (d.path) |path| if (d.row == null or !std.mem.eql(u8, d.row.?, path)) {
                    d.path = d.row;
                    try self.bannerFor("save", std.fs.path.basename(path), m);
                };
            },
            else => {},
        };
        try self.publish();
    }

    fn bannerFor(self: *Core, verb: []const u8, name: []const u8, why: []const u8) !void {
        const a = self.arena.allocator();
        try self.setErr(null, try std.fmt.allocPrint(a, "Couldn't {s} {s}: {s}", .{ verb, name, why }));
    }

    fn docSource(self: *Core, id: DocId) DocSource {
        const d = self.docs.get(id) orelse return .unknown;
        return if (d.path) |p| .{ .file = p } else .blank;
    }

    /// Net frees the params it takes, so a second fetch for the same request gets none.
    fn takeParams(self: *Core, rid: RequestId) ?[]u8 {
        const p = self.pending.getPtr(rid) orelse return null;
        const params = p.params;
        p.params = null;
        return params;
    }

    /// Takes ownership of `bytes` either way. Returns false when no call is waiting for them.
    fn keepResult(self: *Core, rid: RequestId, bytes: []u8) bool {
        const p = self.pending.getPtr(rid) orelse {
            self.gpa.free(bytes);
            return false;
        };
        if (p.result) |old| self.gpa.free(old);
        p.result = bytes;
        return true;
    }

    fn submitMcp(self: *Core, m: @FieldType(Event, "mcp_call")) void {
        const op: CanvasOp = switch (m.method) {
            .apply_patch => .apply,
            .get_scene => .get_scene,
            .screenshot => .screenshot,
            .save => .{ .flush = self.active },
            .file_open, .file_create => unreachable,
        };
        const rid = self.submit(op, .{ .mcp = m.out }, m.params) catch |e| {
            return self.failMcp(m.params, m.out, if (e == error.Busy) "busy" else "out of memory");
        };
        log.debug("mcp {s} -> canvas #{d}", .{ @tagName(m.method), rid });
    }

    fn openFromMcp(self: *Core, m: @FieldType(Event, "mcp_call")) void {
        const create = m.method == .file_create;
        const path = self.pathOf(m.params, create) catch |e| {
            const msg: []const u8 = switch (e) {
                error.NotAbsolute => "path must be absolute",
                error.BadExt => if (create)
                    "path must end in .excalidraw"
                else
                    "path must be .excalidraw, .excalidraw.md, or .json",
                error.BadPath => "path required",
                error.OutOfMemory => "out of memory",
            };
            return self.failMcp(m.params, m.out, msg);
        };
        self.gpa.free(m.params);
        if (create) store_mod.createNew(path) catch |e| {
            const msg: []const u8 = if (e == error.PathAlreadyExists)
                "file exists"
            else
                "could not create file";
            log.warn("mcp rejected: {s}", .{msg});
            return finish(m.out, .{ .err = msg });
        };
        const id = self.issue(.{ .path = path, .row = path }) catch {
            return finish(m.out, .{ .err = "out of memory" });
        };
        log.info("file open (mcp): {s}", .{path});
        _ = self.submit(.{ .load = id }, .{ .mcp = m.out }, null) catch |e| {
            return finish(m.out, .{ .err = if (e == error.Busy) "busy" else "out of memory" });
        };
    }

    const PathErr = error{ BadPath, NotAbsolute, BadExt, OutOfMemory };

    fn pathOf(self: *Core, params: []const u8, create: bool) PathErr![]u8 {
        const parsed = std.json.parseFromSlice(std.json.Value, self.gpa, params, .{}) catch
            return error.BadPath;
        defer parsed.deinit();
        if (parsed.value != .object) return error.BadPath;
        const p = parsed.value.object.get("path") orelse return error.BadPath;
        if (p != .string) return error.BadPath;
        if (p.string.len == 0) return error.BadPath;
        if (std.mem.indexOfScalar(u8, p.string, 0) != null) return error.BadPath;
        if (!std.fs.path.isAbsolute(p.string)) return error.NotAbsolute;
        const ok = if (create)
            std.mem.endsWith(u8, p.string, ".excalidraw")
        else
            std.mem.endsWith(u8, p.string, ".excalidraw.md") or
                std.mem.endsWith(u8, p.string, ".excalidraw") or
                std.mem.endsWith(u8, p.string, ".json");
        if (!ok) return error.BadExt;
        return self.arena.allocator().dupe(u8, p.string);
    }

    fn renameTo(self: *Core, from: []const u8, name: []const u8) !void {
        try store_mod.sameDirName(from, name);
        const dir = std.fs.path.dirname(from) orelse return error.BadName;
        const dest = try std.fmt.allocPrint(self.gpa, "{s}/{s}", .{ dir, name });
        defer self.gpa.free(dest);
        if (std.mem.eql(u8, from, dest)) return;
        try self.store.repath(from, dest);
        const kept = try self.arena.allocator().dupe(u8, dest);
        // The map is not resized while iterating, so the iterator yields each doc exactly once.
        const doc_count = self.docs.count();
        var visited: u32 = 0;
        var it = self.docs.iterator();
        while (it.next()) |e| : (visited += 1) {
            assert(visited < doc_count);
            const d = e.value_ptr;
            if (d.path) |p| {
                if (std.mem.eql(u8, p, from)) d.path = kept;
            }
            if (d.row) |p| {
                if (std.mem.eql(u8, p, from)) d.row = kept;
            }
            if (d.row != null) assert(d.path != null);
        }
        assert(visited == doc_count);
        self.err = null;
        log.info("file rename: {s}", .{kept});
        try self.publish();
    }

    fn notReady(self: *Core) !void {
        try self.setErr(null, "The canvas is still loading. Try again in a moment.");
        try self.publish();
    }

    fn writeDoc(self: *Core, id: DocId, bytes: []const u8, count: u32) !WriteOutcome {
        const d = self.docs.getPtr(id) orelse {
            log.warn("write for unknown doc {d}", .{id});
            return .unknown_doc;
        };
        // The quit flush is forced; an untouched blank canvas must not leave an empty draft behind.
        if (self.quit_at != null and d.path == null and count == 0) return .ok;
        // A doc with a row but no path would save to a fresh draft and orphan its row.
        if (d.row != null) assert(d.path != null);
        const written = self.store.write(d.*, bytes, count, nowSeconds()) catch |e| {
            log.warn("save {s} failed: {s}", .{ d.path orelse "(new draft)", @errorName(e) });
            const reason = saveReason(e);
            self.save_failed = true;
            // A failed save-as names its target in the banner: the retry saves the old file, which
            // would clear a row error before anyone read it.
            const target = d.path;
            const save_as = target != null and (d.row == null or !std.mem.eql(u8, d.row.?, target.?));
            d.path = d.row;
            if (save_as) {
                try self.bannerFor("save", std.fs.path.basename(target.?), reason);
            } else {
                const a = self.arena.allocator();
                try self.setErr(d.row, try std.fmt.allocPrint(a, "Couldn't save: {s}", .{reason}));
            }
            try self.publish();
            return .{ .failed = reason };
        };
        defer self.gpa.free(written);
        self.save_failed = false;
        const path = try self.arena.allocator().dupe(u8, written);
        if (d.row != null and std.mem.eql(u8, d.row.?, path)) {
            log.debug("saved {s}: {d} elements, {d} bytes", .{ path, count, bytes.len });
        } else {
            // A new draft or a save-as target lands on a path the row did not hold yet.
            log.info("file saved as {s}", .{path});
        }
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

/// Plain-language reason for a failed write, as a sentence fragment; the raw name stays in the log.
fn saveReason(e: anyerror) []const u8 {
    return switch (e) {
        error.AccessDenied, error.PermissionDenied => "permission denied.",
        error.NoSpaceLeft, error.DiskQuota => "the disk is full.",
        error.FileNotFound => "the folder is missing.",
        error.SceneTooLarge => "the drawing is too large.",
        error.BadMarkdown => "the file isn't a readable Excalidraw note.",
        error.ReadOnlyFileSystem => "the disk is read-only.",
        error.EmptyScene => "the canvas sent an empty drawing.",
        else => "something went wrong.",
    };
}

pub const Mailbox = struct {
    gpa: Allocator,
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    items: std.ArrayList(Event) = .empty,

    pub fn init(gpa: Allocator) Mailbox {
        return .{ .gpa = gpa };
    }

    /// Any thread may post. Posting never blocks on core work, so net and ui stay responsive.
    pub fn post(self: *Mailbox, ev: Event) void {
        const io = store_mod.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.items.append(self.gpa, ev) catch return log.err("event dropped: out of memory", .{});
        self.cond.signal(io);
    }

    /// Only the core thread waits, because it alone drains the queue.
    pub fn wait(self: *Mailbox, timeout_ms: u32) ?Event {
        const io = store_mod.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.items.items.len == 0) {
            const timeout: std.Io.Timeout = .{ .duration = .{
                .raw = .fromMilliseconds(timeout_ms),
                .clock = .awake,
            } };
            self.cond.waitTimeout(io, &self.mutex, timeout) catch {};
        }
        if (self.items.items.len == 0) return null;
        return self.items.orderedRemove(0);
    }
};

// Tests use a real Store on a temp dir and std.testing.allocator, so leaks and double frees fail
// the run.

const Fixture = struct {
    tmp: std.testing.TmpDir,
    store: Store,
    core: Core,
    dropped: bool = false,

    fn init(f: *Fixture) !void {
        const gpa = std.testing.allocator;
        // The error paths under test log warnings by design.
        std.testing.log_level = .err;
        f.tmp = std.testing.tmpDir(.{});
        const root = try f.tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
        defer gpa.free(root);
        f.store = try Store.open(gpa, root); // Store.open dupes root.
        f.core = try Core.init(gpa, &f.store);
    }
    fn deinit(f: *Fixture) void {
        if (!f.dropped) f.core.deinit();
        f.store.close();
        f.tmp.cleanup();
    }
    fn canvasReqs(f: *Fixture) !std.ArrayList(CanvasRequest) {
        var l: std.ArrayList(CanvasRequest) = .empty;
        for (f.core.takeEffects()) |e| {
            if (e == .canvas) try l.append(std.testing.allocator, e.canvas);
        }
        return l;
    }
};

fn mcpCall(gpa: Allocator, c: *Core, json: []const u8, slot: *Slot(McpOutcome)) !void {
    const call = try protocol.parseMcpCall(gpa, json);
    c.handle(.{ .mcp_call = .{ .method = call.method, .params = call.params, .out = slot } });
}

test "core: ready -> new_file -> write -> sidebar row; failed load keeps active" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const c = &f.core;
    const scratch = c.active;

    // Before the canvas is ready, a new file only raises the banner and sends no canvas call.
    c.handle(.new_file);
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
    // The active doc only switches once its load succeeds.
    try std.testing.expect(c.active == scratch);

    c.handle(.{ .canvas_reply = .{ .request_id = reqs.items[0].request_id, .err = null } });
    try std.testing.expectEqual(new_id, c.active);

    const empty: []u8 = @constCast("{}");
    var slot = Slot(WriteOutcome){};
    c.handle(.{ .doc_write = .{ .doc = new_id, .bytes = empty, .count = 0, .out = &slot } });
    try std.testing.expect(slot.done.isSet());
    try std.testing.expect(slot.value == .ok);
    var bad = Slot(WriteOutcome){};
    c.handle(.{ .doc_write = .{ .doc = 9999, .bytes = empty, .count = 0, .out = &bad } });
    try std.testing.expect(bad.value == .unknown_doc);

    c.handle(.{ .canvas_reply = .{ .request_id = reqs.items[1].request_id, .err = null } });
    var saw_row = false;
    for (c.takeEffects()) |e| if (e == .view and e.view.sections.len == 1) {
        saw_row = e.view.sections[0].rows.len == 1 and e.view.sections[0].rows[0].active;
    };
    try std.testing.expect(saw_row);

    // A failed load keeps the active doc and shows the banner.
    c.handle(.{ .open = .{ .path = "/nope/x.excalidraw", .via = .sidebar } });
    var r2 = try f.canvasReqs();
    defer r2.deinit(std.testing.allocator);
    const before = c.active;
    c.handle(.{ .canvas_reply = .{ .request_id = r2.items[0].request_id, .err = "bad file" } });
    try std.testing.expectEqual(before, c.active);
    try std.testing.expectEqualStrings("Couldn't open x.excalidraw: bad file", c.err.?.msg);
    // A second reply for the same request is ignored, since the first one consumed it.
    c.handle(.{ .canvas_reply = .{ .request_id = r2.items[0].request_id, .err = null } });
    try std.testing.expectEqual(before, c.active);
}

test "core: quitting an untouched blank canvas leaves no draft, a drawn one is saved" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const c = &f.core;
    c.handle(.canvas_ready);
    c.handle(.quit);
    _ = c.takeEffects();
    var bytes = "{}".*;
    var w: Slot(WriteOutcome) = .{};
    c.handle(.{ .doc_write = .{ .doc = c.active, .bytes = &bytes, .count = 0, .out = &w } });
    try std.testing.expect(w.value == .ok);
    try std.testing.expect(c.docs.get(c.active).?.path == null);
    var drawn: Slot(WriteOutcome) = .{};
    c.handle(.{ .doc_write = .{ .doc = c.active, .bytes = &bytes, .count = 1, .out = &drawn } });
    try std.testing.expect(c.docs.get(c.active).?.path != null);
}

test "core: a file from Finder waits for the canvas, then loads after the blank" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const c = &f.core;
    c.handle(.{ .open = .{ .path = "/d/a.excalidraw", .via = .finder } });
    try std.testing.expect(c.err == null);
    c.handle(.canvas_ready);
    var reqs = try f.canvasReqs();
    defer reqs.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), reqs.items.len);
    try std.testing.expectEqualStrings("/d/a.excalidraw", c.docs.get(reqs.items[1].op.load).?.path.?);
    try std.testing.expect(c.launch_path == null);
}

test "core: quitting after a failed save asks instead of exiting" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const c = &f.core;
    c.handle(.canvas_ready);
    _ = c.takeEffects();
    c.handle(.{ .save_as = "/no-such-dir/x.excalidraw" });
    var bytes = "{}".*;
    var bad: Slot(WriteOutcome) = .{};
    c.handle(.{ .doc_write = .{ .doc = c.active, .bytes = &bytes, .count = 1, .out = &bad } });
    try std.testing.expect(bad.value == .failed);
    _ = c.takeEffects();
    c.handle(.quit);
    const rid = c.takeEffects()[0].canvas.request_id;
    c.handle(.{ .canvas_reply = .{ .request_id = rid, .err = "save failed" } });
    var asked = false;
    for (c.takeEffects()) |e| {
        try std.testing.expect(e != .exit);
        if (e == .quit_unsaved) asked = true;
    }
    try std.testing.expect(asked);
    try std.testing.expect(c.quit_at == null);
}

test "core: trash drops a row, and the open file goes only after a blank replaces it" {
    const Fake = struct {
        var hits: u32 = 0;
        fn trash(path: []const u8) bool {
            hits += 1;
            std.Io.Dir.deleteFileAbsolute(store_mod.io(), path) catch return false;
            return true;
        }
    };
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const c = &f.core;
    c.trashFile = Fake.trash;
    c.handle(.canvas_ready);
    _ = c.takeEffects();
    var bytes = "{}".*;
    var w: Slot(WriteOutcome) = .{};
    c.handle(.{ .doc_write = .{ .doc = c.active, .bytes = &bytes, .count = 1, .out = &w } });
    _ = c.takeEffects();
    const path = c.docs.get(c.active).?.path.?;

    c.handle(.{ .trash = path });
    try std.testing.expectEqual(@as(u32, 0), Fake.hits);
    const rid = c.takeEffects()[0].canvas.request_id;
    c.handle(.{ .canvas_reply = .{ .request_id = rid, .err = null } });
    try std.testing.expectEqual(@as(u32, 1), Fake.hits);
    try std.testing.expect(c.docs.get(c.active).?.path == null);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqual(@as(usize, 0), (try c.store.list(arena.allocator())).len);

    // A row whose file is already gone is dropped; a file that will not go keeps its row and says so.
    try c.store.touch("/gone/a.excalidraw", 1);
    c.handle(.{ .trash = "/gone/a.excalidraw" });
    try std.testing.expectEqual(@as(usize, 0), (try c.store.list(arena.allocator())).len);
    c.trashFile = Core.noTrash;
    try c.store.touch("/etc/hosts", 1);
    c.handle(.{ .trash = "/etc/hosts" });
    try std.testing.expectEqual(@as(usize, 1), (try c.store.list(arena.allocator())).len);
    try std.testing.expect(std.mem.startsWith(u8, c.err.?.msg, "Couldn't delete hosts: "));
}

test "core: a failed save-as names its target, falls back, and survives the retry" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const c = &f.core;
    c.handle(.canvas_ready);
    _ = c.takeEffects();
    var w: Slot(WriteOutcome) = .{};
    var bytes = "{}".*;
    c.handle(.{ .doc_write = .{ .doc = c.active, .bytes = &bytes, .count = 0, .out = &w } });
    try std.testing.expect(w.value == .ok);
    const old = c.docs.get(c.active).?.path.?;

    c.handle(.{ .save_as = "/no-such-dir/x.excalidraw" });
    var bad: Slot(WriteOutcome) = .{};
    c.handle(.{ .doc_write = .{ .doc = c.active, .bytes = &bytes, .count = 0, .out = &bad } });
    try std.testing.expect(bad.value == .failed);
    try std.testing.expect(std.mem.startsWith(u8, c.err.?.msg, "Couldn't save x.excalidraw: "));
    try std.testing.expectEqualStrings(old, c.docs.get(c.active).?.path.?);

    var again: Slot(WriteOutcome) = .{};
    c.handle(.{ .doc_write = .{ .doc = c.active, .bytes = &bytes, .count = 0, .out = &again } });
    try std.testing.expect(again.value == .ok);
    try std.testing.expect(c.err != null);
}

test "core: rename moves the open file and rejects a path" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const c = &f.core;
    c.handle(.canvas_ready);
    var reqs = try f.canvasReqs();
    c.handle(.{ .canvas_reply = .{ .request_id = reqs.items[0].request_id, .err = null } });
    reqs.deinit(std.testing.allocator);
    _ = c.takeEffects();

    const src = try std.fmt.allocPrint(
        std.testing.allocator,
        "{s}/drafts/Untitled-1.excalidraw",
        .{f.store.app_data},
    );
    defer std.testing.allocator.free(src);
    try store_mod.createNew(src);
    c.handle(.{ .open = .{ .path = src, .via = .sidebar } });
    reqs = try f.canvasReqs();
    c.handle(.{ .canvas_reply = .{ .request_id = reqs.items[0].request_id, .err = null } });
    reqs.deinit(std.testing.allocator);
    _ = c.takeEffects();

    c.handle(.{ .rename = .{ .path = src, .name = "../x.excalidraw" } });
    try std.testing.expectEqualStrings("Couldn't rename Untitled-1.excalidraw: use a file name, not a path.", c.err.?.msg);
    _ = c.takeEffects();

    c.handle(.{ .rename = .{ .path = src, .name = "Named.excalidraw" } });
    const path = c.docs.get(c.active).?.path.?;
    try std.testing.expect(std.mem.endsWith(u8, path, "/drafts/Named.excalidraw"));
    try std.testing.expect(c.err == null);
    const bytes = try Store.readScene(std.testing.allocator, path);
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings(store_mod.empty_scene, bytes);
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
    const elements = try gpa.dupe(u8, "{\"elements\":[]}");
    c.handle(.{ .rpc_result = .{ .req = rid, .bytes = elements, .out = &s } });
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
    const warnings = try gpa.dupe(u8, "{\"warnings\":[\"w\"]}");
    c.handle(.{ .rpc_result = .{ .req = rw.items[0].request_id, .bytes = warnings, .out = &sw } });
    c.handle(.{ .canvas_reply = .{ .request_id = rw.items[0].request_id, .err = null } });
    try std.testing.expectEqualStrings("{\"warnings\":[\"w\"]}", warned.value.ok);
    gpa.free(warned.value.ok);

    var saved = Slot(McpOutcome){};
    try mcpCall(gpa, c, "{\"id\":\"c\",\"method\":\"file.save\"}", &saved);
    var r3 = try f.canvasReqs();
    defer r3.deinit(gpa);
    try std.testing.expectEqual(c.active, r3.items[0].op.flush);
    var w = Slot(WriteOutcome){};
    const empty: []u8 = @constCast("{}");
    c.handle(.{ .doc_write = .{ .doc = c.active, .bytes = empty, .count = 0, .out = &w } });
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

fn pathCall(gpa: Allocator, method: []const u8, path: []const u8) ![]u8 {
    const frame = "{{\"id\":\"p\",\"method\":\"{s}\",\"params\":{{\"path\":\"{s}\"}}}}";
    return std.fmt.allocPrint(gpa, frame, .{ method, path });
}

test "core: mcp open_file keeps elements and a bad file" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const c = &f.core;
    const gpa = std.testing.allocator;
    c.handle(.canvas_ready);
    var boot = try f.canvasReqs();
    c.handle(.{ .canvas_reply = .{ .request_id = boot.items[0].request_id, .err = null } });
    boot.deinit(gpa);
    _ = c.takeEffects();
    const before = c.active;

    const missing_path = try std.fmt.allocPrint(gpa, "{s}/missing.excalidraw", .{c.store.app_data});
    defer gpa.free(missing_path);
    const missing = try pathCall(gpa, "file.open", missing_path);
    defer gpa.free(missing);
    var bad = Slot(McpOutcome){};
    try mcpCall(gpa, c, missing, &bad);
    var bad_reqs = try f.canvasReqs();
    defer bad_reqs.deinit(gpa);
    try std.testing.expect(bad_reqs.items[0].op == .load);
    const bad_rid = bad_reqs.items[0].request_id;
    c.handle(.{ .canvas_reply = .{ .request_id = bad_rid, .err = "bad file" } });
    try std.testing.expectEqual(before, c.active);
    try std.testing.expectEqualStrings("bad file", bad.value.err);

    const scene = "{\"elements\":[{\"id\":\"keep\",\"type\":\"rectangle\"}]}";
    const drawing = try std.fmt.allocPrint(gpa, "{s}/keep.excalidraw", .{c.store.app_data});
    defer gpa.free(drawing);
    const file = try std.Io.Dir.createFileAbsolute(store_mod.io(), drawing, .{});
    defer file.close(store_mod.io());
    try file.writeStreamingAll(store_mod.io(), scene);

    const open = try pathCall(gpa, "file.open", drawing);
    defer gpa.free(open);
    var opened = Slot(McpOutcome){};
    try mcpCall(gpa, c, open, &opened);
    var open_reqs = try f.canvasReqs();
    defer open_reqs.deinit(gpa);
    const load_id = open_reqs.items[0].op.load;
    var src = Slot(DocSource){};
    c.handle(.{ .doc_read = .{ .doc = load_id, .out = &src } });
    try std.testing.expect(src.value == .file);
    const bytes = try Store.readScene(gpa, src.value.file);
    defer gpa.free(bytes);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"id\":\"keep\"") != null);
    c.handle(.{ .canvas_reply = .{ .request_id = open_reqs.items[0].request_id, .err = null } });
    try std.testing.expectEqual(load_id, c.active);
    try std.testing.expect(std.mem.indexOf(u8, opened.value.ok, "keep.excalidraw") != null);
    gpa.free(opened.value.ok);

    var got = Slot(McpOutcome){};
    try mcpCall(gpa, c, "{\"id\":\"g\",\"method\":\"canvas.getScene\"}", &got);
    var scene_reqs = try f.canvasReqs();
    defer scene_reqs.deinit(gpa);
    var put = Slot(bool){};
    const scene_bytes = try gpa.dupe(u8, scene);
    const scene_rid = scene_reqs.items[0].request_id;
    c.handle(.{ .rpc_result = .{ .req = scene_rid, .bytes = scene_bytes, .out = &put } });
    c.handle(.{ .canvas_reply = .{ .request_id = scene_reqs.items[0].request_id, .err = null } });
    try std.testing.expect(std.mem.indexOf(u8, got.value.ok, "\"id\":\"keep\"") != null);
    gpa.free(got.value.ok);
}

test "core: mcp create_file refuses an existing path" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const c = &f.core;
    const gpa = std.testing.allocator;
    c.handle(.canvas_ready);
    var boot = try f.canvasReqs();
    c.handle(.{ .canvas_reply = .{ .request_id = boot.items[0].request_id, .err = null } });
    boot.deinit(gpa);
    _ = c.takeEffects();

    const created_path = try std.fmt.allocPrint(gpa, "{s}/fresh.excalidraw", .{c.store.app_data});
    defer gpa.free(created_path);
    const create = try pathCall(gpa, "file.create", created_path);
    defer gpa.free(create);
    var made = Slot(McpOutcome){};
    try mcpCall(gpa, c, create, &made);
    var create_reqs = try f.canvasReqs();
    defer create_reqs.deinit(gpa);
    c.handle(.{ .canvas_reply = .{ .request_id = create_reqs.items[0].request_id, .err = null } });
    try std.testing.expect(std.mem.indexOf(u8, made.value.ok, "fresh.excalidraw") != null);
    gpa.free(made.value.ok);
    const active_after = c.active;

    var again = Slot(McpOutcome){};
    try mcpCall(gpa, c, create, &again);
    try std.testing.expect(again.done.isSet());
    try std.testing.expectEqualStrings("file exists", again.value.err);
    try std.testing.expectEqual(active_after, c.active);
    const body = try Store.readScene(gpa, created_path);
    defer gpa.free(body);
    try std.testing.expectEqualStrings(store_mod.empty_scene, body);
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
    // The canvas need not be ready, because quit submits its flush regardless.
    c.handle(.quit);
    _ = c.takeEffects();
    c.tick(Core.nowMs() + 3_000);
    var exited = false;
    for (c.takeEffects()) |e| if (e == .exit) {
        exited = true;
    };
    try std.testing.expect(exited);
}
