const std = @import("std");
const wayland = @import("wayland");
const wl = wayland.client.wl;
const zwlr = wayland.client.zwlr;
const log = std.log.scoped(.wayland);

pub const Client = struct {
    display: *wl.Display,
    registry: *wl.Registry,
    compositor: *wl.Compositor,
    shm: *wl.Shm,
    layer_shell: *zwlr.LayerShellV1,
    output_scale: i32,

    // Pending: stable pointer for libwayland listener.
    pending: Pending,

    pub const InitError = error{
        ConnectFailed,
        RoundtripFailed,
        CompositorMissing,
        ShmMissing,
        LayerShellMissing,
        OutOfMemory,
    };

    pub fn init(out: *Client) InitError!void {
        const display = try wl.Display.connect(null);
        errdefer display.disconnect();

        const registry = try display.getRegistry();
        errdefer registry.destroy();

        out.pending = .{
            .compositor = null,
            .shm = null,
            .layer_shell = null,
            .output = null,
            .output_scale = 1,
        };
        errdefer out.pending.destroyBound();
        registry.setListener(*Pending, registryListener, &out.pending);

        if (display.roundtrip() != .SUCCESS) return error.RoundtripFailed;

        const compositor = out.pending.compositor orelse return error.CompositorMissing;
        const shm = out.pending.shm orelse return error.ShmMissing;
        const layer_shell = out.pending.layer_shell orelse return error.LayerShellMissing;

        if (display.roundtrip() != .SUCCESS) return error.RoundtripFailed;

        out.* = .{
            .display = display,
            .registry = registry,
            .compositor = compositor,
            .shm = shm,
            .layer_shell = layer_shell,
            .output_scale = out.pending.output_scale,
            .pending = out.pending,
        };
    }

    pub fn deinit(self: *Client) void {
        if (self.pending.output) |output| output.destroy();
        self.layer_shell.destroy();
        self.shm.destroy();
        self.compositor.destroy();
        self.registry.destroy();
        self.display.disconnect();
    }
};

const Pending = struct {
    compositor: ?*wl.Compositor,
    shm: ?*wl.Shm,
    layer_shell: ?*zwlr.LayerShellV1,
    output: ?*wl.Output,
    output_scale: i32,

    fn destroyBound(self: *Pending) void {
        if (self.output) |o| o.destroy();
        if (self.layer_shell) |ls| ls.destroy();
        if (self.shm) |s| s.destroy();
        if (self.compositor) |c| c.destroy();
    }
};

fn registryListener(
    registry: *wl.Registry,
    event: wl.Registry.Event,
    data: *Pending,
) void {
    switch (event) {
        .global => |global| {
            const interface_name: [:0]const u8 = std.mem.span(global.interface);
            const compositor_name: [:0]const u8 = std.mem.span(wl.Compositor.interface.name);
            const shm_name: [:0]const u8 = std.mem.span(wl.Shm.interface.name);
            const layer_shell_name: [:0]const u8 = std.mem.span(zwlr.LayerShellV1.interface.name);
            const output_name: [:0]const u8 = std.mem.span(wl.Output.interface.name);
            if (std.mem.eql(u8, interface_name, compositor_name)) {
                if (registry.bind(global.name, wl.Compositor, global.version)) |c| {
                    data.compositor = c;
                } else |err| {
                    log.err("bind wl_compositor failed: {s}", .{@errorName(err)});
                }
            } else if (std.mem.eql(u8, interface_name, shm_name)) {
                if (registry.bind(global.name, wl.Shm, global.version)) |s| {
                    data.shm = s;
                } else |err| {
                    log.err("bind wl_shm failed: {s}", .{@errorName(err)});
                }
            } else if (std.mem.eql(u8, interface_name, layer_shell_name)) {
                if (registry.bind(global.name, zwlr.LayerShellV1, global.version)) |ls| {
                    data.layer_shell = ls;
                } else |err| {
                    log.err("bind zwlr_layer_shell_v1 failed: {s}", .{@errorName(err)});
                }
            } else if (std.mem.eql(u8, interface_name, output_name)) {
                if (data.output != null) return; // first-output-wins policy
                if (registry.bind(global.name, wl.Output, global.version)) |output| {
                    data.output = output;
                    output.setListener(*Pending, outputListener, data);
                } else |err| {
                    log.err("bind wl_output failed: {s}", .{@errorName(err)});
                }
            }
        },
        .global_remove => {},
    }
}

fn outputListener(
    _: *wl.Output,
    event: wl.Output.Event,
    data: *Pending,
) void {
    switch (event) {
        // Clamp: protocol guarantees scale > 0; defensive against buggy compositors.
        .scale => |scale| data.output_scale = if (scale.factor > 0) scale.factor else 1,
        .done, .geometry, .mode, .name, .description => {},
    }
}
