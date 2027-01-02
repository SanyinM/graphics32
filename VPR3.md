# VPR3 polygon rasterizer

VPR3 is an anti-aliased polygon rasterizer. It calculates the exact coverage of each pixel, like [VPR](docs/guide/vpr.md), but adds the edges directly to a buffer instead of dividing them into lists of line segments.

| Unit | Contents |
|---|---|
| `GR32_VPR3` | The rasterizer: `TVPR3PolygonList`, `TVPR3Rasterizer` |
| `GR32.VPR3.Pascal`, `GR32.VPR3.SSE2` | The functions with a Pascal and an SSE2 version |
| `GR32.VPR3.Types` | Types and constants shared by these units |
| `GR32_Polygons.VPR3` | The renderers |
| `GR32_Polygons.Threading` | The thread pool, and the base class of the multi-threaded renderers |

| Renderer | Replaces |
|---|---|
| `TPolygonRenderer32VPR3` | `TPolygonRenderer32VPR` |
| `TPolygonRenderer32VPR3LCD`, `TPolygonRenderer32VPR3LCD2` | `TPolygonRenderer32LCD`, `TPolygonRenderer32LCD2` |
| `TPolygonRenderer32VPR3MT` | `TPolygonRenderer32VPRMT` |
| `TPolygonRenderer32VPR3LCDMT`, `TPolygonRenderer32VPR3LCD2MT` | `TPolygonRenderer32LCDMT`, `TPolygonRenderer32LCD2MT` |

## Overview

![Overview](docs/images/vpr3-overview.svg)

The buffer holds one band, 32 rows. When a band has been rendered the buffer is all zeros again, and is used for the next band and the next polygon.

## 1. Adding an edge

Each edge is split into rows, and each row into pixels. The part of the edge inside a pixel has two properties:

* **DY**, the height. Negative if the edge goes up.
* **M**, the average horizontal position inside the pixel, from 0 (left) to 1 (right).

It only changes two values in the buffer:

```pascal
Row[X]     := Row[X]     + DY * (1 - M);
Row[X + 1] := Row[X + 1] + DY * M;
```

The cumulative sum of the row, from left to right, is then the coverage.

![What an edge adds to a row](docs/images/vpr3-edge.svg)

The edges can be added in any order. Nothing is sorted.

### Four edges at once

The shape of the edges changes all the time, especially in text: some are inside a single pixel, others cross two or three rows, or many pixels. The CPU can't predict jumps that depend on this. So the SSE2 version of `AddEdges` cuts the edges into pieces, one per row, and uses the same instructions for all of them:

1. Take four neighbouring edges and calculate the values as if each of them were inside a single pixel. In small text this is often true. If none of them is in the band, continue with the next four.
2. Put the pieces of the other edges into a list. Four pieces are always stored, and the next edge overwrites those that are too much.
3. Calculate the pieces in the list, four at once. They can belong to different edges.
4. Add all values to the buffer, in the order of the edges.

Step 4 is needed because the rounding depends on the order of the additions. This way the pixels don't depend on how the edges are grouped, so they are the same with any number of threads.

Edges with more than four rows are done alone, and so are all edges if there are four or less. Steep edges write four rows at a time directly, flat ones use steps 3 and 4.

> **Note:** The position in the buffer is calculated with `Single`, so it's exact up to 2^24 blocks per band. This is enough for bitmaps with a width of about 4 million pixels.

## 2. From edges to coverage

A complete shape, before and after the sum:

![A triangle in the buffer](docs/images/vpr3-shape.svg)

The left side adds what the right side takes away again, so the sum is back at zero to the right of the shape. Inside the shape the sum is the winding number. The fill mode (even-odd or winding) is applied later, when the coverage is converted to alpha.

## 3. The map

Most pixels of a large shape aren't near an edge. To avoid reading them there is a map with one byte for each block of 8 pixels. `AddEdges` marks the blocks it changes.

![Blocks of a ring](docs/images/vpr3-map.svg)

`RenderBand` goes through the map row by row, and divides the rows into spans:

* **Marked blocks** are summed and cleared. The coverage is stored.
* **Gaps** between marked blocks have the same coverage everywhere. If it's zero they are skipped, otherwise they become a solid span with a single value.
* **Short gaps**, less than 4 blocks, are treated as if they were marked. It's not worth splitting the span.

> **Note:** The coverage of a gap isn't always a whole number, e.g. in the top row of a rectangle that starts in the middle of a pixel. The pixels of such gaps are stored like the others. So are all gaps if there is a filler, or if the combine mode is `cmMerge`.

Most spans are only a few pixels wide, so calling several functions for each of them would take longer than the pixels. For a solid color nothing is drawn until the whole band has been summed:

1. The coverage of all spans is stored in one array, one span after the other.
2. The whole array is converted to alpha with a single call.
3. The spans are blended in a simple loop (`RenderSpans`).

If there is a lot to store this is done several times per band, so the values stay in the L1 cache. Fillers and the LCD renderers still get one span at a time (`RenderSpan`).

### Narrow bands

A long diagonal line is as wide as its bounding box, but inside a band it only touches a few columns. So for polygons with up to 16 points that are at least 256 pixels wide, `GetBandBlocks` first calculates which blocks the edges in the band can touch, with one more block on both sides. The buffer and the map then only cover these blocks. The rows are shorter and closer together in memory, and `FindRuns` has less to search. The larger the bitmap, the more this helps. The pixels are the same.

Other polygons use the whole width. With more points, e.g. rings, it takes longer to find the columns than it saves.

### Rectangles

An upright rectangle doesn't need the edges, the buffer or the map. Each row is a pixel with the left edge, a solid span, and a pixel with the right edge. Only the first and the last row can have other values than the rest. `RenderRect` makes these spans directly from the coordinates, for a polygon that is a single rectangle with a solid color. This includes horizontal and vertical lines.

Fillers, `cmMerge`, the LCD renderers, rotated rectangles and polygons with more than one contour are not rendered this way. Define `VPR3_OMIT_FAST_RECTS` to disable it.

> **Note:** The values are added in the same order as in `AddEdges` and `SumBlocks`, so alpha is the same as usual. But the spans start and end at other pixels. If `BlendLine` doesn't round all pixels of a span like `BlendMems`, the pixels next to the left and right edge can differ by one level.

### Rows with vertical edges only

All rows of a frame, or the middle of a rounded rectangle, only have vertical edges. So these rows are all the same, up to the next start or end of an edge. `FindVerticalRows` looks for them when the polygon is added, and makes a list of the vertical edges, sorted by column:

* Up to 128 points, and at least one vertical edge with 8 rows or more. Most polygons, e.g. ellipses, are skipped here.
* At least 24 rows, and more if there are many points. Polygons that are lower than that, e.g. small text, are not checked at all.
* If there are slanted edges, only the largest part without them.

`RenderVertical` calculates one row from this list and uses the same values for all equal rows. Rows where an edge starts or ends, and less than four equal rows, are rendered as usual.

The values are added in the same order as in `AddEdges` and `SumBlocks`, so the coverage is exactly the same as usual. It also works for fillers and the LCD renderers. Define `VPR3_OMIT_FAST_VERTICAL_ROWS` to disable it.

### Thin lines

In most rows of a line there are only two edges, the left and the right side. Then the coverage can be calculated directly, without the buffer and the map. For each pixel `ThinRows` calculates the area between the two edges, up to the right side of the pixel. The difference to the previous pixel is the coverage. It does four rows at once, one column of pixels after the other.

`FindThinRows` looks for these rows when the polygon is added:

* One contour with up to 40 points, so lines with round ends are included.
* At least 24 rows with only two edges, which are at most 48 pixels apart.
* The edges go at most 16 pixels to the side per row, so nearly horizontal lines are not included.
* The rows are completely inside the clip rect, and the polygon is at most 8192 pixels wide.

The other rows, e.g. the ends of the line, are rendered as usual.

The coverage has other rounding errors than the sum of the buffer, but there is a limit for the difference. If alpha * coverage is so close to the middle between two integers that it could be rounded to the other side, the row is rendered as usual too. This is rare, and it means that the alpha values are always the same as without `ThinRows`. That's why it has to know the alpha of the color, see `SetThinScale`.

Only the coverage is calculated differently. It's converted to alpha and blended by the same functions as all other spans.

It's only used for a solid color with the winding fill mode and `cmBlend`. Fillers, the LCD renderers and everything else work as usual. There is only an SSE2 version. Define `VPR3_OMIT_FAST_THIN_LINES` to disable it.

> **Note:** The spans of these rows start and end at other pixels than usual. If `BlendLine` doesn't round the last pixels of a span like the others, a few pixels can differ by one level.

## 4. Clipping

The polygon isn't clipped. Edges outside the clip rect are moved to the border instead, since only their height matters for the pixels to the right of them.

![Edges outside the clip rect](docs/images/vpr3-clip.svg)

Before that, each contour is compared with the clip rect. Contours that are completely outside are dropped. If a contour is partly outside, `CopyNeeded` drops the points that make no difference: Those where both neighbours are on the same outer side as the point itself.

## 5. Threads

The rows are independent of each other, so the bands can be rendered by different threads. Each thread has its own rasterizer, and its own buffer.

![Bands and threads](docs/images/vpr3-bands.svg)

* No two threads write to the same row.
* A row gets the same result no matter which thread renders it, or how the bands are split. The pixels are exactly the same as with a single thread.
* The top and bottom of every contour are stored, so a thread can skip the contours in other bands, e.g. most of the letters of a text. If a contour is higher than 32 rows and the polygon has more than 32 points, the top and bottom of every 16 edges are stored too (`CalcRanges`).

Between `BeginDraw` and `EndDraw` the threads don't wait until everything has been recorded. As soon as there is enough to do, the polygons recorded so far (a chunk) are passed to the threads, while the calling thread records the next ones in another chunk:

```
Calling thread   record 1 | record 2        | record 3        | EndDraw: help, render the rest
Thread 1                  | band 0, chunk 1                   | band 0, chunks 2 and 3
Thread 2                  | band 1, chunk 1 | band 1, chunk 2 | band 2, chunks 1 to 3
```

The threads don't wait for each other either. Each band has its own position in the list of chunks. A free thread takes the band with the most work that nobody else renders, and draws everything that has been recorded for it so far. So a band that takes a long time, e.g. because most of the text is there, doesn't hold up the others. If there are more than 64 bands it only compares the next 64, because looking at all of them each time takes too long. Only one thread at a time renders a band, so the drawing order is kept and the pixels are the same.

* The chunks are small if a thread has nothing to do, and larger if all of them are busy.
* A chunk is used again when all of its bands have been rendered. All chunks together use about 16 MB, or `MaxMemory` if that is less. When there is no more memory the calling thread helps with the rendering until a chunk is free.

This can be turned off with `RenderWhileRecording`.

## Call tree

```
TPolygonRenderer32VPR3.PolyPolygonFS
├─ TVPR3PolygonList.Add
│  ├─ CopyContour               copy the points, get the bounds of the contour
│  ├─ CopyNeeded                if the contour is partly outside the clip rect
│  ├─ GetRectDirection          is it an upright rectangle?
│  ├─ FindVerticalRows          rows with vertical edges only
│  ├─ FindThinRows              rows of a line with only two edges
│  └─ AddRanges                 if a contour is higher than 32 rows
│     └─ CalcRanges             top and bottom of every 16 edges
└─ TVPR3Rasterizer.RenderPolygon
   └─ RenderRows                for each band
      ├─ RenderRect             upright rectangles with a solid color
      │  └─ RenderSpans         all rows at once
      ├─ RenderVertical         rows with vertical edges only
      │  ├─ RenderSpans         many rows at once
      │  └─ RenderPart          rows where an edge starts or ends
      ├─ RenderThin             thin lines with a solid color
      │  ├─ ThinRows            coverage of four rows at once
      │  ├─ RenderSpans         all rows at once
      │  └─ RenderPart          the few rows that are not certain
      └─ RenderPart             everything else
         ├─ GetBandBlocks       only for wide polygons with a few points
         ├─ SetupBand
         ├─ AddContours         skips contours and ranges in other bands
         │  ├─ AddEdges         four edges at once with SSE2
         │  └─ AddClippedEdges  if partly outside the clip rect
         │     ├─ AddEdges      the edges that are inside
         │     └─ AddOutsideEdge moves the outer parts to the border
         └─ RenderBand
            ├─ FindRuns         marked blocks of a row, with the short gaps
            ├─ SumBlocks        sum and clear
            ├─ SolidWinding     is the coverage of the gap a whole number?
            ├─ RenderSpans      solid colors, all spans at once
            └─ RenderVisible    fillers and LCD, trims the ends, calls RenderSpan
```

`CopyContour`, `CopyNeeded`, `CalcRanges`, `AddEdges`, `SumBlocks`, `FindRuns` and `SolidWinding` have a Pascal and an SSE2 version, see [CPU Feature Detection](docs/guide/cpu-feature-detection.md). The SSE2 versions are also used with FPC, but only on Windows, because the x64 code needs the Windows calling convention. `ThinRows` only has an SSE2 version, without it all rows are rendered as usual.

## Usage

```pascal
uses
  GR32, GR32_Polygons, GR32_VectorUtils, GR32_Polygons.VPR3;

var
  Renderer: TPolygonRenderer32VPR3;
begin
  Renderer := TPolygonRenderer32VPR3.Create(Bitmap);
  try
    Renderer.Color := clRed32;
    Renderer.PolygonFS(Circle(100, 100, 50));
    Renderer.PolygonFS(Star(250.0, 100.0, 30.0, 60.0, 5));
  finally
    Renderer.Free;
  end;
end;
```

Keep the renderer if there is more to draw. It reuses its buffers.

With several threads the polygons are recorded and rendered between `BeginDraw` and `EndDraw`. The bitmap is finished when `EndDraw` returns:

```pascal
var
  Renderer: TPolygonRenderer32VPR3MT;
  i: Integer;
begin
  Renderer := TPolygonRenderer32VPR3MT.Create;
  try
    Renderer.Bitmap := Bitmap;
    Renderer.BeginDraw;
    try
      for i := 1 to 1000 do
      begin
        Renderer.Color := Random($1000000) or $80000000;
        Renderer.PolygonFS(Circle(Random(Bitmap.Width), Random(Bitmap.Height), 20));
      end;
    finally
      Renderer.EndDraw;
    end;
  finally
    Renderer.Free;
  end;
end;
```

Between `BeginDraw` and `EndDraw`:

* Call `Flush` before reading, drawing on, resizing or freeing the bitmap. The threads can be drawing on it at any time.
* Don't change or free a filler that has been used, or anything it uses. The points and the color are copied.
* An exception in a filler can be raised by any of the drawing functions, or by `EndDraw`. Always call `EndDraw` in a `finally` block.

If existing code depends on the bitmap being unchanged until `EndDraw`, turn off the early start:

```pascal
Renderer.RenderWhileRecording := False;
```

## Compared with VPR

| | VPR | VPR3 |
|---|---|---|
| Edges | Lists of line segments per row | Added directly to the buffer |
| Clipping | `ClipPolygon` | Outer edges moved to the border |
| Memory | Allocated for each polygon | One buffer of 32 rows, reused |
| Rounding of the coverage | Down | Nearest |

The pixels aren't exactly the same. In the tests the difference is at most 3 of 255 levels, in about 0.2 % of the pixels.

**Speed**, relative to VPR and VPRMT. Tests of the Benchmark example, 734 x 353 pixels, Win64, 6 threads for the MT renderers. Median of four runs, but the best runs for the MT renderers since those vary a lot:

| Test | VPR3 | VPR3MT |
|---|---:|---:|
| Ellipses | 2.0x | 2.0x |
| Thin lines | 1.2x | 1.0x |
| Thick lines | 1.2x | 1.1x |
| Splines | 1.6x | 2.2x |
| Text | 2.2x | 2.2x |

The table was measured before `RenderWhileRecording` was added, and with an older version of the Benchmark example that included the creation of the strokes. The gain from `RenderWhileRecording`, measured with prepared polygons and the whole time from `BeginDraw` to `EndDraw` (100 polygons per batch, 1000 small circles, 6 threads, 734 x 353 and 1920 x 1080 pixels, Win32 and Win64):

| Test | Faster |
|---|---:|
| Text | 26-41 % |
| Small circles | 16-45 % |
| Splines | 4-14 % |
| Ellipses, thin and thick lines | -2 to 5 % |

Rendering all spans of a band at once was added later. The gain for VPR3 and VPR3MT, with prepared polygons (100 per batch, 734 x 353 and 1920 x 1080 pixels, Win32 and Win64):

| Test | Faster |
|---|---:|
| Ellipses | 5-12 % |
| Thin lines | 10-21 % |
| Thick lines | 13-23 % |
| Splines | 10-15 % |
| Text | -3 to 6 % |
| Small circles | 2-11 % |

Rendering the bands independently of each other was added later, before that each chunk had to be finished before the next one. The gain for VPR3MT, with prepared polygons (100 per batch, 6 threads, Win64, three scenes per test):

| Test | 734 x 353 | 1920 x 1080 | 3840 x 2160 |
|---|---:|---:|---:|
| Text | 23-32 % | 11-34 % | 17-36 % |
| Small circles | 14-18 % | 4-6 % | -7 to -6 % |
| Splines | -3 to 1 % | 2-3 % | 5-6 % |
| Ellipses | 2-4 % | -5 to -1 % | -5 to 3 % |
| Thin and thick lines | 2-6 % | -2 to 1 % | -4 to -2 % |

This was measured before the threads only compared 64 bands. With that, small circles are about 6 % faster at 3840 x 2160 and ellipses about 3 % (one scene per test), the others and the smaller sizes are within 2 %. It makes a larger difference if there are many bands: 100 small circles on a bitmap with 500 x 20000 pixels are 11 times faster.

Narrow bands were added later. The gain for VPR3MT, with prepared polygons (100 per batch, 6 threads):

| Test | 1280 x 720, Win64 | 1920 x 1080, Win64 | 3840 x 2160, Win64 | 3840 x 2160, Win32 |
|---|---:|---:|---:|---:|
| Thin lines | 4 % | 6 % | 14-17 % | 10 % |
| Thick lines | 5 % | 7 % | 13-15 % | 11 % |

With 1920 x 1080 pixels and Win32 it's about 2 %. There is no clear difference in the other tests.

`ThinRows` was added later. The gain with prepared polygons (1000 per batch, 734 x 353 pixels, Win32 and Win64):

| Test | VPR3 | VPR3MT, 6 threads |
|---|---:|---:|
| Thin lines, 1 pixel | 75-80 % | 73-78 % |
| Thick lines, 10 pixels | 14-16 % | 16-17 % |
| Text | 0-1 % | 0 % |

**Memory**, peak in KB, 1920 x 1080 pixels, Win64:

| Scene | VPR | VPR3 | VPRMT | VPR3MT |
|---|---:|---:|---:|---:|
| 1 large circle | 65 | 162 | 339 | 967 |
| 1 polygon, 1000 random points | 5687 | 297 | 5996 | 1746 |
| 100 ellipses | 63 | 331 | 3758 | 2044 |
| 100 texts | 415 | 282 | 15447 | 7922 |

The array for the spans of a band, added later, needs about 50 KB more for VPR3 and 200-400 KB more for VPR3MT with 6 threads.

The independent bands, also added later, make little difference for 100 polygons. For 1000 small circles VPR3MT keeps 12-13 MB instead of 5 MB, for 1000 texts it's less than before.

## Good to know

* `TVPR3Rasterizer` isn't thread safe. Use one per thread.
* A renderer that has started rendering keeps the thread pool until `Flush` or `EndDraw`. Other renderers use `TParallel.For` in the meantime, which is slower but gives the same pixels.
* Don't draw with a renderer from inside its own filler, or from `RenderSpan`. It raises an exception. Use another renderer for that.
* A filler can be called more than once per row, e.g. on both sides of a hole.
* Polygons with NaN or infinite coordinates are ignored.
* Pixels with a coverage below 1/1024 at the ends of a span aren't rendered. The alpha would be zero anyway.

## References

1. Cumulative sum of the coverage: `GR32_VPR`, Mattias Andersson
2. Adding the edges directly to the buffer: [font-rs](https://github.com/raphlinus/font-rs), Raph Levien
3. A map of the pixels touched by edges: [Blend2D](https://blend2d.com), Petr Kobalicek and Fabian Yzerman
4. High-performance 2D graphics rendering on the CPU using sparse strips, Laurenz Stampfl, Master Thesis, ETH Zurich, 2025

The exact area calculation goes back to LibArt (Raph Levien), FreeType and Anti-Grain Geometry (Maxim Shemanarev).
