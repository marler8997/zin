pub const ConfigureOptions = struct {
    ThreadId: type,
    WindowId: type,
    on_unhandled_reply: ?*const common.X11UnhandledReplyFn,
};
pub fn configure(comptime options: ConfigureOptions) type {
    return struct {
        pub const x11 = platform.x11;
        pub const win32 = platform.win32;
        pub const panic = platform.panic;
        pub const PolygonPoint = platform.PolygonPoint;
        pub const Connection = platform.Connection;
        pub const ConnectError = platform.ConnectError;
        pub const PollHandle = platform.PollHandle;
        pub const poll = platform.poll;

        pub fn Callback(window_id: options.WindowId) type {
            return common.Callback(options.ThreadId, window_id.getConfig(), Draw(window_id));
        }

        pub fn Draw(window_id: options.WindowId) type {
            const config = window_id.getConfig();
            return platform.Draw(.{
                .TextId = config.TextId,
                .window_size_events = config.window_size_events,
                .dpi_events = config.dpi_events,
                .dynamic_background = config.dynamic_background,
                .background = config.background,
            });
        }

        /// The connection, only valid while connected.
        pub fn x11Connection() *Connection {
            return &global.conn.?;
        }
        fn WindowCustomState(window_id: options.WindowId) type {
            return platform.WindowCustomState(.{
                .window_size_events = window_id.getConfig().window_size_events,
                .TimerId = window_id.getConfig().TimerId(),
            });
        }
        const WindowCustomStates = blk: {
            var types: [window_count]type = undefined;
            var attrs: [window_count]std.lang.Type.Struct.FieldAttributes = undefined;
            for (&types, &attrs, std.meta.tags(options.WindowId)) |*T, *attr, window_id| {
                T.* = WindowCustomState(window_id);
                attr.* = .{ .default_value_ptr = &(WindowCustomState(window_id){}) };
            }
            break :blk @Struct(.auto, null, std.meta.fieldNames(options.WindowId), &types, &attrs);
        };
        const WindowAndTimerId = blk: {
            var types: [window_count]type = undefined;
            var attrs: [window_count]std.lang.Type.Union.FieldAttributes = undefined;
            for (&types, &attrs, std.meta.tags(options.WindowId)) |*T, *attr, window_id| {
                T.* = window_id.getConfig().TimerId();
                attr.* = .{ .@"align" = if (T.* == noreturn) 1 else null };
            }
            break :blk @Union(.auto, options.WindowId, std.meta.fieldNames(options.WindowId), &types, &attrs);
        };
        const Timeout = union(enum) {
            none,
            nanos: u64,
            expired: WindowAndTimerId,
            fn initExpired(comptime window_id: options.WindowId, timer_id: window_id.getConfig().TimerId()) Timeout {
                return switch (window_id) {
                    inline else => |case_window_id| .{ .expired = @unionInit(WindowAndTimerId, @tagName(case_window_id), timer_id) },
                };
            }
        };

        pub fn windowCustomState(comptime window_id: options.WindowId) *WindowCustomState(window_id) {
            return &@field(global.window_custom_states, @tagName(window_id));
        }

        const window_count = @typeInfo(options.WindowId).@"enum".field_names.len;

        const global = struct {
            var pinned: platform.ConnectionPinned = undefined;
            var conn: ?platform.Connection = null;

            var callbacks: [window_count]?*const anyopaque = @splat(null);
            var window_states: [window_count]platform.WindowState = @splat(.not_created);
            /// Set when a window is destroyed, to the last request sent then.
            /// Errors for the window's ids up to it are races, including after the
            /// app creates the window again.
            var race_errors_through: [window_count]?u16 = @splat(null);
            var next_queue_order: u32 = 0;
            var window_custom_states: WindowCustomStates = .{};

            fn onConnected() void {
                window_states = @splat(.not_created);
                race_errors_through = @splat(null);
                next_queue_order = 0;
                inline for (0..window_count) |window_id_int| {
                    const state = windowCustomState(@fromBackingInt(@intCast(window_id_int)));
                    state.onConnected();
                }
            }
            fn onDisconnect() void {
                window_states = @splat(.not_created);
                race_errors_through = @splat(null);
                inline for (0..window_count) |window_id_int| {
                    const state = windowCustomState(@fromBackingInt(@intCast(window_id_int)));
                    state.onDisconnect();
                }
            }
        };

        const threads = Threads(options.ThreadId);
        pub const threadInit = threads.threadInit;
        pub const threadDeinit = threads.threadDeinit;
        pub const enforceThread = threads.enforceThread;

        pub fn connect(
            thread: options.ThreadId,
            io: std.Io,
            environ: std.process.Environ,
            write_buffer: []u8,
            read_buffer: []u8,
            out_err: *ConnectError,
            connect_options: common.X11ConnectOptions,
        ) error{X11Connect}!void {
            enforceThread(thread);
            std.debug.assert(global.conn == null);
            global.conn = try platform.connect(
                &global.pinned,
                window_count,
                io,
                environ,
                write_buffer,
                read_buffer,
                out_err,
                connect_options,
            );
            global.onConnected();
        }

        /// in the order the app did things
        fn writeQueuedWindows() error{WriteFailed}!void {
            const Op = struct {
                order: u32,
                window_id: options.WindowId,
                kind: enum { create, show, foreground },
                fn lessThan(_: void, a: @This(), b: @This()) bool {
                    return a.order < b.order;
                }
            };
            var ops: [window_count * 3]Op = undefined;
            var op_count: usize = 0;
            for (&global.window_states, 0..) |*state, index| switch (state.*) {
                .not_created, .create_sent, .server_created, .server_destroyed, .destroyed => {},
                .queued => |*queued| {
                    const window_id: options.WindowId = @fromBackingInt(@intCast(index));
                    ops[op_count] = .{ .order = queued.create_order, .window_id = window_id, .kind = .create };
                    op_count += 1;
                    if (queued.show_order) |order| {
                        ops[op_count] = .{ .order = order, .window_id = window_id, .kind = .show };
                        op_count += 1;
                    }
                    if (queued.foreground_order) |order| {
                        ops[op_count] = .{ .order = order, .window_id = window_id, .kind = .foreground };
                        op_count += 1;
                    }
                },
            };
            std.sort.insertion(Op, ops[0..op_count], {}, Op.lessThan);
            for (ops[0..op_count]) |op| switch (op.window_id) {
                inline else => |window_id| switch (op.kind) {
                    .create => {
                        const queued = global.window_states[@backingInt(window_id)].queued;
                        try window(window_id).writeCreate(queued.size, queued.pos, &queued.platform);
                    },
                    .show => try window(window_id).handle().writeMap(),
                    .foreground => try window(window_id).handle().writeRaise(),
                },
            };
        }

        /// Waits for the replies to the requests connect sent, and sends the
        /// requests for the windows the app created meanwhile.
        pub fn finishSetup() !void {
            const conn = &global.conn.?;
            if (conn.status == .error_returned) @panic("the X11 connection failed, the app must disconnect");
            if (conn.state == .ready) return;
            // the socket is shut down, zin won't write anything that needs setup
            if (conn.status == .quit_requested) return;
            errdefer conn.status = .error_returned;
            if (try conn.canWrite()) conn.sink.writer.flush() catch |e| return conn.teeWriteError(e);
            while (conn.state != .ready) try readHandleMessage(conn);
        }

        fn readHandleMessage(conn: *platform.Connection) !void {
            readHandleMessageInner(conn) catch |err| switch (err) {
                error.EndOfStream => |e| return platform.connectionClosed(conn, e),
                error.ReadFailed => switch (global.pinned.socket_reader.err.?) {
                    error.ConnectionResetByPeer => |e| return platform.connectionClosed(conn, e),
                    else => |e| return e,
                },
                else => |e| return e,
            };
        }

        pub fn disconnect(thread: options.ThreadId) void {
            enforceThread(thread);
            std.debug.assert(global.conn != null);
            for (global.window_states, 0..) |state, index| switch (state) {
                .not_created, .destroyed => {},
                .queued, .create_sent, .server_created, .server_destroyed => std.debug.panic(
                    "disconnect called while window {t} exists",
                    .{@as(options.WindowId, @fromBackingInt(@intCast(index)))},
                ),
            };
            global.onDisconnect();
            global.conn.? = undefined;
            global.conn = null;

            x11.disconnect(global.pinned.socket_reader.io, global.pinned.socket_reader.stream);

            global.pinned = undefined;
        }

        const Window = struct {
            id: x11.Window,
            callback: *const anyopaque,

            pub fn destroy(self: Window) void {
                var msg: [x11.destroy_window.len]u8 = undefined;
                x11.destroy_window.serialize(&msg, self.id);
                global.connection.sendOneOrPanic(&msg);
            }
            fn writeMap(self: Window) error{WriteFailed}!void {
                if (!try global.conn.?.canWrite()) return;
                global.conn.?.sink.MapWindow(self.id) catch |e| return global.conn.?.teeWriteError(e);
            }
            fn writeUnmap(self: Window) error{WriteFailed}!void {
                if (!try global.conn.?.canWrite()) return;
                global.conn.?.sink.UnmapWindow(self.id) catch |e| return global.conn.?.teeWriteError(e);
            }
            /// Raises the window to the top of the stack. It doesn't take the input
            /// focus, which is left to the window manager.
            fn writeRaise(self: Window) error{WriteFailed}!void {
                if (!try global.conn.?.canWrite()) return;
                global.conn.?.sink.ConfigureWindow(self.id, .{ .stack_mode = .above }) catch |e| return global.conn.?.teeWriteError(e);
            }
        };

        fn nextQueueOrder() u32 {
            defer global.next_queue_order += 1;
            return global.next_queue_order;
        }

        fn onServerCreated(comptime window_id: options.WindowId) error{X11UnexpectedMessage}!void {
            const state = &global.window_states[@backingInt(window_id)];
            switch (state.*) {
                .create_sent => |size| state.* = .{ .server_created = .{ .size = size } },
                .server_created => {
                    log.err("the WM_PROTOCOLS of window {t} changed after zin set it", .{window_id});
                    return error.X11UnexpectedMessage;
                },
                // in flight when the app destroyed it
                .destroyed => return,
                // nothing else can create a window with zin's ids, and the server
                // sends nothing for a window after its DestroyNotify
                .not_created, .queued, .server_destroyed => return,
            }
            if (comptime window_id.getConfig().window_size_events) windowCallback(window_id)(.created);
        }

        fn eventWindow(x11_window: x11.Window) error{X11UnexpectedMessage}!?options.WindowId {
            const window_index = global.conn.?.windowFromX11Id(x11_window) orelse {
                log.debug("ignoring X11 event for window {} zin did not create", .{@backingInt(x11_window)});
                return null;
            };
            return switch (global.window_states[window_index]) {
                .server_created => @fromBackingInt(@intCast(window_index)),
                // the server sends the PropertyNotify that ends it before
                // anything else for the window
                .create_sent => {
                    log.err("X11 event for window {d} before the server created it", .{window_index});
                    return error.X11UnexpectedMessage;
                },
                // events still in flight when the app destroyed it
                .destroyed => null,
                // nothing else can create a window with zin's ids, and the server
                // sends nothing for a window after its DestroyNotify
                .not_created, .queued, .server_destroyed => null,
            };
        }

        /// Forgets the race marks the server is past, before they're 65536
        /// requests old.
        fn onServerSequence(sequence: u16) void {
            for (&global.race_errors_through) |*race| {
                if (race.*) |through| {
                    if (platform.sequenceBefore(&global.conn.?, through, sequence)) race.* = null;
                }
            }
        }

        /// Something other than the app destroyed the window.
        fn onServerDestroyed(comptime window_id: options.WindowId) error{WriteFailed}!void {
            const created = global.window_states[@backingInt(window_id)].server_created;
            // the pixmaps may never have been created, so their frees can fail too
            try freeWindowResources(window_id, created.presenter != null);
            global.race_errors_through[@backingInt(window_id)] = global.conn.?.sink.sequence;
            if (window_id.getConfig().destroyed_events) {
                global.window_states[@backingInt(window_id)] = .not_created;
                windowCustomState(window_id).onDestroyed();
                windowCallback(window_id)(.{ .destroyed = .external });
            } else {
                log.info("X11 window {t} was destroyed by another client (enable destroyed_events to be told)", .{window_id});
                global.window_states[@backingInt(window_id)] = .server_destroyed;
            }
        }

        /// Frees the resources zin creates with a window, which outlive it.
        fn freeWindowResources(comptime window_id: options.WindowId, has_pixmaps: bool) error{WriteFailed}!void {
            const conn = &global.conn.?;
            if (!try conn.canWrite()) return;
            if (has_pixmaps) {
                for (conn.windowPixmaps(@backingInt(window_id))) |pixmap| {
                    conn.sink.FreePixmap(pixmap) catch |e| return conn.teeWriteError(e);
                }
            }
            conn.sink.FreeGc(conn.gcFromWindow(conn.windowXid(@backingInt(window_id)))) catch |e| return conn.teeWriteError(e);
        }

        // The raw access functions call finishSetup first, so the requests the app
        // sends itself on its windows reach the server after zin creates them.
        // Requests must go through x11Sink, zin matches server messages to its
        // requests by counting them.

        /// Access the global x11 socket.
        /// This should only be called while connected (after a successfull call to connect).
        pub fn x11Socket() !std.Io.net.Socket.Handle {
            std.debug.assert(global.conn != null);
            try finishSetup();
            return global.pinned.socket_reader.stream.socket.handle;
        }

        /// Access the global request sink.
        /// This should only be called while connected (after a successfull call to connect).
        pub fn x11Sink() !*x11.RequestSink {
            std.debug.assert(global.conn != null);
            try finishSetup();
            return &global.conn.?.sink;
        }

        /// Access the global socket reader.
        /// This should only be called while connected (after a successfull call to connect).
        pub fn x11SocketReader() !*std.Io.net.Stream.Reader {
            std.debug.assert(global.conn != null);
            try finishSetup();
            return &global.pinned.socket_reader;
        }

        /// Access the global x11 Source.
        /// This should only be called while connected (after a successfull call to connect).
        pub fn x11Source() !*x11.Source {
            std.debug.assert(global.conn != null);
            try finishSetup();
            return &global.conn.?.source;
        }

        fn windowCallback(comptime window_id: options.WindowId) *const fn (Callback(window_id)) void {
            return @ptrCast(@alignCast(global.callbacks[@backingInt(window_id)].?));
        }

        pub fn window(window_id: options.WindowId) type {
            const config = window_id.getConfig();

            return struct {
                const Self = @This();

                fn handle() Window {
                    return .{
                        .id = global.conn.?.windowXid(@backingInt(window_id)),
                        .callback = global.callbacks[@backingInt(window_id)].?,
                    };
                }

                pub fn registerClass(
                    comptime def: common.WindowClassDefinition(Callback(window_id)),
                    runtime_config: common.WindowClassRuntimeConfig,
                ) void {
                    _ = runtime_config;
                    std.debug.assert(global.callbacks[@backingInt(window_id)] == null);
                    global.callbacks[@backingInt(window_id)] = @ptrCast(def.callback);
                }
                pub fn unregisterClass() void {
                    std.debug.assert(global.callbacks[@backingInt(window_id)] != null);
                    switch (state().*) {
                        .not_created, .destroyed => {},
                        .queued, .create_sent, .server_created, .server_destroyed => @panic("unregisterClass called while its window exists"),
                    }
                    global.callbacks[@backingInt(window_id)] = null;
                }
                fn state() *platform.WindowState {
                    return &global.window_states[@backingInt(window_id)];
                }
                fn panicIfErrorReturned() void {
                    if (global.conn.?.status == .error_returned) @panic("the X11 connection failed, the app must disconnect");
                }
                fn panicIfAppDoesntHave(comptime api: []const u8) void {
                    switch (state().*) {
                        .not_created => @panic(api ++ " called on a window that's not created"),
                        .destroyed => @panic(api ++ " called on a window that was destroyed"),
                        .queued, .create_sent, .server_created, .server_destroyed => {},
                    }
                }
                pub fn create(opt: common.CreateWindowOptions) common.CreateWindowError!void {
                    panicIfErrorReturned();
                    if (global.callbacks[@backingInt(window_id)] == null) @panic("create called before registerClass");
                    switch (state().*) {
                        .not_created => {},
                        .queued, .create_sent, .server_created, .server_destroyed => @panic("create called on a window that's already created"),
                        .destroyed => @panic("create called on a window the app destroyed, hide windows to show them again"),
                    }
                    _ = try global.conn.?.canWrite();
                    // the window's size depends on the DPI, which zin knows once setup is done
                    if (global.conn.?.state != .ready) {
                        state().* = .{ .queued = .{
                            .size = opt.size,
                            .pos = opt.pos,
                            .platform = opt.platform,
                            .create_order = nextQueueOrder(),
                        } };
                        return;
                    }
                    try writeCreate(opt.size, opt.pos, &opt.platform);
                }
                fn writeCreate(
                    size_init: common.WindowSizeInit,
                    pos: ?common.XY(i32),
                    x11_options: *const platform.CreateWindowOptions,
                ) error{WriteFailed}!void {
                    const bg = global.conn.?.x11FromRgb(config.background);
                    const size = platform.windowPixelSizeFromInit(size_init, global.conn.?.state.ready.dpi_scale);
                    try platform.createWindow(
                        &global.conn.?,
                        global.pinned.screen.root,
                        config.mouse_events,
                        size,
                        pos,
                        bg,
                        global.conn.?.windowXid(@backingInt(window_id)),
                        x11_options,
                    );
                    state().* = .{ .create_sent = size };
                    if (comptime window_id.getConfig().window_size_events) windowCustomState(window_id).client_size = size;
                }
                /// The window can't be created again, hide it instead to show it
                /// again later.
                pub fn destroy() void {
                    panicIfAppDoesntHave("destroy");
                    switch (state().*) {
                        .not_created, .destroyed => unreachable,
                        .queued => {},
                        // the app's own requests on it up to now are races
                        .server_destroyed => global.race_errors_through[@backingInt(window_id)] = global.conn.?.sink.sequence,
                        // only drawing makes the presenter
                        .create_sent => writeDestroy(false),
                        .server_created => |created| writeDestroy(created.presenter != null),
                    }
                    state().* = .destroyed;
                    windowCustomState(window_id).onDestroyed();
                    if (comptime window_id.getConfig().destroyed_events) windowCallback(window_id)(.{ .destroyed = .app });
                }
                fn writeDestroy(has_presenter: bool) void {
                    // status has it, mainLoop returns it
                    freeWindowResources(window_id, has_presenter) catch |err| switch (err) {
                        error.WriteFailed => {},
                    };
                    if (global.conn.?.status == .running) {
                        global.conn.?.sink.DestroyWindow(
                            global.conn.?.windowXid(@backingInt(window_id)),
                        ) catch |e| global.conn.?.setWriteError(e);
                    }
                    // requests sent before the server gets the DestroyWindow can fail
                    global.race_errors_through[@backingInt(window_id)] = global.conn.?.sink.sequence;
                }
                pub fn getClientSize() common.XY(i32) {
                    if (!window_id.getConfig().window_size_events) @compileError("getClientSize disabled because window_size_events is false");
                    panicIfAppDoesntHave("getClientSize");
                    switch (state().*) {
                        .not_created, .destroyed => unreachable,
                        .queued => @panic("getClientSize called before the window's .created callback"),
                        .create_sent => @panic("getClientSize called before the window's .created callback"),
                        .server_created, .server_destroyed => {},
                    }
                    return windowCustomState(window_id).client_size;
                }
                pub fn show() void {
                    panicIfErrorReturned();
                    panicIfAppDoesntHave("show");
                    switch (state().*) {
                        .not_created, .destroyed => unreachable,
                        .queued => |*queued| if (queued.show_order == null) {
                            queued.show_order = nextQueueOrder();
                        },
                        // status has it, mainLoop returns it
                        .create_sent, .server_created => handle().writeMap() catch |err| switch (err) {
                            error.WriteFailed => {},
                        },
                        .server_destroyed => {},
                    }
                }
                pub fn hide() void {
                    panicIfErrorReturned();
                    panicIfAppDoesntHave("hide");
                    switch (state().*) {
                        .not_created, .destroyed => unreachable,
                        .queued => |*queued| queued.show_order = null,
                        // status has it, mainLoop returns it
                        .create_sent, .server_created => handle().writeUnmap() catch |err| switch (err) {
                            error.WriteFailed => {},
                        },
                        .server_destroyed => {},
                    }
                }
                /// Raises the window to the top of the stack. It doesn't take the input
                /// focus, which is left to the window manager.
                pub fn foreground() void {
                    panicIfErrorReturned();
                    panicIfAppDoesntHave("foreground");
                    switch (state().*) {
                        .not_created, .destroyed => unreachable,
                        .queued => |*queued| queued.foreground_order = nextQueueOrder(),
                        // status has it, mainLoop returns it
                        .create_sent, .server_created => handle().writeRaise() catch |err| switch (err) {
                            error.WriteFailed => {},
                        },
                        .server_destroyed => {},
                    }
                }
                pub fn invalidate() void {
                    panicIfErrorReturned();
                    panicIfAppDoesntHave("invalidate");
                    switch (state().*) {
                        .not_created, .destroyed => unreachable,
                        // the server sends an Expose when it maps the window
                        .queued, .create_sent => {},
                        .server_created => |*created| created.damaged = true,
                        .server_destroyed => {},
                    }
                }
                pub fn startTimerMillis(id: window_id.getConfig().TimerId(), millis: u32) void {
                    startTimerNanos(id, std.time.ns_per_ms * @as(u64, millis));
                }
                pub fn startTimerNanos(id: window_id.getConfig().TimerId(), nanos: u64) void {
                    panicIfErrorReturned();
                    panicIfAppDoesntHave("startTimer");
                    const timers = &windowCustomState(window_id).timers;
                    timers[common.intFromTimerId(usize, window_id.getConfig().TimerId(), id)] = .{
                        .start = .now(global.pinned.socket_reader.io, .awake),
                        .duration_nanos = nanos,
                    };
                }
            };
        }

        fn drawWindow(comptime window_id: options.WindowId) error{WriteFailed}!enum { rendered, not_ready } {
            if (!try global.conn.?.canWrite()) return .not_ready;
            const created = &global.window_states[@backingInt(window_id)].server_created;
            const config = window_id.getConfig();
            const xid = global.conn.?.windowXid(@backingInt(window_id));

            if (created.presenter == null) {
                created.presenter = .{
                    .opcode_base = global.conn.?.state.ready.present_opcode_base,
                    .depth = global.conn.?.depth,
                    .window_id = xid,
                    .event_id = global.conn.?.windowPresentEventId(@backingInt(window_id)),
                    .pixmaps = global.conn.?.windowPixmaps(@backingInt(window_id)),
                };
                created.presenter.?.init(&global.conn.?.sink, @intCast(created.size.x), @intCast(created.size.y)) catch |e|
                    return global.conn.?.teeWriteError(e);
            }

            const back_pixmap = created.presenter.?.beginFrame() orelse return .not_ready;
            created.damaged = false;

            var text_id_check: common.TextIdCheck(config.TextId) = .{};
            windowCallback(window_id)(.{ .draw = .{
                .conn = &global.conn.?,
                .window_state = &global.window_states[@backingInt(window_id)],
                .window = xid,
                .pixmap = back_pixmap,
                .text_id_check = &text_id_check,
                .client_size = if (config.window_size_events) windowCustomState(window_id).client_size else {},
                .background = if (comptime config.dynamic_background) config.background else {},
            } });
            if (!try global.conn.?.canWrite()) return .rendered;

            switch (global.window_states[@backingInt(window_id)]) {
                .server_created => |*still_created| still_created.presenter.?.endFrame(&global.conn.?.sink) catch |e|
                    return global.conn.?.teeWriteError(e),
                // the app destroyed it while drawing
                .destroyed => {},
                .not_created, .queued, .create_sent, .server_destroyed => unreachable,
            }
            return .rendered;
        }

        /// Tells the app about server-side changes to its windows, then draws the
        /// damaged ones. Returns how many it drew.
        pub fn x11UpdateWindows() error{WriteFailed}!usize {
            var update_count: usize = 0;
            inline for (comptime std.meta.tags(options.WindowId)) |window_id| {
                // the app quit, it gets no more callbacks
                if (global.conn.?.status == .quit_requested) return update_count;
                if (window_id.getConfig().window_size_events) {
                    switch (global.window_states[@backingInt(window_id)]) {
                        .not_created, .queued, .create_sent, .server_destroyed, .destroyed => {},
                        .server_created => |created| {
                            const client_size = &windowCustomState(window_id).client_size;
                            if (client_size.x != created.size.x or client_size.y != created.size.y) {
                                client_size.* = created.size;
                                windowCallback(window_id)(.{ .window_size = created.size });
                            }
                        },
                    }
                }
                switch (global.window_states[@backingInt(window_id)]) {
                    .not_created, .queued, .create_sent, .server_destroyed, .destroyed => {},
                    .server_created => |created| if (created.damaged) switch (try drawWindow(window_id)) {
                        .rendered => update_count += 1,
                        .not_ready => {},
                    },
                }
            }
            return update_count;
        }

        fn getTimerMinTimeout(maybe_now_ref: *?std.Io.Timestamp) Timeout {
            var maybe_min_nanos: ?u64 = null;
            inline for (comptime std.meta.tags(options.WindowId)) |window_id| {
                const timers = &windowCustomState(window_id).timers;
                for (timers, 0..) |maybe_timer, timer_index| {
                    const timer = maybe_timer orelse continue;
                    const diff_nanos: u64 = @intCast(timer.start.durationTo(platform.resolveNow(global.pinned.socket_reader.io, maybe_now_ref)).toNanoseconds());
                    const TimerId = window_id.getConfig().TimerId();
                    if (diff_nanos >= timer.duration_nanos) {
                        timers[timer_index].?.start = maybe_now_ref.*.?;
                        return .initExpired(window_id, common.timerIdFromInt(TimerId, timer_index));
                    }
                    maybe_min_nanos = platform.minTimeoutNanos(maybe_min_nanos, timer.duration_nanos - diff_nanos);
                }
            }
            return if (maybe_min_nanos) |nanos| .{ .nanos = nanos } else .none;
        }

        fn drainSocket(poll_handle: platform.PollHandle) !enum { quit, handled_messages, no_messages } {
            var handled_message: bool = false;
            while (true) switch (try platform.pollSocketReader(poll_handle, &global.pinned.socket_reader, 0)) {
                // the app quit, it gets no more callbacks
                .ready => if (global.conn.?.status == .quit_requested) return .quit else {
                    try readHandleMessage(&global.conn.?);
                    handled_message = true;
                },
                .timeout, .interrupted => return if (handled_message) .handled_messages else .no_messages,
            };
        }

        pub fn mainLoop() !void {
            if (global.conn.?.status == .error_returned) @panic("the X11 connection failed, the app must disconnect");
            mainLoopInner() catch |err| {
                global.conn.?.status = .error_returned;
                return err;
            };
        }

        fn mainLoopInner() !void {
            const poll_handle: platform.PollHandle = .init();
            defer poll_handle.deinit();

            var check_windows: bool = true;
            while (true) {
                if (try global.conn.?.canWrite()) global.conn.?.sink.writer.flush() catch |e| return global.conn.?.teeWriteError(e);

                switch (try drainSocket(poll_handle)) {
                    .quit => return,
                    .handled_messages => check_windows = true,
                    .no_messages => {},
                }

                var maybe_now: ?std.Io.Timestamp = null;
                const timer: union(enum) {
                    expired: WindowAndTimerId,
                    wait_nanos: ?u64,
                } = switch (getTimerMinTimeout(&maybe_now)) {
                    .none => .{ .wait_nanos = null },
                    .nanos => |nanos| .{ .wait_nanos = nanos },
                    .expired => |expired| .{ .expired = expired },
                };

                const expired: WindowAndTimerId = blk_expired: switch (timer) {
                    .wait_nanos => |timeout_nanos| {
                        if (check_windows) {
                            _ = try x11UpdateWindows();
                            check_windows = false;
                            continue;
                        }
                        switch (try platform.pollSocketReader(poll_handle, &global.pinned.socket_reader, timeout_nanos)) {
                            .ready, .interrupted => continue,
                            .timeout => {
                                var new_now: ?std.Io.Timestamp = null;
                                break :blk_expired switch (getTimerMinTimeout(&new_now)) {
                                    .none => unreachable,
                                    .nanos => unreachable,
                                    .expired => |expired| expired,
                                };
                            },
                        }
                    },
                    .expired => |expired| expired,
                };
                switch (expired) {
                    inline else => |timer_id, window_id| switch (@typeInfo(@TypeOf(timer_id))) {
                        .void => windowCallback(window_id)(.{ .timer = {} }),
                        .@"enum" => {
                            @panic("todo");
                        },
                        else => |TimerId| @compileError("todo: handle TimerId type: " ++ @tagName(TimerId)),
                    },
                }
                check_windows = true;
            }
        }

        pub fn quitMainLoop() void {
            if (global.conn == null) @panic("quitMainLoop called while not connected");
            switch (global.conn.?.status) {
                .running => {
                    // the requests the app made before quitting, a failure doesn't matter anymore
                    global.conn.?.sink.writer.flush() catch |err| switch (err) {
                        error.WriteFailed => {},
                    };
                    global.conn.?.status = .quit_requested;
                },
                // doesn't matter anymore
                .write_failed => global.conn.?.status = .quit_requested,
                .quit_requested, .error_returned => {},
            }
            const reader = &global.pinned.socket_reader;
            reader.stream.shutdown(reader.io, .both) catch |err| switch (err) {
                error.SystemResources,
                error.NetworkDown,
                error.Unexpected,
                error.Canceled,
                => |e| std.debug.panic("shutdown failed with {s}", .{@errorName(e)}),
                error.ConnectionResetByPeer,
                error.SocketUnconnected,
                error.ConnectionAborted,
                => {},
            };
        }

        pub fn x11HandleMessage(source: *x11.Source, msg_kind: x11.ServerMsgKind) !void {
            switch (msg_kind) {
                .Error => {
                    const err = try source.read2(.Error);
                    defer onServerSequence(err.sequence);
                    switch (global.conn.?.state) {
                        .setup => |*setup| {
                            if (try platform.isNextSetupSequence(&global.conn.?, setup, err.sequence)) {
                                log.err("X11 setup request {t} failed: {f}", .{ setup.next, err });
                            } else {
                                // the app's requests wait for setup, so it's one of zin's without a reply
                                log.err("an X11 request zin sent during setup failed: {f}", .{err});
                            }
                            return error.X11SetupRequestFailed;
                        },
                        .ready => {},
                    }
                    if (platform.support_key_events and global.conn.?.keymap_sequence == err.sequence) {
                        log.err("X11 GetKeyboardMapping failed: {f}", .{err});
                        return error.X11GetKeymapFailed;
                    }
                    if (platform.support_dpi_events and global.conn.?.dpi_get_property_sequence == err.sequence) {
                        log.err("X11 GetProperty RESOURCE_MANAGER (for the DPI) failed: {f}", .{err});
                        return error.X11GetDpiFailed;
                    }
                    // only these errors name a resource in generic
                    const resource_error = switch (err.code) {
                        .window, .pixmap, .drawable, .gcontext => true,
                        else => false,
                    };
                    if (resource_error) if (global.conn.?.windowFromResource(err.generic)) |index| {
                        const window_id: options.WindowId = @fromBackingInt(@intCast(index));
                        const race = switch (global.window_states[index]) {
                            // zin sends nothing for it and the app wasn't told, so
                            // every error is for a request sent before the destroy
                            .server_destroyed => true,
                            .not_created, .queued, .create_sent, .server_created, .destroyed => if (global.race_errors_through[index]) |through|
                                !platform.sequenceBefore(&global.conn.?, through, err.sequence)
                            else
                                false,
                        };
                        if (race) {
                            log.debug("ignoring X11 error for window {t}, which was destroyed: {f}", .{ window_id, err });
                            return;
                        }
                    };
                    std.debug.panic("Unhandled X11 Error: {f}", .{err});
                },
                .Reply => {
                    const reply = try source.read2(.Reply);
                    onServerSequence(reply.sequence);

                    switch (global.conn.?.state) {
                        .setup => |*setup| {
                            if (try platform.isNextSetupSequence(&global.conn.?, setup, reply.sequence)) {
                                switch (try platform.handleSetupReply(&global.conn.?, source, reply)) {
                                    .pending => {},
                                    .done => try writeQueuedWindows(),
                                }
                                return;
                            }
                            // the app can't send requests until setup is done
                            log.err("X11 sent a reply for request {} but setup request {t} ({}) is next", .{ reply.sequence, setup.next, setup.sequences.get(setup.next) });
                            return error.X11UnexpectedMessage;
                        },
                        .ready => {},
                    }

                    if (platform.support_key_events and global.conn.?.keymap_sequence == reply.sequence) {
                        global.conn.?.keymap_sequence = null;
                        global.conn.?.state.ready.keymap = try platform.readKeymapReply(source, reply, global.conn.?.keycode_range);
                        return;
                    }
                    if (platform.support_dpi_events) {
                        if (global.conn.?.dpi_get_property_sequence) |seq| {
                            if (reply.sequence == seq) {
                                global.conn.?.dpi_get_property_sequence = null;
                                const maybe_scale = try platform.readDpiFromPropertyReply(source, reply.flexible);
                                const ready = &global.conn.?.state.ready;
                                const old = ready.dpi_scale;
                                if (maybe_scale) |scale| {
                                    ready.dpi_scale = .{ .val = scale };
                                    if (old.val != scale) {
                                        inline for (comptime std.meta.tags(options.WindowId)) |window_id| {
                                            if (global.conn.?.status == .quit_requested) return;
                                            if (window_id.getConfig().dpi_events) {
                                                switch (global.window_states[@backingInt(window_id)]) {
                                                    .not_created, .destroyed => {},
                                                    .queued, .create_sent, .server_created, .server_destroyed => windowCallback(window_id)(.dpi_change),
                                                }
                                            }
                                        }
                                    }
                                }
                                return;
                            }
                        }
                    }

                    const remaining = source.replyRemainingSize();
                    if (options.on_unhandled_reply) |func| {
                        try func(reply.flexible, reply.sequence, reply.word_count);
                        // quitMainLoop shut the socket down, the rest of the reply
                        // doesn't matter
                        if (global.conn.?.status == .quit_requested) return;
                        const new_remaining = source.replyRemainingSize();
                        if (new_remaining != remaining) {
                            try source.discardRemaining();
                            return;
                        }
                        log.info("unhandled X11 {f}", .{source.readFmtDropError()});
                    } else {
                        log.info("unhandled X11 {f} (set the x11_on_unhandled_reply configure option to handle it)", .{source.readFmtDropError()});
                    }
                    try source.discardRemaining();
                    return error.X11UnhandledReply;
                },
                inline .KeyPress, .KeyRelease => |_, kind| {
                    const event = try readEvent(source, kind);
                    const w = (try eventWindow(event.event)) orelse return;
                    switch (w) {
                        inline else => |window_id| if (window_id.getConfig().key_events) {
                            if (global.conn.?.state.ready.keymap.getKeysym(event.keycode, event.state.mod())) |keysym| {
                                windowCallback(window_id)(.{ .key = platform.keyFromX11(
                                    if (kind == .KeyPress) .down else .up,
                                    event.keycode,
                                    event.state,
                                    keysym,
                                ) });
                            } else |e| switch (e) {
                                error.KeycodeTooSmall => log.err("{t} keycode {} is too small", .{ kind, event.keycode }),
                            }
                        },
                    }
                },
                .ButtonPress => {
                    const event = try readEvent(source, .ButtonPress);
                    const w = (try eventWindow(event.event)) orelse return;
                    const pos: common.XY(i32) = .{ .x = @intCast(event.event_x), .y = @intCast(event.event_y) };
                    if (platform.mouseScrollFromMsg(event.button)) |scroll| {
                        switch (w) {
                            inline else => |window_id| if (window_id.getConfig().mouse_events) {
                                windowCallback(window_id)(.{ .mouse = .{
                                    .position = pos,
                                    .kind = .{ .scroll = scroll },
                                    .down = .{
                                        .left = event.state.button1,
                                        .right = event.state.button3,
                                        .middle = event.state.button2,
                                    },
                                } });
                            },
                        }
                        return;
                    }
                    const button_id = platform.mouseButtonFromMsg(event.button) orelse {
                        log.warn("no mapping for X11 button {} to zin (ButtonPress)", .{event.button});
                        return;
                    };
                    switch (w) {
                        inline else => |window_id| if (window_id.getConfig().mouse_events) {
                            windowCallback(window_id)(.{ .mouse = .{
                                .position = pos,
                                .kind = .{ .button = .{ .id = button_id, .state = .down } },
                                .down = .{
                                    .left = event.state.button1 or (button_id == .left),
                                    .right = event.state.button3 or (button_id == .right),
                                    .middle = event.state.button2 or (button_id == .middle),
                                },
                            } });
                        },
                    }
                },
                .ButtonRelease => {
                    const event = try readEvent(source, .ButtonRelease);
                    const w = (try eventWindow(event.event)) orelse return;
                    // the press of a wheel button is the whole event
                    if (platform.mouseScrollFromMsg(event.button) != null) return;
                    const button_id = platform.mouseButtonFromMsg(event.button) orelse {
                        log.warn("no mapping for X11 button {} to zin (ButtonRelease)", .{event.button});
                        return;
                    };
                    switch (w) {
                        inline else => |window_id| if (window_id.getConfig().mouse_events) {
                            windowCallback(window_id)(.{ .mouse = .{
                                .position = .{ .x = @intCast(event.event_x), .y = @intCast(event.event_y) },
                                .kind = .{ .button = .{ .id = button_id, .state = .up } },
                                .down = .{
                                    .left = event.state.button1 and (button_id != .left),
                                    .right = event.state.button3 and (button_id != .right),
                                    .middle = event.state.button2 and (button_id != .middle),
                                },
                            } });
                        },
                    }
                },
                .MotionNotify => {
                    const event = try readEvent(source, .MotionNotify);
                    const w = (try eventWindow(event.event)) orelse return;
                    switch (w) {
                        inline else => |window_id| if (window_id.getConfig().mouse_events) {
                            windowCallback(window_id)(.{ .mouse = .{
                                .position = .{ .x = @intCast(event.event_x), .y = @intCast(event.event_y) },
                                .kind = .move,
                                .down = .{
                                    .left = event.state.button1,
                                    .right = event.state.button3,
                                    .middle = event.state.button2,
                                },
                            } });
                        },
                    }
                },
                .Expose => {
                    const event = try readEvent(source, .Expose);
                    const w = (try eventWindow(event.window)) orelse return;
                    global.window_states[@backingInt(w)].server_created.damaged = true;
                },
                .MappingNotify => {
                    const send_event = source.sendEvent();
                    const event = try readEvent(source, .MappingNotify);
                    // only the server's says the keymap changed
                    if (send_event) return;
                    switch (event.request) {
                        .keyboard => if (platform.support_key_events) {
                            const conn = &global.conn.?;
                            // The server sends replies and events in the order it
                            // handles them, so a GetKeyboardMapping still pending was
                            // handled after this change and its reply has the new map.
                            if (conn.isSetupReplyPending(.keymap) or conn.keymap_sequence != null) return;
                            if (!try conn.canWrite()) return;
                            conn.keymap_sequence = platform.writeGetKeyboardMapping(&conn.sink, conn.keycode_range) catch |e|
                                return conn.teeWriteError(e);
                        },
                        // zin doesn't use these maps
                        .modifier, .pointer => {},
                        _ => {
                            log.err("X11 MappingNotify has unknown request {}", .{@backingInt(event.request)});
                            return error.X11UnexpectedMessage;
                        },
                    }
                },
                .UnmapNotify,
                .MapNotify,
                .ReparentNotify,
                .GravityNotify,
                .CirculateNotify,
                // zin doesn't select these, they come from another client's SendEvent
                // or from requests the app made itself
                .EnterNotify,
                .LeaveNotify,
                .FocusIn,
                .FocusOut,
                .KeymapNotify,
                .GraphicsExposure,
                .NoExposure,
                .VisibilityNotify,
                .CreateNotify,
                .MapRequest,
                .ConfigureRequest,
                .ResizeRequest,
                .CirculateRequest,
                .SelectionClear,
                .SelectionRequest,
                .SelectionNotify,
                .ColormapNotify,
                .ExtensionEvent,
                => {
                    log.debug("ignoring X11 {f}", .{source.readFmtDropError()});
                    // ensures we still discard the rest of the message if logging is disabled
                    try source.discardRemaining();
                },
                .DestroyNotify => {
                    const send_event = source.sendEvent();
                    const event = try readEvent(source, .DestroyNotify);
                    // only the server's says the window is gone
                    if (send_event) return;
                    // from StructureNotify on another window, e.g. one the app selected itself
                    if (event.event != event.window) return;
                    // the app's own destroys are filtered out here, the window is destroyed already
                    const w = (try eventWindow(event.window)) orelse return;
                    switch (w) {
                        inline else => |window_id| try onServerDestroyed(window_id),
                    }
                },
                .ClientMessage => {
                    const event = try readEvent(source, .ClientMessage);
                    const w = (try eventWindow(event.window)) orelse return;
                    const protocol = std.mem.readInt(u32, event.data[0..4], builtin.cpu.arch.endian());
                    if (event.format == 32 and event.type == global.conn.?.state.ready.wm_protocols and protocol == @backingInt(global.conn.?.state.ready.wm_delete_window)) {
                        switch (w) {
                            inline else => |window_id| windowCallback(window_id)(.close),
                        }
                    } else log.debug("ignoring X11 ClientMessage type={} format={}", .{ @backingInt(event.type), event.format });
                },
                .ConfigureNotify => {
                    const send_event = source.sendEvent();
                    const event = try readEvent(source, .ConfigureNotify);
                    // a window manager sends one when it moves the window (ICCCM
                    // 4.1.5) and zin only uses the size, which the server's has
                    if (send_event) return;
                    if (event.event != event.window) return;
                    const w = (try eventWindow(event.window)) orelse return;
                    const created = &global.window_states[@backingInt(w)].server_created;
                    if (event.width == created.size.x and event.height == created.size.y) return;
                    created.size = .{ .x = event.width, .y = event.height };
                    if (created.presenter) |*presenter| {
                        if (!try global.conn.?.canWrite()) return;
                        presenter.resize(&global.conn.?.sink, event.width, event.height) catch |e| return global.conn.?.teeWriteError(e);
                        created.damaged = true;
                    }
                },
                .GenericEvent => {
                    const event = try source.read2(.GenericEvent);
                    onServerSequence(event.sequence);
                    const present_opcode_base = switch (global.conn.?.state) {
                        .setup => {
                            log.err("GenericEvent ext_opcode={} type={} before the Present extension is known", .{ event.ext_opcode_base, event.type });
                            try source.discardRemaining();
                            return error.X11UnexpectedMessage;
                        },
                        .ready => |*ready| ready.present_opcode_base,
                    };
                    if (event.isPresentCompleteNotify(present_opcode_base)) {
                        const complete = try source.read3Full(.present_CompleteNotify);
                        const presenter = (try eventPresenter(complete.window)) orelse return;
                        if (!try presenter.handleCompleteNotify(complete)) {
                            log.err("Present CompleteNotify for window {} has an unexpected event id {}", .{ @backingInt(complete.window), complete.event_id });
                            return error.X11UnexpectedMessage;
                        }
                    } else if (event.isPresentIdleNotify(present_opcode_base)) {
                        const idle = try source.read3Full(.present_IdleNotify);
                        const presenter = (try eventPresenter(idle.window)) orelse return;
                        if (!try presenter.handleIdleNotify(idle)) {
                            log.err("Present IdleNotify for window {} has an unexpected event id {}", .{ @backingInt(idle.window), idle.event_id });
                            return error.X11UnexpectedMessage;
                        }
                    } else {
                        log.err("unexpected GenericEvent ext_opcode={} type={}", .{ event.ext_opcode_base, event.type });
                        try source.discardRemaining();
                    }
                },
                .PropertyNotify => {
                    const event = try readEvent(source, .PropertyNotify);
                    if (platform.support_dpi_events) {
                        if (@backingInt(event.window) == @backingInt(global.pinned.screen.root) and event.atom == .RESOURCE_MANAGER) {
                            // The server sends replies and events in the order it
                            // handles them, so a GetProperty still pending was handled
                            // after this change and its reply already has the new value.
                            if (global.conn.?.isSetupReplyPending(.dpi) or global.conn.?.dpi_get_property_sequence != null) return;
                            if (!try global.conn.?.canWrite()) return;
                            global.conn.?.dpi_get_property_sequence = platform.sendDpiGetProperty(&global.conn.?.sink, global.pinned.screen.root) catch |e|
                                return global.conn.?.teeWriteError(e);
                            return;
                        }
                    }
                    if (global.conn.?.windowFromX11Id(event.window)) |index| {
                        if (event.atom == global.conn.?.state.ready.wm_protocols and event.state == .new_value) {
                            switch (@as(options.WindowId, @fromBackingInt(@intCast(index)))) {
                                inline else => |window_id| try onServerCreated(window_id),
                            }
                            return;
                        }
                    }
                    log.debug("ignoring PropertyNotify: window={any} atom={any}", .{ event.window, event.atom });
                },
                // the core protocol doesn't define them and SendEvent can't send them
                .UnknownCoreEvent => {
                    log.err("Unexpected X11 {f}", .{source.readFmtDropError()});
                    try source.discardRemaining();
                    return error.X11UnexpectedMessage;
                },
            }
        }

        fn eventPresenter(x11_window: x11.Window) error{X11UnexpectedMessage}!?*x11.Presenter {
            const w = (try eventWindow(x11_window)) orelse return null;
            const created = &global.window_states[@backingInt(w)].server_created;
            if (created.presenter) |*presenter| return presenter;
            log.debug("ignoring Present event for window {t}, which has no presenter", .{w});
            return null;
        }

        fn readHandleMessageInner(conn: *platform.Connection) !void {
            const msg_kind = try conn.source.readKind();
            try x11HandleMessage(&conn.source, msg_kind);
        }

        fn readEvent(source: *x11.Source, comptime category: x11.ServerMsgCategory) !@field(x11.servermsg, @tagName(category)) {
            const event = try source.read2(category);
            onServerSequence(event.sequence);
            return event;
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

const builtin = @import("builtin");
const std = @import("std");
const common = @import("common.zig");
const platform = @import("x11.zig");

const log = std.log.scoped(.x11);
