const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // zig-wayland: build its scanner.zig into an executable, run it on
    // our XMLs, and feed the resulting wayland.zig as our wayland module.
    const wayland_pkg = b.dependency("wayland", .{});
    const pkg_config_exe_path = b.graph.environ_map.get("PKG_CONFIG") orelse "pkg-config";

    const wayland_xml: std.Build.LazyPath = .{
        .cwd_relative = b.pathJoin(&.{
            std.mem.trim(
                u8,
                b.run(&.{ pkg_config_exe_path, "--variable=pkgdatadir", "wayland-scanner" }),
                &std.ascii.whitespace,
            ),
            "wayland.xml",
        }),
    };

    const scanner_exe = b.addExecutable(.{
        .name = "zig-wayland-scanner",
        .root_module = b.createModule(.{
            .root_source_file = wayland_pkg.path("src/scanner.zig"),
            .target = b.graph.host,
        }),
    });
    const scanner_run = b.addRunArtifact(scanner_exe);
    scanner_run.addArg("-o");
    const wayland_module_path = scanner_run.addOutputFileArg("wayland.zig");
    scanner_run.addArg("-i");
    scanner_run.addFileArg(wayland_xml);
    scanner_run.addArg("-i");
    scanner_run.addFileArg(.{ .cwd_relative = b.pathJoin(&.{
        std.mem.trim(
            u8,
            b.run(&.{ pkg_config_exe_path, "--variable=pkgdatadir", "wayland-protocols" }),
            &std.ascii.whitespace,
        ),
        "stable/xdg-shell/xdg-shell.xml",
    }) });
    scanner_run.addArg("-i");
    scanner_run.addFileArg(b.path("scripts/wlr-layer-shell-unstable-v1.xml"));
    scanner_run.addArgs(&.{ "-g", "wl_compositor", "4" });
    scanner_run.addArgs(&.{ "-g", "wl_shm", "1" });
    scanner_run.addArgs(&.{ "-g", "wl_seat", "7" });
    scanner_run.addArgs(&.{ "-g", "wl_output", "4" });
    scanner_run.addArgs(&.{ "-g", "xdg_wm_base", "3" });
    scanner_run.addArgs(&.{ "-g", "zwlr_layer_shell_v1", "4" });

    const wayland_module = b.createModule(.{
        .root_source_file = wayland_module_path,
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    wayland_module.linkSystemLibrary("wayland-client", .{});

    // build_options is the only path for build-time configuration into
    // src/. The Zon type mirrors the manifest shape so a rename of
    // .name is caught at parse time, not silently at runtime.
    const build_options = b.addOptions();
    const zon_raw = b.build_root.handle.readFileAlloc(
        b.graph.io,
        "build.zig.zon",
        b.allocator,
        .limited(65536),
    ) catch @panic("failed to read build.zig.zon");

    // fromSliceAlloc needs [:0]const u8; grow by one byte and add
    // the sentinel ourselves rather than thread a fixed buffer.
    const zon_buf = b.allocator.realloc(zon_raw, zon_raw.len + 1) catch
        @panic("OOM growing build.zig.zon buffer");
    errdefer b.allocator.free(zon_buf);
    zon_buf[zon_raw.len] = 0;
    const zon_src: [:0]const u8 = zon_buf[0..zon_raw.len :0];

    const Zon = struct {
        name: enum { dingdong },
        fingerprint: u64,
        version: []const u8,
        dependencies: struct {
            wayland: struct { url: []const u8, hash: []const u8 },
        },
        paths: []const []const u8,
    };
    const zon = std.zon.parse.fromSliceAlloc(
        Zon,
        b.allocator,
        zon_src,
        null,
        .{},
    ) catch @panic("failed to parse build.zig.zon");

    // addOption copies the bytes into its own storage; include the null
    // terminator so dbus_server.zig can safely cast to [:0]const u8.
    const version_with_nul = b.allocator.alloc(u8, zon.version.len + 1) catch
        @panic("OOM growing version buffer");
    @memcpy(version_with_nul[0..zon.version.len], zon.version);
    version_with_nul[zon.version.len] = 0;
    build_options.addOption([]const u8, "version", version_with_nul);

    const exe_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "wayland", .module = wayland_module },
        },
    });
    exe_module.linkSystemLibrary("wayland-client", .{});
    exe_module.linkSystemLibrary("cairo", .{});
    exe_module.linkSystemLibrary("pango-1.0", .{});
    exe_module.linkSystemLibrary("pangocairo-1.0", .{});
    exe_module.linkSystemLibrary("fontconfig", .{});
    exe_module.linkSystemLibrary("freetype2", .{});
    exe_module.linkSystemLibrary("glib-2.0", .{});
    exe_module.linkSystemLibrary("gobject-2.0", .{});
    exe_module.linkSystemLibrary("gio-2.0", .{});

    exe_module.addImport("build_options", build_options.createModule());

    const exe = b.addExecutable(.{
        .name = "dingdong",
        .root_module = exe_module,
    });
    b.installArtifact(exe);

    // dingdongctl: Zig CLI companion, replaces the shell script.
    const ctl_exe = b.addExecutable(.{
        .name = "dingdongctl",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/ctl.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    ctl_exe.root_module.linkSystemLibrary("gio-2.0", .{});
    ctl_exe.root_module.linkSystemLibrary("gobject-2.0", .{});
    ctl_exe.root_module.linkSystemLibrary("glib-2.0", .{});
    b.installArtifact(ctl_exe);

    // share/systemd/user/ is the XDG path `systemctl --user` already loads.
    const service_tpl = @embedFile("scripts/dingdong.systemd.service.in");
    const service_rendered = std.mem.replaceOwned(
        u8,
        b.allocator,
        service_tpl,
        "@bindir@",
        b.exe_dir,
    ) catch @panic("OOM rendering dingdong.service");
    const service_write = b.addWriteFiles();
    const service_lazy = service_write.add("dingdong.service", service_rendered);
    b.getInstallStep().dependOn(
        &b.addInstallFileWithDir(
            service_lazy,
            .{ .custom = "share/systemd/user" },
            "dingdong.service",
        ).step,
    );

    // D-Bus activation: auto-start on notify-send.
    const dbus_tpl = @embedFile("scripts/dingdong.dbus.service");
    const dbus_rendered = std.mem.replaceOwned(
        u8,
        b.allocator,
        dbus_tpl,
        "@bindir@",
        b.exe_dir,
    ) catch @panic("OOM rendering dingdong D-Bus service");
    const dbus_write = b.addWriteFiles();
    const dbus_lazy = dbus_write.add("dingdong.service", dbus_rendered);
    b.getInstallStep().dependOn(
        &b.addInstallFileWithDir(
            dbus_lazy,
            .{ .custom = "share/dbus-1/services" },
            "org.freedesktop.Notifications.service",
        ).step,
    );

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    const run_step = b.step("run", "Run the daemon");
    run_step.dependOn(&run_cmd.step);

    const test_step = b.step("test", "Run unit tests");
    const tests = b.addTest(.{ .root_module = exe_module });
    const run_tests = b.addRunArtifact(tests);
    test_step.dependOn(&run_tests.step);

    // `zig build check` runs fmt --check on src/ and the unit tests;
    // both must pass. Folding fmt into check (vs fmt-only) makes a
    // one-letter style drift fail CI on every run instead of piling up.
    const check_step = b.step("check", "Run zig fmt --check + tests");
    const fmt_check = b.addFmt(.{ .paths = &.{"src"}, .check = true });
    check_step.dependOn(&fmt_check.step);
    check_step.dependOn(test_step);
}
