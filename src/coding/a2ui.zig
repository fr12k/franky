//! A2UI (Agent-to-User Interface) — PoC integration.
//!
//! Spec: https://a2ui.org/specification/v1.0-a2ui/ (v1.0).
//!
//! Scope of this PoC:
//!   - One logical surface ("main"), created implicitly when the model
//!     emits its first `createSurface` message via the `a2ui_render`
//!     tool (spec §"an agent may skip createSurface if it knows of a
//!     preexisting surface").
//!   - `updateComponents` (full-replace semantics per surface: each
//!     batch replaces the whole adjacency list — simple and
//!     convergence-friendly for a PoC) and `updateDataModel`
//!     (deep-merge into the surface data model).
//!   - Catalog: Column, Row, Text, Button, TextField, CheckBox, Card.
//!   - Host-side projection: `upsertComponents` / `removeComponents`
//!     let the proxy inject UI (e.g. tool-permission forms per plan
//!     §4.4) without going through the LLM tool path.
//!   - Dynamic strings: plain string or `{ "@path": "/json/pointer" }`.
//!     `@call` function bindings are NOT supported (rejected).
//!   - Two-way binding is renderer-local per spec; state reaches the
//!     agent only via `action` messages (`POST /a2ui/action`), which
//!     are appended to the transcript as user messages and drive a
//!     normal agent turn.
//!
//! Threading: `Session.state` / `Session.version` are guarded by
//! `mutex`. The tool worker thread mutates; HTTP connection threads
//! read/broadcast. `broadcast_fn` is invoked WITHOUT the mutex held.

const std = @import("std");

pub const surface_id = "main";

/// Plan 4.2 — replay ring capacity for `/a2ui/events` reconnects.
/// Each accepted envelope is stored serialized so a stale
/// `Last-Event-ID` can be replayed; older than the ring falls back
/// to a full snapshot.
pub const replay_ring_capacity: usize = 1024;

/// Callback the session uses to fan a fully-rendered SSE frame out to
/// `/a2ui/events` subscribers. `userdata` is the proxy `Session`.
pub const BroadcastFn = *const fn (userdata: *anyopaque, frame: []const u8) void;

/// Plan 4.2 — one A2UI surface: its component adjacency list +
/// reactive data model. Keyed by surfaceId in `Session.surfaces`.
const Surface = struct {
    /// Raw `components` array from the most recent accepted
    /// `updateComponents` batch. `null` until the first batch.
    state: ?std.json.Value = null,
    /// Deep-merged `updateDataModel` payloads.
    data_model: std.json.Value = .null,

    fn deinit(self: *Surface, allocator: std.mem.Allocator) void {
        if (self.state) |*s| freeCopy(allocator, s.*);
        freeCopy(allocator, self.data_model);
    }
};

/// One replay-ring entry: the fully-stamped SSE frame
/// (`id:/event:/data:`) for an accepted envelope.
const ReplayFrame = struct {
    id: u64,
    frame: []u8,
};

pub const Session = struct {
    allocator: std.mem.Allocator,
    /// Plan 4.2 — surface registry. `"main"` is created lazily on
    /// first use so existing callers (single-surface PoC) keep
    /// working without an explicit createSurface.
    surfaces: std.StringHashMapUnmanaged(Surface) = .empty,
    /// Monotonic version, bumped on every accepted mutation. Used as
    /// the SSE event id for `Last-Event-ID` reconnects.
    version: u64 = 0,
    /// Plan 4.2 — replay ring of recent stamped frames keyed by
    /// `id % replay_ring_capacity`.
    replay_ring: [replay_ring_capacity]?ReplayFrame = @splat(null),
    mutex: std.Io.Mutex = .init,
    broadcast_fn: ?BroadcastFn = null,
    broadcast_userdata: ?*anyopaque = null,
    /// Io handle captured at init for `lockUncancelable` (mutex lock
    /// needs an Io in 0.17). The proxy passes its loop Io.
    io: std.Io,

    pub fn init(allocator: std.mem.Allocator, io: std.Io) Session {
        return .{ .allocator = allocator, .io = io };
    }

    pub fn deinit(self: *Session) void {
        var it = self.surfaces.iterator();
        while (it.next()) |e| {
            self.allocator.free(e.key_ptr.*);
            e.value_ptr.deinit(self.allocator);
        }
        self.surfaces.deinit(self.allocator);
        for (self.replay_ring[0..]) |maybe| {
            if (maybe) |f| self.allocator.free(f.frame);
        }
    }

    /// Fetch or create the surface for `sid`. Caller holds the mutex.
    /// getOrPut does NOT consume the key on found_existing, so the
    /// dupe is freed on that path (same pattern as mergeJson).
    fn surfaceLocked(self: *Session, sid: []const u8) !*Surface {
        const duped = try self.allocator.dupe(u8, sid);
        const gop = try self.surfaces.getOrPut(self.allocator, duped);
        if (gop.found_existing) {
            self.allocator.free(duped);
        } else {
            gop.value_ptr.* = .{};
        }
        return gop.value_ptr;
    }

    pub fn setBroadcast(self: *Session, userdata: *anyopaque, f: BroadcastFn) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.broadcast_userdata = userdata;
        self.broadcast_fn = f;
    }

    // ── tool-side mutation ────────────────────────────────────────

    /// Apply one agent→renderer envelope (a single message object with
    /// exactly one of `createSurface` / `updateComponents` /
    /// `updateDataModel` / `deleteSurface`). Validates, mutates,
    /// broadcasts the same envelope to live subscribers.
    ///
    /// On validation failure returns an allocated, LLM-facing error
    /// string (JSON, spec §standard validation error format). On
    /// success returns null.
    /// Validation error strings are allocated on `allocator` and
    /// owned by the caller (the tool frees them after copying into
    /// the tool-result message). Intermediate validation strings use
    /// an internal arena.
    pub fn applyEnvelope(self: *Session, allocator: std.mem.Allocator, env: std.json.Value) !?[]u8 {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const a = arena.allocator();

        if (env != .object) return try validationError(allocator, "VALIDATION_FAILED", "/", "envelope must be a JSON object");
        const obj = env.object;

        if (obj.get("createSurface")) |cs| {
            // Plan 4.2 — surfaces are created lazily; createSurface is
            // an explicit (idempotent) registration + shape validation.
            if (cs != .object) return try validationError(allocator, "VALIDATION_FAILED", "/createSurface", "createSurface must be an object");
            const sid: []const u8 = if (cs.object.get("surfaceId")) |v| blk: {
                if (v != .string or v.string.len == 0)
                    return try validationError(allocator, "VALIDATION_FAILED", "/createSurface/surfaceId", "surfaceId must be a non-empty string");
                break :blk v.string;
            } else surface_id;
            self.mutex.lockUncancelable(self.io);
            _ = try self.surfaceLocked(sid);
            self.mutex.unlock(self.io);
            return null; // nothing to broadcast — no content yet
        }

        if (obj.get("updateComponents")) |uc| {
            if (uc != .object) return try validationError(allocator, "VALIDATION_FAILED", "/updateComponents", "updateComponents must be an object");
            const sid: []const u8 = switch (try a2uiSurfaceId(allocator, uc, "/updateComponents")) {
                .none => surface_id,
                .ok => |s| s,
                .err => |e| return e,
            };
            const comps = uc.object.get("components") orelse
                return try validationError(allocator, "VALIDATION_FAILED", "/updateComponents/components", "missing components array");
            if (comps != .array) return try validationError(allocator, "VALIDATION_FAILED", "/updateComponents/components", "components must be an array");
            if (try validateComponents(a, comps.array.items)) |err_msg| return try allocator.dupe(u8, err_msg);

            if (try validateGraph(a, &.{}, comps.array.items)) |err_msg| return try allocator.dupe(u8, err_msg);

            self.mutex.lockUncancelable(self.io);
            const ver = locked: {
                defer self.mutex.unlock(self.io);
                const model = if (self.surfaces.getPtr(sid)) |surf| surf.data_model else .null;
                if (try validateTableData(a, comps.array.items, model, null)) |err_msg|
                    return try allocator.dupe(u8, err_msg);
                const surf = try self.surfaceLocked(sid);
                const copy = try deepCopy(self.allocator, comps);
                if (surf.state) |*s| freeCopy(self.allocator, s.*);
                surf.state = copy;
                self.version += 1;
                break :locked self.version;
            };
            try self.broadcast(allocator, "updateComponents", env, ver);
            return null;
        }

        if (obj.get("updateDataModel")) |udm| {
            if (udm != .object) return try validationError(allocator, "VALIDATION_FAILED", "/updateDataModel", "updateDataModel must be an object");
            const sid: []const u8 = switch (try a2uiSurfaceId(allocator, udm, "/updateDataModel")) {
                .none => surface_id,
                .ok => |s| s,
                .err => |e| return e,
            };
            const data = udm.object.get("data") orelse
                return try validationError(allocator, "VALIDATION_FAILED", "/updateDataModel/data", "missing data object");
            if (data != .object) return try validationError(allocator, "VALIDATION_FAILED", "/updateDataModel/data", "data must be an object");

            self.mutex.lockUncancelable(self.io);
            const ver = locked: {
                defer self.mutex.unlock(self.io);
                const surf = try self.surfaceLocked(sid);
                if (surf.state) |state| {
                    if (try validateTableData(a, state.array.items, surf.data_model, data)) |err_msg|
                        return try allocator.dupe(u8, err_msg);
                }
                try mergeJson(self.allocator, &surf.data_model, data);
                self.version += 1;
                break :locked self.version;
            };
            try self.broadcast(allocator, "updateDataModel", env, ver);
            return null;
        }

        if (obj.get("appendDataModel")) |adm| {
            // Plan 7.2 franky extension: append `delta` (a string) to
            // the string at `path` (RFC 6901) in the surface data
            // model, creating it when missing. Broadcast verbatim —
            // the renderer applies the same append, so streaming text
            // costs O(delta) per event instead of O(accumulated).
            if (adm != .object) return try validationError(allocator, "VALIDATION_FAILED", "/appendDataModel", "appendDataModel must be an object");
            const sid: []const u8 = switch (try a2uiSurfaceId(allocator, adm, "/appendDataModel")) {
                .none => surface_id,
                .ok => |s| s,
                .err => |e| return e,
            };
            const path_v = adm.object.get("path") orelse
                return try validationError(allocator, "VALIDATION_FAILED", "/appendDataModel/path", "missing path (JSON pointer to a string)");
            if (path_v != .string or path_v.string.len == 0 or path_v.string[0] != '/' or
                !validBoundPointer(path_v.string))
                return try validationError(allocator, "VALIDATION_FAILED", "/appendDataModel/path", "path must be a valid absolute JSON pointer (\"/...\") without prototype-chain segments");
            const delta_v = adm.object.get("delta") orelse
                return try validationError(allocator, "VALIDATION_FAILED", "/appendDataModel/delta", "missing delta string");
            if (delta_v != .string)
                return try validationError(allocator, "VALIDATION_FAILED", "/appendDataModel/delta", "delta must be a string");

            self.mutex.lockUncancelable(self.io);
            const ver = locked: {
                defer self.mutex.unlock(self.io);
                const surf = try self.surfaceLocked(sid);
                if (surf.state) |state| for (state.array.items) |c| {
                    const table = tableBinding(c) orelse continue;
                    if (std.mem.startsWith(u8, path_v.string, table) and
                        (path_v.string.len == table.len or path_v.string[table.len] == '/'))
                        return validationError(allocator, "VALIDATION_FAILED", "/appendDataModel/path", "use updateDataModel to set DataTable rows");
                };
                // Convert internal append errors into an LLM-facing
                // validation error so the model can self-correct instead
                // of breaking the tool call (spec: prompt–generate–validate).
                pointerAppendString(self.allocator, &surf.data_model, path_v.string, delta_v.string) catch |e| {
                    return try validationError(allocator, "VALIDATION_FAILED", "/appendDataModel/path", switch (e) {
                        error.TypeMismatch => "path points at a non-string value",
                        error.InvalidPath => "path traverses into a non-object value",
                        error.PathTooDeep => "path exceeds the maximum depth",
                        else => "failed to append at path",
                    });
                };
                self.version += 1;
                break :locked self.version;
            };
            try self.broadcast(allocator, "appendDataModel", env, ver);
            return null;
        }

        if (obj.get("deleteSurface")) |ds| {
            const sid: []const u8 = if (ds == .object) switch (try a2uiSurfaceId(allocator, ds, "/deleteSurface")) {
                .none => surface_id,
                .ok => |s| s,
                .err => |e| return e,
            } else surface_id;
            self.mutex.lockUncancelable(self.io);
            if (self.surfaces.getPtr(sid)) |surf| {
                surf.deinit(self.allocator);
                surf.* = .{};
            }
            self.version += 1;
            const ver = self.version;
            self.mutex.unlock(self.io);
            try self.broadcast(allocator, "deleteSurface", env, ver);
            return null;
        }

        return try validationError(allocator, "VALIDATION_FAILED", "/", "envelope must contain exactly one of createSurface, updateComponents, updateDataModel, appendDataModel, deleteSurface");
    }

    // ── renderer-side snapshots ───────────────────────────────────

    /// Serialize the full surface registry + data models for a
    /// reconnecting renderer:
    /// `{"version": N, "surfaces": {"main": {"components": [...],
    /// "dataModel": {...}}, ...}}`. Caller owns the returned slice.
    /// Plan 4.2 — multi-surface; `renderSnapshotJson("main")` below
    /// keeps the single-surface shape for the existing renderer.
    pub fn renderSnapshotAllJson(self: *Session, allocator: std.mem.Allocator) ![]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var out: std.Io.Writer.Allocating = std.Io.Writer.Allocating.init(allocator);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{
            .writer = &out.writer,
            .options = .{},
        };
        try jw.beginObject();
        try jw.objectField("version");
        try jw.write(self.version);
        try jw.objectField("surfaces");
        try jw.beginObject();
        var it = self.surfaces.iterator();
        while (it.next()) |e| {
            try jw.objectField(e.key_ptr.*);
            try writeSurfaceJson(&jw, e.value_ptr);
        }
        try jw.endObject();
        try jw.endObject();
        return try out.toOwnedSlice();
    }

    /// Single-surface snapshot (back-compat for the current renderer):
    /// `{"version": N, "surfaceId": sid, "components": [...],
    /// "dataModel": {...}}`.
    pub fn renderSnapshotJson(self: *Session, allocator: std.mem.Allocator) ![]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var out: std.Io.Writer.Allocating = std.Io.Writer.Allocating.init(allocator);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{
            .writer = &out.writer,
            .options = .{},
        };
        try jw.beginObject();
        try jw.objectField("version");
        try jw.write(self.version);
        try jw.objectField("surfaceId");
        try jw.write(surface_id);
        if (self.surfaces.getPtr(surface_id)) |surf| {
            try jw.objectField("components");
            if (surf.state) |s| {
                try jw.write(s);
            } else {
                try jw.beginArray();
                try jw.endArray();
            }
            try jw.objectField("dataModel");
            try jw.write(surf.data_model);
        } else {
            try jw.objectField("components");
            try jw.beginArray();
            try jw.endArray();
            try jw.objectField("dataModel");
            try jw.write(@as(std.json.Value, .null));
        }
        try jw.endObject();
        return try out.toOwnedSlice();
    }

    fn writeSurfaceJson(jw: *std.json.Stringify, surf: *const Surface) !void {
        try jw.beginObject();
        try jw.objectField("components");
        if (surf.state) |s| {
            try jw.write(s);
        } else {
            try jw.beginArray();
            try jw.endArray();
        }
        try jw.objectField("dataModel");
        try jw.write(surf.data_model);
        try jw.endObject();
    }

    pub fn currentVersion(self: *Session) u64 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.version;
    }

    /// Deep-copy of the `"main"` surface's component adjacency list
    /// (or null when no `updateComponents` has landed yet). Caller
    /// frees with `freeCopy`. Used by the proxy's host-side
    /// projections to inspect the surface (e.g. locate the "root"
    /// children list). Multi-surface callers should use
    /// `renderSnapshotAllJson`.
    pub fn snapshotComponents(self: *Session, allocator: std.mem.Allocator) !?std.json.Value {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const surf = self.surfaces.getPtr(surface_id) orelse return null;
        const s = surf.state orelse return null;
        return try deepCopy(allocator, s);
    }

    // ── plan 4.2: replay ring ─────────────────────────────────────

    /// Store a fully-stamped SSE frame in the replay ring. Caller
    /// holds no lock; we take it. `frame` is deep-copied.
    fn replayPush(self: *Session, id: u64, frame: []const u8) !void {
        const copy = try self.allocator.dupe(u8, frame);
        self.mutex.lockUncancelable(self.io);
        const slot: usize = @intCast(id % replay_ring_capacity);
        if (self.replay_ring[slot]) |old| self.allocator.free(old.frame);
        self.replay_ring[slot] = .{ .id = id, .frame = copy };
        self.mutex.unlock(self.io);
    }

    /// Oldest event id still in the ring (1-based).
    pub fn oldestVersion(self: *Session) u64 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.version > replay_ring_capacity)
            return self.version - replay_ring_capacity;
        return 1;
    }

    /// Append every frame with `id > last_event_id` to `out` (in
    /// order). Returns false when the requested range has fallen out
    /// of the ring — the caller should send a full snapshot instead.
    pub fn replaySince(self: *Session, last_event_id: u64, out: *std.Io.Writer.Allocating) !bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const oldest: u64 = if (self.version > replay_ring_capacity) self.version - replay_ring_capacity else 1;
        if (last_event_id + 1 < oldest and self.version > last_event_id) return false;
        var id = last_event_id + 1;
        while (id <= self.version) : (id += 1) {
            const slot: usize = @intCast(id % replay_ring_capacity);
            if (self.replay_ring[slot]) |f| {
                if (f.id == id) try out.writer.writeAll(f.frame);
            }
        }
        return true;
    }

    /// Host-side component projection (§4.3 translator seed): inject
    /// or replace components in the surface adjacency list without
    /// going through the LLM tool path. Used by the proxy to render
    /// `tool_permission_request` events as A2UI forms. The batch is
    /// validated (with per-id upsert semantics) and broadcast as a
    /// regular `updateComponents` envelope, so renderers just apply
    /// their normal upsert.
    pub fn upsertComponents(self: *Session, allocator: std.mem.Allocator, components: []const u8) !?[]u8 {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var parsed = try std.json.parseFromSlice(std.json.Value, a, components, .{});
        defer parsed.deinit();
        if (parsed.value != .array)
            return try validationError(allocator, "VALIDATION_FAILED", "/components", "components must be an array");

        if (try validateComponents(a, parsed.value.array.items)) |err_msg|
            return try allocator.dupe(u8, err_msg);

        self.mutex.lockUncancelable(self.io);
        const ver, const payload = locked: {
            defer self.mutex.unlock(self.io);
            const surf = try self.surfaceLocked(surface_id);
            const existing = if (surf.state) |state| state.array.items else &.{};
            if (try validateGraph(a, existing, parsed.value.array.items)) |err_msg|
                return try allocator.dupe(u8, err_msg);
            if (try validateTableData(a, parsed.value.array.items, surf.data_model, null)) |err_msg|
                return try allocator.dupe(u8, err_msg);
            try upsertListLocked(self, surf, parsed.value.array.items);
            self.version += 1;
            break :locked .{ self.version, try std.json.Stringify.valueAlloc(allocator, surf.state.?, .{}) };
        };
        defer allocator.free(payload);

        const env = try std.fmt.allocPrint(allocator, "{{\"updateComponents\":{{\"surfaceId\":\"{s}\",\"components\":{s}}}}}", .{ surface_id, payload });
        defer allocator.free(env);
        try self.broadcastRaw(allocator, "updateComponents", env, ver);
        return null;
    }

    /// Host-side removal of components by id (e.g. a resolved
    /// permission card). Children lists referencing removed ids are
    /// pruned. Broadcast as a full-list `updateComponents` envelope.
    pub fn removeComponents(self: *Session, allocator: std.mem.Allocator, ids: []const []const u8) !void {
        self.mutex.lockUncancelable(self.io);
        const surf = try self.surfaceLocked(surface_id);
        if (surf.state != null and ids.len > 0) {
            var list = surf.state.?.array;
            // Drop the entries themselves.
            var i: usize = 0;
            while (i < list.items.len) {
                const c = list.items[i];
                const id_v = if (c == .object) c.object.get("id") else null;
                const hit = if (id_v != null and id_v.? == .string) containsId(ids, id_v.?.string) else false;
                if (hit) {
                    freeCopy(self.allocator, c);
                    _ = list.orderedRemove(i);
                } else {
                    i += 1;
                }
            }
            // Prune dangling child references. NOTE: mutate the
            // `children` ArrayList through the `getPtr` pointer — a
            // copied struct would leave the in-tree list with a stale
            // length and corrupt subsequent serialization.
            for (list.items) |*c| {
                if (c.* != .object) continue;
                if (c.object.getPtr("children")) |ch| {
                    if (ch.* == .array) {
                        const kids = &ch.array;
                        var k: usize = 0;
                        while (k < kids.items.len) {
                            const kid = kids.items[k];
                            const dangling = if (kid == .string) containsId(ids, kid.string) else false;
                            if (dangling) {
                                freeCopy(self.allocator, kid);
                                _ = kids.orderedRemove(k);
                            } else {
                                k += 1;
                            }
                        }
                    }
                }
                if (c.object.getPtr("child")) |ch| {
                    if (ch.* == .string and containsId(ids, ch.string)) {
                        freeCopy(self.allocator, ch.*);
                        _ = c.object.orderedRemove("child");
                    }
                }
            }
            surf.state = .{ .array = list };
        }
        self.version += 1;
        const ver = self.version;
        var payload: ?[]u8 = null;
        if (surf.state) |st|
            payload = try std.json.Stringify.valueAlloc(allocator, st, .{});
        self.mutex.unlock(self.io);
        defer if (payload) |p| allocator.free(p);

        const env = try std.fmt.allocPrint(allocator, "{{\"updateComponents\":{{\"surfaceId\":\"{s}\",\"components\":{s}}}}}", .{ surface_id, payload orelse "[]" });
        defer allocator.free(env);
        try self.broadcastRaw(allocator, "updateComponents", env, ver);
    }

    /// Server-side guard for `/a2ui/action`: under the surface
    /// mutex, verify that `sid` + `source_cid` refer to a present
    /// Button component whose `action.event.name` equals `name`.
    /// Returns true when the button exists and the action name
    /// matches; false when the surface is absent, the component is
    /// missing / not a Button, or the action name has changed.
    ///
    /// This is a staleness guard — it rejects actions whose button
    /// was removed or whose action name was changed by a newer
    /// `updateComponents` batch. It is NOT authorization and NOT
    /// anti-replay: a matching id + name can still be stale relative
    /// to a newer render the client hasn't applied yet.
    pub fn buttonActionMatches(
        self: *Session,
        sid: []const u8,
        source_cid: []const u8,
        name: []const u8,
    ) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const surf = self.surfaces.getPtr(sid) orelse return false;
        const state = surf.state orelse return false;
        if (state != .array) return false;
        for (state.array.items) |c| {
            if (c != .object) continue;
            const id_v = c.object.get("id") orelse continue;
            if (id_v != .string or !std.mem.eql(u8, id_v.string, source_cid)) continue;
            // Found the component — must be a Button.
            const comp_v = c.object.get("component") orelse return false;
            if (comp_v != .string or !std.mem.eql(u8, comp_v.string, "Button")) return false;
            // Must have an action.event.name matching `name`.
            const act = c.object.get("action") orelse return false;
            if (act != .object) return false;
            const ev = act.object.get("event") orelse return false;
            if (ev != .object) return false;
            const name_v = ev.object.get("name") orelse return false;
            if (name_v != .string) return false;
            return std.mem.eql(u8, name_v.string, name);
        }
        return false;
    }

    fn containsId(ids: []const []const u8, id: []const u8) bool {
        for (ids) |x| if (std.mem.eql(u8, x, id)) return true;
        return false;
    }

    /// Merge `items` into a surface's adjacency list (upsert by `id`,
    /// preserving existing order; new ids append at the end). Caller
    /// must hold the mutex. `items` values are deep-copied.
    fn upsertListLocked(self: *Session, surf: *Surface, items: []const std.json.Value) !void {
        if (surf.state == null)
            surf.state = .{ .array = std.json.Array.init(self.allocator) };
        const list = &surf.state.?.array;
        for (items) |item| {
            const id = item.object.get("id").?.string; // validated
            var replaced = false;
            for (list.items) |*existing| {
                const eid = existing.object.get("id").?.string;
                if (std.mem.eql(u8, eid, id)) {
                    freeCopy(self.allocator, existing.*);
                    existing.* = try deepCopy(self.allocator, item);
                    replaced = true;
                    break;
                }
            }
            if (!replaced)
                try list.append(try deepCopy(self.allocator, item));
        }
    }

    // ── internals ─────────────────────────────────────────────────

    fn broadcast(self: *Session, allocator: std.mem.Allocator, kind: []const u8, env: std.json.Value, ver: u64) !void {
        const head = try std.fmt.allocPrint(allocator, "id: {d}\nevent: a2ui_{s}\ndata: ", .{ ver, kind });
        defer allocator.free(head);
        const payload = try std.json.Stringify.valueAlloc(allocator, env, .{});
        defer allocator.free(payload);
        const full = try std.fmt.allocPrint(allocator, "{s}{s}\n\n", .{ head, payload });
        defer allocator.free(full);

        // Plan 4.2 — store in the replay ring before fan-out so a
        // reconnecting client sees the same frame.
        try self.replayPush(ver, full);

        self.mutex.lockUncancelable(self.io);
        const f = self.broadcast_fn;
        const ud = self.broadcast_userdata;
        self.mutex.unlock(self.io);
        if (f) |bf| bf(ud.?, full);
    }

    /// Like `broadcast`, but `env` is a pre-serialized JSON envelope.
    fn broadcastRaw(self: *Session, allocator: std.mem.Allocator, kind: []const u8, env_json: []const u8, ver: u64) !void {
        const full = try std.fmt.allocPrint(allocator, "id: {d}\nevent: a2ui_{s}\ndata: {s}\n\n", .{ ver, kind, env_json });
        defer allocator.free(full);

        try self.replayPush(ver, full);

        self.mutex.lockUncancelable(self.io);
        const f = self.broadcast_fn;
        const ud = self.broadcast_userdata;
        self.mutex.unlock(self.io);
        if (f) |bf| bf(ud.?, full);
    }
};

/// Extract + validate an envelope's optional `surfaceId`.
/// - absent → `.none`
/// - present + valid → `.ok` with the id (borrows from `obj`)
/// - present + invalid → `.err` with an allocated validation string
///   (caller frees via the tool path)
/// Plan 4.2 — any non-empty surfaceId is accepted (surfaces are
/// created lazily).
const SurfaceIdResult = union(enum) {
    none,
    ok: []const u8,
    err: []u8,
};

fn a2uiSurfaceId(allocator: std.mem.Allocator, obj: std.json.Value, base_path: []const u8) !SurfaceIdResult {
    const v = obj.object.get("surfaceId") orelse return .none;
    if (v != .string or v.string.len == 0) {
        const p = try std.fmt.allocPrint(allocator, "{s}/surfaceId", .{base_path});
        defer allocator.free(p);
        const e = (try validationError(allocator, "VALIDATION_FAILED", p, "surfaceId must be a non-empty string")).?;
        return .{ .err = e };
    }
    return .{ .ok = v.string };
}

// ─── validation ─────────────────────────────────────────────────

const known_components = [_][]const u8{ "Column", "Row", "Text", "Button", "TextField", "CheckBox", "Card", "ToolCall", "CodeBlock", "Diff", "ThinkingBlock", "StreamingText", "DataTable", "Badge", "Progress", "Alert" };

fn isKnownComponent(name: []const u8) bool {
    for (known_components) |k| if (std.mem.eql(u8, k, name)) return true;
    return false;
}

/// Validate a component batch (adjacency list). Returns an allocated
/// LLM-facing error string on failure, null on success. Checks:
///   - each entry: object with string `id` + known `component`
///   - ids unique
///   - child references have string ids (dangling ids are allowed)
///   - dynamic strings: string OR {"@path": "..."} (@call rejected)
fn validateComponents(a: std.mem.Allocator, items: []const std.json.Value) !?[]u8 {
    if (items.len > max_components)
        return validationError(a, "VALIDATION_FAILED", "/components", "surface exceeds 512 components");
    var ids = std.StringHashMap(void).init(a);
    defer ids.deinit();

    // Pass 1: shape + id collection.
    for (items, 0..) |c, i| {
        const path_prefix = try std.fmt.allocPrint(a, "/components/{d}", .{i});
        if (c != .object)
            return try validationError(a, "VALIDATION_FAILED", path_prefix, "component must be an object");
        const id_v = c.object.get("id") orelse
            return try validationError(a, "VALIDATION_FAILED", path_prefix, "component missing \"id\"");
        if (id_v != .string or id_v.string.len == 0)
            return try validationError(a, "VALIDATION_FAILED", try std.fmt.allocPrint(a, "{s}/id", .{path_prefix}), "id must be a non-empty string");
        const gop = try ids.getOrPut(id_v.string);
        if (gop.found_existing)
            return try validationError(a, "VALIDATION_FAILED", try std.fmt.allocPrint(a, "{s}/id", .{path_prefix}), "duplicate component id");
        const comp_v = c.object.get("component") orelse
            return try validationError(a, "VALIDATION_FAILED", path_prefix, "component missing \"component\" type");
        if (comp_v != .string)
            return try validationError(a, "VALIDATION_FAILED", try std.fmt.allocPrint(a, "{s}/component", .{path_prefix}), "component type must be a string");
        if (!isKnownComponent(comp_v.string))
            return try validationError(a, "VALIDATION_FAILED", try std.fmt.allocPrint(a, "{s}/component", .{path_prefix}), try std.fmt.allocPrint(a, "unknown component \"{s}\" — catalog: {s}", .{ comp_v.string, try std.mem.join(a, ", ", &known_components) }));
    }

    // Pass 2: structural references + per-type prop validation.
    // Child references must be id strings; a reference may point at a
    // component defined outside this batch (upsert semantics — the
    // host-side permission projection and incremental updates rely on
    // it). The renderer ignores dangling ids at render time.
    for (items, 0..) |c, i| {
        const path_prefix = try std.fmt.allocPrint(a, "/components/{d}", .{i});
        const comp = c.object.get("component").?.string;

        if (c.object.get("visible")) |visible| {
            switch (visible) {
                .bool => {},
                .object => if (!validSingleBinding(visible))
                    return try validationError(a, "VALIDATION_FAILED", try std.fmt.allocPrint(a, "{s}/visible", .{path_prefix}), "visible must be a boolean or a single @path/@local JSON pointer binding"),
                else => return try validationError(a, "VALIDATION_FAILED", try std.fmt.allocPrint(a, "{s}/visible", .{path_prefix}), "visible must be a boolean or a single @path/@local JSON pointer binding"),
            }
        }

        if (c.object.get("children")) |ch| {
            if (ch != .array)
                return try validationError(a, "VALIDATION_FAILED", try std.fmt.allocPrint(a, "{s}/children", .{path_prefix}), "children must be an array of component ids (template ChildLists are not supported)");
            for (ch.array.items, 0..) |kid, k| {
                if (kid != .string)
                    return try validationError(a, "VALIDATION_FAILED", try std.fmt.allocPrint(a, "{s}/children/{d}", .{ path_prefix, k }), "child reference must be a component id string");
            }
        }
        if (c.object.get("child")) |ch| {
            if (ch != .string)
                return try validationError(a, "VALIDATION_FAILED", try std.fmt.allocPrint(a, "{s}/child", .{path_prefix}), "child must be a component id string");
        }

        if (std.mem.eql(u8, comp, "Text")) {
            const t = c.object.get("text") orelse
                return try validationError(a, "VALIDATION_FAILED", path_prefix, "Text component requires \"text\"");
            if (try validateDynamicString(a, t, try std.fmt.allocPrint(a, "{s}/text", .{path_prefix}))) |e| return e;
        } else if (std.mem.eql(u8, comp, "Button")) {
            const t = c.object.get("label") orelse
                return try validationError(a, "VALIDATION_FAILED", path_prefix, "Button component requires \"label\"");
            if (try validateDynamicString(a, t, try std.fmt.allocPrint(a, "{s}/label", .{path_prefix}))) |e| return e;
            if (c.object.get("action")) |act| {
                if (act != .object)
                    return try validationError(a, "VALIDATION_FAILED", try std.fmt.allocPrint(a, "{s}/action", .{path_prefix}), "action must be an object");
                const ev_opt = act.object.get("event");
                const local_opt = act.object.get("local");
                if ((ev_opt == null) == (local_opt == null) or act.object.count() != 1)
                    return try validationError(a, "VALIDATION_FAILED", try std.fmt.allocPrint(a, "{s}/action", .{path_prefix}), "action must contain exactly one of event or local");
                if (local_opt) |local| {
                    if (try validateLocalAction(a, local, try std.fmt.allocPrint(a, "{s}/action/local", .{path_prefix}))) |e| return e;
                } else if (ev_opt) |ev| {
                    if (ev != .object)
                        return try validationError(a, "VALIDATION_FAILED", try std.fmt.allocPrint(a, "{s}/action/event", .{path_prefix}), "action.event must be an object");
                    const name = ev.object.get("name") orelse
                        return try validationError(a, "VALIDATION_FAILED", try std.fmt.allocPrint(a, "{s}/action/event/name", .{path_prefix}), "action.event requires \"name\"");
                    if (name != .string or name.string.len == 0)
                        return try validationError(a, "VALIDATION_FAILED", try std.fmt.allocPrint(a, "{s}/action/event/name", .{path_prefix}), "action.event.name must be a non-empty string");
                    if (ev.object.get("userMessage")) |um| {
                        if (um != .string)
                            return try validationError(a, "VALIDATION_FAILED", try std.fmt.allocPrint(a, "{s}/action/event/userMessage", .{path_prefix}), "action.event.userMessage must be a string");
                    }
                    if (ev.object.get("context")) |ctx| {
                        if (ctx != .object)
                            return try validationError(a, "VALIDATION_FAILED", try std.fmt.allocPrint(a, "{s}/action/event/context", .{path_prefix}), "action.event.context must be an object of literal values or single-key {\"@path\": \"/...\"} bindings");
                        var ctx_it = ctx.object.iterator();
                        while (ctx_it.next()) |entry| {
                            const cv = entry.value_ptr.*;
                            if (cv == .object and cv.object.get("@path") != null and !validSingleBinding(cv))
                                return try validationError(a, "VALIDATION_FAILED", try std.fmt.allocPrint(a, "{s}/action/event/context", .{path_prefix}), "context binding must be a single-key {\"@path\": \"/...\"} with a valid non-root JSON pointer of at most 512 bytes");
                        }
                    }
                }
            }
        } else if (std.mem.eql(u8, comp, "TextField")) {
            const l = c.object.get("label") orelse
                return try validationError(a, "VALIDATION_FAILED", path_prefix, "TextField component requires \"label\"");
            if (try validateDynamicString(a, l, try std.fmt.allocPrint(a, "{s}/label", .{path_prefix}))) |e| return e;
            const v = c.object.get("value") orelse
                return try validationError(a, "VALIDATION_FAILED", path_prefix, "TextField component requires \"value\" ({\"@path\": \"/...\"} two-way binding)");
            if (!validEditableBinding(v))
                return try validationError(a, "VALIDATION_FAILED", try std.fmt.allocPrint(a, "{s}/value", .{path_prefix}), "TextField.value must be a single-key @path or @local binding with a writable non-root JSON pointer of at most 512 bytes");
        } else if (std.mem.eql(u8, comp, "CheckBox")) {
            const l = c.object.get("label") orelse
                return try validationError(a, "VALIDATION_FAILED", path_prefix, "CheckBox component requires \"label\"");
            if (try validateDynamicString(a, l, try std.fmt.allocPrint(a, "{s}/label", .{path_prefix}))) |e| return e;
            const v = c.object.get("checked") orelse
                return try validationError(a, "VALIDATION_FAILED", path_prefix, "CheckBox component requires \"checked\" (boolean or {\"@path\": \"/...\"} two-way binding)");
            switch (v) {
                .bool => {},
                .object => {
                    if (!validEditableBinding(v))
                        return try validationError(a, "VALIDATION_FAILED", try std.fmt.allocPrint(a, "{s}/checked", .{path_prefix}), "CheckBox.checked must be a single-key @path or @local binding with a writable non-root JSON pointer (@call is not supported)");
                },
                else => return try validationError(a, "VALIDATION_FAILED", try std.fmt.allocPrint(a, "{s}/checked", .{path_prefix}), "CheckBox.checked must be a boolean or a {\"@path\": \"/...\"} binding"),
            }
        } else if (std.mem.eql(u8, comp, "Card")) {
            if (c.object.get("title")) |t|
                if (try validateDynamicString(a, t, try std.fmt.allocPrint(a, "{s}/title", .{path_prefix}))) |e| return e;
            if (c.object.get("subtitle")) |t|
                if (try validateDynamicString(a, t, try std.fmt.allocPrint(a, "{s}/subtitle", .{path_prefix}))) |e| return e;
        } else if (std.mem.eql(u8, comp, "ToolCall")) {
            // Plan 4.7 franky catalog: a tool invocation card. `name` is
            // required; the rest are optional. `status` is one of
            // running|done|error (anything else is a validation error
            // so a typo can't silently render as "done").
            const n = c.object.get("name") orelse
                return try validationError(a, "VALIDATION_FAILED", path_prefix, "ToolCall component requires \"name\"");
            if (try validateDynamicString(a, n, try std.fmt.allocPrint(a, "{s}/name", .{path_prefix}))) |e| return e;
            if (c.object.get("args")) |v|
                if (try validateDynamicString(a, v, try std.fmt.allocPrint(a, "{s}/args", .{path_prefix}))) |e| return e;
            if (c.object.get("result")) |v|
                if (try validateDynamicString(a, v, try std.fmt.allocPrint(a, "{s}/result", .{path_prefix}))) |e| return e;
            if (c.object.get("status")) |s| {
                if (s != .string)
                    return try validationError(a, "VALIDATION_FAILED", try std.fmt.allocPrint(a, "{s}/status", .{path_prefix}), "ToolCall.status must be a string: running | done | error");
                if (!std.mem.eql(u8, s.string, "running") and
                    !std.mem.eql(u8, s.string, "done") and
                    !std.mem.eql(u8, s.string, "error"))
                    return try validationError(a, "VALIDATION_FAILED", try std.fmt.allocPrint(a, "{s}/status", .{path_prefix}), "ToolCall.status must be one of: running | done | error");
            }
        } else if (std.mem.eql(u8, comp, "CodeBlock")) {
            const code = c.object.get("code") orelse
                return try validationError(a, "VALIDATION_FAILED", path_prefix, "CodeBlock component requires \"code\"");
            if (try validateDynamicString(a, code, try std.fmt.allocPrint(a, "{s}/code", .{path_prefix}))) |e| return e;
            if (c.object.get("lang")) |v|
                if (try validateDynamicString(a, v, try std.fmt.allocPrint(a, "{s}/lang", .{path_prefix}))) |e| return e;
        } else if (std.mem.eql(u8, comp, "Diff")) {
            // Plan 4.7 franky catalog: a unified-diff view (franky's
            // edit/write tools emit this as `details_json.diff` in the
            // unified-diff-v1 format). `diff` is required; `path`
            // labels the header.
            const d = c.object.get("diff") orelse
                return try validationError(a, "VALIDATION_FAILED", path_prefix, "Diff component requires \"diff\" (unified-diff-v1 string)");
            if (try validateDynamicString(a, d, try std.fmt.allocPrint(a, "{s}/diff", .{path_prefix}))) |e| return e;
            if (c.object.get("path")) |v|
                if (try validateDynamicString(a, v, try std.fmt.allocPrint(a, "{s}/path", .{path_prefix}))) |e| return e;
        } else if (std.mem.eql(u8, comp, "ThinkingBlock")) {
            const t = c.object.get("text") orelse
                return try validationError(a, "VALIDATION_FAILED", path_prefix, "ThinkingBlock component requires \"text\"");
            if (try validateDynamicString(a, t, try std.fmt.allocPrint(a, "{s}/text", .{path_prefix}))) |e| return e;
            if (c.object.get("collapsed")) |v| {
                if (v != .bool)
                    return try validationError(a, "VALIDATION_FAILED", try std.fmt.allocPrint(a, "{s}/collapsed", .{path_prefix}), "ThinkingBlock.collapsed must be a boolean");
            }
        } else if (std.mem.eql(u8, comp, "Badge")) {
            if (try validateBadgeShape(a, c, path_prefix)) |e| return e;
        } else if (std.mem.eql(u8, comp, "Progress")) {
            if (try validateProgressShape(a, c, path_prefix)) |e| return e;
        } else if (std.mem.eql(u8, comp, "DataTable")) {
            if (try validateTableShape(a, c, path_prefix)) |e| return e;
        } else if (std.mem.eql(u8, comp, "Alert")) {
            if (try validateAlertShape(a, c, path_prefix)) |e| return e;
        } else if (std.mem.eql(u8, comp, "StreamingText")) {
            // Plan 7.2: text bound to a data-model path, grown by
            // appendDataModel deltas (append semantics — the
            // alternative to chatty per-delta full-string replaces).
            const p = c.object.get("path") orelse
                return try validationError(a, "VALIDATION_FAILED", path_prefix, "StreamingText component requires \"path\" (a data-model JSON pointer the renderer binds to)");
            if (p != .string or p.string.len == 0 or p.string[0] != '/')
                return try validationError(a, "VALIDATION_FAILED", try std.fmt.allocPrint(a, "{s}/path", .{path_prefix}), "StreamingText.path must be an absolute JSON pointer (\"/...\")");
        }
    }
    return null;
}

const max_badge_label = 128;
const max_binding_path = 512;
const max_table_text = 512;
const max_table_rows = 100;
const max_table_columns = 12;

fn validateLocalAction(a: std.mem.Allocator, action: std.json.Value, path: []const u8) !?[]u8 {
    if (action != .object)
        return validationError(a, "VALIDATION_FAILED", path, "local action must be an object");
    const operation = action.object.get("operation") orelse
        return validationError(a, "VALIDATION_FAILED", path, "local action requires operation");
    const target = action.object.get("path") orelse
        return validationError(a, "VALIDATION_FAILED", path, "local action requires path");
    if (target != .string or !validBoundPointer(target.string) or !std.mem.startsWith(u8, target.string, "/local/"))
        return validationError(a, "VALIDATION_FAILED", try std.fmt.allocPrint(a, "{s}/path", .{path}), "local action path must be a valid JSON pointer under /local");

    if (operation == .string and std.mem.eql(u8, operation.string, "setPath")) {
        if (action.object.count() != 3)
            return validationError(a, "VALIDATION_FAILED", path, "setPath requires exactly operation, path, and scalar value");
        var fields = action.object.iterator();
        while (fields.next()) |entry| {
            const key = entry.key_ptr.*;
            if (!std.mem.eql(u8, key, "operation") and !std.mem.eql(u8, key, "path") and !std.mem.eql(u8, key, "value"))
                return validationError(a, "VALIDATION_FAILED", path, "setPath has an unsupported field");
        }
        const value = action.object.get("value") orelse
            return validationError(a, "VALIDATION_FAILED", try std.fmt.allocPrint(a, "{s}/value", .{path}), "setPath requires a scalar value");
        switch (value) {
            .null, .bool, .string => {},
            .integer => |n| if (n < -1000000 or n > 1000000)
                return validationError(a, "VALIDATION_FAILED", try std.fmt.allocPrint(a, "{s}/value", .{path}), "setPath numeric values must be between -1000000 and 1000000"),
            .float => |n| if (!std.math.isFinite(n) or n < -1000000 or n > 1000000)
                return validationError(a, "VALIDATION_FAILED", try std.fmt.allocPrint(a, "{s}/value", .{path}), "setPath numeric values must be finite and between -1000000 and 1000000"),
            .number_string => return validationError(a, "VALIDATION_FAILED", try std.fmt.allocPrint(a, "{s}/value", .{path}), "setPath numeric values must be finite and between -1000000 and 1000000"),
            else => return validationError(a, "VALIDATION_FAILED", try std.fmt.allocPrint(a, "{s}/value", .{path}), "setPath value must be a JSON scalar"),
        }
        return null;
    }
    if (operation == .string and std.mem.eql(u8, operation.string, "increment")) {
        if (action.object.count() < 2 or action.object.count() > 5)
            return validationError(a, "VALIDATION_FAILED", path, "increment accepts only operation, path, and optional delta/min/max");
        var fields = action.object.iterator();
        while (fields.next()) |entry| {
            const key = entry.key_ptr.*;
            if (!std.mem.eql(u8, key, "operation") and !std.mem.eql(u8, key, "path") and
                !std.mem.eql(u8, key, "delta") and !std.mem.eql(u8, key, "min") and !std.mem.eql(u8, key, "max"))
                return validationError(a, "VALIDATION_FAILED", path, "increment has an unsupported field");
        }
        if (action.object.get("delta")) |delta| if (delta != .integer or delta.integer < -1000 or delta.integer > 1000)
            return validationError(a, "VALIDATION_FAILED", try std.fmt.allocPrint(a, "{s}/delta", .{path}), "increment delta must be an integer from -1000 to 1000");
        for ([_][]const u8{ "min", "max" }) |field| {
            if (action.object.get(field)) |bound| if (bound != .integer or bound.integer < -1000000 or bound.integer > 1000000)
                return validationError(a, "VALIDATION_FAILED", try std.fmt.allocPrint(a, "{s}/{s}", .{ path, field }), "increment bounds must be integers from -1000000 to 1000000");
        }
        const min = action.object.get("min");
        const max = action.object.get("max");
        if (min == null and max == null)
            return validationError(a, "VALIDATION_FAILED", path, "increment requires an explicit min or max bound");
        if (min != null and max != null and min.?.integer > max.?.integer)
            return validationError(a, "VALIDATION_FAILED", path, "increment min must not exceed max");
        return null;
    }
    return validationError(a, "VALIDATION_FAILED", try std.fmt.allocPrint(a, "{s}/operation", .{path}), "operation must be setPath or increment");
}

fn validTableString(v: std.json.Value, nonblank: bool) bool {
    return v == .string and v.string.len <= max_table_text and
        (!nonblank or std.mem.trim(u8, v.string, " \t\r\n").len > 0);
}

/// Editable form bindings must be single-key @path or @local pointers that can be written by the client.
fn validEditableBinding(v: std.json.Value) bool {
    if (v != .object or v.object.count() != 1) return false;
    const obj = v.object;
    const local = obj.get("@local");
    if (local) |p| return p == .string and
        std.mem.startsWith(u8, p.string, "/local/") and validBoundPointer(p.string);
    const path = obj.get("@path") orelse return false;
    return path == .string and validBoundPointer(path.string);
}

/// A binding object must contain exactly one key, "@path", whose value is a valid non-root pointer.
fn validSingleBinding(v: std.json.Value) bool {
    if (v != .object or v.object.count() != 1) return false;
    const obj = v.object;
    if (obj.get("@path")) |p| return p == .string and validBoundPointer(p.string);
    if (obj.get("@local")) |p| return p == .string and
        std.mem.startsWith(u8, p.string, "/local/") and validBoundPointer(p.string);
    return false;
}

fn validBoundPointer(path: []const u8) bool {
    if (path.len < 2 or path.len > max_binding_path or path[0] != '/') return false;
    var i: usize = 1;
    while (i <= path.len) {
        const start = i;
        while (i < path.len and path[i] != '/') : (i += 1) {
            if (path[i] == '~') {
                i += 1;
                if (i == path.len or (path[i] != '0' and path[i] != '1')) return false;
            }
        }
        const segment = path[start..i];
        if (std.mem.eql(u8, segment, "__proto__") or
            std.mem.eql(u8, segment, "prototype") or
            std.mem.eql(u8, segment, "constructor")) return false;
        if (i == path.len) break;
        i += 1;
    }
    return true;
}

fn validateBadgeShape(a: std.mem.Allocator, c: std.json.Value, prefix: []const u8) !?[]u8 {
    const label = c.object.get("label") orelse .null;
    const valid_label = switch (label) {
        .string => |s| s.len <= max_badge_label and std.mem.trim(u8, s, " \t\r\n").len > 0,
        .object => |obj| blk: {
            const p = obj.get("@path") orelse break :blk false;
            break :blk obj.count() == 1 and p == .string and validBoundPointer(p.string);
        },
        else => false,
    };
    if (!valid_label)
        return validationError(a, "VALIDATION_FAILED", try std.fmt.allocPrint(a, "{s}/label", .{prefix}), "Badge.label must be a nonblank string of at most 128 UTF-8 bytes or a single @path binding with a valid non-root JSON pointer of at most 512 bytes");

    if (c.object.get("tone")) |tone| {
        if (tone == .string) {
            for ([_][]const u8{ "neutral", "info", "success", "warning", "error" }) |allowed| {
                if (std.mem.eql(u8, tone.string, allowed)) return null;
            }
        }
        return validationError(a, "VALIDATION_FAILED", try std.fmt.allocPrint(a, "{s}/tone", .{prefix}), "Badge.tone must be neutral, info, success, warning, or error");
    }
    return null;
}

fn validateProgressShape(a: std.mem.Allocator, c: std.json.Value, prefix: []const u8) !?[]u8 {
    const label = c.object.get("label") orelse .null;
    if (label != .string or label.string.len > 128 or std.mem.trim(u8, label.string, " \t\r\n").len == 0)
        return validationError(a, "VALIDATION_FAILED", try std.fmt.allocPrint(a, "{s}/label", .{prefix}), "Progress.label must be a nonblank literal string of at most 128 UTF-8 bytes");

    const value = c.object.get("value") orelse .null;
    const valid = switch (value) {
        .integer => |n| n >= 0 and n <= 100,
        .float => |n| std.math.isFinite(n) and n >= 0 and n <= 100,
        .number_string => |s| blk: {
            const n = std.fmt.parseFloat(f64, s) catch break :blk false;
            break :blk std.math.isFinite(n) and n >= 0 and n <= 100;
        },
        .object => |obj| blk: {
            const p = obj.get("@path") orelse break :blk false;
            break :blk obj.count() == 1 and p == .string and validBoundPointer(p.string);
        },
        else => false,
    };
    if (!valid)
        return validationError(a, "VALIDATION_FAILED", try std.fmt.allocPrint(a, "{s}/value", .{prefix}), "Progress.value must be a finite percentage between 0 and 100, or a single non-root @path binding");
    return null;
}

const max_alert_text = 512;

fn validateAlertShape(a: std.mem.Allocator, c: std.json.Value, prefix: []const u8) !?[]u8 {
    const text = c.object.get("text") orelse .null;
    const valid_text = switch (text) {
        .string => |s| s.len <= max_alert_text and std.mem.trim(u8, s, " \t\r\n").len > 0,
        .object => |obj| blk: {
            const p = obj.get("@path") orelse break :blk false;
            break :blk obj.count() == 1 and p == .string and validBoundPointer(p.string);
        },
        else => false,
    };
    if (!valid_text)
        return validationError(a, "VALIDATION_FAILED", try std.fmt.allocPrint(a, "{s}/text", .{prefix}), "Alert.text must be a nonblank string of at most 512 UTF-8 bytes or a single @path binding with a valid non-root JSON pointer of at most 512 bytes");

    if (c.object.get("tone")) |tone| {
        if (tone == .string) {
            for ([_][]const u8{ "info", "success", "warning", "error" }) |allowed| {
                if (std.mem.eql(u8, tone.string, allowed)) return null;
            }
        }
        return validationError(a, "VALIDATION_FAILED", try std.fmt.allocPrint(a, "{s}/tone", .{prefix}), "Alert.tone must be info, success, warning, or error");
    }
    return null;
}

fn validateTableShape(a: std.mem.Allocator, c: std.json.Value, prefix: []const u8) !?[]u8 {
    const caption = c.object.get("caption") orelse .null;
    if (!validTableString(caption, true))
        return validationError(a, "VALIDATION_FAILED", try std.fmt.allocPrint(a, "{s}/caption", .{prefix}), "DataTable requires a nonblank caption of at most 512 UTF-8 bytes");
    if (c.object.get("emptyText")) |v| if (!validTableString(v, false))
        return validationError(a, "VALIDATION_FAILED", try std.fmt.allocPrint(a, "{s}/emptyText", .{prefix}), "emptyText must be a string of at most 512 UTF-8 bytes");

    const rows = c.object.get("rows") orelse .null;
    const path = if (rows == .object) rows.object.get("@path") orelse .null else .null;
    if (rows != .object or rows.object.count() != 1 or path != .string or !validBoundPointer(path.string))
        return validationError(a, "VALIDATION_FAILED", try std.fmt.allocPrint(a, "{s}/rows", .{prefix}), "rows must be {\"@path\":\"/results/rows\"} with a valid non-root JSON pointer of at most 512 bytes");

    const columns = c.object.get("columns") orelse .null;
    if (columns != .array or columns.array.items.len == 0 or columns.array.items.len > max_table_columns)
        return validationError(a, "VALIDATION_FAILED", try std.fmt.allocPrint(a, "{s}/columns", .{prefix}), "DataTable requires 1–12 columns");
    for (columns.array.items, 0..) |col, i| {
        const p = try std.fmt.allocPrint(a, "{s}/columns/{d}", .{ prefix, i });
        if (col != .object) return validationError(a, "VALIDATION_FAILED", p, "column must be an object");
        const key = col.object.get("key") orelse .null;
        const label = col.object.get("label") orelse .null;
        if (!validTableString(key, true) or !validTableString(label, true))
            return validationError(a, "VALIDATION_FAILED", p, "column requires nonblank key and label strings of at most 512 UTF-8 bytes each");
        for (columns.array.items[0..i]) |prev| {
            if (std.mem.eql(u8, key.string, prev.object.get("key").?.string))
                return validationError(a, "VALIDATION_FAILED", p, "duplicate column key");
        }
        if (col.object.get("align")) |alignment| {
            if (alignment != .string or !(std.mem.eql(u8, alignment.string, "start") or std.mem.eql(u8, alignment.string, "center") or std.mem.eql(u8, alignment.string, "end")))
                return validationError(a, "VALIDATION_FAILED", p, "column align must be start, center, or end");
        }
    }
    return null;
}

// Only used with shape-validated components.
fn tableBinding(c: std.json.Value) ?[]const u8 {
    if (!std.mem.eql(u8, c.object.get("component").?.string, "DataTable")) return null;
    return c.object.get("rows").?.object.get("@path").?.string;
}

fn jsonChild(value: std.json.Value, key: []const u8) std.json.Value {
    switch (value) {
        .object => |obj| return obj.get(key) orelse .null,
        .array => |arr| {
            if (key.len == 0 or (key.len > 1 and key[0] == '0')) return .null;
            for (key) |ch| if (!std.ascii.isDigit(ch)) return .null;
            const i = std.fmt.parseInt(usize, key, 10) catch return .null;
            return if (i < arr.items.len) arr.items[i] else .null;
        },
        else => return .null,
    }
}

// Read through the pending deep merge without copying or mutating the model.
// A non-object patch replaces, while a missing patch key keeps its old value.
fn tableRowsAfterMerge(a: std.mem.Allocator, model: std.json.Value, patch: ?std.json.Value, path: []const u8) !std.json.Value {
    var current = model;
    var incoming = patch;
    var segments = std.mem.splitScalar(u8, path[1..], '/');
    while (segments.next()) |raw| {
        const key = try unescapeSegment(a, raw);
        defer a.free(key);
        if (incoming) |value| {
            if (value == .object and current == .object) {
                incoming = value.object.get(key);
            } else {
                current = value;
                incoming = null;
            }
        }
        current = jsonChild(current, key);
    }
    return incoming orelse current;
}

fn validateTableData(a: std.mem.Allocator, items: []const std.json.Value, model: std.json.Value, patch: ?std.json.Value) !?[]u8 {
    for (items) |c| {
        const path = tableBinding(c) orelse continue;
        const rows = try tableRowsAfterMerge(a, model, patch, path);
        if (rows == .null) continue;
        if (rows != .array or rows.array.items.len > max_table_rows)
            return validationError(a, "VALIDATION_FAILED", path, "DataTable rows must be null or an array of at most 100 objects");
        for (rows.array.items, 0..) |row, i| {
            if (row != .object)
                return validationError(a, "VALIDATION_FAILED", try std.fmt.allocPrint(a, "{s}/{d}", .{ path, i }), "DataTable row must be an object");
            for (c.object.get("columns").?.array.items) |col| {
                const key = col.object.get("key").?.string;
                const value = row.object.get(key) orelse continue;
                const valid = switch (value) {
                    .null, .bool, .integer => true,
                    .float => |n| std.math.isFinite(n),
                    .number_string => |n| blk: {
                        break :blk std.math.isFinite(std.fmt.parseFloat(f64, n) catch break :blk false);
                    },
                    .string => |s| s.len <= max_table_text,
                    else => false,
                };
                if (!valid)
                    return validationError(a, "VALIDATION_FAILED", try std.fmt.allocPrint(a, "{s}/{d}", .{ path, i }), try std.fmt.allocPrint(a, "DataTable cell for key '{s}' must be null, a boolean, a finite number, or a string of at most 512 UTF-8 bytes", .{key}));
            }
        }
    }
    return null;
}

const max_components = 512;
const max_component_depth = 32;
const max_child_refs = 512;

const GraphNode = struct {
    component: std.json.Value,
    visiting: bool = false,
    height: usize = 0,
};
const Graph = std.StringHashMap(GraphNode);

// Check the effective surface, with incoming ids overriding prior definitions.
// All values have already passed shape validation.
fn validateGraph(a: std.mem.Allocator, existing: []const std.json.Value, incoming: []const std.json.Value) !?[]u8 {
    var nodes = Graph.init(a);
    defer nodes.deinit();
    for ([_][]const std.json.Value{ existing, incoming }) |items| {
        for (items) |component| {
            try nodes.put(component.object.get("id").?.string, .{ .component = component });
            if (nodes.count() > max_components)
                return validationError(a, "VALIDATION_FAILED", "/components", "surface exceeds 512 components");
        }
    }
    var it = nodes.valueIterator();
    while (it.next()) |node| {
        _ = graphHeight(&nodes, node, 1) catch |err| return validationError(a, "VALIDATION_FAILED", "/components", switch (err) {
            error.Cycle => "component graph contains a cycle",
            error.TooDeep => "component graph exceeds 32 levels",
            error.TooManyChildren => "component exceeds 512 child references",
        });
    }
    return null;
}

fn graphHeight(nodes: *Graph, node: *GraphNode, depth: usize) error{ Cycle, TooDeep, TooManyChildren }!usize {
    if (node.visiting) return error.Cycle;
    if (depth > max_component_depth) return error.TooDeep;
    if (node.height != 0) {
        if (node.height > max_component_depth - depth + 1) return error.TooDeep;
        return node.height;
    }
    node.visiting = true;
    var height: usize = 1;
    if (node.component.object.get("children")) |children| {
        if (children.array.items.len > max_child_refs) return error.TooManyChildren;
        for (children.array.items) |child| {
            if (nodes.getPtr(child.string)) |next|
                height = @max(height, 1 + try graphHeight(nodes, next, depth + 1));
        }
    }
    if (node.component.object.get("child")) |child| {
        if (nodes.getPtr(child.string)) |next|
            height = @max(height, 1 + try graphHeight(nodes, next, depth + 1));
    }
    node.visiting = false;
    node.height = height;
    return height;
}

const max_dynamic_string = 16384;

fn validateDynamicString(a: std.mem.Allocator, v: std.json.Value, path: []const u8) !?[]u8 {
    switch (v) {
        .string => |s| {
            if (s.len > max_dynamic_string)
                return try validationError(a, "VALIDATION_FAILED", path, "string value exceeds 16384 byte limit");
            return null;
        },
        .object => {
            if (v.object.get("@call") != null)
                return try validationError(a, "EXPRESSION_ERROR", path, "@call function bindings are not supported in the PoC");
            if (v.object.count() != 1)
                return try validationError(a, "VALIDATION_FAILED", path, "dynamic value binding must contain exactly one source");
            const p = v.object.get("@path") orelse v.object.get("@local") orelse
                return try validationError(a, "VALIDATION_FAILED", path, "dynamic value must be a string or a single @path/@local binding");
            if (v.object.count() != 1 or p != .string)
                return try validationError(a, "VALIDATION_FAILED", path, "dynamic binding must contain one source and a JSON-pointer string");
            if (v.object.get("@local") != null and !std.mem.startsWith(u8, p.string, "/local/"))
                return try validationError(a, "VALIDATION_FAILED", path, "@local paths must be under /local/");
            if (!validBoundPointer(p.string))
                return try validationError(a, "VALIDATION_FAILED", path, "dynamic binding path must be a valid non-root JSON pointer");
            return null;
        },
        else => return try validationError(a, "VALIDATION_FAILED", path, "expected stringOrPath (string or {\"@path\": ...})"),
    }
}

fn validationError(a: std.mem.Allocator, code: []const u8, path: []const u8, message: []const u8) !?[]u8 {
    const ErrPayload = struct {
        code: []const u8,
        surfaceId: []const u8,
        path: []const u8,
        message: []const u8,
    };
    const Wrap = struct { @"error": ErrPayload };
    return try std.json.Stringify.valueAlloc(a, Wrap{ .@"error" = .{
        .code = code,
        .surfaceId = surface_id,
        .path = path,
        .message = message,
    } }, .{});
}

// ─── JSON helpers ───────────────────────────────────────────────

/// Deep-copy a JSON value onto `allocator`.
pub fn deepCopy(allocator: std.mem.Allocator, v: std.json.Value) !std.json.Value {
    return switch (v) {
        .null, .bool, .integer, .float => v,
        .number_string => |s| .{ .number_string = try allocator.dupe(u8, s) },
        .string => |s| .{ .string = try allocator.dupe(u8, s) },
        .array => |arr| blk: {
            var out = try std.json.Array.initCapacity(allocator, arr.items.len);
            for (arr.items) |item| out.appendAssumeCapacity(try deepCopy(allocator, item));
            break :blk .{ .array = out };
        },
        .object => |obj| blk: {
            var out: std.json.ObjectMap = .{};
            try out.ensureTotalCapacity(allocator, obj.count());
            var it = obj.iterator();
            while (it.next()) |e| {
                out.putAssumeCapacity(try allocator.dupe(u8, e.key_ptr.*), try deepCopy(allocator, e.value_ptr.*));
            }
            break :blk .{ .object = out };
        },
    };
}

/// Free a deep-copied JSON value (mirrors `deepCopy` allocation).
pub fn freeCopy(allocator: std.mem.Allocator, v: std.json.Value) void {
    switch (v) {
        .null, .bool, .integer, .float => {},
        .string, .number_string => |s| allocator.free(s),
        .array => |arr| {
            var a = arr;
            for (a.items) |item| freeCopy(allocator, item);
            a.deinit();
        },
        .object => |obj| {
            var m = obj;
            var it = m.iterator();
            while (it.next()) |e| {
                allocator.free(e.key_ptr.*);
                freeCopy(allocator, e.value_ptr.*);
            }
            m.deinit(allocator);
        },
    }
}

/// Append `delta` to the string at RFC 6901 `path` inside `*root`,
/// creating intermediate objects and the leaf string as needed.
/// `~0`/`~1` unescaping per RFC 6901. Errors on a type mismatch
/// (existing non-string leaf, numeric segment into a non-array).
fn pointerAppendString(allocator: std.mem.Allocator, root: *std.json.Value, path: []const u8, delta: []const u8) !void {
    if (root.* != .object) {
        freeCopy(allocator, root.*);
        root.* = .{ .object = .{} };
    }
    var cur: *std.json.Value = root;
    var it = std.mem.splitScalar(u8, path[1..], '/');
    var last_seg: []const u8 = "";
    var segs: [64][]const u8 = undefined;
    var n: usize = 0;
    while (it.next()) |raw| {
        if (n >= segs.len) return error.PathTooDeep;
        segs[n] = raw;
        n += 1;
    }
    if (n == 0) return error.InvalidPath;
    last_seg = segs[n - 1];
    for (segs[0 .. n - 1]) |raw| {
        const seg = try unescapeSegment(allocator, raw);
        defer allocator.free(seg);
        if (cur.* != .object) return error.InvalidPath;
        const duped = try allocator.dupe(u8, seg);
        const gop = try cur.object.getOrPut(allocator, duped);
        if (!gop.found_existing) {
            gop.value_ptr.* = .{ .object = .{} };
        } else {
            allocator.free(duped); // getOrPut kept the existing key
            if (gop.value_ptr.* != .object) return error.InvalidPath;
        }
        cur = gop.value_ptr;
    }
    const seg = try unescapeSegment(allocator, last_seg);
    defer allocator.free(seg);
    if (cur.* != .object) return error.InvalidPath;
    const duped_key = try allocator.dupe(u8, seg);
    const gop = try cur.object.getOrPut(allocator, duped_key);
    if (gop.found_existing) {
        allocator.free(duped_key);
        if (gop.value_ptr.* != .string) return error.TypeMismatch;
        const joined = try std.fmt.allocPrint(allocator, "{s}{s}", .{ gop.value_ptr.string, delta });
        allocator.free(gop.value_ptr.string);
        gop.value_ptr.* = .{ .string = joined };
    } else {
        gop.value_ptr.* = .{ .string = try allocator.dupe(u8, delta) };
    }
}

fn unescapeSegment(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    // Unescape in place, then shrink so the caller frees the correct
    // length (safe allocators check the freed slice length against
    // the allocation size).
    const buf = try allocator.dupe(u8, raw);
    var i: usize = 0;
    var w: usize = 0;
    while (i < buf.len) : (i += 1) {
        if (buf[i] == '~' and i + 1 < buf.len) {
            if (buf[i + 1] == '0') {
                buf[w] = '~';
                i += 1;
            } else if (buf[i + 1] == '1') {
                buf[w] = '/';
                i += 1;
            } else {
                buf[w] = buf[i];
            }
        } else {
            buf[w] = buf[i];
        }
        w += 1;
    }
    if (w == buf.len) return buf;
    return try allocator.realloc(buf, w);
}

/// Deep-merge `src` into `*dst` (spec updateDataModel semantics:
/// objects merge recursively, everything else replaces). `dst`
/// ownership stays with the caller; merged-in values are deep copies.
fn mergeJson(allocator: std.mem.Allocator, dst: *std.json.Value, src: std.json.Value) !void {
    if (dst.* == .object and src == .object) {
        var it = src.object.iterator();
        while (it.next()) |e| {
            // NOTE on ownership: getOrPut does NOT consume the key on
            // the found_existing path, so we always free the fresh
            // dupe and keep the stored key alive.
            const duped_key = try allocator.dupe(u8, e.key_ptr.*);
            const gop = try dst.object.getOrPut(allocator, duped_key);
            if (gop.found_existing) {
                allocator.free(duped_key);
                if (gop.value_ptr.* == .object and e.value_ptr.* == .object) {
                    try mergeJson(allocator, gop.value_ptr, e.value_ptr.*);
                } else {
                    freeCopy(allocator, gop.value_ptr.*);
                    gop.value_ptr.* = try deepCopy(allocator, e.value_ptr.*);
                }
            } else {
                gop.value_ptr.* = try deepCopy(allocator, e.value_ptr.*);
            }
        }
    } else {
        freeCopy(allocator, dst.*);
        dst.* = try deepCopy(allocator, src);
    }
}

// ─── system-prompt block ────────────────────────────────────────

/// Appended to the proxy system prompt when A2UI is enabled. Teaches
/// the model the wire format + PoC catalog. Keep this tight — every
/// token rides along on every request.
pub const system_prompt_block: []const u8 =
    \\
    \\## A2UI — Generative UI (enabled)
    \\
    \\You can render rich, interactive UI in the user's browser by calling the
    \\`a2ui_render` tool with **A2UI v1.0** messages (https://a2ui.org/specification/v1.0-a2ui/).
    \\Use it when a visual form, card, or layout communicates better than prose —
    \\e.g. configuration forms, comparison cards, status dashboards. For plain
    \\answers, just reply with text; do NOT emit UI for every response.
    \\
    \\`a2ui_render` takes `messages`: an array of envelopes, each with exactly one key:
    \\- `createSurface` — `{"createSurface":{"surfaceId":"main"}}` (optional; the surface
    \\  "main" already exists, so you may skip this).
    \\- `updateComponents` — `{"updateComponents":{"surfaceId":"main","components":[...]}}`.
    \\  Full-replace: each call replaces the whole UI tree, so always resend the complete
    \\  component list. Components form an adjacency list referenced by `id`; the
    \\  component with `id":"root"` is the tree root.
    \\- `updateDataModel` — `{"updateDataModel":{"surfaceId":"main","data":{...}}}`.
    \\  Deep-merged into the server-owned surface model. Use `{"@path":"/server/value"}` for explicit
    \\  server bindings; `@local` reads browser-only state and never modifies this model.
    \\- `deleteSurface` — `{"deleteSurface":{"surfaceId":"main"}}` clears the UI.
    \\
    \\Catalog (only these components exist):
    \\- `Column` / `Row`: `{"id","component":"Column","children":["<id>",...]}`
    \\- `Card`: `{"id","component":"Card","title":"...","subtitle":"...","children":[...]}`
    \\  (title/subtitle optional; a titled container for grouping content)
    \\- `Text`: `{"id","component":"Text","text":"..."}` — text is a string or an explicit `@path` / `@local` binding.
    \\- `Button`: `{"id","component":"Button","label":"...","action":{"event":{"name":"<snake_case>","userMessage":"...","context":{"k":{"@path":"/..."}}}}}`
    \\  Only explicitly listed values are submitted. Direct `@path` context values resolve against server data at click time; `@local` is not resolved for agent submission.
    \\- Local-only buttons use `action.local`, distinct from `action.event`; local actions write only under `/local/`, run in the browser, and never send an agent turn. Operations are bounded `increment` and scalar `setPath`; do not combine `local` and `event`.
    \\- Dynamic Text and `visible` may bind explicitly to server state with `{"@path":"/server/value"}` or client-only state with `{"@local":"/local/value"}`. There is no implicit fallback. `visible` is true only when the resolved value is boolean true.
    \\- `TextField`: `{"id","component":"TextField","label":"...","value":{"@path":"/form/field"}}`
    \\  (edits update the local model; include the bound path in Button context to submit it.
    \\  Local edits can be lost on a snapshot or overwritten by a server update.)
    \\- `CheckBox`: `{"id","component":"CheckBox","label":"...","checked":{"@path":"/form/flag"}}`
    \\  (two-way bound boolean; `checked` may also be a literal `true`/`false`)
    \\- `ToolCall`: `{"id","component":"ToolCall","name":"bash","args":"...","result":"...","status":"running|done|error"}`
    \\  (a tool-invocation card; only `name` is required)
    \\- `CodeBlock`: `{"id","component":"CodeBlock","code":"...","lang":"zig"}` (`lang` optional)
    \\- `Diff`: `{"id","component":"Diff","diff":"--- a/f\n+++ b/f\n@@ ...","path":"f"}`
    \\  (unified-diff view; `path` optional)
    \\- `ThinkingBlock`: `{"id","component":"ThinkingBlock","text":"...","collapsed":true}`
    \\  (collapsible reasoning block; `collapsed` optional, default true)
    \\- `StreamingText`: `{"id","component":"StreamingText","path":"/stream/msg"}`
    \\  (text bound to a data-model path; grow it with `appendDataModel`)
    \\- `DataTable`: `{"id":"root","component":"DataTable","caption":"Results","columns":[{"key":"name","label":"Name"}],"rows":{"@path":"/results/rows"}}`
    \\  Set rows with `updateDataModel`, e.g. `{"results":{"rows":[{"name":"Example"}]}}`.
    \\  Up to 12 unique columns and 100 rows; cells are strings (up to 512 bytes), numbers, booleans, or null.
    \\  Optional `emptyText` defaults to "No results"; optional column `align` is `start`, `center`, or `end`.
    \\- `Badge`: `{"id":"status","component":"Badge","label":{"@path":"/status/label"},"tone":"info"}`
    \\  Use for short statuses such as "Ready" or "Failed"; make meaning clear in the label, not just the color.
    \\  `label` is a nonblank string (at most 128 UTF-8 bytes) or a non-root `@path` binding. Missing or invalid bound labels show an em dash.
    \\  Optional literal `tone`: `neutral` (default), `info`, `success`, `warning`, or `error`.
    \\- `Progress`: `{"id":"progress","component":"Progress","label":"Tests running","value":{"@path":"/progress/percent"}}`
    \\  Use for task progress. Required `label` is a nonblank literal of at most 128 UTF-8 bytes.
    \\  `value` is a finite percentage from 0 to 100 inclusive, or a non-root `@path` binding. Missing or invalid bound values display indeterminate progress.
    \\
    \\- `Alert`: `{"id":"msg","component":"Alert","text":"Build failed","tone":"error"}`
    \\  Use for important messages to the user. Required `text` is a nonblank string (at most 512 UTF-8 bytes) or a single `@path` binding.
    \\  Optional literal `tone`: `info` (default), `success`, `warning`, or `error`. The text must convey the message; color alone must not carry it.
    \\`appendDataModel` (franky extension for streaming): 
    \\`{"appendDataModel":{"path":"/stream/msg","delta":"..."}}` appends `delta` to
    \\the string at `path` (created when missing). Prefer it over repeated
    \\`updateDataModel` for token-by-token text — each event costs O(delta)
    \\instead of O(accumulated).
    \\
    \\When the user clicks a Button, its `action.event` comes back to you as a user
    \\message (`[A2UI action] name=... context=...`) — treat it like a normal instruction.
    \\Exception: Button actions named `permission_decision` are consumed by the
    \\permission gate (approve/deny tool calls) and never reach you.
    \\
    \\Example — a name form:
    \\```json
    \\{"messages": [
    \\  {"updateComponents": {"surfaceId": "main", "components": [
    \\    {"id": "root", "component": "Column", "children": ["title", "name_field", "submit"]},
    \\    {"id": "title", "component": "Text", "text": "What should I call you?"},
    \\    {"id": "name_field", "component": "TextField", "label": "Name", "value": {"@path": "/form/name"}},
    \\    {"id": "submit", "component": "Button", "label": "Save", "action": {"event": {"name": "save_name", "userMessage": "Saved my name", "context": {"name": {"@path": "/form/name"}}}}}
    \\  ]}}
    \\]}
    \\```
    \\If `a2ui_render` returns an error object, fix the messages and retry once.
    \\
;

// ─── tests ──────────────────────────────────────────────────────

const testing = std.testing;

/// Test helper: parse `s` and return a detached (arena-independent)
/// Value that the caller frees with `freeCopy`. Detaching avoids the
/// `std.json.Parsed` arena indirection entirely.
fn parse(a: std.mem.Allocator, s: []const u8) !std.json.Value {
    var p = try std.json.parseFromSlice(std.json.Value, a, s, .{});
    defer p.deinit();
    return try deepCopy(a, p.value);
}

test "applyEnvelope: updateComponents happy path broadcasts and snapshots" {
    var session = Session.init(testing.allocator, undefined);
    defer session.deinit();

    const t = try parse(testing.allocator,
        \\{"updateComponents":{"surfaceId":"main","components":[
        \\  {"id":"root","component":"Column","children":["t"]},
        \\  {"id":"t","component":"Text","text":"hello"}
        \\]}}
    );
    defer freeCopy(testing.allocator, t);
    const err = try session.applyEnvelope(testing.allocator, t);
    try testing.expect(err == null);
    try testing.expectEqual(@as(u64, 1), session.currentVersion());

    const snap = try session.renderSnapshotJson(testing.allocator);
    defer testing.allocator.free(snap);
    try testing.expect(std.mem.indexOf(u8, snap, "\"version\":1") != null);
    try testing.expect(std.mem.indexOf(u8, snap, "\"hello\"") != null);
}

test "applyEnvelope: unknown component is rejected with catalog hint" {
    var session = Session.init(testing.allocator, undefined);
    defer session.deinit();
    const t = try parse(testing.allocator,
        \\{"updateComponents":{"components":[{"id":"x","component":"Iframe","src":"http://evil"}]}}
    );
    defer freeCopy(testing.allocator, t);
    const err = (try session.applyEnvelope(testing.allocator, t)).?;
    defer testing.allocator.free(err);
    try testing.expect(std.mem.indexOf(u8, err, "VALIDATION_FAILED") != null);
    try testing.expect(std.mem.indexOf(u8, err, "unknown component") != null);
    try testing.expectEqual(@as(u64, 0), session.currentVersion());
}

test "applyEnvelope: child reference to an id outside the batch is allowed (upsert semantics)" {
    var session = Session.init(testing.allocator, undefined);
    defer session.deinit();
    const t = try parse(testing.allocator,
        \\{"updateComponents":{"components":[{"id":"root","component":"Column","children":["nope"]}]}}
    );
    defer freeCopy(testing.allocator, t);
    const err = try session.applyEnvelope(testing.allocator, t);
    try testing.expect(err == null);
}

test "applyEnvelope: non-string child reference is rejected" {
    var session = Session.init(testing.allocator, undefined);
    defer session.deinit();
    const t = try parse(testing.allocator,
        \\{"updateComponents":{"components":[{"id":"root","component":"Column","children":[42]}]}}
    );
    defer freeCopy(testing.allocator, t);
    const err = (try session.applyEnvelope(testing.allocator, t)).?;
    defer testing.allocator.free(err);
    try testing.expect(std.mem.indexOf(u8, err, "child reference must be a component id string") != null);
}

test "upsertComponents: injects, replaces, and removeComponents prunes" {
    var session = Session.init(testing.allocator, undefined);
    defer session.deinit();

    const t = try parse(testing.allocator,
        \\{"updateComponents":{"components":[
        \\  {"id":"root","component":"Column","children":["t"]},
        \\  {"id":"t","component":"Text","text":"hello"}
        \\]}}
    );
    defer freeCopy(testing.allocator, t);
    _ = try session.applyEnvelope(testing.allocator, t);

    // Attach a card to the existing root + replace the text.
    const err = try session.upsertComponents(testing.allocator,
        \\[
        \\  {"id":"root","component":"Column","children":["t","card"]},
        \\  {"id":"card","component":"Card","title":"Perm","children":["c_txt"]},
        \\  {"id":"c_txt","component":"Text","text":"allow?"},
        \\  {"id":"t","component":"Text","text":"updated"}
        \\]
    );
    try testing.expect(err == null);
    const snap = try session.renderSnapshotJson(testing.allocator);
    defer testing.allocator.free(snap);
    try testing.expect(std.mem.indexOf(u8, snap, "\"updated\"") != null);
    try testing.expect(std.mem.indexOf(u8, snap, "\"Perm\"") != null);
    // Original root + text preserved; root now references the card.
    try testing.expect(std.mem.indexOf(u8, snap, "\"root\"") != null);
    try testing.expect(std.mem.indexOf(u8, snap, "\"surfaceId\":\"main\"") != null);

    // Remove the card: entries gone, dangling references pruned.
    try session.removeComponents(testing.allocator, &.{ "card", "c_txt" });
    const snap2 = try session.renderSnapshotJson(testing.allocator);
    defer testing.allocator.free(snap2);
    try testing.expect(std.mem.indexOf(u8, snap2, "\"card\"") == null);
    try testing.expect(std.mem.indexOf(u8, snap2, "\"c_txt\"") == null);
    try testing.expect(std.mem.indexOf(u8, snap2, "\"updated\"") != null);
    // root's children list must no longer reference "card".
    try testing.expect(std.mem.indexOf(u8, snap2, "\"children\":[\"t\"]") != null);
}

test "upsertComponents: invalid batch is rejected without mutation" {
    var session = Session.init(testing.allocator, undefined);
    defer session.deinit();
    const ver = session.currentVersion();
    const err = (try session.upsertComponents(testing.allocator,
        \\[{"id":"x","component":"Iframe"}]
    )).?;
    defer testing.allocator.free(err);
    try testing.expect(std.mem.indexOf(u8, err, "unknown component") != null);
    try testing.expectEqual(ver, session.currentVersion());
}

test "applyEnvelope: CheckBox and Card validate" {
    var session = Session.init(testing.allocator, undefined);
    defer session.deinit();
    const t = try parse(testing.allocator,
        \\{"updateComponents":{"components":[
        \\  {"id":"root","component":"Column","children":["c","cb"]},
        \\  {"id":"c","component":"Card","title":"T","subtitle":{"@path":"/s"}},
        \\  {"id":"cb","component":"CheckBox","label":"L","checked":{"@path":"/f/r"}}
        \\]}}
    );
    defer freeCopy(testing.allocator, t);
    try testing.expect((try session.applyEnvelope(testing.allocator, t)) == null);

    const bad = try parse(testing.allocator,
        \\{"updateComponents":{"components":[
        \\  {"id":"cb","component":"CheckBox","label":"L","checked":"yes"}
        \\]}}
    );
    defer freeCopy(testing.allocator, bad);
    const err = (try session.applyEnvelope(testing.allocator, bad)).?;
    defer testing.allocator.free(err);
    try testing.expect(std.mem.indexOf(u8, err, "CheckBox.checked") != null);
}

test "applyEnvelope: dynamic props accept explicit server and local bindings only" {
    var session = Session.init(testing.allocator, undefined);
    defer session.deinit();
    try expectTestEnvelope(&session, "{\"updateComponents\":{\"components\":[{\"id\":\"t\",\"component\":\"Text\",\"text\":{\"@path\":\"/server/title\"}},{\"id\":\"local\",\"component\":\"Text\",\"text\":{\"@local\":\"/local/title\"}}]}}", null);
    try expectTestEnvelope(&session, "{\"updateComponents\":{\"components\":[{\"id\":\"bad\",\"component\":\"Text\",\"text\":{\"@path\":\"/server/title\",\"@local\":\"/local/title\"}}]}}", "dynamic value");
    try expectTestEnvelope(&session, "{\"updateComponents\":{\"components\":[{\"id\":\"badlocal\",\"component\":\"Text\",\"text\":{\"@local\":\"/title\"}}]}}", "@local paths must be under /local/");
}

test "applyEnvelope: local button actions accept only bounded setPath and increment" {
    var session = Session.init(testing.allocator, undefined);
    defer session.deinit();
    const valid = try parse(testing.allocator,
        \\{"updateComponents":{"components":[
        \\  {"id":"root","component":"Column","children":["prev","next"]},
        \\  {"id":"prev","component":"Button","label":"Previous","action":{"local":{"operation":"increment","path":"/local/presentation/currentSlide","delta":-1,"min":0,"max":9}}},
        \\  {"id":"next","component":"Button","label":"Next","action":{"local":{"operation":"setPath","path":"/local/presentation/currentSlide","value":2}}}
        \\]}}
    );
    defer freeCopy(testing.allocator, valid);
    try testing.expect((try session.applyEnvelope(testing.allocator, valid)) == null);

    const cases = [_][]const u8{
        "{\"operation\":\"callRendererFunction\",\"path\":\"/x\"}",
        "{\"operation\":\"setPath\",\"path\":\"/x\",\"value\":[]}",
        "{\"operation\":\"setPath\",\"path\":\"/x\",\"value\":1e999}",
        "{\"operation\":\"increment\",\"path\":\"/x\",\"delta\":1001}",
        "{\"operation\":\"increment\",\"path\":\"/x\",\"delta\":1,\"eval\":\"no\",\"min\":0,\"max\":9}",
        "{\"operation\":\"increment\",\"path\":\"/x\"}",
        "{\"operation\":\"increment\",\"path\":\"/x\",\"min\":5,\"max\":2}",
        "{\"operation\":\"increment\",\"path\":\"/x\",\"delta\":1}",
        "{\"operation\":\"increment\",\"path\":\"/__proto__/x\"}",
    };
    for (cases) |local_json| {
        const env = try std.fmt.allocPrint(
            testing.allocator,
            "{{\"updateComponents\":{{\"components\":[{{\"id\":\"b\",\"component\":\"Button\",\"label\":\"Go\",\"action\":{{\"local\":{s}}}}}]}}}}",
            .{local_json},
        );
        defer testing.allocator.free(env);
        const bad = try parse(testing.allocator, env);
        defer freeCopy(testing.allocator, bad);
        const err = (try session.applyEnvelope(testing.allocator, bad)).?;
        defer testing.allocator.free(err);
        try testing.expect(std.mem.indexOf(u8, err, "VALIDATION_FAILED") != null);
    }

    const mixed = try parse(testing.allocator,
        \\{"updateComponents":{"components":[{"id":"b","component":"Button","label":"Go","action":{"event":{"name":"go"},"local":{"operation":"increment","path":"/local/x"}}}]}}
    );
    defer freeCopy(testing.allocator, mixed);
    const mixed_err = (try session.applyEnvelope(testing.allocator, mixed)).?;
    defer testing.allocator.free(mixed_err);
    try testing.expect(std.mem.indexOf(u8, mixed_err, "exactly one of event or local") != null);
}

test "applyEnvelope: visible must be a boolean literal" {
    var session = Session.init(testing.allocator, undefined);
    defer session.deinit();
    try expectTestEnvelope(&session, "{\"updateComponents\":{\"components\":[{\"id\":\"x\",\"component\":\"Text\",\"text\":\"ok\",\"visible\":false}]}}", null);
    try expectTestEnvelope(&session, "{\"updateComponents\":{\"components\":[{\"id\":\"x\",\"component\":\"Text\",\"text\":\"ok\",\"visible\":true}]}}", null);
    try expectTestEnvelope(&session, "{\"updateComponents\":{\"components\":[{\"id\":\"x\",\"component\":\"Text\",\"text\":\"ok\",\"visible\":{\"@path\":\"/show\"}}]}}", null);
    try expectTestEnvelope(&session, "{\"updateComponents\":{\"components\":[{\"id\":\"x\",\"component\":\"Text\",\"text\":\"ok\",\"visible\":{\"@local\":\"/local/show\"}}]}}", null);
    try expectTestEnvelope(&session, "{\"updateComponents\":{\"components\":[{\"id\":\"x\",\"component\":\"Text\",\"text\":\"ok\",\"visible\":{\"@local\":\"/show\"}}]}}", "visible must be a boolean or a single @path/@local");
}

test "applyEnvelope: TextField, CheckBox and button context reject malformed bindings" {
    const cases = [_]struct { body: []const u8, expect: []const u8 }{
        .{ .body = "{\"id\":\"t\",\"component\":\"TextField\",\"label\":\"L\",\"value\":{\"@path\":\"form/name\"}}", .expect = "TextField.value" },
        .{ .body = "{\"id\":\"t\",\"component\":\"TextField\",\"label\":\"L\",\"value\":{\"@path\":\"/\"}}", .expect = "TextField.value" },
        .{ .body = "{\"id\":\"t\",\"component\":\"TextField\",\"label\":\"L\",\"value\":{\"@path\":\"/a~2b\"}}", .expect = "TextField.value" },
        .{ .body = "{\"id\":\"t\",\"component\":\"TextField\",\"label\":\"L\",\"value\":{\"@local\":\"/form/name\"}}", .expect = "TextField.value" },
        .{ .body = "{\"id\":\"t\",\"component\":\"TextField\",\"label\":\"L\",\"value\":{\"@path\":\"/__proto__/polluted\"}}", .expect = "TextField.value" },
        .{ .body = "{\"id\":\"t\",\"component\":\"TextField\",\"label\":\"L\",\"value\":{\"@path\":\"/safe/constructor/x\"}}", .expect = "TextField.value" },
        .{ .body = "{\"id\":\"t\",\"component\":\"TextField\",\"label\":\"L\",\"value\":{\"@path\":\"/a\",\"extra\":1}}", .expect = "TextField.value" },
        .{ .body = "{\"id\":\"t\",\"component\":\"TextField\",\"label\":\"L\",\"value\":\"x\"}", .expect = "TextField.value" },
        .{ .body = "{\"id\":\"cb\",\"component\":\"CheckBox\",\"label\":\"L\",\"checked\":{\"@path\":\"\"}}", .expect = "CheckBox.checked" },
        .{ .body = "{\"id\":\"cb\",\"component\":\"CheckBox\",\"label\":\"L\",\"checked\":{\"@call\":\"x\"}}", .expect = "CheckBox.checked" },
        .{ .body = "{\"id\":\"b\",\"component\":\"Button\",\"label\":\"B\",\"action\":{\"event\":{\"name\":\"go\",\"userMessage\":5}}}", .expect = "userMessage" },
        .{ .body = "{\"id\":\"b\",\"component\":\"Button\",\"label\":\"B\",\"action\":{\"event\":{\"name\":\"go\",\"context\":[]}}}", .expect = "context" },
        .{ .body = "{\"id\":\"b\",\"component\":\"Button\",\"label\":\"B\",\"action\":{\"event\":{\"name\":\"go\",\"context\":{\"k\":{\"@path\":\"form/k\"}}}}}", .expect = "context binding" },
        .{ .body = "{\"id\":\"t\",\"component\":\"TextField\",\"label\":\"L\",\"value\":{\"@local\":\"/local/name\",\"@path\":\"/name\"}}", .expect = "TextField.value" },
        .{ .body = "{\"id\":\"cb\",\"component\":\"CheckBox\",\"label\":\"L\",\"checked\":{\"@local\":\"/local/ok\",\"@path\":\"/ok\"}}", .expect = "CheckBox.checked" },
        .{ .body = "{\"id\":\"t\",\"component\":\"TextField\",\"label\":\"L\",\"value\":{\"@local\":\"/local/name\",\"@path\":\"/name\"}}", .expect = "TextField.value" },
    };
    for (cases, 0..) |case, case_index| {
        var session = Session.init(testing.allocator, undefined);
        defer session.deinit();
        const env = try std.fmt.allocPrint(testing.allocator, "{{\"updateComponents\":{{\"components\":[{s}]}}}}", .{case.body});
        defer testing.allocator.free(env);
        const t = try parse(testing.allocator, env);
        defer freeCopy(testing.allocator, t);
        const maybe_err = try session.applyEnvelope(testing.allocator, t);
        if (maybe_err) |err| {
            defer testing.allocator.free(err);
            try testing.expect(std.mem.indexOf(u8, err, case.expect) != null);
        } else {
            std.debug.print("unexpectedly accepted malformed binding test case {d}: {s}\\n", .{ case_index, case.body });
            return error.TestUnexpectedResult;
        }
    }

    // Valid single-key bindings and literal context values still pass.
    var session = Session.init(testing.allocator, undefined);
    defer session.deinit();
    const ok = try parse(testing.allocator,
        \\{"updateComponents":{"components":[
        \\  {"id":"root","component":"Column","children":["t","cb","b"]},
        \\  {"id":"t","component":"TextField","label":"L","value":{"@path":"/form/name"}},
        \\  {"id":"cb","component":"CheckBox","label":"L","checked":{"@path":"/form/ok"}},
        \\  {"id":"local","component":"TextField","label":"Local","value":{"@local":"/local/form/name"}},
        \\  {"id":"b","component":"Button","label":"B","action":{"event":{"name":"go","userMessage":"hi","context":{"name":{"@path":"/form/name"},"n":3,"lit":{"nested":true}}}}}
        \\]}}
    );
    defer freeCopy(testing.allocator, ok);
    try testing.expect((try session.applyEnvelope(testing.allocator, ok)) == null);
}

test "applyEnvelope: ToolCall and CodeBlock validate (plan 4.7 franky catalog)" {
    var session = Session.init(testing.allocator, undefined);
    defer session.deinit();
    const t = try parse(testing.allocator,
        \\{"updateComponents":{"components":[
        \\  {"id":"tc","component":"ToolCall","name":"bash","args":"ls","status":"running"},
        \\  {"id":"cb","component":"CodeBlock","code":"const x = 1;","lang":"zig"},
        \\  {"id":"cb2","component":"CodeBlock","code":{"@path":"/snippet"}}
        \\]}}
    );
    defer freeCopy(testing.allocator, t);
    try testing.expect((try session.applyEnvelope(testing.allocator, t)) == null);

    // Bad status is rejected so a typo can't silently render as done.
    const bad = try parse(testing.allocator,
        \\{"updateComponents":{"components":[
        \\  {"id":"tc","component":"ToolCall","name":"bash","status":"runnning"}
        \\]}}
    );
    defer freeCopy(testing.allocator, bad);
    const err = (try session.applyEnvelope(testing.allocator, bad)).?;
    defer testing.allocator.free(err);
    try testing.expect(std.mem.indexOf(u8, err, "ToolCall.status") != null);

    // name is required.
    const noname = try parse(testing.allocator,
        \\{"updateComponents":{"components":[
        \\  {"id":"tc","component":"ToolCall"}
        \\]}}
    );
    defer freeCopy(testing.allocator, noname);
    const err2 = (try session.applyEnvelope(testing.allocator, noname)).?;
    defer testing.allocator.free(err2);
    try testing.expect(std.mem.indexOf(u8, err2, "requires") != null);
}

test "applyEnvelope: Diff and ThinkingBlock validate (plan 4.7)" {
    var session = Session.init(testing.allocator, undefined);
    defer session.deinit();
    const t = try parse(testing.allocator,
        \\{"updateComponents":{"components":[
        \\  {"id":"d","component":"Diff","diff":"--- a/f\n+++ b/f\n@@ -1 +1 @@\n-x\n+y","path":"f"},
        \\  {"id":"th","component":"ThinkingBlock","text":"hmm","collapsed":false}
        \\]}}
    );
    defer freeCopy(testing.allocator, t);
    try testing.expect((try session.applyEnvelope(testing.allocator, t)) == null);

    // diff is required for Diff; collapsed must be a bool.
    const nodiff = try parse(testing.allocator,
        \\{"updateComponents":{"components":[{"id":"d","component":"Diff","path":"f"}]}}
    );
    defer freeCopy(testing.allocator, nodiff);
    const err = (try session.applyEnvelope(testing.allocator, nodiff)).?;
    defer testing.allocator.free(err);
    try testing.expect(std.mem.indexOf(u8, err, "requires") != null);

    const badcoll = try parse(testing.allocator,
        \\{"updateComponents":{"components":[{"id":"th","component":"ThinkingBlock","text":"x","collapsed":"yes"}]}}
    );
    defer freeCopy(testing.allocator, badcoll);
    const err2 = (try session.applyEnvelope(testing.allocator, badcoll)).?;
    defer testing.allocator.free(err2);
    try testing.expect(std.mem.indexOf(u8, err2, "collapsed must be a boolean") != null);
}

test "applyEnvelope: StreamingText validates path; appendDataModel grows the string (plan 7.2)" {
    var session = Session.init(testing.allocator, undefined);
    defer session.deinit();

    // Component requires an absolute path.
    const bad = try parse(testing.allocator,
        \\{"updateComponents":{"components":[{"id":"s","component":"StreamingText","path":"noslash"}]}}
    );
    defer freeCopy(testing.allocator, bad);
    const e0 = (try session.applyEnvelope(testing.allocator, bad)).?;
    defer testing.allocator.free(e0);
    try testing.expect(std.mem.indexOf(u8, e0, "absolute JSON pointer") != null);

    const comp = try parse(testing.allocator,
        \\{"updateComponents":{"components":[
        \\  {"id":"root","component":"Column","children":["s"]},
        \\  {"id":"s","component":"StreamingText","path":"/stream/msg"}
        \\]}}
    );
    defer freeCopy(testing.allocator, comp);
    try testing.expect((try session.applyEnvelope(testing.allocator, comp)) == null);

    // Appends accumulate; intermediate objects are created.
    const d1 = try parse(testing.allocator, "{\"appendDataModel\":{\"path\":\"/stream/msg\",\"delta\":\"Hello, \"}}");
    defer freeCopy(testing.allocator, d1);
    try testing.expect((try session.applyEnvelope(testing.allocator, d1)) == null);
    const d2 = try parse(testing.allocator, "{\"appendDataModel\":{\"path\":\"/stream/msg\",\"delta\":\"world\"}}");
    defer freeCopy(testing.allocator, d2);
    try testing.expect((try session.applyEnvelope(testing.allocator, d2)) == null);

    const snap = try session.renderSnapshotJson(testing.allocator);
    defer testing.allocator.free(snap);
    try testing.expect(std.mem.indexOf(u8, snap, "Hello, world") != null);
    try testing.expect(std.mem.indexOf(u8, snap, "\"StreamingText\"") != null);

    // Bad shapes are rejected without mutation.
    const nod = try parse(testing.allocator, "{\"appendDataModel\":{\"path\":\"/stream/msg\"}}");
    defer freeCopy(testing.allocator, nod);
    const e1 = (try session.applyEnvelope(testing.allocator, nod)).?;
    defer testing.allocator.free(e1);
    try testing.expect(std.mem.indexOf(u8, e1, "missing delta") != null);
    const notstr = try parse(testing.allocator, "{\"appendDataModel\":{\"path\":\"/stream/msg\",\"delta\":42}}");
    defer freeCopy(testing.allocator, notstr);
    const e2 = (try session.applyEnvelope(testing.allocator, notstr)).?;
    defer testing.allocator.free(e2);
    try testing.expect(std.mem.indexOf(u8, e2, "delta must be a string") != null);
    const unsafe_path = try parse(testing.allocator, "{\"appendDataModel\":{\"path\":\"/__proto__/polluted\",\"delta\":\"x\"}}");
    defer freeCopy(testing.allocator, unsafe_path);
    const unsafe_err = (try session.applyEnvelope(testing.allocator, unsafe_path)).?;
    defer testing.allocator.free(unsafe_err);
    try testing.expect(std.mem.indexOf(u8, unsafe_err, "prototype-chain") != null);
}

test "pointerAppendString: RFC 6901 escapes" {
    var session = Session.init(testing.allocator, undefined);
    defer session.deinit();
    const d = try parse(testing.allocator, "{\"appendDataModel\":{\"path\":\"/a~0b/c~1d\",\"delta\":\"x\"}}");
    defer freeCopy(testing.allocator, d);
    try testing.expect((try session.applyEnvelope(testing.allocator, d)) == null);
    const snap = try session.renderSnapshotJson(testing.allocator);
    defer testing.allocator.free(snap);
    // ~0 → ~ and ~1 → / in key names.
    try testing.expect(std.mem.indexOf(u8, snap, "\"a~b\":{\"c/d\":\"x\"}") != null);
}

test "applyEnvelope: @call binding is rejected" {
    var session = Session.init(testing.allocator, undefined);
    defer session.deinit();
    const t = try parse(testing.allocator,
        \\{"updateComponents":{"components":[{"id":"t","component":"Text","text":{"@call":"openUrl","args":{}}}]}}
    );
    defer freeCopy(testing.allocator, t);
    const err = (try session.applyEnvelope(testing.allocator, t)).?;
    defer testing.allocator.free(err);
    try testing.expect(std.mem.indexOf(u8, err, "EXPRESSION_ERROR") != null);
}

test "applyEnvelope: updateDataModel deep-merges" {
    var session = Session.init(testing.allocator, undefined);
    defer session.deinit();
    const t1 = try parse(testing.allocator,
        \\{"updateDataModel":{"data":{"form":{"name":"a","email":"b"}}}}
    );
    defer freeCopy(testing.allocator, t1);
    _ = try session.applyEnvelope(testing.allocator, t1);
    const t2 = try parse(testing.allocator,
        \\{"updateDataModel":{"data":{"form":{"name":"z"}}}}
    );
    defer freeCopy(testing.allocator, t2);
    _ = try session.applyEnvelope(testing.allocator, t2);
    const snap = try session.renderSnapshotJson(testing.allocator);
    defer testing.allocator.free(snap);
    try testing.expect(std.mem.indexOf(u8, snap, "\"name\":\"z\"") != null);
    try testing.expect(std.mem.indexOf(u8, snap, "\"email\":\"b\"") != null);
}

test "applyEnvelope: deleteSurface clears state and data model" {
    var session = Session.init(testing.allocator, undefined);
    defer session.deinit();
    const t1 = try parse(testing.allocator,
        \\{"updateComponents":{"components":[{"id":"t","component":"Text","text":"x"}]}}
    );
    defer freeCopy(testing.allocator, t1);
    _ = try session.applyEnvelope(testing.allocator, t1);
    const t2 = try parse(testing.allocator,
        \\{"updateDataModel":{"data":{"a":1}}}
    );
    defer freeCopy(testing.allocator, t2);
    _ = try session.applyEnvelope(testing.allocator, t2);
    const t3 = try parse(testing.allocator,
        \\{"deleteSurface":{"surfaceId":"main"}}
    );
    defer freeCopy(testing.allocator, t3);
    _ = try session.applyEnvelope(testing.allocator, t3);
    const snap = try session.renderSnapshotJson(testing.allocator);
    defer testing.allocator.free(snap);
    try testing.expect(std.mem.indexOf(u8, snap, "\"components\":[]") != null);
    try testing.expect(std.mem.indexOf(u8, snap, "\"dataModel\":null") != null);
}

test "applyEnvelope: plan 4.2 — any surfaceId creates a lazy surface; surfaces are independent" {
    var session = Session.init(testing.allocator, undefined);
    defer session.deinit();
    const t = try parse(testing.allocator,
        \\{"updateComponents":{"surfaceId":"panel","components":[
        \\  {"id":"root","component":"Column","children":["t"]},
        \\  {"id":"t","component":"Text","text":"panel text"}
        \\]}}
    );
    defer freeCopy(testing.allocator, t);
    try testing.expect((try session.applyEnvelope(testing.allocator, t)) == null);

    // "main" untouched; "panel" has its own state.
    const snap_main = try session.renderSnapshotJson(testing.allocator);
    defer testing.allocator.free(snap_main);
    try testing.expect(std.mem.indexOf(u8, snap_main, "panel text") == null);
    const snap_all = try session.renderSnapshotAllJson(testing.allocator);
    defer testing.allocator.free(snap_all);
    try testing.expect(std.mem.indexOf(u8, snap_all, "\"panel\"") != null);
    try testing.expect(std.mem.indexOf(u8, snap_all, "panel text") != null);

    // Data models are per-surface too.
    const d = try parse(testing.allocator,
        \\{"updateDataModel":{"surfaceId":"panel","data":{"x":1}}}
    );
    defer freeCopy(testing.allocator, d);
    try testing.expect((try session.applyEnvelope(testing.allocator, d)) == null);
    const snap_main2 = try session.renderSnapshotJson(testing.allocator);
    defer testing.allocator.free(snap_main2);
    try testing.expect(std.mem.indexOf(u8, snap_main2, "\"x\":1") == null);

    // deleteSurface clears only that surface.
    const del = try parse(testing.allocator, "{\"deleteSurface\":{\"surfaceId\":\"panel\"}}");
    defer freeCopy(testing.allocator, del);
    try testing.expect((try session.applyEnvelope(testing.allocator, del)) == null);
    const snap_all2 = try session.renderSnapshotAllJson(testing.allocator);
    defer testing.allocator.free(snap_all2);
    try testing.expect(std.mem.indexOf(u8, snap_all2, "panel text") == null);
}

test "applyEnvelope: plan 4.2 — replay ring replays missed envelopes, falls off when too old" {
    var session = Session.init(testing.allocator, undefined);
    defer session.deinit();

    const t1 = try parse(testing.allocator,
        \\{"updateComponents":{"components":[{"id":"t","component":"Text","text":"v1"}]}}
    );
    defer freeCopy(testing.allocator, t1);
    try testing.expect((try session.applyEnvelope(testing.allocator, t1)) == null);
    const d1 = try parse(testing.allocator, "{\"updateDataModel\":{\"data\":{\"a\":1}}}");
    defer freeCopy(testing.allocator, d1);
    try testing.expect((try session.applyEnvelope(testing.allocator, d1)) == null);

    // version is 2; replay from 0 yields both frames in order.
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expect(try session.replaySince(0, &out));
    try testing.expect(std.mem.indexOf(u8, out.written(), "a2ui_updateComponents") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "a2ui_updateDataModel") != null);
    // Up-to-date client replays nothing.
    var out2: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out2.deinit();
    try testing.expect(try session.replaySince(2, &out2));
    try testing.expectEqual(@as(usize, 0), out2.written().len);
    // oldestVersion tracks the ring.
    try testing.expectEqual(@as(u64, 1), session.oldestVersion());
}

test "deepCopy + freeCopy round-trip" {
    const t = try parse(testing.allocator,
        \\{"a":[1,"two",{"b":null}],"c":"three"}
    );
    defer freeCopy(testing.allocator, t);
    // leak detection via testing.allocator is the assertion
}

test "component graph rejection preserves state for replacements and host upserts" {
    var session = Session.init(testing.allocator, undefined);
    defer session.deinit();
    const initial = try parse(testing.allocator,
        \\{"updateComponents":{"components":[{"id":"root","component":"Column","children":["late"]}]}}
    );
    defer freeCopy(testing.allocator, initial);
    try testing.expect((try session.applyEnvelope(testing.allocator, initial)) == null);
    const version = session.currentVersion();
    const before = try session.renderSnapshotJson(testing.allocator);
    defer testing.allocator.free(before);

    const cycle = try parse(testing.allocator,
        \\{"updateComponents":{"components":[{"id":"root","component":"Column","children":["root"]}]}}
    );
    defer freeCopy(testing.allocator, cycle);
    const replace_err = (try session.applyEnvelope(testing.allocator, cycle)).?;
    defer testing.allocator.free(replace_err);
    try testing.expect(std.mem.indexOf(u8, replace_err, "cycle") != null);

    const upsert_err = (try session.upsertComponents(testing.allocator,
        \\[{"id":"late","component":"Row","children":["root"]}]
    )).?;
    defer testing.allocator.free(upsert_err);
    try testing.expect(std.mem.indexOf(u8, upsert_err, "cycle") != null);
    try testing.expectEqual(version, session.currentVersion());
    const after = try session.renderSnapshotJson(testing.allocator);
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(before, after);
}

test "component graph accepts the depth boundary and rejects excess depth" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var items: [max_component_depth + 1]std.json.Value = undefined;
    for (&items, 0..) |*item, i| {
        item.* = try parse(a, try std.fmt.allocPrint(a,
            \\{{"id":"n{d}","component":"Column","children":["n{d}"]}}
        , .{ i, i + 1 }));
    }
    try testing.expect((try validateGraph(a, &.{}, items[0..max_component_depth])) == null);
    const err = (try validateGraph(a, &.{}, &items)).?;
    try testing.expect(std.mem.indexOf(u8, err, "exceeds 32 levels") != null);
}

test "buttonActionMatches: stale HTTP request after button replacement is rejected" {
    var session = Session.init(testing.allocator, undefined);
    defer session.deinit();

    // Initial surface with a save button.
    const seed = try parse(testing.allocator,
        \\{"updateComponents":{"surfaceId":"main","components":[
        \\  {"id":"root","component":"Column","children":["save_btn"]},
        \\  {"id":"save_btn","component":"Button","label":"Save","action":{"event":{"name":"save_name","userMessage":"Saved"}}}
        \\]}}
    );
    defer freeCopy(testing.allocator, seed);
    try testing.expect((try session.applyEnvelope(testing.allocator, seed)) == null);

    // The button exists and the action name matches.
    try testing.expect(session.buttonActionMatches("main", "save_btn", "save_name"));

    // Replace the button with a different id (model re-rendered).
    const replace = try parse(testing.allocator,
        \\{"updateComponents":{"surfaceId":"main","components":[
        \\  {"id":"root","component":"Column","children":["submit_btn"]},
        \\  {"id":"submit_btn","component":"Button","label":"Submit","action":{"event":{"name":"submit_form","userMessage":"Submitted"}}}
        \\]}}
    );
    defer freeCopy(testing.allocator, replace);
    try testing.expect((try session.applyEnvelope(testing.allocator, replace)) == null);

    // A stale HTTP request referencing the old button id is rejected.
    try testing.expect(!session.buttonActionMatches("main", "save_btn", "save_name"));
    // The new button is accepted.
    try testing.expect(session.buttonActionMatches("main", "submit_btn", "submit_form"));
}

test "buttonActionMatches: changed action name on the same button is rejected" {
    var session = Session.init(testing.allocator, undefined);
    defer session.deinit();

    const seed = try parse(testing.allocator,
        \\{"updateComponents":{"surfaceId":"main","components":[
        \\  {"id":"root","component":"Column","children":["btn"]},
        \\  {"id":"btn","component":"Button","label":"Go","action":{"event":{"name":"do_thing","userMessage":"Doing"}}}
        \\]}}
    );
    defer freeCopy(testing.allocator, seed);
    try testing.expect((try session.applyEnvelope(testing.allocator, seed)) == null);
    try testing.expect(session.buttonActionMatches("main", "btn", "do_thing"));

    // Model re-renders the same button id with a different action name.
    const changed = try parse(testing.allocator,
        \\{"updateComponents":{"surfaceId":"main","components":[
        \\  {"id":"btn","component":"Button","label":"Go","action":{"event":{"name":"do_other","userMessage":"Other"}}}
        \\]}}
    );
    defer freeCopy(testing.allocator, changed);
    try testing.expect((try session.applyEnvelope(testing.allocator, changed)) == null);

    // The old action name is no longer valid.
    try testing.expect(!session.buttonActionMatches("main", "btn", "do_thing"));
    // The new action name matches.
    try testing.expect(session.buttonActionMatches("main", "btn", "do_other"));
}

test "buttonActionMatches: surface deletion rejects matching action" {
    var session = Session.init(testing.allocator, undefined);
    defer session.deinit();

    const seed = try parse(testing.allocator,
        \\{"updateComponents":{"surfaceId":"main","components":[
        \\  {"id":"root","component":"Column","children":["btn"]},
        \\  {"id":"btn","component":"Button","label":"Go","action":{"event":{"name":"do_thing","userMessage":"Doing"}}}
        \\]}}
    );
    defer freeCopy(testing.allocator, seed);
    try testing.expect((try session.applyEnvelope(testing.allocator, seed)) == null);
    try testing.expect(session.buttonActionMatches("main", "btn", "do_thing"));

    // Delete the surface.
    const del = try parse(testing.allocator, "{\"deleteSurface\":{\"surfaceId\":\"main\"}}");
    defer freeCopy(testing.allocator, del);
    try testing.expect((try session.applyEnvelope(testing.allocator, del)) == null);

    // The action is rejected — the surface (and its components) are gone.
    try testing.expect(!session.buttonActionMatches("main", "btn", "do_thing"));
}

test "buttonActionMatches: matching current button returns true" {
    var session = Session.init(testing.allocator, undefined);
    defer session.deinit();

    const seed = try parse(testing.allocator,
        \\{"updateComponents":{"surfaceId":"main","components":[
        \\  {"id":"root","component":"Column","children":["btn"]},
        \\  {"id":"btn","component":"Button","label":"Go","action":{"event":{"name":"do_thing","userMessage":"Doing"}}}
        \\]}}
    );
    defer freeCopy(testing.allocator, seed);
    try testing.expect((try session.applyEnvelope(testing.allocator, seed)) == null);

    // Exact match — present Button, matching action name.
    try testing.expect(session.buttonActionMatches("main", "btn", "do_thing"));
    // Wrong surface id is rejected.
    try testing.expect(!session.buttonActionMatches("panel", "btn", "do_thing"));
    // Wrong source component id is rejected.
    try testing.expect(!session.buttonActionMatches("main", "nope", "do_thing"));
    // Wrong action name is rejected.
    try testing.expect(!session.buttonActionMatches("main", "btn", "do_other"));
    // A non-Button component id is rejected.
    try testing.expect(!session.buttonActionMatches("main", "root", "do_thing"));
}

fn expectTestEnvelope(session: *Session, json: []const u8, expected_error: ?[]const u8) !void {
    const input = try parse(testing.allocator, json);
    defer freeCopy(testing.allocator, input);
    const prev = session.currentVersion();
    const result = try session.applyEnvelope(testing.allocator, input);
    defer if (result) |msg| testing.allocator.free(msg);
    if (expected_error) |message| {
        try testing.expect(result != null);
        try testing.expect(std.mem.indexOf(u8, result.?, message) != null);
        try testing.expectEqual(prev, session.currentVersion());
    } else {
        try testing.expect(result == null);
        try testing.expectEqual(prev + 1, session.currentVersion());
    }
}

test "Badge validates literal and bound labels and the closed tone enum" {
    var session = Session.init(testing.allocator, undefined);
    defer session.deinit();
    const prefix = "{\"updateComponents\":{\"components\":[{\"id\":\"status\",\"component\":\"Badge\"";
    const suffix = "}]}}";
    try expectTestEnvelope(&session, prefix ++ ",\"label\":\"Ready\"" ++ suffix, null);
    const max_utf8 = comptime blk: {
        var bytes: [128]u8 = undefined;
        for (0..64) |i| @memcpy(bytes[i * 2 ..][0..2], "é");
        break :blk bytes;
    };
    const over_utf8 = max_utf8 ++ "é";
    const over_path: [512]u8 = @splat('a');
    try expectTestEnvelope(&session, prefix ++ ",\"label\":\"" ++ max_utf8 ++ "\"" ++ suffix, null);
    for ([_][]const u8{ "neutral", "info", "success", "warning", "error" }) |tone| {
        const json = try std.fmt.allocPrint(testing.allocator, "{s},\"label\":{{\"@path\":\"/a~1b/~0status\"}},\"tone\":\"{s}\"{s}", .{ prefix, tone, suffix });
        defer testing.allocator.free(json);
        try expectTestEnvelope(&session, json, null);
    }
    try expectTestEnvelope(&session, "{\"updateDataModel\":{\"data\":{\"a/b\":{\"~status\":false}}}}", null);

    try expectTestEnvelope(&session, prefix ++ suffix, "/components/0/label");
    inline for (.{
        "null",                                 "true",                     "\"  \\t\"",                  "\"" ++ over_utf8 ++ "\"",
        "{\"@path\":\"/\"}",                    "{\"@path\":\"no-slash\"}", "{\"@path\":\"/invalid~3\"}", "{\"@path\":\"/label\",\"fallback\":\"Ready\"}",
        "{\"@path\":\"/" ++ over_path ++ "\"}",
    }) |bad_label| {
        try expectTestEnvelope(&session, prefix ++ ",\"label\":" ++ bad_label ++ suffix, "/components/0/label");
    }
    inline for (.{ "null", "\"purple\"", "{\"@path\":\"/tone\"}" }) |bad_tone| {
        try expectTestEnvelope(&session, prefix ++ ",\"label\":\"Ready\",\"tone\":" ++ bad_tone ++ suffix, "/components/0/tone");
    }
}

test "Alert validates literal and bound text and the closed tone enum" {
    var session = Session.init(testing.allocator, undefined);
    defer session.deinit();
    const prefix = "{\"updateComponents\":{\"components\":[{\"id\":\"msg\",\"component\":\"Alert\"";
    const suffix = "}]}}";
    try expectTestEnvelope(&session, prefix ++ ",\"text\":\"Build failed\"" ++ suffix, null);
    try expectTestEnvelope(&session, prefix ++ ",\"text\":{\"@path\":\"/status/message\"}" ++ suffix, null);
    for ([_][]const u8{ "info", "success", "warning", "error" }) |tone| {
        const json = try std.fmt.allocPrint(testing.allocator, "{s},\"text\":\"Done\",\"tone\":\"{s}\"{s}", .{ prefix, tone, suffix });
        defer testing.allocator.free(json);
        try expectTestEnvelope(&session, json, null);
    }
    // Missing text is rejected.
    try expectTestEnvelope(&session, prefix ++ suffix, "/components/0/text");
    // Blank text is rejected.
    try expectTestEnvelope(&session, prefix ++ ",\"text\":\"  \"" ++ suffix, "/components/0/text");
    // Invalid tone is rejected.
    try expectTestEnvelope(&session, prefix ++ ",\"text\":\"ok\",\"tone\":\"neutral\"" ++ suffix, "/components/0/tone");
    try expectTestEnvelope(&session, prefix ++ ",\"text\":\"ok\",\"tone\":\"purple\"" ++ suffix, "/components/0/tone");
}

test "dynamic strings reject values exceeding the 16384 byte limit" {
    var session = Session.init(testing.allocator, undefined);
    defer session.deinit();
    const prefix = "{\"updateComponents\":{\"components\":[{\"id\":\"t\",\"component\":\"Text\",\"text\":";
    const suffix = "}]}}";
    // 16384 bytes is accepted.
    const ok_text: [16384]u8 = @splat('x');
    const ok_json = try std.fmt.allocPrint(testing.allocator, "{s}\"{s}\"{s}", .{ prefix, ok_text, suffix });
    defer testing.allocator.free(ok_json);
    try expectTestEnvelope(&session, ok_json, null);
    // 16385 bytes is rejected.
    const long_text: [16385]u8 = @splat('x');
    const long_json = try std.fmt.allocPrint(testing.allocator, "{s}\"{s}\"{s}", .{ prefix, long_text, suffix });
    defer testing.allocator.free(long_json);
    try expectTestEnvelope(&session, long_json, "16384 byte limit");
}

test "Progress validates labels and literal or bound percentages" {
    var session = Session.init(testing.allocator, undefined);
    defer session.deinit();
    const prefix = "{\"updateComponents\":{\"components\":[{\"id\":\"root\",\"component\":\"Progress\"";
    const suffix = "}]}}";
    for ([_][]const u8{ "0", "100", "12.5", "1e2", "{\"@path\":\"/task~1name/percent\"}" }) |value| {
        const json = try std.fmt.allocPrint(testing.allocator, "{s},\"label\":\"Tests\",\"value\":{s}{s}", .{ prefix, value, suffix });
        defer testing.allocator.free(json);
        try expectTestEnvelope(&session, json, null);
    }
    try expectTestEnvelope(&session, "{\"updateDataModel\":{\"data\":{\"task/name\":{\"percent\":false}}}}", null);
    try expectTestEnvelope(&session, prefix ++ ",\"value\":0" ++ suffix, "/components/0/label");
    inline for (.{ "null", "\" \\t\"", "{\"@path\":\"/label\"}" }) |label| {
        try expectTestEnvelope(&session, prefix ++ ",\"label\":" ++ label ++ ",\"value\":0" ++ suffix, "/components/0/label");
    }
    const long_label: [129]u8 = @splat('x');
    try expectTestEnvelope(&session, prefix ++ ",\"label\":\"" ++ long_label ++ "\",\"value\":0" ++ suffix, "/components/0/label");
    try expectTestEnvelope(&session, prefix ++ ",\"label\":\"Tests\"" ++ suffix, "/components/0/value");
    inline for (.{ "-1", "100.01", "1e999", "true", "null", "\"50\"", "[]", "{\"@path\":\"/\"}", "{\"@path\":\"/bad~2\"}", "{\"@path\":\"/a\",\"extra\":true}" }) |value| {
        try expectTestEnvelope(&session, prefix ++ ",\"label\":\"Tests\",\"value\":" ++ value ++ suffix, "/components/0/value");
    }
}

test "DataTable validates existing and merged bound data without mutating on rejection" {
    var session = Session.init(testing.allocator, undefined);
    defer session.deinit();
    const table =
        \\{"updateComponents":{"components":[{"id":"root","component":"DataTable","caption":"Results","columns":[{"key":"x","label":"X"}],"rows":{"@path":"/group~1a/0/rows"}}]}}
    ;
    try expectTestEnvelope(&session, "{\"updateDataModel\":{\"data\":{\"group/a\":[{\"rows\":[false]}]}}}", null);
    try expectTestEnvelope(&session, table, "row must be an object");
    try expectTestEnvelope(&session, "{\"updateDataModel\":{\"data\":{\"group/a\":[{\"rows\":[{\"x\":12345678901234567890},{\"x\":false},{\"x\":null},{}]}]}}}", null);
    try expectTestEnvelope(&session, table, null);
    try expectTestEnvelope(&session, "{\"updateDataModel\":{\"data\":{\"group/a\":[{\"rows\":[{\"x\":{}}]}]}}}", "DataTable cell");
    try expectTestEnvelope(&session, "{\"updateDataModel\":{\"data\":{\"group/a\":[{\"rows\":[{\"x\":1e999}]}]}}}", "finite number");
    try expectTestEnvelope(&session, "{\"updateDataModel\":{\"data\":{\"unrelated\":true}}}", null);
    const snap = try session.renderSnapshotJson(testing.allocator);
    defer testing.allocator.free(snap);
    try testing.expect(std.mem.indexOf(u8, snap, "12345678901234567890") != null);
    try expectTestEnvelope(&session, "{\"updateDataModel\":{\"data\":{\"group/a\":null}}}", null);
    try expectTestEnvelope(&session, "{\"appendDataModel\":{\"path\":\"/group~1a/0/rows\",\"delta\":\"bad\"}}", "use updateDataModel");
}

test "DataTable rejects invalid shape and enforces row and cell bounds" {
    var session = Session.init(testing.allocator, undefined);
    defer session.deinit();
    const format = "{{\"updateComponents\":{{\"components\":[{{\"id\":\"root\",\"component\":\"DataTable\",\"caption\":{s},\"columns\":{s},\"rows\":{s}}}]}}}}";
    const cols = "[{\"key\":\"x\",\"label\":\"X\"}]";
    const rows = "{\"@path\":\"/rows\"}";
    for ([_]struct { []const u8, []const u8, []const u8, []const u8 }{
        .{ "null", cols, rows, "/caption" },
        .{ "\"Results\"", "[]", rows, "/columns" },
        .{ "\"Results\"", "[{\"key\":\"x\",\"label\":\"X\"},{\"key\":\"x\",\"label\":\"Y\"}]", rows, "duplicate column key" },
        .{ "\"Results\"", cols, "{\"@path\":\"/bad~2\"}", "/rows" },
    }) |case| {
        const input = try std.fmt.allocPrint(testing.allocator, format, .{ case[0], case[1], case[2] });
        defer testing.allocator.free(input);
        try expectTestEnvelope(&session, input, case[3]);
    }
    try expectTestEnvelope(&session, std.fmt.comptimePrint(format, .{ "\"Results\"", cols, rows }), null);
    const repeated_rows = comptime blk: {
        var bytes: [300]u8 = undefined;
        for (0..100) |i| @memcpy(bytes[i * 3 ..][0..3], "{},");
        break :blk bytes;
    };
    const long_cell: [513]u8 = @splat('x');
    try expectTestEnvelope(&session, "{\"updateDataModel\":{\"data\":{\"rows\":[" ++ repeated_rows[0..297] ++ "{}]}}}", null);
    try expectTestEnvelope(&session, "{\"updateDataModel\":{\"data\":{\"rows\":[" ++ repeated_rows ++ "{}]}}}", "at most 100");
    try expectTestEnvelope(&session, "{\"updateDataModel\":{\"data\":{\"rows\":[{\"x\":\"" ++ long_cell ++ "\"}]}}}", "512 UTF-8 bytes");
}
