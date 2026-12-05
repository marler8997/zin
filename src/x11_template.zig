pub fn configure(comptime options: common.ConfigureOptions) type {
    _ = options;
    return struct {
        pub const x11 = platform.x11;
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
        pub const Connection = platform.Connection;
        pub const ConnectError = platform.ConnectError;
        pub const connect = platform.connect;
        pub const disconnect = platform.disconnect;
        pub const PollHandle = platform.PollHandle;
        pub const poll = platform.poll;
        pub const finishSetup = platform.finishSetup;
        pub const global = platform.global;
        pub const x11Sink = platform.x11Sink;
        pub const x11UpdateWindows = platform.x11UpdateWindows;
        pub const x11HandleMessage = platform.x11HandleMessage;
    };
}

const common = @import("common.zig");
const platform = @import("x11.zig");
