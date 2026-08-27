const std = @import("std");
const gio = @import("gio.zig");

const Command = enum {
    close,
    close_all,
    info,
    capabilities,
    ping,
    help,
};

pub fn main(init: std.process.Init.Minimal) !void {
    const allocator = std.heap.page_allocator;
    const args = try init.args.toSlice(allocator);
    defer allocator.free(args);

    if (args.len < 2) {
        usage();
        return;
    }

    const cmd_str = args[1];
    const cmd = parseCommand(cmd_str) orelse {
        std.debug.print("Unknown command: {s}\n\n", .{cmd_str});
        usage();
        std.process.exit(1);
    };

    const conn = connectBus();
    switch (cmd) {
        .close => try handleClose(conn, args),
        .close_all => try handleCloseAll(conn),
        .info => try handleInfo(conn),
        .capabilities => try handleCapabilities(conn),
        .ping => try handlePing(conn),
        .help => usage(),
    }
}

fn connectBus() ?*gio.GDBusConnection {
    var gerror: ?*gio.GError = null;
    return gio.g_bus_get_sync(.session, null, &gerror) orelse {
        if (gerror) |e| {
            std.debug.print("Failed to connect to session bus: {s}\n", .{e.message orelse "unknown"});
            gio.g_error_free(e);
        } else {
            std.debug.print("Failed to connect to session bus\n", .{});
        }
        std.process.exit(1);
    };
}

fn parseCommand(s: []const u8) ?Command {
    // Convert kebab-case to snake_case for enum matching.
    var buf: [64]u8 = undefined;
    if (s.len >= buf.len) return null;
    for (s, 0..) |ch, i| {
        buf[i] = if (ch == '-') '_' else ch;
    }
    return std.meta.stringToEnum(Command, buf[0..s.len]);
}

fn usage() void {
    std.debug.print(
        \\Usage: dingdongctl <command> [args]
        \\Commands:
        \\  close [ID]        Close the top-of-stack notification, or the one
        \\                    with given ID. Returns the closed id.
        \\  close-all         Close all live notifications. Returns the count.
        \\  info              Print server information.
        \\  capabilities      Print capabilities.
        \\  ping              Exit 0 if dingdong is reachable.
        \\  help              Show this help.
        \\
    , .{});
}

fn callRaw(conn: ?*gio.GDBusConnection, method: [:0]const u8, params: ?*gio.GVariant) !*gio.GVariant {
    var gerror: ?*gio.GError = null;
    return gio.g_dbus_connection_call_sync(conn, gio.dbus.bus_name, gio.dbus.object_path, gio.dbus.interface, method, params, null, 0, -1, null, &gerror) orelse {
        if (gerror) |e| {
            std.debug.print("Error: {s}\n", .{e.message orelse "unknown"});
            gio.g_error_free(e);
        }
        return error.DBusCallFailed;
    };
}

fn callVoid(conn: ?*gio.GDBusConnection, method: [:0]const u8, params: ?*gio.GVariant) !void {
    const result = try callRaw(conn, method, params);
    gio.g_variant_unref(result);
}

fn callU32(conn: ?*gio.GDBusConnection, method: [:0]const u8, params: ?*gio.GVariant) !u32 {
    const result = try callRaw(conn, method, params);
    defer gio.g_variant_unref(result);
    return gio.g_variant_get_uint32(gio.g_variant_get_child_value(result, 0));
}

fn handleClose(conn: ?*gio.GDBusConnection, args: []const [:0]const u8) !void {
    if (args.len >= 3) {
        const id = std.fmt.parseInt(u32, args[2], 10) catch {
            std.debug.print("Invalid id: {s}\n", .{args[2]});
            std.process.exit(1);
        };
        _ = try callVoid(conn, "CloseNotification", gio.g_variant_new_tuple(
            @ptrCast(&[_]?*gio.GVariant{gio.g_variant_new_uint32(id)}),
            1,
        ));
        std.debug.print("closed id={d}\n", .{id});
    } else {
        const id = try callU32(conn, "CloseLast", null);
        if (id == 0) {
            std.debug.print("No live notifications\n", .{});
            std.process.exit(1);
        }
        std.debug.print("closed id={d}\n", .{id});
    }
}

fn handleCloseAll(conn: ?*gio.GDBusConnection) !void {
    const count = try callU32(conn, "CloseAll", null);
    std.debug.print("closed {d} notification(s)\n", .{count});
}

fn handleInfo(conn: ?*gio.GDBusConnection) !void {
    const result = try callRaw(conn, "GetServerInformation", null);
    defer gio.g_variant_unref(result);

    const p0 = gio.g_variant_get_child_value(result, 0);
    const p1 = gio.g_variant_get_child_value(result, 1);
    const p2 = gio.g_variant_get_child_value(result, 2);
    const p3 = gio.g_variant_get_child_value(result, 3);
    defer {
        gio.g_variant_unref(p0);
        gio.g_variant_unref(p1);
        gio.g_variant_unref(p2);
        gio.g_variant_unref(p3);
    }

    std.debug.print("name: {s}\nvendor: {s}\nversion: {s}\nspec_version: {s}\n", .{
        std.mem.sliceTo(gio.g_variant_get_string(p0, null), 0),
        std.mem.sliceTo(gio.g_variant_get_string(p1, null), 0),
        std.mem.sliceTo(gio.g_variant_get_string(p2, null), 0),
        std.mem.sliceTo(gio.g_variant_get_string(p3, null), 0),
    });
}

fn handleCapabilities(conn: ?*gio.GDBusConnection) !void {
    const result = try callRaw(conn, "GetCapabilities", null);
    defer gio.g_variant_unref(result);

    const arr = gio.g_variant_get_child_value(result, 0);
    defer gio.g_variant_unref(arr);

    var len: usize = 0;
    const strs = gio.g_variant_get_strv(arr, &len) orelse {
        std.debug.print("(none)\n", .{});
        return;
    };
    for (strs[0..len]) |s| {
        std.debug.print("{s}\n", .{s});
    }
}

fn handlePing(conn: ?*gio.GDBusConnection) !void {
    _ = try callVoid(conn, "GetServerInformation", null);
    std.debug.print("ok\n", .{});
}
