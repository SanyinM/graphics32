# Multi-threaded VPR renderer

`Source/GR32_Polygons.MT.pas`: `TPolygonRenderer32VPRMT`, `TPolygonRenderer32LCDMT`, `TPolygonRenderer32LCD2MT`.

`Source/GR32_Polygons.Threading.pas`: the thread pool and the base class `TCustomPolygonRenderer32MT` (`BeginDraw`/`EndDraw` and the settings).

Uses the same rasterizer as `TPolygonRenderer32VPR`, so the result is pixel identical. Only the work is divided between threads.

## Usage

```pascal
Renderer.BeginDraw;
try
  // PolyPolygonFS calls only record the polygons
finally
  Renderer.EndDraw; // renders them with several threads
end;
```

Without `BeginDraw`/`EndDraw` each polygon is rendered immediately, like `TPolygonRenderer32VPR`.

While a batch is active:
- call `Flush` before using the bitmap in any other way;
- don't change or free a filler used by a recorded polygon;
- fillers (and their samplers) must be thread safe;
- different fillers must not share a sampler or a `TColor32LookupTable`.

## How a batch is rendered

1. **Record** (`PolyPolygonFS`): clip and copy the points, save color, filler and modes, update the statistics (vertices, edge rows, area). Flush early if the batch has too many polygons or needs too much memory.
2. **Decide** (`Flush`): estimate the work (`EstimateWork`). Small batch: one thread (`RenderSerial`).
3. **Prepare** (all threads): take 2 polygons at a time and divide them into scanlines (`BuildScanLines`).
4. **Bands**: the thread that prepares the last polygon divides the bitmap into bands of 16 rows and lists the polygons of each band, in drawing order (`BuildBands`).
5. **Render** (all threads): take one band at a time and render its polygons in drawing order.
6. **Finish**: release the memory, call `Bitmap.Changed` once.

```
+----------------------+
|  A A A     B B       |  band 0: A, B   <- thread 1
+----------------------+
|   C C C    B B       |  band 1: B, C   <- thread 2
+----------------------+
```

No two threads write the same row, and the order within a row is kept, so the result is the same as with one thread. The threads share only a few counters (atomic operations, no locks). There is one barrier per batch, between steps 4 and 5.

## Details

- **Memory**: each thread has its own arena (the memory manager is slow with several threads). The blocks come from a shared pool, which is trimmed to `MaxMemory` after each batch.
- **Threads**: own thread pool (starts faster than `TParallel.For`). `TParallel.For` is used if another renderer is using the pool. FPC: always one thread.
- **Waiting**: spin with `PAUSE` for a limited time, then `TThread.Yield` or sleep:

  | Wait | Spin |
  |---|---|
  | idle pool thread (`WaitForJob`) | 50 µs, then sleep |
  | caller waits for the threads (`WaitWhileNonZero`) | 400 µs |
  | worker waits for the bands (`WaitForFlag`) | 40 µs |

- **Rounding mode**: each thread sets round-down itself (the RTL functions are not thread safe).
- **Exceptions**: the first one is re-raised by `Flush` after all threads have finished.

## Properties

| Property | Default | |
|---|---|---|
| `ThreadCount` | 0 | 0 = number of processors |
| `BandHeight` | 16 | rows per band |
| `MaxBatchSize` | 16384 | polygons per batch |
| `MaxMemory` | 128 | MB, 0 = no limit |
| `MinParallelPixels` | -1 | -1 = automatic, 0 = always threads |
| `UseThreadPool` | True | own pool instead of `TParallel.For` |
