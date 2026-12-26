# Changelog

All notable changes to raster are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Added

- `fill`, `stroke` and `Glyph`, moved from Framezero.
- `GrowingScratch`, storage for `fill` and `stroke` that grows with an allocator. It takes any mask, path, dash pattern and finite coordinate, within `GrowingScratch.Limits`.
