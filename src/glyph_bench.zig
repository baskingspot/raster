//! Glyph benchmarks: stream closed contours and integrate their coverage.

const raster = @import("raster");
const testingx = @import("testingx");

const side = 128;

fn point(x: f32, y: f32) raster.Point {
    return .{ .x = x, .y = y };
}

const circle = [_]raster.Command{
    .{ .move = point(104, 64) },
    .{ .cubic = .{
        .control1 = point(104, 86.09139),
        .control2 = point(86.09139, 104),
        .to = point(64, 104),
    } },
    .{ .cubic = .{
        .control1 = point(41.90861, 104),
        .control2 = point(24, 86.09139),
        .to = point(24, 64),
    } },
    .{ .cubic = .{
        .control1 = point(24, 41.90861),
        .control2 = point(41.90861, 24),
        .to = point(64, 24),
    } },
    .{ .cubic = .{
        .control1 = point(86.09139, 24),
        .control2 = point(104, 41.90861),
        .to = point(104, 64),
    } },
    .close,
};

const polygon = [_]raster.Command{
    .{ .move = point(16, 16) },
    .{ .line = point(112, 20) },
    .{ .line = point(106, 112) },
    .{ .line = point(20, 108) },
    .close,
    .{ .move = point(44, 44) },
    .{ .line = point(44, 84) },
    .{ .line = point(84, 84) },
    .{ .line = point(84, 44) },
    .close,
};

fn run(b: *testingx.B, commands: []const raster.Command) !void {
    var scratch: raster.Scratch = undefined;
    var pixels: [side * side]u8 = @splat(0);
    var sink: u64 = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        var glyph: raster.Glyph = .init(&scratch, 0, 0);
        const hidden = b.blackBox(commands);
        for (hidden) |command| try glyph.appendBounded(command);
        const swept = try glyph.finish(&scratch, &pixels, side, side);
        if (swept) sink +%= 1;
        const pixel: u64 = @intCast(pixels[side * side - 1]);
        sink +%= pixel;
    }
}

pub fn benchmarkGlyphCurves(b: *testingx.B) !void {
    try run(b, circle[0..]);
}

pub fn benchmarkGlyphPolygon(b: *testingx.B) !void {
    try run(b, polygon[0..]);
}
