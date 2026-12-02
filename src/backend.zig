// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

const std = @import("std");
const tmux = @import("tmux.zig");
const m = @import("model.zig");
const status = @import("status.zig");
const agentstate = @import("agentstate.zig");
const cmstream = @import("cmstream.zig");
const control = @import("control.zig");
const attach = @import("quiet.zig");
const reported_mod = @import("reported.zig");
const istate = @import("state.zig");
const reconcile = @import("reconcile.zig");
const Allocator = std.mem.Allocator;
pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    clients: []m.Client = &.{},
    sessions: []m.Session = &.{},
    panes: []m.Pane = &.{},
    context: []const u8 = "",
    cwd: []const u8 = "",
    focused_pane: []const u8 = "",
    failure: ?[]const u8 = null,
    valid: bool = false,
    rename_result: ?struct { id: []const u8, success: bool } = null,
    pub fn destroy(self: *Snapshot, alloc: Allocator) void {
        self.arena.deinit();
        alloc.destroy(self);
    }
};
pub const Request = struct {
    client: m.Client,
    session: ?[]const u8 = null,
    pane: ?[]const u8 = null,
    window: ?[]const u8 = null,
    completion: u64 = 0,
    run_identity: ?[]const u8 = null,
    pub fn copy(alloc: Allocator, client: m.Client, session: ?[]const u8) !Request {
        const name = try alloc.dupe(u8, client.name);
        errdefer alloc.free(name);
        const pid = try alloc.dupe(u8, client.pid);
        errdefer alloc.free(pid);
        const created = try alloc.dupe(u8, client.created);
        errdefer alloc.free(created);
        return .{ .client = .{ .name = name, .pid = pid, .created = created, .session = "" }, .session = if (session) |value| try alloc.dupe(u8, value) else null };
    }
    pub fn deinit(self: Request, alloc: Allocator) void {
        alloc.free(self.client.name);
        alloc.free(self.client.pid);
        alloc.free(self.client.created);
        if (self.session) |s| alloc.free(s);
        if (self.pane) |p| alloc.free(p);
        if (self.window) |w| alloc.free(w);
        if (self.run_identity) |id| alloc.free(id);
    }
};
pub const Rename = struct {
    create: bool = false,
    display: ?Request = null,
    id: []const u8,
    name: []const u8,
    pub fn deinit(self: Rename, a: Allocator) void {
        a.free(self.id);
        a.free(self.name);
        if (self.display) |d| d.deinit(a);
    }
};
/// The server option holding the list's session order: session ids, space
/// separated, first listed first. Unset when no list is showing that server.
pub const order_option = "@tmm_order";
pub const Shared = struct {
    stopping: std.atomic.Value(bool) = .init(false),
    mutex: std.Io.Mutex = .init,
    /// Notification lines handed to the collector, as owned copies: event
    /// payloads borrow from the stream's read buffer and would dangle.
    events: std.ArrayList([]u8) = .empty,
    /// Pane ids that emitted output, forwarded as ids rather than whole
    /// `%output` lines: the payload can be large and only the id is needed to
    /// decide whether that pane's agent status must be re-captured.
    output_panes: istate.PaneMarks = .{},

    /// Set when a line could not be queued. Losing an event means the
    /// incremental model cannot be trusted, so the collector escalates to a
    /// full query rather than carrying on with a gap.
    events_dropped: bool = false,

    /// Counts every notification ever queued, so the collector can tell
    /// whether news arrived while it was querying.
    ///
    /// `State.isDirty` asks whether the model knows it is stale, which it
    /// cannot when the event saying so is still in this queue. A pane
    /// created during a collect is in the query and not in the model, and
    /// the model is not dirty, so the self-check reported a divergence that
    /// was only the two halves being read at different moments.
    event_seq: std.atomic.Value(u64) = .init(0),

    /// Posted by controlWorker when tmux state changed; the collector waits on
    /// it instead of polling. Statically initializable, no deinit. The wait is
    /// cancellable, so task.cancel unblocks a collector parked here even if the
    /// control stream is wedged.
    wake: std.Io.Semaphore = .{},
    request: ?Request = null,
    blink: ?Request = null,
    rename: ?Rename = null,
    /// The sessions in the order the list shows them, as space-separated
    /// ids, for the server's `@tmm_order` option. Empty unsets it. Owned.
    order: ?[]const u8 = null,
    pub fn renameSession(self: *Shared, io: std.Io, a: Allocator, id: []const u8, name: []const u8, create: bool, display: ?m.Client) !void {
        const owned_id = try a.dupe(u8, id);
        errdefer a.free(owned_id);
        const owned_name = try a.dupe(u8, name);
        errdefer a.free(owned_name);
        const owned_display = if (display) |d| try Request.copy(a, d, null) else null;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.rename) |old| old.deinit(a);
        self.rename = .{ .id = owned_id, .name = owned_name, .create = create, .display = owned_display };
        self.wake.post(io);
    }
    pub fn blinkDisplay(self: *Shared, io: std.Io, alloc: Allocator, client: m.Client) !void {
        const request = try Request.copy(alloc, client, null);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.blink) |old| old.deinit(alloc);
        self.blink = request;
        self.wake.post(io);
    }
    /// Publish the list's session order, for tmux key bindings that step
    /// through sessions as the list shows them; see `order_option`.
    pub fn publishOrder(self: *Shared, io: std.Io, alloc: Allocator, ids: []const u8) !void {
        const owned = try alloc.dupe(u8, ids);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.order) |old| alloc.free(old);
        self.order = owned;
        self.wake.post(io);
    }
    /// Queue one notification line for the collector. Never blocks on capacity:
    /// on overflow it records the loss instead, which forces a resync.
    pub fn pushEvent(self: *Shared, io: std.Io, alloc: Allocator, line: []const u8) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        _ = self.event_seq.fetchAdd(1, .acq_rel);
        if (self.events.items.len >= max_queued_events) {
            self.events_dropped = true;
            return;
        }
        const copy = alloc.dupe(u8, line) catch {
            self.events_dropped = true;
            return;
        };
        self.events.append(alloc, copy) catch {
            alloc.free(copy);
            self.events_dropped = true;
        };
    }

    /// Hand the queued lines to the caller, who owns them. `dropped` reports
    /// whether anything was lost since the last drain.
    pub fn takeEvents(self: *Shared, io: std.Io, alloc: Allocator, dropped: *bool) []const []u8 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        dropped.* = self.events_dropped;
        self.events_dropped = false;
        return self.events.toOwnedSlice(alloc) catch blk: {
            // Could not hand them over; drop them and force a resync rather
            // than leaving the collector to apply a partial batch.
            for (self.events.items) |l| alloc.free(l);
            self.events.clearRetainingCapacity();
            dropped.* = true;
            break :blk &.{};
        };
    }

    /// Note that a pane emitted output. Deduplicated; a mark that cannot be
    /// kept marks every pane, which costs captures rather than missing one.
    pub fn pushOutputPane(self: *Shared, io: std.Io, alloc: Allocator, pane: []const u8) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.output_panes.mark(alloc, pane);
    }

    /// Hand the marks to the model and empty them, keeping their memory.
    pub fn takeOutputPanes(self: *Shared, io: std.Io, model: *istate.State) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        model.noteOutput(&self.output_panes);
    }

    pub fn send(self: *Shared, io: std.Io, alloc: Allocator, request: Request) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.request) |old| old.deinit(alloc);
        self.request = request;
        self.wake.post(io);
    }
};
pub const Connection = struct {
    server: tmux.Server,
    diagnostic: ?[]const u8 = null,
    /// Queries issued on this connection, for TMM_QUERY_LOG measurement.
    query_count: usize = 0,
    /// Optional control-mode client used for read-only queries, so they cost a
    /// write and a read on an existing connection rather than a fork and exec
    /// of tmux. Null falls back to the subprocess path.
    queries: ?*cmstream.Stream = null,
    /// Set when the query stream turned out to be dead, so the collector
    /// can drop it and open a new one.
    queries_lost: bool = false,
    pub fn init(a: Allocator, io: std.Io, opts: tmux.ServerOptions) Connection {
        return .{ .server = tmux.Server.init(a, io, opts) };
    }

    /// `fields` as a format this server answers in; see m.Framing.
    fn format(self: *const Connection, comptime fields: []const []const u8) []const u8 {
        return switch (m.Framing.of(self.server.options.kind)) {
            inline else => |framing| m.format(framing, fields),
        };
    }

    fn records(self: *const Connection, comptime N: usize, alloc: Allocator, data: []const u8) ![][N][]const u8 {
        return m.records(N, m.Framing.of(self.server.options.kind), alloc, data);
    }
};
/// Read-only query. Prefers the control client; falls back to a subprocess if
/// there is none, or if an argument cannot be quoted for the command parser.
///
/// Only use this for commands whose arguments are fixed by the program (format
/// strings, tmux ids). Anything carrying user data, and anything that mutates
/// state, goes through `query` so the arguments are passed as a real argv with
/// no command-line parsing in between.
fn queryRead(connection: *Connection, args: []const []const u8) ![]u8 {
    connection.query_count += 1;
    const stream = connection.queries orelse return query(connection, args);
    const alloc = connection.server.allocator;
    const reply = stream.requestArgv(alloc, args) catch |err| {
        // Unquotable argument, or the stream died. Either way the subprocess
        // path still works, so fall back rather than failing the collect. A
        // stream opened before the server existed is dead from the start:
        // its client exited at once, and every write to it fails.
        if (err == error.UnquotableArgument) return query(connection, args);
        if (err == error.StreamEnded or lostServer(err) != null) {
            connection.queries_lost = true;
            connection.queries = null;
            return query(connection, args);
        }
        return err;
    };
    defer reply.deinit(alloc);
    if (!reply.ok) {
        connection.diagnostic = if (reply.lines.len > 0)
            alloc.dupe(u8, reply.lines[0]) catch null
        else
            null;
        return error.TmuxCommandFailed;
    }
    return reply.join(alloc);
}

fn query(connection: *Connection, args: []const []const u8) ![]u8 {
    connection.query_count += 1;
    var result = try connection.server.exec(args);
    if (!result.success()) {
        defer result.deinit();
        connection.diagnostic = try connection.server.allocator.print("{s}: {s}", .{
            args[0], std.mem.trim(u8, result.stderr, "\r\n"),
        });
        return error.TmuxCommandFailed;
    }
    connection.server.allocator.free(result.stderr);
    return result.stdout;
}
/// Attached displays and, for each, where it currently is.
///
/// The position fields have to come from here. `display-message -c <client>`
/// looks like the way to ask where one client is, but `-c` only selects the
/// client for client-specific formats: the target the formats expand against
/// is the server's current pane, so every client gets the same answer and it
/// does not move when a client navigates. `list-clients -F` expands per client
/// and does follow navigation.
pub fn clients(server: *Connection, alloc: Allocator) ![]m.Client {
    const data = try queryRead(server, &.{ "list-clients", "-F", server.format(&.{ "client_name", "client_pid", "client_created", "session_id", "client_control_mode", "window_id", "pane_id", "pane_current_path" }) });
    const rows = try server.records(8, alloc, data);
    var result: std.ArrayList(m.Client) = .empty;
    // psmux works client_created out afresh on each listing, a second either
    // way, and moves it when the client changes session, so it cannot say
    // whether a client is still the same one. Its client names carry the
    // client's pid, which is identity enough there.
    const created_known = server.server.options.kind != .psmux;
    for (rows) |r| if (std.mem.eql(u8, r[4], "0")) {
        try result.append(alloc, .{ .name = r[0], .pid = r[1], .created = if (created_known) r[2] else "", .session = r[3], .window = r[5], .pane = r[6], .cwd = r[7] });
    };
    return result.toOwnedSlice(alloc);
}
pub fn collect(server: *Connection, snapshot: *Snapshot, target: ?Request) !void {
    return collectWithCache(server, snapshot, target, null, null, null, null);
}

/// As `collect`, but with agent state kept across passes in `monitor`, which
/// also spares a screen read for a pane that emitted no output: those reads
/// are where most of a pass's queries go.
pub fn collectWithCache(server: *Connection, snapshot: *Snapshot, target: ?Request, monitor: ?*agentstate.Monitor, model: ?*istate.State, pane_processes: ?*ProcessCache, process_table: ?*ProcessTable) !void {
    const a = snapshot.arena.allocator();
    snapshot.clients = try clients(server, a);
    if (target) |t| {
        var found = false;
        for (snapshot.clients) |c| if (c.same(t.client)) {
            found = true;
            break;
        };
        if (!found) {
            snapshot.failure = "Display disconnected. Select another display.";
        } else {
            if (t.pane) |pane| {
                const data = try queryRead(server, &.{ "list-panes", "-s", "-t", t.session.?, "-F", server.format(&.{ "pane_id", "window_id" }) });
                const pane_rows = try server.records(2, a, data);
                var exists = false;
                for (pane_rows) |r| if (std.mem.eql(u8, r[0], pane) and std.mem.eql(u8, r[1], t.window.?)) {
                    exists = true;
                    break;
                };
                if (!exists) return error.AgentPaneDisappeared;
            }
            if (t.session) |s| try switchClient(server, t.client.name, s);
            if (t.pane) |pane| {
                const window_target = try a.print("{s}:{s}", .{ t.session.?, t.window.? });
                _ = try query(server, &.{ "select-window", "-t", window_target });
                _ = try query(server, &.{ "select-pane", "-t", pane });
            }
            // Re-read the client list when this pass moved the display, so
            // the snapshot describes where it ended up rather than where it
            // was before. Without a navigation the list read above is current.
            if (t.session != null or t.pane != null) snapshot.clients = try clients(server, a);
            var located = false;
            for (snapshot.clients) |c| if (c.same(t.client)) {
                snapshot.context = try a.print("{s} {s} {s}", .{ c.session, c.window, c.pane });
                snapshot.cwd = c.cwd;
                snapshot.focused_pane = c.pane;
                located = true;
                break;
            };
            if (!located) return error.MalformedContext;
        }
    }
    const session_data = try queryRead(server, &.{ "list-sessions", "-F", server.format(&.{ "session_id", "session_name", "session_path" }) });
    const session_rows = try server.records(3, a, session_data);
    snapshot.sessions = try a.alloc(m.Session, session_rows.len);
    for (session_rows, snapshot.sessions) |r, *s| s.* = .{ .id = r[0], .name = r[1], .path = r[2] };
    const pane_rows = try paneRows(server, a, pane_processes);
    snapshot.panes = try a.alloc(m.Pane, pane_rows.len);
    for (pane_rows, snapshot.panes) |r, *p| p.* = .{ .session = r[0], .window = r[1], .id = r[2], .cwd = r[3], .command = r[4], .agent = r[5], .state = r[6], .status = r[7], .activity = r[10], .reported = r[11] };
    // One process table per refresh, never a shell command or pane-output scrape.
    var one_off: ProcessTable = .init(a);
    const table = process_table orelse &one_off;
    const processes = table.read(server.server.io) catch &.{};
    for (snapshot.clients) |*client| {
        const pid = std.fmt.parseInt(u32, client.pid, 10) catch continue;
        client.terminal = m.terminalOwner(processes, pid);
    }
    for (snapshot.panes, pane_rows) |*pane, record| {
        const root_pid = std.fmt.parseInt(u32, record[8], 10) catch 0;
        const process = agentstate.processAgentInfo(processes, root_pid);
        pane.at_prompt = agentstate.atPrompt(processes, root_pid);
        pane.run_identity = try a.print("{s}:{d}:{s}", .{ record[8], if (process) |info| info.pid else root_pid, record[9] });
        if (pane.agent.len > 0) {
            pane.agent_source = "metadata";
        } else {
            const pid = std.fmt.parseInt(u32, record[8], 10) catch 0;
            if (agentstate.processAgent(processes, pid) orelse agentstate.agentCommand(pane.command)) |agent| {
                pane.agent = agent;
                pane.agent_source = "process";
                // Presence alone says nothing about turn completion.
                pane.state = "";
                pane.status = "";
            }
        }
    }
    const now: u64 = @intCast(std.Io.Timestamp.now(server.server.io, .awake).toMilliseconds());
    for (snapshot.panes) |*pane| {
        if (pane.agent.len == 0) continue;
        var o: agentstate.Observation = .{
            .at_ms = now,
            .run = pane.run_identity,
            .agent = pane.agent,
            .state = pane.state,
            .report = pane.reported,
            .at_prompt = pane.at_prompt,
            .output = if (model) |mo| mo.hadOutput(pane.id) else true,
            .activity = parseActivity(pane.activity),
        };
        // A screen read is two queries and dominates a pass, so the monitor
        // decides: a pane that emitted nothing and has settled keeps the
        // verdict it had.
        const wanted = if (monitor) |mon| mon.needsScreen(pane.id, o) else agentstate.readsScreen(o);
        if (wanted) o.screen = readScreen(server, pane.id) catch null;
        const inferred = if (monitor) |mon| (try mon.observe(pane.id, o)).inferred else agentstate.infer(o);
        switch (inferred.source) {
            .none => {},
            .metadata => {
                pane.status_source = "metadata";
                pane.status_rule = inferred.rule;
            },
            .screen => {
                pane.state = @tagName(inferred.state);
                pane.status_source = "screen";
                pane.status_rule = inferred.rule;
                pane.interrupted = inferred.interrupted;
            },
        }
    }
    snapshot.valid = true;
}
/// The live screen, not a copy-mode scroll position, and the pane title. No
/// screen data is kept past the pass.
fn readScreen(server: *Connection, pane: []const u8) !agentstate.Screen {
    const text = try queryRead(server, &.{ "capture-pane", "-p", "-t", pane, "-S", "0" });
    const title = queryRead(server, &.{ "display-message", "-p", "-t", pane, "#{pane_title}" }) catch "";
    return .{ .text = text, .title = std.mem.trim(u8, title, "\r\n") };
}

/// tmux reports `window_activity` as a unix time, and as an empty string for
/// a window that has produced nothing yet. Null means unknown, which the
/// monitor treats as a reason to read the screen rather than to skip it.
fn parseActivity(activity: []const u8) ?u64 {
    if (activity.len == 0) return null;
    return std.fmt.parseInt(u64, activity, 10) catch null;
}

/// Acknowledge the completion a display was just taken to, then mark each
/// agent pane with its completions.
///
/// Only the completion the clicked row showed, of the run it showed it for,
/// and only once the display has arrived at that pane: an older click can
/// never clear a newer completion.
fn settle(monitor: *agentstate.Monitor, snapshot: *Snapshot, request: ?Request) void {
    for (snapshot.panes) |*pane| {
        if (pane.agent.len == 0) continue;
        if (snapshot.failure == null) if (request) |r| if (r.pane) |id| {
            if (std.mem.eql(u8, id, pane.id) and std.mem.eql(u8, snapshot.focused_pane, pane.id))
                if (r.run_identity) |identity| {
                    if (std.mem.eql(u8, identity, pane.run_identity)) monitor.acknowledge(pane.id, r.completion);
                };
        };
        pane.completion = monitor.completion(pane.id);
        pane.unread = monitor.unread(pane.id);
        const state = status.metadata(pane.state);
        if (state == .idle or state == .done) pane.state = if (pane.unread) "done" else "idle";
    }
    monitor.sweep();
}

pub fn worker(io: std.Io, alloc: Allocator, environ: std.process.Environ, opts: tmux.ServerOptions, shared: *Shared, loop: anytype) void {
    var monitor = agentstate.Monitor.init(alloc);
    defer monitor.deinit();
    var target: ?Request = null;
    defer if (target) |t| t.deinit(alloc);
    // Long-lived control client for read-only queries. Opened once: a client
    // per iteration would cost as much as the fork and exec it replaces. Its
    // own notifications are dropped, because controlWorker handles events.
    var query_stream = openQueries(alloc, io, environ, opts);
    defer if (query_stream) |qs| qs.close();

    // Incremental model, maintained across iterations from the event queue and
    // checked against each full query. It is not yet the source of the snapshot
    // the UI renders: the full collect stays authoritative while the apply
    // logic is being proven. Divergence is reported through TMM_RECONCILE_LOG.
    var model = istate.State.init(alloc);
    defer model.deinit();
    var processes = ProcessCache.init(alloc);
    defer processes.deinit();
    var process_table = ProcessTable.init(alloc);
    defer process_table.deinit();
    const reconcile_log = environ.getAlloc(alloc, "TMM_RECONCILE_LOG") catch null;
    defer if (reconcile_log) |path| alloc.free(path);
    const query_log = environ.getAlloc(alloc, "TMM_QUERY_LOG") catch null;
    defer if (query_log) |path| alloc.free(path);
    while (!shared.stopping.load(.acquire)) {
        shared.mutex.lockUncancelable(io);
        if (shared.request) |r| {
            if (target) |t| t.deinit(alloc);
            target = r;
            shared.request = null;
        }
        const rename = shared.rename;
        shared.rename = null;
        const blink = shared.blink;
        shared.blink = null;
        const order = shared.order;
        shared.order = null;
        shared.mutex.unlock(io);
        defer if (blink) |request| request.deinit(alloc);
        defer if (order) |ids| alloc.free(ids);
        defer if (rename) |r| r.deinit(alloc);
        // Apply whatever the control stream reported since the last pass.
        var dropped = false;
        const lines = shared.takeEvents(io, alloc, &dropped);
        if (dropped) model.needs_full = true;
        for (lines) |line| {
            var parser: control.Parser = .{};
            // Only notifications are queued, and those never open a guard
            // block, so a fresh parser per line cannot desynchronise.
            _ = model.apply(parser.feed(line)) catch {
                model.needs_full = true;
            };
            alloc.free(line);
        }
        if (lines.len > 0) alloc.free(lines);

        // Noted after the drain and before the query: anything queued from
        // here on is news the model has not been given yet, and comparing it
        // against the query would be comparing two different moments.
        const seq_before_query = shared.event_seq.load(.acquire);

        shared.takeOutputPanes(io, &model);

        const s = alloc.create(Snapshot) catch return;
        s.* = .{ .arena = .init(alloc) };
        // Cannot fail: a missing tmux, or no server running, is found by the
        // first query and reported like any other failed collect, and the
        // next wake tries again. While there is no server the control worker
        // cannot attach, and posts the wake on its 500 ms cadence instead.
        var server = Connection.init(s.arena.allocator(), io, opts);
        // Reopened after one died, which is also how a server started after
        // tmm gets its fast path back.
        if (query_stream == null) query_stream = openQueries(alloc, io, environ, opts);
        server.queries = query_stream;
        var rename_failure: ?[]const u8 = null;
        if (rename) |r| {
            const id = s.arena.allocator().dupe(u8, r.id) catch {
                s.destroy(alloc);
                return;
            };
            s.rename_result = .{ .id = id, .success = false };
            if (r.create) {
                createSession(&server, r, &s.rename_result.?.success) catch |err| {
                    const why = reason(&server, err);
                    rename_failure = if (s.rename_result.?.success)
                        s.arena.allocator().print("Session {s} created; display switch failed: {s}", .{ r.name, why }) catch "Session created; display switch failed"
                    else
                        why;
                };
            } else {
                if (query(&server, &.{ "rename-session", "-t", r.id, "--", r.name })) |_| {
                    s.rename_result.?.success = true;
                } else |err| rename_failure = reason(&server, err);
            }
        }
        // A creation already navigated the display. Do not replay an older
        // queued navigation while reading the resulting topology.
        var collect_target = target;
        if (rename) |r| if (r.create and s.rename_result.?.success) {
            if (target) |t| collect_target = .{ .client = t.client };
        };
        collectWithCache(&server, s, collect_target, &monitor, &model, &processes, &process_table) catch |err| {
            s.failure = reason(&server, err);
        };
        if (rename_failure) |failure| s.failure = failure;
        if (blink) |request| {
            flashDisplay(&server, request.client) catch |err| {
                s.failure = reason(&server, err);
            };
        }
        // Best effort, after everything that reports: a server that refuses
        // the option loses the bindings that read it and nothing else.
        if (order) |ids| _ = query(&server, if (ids.len > 0)
            &.{ "set-option", "-s", order_option, ids }
        else
            &.{ "set-option", "-su", order_option }) catch {};
        if (s.valid) settle(&monitor, s, target);
        if (server.queries_lost) if (query_stream) |qs| {
            qs.close();
            query_stream = null;
        };
        if (target) |*t| if (t.session) |session| {
            alloc.free(session);
            t.session = null;
            if (t.pane) |p| alloc.free(p);
            if (t.window) |w| alloc.free(w);
            t.pane = null;
            t.window = null;
            if (t.run_identity) |id| alloc.free(id);
            t.run_identity = null;
        };
        // Check the incremental model against the authoritative query, then
        // adopt it. Skipped when the model already knows it is stale, since
        // reporting the gap it has already declared would be noise.
        if (query_log) |path| appendCount(io, alloc, path, server.query_count);
        if (s.valid) {
            // This pass's screen reads have consumed the output marks.
            model.clearOutput();
            const quiet = shared.event_seq.load(.acquire) == seq_before_query;
            if (!model.isDirty() and quiet) checkModel(io, alloc, &model, s, reconcile_log);
            model.adopt(s.sessions, s.panes) catch {
                model.needs_full = true;
            };
        }

        if (shared.stopping.load(.acquire)) {
            s.destroy(alloc);
            return;
        }
        loop.postEvent(.{ .snapshot = s }) catch {
            s.destroy(alloc);
            return;
        };
        // Event-driven steady state: controlWorker posts on tmux changes. If the
        // control stream cannot run it posts on a 500 ms cadence instead, so
        // the degraded path matches the old fixed poll exactly.
        shared.wake.wait(io) catch return;
    }
}

/// The long-lived control client read-only queries go through. Null when it
/// cannot be started; queries then run as subprocesses.
fn openQueries(alloc: Allocator, io: std.Io, environ: std.process.Environ, opts: tmux.ServerOptions) ?*cmstream.Stream {
    // A psmux control client answers for its own session only.
    if (opts.kind == .psmux) return null;
    const stream = attach.open(alloc, io, environ, .{ .server = opts }) catch return null;
    stream.discard_notifications = true;
    return stream;
}

/// Report structural divergence between the incremental model and a full query.
/// Writes to the path in TMM_RECONCILE_LOG when set, so the integration suite
/// can assert nothing diverged; a normal run pays nothing. The file is
/// truncated each time, so it holds the most recent divergence rather than a
/// history, which is all that is needed to tell whether any occurred.
fn checkModel(
    io: std.Io,
    alloc: Allocator,
    model: *istate.State,
    s: *Snapshot,
    log_path: ?[]const u8,
) void {
    const path = log_path orelse return;
    const mismatches = reconcile.diff(alloc, .{
        .sessions = model.sessions.items,
        .panes = model.panes.items,
    }, .{
        .sessions = s.sessions,
        .panes = s.panes,
    }) catch return;
    defer alloc.free(mismatches);
    if (mismatches.len == 0) return;

    var file = std.Io.Dir.cwd().createFile(io, path, .{}) catch return;
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var w = file.writer(io, &buf);
    for (mismatches) |mismatch| {
        const line = reconcile.describe(alloc, mismatch) catch continue;
        defer alloc.free(line);
        w.interface.writeAll(line) catch {};
        w.interface.writeAll("\n") catch {};
    }
    w.interface.flush() catch {};
}

const pane_fields = [_][]const u8{ "session_id", "window_id", "pane_id", "pane_current_path", "pane_current_command", "@agent_hint", "@agent_state", "@agent_status_text", "pane_pid", "@agent_session_id", "window_activity", reported_mod.option };
/// `pane_current_path` and `pane_current_command`, the two fields psmux
/// answers by asking Windows about the pane's process.
const process_fields = 3;

/// Every pane, as `pane_fields` rows. On psmux the process fields come from
/// `cache` while it is fresh and holds every pane; see ProcessCache.
fn paneRows(server: *Connection, a: Allocator, cache: ?*ProcessCache) ![][pane_fields.len][]const u8 {
    const c = if (server.server.options.kind == .psmux) cache else null;
    if (c) |known| if (known.fresh(server.server.io)) {
        const lean = pane_fields[0..process_fields] ++ pane_fields[process_fields + 2 ..];
        const data = try queryRead(server, &.{ "list-panes", "-a", "-F", server.format(lean) });
        const rows = try server.records(lean.len, a, data);
        const full = try a.alloc([pane_fields.len][]const u8, rows.len);
        for (rows, full) |r, *f| {
            // A pane the cache has not seen needs reading now.
            const p = known.entries.get(r[2]) orelse break;
            f.* = (r[0..process_fields] ++ .{ p.cwd, p.command } ++ r[process_fields..]).*;
        } else return full;
    };
    const data = try queryRead(server, &.{ "list-panes", "-a", "-F", server.format(&pane_fields) });
    const rows = try server.records(pane_fields.len, a, data);
    if (c) |known| known.refill(server.server.io, rows);
    return rows;
}

/// The machine's process table, read once a pass. The text and its rows are
/// kept and overwritten rather than freed: a busy machine's table runs to
/// tens of kilobytes, and a fresh buffer would be grown from nothing, through
/// several copies, on every pass.
pub const ProcessTable = struct {
    alloc: Allocator,
    text: std.ArrayList(u8) = .empty,
    rows: std.ArrayList(agentstate.Process) = .empty,

    pub fn init(alloc: Allocator) ProcessTable {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *ProcessTable) void {
        self.text.deinit(self.alloc);
        self.rows.deinit(self.alloc);
    }

    /// One `-o` per column: BSD ps reads everything after the first `=` as
    /// that column's header, so `pid=,ppid=,comm=` there is a single column.
    const ps_argv = [_][]const u8{ "ps", "-ax", "-o", "pid=", "-o", "ppid=", "-o", "comm=" };

    /// The rows, which point into the text, stay valid until the next read.
    /// Nothing in a snapshot may keep a slice of them.
    fn read(self: *ProcessTable, io: std.Io) ![]const agentstate.Process {
        self.text.clearRetainingCapacity();
        self.rows.clearRetainingCapacity();
        var child = try std.process.spawn(io, .{
            .argv = &ps_argv,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .ignore,
        });
        defer child.kill(io);
        var buffer: [4096]u8 = undefined;
        var reader = child.stdout.?.readerStreaming(io, &buffer);
        reader.interface.appendRemaining(self.alloc, &self.text, .limited(10 * 1024 * 1024)) catch
            return error.ProcessListFailed;
        const term = try child.wait(io);
        if (term != .exited or term.exited != 0) return error.ProcessListFailed;
        try agentstate.appendProcesses(self.alloc, &self.rows, self.text.items);
        return self.rows.items;
    }
};

/// Each pane's working directory and command, kept between reads, for psmux
/// only. psmux works both out by asking Windows about the pane's process each
/// time it is listed, and at a 500 ms poll that was almost all the CPU its
/// servers spent on tmm: an eighth of a core with six sessions, against a
/// twenty-fifth when read every five seconds. A new directory or command shows
/// up that much later; a new pane is read at once.
pub const ProcessCache = struct {
    alloc: Allocator,
    entries: std.StringHashMap(Entry),
    read_at: ?std.Io.Timestamp = null,

    const Entry = struct { cwd: []const u8, command: []const u8 };
    const max_age_ms = 5000;

    pub fn init(alloc: Allocator) ProcessCache {
        return .{ .alloc = alloc, .entries = .init(alloc) };
    }

    pub fn deinit(self: *ProcessCache) void {
        self.clear();
        self.entries.deinit();
    }

    fn clear(self: *ProcessCache) void {
        var it = self.entries.iterator();
        while (it.next()) |e| {
            self.alloc.free(e.key_ptr.*);
            self.alloc.free(e.value_ptr.cwd);
            self.alloc.free(e.value_ptr.command);
        }
        self.entries.clearRetainingCapacity();
    }

    fn fresh(self: *const ProcessCache, io: std.Io) bool {
        const at = self.read_at orelse return false;
        const now: std.Io.Timestamp = .now(io, .awake);
        return now.toMilliseconds() - at.toMilliseconds() < max_age_ms;
    }

    /// Replace everything with this read, which also forgets closed panes.
    /// Left stale on running out of memory, so the next pass reads again.
    fn refill(self: *ProcessCache, io: std.Io, rows: []const [pane_fields.len][]const u8) void {
        self.clear();
        self.read_at = null;
        for (rows) |r| self.put(r[2], r[process_fields], r[process_fields + 1]) catch return;
        self.read_at = .now(io, .awake);
    }

    fn put(self: *ProcessCache, pane: []const u8, cwd: []const u8, command: []const u8) !void {
        const key = try self.alloc.dupe(u8, pane);
        errdefer self.alloc.free(key);
        const cwd_copy = try self.alloc.dupe(u8, cwd);
        errdefer self.alloc.free(cwd_copy);
        const command_copy = try self.alloc.dupe(u8, command);
        errdefer self.alloc.free(command_copy);
        try self.entries.put(key, .{ .cwd = cwd_copy, .command = command_copy });
    }
};

/// A human reason for a failed query, preferring whatever tmux said.
///
/// Without this a lost server reports whichever error surfaced first, and
/// which one that is, is a race: tmux usually gets to print "no server
/// running" before the socket is noticed to be gone, but when the write fails
/// first there is no diagnostic to read and the sidebar showed the bare Zig
/// error name instead.
fn reason(server: *Connection, err: anyerror) []const u8 {
    if (server.diagnostic) |d| return d;
    // Named, since it may be a path typed into --tmux or TMM_TMUX.
    if (err == error.TmuxNotFound)
        return server.server.allocator.print("Cannot run {s}: not found", .{tmux.binary(server.server.options)}) catch "tmux not found";
    return lostServer(err) orelse @errorName(err);
}

/// The message for an error that only means the socket is gone, or null when
/// the error says something more specific.
fn lostServer(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.WriteFailed,
        error.ReadFailed,
        error.EndOfStream,
        error.BrokenPipe,
        error.ConnectionResetByPeer,
        => "Server connection lost",
        else => null,
    };
}

/// Append one collect's query count, for measuring the effect of changes to
/// how much each pass asks tmux. Gated on TMM_QUERY_LOG; free when unset.
fn appendCount(io: std.Io, alloc: Allocator, path: []const u8, count: usize) void {
    const line = alloc.print("{d}\n", .{count}) catch return;
    defer alloc.free(line);
    var file = std.Io.Dir.cwd().createFile(io, path, .{ .truncate = false }) catch return;
    defer file.close(io);
    const st = file.stat(io) catch return;
    const end = st.size;
    _ = file.writePositionalAll(io, line, end) catch {};
}

/// Cap on queued notification lines. Overflow forces a full resync, which is
/// correct but expensive, so this is generous relative to any realistic burst.
const max_queued_events: usize = 1024;

/// How often %output alone may wake the collector. Structural events wake it
/// immediately; pane output is throttled because it arrives per keystroke, and
/// the only thing that needs it is agent-status screen inspection, which used
/// to run on the 500 ms poll anyway.
const output_wake_interval_ms: i64 = 500;

/// Floor sampling rate. Control events make the UI react immediately, but some
/// state is not derivable from events yet: agent completion needs two
/// consecutive idle samples, and an idle agent emits no %output to trigger the
/// second one. Until status.zig derives agent state from live %output, the
/// collector still needs a periodic tick. This restores exactly the old
/// cadence as a floor; event wakes sit on top of it.
pub fn heartbeatWorker(io: std.Io, shared: *Shared) void {
    while (!shared.stopping.load(.acquire)) {
        io.sleep(.fromMilliseconds(500), .awake) catch return;
        shared.wake.post(io);
    }
}

/// Reads the control-mode stream and wakes the collector when tmux state
/// changes. Runs as its own task so a stalled stream cannot delay shutdown:
/// the collector parks on a cancellable semaphore wait, not on this loop.
pub fn controlWorker(io: std.Io, alloc: Allocator, environ: std.process.Environ, opts: tmux.ServerOptions, shared: *Shared) void {
    // A psmux control client hears its own session only, and every other
    // would go unnoticed, so psmux is read on the heartbeat alone.
    if (opts.kind == .psmux) return;
    while (!shared.stopping.load(.acquire)) {
        const stream = attach.open(alloc, io, environ, .{ .server = opts }) catch {
            // No control stream: fall back to the historical fixed cadence so
            // the UI keeps refreshing rather than freezing.
            shared.wake.post(io);
            io.sleep(.fromMilliseconds(500), .awake) catch return;
            continue;
        };
        defer stream.close();

        var last_output_wake: i64 = 0;
        while (!shared.stopping.load(.acquire)) {
            const ev = (stream.next() catch break) orelse break;
            switch (ev) {
                // Pane bytes: throttle, or a busy pane wakes the collector on
                // every keystroke and we are back to worse than polling.
                .output, .extended_output => {
                    // std.time.milliTimestamp is gone in 0.16; .awake is the
                    // monotonic clock this codebase already sleeps against.
                    // Always forward which pane moved: that is what decides
                    // whether its agent status needs re-capturing. Only the
                    // wake is throttled.
                    switch (ev) {
                        .output => |o| shared.pushOutputPane(io, alloc, o.pane),
                        .extended_output => |o| shared.pushOutputPane(io, alloc, o.pane),
                        else => {},
                    }
                    const now = std.Io.Timestamp.now(io, .awake).toMilliseconds();
                    if (now - last_output_wake >= output_wake_interval_ms) {
                        last_output_wake = now;
                        shared.wake.post(io);
                    }
                },
                // Guard-block bookkeeping for our own commands changes nothing.
                .reply_begin, .reply_line, .reply_end, .unknown => {},
                // Everything else is structural. Hand the raw line to the
                // collector so it can update the incremental model, then wake
                // it. Payloads borrow from the read buffer, hence the line.
                else => {
                    shared.pushEvent(io, alloc, stream.lastLine());
                    shared.wake.post(io);
                },
            }
            if (ev == .exit) break;
        }
        // Stream ended (server died, or we were detached). Wake once so the
        // collector observes the failure, then retry unless we are stopping.
        shared.wake.post(io);
        if (shared.stopping.load(.acquire)) return;
        io.sleep(.fromMilliseconds(500), .awake) catch return;
    }
}

/// Confirm the display is still attached, and report where it is. The caller
/// needs both, and taking them from one read means the check and the position
/// cannot disagree.
fn attachedClient(server: *Connection, expected: m.Client) !m.Client {
    for (try clients(server, server.server.allocator)) |client| if (client.same(expected)) return client;
    return error.SelectedDisplayDisconnected;
}
fn createSession(server: *Connection, edit: Rename, created: *bool) !void {
    const display = edit.display orelse return error.SelectDisplayFirst;
    // The new session starts in the directory of the pane the display is on.
    // That path comes from the client listing for the same reason the marker
    // does: `display-message -c` reports the server's current pane, not this
    // client's. See `clients`.
    const current = try attachedClient(server, display.client);
    if (current.cwd.len == 0) return error.MissingPaneDirectory;
    const output = try query(server, &.{ "new-session", "-d", "-P", "-F", "#{session_id}", "-s", edit.name, "-n", edit.name, "-c", current.cwd });
    // Creation is committed even if the display disconnects before switching.
    // Close the editor on that partial success so retry cannot duplicate it.
    created.* = true;
    const id = std.mem.trim(u8, output, "\r\n");
    _ = try attachedClient(server, display.client);
    try switchClient(server, display.client.name, id);
}

/// Put a display on the session with id `session`. psmux, in a `-L`
/// namespace, cannot find the server of a session given to switch-client by
/// id, though it finds it by name, so there the name is looked up first.
fn switchClient(server: *Connection, client: []const u8, session: []const u8) !void {
    if (server.server.options.kind != .psmux) {
        _ = try query(server, &.{ "switch-client", "-c", client, "-t", session });
        return;
    }
    const name = try query(server, &.{ "display-message", "-p", "-t", session, "#{session_name}" });
    const exact = try server.server.allocator.print("={s}", .{std.mem.trimEnd(u8, name, "\r\n")});
    _ = try query(server, &.{ "switch-client", "-c", client, "-t", exact });
}

/// Briefly mark only this client; never change shared session styling or focus.
fn flashDisplay(server: *Connection, client: m.Client) !void {
    const a = server.server.allocator;
    const message = try a.print(">>> tmm display: {s} <<<", .{client.name});
    const current = try clients(server, a);
    var found = false;
    for (current) |c| if (c.same(client)) {
        found = true;
        break;
    };
    if (!found) return error.DisplayDisconnected;
    _ = query(server, &.{ "display-message", "-c", client.name, "-d", "5000", "-N", "-C", "-l", message }) catch |err| {
        // tmux 3.4 lacks centered messages. Keep the same client and duration
        // using its status-line message when option parsing rejects -C.
        const diagnostic = server.diagnostic orelse return err;
        if (std.mem.indexOf(u8, diagnostic, "command display-message: unknown flag -C") == null) return err;
        server.diagnostic = null;
        _ = try query(server, &.{ "display-message", "-c", client.name, "-d", "5000", "-N", "-l", message });
        return;
    };
}

test "the process table has a row per process, with its parent" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var table = ProcessTable.init(std.testing.allocator);
    defer table.deinit();
    const rows = try table.read(std.testing.io);
    // init, and something it started: a ps that ran its columns together
    // into one, as BSD ps does with `pid=,ppid=`, gives no rows at all.
    var init_found = false;
    var children: usize = 0;
    for (rows) |row| {
        if (row.pid == 1) init_found = true;
        if (row.parent == 1) children += 1;
    }
    try std.testing.expect(init_found);
    try std.testing.expect(children > 0);
}
