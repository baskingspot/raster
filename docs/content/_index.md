+++
title = "raster"
+++

A path rasterizer in Zig: fills and strokes to 8-bit coverage masks, with no C.

raster paints the glyphs, icons, and canvas paths of [Framezero](https://tangled.org/rockorager.dev/framezero). Paths hold lines, quadratic and cubic curves. Fills are nonzero or even-odd. Strokes take caps, joins, a miter limit that bevels or clips, and dashes.

`fill` and `stroke` take their storage from the caller and allocate only when it is a `GrowingScratch`. An error leaves the mask as it was.

- [Fills](#fills): `fill` paints a closed path into a `Mask` under the `nonzero` or `even_odd` rule, with 32 sample strips per row and exact horizontal coverage within each.
- [Strokes](#strokes): `stroke` paints an outline from a `Pen` with caps, joins, a miter limit that bevels or clips, and dashes.
- [Storage](#storage): `Scratch` holds 512 commands, 2,048 edges, and masks up to 256 x 256; `Workspace` changes the limits, and `GrowingScratch` grows with an allocator under `GrowingScratch.Limits`.
- [Row streaming](#row-streaming): `fillRows` and `strokeRows` give the same coverage one row at a time, skipping empty rows, with a `GrowingScratch` and no mask.
- [Glyphs](#glyphs): `Glyph` integrates the exact area of a nonzero outline, falling back to 32-strip sampling when the sweep hits a limit; `GlyphScratch` is storage that grows with an allocator.
- [Limits](#limits): the commands, clipping, and storage bounds that raster enforces.

The [API reference](api/) documents every public symbol.

# Getting started

## Install

Add the package to `build.zig.zon`:

```sh
zig fetch --save https://baskingspot.dev/raster/v0.1.0.tar.gz
```

Then wire the module in `build.zig`:

```zig
const raster = b.dependency("raster", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("raster", raster.module("raster"));
```

raster builds with Zig 0.17.1 or later in the 0.17 series.

## Import it

```zig
const raster = @import("raster");
```

raster imports only `std` and has no dependencies.

## Read the examples

`docs/examples/` is a separate consumer of the package. It has its own `build.zig.zon` with a path dependency on this repository, and `just doc-examples` compiles and runs every example in this guide.

# Fills

A fill turns a closed path into A8 coverage over a rectangular mask.

## Draw a path

`Command` is a tagged union with `move`, `line`, `quad`, `cubic`, and `close`. `Point` holds `x` and `y` as `f32` in device pixels, with y increasing downward. `quad` takes `control` and `to`; `cubic` takes `control1`, `control2`, and `to`.

A fill treats every contour as closed. Each contour starts with `move` and ends with `close`. Paths without a final `close` return `error.InvalidPath`. So does a `move` inside an open contour, or any command before the first `move`.

A `Scratch` or `Workspace` rejects points outside `±raster.coordinate_max` (1,048,576 pixels) with `error.InvalidPath`. A `GrowingScratch` accepts any finite coordinate and rejects NaN and infinity with `error.InvalidPath`.

## Fill a mask

`fill(scratch, commands, rule, mask)` paints A8 coverage into `mask`. `Mask` has `pixels`, `width`, `height`, `stride`, and optional `left` and `top` offsets. Row `r` starts at `pixels[r * stride ..][0..width]`. Pixels past `width` up to `stride` are padding and stay untouched. The mask bounds are the clip, and pixel `(0, 0)` starts at `(left, top)`.

`Rule` is `.nonzero` or `.even_odd`. `.nonzero` keeps any winding number other than zero, and `.even_odd` keeps odd winding. For `.nonzero`, an inner contour with the same direction reinforces the fill, and one with the opposite direction cuts a hole. For `.even_odd`, either inner contour cuts a hole.

```zig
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
try std.testing.expectEqual(@as(u8, 255), pixels[3]);
try raster.fill(&scratch, &path, .even_odd, mask);
try std.testing.expectEqual(@as(u8, 0), pixels[3]);
```

An empty command list clears the mask. A failed call leaves the mask as it was. A bounded scratch rejects paths over its command or edge capacity with `error.PathCapacity` before writing pixels.

```zig
var scratch: raster.Scratch = undefined;
var pixels: [1]u8 = .{42};
const mask: raster.Mask = .{ .pixels = &pixels, .width = 1, .height = 1, .stride = 1 };
const start: raster.Command = .{ .move = .{ .x = 0, .y = 0 } };
try std.testing.expectError(
    error.InvalidPath,
    raster.fill(&scratch, &.{start}, .nonzero, mask),
);
try std.testing.expectEqual(@as(u8, 42), pixels[0]);
```

## Coverage

Masks use 8-bit alpha from `0` to `255`. `fill` and `stroke` sample 32 strips per row and compute exact horizontal coverage within each strip. A crossing includes its lower y value and excludes its higher y value, so detail thinner than a strip between samples can disappear. Coverage rounds to the nearest A8 value.

Curves flatten into equal parameter steps whose chords stay within `1/48` pixel per axis. Fill and stroke move the inner vertices outward to give back the area the chords lose. A `quad` becomes a `cubic` before flattening.

# Strokes

`stroke(scratch, commands, pen, mask)` paints the outline of a path. A contour without `close` is open and gets caps at both ends. A contour with `close` joins its last segment to its first. Otherwise `stroke` behaves as a `.nonzero` fill.

```zig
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
try std.testing.expectEqual(@as(u8, 255), pixels[8 * 16 + 8]);
try std.testing.expectEqual(@as(u8, 0), pixels[2 * 16 + 8]);
```

## Choose a pen

`Pen` has these fields:

- `matrix: [4]f64` maps the unit circle to the nib, half the line width in each direction: `x' = m[0] x + m[2] y` and `y' = m[1] x + m[3] y`. A matrix of `. { r, 0, 0, r }` gives a line of width `2r`. Other matrices shear, rotate, or stretch the nib.
- `cap: Cap = .butt` is `.butt`, `.round`, or `.square`.
- `join: Join = .miter` is `.miter`, `.miter_clip`, `.round`, or `.bevel`.
- `miter_limit: f64 = 4` must be at least 1, or `stroke` returns `error.InvalidPath`.
- `dashes: []const f64 = &.{}` holds dash and gap lengths in turn, in halves of the line width. An empty list or all zeros paints a solid line.
- `dash_offset: f64 = 0` is how far into the pattern each contour starts.

`Pen.reach()` returns how far ink can lie from the hull of the path, in pixels. A nib with no area paints nothing and clears the mask.

## Caps and joins

`Cap.butt` ends at the path point, `Cap.round` adds a semicircle, and `Cap.square` extends the nib forward before cutting. `Join.miter` draws a miter until it would pass `miter_limit`, then bevels. `Join.miter_clip` cuts the miter off at the limit instead. `Join.bevel` always bevels, and `Join.round` rounds the outside of the turn.

A corner rounded by less than 1/256 pixel draws as sharp. A curve that looks like a line but ends in a hook too small to see is stroked as a line, so its cap and join do not turn.

## Dashes

Lengths and `dash_offset` are measured before the pen matrix, in halves of the line width. An odd number of lengths repeats with dashes and gaps exchanged. Every contour starts the pattern again at `dash_offset`.

A dash that ends at a corner gets a cap there and no join. A dash that reaches the end of a closed contour joins the first dash. Negative or nonfinite lengths, and a nonfinite `dash_offset`, return `error.InvalidPath`. Dashed strokes flatten curves at `1/128` pixel because dashes are measured along the pieces.

```zig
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
try std.testing.expectEqual(@as(u8, 255), pixels[0]);
try std.testing.expectEqual(@as(u8, 0), pixels[1]);
try std.testing.expectEqual(@as(u8, 255), pixels[2]);
```

# Storage

Every draw call borrows its storage from the caller. Reuse one scratch across calls.

## Bounded storage

`Scratch` is fixed storage for up to 512 commands, 2,048 flattened edges, and masks up to 256 x 256 (`commands_max`, `edges_max`, and `side_max`). Pass `&scratch` to `fill` or `stroke`. Start a `Scratch` as `undefined`, and keep it disjoint from the command slice and the mask pixels. Contents are replaced on every call.

`Workspace(command_limit, edge_limit, side)` builds a type with other limits. `side` is at most 2,047 and `edge_limit` is at most 65,535. Each edge takes 64 bytes. A path over the command limit or the flattened edge limit returns `error.PathCapacity`. A mask past the side limit, with a stride below its width, or with a short pixel slice returns `error.InvalidMask`.

## Growing storage

`GrowingScratch` takes paths and masks without fixed capacity. Create it with `GrowingScratch.init(gpa, limits)`, free it with `deinit()`, and pass `&scratch` to `fill` or `stroke`. It paints the same bytes as a `Workspace` that holds the path. Above 65,535 edges it leaves out what does not reach the mask, so what lies outside the mask costs little. It accepts finite coordinates only; curves past 2^40 lose precision, and dashed curves past about 10^10 return `error.PathCapacity`.

`GrowingScratch.Limits` bounds each call:

- `edges` defaults to `1 << 20` and counts flattened edges that reach a row of the mask. The check runs after flattening, so one curve can allocate up to 12,288 pieces first. Each counted edge takes up to 160 bytes, beside 132 bytes per mask row and 16 per column.
- `work` defaults to `1 << 24` and bounds time. Every piece of a curve or round join, every dash, and every row that an edge crosses counts as one.

A call that needs more returns `error.PathCapacity` and paints nothing. Change `limits` between calls. `edge_count` and `travel` report the edges and rows crossed by the last path.

```zig
var scratch: raster.GrowingScratch = .init(std.testing.allocator, .{});
defer scratch.deinit();
var pixels: [8 * 8]u8 = undefined;
try raster.fill(&scratch, &.{
    .{ .move = .{ .x = -1e9, .y = -1e9 } },
    .{ .line = .{ .x = 1e9, .y = -1e9 } },
    .{ .line = .{ .x = 1e9, .y = 1e9 } },
    .{ .line = .{ .x = -1e9, .y = 1e9 } },
    .close,
}, .nonzero, .{ .pixels = &pixels, .width = 8, .height = 8, .stride = 8 });
try std.testing.expectEqual(@as(u8, 255), pixels[0]);
```

```zig
var scratch: raster.GrowingScratch = .init(std.testing.allocator, .{
    .edges = 1,
});
defer scratch.deinit();
var pixels: [8 * 8]u8 = @splat(7);
const mask: raster.Mask = .{ .pixels = &pixels, .width = 8, .height = 8, .stride = 8 };
try std.testing.expectError(error.PathCapacity, raster.fill(&scratch, &.{
    .{ .move = .{ .x = 0, .y = 0 } },
    .{ .line = .{ .x = 8, .y = 0 } },
    .{ .line = .{ .x = 8, .y = 8 } },
    .{ .line = .{ .x = 0, .y = 8 } },
    .close,
}, .nonzero, mask));
try std.testing.expectEqual(@as([8 * 8]u8, @splat(7)), pixels);
```

# Row streaming

`fillRows` and `strokeRows` give the same coverage as `fill` and `stroke` one row at a time. A caller blends rows without storing or searching a complete mask. Both take a `*GrowingScratch` and a `Box`.

## Define the box

`Box` has `width`, `height`, `left = 0`, and `top = 0`. It is the clip and the coordinate origin, like a `Mask` without pixels. A width or height above `GrowingScratch.side_max` returns `error.InvalidMask`. `fillRows` takes a `Rule`, and `strokeRows` takes a `Pen`.

## Read rows

Both return `Rows` after every check and allocation has passed, so all errors come before the first row. Call `rows.next()` to get a `?Row` or null at the end. Each `Row` has `x`, `y`, and `levels`. `x` is the first column in the row and `y` is the row index, both from the top left of the box. `levels` holds the covered pixels from `x`; pixels beside the span are zero and omitted. The caller may change `levels`, and it is valid until the next row. Rows without coverage are skipped.

```zig
var scratch: raster.GrowingScratch = .init(std.testing.allocator, .{});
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
    try std.testing.expectEqual(@as(usize, 2), row.x);
    try std.testing.expectEqual(@as(usize, 4), row.levels.len);
    try std.testing.expectEqual(@as(u8, 255), row.levels[0]);
}
try std.testing.expectEqual(@as(usize, 4), count);
```

# Glyphs

`Glyph` rasterizes a complete glyph outline. It integrates the exact area of a nonzero fill between vertices and crossings, and falls back to sampling only when the sweep hits a limit. It is for text: the mask holds the glyph's complete control box, and clipping is `fill`'s job.

## Stream contours

`Glyph.init(scratch, left, top)` streams closed contours into a `Scratch` or `GlyphScratch` for a glyph whose control box starts at `(left, top)`. Call `appendBounded` with the same `Command` values. Every contour starts with `move` and ends with `close`, and every point must lie within `GlyphScratch.side_max` (2,047) pixels of `(left, top)` on both axes. Open contours and points outside that box return `error.InvalidPath`; too many flattened edges return `error.PathCapacity`. Keep the scratch exclusive until `finish`.

`GlyphScratch` is storage for glyphs that grows with an allocator. Create it with `GlyphScratch.init()`, call `reserve(gpa, edge_count, width, height)` before `Glyph.init`, and `deinit(gpa)` when finished. It holds up to `GlyphScratch.edges_max` (65,535) edges and masks up to `GlyphScratch.side_max` (2,047) per side. `reserve` returns `error.PathCapacity` above the edge limit and `error.InvalidMask` above a side limit. Contents do not survive a resize, so start the glyph again after `reserve` grows the storage.

## Finish the mask

`Glyph.finish(scratch, pixels, width, height)` takes tightly packed A8 rows, with `pixels.len == width * height`, and no `Mask`. It returns `true` when the bounded sweep completes, and `false` when the sweep hits a limit and restarts from row zero with 32-strip sampling. The sweep allows 32 active edges, 256 starts per row, and 65,536 edge visits.

`finish` returns `error.InvalidMask` when the mask exceeds the reserved width or height, when `pixels.len` does not equal `width * height`, or when a point lies outside `(width, height)`. It returns `error.InvalidPath` when a contour is open or when `finish` runs twice. `finish` returns `error.OutlineTooComplex` when the edge count plus the total x and y extent of its edges exceeds 1,048,576, before writing any pixel.

```zig
const gpa = std.testing.allocator;
var scratch: raster.GlyphScratch = .init();
defer scratch.deinit(gpa);
try scratch.reserve(gpa, 64, 8, 8);
var glyph: raster.Glyph = .init(&scratch, 0, 0);
try glyph.appendBounded(.{ .move = .{ .x = 1, .y = 1 } });
try glyph.appendBounded(.{ .line = .{ .x = 7, .y = 1 } });
try glyph.appendBounded(.{ .line = .{ .x = 7, .y = 7 } });
try glyph.appendBounded(.{ .line = .{ .x = 1, .y = 7 } });
try glyph.appendBounded(.close);
var pixels: [8 * 8]u8 = undefined;
const exact = try glyph.finish(&scratch, &pixels, 8, 8);
try std.testing.expect(exact);
try std.testing.expectEqual(@as(u8, 255), pixels[4 * 8 + 4]);
try std.testing.expectEqual(@as(u8, 0), pixels[0]);
```

# Limits

raster enforces these bounds and leaves out these operations. Each limit returns an error or has no symbol.

- Glyph clipping: `Glyph` takes the complete control box, and rejects points outside it or a smaller mask with `error.InvalidPath` and `error.InvalidMask`. Use `fill` for clipped paths.
- Fixed bounded storage: `Scratch` returns `error.PathCapacity` for more than 512 commands or 2,048 flattened edges, and `error.InvalidMask` for masks past 256 x 256. `Workspace` sets other fixed limits.
- Unbounded `GrowingScratch` calls: a call that needs more than `limits.edges` covered edges or `limits.work` work returns `error.PathCapacity` before painting. The edge check runs after flattening, so one curve can allocate up to 12,288 pieces first.
- Distant curves: `GrowingScratch` accepts finite coordinates, but curves past 2^40 lose precision and dashed curves past about 10^10 return `error.PathCapacity`.
- Complex glyph outlines: `Glyph.finish` returns `error.OutlineTooComplex` when the edge count plus x and y extent exceeds 1,048,576.
- Unbounded `GlyphScratch`: it holds up to `GlyphScratch.edges_max` (65,535) edges and masks up to `GlyphScratch.side_max` (2,047) per side; `reserve` returns `error.PathCapacity` and `error.InvalidMask` past those limits.
- Arc or conic commands: `Command` holds `move`, `line`, `quad`, `cubic`, and `close`.
- Dash validation: every length must be nonnegative and finite, and `dash_offset` must be finite. Otherwise `stroke` returns `error.InvalidPath`.
- Error guarantee: `fill`, `stroke`, and the row functions return errors before writing pixels, so a failed call leaves the mask unchanged.
