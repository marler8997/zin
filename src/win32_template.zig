pub fn configure(comptime options: common.ConfigureOptions) type {
    _ = options;
    return struct {
        pub const win32 = platform.win32;
        pub const panic = platform.panic;
        pub const window = platform.window;
        pub const processInit = platform.processInit;
        pub const threadInit = platform.threadInit;
        pub const threadDeinit = platform.threadDeinit;
        pub const enforceThread = platform.enforceThread;
        pub const mainLoop = platform.mainLoop;
        pub const quitMainLoop = platform.quitMainLoop;
        pub const PolygonPoint = platform.PolygonPoint;
        pub const makeWndProc = platform.makeWndProc;
    };
}

const common = @import("common.zig");
const platform = @import("win32.zig");
