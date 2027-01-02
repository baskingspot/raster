//! Row benchmarks: fillRows and strokeRows over a fixed box.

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

pub fn benchmarkFillRows(b: *testingx.B) !void {
    var scratch: raster.GrowingScratch = .init(b.allocator, .{});
    defer scratch.deinit();
    const box: raster.Box = .{ .width = side, .height = side };
    var sink: u64 = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        var rows = try raster.fillRows(&scratch, b.blackBox(polygon[0..]), .nonzero, box);
        while (rows.next()) |row| {
            const x: u64 = @intCast(row.x);
            const y: u64 = @intCast(row.y);
            const level: u64 = @intCast(row.levels[0]);
            sink +%= x +% y +% level;
        }
    }
}

/// A line of curved outlines, most of them beyond the right edge of the mask.
pub fn benchmarkFillRowsLongLine(b: *testingx.B) !void {
    const path = try b.allocator.alloc(raster.Command, 4 * 1000);
    defer b.allocator.free(path);
    for (0..path.len / 4) |i| {
        const x: f32 = @floatFromInt(12 * i);
        const y = 8 + @as(f32, @floatFromInt(i % 13)) / 32;
        path[i * 4 ..][0..4].* = .{
            .{ .move = point(x, y) },
            .{ .quad = .{ .control = point(x + 5, y - 15), .to = point(x + 10, y) } },
            .{ .quad = .{ .control = point(x + 5, y + 15), .to = point(x, y) } },
            .close,
        };
    }
    var scratch: raster.GrowingScratch = .init(b.allocator, .{});
    defer scratch.deinit();
    const box: raster.Box = .{ .width = 1000, .height = 16 };
    var sink: u64 = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        var rows = try raster.fillRows(&scratch, b.blackBox(path), .nonzero, box);
        while (rows.next()) |row| sink +%= row.levels[0];
    }
}

pub fn benchmarkStrokeRows(b: *testingx.B) !void {
    var scratch: raster.GrowingScratch = .init(b.allocator, .{});
    defer scratch.deinit();
    const box: raster.Box = .{ .width = side, .height = side };
    const pen: raster.Pen = .{ .matrix = .{ 3, 0, 0, 3 } };
    var sink: u64 = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        var rows = try raster.strokeRows(&scratch, b.blackBox(polyline[0..]), pen, box);
        while (rows.next()) |row| {
            const x: u64 = @intCast(row.x);
            const y: u64 = @intCast(row.y);
            const level: u64 = @intCast(row.levels[0]);
            sink +%= x +% y +% level;
        }
    }
}
