//! Configures zin more than once in one program.

const std = @import("std");
const zin_template = @import("zin_template");

const a = zin_template.configure(.{ .ThreadId = AThreadId, .WindowId = AWindowId });
const b = zin_template.configure(.{ .ThreadId = BThreadId, .WindowId = BWindowId });
const c = zin_template.configure(.{ .ThreadId = BThreadId, .WindowId = CWindowId });
const a_with_reply = zin_template.configure(.{ .ThreadId = AThreadId, .WindowId = AWindowId, .x11_on_unhandled_reply = unhandledReply });
fn unhandledReply(flexible: u8, sequence: u16, word_count: u32) error{ ReadFailed, EndOfStream, Protocol }!void {
    _ = flexible;
    _ = sequence;
    _ = word_count;
}

const AThreadId = enum {
    ui,
    pub fn getConfig(self: AThreadId) zin_template.ThreadConfig {
        _ = self;
        return .{ .win32_direct2d = false };
    }
};
const AWindowId = enum {
    main,
    pub fn getConfig(self: AWindowId) a.WindowConfigData {
        return switch (self) {
            .main => .{
                .thread = .ui,
                .window_size_events = true,
                .key_events = true,
                .mouse_events = true,
                .dpi_events = true,
                .destroyed_events = true,
                .TextId = enum { title },
                .timers = .one,
                .background = .{ .r = 49, .g = 49, .b = 49 },
                .dynamic_background = false,
                .win32 = .{ .render = .{ .gdi = .{} } },
                .x11 = .{},
            },
        };
    }
};

const BThreadId = enum {
    first,
    second,
    pub fn getConfig(self: BThreadId) zin_template.ThreadConfig {
        _ = self;
        return .{ .win32_direct2d = true };
    }
};
const BWindowId = enum {
    left,
    right,
    pub fn getConfig(self: BWindowId) b.WindowConfigData {
        return .{
            .thread = switch (self) {
                .left => .first,
                .right => .second,
            },
            .window_size_events = false,
            .key_events = false,
            .mouse_events = false,
            .dpi_events = false,
            .destroyed_events = false,
            .TextId = enum { label, count },
            .timers = .none,
            .background = .{ .r = 0, .g = 0, .b = 0 },
            .dynamic_background = true,
            .win32 = .{ .render = .{ .direct2d = .{} } },
            .x11 = .{},
        };
    }
};

const CWindowId = enum {
    dialog,
    pub fn getConfig(self: CWindowId) c.WindowConfigData {
        _ = self;
        return .{
            .thread = .first,
            .window_size_events = false,
            .key_events = false,
            .mouse_events = false,
            .dpi_events = false,
            .destroyed_events = false,
            .TextId = enum { message },
            .timers = .none,
            .background = .{ .r = 0, .g = 0, .b = 0 },
            .dynamic_background = false,
            .win32 = .{ .render = .{ .direct2d = .{} } },
            .x11 = .{},
        };
    }
};

test "each configuration tracks its own threads" {
    a.enforceDpiAwareWin32Debug();
    try a.NSApplicationLoad();
    if (a.threadInit(.ui)) |err| std.debug.panic("{f}", .{err});
    defer a.threadDeinit(.ui);
    if (b.threadInit(.first)) |err| std.debug.panic("{f}", .{err});
    defer b.threadDeinit(.first);
}

test "configurations with the same ThreadId share its thread state" {
    if (b.threadInit(.first)) |err| std.debug.panic("{f}", .{err});
    defer c.threadDeinit(.first);
    c.platform.enforceThread(.first);
    if (b.platform_kind == .win32) {
        try std.testing.expectEqual(b.platform.d2dFactory(.first), c.platform.d2dFactory(.first));
    }
}

test "only the options a platform uses separate configurations" {
    try std.testing.expectEqual(a.platform_kind != .x11, a.platform == a_with_reply.platform);
}

test "both configurations compile" {
    std.testing.refAllDecls(a);
    std.testing.refAllDecls(b);
    std.testing.refAllDecls(c);
    inline for (comptime std.meta.tags(AWindowId)) |id| {
        refWindow(a.window(id), id.getConfig().window_size_events, id.getConfig().timers != .none);
    }
    inline for (comptime std.meta.tags(BWindowId)) |id| {
        refWindow(b.window(id), id.getConfig().window_size_events, id.getConfig().timers != .none);
    }
    inline for (comptime std.meta.tags(CWindowId)) |id| {
        refWindow(c.window(id), id.getConfig().window_size_events, id.getConfig().timers != .none);
    }
}

/// References the window functions its config enables, the others are
/// compile errors.
fn refWindow(Window: type, comptime window_size_events: bool, comptime timers: bool) void {
    _ = &Window.registerClass;
    _ = &Window.unregisterClass;
    _ = &Window.create;
    _ = &Window.destroy;
    _ = &Window.show;
    _ = &Window.hide;
    _ = &Window.foreground;
    _ = &Window.invalidate;
    if (window_size_events) _ = &Window.getClientSize;
    if (timers) {
        _ = &Window.startTimerMillis;
        _ = &Window.startTimerNanos;
    }
}
