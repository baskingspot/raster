//! Tests for the rasterizer and the stroker over the public API.

const std = @import("std");
const print = std.debug.print;
const math = std.math;
const testing = std.testing;

const geometry = @import("geometry.zig");
const dot = geometry.dot;
const lengthOf = geometry.lengthOf;
const splat = geometry.splat;
const raster = @import("root.zig");
const Cap = raster.Cap;
const Command = raster.Command;
const Join = raster.Join;
const Pen = raster.Pen;
const Point = raster.Point;

const Vec = @Vector(2, f64);

fn point(x: f32, y: f32) Point {
    return .{ .x = x, .y = y };
}

fn expectPixel(want: u8, pixels: *const [64]u8, x: usize, y: usize) !void {
    const found = pixels[y * 8 + x];
    if (@max(want, found) - @min(want, found) <= 2) return;
    print("expected {d} at ({d}, {d}), found {d}\n", .{ want, x, y, found });
    return error.WrongPixel;
}

test "caps and joins cover their part of a corner pixel" {
    var scratch: raster.Scratch = undefined;
    var pixels: [64]u8 = undefined;
    const mask: raster.Mask = .{ .pixels = &pixels, .width = 8, .height = 8, .stride = 8 };
    // Turn right at (5, 2), then left at (5, 6). One pixel lies on either side.
    const path = [_]Command{
        .{ .move = point(2, 2) }, .{ .line = point(5, 2) },
        .{ .line = point(5, 6) }, .{ .line = point(7, 6) },
    };
    const quarter = 200; // π / 4 of 255
    for ([_]struct {
        Cap,
        u8,
    }{ .{ .butt, 0 }, .{ .round, quarter }, .{ .square, 255 } }) |cap_case| {
        for ([_]struct { Join, f64, u8 }{
            .{ .bevel, 9, 128 }, .{ .round, 1, quarter },
            .{ .miter, 1.42, 255 }, .{ .miter, 1.41, 128 }, // √2 is the limit.
        }) |join_case| {
            try raster.stroke(&scratch, &path, .{
                .matrix = .{ 1, 0, 0, 1 },
                .cap = cap_case[0],
                .join = join_case[0],
                .miter_limit = join_case[1],
            }, mask);
            try expectPixel(cap_case[1], &pixels, 1, 1);
            try expectPixel(cap_case[1], &pixels, 7, 6);
            try expectPixel(join_case[2], &pixels, 5, 1);
            try expectPixel(join_case[2], &pixels, 4, 6);
            // Inside of the turns, along the path, and beside it.
            for ([_][2]usize{ .{ 4, 2 }, .{ 5, 5 }, .{ 2, 1 }, .{ 4, 4 } }) |xy|
                try expectPixel(255, &pixels, xy[0], xy[1]);
            for ([_][2]usize{ .{ 3, 3 }, .{ 6, 4 }, .{ 0, 1 }, .{ 2, 0 } }) |xy|
                try expectPixel(0, &pixels, xy[0], xy[1]);
        }
    }
}

test "miter_clip cuts a miter at the limit" {
    var scratch: raster.Scratch = undefined;
    var pixels: [64]u8 = undefined;
    const mask: raster.Mask = .{ .pixels = &pixels, .width = 8, .height = 8, .stride = 8 };
    // Right and left into (4, 4), where the miter reaches √2 along the diagonal.
    for ([_]f32{ 0, 8 }) |y| {
        const path = [_]Command{
            .{ .move = point(0, 4) }, .{ .line = point(4, 4) }, .{ .line = point(4, y) },
        };
        const outside: usize = if (y == 0) 4 else 3;
        // The cut leaves out a triangle with a height of √2 - limit, twice as wide.
        for ([_]f64{ 1.42, 1.41, 1.2, 1 }) |limit| {
            const pen: Pen = .{
                .matrix = .{ 1, 0, 0, 1 },
                .join = .miter_clip,
                .miter_limit = limit,
            };
            try raster.stroke(&scratch, &path, pen, mask);
            const height = @max(0, @sqrt(2.0) - limit);
            const area = 255 * (1 - height * height);
            try expectPixel(@intFromFloat(@round(area)), &pixels, 4, outside);
        }
    }
    // Back the way it came, the miter has no tip, and the cut lies across the path.
    const pen: Pen = .{ .matrix = .{ 1, 0, 0, 1 }, .join = .miter_clip, .miter_limit = 2.5 };
    try raster.stroke(&scratch, &.{
        .{ .move = point(1, 4) }, .{ .line = point(4, 4) }, .{ .line = point(1, 4) },
    }, pen, mask);
    for ("\x00\xff\xff\xff\xff\xff\x80\x00", 0..) |ink, x| try expectPixel(ink, &pixels, x, 3);
    try testing.expectApproxEqAbs(@sqrt(7.25), pen.reach(), 1e-12);
}

test "a closed contour joins its ends, an open one through the same points does not" {
    var scratch: raster.Scratch = undefined;
    var pixels: [64]u8 = undefined;
    const mask: raster.Mask = .{ .pixels = &pixels, .width = 8, .height = 8, .stride = 8 };
    const path = [_]Command{
        .{ .move = point(2, 2) }, .{ .line = point(6, 2) }, .{ .line = point(6, 6) },
        .{ .line = point(2, 6) }, .{ .line = point(2, 2) }, .close,
    };
    // Two pixels wide and one high.
    const pen: Pen = .{ .matrix = .{ 1, 0, 0, 0.5 } };
    for ([_]usize{ path.len, path.len - 1 }, [_]u8{ 128, 0 }) |len, first| {
        try raster.stroke(&scratch, path[0..len], pen, mask);
        try expectPixel(first, &pixels, 1, 1);
        try expectPixel(128, &pixels, 6, 1);
        try expectPixel(128, &pixels, 6, 6);
        try expectPixel(255, &pixels, 1, 4);
        try expectPixel(0, &pixels, 3, 4);
    }
}

test "dashes and gaps take turns along each contour, from an offset" {
    var scratch: raster.Scratch = undefined;
    var pixels: [64]u8 = undefined;
    const mask: raster.Mask = .{ .pixels = &pixels, .width = 8, .height = 8, .stride = 8 };
    const rows = [_]Command{
        .{ .move = point(0, 0.5) }, .{ .line = point(3, 0.5) }, .{ .line = point(8, 0.5) },
        .{ .move = point(0, 1.5) }, .{ .line = point(8, 1.5) },
    };
    // Lengths in halves of the width, which is one pixel. An x is ink, a half of it h.
    for ([_]struct { []const f64, f64, Cap, *const [8]u8 }{
        .{ &.{ 2, 2 }, 0, .butt, "x.x.x.x." },    .{ &.{ 4, 4 }, 2, .butt, "x..xx..x" },
        .{ &.{ 4, 4 }, -2, .butt, ".xx..xx." },   .{ &.{ 4, 4 }, 82, .butt, "x..xx..x" },
        .{ &.{ 2, 2, 4 }, 0, .butt, "x.xx.x.." }, .{ &.{4}, 6, .butt, ".xx..xx." },
        .{ &.{ 0, 4 }, -1, .square, "x.x.x.x." }, .{ &.{ 0, 4 }, -1, .butt, "........" },
        .{ &.{ 0, 0 }, 3, .butt, "xxxxxxxx" },    .{ &.{}, 0, .butt, "xxxxxxxx" },
        .{ &.{ 2, 6 }, 0, .square, "xh.hxh.." },
    }) |case| {
        const pen: Pen = .{
            .matrix = .{ 0.5, 0, 0, 0.5 },
            .cap = case[2],
            .dashes = case[0],
            .dash_offset = case[1],
        };
        errdefer print("{any} from {d}\n", .{ case[0], case[1] });
        try raster.stroke(&scratch, &rows, pen, mask);
        for (case[3], 0..) |ink, x| for (0..2) |y|
            try expectPixel(if (ink == 'x') 255 else if (ink == 'h') 128 else 0, &pixels, x, y);
    }
    for ([_]Pen{
        .{ .matrix = .{ 1, 0, 0, 1 }, .dashes = &.{ 1, -1 } },
        .{ .matrix = .{ 1, 0, 0, 1 }, .dashes = &.{ 1, math.inf(f64) } },
        .{ .matrix = .{ 1, 0, 0, 1 }, .dashes = &.{1}, .dash_offset = math.nan(f64) },
    }) |pen| try testing.expectError(error.InvalidPath, raster.stroke(&scratch, &rows, pen, mask));
    const fine: Pen = .{ .matrix = .{ 1, 0, 0, 1 }, .dashes = &.{1e-9} };
    try testing.expectError(error.PathCapacity, raster.stroke(&scratch, &rows, fine, mask));
}

test "a gap does not hide the work of the curves in it" {
    var scratch: raster.Scratch = undefined;
    var pixels: [64]u8 = undefined;
    const mask: raster.Mask = .{ .pixels = &pixels, .width = 8, .height = 8, .stride = 8 };
    // Each loop turns too far for one step in most of its parts.
    var commands: [400]Command = @splat(.{ .cubic = .{
        .control1 = point(2000, 2000),
        .control2 = point(-2000, 2000),
        .to = point(0, 0),
    } });
    commands[0] = .{ .move = point(0, 0) };
    const pen: Pen = .{ .matrix = .{ 1000, 0, 0, 1000 }, .dashes = &.{ 1, 1e6 }, .dash_offset = 2 };
    try raster.stroke(&scratch, commands[0..3], pen, mask);
    try testing.expectEqual(0, scratch.edge_count);
    try testing.expectError(error.PathCapacity, raster.stroke(&scratch, &commands, pen, mask));
}

test "a dash that reaches the end of a closed contour joins the first one" {
    var scratch: raster.Scratch = undefined;
    var pixels: [64]u8 = undefined;
    const mask: raster.Mask = .{ .pixels = &pixels, .width = 8, .height = 8, .stride = 8 };
    const square = [_]Command{
        .{ .move = point(1.5, 1.5) }, .{ .line = point(6.5, 1.5) }, .{ .line = point(6.5, 6.5) },
        .{ .line = point(1.5, 6.5) }, .close,
    };
    // Four pixels and a gap of two along 20. The second dash ends at a corner,
    // and the last starts at 18.
    try raster.stroke(
        &scratch,
        &square,
        .{ .matrix = .{ 0.5, 0, 0, 0.5 }, .dashes = &.{ 8, 4 } },
        mask,
    );
    for (0..5) |x| try expectPixel(if (x == 0) 0 else 255, &pixels, x, 1);
    for ([_]u8{ 0, 128, 255, 255, 255, 128 }, 1..) |ink, y| try expectPixel(ink, &pixels, 6, y);
    for ([_]u8{ 255, 255, 128, 0, 128, 255 }, 1..) |ink, y| try expectPixel(ink, &pixels, 1, y);
    // Behind a gap the first dash has a cap, half way through its pixel.
    try raster.stroke(
        &scratch,
        &square,
        .{ .matrix = .{ 0.5, 0, 0, 0.5 }, .dashes = &.{ 8, 2 } },
        mask,
    );
    for ([_]u8{ 128, 128, 255 }, 1..) |ink, y| try expectPixel(ink, &pixels, 1, y);
}

test "a dash ends where it should after most of a circle" {
    var scratch: raster.Scratch = undefined;
    var pixels: [32 * 32]u8 = undefined;
    const mask: raster.Mask = .{ .pixels = &pixels, .width = 32, .height = 32, .stride = 32 };
    // Clockwise from the right around (16, 16) to the top, and half a pixel on.
    const r = 12.0;
    const h = 0.5522847498 * r;
    try raster.stroke(&scratch, &.{
        .{ .move = point(16 + r, 16) },
        .{ .cubic = .{
            .control1 = point(16 + r, 16 + h),
            .control2 = point(16 + h, 16 + r),
            .to = point(16, 16 + r),
        } },
        .{ .cubic = .{
            .control1 = point(16 - h, 16 + r),
            .control2 = point(16 - r, 16 + h),
            .to = point(16 - r, 16),
        } },
        .{ .cubic = .{
            .control1 = point(16 - r, 16 - h),
            .control2 = point(16 - h, 16 - r),
            .to = point(16, 16 - r),
        } },
        .{ .cubic = .{
            .control1 = point(16 + h, 16 - r),
            .control2 = point(16 + r, 16 - h),
            .to = point(16 + r, 16),
        } },
    }, .{ .matrix = .{ 2, 0, 0, 2 }, .dashes = &.{ (1.5 * math.pi * r + 0.5) / 2.0, 100 } }, mask);
    for ([_]usize{ 3, 4 }) |y| {
        try testing.expectApproxEqAbs(128, @as(f32, @floatFromInt(pixels[y * 32 + 16])), 6);
    }
}

test "a dash that ends at a corner has a cap there and no join" {
    var scratch: raster.Scratch = undefined;
    var pixels: [64]u8 = undefined;
    const mask: raster.Mask = .{ .pixels = &pixels, .width = 8, .height = 8, .stride = 8 };
    // The dash or gap that ends at (6, 2) can miss it by a rounded coordinate.
    for ([_]f32{ 0, 1e-6, -1e-6 }) |e| {
        const square = [_]Command{
            .{ .move = point(2, 2) }, .{ .line = point(6 + e, 2) }, .{ .line = point(6 + e, 6) },
            .{ .line = point(2, 6) }, .close,
        };
        // Dashes as long as a side. The last one goes on into the first.
        try raster.stroke(
            &scratch,
            &square,
            .{ .matrix = .{ 1, 0, 0, 1 }, .dashes = &.{ 4, 0 } },
            mask,
        );
        try expectPixel(255, &pixels, 1, 1);
        for ([_][2]usize{ .{ 6, 1 }, .{ 6, 6 }, .{ 1, 6 } }) |xy|
            try expectPixel(0, &pixels, xy[0], xy[1]);
        for ([_][2]usize{ .{ 5, 1 }, .{ 6, 2 }, .{ 5, 6 }, .{ 1, 5 } }) |xy|
            try expectPixel(255, &pixels, xy[0], xy[1]);
        // Three sides, and a gap along the second.
        for ([_]struct { Cap, u8 }{ .{ .butt, 0 }, .{ .square, 255 } }) |case| {
            try raster.stroke(
                &scratch,
                square[0..4],
                .{ .matrix = .{ 1, 0, 0, 1 }, .cap = case[0], .dashes = &.{4} },
                mask,
            );
            for ([_][2]usize{ .{ 6, 1 }, .{ 6, 2 }, .{ 6, 6 } }) |xy|
                try expectPixel(case[1], &pixels, xy[0], xy[1]);
            try expectPixel(0, &pixels, 6, 3);
        }
    }
    // One that turns the corner still joins, even from right before it.
    for ([_][2]f64{ .{ 5, 0 }, .{ 4.001, 0 }, .{ 3.999, 3.999 } }) |dash| {
        try raster.stroke(&scratch, &.{
            .{ .move = point(2, 2) }, .{ .line = point(6, 2) }, .{ .line = point(6, 6) },
        }, .{ .matrix = .{ 1, 0, 0, 1 }, .dashes = dash[0..1], .dash_offset = dash[1] }, mask);
        try expectPixel(255, &pixels, 6, 1);
    }
}

test "a handle too short to see does not turn the end of a curve" {
    var scratch: raster.Scratch = undefined;
    var pixels: [2][64]u8 = undefined;
    const start = point(2, 4);
    const end = point(6, 4);
    // Back along the line, by a rounded coordinate.
    for (&pixels, [_]Point{ point(6.00001, 4), end }) |*out, control| {
        const curve: Command = .{ .cubic = .{ .control1 = start, .control2 = control, .to = end } };
        const pen: Pen = .{ .matrix = .{ 1, 0, 0, 1 }, .cap = .square, .miter_limit = 9 };
        const mask: raster.Mask = .{ .pixels = out, .width = 8, .height = 8, .stride = 8 };
        try raster.stroke(
            &scratch,
            &.{ .{ .move = start }, curve, .{ .line = point(6, 6) } },
            pen,
            mask,
        );
    }
    try testing.expectEqualSlices(u8, &pixels[1], &pixels[0]);
}

test "a hook too small to see does not turn the end of a line" {
    var scratch: raster.Scratch = undefined;
    const start = point(8, 8);
    const end = point(56, 8);
    const line: Command = .{ .line = end };
    // The first control point lies between the line's direction and its normal,
    // the second one behind the end.
    const hooks: Command = .{ .cubic = .{
        .control1 = point(8.2, 8.1),
        .control2 = point(56.1, 7.9),
        .to = end,
    } };
    for ([_]Join{ .miter, .bevel }) |join| {
        var pixels: [2][64 * 32]u8 = undefined;
        for (&pixels, [_]Command{ line, hooks }) |*out, first| {
            try raster.stroke(
                &scratch,
                &.{ .{ .move = start }, first, .{ .line = point(56, 24) } },
                .{ .matrix = .{ 10, 0, 0, 10 }, .cap = .square, .join = join },
                .{ .pixels = out, .width = 64, .height = 32, .stride = 64 },
            );
        }
        try testing.expectEqualSlices(u8, &pixels[0], &pixels[1]);
    }

    // A curve as flat without a hook keeps its shape.
    var pixels: [2][64 * 32]u8 = undefined;
    const shallow: Command = .{ .cubic = .{
        .control1 = point(24, 8.14),
        .control2 = point(40, 8.14),
        .to = end,
    } };
    for (&pixels, [_]Command{ line, shallow }) |*out, first| {
        try raster.stroke(
            &scratch,
            &.{ .{ .move = start }, first },
            .{ .matrix = .{ 9, 0, 0, 9 } },
            .{ .pixels = out, .width = 64, .height = 32, .stride = 64 },
        );
    }
    try testing.expect(!std.mem.eql(u8, &pixels[0], &pixels[1]));
}

test "a line covers what its corners cover apart, or all within reach of a round nib" {
    const gpa = testing.allocator;
    var scratch: raster.GrowingScratch = .init(gpa, .{});
    defer scratch.deinit();
    var prng: std.Random.DefaultPrng = .init(testing.random_seed);
    errdefer print("seed {d}\n", .{testing.random_seed});
    const random = prng.random();
    const side = 32;
    var whole: [side * side]u8 = undefined;
    var apart: [side * side]u8 = undefined;
    for (0..400) |i| {
        const radius = 0.2 + 3 * random.float(f64);
        const pen: Pen = .{
            .matrix = .{ radius, 0, 0, radius },
            .cap = if (i % 4 == 0) .round else .butt,
            .join = switch (i % 4) {
                0 => .round,
                1 => .miter,
                2 => .miter_clip,
                else => .bevel,
            },
            .miter_limit = 1 + 3 * random.float(f64),
        };
        // Segments both longer and shorter than the nib is wide.
        const reach = 0.5 + 12 * random.float(f32);
        var points: [8]Point = undefined;
        for (&points, 0..) |*p, k| {
            const from = if (k == 0) point(side / 2, side / 2) else points[k - 1];
            p.* = point(
                from.x + reach * (random.float(f32) - 0.5),
                from.y + reach * (random.float(f32) - 0.5),
            );
            // Now and then straight back.
            if (k > 1 and random.uintLessThan(u8, 8) == 0) p.* = points[k - 2];
        }
        var line: [points.len]Command = undefined;
        for (&line, points, 0..) |*command, p, k|
            command.* = if (k == 0) .{ .move = p } else .{ .line = p };
        var mask: raster.Mask =
            .{ .pixels = &whole, .width = side, .height = side, .stride = side };
        try raster.stroke(&scratch, &line, pen, mask);
        if (pen.join != .round) {
            var corners: [points.len - 2][3]Command = undefined;
            for (&corners, 0..) |*corner, k| corner.* = .{
                .{ .move = points[k] }, .{ .line = points[k + 1] }, .{ .line = points[k + 2] },
            };
            mask.pixels = &apart;
            const commands: *[3 * corners.len]Command = @ptrCast(&corners);
            try raster.stroke(&scratch, commands, pen, mask);
            try testing.expectEqualSlices(u8, &apart, &whole);
            continue;
        }
        for (whole, 0..) |level, k| {
            const center: Vec = .{
                @as(f64, @floatFromInt(k % side)) + 0.5,
                @as(f64, @floatFromInt(k / side)) + 0.5,
            };
            var distance = math.inf(f64);
            for (points[1..], points[0 .. points.len - 1]) |p, q| {
                const from: Vec = .{ q.x, q.y };
                const along = Vec{ p.x, p.y } - from;
                const t = math.clamp(dot(center - from, along) / dot(along, along), 0, 1);
                distance = @min(distance, lengthOf(center - from - along * splat(t)));
            }
            // Half the diagonal of a pixel, and how far the chords of an arc are off.
            if (distance < radius - 0.72) try testing.expectEqual(255, level);
            if (distance > radius + 0.72) try testing.expectEqual(0, level);
        }
    }
}

test "a curve that slows down before its end stops there" {
    var scratch: raster.Scratch = undefined;
    var pixels: [256]u8 = undefined;
    const mask: raster.Mask = .{ .pixels = &pixels, .width = 16, .height = 16, .stride = 16 };
    // It arrives from the right, and the last handle has no length.
    try raster.stroke(&scratch, &.{
        .{ .move = point(12, 13) },
        .{ .cubic = .{
            .control1 = point(12, 13.8),
            .control2 = point(9, 14),
            .to = point(9, 14),
        } },
    }, .{ .matrix = .{ 1, 0, 0, 1 }, .join = .round }, mask);
    for (12..16) |y| for (pixels[y * 16 ..][0..8]) |level| try testing.expectEqual(0, level);
    try testing.expect(pixels[13 * 16 + 8] < 16 and pixels[14 * 16 + 8] < 16);
}

test "a curve that turns back within one piece still sweeps a wide nib around" {
    var scratch: raster.Scratch = undefined;
    var pixels: [256]u8 = undefined;
    const mask: raster.Mask = .{ .pixels = &pixels, .width = 16, .height = 16, .stride = 16 };
    // Each with a pixel that only the nib in the middle of the turn covers.
    for ([_]struct { [4]Point, f64, usize, usize }{
        .{ .{ point(7.3, 7.4), point(8.5, 8.7), point(7.7, 7.6), point(7.5, 8.2) }, 5, 4, 7 },
        .{ .{ point(7.9, 7.5), point(7.5, 8.6), point(7.4, 8.5), point(8.2, 7.6) }, 5, 9, 4 },
        .{ .{ point(7.6, 8.5), point(8.7, 8.3), point(8.9, 8.3), point(7.4, 8.4) }, 3, 6, 8 },
        .{ .{ point(8.4, 8.2), point(7.5, 8.9), point(7.3, 8.5), point(8.3, 8.6) }, 3, 9, 7 },
    }) |case| {
        const p, const radius, const x, const y = case;
        try raster.stroke(&scratch, &.{
            .{ .move = p[0] },
            .{ .cubic = .{ .control1 = p[1], .control2 = p[2], .to = p[3] } },
        }, .{ .matrix = .{ radius, 0, 0, radius } }, mask);
        try testing.expectEqual(255, pixels[y * 16 + x]);
    }
}

test "a nib wider than the turn sweeps all it passes" {
    var scratch: raster.Scratch = undefined;
    var pixels: [64]u8 = undefined;
    const mask: raster.Mask = .{ .pixels = &pixels, .width = 8, .height = 8, .stride = 8 };
    // Half way the path points down at (5, 4), so the nib lies from 1 to 9
    // along y = 4 and pokes out behind both ends, which are at x = 2.
    try raster.stroke(&scratch, &.{
        .{ .move = point(2, 3) },
        .{ .cubic = .{ .control1 = point(6, 3), .control2 = point(6, 5), .to = point(2, 5) } },
    }, .{ .matrix = .{ 4, 0, 0, 4 } }, mask);
    try testing.expect(pixels[3 * 8 + 1] > 128 and pixels[4 * 8 + 1] > 128);
    try expectPixel(0, &pixels, 1, 0);
    for (2..5) |x| for (0..8) |y| try expectPixel(255, &pixels, x, y);

    // On three quarters of a circle by 1 the nib always lies across the
    // center, from 1.5 on one side to 3.5 on the other.
    const k = 0.5523;
    try raster.stroke(&scratch, &.{
        .{ .move = point(3, 4) },
        .{ .cubic = .{
            .control1 = point(3, 4 - k),
            .control2 = point(4 - k, 3),
            .to = point(4, 3),
        } },
        .{ .cubic = .{
            .control1 = point(4 + k, 3),
            .control2 = point(5, 4 - k),
            .to = point(5, 4),
        } },
        .{ .cubic = .{
            .control1 = point(5, 4 + k),
            .control2 = point(4 + k, 5),
            .to = point(4, 5),
        } },
    }, .{ .matrix = .{ 2.5, 0, 0, 2.5 } }, mask);
    for (3..5) |x| for (3..5) |y| try expectPixel(255, &pixels, x, y);
    try expectPixel(0, &pixels, 1, 6);

    // Down and up again within a small part of a step, so half a circle by 3
    // around (4, 4) shows below. In x from 0 to 1, √(9 - x²) is 2.943 on average.
    for ([_]f32{ 0.005, 0.01, 0.02, 0.04 }) |e| {
        try raster.stroke(&scratch, &.{
            .{ .move = point(4 - e, 0) },
            .{ .quad = .{ .control = point(4, 8), .to = point(4 + e, 0) } },
        }, .{ .matrix = .{ 3, 0, 0, 3 } }, mask);
        try expectPixel(241, &pixels, 3, 6);
        try expectPixel(241, &pixels, 4, 6);
    }
}

test "a contour without length leaves a dot between its caps" {
    var scratch: raster.Scratch = undefined;
    var pixels: [64]u8 = undefined;
    const mask: raster.Mask = .{ .pixels = &pixels, .width = 8, .height = 8, .stride = 8 };
    const p = point(4, 4);
    for ([_]Command{
        .{ .line = p },
        .{ .cubic = .{ .control1 = p, .control2 = p, .to = p } },
        .close,
    }) |command| {
        for ([_]Cap{ .butt, .round, .square }, [_]u32{ 0, 2 * 804, 2 * 1024 }) |kind, area| {
            const pen: Pen = .{ .matrix = .{ 2, 0, 0, 1 }, .cap = kind };
            try raster.stroke(&scratch, &.{ .{ .move = p }, command }, pen, mask);
            var ink: u32 = 0;
            for (pixels) |pixel| ink += pixel;
            // Areas in 1/256 of a pixel. The ellipse has 2π of them.
            try testing.expectApproxEqAbs(
                @as(f32, @floatFromInt(area)),
                @as(f32, @floatFromInt(ink)) * 256 / 255,
                8,
            );
        }
    }
}

test "invalid strokes leave the mask alone, and a flat nib clears it" {
    var scratch: raster.Scratch = undefined;
    var pixels: [1]u8 = .{42};
    const mask: raster.Mask = .{ .pixels = &pixels, .width = 1, .height = 1, .stride = 1 };
    const path = [_]Command{ .{ .move = point(0, 0) }, .{ .line = point(1, 1) } };
    const round: Pen = .{ .matrix = .{ 1, 0, 0, 1 } };
    try testing.expectError(error.InvalidPath, raster.stroke(&scratch, path[1..], round, mask));
    try testing.expectError(error.InvalidPath, raster.stroke(&scratch, &.{.close}, round, mask));
    for ([_]Pen{
        .{ .matrix = .{ raster.coordinate_max, 0, 0, 1 }, .cap = .square },
        .{ .matrix = .{ math.nan(f64), 0, 0, 1 } },
        .{ .matrix = .{ 1, 0, 0, 1 }, .miter_limit = 0.5 },
    }) |pen| try testing.expectError(error.InvalidPath, raster.stroke(&scratch, &path, pen, mask));
    // A cap as wide as this takes more edges than there are.
    const wide: Pen = .{ .matrix = .{ 1e6, 0, 0, 1e6 }, .cap = .round };
    try testing.expectError(error.PathCapacity, raster.stroke(&scratch, &path, wide, mask));
    try testing.expectEqual(42, pixels[0]);
    // All but the first have a trace of area, as rounding can leave.
    for ([_][4]f64{ .{ 1, 1, 1, 1 }, .{ 0.9, 0.3, 0.3, 0.1 }, .{ 0.9, 0.3, 1e-17, 0 } }) |matrix| {
        pixels[0] = 42;
        try raster.stroke(&scratch, &path, .{ .matrix = matrix, .cap = .round }, mask);
        try testing.expectEqual(0, pixels[0]);
    }
}

test "a hairpin tighter than the finest step still sweeps a wide nib" {
    var scratch: raster.Scratch = undefined;
    var pixels: [24 * 24]u8 = undefined;
    const mask: raster.Mask = .{ .pixels = &pixels, .width = 24, .height = 24, .stride = 24 };
    for ([_]f32{ 0.25, 0.05, 0.03, 0.01 }) |e| {
        try raster.stroke(&scratch, &.{
            .{ .move = point(10, 12 - e) },
            .{ .cubic = .{
                .control1 = point(13, 12 - e),
                .control2 = point(13, 12 + e),
                .to = point(10, 12 + e),
            } },
        }, .{ .matrix = .{ 4, 0, 0, 4 } }, mask);
        try testing.expectEqual(255, pixels[11 * 24 + 9]);
    }
}

test "a curve that swings away and back within one step sweeps a wide nib" {
    var scratch: raster.Scratch = undefined;
    var pixels: [24 * 24]u8 = undefined;
    const mask: raster.Mask = .{ .pixels = &pixels, .width = 24, .height = 24, .stride = 24 };
    try raster.stroke(&scratch, &.{
        .{ .move = point(12.13, 12.6) },
        .{ .cubic = .{
            .control1 = point(10.89, 10.87),
            .control2 = point(12.26, 12.68),
            .to = point(10.75, 10.84),
        } },
    }, .{ .matrix = .{ 6, 0, 0, 6 } }, mask);
    try testing.expectEqual(255, pixels[11 * 24 + 6]);
}

test "a malformed stroke is InvalidPath for any nib" {
    var scratch: raster.Scratch = undefined;
    var pixels: [1]u8 = .{42};
    const mask: raster.Mask = .{ .pixels = &pixels, .width = 1, .height = 1, .stride = 1 };
    const line = [_]Command{.{ .line = point(1, 1) }};
    const bad = [_]Command{ .{ .move = point(0, 0) }, .{ .line = point(math.nan(f32), 1) } };
    const flat: Pen = .{ .matrix = .{ 1, 1, 1, 1 } };
    try testing.expectError(error.InvalidPath, raster.stroke(&scratch, &line, flat, mask));
    try testing.expectError(error.InvalidPath, raster.stroke(&scratch, &bad, flat, mask));
    const curve = [_]Command{.{ .cubic = .{
        .control1 = point(1e6, 0),
        .control2 = point(-1e6, 5),
        .to = point(4, 4),
    } }};
    const round: Pen = .{ .matrix = .{ 1, 0, 0, 1 } };
    try testing.expectError(error.InvalidPath, raster.stroke(&scratch, &curve, round, mask));
    try testing.expectEqual(42, pixels[0]);
}

test "a growing scratch skips the dashes and curves that lie far outside" {
    var scratch: raster.GrowingScratch = .init(testing.allocator, .{});
    defer scratch.deinit();
    var pixels: [64]u8 = undefined;
    const mask: raster.Mask = .{ .pixels = &pixels, .width = 8, .height = 8, .stride = 8 };
    const pen: Pen = .{ .matrix = .{ 0.5, 0, 0, 0.5 }, .dashes = &.{ 6, 10 } };
    // Dashes of three pixels in eight begin at each multiple of eight.
    const far = 1 << 30;
    try raster.stroke(&scratch, &.{
        .{ .move = point(-far, 1.5) }, .{ .line = point(far, 1.5) },
        .{ .move = point(4.5, -far) }, .{ .line = point(4.5, far) },
        .{ .move = point(-far, -9) },  .{ .line = point(far, -9) },
    }, pen, mask);
    for (0..64) |i| {
        const x = i % 8;
        const y = i / 8;
        const ink = (y == 1 and x < 3) or (x == 4 and y < 3);
        try expectPixel(if (ink) 255 else 0, &pixels, x, y);
    }
    // Too many dashes in view for the limits, but none of them out of view.
    const fine: Pen = .{ .matrix = .{ 0.5, 0, 0, 0.5 }, .dashes = &.{1e-9} };
    const seen = [_]Command{ .{ .move = point(-far, 4) }, .{ .line = point(far, 4) } };
    const unseen = [_]Command{ .{ .move = point(-far, -4) }, .{ .line = point(far, -4) } };
    try testing.expectError(error.PathCapacity, raster.stroke(&scratch, &seen, fine, mask));
    try raster.stroke(&scratch, &unseen, fine, mask);
    try testing.expect(std.mem.allEqual(u8, &pixels, 0));

    // Half a circle around (4, r + 4), so flat that its stroke is a band at y = 4.
    for ([_]f32{ 1e7, 1e9 }) |r| {
        const k = 0.5523 * r;
        try raster.stroke(&scratch, &.{
            .{ .move = point(4 - r, 4 + r) },
            .{ .cubic = .{
                .control1 = point(4 - r, 4 + r - k),
                .control2 = point(4 - k, 4),
                .to = point(4, 4),
            } },
            .{ .cubic = .{
                .control1 = point(4 + k, 4),
                .control2 = point(4 + r, 4 + r - k),
                .to = point(4 + r, 4 + r),
            } },
        }, .{ .matrix = .{ 2, 0, 0, 2 } }, mask);
        for (0..64) |i| {
            const ink = i / 8 >= 2 and i / 8 < 6;
            try expectPixel(if (ink) 255 else 0, &pixels, i % 8, i / 8);
        }
        try testing.expect(scratch.edge_count < 10000);
    }
    // A flat curve through the mask, after a corner far away that turns a little. The
    // outline starts again where the curve comes into view, and not at that corner.
    for ([_]f32{ -3e6, 3e6 }) |bend| {
        const start = point(-1e8, 4);
        const curve: Command = .{ .cubic = .{
            .control1 = point(-3e7, 4 + bend),
            .control2 = point(3e7, 4 - bend),
            .to = point(1e8, 4),
        } };
        const nib: Pen = .{ .matrix = .{ 2, 0, 0, 2 } };
        try raster.stroke(&scratch, &.{ .{ .move = start }, curve }, nib, mask);
        const expected = pixels;
        try testing.expect(!std.mem.allEqual(u8, &expected, 0));
        try raster.stroke(
            &scratch,
            &.{ .{ .move = point(-1.1e8, 4) }, .{ .line = start }, curve },
            nib,
            mask,
        );
        try testing.expectEqualSlices(u8, &expected, &pixels);
    }
    // The nib covers the mask from a cap that is far away.
    try raster.stroke(&scratch, &.{
        .{ .move = point(-1e9, 4) }, .{ .line = point(-1e9, 5) },
    }, .{ .matrix = .{ 1e9 + 4, 0, 0, 1e9 + 4 }, .cap = .round }, mask);
    for (0..64) |i| try expectPixel(if (i % 8 < 4) 255 else 0, &pixels, i % 8, i / 8);
}
