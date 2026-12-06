const builtin = @import("builtin");
const std = @import("std");
const common = @import("common.zig");

pub const x11 = @import("x11");
pub const win32 = switch (builtin.os.tag) {
    .windows => @import("win32").everything,
    else => struct {},
};

const log = std.log.scoped(.x11);

threadlocal var thread_is_panicing = false;
pub fn panic(panic_opt: common.PanicOptions) type {
    return std.debug.FullPanic(struct {
        pub fn panic(
            msg: []const u8,
            ret_addr: ?usize,
        ) noreturn {
            if (builtin.os.tag == .windows) {
                if (!thread_is_panicing) {
                    thread_is_panicing = true;
                    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                    const oom_msg = "allocate error message failed";
                    const msg_z: [:0]const u8 = std.fmt.allocPrintSentinel(
                        arena.allocator(),
                        "{s}",
                        .{msg},
                        0,
                    ) catch oom_msg;
                    _ = @import("win32").everything.MessageBoxA(null, msg_z, panic_opt.title, panic_opt.win32_style);
                }
            }
            std.debug.defaultPanic(msg, ret_addr);
        }
    }.panic);
}

// 1 id for the window
// 1 id for the graphics context
// 2 ids for pixmaps (double-buffered via present extension)
// 1 id for the present event
const FixedWindowObject = enum {
    window,
    graphics_context,
    pixmap_0,
    pixmap_1,
    present_event,
};
pub const fixed_ids_per_window: comptime_int = @typeInfo(FixedWindowObject).@"enum".field_names.len;

pub const Connection = struct {
    sink: x11.RequestSink,
    /// What `sink` writes through. It holds the error of a failed write.
    socket_writer: *std.Io.net.Stream.Writer,
    source: x11.Source,
    id_range: x11.IdRange,
    window_count: u32,
    depth: x11.Depth,
    keycode_range: if (support_key_events) x11.KeycodeRange else void,

    state: union(enum) {
        setup: Setup,
        ready: Ready,
    },

    // TODO: we'll need some better mechanism for ids so we can't run out
    next_id_offset: u32 = 0,

    /// a GetProperty sent after setup's, when RESOURCE_MANAGER changed
    dpi_get_property_sequence: ?u16 = null,
    /// a GetKeyboardMapping sent after setup's, when the keymap changed
    keymap_sequence: if (support_key_events) ?u16 else void = if (support_key_events) null else {},

    status: enum {
        running,
        /// A write failed. Functions that can't return it, like show, leave
        /// it here for mainLoop to return.
        write_failed,
        /// quitMainLoop shut the socket down, zin doesn't write anymore.
        quit_requested,
        /// mainLoop or finishSetup returned an error, the app must disconnect.
        error_returned,
    } = .running,

    pub fn isSetupReplyPending(conn: *const Connection, request: SetupRequest) bool {
        return switch (conn.state) {
            .setup => |*setup| {
                var maybe_pending: ?SetupRequest = setup.next;
                while (maybe_pending) |pending| : (maybe_pending = pending.next()) {
                    if (pending == request) return true;
                }
                return false;
            },
            .ready => false,
        };
    }

    /// Whether zin sends requests: error.WriteFailed once a write failed
    /// or the app was given an error, false once the app quit.
    pub fn canWrite(conn: *const Connection) error{WriteFailed}!bool {
        return switch (conn.status) {
            .running => true,
            .quit_requested => false,
            .write_failed, .error_returned => error.WriteFailed,
        };
    }
    pub fn setWriteError(conn: *Connection, e: error{WriteFailed}) void {
        switch (e) {
            error.WriteFailed => {},
        }
        std.debug.assert(conn.status == .running);
        conn.status = .write_failed;
        log.err("write to X11 socket failed with {t}", .{conn.socket_writer.err.?});
    }
    pub fn teeWriteError(conn: *Connection, e: error{WriteFailed}) error{WriteFailed} {
        conn.setWriteError(e);
        return e;
    }

    pub fn x11FromRgb(conn: *const Connection, rgb: common.Rgb8) u32 {
        const rgb24: u24 = (@as(u24, rgb.r) << 16) | (@as(u24, rgb.g) << 8) | rgb.b;
        return conn.depth.rgbFrom24(rgb24);
    }

    pub fn windowFromX11Id(self: *const Connection, x11_window: x11.Window) ?u32 {
        const off = self.id_range.offset(@fromBackingInt(@intCast(@backingInt(x11_window)))) orelse return null;
        if (off >= self.window_count * fixed_ids_per_window) return null;
        if (off % fixed_ids_per_window != @backingInt(FixedWindowObject.window)) return null;
        return @divTrunc(off, fixed_ids_per_window);
    }
    pub fn windowFromResource(self: *const Connection, id: u32) ?u32 {
        const off = self.id_range.offset(@fromBackingInt(@intCast(id))) orelse return null;
        if (off >= self.window_count * fixed_ids_per_window) return null;
        return @divTrunc(off, fixed_ids_per_window);
    }

    pub fn windowXid(self: *const Connection, window_index: u32) x11.Window {
        return self.id_range.addAssumeCapacity(@as(u29, @intCast(window_index)) * fixed_ids_per_window + @backingInt(FixedWindowObject.window)).window();
    }
    pub fn gcFromWindow(self: *const Connection, id: x11.Window) x11.GraphicsContext {
        const off = self.id_range.offset(@fromBackingInt(@intCast(@backingInt(id)))).?;
        return self.id_range.addAssumeCapacity(off + 1).graphicsContext();
    }
    pub fn windowGc(self: *const Connection, window_index: u32) x11.GraphicsContext {
        return self.id_range.addAssumeCapacity(@as(u29, @intCast(window_index)) * fixed_ids_per_window + @backingInt(FixedWindowObject.graphics_context)).graphicsContext();
    }
    pub fn windowPixmaps(self: *const Connection, window_index: u32) [2]x11.Pixmap {
        return .{
            self.id_range.addAssumeCapacity(@as(u29, @intCast(window_index)) * fixed_ids_per_window + @backingInt(FixedWindowObject.pixmap_0)).pixmap(),
            self.id_range.addAssumeCapacity(@as(u29, @intCast(window_index)) * fixed_ids_per_window + @backingInt(FixedWindowObject.pixmap_1)).pixmap(),
        };
    }
    pub fn windowPresentEventId(self: *const Connection, window_index: u32) u32 {
        return @backingInt(self.id_range.addAssumeCapacity(@as(u29, @intCast(window_index)) * fixed_ids_per_window + @backingInt(FixedWindowObject.present_event)));
    }

    pub fn reserveId(self: *Connection) ?x11.Resource {
        const resource = self.id_range.add(@intCast(self.window_count * fixed_ids_per_window + self.next_id_offset)) orelse return null;
        self.next_id_offset += 1;
        return resource;
    }
};

pub const ThreadInitError = struct {
    pub fn format(err: ThreadInitError, writer: *std.Io.Writer) error{WriteFailed}!void {
        _ = err;
        _ = writer;
        unreachable;
    }
};

pub const ConnectError = union(enum) {
    connect_error: x11.ConnectError,
    bad_display,
    recv_error: (error{EndOfStream} || std.Io.net.Stream.Reader.Error),
    send_error: std.Io.net.Stream.Writer.Error,
    protocol_error: enum { setup, setup_dynamic, depth, id_range, id_range_capacity, keycode_range },
    cant_authenticate,
    no_screen,

    pub fn set(err: *ConnectError, value: ConnectError) error{X11Connect} {
        err.* = value;
        return error.X11Connect;
    }

    pub fn setRecv(
        err: *ConnectError,
        recv_err: error{ ReadFailed, EndOfStream },
        socket_reader: *const std.Io.net.Stream.Reader,
    ) error{X11Connect} {
        return err.set(.{ .recv_error = switch (recv_err) {
            error.ReadFailed => socket_reader.err.?,
            error.EndOfStream => error.EndOfStream,
        } });
    }

    pub fn format(err: ConnectError, writer: *std.Io.Writer) error{WriteFailed}!void {
        switch (err) {
            .bad_display => try writer.writeAll("bad DISPLAY"),
            .connect_error => |e| try writer.print("socket connect failed with {s}", .{@errorName(e)}),
            .recv_error => |e| try writer.print("socket receive failed with {s}", .{@errorName(e)}),
            .send_error => |e| try writer.print("socket send failed with {s}", .{@errorName(e)}),
            .protocol_error => |e| try writer.print("server protocol error: {s}", .{@tagName(e)}),
            .cant_authenticate => try writer.writeAll("failed to authenticate"),
            .no_screen => try writer.writeAll("server reported no screens"),
        }
    }
};

pub const ConnectionPinned = struct {
    socket_writer: std.Io.net.Stream.Writer,
    socket_reader: std.Io.net.Stream.Reader,
    setup: x11.Setup,
    screen: x11.ScreenHeader,
};

pub fn connect(
    pinned: *ConnectionPinned,
    window_count: u32,
    io: std.Io,
    environ: std.process.Environ,
    write_buffer: []u8,
    read_buffer: []u8,
    out_err: *ConnectError,
    connect_options: common.X11ConnectOptions,
) error{X11Connect}!Connection {
    errdefer pinned.* = undefined;

    var display_buf: [x11.max_display_len]u8 = undefined;
    const display = x11.getDisplay(.init(environ), &display_buf) catch |err| {
        log.err("get X11 DISPLAY failed with {t}", .{err});
        return out_err.set(.bad_display);
    };
    log.info("X11 DISPLAY {f}", .{display});
    const parsed_display = x11.parseDisplay(display) catch |err| {
        log.err("invalid X11 DISPLAY {f}: {t}", .{ display, err });
        return out_err.set(.bad_display);
    };
    const host = x11.getHost(display, &parsed_display) catch {
        log.err("invalid X11 DISPLAY {f}", .{display});
        return out_err.set(.bad_display);
    };

    pinned.socket_reader, const used_auth = blk: {
        const address, const initial_stream = x11.connect(io, &host) catch |err| {
            return out_err.set(.{ .connect_error = err });
        };
        log.info("connected to {f}", .{address});
        // takes ownership of initial_stream
        break :blk x11.draft.authenticate(
            io,
            .init(environ),
            display,
            &parsed_display,
            &host,
            &address,
            initial_stream,
            read_buffer,
            .{ .order = @atomicLoad(x11.Authenticator.Order, &global.auth_order, .monotonic) },
        ) catch |err| switch (err) {
            error.AuthRejected => return out_err.set(.cant_authenticate),
        };
    };
    @atomicStore(x11.Authenticator.Order, &global.auth_order, if (used_auth) .auth_first else .no_auth_first, .monotonic);
    errdefer x11.disconnect(io, pinned.socket_reader.stream);

    pinned.setup = x11.readSetupSuccess(&pinned.socket_reader.interface) catch |err| switch (err) {
        error.Protocol => return out_err.set(.{ .protocol_error = .setup }),
        error.ReadFailed, error.EndOfStream => |e| return out_err.setRecv(e, &pinned.socket_reader),
    };
    std.log.info("setup reply {f}", .{pinned.setup});
    var source: x11.Source = .initFinishSetup(&pinned.socket_reader.interface, &pinned.setup);

    pinned.screen = screen_blk: {
        var first_screen: ?x11.ScreenHeader = null;
        var setup_reader: x11.SetupReader = .init(&pinned.setup);
        while (setup_reader.next(&source) catch |err| switch (err) {
            error.Protocol => return out_err.set(.{ .protocol_error = .setup_dynamic }),
            error.ReadFailed, error.EndOfStream => |e| return out_err.setRecv(e, &pinned.socket_reader),
        }) |item| switch (item) {
            .vendor => |v| {
                var used = false;
                log.info("vendor '{f}'", .{source.fmtReplyData(v.len, &used)});
            },
            .format => |f| log.info(
                "format {} depth={} bpp={} scanlinepad={}",
                .{ f.index, f.format.depth, f.format.bits_per_pixel, f.format.scanline_pad },
            ),
            .screen => |s| {
                log.info("screen {} | {}", .{ s.index, s.header });
                if (s.index == 0) first_screen = s.header;
            },
            .depth => |d| log.info("screen {} | depth {} | {}", .{ d.screen_index, d.index, d.header }),
            .visual => |v| if (connect_options.on_visual) |f| f(v.screen_index, v.depth, v.index, &v.visual),
        };
        break :screen_blk first_screen orelse return out_err.set(.no_screen);
    };
    pinned.socket_writer = pinned.socket_reader.stream.writer(io, write_buffer);
    var sink: x11.RequestSink = .{ .writer = &pinned.socket_writer.interface };

    const id_range = x11.IdRange.init(pinned.setup.resource_id_base, pinned.setup.resource_id_mask) catch
        return out_err.set(.{ .protocol_error = .id_range });
    const needed_ids = window_count * fixed_ids_per_window;
    if (id_range.capacity() < needed_ids) {
        log.err("X server id range capacity {} is less than needed {}", .{ id_range.capacity(), needed_ids });
        return out_err.set(.{ .protocol_error = .id_range_capacity });
    }

    const depth = x11.Depth.init(pinned.screen.root_depth) orelse {
        log.err("unsupported screen depth {}", .{pinned.screen.root_depth});
        return out_err.set(.{ .protocol_error = .depth });
    };

    const keycode_range = if (support_key_events) x11.KeycodeRange.init(
        pinned.setup.min_keycode,
        pinned.setup.max_keycode,
    ) catch |err| switch (err) {
        error.Protocol => return out_err.set(.{ .protocol_error = .keycode_range }),
    } else {};

    // don't wait on replies here, over a remote connection each one is a round trip
    const setup_sequences = writeFlushConnectRequests(&sink, keycode_range, pinned.screen.root) catch
        return out_err.set(.{ .send_error = pinned.socket_writer.err.? });

    return .{
        .sink = sink,
        .socket_writer = &pinned.socket_writer,
        .source = source,
        .id_range = id_range,
        .window_count = window_count,
        .depth = depth,
        .keycode_range = keycode_range,
        .state = .{ .setup = .{
            .next = .first,
            .sequences = setup_sequences,
            .received = .{
                .present_opcode_base = undefined,
                .wm_protocols = undefined,
                .wm_delete_window = undefined,
                .keymap = undefined,
                .dpi_scale = if (support_dpi_events) undefined else .{ .val = {} },
            },
        } },
    };
}

/// Replies to the requests connect sends, received in SetupRequest.next order.
const Setup = struct {
    next: SetupRequest,
    sequences: std.EnumArray(SetupRequest, u16),
    /// the fields of the requests before next are set
    received: Ready,
};

/// What zin knows once every setup reply is received.
const Ready = struct {
    present_opcode_base: u8,
    /// The window manager's protocol for asking a window to close: windows
    /// list WM_DELETE_WINDOW in their WM_PROTOCOLS, and get a ClientMessage
    /// with it instead of being killed.
    wm_protocols: x11.Atom,
    wm_delete_window: x11.Atom,
    keymap: if (support_key_events) x11.keymap.Full else void,
    dpi_scale: DpiScale,
};

const SetupRequest = enum {
    present_extension,
    wm_protocols_atom,
    wm_delete_window_atom,
    keymap,
    dpi,

    pub const first: SetupRequest = .present_extension;
    fn next(request: SetupRequest) ?SetupRequest {
        return switch (request) {
            .present_extension => .wm_protocols_atom,
            .wm_protocols_atom => .wm_delete_window_atom,
            .wm_delete_window_atom => if (support_key_events) .keymap else if (support_dpi_events) .dpi else null,
            .keymap => if (support_dpi_events) .dpi else null,
            .dpi => null,
        };
    }
};

/// Writes and flushes the setup requests, returning their sequences.
pub fn writeFlushConnectRequests(
    sink: *x11.RequestSink,
    keycode_range: if (support_key_events) x11.KeycodeRange else void,
    root: x11.Window,
) error{WriteFailed}!std.EnumArray(SetupRequest, u16) {
    var sequences: std.EnumArray(SetupRequest, u16) = .initUndefined();
    var maybe_request: ?SetupRequest = .first;
    while (maybe_request) |request| : (maybe_request = request.next()) {
        sequences.set(request, switch (request) {
            .present_extension => blk: {
                try sink.QueryExtension(x11.present.name);
                break :blk sink.sequence;
            },
            .wm_protocols_atom => blk: {
                try sink.InternAtom(.{ .only_if_exists = false, .name = .initComptime("WM_PROTOCOLS") });
                break :blk sink.sequence;
            },
            .wm_delete_window_atom => blk: {
                try sink.InternAtom(.{ .only_if_exists = false, .name = .initComptime("WM_DELETE_WINDOW") });
                break :blk sink.sequence;
            },
            .keymap => if (support_key_events) try writeGetKeyboardMapping(sink, keycode_range) else unreachable,
            .dpi => if (support_dpi_events) blk: {
                // Select PropertyChange events on the root window so we get PropertyNotify
                // when RESOURCE_MANAGER changes (e.g. via xrdb).
                try sink.ChangeWindowAttributes(root, .{
                    .event_mask = .{ .PropertyChange = 1 },
                });
                break :blk try sendDpiGetProperty(sink, root);
            } else unreachable,
        });
    }
    try sink.writer.flush();
    return sequences;
}

pub fn writeGetKeyboardMapping(sink: *x11.RequestSink, keycode_range: x11.KeycodeRange) error{WriteFailed}!u16 {
    try sink.GetKeyboardMapping(keycode_range.min, keycode_range.count());
    return sink.sequence;
}

/// Whether a reply or error with this sequence is for the setup request zin
/// expects next. An error for an earlier request is for one without a reply.
pub fn isNextSetupSequence(conn: *const Connection, setup: *const Setup, sequence: u16) error{X11UnexpectedMessage}!bool {
    const expected = setup.sequences.get(setup.next);
    if (sequence == expected) return true;
    if (sequenceBefore(conn, expected, sequence)) {
        log.err("X11 sent a reply or error for request {} before the one for setup request {t} ({})", .{ sequence, setup.next, expected });
        return error.X11UnexpectedMessage;
    }
    return false;
}

pub fn handleSetupReply(conn: *Connection, source: *x11.Source, reply: x11.servermsg.Reply) !enum { pending, done } {
    switch (conn.state.setup.next) {
        .present_extension => {
            const ext_reply, _ = try source.readReplyFull(reply, .QueryExtension);
            const ext = try x11.Extension.init(ext_reply) orelse {
                log.err("X server doesn't have the {s} extension, which zin requires", .{x11.present.name.nativeSlice()});
                return error.X11PresentNotAvailable;
            };
            log.info("extension '{s}': {}", .{ x11.present.name.nativeSlice(), ext });
            conn.state.setup.received.present_opcode_base = ext.opcode_base;
        },
        .wm_protocols_atom => {
            const atom_reply, _ = try source.readReplyFull(reply, .InternAtom);
            conn.state.setup.received.wm_protocols = atom_reply.atom;
        },
        .wm_delete_window_atom => {
            const atom_reply, _ = try source.readReplyFull(reply, .InternAtom);
            conn.state.setup.received.wm_delete_window = atom_reply.atom;
        },
        .keymap => if (support_key_events) {
            conn.state.setup.received.keymap = try readKeymapReply(source, reply, conn.keycode_range);
        } else unreachable,
        .dpi => if (support_dpi_events) {
            const maybe_scale = try readDpiFromPropertyReply(source, reply.flexible);
            conn.state.setup.received.dpi_scale = .{ .val = maybe_scale orelse 1.0 };
        } else unreachable,
    }
    conn.state.setup.next = conn.state.setup.next.next() orelse {
        // copied first, setup is in the union being overwritten
        const ready = conn.state.setup.received;
        conn.state = .{ .ready = ready };
        log.debug("X11 setup done", .{});
        return .done;
    };
    return .pending;
}

pub fn readKeymapReply(source: *x11.Source, reply: x11.servermsg.Reply, keyrange: x11.KeycodeRange) !x11.keymap.Full {
    const keysyms_per_keycode = reply.flexible;
    try source.replyDiscard(24);
    const expected_size = @as(u35, keyrange.count()) * @as(u35, keysyms_per_keycode) * 4;
    const remaining_size = source.replyRemainingSize();
    if (remaining_size != expected_size) {
        log.err("expected GetKeyboardMapping reply to be {} bytes but got {}", .{ expected_size, remaining_size });
        try source.discardRemaining();
        return error.X11UnexpectedMessage;
    }
    var keymap: x11.keymap.Full = .initVoid();
    for (keyrange.min..@as(usize, keyrange.max) + 1) |keycode| {
        for (0..keysyms_per_keycode) |index| {
            const keysym_u32 = try source.takeReplyInt(u32);
            if (index < 4) {
                keymap.array[keycode - 8][index] = @fromBackingInt(keysym_u32);
            }
        }
    }
    std.debug.assert(source.replyRemainingSize() == 0);
    return keymap;
}

pub fn connectionClosed(conn: *const Connection, reason: error{ EndOfStream, ConnectionResetByPeer }) error{X11ConnectionClosed}!void {
    // quitMainLoop shut the socket down
    if (conn.status == .quit_requested) return;
    log.err("X11 connection closed by the server{s} ({t})", .{
        if (conn.state == .setup) " before setup was done" else "",
        reason,
    });
    return error.X11ConnectionClosed;
}

const xft_dpi_prefix = "Xft.dpi:";

/// The longest Xft.dpi line accepted, after the whitespace that's skipped,
/// a power of 2 minus 1 so XftDpiIndex uses all its bits.
const max_xft_dpi_line_len = 63;
/// Outside these zin's window sizes overflow or round to 0, real ones are
/// 72 to 288.
const min_xft_dpi = 24;
const max_xft_dpi = 960;
const XftDpiIndex = std.math.IntFittingRange(0, max_xft_dpi_line_len);

const XftDpiResult = union(enum) {
    ok: f32,
    not_found,
    err: XftDpiError,
};
const XftDpiError = union(enum) {
    /// the line didn't fit in the line buffer, this is its start
    too_long: XftDpiText,
    not_a_number: XftDpiText,
    out_of_range: XftDpiText,

    /// `line_buf` is the one readXftDpi got
    fn fmt(err: XftDpiError, line_buf: []const u8) Fmt {
        return .{ .err = err, .line_buf = line_buf };
    }
    const Fmt = struct {
        err: XftDpiError,
        line_buf: []const u8,
        pub fn format(f: Fmt, writer: *std.Io.Writer) error{WriteFailed}!void {
            switch (f.err) {
                .too_long => |text| try writer.print(
                    "its line is longer than {} bytes: '{f}...'",
                    .{ max_xft_dpi_line_len, std.zig.fmtString(f.line_buf[text.start..text.limit]) },
                ),
                .not_a_number => |text| try writer.print("'{f}' isn't a number", .{std.zig.fmtString(f.line_buf[text.start..text.limit])}),
                .out_of_range => |text| try writer.print(
                    "'{f}' isn't between {} and {}",
                    .{ std.zig.fmtString(f.line_buf[text.start..text.limit]), min_xft_dpi, max_xft_dpi },
                ),
            }
        }
    };
};
const XftDpiText = struct { start: XftDpiIndex, limit: XftDpiIndex };

/// Reads a resource database value of `len` bytes up to its Xft.dpi line,
/// keeping only the current line, so the value can be bigger than the read
/// buffer. The caller discards the rest of the reply.
fn readXftDpi(
    source: *x11.Source,
    len: u35,
    line_buf: *[max_xft_dpi_line_len]u8,
) error{ ReadFailed, EndOfStream }!XftDpiResult {
    var line_len: XftDpiIndex = 0;
    var line_overflow = false;
    var remaining = len;
    while (remaining > 0) {
        const chunk = try source.takeReply(@min(remaining, source.reader.buffer.len));
        remaining -= @intCast(chunk.len);
        for (chunk) |c| {
            if (c == '\n') {
                if (parseXftDpiLine(line_buf[0..line_len], line_overflow)) |result| return result;
                line_len = 0;
                line_overflow = false;
            } else if ((c == ' ' or c == '\t') and (line_len == 0 or line_len == xft_dpi_prefix.len)) {
                // whitespace before the name or the value, not stored so it
                // doesn't count against the line buffer
            } else if (line_len < line_buf.len) {
                line_buf[line_len] = c;
                line_len += 1;
            } else {
                line_overflow = true;
            }
        }
    }
    // the last line may not end with a newline
    if (line_len > 0) if (parseXftDpiLine(line_buf[0..line_len], line_overflow)) |result| return result;
    return .not_found;
}

/// null if it isn't the Xft.dpi line, `overflow` means it didn't fit in `line`
fn parseXftDpiLine(line: []const u8, overflow: bool) ?XftDpiResult {
    if (!std.mem.startsWith(u8, line, xft_dpi_prefix)) return null;
    if (overflow) return .{ .err = .{ .too_long = .{ .start = 0, .limit = @intCast(line.len) } } };
    const value_str = std.mem.trimEnd(u8, line[xft_dpi_prefix.len..], " \t\r\x00");
    const value: XftDpiText = .{ .start = xft_dpi_prefix.len, .limit = @intCast(xft_dpi_prefix.len + value_str.len) };
    const dpi = std.fmt.parseFloat(f32, value_str) catch |err| switch (err) {
        error.InvalidCharacter => return .{ .err = .{ .not_a_number = value } },
    };
    if (!(dpi >= min_xft_dpi and dpi <= max_xft_dpi)) return .{ .err = .{ .out_of_range = value } };
    return .{ .ok = dpi };
}

/// Reads the whole GetProperty reply for RESOURCE_MANAGER and parses Xft.dpi
/// from it. Returns the DPI scale factor, 1 (96 DPI) without Xft.dpi, or null
/// if its value can't be used.
pub fn readDpiFromPropertyReply(source: *x11.Source, value_format: u8) error{ ReadFailed, EndOfStream, Protocol }!?f32 {
    const prop_header = try source.read3Header(.GetProperty);
    const maybe_dpi: ?f32 = blk: {
        // the property doesn't exist, e.g. nothing ran xrdb
        if (value_format == 0) {
            log.debug("no RESOURCE_MANAGER, using 96 DPI", .{});
            break :blk 96;
        }
        if (prop_header.type != .STRING or value_format != 8) {
            log.err("RESOURCE_MANAGER has type {} format {} instead of STRING format 8", .{ @backingInt(prop_header.type), value_format });
            break :blk null;
        }
        if (prop_header.value_size_in_format_units > source.replyRemainingSize()) {
            log.err(
                "RESOURCE_MANAGER value is {} bytes but the reply only has {}",
                .{ prop_header.value_size_in_format_units, source.replyRemainingSize() },
            );
            return error.Protocol;
        }
        var line_buf: [max_xft_dpi_line_len]u8 = undefined;
        switch (try readXftDpi(source, prop_header.value_size_in_format_units, &line_buf)) {
            .ok => |dpi| break :blk dpi,
            .not_found => {
                log.debug("no Xft.dpi in RESOURCE_MANAGER, using 96 DPI", .{});
                break :blk 96;
            },
            .err => |err| {
                log.err("can't use Xft.dpi from RESOURCE_MANAGER: {f}", .{err.fmt(&line_buf)});
                break :blk null;
            },
        }
    };
    try source.discardRemaining();
    const dpi = maybe_dpi orelse return null;
    const scale = dpi / 96.0;
    log.debug("DPI={d:.2} scale={d:.2}", .{ dpi, scale });
    return scale;
}

pub fn sendDpiGetProperty(sink: *x11.RequestSink, root: x11.Window) error{WriteFailed}!u16 {
    try sink.GetProperty(root, .{
        .property = .RESOURCE_MANAGER,
        .type = .STRING,
        .offset = 0,
        // all of it, readXftDpi reads it a line at a time
        .len = std.math.maxInt(u32),
        .delete = false,
    });
    return sink.sequence;
}

// !!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!
// TODO: this shouldn't be hardcoded, instead, it should be based on the app config
pub const support_key_events = true;
pub const support_dpi_events = true;
const DpiScale = struct {
    val: if (support_dpi_events) f32 else void,
    pub fn scale(d: DpiScale, comptime T: type, value: T) T {
        return if (support_dpi_events) common.scale(T, value, d.val) else value;
    }
};

pub const WindowConfig = struct {};

pub const WindowClass = struct {
    callback: *const anyopaque,
    pub fn unregister(self: WindowClass) void {
        _ = self;
    }
};

pub const min_timer_id_int = 0;

pub const global = struct {
    /// Only accessed atomically.
    var auth_order: x11.Authenticator.Order = .auth_first;
};

fn timerCount(comptime TimerId: type) usize {
    return switch (@typeInfo(TimerId)) {
        .noreturn => 0,
        .void => 1,
        .@"enum" => |info| info.field_names.len,
        else => @compileError("unsupported TimerId type: " ++ @typeName(TimerId)),
    };
}

/// The app has the window while it's queued, create_sent, server_created or
/// server_destroyed. The server has it while it's server_created, and maybe
/// while it's create_sent.
///
/// A window the app destroys stays destroyed until the app disconnects:
/// events for it can still be in flight, and its X11 ids are never reused.
/// A window something else destroys goes back to not_created once the app
/// is told, and the app can create it again. zin got its DestroyNotify by
/// then, the last event the server sends for it, so only errors for
/// requests zin sent earlier can still arrive, see race_errors_through.
pub const WindowState = union(enum) {
    not_created,
    queued: QueuedWindow,
    /// zin sent CreateWindow and waits for the PropertyNotify of the
    /// WM_PROTOCOLS it sets, which says the server created the window. The
    /// app gets `.created` then. It holds the size zin created it with.
    create_sent: common.XY(i32),
    server_created: CreatedWindow,
    /// something else destroyed it and the app doesn't have destroyed_events
    server_destroyed,
    destroyed,
};
const QueuedWindow = struct {
    size: common.WindowSizeInit,
    pos: ?common.XY(i32),
    platform: CreateWindowOptions,
    create_order: u32,
    show_order: ?u32 = null,
    foreground_order: ?u32 = null,
};
const CreatedWindow = struct {
    size: common.XY(i32),
    damaged: bool = false,
    presenter: ?x11.Presenter = null,
};

/// Whether request `a` was sent before request `b`. Sequences are 16 bits
/// and wrap, so both are measured back from the last request sent, which
/// is right while they're within 65536 requests of it.
pub fn sequenceBefore(conn: *const Connection, a: u16, b: u16) bool {
    const last = conn.sink.sequence;
    return (last -% a) > (last -% b);
}

pub const WindowCustomStateConfig = struct {
    window_size_events: bool,
    TimerId: type,
};

pub fn WindowCustomState(config: WindowCustomStateConfig) type {
    return struct {
        client_size: if (config.window_size_events)
            common.XY(i32)
        else
            void = if (config.window_size_events)
            .{ .x = 0, .y = 0 }
        else {},
        timers: [timer_count]?Timer = @splat(null),

        pub const timer_count = timerCount(config.TimerId);

        const Self = @This();
        pub fn onConnected(self: *Self) void {
            self.* = .{};
        }
        pub fn onDisconnect(self: *Self) void {
            self.* = .{};
        }
        pub fn onDestroyed(self: *Self) void {
            self.* = .{};
        }
    };
}
const Timer = struct {
    start: std.Io.Timestamp,
    duration_nanos: u64,
};

pub fn windowPixelSizeFromInit(init: common.WindowSizeInit, dpi_scale: DpiScale) common.XY(i32) {
    return switch (init) {
        .default => @panic("todo"),
        // !!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!
        // TODO: the client size is not right
        .client_pixels => |s| s,
        .client_points => |s| .{
            .x = dpi_scale.scale(i32, s.x),
            .y = dpi_scale.scale(i32, s.y),
        },
        .window_pixels => |s| s,
        .window_points => |s| .{
            .x = dpi_scale.scale(i32, s.x),
            .y = dpi_scale.scale(i32, s.y),
        },
    };
}

pub const CreateWindowOptions = struct {
    depth: u8 = 0, // 0 means copy_from_parent
    border_width: u16 = 0, // not sure what this is
    class: x11.window.Class = .input_output,
    visual: x11.Visual = .copy_from_parent,
    // the rest are also optional values in the underlying X11 CreateWindow request
    bg_pixmap: x11.window.BgPixmap = .none,
    border_pixmap: x11.window.BorderPixmap = .copy_from_parent,
    border_pixel: ?u32 = null,
    bit_gravity: x11.BitGravity = .north_west,
    win_gravity: x11.WinGravity = .north_west,
    backing_store: x11.window.BackingStore = .not_useful,
    backing_planes: u32 = 0xffffffff,
    backing_pixel: u32 = 0,
    override_redirect: bool = false,
    save_under: bool = false,
    dont_propagate: u32 = 0,
    colormap: x11.Colormap = .copy_from_parent,
    cursor: x11.Cursor = .none,
};

pub fn createWindow(
    conn: *Connection,
    root: x11.Window,
    mouse_events: bool,
    size: common.XY(i32),
    maybe_pos: ?common.XY(i32),
    bg: u32,
    id: x11.Window,
    opt: *const CreateWindowOptions,
) error{WriteFailed}!void {
    if (!try conn.canWrite()) return;
    conn.sink.CreateWindow(.{
        .window_id = id,
        .parent_window_id = root,
        .depth = opt.depth,
        .x = if (maybe_pos) |*p| clampFromI32(i16, p.x) else 0,
        .y = if (maybe_pos) |*p| clampFromI32(i16, p.y) else 0,
        .width = clampFromI32(u16, size.x),
        .height = clampFromI32(u16, size.y),
        .border_width = opt.border_width,
        .class = opt.class,
        .visual_id = opt.visual,
    }, .{
        .bg_pixmap = opt.bg_pixmap,
        .bg_pixel = bg,
        .border_pixmap = opt.border_pixmap,
        .border_pixel = opt.border_pixel,
        .bit_gravity = opt.bit_gravity,
        .win_gravity = opt.win_gravity,
        .backing_store = opt.backing_store,
        .backing_planes = opt.backing_planes,
        .backing_pixel = opt.backing_pixel,
        .override_redirect = opt.override_redirect,
        .save_under = opt.save_under,
        .event_mask = .{
            .KeyPress = 1,
            .KeyRelease = 1,
            .ButtonPress = if (mouse_events) 1 else 0,
            .ButtonRelease = if (mouse_events) 1 else 0,
            // .EnterWindow = if (mouse_events) 1 else 0,
            // .LeaveWindow = if (mouse_events) 1 else 0,
            .PointerMotion = if (mouse_events) 1 else 0,
            .Exposure = 1,
            // CirculateNotify, ConfigureNotify, DestroyNotify, GravityNotify,
            // MapNotify, ReparentNotify and UnmapNotify, zin needs DestroyNotify
            // and ConfigureNotify for every window
            .StructureNotify = 1,
            // the PropertyNotify for WM_PROTOCOLS says the server created the window
            .PropertyChange = 1,
        },
        .dont_propagate = opt.dont_propagate,
        .colormap = opt.colormap,
        .cursor = opt.cursor,
    }) catch |e| return conn.teeWriteError(e);
    conn.sink.ChangeProperty(
        .replace,
        id,
        conn.state.ready.wm_protocols,
        .ATOM,
        u32,
        .init(&[_]u32{@backingInt(conn.state.ready.wm_delete_window)}, 1),
    ) catch |e| return conn.teeWriteError(e);
    conn.sink.CreateGc(
        conn.gcFromWindow(id),
        id.drawable(),
        .{
            .background = bg,
            .foreground = 0x224477bb,
        },
    ) catch |e| return conn.teeWriteError(e);
}

pub fn clampFromI32(comptime T: type, i: i32) T {
    if (i > std.math.maxInt(T)) return std.math.maxInt(T);
    if (i < std.math.minInt(T)) return std.math.minInt(T);
    return @intCast(i);
}

pub const VirtualKey = enum(u32) {
    backspace = @backingInt(x11.charset.Combined.kbd_backspace_back_space_back_char),
    tab = @backingInt(x11.charset.Combined.kbd_tab),
    @"return" = @backingInt(x11.charset.Combined.kbd_return_enter),

    shift_left = @backingInt(x11.charset.Combined.kbd_left_shift),
    shift_right = @backingInt(x11.charset.Combined.kbd_right_shift),
    control_left = @backingInt(x11.charset.Combined.kbd_left_control),
    control_right = @backingInt(x11.charset.Combined.kbd_right_control),
    alt_left = @backingInt(x11.charset.Combined.kbd_left_alt),
    alt_right = @backingInt(x11.charset.Combined.kbd_right_alt),
    pause = @backingInt(x11.charset.Combined.kbd_pause_hold),
    caps_lock = @backingInt(x11.charset.Combined.kbd_caps_lock),
    escape = @backingInt(x11.charset.Combined.kbd_escape),
    page_up = @backingInt(x11.charset.Combined.kbd_page_up),
    page_down = @backingInt(x11.charset.Combined.kbd_page_down),
    end = @backingInt(x11.charset.Combined.kbd_end_eol),
    home = @backingInt(x11.charset.Combined.kbd_home),
    left = @backingInt(x11.charset.Combined.kbd_left),
    up = @backingInt(x11.charset.Combined.kbd_up),
    right = @backingInt(x11.charset.Combined.kbd_right),
    down = @backingInt(x11.charset.Combined.kbd_down),
    print_screen = @backingInt(x11.charset.Combined._3170__3270_printscreen),
    insert = @backingInt(x11.charset.Combined.kbd_insert_insert_here),
    delete = @backingInt(x11.charset.Combined.kbd_delete_rubout),
    super_left = @backingInt(x11.charset.Combined.kbd_left_super),
    super_right = @backingInt(x11.charset.Combined.kbd_right_super),

    numpad0 = @backingInt(x11.charset.Combined.kbd_keypad_digit_zero),
    numpad1 = @backingInt(x11.charset.Combined.kbd_keypad_digit_one),
    numpad2 = @backingInt(x11.charset.Combined.kbd_keypad_digit_two),
    numpad3 = @backingInt(x11.charset.Combined.kbd_keypad_digit_three),
    numpad4 = @backingInt(x11.charset.Combined.kbd_keypad_digit_four),
    numpad5 = @backingInt(x11.charset.Combined.kbd_keypad_digit_five),
    numpad6 = @backingInt(x11.charset.Combined.kbd_keypad_digit_six),
    numpad7 = @backingInt(x11.charset.Combined.kbd_keypad_digit_seven),
    numpad8 = @backingInt(x11.charset.Combined.kbd_keypad_digit_eight),
    numpad9 = @backingInt(x11.charset.Combined.kbd_keypad_digit_nine),

    multiply = @backingInt(x11.charset.Combined.kbd_keypad_multiplication_sign_asterisk),
    add = @backingInt(x11.charset.Combined.kbd_keypad_plus_sign),
    separator = @backingInt(x11.charset.Combined.kbd_keypad_separator_comma),
    subtract = @backingInt(x11.charset.Combined.kbd_keypad_minus_sign_hyphen),
    decimal = @backingInt(x11.charset.Combined.kbd_keypad_decimal_point_period),

    f1 = @backingInt(x11.charset.Combined.kbd_f1),
    f2 = @backingInt(x11.charset.Combined.kbd_f2),
    f3 = @backingInt(x11.charset.Combined.kbd_f3),
    f4 = @backingInt(x11.charset.Combined.kbd_f4),
    f5 = @backingInt(x11.charset.Combined.kbd_f5),
    f6 = @backingInt(x11.charset.Combined.kbd_f6),
    f7 = @backingInt(x11.charset.Combined.kbd_f7),
    f8 = @backingInt(x11.charset.Combined.kbd_f8),
    f9 = @backingInt(x11.charset.Combined.kbd_f9),
    f10 = @backingInt(x11.charset.Combined.kbd_f10),
    f11 = @backingInt(x11.charset.Combined.kbd_f11_l1),
    f12 = @backingInt(x11.charset.Combined.kbd_f12_l2),
    f13 = @backingInt(x11.charset.Combined.kbd_f13_l3),
    f14 = @backingInt(x11.charset.Combined.kbd_f14_l4),
    f15 = @backingInt(x11.charset.Combined.kbd_f15_l5),
    f16 = @backingInt(x11.charset.Combined.kbd_f16_l6),
    f17 = @backingInt(x11.charset.Combined.kbd_f17_l7),
    f18 = @backingInt(x11.charset.Combined.kbd_f18_l8),
    f19 = @backingInt(x11.charset.Combined.kbd_f19_l9),
    f20 = @backingInt(x11.charset.Combined.kbd_f20_l10),
    f21 = @backingInt(x11.charset.Combined.kbd_f21_r1),
    f22 = @backingInt(x11.charset.Combined.kbd_f22_r2),
    f23 = @backingInt(x11.charset.Combined.kbd_f23_r3),
    f24 = @backingInt(x11.charset.Combined.kbd_f24_r4),

    numlock = @backingInt(x11.charset.Combined.kbd_num_lock),
    scroll_lock = @backingInt(x11.charset.Combined.kbd_scroll_lock),

    _,
};
pub const ScanCode = u8;
pub const Coord = i16;

pub fn asciiFromKeysym(vk: VirtualKey) ?u8 {
    return switch (@backingInt(vk)) {
        ' '...'~' => |a| @intCast(a),
        else => null,
    };
}

pub fn mouseButtonFromMsg(detail: u8) ?common.MouseButtonId {
    return switch (detail) {
        1 => .left,
        2 => .middle,
        3 => .right,
        else => null,
    };
}

/// The X server reports a wheel as presses of buttons 4 to 7, one per notch.
pub fn mouseScrollFromMsg(detail: u8) ?common.XY(f32) {
    return switch (detail) {
        4 => .{ .x = 0, .y = 1 },
        5 => .{ .x = 0, .y = -1 },
        6 => .{ .x = -1, .y = 0 },
        7 => .{ .x = 1, .y = 0 },
        else => null,
    };
}

pub const PollResult = enum { ready, timeout, interrupted };
pub fn pollSocketReader(poll_handle: PollHandle, socket_reader: *std.Io.net.Stream.Reader, timeout_nanos: ?u64) !PollResult {
    if (socket_reader.interface.bufferedLen() > 0) return .ready;
    return poll(poll_handle, socket_reader.stream.socket.handle, timeout_nanos);
}

/// What poll needs besides the socket: an event to wait on for Windows' AFD
/// poll, nothing elsewhere.
pub const PollHandle = struct {
    event: switch (builtin.os.tag) {
        .windows => std.os.windows.HANDLE,
        else => void,
    },

    pub fn init() PollHandle {
        return .{ .event = switch (builtin.os.tag) {
            .windows => win32.CreateEventW(null, win32.TRUE, win32.FALSE, null) orelse
                std.debug.panic("CreateEvent failed with {t}", .{win32.GetLastError()}),
            else => {},
        } };
    }
    pub fn deinit(handle: PollHandle) void {
        if (builtin.os.tag == .windows) {
            if (0 == win32.CloseHandle(handle.event)) std.debug.panic("CloseHandle failed with {t}", .{win32.GetLastError()});
        }
    }
};

/// Waits for `socket` to have data. Linux has ppoll for nanosecond timeouts
/// and Windows' AFD poll takes 100ns units. macOS's poll takes milliseconds.
/// The last two round up so a timer is due when they time out.
/// `.interrupted` means a signal handler ran, std.posix.poll would retry.
pub fn poll(handle: PollHandle, socket: std.Io.net.Socket.Handle, timeout_nanos: ?u64) !PollResult {
    switch (builtin.os.tag) {
        .linux => {
            var fds = [_]std.posix.pollfd{.{ .fd = socket, .events = std.posix.POLL.IN, .revents = 0 }};
            const timeout_ts: std.posix.timespec = if (timeout_nanos) |t| .{
                .sec = @intCast(@divTrunc(t, std.time.ns_per_s)),
                .nsec = @intCast(t % std.time.ns_per_s),
            } else undefined;
            const count = std.posix.ppoll(&fds, if (timeout_nanos != null) &timeout_ts else null, null) catch |err| switch (err) {
                error.SignalInterrupt => return .interrupted,
                else => |e| return e,
            };
            return pollResult(count);
        },
        // std creates sockets with the AFD driver, not Winsock, so it's AFD's
        // poll (what WSAPoll uses) that knows them. Its timeout is relative
        // when negative, in 100ns units.
        .windows => {
            const windows = std.os.windows;
            var info: AfdPollInfo = .{
                .timeout = if (timeout_nanos) |t| -@as(i64, @intCast(t / 100 + @intFromBool(t % 100 != 0))) else std.math.maxInt(i64),
                .handle_count = 1,
                .exclusive = 0,
                .handle = .{ .handle = socket, .events = .{ .receive = true, .disconnect = true, .abort = true, .local_close = true }, .status = .SUCCESS },
            };
            var iosb: windows.IO_STATUS_BLOCK = undefined;
            switch (windows.ntdll.NtDeviceIoControlFile(socket, handle.event, null, null, &iosb, windows.IOCTL.AFD.POLL, &info, @sizeOf(AfdPollInfo), &info, @sizeOf(AfdPollInfo))) {
                .SUCCESS => {},
                .PENDING => switch (win32.WaitForSingleObject(handle.event, win32.INFINITE)) {
                    win32.WAIT_OBJECT_0 => {},
                    else => |result| std.debug.panic("WaitForSingleObject returned {}, error {t}", .{ @backingInt(result), win32.GetLastError() }),
                },
                .INSUFFICIENT_RESOURCES => return error.SystemResources,
                else => |status| return windows.unexpectedStatus(status),
            }
            return switch (iosb.u.Status) {
                .SUCCESS => pollResult(info.handle_count),
                .TIMEOUT => .timeout,
                .INSUFFICIENT_RESOURCES => error.SystemResources,
                else => |status| windows.unexpectedStatus(status),
            };
        },
        else => {
            var fds = [_]std.posix.pollfd{.{ .fd = socket, .events = std.posix.POLL.IN, .revents = 0 }};
            const rc = std.posix.system.poll(&fds, fds.len, pollMillis(timeout_nanos));
            switch (std.posix.errno(rc)) {
                .SUCCESS => return pollResult(@intCast(rc)),
                .INTR => return .interrupted,
                .NOMEM => return error.SystemResources,
                .FAULT, .INVAL => unreachable,
                else => |e| return std.posix.unexpectedErrno(e),
            }
        },
    }
}
/// AFD_POLL_INFO with one handle
const AfdPollInfo = extern struct {
    timeout: i64,
    handle_count: u32,
    exclusive: u32,
    handle: extern struct {
        handle: std.os.windows.HANDLE,
        events: packed struct(u32) {
            receive: bool = false,
            receive_expedited: bool = false,
            send: bool = false,
            disconnect: bool = false,
            abort: bool = false,
            local_close: bool = false,
            reserved6: u26 = 0,
        },
        status: std.os.windows.NTSTATUS,
    },
};
fn pollMillis(timeout_nanos: ?u64) i32 {
    const t = timeout_nanos orelse return -1;
    return std.math.cast(i32, t / std.time.ns_per_ms + @intFromBool(t % std.time.ns_per_ms != 0)) orelse std.math.maxInt(i32);
}
fn pollResult(count: usize) PollResult {
    return switch (count) {
        0 => .timeout,
        1 => .ready,
        else => unreachable,
    };
}

pub fn minTimeoutNanos(maybe_previous: ?u64, nanos: u64) u64 {
    return @min(maybe_previous orelse return nanos, nanos);
}

pub fn resolveNow(io: std.Io, maybe_now_ref: *?std.Io.Timestamp) std.Io.Timestamp {
    if (maybe_now_ref.* == null) {
        maybe_now_ref.* = .now(io, .awake);
    }
    return maybe_now_ref.*.?;
}

fn debugPanic(comptime fmt: []const u8, args: anytype) void {
    switch (builtin.mode) {
        .Debug => std.debug.panic(fmt, args),
        .ReleaseSafe, .ReleaseFast, .ReleaseSmall => log.err(fmt, args),
    }
}

pub fn keyFromX11(direction: enum { up, down }, keycode: u8, mask: x11.KeyButtonMask, keysym: x11.charset.Combined) common.Key {
    return .{
        .kind = switch (direction) {
            .up => .up,
            .down => .down,
        },
        .vk = @fromBackingInt(@backingInt(keysym)),
        .scan_code = keycode,
        .win32_extended = {},
        .x11_mask = mask,
        .macos_mods = {},
    };
}

fn giveup(what: []const u8, e: anyerror) noreturn {
    std.debug.panic("{s} failed with {s}", .{ what, @errorName(e) });
}

pub const PolygonPoint = struct {
    x_point: x11.XY(i16),
    pub fn xy(x: i32, y: i32) PolygonPoint {
        return .{ .x_point = .{ .x = @truncate(x), .y = @truncate(y) } };
    }
};

pub const DrawConfig = struct {
    TextId: type,
    window_size_events: bool,
    dpi_events: bool,
    dynamic_background: bool,
    background: common.Rgb8,
};

pub fn Draw(config: DrawConfig) type {
    return struct {
        conn: *Connection,
        window_state: *WindowState,
        window: x11.Window,
        pixmap: x11.Pixmap,
        text_id_check: *common.TextIdCheck(config.TextId),
        client_size: if (config.window_size_events) common.XY(i32) else void,
        background: if (config.dynamic_background) common.Rgb8 else void,

        const Self = @This();

        pub fn x11Drawable(self: *const Self) x11.Drawable {
            return self.pixmap.drawable();
        }

        pub fn getDpiScale(self: *const Self) common.XY(f32) {
            if (!config.dpi_events) @compileError("cannot call getDpiScale without setting dpi_events to true");
            const dpi_scale = self.conn.state.ready.dpi_scale;
            return .{ .x = dpi_scale.val, .y = dpi_scale.val };
        }

        fn shouldDraw(self: *const Self) bool {
            switch (self.window_state.*) {
                .server_created => {},
                .destroyed => @panic("drawing on a window the app destroyed"),
                .not_created, .queued, .create_sent, .server_destroyed => @panic("drawing outside the window's draw callback"),
            }
            return self.conn.status == .running;
        }

        pub fn clear(self: *const Self) void {
            if (!self.shouldDraw()) return;
            const rgb = if (config.dynamic_background)
                self.background
            else
                config.background;
            const drawable = self.x11Drawable();
            self.conn.sink.ChangeGc(self.conn.gcFromWindow(self.window), .{
                .foreground = self.conn.x11FromRgb(rgb),
            }) catch |e| return self.conn.setWriteError(e);
            self.conn.sink.PolyFillRectangle(
                drawable,
                self.conn.gcFromWindow(self.window),
                .initAssume(&[_]x11.Rectangle{.{
                    .x = 0,
                    .y = 0,
                    .width = @intCast(self.client_size.x),
                    .height = @intCast(self.client_size.y),
                }}),
            ) catch |e| return self.conn.setWriteError(e);
        }

        pub fn rect(self: *const Self, r: common.Rect, rgb: common.Rgb8) void {
            if (!self.shouldDraw()) return;
            self.conn.sink.ChangeGc(self.conn.gcFromWindow(self.window), .{
                .foreground = self.conn.x11FromRgb(rgb),
            }) catch |e| return self.conn.setWriteError(e);
            self.conn.sink.PolyFillRectangle(
                self.x11Drawable(),
                self.conn.gcFromWindow(self.window),
                .initAssume(&[_]x11.Rectangle{.{
                    .x = @intCast(r.left),
                    .y = @intCast(r.top),
                    .width = @intCast(r.right - r.left),
                    .height = @intCast(r.bottom - r.top),
                }}),
            ) catch |e| return self.conn.setWriteError(e);
        }

        pub fn text(self: *const Self, id: config.TextId, t: []const u8, x: i32, y: i32, rgb: common.Rgb8) void {
            self.text_id_check.onText(id);
            if (!self.shouldDraw()) return;
            const slice = x11.SliceWithMaxLen(u8, [*]const u8, 254){
                .ptr = t.ptr,
                .len = std.math.cast(u8, t.len) orelse std.debug.panic("TODO: handle text with {} bytes", .{t.len}),
            };
            self.conn.sink.ChangeGc(self.conn.gcFromWindow(self.window), .{
                .background = 0, // TODO: how do we declare this as transparent?
                .foreground = self.conn.x11FromRgb(rgb),
            }) catch |e| return self.conn.setWriteError(e);
            self.conn.sink.PolyText8(
                self.x11Drawable(),
                self.conn.gcFromWindow(self.window),
                .{
                    .x = std.math.cast(i16, x) orelse std.debug.panic("TODO: what to do with x value of {}", .{x}),
                    .y = std.math.cast(i16, y) orelse std.debug.panic("TODO: what to do with y value of {}", .{y}),
                },
                &[_]x11.TextItem8{
                    .{ .text_element = .{ .delta = 0, .string = slice } },
                },
            ) catch |e| return self.conn.setWriteError(e);
        }

        pub fn polygon(self: *const Self, points: []const PolygonPoint, rgb: common.Rgb8) void {
            if (!self.shouldDraw()) return;
            if (points.len <= 1) return;
            self.conn.sink.ChangeGc(self.conn.gcFromWindow(self.window), .{
                .foreground = self.conn.x11FromRgb(rgb),
            }) catch |e| return self.conn.setWriteError(e);
            var point_sink: x11.PolyPointSink = .{
                .kind = .{ .fill = .non_convex },
                .coordinate_mode = .origin,
                .drawable = self.x11Drawable(),
                .gc = self.conn.gcFromWindow(self.window),
            };
            defer point_sink.endSetMsgSize(self.conn.sink.writer);
            for (points) |p| {
                point_sink.write(
                    &self.conn.sink,
                    p.x_point,
                ) catch |e| return self.conn.setWriteError(e);
            }
        }
    };
}
