# Design notes

Moved from Framezero, where this rasterizer paints glyphs, icons and canvas paths.

## Strokes

Stroke a path as a nonzero [fill of its outline](../../src/Stroker.zig).
Add up a strip along each segment, a wedge at each join and a cap at each end,
which all wind the same way, and leave out the sides that cancel. Connecting
the offset curves directly takes fewer edges but leaves holes where a path
turns tighter than the pen is wide. Cairo has them. A wide stroke along many
curves can run out of edges, and then we refuse the icon.

Take the direction at the end of a curve from the next control point if the
nearest lies within 1/256 pixel. Files round their coordinates, so such a point
can lie to any side, and a miter shows where. A corner rounded by less than that
is drawn as a sharp one, as in Cairo.

Cut dashes while stroking instead of splitting the path first. Measure them
before the pen's transform, as the standard asks, along the same short pieces
that the stroke uses, so a long curve can put a dash a small part of a pixel
too far along. A dash that reaches the end of a closed path joins the first one
instead of ending in a cap. Take up to eight lengths and refuse more.

## Glyphs

Share bounded edge storage with SVG, but integrate glyph coverage between
vertices and intersections of the flattened outline. Apply nonzero winding
before accumulating area so overlapping strokes count once. Work in the
complete glyph's local coordinates. Clipping a general path must not change
which algorithm paints it, so keep SVG on the sampled path.

Stream contours directly into edges instead of keeping a second command
buffer. This saves scratch and lets more outlines fit the Zig path. The time
a glyph takes follows its number of edges. Flatten TrueType curves within 1/48
pixel, and move the inner vertices outward by the area the chords lose. This
needs three fifths of the edges that a 1/128 pixel tolerance needs, for a
smaller mean error. Cap the
sweep at 32 active edges, 256 starts per row and 65,536 edge visits. On any
limit, render the entire mask again with 32 samples per row. This costs an
extra pass on dense glyphs but keeps memory bounded and the public text API
unchanged. Check both paths against the [polygon oracle](../../test/oracle.py).
