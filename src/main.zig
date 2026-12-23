const std = @import("std");
const core = @import("core.zig");
const store = @import("store.zig");
const net = @import("net.zig");
const ui = @import("ui.zig");
const log = @import("log.zig");
const nanoui = @import("nanoui");

// .debug compiles every level in (release builds default to .info); LOG_LEVEL filters at runtime in log.zig.
pub const std_options: std.Options = .{ .logFn = log.logFn, .log_level = .debug };

const default_port = 7411;

pub fn main(init: std.process.Init) !void {
    if (mcpMode(init)) {
        const port = portFromEnv(init) catch {
            std.log.err("bad EXCALIDRAW_WS_PORT", .{});
            std.process.exit(1);
        };
        const mcp = @import("mcp.zig");
        return mcp.run(init.gpa, init.io, port, @import("build_options").version);
    }
    const gpa = init.gpa;
    // NANODRAW_DATA_DIR keeps tests and parallel runs off the real history.
    const app_data = (if (init.environ_map.get("NANODRAW_DATA_DIR")) |d| gpa.dupe(u8, d) else nanoui.path(gpa, .data, "nanodraw")) catch |e|
        die("start", e, "Nanodraw couldn't find its data folder. Restart your Mac and try again.", "");
    log.init(app_data);

    var st = store.Store.open(gpa, app_data) catch |e| switch (e) {
        error.Sqlite, error.SqliteOpen, error.HistoryCorrupt, error.DbTooNew => die("history", e, "Nanodraw can't read its file history, so it can't start. Your drawings are safe in the drafts folder inside:\n{s}\n\nTo reset the list, move history.db out of that folder and open Nanodraw again.", app_data),
        else => die("data folder", e, "Nanodraw can't use its data folder:\n{s}\n\nCheck that the folder exists, that you can write to it, and that the disk isn't full.", app_data),
    };
    var mailbox = core.Mailbox.init(gpa);
    var c = core.Core.init(gpa, &st) catch |e| die("core", e, "Nanodraw ran out of memory while starting. Close other apps and try again.", "");

    c.trashFile = nanoui.shell.trash;

    const port = portFromEnv(init) catch |e| die("port", e, "The EXCALIDRAW_WS_PORT setting isn't a valid port number. Remove it or use a number from 1 to 65535.", "");
    // Bind failure is fatal: it doubles as the single-instance lock.
    var n = net.Net.listen(gpa, port, &mailbox) catch |e| {
        std.log.err("listen 127.0.0.1:{d}: {s}", .{ port, @errorName(e) });
        var buf: [240]u8 = undefined;
        ui.fatal(if (e == error.AddressInUse)
            std.fmt.bufPrint(&buf, "Nanodraw can't start because port {d} is taken. Nanodraw may already be open, or another app is using that port.", .{port}) catch "Port taken."
        else
            std.fmt.bufPrint(&buf, "Nanodraw can't start because it couldn't open port {d}. Quit other apps that may use it and try again.", .{port}) catch "Couldn't open port.");
        std.process.exit(1);
    };

    n.version = @import("build_options").version;
    std.log.info("boot: nanodraw {s}, data {s}, port {d}, mcp http://127.0.0.1:{d}/mcp", .{ n.version, app_data, port, port });

    // The token travels in the URL hash; the page sends it as a Bearer header.
    const url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/#{s}", .{ port, n.token });
    ui.init(init, url, &mailbox) catch |e| die("window", e, "Nanodraw couldn't open its window. Restart Nanodraw; if it keeps failing, restart your Mac.", ""); // windows exist before any thread emits

    (try std.Thread.spawn(.{}, net.Net.serve, .{&n})).detach();
    (try std.Thread.spawn(.{}, coreLoop, .{ gpa, &c, &mailbox })).detach();
    ui.run();
}

/// Pre-window failure: log the raw error, tell the user in plain words (`arg` fills one {s}), exit 1.
fn die(what: []const u8, e: anyerror, comptime msg: []const u8, arg: []const u8) noreturn {
    std.log.err("startup {s}: {s}", .{ what, @errorName(e) });
    var buf: [1024]u8 = undefined;
    const text = if (comptime std.mem.indexOf(u8, msg, "{s}") != null) std.fmt.bufPrint(&buf, msg, .{arg}) catch "Nanodraw couldn't start." else msg;
    ui.fatal(text);
    std.process.exit(1);
}

fn mcpMode(init: std.process.Init) bool {
    var it = std.process.Args.Iterator.init(init.minimal.args);
    _ = it.next();
    while (it.next()) |a| if (std.mem.eql(u8, a, "--mcp")) return true;
    return false;
}

fn portFromEnv(init: std.process.Init) !u16 {
    const s = init.environ_map.get("EXCALIDRAW_WS_PORT") orelse return default_port;
    return std.fmt.parseInt(u16, s, 10) catch error.InvalidPort;
}

fn coreLoop(gpa: std.mem.Allocator, c: *core.Core, mb: *core.Mailbox) void {
    dispatch(c); // initial effects (first view, etc.)
    // Core lives as long as the process: only the `.exit` effect in dispatch ends it, so no iteration cap applies.
    while (true) {
        if (mb.wait(250)) |ev| {
            c.handle(ev);
            switch (ev) { // ui posts gpa-owned paths; core dupes what it keeps
                .open => |o| gpa.free(o.path),
                .save_as, .trash => |p| gpa.free(p),
                .rename => |r| {
                    gpa.free(r.path);
                    gpa.free(r.name);
                },
                else => {},
            }
        }
        const now_ms = std.Io.Clock.real.now(store.io()).toMilliseconds();
        c.tick(now_ms);
        dispatch(c);
        // A quit past its grace period must have ended the process in dispatch; otherwise the app never closes.
        if (c.quit_at) |deadline| std.debug.assert(now_ms < deadline);
    }
}

fn dispatch(c: *core.Core) void {
    for (c.takeEffects()) |eff| switch (eff) {
        .canvas => |req| ui.sendCanvas(req),
        .view => |vm| ui.publish(vm),
        .quit_unsaved => ui.askQuit(),
        .exit => {
            std.log.info("exit", .{});
            std.process.exit(0);
        },
    };
}
