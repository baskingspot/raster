//! A path rasterizer in Zig: fills and strokes to 8-bit coverage masks, with no C.
//! Coordinates are device pixels, y down. Nonzero fills use signed crossings.
//! Curves flatten at uniform parameter steps with a 1/48 pixel per-axis tolerance,
//! corrected for lost area.
//! Whole glyphs integrate nonzero spans between vertex and crossing events.
//! General paths and glyphs beyond the sweep budget use 32 strip midpoints per row.
//! Crossings include the lower y value and exclude the higher one, so thin details
//! between samples can disappear. Coverage is rounded to the nearest A8 value.

const std = @import("std");
const assert = std.debug.assert;
const math = std.math;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;
const builtin = @import("builtin");

const Geometry = @import("geometry.zig");
const Stroker = @import("stroker.zig");

pub const Command = Geometry.Command;
pub const Point = Geometry.Point;
pub const Cap = Stroker.Cap;
pub const Join = Stroker.Join;
pub const Pen = Stroker.Pen;

pub const Rule = enum { nonzero, even_odd };

/// The mask bounds are the clip. Pixel (0, 0) starts at (left, top).
// ast-grep-ignore: public-struct-field-default -- options bag: left and top default to the origin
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
pub const coordinate_max = Geometry.coordinate_max;
const samples = 32;
// Fixed-point column differences cancel exactly, so roundoff on one side
// of a glyph cannot affect a later stem. Even edges_max * samples fits.
const area_unit = 1 << 40;
const Vec = @Vector(2, f64);
const EdgeOf = Geometry.EdgeOf;
const lineOf = Geometry.lineOf;
const Edge = Geometry.Edge;
const Edges = Geometry.Edges;
const Column = struct { full: i64 = 0, part: i64 = 0 };

/// Where the coverage of one row changes. Clear between rows.
const Changes = struct {
    /// One more than the pixels, for what changes behind them.
    columns: []Column,
    /// A bit for each column that is not clear.
    touched: []Word,

    const Word = u64;

    fn words(columns: usize) usize {
        return (columns + @bitSizeOf(Word) - 1) / @bitSizeOf(Word);
    }

    fn of(scratch: anytype, width: usize) Changes {
        return .{
            .columns = scratch.coverage[0 .. width + 1],
            .touched = scratch.touched[0..words(width + 1)],
        };
    }

    fn clear(self: Changes) void {
        @memset(self.columns, .{});
        @memset(self.touched, 0);
    }

    inline fn at(self: Changes, column: usize) *Column {
        self.touched[column / @bitSizeOf(Word)] |= @as(Word, 1) << @truncate(column);
        return &self.columns[column];
    }

    /// Add the changes up to levels, and clear them. Return the pixels from the
    /// first to the last that is not zero, at most. All others stay as they were.
    fn take(self: Changes, pixels: []u8) Span {
        var span: Span = .{ .start = pixels.len, .end = 0 };
        var area: i64 = 0;
        // Pixels before this one are done.
        var x: usize = 0;
        for (self.touched, 0..) |*word, i| {
            var left = word.*;
            word.* = 0;
            while (left != 0) : (left &= left - 1) {
                const column = i * @bitSizeOf(Word) + @ctz(left);
                const change = self.columns[column];
                self.columns[column] = .{};
                if (column == pixels.len) break;
                if (span.start > column) span.start = column else repeat(pixels[x..column], area);
                area += change.full;
                pixels[column] = levelOf(area - change.part);
                x = column + 1;
            }
        }
        span.end = x;
        if (span.start < x and area != 0) {
            repeat(pixels[x..], area);
            span.end = pixels.len;
        }
        return span;
    }

    inline fn repeat(pixels: []u8, area: i64) void {
        if (pixels.len == 0) return;
        const level = levelOf(area);
        // Most gaps are short, and a call takes longer than they do.
        if (pixels.len > 16) return @memset(pixels, level);
        for (pixels) |*pixel| {
            pixel.* = level;
            mem.doNotOptimizeAway({});
        }
    }

    inline fn levelOf(area: i64) u8 {
        return @intCast(@divFloor(area * 255 + samples * area_unit / 2, samples * area_unit));
    }
};

const Span = struct { start: usize, end: usize };
const none = math.maxInt(u16);
const Crossing = CrossingOf(u16);
fn CrossingOf(comptime Index: type) type {
    return struct {
        const Self = @This();
        x: [2]f64,
        delta: i32,
        index: Index,
        end: Index,

        fn before(_: void, a: Self, b: Self) bool {
            // Ties at the first sample must not split a strip group differently
            // depending on the order inherited from the previous row.
            return a.x[0] < b.x[0] or (a.x[0] == b.x[0] and a.x[1] < b.x[1]);
        }
    };
}

/// Pass undefined storage, disjoint from commands and pixels. Reuse between fills.
pub const Scratch = Workspace(commands_max, edges_max, side_max);

/// The same storage with room for whatever one glyph needs. Contents do not
/// survive reserve, so start the glyph again after growing.
pub const GlyphScratch = struct {
    /// Strips and edge indices are 16 bits.
    pub const side_max = math.maxInt(u16) / samples;
    pub const edges_max = none;

    edges: []Edge,
    heads: []u16,
    breaks: []u32,
    crossings: []Crossing,
    coverage: []Column,
    touched: []u64,

    comptime {
        assert(GlyphScratch.edges_max * samples * area_unit <= math.maxInt(i64));
    }

    pub fn init() GlyphScratch {
        return .{
            .edges = &.{},
            .heads = &.{},
            .breaks = &.{},
            .crossings = &.{},
            .coverage = &.{},
            .touched = &.{},
        };
    }

    pub fn deinit(self: *GlyphScratch, gpa: Allocator) void {
        gpa.free(self.edges);
        gpa.free(self.heads);
        gpa.free(self.breaks);
        gpa.free(self.crossings);
        gpa.free(self.coverage);
        gpa.free(self.touched);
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
        try replace(gpa, &self.touched, Changes.words(width + 1));
    }
};

// Grow without keeping the contents.
fn replace(gpa: Allocator, slice: anytype, count: usize) !void {
    if (slice.len >= count) return;
    const next = try gpa.alloc(@TypeOf(slice.*[0]), count);
    gpa.free(slice.*);
    slice.* = next;
}

/// Scratch for fills and strokes of any size, which grows with an allocator.
/// It paints the same pixels as a Workspace that holds the path. A path that
/// needs no more than an earlier one allocates nothing. Coordinates only have to
/// be finite, and what lies outside the mask costs little.
pub const GrowingScratch = struct {
    /// Strips and edge indices are 32 bits, and winding numbers have a sign.
    pub const side_max = math.maxInt(i32) / samples;
    pub const edges_max = 1 << 30;

    /// A path that needs more gets error.PathCapacity before it paints. Change
    /// them between calls.
    // ast-grep-ignore: public-struct-field-default -- options bag: edges and work have defaults
    pub const Limits = struct {
        /// Flattened edges that reach a row of the mask. The check runs after
        /// flattening, so one curve can allocate up to 12,288 pieces first.
        /// Each counted edge takes up to 160 bytes, beside 132 bytes for each
        /// row of the mask and 16 for each column.
        edges: usize = 1 << 20,
        /// Bounds the time. Every piece of a curve or a round join, every dash
        /// and every row of the mask that an edge crosses counts as one.
        work: usize = 1 << 24,
    };

    gpa: Allocator,
    limits: Limits,
    /// Of the last path, as a measure of its cost.
    edge_count: usize,
    /// The rows of the mask that its edges cross, all together.
    travel: usize,

    // Only fill and stroke use what follows.
    edges: []WideEdge,
    /// Holds the next six.
    block: []align(@alignOf(CrossingOf(u32))) u8,
    heads: []u32,
    breaks: []u32,
    coverage: []Column,
    crossings: []CrossingOf(u32),
    touched: []u64,
    /// The row that Rows returns.
    levels: []u8,
    len: usize,
    /// Edges we forgot because they reach no row of the mask.
    dropped: usize,
    work: usize,
    top: f64,
    height: usize,
    /// The mask and a pixel around it.
    low: Vec,
    high: Vec,

    const WideEdge = EdgeOf(u32);
    /// Edges to here need no clipping: a column still fits an integer, and
    /// interpolation is off by less than a thousandth of a pixel.
    const near = 1 << 32;
    /// Halve a curve outside the reach of a Workspace into pieces this long.
    const piece_max = 8;

    pub fn init(gpa: Allocator, limits: Limits) GrowingScratch {
        return .{
            .gpa = gpa,
            .limits = limits,
            .edge_count = 0,
            .travel = 0,
            .edges = &.{},
            .block = &.{},
            .heads = &.{},
            .breaks = &.{},
            .coverage = &.{},
            .crossings = &.{},
            .touched = &.{},
            .levels = &.{},
            .len = 0,
            .dropped = 0,
            .work = 0,
            .top = 0,
            .height = 0,
            .low = @splat(0),
            .high = @splat(0),
        };
    }

    pub fn deinit(self: *GrowingScratch) void {
        self.gpa.free(self.edges);
        self.gpa.free(self.block);
        self.* = undefined;
    }

    fn begin(self: *GrowingScratch, mask: Mask) void {
        self.len = 0;
        self.dropped = 0;
        self.work = 0;
        self.top = @floatFromInt(mask.top);
        self.height = mask.height;
        const corner: Vec = .{ @floatFromInt(mask.left), self.top };
        const size: Vec = .{ @floatFromInt(mask.width), @floatFromInt(mask.height) };
        self.low = corner - splat(1);
        self.high = corner + size + splat(1);
    }

    fn paint(self: *GrowingScratch, rule: Rule, mask: Mask) !void {
        self.edge_count = self.dropped + self.len;
        self.travel = 0;
        if (mask.width == 0 or mask.height == 0) return;
        try self.reserve(mask.width, mask.height);
        self.travel = try sampled(self, self.edges[0..self.len], rule, mask);
    }

    fn rows(self: *GrowingScratch, rule: Rule, box: Box) !Rows {
        self.edge_count = self.dropped + self.len;
        self.travel = 0;
        var result: Rows = .{
            .scratch = self,
            .box = box,
            .rule = rule,
            .active = .empty,
            .y = 0,
        };
        if (box.width == 0 or box.height == 0) {
            result.box.height = 0;
            return result;
        }
        try self.reserve(box.width, box.height);
        self.travel = try distribute(self, self.edges[0..self.len], box);
        result.active = .initBuffer(self.crossings);
        return result;
    }

    // Put all but the edges in one block. An allocator can place separate
    // arrays at the same offset in their pages, where the processor takes a
    // write to one for a write to the other and waits.
    fn reserve(self: *GrowingScratch, width: usize, height: usize) !void {
        if (self.breaks.len >= height and self.coverage.len > width and
            self.crossings.len >= self.len) return;
        const strip_rows = @max(self.breaks.len, height);
        const columns = @max(self.coverage.len, width + 1);
        const active = @max(self.crossings.len, self.edges.len);
        const Item = @TypeOf(self.crossings[0]);
        const strips = mem.alignForward(usize, strip_rows * (samples + 1), 2) * @sizeOf(u32);
        const pixels = columns * @sizeOf(Column);
        const sorted = active * @sizeOf(Item);
        const words = Changes.words(columns) * @sizeOf(Changes.Word);
        const size = strips + pixels + sorted + words + columns;
        const block = try self.gpa.alignedAlloc(u8, .of(Item), size);
        self.gpa.free(self.block);
        self.block = block;
        const indices: []u32 = @ptrCast(block[0..strips]);
        self.heads = indices[0 .. strip_rows * samples];
        self.breaks = indices[strip_rows * samples ..][0..strip_rows];
        self.coverage = @ptrCast(@alignCast(block[strips..][0..pixels]));
        self.crossings = @ptrCast(@alignCast(block[strips + pixels ..][0..sorted]));
        self.touched = @ptrCast(@alignCast(block[strips + pixels + sorted ..][0..words]));
        self.levels = block[size - columns ..];
    }

    // The last chance to fail, with the edges that the mask shows.
    fn admit(self: *GrowingScratch, visible: usize, travel: u64) !void {
        if (visible > @min(self.limits.edges, GrowingScratch.edges_max)) return error.PathCapacity;
        const remaining: u64 = @intCast(self.limits.work -| self.work);
        if (travel > remaining) return error.PathCapacity;
        self.work += @intCast(travel);
    }

    pub fn spend(self: *GrowingScratch, work: usize) !void {
        if (work > self.limits.work -| self.work) return error.PathCapacity;
        self.work += work;
    }

    /// The most edges that a Workspace can hold.
    const exact_max = none;

    /// Whether a Workspace could still hold the path. Until it can't, make the
    /// very same edges, because even one beside the mask can change how a tie
    /// is rounded. After that, leave out what the mask doesn't show.
    pub fn exact(self: *const GrowingScratch) bool {
        return self.dropped + self.len <= exact_max;
    }

    fn vertex(p: Point) !Vec {
        return Geometry.checkedFinite(p);
    }

    pub fn append(self: *GrowingScratch, a: Vec, b: Vec) !void {
        // Not a number and infinity go on to clip too.
        if (!@reduce(.And, @abs(a) + @abs(b) <= splat(near))) return self.clip(a, b);
        (try self.addMany(1))[0] = lineOf(WideEdge, a, b);
    }

    inline fn addMany(self: *GrowingScratch, count: usize) ![]WideEdge {
        if (count > self.edges.len - self.len) try self.makeRoom(count);
        defer self.len += count;
        return self.edges[self.len..][0..count];
    }

    // Forget the edges above and below the mask, and grow if that leaves less
    // than half of the storage free, so that we don't come here for each edge.
    noinline fn makeRoom(self: *GrowingScratch, count: usize) !void {
        @branchHint(.cold);
        var kept: usize = 0;
        for (self.edges[0..self.len]) |edge| {
            const y: Vec = .{ edge.low[1], edge.high[1] };
            const range = sampleRange(u32, y, self.top, self.height);
            if (range[0] == range[1]) continue;
            self.edges[kept] = edge;
            kept += 1;
        }
        self.dropped += self.len - kept;
        self.len = kept;
        const limit = @min(self.limits.edges, GrowingScratch.edges_max);
        if (kept > limit) return error.PathCapacity;
        if (kept + count <= self.edges.len / 2) return;
        const size = @min(@max(256, 2 * self.edges.len), 2 * limit);
        const next = try self.gpa.alloc(WideEdge, @max(size, 2 * (kept + count)));
        @memcpy(next[0..kept], self.edges[0..kept]);
        self.gpa.free(self.edges);
        self.edges = next;
    }

    // Cut a line to the rows of the mask, and move what lies beside the mask
    // to a vertical line there, which leaves every winding number as it was.
    // Interpolate in f128, as an endpoint can be 1e38 pixels away.
    noinline fn clip(self: *GrowingScratch, a: Vec, b: Vec) !void {
        @branchHint(.cold);
        if (!@reduce(.And, @abs(a) + @abs(b) < splat(math.inf(f64)))) return error.InvalidPath;
        const whole = line(a, b);
        const from = @max(whole.low[1], self.low[1]);
        const to = @min(whole.high[1], self.high[1]);
        if (!(from < to)) return;
        const origin_x: f128 = whole.low[0];
        const origin_y: f128 = whole.low[1];
        const slope = (@as(f128, whole.high[0]) - origin_x) /
            (@as(f128, whole.high[1]) - origin_y);
        const min_x: f128 = self.low[0];
        const max_x: f128 = self.high[0];
        var x: [2]f64 = undefined;
        for ([_]f64{ from, to }, 0..) |end, i| {
            const reached = origin_x + (@as(f128, end) - origin_y) * slope;
            x[i] = @floatCast(@min(@max(reached, min_x), max_x));
        }
        // Stop at both sides on the way down. Next to one the line can be so
        // flat that the height rounds to an end, so don't get x from it.
        var stops: [4]Vec = .{ .{ x[0], from }, undefined, undefined, undefined };
        var count: usize = 1;
        const left = self.low[0];
        const right = self.high[0];
        for ([_]f64{ if (slope > 0) left else right, if (slope > 0) right else left }) |side| {
            const height = origin_y + (@as(f128, side) - origin_x) / slope;
            // Never true for a vertical line.
            if (!(height > from and height < to)) continue;
            stops[count] = .{ side, @floatCast(height) };
            count += 1;
        }
        stops[count] = .{ x[1], to };
        for (stops[0..count], stops[1..][0..count]) |upper, lower| {
            if (upper[1] < lower[1]) (try self.addMany(1))[0] = if (whole.delta > 0)
                lineOf(WideEdge, upper, lower)
            else
                lineOf(WideEdge, lower, upper);
        }
    }

    // Whether to cut a curve into equal steps, as a Workspace does.
    pub inline fn uniform(
        self: *GrowingScratch,
        count: f64,
        start: Vec,
        a: Vec,
        b: Vec,
        end: Vec,
    ) bool {
        const limit = splat(coordinate_max);
        const reach = @max(@abs(start), @abs(a), @abs(b), @abs(end));
        return @reduce(.And, reach <= limit) and (count <= piece_max or self.exact());
    }

    // Only flatten the parts of a curve near the mask.
    fn halve(self: *GrowingScratch, start: Vec, a: Vec, b: Vec, end: Vec, depth: u8) !void {
        try self.spend(1);
        const lo = @min(start, a, b, end);
        const hi = @max(start, a, b, end);
        if (hi[1] <= self.low[1] or lo[1] >= self.high[1]) return;
        // Beside the mask only the winding counts, and the chord has the same.
        if (hi[0] <= self.low[0] or lo[0] >= self.high[0]) return self.append(start, end);
        if (cubicSegments(tolerance, start, a, b, end) <= piece_max) {
            var storage: [piece_max]Edge = undefined;
            var pieces: Edges = .initBuffer(&storage);
            try cubic(&pieces, start, a, b, end);
            for (pieces.items) |piece| if (piece.delta > 0)
                try self.append(piece.low, piece.high)
            else
                try self.append(piece.high, piece.low);
            return;
        }
        // Rounding could keep a curve far from the origin from getting flat.
        if (depth == depth_max) return self.append(start, end);
        const halves = split(start, a, b, end);
        try self.halve(start, halves[0], halves[1], halves[2], depth + 1);
        try self.halve(halves[2], halves[3], halves[4], end, depth + 1);
    }
};

/// How often to halve a curve at most.
const depth_max = Geometry.depth_max;

/// Halve a cubic: the controls of the first half, the middle, and those of the second.
const split = Geometry.split;

/// Scratch for other limits. An edge takes 64 bytes.
pub fn Workspace(command_limit: usize, edge_limit: usize, side: usize) type {
    assert(side * samples <= math.maxInt(u16));
    assert(edge_limit <= none);
    assert(edge_limit * samples * area_unit <= math.maxInt(i64));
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
        touched: [Changes.words(side + 1)]u64,
    };
}

/// Replace A8 coverage, preserving row padding. Empty paths clear the mask.
/// Every contour requires move and close. Errors leave the destination intact.
/// Capacity counts flattened segments including horizontal and closing lines.
/// Pass a pointer to Scratch, another Workspace or a GrowingScratch.
pub fn fill(scratch: anytype, commands: []const Command, rule: Rule, mask: Mask) !void {
    try check(scratch, commands, mask);
    if (comptime grows(@TypeOf(scratch))) {
        scratch.begin(mask);
        try flatten(scratch, commands);
        return scratch.paint(rule, mask);
    }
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
    if (comptime grows(@TypeOf(scratch))) {
        scratch.begin(mask);
        try Stroker.outline(scratch, commands, pen);
        return scratch.paint(.nonzero, mask);
    }
    var edges: Edges = .initBuffer(&scratch.edges);
    try Stroker.outline(&edges, commands, pen);
    scratch.edge_count = edges.items.len;
    scratch.travel = 0;
    if (mask.width == 0 or mask.height == 0) return;
    scratch.travel = sampled(scratch, edges.items, .nonzero, mask);
}

/// The pixels that Rows covers, which are the clip as those of a Mask are.
// ast-grep-ignore: public-struct-field-default -- options bag: left and top default to the origin
pub const Box = struct {
    width: usize,
    height: usize,
    left: i32 = 0,
    top: i32 = 0,

    fn mask(box: Box) Mask {
        return .{
            .pixels = &.{},
            .width = box.width,
            .height = box.height,
            .stride = box.width,
            .left = box.left,
            .top = box.top,
        };
    }
};

/// The same coverage as fill, one row at a time, so that nobody has to hold or
/// search a whole mask. All errors come from here. Use the rows before the next
/// call with the same scratch.
pub fn fillRows(
    scratch: *GrowingScratch,
    commands: []const Command,
    rule: Rule,
    box: Box,
) !Rows {
    try fits(box);
    scratch.begin(box.mask());
    try flatten(scratch, commands);
    return scratch.rows(rule, box);
}

/// The same coverage as stroke, one row at a time, as fillRows.
pub fn strokeRows(scratch: *GrowingScratch, commands: []const Command, pen: Pen, box: Box) !Rows {
    try fits(box);
    scratch.begin(box.mask());
    try Stroker.outline(scratch, commands, pen);
    return scratch.rows(.nonzero, box);
}

fn fits(box: Box) !void {
    const side = GrowingScratch.side_max;
    if (box.width > side or box.height > side) return error.InvalidMask;
}

/// Finds the rows that a path covers, from the top.
pub const Rows = struct {
    scratch: *GrowingScratch,
    box: Box,
    rule: Rule,
    active: std.ArrayList(CrossingOf(u32)),
    y: usize,

    pub const Row = struct {
        /// Of the first level, from the top left of the box.
        x: usize,
        y: usize,
        /// Of the pixels from there. Those beside them are not covered. The
        /// caller may change them. Valid until the next row.
        levels: []u8,
    };

    /// Skips rows without coverage.
    pub fn next(self: *Rows) ?Row {
        const levels = self.scratch.levels;
        while (self.y < self.box.height) {
            const y = self.y;
            self.y += 1;
            const span = scanRow(
                self.scratch,
                &self.active,
                y,
                self.rule,
                @floatFromInt(self.box.left),
                @floatFromInt(self.box.top),
                levels[0..self.box.width],
            );
            var start = span.start;
            var end = span.end;
            while (start < end and levels[start] == 0) start += 1;
            while (end > start and levels[end - 1] == 0) end -= 1;
            if (start < end) return .{ .x = start, .y = y, .levels = levels[start..end] };
        }
        return null;
    }
};

fn check(scratch: anytype, commands: []const Command, mask: Mask) !void {
    const growing = comptime grows(@TypeOf(scratch));
    const side = if (growing) GrowingScratch.side_max else scratch.breaks.len;
    if (mask.width > side or mask.height > side or mask.stride < mask.width)
        return error.InvalidMask;
    if (mask.width != 0 and mask.height != 0) {
        if (mask.pixels.len < mask.width or
            mask.height - 1 > (mask.pixels.len - mask.width) / mask.stride)
            return error.InvalidMask;
    }
    if (!growing and commands.len > @TypeOf(scratch.*).command_capacity) return error.PathCapacity;
}

/// Whether a pointer is to a type with a `gpa` field.
const grows = Geometry.grows;

// Returns the pixels in height that the edges cross, all together.
fn sampled(scratch: anytype, edges: anytype, rule: Rule, mask: Mask) Sampled(@TypeOf(scratch)) {
    const Index = @TypeOf(scratch.heads[0]);
    const box: Box = .{
        .width = mask.width,
        .height = mask.height,
        .left = mask.left,
        .top = mask.top,
    };
    const crossed = distribute(scratch, edges, box);
    const travel = if (comptime grows(@TypeOf(scratch))) try crossed else crossed;
    var active: std.ArrayList(CrossingOf(Index)) = .initBuffer(scratch.crossings[0..]);
    const left: f64 = @floatFromInt(mask.left);
    const top: f64 = @floatFromInt(mask.top);
    for (0..mask.height) |row| {
        const pixels = mask.pixels[row * mask.stride ..][0..mask.width];
        const span = scanRow(scratch, &active, row, rule, left, top, pixels);
        if (span.start >= span.end) {
            @memset(pixels, 0);
        } else {
            @memset(pixels[0..span.start], 0);
            @memset(pixels[span.end..], 0);
        }
    }
    return travel;
}

// Get ready for the first row. Returns the same.
fn distribute(scratch: anytype, edges: anytype, box: Box) Sampled(@TypeOf(scratch)) {
    const growing = comptime grows(@TypeOf(scratch));
    const Index = @TypeOf(scratch.heads[0]);
    const top: f64 = @floatFromInt(box.top);
    // Bucket edges by their first sampled strip. One bit per strip marks
    // where the active set changes, including edges that only end there.
    @memset(scratch.heads[0 .. box.height * samples], math.maxInt(Index));
    @memset(scratch.breaks[0..box.height], 0);
    var travel: u64 = 0;
    var visible: usize = 0;
    // Prepend in reverse so that glyphs on one line enter in path order.
    var index = edges.len;
    while (index != 0) {
        index -= 1;
        const edge = &edges[index];
        const range = sampleRange(Index, .{ edge.low[1], edge.high[1] }, top, box.height);
        const start = range[0];
        const end = range[1];
        if (start == end) continue;
        const span: u64 = @intCast(end - start);
        travel += span;
        if (growing) visible += 1;
        edge.next = scratch.heads[start];
        scratch.heads[start] = @intCast(index);
        edge.end = end;
        scratch.breaks[start / samples] |= @as(u32, 1) << @truncate(start);
        if (end / samples < box.height) scratch.breaks[end / samples] |= @as(
            u32,
            1,
        ) << @truncate(end);
    }
    const rows = travel / samples;
    if (growing) {
        try scratch.admit(visible, rows);
        Changes.of(scratch, box.width).clear();
        return @intCast(rows);
    }
    Changes.of(scratch, box.width).clear();
    return @intCast(rows);
}

// Only growing storage can fail once the edges are there.
fn Sampled(comptime Pointer: type) type {
    return if (grows(Pointer)) error{PathCapacity}!usize else usize;
}

fn sampleRange(comptime Index: type, y: Vec, top: f64, height: usize) @Vector(2, Index) {
    // Round up to a half-strip before translating, then truncate after
    // clipping. An exact midpoint stays in its strip; any value above it
    // rounds to the next strip, even just above a negative midpoint.
    const index = ceil(y * splat(2 * samples)) * splat(0.5);
    const limit = splat(@floatFromInt(height * samples));
    const clipped = @min(limit, @max(splat(0), index - splat(top * samples)));
    // Baseline x86 only converts to signed integers. GrowingScratch.side_max fits.
    if (Index == u32) return @intCast(@as(@Vector(2, i32), @intFromFloat(clipped)));
    return @intFromFloat(clipped);
}

fn flatten(edges: anytype, commands: []const Command) !void {
    var start: ?Vec = null;
    var current: Vec = undefined;
    for (commands) |command| {
        if (command == .move) {
            if (start != null) return error.InvalidPath;
            current = try vertex(edges, command.move);
            start = current;
            continue;
        }
        const first = start orelse return error.InvalidPath;
        switch (command) {
            .move => unreachable,
            .line => |to| {
                const end = try vertex(edges, to);
                try append(edges, current, end);
                current = end;
            },
            .quad => |q| {
                const control = try vertex(edges, q.control);
                const end = try vertex(edges, q.to);
                // Degree elevation preserves the curve and shares the error bound.
                const a = current + (control - current) * @as(Vec, @splat(2.0 / 3.0));
                const b = end + (control - end) * @as(Vec, @splat(2.0 / 3.0));
                try cubic(edges, current, a, b, end);
                current = end;
            },
            .cubic => |c| {
                const end = try vertex(edges, c.to);
                const a = try vertex(edges, c.control1);
                const b = try vertex(edges, c.control2);
                try cubic(edges, current, a, b, end);
                current = end;
            },
            .close => {
                try append(edges, current, first);
                start = null;
            },
        }
    }
    if (start != null) return error.InvalidPath;
}

fn vertex(edges: anytype, p: Point) !Vec {
    return if (comptime grows(@TypeOf(edges))) GrowingScratch.vertex(p) else p.checked();
}

fn append(edges: anytype, a: Vec, b: Vec) !void {
    if (comptime grows(@TypeOf(edges))) return edges.append(a, b);
    edges.appendBounded(line(a, b)) catch return error.PathCapacity;
}

const line = Geometry.line;
const tolerance = Geometry.tolerance;

/// Equal steps of the parameter that keep the chords within the limit, in pixels.
const cubicSegments = Geometry.cubicSegments;

/// A sixth of the second derivative of a cubic at its ends. It is linear between them.
/// Moving an inner vertex back by it, times half the square of the step, returns
/// the area that the chords lose, which is two thirds of the gap.
const bends = Geometry.bends;

fn cubic(edges: anytype, start: Vec, a: Vec, b: Vec, end: Vec) !void {
    const growing = comptime grows(@TypeOf(edges));
    const count = cubicSegments(tolerance, start, a, b, end);
    if (growing and !edges.uniform(count, start, a, b, end))
        return edges.halve(start, a, b, end, 0);
    // Reject before converting n.
    if (!growing and count > @as(
        f64,
        @floatFromInt(edges.capacity - edges.items.len),
    )) return error.PathCapacity;
    if (growing) try edges.spend(@intFromFloat(count));
    var previous = start;
    const segments = if (growing)
        try edges.addMany(@intFromFloat(count))
    else
        edges.addManyAsSliceAssumeCapacity(@intFromFloat(count));
    const lo = @min(start, a, b, end);
    const hi = @max(start, a, b, end);
    const first, const last = bends(start, a, b, end);
    const half = splat(0.5 / (count * count));
    var steps: Vec = .{ 1, count - 1 };
    for (segments[0 .. segments.len - 1]) |*segment| {
        // Reversal must swap the weights exactly, even for loops. Pair like
        // terms so rounding cannot move a retraced vertex across a sample.
        const weights = steps / splat(count);
        steps += Vec{ 1, -1 };
        const t = splat(weights[0]);
        const u = splat(weights[1]);
        const endpoints = start * u * u * u + end * t * t * t;
        const curve = endpoints + (u * t) * @as(Vec, @splat(3)) * (a * u + b * t);
        const p = curve - (first * u + last * t) * half;
        const next = @select(f64, p < lo, lo, @select(f64, p > hi, hi, p));
        segment.* = lineOf(@TypeOf(segment.*), previous, next);
        previous = next;
    }
    segments[segments.len - 1] = lineOf(@TypeOf(segments[0]), previous, end);
}

// Only changes the pixels in the span that it returns. The others are zero.
fn scanRow(
    scratch: anytype,
    active: anytype,
    row: usize,
    rule: Rule,
    left: f64,
    top: f64,
    pixels: []u8,
) Span {
    // Edges that ended before this row are still there after it began.
    if (active.items.len == 0 and scratch.breaks[row] == 0) return .{ .start = 0, .end = 0 };
    const changes: Changes = .of(scratch, pixels.len);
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
                    if (index == math.maxInt(@TypeOf(index))) {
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
            if (inversions == 0) break;
            if (end == sample + 1 and active.items.len > 24) {
                orderStrip(active.items, left, pixels.len);
                break;
            }
            if (ordered(active.items)) break;
            assert(end > sample + 1);
            end = (sample + end) / 2;
            breaks |= @as(u32, 1) << @intCast(end);
        }
        addSpans(changes, left, active.items, rule, @floatFromInt(end - sample));
        sample = end;
        breaks &= breaks -% 1;
    }
    return changes.take(pixels);
}

fn splat(value: f64) Vec {
    return @splat(value);
}

/// Whether @floor is an instruction. Without SSE4.1 it calls a function.
const can_round = !builtin.cpu.arch.isX86() or builtin.cpu.has(.x86, .sse4_1);

fn floor(x: Vec) Vec {
    if (can_round) return @floor(x);
    // At this size a number has no bits below one, so the sum rounds.
    const large = splat(3 << 51);
    const near = (x + large) - large;
    const whole = near - @select(f64, near > x, splat(1), splat(0));
    // Beyond that, x is whole itself. Not a number stays one.
    return @select(f64, @abs(x) < splat(1 << 51), whole, x);
}

fn ceil(x: Vec) Vec {
    return -floor(-x);
}

fn newCrossing(scratch: anytype, index: anytype) CrossingOf(@TypeOf(index)) {
    const edge = scratch.edges[index];
    return .{ .x = undefined, .index = index, .end = edge.end, .delta = edge.delta };
}

/// At a single midpoint nothing can cross before the last sample.
/// Keep the winding on each side but sort only what the mask sees.
fn orderStrip(items: anytype, left: f64, width: usize) void {
    const first = partition(items, left);
    const right = left + @as(f64, @floatFromInt(width));
    const count = partition(items[first..], right);
    if (count > 1) _ = ordered(items[first..][0..count]);
}

/// Put crossings to the left of x first. Keep the entries for later strips.
fn partition(items: anytype, x: f64) usize {
    var i: usize = 0;
    var end = items.len;
    while (i < end) {
        if (items[i].x[0] < x) {
            i += 1;
        } else {
            end -= 1;
            if (items[end].x[0] < x) {
                mem.swap(@TypeOf(items[0]), &items[i], &items[end]);
                i += 1;
            }
        }
    }
    return i;
}

fn ordered(items: anytype) bool {
    const Item = @TypeOf(items[0]);
    assert(items.len >= 2);
    // Most edges keep their order from the strips above, so insertion is fastest.
    // Shift a run once rather than swapping the new edge past each neighbor. Many
    // edges in no order would take too long, and std's full sort stays out of the
    // hot loop.
    var shifts: usize = if (items.len > 24) 8 * items.len else math.maxInt(usize);
    for (items[1..], 1..) |item, i| {
        if (!Item.before({}, item, items[i - 1])) continue;
        var j = i;
        while (j > 0 and Item.before({}, item, items[j - 1])) : (j -= 1) {
            items[j] = items[j - 1];
        }
        items[j] = item;
        if (i - j > shifts) {
            @branchHint(.cold);
            @call(.never_inline, mem.sortUnstable, .{ Item, items, {}, Item.before });
            break;
        }
        shifts -= i - j;
    }
    for (items[1..], items[0 .. items.len - 1]) |b, a| if (a.x[1] > b.x[1]) return false;
    return true;
}

// Only an even number of crossings can return winding to zero. Skip pairs
// inside reinforced contours until the span closes.
fn addSpans(changes: Changes, origin: f64, crossings: anytype, rule: Rule, n: f64) void {
    const limit = origin + @as(f64, @floatFromInt(changes.columns.len - 1));
    var winding: i32 = 0;
    var start: usize = 0;
    var i: usize = 0;
    while (i < crossings.len) : (i += 2) {
        winding += crossings[i].delta + crossings[i + 1].delta;
        if (rule == .nonzero and winding != 0) continue;
        const a = crossings[start].x;
        const b = crossings[i + 1].x;
        start = i + 2;
        // The order at both ends is known at least up to the clip.
        if (a[0] >= limit and a[1] >= limit) return;
        if (b[0] <= origin and b[1] <= origin) continue;

        // Process both sides together when each stays in one column. The
        // crossings are ordered at both endpoints, so only the outer bounds matter.
        const first: Vec = .{ a[0], b[0] };
        const last: Vec = .{ a[1], b[1] };
        const cols = floor(first);
        if (@reduce(.And, cols == floor(last)) and cols[0] >= origin and cols[1] < limit) {
            const full: i64 = @intFromFloat(n * area_unit);
            const fraction = (first + last) * splat(0.5) - cols;
            const part: @Vector(
                2,
                i64,
            ) = @intFromFloat(fraction * splat(area_unit * n) + splat(0.5));
            const left: usize = @intFromFloat(cols[0] - origin);
            const right: usize = @intFromFloat(cols[1] - origin);
            const from = changes.at(left);
            from.full += full;
            from.part += part[0];
            const to = changes.at(right);
            to.full -= full;
            to.part -= part[1];
        } else {
            addCrossing(changes, origin, a, n, 1);
            addCrossing(changes, origin, b, n, -1);
        }
    }
    assert(winding == 0);
}

// Start full coverage at the first column, then subtract the fraction to
// the left of the crossing in each column it touches.
noinline fn addCrossing(changes: Changes, left: f64, x: Vec, n: f64, sign: i64) void {
    const width: i64 = @intCast(changes.columns.len - 1);
    const full: i64 = @intFromFloat(n * area_unit);
    const columns = floor(x);
    const a: i64 = @intFromFloat(columns[0] - left);
    if (columns[0] == columns[1] and a >= 0 and a < width) {
        const col: usize = @intCast(a);
        const part: i64 = @intFromFloat(((x[0] + x[1]) * 0.5 - columns[0]) * (area_unit * n) + 0.5);
        const column = changes.at(col);
        column.full += sign * full;
        column.part += sign * part;
    } else {
        const sorted: Vec = if (x[0] <= x[1]) x else .{ x[1], x[0] };
        const start: i64 = @intFromFloat(floor(sorted)[0] - left);
        const end: i64 = @intFromFloat(ceil(sorted)[1] - left);
        const first: usize = @intCast(math.clamp(start, 0, width));
        const limit: usize = @intCast(math.clamp(end, 0, width));
        changes.at(first).full += sign * full;
        for (first..limit) |col| {
            const local = sorted - splat(left + @as(f64, @floatFromInt(col)));
            const part: i64 = @intFromFloat(clippedSum(local, n) * area_unit + 0.5);
            changes.at(col).part += sign * part;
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
    const cut = ceil(Vec{ -lo, 1 - lo } / splat(step));
    const first = if (lo < 0) cut[0] else 0;
    const limit = if (hi > 1) cut[1] else n;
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
    mem.swap(Command, &path[6], &path[8]);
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

test "curves keep their area, filled and stroked" {
    var scratch: Scratch = undefined;
    var pixels: [32 * 32]u8 = undefined;
    const mask: Mask = .{ .pixels = &pixels, .width = 32, .height = 32, .stride = 32 };
    // A circle in four cubics, whose area is off by 0.03%.
    const h = 0.5522847498;
    for ([_]bool{ false, true }) |is_stroke| {
        var missing: f64 = 0;
        for (0..40) |i| {
            const r = 3 + 0.25 * @as(f32, @floatFromInt(i));
            const at = struct {
                fn at(radius: f32, x: f32, y: f32) Point {
                    return point(16 + radius * x, 16 + radius * y);
                }
            }.at;
            const arc = struct {
                fn arc(a: Point, b: Point, to: Point) Command {
                    return .{ .cubic = .{ .control1 = a, .control2 = b, .to = to } };
                }
            }.arc;
            const circle = [_]Command{
                .{ .move = at(r, 1, 0) },
                arc(at(r, 1, h), at(r, h, 1), at(r, 0, 1)),
                arc(at(r, -h, 1), at(r, -1, h), at(r, -1, 0)),
                arc(at(r, -1, -h), at(r, -h, -1), at(r, 0, -1)),
                arc(at(r, h, -1), at(r, 1, -h), at(r, 1, 0)),
                .close,
            };
            if (is_stroke) {
                try stroke(&scratch, &circle, .{ .matrix = .{ 0.5, 0, 0, 0.5 } }, mask);
            } else try fill(&scratch, &circle, .nonzero, mask);
            var ink: f64 = 0;
            for (pixels) |pixel| ink += @floatFromInt(pixel);
            const wide = @as(f64, r);
            const area = if (is_stroke) 2 * math.pi * wide else math.pi * wide * wide;
            // How far the edge lies inside of where it should.
            const around = if (is_stroke) area / wide else 2 * math.pi * wide;
            missing += (area - ink / 255) / around;
        }
        // The sides of a stroke are chords too, which makes it a little thinner.
        const tolerated: f64 = if (is_stroke) 0.016 else 0.004;
        try testing.expectApproxEqAbs(0, missing / 40, tolerated);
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
        try testing.expectEqualSlices(u8, &.{ 0, 6, 0 }, &pixels);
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
    // ceil(sqrt(36 * bend)) leaves exactly one segment for close.
    const bend = 116373;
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
    extent: Vec,
    open: bool,
    first: Vec,
    current: Vec,

    pub fn init(scratch: anytype, left: i32, top: i32) Glyph {
        return .{
            .edges = .initBuffer(scratch.edges[0..]),
            .origin = .{ @floatFromInt(left), @floatFromInt(top) },
            .extent = @splat(0),
            .open = false,
            .first = undefined,
            .current = undefined,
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
    assert(255 * alpha_unit < 1 << 52);
    assert(active_max * 255 * alpha_unit + 2 * visits_max <= math.maxInt(i64));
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
    const columns = mem.bytesAsSlice(
        i64,
        mem.sliceAsBytes(scratch.coverage[0 .. mask.width + 1]),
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
        assert(winding == 0);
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
        const base = floor(splat(lo))[0] + 1 - lo;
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
        const base = hi - floor(splat(hi))[0];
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
    var scratch: GlyphScratch = .init();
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
    var scratch: GlyphScratch = .init();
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
    try testing.expect(mem.allEqual(u8, pixels[0 .. pixels.len - 1], 0));
}

test "an outline far longer than any glyph fails before it paints" {
    const side = 255;
    const pixels = try testing.allocator.alloc(u8, side * side);
    defer testing.allocator.free(pixels);
    @memset(pixels, 7);
    var scratch: GlyphScratch = .init();
    defer scratch.deinit(testing.allocator);
    try scratch.reserve(testing.allocator, 6000, side, side);
    var g: Glyph = .init(&scratch, 0, 0);
    try g.appendBounded(.{ .move = point(0, 0) });
    for (0..5000) |i| {
        try g.appendBounded(.{ .line = if (i % 2 == 0) point(side, side) else point(0, 0) });
    }
    try g.appendBounded(.close);
    try testing.expectError(error.OutlineTooComplex, g.finish(&scratch, pixels, side, side));
    try testing.expect(mem.allEqual(u8, pixels, 7));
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

test "a growing scratch paints the same bytes as a workspace" {
    const gpa = testing.allocator;
    const fixed = try gpa.create(Workspace(64, none, 64));
    defer gpa.destroy(fixed);
    var growing: GrowingScratch = .init(gpa, .{});
    defer growing.deinit();
    var prng: std.Random.DefaultPrng = .init(0x5C4A);
    const random = prng.random();
    for (0..100) |i| {
        // Alternate multiples of 1/64, which make ties, with points far outside.
        const spread: i32 = if (i % 2 == 0) 40 * 64 else 40 * 640;
        var path: [64]Command = undefined;
        for (&path, 0..) |*command, j| {
            var p: [3]Point = undefined;
            for (&p) |*q| q.* = .{
                .x = @as(f32, @floatFromInt(random.intRangeAtMost(i32, -spread, spread))) / 64,
                .y = @as(f32, @floatFromInt(random.intRangeAtMost(i32, -spread, spread))) / 64,
            };
            command.* = switch (j % 8) {
                0 => .{ .move = p[0] },
                7 => .close,
                2 => .{ .quad = .{ .control = p[0], .to = p[1] } },
                4 => .{ .cubic = .{ .control1 = p[0], .control2 = p[1], .to = p[2] } },
                else => .{ .line = p[0] },
            };
        }
        const commands = path[0 .. 8 * random.intRangeAtMost(usize, 1, 8)];
        const pen: Pen = .{
            .matrix = .{ 3 * random.float(f64), 1, 0, 2 },
            .cap = random.enumValue(Cap),
            .join = random.enumValue(Join),
            .dashes = if (i % 3 == 0) &.{} else &.{ 40, 25, 0, 12, 10, 70, 13, 30, 8 },
            .dash_offset = 200 * random.float(f64),
        };
        var pixels: [2][64 * 33]u8 = undefined;
        inline for (.{ fixed, &growing }, &pixels) |scratch, *out| {
            const mask: Mask = .{
                .pixels = out,
                .width = 33,
                .height = 64,
                .stride = 33,
                .left = -20,
                .top = -20,
            };
            if (i % 5 < 2)
                try fill(scratch, commands, if (i % 5 == 0) .nonzero else .even_odd, mask)
            else
                try stroke(scratch, commands, pen, mask);
        }
        try testing.expectEqualSlices(u8, &pixels[0], &pixels[1]);

        // Rows leave out nothing but zeros.
        const box: Box = .{ .width = 33, .height = 64, .left = -20, .top = -20 };
        var rows = if (i % 5 < 2)
            try fillRows(&growing, commands, if (i % 5 == 0) .nonzero else .even_odd, box)
        else
            try strokeRows(&growing, commands, pen, box);
        var next: usize = 0;
        while (rows.next()) |row| : (next = row.y + 1) {
            try testing.expect(mem.allEqual(u8, pixels[0][next * 33 .. row.y * 33], 0));
            const whole = pixels[0][row.y * 33 ..][0..33];
            try testing.expect(mem.allEqual(u8, whole[0..row.x], 0));
            try testing.expectEqualSlices(u8, whole[row.x..][0..row.levels.len], row.levels);
            try testing.expect(mem.allEqual(u8, whole[row.x + row.levels.len ..], 0));
        }
        try testing.expect(mem.allEqual(u8, pixels[0][next * 33 ..], 0));
    }
}

test "a growing scratch takes more edges and a larger mask than 16 bits count" {
    const gpa = testing.allocator;
    const width = 40;
    const height = 3000;
    // A square of half a pixel in every other column of every row.
    var path: std.ArrayList(Command) = .empty;
    defer path.deinit(gpa);
    for (0..height) |row| for (0..width / 2) |col| {
        const x: f32 = @floatFromInt(2 * col);
        const y: f32 = @floatFromInt(row);
        try path.appendSlice(gpa, &.{
            .{ .move = point(x, y) },
            .{ .line = point(x + 0.5, y) },
            .{ .line = point(x + 0.5, y + 1) },
            .{ .line = point(x, y + 1) },
            .close,
        });
    };
    const pixels = try gpa.alloc(u8, width * height);
    defer gpa.free(pixels);
    const mask: Mask = .{ .pixels = pixels, .width = width, .height = height, .stride = width };
    var scratch: GrowingScratch = .init(gpa, .{});
    defer scratch.deinit();
    try fill(&scratch, path.items, .nonzero, mask);
    try testing.expectEqual(4 * width / 2 * height, scratch.edge_count);
    for (pixels, 0..) |pixel, i|
        try testing.expectEqual(@as(u8, if (i % 2 == 0) 128 else 0), pixel);

    // The storage is there now, and a limit still applies to it.
    var none_left: testing.FailingAllocator = .init(gpa, .{ .fail_index = 0 });
    scratch.gpa = none_left.allocator();
    try fill(&scratch, path.items, .nonzero, mask);
    scratch.gpa = gpa;
    @memset(pixels, 7);
    // Half of the edges are horizontal and reach no row.
    for ([_]GrowingScratch.Limits{
        .{ .edges = width * height - 1 },
        .{ .work = width * height - 1 },
    }) |limits| {
        scratch.limits = limits;
        try testing.expectError(error.PathCapacity, fill(&scratch, path.items, .nonzero, mask));
    }
    try testing.expect(mem.allEqual(u8, pixels, 7));
    scratch.limits = .{ .edges = width * height, .work = width * height };
    try fill(&scratch, path.items, .nonzero, mask);
}

test "a failed allocation leaves the mask and a growing scratch intact" {
    var pixels: [4]u8 = undefined;
    const mask: Mask = .{ .pixels = &pixels, .width = 2, .height = 2, .stride = 2 };
    const path = [_]Command{
        .{ .move = point(0, 0) }, .{ .line = point(2, 0) }, .{ .line = point(2, 2) },
        .{ .line = point(0, 2) }, .close,
    };
    for (0..2) |fail_index| {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{
            .fail_index = fail_index,
        });
        var scratch: GrowingScratch = .init(failing.allocator(), .{});
        defer scratch.deinit();
        pixels = @splat(7);
        try testing.expectError(error.OutOfMemory, fill(&scratch, &path, .nonzero, mask));
        try testing.expectEqual(@as([4]u8, @splat(7)), pixels);
        failing.fail_index = math.maxInt(usize);
        try fill(&scratch, &path, .nonzero, mask);
        try testing.expectEqual(@as([4]u8, @splat(255)), pixels);
    }
}

test "a growing scratch clips fills that reach any distance" {
    var scratch: GrowingScratch = .init(testing.allocator, .{});
    defer scratch.deinit();
    var pixels: [64]u8 = undefined;
    const mask: Mask = .{ .pixels = &pixels, .width = 8, .height = 8, .stride = 8 };
    for ([_]f32{ 1e7, 1e10, 1e20, 1e30 }) |far| {
        // Below y = x, and to the right of the y axis.
        try fill(&scratch, &.{
            .{ .move = point(-far, -far) }, .{ .line = point(far, far) },
            .{ .line = point(0, far) },     .{ .line = point(0, -far) },
            .close,
        }, .even_odd, mask);
        for (pixels, 0..) |pixel, i| {
            const x = i % 8;
            const y = i / 8;
            const want: u8 = if (x < y) 255 else if (x == y) 128 else 0;
            try testing.expectEqual(want, pixel);
        }
        // Flat enough to enter at the height where it ends.
        try fill(&scratch, &.{
            .{ .move = point(4, 4) }, .{ .line = point(far, 0) }, .{ .line = point(far, far) },
            .close,
        }, .nonzero, mask);
        for (pixels, 0..) |pixel, i| {
            const x = i % 8;
            const y = i / 8;
            const want: u8 = if (y < 4 or x < y) 0 else if (x == y) 128 else 255;
            try testing.expectEqual(want, pixel);
        }
    }
    // A parabola with its tip at (0, 4), which is flat in the mask.
    const far = 1 << 21;
    try fill(&scratch, &.{
        .{ .move = point(-far, far + 4) },
        .{ .quad = .{ .control = point(0, 4 - far), .to = point(far, far + 4) } },
        .close,
    }, .nonzero, mask);
    for (pixels, 0..) |pixel, i| try testing.expectEqual(@as(u8, if (i < 32) 0 else 255), pixel);
    try testing.expect(scratch.edge_count < 1000);
    for ([_]f32{ math.nan(f32), math.inf(f32) }) |bad| {
        const path = [_]Command{ .{ .move = point(0, 0) }, .{ .line = point(1, bad) }, .close };
        try testing.expectError(error.InvalidPath, fill(&scratch, &path, .nonzero, mask));
    }
}

test "spans beside the mask leave even the first and last columns untouched" {
    var scratch: Scratch = undefined;
    const changes: Changes = .of(&scratch, 4);
    changes.clear();
    var crossings: [4]Crossing = undefined;
    for (&crossings, [_]f64{ -7, -3, 5, 9 }, 0..) |*crossing, x, i| {
        crossing.x = .{ x, x + 1 };
        crossing.delta = if (i % 2 == 0) 1 else -1;
    }
    addSpans(changes, 0, &crossings, .nonzero, samples);
    try testing.expectEqual(0, changes.touched[0]);
}

test "a crowded row keeps the winding from both sides and edges that enter the next row" {
    const inside = [_]Command{
        .{ .move = point(-8, -1) },   .{ .line = point(8, -1) },   .{ .line = point(8, 1) },
        .{ .line = point(-8, 1) },    .close,                      .{ .move = point(3.5, -1) },
        .{ .line = point(4.75, -1) }, .{ .line = point(0.75, 1) }, .{ .line = point(-0.5, 1) },
        .close,
    };
    // A vertex ends every strip of the first row. Neither side reaches the mask.
    var path: [inside.len + 5 * samples]Command = undefined;
    @memcpy(path[0..inside.len], &inside);
    for (0..samples) |i| {
        const distance: f32 = @floatFromInt(12 + i);
        const x = if (i % 2 == 0) -distance else distance;
        const y = @as(f32, @floatFromInt(i + 1)) / samples - 1;
        path[inside.len + 5 * i ..][0..5].* = .{
            .{ .move = point(x, -1) },    .{ .line = point(x + 1, -1) },
            .{ .line = point(x + 1, y) }, .{ .line = point(x, y) },
            .close,
        };
    }
    const box: Box = .{ .width = 4, .height = 2, .left = -2, .top = -1 };
    const edges = 4 + 2 * samples;
    const travel = 8 + samples + 1;
    var growing: GrowingScratch = .init(testing.allocator, .{ .edges = edges, .work = travel });
    defer growing.deinit();
    var fixed: Scratch = undefined;
    for ([_]Rule{ .nonzero, .even_odd }) |rule| {
        var expected: [8]u8 = undefined;
        var mask = box.mask();
        mask.pixels = &expected;
        try fill(&fixed, &inside, rule, mask);
        var rows = try fillRows(&growing, &path, rule, box);
        try testing.expectEqual(2 * edges, growing.edge_count);
        try testing.expectEqual(travel, growing.travel);
        var actual: [8]u8 = @splat(0);
        while (rows.next()) |row| {
            const start = row.y * 4 + row.x;
            @memcpy(actual[start..][0..row.levels.len], row.levels);
        }
        try testing.expectEqualSlices(u8, &expected, &actual);
    }
    growing.limits.work -= 1;
    try testing.expectError(error.PathCapacity, fillRows(&growing, &path, .nonzero, box));
    growing.limits = .{ .edges = edges - 1, .work = travel };
    try testing.expectError(error.PathCapacity, fillRows(&growing, &path, .nonzero, box));
}

test "rows skip a path beside the box and one that cancels" {
    var scratch: GrowingScratch = .init(testing.allocator, .{});
    defer scratch.deinit();
    const beside = [_]Command{
        .{ .move = point(-6, 1) }, .{ .line = point(-2, 1) },
        .{ .line = point(-2, 5) }, .{ .line = point(-6, 5) },
        .close,
    };
    const retraced = [_]Command{
        .{ .move = point(1, 1) }, .{ .line = point(5, 1) }, .{ .line = point(5, 5) },
        .{ .line = point(1, 5) }, .{ .line = point(1, 1) }, .{ .line = point(1, 5) },
        .{ .line = point(5, 5) }, .{ .line = point(5, 1) }, .close,
    };
    for ([_][]const Command{ &beside, &retraced }) |path| {
        var rows = try fillRows(&scratch, path, .nonzero, .{ .width = 8, .height = 8 });
        try testing.expect(rows.next() == null);
    }
}

test "a run crosses the words that mark changed columns" {
    var scratch: Scratch = undefined;
    var pixels: [130]u8 = undefined;
    try fill(&scratch, &.{
        .{ .move = point(10.5, 0) },  .{ .line = point(70.5, 0) },
        .{ .line = point(70.5, 1) },  .{ .line = point(10.5, 1) },
        .close,                       .{ .move = point(127.5, 0) },
        .{ .line = point(129, 0) },   .{ .line = point(129, 1) },
        .{ .line = point(127.5, 1) }, .close,
    }, .nonzero, .{ .pixels = &pixels, .width = 130, .height = 1, .stride = 130 });
    for (pixels, 0..) |level, x| {
        const want: u8 = switch (x) {
            10, 70, 127 => 128,
            11...69, 128 => 255,
            else => 0,
        };
        try testing.expectEqual(want, level);
    }
}

// Proves something only with a 32-bit usize, such as -Dtarget=x86-linux.
test "a path whose travel passes 32 bits is refused" {
    const gpa = testing.allocator;
    const count = 65536;
    const path = try gpa.alloc(Command, 5 * count);
    defer gpa.free(path);
    for (0..count) |i| path[5 * i ..][0..5].* = .{
        .{ .move = point(0, 0) },    .{ .line = point(1, 0) },
        .{ .line = point(1, 1024) }, .{ .line = point(0, 1024) },
        .close,
    };
    var scratch: GrowingScratch = .init(gpa, .{});
    defer scratch.deinit();
    try testing.expectError(
        error.PathCapacity,
        fillRows(&scratch, path, .nonzero, .{ .width = 1, .height = 1024 }),
    );
}

test {
    _ = Stroker;
    _ = @import("stroker_tests.zig");
}
