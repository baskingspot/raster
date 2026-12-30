//! Fill benchmarks: straight polygons and cubic curves into a fixed mask.

const raster = @import("raster");
const testingx = @import("testingx");

const side = 128;

fn point(x: f32, y: f32) raster.Point {
    return .{ .x = x, .y = y };
}

const polygon = [_]raster.Command{
    .{ .move = point(14, 112) },
    .{ .line = point(30, 20) },
    .{ .line = point(48, 84) },
    .{ .line = point(65, 12) },
    .{ .line = point(83, 82) },
    .{ .line = point(100, 18) },
    .{ .line = point(114, 112) },
    .{ .line = point(96, 104) },
    .{ .line = point(64, 116) },
    .{ .line = point(32, 104) },
    .close,
};

const curves = [_]raster.Command{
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

fn run(b: *testingx.B, commands: []const raster.Command, rule: raster.Rule) !void {
    var scratch: raster.Scratch = undefined;
    var pixels: [side * side]u8 = @splat(0);
    const mask: raster.Mask = .{
        .pixels = &pixels,
        .width = side,
        .height = side,
        .stride = side,
    };
    var sink: u64 = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        try raster.fill(&scratch, b.blackBox(commands), rule, mask);
        const pixel: u64 = @intCast(pixels[side * side - 1]);
        sink +%= pixel;
    }
}

pub fn benchmarkFillPolygon(b: *testingx.B) !void {
    try run(b, polygon[0..], .nonzero);
}

pub fn benchmarkFillEvenOdd(b: *testingx.B) !void {
    try run(b, polygon[0..], .even_odd);
}

pub fn benchmarkFillCurves(b: *testingx.B) !void {
    try run(b, curves[0..], .nonzero);
}
