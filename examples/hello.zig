const builtin = @import("builtin");
const std = @import("std");
const build_options = @import("build_options");
const zin = @import("zin_template").configure(.{
    .ThreadId = ThreadId,
    .WindowId = WindowId,
    // An optional callback if an x11 unhandled reply comes in.  Allows apps to
    // send their own X11 requests outside of what Zin supports.
    .x11_on_unhandled_reply = x11UnhandledReply,
});
const win32 = zin.platform.win32;

const ThreadId = enum {
    main,
    pub fn getConfig(self: ThreadId) zin.ThreadConfig {
        return switch (self) {
            .main => .{ .win32_direct2d = build_options.win32_direct2d },
        };
    }
};

const WindowId = enum {
    main,
    testWin32,
    extra,
    pub fn getConfig(self: WindowId) zin.WindowConfigData {
        return switch (self) {
            .main => .{
                .thread = .main,
                .window_size_events = true,
                .key_events = true,
                .mouse_events = true,
                .dpi_events = true,
                .destroyed_events = false,
                .TextId = enum { press_n, mouse_buttons, scroll, weeee, mouse },
                .timers = .one,
                .background = .{ .r = 49, .g = 49, .b = 49 },
                .dynamic_background = false,
                .win32 = .{ .render = if (build_options.win32_direct2d) .{ .direct2d = .{} } else .{ .gdi = .{} } },
                .x11 = .{},
            },
            .testWin32 => .{
                .thread = .main,
                .window_size_events = true,
                .key_events = false,
                .mouse_events = false,
                .dpi_events = false,
                .destroyed_events = false,
                .TextId = enum { title },
                .timers = .none,
                .background = .{ .r = 49, .g = 49, .b = 49 },
                .dynamic_background = false,
                .win32 = .{ .render = if (build_options.win32_direct2d) .{ .direct2d = .{} } else .{ .gdi = .{} } },
                .x11 = .{},
            },
            .extra => .{
                .thread = .main,
                .window_size_events = true,
                .key_events = false,
                .mouse_events = false,
                .dpi_events = false,
                .destroyed_events = true,
                .TextId = enum { title },
                .timers = .none,
                .background = .{ .r = 255, .g = 0, .b = 0 },
                .dynamic_background = true,
                .win32 = .{ .render = if (build_options.win32_direct2d) .{ .direct2d = .{} } else .{ .gdi = .{ .use_backbuffer = false } } },
                .x11 = .{},
            },
        };
    }
};

pub const panic = zin.panic(.{ .title = "Hello Panic!" });

const global = struct {
    var last_animation: ?std.Io.Timestamp = null;
    var text_position: f32 = 0;
    var mouse_position: ?zin.XY(i32) = null;
    var mouse_down: zin.MouseButtonsDown = .{
        .left = false,
        .right = false,
        .middle = false,
    };
    /// How far the mouse wheel has turned in all.
    var scroll: zin.XY(f32) = .{ .x = 0, .y = 0 };
    var test_win32_created: bool = false;
    var extra: enum { can_be_created, created, destroyed } = .can_be_created;
};

const test_win32_class: zin.WindowClassDefinition(.testWin32) = .{
    .callback = testWin32Callback,
    .win32_name = zin.L("TestWin32Window"),
    .macos_view = "TestWin32View",
};

pub fn main(init: std.process.Init.Minimal) !void {
    // enforces the exe has a dpi-aware manifest in win32 debug builds.
    // feel free to remove this check once a win32 debug build passes it.
    zin.enforceDpiAwareWin32Debug();
    try zin.NSApplicationLoad(); // one-time macos initialization

    // one-time thread initialization on the thread servicing the UI
    if (zin.threadInit(.main)) |err| std.debug.panic("{f}", .{err});
    defer zin.threadDeinit(.main);

    var conn_write_buffer: [zin.default_conn_write_size]u8 = undefined;
    var conn_read_buffer: [zin.default_conn_read_size]u8 = undefined;

    {
        var err: zin.X11ConnectError = undefined;
        zin.x11Connect(
            .main,
            std.Io.Threaded.global_single_threaded.io(),
            init.environ,
            &conn_write_buffer,
            &conn_read_buffer,
            &err,
            .{ .on_visual = switch (zin.platform_kind) {
                .x11 => x11Visual,
                .win32, .macos => {},
            } },
        ) catch std.debug.panic("X11 connect failed: {f}", .{err});
    }
    defer zin.x11Disconnect(.main);

    const icons = getIcons(96, 96);

    zin.window(.main).registerClass(.{
        .callback = callback,
        .win32_name = zin.L("HelloMainWindow"),
        .macos_view = "HelloView",
    }, .{
        .win32_icon_large = icons.large,
        .win32_icon_small = icons.small,
    });
    defer zin.window(.main).unregisterClass();
    zin.window(.testWin32).registerClass(test_win32_class, .{
        .win32_icon_large = icons.large,
        .win32_icon_small = icons.small,
        .win32_wndproc = switch (zin.platform_kind) {
            .win32 => &testWin32Wndproc,
            .x11, .macos => {},
        },
    });
    defer zin.window(.testWin32).unregisterClass();
    zin.window(.extra).registerClass(.{
        .callback = extraCallback,
        .win32_name = zin.L("HelloExtraWindow"),
        .macos_view = "HelloExtraView",
    }, .win32_no_icons);
    defer zin.window(.extra).unregisterClass();

    try zin.window(.main).create(.{
        .title = "Hello Example",
        .size = .{ .client_points = .{ .x = 300, .y = 200 } },
        .pos = null,
    });
    defer zin.window(.main).destroy();
    zin.window(.main).show();
    zin.window(.main).startTimerMillis({}, 14);

    try zin.window(.testWin32).create(.{
        .title = "Test Win32",
        .size = .{ .client_points = .{ .x = 300, .y = 200 } },
        .pos = null,
    });
    global.test_win32_created = true;
    defer if (global.test_win32_created) zin.window(.testWin32).destroy();
    zin.window(.testWin32).show();
    defer if (global.extra == .created) zin.window(.extra).destroy();

    try zin.mainLoop();
}

fn callback(cb: zin.Callback(.main)) void {
    switch (cb) {
        .close => zin.quitMainLoop(),
        .created, .window_size => {},
        .draw => |d| {
            {
                const now: std.Io.Timestamp = .now(std.Io.Threaded.global_single_threaded.io(), .awake);
                const elapsed_ns = if (global.last_animation) |l| l.durationTo(now).toNanoseconds() else 0;
                global.last_animation = now;

                const speed: f32 = 0.0000000001;
                global.text_position = @mod(global.text_position + speed * @as(f32, @floatFromInt(elapsed_ns)), 1.0);
            }

            const size = zin.window(.main).getClientSize();
            d.clear();
            const animate: zin.XY(i32) = .{
                .x = @intFromFloat(@round(@as(f32, @floatFromInt(size.x)) * global.text_position)),
                .y = @intFromFloat(@round(@as(f32, @floatFromInt(size.y)) * global.text_position)),
            };
            const dpi_scale = d.getDpiScale();

            // currenly only supported on windows
            if (zin.platform_kind == .win32 or zin.platform_kind == .x11) {
                // the mouse wheel moves the pentagon, 10 points a notch, and it
                // wraps around to the other side of the window
                const center: zin.XY(i32) = .{
                    .x = zin.scale(i32, 200, dpi_scale.x),
                    .y = zin.scale(i32, 157, dpi_scale.y),
                };
                const x = @mod(center.x + zin.scale(i32, @intFromFloat(@round(10 * global.scroll.x)), dpi_scale.x), @max(size.x, 1)) - center.x;
                const y = @mod(center.y + zin.scale(i32, @intFromFloat(@round(-10 * global.scroll.y)), dpi_scale.y), @max(size.y, 1)) - center.y;
                var pentagon = [5]zin.PolygonPoint{
                    .xy(x + zin.scale(i32, 200, dpi_scale.x), y + zin.scale(i32, 127, dpi_scale.y)), // top
                    .xy(x + zin.scale(i32, 232, dpi_scale.x), y + zin.scale(i32, 150, dpi_scale.y)), // top right
                    .xy(x + zin.scale(i32, 220, dpi_scale.x), y + zin.scale(i32, 187, dpi_scale.y)), // bottom right
                    .xy(x + zin.scale(i32, 180, dpi_scale.x), y + zin.scale(i32, 187, dpi_scale.y)), // bottom left
                    .xy(x + zin.scale(i32, 168, dpi_scale.x), y + zin.scale(i32, 150, dpi_scale.y)), // top left
                };
                d.polygon(&pentagon, .blue);
            }

            const rect_size = zin.scale(i32, 10, dpi_scale.x);
            d.rect(.ltwh(animate.x, size.y - animate.y, rect_size, rect_size), .red);
            const margin_left = zin.scale(i32, 10, dpi_scale.x);
            const top = zin.scale(i32, 50, dpi_scale.y);
            d.text(.press_n, "Press 'n' to open the extra window.", margin_left, top, .white);
            {
                var str_buf: [100]u8 = undefined;
                const str = std.fmt.bufPrint(&str_buf, "Mouse left:{s} right:{s} middle:{s}", .{
                    if (global.mouse_down.left) "1" else "0",
                    if (global.mouse_down.right) "1" else "0",
                    if (global.mouse_down.middle) "1" else "0",
                }) catch unreachable;
                d.text(.mouse_buttons, str, margin_left, top + zin.scale(i32, 20, dpi_scale.y), .white);
            }
            {
                var str_buf: [100]u8 = undefined;
                const str = std.fmt.bufPrint(&str_buf, "Scroll x:{d:.1} y:{d:.1}", .{ global.scroll.x, global.scroll.y }) catch unreachable;
                d.text(.scroll, str, margin_left, top + zin.scale(i32, 40, dpi_scale.y), .white);
            }
            d.text(.weeee, "Weeee!!!", animate.x, animate.y, .white);
            if (global.mouse_position) |p| {
                d.text(.mouse, "Mouse", p.x, p.y, .white);
            }
        },
        .timer => zin.window(.main).invalidate(),
        .key => |key| {
            var keyboard_state: zin.UnicodeKeyboardState = .init();
            const utf8 = key.utf8(keyboard_state.ref());
            if (null != std.mem.findScalar(u8, utf8.slice(), 'n')) {
                switch (global.extra) {
                    .can_be_created => {
                        zin.window(.extra).create(.{
                            .title = "Extra Window!",
                            .size = .{ .window_points = .{ .x = 200, .y = 150 } },
                            .pos = null,
                        }) catch |e| std.debug.panic("createWindow failed with {s}", .{@errorName(e)});
                        global.extra = .created;
                    },
                    .created => {},
                    .destroyed => unreachable,
                }
                // TODO: place the new window on top of the current
                //       one but don't have it take the input focus
                zin.window(.extra).show();
                zin.window(.main).foreground();
            }
        },
        .mouse => |mouse| {
            switch (mouse.kind) {
                .move, .button => {},
                .scroll => |scroll| {
                    global.scroll.x += scroll.x;
                    global.scroll.y += scroll.y;
                },
            }
            global.mouse_position = mouse.position;
            global.mouse_down = mouse.down;
            zin.window(.main).invalidate();
        },
        .dpi_change => {
            std.log.info("DPI change", .{});
            zin.window(.main).invalidate();
        },
    }
}

fn testWin32Wndproc(
    hwnd: zin.HWND,
    msg: u32,
    wparam: zin.WPARAM,
    lparam: zin.LPARAM,
) callconv(.winapi) zin.LRESULT {
    std.log.info("TestWin32: msg={} wparam={} lparam={}", .{ msg, lparam, wparam });
    return zin.platform.makeWndProc(.testWin32, test_win32_class)(
        hwnd,
        msg,
        wparam,
        lparam,
    );
}

fn testWin32Callback(cb: zin.Callback(.testWin32)) void {
    switch (cb) {
        .close => {
            zin.window(.testWin32).destroy();
            global.test_win32_created = false;
        },
        .created, .window_size => {},
        .draw => |d| {
            d.clear();
            d.text(.title, "Test Win32 Window", 10, 10, .red);
        },
    }
}

fn extraCallback(cb: zin.Callback(.extra)) void {
    switch (cb) {
        .close => zin.window(.extra).hide(),
        .destroyed => |reason| global.extra = switch (reason) {
            .app => .destroyed,
            .external => .can_be_created,
        },
        .created, .window_size => {},
        .draw => |d| {
            //d.clear(.full_red);
            d.clear();
            //var buf: [100]u8 = undefined;
            //zin.text(@import("std").fmt.bufPrint(&buf, "ExtraWindow {}", .{i}), 10, 10);
            d.text(.title, "Extra", 10, 10, .white);
        },
    }
}

fn x11Visual(screen_index: u8, depth: u8, visual_index: u16, visual: *const zin.X11VisualType) void {
    std.log.info(
        "X11 Visual screen[{}] depth {} visual[{}] id={} class={f} bits-per-ch={} map_cnt={} red=0x{x} grn=0x{x} blu=0x{x}",
        .{
            screen_index,
            depth,
            visual_index,
            @backingInt(visual.id),
            zin.fmtEnum(visual.class),
            visual.bits_per_rgb_value,
            visual.colormap_entries,
            visual.red_mask,
            visual.green_mask,
            visual.blue_mask,
        },
    );
}
fn x11UnhandledReply(flex: u8, seq: u16, words: u32) error{ ReadFailed, EndOfStream, Protocol }!void {
    std.log.err("not handling x11 reply (flex={}, seq={}, {} words)", .{ flex, seq, words });
}

const Icons = struct {
    small: zin.MaybeWin32Icon,
    large: zin.MaybeWin32Icon,
};
fn getIcons(dpi_x: u32, dpi_y: u32) Icons {
    if (builtin.os.tag == .windows) {
        const small_x = win32.GetSystemMetricsForDpi(win32.SM_CXSMICON, dpi_x);
        const small_y = win32.GetSystemMetricsForDpi(win32.SM_CYSMICON, dpi_y);
        const large_x = win32.GetSystemMetricsForDpi(win32.SM_CXICON, dpi_x);
        const large_y = win32.GetSystemMetricsForDpi(win32.SM_CYICON, dpi_y);
        std.log.info("icons small={}x{} large={}x{} at dpi {}x{}", .{
            small_x, small_y,
            large_x, large_y,
            dpi_x,   dpi_y,
        });
        const small = win32.LoadImageW(
            win32.GetModuleHandleW(null),
            @ptrFromInt(1), // resource id
            .ICON,
            small_x,
            small_y,
            win32.LR_SHARED,
        );
        if (small == null)
            std.debug.panic("LoadImage for small icon failed, error={f}", .{win32.GetLastError()});
        const large = win32.LoadImageW(
            win32.GetModuleHandleW(null),
            @ptrFromInt(1), // resource id
            .ICON,
            large_x,
            large_y,
            win32.LR_SHARED,
        );
        if (large == null)
            std.debug.panic("LoadImage for large icon failed, error={f}", .{win32.GetLastError()});
        return .{
            .small = .init(@ptrCast(small)),
            .large = .init(@ptrCast(large)),
        };
    }
    return .{ .small = .none, .large = .none };
}
