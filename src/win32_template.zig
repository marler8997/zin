pub const ConfigureOptions = struct {
    ThreadId: type,
    WindowId: type,
};
pub fn configure(comptime options: ConfigureOptions) type {
    return struct {
        pub const win32 = platform.win32;
        pub const panic = platform.panic;
        pub const mainLoop = platform.mainLoop;
        pub const quitMainLoop = platform.quitMainLoop;
        pub const PolygonPoint = platform.PolygonPoint;

        pub fn Callback(window_id: options.WindowId) type {
            return common.Callback(options.ThreadId, window_id.getConfig(), Draw(window_id));
        }

        pub fn Draw(window_id: options.WindowId) type {
            const config = window_id.getConfig();
            return switch (config.win32.render) {
                .gdi => platform.GdiDraw(.{
                    .TextId = config.TextId,
                    .dynamic_background = config.dynamic_background,
                    .background = config.background,
                }),
                .direct2d => platform.D2dDraw(.{
                    .TextId = config.TextId,
                    .dynamic_background = config.dynamic_background,
                    .background = config.background,
                }),
            };
        }

        const window_count = @typeInfo(options.WindowId).@"enum".field_names.len;

        const global = struct {
            var classes: [window_count]?platform.WindowClass = @splat(null);
            var windows: [window_count]?platform.Window = @splat(null);
            /// the app can't create a window it destroyed again
            var windows_destroyed: [window_count]bool = @splat(false);
            var d2d_windows: D2dWindows = .{};
        };

        const threads = Threads(options.ThreadId);
        pub const threadInit = threads.threadInit;
        pub const threadDeinit = threads.threadDeinit;
        pub const enforceThread = threads.enforceThread;
        pub const d2dFactory = threads.d2dFactory;

        fn registerWindowClass(
            comptime window_id: options.WindowId,
            comptime def: common.WindowClassDefinition(Callback(window_id)),
            runtime_config: common.WindowClassRuntimeConfig,
        ) platform.WindowClass {
            var c: win32.WNDCLASSEXW = .{
                .cbSize = @sizeOf(win32.WNDCLASSEXW),
                // TODO: create a option to enable/disable double clicks,
                //       enabling them will change how window events are sent
                // .DBLCLKS = 1
                .style = .{ .VREDRAW = 1, .HREDRAW = 1 },
                .lpfnWndProc = if (runtime_config.win32_wndproc) |proc| proc else makeWndProc(window_id, def),
                .cbClsExtra = 0,
                .cbWndExtra = 0,
                .hInstance = win32.GetModuleHandleW(null),
                .hIcon = runtime_config.win32_icon_large.handle,
                .hIconSm = runtime_config.win32_icon_small.handle,
                .hCursor = win32.LoadCursorW(null, win32.IDC_ARROW),
                .hbrBackground = null,
                .lpszMenuName = null,
                .lpszClassName = def.win32_name,
            };
            const atom = win32.RegisterClassExW(&c);
            if (atom == 0) win32.panicWin32(
                "RegisterClass",
                win32.GetLastError(),
            );
            return .{ .atom = atom };
        }

        /// Each window's `D2dWindow`, void for a gdi window.
        const D2dWindows = blk: {
            @setEvalBranchQuota(100 * window_count);
            var types: [window_count]type = undefined;
            var attrs: [window_count]std.lang.Type.Struct.FieldAttributes = undefined;
            for (&types, &attrs, std.meta.tags(options.WindowId)) |*T, *attr, window_id| switch (window_id.getConfig().win32.render) {
                .gdi => {
                    T.* = void;
                    attr.* = .{ .default_value_ptr = &{} };
                },
                .direct2d => {
                    T.* = platform.D2dWindow(window_id.getConfig().TextId);
                    attr.* = .{ .default_value_ptr = &(platform.D2dWindow(window_id.getConfig().TextId){}) };
                },
            };
            break :blk @Struct(.auto, null, std.meta.fieldNames(options.WindowId), &types, &attrs);
        };

        fn d2dWindow(comptime window_id: options.WindowId) *platform.D2dWindow(window_id.getConfig().TextId) {
            if (window_id.getConfig().win32.render != .direct2d) @compileError(
                "window '" ++ @tagName(window_id) ++ "' doesn't use direct2d",
            );
            return &@field(global.d2d_windows, @tagName(window_id));
        }

        pub fn window(comptime window_id: options.WindowId) type {
            return struct {
                const Self = @This();

                pub fn handle() win32.HWND {
                    return global.windows[@backingInt(window_id)].?.asHwnd();
                }

                pub fn registerClass(
                    comptime def: common.WindowClassDefinition(Callback(window_id)),
                    config: common.WindowClassRuntimeConfig,
                ) void {
                    std.debug.assert(global.classes[@backingInt(window_id)] == null);
                    global.classes[@backingInt(window_id)] = registerWindowClass(window_id, def, config);
                }
                pub fn unregisterClass() void {
                    global.classes[@backingInt(window_id)].?.unregister();
                }
                pub fn create(opt: common.CreateWindowOptions) common.CreateWindowError!void {
                    if (global.windows_destroyed[@backingInt(window_id)])
                        @panic("create called on a window the app destroyed, hide windows to show them again");
                    std.debug.assert(global.windows[@backingInt(window_id)] == null);
                    const hwnd = try platform.createWindow(
                        global.classes[@backingInt(window_id)] orelse common.debugPanicOrUnreachable(
                            "registerClass was not called for window '{s}'",
                            .{@tagName(window_id)},
                        ),
                        &opt,
                    );
                    std.debug.assert(global.windows[@backingInt(window_id)] == platform.windowFromHwnd(hwnd));
                }
                pub fn destroy() void {
                    global.windows[@backingInt(window_id)].?.destroy();
                }
                pub fn getClientSize() common.XY(i32) {
                    const w = global.windows[@backingInt(window_id)] orelse
                        @panic("getClientSize called before the window's .created callback or after it was destroyed");
                    return w.getClientSize();
                }
                pub fn show() void {
                    global.windows[@backingInt(window_id)].?.show();
                }
                pub fn hide() void {
                    global.windows[@backingInt(window_id)].?.hide();
                }
                pub fn foreground() void {
                    global.windows[@backingInt(window_id)].?.foreground();
                }
                pub fn invalidate() void {
                    global.windows[@backingInt(window_id)].?.invalidate();
                }
                pub fn startTimerMillis(id: window_id.getConfig().TimerId(), millis: u32) void {
                    global.windows[@backingInt(window_id)].?.startTimerMillis(
                        common.intFromTimerId(usize, window_id.getConfig().TimerId(), id),
                        millis,
                    );
                }
                pub fn startTimerNanos(id: window_id.getConfig().TimerId(), nanos: u64) void {
                    global.windows[@backingInt(window_id)].?.startTimerNanos(
                        common.intFromTimerId(usize, window_id.getConfig().TimerId(), id),
                        nanos,
                    );
                }
            };
        }

        pub fn makeWndProc(
            window_id: options.WindowId,
            class: common.WindowClassDefinition(Callback(window_id)),
        ) platform.WndProc {
            return (struct {
                pub fn wndProc(
                    hwnd: win32.HWND,
                    msg: u32,
                    wparam: win32.WPARAM,
                    lparam: win32.LPARAM,
                ) callconv(.winapi) win32.LRESULT {
                    // var msg_tail: ?*windowmsg.MessageNode = null;
                    // var msg_node: windowmsg.MessageNode = undefined;
                    // msg_node.init(&msg_tail, hwnd, msg, wparam, lparam);
                    // defer msg_node.deinit();
                    // switch (msg) {
                    //     win32.WM_NCHITTEST,
                    //     win32.WM_SETCURSOR,
                    //     win32.WM_GETICON,
                    //     win32.WM_MOUSEMOVE,
                    //     win32.WM_NCMOUSEMOVE,
                    //     => {},
                    //     else => if (true) std.log.info("{}: {}", .{ getTime(), msg_node.fmtPath() }),
                    // }

                    switch (msg) {
                        win32.WM_CREATE => {
                            std.debug.assert(null == global.windows[@backingInt(window_id)]);
                            global.windows[@backingInt(window_id)] = platform.windowFromHwnd(hwnd);
                            // before any WM_SIZE
                            if (comptime window_id.getConfig().window_size_events) class.callback(.created);
                            return 0;
                        },
                        win32.WM_DESTROY => {
                            switch (window_id.getConfig().win32.render) {
                                .gdi => {},
                                .direct2d => {
                                    const d2d_window = d2dWindow(window_id);
                                    d2d_window.releaseObjects();
                                    for (&d2d_window.stored_texts) |*stored| stored.release();
                                },
                            }
                            std.debug.assert(platform.windowFromHwnd(hwnd) == global.windows[@backingInt(window_id)]);
                            global.windows[@backingInt(window_id)] = null;
                            global.windows_destroyed[@backingInt(window_id)] = true;
                            if (comptime window_id.getConfig().destroyed_events) class.callback(.{ .destroyed = .app });
                            return 0;
                        },
                        win32.WM_DISPLAYCHANGE => {
                            switch (window_id.getConfig().win32.render) {
                                .gdi => {},
                                // a paint is what finds a render target the change lost
                                .direct2d => win32.invalidateHwnd(hwnd),
                            }
                            return if (window_id.getConfig().win32.default_window_proc) |proc|
                                proc(hwnd, msg, wparam, lparam)
                            else
                                win32.DefWindowProcW(hwnd, msg, wparam, lparam);
                        },
                        win32.WM_ERASEBKGND => {
                            // TODO: we might want to call fill rect here in certain circumstances
                            return 0;
                        },
                        win32.WM_CLOSE => {
                            class.callback(.close);
                            return 0;
                        },
                        win32.WM_SETCURSOR => {
                            if (window_id.getConfig().win32.set_cursor_callback) {
                                var result: isize = 0;
                                class.callback(.{
                                    .win32_set_cursor = .{ .result_ref = &result, .wparam = wparam, .lparam = lparam },
                                });
                                if (result != 0) return result;
                            }
                            return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
                        },
                        win32.WM_PAINT => {
                            paint(window_id, class, hwnd);
                            return 0;
                        },
                        win32.WM_SIZE => {
                            if (window_id.getConfig().window_size_events) {
                                const width = win32.loword(lparam);
                                const height = win32.hiword(lparam);
                                const client_size = win32.getClientSize(hwnd);
                                std.debug.assert(width == client_size.cx);
                                std.debug.assert(height == client_size.cy);
                                class.callback(.{ .window_size = .{ .x = width, .y = height } });
                            }
                            return 0;
                        },
                        win32.WM_TIMER => {
                            switch (window_id.getConfig().timers) {
                                .none => {},
                                .one => {
                                    std.debug.assert(wparam == 1);
                                    class.callback(.{ .timer = {} });
                                },
                                .type => |TimerId| class.callback(.{
                                    .timer = common.timerIdFromInt(TimerId, wparam),
                                }),
                            }
                            return 0;
                        },
                        win32.WM_DPICHANGED => {
                            const rect: *const win32.RECT = @ptrFromInt(@as(usize, @bitCast(lparam)));
                            if (0 == win32.SetWindowPos(
                                hwnd,
                                null,
                                rect.left,
                                rect.top,
                                rect.right - rect.left,
                                rect.bottom - rect.top,
                                .{ .NOACTIVATE = 1, .NOZORDER = 1 },
                            )) win32.panicWin32("SetWindowPos", win32.GetLastError());
                            if (comptime window_id.getConfig().dpi_events) {
                                class.callback(.{ .dpi_change = {} });
                            }
                            return 0;
                        },
                        win32.WM_MENUCHAR => {
                            // Return MAKELRESULT(0, MNC_CLOSE) to close menu and prevent beep
                            return 0 | (@as(win32.LRESULT, 1) << 16); // MNC_CLOSE = 1
                        },
                        win32.WM_KEYDOWN, win32.WM_SYSKEYDOWN => {
                            if (comptime window_id.getConfig().key_events) class.callback(.{ .key = platform.keyFromWin32(.down, wparam, lparam) });
                            if (msg == win32.WM_KEYDOWN) return 0;
                            return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
                        },
                        win32.WM_KEYUP, win32.WM_SYSKEYUP => {
                            if (comptime window_id.getConfig().key_events) class.callback(.{ .key = platform.keyFromWin32(.up, wparam, lparam) });
                            if (msg == win32.WM_KEYUP) return 0;
                            return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
                        },
                        win32.WM_MOUSEMOVE => {
                            if (comptime window_id.getConfig().mouse_events) {
                                const pos = win32.pointFromLparam(lparam);
                                class.callback(
                                    .{ .mouse = .{
                                        .position = .{ .x = pos.x, .y = pos.y },
                                        .kind = .move,
                                        .down = platform.mouseDownFromWparam(wparam),
                                    } },
                                );
                            }
                            return 0;
                        },
                        win32.WM_LBUTTONDOWN => {
                            if (comptime window_id.getConfig().mouse_events) {
                                const pos = win32.pointFromLparam(lparam);
                                class.callback(
                                    .{ .mouse = .{
                                        .position = .{ .x = pos.x, .y = pos.y },
                                        .kind = .{ .button = .{ .id = .left, .state = .down } },
                                        .down = platform.mouseDownFromWparam(wparam),
                                    } },
                                );
                            }
                            return 0;
                        },
                        win32.WM_LBUTTONUP => {
                            if (comptime window_id.getConfig().mouse_events) {
                                const pos = win32.pointFromLparam(lparam);
                                class.callback(
                                    .{ .mouse = .{
                                        .position = .{ .x = pos.x, .y = pos.y },
                                        .kind = .{ .button = .{ .id = .left, .state = .up } },
                                        .down = platform.mouseDownFromWparam(wparam),
                                    } },
                                );
                            }
                            return 0;
                        },
                        win32.WM_RBUTTONDOWN => {
                            if (comptime window_id.getConfig().mouse_events) {
                                const pos = win32.pointFromLparam(lparam);
                                class.callback(
                                    .{ .mouse = .{
                                        .position = .{ .x = pos.x, .y = pos.y },
                                        .kind = .{ .button = .{ .id = .right, .state = .down } },
                                        .down = platform.mouseDownFromWparam(wparam),
                                    } },
                                );
                            }
                            return 0;
                        },
                        win32.WM_RBUTTONUP => {
                            if (comptime window_id.getConfig().mouse_events) {
                                const pos = win32.pointFromLparam(lparam);
                                class.callback(
                                    .{ .mouse = .{
                                        .position = .{ .x = pos.x, .y = pos.y },
                                        .kind = .{ .button = .{ .id = .right, .state = .up } },
                                        .down = platform.mouseDownFromWparam(wparam),
                                    } },
                                );
                            }
                            return 0;
                        },
                        win32.WM_MBUTTONDOWN => {
                            if (comptime window_id.getConfig().mouse_events) {
                                const pos = win32.pointFromLparam(lparam);
                                class.callback(
                                    .{ .mouse = .{
                                        .position = .{ .x = pos.x, .y = pos.y },
                                        .kind = .{ .button = .{ .id = .middle, .state = .down } },
                                        .down = platform.mouseDownFromWparam(wparam),
                                    } },
                                );
                            }
                            return 0;
                        },
                        win32.WM_MBUTTONUP => {
                            if (comptime window_id.getConfig().mouse_events) {
                                const pos = win32.pointFromLparam(lparam);
                                class.callback(
                                    .{ .mouse = .{
                                        .position = .{ .x = pos.x, .y = pos.y },
                                        .kind = .{ .button = .{ .id = .middle, .state = .up } },
                                        .down = platform.mouseDownFromWparam(wparam),
                                    } },
                                );
                            }
                            return 0;
                        },
                        win32.WM_MOUSEWHEEL, win32.WM_MOUSEHWHEEL => {
                            if (comptime window_id.getConfig().mouse_events) {
                                // unlike the other mouse messages, this position is in screen coordinates
                                var pos = win32.pointFromLparam(lparam);
                                if (0 == win32.ScreenToClient(hwnd, &pos)) win32.panicWin32("ScreenToClient", win32.GetLastError());
                                const delta: i16 = @bitCast(win32.hiword(wparam));
                                const notches = @as(f32, @floatFromInt(delta)) / 120.0;
                                class.callback(.{ .mouse = .{
                                    .position = .{ .x = pos.x, .y = pos.y },
                                    .kind = .{ .scroll = if (msg == win32.WM_MOUSEWHEEL) .{ .x = 0, .y = notches } else .{ .x = notches, .y = 0 } },
                                    .down = platform.mouseDownFromWparam(wparam),
                                } });
                            }
                            return 0;
                        },
                        else => return if (window_id.getConfig().win32.default_window_proc) |proc|
                            proc(hwnd, msg, wparam, lparam)
                        else
                            win32.DefWindowProcW(hwnd, msg, wparam, lparam),
                    }
                }
            }).wndProc;
        }

        fn paint(
            comptime window_id: options.WindowId,
            class: common.WindowClassDefinition(Callback(window_id)),
            hwnd: win32.HWND,
        ) void {
            const paintdc, const ps = win32.beginPaint(hwnd);
            defer win32.endPaint(hwnd, &ps);
            var text_id_check: common.TextIdCheck(window_id.getConfig().TextId) = .{};

            switch (window_id.getConfig().win32.render) {
                .gdi => |gdi| if (gdi.use_backbuffer) {
                    const size = win32.getClientSize(hwnd);
                    // todo: worth it to cache between frames?
                    const memdc = win32.CreateCompatibleDC(paintdc);
                    defer win32.deleteDc(memdc);
                    // todo: worth it to cache between frames?
                    const bmp = win32.CreateCompatibleBitmap(paintdc, size.cx, size.cy) orelse win32.panicWin32("CreateCompatibleBitmap", win32.GetLastError());
                    defer win32.deleteObject(bmp);
                    const old_bmp = win32.SelectObject(memdc, bmp);
                    defer _ = win32.SelectObject(memdc, old_bmp);

                    if (0 == win32.SetBkMode(memdc, .TRANSPARENT)) win32.panicWin32("SetBkMode", win32.GetLastError());

                    class.callback(
                        .{ .draw = .{
                            .hwnd = hwnd,
                            .hdc = memdc,
                            .text_id_check = &text_id_check,
                            .background = if (comptime window_id.getConfig().dynamic_background) window_id.getConfig().background else {},
                        } },
                    );
                    if (0 == win32.BitBlt(
                        paintdc,
                        0,
                        0,
                        size.cx,
                        size.cy,
                        memdc,
                        0,
                        0,
                        win32.SRCCOPY,
                    )) win32.panicWin32(
                        "BitBlt",
                        win32.GetLastError(),
                    );
                } else {
                    if (0 == win32.SetBkMode(paintdc, .TRANSPARENT)) win32.panicWin32("SetBkMode", win32.GetLastError());
                    class.callback(
                        .{ .draw = .{
                            .hwnd = hwnd,
                            .hdc = paintdc,
                            .text_id_check = &text_id_check,
                            .background = if (comptime window_id.getConfig().dynamic_background) window_id.getConfig().background else {},
                        } },
                    );
                },
                .direct2d => {
                    const size = win32.getClientSize(hwnd);
                    const d2d_window = d2dWindow(window_id);
                    const target = d2d_window.updateTarget(d2dFactory(window_id.getConfig().thread), hwnd, size);
                    target.ID2D1RenderTarget.BeginDraw();
                    class.callback(.{ .draw = .{
                        .hwnd = hwnd,
                        .dpi = win32.dpiFromHwnd(hwnd),
                        .text_id_check = &text_id_check,
                        .d2d_window = d2d_window,
                        .d2d = &target.ID2D1RenderTarget,
                        .client_size = .{ .x = size.cx, .y = size.cy },
                        .background = if (comptime window_id.getConfig().dynamic_background) window_id.getConfig().background else {},
                    } });
                    const hr = target.ID2D1RenderTarget.EndDraw(null, null);
                    if (hr.failed) {
                        @branchHint(.unlikely);
                        if (hr == win32.D2DERR_RECREATE_TARGET) {
                            d2d_window.releaseObjects();
                            // the next paint makes a new target
                            win32.invalidateHwnd(hwnd);
                        } else win32.panicHresult("ID2D1RenderTarget.EndDraw", hr);
                    }
                },
            }
        }
    };
}

/// The state of each thread of ThreadId, shared by every configuration with
/// that ThreadId.
pub fn Threads(comptime ThreadId: type) type {
    common.checkThreadConfigs(ThreadId);
    return struct {
        const thread_count = @typeInfo(ThreadId).@"enum".field_names.len;

        const global = struct {
            var thread_init_checks: [thread_count]common.ThreadInitCheck(ThreadId) = @splat(.{});
            /// The Direct2D factory of each thread with win32_direct2d, set between
            /// that thread's threadInit and threadDeinit.
            var d2d_factories: [d2d_layout.factory_count]*platform.win32.ID2D1Factory = undefined;
        };

        pub fn threadInit(id: ThreadId) ?platform.ThreadInitError {
            const check = &global.thread_init_checks[@backingInt(id)];
            check.onThreadInit(id);
            switch (id) {
                inline else => |comptime_id| if (comptime d2d_layout.factory_index[@backingInt(comptime_id)]) |index| {
                    const hr = platform.win32.D2D1CreateFactory(
                        .SINGLE_THREADED,
                        platform.win32.IID_ID2D1Factory,
                        null,
                        @ptrCast(&global.d2d_factories[index]),
                    );
                    if (hr.failed) {
                        check.onThreadDeinit(id);
                        return .{ .d2d_create_factory = hr };
                    }
                },
            }
            return null;
        }

        pub fn threadDeinit(id: ThreadId) void {
            enforceThread(id);
            switch (id) {
                inline else => |comptime_id| if (comptime d2d_layout.factory_index[@backingInt(comptime_id)]) |index| {
                    _ = global.d2d_factories[index].IUnknown.Release();
                    global.d2d_factories[index] = undefined;
                },
            }
            global.thread_init_checks[@backingInt(id)].onThreadDeinit(id);
        }

        /// Panics with runtime safety unless called on the thread that called
        /// threadInit with `id`.
        pub fn enforceThread(id: ThreadId) void {
            global.thread_init_checks[@backingInt(id)].enforce(id);
        }

        /// Where each thread with win32_direct2d keeps its Direct2D factory in
        /// `global.d2d_factories`.
        const D2dLayout = struct {
            factory_count: usize,
            /// A thread's index in `global.d2d_factories`, null without
            /// win32_direct2d.
            factory_index: [thread_count]?usize,
        };

        const d2d_layout: D2dLayout = blk: {
            @setEvalBranchQuota(1000 + 20 * thread_count);
            var layout: D2dLayout = .{
                .factory_count = 0,
                .factory_index = @splat(null),
            };
            for (std.enums.values(ThreadId), &layout.factory_index) |id, *index| {
                if (!id.getConfig().win32_direct2d) continue;
                index.* = layout.factory_count;
                layout.factory_count += 1;
            }
            break :blk layout;
        };

        /// The factory of the render target of every direct2d window on thread `id`,
        /// in every configuration with this ThreadId. Geometries and stroke styles
        /// drawn on those targets must come from it. It is single threaded, so it and
        /// everything made from it stay on that thread.
        pub fn d2dFactory(comptime id: ThreadId) *platform.win32.ID2D1Factory {
            const index = comptime d2d_layout.factory_index[@backingInt(id)] orelse @compileError(
                "thread '" ++ @tagName(id) ++ "' has no Direct2D factory, its getConfig() doesn't set win32_direct2d",
            );
            enforceThread(id);
            return global.d2d_factories[index];
        }
    };
}

const std = @import("std");
const common = @import("common.zig");
const platform = @import("win32.zig");
