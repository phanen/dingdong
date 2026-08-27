const std = @import("std");
const wayland = @import("wayland");
const wl = wayland.client.wl;
const zwlr = wayland.client.zwlr;
const WaylandClient = @import("wayland_client.zig");
const assert = std.debug.assert;
const log = std.log.scoped(.layer_shell);

pub const Anchor = zwlr.LayerSurfaceV1.Anchor;

pub const surface_namespace: [:0]const u8 = "dingdong";

pub const default_margin_px: i32 = 20;
pub const stack_spacing_px: i32 = 8;

pub const Surface = struct {
    surface: *wl.Surface,
    layer_surface: *zwlr.LayerSurfaceV1,
    // Field (not stack) so listener pointer stays valid.
    pending: ConfigurePending,
    margin_px: i32,
    height_px: u32,

    pub const InitError = error{
        OutOfMemory,
        WaylandFailed,
    };

    pub fn init(
        out: *Surface,
        client: *const WaylandClient.Client,
        options: struct {
            width: u32,
            height: u32,
            anchor: Anchor = .{ .bottom = true, .right = true },
            margin: i32 = default_margin_px,
            bottom_margin: i32 = default_margin_px,
            scale: i32 = 1,
        },
    ) InitError!void {
        assert(options.width > 0);
        assert(options.height > 0);
        assert(options.margin >= 0);
        assert(options.scale >= 1);

        const wl_surface = try client.compositor.createSurface();
        errdefer wl_surface.destroy();

        const layer_surface = try client.layer_shell.getLayerSurface(
            wl_surface,
            null,
            .top,
            surface_namespace,
        );
        errdefer layer_surface.destroy();

        layer_surface.setSize(options.width, options.height);
        layer_surface.setAnchor(@bitCast(options.anchor));
        // No exclusive zone: stack offset alone prevents overlap.
        layer_surface.setMargin(
            options.margin,
            options.margin,
            options.bottom_margin,
            options.margin,
        );
        layer_surface.setKeyboardInteractivity(.none);
        wl_surface.setBufferScale(options.scale);

        wl_surface.commit();

        out.* = .{
            .surface = wl_surface,
            .layer_surface = layer_surface,
            .pending = .{ .serial = 0, .received = false, .closed = false, .width = 0, .height = 0 },
            .margin_px = options.margin,
            .height_px = options.height,
        };
    }

    pub fn deinit(self: *Surface) void {
        self.layer_surface.destroy();
        self.surface.destroy();
    }

    /// Reposition the surface by setting its bottom margin.
    /// Caller computes the accumulated offset from all previous notifications.
    pub fn setBottomMargin(self: *Surface, bottom_margin: i32) void {
        self.layer_surface.setMargin(
            self.margin_px,
            self.margin_px,
            bottom_margin,
            self.margin_px,
        );
        self.surface.commit();
    }

    /// Override the stored height used for stacking calculations.
    /// Call after rendering when the actual content height is known.
    pub fn setContentHeight(self: *Surface, height: u32) void {
        self.height_px = height;
    }

    pub const AwaitError = error{
        RoundtripFailed,
        ConfigureNotReceived,
        CompositorRevoked,
    };

    /// Returns the actual width/height the compositor assigned (0 if unconstrained).
    pub fn awaitConfigure(self: *Surface, display: *wl.Display) AwaitError!struct { width: u32, height: u32 } {
        self.pending = .{ .serial = 0, .received = false, .closed = false, .width = 0, .height = 0 };
        self.layer_surface.setListener(*ConfigurePending, configureListener, &self.pending);
        if (display.roundtrip() != .SUCCESS) return error.RoundtripFailed;
        if (self.pending.closed) return error.CompositorRevoked;
        if (!self.pending.received) return error.ConfigureNotReceived;
        // Update stored height for stack spacing if compositor constrained it.
        if (self.pending.height > 0) self.height_px = self.pending.height;
        return .{ .width = self.pending.width, .height = self.pending.height };
    }
};

const ConfigurePending = struct {
    serial: u32,
    received: bool,
    closed: bool,
    width: u32,
    height: u32,
};

fn configureListener(
    ls: *zwlr.LayerSurfaceV1,
    event: zwlr.LayerSurfaceV1.Event,
    data: *ConfigurePending,
) void {
    switch (event) {
        .configure => |configure| {
            data.serial = configure.serial;
            data.received = true;
            data.width = configure.width;
            data.height = configure.height;
            ls.ackConfigure(configure.serial);
        },
        .closed => {
            data.closed = true;
            log.warn("compositor revoked surface", .{});
        },
    }
}
