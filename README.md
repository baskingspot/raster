# raster

A path rasterizer in Zig: fills and strokes to 8-bit coverage masks, with no C.

It paints the glyphs, icons and canvas paths of [Framezero](https://tangled.org/rockorager.dev/framezero). Paths hold lines, quadratic and cubic curves. Fills are nonzero or even-odd. Strokes have caps, joins, a miter limit that bevels or clips, and dashes. `fill` and `stroke` take their storage from the caller and allocate only if it is a `GrowingScratch`, and an error leaves the mask as it was.

```zig
const raster = @import("raster");

var scratch: raster.Scratch = undefined;
var pixels: [16 * 16]u8 = undefined;
try raster.fill(&scratch, &.{
    .{ .move = .{ .x = 2, .y = 2 } },
    .{ .line = .{ .x = 14, .y = 2 } },
    .{ .line = .{ .x = 8, .y = 14 } },
    .close,
}, .nonzero, .{ .pixels = &pixels, .width = 16, .height = 16, .stride = 16 });
```

This project is incubating. It is unstable and its API will change, so pin a commit.

## What is in it

- `fill` and `stroke` paint a path into a `Mask`, with 32 sample strips per row and exact horizontal coverage within each.
- `Scratch` holds 512 commands, 2,048 edges and masks up to 256 × 256. `Workspace` makes one with other limits. A path that needs more gets `error.PathCapacity`.
- `GrowingScratch` lifts the limits: it grows with an allocator you pass, and takes any number of commands, edges and dashes, coordinates at any distance and masks thousands of pixels wide. It paints the same pixels as a `Workspace` that holds the path. `GrowingScratch.Limits` bounds the memory and the time of each call, and a path that needs more gets `error.PathCapacity`.
- `fillRows` and `strokeRows` give the same coverage one row at a time, without the rows and the sides that a path leaves empty. They need no mask, but a `GrowingScratch`.
- `Glyph` integrates the exact area of a nonzero outline instead of sampling it. `GlyphScratch` is storage that grows with an allocator you pass.

## Install

```sh
zig fetch --save git+https://github.com/baskingspot/raster
```

```zig
const raster = b.dependency("raster", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("raster", raster.module("raster"));
```

raster builds with Zig 0.17.

## Work on it

Direnv loads the dev shell, and `just ci` runs what CI runs.

`just oracle` checks every pixel of generated polygons against rational arithmetic in Python.

## License

MIT. See `LICENSE`.
