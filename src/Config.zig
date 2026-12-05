ThreadId: type = enum {},
WindowId: type = enum {},
x11_write_buffer_size: usize = 3000,
x11_read_buffer_size: usize = 1000,
x11_on_visual: ?fn (screen_index: u8, depth: u8, visual_index: u16, *const zin_template.X11VisualType) void = null,
/// Reads the reply through x11Source(); its ReadFailed and EndOfStream
/// must come from that.
x11_on_unhandled_reply: ?fn (flexible: u8, sequence: u16, word_count: u32) error{ ReadFailed, EndOfStream, Protocol }!void = null,

const zin_template = @import("zin_template.zig");
