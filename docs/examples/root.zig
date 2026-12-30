//! Examples for the guide, compiled as a consumer of the raster package.

const std = @import("std");
const testing = std.testing;

const raster = @import("raster");

test "fill a mask" {
    var scratch: raster.Scratch = undefined;
    var pixels: [16 * 16]u8 = undefined;
    try raster.fill(&scratch, &.{
        .{ .move = .{ .x = 2, .y = 2 } },
        .{ .line = .{ .x = 14, .y = 2 } },
        .{ .line = .{ .x = 8, .y = 14 } },
        .close,
    }, .nonzero, .{
        .pixels = &pixels,
        .width = 16,
        .height = 16,
        .stride = 16,
    });
    try testing.expectEqual(@as(u8, 255), pixels[4 * 16 + 8]);
    try testing.expectEqual(@as(u8, 0), pixels[0]);
}

test "even_odd cuts a hole where nonzero fills" {
    const path = [_]raster.Command{
        .{ .move = .{ .x = 0, .y = 0 } },
        .{ .line = .{ .x = 4, .y = 0 } },
        .{ .line = .{ .x = 4, .y = 4 } },
        .{ .line = .{ .x = 0, .y = 4 } },
        .close,
        .{ .move = .{ .x = 1, .y = 1 } },
        .{ .line = .{ .x = 3, .y = 1 } },
        .{ .line = .{ .x = 3, .y = 3 } },
        .{ .line = .{ .x = 1, .y = 3 } },
        .close,
    };
    var scratch: raster.Scratch = undefined;
    var pixels: [2 * 2]u8 = undefined;
    const mask: raster.Mask = .{ .pixels = &pixels, .width = 2, .height = 2, .stride = 2 };
    try raster.fill(&scratch, &path, .nonzero, mask);
    try testing.expectEqual(@as(u8, 255), pixels[0]);
    try testing.expectEqual(@as(u8, 255), pixels[3]);
    try raster.fill(&scratch, &path, .even_odd, mask);
    try testing.expectEqual(@as(u8, 255), pixels[0]);
    try testing.expectEqual(@as(u8, 0), pixels[3]);
}

test "a failed fill leaves the mask unchanged" {
    var scratch: raster.Scratch = undefined;
    var pixels: [1]u8 = .{42};
    const mask: raster.Mask = .{ .pixels = &pixels, .width = 1, .height = 1, .stride = 1 };
    const start: raster.Command = .{ .move = .{ .x = 0, .y = 0 } };
    try testing.expectError(
        error.InvalidPath,
        raster.fill(&scratch, &.{start}, .nonzero, mask),
    );
    try testing.expectEqual(@as(u8, 42), pixels[0]);
}

test "stroke an open contour" {
    var scratch: raster.Scratch = undefined;
    var pixels: [16 * 16]u8 = undefined;
    try raster.stroke(&scratch, &.{
        .{ .move = .{ .x = 2, .y = 8 } },
        .{ .line = .{ .x = 14, .y = 8 } },
    }, .{
        .matrix = .{ 2, 0, 0, 2 },
        .cap = .round,
    }, .{
        .pixels = &pixels,
        .width = 16,
        .height = 16,
        .stride = 16,
    });
    try testing.expectEqual(@as(u8, 255), pixels[8 * 16 + 8]);
    try testing.expectEqual(@as(u8, 0), pixels[2 * 16 + 8]);
}

test "dashes alternate along a contour" {
    var scratch: raster.Scratch = undefined;
    var pixels: [8]u8 = undefined;
    try raster.stroke(&scratch, &.{
        .{ .move = .{ .x = 0, .y = 0.5 } },
        .{ .line = .{ .x = 8, .y = 0.5 } },
    }, .{
        .matrix = .{ 0.5, 0, 0, 0.5 },
        .dashes = &.{ 2, 2 },
    }, .{
        .pixels = &pixels,
        .width = 8,
        .height = 1,
        .stride = 8,
    });
    try testing.expectEqual(@as(u8, 255), pixels[0]);
    try testing.expectEqual(@as(u8, 0), pixels[1]);
    try testing.expectEqual(@as(u8, 255), pixels[2]);
}

test "growing storage clips coordinates at any distance" {
    var scratch: raster.GrowingScratch = .init(testing.allocator, .{});
    defer scratch.deinit();
    var pixels: [8 * 8]u8 = undefined;
    try raster.fill(&scratch, &.{
        .{ .move = .{ .x = -1e9, .y = -1e9 } },
        .{ .line = .{ .x = 1e9, .y = -1e9 } },
        .{ .line = .{ .x = 1e9, .y = 1e9 } },
        .{ .line = .{ .x = -1e9, .y = 1e9 } },
        .close,
    }, .nonzero, .{ .pixels = &pixels, .width = 8, .height = 8, .stride = 8 });
    try testing.expectEqual(@as(u8, 255), pixels[0]);
    try testing.expectEqual(@as(u8, 255), pixels[63]);
}

test "growing storage limits reject before painting" {
    var scratch: raster.GrowingScratch = .init(testing.allocator, .{
        .limits = .{ .edges = 1 },
    });
    defer scratch.deinit();
    var pixels: [8 * 8]u8 = @splat(7);
    const mask: raster.Mask = .{ .pixels = &pixels, .width = 8, .height = 8, .stride = 8 };
    try testing.expectError(error.PathCapacity, raster.fill(&scratch, &.{
        .{ .move = .{ .x = 0, .y = 0 } },
        .{ .line = .{ .x = 8, .y = 0 } },
        .{ .line = .{ .x = 8, .y = 8 } },
        .{ .line = .{ .x = 0, .y = 8 } },
        .close,
    }, .nonzero, mask));
    try testing.expectEqual(@as([8 * 8]u8, @splat(7)), pixels);
}

test "fillRows streams covered rows" {
    var scratch: raster.GrowingScratch = .init(testing.allocator, .{});
    defer scratch.deinit();
    const box: raster.Box = .{ .width = 8, .height = 8 };
    var rows = try raster.fillRows(&scratch, &.{
        .{ .move = .{ .x = 2, .y = 2 } },
        .{ .line = .{ .x = 6, .y = 2 } },
        .{ .line = .{ .x = 6, .y = 6 } },
        .{ .line = .{ .x = 2, .y = 6 } },
        .close,
    }, .nonzero, box);
    var count: usize = 0;
    while (rows.next()) |row| {
        count += 1;
        try testing.expectEqual(@as(usize, 2), row.x);
        try testing.expectEqual(count + 1, row.y);
        try testing.expectEqual(@as(usize, 4), row.levels.len);
        try testing.expectEqual(@as(u8, 255), row.levels[0]);
    }
    try testing.expectEqual(@as(usize, 4), count);
}

test "glyph integrates a closed square" {
    var scratch: raster.Scratch = undefined;
    var glyph: raster.Glyph = .init(&scratch, 0, 0);
    try glyph.appendBounded(.{ .move = .{ .x = 1, .y = 1 } });
    try glyph.appendBounded(.{ .line = .{ .x = 7, .y = 1 } });
    try glyph.appendBounded(.{ .line = .{ .x = 7, .y = 7 } });
    try glyph.appendBounded(.{ .line = .{ .x = 1, .y = 7 } });
    try glyph.appendBounded(.close);
    var pixels: [8 * 8]u8 = undefined;
    const exact = try glyph.finish(&scratch, &pixels, 8, 8);
    try testing.expect(exact);
    try testing.expectEqual(@as(u8, 255), pixels[4 * 8 + 4]);
    try testing.expectEqual(@as(u8, 0), pixels[0]);
}

test "GlyphScratch reserves storage for a glyph" {
    var scratch: raster.GlyphScratch = .{
        .edges = &.{},
        .heads = &.{},
        .breaks = &.{},
        .crossings = &.{},
        .coverage = &.{},
        .touched = &.{},
    };
    defer scratch.deinit(testing.allocator);
    try scratch.reserve(testing.allocator, 64, 8, 8);
    var glyph: raster.Glyph = .init(&scratch, 0, 0);
    try glyph.appendBounded(.{ .move = .{ .x = 1, .y = 1 } });
    try glyph.appendBounded(.{ .line = .{ .x = 7, .y = 1 } });
    try glyph.appendBounded(.{ .line = .{ .x = 7, .y = 7 } });
    try glyph.appendBounded(.{ .line = .{ .x = 1, .y = 7 } });
    try glyph.appendBounded(.close);
    var pixels: [8 * 8]u8 = undefined;
    try testing.expect(try glyph.finish(&scratch, &pixels, 8, 8));
    try testing.expectEqual(@as(u8, 255), pixels[4 * 8 + 4]);
    try testing.expectEqual(@as(u8, 0), pixels[0]);
}
