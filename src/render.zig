const std = @import("std");
const wayland = @import("wayland");
const wl = wayland.client.wl;
const cp = @import("cairo_pango.zig");
const assert = std.debug.assert;

const argb_bytes_per_pixel: u32 = 4;

const memfd_name: [:0]const u8 = "dingdong-shm";
const font_spec: [:0]const u8 = "Sans 12";
pub const text_inset_px: i32 = 8;

/// CAIRO_FORMAT_ARGB32 is native-endian (0xAARRGGBB).
/// Little-endian byte order is BGRA, matching wl_shm_format.argb8888.
pub const Color = struct {
    r: u8,
    g: u8,
    b: u8,
    a: u8 = 255,
};

pub const Image = struct {
    cairo_surface: *cp.cairo_surface_t,
    cairo: *cp.cairo_t,
    layout: *cp.PangoLayout,
    font_desc: *cp.PangoFontDescription,
    pool: *wl.ShmPool,
    buffer: *wl.Buffer,
    mm: std.Io.File.MemoryMap,
    width: u32, // logical width
    height: u32, // logical height
    scale: u32,

    pub const InitError = std.posix.MemFdCreateError ||
        std.Io.File.MemoryMap.CreateError ||
        error{
            FtruncateFailed,
            CairoFailed,
            PangoFailed,
            RoundtripFailed,
            OutOfMemory,
        };

    // HiDPI: cairo device_scale maps logical drawing to (width*scale)
    // physical px, matching what layer_surface.setSize expects.
    pub fn init(
        out: *Image,
        io: std.Io,
        shm: *wl.Shm,
        width: u32,
        height: u32,
        scale: u32,
    ) InitError!void {
        assert(width > 0);
        assert(height > 0);
        assert(scale >= 1);

        const physical_width: u32 = width * scale;
        const physical_height: u32 = height * scale;
        assert(physical_width <= std.math.maxInt(c_int) / argb_bytes_per_pixel);
        const stride_bytes: u32 = physical_width * argb_bytes_per_pixel;
        const byte_count: u64 = @as(u64, stride_bytes) * @as(u64, physical_height);
        assert(byte_count <= std.math.maxInt(c_int));

        const fd = try std.posix.memfd_create(memfd_name, 0);
        defer _ = std.os.linux.close(fd);

        const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
        file.setLength(io, @intCast(byte_count)) catch return error.FtruncateFailed;

        var mm = try std.Io.File.MemoryMap.create(io, file, .{
            .len = @intCast(byte_count),
            .protection = .{ .read = true, .write = true },
        });
        errdefer mm.destroy(io);

        const pool = try shm.createPool(fd, @intCast(byte_count));
        errdefer pool.destroy();

        const buffer = try pool.createBuffer(
            0,
            @intCast(physical_width),
            @intCast(physical_height),
            @intCast(stride_bytes),
            .argb8888,
        );
        errdefer buffer.destroy();

        const cairo_surface = cp.cairo_image_surface_create_for_data(
            @ptrCast(mm.memory.ptr),
            cp.CAIRO_FORMAT_ARGB32,
            @intCast(physical_width),
            @intCast(physical_height),
            @intCast(stride_bytes),
        ) orelse return error.CairoFailed;
        errdefer cp.cairo_surface_destroy(cairo_surface);

        const cairo_ctx = cp.cairo_create(cairo_surface) orelse return error.CairoFailed;
        errdefer cp.cairo_destroy(cairo_ctx);

        const layout = cp.pango_cairo_create_layout(cairo_ctx) orelse return error.PangoFailed;
        errdefer cp.g_object_unref(layout);

        const font_desc = cp.pango_font_description_from_string(font_spec) orelse
            return error.PangoFailed;
        errdefer cp.pango_font_description_free(font_desc);

        cp.pango_layout_set_wrap(layout, cp.PANGO_WRAP_WORD_CHAR);

        const scale_f: f64 = @floatFromInt(scale);
        cp.cairo_surface_set_device_scale(cairo_surface, scale_f, scale_f);

        out.* = .{
            .cairo_surface = cairo_surface,
            .cairo = cairo_ctx,
            .layout = layout,
            .font_desc = font_desc,
            .pool = pool,
            .buffer = buffer,
            .mm = mm,
            .width = width,
            .height = height,
            .scale = scale,
        };
    }

    // Destroy cairo before surface: it may flush pending draws to mapped region.
    pub fn deinit(self: *Image, io: std.Io) void {
        cp.g_object_unref(self.layout);
        cp.pango_font_description_free(self.font_desc);
        cp.cairo_destroy(self.cairo);
        cp.cairo_surface_destroy(self.cairo_surface);
        self.buffer.destroy();
        self.pool.destroy();
        self.mm.destroy(io);
    }

    pub fn attachTo(self: *Image, surface: *wl.Surface) void {
        surface.attach(self.buffer, 0, 0);
        surface.damageBuffer(0, 0, @intCast(self.width * self.scale), @intCast(self.height * self.scale));
        surface.commit();
    }

    pub fn paintBackground(self: *Image, background: Color) void {
        cp.cairo_set_source_rgba(
            self.cairo,
            cp.colorByteToNormalized(background.r),
            cp.colorByteToNormalized(background.g),
            cp.colorByteToNormalized(background.b),
            cp.colorByteToNormalized(background.a),
        );
        cp.cairo_paint(self.cairo);
    }

    pub fn paintTextLine(self: *Image, text: [:0]const u8, foreground: Color, y_offset_px: i32) void {
        if (text.len == 0) return;
        assert(y_offset_px >= 0);

        cp.pango_layout_set_font_description(self.layout, self.font_desc);
        cp.pango_layout_set_text(self.layout, text, @intCast(text.len));

        // Use logical width for Pango layout width.  PANGO_UNITS are
        // 1/1024 of a cairo user-space unit (logical pixel), so the
        // device scale is already handled by cairo at render time.
        const text_width: i32 = @as(i32, @intCast(self.width)) - text_inset_px * 2;
        cp.pango_layout_set_width(self.layout, text_width * cp.PANGO_SCALE);

        cp.cairo_set_source_rgba(
            self.cairo,
            cp.colorByteToNormalized(foreground.r),
            cp.colorByteToNormalized(foreground.g),
            cp.colorByteToNormalized(foreground.b),
            cp.colorByteToNormalized(foreground.a),
        );
        cp.cairo_move_to(self.cairo, @floatFromInt(text_inset_px), @floatFromInt(text_inset_px + y_offset_px));
        cp.pango_cairo_show_layout(self.cairo, self.layout);
    }

    /// Returns the pixel height of whatever text is currently set on the
    /// layout.  Call after paintTextLine to get the rendered height.
    pub fn lastTextHeight(self: *Image) u32 {
        var h: c_int = 0;
        cp.pango_layout_get_pixel_size(self.layout, null, &h);
        return @intCast(@max(h, 0));
    }
};

// Measure the pixel height of body text when laid out at the given width.
// Creates a throwaway cairo + pango context so the caller can size the
// surface before allocating the real shared-memory buffer.
pub fn measureBodyHeight(text: [:0]const u8, width_px: u32) !u32 {
    if (text.len == 0) return 0;

    const temp_surface = cp.cairo_image_surface_create(cp.CAIRO_FORMAT_ARGB32, 1, 1) orelse
        return error.CairoFailed;
    defer cp.cairo_surface_destroy(temp_surface);

    const cairo_ctx = cp.cairo_create(temp_surface) orelse return error.CairoFailed;
    defer cp.cairo_destroy(cairo_ctx);

    const layout = cp.pango_cairo_create_layout(cairo_ctx) orelse return error.PangoFailed;
    defer cp.g_object_unref(layout);

    const font_desc = cp.pango_font_description_from_string(font_spec) orelse
        return error.PangoFailed;
    defer cp.pango_font_description_free(font_desc);

    cp.pango_layout_set_font_description(layout, font_desc);
    cp.pango_layout_set_wrap(layout, cp.PANGO_WRAP_WORD_CHAR);
    cp.pango_layout_set_text(layout, text, @intCast(text.len));

    const text_width: i32 = @as(i32, @intCast(width_px)) - text_inset_px * 2;
    cp.pango_layout_set_width(layout, text_width * cp.PANGO_SCALE);

    var height: c_int = 0;
    cp.pango_layout_get_pixel_size(layout, null, &height);
    return @intCast(@max(height, 0));
}
