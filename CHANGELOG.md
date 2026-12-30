# Changelog

All notable changes to raster are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Added

- `fill`, `stroke` and `Glyph`, moved from Framezero. `fill` and `stroke` paint paths into 8-bit coverage masks with 32 strip samples per row, cut curves into three fifths of the pieces and give back the area this loses, take 10 to 85% less time and paint the same bytes; lines paint the same bytes, and curves can change by a few levels. `stroke` takes up to a third less time on paths with many corners, ends a dash at a corner with a cap and no join, and no longer turns the cap or join of a curve that looks like a line but ends in a hook too small to see.
- `GrowingScratch`, storage for `fill` and `stroke` that grows with an allocator. It takes any mask, path, dash pattern and finite coordinate, within `GrowingScratch.Limits`, and builds for `aarch64-macos`; clipping no longer uses an `f128` vector that the compiler rejects there. Initialize it with `GrowingScratch.init`; partial literals no longer compile because every field is required.
- `GlyphScratch`, storage for `Glyph` that grows with an allocator. Initialize empty storage with `GlyphScratch.init`; `.{}` no longer compiles because every field is required.
- `Join.miter_clip`, which cuts a miter off at the limit. Add a case where you `switch` over `Join`.
- `fillRows` and `strokeRows`, which give the coverage of `fill` and `stroke` one row at a time and skip what is not covered. They need a `GrowingScratch`.
- `Workspace` and `GlyphScratch` have a new field, so `Workspace` grows by a bit for each column.
