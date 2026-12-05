pub fn configure(comptime options: common.ConfigureOptions) type {
    _ = options;
    return struct {
        pub const panic = platform.panic;
        pub const window = platform.window;
        pub const processInit = platform.processInit;
        pub const threadInit = platform.threadInit;
        pub const threadDeinit = platform.threadDeinit;
        pub const enforceThread = platform.enforceThread;
        pub const mainLoop = platform.mainLoop;
        pub const quitMainLoop = platform.quitMainLoop;
    };
}

const common = @import("common.zig");
const platform = @import("macos.zig");
