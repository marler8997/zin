const builtin = @import("builtin");
const std = @import("std");
const build_options = @import("build_options");

const BoundedArray = @import("bounded_array.zig").BoundedArray;
pub const Rgb8 = @import("Rgb8.zig");

const win32 = @import("win32.zig");
const x11 = @import("x11.zig");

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

pub fn RuntimeSafety(comptime T: type) type {
    return struct {
        value: if (std.debug.runtime_safety) T else void,

        pub fn init(value: T) @This() {
            return .{ .value = if (std.debug.runtime_safety) value else {} };
        }
    };
}

pub const X11VisualType = switch (platform_kind) {
    .x11 => platform.x11.VisualType,
    else => void,
};
pub const X11VisualFn = fn (screen_index: u8, depth: u8, visual_index: u16, visual: *const X11VisualType) void;
pub const X11UnhandledReplyFn = fn (flexible: u8, sequence: u16, word_count: u32) error{ ReadFailed, EndOfStream, Protocol }!void;
pub const X11ConnectOptions = struct {
    on_visual: switch (platform_kind) {
        .x11 => ?*const X11VisualFn,
        .win32, .macos => void,
    },
};

pub const ConfigureOptions = struct {
    /// An enum with a tag for each thread that uses zin. It declares
    /// `fn getConfig(self: ThreadId) ThreadConfig`. A thread passes its tag to
    /// threadInit, and calls that take a thread check that they run on it.
    /// Configurations with the same ThreadId share each thread's state, so a
    /// thread calls threadInit once for all of them.
    ThreadId: type,
    /// An enum with a tag for each window. It declares
    /// `fn getConfig(self: WindowId) WindowConfigData` to configure each
    /// window at comptime.
    WindowId: type,
    /// Called for a reply to a request the app sent itself. It reads the
    /// reply through x11Source(), and its ReadFailed and EndOfStream must
    /// come from that.
    x11_on_unhandled_reply: ?*const X11UnhandledReplyFn = null,
};

pub const PanicOptions = struct {
    title: [:0]const u8,
    win32_style: @import("win32").everything.MESSAGEBOX_STYLE = .{ .ICONASTERISK = 1 },
    // TODO: add option/logic to include the stacktrace in the messagebox
};

pub const ThreadConfig = struct {
    /// The thread has direct2d windows. Its threadInit creates the Direct2D
    /// factory they share, in every configuration with this ThreadId.
    win32_direct2d: bool,
};

/// Compile error unless every tag of ThreadId has a ThreadConfig.
pub fn checkThreadConfigs(comptime ThreadId: type) void {
    for (std.enums.values(ThreadId)) |id| _ = @as(ThreadConfig, id.getConfig());
}

/// With runtime safety, remembers which OS thread called threadInit with a
/// `ThreadId` so that later use from any other thread panics.
pub fn ThreadInitCheck(comptime ThreadId: type) type {
    return struct {
        const Self = @This();

        os_thread_id: if (std.debug.runtime_safety) ?std.Thread.Id else void = if (std.debug.runtime_safety) null else {},

        pub fn onThreadInit(state: *Self, id: ThreadId) void {
            if (!std.debug.runtime_safety) return;
            if (state.os_thread_id) |os_thread_id| std.debug.panic(
                "threadInit(.{t}) was already called, on thread {d}",
                .{ id, os_thread_id },
            );
            state.os_thread_id = std.Thread.getCurrentId();
        }
        pub fn onThreadDeinit(state: *Self, id: ThreadId) void {
            if (!std.debug.runtime_safety) return;
            state.enforce(id);
            state.os_thread_id = null;
        }
        pub fn enforce(state: *const Self, id: ThreadId) void {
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
}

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

pub fn WindowConfigData(comptime ThreadId: type) type {
    return struct {
        const Self = @This();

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

        pub fn TimerId(self: Self) type {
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
}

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

pub fn Callback(comptime ThreadId: type, config: WindowConfigData(ThreadId), Draw: type) type {
    return makeTaggedUnion(
        &([_]Field{
            .{ .name = "close", .type = void },
            .{ .name = "draw", .type = Draw },
        } ++ (if (config.window_size_events) [_]Field{
            .{ .name = "created", .type = void },
            .{ .name = "window_size", .type = XY(i32) },
        } else [_]Field{}) ++ (if (config.key_events) [_]Field{
            .{ .name = "key", .type = Key },
        } else [_]Field{}) ++ (if (config.mouse_events) [_]Field{
            .{ .name = "mouse", .type = Mouse },
        } else [_]Field{}) ++ (switch (config.timers) {
            .none => [_]Field{},
            .one => [_]Field{.{ .name = "timer", .type = void }},
            .type => |t| [_]Field{.{ .name = "timer", .type = t }},
        }) ++ (if (config.dpi_events) [_]Field{
            .{ .name = "dpi_change", .type = void },
        } else [_]Field{}) ++ (if (config.destroyed_events) [_]Field{
            .{ .name = "destroyed", .type = DestroyedReason },
        } else [_]Field{}) ++ (if (config.win32.set_cursor_callback) [_]Field{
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

pub fn WindowClassDefinition(CallbackUnion: type) type {
    return struct {
        callback: *const fn (CallbackUnion) void,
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
