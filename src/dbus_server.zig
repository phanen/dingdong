const std = @import("std");
const gio = @import("gio.zig");
const build_options = @import("build_options");
const wayland_client = @import("wayland_client.zig");
const notifier_mod = @import("notifier.zig");
const log = std.log.scoped(.dbus);

const default_duration_ms: u32 = 4000;
const poll_interval_ms: c_uint = 200;

const server_name: [:0]const u8 = "dingdong";
const server_vendor: [:0]const u8 = "dingdong";
const server_version: [:0]const u8 = build_options.version[0..build_options.version.len :0];
const spec_version: [:0]const u8 = "1.2";

const Ctx = struct {
    notifier: *notifier_mod.Notifier,
    loop: *gio.GMainLoop,
};

const Handler = *const fn (
    connection: ?*gio.GDBusConnection,
    parameters: ?*gio.GVariant,
    invocation: ?*gio.GDBusMethodInvocation,
    notifier: *notifier_mod.Notifier,
    ctx: *Ctx,
) void;

const Arg = struct { type: [:0]const u8, name: [:0]const u8 };

const Method = struct {
    name: [:0]const u8,
    handler: Handler,
    in_args: []const Arg = &.{},
    out_args: []const Arg = &.{},
};

// Single source of truth for D-Bus methods.
// To add a new method: add an entry here + implement handler function.
const methods = [_]Method{
    .{
        .name = "Notify",
        .handler = handleNotify,
        .in_args = &.{
            .{ .type = "s", .name = "app_name" },
            .{ .type = "u", .name = "replaces_id" },
            .{ .type = "s", .name = "app_icon" },
            .{ .type = "s", .name = "summary" },
            .{ .type = "s", .name = "body" },
            .{ .type = "as", .name = "actions" },
            .{ .type = "a{sv}", .name = "hints" },
            .{ .type = "i", .name = "expire_timeout" },
        },
        .out_args = &.{
            .{ .type = "u", .name = "id" },
        },
    },
    .{
        .name = "CloseNotification",
        .handler = handleCloseNotification,
        .in_args = &.{
            .{ .type = "u", .name = "id" },
        },
    },
    .{
        .name = "GetCapabilities",
        .handler = handleGetCapabilities,
        .out_args = &.{
            .{ .type = "as", .name = "capabilities" },
        },
    },
    .{
        .name = "GetServerInformation",
        .handler = handleGetServerInformation,
        .out_args = &.{
            .{ .type = "s", .name = "name" },
            .{ .type = "s", .name = "vendor" },
            .{ .type = "s", .name = "version" },
            .{ .type = "s", .name = "spec_version" },
        },
    },
    .{
        .name = "CloseAll",
        .handler = handleCloseAll,
        .out_args = &.{
            .{ .type = "u", .name = "count" },
        },
    },
    .{
        .name = "CloseLast",
        .handler = handleCloseLast,
        .out_args = &.{
            .{ .type = "u", .name = "id" },
        },
    },
};

fn generateXML(comptime ms: []const Method) [:0]const u8 {
    const data = comptime blk: {
        @setEvalBranchQuota(1000);
        var buf: [2048]u8 = undefined;
        var pos: usize = 0;

        const h = "<!DOCTYPE node PUBLIC \"-//freedesktop//DTD D-BUS Object Introspection 1.0//EN\"\n \"http://www.freedesktop.org/standards/dbus/1.0/introspect.dtd\">\n<node>\n  <interface name=\"org.freedesktop.Notifications\">\n";
        @memcpy(buf[pos..][0..h.len], h);
        pos += h.len;

        for (ms) |m| {
            const ml = std.fmt.bufPrint(buf[pos..], "    <method name=\"{s}\">\n", .{m.name}) catch unreachable;
            pos += ml.len;
            for (m.in_args) |a| {
                const al = std.fmt.bufPrint(buf[pos..], "      <arg type=\"{s}\" name=\"{s}\" direction=\"in\"/>\n", .{ a.type, a.name }) catch unreachable;
                pos += al.len;
            }
            for (m.out_args) |a| {
                const al = std.fmt.bufPrint(buf[pos..], "      <arg type=\"{s}\" name=\"{s}\" direction=\"out\"/>\n", .{ a.type, a.name }) catch unreachable;
                pos += al.len;
            }
            const me = "    </method>\n";
            @memcpy(buf[pos..][0..me.len], me);
            pos += me.len;
        }

        const sig = "    <signal name=\"NotificationClosed\">\n      <arg type=\"u\" name=\"id\"/>\n      <arg type=\"u\" name=\"reason\"/>\n    </signal>\n    <signal name=\"ActionInvoked\">\n      <arg type=\"u\" name=\"id\"/>\n      <arg type=\"s\" name=\"action_key\"/>\n    </signal>\n";
        @memcpy(buf[pos..][0..sig.len], sig);
        pos += sig.len;

        const footer = "  </interface>\n</node>\n";
        @memcpy(buf[pos..][0..footer.len], footer);
        pos += footer.len;

        buf[pos] = 0;
        std.debug.assert(pos < buf.len);
        break :blk buf[0..pos :0].*;
    };
    return &data;
}

const introspection_xml = generateXML(&methods);

fn extractString(parameters: ?*gio.GVariant, index: usize) [:0]const u8 {
    const child = gio.g_variant_get_child_value(parameters, index);
    defer gio.g_variant_unref(child);
    return std.mem.sliceTo(gio.g_variant_get_string(child, null), 0);
}

fn extractU32(parameters: ?*gio.GVariant, index: usize) u32 {
    const child = gio.g_variant_get_child_value(parameters, index);
    defer gio.g_variant_unref(child);
    return gio.g_variant_get_uint32(child);
}

fn extractI32(parameters: ?*gio.GVariant, index: usize) i32 {
    const child = gio.g_variant_get_child_value(parameters, index);
    defer gio.g_variant_unref(child);
    return gio.g_variant_get_int32(child);
}

fn skipChild(parameters: ?*gio.GVariant, index: usize) void {
    const child = gio.g_variant_get_child_value(parameters, index);
    gio.g_variant_unref(child);
}

// Handlers return void, so callers must `return` after this call.
fn failWith(invocation: ?*gio.GDBusMethodInvocation, comptime msg: []const u8, args: anytype) void {
    log.err(msg, args);
    gio.g_dbus_method_invocation_return_error_literal(
        invocation,
        gio.g_dbus_error_quark(),
        @intFromEnum(gio.GDBusError.failed),
        "Operation failed",
    );
}

fn emitClosed(ctx: *anyopaque, id: u32, reason: notifier_mod.ClosedReason) void {
    const conn: ?*gio.GDBusConnection = @ptrCast(ctx);
    const children = [_]?*gio.GVariant{
        gio.g_variant_new_uint32(id),
        gio.g_variant_new_uint32(@intFromEnum(reason)),
    };
    const params = gio.g_variant_new_tuple(&children, 2);
    var gerror: ?*gio.GError = null;
    _ = gio.g_dbus_connection_emit_signal(
        conn,
        null,
        gio.dbus.object_path,
        gio.dbus.interface,
        "NotificationClosed",
        params,
        &gerror,
    );
    if (gerror) |e| {
        log.err("emit NotificationClosed failed: {s}", .{e.message orelse "unknown"});
        gio.g_error_free(e);
    }
}

fn methodCall(
    connection: ?*gio.GDBusConnection,
    sender: ?[*:0]const u8,
    object_path: ?[*:0]const u8,
    interface_name: ?[*:0]const u8,
    method_name: ?[*:0]const u8,
    parameters: ?*gio.GVariant,
    invocation: ?*gio.GDBusMethodInvocation,
    user_data: ?*anyopaque,
) callconv(.c) void {
    _ = sender;
    _ = object_path;
    _ = interface_name;
    const ctx: *Ctx = @ptrCast(@alignCast(user_data orelse unreachable));
    const notifier = ctx.notifier;
    const name = std.mem.sliceTo(method_name orelse unreachable, 0);

    inline for (methods) |m| {
        if (std.mem.eql(u8, name, m.name)) {
            m.handler(connection, parameters, invocation, notifier, ctx);
            return;
        }
    }

    gio.g_dbus_method_invocation_return_error_literal(
        invocation,
        gio.g_dbus_error_quark(),
        @intFromEnum(gio.GDBusError.unknown_method),
        "Method not supported",
    );
}

fn handleNotify(
    conn: ?*gio.GDBusConnection,
    parameters: ?*gio.GVariant,
    invocation: ?*gio.GDBusMethodInvocation,
    notifier: *notifier_mod.Notifier,
    _: *Ctx,
) void {
    const app_name = extractString(parameters, 0);
    const summary = extractString(parameters, 3);
    const body = extractString(parameters, 4);
    const expire_timeout = extractI32(parameters, 7);
    // Unimplemented: replaces_id(1), app_icon(2), actions(5), hints(6)
    skipChild(parameters, 1);
    skipChild(parameters, 2);
    skipChild(parameters, 5);
    skipChild(parameters, 6);

    const now_ms = notifier_mod.monotonicMs(notifier.io);
    const deadline_ms: u64 = switch (expire_timeout) {
        -1 => now_ms + default_duration_ms,
        0 => notifier_mod.never_deadline_ms,
        else => |e| if (e > 0) now_ms + @as(u64, @intCast(e)) else now_ms + default_duration_ms,
    };

    const id = notifier.present(.{
        .ctx = @ptrCast(conn),
        .on_closed = emitClosed,
        .summary = summary,
        .body = body,
        .deadline_ms = deadline_ms,
        .urgency = .normal,
    }) catch |err| {
        failWith(invocation, "notify: render failed (app={s}): {s}", .{ app_name, @errorName(err) });
        return;
    };

    log.info("notify: app={s} id={d} summary={s} expire={d}", .{ app_name, id, summary, expire_timeout });

    const result = gio.g_variant_new_tuple(
        @ptrCast(&[_]?*gio.GVariant{gio.g_variant_new_uint32(id)}),
        1,
    );
    gio.g_dbus_method_invocation_return_value(invocation, result);
}

fn handleCloseNotification(
    connection: ?*gio.GDBusConnection,
    parameters: ?*gio.GVariant,
    invocation: ?*gio.GDBusMethodInvocation,
    notifier: *notifier_mod.Notifier,
    _: *Ctx,
) void {
    const id = extractU32(parameters, 0);

    const maybe_id = notifier.closeByID(id) catch |err| {
        failWith(invocation, "closeByID({d}) failed: {s}", .{ id, @errorName(err) });
        return;
    };
    if (maybe_id) |_| {
        log.info("close: id={d}", .{id});
        notifier.reapDeadSlots(@ptrCast(connection), emitClosed);
    } else {
        log.info("close: id={d} (not found)", .{id});
    }

    gio.g_dbus_method_invocation_return_value(invocation, null);
}

fn handleGetCapabilities(
    _: ?*gio.GDBusConnection,
    _: ?*gio.GVariant,
    invocation: ?*gio.GDBusMethodInvocation,
    _: *notifier_mod.Notifier,
    _: *Ctx,
) void {
    const caps = [_][*:0]const u8{ "body", "body-markup" };
    const result = gio.g_variant_new_tuple(
        @ptrCast(&[_]?*gio.GVariant{gio.g_variant_new_strv(&caps, caps.len)}),
        1,
    );
    gio.g_dbus_method_invocation_return_value(invocation, result);
}

fn handleGetServerInformation(
    _: ?*gio.GDBusConnection,
    _: ?*gio.GVariant,
    invocation: ?*gio.GDBusMethodInvocation,
    _: *notifier_mod.Notifier,
    _: *Ctx,
) void {
    const children = [_]?*gio.GVariant{
        gio.g_variant_new_string(server_name),
        gio.g_variant_new_string(server_vendor),
        gio.g_variant_new_string(server_version),
        gio.g_variant_new_string(spec_version),
    };
    const result = gio.g_variant_new_tuple(&children, 4);
    gio.g_dbus_method_invocation_return_value(invocation, result);
}

fn handleCloseAll(
    connection: ?*gio.GDBusConnection,
    _: ?*gio.GVariant,
    invocation: ?*gio.GDBusMethodInvocation,
    notifier: *notifier_mod.Notifier,
    _: *Ctx,
) void {
    const before = notifier.entries.items.len;
    notifier.closeAll() catch |err| {
        failWith(invocation, "closeAll failed: {s}", .{@errorName(err)});
        return;
    };
    if (before > 0) {
        notifier.reapDeadSlots(@ptrCast(connection), emitClosed);
    }
    log.info("close-all: closed {d} notification(s)", .{before});
    const result = gio.g_variant_new_tuple(
        @ptrCast(&[_]?*gio.GVariant{gio.g_variant_new_uint32(@intCast(before))}),
        1,
    );
    gio.g_dbus_method_invocation_return_value(invocation, result);
}

fn handleCloseLast(
    connection: ?*gio.GDBusConnection,
    _: ?*gio.GVariant,
    invocation: ?*gio.GDBusMethodInvocation,
    notifier: *notifier_mod.Notifier,
    _: *Ctx,
) void {
    const id = notifier.closeLast() catch |err| {
        failWith(invocation, "closeLast failed: {s}", .{@errorName(err)});
        return;
    } orelse 0;
    if (id != 0) {
        notifier.reapDeadSlots(@ptrCast(connection), emitClosed);
    }
    log.info("close-last: id={d}", .{id});
    const result = gio.g_variant_new_tuple(
        @ptrCast(&[_]?*gio.GVariant{gio.g_variant_new_uint32(id)}),
        1,
    );
    gio.g_dbus_method_invocation_return_value(invocation, result);
}

fn busAcquired(
    connection: ?*gio.GDBusConnection,
    _: ?[*:0]const u8,
    user_data: ?*anyopaque,
) callconv(.c) void {
    const ctx: *Ctx = @ptrCast(@alignCast(user_data orelse unreachable));
    log.info("bus acquired", .{});

    var gerror: ?*gio.GError = null;
    const node_info = gio.g_dbus_node_info_new_for_xml(introspection_xml, &gerror) orelse {
        if (gerror) |e| {
            log.err("introspection XML parse failed: {s}", .{e.message orelse "unknown"});
            gio.g_error_free(e);
        } else {
            log.err("introspection XML parse failed", .{});
        }
        return;
    };
    defer gio.g_dbus_node_info_unref(node_info);

    const iface_info = gio.g_dbus_node_info_lookup_interface(node_info, gio.dbus.interface);
    if (iface_info == null) {
        log.err("interface not found in introspection XML", .{});
        return;
    }

    const vtable = gio.GDBusInterfaceVTable{
        .method_call = methodCall,
        .get_property = null,
        .set_property = null,
        .padding = [_]?*anyopaque{null} ** 8,
    };

    gerror = null;
    const reg_id = gio.g_dbus_connection_register_object(
        connection,
        gio.dbus.object_path,
        iface_info,
        &vtable,
        ctx,
        null,
        &gerror,
    );
    if (reg_id == 0) {
        if (gerror) |e| {
            log.err("register object failed: {s}", .{e.message orelse "unknown"});
            gio.g_error_free(e);
        } else {
            log.err("register object failed", .{});
        }
        return;
    }

    // Enable signal emission from expiry callback.
    ctx.notifier.setSignalOutlet(@ptrCast(connection), emitClosed);
}

fn nameAcquired(
    _: ?*gio.GDBusConnection,
    _: ?[*:0]const u8,
    user_data: ?*anyopaque,
) callconv(.c) void {
    _ = user_data;
    log.info("name acquired: org.freedesktop.Notifications", .{});
}

fn nameLost(
    _: ?*gio.GDBusConnection,
    _: ?[*:0]const u8,
    user_data: ?*anyopaque,
) callconv(.c) void {
    const ctx: *Ctx = @ptrCast(@alignCast(user_data orelse return));
    log.warn("name lost: org.freedesktop.Notifications", .{});
    gio.g_main_loop_quit(ctx.loop);
}

fn expiryCb(user_data: ?*anyopaque) callconv(.c) c_int {
    const notifier: *notifier_mod.Notifier = @ptrCast(@alignCast(user_data orelse return 0));
    const now_ms = notifier_mod.monotonicMs(notifier.io);
    const closed = notifier.closeExpired(now_ms) catch |err| {
        log.err("expiry: closeExpired failed: {s}", .{@errorName(err)});
        return 1;
    };
    if (closed > 0) {
        notifier.relayout();
        notifier.reapDeadSlots(notifier.signal_ctx, notifier.signal_cb);
    }
    return 1; // keep timer
}

pub fn run(allocator: std.mem.Allocator, io: std.Io) !void {
    var wl_client: wayland_client.Client = undefined;
    try wayland_client.Client.init(&wl_client);
    defer wl_client.deinit();

    var notifier = notifier_mod.Notifier.init(allocator, &wl_client, io);
    defer notifier.deinit();

    const loop = gio.g_main_loop_new(null, 0) orelse return error.InitFailed;
    defer gio.g_main_loop_unref(loop);

    var ctx = Ctx{ .notifier = &notifier, .loop = loop };

    _ = gio.g_timeout_add(poll_interval_ms, expiryCb, &notifier);

    const owner_id = gio.g_bus_own_name(
        .session,
        gio.dbus.bus_name,
        gio.GBusNameOwnerFlags{ .allow_replacement = true, .replace = true },
        busAcquired,
        nameAcquired,
        nameLost,
        &ctx,
        null,
    );
    defer gio.g_bus_unown_name(owner_id);

    log.info("listening on org.freedesktop.Notifications", .{});
    gio.g_main_loop_run(loop);
}
