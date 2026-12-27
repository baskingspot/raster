//! Turns paths into the edges of their stroked outline, for a nonzero fill.
//! The outline is a sum of pieces with the same winding: a strip along each
//! line or short piece of a curve, a wedge at each join and a cap at each end.
//! Sides that two pieces share cancel, so we never add them. Pieces overlap at
//! the inside of a join, where the outline runs through the vertex itself.
//! Joining the offset lines there instead would leave holes in tight turns.

const std = @import("std");
const math = std.math;
const testing = std.testing;

const raster = @import("root.zig");
const Command = raster.Command;
const Point = raster.Point;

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
    // A nib without area leaves no ink. Rounding can leave a trace of area, but
    // then a segment may have no direction before the matrix, and its strip
    // would be missing from the outline.
    if (!(@abs(area) > 1e-12 * radius * radius)) return;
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
        .cull = if (comptime raster.grows(@TypeOf(edges)))
            .{ .period = period, .radius = radius },
    };
    for (commands) |command| switch (command) {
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
    };
    try self.finish();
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

/// A stroke in progress. Edges is a pointer to raster.Edges or a GrowingScratch.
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
        const growing = raster.grows(Edges);

        fn vertex(_: *const Self, p: Point) !Vec {
            return if (growing) raster.GrowingScratch.vertex(p) else p.checked();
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
            if (count <= 64 or depth == raster.depth_max) {
                if (self.cull.lifted) try self.butt(start, -self.direction);
                self.cull.lifted = false;
                return self.walk(a, b, end, last, @min(count, 64));
            }
            const halves = raster.split(start, a, b, end);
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
            const limit: f64 = if (self.isGentle(a, b, end)) raster.tolerance else arc_tolerance;
            return raster.cubicSegments(limit, self.current, a, b, end);
        }

        inline fn walk(self: *Self, a: Vec, b: Vec, end: Vec, last: Vec, count: f64) !void {
            const start = self.current;
            const is_gentle = self.isGentle(a, b, end);
            const first_bend, const last_bend = raster.bends(start, a, b, end);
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
                try self.strip(direction, to);
                try self.join(.round, to, direction, next);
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
                if (!self.edges.exact() or count > raster.GrowingScratch.exact_max) {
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
            const limit: Vec = @splat(raster.coordinate_max);
            if (!@reduce(.And, @abs(to) <= limit)) return error.InvalidPath;
            self.edges.appendBounded(raster.line(from, to)) catch return error.PathCapacity;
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

fn lengthOf(v: Vec) f64 {
    const square = dot(v, v);
    // hypot also takes lengths whose square is no number, but much longer.
    const is_safe = square > 1e-280 and square < 1e280;
    return if (is_safe) @sqrt(square) else math.hypot(v[0], v[1]);
}

fn dot(a: Vec, b: Vec) f64 {
    return @reduce(.Add, a * b);
}

fn splat(value: f64) Vec {
    return @splat(value);
}

fn point(x: f32, y: f32) Point {
    return .{ .x = x, .y = y };
}

fn expectPixel(want: u8, pixels: *const [64]u8, x: usize, y: usize) !void {
    const found = pixels[y * 8 + x];
    if (@max(want, found) - @min(want, found) <= 2) return;
    std.debug.print("expected {d} at ({d}, {d}), found {d}\n", .{ want, x, y, found });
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
        errdefer std.debug.print("{any} from {d}\n", .{ case[0], case[1] });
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
    for ([_]raster.Join{ .miter, .bevel }) |join| {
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
    errdefer std.debug.print("seed {d}\n", .{testing.random_seed});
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
