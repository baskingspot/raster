# Changelog

All notable changes to raster are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Changed

- `fillRows` and `strokeRows` skip spans outside the mask on long paths. The edge and work limits stay the same.

## [0.1.0] - 2026-12-30

### Added

- `fill`, `stroke`, and `Glyph` paint paths into 8-bit coverage masks with no C. `fill` and `stroke` sample 32 strips per row; fills use nonzero or even-odd winding; strokes have caps, joins, a miter limit that bevels or clips, and dashes. A curve that turns back at its end or is too fine for one step keeps its caps and joins.
- `GrowingScratch`, storage for `fill` and `stroke` that grows with an allocator within `GrowingScratch.Limits`. It accepts finite coordinates; curves past 2^40 lose precision and dashed curves past about 10^10 return `error.PathCapacity`. Initialize it with `GrowingScratch.init(gpa, limits)`; partial literals are invalid because every field is required.
- `GlyphScratch`, storage for `Glyph` that grows with an allocator. Initialize empty storage with `GlyphScratch.init()`; `.{}` is invalid because every field is required.
- `Glyph.finish` returns `error.OutlineTooComplex` when an outline's edge count plus x and y extent exceeds 1,048,576.
- `Join.miter_clip`, which cuts a miter off at the limit. Add a case where you `switch` over `Join`.
- `fillRows` and `strokeRows`, which give the coverage of `fill` and `stroke` one row at a time and skip rows without coverage. They need a `GrowingScratch`.
