// Manual GIO/GDBus C bindings. @cImport fails on glib's _Pragma macros.

// -- Opaque types --
pub const GMainLoop = opaque {};
pub const GDBusConnection = opaque {};
pub const GDBusNodeInfo = opaque {};
pub const GDBusInterfaceInfo = opaque {};
pub const GDBusMethodInvocation = opaque {};
pub const GVariant = opaque {};
pub const GCancellable = opaque {};

// Shared D-Bus interface constants for org.freedesktop.Notifications.
pub const dbus = struct {
    pub const bus_name: [:0]const u8 = "org.freedesktop.Notifications";
    pub const object_path: [:0]const u8 = "/org/freedesktop/Notifications";
    pub const interface: [:0]const u8 = "org.freedesktop.Notifications";
};

// -- Structs --
pub const GError = extern struct {
    domain: u32,
    code: c_int,
    message: ?[*:0]u8,
};

pub const GDBusInterfaceVTable = extern struct {
    method_call: ?*const fn (
        connection: ?*GDBusConnection,
        sender: ?[*:0]const u8,
        object_path: ?[*:0]const u8,
        interface_name: ?[*:0]const u8,
        method_name: ?[*:0]const u8,
        parameters: ?*GVariant,
        invocation: ?*GDBusMethodInvocation,
        user_data: ?*anyopaque,
    ) callconv(.c) void,
    get_property: ?*anyopaque,
    set_property: ?*anyopaque,
    padding: [8]?*anyopaque,
};

// -- Enums --
pub const GBusType = enum(c_int) {
    starter = -1,
    none = 0,
    system = 1,
    session = 2,
};

pub const GBusNameOwnerFlags = packed struct(u32) {
    allow_replacement: bool = false,
    replace: bool = false,
    do_not_queue: bool = false,
    _pad: u29 = 0,
};

// -- Callback types --
pub const GBusAcquiredCallback = *const fn (
    connection: ?*GDBusConnection,
    name: ?[*:0]const u8,
    user_data: ?*anyopaque,
) callconv(.c) void;

pub const GBusNameAcquiredCallback = *const fn (
    connection: ?*GDBusConnection,
    name: ?[*:0]const u8,
    user_data: ?*anyopaque,
) callconv(.c) void;

pub const GBusNameLostCallback = *const fn (
    connection: ?*GDBusConnection,
    name: ?[*:0]const u8,
    user_data: ?*anyopaque,
) callconv(.c) void;

pub const GDestroyNotify = *const fn (data: ?*anyopaque) callconv(.c) void;

pub const GSourceFunc = *const fn (user_data: ?*anyopaque) callconv(.c) c_int;

// -- Main loop --
pub extern "c" fn g_main_loop_new(ctx: ?*anyopaque, is_running: c_int) ?*GMainLoop;
pub extern "c" fn g_main_loop_run(loop: *GMainLoop) void;
pub extern "c" fn g_main_loop_quit(loop: *GMainLoop) void;
pub extern "c" fn g_main_loop_unref(loop: *GMainLoop) void;

// -- Timer --
pub extern "c" fn g_timeout_add(interval: c_uint, func: GSourceFunc, data: ?*anyopaque) c_uint;

// -- D-Bus client --
pub extern "c" fn g_bus_get_sync(bus_type: GBusType, cancellable: ?*GCancellable, gerror: ?*?*GError) ?*GDBusConnection;

pub extern "c" fn g_dbus_connection_call_sync(
    connection: ?*GDBusConnection,
    bus_name: [*:0]const u8,
    object_path: [*:0]const u8,
    interface_name: [*:0]const u8,
    method_name: [*:0]const u8,
    parameters: ?*GVariant,
    reply_type: ?*anyopaque,
    flags: c_int,
    timeout_msec: c_int,
    cancellable: ?*GCancellable,
    gerror: ?*?*GError,
) ?*GVariant;

// -- D-Bus name ownership --
pub extern "c" fn g_bus_own_name(
    bus_type: GBusType,
    name: [*:0]const u8,
    flags: GBusNameOwnerFlags,
    bus_acquired_handler: ?GBusAcquiredCallback,
    name_acquired_handler: ?GBusNameAcquiredCallback,
    name_lost_handler: ?GBusNameLostCallback,
    user_data: ?*anyopaque,
    user_data_free_func: ?GDestroyNotify,
) c_uint;

pub extern "c" fn g_bus_unown_name(owner_id: c_uint) void;

// -- D-Bus object registration --
pub extern "c" fn g_dbus_node_info_new_for_xml(
    xml_data: [*:0]const u8,
    gerror: ?*?*GError,
) ?*GDBusNodeInfo;

pub extern "c" fn g_dbus_node_info_lookup_interface(
    info: ?*GDBusNodeInfo,
    name: [*:0]const u8,
) ?*GDBusInterfaceInfo;

pub extern "c" fn g_dbus_node_info_unref(info: ?*GDBusNodeInfo) void;

pub extern "c" fn g_dbus_connection_register_object(
    connection: ?*GDBusConnection,
    object_path: [*:0]const u8,
    interface_info: ?*GDBusInterfaceInfo,
    vtable: ?*const GDBusInterfaceVTable,
    user_data: ?*anyopaque,
    user_data_free_func: ?GDestroyNotify,
    gerror: ?*?*GError,
) c_uint;

// -- D-Bus method invocation --
pub extern "c" fn g_dbus_method_invocation_return_value(
    invocation: ?*GDBusMethodInvocation,
    parameters: ?*GVariant,
) void;

pub extern "c" fn g_dbus_method_invocation_return_error_literal(
    invocation: ?*GDBusMethodInvocation,
    domain: u32,
    code: c_int,
    message: [*:0]const u8,
) void;

// -- D-Bus signal emission --
pub extern "c" fn g_dbus_connection_emit_signal(
    connection: ?*GDBusConnection,
    destination_bus_name: ?[*:0]const u8,
    object_path: [*:0]const u8,
    interface_name: [*:0]const u8,
    signal_name: [*:0]const u8,
    parameters: ?*GVariant,
    gerror: ?*?*GError,
) c_int;

// -- GVariant --
pub extern "c" fn g_variant_new_uint32(value: u32) ?*GVariant;
pub extern "c" fn g_variant_new_string(value: [*:0]const u8) ?*GVariant;
pub extern "c" fn g_variant_new_tuple(children: [*]const ?*GVariant, n_children: usize) ?*GVariant;
pub extern "c" fn g_variant_new_strv(strv: [*]const [*:0]const u8, length: isize) ?*GVariant;

pub extern "c" fn g_variant_get_uint32(value: ?*GVariant) u32;
pub extern "c" fn g_variant_get_int32(value: ?*GVariant) i32;
pub extern "c" fn g_variant_get_string(value: ?*GVariant, length: ?*usize) [*:0]const u8;
pub extern "c" fn g_variant_get_child_value(value: ?*GVariant, index: usize) ?*GVariant;
pub extern "c" fn g_variant_get_strv(value: ?*GVariant, length: ?*usize) ?[*][*:0]u8;
pub extern "c" fn g_variant_unref(value: ?*GVariant) void;

// -- GLib utility --
pub extern "c" fn g_error_free(gerror: ?*GError) void;

// -- D-Bus error domain --
pub extern "c" fn g_dbus_error_quark() u32;

// -- GDBus error codes --
pub const GDBusError = enum(c_int) {
    failed = 0,
    no_memory = 1,
    service_unknown = 2,
    name_has_no_owner = 3,
    no_reply = 4,
    io_error = 5,
    bad_address = 6,
    not_supported = 7,
    limits_exceeded = 8,
    access_denied = 9,
    auth_failed = 10,
    no_server = 11,
    timeout = 12,
    no_network = 13,
    address_in_use = 14,
    disconnected = 15,
    invalid_args = 16,
    file_not_found = 17,
    no_effect = 18,
    unknown_method = 19,
    unknown_object = 20,
    unknown_interface = 21,
    unknown_property = 22,
    property_read_only = 23,
};
