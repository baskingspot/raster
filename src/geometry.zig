//! Path geometry shared by the rasterizer and the stroker.

const std = @import("std");
const math = std.math;

pub const Vec = @Vector(2, f64);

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

pub const coordinate_max = 1 << 20;
pub const depth_max = 128;
pub const tolerance = 1.0 / 48.0;

pub const Edge = EdgeOf(u16);
pub fn EdgeOf(comptime Index: type) type {
    return struct {
        const Self = @This();

        low: [2]f64,
        high: [2]f64,
        delta: i32,
        next: Index,
        // Glyph continuation, overwritten with end strip when sampled.
        end: Index,

        pub fn init(a: Vec, b: Vec) Self {
            return if (a[1] < b[1])
                .{ .low = a, .high = b, .delta = 1, .next = undefined, .end = math.maxInt(Index) }
            else
                .{ .low = b, .high = a, .delta = -1, .next = undefined, .end = math.maxInt(Index) };
        }
    };
}
pub const Edges = std.ArrayList(Edge);

/// Whether a pointer is to a type with a `gpa` field.
pub fn grows(comptime Pointer: type) bool {
    return switch (@typeInfo(Pointer)) {
        .pointer => |pointer| @hasField(pointer.child, "gpa"),
        else => false,
    };
}

/// A point at any finite coordinate, or `error.InvalidPath`.
pub fn checkedFinite(p: Point) !Vec {
    if (!(math.isFinite(p.x) and math.isFinite(p.y))) return error.InvalidPath;
    return .{ p.x, p.y };
}

/// Halve a cubic: the controls of the first half, the middle, and those of the second.
pub fn split(start: Vec, a: Vec, b: Vec, end: Vec) [5]Vec {
    const half: Vec = @splat(0.5);
    const first = (start + a) * half;
    const top = (a + b) * half;
    const last = (b + end) * half;
    const left = (first + top) * half;
    const right = (top + last) * half;
    return .{ first, left, (left + right) * half, right, last };
}

pub fn line(a: Vec, b: Vec) Edge {
    return lineOf(Edge, a, b);
}

pub fn lineOf(comptime T: type, a: Vec, b: Vec) T {
    return T.init(a, b);
}

/// Equal steps of the parameter that keep the chords within the limit, in pixels.
pub fn cubicSegments(limit: f64, start: Vec, a: Vec, b: Vec, end: Vec) f64 {
    // Linear interpolation error per axis is at most max |B''| / (8 n²).
    // B'' is linear, so its endpoints suffice.
    const first, const last = bends(start, a, b, end);
    const bend = @max(@abs(first), @abs(last));
    return @max(1, @ceil(@sqrt(6 * @reduce(.Max, bend) / (8 * limit))));
}

/// A sixth of the second derivative of a cubic at its ends. It is linear between them.
/// Moving an inner vertex back by it, times half the square of the step, returns
/// the area that the chords lose, which is two thirds of the gap.
pub fn bends(start: Vec, a: Vec, b: Vec, end: Vec) [2]Vec {
    return .{ (start + b) - (a + a), (a + end) - (b + b) };
}

pub fn lengthOf(v: Vec) f64 {
    const square = dot(v, v);
    // hypot also takes lengths whose square is no number, but much longer.
    const is_safe = square > 1e-280 and square < 1e280;
    return if (is_safe) @sqrt(square) else math.hypot(v[0], v[1]);
}

pub fn dot(a: Vec, b: Vec) f64 {
    return @reduce(.Add, a * b);
}

pub fn splat(value: f64) Vec {
    return @splat(value);
}
