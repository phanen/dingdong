const std = @import("std");
const wayland = @import("wayland");
const wl = wayland.client.wl;
const wayland_client = @import("wayland_client.zig");
const layer_shell = @import("layer_shell.zig");
const render = @import("render.zig");
const assert = std.debug.assert;
const log = std.log.scoped(.notifier);

const surface_width_px: u32 = 320;
const surface_height_min_px: u32 = body_height_padding;
const surface_height_max_px: u32 = 600;
const max_entries: u32 = 20;

const body_line_offset_px: i32 = 18;

const summary_height_padding: u32 = @as(u32, @intCast(render.text_inset_px)) * 2;
const body_height_padding: u32 = @as(u32, @intCast(render.text_inset_px)) * 2 + @as(u32, @intCast(body_line_offset_px));

/// Spec values for freedesktop hints["urgency"]; missing or invalid
/// falls back to .normal.
pub const Urgency = enum(u8) {
    low = 0,
    normal = 1,
    critical = 2,
};

// Sentinel for a deadline that never elapses (spec expire_timeout=0).
pub const never_deadline_ms: u64 = std.math.maxInt(u64);

/// Wire values match freedesktop Notifications spec; enum is u32
/// because that is what Closed.trigger emits.
pub const ClosedReason = enum(u32) {
    expired = 1,
    user_dismissed = 2,
    close_request = 3,
};

const bc = struct {
    const low: render.Color = .{ .r = 0x2e, .g = 0x36, .b = 0x44, .a = 0xff };
    const normal: render.Color = .{ .r = 0x1e, .g = 0x1e, .b = 0x2e, .a = 0xff };
    const critical: render.Color = .{ .r = 0x6e, .g = 0x16, .b = 0x16, .a = 0xff };
};

const summary_color: render.Color = .{ .r = 0xff, .g = 0xff, .b = 0xff, .a = 0xff };
const body_color: render.Color = .{ .r = 0xcc, .g = 0xcc, .b = 0xcc, .a = 0xff };

fn paintNotification(image: *render.Image, summary: [:0]const u8, body: [:0]const u8, urgency: Urgency) void {
    const background: render.Color = switch (urgency) {
        .low => bc.low,
        .normal => bc.normal,
        .critical => bc.critical,
    };
    image.paintBackground(background);
    image.paintTextLine(summary, summary_color, 0);
    image.paintTextLine(body, body_color, body_line_offset_px);
}

pub fn monotonicMs(io: std.Io) u64 {
    return @as(u64, @intCast(std.Io.Timestamp.now(io, .awake).toMilliseconds()));
}

// Heap-allocated: stable pointer for Slot lifetime.
const Slot = struct {
    surface: layer_shell.Surface,
    image: render.Image,
};

const Entry = struct {
    id: u32,
    deadline_ms: u64,
    slot: *Slot,
    reason: ?ClosedReason = null,
};

pub const PresentError = layer_shell.Surface.InitError ||
    layer_shell.Surface.AwaitError ||
    render.Image.InitError ||
    error{OutOfMemory};

// Data-only notification waiting for a visible slot.  Strings are
// heap-allocated copies (GVariant source may be freed before promotion).
const PendingNotif = struct {
    id: u32,
    deadline_ms: u64,
    ctx: ?*anyopaque,
    on_closed: ?*const fn (ctx: *anyopaque, id: u32, reason: ClosedReason) void,
    summary: [:0]const u8,
    body: [:0]const u8,
    urgency: Urgency,

    fn deinit(p: *PendingNotif, allocator: std.mem.Allocator) void {
        allocator.free(p.summary);
        allocator.free(p.body);
    }
};

pub const PresentParams = struct {
    ctx: ?*anyopaque,
    on_closed: ?*const fn (ctx: *anyopaque, id: u32, reason: ClosedReason) void,
    summary: [:0]const u8,
    body: [:0]const u8,
    deadline_ms: u64,
    urgency: Urgency,
};

pub const Notifier = struct {
    entries: std.ArrayList(Entry) = .empty,
    pending: std.ArrayList(PendingNotif) = .empty,
    dead_slots: std.ArrayList(Entry) = .empty,
    next_id: u32 = 1,
    client: *wayland_client.Client,
    allocator: std.mem.Allocator,
    io: std.Io,
    signal_ctx: ?*anyopaque = null,
    signal_cb: ?*const fn (ctx: *anyopaque, id: u32, reason: ClosedReason) void = null,

    pub fn init(allocator: std.mem.Allocator, client: *wayland_client.Client, io: std.Io) Notifier {
        return .{
            .client = client,
            .allocator = allocator,
            .io = io,
        };
    }

    pub fn setSignalOutlet(
        self: *Notifier,
        ctx: *anyopaque,
        cb: *const fn (ctx: *anyopaque, id: u32, reason: ClosedReason) void,
    ) void {
        self.signal_ctx = ctx;
        self.signal_cb = cb;
    }

    pub fn deinit(self: *Notifier) void {
        self.reapDeadSlots(null, null);
        for (self.entries.items) |entry| {
            destroySlot(self.io, self.allocator, entry.slot);
        }
        for (self.pending.items) |*p| p.deinit(self.allocator);
        self.pending.deinit(self.allocator);
        logDisplayFlushErr(self.client.display);
        self.entries.deinit(self.allocator);
    }

    pub fn present(self: *Notifier, params: PresentParams) PresentError!u32 {
        assert(params.deadline_ms > 0);

        self.reapDeadSlots(params.ctx, params.on_closed);

        const id = self.nextId();

        if (self.entries.items.len >= max_entries) {
            // At capacity: store as data-only, no buffer allocated.
            const p = try self.pending.addOne(self.allocator);
            errdefer _ = self.pending.pop();
            p.* = .{
                .id = id,
                .deadline_ms = params.deadline_ms,
                .ctx = params.ctx,
                .on_closed = params.on_closed,
                .summary = try self.allocator.dupeZ(u8, params.summary),
                .body = try self.allocator.dupeZ(u8, params.body),
                .urgency = params.urgency,
            };
            return id;
        }

        const slot = try self.createAndPaintSlot(params);
        errdefer destroySlot(self.io, self.allocator, slot);

        try self.entries.append(self.allocator, .{
            .id = id,
            .deadline_ms = params.deadline_ms,
            .slot = slot,
        });
        return id;
    }

    fn nextId(self: *Notifier) u32 {
        const id = self.next_id;
        self.next_id += 1;
        if (self.next_id == 0) self.next_id = 1;
        return id;
    }

    fn createAndPaintSlot(self: *Notifier, params: PresentParams) PresentError!*Slot {
        const slot = try self.allocator.create(Slot);
        errdefer self.allocator.destroy(slot);

        const scale: u32 = @intCast(@max(self.client.output_scale, 1));

        const summary_h = render.measureBodyHeight(params.summary, surface_width_px) catch 0;
        const body_h = render.measureBodyHeight(params.body, surface_width_px) catch 0;
        const surface_height = @min(
            @max(@max(summary_h + summary_height_padding, body_h + body_height_padding), surface_height_min_px),
            surface_height_max_px,
        );

        repositionEntries(self.entries.items, layer_shell.default_margin_px + surface_height + layer_shell.stack_spacing_px);

        try layer_shell.Surface.init(&slot.surface, self.client, .{
            .width = surface_width_px,
            .height = surface_height,
            .bottom_margin = layer_shell.default_margin_px,
            .scale = @intCast(scale),
        });
        errdefer slot.surface.deinit();

        const cfg = try slot.surface.awaitConfigure(self.client.display);

        // Compositor may override the size; use its value when non-zero.
        const actual_width = if (cfg.width > 0) cfg.width else surface_width_px;
        const actual_height = if (cfg.height > 0) cfg.height else surface_height;

        try render.Image.init(&slot.image, self.io, self.client.shm, actual_width, actual_height, scale);
        errdefer slot.image.deinit(self.io);

        paintNotification(&slot.image, params.summary, params.body, params.urgency);
        // Use real rendered height for stacking; pre-measure may differ.
        const rendered_h = slot.image.lastTextHeight();
        const padding = if (params.body.len > 0) body_height_padding else summary_height_padding;
        const real_height = @min(
            @max(rendered_h + padding, surface_height_min_px),
            surface_height_max_px,
        );
        slot.surface.setContentHeight(real_height);
        // Re-position existing entries using the real height.
        repositionEntries(self.entries.items, layer_shell.default_margin_px + real_height + layer_shell.stack_spacing_px);
        slot.image.attachTo(slot.surface.surface);
        if (self.client.display.roundtrip() != .SUCCESS) return error.RoundtripFailed;

        return slot;
    }

    pub fn closeExpired(self: *Notifier, now_ms: u64) !u32 {
        assert(now_ms > 0);

        // Entries bounded by visible screen space (typically < 10).
        try self.dead_slots.ensureUnusedCapacity(self.allocator, self.entries.items.len);

        var i: u32 = 0;
        var closed: u32 = 0;
        while (i < self.entries.items.len) {
            const deadline = self.entries.items[i].deadline_ms;
            if (deadline != never_deadline_ms and deadline <= now_ms) {
                const removed = self.entries.orderedRemove(i);
                self.dead_slots.appendAssumeCapacity(.{
                    .id = removed.id,
                    .deadline_ms = 0,
                    .slot = removed.slot,
                    .reason = .expired,
                });
                closed += 1;
            } else {
                i += 1;
            }
        }
        return closed;
    }

    pub fn relayout(self: *Notifier) void {
        repositionEntries(self.entries.items, layer_shell.default_margin_px);
    }

    pub fn reapDeadSlots(
        self: *Notifier,
        ctx: ?*anyopaque,
        on_closed: ?*const fn (ctx: *anyopaque, id: u32, reason: ClosedReason) void,
    ) void {
        if (on_closed) |cb| {
            assert(ctx != null);
            for (self.dead_slots.items) |item| cb(ctx.?, item.id, item.reason.?);
        }
        if (self.dead_slots.items.len > 0) {
            for (self.dead_slots.items) |item| destroySlot(self.io, self.allocator, item.slot);
            logDisplayFlushErr(self.client.display);
        }
        self.dead_slots.clearRetainingCapacity();
        // Slot freed; promote the next pending notification.
        self.promotePending();
    }

    fn promotePending(self: *Notifier) void {
        while (self.pending.items.len > 0 and self.entries.items.len < max_entries) {
            var p = self.pending.orderedRemove(0);
            defer p.deinit(self.allocator);

            const params = PresentParams{
                .ctx = p.ctx,
                .on_closed = p.on_closed,
                .summary = p.summary,
                .body = p.body,
                .deadline_ms = p.deadline_ms,
                .urgency = p.urgency,
            };
            const slot = self.createAndPaintSlot(params) catch |err| {
                log.err("promotePending: createAndPaintSlot failed: {s}", .{@errorName(err)});
                return;
            };
            self.entries.append(self.allocator, .{
                .id = p.id,
                .deadline_ms = p.deadline_ms,
                .slot = slot,
            }) catch {
                destroySlot(self.io, self.allocator, slot);
                return;
            };
        }
    }

    pub fn closeByID(self: *Notifier, id: u32) !?u32 {
        assert(id != 0);
        try self.dead_slots.ensureUnusedCapacity(self.allocator, 1);
        for (self.entries.items, 0..) |entry, i| {
            if (entry.id != id) continue;
            const removed = self.entries.orderedRemove(i);
            assert(removed.id == id);
            self.dead_slots.appendAssumeCapacity(.{ .id = removed.id, .deadline_ms = 0, .slot = removed.slot, .reason = .close_request });
            self.relayout();
            return removed.id;
        }
        return null;
    }

    pub fn closeLast(self: *Notifier) !?u32 {
        const last = self.entries.items.len;
        if (last == 0) return null;
        try self.dead_slots.ensureUnusedCapacity(self.allocator, 1);
        const removed = self.entries.orderedRemove(last - 1);
        self.dead_slots.appendAssumeCapacity(.{ .id = removed.id, .deadline_ms = 0, .slot = removed.slot, .reason = .close_request });
        self.relayout();
        return removed.id;
    }

    pub fn closeAll(self: *Notifier) !void {
        try self.dead_slots.ensureUnusedCapacity(self.allocator, self.entries.items.len);
        while (self.entries.pop()) |entry| {
            self.dead_slots.appendAssumeCapacity(.{ .id = entry.id, .deadline_ms = 0, .slot = entry.slot, .reason = .close_request });
        }
    }
};

fn destroySlot(io: std.Io, allocator: std.mem.Allocator, slot: *Slot) void {
    slot.image.deinit(io);
    slot.surface.deinit();
    allocator.destroy(slot);
}

fn logDisplayFlushErr(display: *wl.Display) void {
    const rc = display.flush();
    if (rc != .SUCCESS) {
        log.err("display: flush failed (errno={d})", .{@intFromEnum(rc)});
    }
}

fn repositionEntries(entries: []Entry, initial_offset: i32) void {
    var offset = initial_offset;
    var i: usize = entries.len;
    while (i > 0) {
        i -= 1;
        entries[i].slot.surface.setBottomMargin(offset);
        offset += @as(i32, @intCast(entries[i].slot.surface.height_px)) + layer_shell.stack_spacing_px;
    }
}

test "closeByID: removes matching id, preserves order, false on miss" {
    const allocator = std.testing.allocator;
    const sentinel: *Slot = @ptrFromInt(0x1);
    const test_io = std.testing.io;
    var notifier = try Notifier.init(allocator, undefined, test_io);
    defer notifier.deinit();

    const base_ms = monotonicMs(test_io);
    try notifier.entries.append(allocator, .{ .id = 1, .deadline_ms = base_ms + 1000, .slot = sentinel });
    try notifier.entries.append(allocator, .{ .id = 2, .deadline_ms = base_ms + 1000, .slot = sentinel });
    try notifier.entries.append(allocator, .{ .id = 3, .deadline_ms = base_ms + 1000, .slot = sentinel });

    try std.testing.expectEqual(@as(?u32, 2), try notifier.closeByID(2));
    try std.testing.expectEqual(@as(u32, 2), notifier.entries.items.len);
    try std.testing.expectEqual(@as(u32, 1), notifier.entries.items[0].id);
    try std.testing.expectEqual(@as(u32, 3), notifier.entries.items[1].id);
    try std.testing.expectEqual(@as(u32, 1), notifier.dead_slots.items.len);

    try std.testing.expect(try notifier.closeByID(99) == null);
    try std.testing.expectEqual(@as(u32, 2), notifier.entries.items.len);
    try std.testing.expectEqual(@as(u32, 1), notifier.dead_slots.items.len);

    // Drain so deinit doesn't try to destroySlot the
    // sentinel slot nor iterate a dead entry with sentinel slot.
    while (notifier.entries.pop()) |_| {}
    while (notifier.dead_slots.pop()) |_| {}
}
