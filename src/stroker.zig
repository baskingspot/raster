//! Turns paths into the edges of their stroked outline, for a nonzero fill.
//! The outline is a sum of pieces with the same winding: a strip along each
//! line or short piece of a curve, a wedge at each join and a cap at each end.
//! Sides that two pieces share cancel, so we never add them. Pieces overlap at
//! the inside of a join, where the outline runs through the vertex itself.
//! Joining the offset lines there instead would leave holes in tight turns.

const std = @import("std");
const math = std.math;
const testing = std.testing;

const Geometry = @import("geometry.zig");
const Command = Geometry.Command;
const dot = Geometry.dot;
const lengthOf = Geometry.lengthOf;
const Point = Geometry.Point;
const splat = Geometry.splat;

const Vec = @Vector(2, f64);

/// How far a chord may lie from an arc, from the side of a curve that turns, or from a
/// curve that is not gentle, in pixels. Finer than for other curves, as nothing corrects these
/// for lost area.
const arc_tolerance = 1.0 / 128.0;

pub const Cap = enum { butt, round, square };
pub const Join = enum {
    /// A bevel where the miter would exceed the limit.
    miter,
    /// Cut the miter off at the limit instead.
    miter_clip,
    round,
    bevel,
};

/// The matrix maps the unit circle to the nib, half the line's width in each
/// direction, in pixels: x' = m[0] x + m[2] y and y' = m[1] x + m[3] y.
// ast-grep-ignore: public-struct-field-default -- options bag: callers set cap, join, and dashes
pub const Pen = struct {
    matrix: [4]f64,
    cap: Cap = .butt,
    join: Join = .miter,
    miter_limit: f64 = 4,
    /// Lengths of dashes and the gaps between them in turn, in halves of the
    /// line's width. Empty for a solid line. Every contour starts the pattern
    /// again, this far into it.
    dashes: []const f64 = &.{},
    dash_offset: f64 = 0,

    /// How far ink can lie from the hull of the path, in pixels.
    pub fn reach(pen: Pen) f64 {
        const corner: f64 = if (pen.cap == .square) @sqrt(2.0) else 1;
        return pen.radius() * @max(corner, switch (pen.join) {
            .miter => pen.miter_limit,
            // The corners of the cut lie beside the miter.
            .miter_clip => math.hypot(1, pen.miter_limit),
            .round, .bevel => 1,
        });
    }

    // The longer half axis of the nib.
    fn radius(pen: Pen) f64 {
        const m = pen.matrix;
        const sum = m[0] * m[0] + m[1] * m[1] + m[2] * m[2] + m[3] * m[3];
        const area = 2 * determinant(m);
        return @sqrt((sum + @sqrt(@max(0, (sum - area) * (sum + area)))) / 2);
    }
};

const Dash = struct {
    index: usize = 0,
    left: f64 = math.inf(f64),
    inked: bool = true,

    fn turn(dash: *Dash, lengths: []const f64) void {
        dash.index = (dash.index + 1) % lengths.len;
        dash.left = lengths[dash.index];
        dash.inked = !dash.inked;
    }

    /// Move on by a distance below the length of the whole pattern.
    fn skip(dash: *Dash, lengths: []const f64, distance: f64) void {
        var rest = distance;
        // Rounding can leave a trace of the last length, so count the steps too.
        for (0..2 * lengths.len) |_| {
            if (rest == 0 or rest < dash.left) break;
            rest -= dash.left;
            dash.turn(lengths);
        }
        dash.left -= @min(rest, dash.left);
    }
};

/// Part of the outline along a line or a short piece of a curve. Its sides start and
/// end across from each other.
const Strip = struct {
    left: [2]Vec,
    right: [2]Vec,
    /// Before the pen's matrix, as directions are.
    step: Vec,
    /// How much of its length no corner has taken.
    room: f64,
};

const Corner = struct { p: Vec, before: Vec, after: Vec };

const Cull = struct {
    /// The length of the whole pattern of dashes.
    period: f64,
    /// The longer half axis of the nib.
    radius: f64,
    /// Between pieces of a curve that we left out.
    lifted: bool = false,
};

/// Add the outline of all contours. An open one ends without a close command.
pub fn outline(edges: anytype, commands: []const Command, pen: Pen) !void {
    const m = pen.matrix;
    const area = determinant(m);
    const radius = pen.radius();
    if (!math.isFinite(radius) or !(pen.miter_limit >= 1)) return error.InvalidPath;
    const dash, const period = try firstDash(pen);
    const growing = comptime Geometry.grows(@TypeOf(edges));
    // A nib without area leaves no ink. Rounding can leave a trace of area, but
    // then a segment may have no direction before the matrix, and its strip
    // would be missing from the outline. Still reject an invalid path.
    if (!(@abs(area) > 1e-12 * radius * radius)) {
        return validateStrokePath(growing, commands);
    }
    var self: Stroker(@TypeOf(edges)) = .{
        .edges = edges,
        .pen = pen,
        .inverse = .{ m[3] / area, -m[1] / area, -m[2] / area, m[0] / area },
        // A chord of an arc by θ is off by about rθ²/8, and cos θ by θ²/2.
        .turn_min = @max(0.5, 1 - 4 * arc_tolerance / radius),
        .dash = dash,
        .start_inked = dash.inked,
        .bow_max = arc_tolerance / radius,
        // Rounding to f32 moves a point by 2^-24 of it. Each side before adds to that.
        .slack = 1.0 / @as(f64, 1 << 20) / radius,
        .cull = if (comptime growing) .{ .period = period, .radius = radius },
    };
    for (commands) |command| {
        if (command != .move and self.state == .idle) return error.InvalidPath;
        switch (command) {
            .move => |to| {
                try self.finish();
                self.start = try self.vertex(to);
                self.current = self.start;
                self.state = .moved;
                self.dash = dash;
            },
            .line => |to| try self.line(try self.vertex(to)),
            .quad => |q| {
                const control = try self.vertex(q.control);
                const to = try self.vertex(q.to);
                const third: Vec = @splat(2.0 / 3.0);
                try self.cubic(
                    self.current + (control - self.current) * third,
                    to + (control - to) * third,
                    to,
                );
            },
            .cubic => |c| try self.cubic(
                try self.vertex(c.control1),
                try self.vertex(c.control2),
                try self.vertex(c.to),
            ),
            .close => {
                try self.line(self.start);
                // Between two dashes, or a dash and a gap, both ends have caps instead.
                if (self.state == .drawing and self.dash.inked and self.start_inked) {
                    try self.join(self.pen.join, self.start, self.direction, self.start_direction);
                    self.state = .idle;
                }
                try self.finish();
            },
        }
    }
    try self.finish();
}

fn validateStrokePath(comptime growing: bool, commands: []const Command) !void {
    var open = false;
    for (commands) |command| switch (command) {
        .move => |p| {
            _ = try validateStrokeVertex(growing, p);
            open = true;
        },
        .line => |p| {
            if (!open) return error.InvalidPath;
            _ = try validateStrokeVertex(growing, p);
        },
        .quad => |q| {
            if (!open) return error.InvalidPath;
            _ = try validateStrokeVertex(growing, q.control);
            _ = try validateStrokeVertex(growing, q.to);
        },
        .cubic => |c| {
            if (!open) return error.InvalidPath;
            _ = try validateStrokeVertex(growing, c.control1);
            _ = try validateStrokeVertex(growing, c.control2);
            _ = try validateStrokeVertex(growing, c.to);
        },
        .close => {
            if (!open) return error.InvalidPath;
            open = false;
        },
    };
}

fn validateStrokeVertex(comptime growing: bool, p: Point) !Vec {
    return if (growing) Geometry.checkedFinite(p) else p.checked();
}

/// Where in the pattern a contour starts, and the length of the pattern.
fn firstDash(pen: Pen) !struct { Dash, f64 } {
    var sum: f64 = 0;
    for (pen.dashes) |length| {
        if (!(length >= 0)) return error.InvalidPath;
        sum += length;
    }
    // Without a length there is nothing to repeat, and the line is solid.
    if (sum == 0) return .{ .{}, 0 };
    // After an odd number the dashes and gaps change places.
    const period = if (pen.dashes.len % 2 == 0) sum else 2 * sum;
    if (!math.isFinite(period) or !math.isFinite(pen.dash_offset)) return error.InvalidPath;
    var dash: Dash = .{ .left = pen.dashes[0] };
    dash.skip(pen.dashes, @mod(pen.dash_offset, period));
    return .{ dash, period };
}

/// A stroke in progress. Edges is a pointer to the edge list or a GrowingScratch.
fn Stroker(comptime Edges: type) type {
    return struct {
        edges: Edges,
        pen: Pen,
        inverse: [4]f64,
        /// Cosine of the largest turn that one chord may replace.
        turn_min: f64,
        // Points are in pixels. Directions have unit length and point along the path
        // before the pen's matrix, where the nib is a circle.
        start: Vec = undefined,
        current: Vec = undefined,
        start_direction: Vec = undefined,
        direction: Vec = undefined,
        state: enum { idle, moved, dot, drawing } = .idle,
        /// Where the contour is in the pattern. Always inked without one.
        dash: Dash = .{},
        start_inked: bool = true,
        /// The last strip, and the corner after it, until we know the next one.
        last: ?Strip = null,
        corner: ?Corner = null,
        /// How far a side may move where strips meet, in halves of the line's width.
        bow_max: f64,
        /// How far from a corner a dash can end and still end at it, as a part
        /// of the corner's coordinates.
        slack: f64,
        /// To leave out what the mask doesn't show.
        cull: if (growing) Cull else void,
        /// Steps along curves, also in the gaps of a dashed line.
        steps: usize = 0,

        const Self = @This();
        const growing = Geometry.grows(Edges);

        fn vertex(_: *const Self, p: Point) !Vec {
            return if (growing) Geometry.checkedFinite(p) else p.checked();
        }

        fn finish(self: *Self) !void {
            defer self.state = .idle;
            try self.settle();
            if (self.state == .dot) {
                // A line without length still shows its caps, along the x axis. Butt caps cancel.
                self.start_direction = .{ 1, 0 };
                self.direction = self.start_direction;
            } else if (self.state != .drawing) return;
            if (self.start_inked) try self.cap(self.start, -self.start_direction);
            if (self.dash.inked) try self.cap(self.current, self.direction);
        }

        fn line(self: *Self, to: Vec) !void {
            if (self.state == .idle) return error.InvalidPath;
            const direction = self.along(to - self.current) orelse return self.nothing();
            try self.head(direction);
            try self.advance(direction, to, true);
        }

        /// Draw to the next point, but leave out the gaps of a dashed line. The
        /// point is a corner, or one of our own along a curve.
        inline fn advance(self: *Self, next: Vec, to: Vec, corner: bool) !void {
            while (self.dash.left != math.inf(f64)) {
                const step = apply(self.inverse, to - self.current);
                const length = lengthOf(step);
                const miss = @abs(length - self.dash.left);
                if (corner and miss <= self.slack * @reduce(.Max, @abs(to))) {
                    self.dash.left = 0;
                    break;
                }
                if (length <= self.dash.left) {
                    self.dash.left -= length;
                    break;
                }
                if (growing) {
                    try self.edges.spend(1);
                    if (!self.edges.exact() and try self.leap(next, to, length)) continue;
                }
                const part = splat(self.dash.left / length);
                const direction = between(self.direction, next, part);
                try self.piece(direction, self.current + (to - self.current) * part);
                try self.cap(self.current, if (self.dash.inked) direction else -direction);
                self.dash.turn(self.pen.dashes);
            }
            try self.piece(next, to);
        }

        /// Move along whole patterns of dashes that the mask doesn't show.
        fn leap(self: *Self, next: Vec, to: Vec, length: f64) !bool {
            const delta = to - self.current;
            const lo, const hi = self.view();
            // The part of the line that lies in view, by both axes.
            var enter: f64 = 0;
            var exit: f64 = 1;
            const before: [2]f64 = lo - self.current;
            const after: [2]f64 = hi - self.current;
            for (before, after, @as([2]f64, delta)) |a, b, d| {
                if (d != 0) {
                    enter = @max(enter, @min(a / d, b / d));
                    exit = @min(exit, @max(a / d, b / d));
                } else if (a > 0 or b < 0) exit = -1;
            }
            const hidden = enter > exit;
            if (hidden) enter = 1;
            if (!(enter * length > self.cull.period)) return false;
            try self.edges.spend(self.pen.dashes.len);
            if (self.dash.inked) try self.butt(self.current, self.direction);
            self.dash.skip(self.pen.dashes, @mod(enter * length, self.cull.period));
            self.current = if (hidden) to else self.current + delta * splat(enter);
            self.direction = between(self.direction, next, splat(enter));
            if (self.dash.inked) try self.butt(self.current, -self.direction);
            return true;
        }

        /// What the path has to touch to leave ink in the mask, but for miters.
        fn view(self: *const Self) [2]Vec {
            const margin = splat(1.5 * self.cull.radius);
            return .{ self.edges.low - margin, self.edges.high + margin };
        }

        fn piece(self: *Self, next: Vec, to: Vec) !void {
            if (self.dash.inked) return self.bend(next, to);
            self.current = to;
            self.direction = next;
        }

        fn nothing(self: *Self) !void {
            switch (self.state) {
                .idle => return error.InvalidPath,
                .moved => self.state = .dot,
                .dot, .drawing => {},
            }
        }

        // Turn to where the next segment points.
        fn head(self: *Self, direction: Vec) !void {
            switch (self.state) {
                .idle => return error.InvalidPath,
                .moved, .dot => self.start_direction = direction,
                .drawing => if (self.dash.inked) {
                    if (self.dash.left == 0) {
                        // The dash ends here, so it doesn't turn the corner.
                        try self.cap(self.current, self.direction);
                        self.dash.turn(self.pen.dashes);
                    } else {
                        // Without a strip in between there is nothing to meet.
                        if (self.corner != null) try self.settle();
                        if (@reduce(.Or, self.direction != direction)) self.corner = .{
                            .p = self.current,
                            .before = self.direction,
                            .after = direction,
                        };
                    }
                },
            }
            self.state = .drawing;
            self.direction = direction;
        }

        fn strip(self: *Self, direction: Vec, to: Vec) !void {
            const n = normal(direction);
            const step = apply(self.inverse, to - self.current);
            try self.lay(n, to, n, step);
            self.current = to;
        }

        /// Add a strip from here, between the ends of two normals.
        fn lay(self: *Self, a: Vec, to: Vec, b: Vec, step: Vec) !void {
            var next: Strip = .{
                .left = .{ self.at(self.current, a), self.at(to, b) },
                .right = .{ self.at(self.current, -a), self.at(to, -b) },
                .step = step,
                // The inner side of a turn is shorter than the path.
                .room = lengthOf(step) - lengthOf(b - a),
            };
            if (self.corner) |corner| if (self.last) |*last| {
                if (try self.meet(last, corner, &next)) self.corner = null;
            };
            try self.settle();
            self.last = next;
        }

        /// Add the last strip and the corner after it.
        fn settle(self: *Self) !void {
            if (self.last) |last| {
                try self.edge(last.left[0], last.left[1]);
                try self.edge(last.right[1], last.right[0]);
            }
            self.last = null;
            const corner = self.corner orelse return;
            self.corner = null;
            try self.wedge(self.pen.join, corner.p, corner.before, corner.after);
        }

        /// Let two strips end where their sides cross, which covers the same as both
        /// with a wedge, in fewer edges. False if a strip is too short for that.
        fn meet(self: *Self, last: *Strip, corner: Corner, next: *Strip) !bool {
            const before = corner.before;
            const after = corner.after;
            const cosine = dot(before, after);
            // Straight back, where rounding can bring the cosine below -1.
            if (cosine <= -1) return false;
            // How far along the other strip the triangles reach that each loses
            // inside, first to where the sides cross and then to the end of its own.
            const crossing = @sqrt(@max(0, 1 - cosine) / (1 + cosine));
            const inset = @max(crossing, @abs(cross(before, after)));
            if (!(inset <= last.room and inset <= next.room)) return false;
            // A strip along a curve does not leave the corner in its direction.
            const bow = @max(
                @abs(cross(last.step, before)) / lengthOf(last.step),
                @abs(cross(next.step, after)) / lengthOf(next.step),
            );
            if (!(inset * bow <= self.bow_max)) return false;
            const limit = self.pen.miter_limit;
            const pointed = switch (self.pen.join) {
                .miter, .miter_clip => (1 + cosine) * limit * limit >= 2,
                .round, .bevel => false,
            };
            const tip = (normal(before) + normal(after)) / splat(1 + cosine);
            const is_right = cross(before, after) <= 0;
            if (pointed or !is_right) {
                last.left[1] = self.at(corner.p, tip);
                next.left[0] = last.left[1];
            }
            if (pointed or is_right) {
                last.right[1] = self.at(corner.p, -tip);
                next.right[0] = last.right[1];
            }
            if (!pointed) try self.outside(self.pen.join, corner.p, before, after);
            next.room -= inset;
            return true;
        }

        fn cubic(self: *Self, a: Vec, b: Vec, end: Vec) !void {
            if (self.state == .idle) return error.InvalidPath;
            const start = self.current;
            if (hookedLine(start, a, b, end)) return self.line(end);
            const first = self.tangent(a - start) orelse self.tangent(b - start) orelse
                self.along(end - start) orelse
                return self.nothing();
            const last = self.tangent(end - b) orelse self.tangent(end - a) orelse
                self.along(end - start) orelse first;
            const count = self.segments(a, b, end);
            if (growing) {
                if (self.dash.left == math.inf(f64) and
                    !self.edges.uniform(count, start, a, b, end))
                {
                    try self.head(first);
                    try self.halve(a, b, end, last, 0);
                    if (self.cull.lifted) try self.butt(self.current, -self.direction);
                    self.cull.lifted = false;
                    return;
                }
                // Count the parts below in 32 bits.
                if (count > 1 << 25) return error.PathCapacity;
            } else if (count > @as(f64, @floatFromInt(self.edges.capacity)))
                return error.PathCapacity;
            try self.head(first);
            try self.walk(a, b, end, last, count);
        }

        /// Only stroke the parts of a curve near the mask.
        fn halve(self: *Self, a: Vec, b: Vec, end: Vec, last: Vec, depth: u8) !void {
            try self.edges.spend(1);
            const start = self.current;
            const lo, const hi = self.view();
            if (@reduce(.Or, (@max(start, a, b, end) < lo) | (@min(start, a, b, end) > hi))) {
                // End the outline here, and begin it again where we return.
                if (!self.cull.lifted) try self.butt(start, self.direction);
                self.cull.lifted = true;
                self.current = end;
                self.direction = last;
                return;
            }
            const count = self.segments(a, b, end);
            if (count <= 64 or depth == Geometry.depth_max) {
                if (self.cull.lifted) try self.butt(start, -self.direction);
                self.cull.lifted = false;
                return self.walk(a, b, end, last, @min(count, 64));
            }
            const halves = Geometry.split(start, a, b, end);
            const middle = self.tangent(halves[2] - halves[1]) orelse
                self.along(halves[2] - start) orelse self.direction;
            try self.halve(halves[0], halves[1], halves[2], middle, depth + 1);
            try self.halve(halves[3], halves[4], end, last, depth + 1);
        }

        /// Whether a curve from here can take long pieces. Dashes are measured along
        /// the pieces, so they need short ones. So does a curve that may turn back,
        /// as a long piece could pass the whole turn, which a wide nib would show.
        fn isGentle(self: *const Self, a: Vec, b: Vec, end: Vec) bool {
            const first = a - self.current;
            const middle = b - a;
            const last = end - b;
            return self.dash.left == math.inf(f64) and dot(first, middle) >= 0 and
                dot(middle, last) >= 0 and dot(first, last) >= 0;
        }

        fn segments(self: *const Self, a: Vec, b: Vec, end: Vec) f64 {
            const limit: f64 = if (self.isGentle(a, b, end)) Geometry.tolerance else arc_tolerance;
            return Geometry.cubicSegments(limit, self.current, a, b, end);
        }

        inline fn walk(self: *Self, a: Vec, b: Vec, end: Vec, last: Vec, count: f64) !void {
            const start = self.current;
            const is_gentle = self.isGentle(a, b, end);
            const first_bend, const last_bend = Geometry.bends(start, a, b, end);
            // Halve a step while the path turns too far in it. A step in a gap adds no
            // edges, so count the steps to bound the work.
            const parts = 64;
            const total = @as(u32, @intFromFloat(count)) * parts;
            var done: u32 = 0;
            while (done < total) {
                var part: u32 = @min(parts, total - done);
                while (true) : (part = @max(1, part / 2)) {
                    const t = @as(f64, @floatFromInt(done + part)) / @as(f64, @floatFromInt(total));
                    const s = splat(t);
                    const u = splat(1 - t);
                    const three = splat(3);
                    var to = u * u * (u * start + three * s * a) +
                        s * s * (three * u * b + s * end);
                    const speed = u * u * (a - start) + (u + u) * s * (b - a) + s * s * (end - b);
                    var next = self.along(speed) orelse self.along(to - self.current) orelse
                        self.direction;
                    if (done + part == total) {
                        to = end;
                        next = last;
                    }
                    if (part > 1 and dot(self.direction, next) < self.turn_min) continue;
                    // The ends of a step can agree while the path swings away and back.
                    if (part > 1 and !is_gentle) {
                        const middle = (@as(f64, @floatFromInt(done)) +
                            @as(f64, @floatFromInt(part)) / 2) /
                            @as(f64, @floatFromInt(total));
                        const ms = splat(middle);
                        const mu = splat(1 - middle);
                        const velocity = mu * mu * (a - start) +
                            (mu + mu) * ms * (b - a) + ms * ms * (end - b);
                        if (self.along(velocity)) |halfway| {
                            const stray = halfway - (self.direction + next) * splat(0.5);
                            // 1/32 pixel at the tip of the nib.
                            if (lengthOf(stray) > 4 * self.bow_max) continue;
                        }
                    }
                    // Give back the area that long pieces lose.
                    if (done + part != total and is_gentle) {
                        const step = @as(f64, @floatFromInt(part)) / @as(f64, @floatFromInt(total));
                        const back = (u * first_bend + s * last_bend) * splat(step * step / 2);
                        // Only sideways, as the end can be closer than this along the path.
                        const across = normal(speed);
                        const square = dot(across, across);
                        if (square != 0) to -= across * splat(dot(back, across) / square);
                    }
                    if (growing) {
                        try self.edges.spend(1);
                    } else {
                        if (self.steps == self.edges.capacity) return error.PathCapacity;
                        self.steps += 1;
                    }
                    try self.advance(next, to, done + part == total);
                    break;
                }
                done += part;
            }
        }

        // Sweep the nib from here to the next point while it turns a little.
        fn bend(self: *Self, next: Vec, to: Vec) !void {
            const from = self.current;
            const before = self.direction;
            const step = apply(self.inverse, to - from);
            if (dot(before, next) < self.turn_min or dot(step, before) <= 0 or
                dot(step, next) <= 0)
            {
                // A cusp or a turn tighter than we can follow. Treat it as a round join.
                const direction = self.along(to - from) orelse before;
                try self.join(.round, from, before, direction);
                try self.mirrored(from, before, direction);
                try self.strip(direction, to);
                try self.join(.round, to, direction, next);
                try self.mirrored(to, direction, next);
                self.direction = next;
                return;
            }
            const a = normal(before);
            const b = normal(next);
            if (cross(a, step + b) <= 0 and cross(b, step + a) <= 0) {
                try self.lay(a, to, b, step);
            } else {
                try self.settle();
                try self.side(from, a, to, b, step);
                try self.side(to, -b, from, -a, -step);
            }
            self.current = to;
            self.direction = next;
        }

        // One side of a strip, from p + a to q + b.
        fn side(self: *Self, p: Vec, a: Vec, q: Vec, b: Vec, step: Vec) !void {
            const first = self.at(p, a);
            const last = self.at(q, b);
            if (cross(a, step + b) <= 0) return self.edge(first, last);
            // The path turns tighter than the nib is wide, so its end moves back across
            // where it was. Walk around p, last, first and q to wind the same way.
            try self.edge(first, p);
            try self.edge(p, last);
            try self.edge(last, first);
            try self.edge(first, q);
            try self.edge(q, last);
        }

        fn join(self: *Self, kind: Join, p: Vec, before: Vec, after: Vec) !void {
            try self.settle();
            try self.wedge(kind, p, before, after);
        }

        // Inside a curve the other half of the nib sweeps the turn as well.
        fn mirrored(self: *Self, p: Vec, before: Vec, after: Vec) !void {
            if (@reduce(.And, before == after)) return;
            const a, const b = outer(before, after);
            try self.edge(p, self.at(p, -a));
            try self.arc(p, -a, -b, math.acos(math.clamp(dot(before, after), -1, 1)));
            try self.edge(self.at(p, -b), p);
        }

        fn wedge(self: *Self, kind: Join, p: Vec, before: Vec, after: Vec) !void {
            if (@reduce(.And, before == after)) return;
            const a, const b = outer(before, after);
            try self.edge(self.at(p, -b), p);
            try self.edge(p, self.at(p, -a));
            try self.outside(kind, p, before, after);
        }

        fn outside(self: *Self, kind: Join, p: Vec, before: Vec, after: Vec) !void {
            const a, const b = outer(before, after);
            const cosine = dot(before, after);
            const limit = self.pen.miter_limit;
            switch (kind) {
                .round => return self.arc(p, a, b, math.acos(math.clamp(cosine, -1, 1))),
                // The ratio of the miter's length to the width is 1 / cos(θ / 2).
                .miter, .miter_clip => if ((1 + cosine) * limit * limit >= 2) {
                    const tip = self.at(p, (a + b) / splat(1 + cosine));
                    try self.edge(self.at(p, a), tip);
                    return self.edge(tip, self.at(p, b));
                } else if (kind == .miter_clip) {
                    // Follow both sides until they are the limit away along the bisector.
                    const half = @sqrt(@max(0, 1 + cosine) / 2);
                    const length = splat((limit - half) / @sqrt((1 - cosine) / 2));
                    const first = self.at(p, a - normal(a) * length);
                    const last = self.at(p, b + normal(b) * length);
                    try self.edge(self.at(p, a), first);
                    try self.edge(first, last);
                    return self.edge(last, self.at(p, b));
                },
                .bevel => {},
            }
            try self.edge(self.at(p, a), self.at(p, b));
        }

        fn cap(self: *Self, p: Vec, outward: Vec) !void {
            const n = normal(outward);
            switch (self.pen.cap) {
                .butt => try self.butt(p, outward),
                .round => try self.arc(p, n, -n, math.pi),
                .square => {
                    try self.edge(self.at(p, n), self.at(p, n + outward));
                    try self.edge(self.at(p, n + outward), self.at(p, outward - n));
                    try self.edge(self.at(p, outward - n), self.at(p, -n));
                },
            }
        }

        fn butt(self: *Self, p: Vec, outward: Vec) !void {
            // The next strip can begin elsewhere.
            try self.settle();
            const n = normal(outward);
            try self.edge(self.at(p, n), self.at(p, -n));
        }

        // Clockwise by angle from p + a to p + b.
        fn arc(self: *Self, p: Vec, a: Vec, b: Vec, angle: f64) !void {
            const count = @max(1, @ceil(angle / math.acos(self.turn_min)));
            if (growing) {
                if (!self.edges.exact() or count > math.maxInt(u16)) {
                    // A larger nib is less precise than this many steps anyway.
                    const steps = @min(count, 1 << 32);
                    const sector: Arc = .{ .p = p, .a = a, .angle = angle, .count = steps };
                    const last: u64 = @intFromFloat(steps);
                    return self.sweep(sector, 0, last, self.at(p, a), self.at(p, b));
                }
                try self.edges.spend(@intFromFloat(count));
            }
            var previous = self.at(p, a);
            var i: f64 = 1;
            while (i < count) : (i += 1) {
                const theta = angle * i / count;
                const next = self.at(p, a * splat(@cos(theta)) - normal(a) * splat(@sin(theta)));
                try self.edge(previous, next);
                previous = next;
            }
            try self.edge(previous, self.at(p, b));
        }

        const Arc = struct { p: Vec, a: Vec, angle: f64, count: f64 };

        /// Only add the steps of an arc near the mask, and chords elsewhere.
        fn sweep(self: *Self, sector: Arc, i: u64, j: u64, from: Vec, to: Vec) !void {
            try self.edges.spend(1);
            if (j - i <= 1) return self.edge(from, to);
            // The nib stretches the gap between a circle and its chord by its radius at most.
            const theta = sector.angle * @as(f64, @floatFromInt(j - i)) / sector.count;
            const gap = splat(self.cull.radius * (1 - @cos(theta / 2)));
            if (@reduce(.Or, (@max(from, to) + gap < self.edges.low) |
                (@min(from, to) - gap > self.edges.high))) return self.edge(from, to);
            const k = i + (j - i) / 2;
            const middle = sector.angle * @as(f64, @floatFromInt(k)) / sector.count;
            const next = self.at(
                sector.p,
                sector.a * splat(@cos(middle)) - normal(sector.a) * splat(@sin(middle)),
            );
            try self.sweep(sector, i, k, from, next);
            try self.sweep(sector, k, j, next, to);
        }

        // The same point and offset always give the same bits, so pieces share corners.
        fn at(self: *const Self, p: Vec, offset: Vec) Vec {
            return p + apply(self.pen.matrix, offset);
        }

        fn edge(self: *Self, from: Vec, to: Vec) !void {
            if (growing) return self.edges.append(from, to);
            const limit: Vec = @splat(Geometry.coordinate_max);
            if (!@reduce(.And, @abs(to) <= limit)) return error.InvalidPath;
            self.edges.appendBounded(Geometry.line(from, to)) catch return error.PathCapacity;
        }

        // The direction of a curve by one of its handles. Files round coordinates, so
        // a handle too short to see points anywhere, and a join would show it.
        fn tangent(self: *const Self, handle: Vec) ?Vec {
            return if (@reduce(.Max, @abs(handle)) < 1.0 / 256.0) null else self.along(handle);
        }

        fn along(self: *const Self, delta: Vec) ?Vec {
            const v = apply(self.inverse, delta);
            const length = lengthOf(v);
            return if (math.isNormal(length)) v / splat(length) else null;
        }
    };
}

// The normals between which a corner is open. The nib's left side is outside in a
// right turn. Walk around the outside clockwise in either case, back along the right side.
fn outer(before: Vec, after: Vec) [2]Vec {
    const right = cross(before, after) <= 0;
    return if (right) .{ normal(before), normal(after) } else .{ -normal(after), -normal(before) };
}

// Whether a curve looks like a line but turns away at an end, by a control point
// that lies beside the end. The turn is too small to see, but a cap or a join
// would show it.
fn hookedLine(start: Vec, a: Vec, b: Vec, end: Vec) bool {
    const chord = end - start;
    const length = dot(chord, chord);
    if (length == 0) return false;
    var hooked = false;
    for ([_]Vec{ a - start, b - start }) |c| {
        const t = math.clamp(dot(c, chord) / length, 0, 1);
        const off = c - chord * splat(t);
        const far = dot(off, off);
        if (far > @min(1e-5 * length, 1.0 / 16.0)) return false;
        // Seen from the nearer end, how far along the line and how far beside it.
        const near = @min(t, 1 - t);
        if (far > @max(near * near * length / 64, 1.0 / 65536.0)) hooked = true;
    }
    return hooked;
}

// Turn from one direction toward another.
fn between(before: Vec, next: Vec, part: Vec) Vec {
    const turned = before + (next - before) * part;
    return turned / splat(lengthOf(turned));
}

fn apply(m: [4]f64, v: Vec) Vec {
    return .{ m[0] * v[0] + m[2] * v[1], m[1] * v[0] + m[3] * v[1] };
}

fn determinant(m: [4]f64) f64 {
    return m[0] * m[3] - m[1] * m[2];
}

fn normal(v: Vec) Vec {
    return .{ -v[1], v[0] };
}

fn cross(a: Vec, b: Vec) f64 {
    return a[0] * b[1] - a[1] * b[0];
}
