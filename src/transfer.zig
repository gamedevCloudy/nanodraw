//! Bytes in transit between the page and a native dialog. Bridge calls cap at 16 KiB, so the bytes ride loopback
//! (net.zig) and only the one-shot state lives here, behind a mutex (net threads and the main thread both touch it).
const std = @import("std");
const store = @import("store.zig");

var mutex: std.Io.Mutex = .init;
var save: ?[]u8 = null; // gpa-owned bytes the page PUT, waiting for a save dialog
var pick: ?[]u8 = null; // gpa-owned path the user just chose in the open dialog, waiting for one GET

fn io() std.Io {
    return store.io();
}

pub fn stashSave(gpa: std.mem.Allocator, bytes: []u8) void {
    mutex.lockUncancelable(io());
    defer mutex.unlock(io());
    if (save) |old| gpa.free(old);
    save = bytes;
}

pub fn takeSave() ?[]u8 {
    mutex.lockUncancelable(io());
    defer mutex.unlock(io());
    defer save = null;
    return save;
}

/// Dupes `path`; a path still waiting from an earlier pick is dropped. Returns the copy, valid until it is taken.
pub fn stashPick(gpa: std.mem.Allocator, path: []const u8) ![]const u8 {
    const copy = try gpa.dupe(u8, path);
    mutex.lockUncancelable(io());
    defer mutex.unlock(io());
    if (pick) |old| gpa.free(old);
    pick = copy;
    return copy;
}

pub fn takePick() ?[]u8 {
    mutex.lockUncancelable(io());
    defer mutex.unlock(io());
    defer pick = null;
    return pick;
}

/// Only these may reach the default browser or mail app: a page link must never open a file: or custom-scheme URL.
pub fn schemeOk(url: []const u8) bool {
    for ([_][]const u8{ "https://", "http://", "mailto:" }) |p| {
        if (url.len > p.len and std.ascii.eqlIgnoreCase(url[0..p.len], p)) return true;
    }
    return false;
}

pub fn writeFile(path: []const u8, bytes: []const u8) !void {
    const f = try std.Io.Dir.createFileAbsolute(io(), path, .{});
    defer f.close(io());
    try f.writeStreamingAll(io(), bytes);
}

test "schemeOk allows web and mail only" {
    try std.testing.expect(schemeOk("https://excalidraw.com/x"));
    try std.testing.expect(schemeOk("HTTP://a.b"));
    try std.testing.expect(schemeOk("mailto:a@b.c"));
    try std.testing.expect(!schemeOk("file:///etc/passwd"));
    try std.testing.expect(!schemeOk("javascript:alert(1)"));
    try std.testing.expect(!schemeOk("https://"));
    try std.testing.expect(!schemeOk("x-apple.systempreferences:"));
}

test "a pick is served once and a new stash replaces the old" {
    const gpa = std.testing.allocator;
    _ = try stashPick(gpa, "/a");
    _ = try stashPick(gpa, "/b");
    const p = takePick().?;
    defer gpa.free(p);
    try std.testing.expectEqualStrings("/b", p);
    try std.testing.expect(takePick() == null);
}
