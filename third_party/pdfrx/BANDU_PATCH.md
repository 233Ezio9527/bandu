# Bandu changes to pdfrx 2.6.5

This directory is a source copy of the published `pdfrx` 2.6.5 package. Its MIT
license is retained in LICENSE. `pdfrx_engine` stays on 0.6.1; no PDFium binary,
text formatter or extraction coordinates are changed by this patch.

The upstream viewer retains every visited page in its `_textCache`. Bandu adds
an estimated byte budget and an entry count to this cache, promotes cache hits,
and removes inactive least-recently-used entries. Pages intersecting the actual
viewport and the two current selection endpoints remain protected. These are
cache targets, not hard limits on total process memory. Native PDFium allocations,
bitmaps and temporary parser memory require separate measurements.

The controller exposes cache statistics for automated resource tests. Image and
text budget parameters participate in parameter equality and hashing. The local
package no longer declares the upstream monorepo's workspace resolution.

The controller also exposes preview readiness and decoded image byte estimates.
Bandu only grants visible/read text scope after that page has raster pixels;
an indexed but still blank loading page is not evidence of reading. The host's
`PdfDocumentSession` owns the reference until borrowed reads finish. Full-book
indexing rotates its own document every 64 pages; the reading host also rotates
an idle native document after 64 measured pages while preserving its viewport.
An active native selection delays that rotation. Those lifecycle policies live
in Bandu, because PDFium retains native resources beyond this Dart text cache.

When upgrading, reapply/review this small viewer patch against the new upstream,
verify text/box coordinates, exercise live selections while evicting old pages,
and rerun long-document Windows/Android resource checks. Do not silently change
the canonical text algorithm used by existing book references.
