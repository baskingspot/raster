//! Python supplies exactly representable coordinates and marks contour starts.

const std = @import("std");

const raster = @import("raster");

const Vertex = extern struct { x: f32, y: f32, start: u8 };

export fn paint(
    vertices: [*]const Vertex,
    count: usize,
    rule: u8,
    pixels: [*]u8,
    side: usize,
    left: i32,
    top: i32,
) bool {
    var commands: [raster.commands_max]raster.Command = undefined;
    if (count == 0 or count > commands.len / 2) return false;
    var len: usize = 0;
    for (vertices[0..count]) |vertex| {
        const point: raster.Point = .{ .x = vertex.x, .y = vertex.y };
        if (vertex.start != 0 and len != 0) {
            commands[len] = .close;
            len += 1;
        }
        commands[len] = if (vertex.start != 0) .{ .move = point } else .{ .line = point };
        len += 1;
    }
    commands[len] = .close;
    var scratch: raster.Scratch = undefined;
    if (rule == 2) {
        // The translated copies extend just over a pixel beyond the clip.
        // Render the complete outline, then compare just the inner square.
        const stride = side + 4;
        var full: [raster.side_max * raster.side_max]u8 = undefined;
        var glyph: raster.Glyph = .init(&scratch, left - 2, top - 2);
        for (commands[0 .. len + 1]) |command| glyph.appendBounded(command) catch return false;
        const swept = glyph.finish(
            &scratch,
            full[0 .. stride * stride],
            stride,
            stride,
        ) catch return false;
        if (!swept) return false;
        for (0..side) |y| @memcpy(
            pixels[y * side ..][0..side],
            full[(y + 2) * stride + 2 ..][0..side],
        );
        return true;
    }
    const mask: raster.Mask = .{
        .pixels = pixels[0 .. side * side],
        .width = side,
        .height = side,
        .stride = side,
        .left = left,
        .top = top,
    };
    const fill_rule: raster.Rule = if (rule & 1 == 1) .even_odd else .nonzero;
    if (rule & 4 != 0) {
        var growing: raster.GrowingScratch = .init(std.heap.smp_allocator, .{});
        defer growing.deinit();
        raster.fill(&growing, commands[0 .. len + 1], fill_rule, mask) catch return false;
    } else raster.fill(&scratch, commands[0 .. len + 1], fill_rule, mask) catch return false;
    return true;
}
