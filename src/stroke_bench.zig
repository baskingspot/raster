//! Stroke benchmarks: polylines, cubic curves, and dashes into a fixed mask.

const raster = @import("raster");
const testingx = @import("testingx");

const side = 128;

fn point(x: f32, y: f32) raster.Point {
    return .{ .x = x, .y = y };
}

const polyline = [_]raster.Command{
    .{ .move = point(12, 20) },
    .{ .line = point(40, 108) },
    .{ .line = point(68, 16) },
    .{ .line = point(96, 104) },
    .{ .line = point(116, 24) },
    .{ .line = point(100, 116) },
    .{ .line = point(52, 92) },
    .{ .line = point(20, 112) },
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

fn run(b: *testingx.B, commands: []const raster.Command, pen: raster.Pen) !void {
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
        try raster.stroke(&scratch, b.blackBox(commands), pen, mask);
        const pixel: u64 = @intCast(pixels[side * side - 1]);
        sink +%= pixel;
    }
}

pub fn benchmarkStrokePolyline(b: *testingx.B) !void {
    try run(b, polyline[0..], .{ .matrix = .{ 3, 0, 0, 3 } });
}

pub fn benchmarkStrokeCurves(b: *testingx.B) !void {
    try run(b, curves[0..], .{ .matrix = .{ 3, 0, 0, 3 } });
}

pub fn benchmarkStrokeDashes(b: *testingx.B) !void {
    try run(b, polyline[0..], .{
        .matrix = .{ 3, 0, 0, 3 },
        .dashes = &.{ 4, 2 },
    });
}
