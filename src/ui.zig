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
const transfer = @import("transfer.zig");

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
    pub const nanoui_params = .{ .canvasReply = .{"r"}, .openPath = .{"path"}, .renameFile = .{ "path", "name" }, .trashFile = .{"path"}, .saveAsRequested = .{"name"}, .saveFile = .{"name"}, .pickFile = .{"exts"}, .openUrl = .{"url"}, .notify = .{"detail"} };

    pub fn canvasReady(_: *Bridge) void {
        mailbox.post(.canvas_ready);
    }

    pub fn canvasReply(_: *Bridge, r: protocol.CanvasReply) void {
        var own = r;
        if (r.err) |e| own.err = gpa.dupe(u8, e) catch "out of memory"; // call arena is freed after the reply
        mailbox.post(.{ .canvas_reply = own });
    }

    pub fn saveAsRequested(_: *Bridge, name: []const u8) void {
        const p = nanoui.dialog.save(gpa, .{ .name = name, .extensions = &.{"excalidraw"} }) catch |e| {
            std.log.err("save dialog: {s}", .{@errorName(e)});
            return;
        } orelse return;
        mailbox.post(.{ .save_as = p });
    }

    pub fn newFile(_: *Bridge) void {
        mailbox.post(.new_file);
    }

    pub fn openFile(_: *Bridge) void {
        const paths = nanoui.dialog.open(gpa, .{ .extensions = &.{ "excalidraw", "json", "md" } }) catch |e| {
            std.log.err("open dialog: {s}", .{@errorName(e)});
            return;
        } orelse return;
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

    pub fn trashFile(_: *Bridge, path: []const u8) void {
        mailbox.post(.{ .trash = gpa.dupe(u8, path) catch return });
    }

    /// Save dialog for the bytes the page just PUT to /xfer/save (export image, library). Cancel is silent; a failed write is shown.
    pub fn saveFile(_: *Bridge, name: []const u8) !void {
        const bytes = transfer.takeSave() orelse return error.NothingToSave;
        defer gpa.free(bytes);
        const ext = std.fs.path.extension(name);
        const exts: []const []const u8 = if (ext.len > 1) &.{ext[1..]} else &.{};
        const p = (nanoui.dialog.save(gpa, .{ .name = name, .extensions = exts }) catch |e| return dialogFailed(e)) orelse return;
        defer gpa.free(p);
        transfer.writeFile(p, bytes) catch |e| {
            std.log.warn("export {s}: {s}", .{ p, @errorName(e) });
            _ = nanoui.dialog.message(.{ .title = "Couldn't save the file", .detail = "Check that the folder still exists, that you can write to it, and that the disk isn't full.", .kind = .critical });
        };
    }

    /// Open dialog for `<input type=file>`: `exts` is comma-separated and empty for any file. Returns the picked
    /// file's name (empty on cancel); its bytes then come once from GET /xfer/pick.
    pub fn pickFile(_: *Bridge, exts: []const u8) ![]const u8 {
        var list: [16][]const u8 = undefined;
        var n: usize = 0;
        var it = std.mem.tokenizeScalar(u8, exts, ',');
        while (it.next()) |e| {
            if (n == list.len) break;
            list[n] = e;
            n += 1;
        }
        const paths = (nanoui.dialog.open(gpa, .{ .extensions = list[0..n] }) catch |e| return dialogFailed(e)) orelse return "";
        defer nanoui.dialog.freePaths(gpa, paths);
        if (paths.len == 0) return "";
        return std.fs.path.basename(try transfer.stashPick(gpa, paths[0])); // the stash outlives the reply's encoding
    }

    pub fn notify(_: *Bridge, detail: []const u8) void {
        _ = nanoui.dialog.message(.{ .title = "Nanodraw", .detail = detail, .kind = .critical });
    }

    /// Links from the page: web and mail only, in the default app.
    pub fn openUrl(_: *Bridge, url: []const u8) !void {
        if (!transfer.schemeOk(url)) return error.BadScheme;
        if (!nanoui.shell.openUrl(url)) return error.OpenFailed;
    }

    /// "Copy logs" fallback when WebKit refuses the page's clipboard write: the bridge only rings, the bytes stay native.
    pub fn copyLogs(_: *Bridge) !void {
        const text = log.readAll(gpa) catch |e| {
            std.log.err("copy logs: {s}", .{@errorName(e)});
            return e;
        };
        defer gpa.free(text);
        nanoui.clipboard.writeText(text);
        std.log.info("logs copied (native clipboard)", .{});
    }
};
fn dialogFailed(e: anyerror) error{DialogFailed} {
    std.log.err("dialog: {s}", .{@errorName(e)});
    return error.DialogFailed;
}
var bridge: Bridge = .{};

/// Creates the app and the one window. Main thread, before the core/net threads emit anything.
pub fn init(init_: std.process.Init, url: []const u8, mb: *core.Mailbox) !void {
    gpa = init_.gpa;
    main_thread = std.Thread.getCurrentId();
    mailbox = mb;
    // The window closing must not stop the loop before core's quit flush runs; core's `.exit` ends the process.
    app = try nanoui.App.create(init_, .{ .name = "Nanodraw", .quit_on_last_window_closed = false });
    app.onOpenFiles(&bridge, openFiles);
    try app.bind(&bridge);
    try app.registerEvent(CanvasEvent);
    try app.registerEvent(ViewEvent);
    canvas = try app.newWindow(.{
        .title = "Untitled",
        .width = 1300,
        .height = 800,
        .min_width = 760, // narrower clips Excalidraw's toolbar beside the 240px sidebar
        .min_height = 480,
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

/// A file double-clicked in Finder or dropped on the Dock icon. One canvas, so only the first of several opens.
fn openFiles(_: *anyopaque, paths: []const []const u8) void {
    if (paths.len == 0) return;
    mailbox.post(.{ .open = .{ .path = gpa.dupe(u8, paths[0]) catch return, .via = .finder } });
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

/// Any thread. The last save failed while quitting; the dialog runs on the main thread.
pub fn askQuit() void {
    nanoui.App.onMain(null, askQuitMain);
}

fn askQuitMain(_: ?*anyopaque) callconv(.c) void {
    const r = nanoui.dialog.message(.{
        .title = "Your last changes aren't saved",
        .detail = "Nanodraw couldn't save the open drawing. Check that its folder still exists and that the disk isn't full, then try again.",
        .kind = .warning,
        .buttons = &.{ "Try again", "Quit without saving" },
    });
    if (r.button == 0) return mailbox.post(.quit);
    std.log.warn("quit without saving", .{});
    std.process.exit(0);
}

/// Pre-window fatal error (bind failure).
pub fn fatal(msg: []const u8) void {
    _ = nanoui.dialog.message(.{ .title = "Nanodraw", .detail = msg, .kind = .critical });
}
