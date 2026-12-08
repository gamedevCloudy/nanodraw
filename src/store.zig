//! Disk + history.db. Single writer (the core thread). SQL stays private to this file.
const std = @import("std");
const Allocator = std.mem.Allocator;
// Hand-declared subset of sqlite3.h: @cImport is gone in Zig 0.17 and this keeps the file build-system independent.
const c = struct {
    pub const sqlite3 = opaque {};
    pub const sqlite3_stmt = opaque {};
    pub const SQLITE_OK = 0;
    pub const SQLITE_ROW = 100;
    pub const SQLITE_DONE = 101;
    pub extern fn sqlite3_open(path: [*:0]const u8, db: *?*sqlite3) c_int;
    pub extern fn sqlite3_close(db: *sqlite3) c_int;
    pub extern fn sqlite3_exec(db: *sqlite3, sql: [*:0]const u8, cb: ?*anyopaque, arg: ?*anyopaque, err: ?*anyopaque) c_int;
    pub extern fn sqlite3_errmsg(db: *sqlite3) [*:0]const u8;
    pub extern fn sqlite3_prepare_v2(db: *sqlite3, sql: [*:0]const u8, n: c_int, st: *?*sqlite3_stmt, tail: ?*anyopaque) c_int;
    pub extern fn sqlite3_finalize(st: *sqlite3_stmt) c_int;
    pub extern fn sqlite3_step(st: *sqlite3_stmt) c_int;
    pub extern fn sqlite3_bind_text(st: *sqlite3_stmt, idx: c_int, s: [*]const u8, n: c_int, destructor: ?*const anyopaque) c_int;
    pub extern fn sqlite3_bind_int64(st: *sqlite3_stmt, idx: c_int, v: i64) c_int;
    pub extern fn sqlite3_column_int64(st: *sqlite3_stmt, col: c_int) i64;
    pub extern fn sqlite3_column_bytes(st: *sqlite3_stmt, col: c_int) c_int;
    pub extern fn sqlite3_column_text(st: *sqlite3_stmt, col: c_int) [*]const u8;
};
const log = std.log.scoped(.store);

/// Process-wide Io for plain blocking file/time calls (callable from any thread).
pub fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

pub const Path = []const u8; // absolute
pub const Doc = struct {
    path: ?Path, // where the next write lands; null = allocate drafts/Untitled-N on first write
    row: ?Path, // the path the history row currently holds for this doc; null = no row yet
};
pub const FileRecord = struct { id: u64, path: Path, opened_at: i64, element_count: u32 }; // SRS 6.2

const migrations = [_][:0]const u8{
    \\CREATE TABLE IF NOT EXISTS files (
    \\  id            INTEGER PRIMARY KEY AUTOINCREMENT,
    \\  path          TEXT NOT NULL UNIQUE,
    \\  opened_at     INTEGER NOT NULL,
    \\  element_count INTEGER NOT NULL DEFAULT 0
    \\);
    \\CREATE INDEX IF NOT EXISTS idx_files_opened_at ON files(opened_at DESC);
};

const draft_prefix = "Untitled-";
const draft_suffix = ".excalidraw";

/// N from "Untitled-N.excalidraw", else null.
fn parseDraftN(name: []const u8) ?u32 {
    if (!std.mem.startsWith(u8, name, draft_prefix) or !std.mem.endsWith(u8, name, draft_suffix)) return null;
    const mid = name[draft_prefix.len .. name.len - draft_suffix.len];
    return std.fmt.parseInt(u32, mid, 10) catch null;
}

pub const Store = struct {
    gpa: Allocator,
    db: *c.sqlite3,
    app_data: []u8,

    pub fn open(gpa: Allocator, app_data: []const u8) !Store {
        const dir = try gpa.dupe(u8, app_data);
        errdefer gpa.free(dir);
        const drafts = try std.fs.path.join(gpa, &.{ dir, "drafts" });
        defer gpa.free(drafts);
        try std.Io.Dir.cwd().createDirPath(io(), drafts);
        const db_path = try std.fmt.allocPrint(gpa, "{s}/history.db\x00", .{dir});
        defer gpa.free(db_path);
        var db: ?*c.sqlite3 = null;
        if (c.sqlite3_open(db_path[0 .. db_path.len - 1 :0].ptr, &db) != c.SQLITE_OK) {
            if (db) |d| _ = c.sqlite3_close(d);
            return error.SqliteOpen;
        }
        var self = Store{ .gpa = gpa, .db = db.?, .app_data = dir };
        errdefer _ = c.sqlite3_close(self.db);
        try self.migrate();
        try self.reconcileDrafts();
        return self;
    }

    pub fn close(self: *Store) void {
        _ = c.sqlite3_close(self.db);
        self.gpa.free(self.app_data);
    }

    /// File first (atomic), then history. Returns the path written (gpa-owned). Idempotent for identical input.
    pub fn write(self: *Store, doc: Doc, bytes: []const u8, count: u32, now: i64) !Path {
        const dest = if (doc.path) |p| try self.gpa.dupe(u8, p) else try self.nextDraftPath();
        errdefer self.gpa.free(dest);
        if (std.mem.endsWith(u8, dest, ".excalidraw.md")) {
            const prev = readScene(self.gpa, dest) catch return error.BadMarkdown;
            defer self.gpa.free(prev);
            const merged = try mergeObsidian(self.gpa, prev, bytes);
            defer self.gpa.free(merged);
            try writeAtomic(self.gpa, dest, merged);
        } else try writeAtomic(self.gpa, dest, bytes);

        try self.exec("BEGIN");
        errdefer self.exec("ROLLBACK") catch {};
        if (doc.row) |row| if (!std.mem.eql(u8, row, dest)) {
            const del = try self.prepare("DELETE FROM files WHERE path = ?1");
            defer _ = c.sqlite3_finalize(del);
            bindText(del, 1, dest);
            try stepDone(del);
            const upd = try self.prepare("UPDATE files SET path = ?1 WHERE path = ?2");
            defer _ = c.sqlite3_finalize(upd);
            bindText(upd, 1, dest);
            bindText(upd, 2, row);
            try stepDone(upd);
        };
        const ins = try self.prepare("INSERT INTO files(path, opened_at, element_count) VALUES(?1, ?2, ?3) " ++
            "ON CONFLICT(path) DO UPDATE SET element_count = excluded.element_count");
        defer _ = c.sqlite3_finalize(ins);
        bindText(ins, 1, dest);
        _ = c.sqlite3_bind_int64(ins, 2, now);
        _ = c.sqlite3_bind_int64(ins, 3, count);
        try stepDone(ins);
        try self.exec("COMMIT");
        return dest;
    }

    pub fn touch(self: *Store, path: Path, now: i64) !void { // upsert opened_at = now
        const st = try self.prepare("INSERT INTO files(path, opened_at, element_count) VALUES(?1, ?2, 0) " ++
            "ON CONFLICT(path) DO UPDATE SET opened_at = excluded.opened_at");
        defer _ = c.sqlite3_finalize(st);
        bindText(st, 1, path);
        _ = c.sqlite3_bind_int64(st, 2, now);
        try stepDone(st);
    }

    /// ORDER BY opened_at DESC. Paths are allocated from `gpa` (use an arena or `freeList`).
    pub fn list(self: *Store, gpa: Allocator) ![]FileRecord {
        const st = try self.prepare("SELECT id, path, opened_at, element_count FROM files ORDER BY opened_at DESC, id DESC");
        defer _ = c.sqlite3_finalize(st);
        var out: std.ArrayList(FileRecord) = .empty;
        errdefer {
            for (out.items) |r| gpa.free(r.path);
            out.deinit(gpa);
        }
        while (c.sqlite3_step(st) == c.SQLITE_ROW) {
            const n: usize = @intCast(c.sqlite3_column_bytes(st, 1));
            const p = c.sqlite3_column_text(st, 1)[0..n];
            const path = try gpa.dupe(u8, p);
            errdefer gpa.free(path);
            try out.append(gpa, .{
                .id = @intCast(c.sqlite3_column_int64(st, 0)),
                .path = path,
                .opened_at = c.sqlite3_column_int64(st, 2),
                .element_count = @intCast(c.sqlite3_column_int64(st, 3)),
            });
        }
        return out.toOwnedSlice(gpa);
    }

    pub fn freeList(gpa: Allocator, rows: []FileRecord) void {
        for (rows) |r| gpa.free(r.path);
        gpa.free(rows);
    }

    pub fn readScene(gpa: Allocator, path: Path) ![]u8 { // no db; called on the net thread
        return std.Io.Dir.cwd().readFileAlloc(io(), path, gpa, .limited(256 * 1024 * 1024));
    }

    /// `.excalidraw.md` is Markdown. The canvas receives the drawing JSON only.
    pub fn readDrawing(gpa: Allocator, path: Path) ![]u8 {
        const raw = try readScene(gpa, path);
        if (!std.mem.endsWith(u8, path, ".excalidraw.md")) return raw;
        defer gpa.free(raw);
        return sceneFromMarkdown(gpa, raw);
    }

    /// 1 + max N over drafts/Untitled-N.excalidraw. Returned path is gpa-owned.
    pub fn nextDraftPath(self: *Store) !Path {
        const drafts = try std.fs.path.join(self.gpa, &.{ self.app_data, "drafts" });
        defer self.gpa.free(drafts);
        var d = try std.Io.Dir.openDirAbsolute(io(), drafts, .{ .iterate = true });
        defer d.close(io());
        var max: u32 = 0;
        var it = d.iterate();
        while (try it.next(io())) |e| {
            if (parseDraftN(e.name)) |n| max = @max(max, n);
        }
        return std.fmt.allocPrint(self.gpa, "{s}/drafts/{s}{d}{s}", .{ self.app_data, draft_prefix, max + 1, draft_suffix });
    }

    /// The drafts dir is the source of truth: every Untitled-N file gets a row (opened_at = mtime) if it lacks one.
    fn reconcileDrafts(self: *Store) !void {
        const drafts = try std.fs.path.join(self.gpa, &.{ self.app_data, "drafts" });
        defer self.gpa.free(drafts);
        var d = try std.Io.Dir.openDirAbsolute(io(), drafts, .{ .iterate = true });
        defer d.close(io());
        var it = d.iterate();
        while (try it.next(io())) |e| {
            if (e.kind != .file or parseDraftN(e.name) == null) continue;
            const st = d.statFile(io(), e.name, .{}) catch continue;
            const full = try std.fs.path.join(self.gpa, &.{ drafts, e.name });
            defer self.gpa.free(full);
            const ins = try self.prepare("INSERT OR IGNORE INTO files(path, opened_at, element_count) VALUES(?1, ?2, 0)");
            defer _ = c.sqlite3_finalize(ins);
            bindText(ins, 1, full);
            _ = c.sqlite3_bind_int64(ins, 2, st.mtime.toSeconds());
            try stepDone(ins);
        }
    }

    fn migrate(self: *Store) !void {
        try self.exec("CREATE TABLE IF NOT EXISTS schema_version (version INTEGER NOT NULL)");
        var version: i64 = 0;
        {
            const sel = try self.prepare("SELECT version FROM schema_version LIMIT 1");
            defer _ = c.sqlite3_finalize(sel);
            if (c.sqlite3_step(sel) == c.SQLITE_ROW) {
                version = c.sqlite3_column_int64(sel, 0);
            } else {
                try self.exec("INSERT INTO schema_version(version) VALUES(0)");
            }
        }
        if (version > migrations.len) return error.DbTooNew;
        var i: usize = @intCast(version);
        while (i < migrations.len) : (i += 1) {
            try self.exec("BEGIN");
            errdefer self.exec("ROLLBACK") catch {};
            try self.exec(migrations[i]);
            const up = try self.prepare("UPDATE schema_version SET version = ?1");
            defer _ = c.sqlite3_finalize(up);
            _ = c.sqlite3_bind_int64(up, 1, @intCast(i + 1));
            try stepDone(up);
            try self.exec("COMMIT");
        }
    }

    fn exec(self: *Store, sql: [:0]const u8) !void {
        if (c.sqlite3_exec(self.db, sql.ptr, null, null, null) != c.SQLITE_OK) {
            log.err("sqlite: {s}", .{c.sqlite3_errmsg(self.db)});
            return error.Sqlite;
        }
    }

    fn prepare(self: *Store, sql: [:0]const u8) !*c.sqlite3_stmt {
        var st: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(self.db, sql.ptr, -1, &st, null) != c.SQLITE_OK) {
            log.err("sqlite prepare: {s}", .{c.sqlite3_errmsg(self.db)});
            return error.Sqlite;
        }
        return st.?;
    }

    /// Moves the file, then the history row. Does not replace an existing destination.
    pub fn repath(self: *Store, from: Path, to: Path) !void {
        if (std.mem.eql(u8, from, to)) return;
        if (std.Io.Dir.openFileAbsolute(io(), to, .{})) |f| {
            f.close(io());
            return error.PathAlreadyExists;
        } else |err| if (err != error.FileNotFound) return err;
        try std.Io.Dir.renameAbsolute(from, to, io());
        errdefer std.Io.Dir.renameAbsolute(to, from, io()) catch {};
        const st = try self.prepare("UPDATE files SET path = ?1 WHERE path = ?2");
        defer _ = c.sqlite3_finalize(st);
        bindText(st, 1, to);
        bindText(st, 2, from);
        try stepDone(st);
    }
};

// SQLITE_STATIC (null destructor): the bound slice outlives the statement in every caller.
fn bindText(st: *c.sqlite3_stmt, idx: c_int, s: []const u8) void {
    _ = c.sqlite3_bind_text(st, idx, s.ptr, @intCast(s.len), null);
}

fn stepDone(st: *c.sqlite3_stmt) !void {
    if (c.sqlite3_step(st) != c.SQLITE_DONE) return error.Sqlite;
}

pub const empty_scene = "{\"type\":\"excalidraw\",\"version\":2,\"source\":\"nanodraw\",\"elements\":[],\"appState\":{},\"files\":{}}";

/// `name` is a single file name and keeps `from`'s extension (`.excalidraw.md` stays whole).
pub fn sameDirName(from: []const u8, name: []const u8) error{BadName}!void {
    if (name.len == 0 or name.len > 240) return error.BadName;
    if (std.mem.indexOfAny(u8, name, "/\\\x00") != null) return error.BadName;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.BadName;
    const suf = if (std.mem.endsWith(u8, from, ".excalidraw.md"))
        ".excalidraw.md"
    else
        std.fs.path.extension(from);
    if (suf.len < 2 or !std.mem.endsWith(u8, name, suf) or name.len == suf.len) return error.BadName;
}

/// Creates `path` only when it does not exist. Does not replace an existing file.
pub fn createNew(path: []const u8) !void {
    if (!std.fs.path.isAbsolute(path)) return error.NotAbsolute;
    const f = try std.Io.Dir.createFileAbsolute(io(), path, .{ .exclusive = true });
    errdefer std.Io.Dir.deleteFileAbsolute(io(), path) catch {};
    defer f.close(io());
    try f.writeStreamingAll(io(), empty_scene);
    try f.sync(io());
}

fn fence(md: []const u8, open: []const u8, close: []const u8) ?[]const u8 {
    const at = std.mem.indexOf(u8, md, open) orelse return null;
    const rest = md[at + open.len ..];
    const end = std.mem.indexOf(u8, rest, close) orelse return null;
    return rest[0..end];
}

fn inflateZlib(gpa: Allocator, data: []const u8) ![]u8 {
    var in: std.Io.Reader = .fixed(data);
    var dec: std.compress.flate.Decompress = .init(&in, .zlib, &.{});
    return dec.reader.allocRemaining(gpa, .limited(32 * 1024 * 1024));
}

fn deflateZlib(gpa: Allocator, data: []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    var buf: [4096]u8 = undefined;
    var raw = try std.compress.flate.Compress.Raw.init(&aw.writer, &buf, .zlib);
    try raw.writer.writeAll(data);
    try raw.finish();
    return aw.toOwnedSlice();
}

fn decodeB64(gpa: Allocator, text: []const u8) ![]u8 {
    var stripped: std.ArrayList(u8) = .empty;
    defer stripped.deinit(gpa);
    for (text) |ch| if (!std.ascii.isWhitespace(ch)) try stripped.append(gpa, ch);
    const size = std.base64.standard.Decoder.calcSizeForSlice(stripped.items) catch return error.BadMarkdown;
    const out = try gpa.alloc(u8, size);
    errdefer gpa.free(out);
    std.base64.standard.Decoder.decode(out, stripped.items) catch return error.BadMarkdown;
    return out;
}

pub fn sceneFromMarkdown(gpa: Allocator, md: []const u8) ![]u8 {
    if (fence(md, "```compressed-json\n", "\n```")) |body| {
        const z = try decodeB64(gpa, body);
        defer gpa.free(z);
        return inflateZlib(gpa, z);
    }
    if (fence(md, "```json\n", "\n```")) |body| return gpa.dupe(u8, std.mem.trim(u8, body, " \t\r\n"));
    return error.BadMarkdown;
}

fn textSection(gpa: Allocator, scene: []const u8) ![]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, gpa, scene, .{}) catch return error.BadMarkdown;
    defer parsed.deinit();
    if (parsed.value != .object) return error.BadMarkdown;
    const elements = parsed.value.object.get("elements") orelse return error.BadMarkdown;
    if (elements != .array) return error.BadMarkdown;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (elements.array.items) |el| {
        if (el != .object) continue;
        const kind = el.object.get("type") orelse continue;
        if (kind != .string or !std.mem.eql(u8, kind.string, "text")) continue;
        const text = el.object.get("text") orelse continue;
        const id = el.object.get("id") orelse continue;
        if (text != .string or id != .string or id.string.len == 0) continue;
        for (text.string) |ch| try out.append(gpa, if (ch == '\n' or ch == '\r') ' ' else ch);
        try out.appendSlice(gpa, " ^");
        try out.appendSlice(gpa, id.string);
        try out.append(gpa, '\n');
    }
    return out.toOwnedSlice(gpa);
}

/// Replaces the drawing block and the text-elements section. The rest of the Markdown stays.
pub fn mergeObsidian(gpa: Allocator, md: []const u8, scene: []const u8) ![]u8 {
    const texts = try textSection(gpa, scene);
    defer gpa.free(texts);
    const header = "# Text Elements\n";
    const h = std.mem.indexOf(u8, md, header) orelse return error.BadMarkdown;
    const text_from = h + header.len;
    const pct = std.mem.indexOf(u8, md[text_from..], "%%") orelse return error.BadMarkdown;
    const open_tag = if (std.mem.indexOf(u8, md, "```compressed-json\n") != null) "```compressed-json\n" else "```json\n";
    const open_at = std.mem.indexOf(u8, md, open_tag) orelse return error.BadMarkdown;
    const body_from = open_at + open_tag.len;
    const body = fence(md, open_tag, "\n```") orelse return error.BadMarkdown;
    const body_to = body_from + body.len;

    var owned: ?[]u8 = null;
    defer if (owned) |p| gpa.free(p);
    const payload: []const u8 = if (std.mem.eql(u8, open_tag, "```json\n")) scene else blk: {
        const z = try deflateZlib(gpa, scene);
        defer gpa.free(z);
        const b64 = try gpa.alloc(u8, std.base64.standard.Encoder.calcSize(z.len));
        owned = b64;
        _ = std.base64.standard.Encoder.encode(b64, z);
        break :blk b64;
    };
    if (body_from < text_from + pct) return error.BadMarkdown;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, md[0..text_from]);
    try out.appendSlice(gpa, texts);
    try out.appendSlice(gpa, md[text_from + pct .. body_from]);
    try out.appendSlice(gpa, payload);
    try out.appendSlice(gpa, md[body_to..]);
    return out.toOwnedSlice(gpa);
}

/// tmp + fsync + rename: the file is old or new, never partial.
fn writeAtomic(gpa: Allocator, dest: []const u8, bytes: []const u8) !void {
    const tmp = try std.fmt.allocPrint(gpa, "{s}.tmp", .{dest});
    defer gpa.free(tmp);
    {
        const f = try std.Io.Dir.createFileAbsolute(io(), tmp, .{});
        defer f.close(io());
        errdefer std.Io.Dir.deleteFileAbsolute(io(), tmp) catch {};
        try f.writeStreamingAll(io(), bytes);
        try f.sync(io());
    }
    try std.Io.Dir.renameAbsolute(tmp, dest, io());
}

test "parseDraftN" {
    try std.testing.expectEqual(@as(?u32, 7), parseDraftN("Untitled-7.excalidraw"));
    try std.testing.expectEqual(@as(?u32, null), parseDraftN("Untitled-x.excalidraw"));
    try std.testing.expectEqual(@as(?u32, null), parseDraftN("Untitled-7.excalidraw.tmp"));
    try std.testing.expectEqual(@as(?u32, null), parseDraftN("other.excalidraw"));
}

test "store: draft path monotonic, CRUD, repath, reconcile" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);

    var s = try Store.open(gpa, root);
    defer s.close();

    const p1 = try s.write(.{ .path = null, .row = null }, "{\"a\":1}", 1, 100);
    defer gpa.free(p1);
    const p2 = try s.write(.{ .path = null, .row = null }, "{\"a\":2}", 2, 200);
    defer gpa.free(p2);
    try std.testing.expect(std.mem.endsWith(u8, p1, "Untitled-1.excalidraw"));
    try std.testing.expect(std.mem.endsWith(u8, p2, "Untitled-2.excalidraw"));

    // rewrite same path: idempotent, count updated, still two rows
    const p1b = try s.write(.{ .path = p1, .row = p1 }, "{\"a\":3}", 5, 300);
    defer gpa.free(p1b);
    const scene = try Store.readScene(gpa, p1b);
    defer gpa.free(scene);
    try std.testing.expectEqualStrings("{\"a\":3}", scene);

    try s.touch(p2, 400);
    const rows = try s.list(gpa);
    defer Store.freeList(gpa, rows);
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try std.testing.expectEqualStrings(p2, rows[0].path); // newest opened_at first
    try std.testing.expectEqual(@as(u32, 5), rows[1].element_count);

    // Save As: row moves to the new path
    const target = try std.fmt.allocPrint(gpa, "{s}/saved.excalidraw", .{root});
    defer gpa.free(target);
    const moved = try s.write(.{ .path = target, .row = p1 }, "{}", 0, 500);
    defer gpa.free(moved);
    const rows2 = try s.list(gpa);
    defer Store.freeList(gpa, rows2);
    try std.testing.expectEqual(@as(usize, 2), rows2.len);
    for (rows2) |r| try std.testing.expect(!std.mem.eql(u8, r.path, p1));

    // reconcile: a draft file with no row gets one on the next open
    const orphan = try std.fmt.allocPrint(gpa, "{s}/drafts/Untitled-9.excalidraw", .{root});
    defer gpa.free(orphan);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "drafts/Untitled-9.excalidraw", .data = "{}" });
    s.close();
    s = try Store.open(gpa, root);
    const rows3 = try s.list(gpa);
    defer Store.freeList(gpa, rows3);
    var found = false;
    for (rows3) |r| found = found or std.mem.eql(u8, r.path, orphan);
    try std.testing.expect(found);
    const next = try s.nextDraftPath();
    defer gpa.free(next);
    try std.testing.expect(std.mem.endsWith(u8, next, "Untitled-10.excalidraw"));

    const fresh = try std.fmt.allocPrint(gpa, "{s}/new.excalidraw", .{root});
    defer gpa.free(fresh);
    try createNew(fresh);
    const made = try Store.readScene(gpa, fresh);
    defer gpa.free(made);
    try std.testing.expectEqualStrings(empty_scene, made);
    try std.testing.expectError(error.PathAlreadyExists, createNew(fresh));
    try store_mod_name();
    const renamed = try std.fmt.allocPrint(gpa, "{s}/renamed.excalidraw", .{root});
    defer gpa.free(renamed);
    try s.repath(fresh, renamed);
    const moved_bytes = try Store.readScene(gpa, renamed);
    defer gpa.free(moved_bytes);
    try std.testing.expectEqualStrings(empty_scene, moved_bytes);
    try std.testing.expectError(error.FileNotFound, Store.readScene(gpa, fresh));
    try std.testing.expectError(error.PathAlreadyExists, s.repath(p2, renamed));
}

fn store_mod_name() !void {
    try sameDirName("/d/a.excalidraw", "b.excalidraw");
    try sameDirName("/d/a.excalidraw.md", "b.excalidraw.md");
    try std.testing.expectError(error.BadName, sameDirName("/d/a.excalidraw", "../b.excalidraw"));
    try std.testing.expectError(error.BadName, sameDirName("/d/a.excalidraw", "b.json"));
    try std.testing.expectError(error.BadName, sameDirName("/d/a.excalidraw.md", "b.excalidraw"));
    try std.testing.expectError(error.BadName, sameDirName("/d/a.excalidraw", "."));
}

const obsidian_scene = "{\"type\":\"excalidraw\",\"version\":2,\"elements\":[{\"id\":\"keep\",\"type\":\"text\",\"text\":\"Hello\",\"x\":0,\"y\":0}],\"appState\":{},\"files\":{}}";

test "obsidian markdown round trip keeps the text section and the drawing" {
    const gpa = std.testing.allocator;
    const z = try deflateZlib(gpa, obsidian_scene);
    defer gpa.free(z);
    const b64 = try gpa.alloc(u8, std.base64.standard.Encoder.calcSize(z.len));
    defer gpa.free(b64);
    _ = std.base64.standard.Encoder.encode(b64, z);
    const md = try std.fmt.allocPrint(gpa,
        \\---
        \\excalidraw-plugin: parsed
        \\---
        \\# Text Elements
        \\Hello ^keep
        \\
        \\%%
        \\# Drawing
        \\```compressed-json
        \\{s}
        \\```
        \\%%
    , .{b64});
    defer gpa.free(md);

    const scene = try sceneFromMarkdown(gpa, md);
    defer gpa.free(scene);
    try std.testing.expectEqualStrings(obsidian_scene, scene);

    const next = "{\"type\":\"excalidraw\",\"version\":2,\"elements\":[{\"id\":\"keep\",\"type\":\"text\",\"text\":\"Hello!\",\"x\":1,\"y\":2}],\"appState\":{},\"files\":{}}";
    const merged = try mergeObsidian(gpa, md, next);
    defer gpa.free(merged);
    try std.testing.expect(std.mem.indexOf(u8, merged, "excalidraw-plugin: parsed") != null);
    try std.testing.expect(std.mem.indexOf(u8, merged, "Hello! ^keep") != null);
    try std.testing.expect(std.mem.indexOf(u8, merged, "Hello ^keep") == null);
    const again = try sceneFromMarkdown(gpa, merged);
    defer gpa.free(again);
    try std.testing.expectEqualStrings(next, again);

    const plain = try std.fmt.allocPrint(gpa,
        \\# Text Elements
        \\Hi ^a
        \\
        \\%%
        \\```json
        \\{{"elements":[]}}
        \\```
        \\%%
    , .{});
    defer gpa.free(plain);
    const plain_scene = try sceneFromMarkdown(gpa, plain);
    defer gpa.free(plain_scene);
    try std.testing.expectEqualStrings("{\"elements\":[]}", plain_scene);
}
