//! A path rasterizer in Zig: fills and strokes to 8-bit coverage masks, with no C.
//! Coordinates are device pixels, y down. Nonzero fills use signed crossings.
//! Curves flatten at uniform parameter steps with a 1/128 pixel per-axis tolerance.
//! Whole glyphs flatten quadratics within 1/48 pixel, corrected for lost area.
//! Whole glyphs integrate nonzero spans between vertex and crossing events.
//! General paths and glyphs beyond the sweep budget use 32 strip midpoints per row.
//! Crossings include the lower y value and exclude the higher one, so thin details
//! between samples can disappear. Coverage is rounded to the nearest A8 value.

const std = @import("std");
const math = std.math;
const Allocator = std.mem.Allocator;
const testing = std.testing;
const builtin = @import("builtin");

const Stroker = @import("Stroker.zig");

pub const Cap = Stroker.Cap;
pub const Join = Stroker.Join;
pub const Pen = Stroker.Pen;

pub const Point = struct {
    x: f32,
    y: f32,

    pub fn checked(p: Point) !Vec {
        if (!(@abs(p.x) <= coordinate_max and @abs(p.y) <= coordinate_max))
            return error.InvalidPath;
        return .{ p.x, p.y };
    }
};

pub const Command = union(enum) {
    move: Point,
    line: Point,
    quad: struct { control: Point, to: Point },
    cubic: struct { control1: Point, control2: Point, to: Point },
    close,
};

pub const Rule = enum { nonzero, even_odd };

/// The mask bounds are the clip. Pixel (0, 0) starts at (left, top).
pub const Mask = struct {
    pixels: []u8,
    width: usize,
    height: usize,
    stride: usize,
    left: i32 = 0,
    top: i32 = 0,
};

pub const commands_max = 512;
pub const edges_max = 2048;
pub const side_max = 256;
pub const coordinate_max = 1 << 20;
const samples = 32;
// Fixed-point column differences cancel exactly, so roundoff on one side
// of a glyph cannot affect a later stem. Even edges_max * samples fits.
const area_unit = 1 << 40;
const Vec = @Vector(2, f64);
pub const Edge = struct {
    low: [2]f64,
    high: [2]f64,
    delta: i32,
    next: u16 = undefined,
    end: u16 = none, // Glyph continuation, overwritten with end strip when sampled.
};
pub const Edges = std.ArrayList(Edge);
const Column = struct { full: i64 = 0, part: i64 = 0 };
const none = math.maxInt(u16);
const Crossing = struct {
    x: [2]f64,
    delta: i32,
    index: u16,
    end: u16,

    fn before(_: void, a: Crossing, b: Crossing) bool {
        // Ties at the first sample must not split a strip group differently
        // depending on the order inherited from the previous row.
        return a.x[0] < b.x[0] or (a.x[0] == b.x[0] and a.x[1] < b.x[1]);
    }
};

/// Pass undefined storage, disjoint from commands and pixels. Reuse between fills.
pub const Scratch = Workspace(commands_max, edges_max, side_max);

/// The same storage with room for whatever one glyph needs. Contents do not
/// survive reserve, so start the glyph again after growing.
pub const GlyphScratch = struct {
    /// Strips and edge indices are 16 bits.
    pub const side_max = math.maxInt(u16) / samples;
    pub const edges_max = none;

    edges: []Edge = &.{},
    heads: []u16 = &.{},
    breaks: []u32 = &.{},
    crossings: []Crossing = &.{},
    coverage: []Column = &.{},

    comptime {
        std.debug.assert(GlyphScratch.edges_max * samples * area_unit <= math.maxInt(i64));
    }

    pub fn deinit(self: *GlyphScratch, gpa: Allocator) void {
        gpa.free(self.edges);
        gpa.free(self.heads);
        gpa.free(self.breaks);
        gpa.free(self.crossings);
        gpa.free(self.coverage);
        self.* = undefined;
    }

    pub fn reserve(
        self: *GlyphScratch,
        gpa: Allocator,
        edge_count: usize,
        width: usize,
        height: usize,
    ) !void {
        if (edge_count > GlyphScratch.edges_max) return error.PathCapacity;
        if (width > GlyphScratch.side_max or height > GlyphScratch.side_max)
            return error.InvalidMask;
        try replace(gpa, &self.edges, edge_count);
        try replace(gpa, &self.crossings, edge_count);
        try replace(gpa, &self.heads, height * samples);
        try replace(gpa, &self.breaks, height);
        try replace(gpa, &self.coverage, width + 1);
    }

    fn replace(gpa: Allocator, slice: anytype, count: usize) !void {
        if (slice.len >= count) return;
        const next = try gpa.alloc(@TypeOf(slice.*[0]), count);
        gpa.free(slice.*);
        slice.* = next;
    }
};

/// Scratch for other limits. An edge takes 64 bytes.
pub fn Workspace(command_limit: usize, edge_limit: usize, side: usize) type {
    std.debug.assert(side * samples <= math.maxInt(u16));
    std.debug.assert(edge_limit <= none);
    std.debug.assert(edge_limit * samples * area_unit <= math.maxInt(i64));
    return struct {
        pub const command_capacity = command_limit;
        edges: [edge_limit]Edge,
        /// Of the last path, as a measure of its cost.
        edge_count: usize,
        /// The pixels in height that its edges cross, all together.
        travel: usize,
        heads: [side * samples]u16,
        breaks: [side]u32,
        crossings: [edge_limit]Crossing,
        coverage: [side + 1]Column,
    };
}

/// Replace A8 coverage, preserving row padding. Empty paths clear the mask.
/// Every contour requires move and close. Errors leave the destination intact.
/// Capacity counts flattened segments including horizontal and closing lines.
/// Pass a pointer to Scratch or another Workspace.
pub fn fill(scratch: anytype, commands: []const Command, rule: Rule, mask: Mask) !void {
    try check(scratch, commands, mask);
    var edges: Edges = .initBuffer(&scratch.edges);
    try flatten(&edges, commands);
    scratch.edge_count = edges.items.len;
    scratch.travel = 0;
    if (mask.width == 0 or mask.height == 0) return;
    scratch.travel = sampled(scratch, edges.items, rule, mask);
}

/// Replace A8 coverage with a stroked path. A contour without close is open.
/// Otherwise as fill. Capacity counts the segments of the outline.
pub fn stroke(scratch: anytype, commands: []const Command, pen: Pen, mask: Mask) !void {
    try check(scratch, commands, mask);
    var edges: Edges = .initBuffer(&scratch.edges);
    try Stroker.outline(&edges, commands, pen);
    scratch.edge_count = edges.items.len;
    scratch.travel = 0;
    if (mask.width == 0 or mask.height == 0) return;
    scratch.travel = sampled(scratch, edges.items, .nonzero, mask);
}

fn check(scratch: anytype, commands: []const Command, mask: Mask) !void {
    const side = scratch.breaks.len;
    if (mask.width > side or mask.height > side or mask.stride < mask.width)
        return error.InvalidMask;
    if (mask.width != 0 and mask.height != 0) {
        if (mask.pixels.len < mask.width or
            mask.height - 1 > (mask.pixels.len - mask.width) / mask.stride)
            return error.InvalidMask;
    }
    if (commands.len > @TypeOf(scratch.*).command_capacity) return error.PathCapacity;
}

// Returns the pixels in height that the edges cross, all together.
fn sampled(scratch: anytype, edges: []Edge, rule: Rule, mask: Mask) usize {
    const top: f64 = @floatFromInt(mask.top);
    // Bucket edges by their first sampled strip. One bit per strip marks
    // where the active set changes, including edges that only end there.
    @memset(scratch.heads[0 .. mask.height * samples], none);
    @memset(scratch.breaks[0..mask.height], 0);
    var travel: usize = 0;
    for (edges, 0..) |*edge, index| {
        const range = sampleRange(.{ edge.low[1], edge.high[1] }, top, mask.height);
        const start = range[0];
        const end = range[1];
        if (start == end) continue;
        travel += end - start;
        edge.next = scratch.heads[start];
        scratch.heads[start] = @intCast(index);
        edge.end = end;
        scratch.breaks[start / samples] |= @as(u32, 1) << @truncate(start);
        if (end / samples < mask.height) scratch.breaks[end / samples] |= @as(
            u32,
            1,
        ) << @truncate(end);
    }
    var active: std.ArrayList(Crossing) = .initBuffer(scratch.crossings[0..]);
    for (0..mask.height) |row| {
        const pixels = mask.pixels[row * mask.stride ..][0..mask.width];
        scanRow(scratch, &active, row, rule, @floatFromInt(mask.left), top, pixels);
    }
    return travel / samples;
}

fn sampleRange(y: Vec, top: f64, height: usize) @Vector(2, u16) {
    // Round up to a half-strip before translating, then truncate after
    // clipping. An exact midpoint stays in its strip; any value above it
    // rounds to the next strip, even just above a negative midpoint.
    const index = @ceil(y * splat(2 * samples)) * splat(0.5);
    const limit = splat(@floatFromInt(height * samples));
    return @intFromFloat(@min(limit, @max(splat(0), index - splat(top * samples))));
}

fn flatten(edges: *Edges, commands: []const Command) !void {
    var start: ?Vec = null;
    var current: Vec = undefined;
    for (commands) |command| {
        if (command == .move) {
            if (start != null) return error.InvalidPath;
            current = try command.move.checked();
            start = current;
            continue;
        }
        const first = start orelse return error.InvalidPath;
        switch (command) {
            .move => unreachable,
            .line => |to| {
                const end = try to.checked();
                edges.appendBounded(line(current, end)) catch return error.PathCapacity;
                current = end;
            },
            .quad => |q| {
                const control = try q.control.checked();
                const end = try q.to.checked();
                // Degree elevation preserves the curve and shares the error bound.
                const a = current + (control - current) * @as(Vec, @splat(2.0 / 3.0));
                const b = end + (control - end) * @as(Vec, @splat(2.0 / 3.0));
                try cubic(edges, current, a, b, end);
                current = end;
            },
            .cubic => |c| {
                const end = try c.to.checked();
                try cubic(edges, current, try c.control1.checked(), try c.control2.checked(), end);
                current = end;
            },
            .close => {
                edges.appendBounded(line(current, first)) catch return error.PathCapacity;
                start = null;
            },
        }
    }
    if (start != null) return error.InvalidPath;
}

pub fn line(a: Vec, b: Vec) Edge {
    return if (a[1] < b[1])
        .{ .low = a, .high = b, .delta = 1 }
    else
        .{ .low = b, .high = a, .delta = -1 };
}

pub const tolerance = 1.0 / 128.0;

/// Equal steps of the parameter that keep the chords within the tolerance.
pub fn cubicSegments(start: Vec, a: Vec, b: Vec, end: Vec) f64 {
    // Linear interpolation error per axis is at most max |B''| / (8 n²).
    // B'' is linear, so its endpoints suffice.
    const bend = @max(@abs((b - a) - (a - start)), @abs((end - b) - (b - a)));
    return @max(1, @ceil(@sqrt(6 * @reduce(.Max, bend) / (8 * tolerance))));
}

fn cubic(edges: *Edges, start: Vec, a: Vec, b: Vec, end: Vec) !void {
    const count = cubicSegments(start, a, b, end);
    // Reject before converting n.
    if (count > @as(
        f64,
        @floatFromInt(edges.capacity - edges.items.len),
    )) return error.PathCapacity;
    var previous = start;
    const segments = edges.addManyAsSliceAssumeCapacity(@intFromFloat(count));
    const lo = @min(start, a, b, end);
    const hi = @max(start, a, b, end);
    var steps: Vec = .{ 1, count - 1 };
    for (segments[0 .. segments.len - 1]) |*segment| {
        // Reversal must swap the weights exactly, even for loops. Pair like
        // terms so rounding cannot move a retraced vertex across a sample.
        const weights = steps / splat(count);
        steps += Vec{ 1, -1 };
        const t = splat(weights[0]);
        const u = splat(weights[1]);
        const endpoints = start * u * u * u + end * t * t * t;
        const p = endpoints + (u * t) * @as(Vec, @splat(3)) * (a * u + b * t);
        const next = @select(f64, p < lo, lo, @select(f64, p > hi, hi, p));
        segment.* = line(previous, next);
        previous = next;
    }
    segments[segments.len - 1] = line(previous, end);
}

fn scanRow(
    scratch: anytype,
    active: *std.ArrayList(Crossing),
    row: usize,
    rule: Rule,
    left: f64,
    top: f64,
    pixels: []u8,
) void {
    const coverage = scratch.coverage[0 .. pixels.len + 1];
    @memset(coverage, .{});
    var breaks = scratch.breaks[row] & ~@as(u32, 1);
    // Between vertex events the set of edges is constant. Linear spans can
    // be summed from their first and last midpoints unless edges cross.
    var sample: usize = 0;
    while (sample < samples) {
        const at = row * samples + sample;
        var index = scratch.heads[at];
        var end: usize = @ctz(breaks);
        while (true) {
            const y: Vec = .{
                top + (@as(f64, @floatFromInt(at)) + 0.5) / samples,
                top + (@as(f64, @floatFromInt(row * samples + end)) - 0.5) / samples,
            };
            var previous = splat(-math.inf(f64));
            var inversions: u2 = 0;
            // Update the active set as we evaluate it. On a shorter retry the
            // bucket is already exhausted and every remaining edge ends after at.
            var i: usize = 0;
            while (true) {
                const edge_index = if (i < active.items.len and active.items[i].end != at)
                    active.items[i].index
                else blk: {
                    if (index == none) {
                        if (i == active.items.len) break;
                        _ = active.swapRemove(i);
                        continue;
                    }
                    // A curve usually continues in the same position in x order.
                    const slot = if (i == active.items.len)
                        active.addOneAssumeCapacity()
                    else
                        &active.items[i];
                    const start = index;
                    slot.* = newCrossing(scratch, index);
                    index = scratch.edges[index].next;
                    break :blk start;
                };
                const edge = scratch.edges[edge_index];
                const d = @as(Vec, edge.high) - @as(Vec, edge.low);
                const t = (y - splat(edge.low[1])) / splat(d[1]);
                const x = splat(edge.low[0]) + t * splat(d[0]);
                inversions |= @bitCast(previous > x);
                previous = x;
                active.items[i].x = x;
                i += 1;
            }
            if (inversions == 0 or ordered(active.items)) break;
            std.debug.assert(end > sample + 1);
            end = (sample + end) / 2;
            breaks |= @as(u32, 1) << @intCast(end);
        }
        addSpans(coverage, left, active.items, rule, @floatFromInt(end - sample));
        sample = end;
        breaks &= breaks -% 1;
    }
    var area: i64 = 0;
    for (pixels, coverage[0..pixels.len]) |*pixel, delta| {
        area += delta.full;
        pixel.* = @intCast(@divFloor(
            (area - delta.part) * 255 + samples * area_unit / 2,
            samples * area_unit,
        ));
    }
}

fn splat(value: f64) Vec {
    return @splat(value);
}

fn newCrossing(scratch: anytype, index: u16) Crossing {
    const edge = scratch.edges[index];
    return .{ .x = undefined, .index = index, .end = edge.end, .delta = edge.delta };
}

fn ordered(items: []Crossing) bool {
    std.debug.assert(items.len >= 2);
    // Match std's insertion cutoff but keep its full sort out of the hot loop.
    if (items.len > 24) {
        @call(.never_inline, std.mem.sortUnstable, .{ Crossing, items, {}, Crossing.before });
    } else {
        // Shift a run once rather than swapping the new edge past each neighbor.
        for (items[1..], 1..) |item, i| {
            if (!Crossing.before({}, item, items[i - 1])) continue;
            var j = i;
            while (j > 0 and Crossing.before({}, item, items[j - 1])) : (j -= 1) {
                items[j] = items[j - 1];
            }
            items[j] = item;
        }
    }
    for (items[1..], items[0 .. items.len - 1]) |b, a| if (a.x[1] > b.x[1]) return false;
    return true;
}

// Only an even number of crossings can return winding to zero. Skip pairs
// inside reinforced contours until the span closes.
fn addSpans(coverage: []Column, origin: f64, crossings: []const Crossing, rule: Rule, n: f64) void {
    const limit = origin + @as(f64, @floatFromInt(coverage.len - 1));
    var winding: i32 = 0;
    var start: usize = 0;
    var i: usize = 0;
    while (i < crossings.len) : (i += 2) {
        winding += crossings[i].delta + crossings[i + 1].delta;
        if (rule == .nonzero and winding != 0) continue;
        const a = crossings[start].x;
        const b = crossings[i + 1].x;
        start = i + 2;

        // Process both sides together when each stays in one column. The
        // crossings are ordered at both endpoints, so only the outer bounds matter.
        const first: Vec = .{ a[0], b[0] };
        const last: Vec = .{ a[1], b[1] };
        const cols = @floor(first);
        if (@reduce(.And, cols == @floor(last)) and cols[0] >= origin and cols[1] < limit) {
            const full: i64 = @intFromFloat(n * area_unit);
            const fraction = (first + last) * splat(0.5) - cols;
            const part: @Vector(
                2,
                i64,
            ) = @intFromFloat(fraction * splat(area_unit * n) + splat(0.5));
            const left: usize = @intFromFloat(cols[0] - origin);
            const right: usize = @intFromFloat(cols[1] - origin);
            coverage[left].full += full;
            coverage[left].part += part[0];
            coverage[right].full -= full;
            coverage[right].part -= part[1];
        } else {
            addCrossing(coverage, origin, a, n, 1);
            addCrossing(coverage, origin, b, n, -1);
        }
    }
    std.debug.assert(winding == 0);
}

// Start full coverage at the first column, then subtract the fraction to
// the left of the crossing in each column it touches.
noinline fn addCrossing(coverage: []Column, left: f64, x: Vec, n: f64, sign: i64) void {
    const width: i64 = @intCast(coverage.len - 1);
    const full: i64 = @intFromFloat(n * area_unit);
    const columns = @floor(x);
    const a: i64 = @intFromFloat(columns[0] - left);
    if (columns[0] == columns[1] and a >= 0 and a < width) {
        const col: usize = @intCast(a);
        const part: i64 = @intFromFloat(((x[0] + x[1]) * 0.5 - columns[0]) * (area_unit * n) + 0.5);
        coverage[col].full += sign * full;
        coverage[col].part += sign * part;
    } else {
        const sorted: Vec = if (x[0] <= x[1]) x else .{ x[1], x[0] };
        const start: i64 = @intFromFloat(@floor(sorted[0]) - left);
        const end: i64 = @intFromFloat(@ceil(sorted[1]) - left);
        const first: usize = @intCast(math.clamp(start, 0, width));
        const limit: usize = @intCast(math.clamp(end, 0, width));
        coverage[first].full += sign * full;
        for (first..limit) |col| {
            const local = sorted - splat(left + @as(f64, @floatFromInt(col)));
            const part: i64 = @intFromFloat(clippedSum(local, n) * area_unit + 0.5);
            coverage[col].part += sign * part;
        }
    }
}

// Sum clamp(x, 0, 1) for n evenly spaced samples, including both endpoints.
fn clippedSum(x: Vec, n: f64) f64 {
    const lo = x[0];
    const hi = x[1];
    if (hi <= 0) return 0;
    if (lo >= 1) return n;
    if (lo >= 0 and hi <= 1) return (lo + hi) * (0.5 * n);
    const step = (hi - lo) / (n - 1);
    const first = if (lo < 0) @ceil(-lo / step) else 0;
    const limit = if (hi > 1) @ceil((1 - lo) / step) else n;
    return n - limit + (limit - first) * (lo + (first + limit - 1) * (0.5 * step));
}

fn point(x: f32, y: f32) Point {
    return .{ .x = x, .y = y };
}

test "fractional rectangle clips to signed mask bounds and preserves padding" {
    var scratch: Scratch = undefined;
    var pixels: [7]u8 = @splat(77);
    const mask: Mask = .{
        .pixels = &pixels,
        .width = 3,
        .height = 2,
        .stride = 4,
        .left = -2,
        .top = 4,
    };
    try fill(&scratch, &.{
        .{ .move = point(-8, 4.25) }, .{ .line = point(-0.5, 4.25) },
        .{ .line = point(-0.5, 9) },  .{ .line = point(-8, 9) },
        .close,
    }, .nonzero, mask);
    try testing.expectEqualSlices(u8, &.{ 191, 96, 0, 77, 255, 128, 0 }, &pixels);
    try fill(&scratch, &.{}, .even_odd, mask);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 77, 0, 0, 0 }, &pixels);
}

test "nested contours distinguish parity, reinforcement and cancellation" {
    var scratch: Scratch = undefined;
    var pixels: [3]u8 = undefined;
    const mask: Mask = .{ .pixels = &pixels, .width = 3, .height = 1, .stride = 3 };
    var path = [_]Command{
        .{ .move = point(-1, -1) }, .{ .line = point(4, -1) },
        .{ .line = point(4, 2) },   .{ .line = point(-1, 2) },
        .close,                     .{ .move = point(1, 0) },
        .{ .line = point(2, 0) },   .{ .line = point(2, 1) },
        .{ .line = point(1, 1) },   .close,
    };
    try fill(&scratch, &path, .nonzero, mask);
    try testing.expectEqualSlices(u8, &.{ 255, 255, 255 }, &pixels);
    try fill(&scratch, &path, .even_odd, mask);
    try testing.expectEqualSlices(u8, &.{ 255, 0, 255 }, &pixels);
    std.mem.swap(Command, &path[6], &path[8]);
    try fill(&scratch, &path, .nonzero, mask);
    try testing.expectEqualSlices(u8, &.{ 255, 0, 255 }, &pixels);
}

test "self intersection and a shared vertex exactly on a sample" {
    var scratch: Scratch = undefined;
    var pixels: [4]u8 = undefined;
    const mask: Mask = .{ .pixels = &pixels, .width = 2, .height = 2, .stride = 2 };
    try fill(&scratch, &.{
        .{ .move = point(0, 0) }, .{ .line = point(0.515625, 0.515625) },
        .{ .line = point(2, 2) }, .{ .line = point(0, 2) },
        .{ .line = point(2, 0) }, .close,
    }, .even_odd, mask);
    try testing.expectEqualSlices(u8, &.{ 128, 128, 128, 128 }, &pixels);
}

test "clipped diagonals exchange order inside a row without a vertex event" {
    var scratch: Scratch = undefined;
    var pixels: [5]u8 = undefined;
    const mask: Mask = .{ .pixels = &pixels, .width = 5, .height = 1, .stride = 5 };
    for ([_]Rule{ .nonzero, .even_odd }) |rule| {
        try fill(&scratch, &.{
            .{ .move = point(-2, 0) }, .{ .line = point(7, 1) },
            .{ .line = point(5, 1) },  .{ .line = point(-1, 0) },
            .close,
        }, rule, mask);
        // Directly intersect the two lines with each of the 32 strip midpoints.
        for (pixels, 0..) |pixel, col| {
            const x: f64 = @floatFromInt(col);
            var area: f64 = 0;
            for (0..32) |i| {
                const y = (@as(f64, @floatFromInt(i)) + 0.5) / 32;
                const a = math.clamp(9 * y - 2, x, x + 1);
                const b = math.clamp(6 * y - 1, x, x + 1);
                area += @abs(b - a);
            }
            try testing.expectEqual(@as(u8, @intFromFloat(@round(area * 255 / 32))), pixel);
        }
    }
}

test "quadratic and asymmetric cubic agree with independent vertical integration" {
    var scratch: Scratch = undefined;
    var pixels: [18]u8 = undefined;
    const mask: Mask = .{ .pixels = &pixels, .width = 6, .height = 3, .stride = 6 };
    const end = point(6, 0);
    for ([_]Command{
        .{ .quad = .{ .control = point(3, 6), .to = end } },
        .{ .cubic = .{ .control1 = point(2, 6), .control2 = point(4, 0), .to = end } },
    }) |curve| {
        try fill(&scratch, &.{ .{ .move = point(0, 0) }, curve, .close }, .nonzero, mask);
        // Both curves have x = 6t. Integrate their exact heights across each pixel.
        const steps = 4096;
        for (pixels, 0..) |pixel, index| {
            const x: f64 = @floatFromInt(index % 6);
            const y: f64 = @floatFromInt(index / 6);
            var area: f64 = 0;
            for (0..steps) |i| {
                const t = (x + (@as(f64, @floatFromInt(i)) + 0.5) / steps) / 6;
                const height = if (curve == .quad) 12 * t * (1 - t) else 18 * t * (1 - t) * (1 - t);
                area += math.clamp(height - y, 0, 1);
            }
            try testing.expectApproxEqAbs(area * 255 / steps, @as(f64, @floatFromInt(pixel)), 3);
        }
    }
}

test "retracing a cubic on a sample row leaves no coverage" {
    var scratch: Scratch = undefined;
    var pixels: [3]u8 = undefined;
    const mask: Mask = .{ .pixels = &pixels, .width = 3, .height = 1, .stride = 3 };
    const unit = 1.0 / 4096.0;
    const start = point(0, -130 * unit);
    const a = point(1, 157 * unit);
    const b = point(2, 171 * unit);
    const end = point(3, -142 * unit);
    const forward: Command = .{ .cubic = .{ .control1 = a, .control2 = b, .to = end } };
    const reverse: Command = .{ .cubic = .{ .control1 = b, .control2 = a, .to = start } };
    for ([_]Rule{ .nonzero, .even_odd }) |rule| {
        // Move the middle segment just past the first sample at y = 1/64.
        var raised = forward;
        raised.cubic.control1.y += 4 * unit;
        raised.cubic.control2.y += 4 * unit;
        try fill(&scratch, &.{ .{ .move = start }, raised, .close }, rule, mask);
        try testing.expectEqualSlices(u8, &.{ 0, 8, 0 }, &pixels);
        try fill(&scratch, &.{ .{ .move = start }, forward, reverse, .close }, rule, mask);
        try testing.expectEqualSlices(u8, &.{ 0, 0, 0 }, &pixels);
    }
}

test "quadratic and cubic vertices match exactly in reverse, including loops" {
    const start = point(0, 0.015625);
    const points = [_]Point{ start, point(0, 2), point(3, 0.015625), point(-1.25, -0.3) };
    for (points) |end| {
        for (points) |a| {
            const quad: Command = .{ .quad = .{ .control = a, .to = end } };
            try expectReversal(start, quad, .{ .quad = .{ .control = a, .to = start } });
            for (points) |b| {
                const forward: Command = .{ .cubic = .{ .control1 = a, .control2 = b, .to = end } };
                const reverse: Command = .{ .cubic = .{
                    .control1 = b,
                    .control2 = a,
                    .to = start,
                } };
                try expectReversal(start, forward, reverse);
            }
        }
    }
}

fn expectReversal(start: Point, forward: Command, reverse: Command) !void {
    var scratch: Scratch = undefined;
    const path = [_]Command{ .{ .move = start }, forward, reverse, .close };
    var edges: Edges = .initBuffer(&scratch.edges);
    try flatten(&edges, &path);
    const segments = edges.items[0 .. edges.items.len - 1]; // Exclude close.
    try testing.expectEqual(0, segments.len % 2);
    for (segments[0 .. segments.len / 2], 0..) |out, i| {
        const back = segments[segments.len - 1 - i];
        const from = if (out.delta > 0) out.low else out.high;
        const to = if (back.delta > 0) back.high else back.low;
        try testing.expectEqual(from, to);
    }
    var pixels: [9]u8 = undefined;
    const mask: Mask = .{
        .pixels = &pixels,
        .width = 3,
        .height = 3,
        .stride = 3,
        .left = -1,
        .top = -1,
    };
    for ([_]Rule{ .nonzero, .even_odd }) |rule| {
        try fill(&scratch, &path, rule, mask);
        try testing.expectEqual(@as([9]u8, @splat(0)), pixels);
    }
}

test "invalid paths, exhausted scratch and invalid masks never partially write" {
    var scratch: Scratch = undefined;
    var pixels: [2]u8 = @splat(42);
    var mask: Mask = .{ .pixels = &pixels, .width = 1, .height = 2, .stride = 1 };
    const start: Command = .{ .move = point(0, 0) };
    try testing.expectError(error.InvalidPath, fill(&scratch, &.{start}, .nonzero, mask));
    try testing.expectError(error.InvalidPath, fill(&scratch, &.{.close}, .nonzero, mask));
    try testing.expectError(error.InvalidPath, fill(&scratch, &.{ start, start }, .nonzero, mask));
    for ([_]f32{ math.nan(f32), -math.inf(f32), coordinate_max + 1 }) |x| {
        const bad: Command = .{ .quad = .{ .control = point(x, 0), .to = point(1, 1) } };
        try testing.expectError(
            error.InvalidPath,
            fill(&scratch, &.{ start, bad, .close }, .nonzero, mask),
        );
    }
    const huge: Command = .{ .quad = .{ .control = point(coordinate_max, 0), .to = point(1, 1) } };
    try testing.expectError(
        error.PathCapacity,
        fill(&scratch, &.{ start, huge, .close }, .nonzero, mask),
    );
    const many: [commands_max + 1]Command = @splat(start);
    try testing.expectError(error.PathCapacity, fill(&scratch, &many, .nonzero, mask));
    for ([_]usize{ 0, 2, math.maxInt(usize) }) |stride| {
        mask.stride = stride;
        try testing.expectError(error.InvalidMask, fill(&scratch, &.{}, .nonzero, mask));
    }
    mask.height = side_max + 1;
    try testing.expectError(error.InvalidMask, fill(&scratch, &.{}, .nonzero, mask));
    try testing.expectEqualSlices(u8, &.{ 42, 42 }, &pixels);
}

test "the closing edge must fit even when the curve is clipped" {
    // ceil(sqrt(96 * bend)) leaves exactly one segment for close.
    const bend = 43640;
    var scratch: Scratch = undefined;
    var pixels: [1]u8 = .{42};
    const mask: Mask = .{ .pixels = &pixels, .width = 1, .height = 1, .stride = 1 };
    const start: Command = .{ .move = point(0, 0) };
    const curve: Command = .{ .cubic = .{
        .control1 = point(bend, 1),
        .control2 = point(bend, 2),
        .to = point(0, 3),
    } };
    const extra: Command = .{ .line = point(0, 2) };
    try testing.expectError(
        error.PathCapacity,
        fill(&scratch, &.{ start, curve, extra, .close }, .nonzero, mask),
    );
    try testing.expectEqual(42, pixels[0]);
    try fill(&scratch, &.{ start, curve, .close }, .nonzero, mask);
    try testing.expectEqual(255, pixels[0]);
}

test "sampled triangle keeps its half step across a one-column clip" {
    var scratch: Scratch = undefined;
    const x = 1.42e-14;
    const path: []const Command = &.{
        .{ .move = point(x, -128) },
        .{ .line = point(1, 129) },
        .{ .line = point(x, 129) },
        .close,
    };
    for ([_]Rule{ .nonzero, .even_odd }) |rule| {
        var full: [2]u8 = undefined;
        var clipped: [1]u8 = undefined;
        try fill(
            &scratch,
            path,
            rule,
            .{ .pixels = &full, .width = 2, .height = 1, .stride = 2, .left = -1 },
        );
        try fill(
            &scratch,
            path,
            rule,
            .{ .pixels = &clipped, .width = 1, .height = 1, .stride = 1 },
        );
        try testing.expectEqual(clipped[0], full[1]);
    }
}

test "a first-sample tie outside the clip cannot split another span" {
    var scratch: Scratch = undefined;
    const path: []const Command = &.{
        .{ .move = point(2e-14, 0) },
        .{ .line = point(2e-14, 257) },
        .{ .line = point(0.5, 257) },
        .{ .line = point(0.5, 0) },
        .{ .line = point(2, 0) },
        .{ .line = point(259, 257) },
        .{ .line = point(3.015625, 257) },
        .{ .line = point(3.015625, 0) },
        .close,
    };
    for ([_]Rule{ .nonzero, .even_odd }) |rule| {
        var full: [2]u8 = undefined;
        var clipped: [1]u8 = undefined;
        try fill(&scratch, path, rule, .{ .pixels = &full, .width = 1, .height = 2, .stride = 1 });
        try fill(
            &scratch,
            path,
            rule,
            .{ .pixels = &clipped, .width = 1, .height = 1, .stride = 1, .top = 1 },
        );
        try testing.expectEqual(clipped[0], full[1]);
    }
}

// Both fills visit each edge about once per row and column it crosses, or up
// to 32 times per row when sampled. Bound their sum, the length of the outline
// in pixels, so a damaged glyph can't take seconds.
const work_max = 1 << 20;

/// Text only. Stream closed contours into the workspace that will render
/// their complete control box. Normalize before flattening so translating
/// the box cannot change crossing order or exhaust a different budget.
/// Use fill for clipped paths. Keep the workspace exclusive until finish.
pub const Glyph = struct {
    edges: Edges,
    origin: Vec,
    extent: Vec = @splat(0),
    open: bool = false,
    first: Vec = undefined,
    current: Vec = undefined,

    pub fn init(scratch: anytype, left: i32, top: i32) Glyph {
        return .{
            .edges = .initBuffer(scratch.edges[0..]),
            .origin = .{ @floatFromInt(left), @floatFromInt(top) },
        };
    }

    fn local(g: *Glyph, p: Point) !Vec {
        const xy = Vec{ p.x, p.y } - g.origin;
        if (!@reduce(
            .And,
            (xy >= splat(0)) & (xy <= splat(GlyphScratch.side_max)),
        )) return error.InvalidPath;
        g.extent = @max(g.extent, xy);
        return xy;
    }

    pub inline fn appendBounded(g: *Glyph, command: Command) !void {
        if (!g.open and command != .move) return error.InvalidPath;
        switch (command) {
            .move => |p| {
                if (g.open) return error.InvalidPath;
                g.first = try g.local(p);
                g.current = g.first;
                g.open = true;
            },
            .line, .close => {
                const end = if (command == .close) g.first else try g.local(command.line);
                g.edges.appendBounded(line(g.current, end)) catch return error.PathCapacity;
                g.current = end;
                g.open = command != .close;
            },
            .quad => |q| {
                const control = try g.local(q.control);
                const end = try g.local(q.to);
                try quadratic(&g.edges, g.current, control, end);
                g.current = end;
            },
            .cubic => |c| {
                const end = try g.local(c.to);
                try cubic(
                    &g.edges,
                    g.current,
                    try g.local(c.control1),
                    try g.local(c.control2),
                    end,
                );
                g.current = end;
            },
        }
    }

    /// Finish once with the original workspace and tightly packed A8 rows.
    /// False means the bounded sweep restarted from row zero with sampling.
    pub fn finish(g: *Glyph, scratch: anytype, pixels: []u8, width: usize, height: usize) !bool {
        if (g.open or g.edges.capacity != scratch.edges.len) return error.InvalidPath;
        if (g.edges.items.ptr != scratch.edges[0..].ptr) return error.InvalidPath;
        if (width >= scratch.coverage.len or height > scratch.breaks.len or
            height * samples > scratch.heads.len or
            pixels.len != width * height) return error.InvalidMask;
        if (@reduce(
            .Or,
            g.extent > Vec{ @floatFromInt(width), @floatFromInt(height) },
        )) return error.InvalidMask;
        defer g.edges = .empty;
        if (width == 0 or height == 0) return true;
        const mask: Mask = .{ .pixels = pixels, .width = width, .height = height, .stride = width };
        const edges = g.edges.items;
        var work: f64 = @floatFromInt(edges.len);
        for (edges) |edge| work += @reduce(.Add, @abs(@as(Vec, edge.high) - @as(Vec, edge.low)));
        if (work > work_max) return error.OutlineTooComplex;
        if (bucket(scratch, edges, height) and sweepRows(scratch, edges, mask)) return true;
        _ = sampled(scratch, edges, .nonzero, mask);
        return false;
    }
};

// Chords cut off area on the inside of a curve. The second derivative is
// constant, so moving every inner vertex out by two thirds of the largest gap
// gives the area back. That beats three fifths more edges without it.
fn quadratic(edges: *Edges, start: Vec, control: Vec, end: Vec) !void {
    const curve = (end - control) - (control - start);
    const bend = @abs(curve);
    const count = @max(1, @ceil(@sqrt(12 * @reduce(.Max, bend))));
    if (count > @as(
        f64,
        @floatFromInt(edges.capacity - edges.items.len),
    )) return error.PathCapacity;
    const segments = edges.addManyAsSliceAssumeCapacity(@intFromFloat(count));
    const lo = @min(start, control, end);
    const hi = @max(start, control, end);
    const lift = curve / splat(6 * count * count);
    var previous = start;
    var steps: Vec = .{ 1, count - 1 };
    for (segments[0 .. segments.len - 1]) |*segment| {
        const weights = steps / splat(count);
        steps += Vec{ 1, -1 };
        const t = splat(weights[0]);
        const u = splat(weights[1]);
        const p = (start * u * u + end * t * t) + (u * t) * (control + control) - lift;
        const next = @select(f64, p < lo, lo, @select(f64, p > hi, hi, p));
        segment.* = line(previous, next);
        previous = next;
    }
    segments[segments.len - 1] = line(previous, end);
}

// Keep half units representable in f64 even for a full pixel. Splitting
// a boundary partitions its height, so at most active_max full heights
// contribute per row, plus rounding of full and partial areas per visit.
const alpha_unit = 1 << 44;
const active_max = @bitSizeOf(Slots);
const visits_max = 65536;
comptime {
    std.debug.assert(255 * alpha_unit < 1 << 52);
    std.debug.assert(active_max * 255 * alpha_unit + 2 * visits_max <= math.maxInt(i64));
}
const Boundary = struct {
    edge: *const Edge,
    slope: f64,
    x: f64,
    end: f64,
    start: f64 = undefined,
    start_x: f64 = undefined,
    sign: i32 = 0,

    fn begin(b: *Boundary, e: *const Edge) void {
        b.edge = e;
        b.slope = (e.high[0] - e.low[0]) / (e.high[1] - e.low[1]);
        b.end = e.low[0];
    }

    // Adjacent filled trapezoids share a side. Integrate that side only
    // when its contribution changes, even across unrelated vertex events.
    fn change(b: *Boundary, sign: i32, y: f64, coverage: []i64) void {
        if (b.sign == sign) return;
        b.flush(b.x, y, coverage);
        b.sign = sign;
    }

    fn flush(b: *Boundary, at_x: f64, y: f64, coverage: []i64) void {
        if (b.sign != 0 and b.start < y) {
            addArea(coverage, .{ b.start_x, at_x }, y - b.start, b.sign);
        }
        b.start = y;
        b.start_x = at_x;
    }
};

fn bucket(scratch: anytype, edges: []Edge, height: usize) bool {
    @memset(scratch.heads[0..height], none);
    @memset(scratch.breaks[0..height], 0);
    for (edges, 0..) |*e, index| {
        if (e.low[1] >= e.high[1]) continue;
        const row: usize = @intFromFloat(e.low[1]);
        if (scratch.breaks[row] == 256) return false;
        scratch.breaks[row] += 1;
        // Only sort the first edge of a monotone chain. Matching
        // direction keeps each predecessor unique. Even across contours,
        // a shared y suffices: bands restores x order before winding.
        const prev = if (e.delta > 0) index -% 1 else index + 1;
        if (prev < edges.len) {
            const p = &edges[prev];
            if (p.delta == e.delta and p.high[1] == e.low[1] and p.low[1] < p.high[1]) {
                p.end = @intCast(index);
                continue;
            }
        }
        var link = &scratch.heads[row];
        while (link.* != none and edges[link.*].low[1] < e.low[1]) link = &edges[link.*].next;
        e.next = link.*;
        link.* = @intCast(index);
    }
    return true;
}

const Slots = u32;

// Endpoint comparisons already identify every side ending at the band
// boundary. Keep those slots and the earliest departure among survivors
// so a single continuation doesn't need another walk of the active set.
const Departures = struct {
    due: Slots = 0,
    next: f64 = math.inf(f64),
};

fn sweepRows(scratch: anytype, edges: []Edge, mask: Mask) bool {
    var storage: [active_max]Boundary = undefined;
    var active: std.ArrayList(Boundary) = .initBuffer(&storage);
    const columns = std.mem.bytesAsSlice(
        i64,
        std.mem.sliceAsBytes(scratch.coverage[0 .. mask.width + 1]),
    );
    var budget: usize = visits_max;
    var departures: Departures = .{};
    for (0..mask.height) |row| {
        const coverage = columns[0 .. mask.width + 1];
        @memset(coverage, 0);
        var y: f64 = @floatFromInt(row);
        const limit = y + 1;
        var index = scratch.heads[row];
        while (y < limit) {
            var stable = true;
            while (departures.due != 0) {
                const i = @ctz(departures.due);
                departures.due &= departures.due - 1;
                const b = &active.items[i];
                b.flush(b.end, y, coverage);
                if (b.edge.end == none) {
                    stable = false;
                    _ = active.swapRemove(i);
                    // The swapped-in side may also end here. Move its bit with it.
                    const tail = @as(Slots, 1) << @intCast(active.items.len);
                    if (departures.due & tail != 0) {
                        departures.due = (departures.due ^ tail) | (@as(Slots, 1) << @intCast(i));
                    }
                    continue;
                }
                b.begin(&edges[b.edge.end]);
                b.start_x = b.end;
                if (b.edge.high[1] < departures.next) departures.next = b.edge.high[1];
            }
            while (index != none and edges[index].low[1] <= y) {
                stable = false;
                const e = &edges[index];
                const b = active.addOneBounded() catch return false;
                b.begin(e);
                b.sign = 0;
                if (e.high[1] < departures.next) departures.next = e.high[1];
                index = e.next;
            }
            var end = if (departures.next < limit) departures.next else limit;
            if (index != none and edges[index].low[1] < end) end = edges[index].low[1];
            if (!bands(active.items, y, end, coverage, &budget, stable, &departures)) return false;
            y = end;
        }
        for (active.items) |*b| b.flush(b.end, limit, coverage);
        const pixels = mask.pixels[row * mask.width ..][0..mask.width];
        // Interpolation can move a half step a few ulps below the tie
        // before fixed-point rounding. Use the same tolerance (2^-28 A8)
        // in every row so unrelated intersections cannot change the bias.
        const tie_tolerance = alpha_unit >> 28;
        var area: i64 = tie_tolerance;
        for (pixels, coverage[0..pixels.len]) |*pixel, delta| {
            area += delta;
            pixel.* = @intCast(@divFloor(area + alpha_unit / 2, alpha_unit));
        }
    }
    return true;
}

// Linear sides ordered at both ends cannot cross. Splitting at a hit
// changes only the start, so keep the far endpoints across retries.
fn prepareBand(items: []Boundary, end: f64, departures: *Departures) bool {
    var previous: Vec = @splat(-math.inf(f64));
    var inversions: @Vector(2, bool) = @splat(false);
    var next = splat(math.inf(f64));
    var mask: Slots = 0;
    var i: usize = 0;
    while (i < items.len) : (i += 2) {
        const a = &items[i];
        const b = &items[i + 1];
        const x: Vec = .{ a.edge.low[0], b.edge.low[0] };
        const y: Vec = .{ a.edge.low[1], b.edge.low[1] };
        const slope: Vec = .{ a.slope, b.slope };
        const ends = Vec{ a.edge.high[1], b.edge.high[1] };
        const exact = splat(end) == ends;
        // Slot i is always the low bit, including on big-endian targets.
        const pair: u2 = @bitCast(exact);
        const bits: Slots = if (builtin.cpu.arch.endian() == .little) pair else @bitReverse(pair);
        mask |= bits << @intCast(i);
        next = @select(f64, (ends < next) & ~exact, ends, next);
        const high: Vec = .{ a.edge.high[0], b.edge.high[0] };
        const far = @select(f64, exact, high, x + (splat(end) - y) * slope);
        const first: Vec = .{ a.end, far[0] };
        const second: Vec = .{ b.end, far[1] };
        a.x = a.end;
        b.x = b.end;
        a.end = far[0];
        b.end = far[1];
        inversions |= (previous > first) | (first > second);
        previous = second;
    }
    departures.due = mask;
    departures.next = if (next[0] < next[1]) next[0] else next[1];
    return !@reduce(.Or, inversions);
}

const Hit = struct { fraction: f64 = 1, index: usize = 0 };

// At a shared point, order by the outgoing direction. The first
// intersection must involve a neighboring pair in this order.
noinline fn firstHit(items: []Boundary) Hit {
    for (items[1..], 1..) |*b, i| {
        if (items[i - 1].x < b.x) continue;
        const item = b.*;
        var j = i;
        while (j > 0) : (j -= 1) {
            const prev = &items[j - 1];
            if (prev.x < item.x or (prev.x == item.x and prev.end <= item.end)) break;
            items[j] = prev.*;
        }
        items[j] = item;
    }
    var hit: Hit = .{};
    for (items[1..], 1..) |*b, i| {
        const a = &items[i - 1];
        if (a.end <= b.end) continue;
        const gap = b.x - a.x;
        const t = gap / (gap + (a.end - b.end));
        if (t < hit.fraction) hit = .{ .fraction = t, .index = i };
    }
    return hit;
}

inline fn bands(
    items: []Boundary,
    begin: f64,
    end: f64,
    coverage: []i64,
    budget: *usize,
    stable: bool,
    departures: *Departures,
) bool {
    if (items.len == 0) return true;
    const in_order = prepareBand(items, end, departures);
    var y = begin;
    while (true) {
        if (items.len > budget.*) return false;
        budget.* -= items.len;
        // Continuations keep their winding delta. With the same order
        // and membership, every boundary retains its previous sign.
        if (stable and in_order) return true;
        const hit: Hit = if (in_order) .{} else firstHit(items);
        // Odd winding is always nonzero.
        var winding: i32 = 0;
        var i: usize = 0;
        while (i < items.len) : (i += 2) {
            const a = &items[i];
            const b = &items[i + 1];
            a.change(@intFromBool(winding == 0), y, coverage);
            winding += a.edge.delta + b.edge.delta;
            b.change(-@as(i32, @intFromBool(winding == 0)), y, coverage);
            if (hit.index != 0) {
                a.x += hit.fraction * (a.end - a.x);
                b.x += hit.fraction * (b.end - b.x);
            }
        }
        std.debug.assert(winding == 0);
        if (hit.index == 0) {
            // Sorting changes slots, but not the next departure time.
            if (!in_order and departures.due != 0) {
                departures.due = 0;
                for (items, 0..) |*b, j| {
                    departures.due |= @as(
                        Slots,
                        @intFromBool(b.edge.high[1] == end),
                    ) << @intCast(j);
                }
            }
            return true;
        }
        y = @min(end, y + hit.fraction * (end - y));
        // Force the same rounded intersection on both sides to avoid
        // rediscovering it one ulp later. The budget also bounds retries.
        items[hit.index].x = items[hit.index - 1].x;
    }
}
// Difference successive partial areas after rounding, so the sum to the
// right of the edge is exactly its rounded height, regardless of width.
inline fn addArea(coverage: []i64, x: Vec, height: f64, sign: i64) void {
    const scaled = height * (255 * alpha_unit);
    const full: i64 = @intFromFloat(scaled + 0.5);
    const columns: @Vector(2, u32) = @intFromFloat(x);
    if (columns[0] == columns[1]) {
        const col = columns[0];
        if (col == coverage.len - 1) return;
        const part: i64 = @intFromFloat(((x[0] + x[1]) * 0.5 - @as(
            f64,
            @floatFromInt(col),
        )) * scaled + 0.5);
        coverage[col] += sign * (full - part);
        coverage[col + 1] += sign * part;
    } else {
        multiColumnArea(coverage, x, scaled, full, sign);
    }
}

noinline fn multiColumnArea(coverage: []i64, x: Vec, scaled: f64, full: i64, sign: i64) void {
    const lo = if (x[0] < x[1]) x[0] else x[1];
    const hi = if (x[0] > x[1]) x[0] else x[1];
    const right = @as(f64, @floatFromInt(coverage.len - 1));
    // The endpoints lie in different columns. The first contains a
    // triangle, the last lacks one. Between them the height is linear.
    const scale = scaled / (hi - lo);
    var col: usize = @intFromFloat(lo);
    var previous = full;
    {
        const base = @floor(lo) + 1 - lo;
        const triangle: i64 = @intFromFloat(0.5 * base * base * scale + 0.5);
        coverage[col] += sign * triangle;
        previous -= triangle;
        col += 1;
    }
    const last: usize = @intFromFloat(hi);
    while (col < last) : (col += 1) {
        const distance = hi - (@as(f64, @floatFromInt(col)) + 0.5);
        const part: i64 = @intFromFloat(distance * scale + 0.5);
        coverage[col] += sign * (previous - part);
        previous = part;
    }
    if (hi < right) {
        const base = hi - @floor(hi);
        const triangle: i64 = @intFromFloat(0.5 * base * base * scale + 0.5);
        coverage[last] += sign * (previous - triangle);
        coverage[last + 1] += sign * triangle;
    }
}

test "reversing coincident slopes preserves half-step rounding" {
    var scratch: Scratch = undefined;
    var pixels: [43 * 51]u8 = undefined;
    const triangles = [_][3]Point{
        .{ point(0, 0), point(43, 51), point(0, 51) },
        .{ point(0, 0), point(32.25, 38.25), point(1, 38) },
    };
    for ([_]bool{ false, true }) |reverse| {
        var glyph: Glyph = .init(&scratch, 0, 0);
        for (triangles) |t| {
            try glyph.appendBounded(.{ .move = if (reverse) t[2] else t[0] });
            try glyph.appendBounded(.{ .line = t[1] });
            try glyph.appendBounded(.{ .line = if (reverse) t[0] else t[2] });
            try glyph.appendBounded(.close);
        }
        try testing.expect(try glyph.finish(&scratch, &pixels, 43, 51));
        // The smaller triangle lies inside the larger. Its shared side
        // must not change the pixel's area: 43 * 38.5 / 51 - 32 = 47/102.
        try testing.expectEqual(118, pixels[38 * 43 + 32]);
    }
}

test "glyph curves keep their area on both sides of a stem" {
    var scratch: Scratch = undefined;
    var pixels: [12 * 6]u8 = undefined;
    // Parabolas with a base of 6 and a height of 3 enclose 12 pixels. A
    // bulge adds them to the square below it and a dent removes them.
    for ([_]f32{ -6, 6 }, [_]u32{ 36 + 12, 36 - 12 }) |bend, area| {
        const top: f32 = if (bend < 0) 6 else 0;
        var g: Glyph = .init(&scratch, 0, 0);
        try g.appendBounded(.{ .move = point(0, top) });
        try g.appendBounded(.{ .quad = .{ .control = point(3, top + bend), .to = point(6, top) } });
        try g.appendBounded(.{ .line = point(6, top + 6) });
        try g.appendBounded(.{ .line = point(0, top + 6) });
        try g.appendBounded(.close);
        try testing.expect(try g.finish(&scratch, &pixels, 6, 12));
        var ink: u32 = 0;
        for (pixels) |pixel| ink += pixel;
        // Chords would lose 21 and rounding takes up to a half per edge pixel.
        try testing.expect(@abs(@as(i64, ink) - 255 * area) <= 9);
    }
}

test "glyph rejects open contours and incomplete control boxes before writing" {
    var scratch: Scratch = undefined;
    var glyph: Glyph = .init(&scratch, -1, 2);
    var pixels: [2]u8 = @splat(91);
    try testing.expectError(error.InvalidPath, glyph.appendBounded(.close));
    try testing.expectError(error.InvalidPath, glyph.appendBounded(.{ .move = point(-2, 2) }));
    try testing.expectError(
        error.InvalidPath,
        glyph.appendBounded(.{ .move = point(math.nan(f32), 2) }),
    );
    try glyph.appendBounded(.{ .move = point(-1, 2) });
    try testing.expectError(error.InvalidPath, glyph.appendBounded(.{ .move = point(0, 2) }));
    try glyph.appendBounded(.{ .line = point(1, 2) });
    try glyph.appendBounded(.{ .line = point(1, 3) });
    try testing.expectError(error.InvalidPath, glyph.finish(&scratch, &pixels, 2, 1));
    try glyph.appendBounded(.close);
    try testing.expectError(error.InvalidMask, glyph.finish(&scratch, &pixels, 1, 2));
    try testing.expectError(error.InvalidMask, glyph.finish(&scratch, pixels[0..1], 2, 1));
    try testing.expectEqualSlices(u8, &.{ 91, 91 }, &pixels);
    try testing.expect(try glyph.finish(&scratch, &pixels, 2, 1));
    try testing.expectEqualSlices(u8, &.{ 64, 191 }, &pixels);
    try testing.expectError(error.InvalidPath, glyph.finish(&scratch, &pixels, 2, 1));
}

test "integer translation preserves the restart decision and the whole glyph" {
    const width = 142;
    var scratch: GlyphScratch = .{};
    defer scratch.deinit(testing.allocator);
    try scratch.reserve(testing.allocator, 4096, width, 24);
    var expected: [width * 24]u8 = undefined;
    var actual: [expected.len]u8 = undefined;
    for ([_]i32{ 0, 1, -127, 4096 }) |offset| {
        const x: f32 = @floatFromInt(offset);
        const top = if (offset == 1) 0 else -offset;
        const dy: f32 = @floatFromInt(top);
        var g: Glyph = .init(&scratch, offset - 61, top);
        // Each strip misses every sample. A late restart changes their
        // combined alpha from 235 to zero in the second row.
        for (0..32) |i| {
            const y = 1 + @as(f32, @floatFromInt(i)) / 32 + dy;
            const h = 15.0 / 1024.0;
            try g.appendBounded(.{ .move = .{ .x = x + 80, .y = y - h } });
            try g.appendBounded(.{ .line = .{ .x = x + 81, .y = y - h } });
            try g.appendBounded(.{ .line = .{ .x = x + 81, .y = y + h } });
            try g.appendBounded(.{ .line = .{ .x = x + 80, .y = y + h } });
            try g.appendBounded(.close);
        }
        // All 32 sides intersect at one third of each forward band.
        for (0..32) |i| {
            for (0..23) |j| {
                const y = if (i % 2 == 0) j else 22 - j;
                const a: f32 = @floatFromInt(i);
                const p: Point = .{
                    .x = x + if (y % 2 == 0) a else 1 - a * 2,
                    .y = @as(f32, @floatFromInt(y + 2)) + dy,
                };
                try g.appendBounded(if (i + j == 0) .{ .move = p } else .{ .line = p });
            }
        }
        try g.appendBounded(.close);
        try testing.expect(try g.finish(&scratch, &actual, width, 24));
        try testing.expectEqual(235, actual[2 * width - 1]);
        if (offset == 0) {
            expected = actual;
        } else {
            try testing.expectEqualSlices(u8, &expected, &actual);
        }
    }
}

test "glyph workspace samples the last pixel at its exact edge and size limits" {
    const gpa = testing.allocator;
    const side = GlyphScratch.side_max;
    const right: f32 = @floatFromInt(side);
    var scratch: GlyphScratch = .{};
    defer scratch.deinit(gpa);
    try testing.expectError(
        error.PathCapacity,
        scratch.reserve(gpa, GlyphScratch.edges_max + 1, 1, 1),
    );
    try testing.expectError(error.InvalidMask, scratch.reserve(gpa, 1, 1, side + 1));
    try scratch.reserve(gpa, GlyphScratch.edges_max, side, side);
    var g: Glyph = .init(&scratch, 0, 0);
    // Overlapping rectangles force the sampled restart. Nonzero winding
    // covers the same half pixel regardless of the number of contours.
    for (0..GlyphScratch.edges_max / 4) |_| {
        try g.appendBounded(.{ .move = point(right - 0.5, right - 1) });
        try g.appendBounded(.{ .line = point(right, right - 1) });
        try g.appendBounded(.{ .line = point(right, right) });
        try g.appendBounded(.{ .line = point(right - 0.5, right) });
        try g.appendBounded(.close);
    }
    try g.appendBounded(.{ .move = point(0, 0) });
    for (0..GlyphScratch.edges_max % 4) |_| try g.appendBounded(.{ .line = point(0, 0) });
    var overflow = g;
    try testing.expectError(error.PathCapacity, overflow.appendBounded(.close));
    // Start over without the extra contour, which cannot close.
    g.edges.items.len -= GlyphScratch.edges_max % 4;
    g.open = false;
    const pixels = try gpa.alloc(u8, side * side);
    defer gpa.free(pixels);
    try testing.expect(!try g.finish(&scratch, pixels, side, side));
    try testing.expectEqual(128, pixels[pixels.len - 1]);
    try testing.expect(std.mem.allEqual(u8, pixels[0 .. pixels.len - 1], 0));
}

test "an outline far longer than any glyph fails before it paints" {
    const side = 255;
    const pixels = try testing.allocator.alloc(u8, side * side);
    defer testing.allocator.free(pixels);
    @memset(pixels, 7);
    var scratch: GlyphScratch = .{};
    defer scratch.deinit(testing.allocator);
    try scratch.reserve(testing.allocator, 6000, side, side);
    var g: Glyph = .init(&scratch, 0, 0);
    try g.appendBounded(.{ .move = point(0, 0) });
    for (0..5000) |i| {
        try g.appendBounded(.{ .line = if (i % 2 == 0) point(side, side) else point(0, 0) });
    }
    try g.appendBounded(.close);
    try testing.expectError(error.OutlineTooComplex, g.finish(&scratch, pixels, side, side));
    try testing.expect(std.mem.allEqual(u8, pixels, 7));
}

test "exceeding the active limit restarts from row zero" {
    var scratch: Scratch = undefined;
    var pixels: [2]u8 = undefined;
    for ([_]usize{ 16, 17 }) |count| {
        var g: Glyph = .init(&scratch, 0, 0);
        for (0..count + 1) |i| {
            const lo: f32 = if (i == 0) 0 else 1;
            const hi: f32 = if (i == 0) 1.0 / 128.0 else 2;
            try g.appendBounded(.{ .move = .{ .x = 0, .y = lo } });
            try g.appendBounded(.{ .line = .{ .x = 1, .y = lo } });
            try g.appendBounded(.{ .line = .{ .x = 1, .y = hi } });
            try g.appendBounded(.{ .line = .{ .x = 0, .y = hi } });
            try g.appendBounded(.close);
        }
        try testing.expectEqual(count == 16, try g.finish(&scratch, &pixels, 1, 2));
        try testing.expectEqualSlices(u8, &.{ if (count == 16) 2 else 0, 255 }, &pixels);
    }
}

test {
    _ = Stroker;
}
