pub fn configure(comptime options: common.ConfigureOptions) type {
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
        pub fn connect(
            thread: common.ThreadId,
            io: std.Io,
            environ: std.process.Environ,
            write_buffer: []u8,
            read_buffer: []u8,
            out_err: *ConnectError,
            connect_options: common.X11ConnectOptions,
        ) error{X11Connect}!void {
            try platform.connect(
                thread,
                options.x11_on_unhandled_reply,
                io,
                environ,
                write_buffer,
                read_buffer,
                out_err,
                connect_options,
            );
        }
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

const std = @import("std");
const common = @import("common.zig");
const platform = @import("x11.zig");
