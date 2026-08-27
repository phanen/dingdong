const std = @import("std");
const dbus_server = @import("dbus_server.zig");

pub const std_options: std.Options = .{
    .log_level = .info,
};

pub fn main(init: std.process.Init) !void {
    try dbus_server.run(init.gpa, init.io);
}
