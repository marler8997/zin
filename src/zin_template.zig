const zin_template = @This();
const builtin = @import("builtin");
const std = @import("std");
const win32 = @import("win32.zig");
const x11 = @import("x11.zig");
const common = @import("common.zig");

pub const ConfigureOptions = struct {
    /// Called for a reply to a request the app sent itself. It reads the
    /// reply through x11Source(), and its ReadFailed and EndOfStream must
    /// come from that.
    x11_on_unhandled_reply: ?*const common.X11UnhandledReplyFn = null,
};

pub fn configure(comptime options: ConfigureOptions) type {
    return struct {
        pub const platform_kind = common.platform_kind;
        pub const platform = common.platform;
        pub const X11VisualType = common.X11VisualType;
        pub const Config = zin_template.Config;
        pub const config = common.config;
        pub const L = zin_template.L;
        pub const panic = zin_template.panic;
        pub const Connection = zin_template.Connection;
        pub const window = zin_template.window;
        pub const processInit = zin_template.processInit;
        pub const threadInit = zin_template.threadInit;
        pub const threadDeinit = zin_template.threadDeinit;
        pub const X11ConnectError = zin_template.X11ConnectError;
        pub const x11Disconnect = zin_template.x11Disconnect;
        pub const UnicodeKeyboardState = zin_template.UnicodeKeyboardState;
        pub const Key = common.Key;
        pub const XY = common.XY;
        pub const MouseButtonsDown = common.MouseButtonsDown;
        pub const WindowConfigData = common.WindowConfigData;
        pub const timerIdFromInt = common.timerIdFromInt;
        pub const DestroyedReason = common.DestroyedReason;
        pub const Callback = common.Callback;
        pub const MaybeWin32Icon = common.MaybeWin32Icon;
        pub const WindowClassDefinition = common.WindowClassDefinition;
        pub const HWND = common.HWND;
        pub const WPARAM = common.WPARAM;
        pub const LPARAM = common.LPARAM;
        pub const LRESULT = common.LRESULT;
        pub const CreateWindowOptions = common.CreateWindowOptions;
        pub const mainLoop = zin_template.mainLoop;
        pub const quitMainLoop = zin_template.quitMainLoop;
        pub const text = zin_template.text;
        pub const scale = common.scale;
        pub const PolygonPoint = zin_template.PolygonPoint;
        pub const fmtEnum = zin_template.fmtEnum;

        pub const default_conn_write_size = 3000;
        pub const default_conn_read_size = 1000;

        pub const X11ConnectOptions = common.X11ConnectOptions;
        /// Connects to the X11 server on `thread`, the thread that services the
        /// connection. The connection writes through `write_buffer` and reads
        /// through `read_buffer` until x11Disconnect, so both must outlive it.
        pub fn x11Connect(
            thread: common.ThreadId,
            io: std.Io,
            environ: std.process.Environ,
            write_buffer: []u8,
            read_buffer: []u8,
            err: *zin_template.X11ConnectError,
            connect_options: common.X11ConnectOptions,
        ) error{X11Connect}!void {
            switch (common.platform_kind) {
                .x11 => try x11.connect(
                    thread,
                    options.x11_on_unhandled_reply,
                    io,
                    environ,
                    write_buffer,
                    read_buffer,
                    err,
                    connect_options,
                ),
                .win32, .macos => common.platform.enforceThread(thread),
            }
        }
    };
}

pub const Config = @import("Config.zig");
pub const L = std.unicode.utf8ToUtf16LeStringLiteral;

pub const panic = common.platform.panic;

pub const Connection = if (common.platform_kind == .x11) x11.Connection else struct {
    pub fn deinit(self: Connection, allocator: std.mem.Allocator) void {
        _ = self;
        _ = allocator;
    }
};

pub const window = common.platform.window;

pub const DpiAwarenessError = error{
    NoDpiAwareness,
    OnlySystemDpiAwareness,
};

// one-time process initialization
pub const processInit = common.platform.processInit;
pub const ThreadInitError = common.platform.ThreadInitError;
pub const threadInit = common.platform.threadInit;
pub const threadDeinit = common.platform.threadDeinit;

/// For Windows, enforces that the executable is DPI-aware.  This is supposed
/// to be configured via a manifets file embedded inside the executable so rather
/// than provide a function that enables it, instead we provide a function that
/// will enforce that it's been properly configured.
pub fn enforceDpiAware() DpiAwarenessError!void {
    if (builtin.os.tag == .windows) try win32.enforceDpiAware();
}

pub const X11ConnectError = if (common.platform_kind == .x11) x11.ConnectError else struct {
    pub fn format(err: X11ConnectError, writer: *std.Io.Writer) error{WriteFailed}!void {
        _ = err;
        _ = writer;
        unreachable;
    }
};
pub const x11Disconnect = if (common.platform_kind == .x11) x11.disconnect else disconnectNoOp;
fn disconnectNoOp(thread: common.ThreadId) void {
    common.platform.enforceThread(thread);
}

pub const ConnectionPtr = if (common.platform_kind == .x11) *Connection else void;

pub const WindowClass = common.platform.WindowClass;

pub const UnicodeKeyboardState = struct {
    array: switch (common.platform_kind) {
        .win32 => [256]u8,
        .x11, .macos => void,
    },

    pub fn init() UnicodeKeyboardState {
        return switch (common.platform_kind) {
            .win32 => {
                var result: UnicodeKeyboardState = .{ .array = undefined };
                if (0 == common.platform.win32.GetKeyboardState(&result.array)) common.platform.win32.panicWin32(
                    "GetKeyboardState",
                    common.platform.win32.GetLastError(),
                );
                return result;
            },
            .x11, .macos => .{ .array = {} },
        };
    }

    pub fn ref(self: *UnicodeKeyboardState) common.UnicodeKeyboardStateRef {
        return switch (common.platform_kind) {
            .win32 => &self.array,
            .x11, .macos => {},
        };
    }
};
pub const mainLoop = common.platform.mainLoop;
pub const quitMainLoop = common.platform.quitMainLoop;

pub const clear = common.platform.clear;
pub const text = common.platform.text;

pub const PolygonPoint = common.platform.PolygonPoint;

/// Helper for managing mouse targets and button states
pub fn MouseState(comptime MouseTarget: type, comptime opt: struct {
    left: bool,
    right: bool,
    middle: bool,
}) type {
    return struct {
        maybe_interaction: ?TargetInteraction = null,

        pub const Buttons = struct {
            left: if (opt.left) common.KeyState else void = if (opt.left) .up else {},
            right: if (opt.right) common.KeyState else void = if (opt.right) .up else {},
            middle: if (opt.middle) common.KeyState else void = if (opt.middle) .up else {},
        };
        const TargetInteraction = struct {
            target: MouseTarget,
            buttons: Buttons = .{},
        };

        const Self = @This();

        pub fn getLeft(state: *const Self) common.KeyState {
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

        pub fn updateLeft(state: *Self, key_state: common.KeyState) bool {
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
