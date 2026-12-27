# Changelog

All notable changes to raster are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Added

- `fill`, `stroke` and `Glyph`, moved from Framezero.
- `GrowingScratch`, storage for `fill` and `stroke` that grows with an allocator. It takes any mask, path, dash pattern and finite coordinate, within `GrowingScratch.Limits`.
- `Join.miter_clip`, which cuts a miter off at the limit. Add a case where you `switch` over `Join`.
- `fillRows` and `strokeRows`, which give the coverage of `fill` and `stroke` one row at a time and skip what is not covered. They need a `GrowingScratch`.

### Changed

- `stroke` takes up to a third less time on paths with many corners. Lines paint the same bytes, and curves can change by a few levels next to a corner.
- `fill` and `stroke` cut curves into three fifths of the pieces and give back the area that this loses. Curves take less time, are as exact as before, and change by a few levels.
- `fill` and `stroke` take 10 to 85% less time and paint the same bytes. `Workspace` and `GlyphScratch` have a new field, so `Workspace` grows by a bit for each column.
- `stroke` ends a dash that ends at a corner with a cap and leaves out the join there. A closed contour still joins its last dash to its first.

### Fixed

- `stroke` no longer turns the cap or join of a curve that looks like a line but ends in a hook too small to see.
- `GrowingScratch` builds for `aarch64-macos`; clipping no longer uses an `f128` vector that the compiler rejects there.
