const Cell = @import("Cell.zig");
const Style = Cell.Style;

pub const StoredStyle = struct {
    fg: Cell.Color = .default,
    bg: Cell.Color = .default,
    ul: Cell.Color = .default,
    flags: Flags = .{},

    const Flags = packed struct(u16) {
        ul_style: u3 = @backingInt(Style.Underline.off),
        bold: bool = false,
        dim: bool = false,
        italic: bool = false,
        blink: bool = false,
        reverse: bool = false,
        invisible: bool = false,
        strikethrough: bool = false,
        reserved: u6 = 0,
    };

    pub fn from(s: Style) StoredStyle {
        return .{ .fg = s.fg, .bg = s.bg, .ul = s.ul, .flags = .{
            .ul_style = @backingInt(s.ul_style),
            .bold = s.bold,
            .dim = s.dim,
            .italic = s.italic,
            .blink = s.blink,
            .reverse = s.reverse,
            .invisible = s.invisible,
            .strikethrough = s.strikethrough,
        } };
    }

    pub fn toStyle(s: StoredStyle) Style {
        return .{
            .fg = s.fg,
            .bg = s.bg,
            .ul = s.ul,
            .ul_style = @fromBackingInt(@intCast(s.flags.ul_style)),
            .bold = s.flags.bold,
            .dim = s.flags.dim,
            .italic = s.flags.italic,
            .blink = s.flags.blink,
            .reverse = s.flags.reverse,
            .invisible = s.flags.invisible,
            .strikethrough = s.flags.strikethrough,
        };
    }

    pub fn eql(a: StoredStyle, b: StoredStyle) bool {
        return @as(u16, @bitCast(a.flags)) == @as(u16, @bitCast(b.flags)) and
            Cell.Color.eql(a.fg, b.fg) and Cell.Color.eql(a.bg, b.bg) and Cell.Color.eql(a.ul, b.ul);
    }
};
