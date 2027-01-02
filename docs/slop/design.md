# Design notes

Moved from Framezero, where this rasterizer paints glyphs, icons and canvas paths.

## Strokes

Stroke a path as a nonzero [fill of its outline](../../src/stroker.zig).
Add up a strip along each segment, a wedge at each join and a cap at each end,
which all wind the same way, and leave out the sides that cancel. Connecting
the offset curves directly takes fewer edges but leaves holes where a path
turns tighter than the pen is wide. Cairo has them. A wide stroke along many
curves can run out of edges, and then we refuse the icon.

At most corners let both strips end where their sides cross instead of adding a
wedge, which covers the same in fewer edges. Along a border with thousands of short
lines the wedges were two thirds of all edges. Do this only if both strips reach past
the corner as far as each loses a triangle inside, and past the corner at their other
end too, or a hole would open in a tight zigzag. A strip along a curve leaves the
corner at a slight angle, so its side moves a little. Allow 1/128 pixel for that.

Take the direction at the end of a curve from the next control point if the
nearest lies within 1/256 pixel. Files round their coordinates, so such a point
can lie to any side, and a miter shows where. A corner rounded by less than that
is drawn as a sharp one, as in Cairo.

Stroke a curve as a line if it has a hook at an end that nobody can see: both
control points lie within 1/4 pixel and 0.3% of the length from the line, and one
is so close to an end that the curve turns there by more than 1 in 8. The curve
then strays less than 1/4 pixel, but its first or last direction would turn a cap
or a join. Chrome and resvg draw a line there too. A flat curve without a hook
keeps its shape.

Cut dashes while stroking instead of splitting the path first. Measure them
before the pen's transform, as the standard asks, along the same short pieces
that the stroke uses, so a long curve can put a dash a small part of a pixel
too far along. A dash that reaches the end of a closed path joins the first one
instead of ending in a cap. At any other corner a dash that ends there gets a cap
and no join, as in Skia. Points are rounded to f32, so count an end within
2⁻²⁰ of the corner's coordinates as at it. More would take the join from dashes
that do turn the corner. Take up to eight lengths and refuse more.

A `GrowingScratch` takes any number of lengths.

## Curves

Cut a curve into equal steps whose chords stay within 1/48 pixel, and move the inner
vertices outward by the area the chords lose. This is as exact as 1/128 pixel without
the correction, and takes three fifths of the edges. A detailed map or small text is
nearly all short curves, so it saves up to a quarter of the time there.

Nothing corrects the arcs of round caps and joins, nor how far a chord may turn along
a stroke, so those keep 1/128 pixel. So do two kinds of curves in strokes, without the
correction. Dashes are measured along the pieces, which vertices farther outward make
longer than the curve, and that adds up along it. And a curve whose handles point more
than a right angle apart can turn back within one long piece, which then passes the
turn, and a wide nib leaves out what it covers there.

Move the vertices of a stroke only across the curve. Where a curve slows down, its end
can be closer than the correction along it, and the last piece would run backwards.

## Growing storage

An icon has a known size, so `Workspace` can refuse what does not fit. A
renderer for any SVG can't. `GrowingScratch` serves the same `fill` and `stroke`
with 32-bit edge indices and strips. Keep it a separate type: at 16 bits an edge
and a crossing are a sixth and a quarter smaller, and Framezero needs nothing
more. The scratch owns the allocator, so the calls look the same for both.

Paint the same bytes as a `Workspace` for every path that fits in one. Even an
edge beside the mask can split a group of strips and so change how a tie is
rounded. So up to 65,535 edges, with coordinates up to 2²⁰, make exactly the
edges that a `Workspace` makes. Only beyond that leave out what the mask doesn't
show:

- Cut a line longer than 2³² to the mask, and move what lies beside it to a
  vertical line there. This keeps every winding number. Do it in f128, because
  f64 loses the pixel when an endpoint is 10²⁰ away.
- Halve a curve until a piece is nearly flat, or its hull misses the mask. Then
  its chord does for a fill, and a stroke stops with a butt end and goes on
  behind it. This works in f64, so a curve that reaches past 2⁴⁰ loses precision.
- Move over whole patterns of dashes in a step where a line is out of view. A
  curve still takes its steps there, because the length decides where its dashes
  are, so a dashed curve that reaches past about 10¹⁰ runs out of work.

Drop edges above and below the mask only when the storage is full. Checking each
edge instead would slow down icons, which rarely have any.

Two limits bound a call. `edges` counts what reaches a row of the mask, and so
bounds the memory. `work` counts steps along curves, joins and dashes, and then
the rows that edges cross, before the first pixel is written. The same path gives
the same error no matter how far the storage has grown.

## Rows

Mark each column where the coverage of a row changes, and visit only those. The
pixels between two of them have one level, so a run of them costs a `memset`. A
wide shape then takes as long as its outline, not as its box.

A long line of text can put most crossings outside the mask.
The row scan keeps every edge for the limits, the vertex events and the winding number.
At a single sample, only the crossings inside the mask need their exact order.
For two or more samples, even distant crossings can split the group and change the last bit of coverage.

A renderer that blends a shape needs its coverage once, row by row. `fillRows`
hands out the row it has just made, so the renderer neither holds a mask as large
as the shape nor looks for the parts that are not empty. All errors come before
the first row, as `fill` fails before it writes.

`@floor` calls a function on x86-64 without SSE4.1, which most programs are built
for. That took an eighth of the time, so round there by adding a large number.

## Glyphs

Share bounded edge storage with SVG, but integrate glyph coverage between
vertices and intersections of the flattened outline. Apply nonzero winding
before accumulating area so overlapping strokes count once. Work in the
complete glyph's local coordinates. Clipping a general path must not change
which algorithm paints it, so keep SVG on the sampled path.

Stream contours directly into edges instead of keeping a second command
buffer. This saves scratch and lets more outlines fit the Zig path. The time
a glyph takes follows its number of edges, so flatten TrueType curves as other
[curves](#curves). Cap the
sweep at 32 active edges, 256 starts per row and 65,536 edge visits. On any
limit, render the entire mask again with 32 samples per row. This costs an
extra pass on dense glyphs but keeps memory bounded and the public text API
unchanged. Check both paths against the [polygon oracle](../../test/oracle.py).
