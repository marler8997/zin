const builtin = @import("builtin");
const std = @import("std");
const common = @import("common.zig");
pub const win32 = @import("win32").everything;
const windowmsg = @import("windowmsg.zig");

threadlocal var thread_is_panicing = false;
pub fn panic(panic_opt: common.PanicOptions) type {
    return std.debug.FullPanic(struct {
        pub fn panic(
            msg: []const u8,
            ret_addr: ?usize,
        ) noreturn {
            if (!thread_is_panicing) {
                thread_is_panicing = true;
                var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                const oom_msg = "allocate error message failed";
                const msg_z: [:0]const u8 = std.fmt.allocPrintSentinel(
                    arena.allocator(),
                    "{s}",
                    .{msg},
                    0,
                ) catch oom_msg;
                _ = @import("win32").everything.MessageBoxA(null, msg_z, panic_opt.title, panic_opt.win32_style);
            }
            std.debug.defaultPanic(msg, ret_addr);
        }
    }.panic);
}

pub fn enforceDpiAwareDebug() void {
    if (builtin.mode == .debug) {
        var awareness: win32.PROCESS_DPI_AWARENESS = undefined;
        {
            const hr = win32.GetProcessDpiAwareness(null, &awareness);
            if (hr.failed) std.debug.panic(
                "GetProcessDpiAwareness failed, hresult={f}",
                .{hr},
            );
        }
        switch (awareness) {
            .DPI_UNAWARE, .SYSTEM_DPI_AWARE => std.debug.panic(
                "zin requires per-monitor DPI awareness but the process is {t}, " ++
                    "make sure you set win32_manifest in your exe and that it contains " ++
                    "PerMonitorV2, see res/win32dpiaware.manifest",
                .{awareness},
            ),
            .PER_MONITOR_DPI_AWARE => {},
        }
    }
}

pub const ThreadInitError = union(enum) {
    d2d_create_factory: win32.HRESULT,

    pub fn format(err: ThreadInitError, writer: *std.Io.Writer) error{WriteFailed}!void {
        switch (err) {
            .d2d_create_factory => |hr| try writer.print("D2D1CreateFactory failed, hresult={f}", .{hr}),
        }
    }
};

pub const min_timer_id_int = 1;

pub const WindowConfig = struct {
    render: union(enum) {
        gdi: struct {
            use_backbuffer: bool = true,
        },
        direct2d: struct {},
    } = .{ .gdi = .{} },
    set_cursor_callback: bool = false,
    default_window_proc: ?fn (hwnd: win32.HWND, msg: u32, wparam: usize, lparam: isize) isize = null,
};

pub const WindowClass = struct {
    atom: u16,
    pub fn unregister(self: WindowClass) void {
        if (0 == win32.UnregisterClassW(
            @ptrFromInt(self.atom),
            win32.GetModuleHandleW(null),
        )) win32.panicWin32("UnregisterClass", win32.GetLastError());
    }
};

pub const Window = enum(usize) {
    _,
    pub fn asHwnd(self: Window) win32.HWND {
        return @ptrFromInt(@backingInt(self));
    }
    pub fn destroy(self: Window) void {
        if (0 == win32.DestroyWindow(self.asHwnd())) win32.panicWin32(
            "DestroyWindow",
            win32.GetLastError(),
        );
    }
    pub fn getClientSize(self: Window) common.XY(i32) {
        const size = win32.getClientSize(self.asHwnd());
        return .{ .x = size.cx, .y = size.cy };
    }
    pub fn show(self: Window) void {
        _ = win32.ShowWindow(self.asHwnd(), .SHOWNORMAL);
    }
    pub fn hide(self: Window) void {
        _ = win32.ShowWindow(self.asHwnd(), .HIDE);
    }
    pub fn foreground(self: Window) void {
        if (0 == win32.SetForegroundWindow(self.asHwnd()))
            win32.panicWin32("SetForegroundWindow", win32.GetLastError());
    }
    pub fn invalidate(self: Window) void {
        win32.invalidateHwnd(self.asHwnd());
    }
    pub fn startTimerMillis(self: Window, id: usize, millis: u32) void {
        if (0 == win32.SetTimer(self.asHwnd(), id, millis, null))
            win32.panicWin32("SetTimer", win32.GetLastError());
    }
    pub fn startTimerNanos(self: Window, id: usize, nanos: u64) void {
        const millis = @divTrunc(nanos + (std.time.ns_per_ms - 1), std.time.ns_per_ms);
        self.startTimerMillis(id, std.math.cast(u32, millis) orelse std.debug.panic(
            "timer of {d}ms is longer than SetTimer allows",
            .{millis},
        ));
    }
};

pub fn windowFromHwnd(hwnd: win32.HWND) Window {
    return @fromBackingInt(@intCast(@intFromPtr(hwnd)));
}

pub const max_window_title = 1000;
pub fn calcTitleLen(title: []const u8) usize {
    return std.unicode.calcWtf16LeLen(title) catch |e| std.debug.panic(
        "invalid window title ({s})",
        .{@errorName(e)},
    );
}

pub const global = struct {
    var dwrite_factory: std.atomic.Value(?*win32.IDWriteFactory) = .init(null);
};

/// What a direct2d window keeps between paints.
pub fn D2dWindow(TextId: type) type {
    return struct {
        /// Set by every paint before its draw callback, so never null during
        /// one. Null before the first paint, after a device loss and after
        /// WM_DESTROY.
        objects: ?D2dObjects = null,
        /// Indexed by the window's `TextId`.
        stored_texts: [@typeInfo(TextId).@"enum".field_names.len]D2dStoredText = @splat(.{}),
    };
}

/// The render target in `objects` at `size`, made from `factory` if there's
/// none or the window lost it.
fn updateD2dTarget(
    objects: *?D2dObjects,
    factory: *win32.ID2D1Factory,
    hwnd: win32.HWND,
    size: win32.SIZE,
) *win32.ID2D1HwndRenderTarget {
    if (objects.*) |*existing| {
        const hr = existing.target.Resize(&d2dSize(size));
        if (!hr.failed) return existing.target;
        if (hr != win32.D2DERR_RECREATE_TARGET) std.debug.panic(
            "ID2D1HwndRenderTarget.Resize to {d}x{d} failed, hresult={f}",
            .{ size.cx, size.cy, hr },
        );
        releaseD2dObjects(objects);
    }
    var target: *win32.ID2D1HwndRenderTarget = undefined;
    const hr = factory.CreateHwndRenderTarget(
        &.{
            .type = .DEFAULT,
            .pixelFormat = .{ .format = .UNKNOWN, .alphaMode = .UNKNOWN },
            .dpiX = 0,
            .dpiY = 0,
            .usage = .{},
            .minLevel = .DEFAULT,
        },
        &.{ .hwnd = hwnd, .pixelSize = d2dSize(size), .presentOptions = .{} },
        &target,
    );
    if (hr.failed) std.debug.panic(
        "CreateHwndRenderTarget at {d}x{d} failed, hresult={f}",
        .{ size.cx, size.cy, hr },
    );
    {
        var device_context: *win32.ID2D1DeviceContext = undefined;
        const query_hr = target.IUnknown.QueryInterface(win32.IID_ID2D1DeviceContext, @ptrCast(&device_context));
        if (query_hr.failed) win32.panicHresult("QueryInterface for ID2D1DeviceContext", query_hr);
        defer _ = device_context.IUnknown.Release();
        device_context.SetUnitMode(.PIXELS);
    }
    objects.* = .{ .target = target, .factory = factory };
    return target;
}

pub fn releaseD2dObjects(objects: *?D2dObjects) void {
    const existing = if (objects.*) |*existing| existing else return;
    if (existing.solid_brush) |brush| _ = brush.IUnknown.Release();
    _ = existing.target.IUnknown.Release();
    objects.* = null;
}

/// A direct2d paint of a window, between BeginDraw and EndDraw on its render
/// target.
pub const D2dPaint = struct {
    target: *win32.ID2D1HwndRenderTarget,
    size: win32.SIZE,

    /// Makes or resizes the window's render target in `objects` and begins
    /// drawing on it.
    pub fn begin(objects: *?D2dObjects, factory: *win32.ID2D1Factory, hwnd: win32.HWND) D2dPaint {
        const size = win32.getClientSize(hwnd);
        const target = updateD2dTarget(objects, factory, hwnd, size);
        target.ID2D1RenderTarget.BeginDraw();
        return .{ .target = target, .size = size };
    }

    /// Ends drawing. On a device loss it releases `objects` and invalidates the
    /// window so the next paint makes a new target.
    pub fn end(paint: D2dPaint, objects: *?D2dObjects, hwnd: win32.HWND) void {
        const hr = paint.target.ID2D1RenderTarget.EndDraw(null, null);
        if (hr.failed) {
            @branchHint(.unlikely);
            if (hr == win32.D2DERR_RECREATE_TARGET) {
                releaseD2dObjects(objects);
                win32.invalidateHwnd(hwnd);
            } else win32.panicHresult("ID2D1RenderTarget.EndDraw", hr);
        }
    }
};

/// A window's render target and what was created from it, which a device loss
/// replaces together.
const D2dObjects = struct {
    target: *win32.ID2D1HwndRenderTarget,
    /// The factory that made `target`. Geometries drawn on the target must
    /// come from this factory.
    factory: *win32.ID2D1Factory,
    /// Created by the first `D2dDraw.solidBrush`.
    solid_brush: ?*win32.ID2D1SolidColorBrush = null,
};

/// What a direct2d window keeps of one of its `TextId` texts between draws.
const D2dStoredText = struct {
    /// Null until the text is first drawn.
    layout: ?*win32.IDWriteTextLayout = null,
    /// Of the text's bytes.
    hash: u64 = 0,
    len: usize = 0,
    /// The DPI the text was laid out at.
    dpi: u32 = 0,

    pub fn release(stored: *D2dStoredText) void {
        if (stored.layout) |layout| _ = layout.IUnknown.Release();
        stored.* = .{};
    }
};

fn d2dSize(size: win32.SIZE) win32.D2D_SIZE_U {
    return .{ .width = @intCast(size.cx), .height = @intCast(size.cy) };
}

/// The process's shared DirectWrite factory, created on first use and usable
/// from any thread.
pub fn dwriteFactory() *win32.IDWriteFactory {
    if (global.dwrite_factory.load(.acquire)) |factory| return factory;
    var factory: *win32.IDWriteFactory = undefined;
    const hr = win32.DWriteCreateFactory(.SHARED, win32.IID_IDWriteFactory, @ptrCast(&factory));
    if (hr.failed) win32.panicHresult("DWriteCreateFactory", hr);
    if (global.dwrite_factory.cmpxchgStrong(null, factory, .acq_rel, .acquire)) |winner| {
        // another thread stored its reference first
        _ = factory.IUnknown.Release();
        return winner.?;
    }
    return factory;
}

fn windowSizeFromClient(
    client_size: common.XY(i32),
    style: win32.WINDOW_STYLE,
    style_ex: win32.WINDOW_EX_STYLE,
    dpi: u32,
) common.XY(i32) {
    var rect: win32.RECT = .{
        .left = 0,
        .top = 0,
        .right = client_size.x,
        .bottom = client_size.y,
    };
    if (0 == win32.AdjustWindowRectExForDpi(&rect, style, 0, style_ex, dpi)) win32.panicWin32(
        "AdjustWindowRect",
        win32.GetLastError(),
    );
    return .{ .x = rect.right - rect.left, .y = rect.bottom - rect.top };
}

pub const CreateWindowOptions = struct {};

pub fn createWindow(class: WindowClass, opt: *const common.CreateWindowOptions) common.CreateWindowError!win32.HWND {
    var title_buf: [max_window_title + 1]u16 = undefined;

    {
        const title_len = calcTitleLen(opt.title);
        if (title_len > max_window_title) @panic("window title is too long");
        const len = std.unicode.wtf8ToWtf16Le(
            title_buf[0..max_window_title],
            opt.title,
        ) catch unreachable;
        std.debug.assert(len == title_len);
        title_buf[title_len] = 0;
    }

    const style_ex: win32.WINDOW_EX_STYLE = .{};
    const style: win32.WINDOW_STYLE = .{
        .TABSTOP = 1,
        .GROUP = 1,
        .THICKFRAME = 1,
        .SYSMENU = 1,
        .DLGFRAME = 1,
        .BORDER = 1,
    };

    const create_size: common.XY(i32) = blk: {
        break :blk switch (opt.size) {
            .default => .{ .x = win32.CW_USEDEFAULT, .y = win32.CW_USEDEFAULT },
            .client_pixels => |s| s,
            .client_points => |s| s, // we'll adjust the size below (after we know the REAL DPI)
            .window_pixels => |s| s,
            .window_points => |s| s, // we'll adjust the size below (after we know the REAL DPI)
        };
    };
    const create_pos: common.XY(i32) = if (opt.pos) |pos|
        .{ .x = pos.x, .y = pos.y }
    else
        .{ .x = win32.CW_USEDEFAULT, .y = win32.CW_USEDEFAULT };

    const hwnd = win32.CreateWindowExW(
        style_ex,
        @ptrFromInt(class.atom),
        @ptrCast(&title_buf),
        style,
        create_pos.x,
        create_pos.y,
        create_size.x,
        create_size.y,
        null,
        null,
        win32.GetModuleHandleW(null),
        null,
    ) orelse
        // I'm not sure if it's worth trying to propagate/handle CreateWindow errors
        win32.panicWin32("CreateWindow", win32.GetLastError());
    errdefer win32.destroyWindow(hwnd);

    const dpi = win32.dpiFromHwnd(hwnd);
    const maybe_window_size: ?common.XY(i32) = blk: switch (opt.size) {
        .default => break :blk null,
        .client_pixels => |client_size| break :blk windowSizeFromClient(client_size, style, style_ex, dpi),
        .client_points => |client_size| {
            const dpi_scale: f32 = @as(f32, @floatFromInt(dpi)) / 96.0;
            break :blk windowSizeFromClient(.{
                .x = common.scale(i32, client_size.x, dpi_scale),
                .y = common.scale(i32, client_size.y, dpi_scale),
            }, style, style_ex, dpi);
        },
        .window_pixels => |window_size| break :blk window_size,
        .window_points => |window_size| {
            const dpi_scale: f32 = @as(f32, @floatFromInt(dpi)) / 96.0;
            break :blk .{
                .x = common.scale(i32, window_size.x, dpi_scale),
                .y = common.scale(i32, window_size.y, dpi_scale),
            };
        },
    };
    if (maybe_window_size) |window_size| {
        if (0 == win32.SetWindowPos(
            hwnd,
            null,
            0,
            0,
            window_size.x,
            window_size.y,
            .{ .NOACTIVATE = 1, .NOMOVE = 1, .NOZORDER = 1 },
        )) win32.panicWin32("SetWindowPos", win32.GetLastError());
    }

    return hwnd;
}

pub fn quitMainLoop() void {
    win32.PostQuitMessage(0);
}
pub fn mainLoop() !void {
    while (true) {
        var msg: win32.MSG = undefined;
        const result = win32.GetMessageW(&msg, null, 0, 0);
        if (result == 0) break;
        if (result == -1) win32.panicWin32("GetMessage", win32.GetLastError());
        _ = win32.TranslateMessage(&msg);
        _ = win32.DispatchMessageW(&msg);
    }
}

pub const VirtualKey = enum(u16) {
    // Mouse buttons
    left_button = @backingInt(win32.VK_LBUTTON),
    right_button = @backingInt(win32.VK_RBUTTON),
    cancel = @backingInt(win32.VK_CANCEL),
    middle_button = @backingInt(win32.VK_MBUTTON),
    xbutton1 = @backingInt(win32.VK_XBUTTON1),
    xbutton2 = @backingInt(win32.VK_XBUTTON2),

    // Basic keys
    backspace = @backingInt(win32.VK_BACK),
    tab = @backingInt(win32.VK_TAB),
    clear = @backingInt(win32.VK_CLEAR),
    @"return" = @backingInt(win32.VK_RETURN),

    // Modifier keys
    // NOTE: we always map VK_SHIFT to either shift_left or shift_right
    shift_left = @backingInt(win32.VK_LSHIFT),
    shift_right = @backingInt(win32.VK_RSHIFT),
    // NOTE: we always map VK_CONTROL to either control_left or control_right
    control_left = @backingInt(win32.VK_LCONTROL),
    control_right = @backingInt(win32.VK_RCONTROL),
    // NOTE: we always map VK_MENU to either alt_left or alt_right
    alt_left = @backingInt(win32.VK_LMENU),
    alt_right = @backingInt(win32.VK_RMENU),

    pause = @backingInt(win32.VK_PAUSE),
    caps_lock = @backingInt(win32.VK_CAPITAL),

    // IME keys
    kana = @backingInt(win32.VK_KANA),
    ime_on = @backingInt(win32.VK_IME_ON),
    junja = @backingInt(win32.VK_JUNJA),
    final = @backingInt(win32.VK_FINAL),
    hanja = @backingInt(win32.VK_HANJA),
    ime_off = @backingInt(win32.VK_IME_OFF),

    escape = @backingInt(win32.VK_ESCAPE),
    convert = @backingInt(win32.VK_CONVERT),
    nonconvert = @backingInt(win32.VK_NONCONVERT),
    accept = @backingInt(win32.VK_ACCEPT),
    modechange = @backingInt(win32.VK_MODECHANGE),

    // Navigation keys
    page_up = @backingInt(win32.VK_PRIOR),
    page_down = @backingInt(win32.VK_NEXT),
    end = @backingInt(win32.VK_END),
    home = @backingInt(win32.VK_HOME),
    left = @backingInt(win32.VK_LEFT),
    up = @backingInt(win32.VK_UP),
    right = @backingInt(win32.VK_RIGHT),
    down = @backingInt(win32.VK_DOWN),
    select = @backingInt(win32.VK_SELECT),
    print = @backingInt(win32.VK_PRINT),
    execute = @backingInt(win32.VK_EXECUTE),
    print_screen = @backingInt(win32.VK_SNAPSHOT), // Print screen
    insert = @backingInt(win32.VK_INSERT),
    delete = @backingInt(win32.VK_DELETE),
    help = @backingInt(win32.VK_HELP),

    super_left = @backingInt(win32.VK_LWIN),
    super_right = @backingInt(win32.VK_RWIN),
    apps = @backingInt(win32.VK_APPS), // Application key
    sleep = @backingInt(win32.VK_SLEEP),

    numpad0 = @backingInt(win32.VK_NUMPAD0),
    numpad1 = @backingInt(win32.VK_NUMPAD1),
    numpad2 = @backingInt(win32.VK_NUMPAD2),
    numpad3 = @backingInt(win32.VK_NUMPAD3),
    numpad4 = @backingInt(win32.VK_NUMPAD4),
    numpad5 = @backingInt(win32.VK_NUMPAD5),
    numpad6 = @backingInt(win32.VK_NUMPAD6),
    numpad7 = @backingInt(win32.VK_NUMPAD7),
    numpad8 = @backingInt(win32.VK_NUMPAD8),
    numpad9 = @backingInt(win32.VK_NUMPAD9),
    multiply = @backingInt(win32.VK_MULTIPLY),
    add = @backingInt(win32.VK_ADD),
    separator = @backingInt(win32.VK_SEPARATOR),
    subtract = @backingInt(win32.VK_SUBTRACT),
    decimal = @backingInt(win32.VK_DECIMAL),
    divide = @backingInt(win32.VK_DIVIDE),

    f1 = @backingInt(win32.VK_F1),
    f2 = @backingInt(win32.VK_F2),
    f3 = @backingInt(win32.VK_F3),
    f4 = @backingInt(win32.VK_F4),
    f5 = @backingInt(win32.VK_F5),
    f6 = @backingInt(win32.VK_F6),
    f7 = @backingInt(win32.VK_F7),
    f8 = @backingInt(win32.VK_F8),
    f9 = @backingInt(win32.VK_F9),
    f10 = @backingInt(win32.VK_F10),
    f11 = @backingInt(win32.VK_F11),
    f12 = @backingInt(win32.VK_F12),
    f13 = @backingInt(win32.VK_F13),
    f14 = @backingInt(win32.VK_F14),
    f15 = @backingInt(win32.VK_F15),
    f16 = @backingInt(win32.VK_F16),
    f17 = @backingInt(win32.VK_F17),
    f18 = @backingInt(win32.VK_F18),
    f19 = @backingInt(win32.VK_F19),
    f20 = @backingInt(win32.VK_F20),
    f21 = @backingInt(win32.VK_F21),
    f22 = @backingInt(win32.VK_F22),
    f23 = @backingInt(win32.VK_F23),
    f24 = @backingInt(win32.VK_F24),

    numlock = @backingInt(win32.VK_NUMLOCK),
    scroll_lock = @backingInt(win32.VK_SCROLL),

    browser_back = @backingInt(win32.VK_BROWSER_BACK),
    browser_forward = @backingInt(win32.VK_BROWSER_FORWARD),
    browser_refresh = @backingInt(win32.VK_BROWSER_REFRESH),
    browser_stop = @backingInt(win32.VK_BROWSER_STOP),
    browser_search = @backingInt(win32.VK_BROWSER_SEARCH),
    browser_favorites = @backingInt(win32.VK_BROWSER_FAVORITES),
    browser_home = @backingInt(win32.VK_BROWSER_HOME),

    // volume_mute = @intFromEnum(win32.VK_VOLUME_MUTE),
    // volume_down = @intFromEnum(win32.VK_VOLUME_DOWN),
    // volume_up = @intFromEnum(win32.VK_VOLUME_UP),

    // media_next_track = @intFromEnum(win32.VK_MEDIA_NEXT_TRACK),
    // media_prev_track = @intFromEnum(win32.VK_MEDIA_PREV_TRACK),
    // media_stop = @intFromEnum(win32.VK_MEDIA_STOP),
    // media_play_pause = @intFromEnum(win32.VK_MEDIA_PLAY_PAUSE),

    launch_mail = @backingInt(win32.VK_LAUNCH_MAIL),
    launch_media_select = @backingInt(win32.VK_LAUNCH_MEDIA_SELECT),
    launch_app1 = @backingInt(win32.VK_LAUNCH_APP1),
    launch_app2 = @backingInt(win32.VK_LAUNCH_APP2),

    oem_1 = @backingInt(win32.VK_OEM_1), // Semicolon/Colon on US ANSI
    oem_plus = @backingInt(win32.VK_OEM_PLUS), // Equals/Plus
    oem_comma = @backingInt(win32.VK_OEM_COMMA), // Comma/Less Than
    oem_minus = @backingInt(win32.VK_OEM_MINUS), // Dash/Underscore
    oem_period = @backingInt(win32.VK_OEM_PERIOD), // Period/Greater Than
    oem_2 = @backingInt(win32.VK_OEM_2), // Forward Slash/Question Mark on US ANSI
    oem_3 = @backingInt(win32.VK_OEM_3), // Grave Accent/Tilde on US ANSI
    oem_4 = @backingInt(win32.VK_OEM_4), // Left Brace on US ANSI
    oem_5 = @backingInt(win32.VK_OEM_5), // Backslash/Pipe on US ANSI
    oem_6 = @backingInt(win32.VK_OEM_6), // Right Brace on US ANSI
    oem_7 = @backingInt(win32.VK_OEM_7), // Apostrophe/Double Quote on US ANSI
    oem_8 = @backingInt(win32.VK_OEM_8), // Varies by keyboard
    oem_102 = @backingInt(win32.VK_OEM_102), // Backslash/Pipe on European ISO
    processkey = @backingInt(win32.VK_PROCESSKEY), // IME PROCESS key
    packet = @backingInt(win32.VK_PACKET), // Used for Unicode characters as keystrokes

    attn = @backingInt(win32.VK_ATTN),
    crsel = @backingInt(win32.VK_CRSEL),
    exsel = @backingInt(win32.VK_EXSEL),
    ereof = @backingInt(win32.VK_EREOF),
    play = @backingInt(win32.VK_PLAY),
    zoom = @backingInt(win32.VK_ZOOM),
    noname = @backingInt(win32.VK_NONAME), // Reserved
    pa1 = @backingInt(win32.VK_PA1),
    oem_clear = @backingInt(win32.VK_OEM_CLEAR),
    _,

    // the following are duplicates
    pub const hangul = @backingInt(win32.VK_HANGUL);
    pub const kanji = @backingInt(win32.VK_KANJI);
};
pub const ScanCode = enum(u8) {
    _,
};
const KeyFlags = packed struct(u32) {
    repeat_count: u16,
    scan_code: u8,
    extended: bool,
    reserved: u4,
    context: bool,
    previous: bool,
    transition: bool,
};
pub fn keyFromWin32(direction: enum { up, down }, wparam: win32.WPARAM, lparam: win32.LPARAM) common.Key {
    const key_flags: KeyFlags = @bitCast(@as(u32, @intCast(0xffffffff & lparam)));
    return .{
        .kind = switch (direction) {
            .up => .up,
            .down => if (key_flags.previous) .down_repeat else .down,
        },
        .vk = switch (wparam) {
            @backingInt(win32.VK_SHIFT) => switch (key_flags.scan_code) {
                0x2a => .shift_left, // typical mapping
                0x36 => .shift_right, // typical mapping
                else => .shift_left, // otherwise, we'll just always map this to left shift
            },
            @backingInt(win32.VK_CONTROL) => if (key_flags.extended) .control_right else .control_left,
            @backingInt(win32.VK_MENU) => if (key_flags.extended) .alt_right else .alt_left,
            else => @fromBackingInt(@intCast(@as(u16, @intCast(0xffff & wparam)))),
        },
        .scan_code = @fromBackingInt(@intCast(key_flags.scan_code)),
        .win32_extended = key_flags.extended,
        .x11_mask = {},
        .macos_mods = {},
    };
}

var start_time: ?u32 = null;
fn getTime() u32 {
    const t = start_time orelse {
        start_time = win32.GetTickCount();
        return 0;
    };
    return win32.GetTickCount() - t;
}

pub fn mouseDownFromWparam(wparam: win32.WPARAM) common.MouseButtonsDown {
    const mk: win32.MODIFIERKEYS_FLAGS = @bitCast(@as(u32, @truncate(wparam)));
    return .{
        .left = mk.LBUTTON != 0,
        .right = mk.RBUTTON != 0,
        .middle = mk.MBUTTON != 0,
    };
}

pub const WndProc = fn (win32.HWND, u32, win32.WPARAM, win32.LPARAM) callconv(.winapi) win32.LRESULT;

fn colorrefFromRgb8(rgb8: common.Rgb8) win32.COLORREF {
    return .rgb(rgb8.r, rgb8.g, rgb8.b);
}

comptime {
    std.debug.assert(@sizeOf(PolygonPoint) == @sizeOf(win32.POINT));
    std.debug.assert(@alignOf(PolygonPoint) == @alignOf(win32.POINT));
}
pub const PolygonPoint = extern struct {
    point: win32.POINT,
    pub fn xy(x: i32, y: i32) PolygonPoint {
        return .{ .point = .{ .x = x, .y = y } };
    }
};

/// A GDI paint of a window. With a backbuffer, drawing goes to a bitmap that
/// `end` copies to the window.
pub const GdiPaint = struct {
    paintdc: win32.HDC,
    backbuffer: ?Backbuffer,

    const Backbuffer = struct {
        memdc: win32.HDC,
        bmp: win32.HBITMAP,
        old_bmp: ?win32.HGDIOBJ,
        size: win32.SIZE,
    };

    pub fn begin(hwnd: win32.HWND, paintdc: win32.HDC, use_backbuffer: bool) GdiPaint {
        const paint: GdiPaint = .{
            .paintdc = paintdc,
            .backbuffer = if (use_backbuffer) blk: {
                const size = win32.getClientSize(hwnd);
                // todo: worth it to cache between frames?
                const memdc = win32.CreateCompatibleDC(paintdc);
                // todo: worth it to cache between frames?
                const bmp = win32.CreateCompatibleBitmap(paintdc, size.cx, size.cy) orelse win32.panicWin32("CreateCompatibleBitmap", win32.GetLastError());
                break :blk .{ .memdc = memdc, .bmp = bmp, .old_bmp = win32.SelectObject(memdc, bmp), .size = size };
            } else null,
        };
        if (0 == win32.SetBkMode(paint.hdc(), .TRANSPARENT)) win32.panicWin32("SetBkMode", win32.GetLastError());
        return paint;
    }

    /// Where the draw callback draws.
    pub fn hdc(paint: GdiPaint) win32.HDC {
        return if (paint.backbuffer) |backbuffer| backbuffer.memdc else paint.paintdc;
    }

    pub fn end(paint: GdiPaint) void {
        const backbuffer = paint.backbuffer orelse return;
        if (0 == win32.BitBlt(
            paint.paintdc,
            0,
            0,
            backbuffer.size.cx,
            backbuffer.size.cy,
            backbuffer.memdc,
            0,
            0,
            win32.SRCCOPY,
        )) win32.panicWin32(
            "BitBlt",
            win32.GetLastError(),
        );
        _ = win32.SelectObject(backbuffer.memdc, backbuffer.old_bmp);
        win32.deleteObject(backbuffer.bmp);
        win32.deleteDc(backbuffer.memdc);
    }
};

pub const DrawConfig = struct {
    TextId: type,
    dynamic_background: bool,
    background: common.Rgb8,
};

pub fn GdiDraw(config: DrawConfig) type {
    return struct {
        hwnd: win32.HWND,
        hdc: win32.HDC,
        text_id_check: *common.TextIdCheck(config.TextId),
        background: if (config.dynamic_background) common.Rgb8 else void,

        const Self = @This();

        pub fn getDpiScale(self: *const Self) common.XY(f32) {
            const scale: f32 = @as(f32, @floatFromInt(win32.dpiFromHwnd(self.hwnd))) / 96.0;
            return .{ .x = scale, .y = scale };
        }

        pub fn clear(self: *const Self) void {
            const rgb = if (config.dynamic_background)
                self.background
            else
                config.background;
            const brush = win32.createSolidBrush(colorrefFromRgb8(rgb));
            defer win32.deleteObject(brush);
            const size = win32.getClientSize(self.hwnd);
            win32.fillRect(self.hdc, .{
                .left = 0,
                .top = 0,
                .right = size.cx,
                .bottom = size.cy,
            }, brush);
        }

        pub fn rect(self: *const Self, r: common.Rect, rgb: common.Rgb8) void {
            const brush = win32.createSolidBrush(colorrefFromRgb8(rgb));
            defer win32.deleteObject(brush);
            win32.fillRect(self.hdc, .{
                .left = r.left,
                .top = r.top,
                .right = r.right,
                .bottom = r.bottom,
            }, brush);
        }

        pub fn text(self: *const Self, id: config.TextId, t: []const u8, x: i32, y: i32, rgb: common.Rgb8) void {
            self.text_id_check.onText(id);
            if (win32.COLORREF.invalid == win32.SetTextColor(self.hdc, colorrefFromRgb8(rgb)))
                win32.panicWin32("SetTextColor", win32.GetLastError());
            if (0 == win32.TextOutA(
                self.hdc,
                x,
                y,
                @ptrCast(t.ptr),
                @intCast(t.len),
            )) win32.panicWin32("TextOut", win32.GetLastError());
        }

        pub fn polygon(self: *const Self, points: []const PolygonPoint, color: common.Rgb8) void {
            const brush = win32.createSolidBrush(colorrefFromRgb8(color));
            defer win32.deleteObject(brush);
            const old_brush = win32.SelectObject(self.hdc, brush);
            defer _ = win32.SelectObject(self.hdc, old_brush);
            if (0 == win32.Polygon(self.hdc, @ptrCast(points.ptr), @intCast(points.len))) win32.panicWin32(
                "Polygon",
                win32.GetLastError(),
            );
        }
    };
}

fn d2dPoint(p: PolygonPoint) win32.D2D_POINT_2F {
    return .{ .x = @floatFromInt(p.point.x), .y = @floatFromInt(p.point.y) };
}

fn d2dColor(rgb: common.Rgb8) win32.D2D_COLOR_F {
    return .{
        .r = @as(f32, @floatFromInt(rgb.r)) / 255.0,
        .g = @as(f32, @floatFromInt(rgb.g)) / 255.0,
        .b = @as(f32, @floatFromInt(rgb.b)) / 255.0,
        .a = 1,
    };
}

pub fn D2dDraw(config: DrawConfig) type {
    return struct {
        hwnd: win32.HWND,
        dpi: u32,
        text_id_check: *common.TextIdCheck(config.TextId),
        d2d_window: *D2dWindow(config.TextId),
        /// The window's render target between BeginDraw and EndDraw, for the
        /// app's own Direct2D calls. Its units are pixels.
        d2d: *win32.ID2D1RenderTarget,
        /// The size of `d2d`.
        client_size: common.XY(i32),
        background: if (config.dynamic_background) common.Rgb8 else void,

        const Self = @This();

        pub fn getDpiScale(self: *const Self) common.XY(f32) {
            const scale: f32 = @as(f32, @floatFromInt(self.dpi)) / 96.0;
            return .{ .x = scale, .y = scale };
        }

        pub fn clear(self: *const Self) void {
            const rgb = if (config.dynamic_background)
                self.background
            else
                config.background;
            self.d2d.Clear(&d2dColor(rgb));
        }

        /// The window's one solid color brush, set to `rgb`. The next call
        /// changes its color.
        pub fn solidBrush(self: *const Self, rgb: common.Rgb8) *win32.ID2D1Brush {
            const objects = &self.d2d_window.objects.?;
            const brush = objects.solid_brush orelse blk: {
                var brush: *win32.ID2D1SolidColorBrush = undefined;
                const hr = self.d2d.CreateSolidColorBrush(&d2dColor(rgb), null, &brush);
                if (hr.failed) win32.panicHresult("CreateSolidColorBrush", hr);
                objects.solid_brush = brush;
                break :blk brush;
            };
            brush.SetColor(&d2dColor(rgb));
            return &brush.ID2D1Brush;
        }

        pub fn rect(self: *const Self, r: common.Rect, rgb: common.Rgb8) void {
            self.d2d.FillRectangle(&.{
                .left = @floatFromInt(r.left),
                .top = @floatFromInt(r.top),
                .right = @floatFromInt(r.right),
                .bottom = @floatFromInt(r.bottom),
            }, self.solidBrush(rgb));
        }

        /// 12 point Segoe UI in an unwrapped line, for the caller to release.
        fn createTextFormat(self: *const Self) *win32.IDWriteTextFormat {
            var format: *win32.IDWriteTextFormat = undefined;
            {
                const hr = dwriteFactory().CreateTextFormat(
                    win32.L("Segoe UI"),
                    null,
                    .NORMAL,
                    .NORMAL,
                    .NORMAL,
                    @as(f32, @floatFromInt(self.dpi)) * 12.0 / 72.0,
                    win32.L(""),
                    &format,
                );
                if (hr.failed) win32.panicHresult("CreateTextFormat", hr);
            }
            {
                const hr = format.SetWordWrapping(.NO_WRAP);
                if (hr.failed) win32.panicHresult("SetWordWrapping", hr);
            }
            return format;
        }

        /// The window keeps the layout of text `id`, so drawing the same text
        /// again at the same DPI doesn't lay it out again.
        pub fn text(self: *const Self, id: config.TextId, t: []const u8, x: i32, y: i32, rgb: common.Rgb8) void {
            self.text_id_check.onText(id);
            const stored = &self.d2d_window.stored_texts[@backingInt(id)];
            const hash = std.hash.Wyhash.hash(0, t);
            const layout = blk: {
                if (stored.layout) |layout| {
                    if (stored.hash == hash and stored.len == t.len and stored.dpi == self.dpi) break :blk layout;
                    stored.release();
                }
                // CreateTextLayout takes UTF-16
                var buf: [1000]u16 = undefined;
                if (t.len >= buf.len) std.debug.panic("text is {d} bytes, the max is {d}", .{ t.len, buf.len - 1 });
                const len = std.unicode.wtf8ToWtf16Le(&buf, t) catch std.debug.panic("text isn't valid WTF-8: '{s}'", .{t});
                const format = self.createTextFormat();
                defer _ = format.IUnknown.Release();
                var layout: *win32.IDWriteTextLayout = undefined;
                const hr = dwriteFactory().CreateTextLayout(
                    @ptrCast(&buf),
                    @intCast(len),
                    format,
                    std.math.floatMax(f32),
                    std.math.floatMax(f32),
                    &layout,
                );
                if (hr.failed) win32.panicHresult("CreateTextLayout", hr);
                stored.* = .{ .layout = layout, .hash = hash, .len = t.len, .dpi = self.dpi };
                break :blk layout;
            };
            self.d2d.DrawTextLayout(.{ .x = @floatFromInt(x), .y = @floatFromInt(y) }, layout, self.solidBrush(rgb), .{});
        }

        pub fn polygon(self: *const Self, points: []const PolygonPoint, color: common.Rgb8) void {
            if (points.len < 3) std.debug.panic("a polygon needs 3 points, got {d}", .{points.len});
            var geometry: *win32.ID2D1PathGeometry = undefined;
            {
                const hr = self.d2d_window.objects.?.factory.CreatePathGeometry(&geometry);
                if (hr.failed) win32.panicHresult("CreatePathGeometry", hr);
            }
            defer _ = geometry.IUnknown.Release();
            {
                var sink: *win32.ID2D1GeometrySink = undefined;
                const hr = geometry.Open(&sink);
                if (hr.failed) win32.panicHresult("ID2D1PathGeometry.Open", hr);
                defer _ = sink.IUnknown.Release();
                const simple = &sink.ID2D1SimplifiedGeometrySink;
                simple.BeginFigure(d2dPoint(points[0]), .FILLED);
                for (points[1..]) |p| sink.AddLine(d2dPoint(p));
                simple.EndFigure(.CLOSED);
                const close_hr = simple.Close();
                if (close_hr.failed) win32.panicHresult("ID2D1GeometrySink.Close", close_hr);
            }
            self.d2d.FillGeometry(&geometry.ID2D1Geometry, self.solidBrush(color), null);
        }
    };
}
