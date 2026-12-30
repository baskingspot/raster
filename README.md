<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/static/logo-dark.svg">
    <img src="docs/static/logo.svg" alt="raster" height="48">
  </picture>
</h1>

A path rasterizer in Zig: fills and strokes to 8-bit coverage masks, with no C.

raster paints the glyphs, icons, and canvas paths of [Framezero](https://tangled.org/rockorager.dev/framezero). Paths hold lines, quadratic and cubic curves. Fills are nonzero or even-odd. Strokes take caps, joins, a miter limit that bevels or clips, and dashes.

`fill` and `stroke` take their storage from the caller and allocate only when it is a `GrowingScratch`. An error leaves the mask as it was.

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

## What is in it

- [Fills](https://baskingspot.dev/raster/#fills): `fill` paints a closed path into a `Mask` under the `nonzero` or `even_odd` rule, with 32 sample strips per row and exact horizontal coverage within each.
- [Strokes](https://baskingspot.dev/raster/#strokes): `stroke` paints an outline from a `Pen` with caps, joins, a miter limit that bevels or clips, and dashes.
- [Storage](https://baskingspot.dev/raster/#storage): `Scratch` holds 512 commands, 2,048 edges, and masks up to 256 x 256; `Workspace` changes the limits, and `GrowingScratch` grows with an allocator under `GrowingScratch.Limits`.
- [Row streaming](https://baskingspot.dev/raster/#row-streaming): `fillRows` and `strokeRows` give the same coverage one row at a time, skipping empty rows, with a `GrowingScratch` and no mask.
- [Glyphs](https://baskingspot.dev/raster/#glyphs): `Glyph` integrates the exact area of a nonzero outline, falling back to 32-strip sampling when the sweep hits a limit; `GlyphScratch` is storage that grows with an allocator.

Not implemented:

- Glyph clipping: `Glyph` takes the complete control box, and rejects points outside it or a smaller mask with `error.InvalidPath` and `error.InvalidMask`. Use `fill` for clipped paths.
- Fixed bounded storage: `Scratch` returns `error.PathCapacity` for more than 512 commands or 2,048 flattened edges, and `error.InvalidMask` for masks past 256 x 256. `Workspace` sets other fixed limits.
- Unbounded `GrowingScratch` calls: a call that needs more than `limits.edges` covered edges or `limits.work` work returns `error.PathCapacity` before painting. The edge check runs after flattening, so one curve can allocate up to 12,288 pieces first.
- Distant curves: `GrowingScratch` accepts finite coordinates, but curves past 2^40 lose precision and dashed curves past about 10^10 return `error.PathCapacity`.
- Unbounded `GlyphScratch`: it holds up to `GlyphScratch.edges_max` (65,535) edges and masks up to `GlyphScratch.side_max` (2,047) per side; `reserve` returns `error.PathCapacity` and `error.InvalidMask` past those limits.
- Complex glyph outlines: `Glyph.finish` returns `error.OutlineTooComplex` when the edge count plus x and y extent exceeds 1,048,576.
- Arc or conic commands: `Command` holds `move`, `line`, `quad`, `cubic`, and `close`.

## Install

```sh
zig fetch --save https://baskingspot.dev/raster/v0.1.0.tar.gz
```

Add the module in `build.zig`:

```zig
const raster = b.dependency("raster", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("raster", raster.module("raster"));
```

raster builds with Zig 0.17.1 or later in the 0.17 series.

## Documentation

- The [guide](https://baskingspot.dev/raster/) covers fills, strokes, storage, row streaming, glyphs, and the limits.
- The [API reference](https://baskingspot.dev/raster/api/) documents every public symbol.
- [`docs/examples/`](docs/examples/) is a separate consumer of the package. `just doc-examples` compiles and runs the guide's examples.

## Work on it

```sh
just ci
```

Direnv loads the dev shell from `.envrc`, which provides the toolchain and the site tools. `just` lists the recipes, and `just ci` runs what CI runs. `just oracle` checks every pixel of generated polygons against rational arithmetic in Python. `just doc-examples` runs the guide's examples, `just guide` serves the guide with live reload, and `just doc` builds the site into `zig-out/site/raster/`.

## License

MIT. See [`LICENSE`](LICENSE). The logo files in `docs/static/` are baskingspot marks and are not covered by it. See [`docs/static/LICENSE`](docs/static/LICENSE).

## How it's made

Built with LLM assistance. [How, in detail](https://github.com/baskingspot/.github/blob/main/docs/AI.md).

<a href="https://github.com/baskingspot"><img src="https://raw.githubusercontent.com/baskingspot/.github/main/brand/assets/badge.svg" alt="baskingspot" height="24"></a>
