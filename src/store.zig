//! Disk + history.db. Single writer (the core thread). SQL stays private to this file.
const std = @import("std");
const assert = std.debug.assert;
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
    pub extern fn sqlite3_column_text(st: *sqlite3_stmt, col: c_int) ?[*]const u8;
};
const log = std.log.scoped(.store);

/// Process-wide Io for plain blocking file/time calls (callable from any thread).
pub fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// An absolute file path.
pub const Path = []const u8;
pub const Doc = struct {
    /// Where the next write lands. Null allocates drafts/Untitled-N on the first write.
    path: ?Path,
    /// The path the history row holds for this doc. Null means the doc has no row yet.
    row: ?Path,
};
/// One history row, as SRS 6.2 defines it.
pub const FileRecord = struct { id: u64, path: Path, opened_at: i64, element_count: u32 };

const migrations = [_][:0]const u8{
    \\CREATE TABLE IF NOT EXISTS files (
    \\  id            INTEGER PRIMARY KEY AUTOINCREMENT,
    \\  path          TEXT NOT NULL UNIQUE,
    \\  opened_at     INTEGER NOT NULL,
    \\  element_count INTEGER NOT NULL DEFAULT 0
    \\);
    \\CREATE INDEX IF NOT EXISTS idx_files_opened_at ON files(opened_at DESC);
};

/// The newest schema this build can apply. A larger stored version was written by a newer app.
const schema_version_max: u32 = migrations.len;

/// A scene file must stay below this size. `readScene` refuses a file that reaches it, so a write
/// must never produce one. It matches the net body limit because scenes carry embedded images.
const scene_size_max: u32 = 256 * 1024 * 1024;

/// The largest drawing inflated from a compressed `.excalidraw.md` block. Markdown writes check it
/// too, because a larger drawing would save and then fail to open.
const markdown_scene_size_max: u32 = 32 * 1024 * 1024;

/// The longest path the history binds or accepts. The OS cannot name a file with a longer path,
/// so a row that holds one is corrupt.
const path_size_max: u32 = std.Io.Dir.max_path_bytes;

/// The history gains a row for every file ever opened and never shrinks. The cap turns a runaway
/// or corrupt table into an error instead of an unbounded allocation.
const history_rows_max: u32 = 100_000;

/// The drafts dir is walked on open and on every new draft. The cap bounds that walk.
const drafts_entries_max: u32 = 100_000;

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
        // An env var can set app_data, and every later dir and file call needs an absolute path.
        if (!std.fs.path.isAbsolute(app_data)) return error.NotAbsolute;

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
        // Busy here means a prepared statement escaped its finalize.
        const rc = c.sqlite3_close(self.db);
        assert(rc == c.SQLITE_OK);
        self.gpa.free(self.app_data);
    }

    /// File first (atomic), then history. Returns the path written (gpa-owned). Idempotent for identical input.
    pub fn write(self: *Store, doc: Doc, bytes: []const u8, count: u32, now: i64) !Path {
        // A zero-byte body would replace a drawing with a file the canvas cannot load.
        if (bytes.len == 0) return error.EmptyScene;
        if (bytes.len >= scene_size_max) return error.SceneTooLarge;
        if (doc.row) |row| assert(std.fs.path.isAbsolute(row));

        const dest = if (doc.path) |p| try self.gpa.dupe(u8, p) else try self.nextDraftPath();
        errdefer self.gpa.free(dest);

        if (std.mem.endsWith(u8, dest, ".excalidraw.md")) {
            if (bytes.len > markdown_scene_size_max) return error.SceneTooLarge;

            const prev = readScene(self.gpa, dest) catch return error.BadMarkdown;
            defer self.gpa.free(prev);

            const merged = try mergeObsidian(self.gpa, prev, bytes);
            defer self.gpa.free(merged);

            if (merged.len >= scene_size_max) return error.SceneTooLarge;
            try writeAtomic(self.gpa, dest, merged);
        } else try writeAtomic(self.gpa, dest, bytes);

        try self.exec("BEGIN");
        errdefer self.exec("ROLLBACK") catch {};

        if (doc.row) |row| if (!std.mem.eql(u8, row, dest)) {
            const del = try self.prepare("DELETE FROM files WHERE path = ?1");
            defer _ = c.sqlite3_finalize(del);

            try bindText(del, 1, dest);
            try stepDone(del);

            const upd = try self.prepare("UPDATE files SET path = ?1 WHERE path = ?2");
            defer _ = c.sqlite3_finalize(upd);

            try bindText(upd, 1, dest);
            try bindText(upd, 2, row);
            try stepDone(upd);
        };

        const ins = try self.prepare("INSERT INTO files(path, opened_at, element_count) VALUES(?1, ?2, ?3) " ++
            "ON CONFLICT(path) DO UPDATE SET element_count = excluded.element_count");
        defer _ = c.sqlite3_finalize(ins);

        try bindText(ins, 1, dest);
        try bindInt(ins, 2, now);
        try bindInt(ins, 3, count);
        try stepDone(ins);
        try self.exec("COMMIT");
        return dest;
    }

    /// Upserts the row with opened_at = now, which moves the file to the top of the list.
    pub fn touch(self: *Store, path: Path, now: i64) !void {
        assert(std.fs.path.isAbsolute(path));

        const st = try self.prepare("INSERT INTO files(path, opened_at, element_count) VALUES(?1, ?2, 0) " ++
            "ON CONFLICT(path) DO UPDATE SET opened_at = excluded.opened_at");
        defer _ = c.sqlite3_finalize(st);

        try bindText(st, 1, path);
        try bindInt(st, 2, now);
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

        var rc = c.sqlite3_step(st);
        // Newest first, so stopping at the cap keeps the newest rows.
        while (rc == c.SQLITE_ROW and out.items.len < history_rows_max) : (rc = c.sqlite3_step(st)) {
            // A bad row is skipped, so one corrupt entry cannot hide the whole history.
            const row = readRow(st) catch |e| switch (e) {
                error.HistoryCorrupt => {
                    log.warn("history: skipped a corrupt row", .{});
                    continue;
                },
                else => return e,
            };
            const path = try gpa.dupe(u8, row.path);
            errdefer gpa.free(path);
            try out.append(gpa, .{ .id = row.id, .path = path, .opened_at = row.opened_at, .element_count = row.element_count });
        }
        if (rc == c.SQLITE_ROW) log.warn("history: showing the newest {d} rows only", .{history_rows_max});
        if (rc != c.SQLITE_DONE and rc != c.SQLITE_ROW) return error.Sqlite;
        return out.toOwnedSlice(gpa);
    }

    /// The db file is outside our control, so every column is range-checked before it becomes a FileRecord. `path` borrows from `st`.
    fn readRow(st: *c.sqlite3_stmt) !FileRecord {
        const id = std.math.cast(u64, c.sqlite3_column_int64(st, 0)) orelse return error.HistoryCorrupt;
        const element_count = std.math.cast(u32, c.sqlite3_column_int64(st, 3)) orelse return error.HistoryCorrupt;
        // Text before bytes is the order sqlite documents for a length that matches the pointer.
        const text = c.sqlite3_column_text(st, 1) orelse return error.Sqlite;
        const path_size = std.math.cast(u32, c.sqlite3_column_bytes(st, 1)) orelse return error.HistoryCorrupt;
        if (path_size > path_size_max) return error.HistoryCorrupt;
        if (!std.fs.path.isAbsolute(text[0..path_size])) return error.HistoryCorrupt;
        return .{ .id = id, .path = text[0..path_size], .opened_at = c.sqlite3_column_int64(st, 2), .element_count = element_count };
    }

    pub fn freeList(gpa: Allocator, rows: []FileRecord) void {
        for (rows) |r| gpa.free(r.path);
        gpa.free(rows);
    }

    /// Uses no db, because the net thread calls it.
    pub fn readScene(gpa: Allocator, path: Path) ![]u8 {
        assert(std.fs.path.isAbsolute(path));

        const bytes = try std.Io.Dir.cwd().readFileAlloc(io(), path, gpa, .limited(scene_size_max));
        // This pairs with the size assert in writeAtomic: the store only writes what it can read back.
        assert(bytes.len < scene_size_max);
        return bytes;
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
        var entries: u32 = 0;
        var it = d.iterate();
        while (try it.next(io())) |e| : (entries += 1) {
            if (entries >= drafts_entries_max) return error.TooManyDrafts;
            if (parseDraftN(e.name)) |n| max = @max(max, n);
        }
        // Draft names are files a user can create, so running out of numbers is an error and not a panic.
        const next = std.math.add(u32, max, 1) catch return error.DraftNumberOverflow;

        const path = try std.fmt.allocPrint(self.gpa, "{s}/drafts/{s}{d}{s}", .{ self.app_data, draft_prefix, next, draft_suffix });
        // reconcileDrafts finds drafts with parseDraftN, so the name built here must parse back to `next`.
        assert(parseDraftN(std.fs.path.basename(path)) == next);
        return path;
    }

    /// The drafts dir is the source of truth: every Untitled-N file gets a row (opened_at = mtime) if it lacks one.
    fn reconcileDrafts(self: *Store) !void {
        const drafts = try std.fs.path.join(self.gpa, &.{ self.app_data, "drafts" });
        defer self.gpa.free(drafts);

        var d = try std.Io.Dir.openDirAbsolute(io(), drafts, .{ .iterate = true });
        defer d.close(io());

        var entries: u32 = 0;
        var it = d.iterate();
        while (try it.next(io())) |e| : (entries += 1) {
            if (entries >= drafts_entries_max) return error.TooManyDrafts;
            if (e.kind != .file) continue;
            if (parseDraftN(e.name) == null) continue;
            // One draft we cannot stat must not stop the app from opening. It gets a row on its next write.
            const st = d.statFile(io(), e.name, .{}) catch continue;

            const full = try std.fs.path.join(self.gpa, &.{ drafts, e.name });
            defer self.gpa.free(full);

            const ins = try self.prepare("INSERT OR IGNORE INTO files(path, opened_at, element_count) VALUES(?1, ?2, 0)");
            defer _ = c.sqlite3_finalize(ins);

            try bindText(ins, 1, full);
            try bindInt(ins, 2, st.mtime.toSeconds());
            try stepDone(ins);
        }
    }

    fn migrate(self: *Store) !void {
        try self.exec("CREATE TABLE IF NOT EXISTS schema_version (version INTEGER NOT NULL)");
        var version: u32 = 0;
        {
            const sel = try self.prepare("SELECT version FROM schema_version LIMIT 1");
            defer _ = c.sqlite3_finalize(sel);

            const rc = c.sqlite3_step(sel);
            if (rc == c.SQLITE_ROW) {
                // The version is read from disk and indexes `migrations`, so a negative or huge value is corrupt.
                version = std.math.cast(u32, c.sqlite3_column_int64(sel, 0)) orelse return error.HistoryCorrupt;
            } else if (rc == c.SQLITE_DONE) {
                try self.exec("INSERT INTO schema_version(version) VALUES(0)");
            } else return error.Sqlite;
        }
        if (version > schema_version_max) return error.DbTooNew;

        var i: u32 = version;
        while (i < schema_version_max) : (i += 1) {
            try self.exec("BEGIN");
            errdefer self.exec("ROLLBACK") catch {};

            try self.exec(migrations[i]);

            const up = try self.prepare("UPDATE schema_version SET version = ?1");
            defer _ = c.sqlite3_finalize(up);

            try bindInt(up, 1, i + 1);
            try stepDone(up);
            try self.exec("COMMIT");
        }
    }

    // The test runner fails on any err log; tests that provoke sqlite errors on purpose need them as warnings.
    fn sqliteLog(comptime fmt: []const u8, args: anytype) void {
        if (@import("builtin").is_test) log.warn(fmt, args) else log.err(fmt, args);
    }

    fn exec(self: *Store, sql: [:0]const u8) !void {
        if (c.sqlite3_exec(self.db, sql.ptr, null, null, null) != c.SQLITE_OK) {
            sqliteLog("sqlite: {s}", .{c.sqlite3_errmsg(self.db)});
            return error.Sqlite;
        }
    }

    fn prepare(self: *Store, sql: [:0]const u8) !*c.sqlite3_stmt {
        var st: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(self.db, sql.ptr, -1, &st, null) != c.SQLITE_OK) {
            sqliteLog("sqlite prepare: {s}", .{c.sqlite3_errmsg(self.db)});
            return error.Sqlite;
        }
        return st.?;
    }

    /// Drops the history row only; the file is the caller's business.
    pub fn forget(self: *Store, path: Path) !void {
        const st = try self.prepare("DELETE FROM files WHERE path = ?1");
        defer _ = c.sqlite3_finalize(st);
        try bindText(st, 1, path);
        try stepDone(st);
    }

    /// Moves the file, then the history row. Does not replace an existing destination.
    pub fn repath(self: *Store, from: Path, to: Path) !void {
        assert(std.fs.path.isAbsolute(from));
        assert(std.fs.path.isAbsolute(to));
        if (std.mem.eql(u8, from, to)) return;
        if (std.Io.Dir.openFileAbsolute(io(), to, .{})) |f| {
            defer f.close(io());
            // A case-only rename on a case-insensitive disk opens the source itself; same dir, so the inode decides.
            const src = try std.Io.Dir.openFileAbsolute(io(), from, .{});
            defer src.close(io());
            if ((try f.stat(io())).inode != (try src.stat(io())).inode) return error.PathAlreadyExists;
        } else |err| if (err != error.FileNotFound) return err;
        try std.Io.Dir.renameAbsolute(from, to, io());
        errdefer std.Io.Dir.renameAbsolute(to, from, io()) catch {};

        try self.exec("BEGIN");
        errdefer self.exec("ROLLBACK") catch {};

        // A stale row for the destination (its file is gone) would break the UNIQUE path.
        const del = try self.prepare("DELETE FROM files WHERE path = ?1");
        defer _ = c.sqlite3_finalize(del);

        try bindText(del, 1, to);
        try stepDone(del);

        const st = try self.prepare("UPDATE files SET path = ?1 WHERE path = ?2");
        defer _ = c.sqlite3_finalize(st);

        try bindText(st, 1, to);
        try bindText(st, 2, from);
        try stepDone(st);
        try self.exec("COMMIT");
    }
};

/// Every bound text is a path. A null destructor is SQLITE_STATIC: sqlite keeps the pointer, and
/// every caller's slice outlives its statement.
fn bindText(st: *c.sqlite3_stmt, idx: c_int, s: []const u8) !void {
    // Callers pass paths the OS has not checked yet, so a long one is an error and not an assert.
    if (s.len > path_size_max) return error.NameTooLong;
    if (c.sqlite3_bind_text(st, idx, s.ptr, @intCast(s.len), null) != c.SQLITE_OK) return error.Sqlite;
}

fn bindInt(st: *c.sqlite3_stmt, idx: c_int, v: i64) !void {
    if (c.sqlite3_bind_int64(st, idx, v) != c.SQLITE_OK) return error.Sqlite;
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

pub fn exists(path: []const u8) bool {
    std.Io.Dir.accessAbsolute(io(), path, .{}) catch |e| return e != error.FileNotFound;
    return true;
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
    return dec.reader.allocRemaining(gpa, .limited(markdown_scene_size_max));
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

/// Tmp + fsync + rename: the file is old or new, never partial.
fn writeAtomic(gpa: Allocator, dest: []const u8, bytes: []const u8) !void {
    assert(std.fs.path.isAbsolute(dest));
    assert(bytes.len > 0);
    // This pairs with the size assert in readScene, which refuses a file that reaches the limit.
    assert(bytes.len < scene_size_max);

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

/// A store over a fresh temp dir. Each test owns one, so no test depends on rows another test wrote.
const TestStore = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    store: Store,

    fn init() !TestStore {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();

        const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        errdefer std.testing.allocator.free(root);

        const store = try Store.open(std.testing.allocator, root);
        return .{ .tmp = tmp, .root = root, .store = store };
    }

    fn deinit(t: *TestStore) void {
        t.store.close();
        std.testing.allocator.free(t.root);
        t.tmp.cleanup();
    }

    /// Opens the new handle before closing the old one, so a failed open still leaves `t` whole for deinit.
    fn reopen(t: *TestStore) !void {
        const store = try Store.open(std.testing.allocator, t.root);
        t.store.close();
        t.store = store;
    }

    fn path(t: *const TestStore, name: []const u8) ![]u8 {
        return std.fmt.allocPrint(std.testing.allocator, "{s}/{s}", .{ t.root, name });
    }
};

// Only the exact Untitled-N.excalidraw shape counts as a draft, so tmp files and other names never claim a number.
test "parseDraftN" {
    try std.testing.expectEqual(@as(?u32, 7), parseDraftN("Untitled-7.excalidraw"));
    try std.testing.expectEqual(@as(?u32, null), parseDraftN("Untitled-x.excalidraw"));
    try std.testing.expectEqual(@as(?u32, null), parseDraftN("Untitled-7.excalidraw.tmp"));
    try std.testing.expectEqual(@as(?u32, null), parseDraftN("other.excalidraw"));
}

// Each new draft takes the next number, so two drafts never share a file.
test "store: new drafts get monotonic Untitled-N paths" {
    const gpa = std.testing.allocator;
    var t = try TestStore.init();
    defer t.deinit();

    const p1 = try t.store.write(.{ .path = null, .row = null }, "{\"a\":1}", 1, 100);
    defer gpa.free(p1);

    const p2 = try t.store.write(.{ .path = null, .row = null }, "{\"a\":2}", 2, 200);
    defer gpa.free(p2);

    try std.testing.expect(std.mem.endsWith(u8, p1, "Untitled-1.excalidraw"));
    try std.testing.expect(std.mem.endsWith(u8, p2, "Untitled-2.excalidraw"));
}

// Rewriting a path replaces its bytes and count in place, and only touch moves a row to the top.
test "store: rewrite updates the file and count, touch reorders the list" {
    const gpa = std.testing.allocator;
    var t = try TestStore.init();
    defer t.deinit();

    const p1 = try t.store.write(.{ .path = null, .row = null }, "{\"a\":1}", 1, 100);
    defer gpa.free(p1);

    const p2 = try t.store.write(.{ .path = null, .row = null }, "{\"a\":2}", 2, 200);
    defer gpa.free(p2);

    const p1b = try t.store.write(.{ .path = p1, .row = p1 }, "{\"a\":3}", 5, 300);
    defer gpa.free(p1b);

    const scene = try Store.readScene(gpa, p1b);
    defer gpa.free(scene);

    try std.testing.expectEqualStrings("{\"a\":3}", scene);

    try t.store.touch(p2, 400);

    const rows = try t.store.list(gpa);
    defer Store.freeList(gpa, rows);

    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try std.testing.expectEqualStrings(p2, rows[0].path);
    try std.testing.expectEqual(@as(u32, 5), rows[1].element_count);
}

// Save As moves the history row to the new path instead of leaving the old row behind.
test "store: save as moves the history row" {
    const gpa = std.testing.allocator;
    var t = try TestStore.init();
    defer t.deinit();

    const p1 = try t.store.write(.{ .path = null, .row = null }, "{\"a\":1}", 1, 100);
    defer gpa.free(p1);

    const p2 = try t.store.write(.{ .path = null, .row = null }, "{\"a\":2}", 2, 200);
    defer gpa.free(p2);

    const target = try t.path("saved.excalidraw");
    defer gpa.free(target);

    const moved = try t.store.write(.{ .path = target, .row = p1 }, "{}", 0, 500);
    defer gpa.free(moved);

    const rows = try t.store.list(gpa);
    defer Store.freeList(gpa, rows);

    try std.testing.expectEqual(@as(usize, 2), rows.len);
    for (rows) |r| try std.testing.expect(!std.mem.eql(u8, r.path, p1));
}

// A draft file with no row gets one on the next open, and the next draft number skips past it.
test "store: reopen reconciles an orphan draft" {
    const gpa = std.testing.allocator;
    var t = try TestStore.init();
    defer t.deinit();

    const orphan = try t.path("drafts/Untitled-9.excalidraw");
    defer gpa.free(orphan);

    try t.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "drafts/Untitled-9.excalidraw", .data = "{}" });
    try t.reopen();

    const rows = try t.store.list(gpa);
    defer Store.freeList(gpa, rows);

    var found = false;
    for (rows) |r| found = found or std.mem.eql(u8, r.path, orphan);
    try std.testing.expect(found);

    const next = try t.store.nextDraftPath();
    defer gpa.free(next);

    try std.testing.expect(std.mem.endsWith(u8, next, "Untitled-10.excalidraw"));
}

// createNew writes the empty scene and refuses to replace a file that already exists.
test "store: createNew writes the empty scene once" {
    const gpa = std.testing.allocator;
    var t = try TestStore.init();
    defer t.deinit();

    const fresh = try t.path("new.excalidraw");
    defer gpa.free(fresh);

    try createNew(fresh);

    const made = try Store.readScene(gpa, fresh);
    defer gpa.free(made);

    try std.testing.expectEqualStrings(empty_scene, made);
    try std.testing.expectError(error.PathAlreadyExists, createNew(fresh));
}

// repath moves the bytes to the new name and refuses to replace an existing destination.
test "store: repath moves the file and refuses to replace" {
    const gpa = std.testing.allocator;
    var t = try TestStore.init();
    defer t.deinit();

    const fresh = try t.path("new.excalidraw");
    defer gpa.free(fresh);

    try createNew(fresh);

    const renamed = try t.path("renamed.excalidraw");
    defer gpa.free(renamed);

    try t.store.repath(fresh, renamed);

    const moved_bytes = try Store.readScene(gpa, renamed);
    defer gpa.free(moved_bytes);

    try std.testing.expectEqualStrings(empty_scene, moved_bytes);
    try std.testing.expectError(error.FileNotFound, Store.readScene(gpa, fresh));

    const other = try t.store.write(.{ .path = null, .row = null }, "{}", 0, 100);
    defer gpa.free(other);

    try std.testing.expectError(error.PathAlreadyExists, t.store.repath(other, renamed));

    // A stale history row at the destination must not block the move.
    const ghost = try t.path("ghost.excalidraw");
    defer gpa.free(ghost);

    const g = try t.store.write(.{ .path = ghost, .row = null }, "{}", 0, 100);
    defer gpa.free(g);

    try std.Io.Dir.deleteFileAbsolute(io(), ghost);
    try t.store.repath(renamed, ghost);

    // A case-only rename is allowed (a plain rename on a case-sensitive disk).
    const upper = try t.path("GHOST.excalidraw");
    defer gpa.free(upper);

    try t.store.repath(ghost, upper);
}

// sameDirName accepts a bare name with the same extension and rejects traversal or a changed extension.
test "sameDirName keeps the extension and rejects path parts" {
    try sameDirName("/d/a.excalidraw", "b.excalidraw");
    try sameDirName("/d/a.excalidraw.md", "b.excalidraw.md");
    try std.testing.expectError(error.BadName, sameDirName("/d/a.excalidraw", "../b.excalidraw"));
    try std.testing.expectError(error.BadName, sameDirName("/d/a.excalidraw", "b.json"));
    try std.testing.expectError(error.BadName, sameDirName("/d/a.excalidraw.md", "b.excalidraw"));
    try std.testing.expectError(error.BadName, sameDirName("/d/a.excalidraw", "."));
}

// A zero-byte save is refused before it can replace a drawing on disk.
test "store: write refuses an empty scene and keeps the old file" {
    const gpa = std.testing.allocator;
    var t = try TestStore.init();
    defer t.deinit();

    const p = try t.store.write(.{ .path = null, .row = null }, "{\"a\":1}", 1, 100);
    defer gpa.free(p);

    try std.testing.expectError(error.EmptyScene, t.store.write(.{ .path = p, .row = p }, "", 0, 200));

    const scene = try Store.readScene(gpa, p);
    defer gpa.free(scene);

    try std.testing.expectEqualStrings("{\"a\":1}", scene);
}

// History rows come from disk, so a row that breaks the FileRecord contract is an error and not a panic.
test "store: list skips corrupt history rows" {
    const gpa = std.testing.allocator;
    var t = try TestStore.init();
    defer t.deinit();

    try t.store.exec("INSERT INTO files(path, opened_at, element_count) VALUES('/a.excalidraw', 0, -1)");
    try t.store.exec("INSERT INTO files(path, opened_at, element_count) VALUES('relative.excalidraw', 1, 0)");
    try t.store.exec("INSERT INTO files(path, opened_at, element_count) VALUES('/ok.excalidraw', 2, 3)");
    const rows = try t.store.list(gpa);
    defer Store.freeList(gpa, rows);
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    try std.testing.expectEqualStrings("/ok.excalidraw", rows[0].path);
}

test "store: list over the row cap returns the newest rows" {
    const gpa = std.testing.allocator;
    var t = try TestStore.init();
    defer t.deinit();

    try t.store.exec("WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 100001) INSERT INTO files(path, opened_at, element_count) SELECT '/f' || i, i, 0 FROM n");
    const rows = try t.store.list(gpa);
    defer Store.freeList(gpa, rows);
    try std.testing.expectEqual(@as(usize, history_rows_max), rows.len);
    try std.testing.expectEqualStrings("/f100001", rows[0].path);
}

test "store: list fails when the table is gone, and open rejects a non-database file" {
    const gpa = std.testing.allocator;
    var t = try TestStore.init();
    defer t.deinit();

    try t.store.exec("DROP TABLE files");
    try std.testing.expectError(error.Sqlite, t.store.list(gpa));

    var bad = std.testing.tmpDir(.{});
    defer bad.cleanup();
    try bad.dir.writeFile(std.testing.io, .{ .sub_path = "history.db", .data = "this is not a database, just text, padded out well past one hundred bytes so sqlite reads a header and rejects it." });
    const root = try bad.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);
    try std.testing.expect(std.meta.isError(Store.open(gpa, root)));
}

// The stored schema version is range-checked, so a negative or future version fails the open cleanly.
test "store: open rejects a schema version it cannot apply" {
    const gpa = std.testing.allocator;
    var t = try TestStore.init();
    defer t.deinit();

    try t.store.exec("UPDATE schema_version SET version = -1");
    try std.testing.expectError(error.HistoryCorrupt, Store.open(gpa, t.root));
    try t.store.exec("UPDATE schema_version SET version = 99");
    try std.testing.expectError(error.DbTooNew, Store.open(gpa, t.root));
    try std.testing.expectError(error.NotAbsolute, Store.open(gpa, "relative"));
}

// A draft numbered at the u32 limit ends numbering with an error instead of an overflow panic.
test "store: draft number overflow is an error" {
    var t = try TestStore.init();
    defer t.deinit();

    try t.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "drafts/Untitled-4294967295.excalidraw", .data = "{}" });
    try std.testing.expectError(error.DraftNumberOverflow, t.store.nextDraftPath());
}

const obsidian_scene = "{\"type\":\"excalidraw\",\"version\":2,\"elements\":[{\"id\":\"keep\",\"type\":\"text\",\"text\":\"Hello\",\"x\":0,\"y\":0}],\"appState\":{},\"files\":{}}";

// A merge rewrites only the text section and the drawing block, and both fence styles read back.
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
