# Changelog

All notable changes to raster are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Added

- `fill`, `stroke` and `Glyph`, moved from Framezero.
- `GrowingScratch`, storage for `fill` and `stroke` that grows with an allocator. It takes any mask, path, dash pattern and finite coordinate, within `GrowingScratch.Limits`.
- `Join.miter_clip`, which cuts a miter off at the limit. Add a case where you `switch` over `Join`.

### Changed

- `stroke` ends a dash that ends at a corner with a cap and leaves out the join there. A closed contour still joins its last dash to its first.

### Fixed

- `stroke` no longer turns the cap or join of a curve that looks like a line but ends in a hook too small to see.
