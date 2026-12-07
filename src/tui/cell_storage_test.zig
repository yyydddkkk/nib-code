const std = @import("std");
const vaxis = @import("vaxis");

test "compact screen keeps complex cells through scroll, clears and copies" {
    const t = std.testing;
    const size: vaxis.Winsize = .{ .cols = 8, .rows = 4, .x_pixel = 80, .y_pixel = 80 };
    var screen = try vaxis.Screen.init(t.allocator, size);
    defer screen.deinit(t.allocator);
    var copy = try vaxis.Screen.init(t.allocator, size);
    defer copy.deinit(t.allocator);
    const win: vaxis.Window = .{
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
        .width = size.cols,
        .height = size.rows,
        .screen = &screen,
    };
    const cell: vaxis.Cell = .{
        .char = .{ .grapheme = "👩🏽‍💻", .width = 2 },
        .style = .{ .ul_style = .curly, .fg = .{ .rgb = .{ 4, 8, 16 } } },
        .link = .{ .uri = "https://example.test/file", .params = "id=layout" },
        .image = .{ .img_id = 32, .options = .{
            .pixel_offset = .{ .x = 3, .y = 4 },
            .clip_region = .{ .x = 2, .height = 9 },
            .size = .{ .rows = 2, .cols = 4 },
            .z_index = -3,
        } },
        .scale = .{ .scale = 2, .vertical_alignment = .center },
        .wrapped = true,
    };
    win.writeCell(1, 1, cell);
    win.scroll(1);
    copy.copyFrom(0, &screen, 0, size.cols);
    win.child(.{ .x_off = 1, .width = 1, .height = 1 }).clear();
    try t.expectEqualDeep(cell, copy.readCell(1, 0).?);
    try t.expectEqualDeep(vaxis.Cell{ .default = true }, screen.readCell(1, 0).?);
    copy.copyFrom(2, &copy, 1, 2);
    try t.expectEqualDeep(cell, copy.readCell(2, 0).?);
    copy.clear();
    try t.expectEqualDeep(vaxis.Cell{}, copy.readCell(2, 0).?);

    var view = try vaxis.widgets.View.init(t.allocator, .{ .width = size.cols, .height = size.rows });
    defer view.deinit();
    view.fill(cell);
    view.draw(win, .{});
    try t.expectEqualDeep(cell, win.readCell(1, 0).?);
    view.clear();
    try t.expectEqualDeep(vaxis.Cell{ .default = true }, view.readCell(1, 0).?);
}

test "compact frames still emit OSC 8 and Kitty placement and diff copied graphemes" {
    const t = std.testing;
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    var vx = try vaxis.init(t.io, t.allocator, &env, .{ .keep_image_placements = true });
    defer vx.deinit(t.allocator, &out.writer);
    vx.caps.kitty_graphics = true;
    try vx.enterAltScreen(&out.writer);
    try vx.resize(t.allocator, &out.writer, .{ .cols = 8, .rows = 2, .x_pixel = 80, .y_pixel = 40 });

    var uri = "https://example.test/a".*;
    var glyph = "é".*;
    vx.screen.writeCell(0, 0, .{
        .char = .{ .grapheme = &glyph },
        .link = .{ .uri = &uri, .params = "id=fixture" },
    });
    vx.screen.writeCell(2, 0, .{ .image = .{ .img_id = 32, .options = .{
        .pixel_offset = .{ .x = 3, .y = 4 },
        .clip_region = .{ .x = 2, .height = 9 },
        .size = .{ .rows = 2, .cols = 4 },
        .z_index = -3,
    } } });
    try vx.render(&out.writer);
    try t.expect(std.mem.indexOf(u8, out.written(), "\x1b]8;id=fixture;https://example.test/a\x1b\\é") != null);
    try t.expect(std.mem.indexOf(u8, out.written(), "\x1b_Ga=p,i=32,X=3,Y=4,x=2,h=9,r=2,c=4,z=-3") != null);
    try t.expect(std.mem.indexOf(u8, out.written(), "\x1b_Ga=d,d=a") == null);

    uri[uri.len - 1] = 'b';
    glyph[0] = 'o';
    const before = vx.screen_last.readCell(0, 0).?;
    try t.expectEqualStrings("https://example.test/a", before.link.uri);
    try t.expectEqualStrings("é", before.char.grapheme);
    try vx.render(&out.writer);
    try t.expect(std.mem.indexOf(u8, out.written(), "\x1b]8;id=fixture;https://example.test/b\x1b\\ó") != null);

    vx.screen.writeCell(0, 0, .{ .char = .{ .grapheme = &glyph } });
    try vx.render(&out.writer);
    try t.expectEqualStrings("", vx.screen_last.readCell(0, 0).?.link.uri);
    try t.expectEqualStrings("", vx.screen_last.readCell(0, 0).?.link.params);
}

test "previous frame owns short and long graphemes across replacements" {
    const t = std.testing;
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    var vx = try vaxis.init(t.io, t.allocator, &env, .{});
    defer vx.deinit(t.allocator, &out.writer);
    try vx.resize(t.allocator, &out.writer, .{ .cols = 8, .rows = 2, .x_pixel = 80, .y_pixel = 40 });
    var glyph = "👩🏽‍💻".*;
    vx.screen_last.writeCell(0, 0, .{ .char = .{ .grapheme = &glyph } });
    @memset(&glyph, 'x');
    try t.expectEqualStrings("👩🏽‍💻", vx.screen_last.readCell(0, 0).?.char.grapheme);
    for ([_][]const u8{ "👨‍👩‍👧‍👦", "👩🏽‍💻", "👨🏽‍💻", "é", "", "👩🏽‍💻", " " }) |text| {
        vx.screen_last.writeCell(0, 0, .{ .char = .{ .grapheme = text } });
        try t.expectEqualStrings(text, vx.screen_last.readCell(0, 0).?.char.grapheme);
    }
}

test "compact styles preserve all flags and exact colors in both frames" {
    const t = std.testing;
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    var vx = try vaxis.init(t.io, t.allocator, &env, .{});
    defer vx.deinit(t.allocator, &out.writer);
    try vx.resize(t.allocator, &out.writer, .{ .cols = 8, .rows = 2, .x_pixel = 80, .y_pixel = 40 });
    for (std.enums.values(vaxis.Cell.Style.Underline)) |underline| {
        const cell: vaxis.Cell = .{ .char = .{ .grapheme = "x" }, .style = .{
            .fg = .{ .rgb = .{ 255, 127, 3 } },
            .bg = .{ .index = 255 },
            .ul = .{ .rgb = .{ 0, 1, 254 } },
            .ul_style = underline,
            .bold = true,
            .dim = true,
            .italic = true,
            .blink = true,
            .reverse = true,
            .invisible = true,
            .strikethrough = true,
        } };
        vx.screen.writeCell(0, 0, cell);
        vx.screen_last.writeCell(0, 0, cell);
        try t.expectEqualDeep(cell.style, vx.screen.readCell(0, 0).?.style);
        try t.expectEqualDeep(cell.style, vx.screen_last.readCell(0, 0).?.style);
        try t.expect(vx.screen_last.buf[0].eqlPlain(&vx.screen.buf[0]));
        vx.screen.buf[0].style.flags.reverse = false;
        try t.expect(!vx.screen_last.buf[0].eqlPlain(&vx.screen.buf[0]));
    }
}
