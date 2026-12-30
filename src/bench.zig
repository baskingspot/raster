//! The bench suite: registers each area's bench file. `addMod` discovers
//! every top-level `pub fn benchmark*` declaration.

const testingx = @import("testingx");

const fill_bench = @import("fill_bench.zig");
const glyph_bench = @import("glyph_bench.zig");
const rows_bench = @import("rows_bench.zig");
const stroke_bench = @import("stroke_bench.zig");

pub fn benchmarkMain(b: *testingx.B) !void {
    try b.addMod(fill_bench);
    try b.addMod(glyph_bench);
    try b.addMod(rows_bench);
    try b.addMod(stroke_bench);
}
