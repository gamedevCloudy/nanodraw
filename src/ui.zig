//! The ONLY file that imports NanoUI. One webview window (NanoUI windows are native view OR webview, never a split):
//! the page renders the sidebar and the canvas, served by our loopback server.
//! The close button and Cmd+W are vetoed (`shouldClose`) so core's quit flush still reaches the canvas.
const std = @import("std");
const builtin = @import("builtin");
const nanoui = @import("nanoui");
const core = @import("core.zig");
const protocol = @import("protocol.zig");
const view = @import("view.zig");
const log = @import("log.zig");

const assert = std.debug.assert;

var gpa: std.mem.Allocator = undefined;
var main_thread: std.Thread.Id = undefined;
var mailbox: *core.Mailbox = undefined;
var app: *nanoui.App = undefined;
// Cleared by onClose: a closed window's memory is freed, so touching it crashes.
var canvas: ?*nanoui.Window = null;

/// Wire form of CanvasRequest: NanoUI's tsgen has no unions, so `op` is a string enum and `doc` rides beside it.
const Op = enum { load, flush, apply, get_scene, screenshot };
const CanvasWire = struct { request_id: u32, op: Op, doc: ?u32 };
const CanvasEvent = nanoui.Event("canvasRequest", CanvasWire);
/// The sidebar's state; the page renders it and sets the window title itself (FR-W2).
const ViewEvent = nanoui.Event("viewModel", view.ViewModel);

/// JS -> Zig calls (`Bridge.canvasReady()` ...), run on the main thread. Paths posted are gpa-owned; main's core loop frees them.
const Bridge = struct {
    pub const nanoui_params = .{ .canvasReply = .{"r"}, .openPath = .{"path"}, .renameFile = .{ "path", "name" } };

    pub fn canvasReady(_: *Bridge) void {
        mailbox.post(.canvas_ready);
    }

    pub fn canvasReply(_: *Bridge, r: protocol.CanvasReply) void {
        var own = r;
        if (r.err) |e| own.err = gpa.dupe(u8, e) catch "out of memory"; // call arena is freed after the reply
        mailbox.post(.{ .canvas_reply = own });
    }

    pub fn saveAsRequested(_: *Bridge) void {
        const p = nanoui.dialog.save(gpa, .{ .name = "Untitled.excalidraw", .extensions = &.{"excalidraw"} }) catch return orelse return;
        mailbox.post(.{ .save_as = p });
    }

    pub fn newFile(_: *Bridge) void {
        mailbox.post(.new_file);
    }

    pub fn openFile(_: *Bridge) void {
        const paths = nanoui.dialog.open(gpa, .{ .extensions = &.{ "excalidraw", "json" } }) catch return orelse return;
        defer gpa.free(paths);
        if (paths.len > 0) mailbox.post(.{ .open = .{ .path = paths[0], .via = .picker } }); // path now belongs to the mailbox
    }

    pub fn openPath(_: *Bridge, path: []const u8) void {
        mailbox.post(.{ .open = .{ .path = gpa.dupe(u8, path) catch return, .via = .sidebar } });
    }

    pub fn renameFile(_: *Bridge, path: []const u8, name: []const u8) void {
        const p = gpa.dupe(u8, path) catch return;
        const n = gpa.dupe(u8, name) catch {
            gpa.free(p);
            return;
        };
        mailbox.post(.{ .rename = .{ .path = p, .name = n } });
    }

    /// "Copy logs" fallback when WebKit refuses the page's clipboard write: the bridge only rings, the bytes stay native.
    pub fn copyLogs(_: *Bridge) void {
        const text = log.readAll(gpa) catch |e| return std.log.err("copy logs: {s}", .{@errorName(e)});
        defer gpa.free(text);
        nanoui.clipboard.writeText(text);
        std.log.info("logs copied (native clipboard)", .{});
    }
};
var bridge: Bridge = .{};

/// Creates the app and the one window. Main thread, before the core/net threads emit anything.
pub fn init(init_: std.process.Init, url: []const u8, mb: *core.Mailbox) !void {
    gpa = init_.gpa;
    main_thread = std.Thread.getCurrentId();
    mailbox = mb;
    // The window closing must not stop the loop before core's quit flush runs; core's `.exit` ends the process.
    app = try nanoui.App.create(init_, .{ .name = "Nanodraw", .quit_on_last_window_closed = false });
    try app.bind(&bridge);
    try app.registerEvent(CanvasEvent);
    try app.registerEvent(ViewEvent);
    canvas = try app.newWindow(.{
        .title = "Untitled",
        .width = 1300,
        .height = 800,
        .should_close = .{ .ctx = &bridge, .func = shouldClose },
        .on_close = .{ .ctx = &bridge, .func = onClose },
        .content = .{ .page = .{ .url = url, .inspectable = builtin.mode == .debug } },
    });
}

pub fn run() void {
    app.run() catch |e| std.log.err("ui run: {s}", .{@errorName(e)});
    if (app.flags.generate_dir != null or app.flags.snapshot != null) std.process.exit(0); // nanoui dev flags: run() returned at once
    // Cmd+Q path: windows are still alive, so core can still flush through the canvas before its `.exit`.
    // Keep pumping the run loop: Event.emit and the page's replies travel through the main queue, which a
    // sleeping main thread never drains (the flush would always hit core's grace timeout).
    mailbox.post(.quit);
    // Core's `.exit` ends the process from its own thread, so this pump has nothing to count down to.
    while (true) {
        // Only the main thread drains the queue the flush travels through; a pump elsewhere would hang the quit.
        assert(std.Thread.getCurrentId() == main_thread);
        nanoui.runFor(1);
    }
}

/// Close button / Cmd+W: keep the window so core's quit flush goes through the canvas; core's `.exit` ends the process.
fn shouldClose(_: *anyopaque, _: *nanoui.Window) bool {
    mailbox.post(.quit);
    return false;
}

/// Unvetoed close (the page's `nanoui.window.close()`): the window is already closing, so edits newer than the
/// canvas autosave may be lost. Core still gets `.quit` and exits after its grace period.
fn onClose(_: *anyopaque, w: *nanoui.Window) void {
    if (canvas == w) canvas = null;
    mailbox.post(.quit);
}

/// Any thread. Event.emit encodes to JSON before returning, so `v` stays the caller's.
pub fn publish(v: view.ViewModel) void {
    if (canvas) |c| ViewEvent.emit(c, v);
}

/// Any thread (Event.emit hops to the main thread itself).
pub fn sendCanvas(req: protocol.CanvasRequest) void {
    const w: CanvasWire = switch (req.op) {
        .load => |d| .{ .request_id = req.request_id, .op = .load, .doc = d },
        .flush => |d| .{ .request_id = req.request_id, .op = .flush, .doc = d },
        .apply => .{ .request_id = req.request_id, .op = .apply, .doc = null },
        .get_scene => .{ .request_id = req.request_id, .op = .get_scene, .doc = null },
        .screenshot => .{ .request_id = req.request_id, .op = .screenshot, .doc = null },
    };
    if (canvas) |c| CanvasEvent.emit(c, w);
}

/// Pre-window fatal error (bind failure).
pub fn fatal(msg: []const u8) void {
    _ = nanoui.dialog.message(.{ .title = "Nanodraw", .detail = msg, .kind = .critical });
}
