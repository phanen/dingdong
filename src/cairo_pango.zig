//! Direct C bindings: addTranslateC fails on glib's _Pragma().

const std = @import("std");

pub const cairo_surface_t = opaque {};
pub const cairo_t = opaque {};
pub const PangoLayout = opaque {};
pub const PangoFontDescription = opaque {};

pub const CAIRO_FORMAT_ARGB32: c_int = 0;
pub const PANGO_SCALE: c_int = 1024;
pub const PANGO_WRAP_WORD_CHAR: c_int = 2;

pub extern "c" fn cairo_image_surface_create_for_data(
    data: [*]u8,
    format: c_int,
    width: c_int,
    height: c_int,
    stride: c_int,
) ?*cairo_surface_t;

pub extern "c" fn cairo_image_surface_create(format: c_int, width: c_int, height: c_int) ?*cairo_surface_t;

pub extern "c" fn cairo_surface_destroy(surface: *cairo_surface_t) void;

pub extern "c" fn cairo_create(surface: *cairo_surface_t) ?*cairo_t;
pub extern "c" fn cairo_destroy(cr: *cairo_t) void;
pub extern "c" fn cairo_set_source_rgba(cr: *cairo_t, red: f64, green: f64, blue: f64, alpha: f64) void;
pub extern "c" fn cairo_paint(cr: *cairo_t) void;
pub extern "c" fn cairo_move_to(cr: *cairo_t, x: f64, y: f64) void;
pub extern "c" fn cairo_surface_set_device_scale(surface: *cairo_surface_t, x_scale: f64, y_scale: f64) void;

pub extern "c" fn pango_cairo_create_layout(cr: *cairo_t) ?*PangoLayout;
pub extern "c" fn pango_cairo_show_layout(cr: *cairo_t, layout: *PangoLayout) void;
pub extern "c" fn pango_layout_set_text(layout: *PangoLayout, text: [*:0]const u8, length: c_int) void;
pub extern "c" fn pango_layout_set_font_description(layout: *PangoLayout, desc: *PangoFontDescription) void;
pub extern "c" fn pango_layout_set_width(layout: *PangoLayout, width: c_int) void;
pub extern "c" fn pango_layout_set_wrap(layout: *PangoLayout, mode: c_int) void;
pub extern "c" fn pango_layout_get_pixel_size(layout: *PangoLayout, width: ?*c_int, height: ?*c_int) void;

pub extern "c" fn pango_font_description_from_string(str: [*:0]const u8) ?*PangoFontDescription;
pub extern "c" fn pango_font_description_free(desc: *PangoFontDescription) void;

pub extern "c" fn g_object_unref(obj: ?*anyopaque) void;

pub fn colorByteToNormalized(byte_value: u8) f64 {
    return @as(f64, @floatFromInt(byte_value)) / 255.0;
}

test "colorByteToNormalized: endpoints and midpoint" {
    try std.testing.expectEqual(@as(f64, 0.0), colorByteToNormalized(0));
    try std.testing.expectEqual(@as(f64, 1.0), colorByteToNormalized(255));
    try std.testing.expectApproxEqAbs(@as(f64, 0.5019607843137255), colorByteToNormalized(128), 1e-15);
}

test "colorByteToNormalized: monotonic non-decreasing" {
    var prev: f64 = colorByteToNormalized(0);
    var i: u16 = 1;
    while (i <= 255) : (i += 1) {
        const next: f64 = colorByteToNormalized(@intCast(i));
        try std.testing.expect(next >= prev);
        prev = next;
    }
}
