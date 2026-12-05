const zin_template = @This();
const builtin = @import("builtin");
const std = @import("std");
const build_options = @import("build_options");

const root = @import("root");

const BoundedArray = @import("bounded_array.zig").BoundedArray;
pub const Rgb8 = @import("Rgb8.zig");

const win32 = @import("win32.zig");
const x11 = @import("x11.zig");

pub const ConfigureOptions = struct {
    // TODO: add options
};

pub fn configure(options: ConfigureOptions) type {
    // TODO: use options
    _ = options;
    return struct {
        pub const platform_kind = zin_template.platform_kind;
        pub const platform = zin_template.platform;
        pub const X11VisualType = zin_template.X11VisualType;
        pub const Config = zin_template.Config;
        pub const config = zin_template.config;
        pub const L = zin_template.L;
        pub const panic = zin_template.panic;
        pub const Connection = zin_template.Connection;
        pub const window = zin_template.window;
        pub const processInit = zin_template.processInit;
        pub const threadInit = zin_template.threadInit;
        pub const threadDeinit = zin_template.threadDeinit;
        pub const X11ConnectError = zin_template.X11ConnectError;
        pub const x11Connect = zin_template.x11Connect;
        pub const x11Disconnect = zin_template.x11Disconnect;
        pub const UnicodeKeyboardState = zin_template.UnicodeKeyboardState;
        pub const Key = zin_template.Key;
        pub const XY = zin_template.XY;
        pub const MouseButtonsDown = zin_template.MouseButtonsDown;
        pub const WindowConfigData = zin_template.WindowConfigData;
        pub const timerIdFromInt = zin_template.timerIdFromInt;
        pub const DestroyedReason = zin_template.DestroyedReason;
        pub const Callback = zin_template.Callback;
        pub const MaybeWin32Icon = zin_template.MaybeWin32Icon;
        pub const WindowClassDefinition = zin_template.WindowClassDefinition;
        pub const HWND = zin_template.HWND;
        pub const WPARAM = zin_template.WPARAM;
        pub const LPARAM = zin_template.LPARAM;
        pub const LRESULT = zin_template.LRESULT;
        pub const CreateWindowOptions = zin_template.CreateWindowOptions;
        pub const mainLoop = zin_template.mainLoop;
        pub const quitMainLoop = zin_template.quitMainLoop;
        pub const text = zin_template.text;
        pub const scale = zin_template.scale;
        pub const PolygonPoint = zin_template.PolygonPoint;
        pub const fmtEnum = zin_template.fmtEnum;
    };
}

const PlatformKind = enum {
    x11,
    win32,
    macos,
};
pub const platform_kind: PlatformKind = if (build_options.x11) .x11 else switch (builtin.os.tag) {
    .windows => .win32,
    .macos => .macos,
    else => @compileError("with x11 being false, unsupported OS: " ++ @tagName(builtin.os.tag)),
};

pub const platform = switch (platform_kind) {
    .x11 => @import("x11.zig"),
    .win32 => @import("win32.zig"),
    .macos => @import("macos.zig"),
};

pub const X11VisualType = switch (platform_kind) {
    .x11 => platform.x11.VisualType,
    else => void,
};

pub const Config = @import("Config.zig");
pub const config = if (@hasDecl(root, "zin_config")) root.zin_config else .{};
pub const ThreadId = config.ThreadId;
pub const WindowId = config.WindowId;

pub const L = std.unicode.utf8ToUtf16LeStringLiteral;

pub const PanicOptions = struct {
    title: [:0]const u8,
    win32_style: @import("win32").everything.MESSAGEBOX_STYLE = .{ .ICONASTERISK = 1 },
    // TODO: add option/logic to include the stacktrace in the messagebox
};
pub const panic = platform.panic;

pub const Connection = if (platform_kind == .x11) x11.Connection else struct {
    pub fn deinit(self: Connection, allocator: std.mem.Allocator) void {
        _ = self;
        _ = allocator;
    }
};

pub const window = platform.window;

pub const DpiAwarenessError = error{
    NoDpiAwareness,
    OnlySystemDpiAwareness,
};

pub const ProcessInitError = error{
    NSApplicationLoadFailed,
    Win32NoDpiAwareness,
    Win32OnlySystemDpiAwareness,
};
pub const ProcessInitOptions = struct {};
// one-time process initialization
pub const processInit = platform.processInit;
pub const ProcessInitCheck = struct {
    called: if (std.debug.runtime_safety) bool else void = if (std.debug.runtime_safety) false else {},
    pub fn onProcessInit(state: *ProcessInitCheck) void {
        if (std.debug.runtime_safety) {
            std.debug.assert(!state.called);
            state.called = true;
        }
    }
    pub fn enforce(state: *ProcessInitCheck) void {
        if (std.debug.runtime_safety) {
            std.debug.assert(state.called);
        }
    }
};

/// With runtime safety, remembers which OS thread called threadInit with a
/// `ThreadId` so that later use from any other thread panics.
pub const ThreadInitCheck = struct {
    os_thread_id: if (std.debug.runtime_safety) ?std.Thread.Id else void = if (std.debug.runtime_safety) null else {},

    pub fn onThreadInit(state: *ThreadInitCheck, id: ThreadId) void {
        if (!std.debug.runtime_safety) return;
        if (state.os_thread_id) |os_thread_id| std.debug.panic(
            "threadInit(.{t}) was already called, on thread {d}",
            .{ id, os_thread_id },
        );
        state.os_thread_id = std.Thread.getCurrentId();
    }
    pub fn onThreadDeinit(state: *ThreadInitCheck, id: ThreadId) void {
        if (!std.debug.runtime_safety) return;
        state.enforce(id);
        state.os_thread_id = null;
    }
    pub fn enforce(state: *const ThreadInitCheck, id: ThreadId) void {
        if (!std.debug.runtime_safety) return;
        const current = std.Thread.getCurrentId();
        const os_thread_id = state.os_thread_id orelse std.debug.panic(
            "thread {d} is using zin thread .{t} before threadInit(.{t})",
            .{ current, id, id },
        );
        if (current != os_thread_id) std.debug.panic(
            "thread {d} is using zin thread .{t}, which belongs to thread {d}",
            .{ current, id, os_thread_id },
        );
    }
};

pub const ThreadInitError = platform.ThreadInitError;
pub const threadInit = platform.threadInit;
pub const threadDeinit = platform.threadDeinit;

/// For Windows, enforces that the executable is DPI-aware.  This is supposed
/// to be configured via a manifets file embedded inside the executable so rather
/// than provide a function that enables it, instead we provide a function that
/// will enforce that it's been properly configured.
pub fn enforceDpiAware() DpiAwarenessError!void {
    if (builtin.os.tag == .windows) try win32.enforceDpiAware();
}

pub const X11ConnectError = if (platform_kind == .x11) x11.ConnectError else struct {
    pub fn format(err: X11ConnectError, writer: *std.Io.Writer) error{WriteFailed}!void {
        _ = err;
        _ = writer;
        unreachable;
    }
};
/// Connects to the X11 server on `thread`, the thread that services the
/// connection. For non-X11 platforms does nothing.
pub const x11Connect = if (platform_kind == .x11) x11.connect else connectNoOp;
fn connectNoOp(thread: ThreadId, io: std.Io, environ: std.process.Environ, err: *X11ConnectError) error{X11Connect}!void {
    platform.enforceThread(thread);
    _ = io;
    _ = environ;
    _ = err;
}
pub const x11Disconnect = if (platform_kind == .x11) x11.disconnect else disconnectNoOp;
fn disconnectNoOp(thread: ThreadId) void {
    platform.enforceThread(thread);
}

pub const ConnectionPtr = if (platform_kind == .x11) *Connection else void;

pub const WindowClass = platform.WindowClass;

pub const VirtualKey = platform.VirtualKey;
pub const ScanCode = platform.ScanCode;

pub const KeyState = enum { up, down };
pub const Win32ExtendedKey = switch (platform_kind) {
    .win32 => bool,
    else => void,
};
pub const X11KeyMask = switch (platform_kind) {
    .x11 => platform.x11.KeyButtonMask,
    else => void,
};
pub const MacOSKeyMods = switch (platform_kind) {
    .macos => platform.NSEventModifierFlags,
    else => void,
};

pub const UnicodeKeyboardState = struct {
    array: switch (platform_kind) {
        .win32 => [256]u8,
        .x11, .macos => void,
    },

    pub fn init() UnicodeKeyboardState {
        return switch (platform_kind) {
            .win32 => {
                var result: UnicodeKeyboardState = .{ .array = undefined };
                if (0 == platform.win32.GetKeyboardState(&result.array)) platform.win32.panicWin32(
                    "GetKeyboardState",
                    platform.win32.GetLastError(),
                );
                return result;
            },
            .x11, .macos => .{ .array = {} },
        };
    }

    pub fn ref(self: *UnicodeKeyboardState) UnicodeKeyboardStateRef {
        return switch (platform_kind) {
            .win32 => &self.array,
            .x11, .macos => {},
        };
    }
};
pub const UnicodeKeyboardStateRef = switch (platform_kind) {
    .win32 => *[256]u8,
    .x11, .macos => void,
};

pub const max_wtf16_per_key = 16;
// I think it's max 4 bytes per wtf16 character?
pub const max_utf8_per_key = max_wtf16_per_key * 4;

pub const Key = struct {
    kind: enum { up, down, down_repeat },
    vk: VirtualKey,
    scan_code: ScanCode,
    win32_extended: Win32ExtendedKey,
    x11_mask: X11KeyMask,
    macos_mods: MacOSKeyMods,

    pub fn utf8(
        key: *const Key,
        keyboard_state: UnicodeKeyboardStateRef,
    ) BoundedArray(u8, max_utf8_per_key) {
        switch (platform_kind) {
            .win32 => {
                var char_buf: [max_wtf16_per_key + 1]u16 = undefined;

                // release control key when getting the unicode character of this key
                const save_control_state = keyboard_state[@backingInt(platform.win32.VK_CONTROL)];
                keyboard_state[@backingInt(platform.win32.VK_CONTROL)] = 0;
                const unicode_result = platform.win32.ToUnicode(
                    @backingInt(key.vk),
                    @backingInt(key.scan_code),
                    keyboard_state,
                    @ptrCast(&char_buf),
                    max_wtf16_per_key,
                    0,
                );
                keyboard_state[@backingInt(platform.win32.VK_CONTROL)] = save_control_state;
                if (unicode_result < 0) return .{ .len = 0, .buffer = undefined }; // dead key
                if (unicode_result > max_wtf16_per_key) {
                    for (char_buf[0..@intCast(unicode_result)], 0..) |codepoint, i| {
                        std.log.err("UNICODE[{}] 0x{x} {d}", .{ i, codepoint, unicode_result });
                    }
                    std.debug.panic("ToUnicode returned {} characters", .{unicode_result});
                }
                var result: BoundedArray(u8, max_utf8_per_key) = .{ .len = 0, .buffer = undefined };
                const len = std.unicode.utf16LeToUtf8(&result.buffer, char_buf[0..@intCast(unicode_result)]) catch @panic("ToUnicode generated invalid utf16le");
                std.debug.assert(len <= max_utf8_per_key);
                result.len = len;
                return result;
            },
            .x11 => {
                if (x11.asciiFromKeysym(key.vk)) |ascii| {
                    var result: BoundedArray(u8, max_utf8_per_key) = .{ .len = 1, .buffer = undefined };
                    result.buffer[0] = ascii;
                    return result;
                }
                return .{};
            },
            .macos => {
                // For macOS, we'll provide a simple ASCII mapping for now
                // A more complete implementation would use the NSEvent's characters method
                var result: BoundedArray(u8, max_utf8_per_key) = .{ .len = 0, .buffer = undefined };

                // Only process key down events
                if (key.kind == .up) return result;

                // Simple ASCII mapping for common keys
                const ascii: ?u8 = switch (key.vk) {
                    .a => 'a',
                    .b => 'b',
                    .c => 'c',
                    .d => 'd',
                    .e => 'e',
                    .f => 'f',
                    .g => 'g',
                    .h => 'h',
                    .i => 'i',
                    .j => 'j',
                    .k => 'k',
                    .l => 'l',
                    .m => 'm',
                    .n => 'n',
                    .o => 'o',
                    .p => 'p',
                    .q => 'q',
                    .r => 'r',
                    .s => 's',
                    .t => 't',
                    .u => 'u',
                    .v => 'v',
                    .w => 'w',
                    .x => 'x',
                    .y => 'y',
                    .z => 'z',
                    .@"0" => '0',
                    .@"1" => '1',
                    .@"2" => '2',
                    .@"3" => '3',
                    .@"4" => '4',
                    .@"5" => '5',
                    .@"6" => '6',
                    .@"7" => '7',
                    .@"8" => '8',
                    .@"9" => '9',
                    .space => ' ',
                    .@"return" => '\n',
                    .tab => '\t',
                    .period => '.',
                    .comma => ',',
                    .semicolon => ';',
                    .slash => '/',
                    .backslash => '\\',
                    .minus => '-',
                    .equal => '=',
                    .left_bracket => '[',
                    .right_bracket => ']',
                    .quote => '\'',
                    .grave => '`',
                    else => null,
                };

                if (ascii) |ch| {
                    result.buffer[0] = ch;
                    result.len = 1;
                }

                return result;
            },
        }
    }
};

pub fn XY(comptime T: type) type {
    return struct {
        x: T,
        y: T,
    };
}

pub const MouseButtonId = enum { left, right, middle };
pub const MouseButtonState = struct {
    id: MouseButtonId,
    state: KeyState,
};
pub const Mouse = struct {
    position: XY(i32),
    down: MouseButtonsDown,
    kind: Kind,

    pub const Kind = union(enum) {
        move,
        /// A button went up or down.
        button: MouseButtonState,
        /// How far the wheel turned, in notches of a wheel. Positive y is away
        /// from the user, which scrolls up, and positive x is to the right.
        scroll: XY(f32),
    };
};
pub const MouseButtonsDown = struct {
    left: bool,
    right: bool,
    middle: bool,
};

const Field = struct {
    name: [:0]const u8,
    type: type,
};
fn makeTaggedUnion(fields: []const Field) type {
    const TagInt = std.math.IntFittingRange(0, fields.len - 1);
    var names: [fields.len][]const u8 = undefined;
    var types: [fields.len]type = undefined;
    var values: [fields.len]TagInt = undefined;
    for (fields, &names, &types, &values, 0..) |field, *name, *T, *value, i| {
        name.* = field.name;
        T.* = field.type;
        value.* = i;
    }
    const Tag = @Enum(TagInt, .exhaustive, &names, &values);
    return @Union(.auto, Tag, &names, &types, &@splat(.{}));
}

pub const WindowConfigData = struct {
    /// The thread that creates the window and services its events.
    thread: ThreadId,
    /// The window gets `.created` once it exists, and `.window_size` when its
    /// size changes. getClientSize can only be called after `.created`.
    window_size_events: bool,
    key_events: bool,
    mouse_events: bool,
    timers: union(enum) {
        none,
        one,
        type: type,
    },
    dpi_events: bool,
    /// The window gets `.destroyed` whenever it's destroyed, see DestroyedReason.
    destroyed_events: bool,
    /// An enum with a value for each text the window draws with `Draw.text`,
    /// which keeps what it can of that text between draws.
    TextId: type,
    background: Rgb8,
    dynamic_background: bool,
    win32: win32.WindowConfig,
    x11: x11.WindowConfig,

    pub fn TimerId(self: WindowConfigData) type {
        return switch (self.timers) {
            .none => noreturn,
            .one => void,
            .type => |t| {
                checkTimersType(t);
                return t;
            },
        };
    }
};

fn checkTimersType(comptime T: type) void {
    switch (@typeInfo(T)) {
        .@"enum" => |info| {
            if (info.mode != .exhaustive) @compileError("timers enum " ++ @typeName(T) ++ " must be exhaustive");
            if (info.field_names.len == 0) @compileError("cannot set timers to enum type with 0 values, use .none instead");
            if (info.field_names.len == 1) @compileError("cannot set timers to enum type with 1 value, use .one instead");
        },
        else => @compileError("unsupported timers type " ++ @typeName(T) ++ ", use an enum"),
    }
}

/// A timer's platform id: the enum field's index, not its value, after
/// platform.min_timer_id_int.
pub fn intFromTimerId(comptime Int: type, comptime TimerId: type, id: TimerId) Int {
    return switch (@typeInfo(TimerId)) {
        .void => return platform.min_timer_id_int,
        .@"enum" => switch (id) {
            inline else => |tag| platform.min_timer_id_int + comptime std.mem.findScalar(TimerId, std.meta.tags(TimerId), tag).?,
        },
        else => @compileError("unsupported TimerId type: " ++ @typeName(TimerId)),
    };
}
pub fn timerIdFromInt(comptime TimerId: type, int: anytype) TimerId {
    return switch (@typeInfo(TimerId)) {
        .void => {
            std.debug.assert(int == platform.min_timer_id_int);
            return {};
        },
        .@"enum" => std.meta.tags(TimerId)[int - platform.min_timer_id_int],
        else => @compileError("unsupported TimerId type: " ++ @typeName(TimerId)),
    };
}

pub const DestroyedReason = enum {
    /// The app called destroy. The app can't create the window again,
    /// windows are hidden to show them again later.
    app,
    /// Something other than the app destroyed it, e.g. another X11 client.
    /// The app can create the window again.
    external,
};

pub fn Callback(window_id: WindowId) type {
    return makeTaggedUnion(
        &([_]Field{
            .{ .name = "close", .type = void },
            .{ .name = "draw", .type = Draw(window_id) },
        } ++ (if (window_id.getConfig().window_size_events) [_]Field{
            .{ .name = "created", .type = void },
            .{ .name = "window_size", .type = XY(i32) },
        } else [_]Field{}) ++ (if (window_id.getConfig().key_events) [_]Field{
            .{ .name = "key", .type = Key },
        } else [_]Field{}) ++ (if (window_id.getConfig().mouse_events) [_]Field{
            .{ .name = "mouse", .type = Mouse },
        } else [_]Field{}) ++ (switch (window_id.getConfig().timers) {
            .none => [_]Field{},
            .one => [_]Field{.{ .name = "timer", .type = void }},
            .type => |t| [_]Field{.{ .name = "timer", .type = t }},
        }) ++ (if (window_id.getConfig().dpi_events) [_]Field{
            .{ .name = "dpi_change", .type = void },
        } else [_]Field{}) ++ (if (window_id.getConfig().destroyed_events) [_]Field{
            .{ .name = "destroyed", .type = DestroyedReason },
        } else [_]Field{}) ++ (if (window_id.getConfig().win32.set_cursor_callback) [_]Field{
            .{ .name = "win32_set_cursor", .type = struct { result_ref: *isize, wparam: usize, lparam: isize } },
        } else [_]Field{})),
    );
}

pub const MaybeWin32Icon = struct {
    handle: Handle,

    pub const Handle = switch (builtin.os.tag) {
        .windows => ?platform.win32.HICON,
        else => void,
    };

    pub const none: MaybeWin32Icon = switch (builtin.os.tag) {
        .windows => .{ .handle = null },
        else => .{ .handle = {} },
    };
    pub fn init(handle: Handle) MaybeWin32Icon {
        return .{ .handle = handle };
    }
};

pub fn WindowClassDefinition(window_id: WindowId) type {
    return struct {
        callback: *const fn (Callback(window_id)) void,
        win32_name: [*:0]const u16,
        macos_view: [*:0]const u8,
    };
}

pub const HWND = switch (builtin.os.tag) {
    .windows => platform.win32.HWND,
    else => *anyopaque,
};
pub const WPARAM = switch (builtin.os.tag) {
    .windows => platform.win32.WPARAM,
    else => *anyopaque,
};
pub const LPARAM = switch (builtin.os.tag) {
    .windows => platform.win32.LPARAM,
    else => *anyopaque,
};
pub const LRESULT = switch (builtin.os.tag) {
    .windows => platform.win32.LRESULT,
    else => *anyopaque,
};
const MaybeWndProc = switch (platform_kind) {
    .win32 => ?*const fn (
        hwnd: HWND,
        msg: u32,
        wparam: WPARAM,
        lparam: LPARAM,
    ) callconv(.winapi) LRESULT,
    .x11, .macos => void,
};
pub const WindowClassRuntimeConfig = struct {
    win32_icon_large: MaybeWin32Icon,
    win32_icon_small: MaybeWin32Icon,
    win32_wndproc: MaybeWndProc = switch (platform_kind) {
        .win32 => null,
        .x11, .macos => {},
    },

    pub const win32_no_icons: WindowClassRuntimeConfig = .{
        .win32_icon_large = .none,
        .win32_icon_small = .none,
    };
};

pub const WindowSizeInit = union(enum) {
    default,
    client_pixels: XY(i32),
    client_points: XY(i32),
    window_pixels: XY(i32),
    window_points: XY(i32),
};
pub const CreateWindowOptions = struct {
    title: [:0]const u8,
    size: WindowSizeInit,
    pos: ?XY(i32),
    platform: platform.CreateWindowOptions = .{},
};

pub const CreateWindowError = error{
    WriteFailed,
    OutOfIds,
};

pub const Draw = platform.Draw;

/// With runtime safety, panics when one paint draws two texts with the same
/// `TextId`. A window keeps one text per id between draws, so the second
/// would replace what was kept for the first.
pub fn TextIdCheck(comptime TextId: type) type {
    return struct {
        used: if (std.debug.runtime_safety) [count]bool else void = if (std.debug.runtime_safety) @splat(false) else {},

        const count = @typeInfo(TextId).@"enum".field_names.len;

        pub fn onText(check: *@This(), id: TextId) void {
            if (!std.debug.runtime_safety) return;
            if (check.used[@backingInt(id)]) std.debug.panic("text id .{t} was drawn twice in one paint", .{id});
            check.used[@backingInt(id)] = true;
        }
    };
}

pub const mainLoop = platform.mainLoop;
pub const quitMainLoop = platform.quitMainLoop;

pub const clear = platform.clear;
pub const text = platform.text;

// Good for checking API misuse that's likely to only ever happen during initial development
pub fn debugPanicOrUnreachable(comptime fmt: []const u8, args: anytype) noreturn {
    switch (builtin.mode) {
        .Debug => std.debug.panic(fmt, args),
        else => unreachable,
    }
}

pub fn scale(comptime T: type, value: T, s: f32) T {
    return switch (@typeInfo(T)) {
        .int => @intFromFloat(@round(@as(f32, @floatFromInt(value)) * s)),
        else => @compileError("scale does not support type " ++ @typeName(T)),
    };
}

pub const Rect = struct {
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,

    pub fn ltrb(
        left: i32,
        top: i32,
        right: i32,
        bottom: i32,
    ) Rect {
        return .{ .left = left, .top = top, .right = right, .bottom = bottom };
    }

    pub fn ltwh(
        left: i32,
        top: i32,
        width: i32,
        height: i32,
    ) Rect {
        return .{ .left = left, .top = top, .right = left + width, .bottom = top + height };
    }

    pub fn contains(self: Rect, p: XY(i32)) bool {
        return p.x >= self.left and p.x < self.right and p.y >= self.top and p.y < self.bottom;
    }
};

pub const PolygonPoint = platform.PolygonPoint;

/// Helper for managing mouse targets and button states
pub fn MouseState(comptime MouseTarget: type, comptime opt: struct {
    left: bool,
    right: bool,
    middle: bool,
}) type {
    return struct {
        maybe_interaction: ?TargetInteraction = null,

        pub const Buttons = struct {
            left: if (opt.left) KeyState else void = if (opt.left) .up else {},
            right: if (opt.right) KeyState else void = if (opt.right) .up else {},
            middle: if (opt.middle) KeyState else void = if (opt.middle) .up else {},
        };
        const TargetInteraction = struct {
            target: MouseTarget,
            buttons: Buttons = .{},
        };

        const Self = @This();

        pub fn getLeft(state: *const Self) KeyState {
            const interaction = &(state.maybe_interaction orelse return .up);
            return interaction.left;
        }
        pub fn getTarget(state: *const Self) ?MouseTarget {
            const interaction = &(state.maybe_interaction orelse return null);
            return interaction.target;
        }

        /// returns true if target has changed
        pub fn updateTarget(state: *Self, maybe_target: ?MouseTarget) bool {
            if (maybe_target) |target| {
                if (state.maybe_interaction) |*interaction| {
                    if (std.meta.eql(interaction.target, target)) return false; // no update
                }
                state.maybe_interaction = .{ .target = target };
                return true; // updated
            }
            if (null == state.maybe_interaction) return false; // no update
            state.maybe_interaction = null;
            return true; // updated
        }

        pub fn updateLeft(state: *Self, key_state: KeyState) bool {
            const interaction = &(state.maybe_interaction orelse return false);
            if (interaction.buttons.left == key_state) return false;
            interaction.buttons.left = key_state;
            return true;
        }
    };
}

/// returns a formatter that will print the enum value name if it exists,
/// otherwise, it prints a question mark followed by the value, i.e. ?(123)
pub fn fmtEnum(enum_value: anytype) FmtEnum(@TypeOf(enum_value)) {
    return .{ .value = enum_value };
}
pub fn FmtEnum(comptime T: type) type {
    return struct {
        value: T,

        const Self = @This();
        pub fn format(self: Self, writer: *std.Io.Writer) error{WriteFailed}!void {
            if (@typeInfo(T).@"enum".mode == .exhaustive) {
                try writer.print("{s}", .{@tagName(self.value)});
            } else {
                @setEvalBranchQuota(@typeInfo(T).@"enum".field_names.len);
                if (std.enums.tagName(T, self.value)) |name| {
                    try writer.print("{s}", .{name});
                } else {
                    try writer.print("?({d})", .{@backingInt(self.value)});
                }
            }
        }
    };
}
