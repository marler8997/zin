pub const ConfigureOptions = struct {
    ThreadId: type,
    WindowId: type,
};
pub fn configure(comptime options: ConfigureOptions) type {
    return struct {
        pub const panic = platform.panic;
        pub const mainLoop = platform.mainLoop;
        pub const quitMainLoop = platform.quitMainLoop;
        pub const PolygonPoint = platform.PolygonPoint;

        pub fn Callback(window_id: options.WindowId) type {
            return common.Callback(options.ThreadId, window_id.getConfig(), Draw(window_id));
        }

        pub fn Draw(window_id: options.WindowId) type {
            return platform.Draw(window_id.getConfig().TextId);
        }

        const threads = Threads(options.ThreadId);
        pub const threadInit = threads.threadInit;
        pub const threadDeinit = threads.threadDeinit;
        pub const enforceThread = threads.enforceThread;

        const window_count = @typeInfo(options.WindowId).@"enum".field_names.len;
        const global = struct {
            var classes: [window_count]?platform.AnyZinView = @splat(null);
            var windows: [window_count]?platform.NSWindow = @splat(null);
            var callbacks: [window_count]?*const anyopaque = @splat(null);
        };

        pub fn window(window_id: options.WindowId) type {
            const config = window_id.getConfig();
            _ = config;
            return struct {
                const Self = @This();

                pub fn registerClass(
                    comptime def: common.WindowClassDefinition(Callback(window_id)),
                    runtime_config: common.WindowClassRuntimeConfig,
                ) void {
                    _ = runtime_config;
                    std.debug.assert(global.classes[@backingInt(window_id)] == null);
                    const view = platform.ZinView(options.ThreadId, window_id.getConfig(), Callback(window_id), def).create();
                    global.classes[@backingInt(window_id)] = view.any();
                    global.callbacks[@backingInt(window_id)] = @ptrCast(def.callback);
                }
                pub fn unregisterClass() void {}
                pub fn create(opt: common.CreateWindowOptions) common.CreateWindowError!void {
                    std.debug.assert(global.windows[@backingInt(window_id)] == null);
                    global.windows[@backingInt(window_id)] = try platform.createWindow(
                        // global.classes[@intFromEnum(window_id)] orelse common.debugPanicOrUnreachable(
                        //     "registerClass was not called for window '{s}'",
                        //     .{@tagName(window_id)},
                        // ),
                        &opt,
                        global.classes[@backingInt(window_id)] orelse common.debugPanicOrUnreachable(
                            "registerClass was not called for window '{s}'",
                            .{@tagName(window_id)},
                        ),
                    );
                    if (comptime window_id.getConfig().window_size_events) {
                        const callback: *const fn (Callback(window_id)) void = @ptrCast(@alignCast(global.callbacks[@backingInt(window_id)].?));
                        callback(.created);
                    }
                }
                pub fn destroy() void {}
                pub fn getClientSize() common.XY(i32) {
                    const ns_window = global.windows[@backingInt(window_id)] orelse
                        @panic("getClientSize called before the window's .created callback");
                    const view = ns_window.contentView();
                    return (platform.AnyZinView{ .obj = view }).getClientSize();
                }
                pub fn show() void {
                    // createWindow already shows it, this is for a window hidden since
                    global.windows[@backingInt(window_id)].?.orderFront();
                }
                pub fn hide() void {
                    global.windows[@backingInt(window_id)].?.orderOut();
                }
                pub fn foreground() void {
                    global.windows[@backingInt(window_id)].?.makeKeyAndOrderFront();
                }
                pub fn invalidate() void {
                    const view = global.windows[@backingInt(window_id)].?.contentView();
                    return (platform.AnyZinView{ .obj = view }).setNeedsDisplay(true);
                }
                pub fn startTimerMillis(id: window_id.getConfig().TimerId(), millis: u32) void {
                    startTimerNanos(id, std.time.ns_per_ms * @as(u64, millis));
                }
                pub fn startTimerNanos(id: window_id.getConfig().TimerId(), nanos: u64) void {
                    const view = global.windows[@backingInt(window_id)].?.contentView();
                    const id_int = common.intFromTimerId(u32, window_id.getConfig().TimerId(), id);
                    (platform.AnyZinView{ .obj = view }).startTimer(id_int, nanos);
                }
            };
        }
    };
}

/// The state of each thread of ThreadId, shared by every configuration with
/// that ThreadId.
pub fn Threads(comptime ThreadId: type) type {
    common.checkThreadConfigs(ThreadId);
    return struct {
        const global = struct {
            var thread_init_checks: [@typeInfo(ThreadId).@"enum".field_names.len]common.ThreadInitCheck(ThreadId) = @splat(.{});
        };

        pub fn threadInit(id: ThreadId) ?platform.ThreadInitError {
            platform.enforceNSApplicationLoaded();
            if (std.debug.runtime_safety and 0 == platform.pthread_main_np()) std.debug.panic(
                "threadInit(.{t}) was not called on the main thread, which AppKit requires",
                .{id},
            );
            global.thread_init_checks[@backingInt(id)].onThreadInit(id);
            return null;
        }

        pub fn threadDeinit(id: ThreadId) void {
            global.thread_init_checks[@backingInt(id)].onThreadDeinit(id);
        }

        /// Panics with runtime safety unless called on the thread that called
        /// threadInit with `id`.
        pub fn enforceThread(id: ThreadId) void {
            global.thread_init_checks[@backingInt(id)].enforce(id);
        }
    };
}

const std = @import("std");
const common = @import("common.zig");
const platform = @import("macos.zig");
