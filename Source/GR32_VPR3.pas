unit GR32_VPR3;

(* ***** BEGIN LICENSE BLOCK *****
 * Version: MPL 1.1 or LGPL 2.1 with linking exception
 *
 * The contents of this file are subject to the Mozilla Public License Version
 * 1.1 (the "License"); you may not use this file except in compliance with
 * the License. You may obtain a copy of the License at
 * http://www.mozilla.org/MPL/
 *
 * Software distributed under the License is distributed on an "AS IS" basis,
 * WITHOUT WARRANTY OF ANY KIND, either express or implied. See the License
 * for the specific language governing rights and limitations under the
 * License.
 *
 * Alternatively, the contents of this file may be used under the terms of the
 * Free Pascal modified version of the GNU Lesser General Public License
 * Version 2.1 (the "FPC modified LGPL License"), in which case the provisions
 * of this license are applicable instead of those above.
 * Please see the file LICENSE.txt for additional information concerning this
 * license.
 *
 * The Original Code is Vectorial Polygon Rasterizer 3 for Graphics32
 *
 * The Initial Developer of the Original Code is
 * SanyinM <sanyin@live.com>
 *
 * Portions created by the Initial Developer are Copyright (C) 2026
 * the Initial Developer. All Rights Reserved.
 *
 * ***** END LICENSE BLOCK ***** *)

interface

{$include GR32.inc}

uses
  GR32,
  GR32_VPR,
  GR32.VPR3.Types;

//------------------------------------------------------------------------------
//
//      How it works
//
//------------------------------------------------------------------------------
(*
  Same principle as GR32_VPR: The coverage is the cumulative sum of what the edges
  add to a row. But here the edges go straight into the row buffer, without any
  lists of line segments.

  1. Copy the points to a flat array and get the bounds (TVPR3PolygonList.Add).

  2. Split the polygon into bands of 32 rows. The buffer holds one band, one value
     per pixel, all zero at the start. Larger polygons have a list with the top and
     bottom of every 16 edges, to skip the ones in other bands (CalcRanges).

  3. Split the edges into rows and pixels (AddEdges). DY is the height of the part
     inside a pixel, negative if it goes up. M is the average position, 0..1.

        Row[X]     := Row[X]     + DY * (1 - M);
        Row[X + 1] := Row[X + 1] + DY * M;

     Summed from the left this gives the coverage:

        Edge                 /
        Pixels       |    | /  |    |    |         DY = 1, M = 0.4
        Values         0   0.6  0.4   0
        Sum            0   0.6   1    1

  4. Mark the touched blocks in a map. One byte per block of 8 pixels.

  5. Sum the rows (RenderBand). Only marked blocks are summed and cleared. All
     pixels between two marked blocks have the same coverage, nearly always a whole
     number (the winding number). Zero is skipped, the rest is a solid span with a
     single value. It's not a whole number when a horizontal edge passes there, e.g.
     at the top of a rectangle. Then the pixels are stored like the others.

     Nothing is drawn until the whole band has been summed (or the buffer is full).
     Alpha is then calculated with a single call, and the spans are blended one after
     the other. Most spans are short, so doing all this span by span takes longer than
     the pixels.

  6. The buffer is all zeros again, ready for the next band or polygon.

  An upright rectangle with a solid color doesn't need the buffer, its spans are made
  directly from the coordinates (RenderRect). Same for rows with vertical edges only, e.g.
  all rows of a frame, or the middle of a rounded rectangle (RenderVertical).

  The polygon isn't clipped. Edges outside the clip rect are moved to its border,
  only their height matters there (AddOutsideEdge).

  A row always gets the same result, however the bands are split. So the bands can
  be rendered in any order, by any thread. One rasterizer per thread.
*)

//------------------------------------------------------------------------------
// References:
//
// New code, but the ideas are from:
//
// [1] Cumulative sum of the coverage: GR32_VPR
//     Mattias Andersson
//
// [2] Adding the edges directly to the buffer: font-rs
//     Raph Levien
//     https://github.com/raphlinus/font-rs
//
// [3] A map of the pixels touched by edges: Blend2D
//     Petr Kobalicek, Fabian Yzerman
//     https://blend2d.com
//
// [4] High-performance 2D graphics rendering on the CPU using sparse strips
//     Laurenz Stampfl, Master Thesis, ETH Zurich, 2025
//
// Exact area calculation: LibArt (Raph Levien), FreeType and Anti-Grain Geometry
// (Maxim Shemanarev)
//------------------------------------------------------------------------------

const
  VPR3BandHeight = 32;                  // Rows per band
  CacheLineSize = 64;

type
  PFloatPointArray = GR32.PFloatPointArray;

  // Polygons with a faster way to calculate some or all rows
  TVPR3PolygonKind = (
    pkNormal,
    pkRect,                             // Upright rectangle (same as Bounds), see RenderRect
    pkThin,                             // Has rows with only two edges that are close together, see FindThinRows
    pkVertical                          // Has rows with vertical edges only, see FindVerticalRows
  );

  // A polygon in a TVPR3PolygonList
  PVPR3Polygon = ^TVPR3Polygon;
  TVPR3Polygon = record
    Left, Top: Integer;                 // In pixels, clipped
    Width, Height: Integer;
    FirstPoint: Integer;
    PointCount: Integer;
    FirstContour: Integer;
    ContourCount: Integer;
    Clipped: Boolean;                   // Partly outside the clip rect
    Bounds: TFloatRect;                 // Clipped
    Kind: TVPR3PolygonKind;             // The next ones are only valid for these kinds
    RectDirection: Integer;             // pkRect: 1 or -1
    ThinTop, ThinBottom: Integer;       // pkThin and pkVertical: These rows
    FirstVertical, VerticalCount: Integer;
    ThinLine: Integer;
    ThinScale: Single;                  // 0 = these rows are not treated differently, see SetThinScale
    FirstRange: Integer;                // -1 = none, see AddRanges
  end;

  TVPR3Contour = record
    EdgeCount: Integer;
    // The bits of a Single like in TVPR3Range, but not relative to the polygon. Negative
    // values are 0.
    Top, Bottom: Integer;
    Clipped: LongBool;                  // Partly outside the clip rect
  end;

  // Relative to the polygon
  PVPR3VerticalEdge = ^TVPR3VerticalEdge;
  TVPR3VerticalEdge = record
    Column: Integer;
    Left, Right: Single;                // Added to the coverage of Column, and of the pixels after it
    Top, Bottom: Single;
  end;

  // Polygons, all in the same arrays
  TVPR3PolygonList = class
  private
    FPoints: PFloatPointArray;          // First point of a contour = last point
    FPointCount: Integer;
    FPointCapacity: Integer;
    FContours: array of TVPR3Contour;
    FContourCount: Integer;
    FRanges: array of TVPR3Range;
    FRangeCount: Integer;
    FThinLines: array of TVPR3ThinLine;
    FThinLineCount: Integer;
    FVerticalEdges: array of TVPR3VerticalEdge;
    FVerticalCount: Integer;
    procedure AddRanges(var Polygon: TVPR3Polygon);
    procedure AddThinLine(var Polygon: TVPR3Polygon; const Edges: array of Integer; ColumnCount: Integer;
      Error: Single);
    procedure FindThinRows(var Polygon: TVPR3Polygon; const ClipRect: TFloatRect);
{$ifndef VPR3_OMIT_FAST_VERTICAL_ROWS}
    procedure FindVerticalRows(var Polygon: TVPR3Polygon);
{$endif}
    procedure Grow(PointCount, ContourCount: Integer);
  public
    destructor Destroy; override;

    procedure Clear;
    // Undo the last Add
    procedure Remove(const Polygon: TVPR3Polygon);
    // False = nothing to render. ScaleX is for the points only, not for ClipRect.
    function Add(const Points: TArrayOfArrayOfFloatPoint; const ClipRect: TFloatRect;
      out Polygon: TVPR3Polygon; ScaleX: Single = 1): Boolean;

    property PointCount: Integer read FPointCount;
    property PointCapacity: Integer read FPointCapacity;
  end;

  // Part of a row
  TVPR3Span = record
    X, Y, Count: Integer;
    Values: PSingle;                    // One value for all pixels if Count < 0
  end;
  PVPR3Span = ^TVPR3Span;

  // For solid colors: Many spans at once, much faster than one by one.
  // Span and Values (also Span.Values) point to temporary memory of the rasterizer. They
  // are only valid during the call, the next call overwrites them. Copy what you need.
  TVPR3SpansProc = procedure(Data: Pointer; Span: PVPR3Span; SpanCount: Integer; Values: PSingleArray;
    ValueCount: Integer);

  // Not thread safe, use one per thread
  TVPR3Rasterizer = class
  private
    FBuffer: PVPR3Buffer;
    FBufferMemory: Pointer;
    FThin: PVPR3Thin;                   // Stored after FBuffer
    FValues: PByte;                     // All zero between calls
    FValuesMemory: Pointer;
    FValuesSize: NativeInt;
    FMap: PByte;                        // All zero between calls
    FMapMemory: Pointer;
    FMapSize: NativeInt;
    FRow: PSingleArray;                 // Coverage of the spans, one after the other
    FRowMemory: Pointer;
    FRowSize: NativeInt;
    FSpans: PVPR3Span;                  // Stored after FRuns
    FRuns: PInteger;                    // Runs of a row, stored after FRow
    FMaxValueCount: Integer;
    FActive: Boolean;
    FList: TVPR3PolygonList;
{$HINTS OFF}
    FPadding: array[0..CacheLineSize - 1] of Byte; // False sharing
{$HINTS ON}
    procedure ClearBuffers;
    procedure SetupBand(const Polygon: TVPR3Polygon; Row, RowCount, Block, Width: Integer);
    procedure AddContours(List: TVPR3PolygonList; const Polygon: TVPR3Polygon; Top, Bottom: Single);
{$ifndef VPR3_OMIT_FAST_RECTS}
    procedure RenderRect(const Polygon: TVPR3Polygon; FirstRow, LastRow: Integer; Data: Pointer;
      const RenderSpans: TVPR3SpansProc);
{$endif}
{$ifndef VPR3_OMIT_FAST_VERTICAL_ROWS}
    procedure RenderVertical(List: TVPR3PolygonList; const Polygon: TVPR3Polygon; FirstY, LastY: Integer;
      const RenderSpan: TRenderSpanProc; Data: Pointer; const RenderSpans: TVPR3SpansProc);
{$endif}
    procedure RenderPart(List: TVPR3PolygonList; const Polygon: TVPR3Polygon; FirstY, LastY: Integer;
      const RenderSpan: TRenderSpanProc; Data: Pointer; const RenderSpans: TVPR3SpansProc);
    procedure RenderThin(List: TVPR3PolygonList; const Polygon: TVPR3Polygon; FirstY, LastY: Integer;
      const RenderSpan: TRenderSpanProc; Data: Pointer; const RenderSpans: TVPR3SpansProc);
    procedure RenderBand(const Polygon: TVPR3Polygon; RowCount: Integer; const RenderSpan: TRenderSpanProc; Data: Pointer;
      const RenderSpans: TVPR3SpansProc);
  public
    constructor Create;
    destructor Destroy; override;

    // Allocate the buffers in advance, for polygons up to this size. Optional.
    procedure Reserve(Width, RowCount: Integer);
    // Largest ValueCount passed to RenderSpans, see Reserve
    property MaxValueCount: Integer read FMaxValueCount;

    // Max VPR3BandHeight rows
    procedure RenderRows(List: TVPR3PolygonList; const Polygon: TVPR3Polygon; FirstY, LastY: Integer;
      const RenderSpan: TRenderSpanProc; Data: Pointer; const RenderSpans: TVPR3SpansProc = nil);

    // The whole polygon
    procedure RenderPolygon(List: TVPR3PolygonList; const Polygon: TVPR3Polygon; const RenderSpan: TRenderSpanProc;
      Data: Pointer; const RenderSpans: TVPR3SpansProc = nil);

    procedure RenderPolyPolygon(const Points: TArrayOfArrayOfFloatPoint; const ClipRect: TFloatRect;
      const RenderSpan: TRenderSpanProc; Data: Pointer = nil; const RenderSpans: TVPR3SpansProc = nil);
  end;

//------------------------------------------------------------------------------
//------------------------------------------------------------------------------
//------------------------------------------------------------------------------

// Optional, allows faster rendering of thin lines. Scale: The coverage will be multiplied by this
// and rounded, normally the alpha of the color. The result of the rounding is always the same as
// without the faster way.
procedure SetThinScale(var Polygon: TVPR3Polygon; Scale: Single);


implementation

uses
  SysUtils,
  Math,
  GR32_LowLevel,
  GR32_Bindings,
  GR32.VPR3.Pascal,
  GR32.VPR3.SSE2;

{$RANGECHECKS OFF}
{$OVERFLOWCHECKS OFF}
{$POINTERMATH ON}
{$if (not defined(FPC)) and defined(TARGET_x64)}
  {$EXCESSPRECISION OFF}
{$ifend}

// The x64 code needs the Windows calling convention
{$if (not defined(PUREPASCAL)) and (not defined(OMIT_SSE2)) and (defined(MSWINDOWS))}
  {$define VPR3_SSE2}
{$ifend}

// Some shapes have a faster way to calculate the coverage. All of them are enabled by default.
// These defines only disable the faster way, the shapes are then rendered like all others:
//
//   VPR3_OMIT_FAST_RECTS               Upright rectangles, see RenderRect
//   VPR3_OMIT_FAST_VERTICAL_ROWS       Frames, the middle of rounded rectangles, see RenderVertical
//   VPR3_OMIT_FAST_THIN_LINES          Thin lines, see RenderThin

const
  // Render the spans if there are more than this. The values should fit in the L1 cache.
  MaxValues = 4096;
  MaxSpans = 512;
  // See FindVerticalRows: At least MinVerticalRows + PointCount / 4 rows
  MaxVerticalPoints = 128;
  MinVerticalRows = 24;
  // At least one edge as high as this
  MinVerticalEdge = 8;
  // Fewer equal rows are calculated like all others
  MinEqualRows = 4;
  // See FindThinRows
  MaxThinPoints = 40;
  ThinMinRows = 24;
  ThinMaxWidth = 48;
  ThinMaxSlope = 16;
  // Polygons with a few points, and at least this wide: Only the columns with edges in a band
  MaxNarrowPoints = 16;
  MinNarrowWidth = 256;
  // Pixels below this are cut off at the ends of a span. Alpha would be 0 anyway.
  MinCoverage = 1 / 1024;

  // AddEdges_SSE2 does four rows at a time and can write zeros below the band...
  ExtraRows = 3;
  // ...and to the right of it
  ExtraColumns = 4;

  // Free the points above this. Not too low, allocating them for each batch is slow.
  MaxMemorySize = 16 * 1024 * 1024;

//------------------------------------------------------------------------------
//
//      Binding delegates
//
//------------------------------------------------------------------------------
var
  // Copy a contour and update the bounds. The copy starts with the last point.
  CopyContour: procedure(Src, Dst: PFloatPoint; Count: Integer; var Bounds: TBounds);

  // Add Count edges to the band: P[0]..P[1], P[1]..P[2], ...
  AddEdges: procedure(Buffer: PVPR3Buffer; P: PFloatPoint; Count: Integer);

  // Top and bottom of every RangeSize edges. Count: Number of points - 1.
  CalcRanges: procedure(P: PFloatPoint; Range: PVPR3Range; Count: Integer; const Bounds: TFloatRect;
  Origin: Single);

  // Cumulative sum of Count blocks. Clears Src and Map.
  SumBlocks: procedure(Src, Dst: PSingleArray; Map: PByte; Count: Integer; Sum: Single);

  // The marked blocks of a row, together with the gaps shorter than MinGapBlocks.
  // Writes First and Last + 1 of each run to Runs. Returns the end of the list.
  FindRuns: function(Map: PByte; Count: Integer; Runs: PInteger): PInteger;

  // Nearest integer, or NotSolid if the difference is more than a rounding error
  SolidWinding: function(Value: Single): Integer;

  // Copy a contour without the points that are not needed. Src = Dst is ok.
  // Count: Number of edges. Returns the last point written.
  CopyNeeded: function(Src, Dst: PFloatPoint; Count: Integer; const Bounds: TFloatRect): PFloatPoint;

  // Coverage of rows with two edges. nil if there is no fast version: Then these rows are not
  // treated differently.
  // Define VPR3_OMIT_FAST_THIN_LINES to disable it.
  ThinRows: procedure(Thin: PVPR3Thin; Dst: PSingle);


//------------------------------------------------------------------------------
//
//      Edges outside of the clip rect
//
//------------------------------------------------------------------------------
// Moves the parts left and right of ClipRect to the border. Same coverage inside.
// ClipRect is Polygon.Bounds, not the clip rect of the caller. With huge coordinates the
// rounding errors are huge too, and there's no memory outside the bounds.
procedure AddOutsideEdge(Buffer: PVPR3Buffer; P1, P2: PFloatPoint; const ClipRect: TFloatRect);

  procedure Add(X1, Y1, X2, Y2: Single);
  var
    P: array[0..1] of TFloatPoint;
  begin
    // Can be horizontal after rounding to single
    if (Y1 = Y2) then
      Exit;
    P[0].X := X1;
    P[0].Y := Y1;
    P[1].X := X2;
    P[1].Y := Y2;
    AddEdges(Buffer, @P[0], 1);
  end;

var
  X1, Y1, X2, Y2, K, X, Y: Double;
begin
  (*
  ** Edge that starts to the left:
  **
  **              Left
  **               |
  **       P1 *    * A
  **            \  |
  **              \|
  **               * B
  **               | \
  **               |   \
  **               |     * P2
  **
  ** P1-B still covers the pixels to the right of it, but only the height matters, so
  ** it's replaced by A-B. B-P2 is added as is.
  **
  ** Above the top and below the bottom there's nothing to cover, just cut it off.
  *)

  if (P1.Y = P2.Y) or
    ((P1.Y <= ClipRect.Top) and (P2.Y <= ClipRect.Top)) or
    ((P1.Y >= ClipRect.Bottom) and (P2.Y >= ClipRect.Bottom)) then
    Exit;

  X1 := P1.X;
  Y1 := P1.Y;
  X2 := P2.X;
  Y2 := P2.Y;
  K := (X2 - X1) / (Y2 - Y1);

  // Top and bottom
  if (Y1 < ClipRect.Top) then
  begin
    X1 := X1 + (ClipRect.Top - Y1) * K;
    Y1 := ClipRect.Top;
  end else
  if (Y1 > ClipRect.Bottom) then
  begin
    X1 := X1 + (ClipRect.Bottom - Y1) * K;
    Y1 := ClipRect.Bottom;
  end;
  if (Y2 < ClipRect.Top) then
  begin
    X2 := X2 + (ClipRect.Top - Y2) * K;
    Y2 := ClipRect.Top;
  end else
  if (Y2 > ClipRect.Bottom) then
  begin
    X2 := X2 + (ClipRect.Bottom - Y2) * K;
    Y2 := ClipRect.Bottom;
  end;

  // Completely outside
  if (X1 <= ClipRect.Left) and (X2 <= ClipRect.Left) then
  begin
    Add(ClipRect.Left, Y1, ClipRect.Left, Y2);
    Exit;
  end;
  if (X1 >= ClipRect.Right) and (X2 >= ClipRect.Right) then
  begin
    Add(ClipRect.Right, Y1, ClipRect.Right, Y2);
    Exit;
  end;

  // Start
  if (X1 < ClipRect.Left) or (X1 > ClipRect.Right) then
  begin
    if (X1 < ClipRect.Left) then
      X := ClipRect.Left
    else
      X := ClipRect.Right;
    Y := Y1 + (X - X1) / K;
    // Rounding
    if (Y < Min(Y1, Y2)) or (Y > Max(Y1, Y2)) then
      Y := Y2;
    Add(X, Y1, X, Y);
    X1 := X;
    Y1 := Y;
  end;

  // End
  if (X2 < ClipRect.Left) or (X2 > ClipRect.Right) then
  begin
    if (X2 < ClipRect.Left) then
      X := ClipRect.Left
    else
      X := ClipRect.Right;
    Y := Y2 + (X - X2) / K;
    if (Y < Min(Y1, Y2)) or (Y > Max(Y1, Y2)) then
      Y := Y1;
    Add(X, Y, X, Y2);
    X2 := X;
    Y2 := Y;
  end;

  Add(X1, Y1, X2, Y2);
end;

function IsInside(P: PFloatPoint; const ClipRect: TFloatRect): Boolean; {$IFDEF USEINLINING} inline; {$ENDIF}
begin
  Result := (P.X >= ClipRect.Left) and (P.X <= ClipRect.Right) and (P.Y >= ClipRect.Top) and (P.Y <= ClipRect.Bottom);
end;

// Most edges are inside, add as many of them as possible at once
procedure AddClippedEdges(Buffer: PVPR3Buffer; P: PFloatPoint; Count: Integer; const ClipRect: TFloatRect);
var
  Inside: Integer;
begin
  while (Count > 0) do
  begin
    Inside := 0;
    if (IsInside(P, ClipRect)) then
      while (Inside < Count) and (IsInside(P + Inside + 1, ClipRect)) do
        Inc(Inside);

    if (Inside > 0) then
    begin
      AddEdges(Buffer, P, Inside);
      Inc(P, Inside);
      Dec(Count, Inside);
    end else
    begin
      AddOutsideEdge(Buffer, P, P + 1, ClipRect);
      Inc(P);
      Dec(Count);
    end;
  end;
end;


//------------------------------------------------------------------------------
//
//      TVPR3PolygonList
//
//------------------------------------------------------------------------------
destructor TVPR3PolygonList.Destroy;
begin
  FreeMem(FPoints);
  inherited;
end;

procedure TVPR3PolygonList.Clear;
begin
  FPointCount := 0;
  FContourCount := 0;
  FRangeCount := 0;
  FThinLineCount := 0;
  FVerticalCount := 0;

  // Don't hold on to too much memory
  if (FPointCapacity > MaxMemorySize div SizeOf(TFloatPoint)) then
  begin
    FreeMem(FPoints);
    FPoints := nil;
    FPointCapacity := 0;
    FRanges := nil;
    FThinLines := nil;
    FVerticalEdges := nil;
  end;
end;

procedure TVPR3PolygonList.Remove(const Polygon: TVPR3Polygon);
begin
  FPointCount := Polygon.FirstPoint;
  FContourCount := Polygon.FirstContour;
  if (Polygon.FirstRange >= 0) then
    FRangeCount := Polygon.FirstRange;
  if (Polygon.Kind = pkVertical) then
    FVerticalCount := Polygon.FirstVertical
  else
  if (Polygon.Kind = pkThin) then
    FThinLineCount := Polygon.ThinLine;
end;

procedure TVPR3PolygonList.Grow(PointCount, ContourCount: Integer);
begin
  if (PointCount > FPointCapacity) then
  begin
    PointCount := Max(PointCount, FPointCapacity * 2);
    PointCount := Max(PointCount, 256);
    ReallocMem(FPoints, PointCount * SizeOf(TFloatPoint));
    FPointCapacity := PointCount;
  end;
  if (ContourCount > Length(FContours)) then
    SetLength(FContours, Max(ContourCount, Max(16, Length(FContours) * 2)));
end;

procedure TVPR3PolygonList.AddRanges(var Polygon: TVPR3Polygon);
var
  Count: Integer;
begin
  Count := (Polygon.PointCount + RangeSize - 1) shr RangeShift;
  if (FRangeCount + Count > Length(FRanges)) then
    SetLength(FRanges, Max(FRangeCount + Count, Length(FRanges) * 2));
  Polygon.FirstRange := FRangeCount;
  Inc(FRangeCount, Count);
  CalcRanges(@FPoints[Polygon.FirstPoint], @FRanges[Polygon.FirstRange], Polygon.PointCount - 1,
    Polygon.Bounds, Polygon.Top);
end;

// Error = limit for the rounding errors, see ThinRows
procedure TVPR3PolygonList.AddThinLine(var Polygon: TVPR3Polygon; const Edges: array of Integer; ColumnCount: Integer;
  Error: Single);
var
  Line: ^TVPR3ThinLine;
  Edge: ^TVPR3ThinEdge;
  P, P0, P1: PFloatPoint;
  i, j: Integer;
  DX, DY, K, X0, Y0, Slope, AbsK, Flat, ErrorK, FlatHeight: Single;
  SteepMask: Cardinal;
begin
  if (FThinLineCount >= Length(FThinLines)) then
    SetLength(FThinLines, Max(16, FThinLineCount * 2));
  Polygon.ThinLine := FThinLineCount;
  Line := @FThinLines[FThinLineCount];
  Inc(FThinLineCount);

  Edge := @Line.EdgeL;
  for j := 0 to 1 do
  begin
    P := @FPoints[Polygon.FirstPoint + Edges[j]];
    P0 := P;
    P1 := P + 1;
    if (P1.Y < P0.Y) then
    begin
      P0 := P1;
      P1 := P;
    end;
    // The same rounding as in AddEdges, so one operation at a time
    X0 := P0.X - Polygon.Left;
    Y0 := P0.Y - Polygon.Top;
    DX := P1.X - Polygon.Left;
    DX := DX - X0;
    DY := P1.Y - Polygon.Top;
    DY := DY - Y0;
    K := DX / DY;
    DX := Abs(DX);
    Slope := DY / Max(DX, 1E-5);

    AbsK := 0;
    Flat := 0;
    ErrorK := 0;
    FlatHeight := 0;
    SteepMask := $FFFFFFFF;
    if (DX > DY) then
    begin
      AbsK := Abs(K);
      Flat := 0.5;
      ErrorK := Slope * 1.05;
      FlatHeight := AbsK * 0.5;
      SteepMask := 0;
    end;
    for i := 0 to 3 do
    begin
      Edge.Y0[i] := Y0;
      Edge.K[i] := K;
      Edge.X0[i] := X0;
      Edge.AbsK[i] := AbsK;
      Edge.Flat[i] := Flat;
      Edge.ErrorK[i] := ErrorK;
      Edge.FlatHeight[i] := FlatHeight;
      Edge.SteepMask[i] := SteepMask;
      Edge.HalfSlope[i] := Slope * 0.5;
    end;
    Inc(Edge);
  end;
  for i := 0 to 3 do
    Line.Error[i] := Error;
  Line.Columns := ColumnCount * 16;
end;

// If only the two highest edges go through some rows, and they are close together, RenderThin can
// do these rows. Typical for lines, also with round ends.
procedure TVPR3PolygonList.FindThinRows(var Polygon: TVPR3Polygon; const ClipRect: TFloatRect);
const
  MaxSize = 8192;                       // Larger edges are not exact enough
  Tolerance = 1 / 1024;
  Margin = 1 / 64;                      // Distance to the ends of the edges
var
  P: PFloatPoint;
  i, j, Count, First, Last, ColumnCount: Integer;
  Edges: array[0..1] of Integer;
  X, K: array[0..1] of Double;
  H, Height0, Height1, Top, Bottom, DX, DY, Limit, Width0, Width1, Y: Double;

  // The edge has to stay on one side of Limit, leave out the other rows
  function CutRows(Edge: Integer; Right: Boolean): Boolean;
  var
    D0, D1: Double;
  begin
    Result := False;
    D0 := X[Edge] - Limit;
    D1 := D0 + (Last - First) * K[Edge];
    if (Right) then
    begin
      D0 := -D0;
      D1 := -D1;
    end;
    if (D0 < 0) and (D1 < 0) then
      Exit;
    if (D0 < 0) or (D1 < 0) then
    begin
      Y := First + (Limit - X[Edge]) / K[Edge];
      if (D0 < 0) then
      begin
        i := RoundUp(Y) - First;
        Inc(First, i);
        X[0] := X[0] + i * K[0];
        X[1] := X[1] + i * K[1];
      end else
        Last := RoundDown(Y);
    end;
    Result := (Last - First >= ThinMinRows - 1);
  end;

begin
  if (not Assigned(ThinRows)) then
    Exit;
  Count := Polygon.PointCount - 1;
  if (Polygon.Width > MaxSize) then
    Exit;

  // The two highest edges
  P := @FPoints[Polygon.FirstPoint];
  Height0 := 0;
  Height1 := 0;
  Edges[0] := 0;
  Edges[1] := 0;
  for i := 0 to Count - 1 do
  begin
    H := Abs(P[i + 1].Y - P[i].Y);
    if (H > Height0) then
    begin
      Edges[1] := Edges[0];
      Height1 := Height0;
      Edges[0] := i;
      Height0 := H;
    end else
    if (H > Height1) then
    begin
      Edges[1] := i;
      Height1 := H;
    end;
  end;
  if (Height1 < ThinMinRows) or (Height0 > MaxSize) then
    Exit;

  // The rows both of them go through
  Top := ClipRect.Top;
  Bottom := ClipRect.Bottom;
  for j := 0 to 1 do
  begin
    i := Edges[j];
    if (P[i].Y < P[i + 1].Y) then
    begin
      if (P[i].Y > Top) then
        Top := P[i].Y;
      if (P[i + 1].Y < Bottom) then
        Bottom := P[i + 1].Y;
    end else
    begin
      if (P[i + 1].Y > Top) then
        Top := P[i + 1].Y;
      if (P[i].Y < Bottom) then
        Bottom := P[i].Y;
    end;
  end;
  if (Bottom - Top < ThinMinRows) then
    Exit;

  First := RoundUp(Top + Margin);
  Last := RoundDown(Bottom - Margin);   // Not included
  for j := 0 to 1 do
  begin
    i := Edges[j];
    DX := P[i + 1].X - P[i].X;
    DY := P[i + 1].Y - P[i].Y;
    // AddEdges would cut edges that are partly outside
    if (Abs(DX) > ThinMaxSlope * Abs(DY)) or (not IsInside(P + i, Polygon.Bounds)) or
      (not IsInside(P + i + 1, Polygon.Bounds)) then
      Exit;
    K[j] := DX / DY;
    X[j] := P[i].X + (First - P[i].Y) * K[j];
  end;
  if (X[0] + (Last - First) * 0.5 * K[0] > X[1] + (Last - First) * 0.5 * K[1]) then
  begin
    H := X[0];
    X[0] := X[1];
    X[1] := H;
    H := K[0];
    K[0] := K[1];
    K[1] := H;
    i := Edges[0];
    Edges[0] := Edges[1];
    Edges[1] := i;
  end;
  Width0 := X[1] - X[0];
  Width1 := Width0 + (Last - First) * (K[1] - K[0]);
  // Edges that cross each other, or too far apart
  if (Width0 < -Tolerance) or (Width1 < -Tolerance) or (Width0 > ThinMaxWidth) or (Width1 > ThinMaxWidth) then
    Exit;

  // Other edges in these rows
  for i := 0 to Count - 1 do
    if ((P[i].Y < Bottom) or (P[i + 1].Y < Bottom)) and ((P[i].Y > Top) or (P[i + 1].Y > Top)) and
      (i <> Edges[0]) and (i <> Edges[1]) then
      Exit;

  // The same number of pixels in all rows, always enough. A multiple of four.
  H := Abs(K[0]);
  if (Abs(K[1]) > H) then
    H := Abs(K[1]);
  ColumnCount := (RoundDown(Max(Width0, Width1) + H) + 2 + 3) and (not 3);

  // Only the rows that are completely inside, including the empty pixels after the right edge
  Limit := ClipRect.Left;
  if (not CutRows(0, False)) then
    Exit;
  Limit := ClipRect.Right - ColumnCount;
  if (not CutRows(0, True)) then
    Exit;

  Polygon.Kind := pkThin;
  Polygon.ThinTop := First;
  Polygon.ThinBottom := Last;
  // Each pixel is the sum of some values up to the size in the inner parentheses
  AddThinLine(Polygon, Edges, ColumnCount, (16 + 3 * (Max(Width0, Width1) + H + 2)) / (1 shl 24));
end;

{$ifndef VPR3_OMIT_FAST_VERTICAL_ROWS}
// The largest part without slanted edges, all rows if there are none. Horizontal edges don't
// change the coverage. The vertical edges go to a list, sorted by X.
procedure TVPR3PolygonList.FindVerticalRows(var Polygon: TVPR3Polygon);
var
  i, j, Count, Column: Integer;
  P: PFloatPoint;
  First, Edge: PVPR3VerticalEdge;
  Top, Bottom, MinHeight, X, Y0, Y1, D: Single;
begin
  MinHeight := MinVerticalRows + Polygon.PointCount div 4;
  Top := Polygon.Bounds.Top;
  Bottom := Polygon.Bounds.Bottom;
  if (Bottom - Top < MinHeight) then
    Exit;

  // Most polygons don't have a long vertical edge, e.g. ellipses. Compare the bits, faster on x86.
  P := @FPoints[Polygon.FirstPoint];
  i := Polygon.PointCount - 1;
  while (i > 0) and ((PInteger(@P.X)^ <> PInteger(@PFloatPoint(P + 1).X)^) or
    (Abs(P.Y - PFloatPoint(P + 1).Y) < MinVerticalEdge)) do
  begin
    Inc(P);
    Dec(i);
  end;
  if (i = 0) then
    Exit;

  if (FVerticalCount + Polygon.PointCount > Length(FVerticalEdges)) then
    SetLength(FVerticalEdges, Max(FVerticalCount + Polygon.PointCount, Length(FVerticalEdges) * 2));
  First := @FVerticalEdges[FVerticalCount];
  Count := 0;
  P := @FPoints[Polygon.FirstPoint];
  for i := Polygon.FirstContour to Polygon.FirstContour + Polygon.ContourCount - 1 do
  begin
    for j := 1 to FContours[i].EdgeCount do
    begin
      X := P.X;
      Y0 := P.Y;
      Inc(P);
      Y1 := P.Y;
      D := 1;
      if (Y0 > Y1) then
      begin
        D := -1;
        Y1 := Y0;
        Y0 := P.Y;
      end;
      if (Y0 = Y1) or (Y1 <= Top) or (Y0 >= Bottom) then
        continue;

      if (X <> P.X) then
      begin
        // Slanted, keep the larger part
        if (Y0 - Top > Bottom - Y1) then
          Bottom := Y0
        else
          Top := Y1;
        if (Bottom - Top < MinHeight) then
          Exit;
        continue;
      end;

      X := EnsureRange(X, Polygon.Bounds.Left, Polygon.Bounds.Right) - Polygon.Left;
      Column := Truncate(X);
      X := X - Column;
      Edge := First + Count;
      Inc(Count);
      while (Edge <> First) and (PVPR3VerticalEdge(Edge - 1).Column > Column) do
      begin
        Edge^ := PVPR3VerticalEdge(Edge - 1)^;
        Dec(Edge);
      end;
      Edge.Column := Column;
      Edge.Left := D * (1 - X);
      Edge.Right := D * X;
      Edge.Top := Max(Y0, Top) - Polygon.Top;
      Edge.Bottom := Min(Y1, Bottom) - Polygon.Top;
    end;
    Inc(P);
  end;
  if (Count = 0) then
    Exit;

  // A row that is cut by a slanted edge doesn't count
  Polygon.ThinTop := Polygon.Top;
  if (Top > Polygon.Bounds.Top) then
    Polygon.ThinTop := RoundUp(Top);
  Polygon.ThinBottom := Polygon.Top + Polygon.Height;
  if (Bottom < Polygon.Bounds.Bottom) then
    Polygon.ThinBottom := RoundDown(Bottom);
  Polygon.Kind := pkVertical;
  Polygon.FirstVertical := FVerticalCount;
  Polygon.VerticalCount := Count;
  Inc(FVerticalCount, Count);
end;
{$endif}

{$ifndef VPR3_OMIT_FAST_RECTS}
// 0 = not an upright rectangle, otherwise the sign of the coverage
function GetRectDirection(const P: TArrayOfFloatPoint): Integer;
begin
  Result := 0;
  if (Length(P) <> 4) and ((Length(P) <> 5) or (P[4].X <> P[0].X) or (P[4].Y <> P[0].Y)) then
    Exit;

  if (P[0].X = P[1].X) and (P[1].Y = P[2].Y) and (P[2].X = P[3].X) and (P[3].Y = P[0].Y) then
    Result := 1
  else
  if (P[0].Y = P[1].Y) and (P[1].X = P[2].X) and (P[2].Y = P[3].Y) and (P[3].X = P[0].X) then
    Result := -1;
  if ((P[2].X > P[0].X) <> (P[2].Y > P[0].Y)) then
    Result := -Result;
end;
{$endif}

function TVPR3PolygonList.Add(const Points: TArrayOfArrayOfFloatPoint; const ClipRect: TFloatRect;
  out Polygon: TVPR3Polygon; ScaleX: Single): Boolean;
var
  i, Count, PointCount: Integer;
  Bounds: TBounds;
  MinX, MinY, MaxX, MaxY: Single;
  First, Last: PFloatPoint;
  Contour: ^TVPR3Contour;
  MaxHeight: Single;
begin
  Result := False;
  MaxHeight := 0;

  PointCount := FPointCount;
  for i := 0 to High(Points) do
    Inc(PointCount, Length(Points[i]) + 1);
  if (PointCount > FPointCapacity) or (FContourCount + Length(Points) > Length(FContours)) then
    Grow(PointCount, FContourCount + Length(Points));

  for i := 0 to 3 do
  begin
    Bounds.Scale[i] := 1;
    Bounds.Sum[i] := 0;
  end;
  Bounds.Scale[0] := ScaleX;
  Bounds.Scale[2] := ScaleX;

  Polygon.FirstPoint := FPointCount;
  Polygon.FirstContour := FContourCount;
  Polygon.ContourCount := 0;
  PointCount := 0;
  MinX := MaxSingle;
  MinY := MaxSingle;
  MaxX := -MaxSingle;
  MaxY := -MaxSingle;
  for i := 0 to High(Points) do
  begin
    Count := Length(Points[i]);
    if (Count < 3) then
      continue; // Nothing inside

    First := @FPoints[FPointCount + PointCount];
    CopyContour(@Points[i][0], First, Count, Bounds);

    // Min and Max are slow, they check for NaN
    if (Bounds.Rect.Left < MinX) then
      MinX := Bounds.Rect.Left;
    if (Bounds.Rect.Top < MinY) then
      MinY := Bounds.Rect.Top;

    // Completely outside
    if (Bounds.Rect.Right <= ClipRect.Left) or (Bounds.Rect.Left >= ClipRect.Right) or
      (Bounds.Rect.Bottom <= ClipRect.Top) or (Bounds.Rect.Top >= ClipRect.Bottom) then
      continue;

    // Not left and top, moving the origin would change the rounding
    if (Bounds.Rect.Right > MaxX) then
      MaxX := Bounds.Rect.Right;
    if (Bounds.Rect.Bottom > MaxY) then
      MaxY := Bounds.Rect.Bottom;

    // Partly outside
    Contour := @FContours[FContourCount + Polygon.ContourCount];
    Contour.Clipped := (Bounds.Rect.Left < ClipRect.Left) or (Bounds.Rect.Right > ClipRect.Right) or
      (Bounds.Rect.Top < ClipRect.Top) or (Bounds.Rect.Bottom > ClipRect.Bottom);
    if (Contour.Clipped) then
    begin
      Last := CopyNeeded(First, First, Count, ClipRect);
      Count := (PByte(Last) - PByte(First)) div SizeOf(TFloatPoint);
      if (Count <= 1) then
        continue;
    end;

    if (Bounds.Rect.Bottom - Bounds.Rect.Top > MaxHeight) then
      MaxHeight := Bounds.Rect.Bottom - Bounds.Rect.Top;

    Contour.EdgeCount := Count;
    Contour.Top := PInteger(@Bounds.Rect.Top)^;
    if (Contour.Top < 0) then
      Contour.Top := 0;
    Contour.Bottom := PInteger(@Bounds.Rect.Bottom)^;
    if (Contour.Bottom < 0) then
      Contour.Bottom := 0;
    Inc(Polygon.ContourCount);
    Inc(PointCount, Count + 1);
  end;
  Polygon.PointCount := PointCount;
  if (PointCount = 0) then
    Exit;

  // NaN or infinity in one of the points, can't render that. Test the bits,
  // FPC replaces "not (NaN <= X)" with "NaN > X".
  for i := 0 to 3 do
    if (PInteger(@Bounds.Sum[i])^ and $7F800000 = $7F800000) then
      Exit;

  Polygon.Clipped := (MinX < ClipRect.Left) or (MinY < ClipRect.Top) or (MaxX > ClipRect.Right) or (MaxY > ClipRect.Bottom);
  if (Polygon.Clipped) then
  begin
    MinX := Max(MinX, ClipRect.Left);
    MinY := Max(MinY, ClipRect.Top);
    MaxX := Min(MaxX, ClipRect.Right);
    MaxY := Min(MaxY, ClipRect.Bottom);
  end;
  if (MinX >= MaxX) or (MinY >= MaxY) then
    Exit;

  Polygon.Bounds.Left := MinX;
  Polygon.Bounds.Top := MinY;
  Polygon.Bounds.Right := MaxX;
  Polygon.Bounds.Bottom := MaxY;
  Polygon.Left := RoundDown(MinX);
  Polygon.Top := RoundDown(MinY);
  Polygon.Width := RoundUp(MaxX) - Polygon.Left;
  Polygon.Height := RoundUp(MaxY) - Polygon.Top;

  Polygon.Kind := pkNormal;
  Polygon.ThinScale := 0;
  if (Polygon.PointCount <= MaxVerticalPoints) then
  begin
{$ifndef VPR3_OMIT_FAST_RECTS}
    if (Length(Points) = 1) and (Polygon.PointCount <= 6) then
    begin
      Polygon.RectDirection := GetRectDirection(Points[0]);
      if (Polygon.RectDirection <> 0) then
        Polygon.Kind := pkRect;
    end;
{$endif}
    // Most polygons are too low
    if (Polygon.Height >= ThinMinRows) and (Polygon.Kind = pkNormal) then
    begin
{$ifndef VPR3_OMIT_FAST_VERTICAL_ROWS}
      FindVerticalRows(Polygon);
{$endif}
      if (Polygon.Kind = pkNormal) and (Polygon.Height >= Polygon.PointCount) and (Polygon.ContourCount = 1) and
        (Polygon.PointCount <= MaxThinPoints + 1) then
        FindThinRows(Polygon, ClipRect);
    end;
  end;

  Polygon.FirstRange := -1;
  // Low contours, e.g. text, are skipped as a whole
  if (MaxHeight > VPR3BandHeight) and (Polygon.PointCount > 2 * RangeSize) then
    AddRanges(Polygon);

  Inc(FPointCount, Polygon.PointCount);
  Inc(FContourCount, Polygon.ContourCount);
  Result := True;
end;


//------------------------------------------------------------------------------
//
//      TVPR3Rasterizer
//
//------------------------------------------------------------------------------
const
  // Keep the buffers of different threads out of the same cache line
  BufferPadding = 2 * CacheLineSize;

function AlignBuffer(P: Pointer): Pointer; {$IFDEF USEINLINING} inline; {$ENDIF}
begin
  Result := Pointer((NativeUInt(P) + CacheLineSize - 1) and not NativeUInt(CacheLineSize - 1));
end;

constructor TVPR3Rasterizer.Create;
var
  i: Integer;
begin
  inherited Create;

  FBufferMemory := AllocMem(SizeOf(TVPR3Buffer) + SizeOf(TVPR3Thin) + BufferPadding);
  FBuffer := AlignBuffer(FBufferMemory);
  FThin := AlignBuffer(PByte(FBuffer) + SizeOf(TVPR3Buffer));
  for i := 0 to 3 do
  begin
    FBuffer.One[i] := 1;
    FBuffer.Half[i] := 0.5;
    FBuffer.Four[i] := 4;
    FBuffer.Ramp[i] := i;
    FBuffer.Tiny[i] := 1E-5;
    FBuffer.MinDY[i] := 1E-30;
    FBuffer.Huge[i] := 1E30;
    FBuffer.Margin[i] := 1 / 128;
    FBuffer.IntOne[i] := 1;
    FBuffer.Two[i] := 2;
    FBuffer.SlotRamp[i] := i * 4;
    FBuffer.UnusedSlots[i] := (MaxPieces + 20) * 4;
    FBuffer.AbsMask[i] := $7FFFFFFF;
    FBuffer.MiddleMask[i] := $FFFFFFFF;

    FThin.One[i] := 1;
    FThin.Half[i] := 0.5;
    FThin.Four[i] := 4;
    FThin.AbsMask[i] := $7FFFFFFF;
  end;
end;

destructor TVPR3Rasterizer.Destroy;
begin
  FreeMem(FRowMemory);
  FreeMem(FMapMemory);
  FreeMem(FValuesMemory);
  FreeMem(FBufferMemory);
  FList.Free;
  inherited;
end;

//------------------------------------------------------------------------------

procedure TVPR3Rasterizer.ClearBuffers;
begin
  if (FValuesMemory <> nil) then
    FillChar(FValuesMemory^, FValuesSize + BufferPadding, 0);
  if (FMapMemory <> nil) then
    FillChar(FMapMemory^, FMapSize + BufferPadding, 0);
end;

// Zeroed. Doesn't keep the old content.
procedure GrowBuffer(var Memory: Pointer; var Size: NativeInt; NewSize: NativeInt);
begin
  // Some extra, so it doesn't grow a little for every polygon
  if (NewSize < Size + Size div 2) then
    NewSize := Size + Size div 2;

  FreeMem(Memory);
  Memory := nil;
  Size := 0;
  Memory := AllocMem(NewSize + BufferPadding);
  Size := NewSize;
end;

procedure TVPR3Rasterizer.Reserve(Width, RowCount: Integer);
var
  Blocks: Integer;
  Size: NativeInt;
begin
  // Always a zero in the map after the last block
  Blocks := (Width + ExtraColumns + BlockSize - 1) shr BlockShift + 1;
  // Avoid rows that are a multiple of 2048 bytes apart, they compete for the same few places
  // in the L1 cache. Vertical edges were up to 20 % slower.
  if (Blocks and 63 = 0) then
    Inc(Blocks);
  FBuffer.Stride := Blocks * (BlockSize * SizeOf(Single));
  FBuffer.MapStride := Blocks;

  Size := FBuffer.Stride * (RowCount + ExtraRows);
  if (Size > FValuesSize) then
  begin
    GrowBuffer(FValuesMemory, FValuesSize, Size);
    FValues := AlignBuffer(FValuesMemory);
  end;
  // FindRuns reads up to 32 bytes past the end
  Size := FBuffer.MapStride * (RowCount + ExtraRows) + 32;
  if (Size > FMapSize) then
  begin
    GrowBuffer(FMapMemory, FMapSize, Size);
    FMap := AlignBuffer(FMapMemory);
  end;
  FMaxValueCount := MaxValues + Blocks * BlockSize;
  // Two values per run, at most one run per five blocks
  Size := FBuffer.Stride + MaxValues * SizeOf(Single) + (Blocks + 2) * SizeOf(Integer) +
    (MaxSpans + Blocks) * SizeOf(TVPR3Span);
  if (Size > FRowSize) then
  begin
    GrowBuffer(FRowMemory, FRowSize, Size);
    FRow := AlignBuffer(FRowMemory);
  end;
  FRuns := PInteger(PByte(FRow) + FBuffer.Stride + MaxValues * SizeOf(Single));
  FSpans := PVPR3Span(PByte(FRuns) + ((Blocks + 2) and (not 1)) * SizeOf(Integer));
end;

// The blocks touched by the edges in rows Top..Bottom-1 of the bitmap. An edge of a wide
// polygon, e.g. a line, is often in only a few of them.
procedure GetBandBlocks(List: TVPR3PolygonList; const Polygon: TVPR3Polygon; Top, Bottom: Single;
  out First, Last: Integer);
const
  // Nearly horizontal edges can have large rounding errors, use the whole edge
  MaxSlope = 64;
  // The clipping can move even larger ones to the other side, use the whole polygon
  MaxSize = 32768;
var
  i, j: Integer;
  P: PFloatPoint;
  X0, Y0, X1, Y1, K, X, MinX, MaxX: Single;
begin
  MinX := Polygon.Bounds.Right;
  MaxX := Polygon.Bounds.Left;
  P := @List.FPoints[Polygon.FirstPoint];
  for i := Polygon.FirstContour to Polygon.FirstContour + Polygon.ContourCount - 1 do
  begin
    for j := 1 to List.FContours[i].EdgeCount do
    begin
      if (P.Y < PFloatPoint(P + 1).Y) then
      begin
        X0 := P.X;
        Y0 := P.Y;
        Inc(P);
        X1 := P.X;
        Y1 := P.Y;
      end else
      begin
        X1 := P.X;
        Y1 := P.Y;
        Inc(P);
        X0 := P.X;
        Y0 := P.Y;
      end;
      if (Y0 >= Bottom) or (Y1 <= Top) or (Y0 = Y1) then
        continue;

      if (not (Abs(X1 - X0) < MaxSize)) or (not (Y1 - Y0 < MaxSize)) then
      begin
        First := 0;
        Last := Polygon.Width shr BlockShift;
        Exit;
      end;

      if ((Y0 < Top) or (Y1 > Bottom)) and (Abs(X1 - X0) < MaxSlope * (Y1 - Y0)) then
      begin
        K := (X1 - X0) / (Y1 - Y0);
        X := X0;
        if (Y1 > Bottom) then
          X1 := X + (Bottom - Y0) * K;
        if (Y0 < Top) then
          X0 := X + (Top - Y0) * K;
      end;
      if (X0 > X1) then
      begin
        X := X0;
        X0 := X1;
        X1 := X;
      end;
      if (X0 < MinX) then
        MinX := X0;
      if (X1 > MaxX) then
        MaxX := X1;
    end;
    Inc(P);
  end;

  // Edges outside are moved to the bounds
  if (MinX < Polygon.Bounds.Left) then
    MinX := Polygon.Bounds.Left;
  if (MinX > Polygon.Bounds.Right) then
    MinX := Polygon.Bounds.Right;
  if (MaxX > Polygon.Bounds.Right) then
    MaxX := Polygon.Bounds.Right;
  if (MaxX < MinX) then
    MaxX := MinX;

  // One more on both sides: Rounding, the pixel after the edge, and AddEdges_SSE2 can write
  // zeros up to three pixels from the edge
  First := Truncate(MinX - Polygon.Left) shr BlockShift - 1;
  if (First < 0) then
    First := 0;
  Last := Truncate(MaxX - Polygon.Left) shr BlockShift + 1;
end;

//------------------------------------------------------------------------------

procedure TVPR3Rasterizer.SetupBand(const Polygon: TVPR3Polygon; Row, RowCount, Block, Width: Integer);
var
  i: Integer;
begin
  Reserve(Width, RowCount);

  FBuffer.Origin[0] := Polygon.Left;
  FBuffer.Origin[1] := Polygon.Top;
  FBuffer.Origin[2] := Polygon.Left;
  FBuffer.Origin[3] := Polygon.Top;
  FBuffer.IntFirstRow := Row;
  FBuffer.RowCount := RowCount;
  for i := 0 to 3 do
  begin
    FBuffer.FirstRow[i] := Row;
    FBuffer.LastRow[i] := Row + RowCount;
    FBuffer.BlocksPerRow[i] := FBuffer.MapStride;
  end;
  FBuffer.BandValues := FValues - Block * (BlockSize * SizeOf(Single));
  FBuffer.BandMap := FMap - Block;
  FBuffer.Values := FBuffer.BandValues - Row * FBuffer.Stride;
  FBuffer.Map := FBuffer.BandMap - Row * FBuffer.MapStride;
end;

//------------------------------------------------------------------------------

// Edges in rows Top..Bottom-1. AddEdges ignores the others in the same contour or range.
procedure TVPR3Rasterizer.AddContours(List: TVPR3PolygonList; const Polygon: TVPR3Polygon; Top, Bottom: Single);
var
  i, Edge, First, Last: Integer;
  AbsTop, AbsBottom: Single;
  Points: PFloatPointArray;
  Contour: ^TVPR3Contour;
  Range: PVPR3Range;
begin
  Points := @List.FPoints[Polygon.FirstPoint];
  Contour := @List.FContours[Polygon.FirstContour];
  AbsTop := Polygon.Top + Top;
  AbsBottom := Polygon.Top + Bottom;
  Last := -1;
  for i := 0 to Polygon.ContourCount - 1 do
  begin
    Edge := Last + 1;
    Last := Edge + Contour.EdgeCount;

    if ((Contour.Top < PInteger(@AbsBottom)^) and (Contour.Bottom > PInteger(@AbsTop)^)) or (Polygon.Top < 0) then
    begin
      if (Polygon.FirstRange >= 0) then
      begin
        while (Edge < Last) do
        begin
          First := Edge;
          Range := @List.FRanges[Polygon.FirstRange + Edge shr RangeShift];
          Edge := Min((Edge or (RangeSize - 1)) + 1, Last);
          if (Range.Top < PInteger(@Bottom)^) and (Range.Bottom > PInteger(@Top)^) then
            if (Range.Clipped <> 0) then
              AddClippedEdges(FBuffer, @Points[First], Edge - First, Polygon.Bounds)
            else
              AddEdges(FBuffer, @Points[First], Edge - First);
        end;
      end else
      if (Contour.Clipped) then
        AddClippedEdges(FBuffer, @Points[Edge], Last - Edge, Polygon.Bounds)
      else
        AddEdges(FBuffer, @Points[Edge], Last - Edge);
    end;
    Inc(Contour);
  end;
end;

//------------------------------------------------------------------------------

// Fillers and LCD. Only the visible pixels, other pixels matter for some fillers
// (TClearPolygonFiller).
procedure RenderVisible(const Span: TVPR3Span; const RenderSpan: TRenderSpanProc; Data: Pointer);
const
  // Abs(Value) >= MinCoverage. Positive floats sort like integers, faster on x86.
  AbsMask = $7FFFFFFF;
  MinBits = $3A800000;                  // MinCoverage as Single
var
  First, Last: Integer;
  Bits: PIntegerArray;
  Visible: TValueSpan;
begin
  Bits := PIntegerArray(Span.Values);
  First := 0;
  Last := Span.Count - 1;
  while (First <= Last) and (Bits[First] and AbsMask < MinBits) do
    Inc(First);
  if (First > Last) then
    Exit;
  while (Bits[Last] and AbsMask < MinBits) do
    Dec(Last);

  Visible.LowX := Span.X + First;
  Visible.HighX := Span.X + Last;
  Visible.Values := @Bits[First];
  RenderSpan(Data, Visible, Span.Y);
end;

// The sum of a row should end at zero. With hundreds of overlapping contours the rounding
// error can be visible, and it would be drawn up to the end of the block. The pixels after
// the last edge have exactly the same value as the last one.
procedure ClearRowEnd(Row: PSingleArray; First, Last: Integer);
var
  Error: Single;
begin
  Error := Row[Last];
  while (Last >= First) and (Row[Last] = Error) do
  begin
    Row[Last] := 0;
    Dec(Last);
  end;
end;

procedure SetThinScale(var Polygon: TVPR3Polygon; Scale: Single);
begin
  Polygon.ThinScale := Scale;
end;

function HasThinRows(const Polygon: TVPR3Polygon; const RenderSpans: TVPR3SpansProc): Boolean;
begin
  Result := (Polygon.Kind = pkVertical) or
    ((Polygon.Kind = pkThin) and (Polygon.ThinScale > 0) and (Assigned(RenderSpans)));
end;

// Rows with only two edges that are close together, see FindThinRows
procedure TVPR3Rasterizer.RenderThin(List: TVPR3PolygonList; const Polygon: TVPR3Polygon; FirstY, LastY: Integer;
  const RenderSpan: TRenderSpanProc; Data: Pointer; const RenderSpans: TVPR3SpansProc);
var
  Thin: PVPR3Thin;
  Span: PVPR3Span;
  Values: PSingle;
  i, Count, Columns, MaxCount: Integer;
begin
  (*
  ** ThinRows calculates the area between the two edges, from the left up to the right side of
  ** each pixel. The difference to the previous pixel is the coverage. One row, the edges go
  ** through the middle of the row at 0.6 and 2.2:
  **
  **            +-------+-------+-------+-------+
  **            |     / |       |  /    |       |
  **            |    /##|#######|#/     |       |
  **            |   /###|#######|/      |       |
  **            +-------+-------+-------+-------+
  **    Area       0.4     1.4     1.6     1.6
  **    Coverage   0.4     1.0     0.2     0         Area - previous area
  **
  ** So a row needs only its two edges, no buffer and no map. Four rows are done at once, all
  ** with the same number of pixels (Columns). Each row starts at its own pixel (Start):
  **
  **    Row 0         . # # .
  **    Row 1       . # # .
  **    Row 2       . # # .
  **    Row 3     . # # .
  **
  ** The rounding is not the same as with AddEdges. If that could change alpha by one, the row
  ** is marked as uncertain and done by RenderPart. These are only a few.
  *)

  Thin := FThin;
  Move(List.FThinLines[Polygon.ThinLine], Thin.Line, SizeOf(Thin.Line));
  Columns := Thin.Line.Columns div 16;
  Thin.Stride := Columns * SizeOf(Single);
  for i := 0 to 3 do
  begin
    Thin.Rows[i] := FirstY - Polygon.Top + i;
    Thin.Scale[i] := Polygon.ThinScale;
  end;
  MaxCount := Min(MaxThinRows, (MaxValues div Columns) and (not 3));

  while (FirstY <= LastY) do
  begin
    Reserve(Polygon.Width, 1);
    Count := Min(LastY - FirstY + 1, MaxCount);
    Thin.Count := Count;
    Thin.Index := 0;
    ThinRows(Thin, PSingle(FRow));

    Span := FSpans;
    Values := PSingle(FRow);
    for i := 0 to Count - 1 do
    begin
      Span.X := Polygon.Left + Thin.Start[i];
      Span.Y := FirstY + i;
      Span.Count := Columns;
      Span.Values := Values;
      if (Thin.Uncertain[i] = 0) then
        Inc(Span);
      Inc(Values, Columns);
    end;
    if (Span <> FSpans) then
      RenderSpans(Data, FSpans, (PByte(Span) - PByte(FSpans)) div SizeOf(TVPR3Span), FRow, Count * Columns);

    for i := 0 to Count - 1 do
      if (Thin.Uncertain[i] <> 0) then
        RenderPart(List, Polygon, FirstY + i, FirstY + i, RenderSpan, Data, RenderSpans);
    Inc(FirstY, Count);
  end;
end;

procedure AddSpan(var Span: PVPR3Span; X, Y, Count: Integer; Values: PSingle); {$IFDEF USEINLINING} inline; {$ENDIF}
begin
  Span.X := X;
  Span.Y := Y;
  Span.Count := Count;
  Span.Values := Values;
  Inc(Span);
end;

{$ifndef VPR3_OMIT_FAST_VERTICAL_ROWS}
// Pixels with the same coverage. Solid = spans with a single value are possible.
procedure AddPixels(FirstSpan: PVPR3Span; var Span: PVPR3Span; var Dst: PSingle; X, Y, Count: Integer; Value: Single;
  Solid: Boolean);
const
  MinSolid = 16;                        // Shorter ones are faster together with the pixels next to them
begin
  if (Count <= 0) or ((Solid) and (Abs(Value) < MinCoverage)) then
    Exit;

  Solid := (Solid) and (Count >= MinSolid);
  if (Solid) or (Span = FirstSpan) or (PVPR3Span(Span - 1).X + PVPR3Span(Span - 1).Count <> X) then
  begin
    AddSpan(Span, X, Y, 0, Dst);
    if (Solid) then
    begin
      PVPR3Span(Span - 1).Count := -Count;
      Dst^ := Value;
      Inc(Dst);
      Exit;
    end;
  end;
  Inc(PVPR3Span(Span - 1).Count, Count);
  FillLongWord(Dst^, Count, PCardinal(@Value)^);
  Inc(Dst, Count);
end;

// Rows with vertical edges only, also more than a band. The coverage is the same from one
// edge to the next, and all rows are the same up to the next start or end of an edge.
//
// The values must have the same rounding as those of AddEdges and SumBlocks, so they are
// added in the same order: First the edges of a pixel, then four pixels, then the sum to
// the left of them. Rows where an edge starts or ends are left to RenderPart.
procedure TVPR3Rasterizer.RenderVertical(List: TVPR3PolygonList; const Polygon: TVPR3Polygon; FirstY, LastY: Integer;
  const RenderSpan: TRenderSpanProc; Data: Pointer; const RenderSpans: TVPR3SpansProc);
type
  TPixel = record
    Column, Count: Integer;             // Count: Edges
    Value: Single;
  end;
var
  Pixels: array[0..2 * MaxVerticalPoints] of TPixel;
  Dst: PSingle;
  Span: PVPR3Span;

  procedure Flush;
  var
    i, Count: Integer;
  begin
    Count := (PByte(Span) - PByte(FSpans)) div SizeOf(TVPR3Span);
    if (not Assigned(RenderSpans)) then
    begin
      for i := 0 to Count - 1 do
        RenderVisible(FSpans[i], RenderSpan, Data);
    end else
    if (Count > 0) then
      RenderSpans(Data, FSpans, Count, FRow, ((PByte(Dst) - PByte(FRow)) div SizeOf(Single) + 3) and (not 3));
    Dst := PSingle(FRow);
    Span := FSpans;
  end;

var
  i, Row, LastRow, NextRow, FirstRow, X, Y, Count, Last, Block, Column, Winding: Integer;
  Edge: PVPR3VerticalEdge;
  Y0, Y1, Next, Value: Single;
  Values: array[0..3] of Single;
  RowSpan: PVPR3Span;
  Solid: Boolean;
begin
  (*
  ** One row of a frame with vertical edges at 0.5, 2, 10 and 11.5:
  **
  **    Edges       |     |                               |     |
  **    Pixel     0   1   2   3   4   5   6   7   8   9   10  11  12
  **    Added    0.5 0.5 -1                               1  -0.5 -0.5
  **    Coverage 0.5  1   0   0   0   0   0   0   0   0   1  0.5  0
  **    Spans    |       |   Skipped                     |       |
  **
  ** Only the pixels with edges are in Pixels, everything between them has the same coverage.
  ** Long parts are solid spans, or skipped if it's zero.
  **
  ** The rows from top to bottom:
  **
  **        +---------------+     An edge starts here: RenderPart
  **        |   +-------+   |     Another one: RenderPart
  **        |   |       |   |  \
  **        |   |       |   |   > All the same: Calculate one, copy the spans for the others
  **        |   |       |   |  /
  **        |   +-------+   |     An edge ends here: RenderPart
  **        +---------------+
  **
  ** SumBlocks adds four pixels (a, b, c, d) at once, and then the sum to the left of them:
  **
  **    a,  b + a,  (c + b) + a,  (d + c) + (b + a)
  **
  ** It's the same here, otherwise the rounding would change.
  *)

  Reserve(Polygon.Width, 1);
  Solid := Assigned(RenderSpans);
  Row := FirstY - Polygon.Top;
  LastRow := LastY - Polygon.Top;
  FirstRow := Row;                      // FirstRow..Row - 1: For RenderPart
  Dst := PSingle(FRow);
  Span := FSpans;
  while (Row <= LastRow) do
  begin
    // The pixels with edges, sorted
    Next := LastRow + 1;
    Last := -1;
    Count := 0;                         // Most edges in the same pixel
    Edge := @List.FVerticalEdges[Polygon.FirstVertical];
    for i := 1 to Polygon.VerticalCount do
    begin
      Y0 := Row;
      Y1 := Row + 1;
      if (Edge.Top > Y0) then
      begin
        Y0 := Edge.Top;
        if (Y0 < Next) then
          Next := Y0;
      end;
      if (Edge.Bottom < Y1) then
        Y1 := Edge.Bottom;
      if (Y0 < Y1) then
      begin
        if (Edge.Bottom < Next) then
          Next := Edge.Bottom;
        if (Last < 0) or (Pixels[Last].Column <= Edge.Column) then
        begin
          if (Last < 0) or (Pixels[Last].Column < Edge.Column) then
          begin
            Inc(Last);
            Pixels[Last].Column := Edge.Column;
            Pixels[Last].Count := 0;
            Pixels[Last].Value := 0;
          end;
          Inc(Last);
          Pixels[Last].Column := Edge.Column + 1;
          Pixels[Last].Count := 0;
          Pixels[Last].Value := 0;
        end;
        if (Y1 - Y0 < 1) then
          Count := 3;                   // Starts or ends here
        Pixels[Last - 1].Value := Pixels[Last - 1].Value + Edge.Left;
        Inc(Pixels[Last - 1].Count);
        Pixels[Last].Value := Pixels[Last].Value + Edge.Right;
        Inc(Pixels[Last].Count);
        Count := Max(Count, Max(Pixels[Last - 1].Count, Pixels[Last].Count));
      end;
      Inc(Edge);
    end;
    NextRow := Max(Truncate(Next), Row + 1);
    Y := Polygon.Top + Row;

    // The order only matters for three or more edges, and here they are sorted
    if (Count > 2) or (NextRow - Row < MinEqualRows) then
    begin
      Row := Min(NextRow, FirstRow + VPR3BandHeight);
      if (Row <= LastRow) and (Row - FirstRow < VPR3BandHeight) then
        continue;
      NextRow := Row;
    end;
    if (Row > FirstRow) then
    begin
      Flush;
      RenderPart(List, Polygon, Polygon.Top + FirstRow, Polygon.Top + Row - 1, RenderSpan, Data, RenderSpans);
      Reserve(Polygon.Width, 1);
      Dst := PSingle(FRow);
      Span := FSpans;
      FirstRow := Row;
      if (Row = NextRow) then
        continue;
    end;

    RowSpan := Span;
    X := 0;
    if (Last >= 0) then
      X := Pixels[0].Column;
    Value := 0;                         // Coverage from X to the next pixel with edges
    Block := 0;
    i := 0;
    while (i <= Last) do
    begin
      Count := Pixels[i].Column shr BlockShift - Block;
      if (Count > 0) then
      begin
        Inc(Block, Count);
        if (Count > MinGapBlocks) and (i > 0) then
        begin
          // Gap, see RenderBand. Fillers and LCD need the same spans.
          Winding := SolidWinding(Value);
          if (Winding = 0) or ((Winding <> NotSolid) and (Winding <> Value)) then
          begin
            Count := (Block - Count + 1) * BlockSize - X;
            AddPixels(RowSpan, Span, Dst, Polygon.Left + X, Y, Count, Value, Solid);
            Inc(X, Count);
            Value := Winding;
            if (Winding = 0) then
              X := Block * BlockSize;
          end;
        end;
      end;

      // Four pixels, like SumBlocks
      Column := Pixels[i].Column and (not 3);
      Values[0] := 0;
      Values[1] := 0;
      Values[2] := 0;
      Values[3] := 0;
      repeat
        Values[Pixels[i].Column and 3] := Pixels[i].Value;
        Inc(i);
      until (i > Last) or (Pixels[i].Column and (not 3) <> Column);
      Values[3] := Values[3] + Values[2];
      Values[2] := Values[2] + Values[1];
      Values[1] := Values[1] + Values[0];
      Values[3] := Values[3] + Values[1];
      Values[2] := Values[2] + Values[0];

      if (X < Column) then
      begin
        Count := Min(Column, Polygon.Width) - X;
        AddPixels(RowSpan, Span, Dst, Polygon.Left + X, Y, Count, Value, Solid);
        X := Column;
      end;
      for Count := X - Column to 3 do
      begin
        Values[Count] := Values[Count] + Value;
        if (X < Polygon.Width) then
          AddPixels(RowSpan, Span, Dst, Polygon.Left + X, Y, 1, Values[Count], Solid);
        Inc(X);
      end;
      Value := Values[3];
    end;

    // Copy the spans for the other rows, as many as possible
    Count := (PByte(Span) - PByte(RowSpan)) div SizeOf(TVPR3Span);
    if (Count > 0) then
      NextRow := Min(NextRow, Row + 1 + (MaxSpans - (PByte(Span) - PByte(FSpans)) div SizeOf(TVPR3Span)) div Count);
    for i := 1 to (NextRow - Row - 1) * Count do
    begin
      AddSpan(Span, RowSpan.X, RowSpan.Y + 1, RowSpan.Count, RowSpan.Values);
      Inc(RowSpan);
    end;
    Row := NextRow;
    FirstRow := Row;

    if (Row > LastRow) or
      ((PByte(Span) - PByte(FSpans)) div SizeOf(TVPR3Span) + 3 * Polygon.VerticalCount > MaxSpans) or
      (PByte(Dst) - PByte(FRow) > MaxValues * SizeOf(Single)) then
      Flush;
  end;
  Flush;
end;
{$endif}

{$ifndef VPR3_OMIT_FAST_RECTS}
// A single upright rectangle with a solid color, also horizontal and vertical lines. Doesn't need
// the edges, the buffer or the map.
procedure TVPR3Rasterizer.RenderRect(const Polygon: TVPR3Polygon; FirstRow, LastRow: Integer; Data: Pointer;
  const RenderSpans: TVPR3SpansProc);
var
  Row, Y, First, Last, Winding: Integer;
  Top, Bottom, Left, Right, Y0, Y1, D, LastD, LeftD, RightD: Single;
  Values: PSingle;
  Span: PVPR3Span;
begin
  (*
  ** Every row has the same three parts: A pixel with the left edge, a solid span, and a
  ** pixel with the right edge. Only the height inside the row (D) can be different, in
  ** the first and in the last row.
  **
  ** From (0.4, 0.5) to (4.3, 3):
  **
  **              0                                       Last
  **            +-------+-------+-------+-------+-------+
  **            |       |       |       |       |       |
  **    Row 0   |   ####|#######|#######|#######|##     |   D = 0.5
  **            +-------+-------+-------+-------+-------+
  **    Row 1   |   ####|#######|#######|#######|##     |   D = 1
  **            |   ####|#######|#######|#######|##     |
  **            +-------+-------+-------+-------+-------+
  **    Row 2   |   ####|#######|#######|#######|##     |   D = 1, same values as row 1
  **            |   ####|#######|#######|#######|##     |
  **            +-------+-------+-------+-------+-------+
  **    Row 0      0.3     0.5     0.5     0.5    0.15
  **    Row 1, 2   0.6     1.0     1.0     1.0    0.3
  **    Spans   | Pixel | Solid                 | Pixel |
  **
  **    Values[0] = D * 0.6     Left pixel
  **    Values[1] = D           Solid span, a single value for all pixels
  **    Values[2] = D * 0.3     Right pixel
  **
  ** The values are only calculated again if D changes. They are not calculated as above but
  ** in the same order as in AddEdges and SumBlocks, otherwise the rounding would change.
  *)

  Reserve(Polygon.Width, 1);
  Top := Polygon.Bounds.Top - Polygon.Top;
  Bottom := Polygon.Bounds.Bottom - Polygon.Top;
  Left := Polygon.Bounds.Left - Polygon.Left;
  Right := Polygon.Bounds.Right - Polygon.Left;
  First := Ord(Left > 0);               // Solid from First to Last - 1
  Last := Truncate(Right);

  LastD := 0;
  Values := PSingle(FRow) - 4;
  Span := FSpans;
  for Row := FirstRow to LastRow do
  begin
    Y0 := Row;
    if (Y0 < Top) then
      Y0 := Top;
    Y1 := Row + 1;
    if (Y1 > Bottom) then
      Y1 := Bottom;
    D := Y1 - Y0;                       // Height in the row
    if (Polygon.RectDirection < 0) then
      D := -D;

    if (D <> LastD) or (Row = FirstRow) then
    begin
      LastD := D;
      Inc(Values, 4);
      // Same order as AddEdges and SumBlocks, one operation at a time, for the same rounding
      LeftD := D * Left;
      Values[0] := D - LeftD;
      Values[1] := Values[0] + LeftD;
      RightD := D * (Right - Last);
      RightD := D - RightD;
      if (Last = 0) then                // Both edges in the same pixel
      begin
        Values[0] := Values[0] - RightD;
        Values[2] := Values[0];
      end else
      if (Last < 3) then                // The pixels of a block are added first
      begin
        LeftD := LeftD - RightD;
        Values[2] := LeftD + Values[0];
      end else
      begin
        Values[2] := Values[1];
        if (Last >= (MinGapBlocks + 1) * BlockSize) then
        begin
          Winding := SolidWinding(Values[1]); // Gap, see RenderBand
          if (Winding <> NotSolid) then
            Values[2] := Winding;
        end;
        Values[2] := Values[2] - RightD;
      end;
      Values[3] := 0;
    end;

    Y := Polygon.Top + Row;
    if (First > 0) then
      AddSpan(Span, Polygon.Left, Y, 1, Values);
    if (Last > First) then
      AddSpan(Span, Polygon.Left + First, Y, First - Last, @Values[1]);
    if (Last >= First) and (Last < Polygon.Width) then
      AddSpan(Span, Polygon.Left + Last, Y, 1, @Values[2]);
  end;

  RenderSpans(Data, FSpans, (PByte(Span) - PByte(FSpans)) div SizeOf(TVPR3Span), FRow,
    (PByte(Values) - PByte(FRow)) div SizeOf(Single) + 4);
end;
{$endif}

//------------------------------------------------------------------------------

procedure TVPR3Rasterizer.RenderBand(const Polygon: TVPR3Polygon; RowCount: Integer;
  const RenderSpan: TRenderSpanProc; Data: Pointer; const RenderSpans: TVPR3SpansProc);
var
  Src: PSingleArray;
  Map: PByte;
  Run, LastRun: PInteger;
  Dst, FirstDst: PSingle;
  Span: PVPR3Span;
  BlockCount, Count, Start: Integer;    // Blocks
  i, Y, LastY, Winding: Integer;
  Sum: Single;
begin
  (*
  ** One row of a ring, 16 blocks wide:
  **
  **    Edges     \                   /                   \                   /
  **    Block     0   1   2   3   4   5   6   7   8   9   10  11  12  13  14  15
  **    Map       1   0   0   0   0   1   0   0   0   0   1   0   0   0   0   1
  **    Coverage  0-1 1   1   1   1   1-0 0   0   0   0   0-1 1   1   1   1   1-0
  **    Runs      0-1                 5-6                 10-11               15-16
  **    Spans     |   Solid           |   Skipped         |   Solid           |
  **
  ** Only the four marked blocks are summed. Gaps shorter than MinGapBlocks are treated
  ** as if they were marked too.
  *)

  BlockCount := FBuffer.Stride div (BlockSize * SizeOf(Single));
  Src := PSingleArray(FValues);
  Map := FMap;
  Y := Polygon.Top + FBuffer.IntFirstRow;
  LastY := Y + RowCount - 1;
  Dst := PSingle(FRow);
  Span := FSpans;

  while (Y <= LastY) do
  begin
    Run := FRuns;
    LastRun := FindRuns(Map, BlockCount, Run);
    if (Run <> LastRun) then
    begin
      Sum := 0;
      Start := Run[0];
      FirstDst := Dst;
      while True do
      begin
        Count := Run[1] - Run[0];
        SumBlocks(@Src[Run[0] * BlockSize], PSingleArray(Dst), @Map[Run[0]], Count, Sum);
        Inc(Dst, Count * BlockSize);
        Sum := Dst[-1];
        Inc(Run, 2);
        if (Run = LastRun) then
          break;

        // Gap, remove the rounding error
        Count := Run[0] - Run[-1];
        Winding := SolidWinding(Sum);
        if (Winding <> NotSolid) then
          Sum := Winding;

        if (Winding <> 0) and ((Winding = NotSolid) or (not Assigned(RenderSpans))) then
        begin
          FillLongWord(Dst^, Count * BlockSize, PCardinal(@Sum)^);
          Inc(Dst, Count * BlockSize);
          continue;
        end;

        Span.X := Polygon.Left + Start * BlockSize;
        Span.Y := Y;
        Span.Count := (Run[-1] - Start) * BlockSize;
        Span.Values := FirstDst;
        Inc(Span);
        if (Winding <> 0) then
        begin
          Span.X := Polygon.Left + Run[-1] * BlockSize;
          Span.Y := Y;
          Span.Count := -Count * BlockSize;
          Span.Values := Dst;
          Inc(Span);
          // Only the first one is used, but alpha is calculated for all of them
          PInteger(Dst)[0] := PInteger(@Sum)^;
          PInteger(Dst)[1] := PInteger(@Sum)^;
          PInteger(Dst)[2] := PInteger(@Sum)^;
          PInteger(Dst)[3] := PInteger(@Sum)^;
          Inc(Dst, 4);
        end;
        Start := Run[0];
        FirstDst := Dst;
      end;

      if (Abs(Sum) >= MinCoverage) then
        ClearRowEnd(PSingleArray(FirstDst), 0, (PByte(Dst) - PByte(FirstDst)) div SizeOf(Single) - 1);

      Span.X := Polygon.Left + Start * BlockSize;
      Span.Y := Y;
      Span.Count := Min(Run[-1] * BlockSize, Polygon.Width) - Start * BlockSize;
      Span.Values := FirstDst;
      if (Span.Count > 0) then
        Inc(Span);
    end;

    Inc(Y);
    Inc(PByte(Src), FBuffer.Stride);
    Inc(Map, FBuffer.MapStride);

    if (Y > LastY) or (PByte(Dst) - PByte(FRow) > MaxValues * SizeOf(Single)) or
      (PByte(Span) - PByte(FSpans) > MaxSpans * SizeOf(TVPR3Span)) then
    begin
      Count := (PByte(Span) - PByte(FSpans)) div SizeOf(TVPR3Span);
      if (not Assigned(RenderSpans)) then
      begin
        for i := 0 to Count - 1 do
          RenderVisible(FSpans[i], RenderSpan, Data);
      end else
      if (Count > 0) then
        RenderSpans(Data, FSpans, Count, FRow, (PByte(Dst) - PByte(FRow)) div SizeOf(Single));
      Dst := PSingle(FRow);
      Span := FSpans;
    end;
  end;
end;

//------------------------------------------------------------------------------

procedure TVPR3Rasterizer.RenderPart(List: TVPR3PolygonList; const Polygon: TVPR3Polygon; FirstY, LastY: Integer;
  const RenderSpan: TRenderSpanProc; Data: Pointer; const RenderSpans: TVPR3SpansProc);
var
  RowCount, First, Last: Integer;
  Band: TVPR3Polygon;
begin
  RowCount := LastY - FirstY + 1;
  if (Polygon.PointCount <= MaxNarrowPoints) and (Polygon.Width >= MinNarrowWidth) then
  begin
    GetBandBlocks(List, Polygon, FirstY, LastY + 1, First, Last);
    Band := Polygon;
    Inc(Band.Left, First * BlockSize);
    Band.Width := Min(Polygon.Width, (Last + 1) * BlockSize) - First * BlockSize;
    SetupBand(Polygon, FirstY - Polygon.Top, RowCount, First, Band.Width);
    AddContours(List, Polygon, FirstY - Polygon.Top, LastY + 1 - Polygon.Top);
    RenderBand(Band, RowCount, RenderSpan, Data, RenderSpans);
  end else
  begin
    SetupBand(Polygon, FirstY - Polygon.Top, RowCount, 0, Polygon.Width);
    AddContours(List, Polygon, FirstY - Polygon.Top, LastY + 1 - Polygon.Top);
    RenderBand(Polygon, RowCount, RenderSpan, Data, RenderSpans);
  end;
end;

procedure TVPR3Rasterizer.RenderRows(List: TVPR3PolygonList; const Polygon: TVPR3Polygon; FirstY, LastY: Integer;
  const RenderSpan: TRenderSpanProc; Data: Pointer; const RenderSpans: TVPR3SpansProc);
var
  Last: Integer;
  Completed: Boolean;
begin
  // Called from RenderSpan? The buffers are in use
  if (FActive) then
    raise Exception.Create('TVPR3Rasterizer: Recursive call');

  if (FirstY < Polygon.Top) then
    FirstY := Polygon.Top;
  if (LastY >= Polygon.Top + Polygon.Height) then
    LastY := Polygon.Top + Polygon.Height - 1;
  if (FirstY > LastY) then
    Exit;

  Completed := False;
  FActive := True;
  try
    if (Polygon.Kind <> pkNormal) then
    begin
{$ifndef VPR3_OMIT_FAST_RECTS}
      if (Polygon.Kind = pkRect) and (Assigned(RenderSpans)) then
      begin
        RenderRect(Polygon, FirstY - Polygon.Top, LastY - Polygon.Top, Data, RenderSpans);
        FirstY := LastY + 1;
      end else
{$endif}
      // Up to three parts if there are thin rows, or some with vertical edges only
      if (HasThinRows(Polygon, RenderSpans)) and (FirstY < Polygon.ThinBottom) and (LastY >= Polygon.ThinTop) then
      begin
        if (FirstY < Polygon.ThinTop) then
          RenderPart(List, Polygon, FirstY, Polygon.ThinTop - 1, RenderSpan, Data, RenderSpans);
        Last := Min(LastY, Polygon.ThinBottom - 1);
{$ifndef VPR3_OMIT_FAST_VERTICAL_ROWS}
        if (Polygon.Kind = pkVertical) then
          RenderVertical(List, Polygon, Max(FirstY, Polygon.ThinTop), Last, RenderSpan, Data, RenderSpans)
        else
{$endif}
          RenderThin(List, Polygon, Max(FirstY, Polygon.ThinTop), Last, RenderSpan, Data, RenderSpans);
        FirstY := Last + 1;
      end;
    end;
    if (FirstY <= LastY) then
      RenderPart(List, Polygon, FirstY, LastY, RenderSpan, Data, RenderSpans);

    Completed := True;
  finally
    if (not Completed) then
      ClearBuffers;
    FActive := False;
  end;
end;

//------------------------------------------------------------------------------

procedure TVPR3Rasterizer.RenderPolygon(List: TVPR3PolygonList; const Polygon: TVPR3Polygon;
  const RenderSpan: TRenderSpanProc; Data: Pointer; const RenderSpans: TVPR3SpansProc);
var
  Y, Last, Bottom: Integer;
begin
  Y := Polygon.Top;
  Bottom := Polygon.Top + Polygon.Height;
  while (Y < Bottom) do
  begin
    Last := Y + VPR3BandHeight - 1;
    if (Polygon.Kind <> pkNormal) and (HasThinRows(Polygon, RenderSpans)) then
    begin
      // All thin rows at once
      if (Y < Polygon.ThinTop) then
        Last := Min(Last, Polygon.ThinTop - 1)
      else
      if (Y < Polygon.ThinBottom) then
        Last := Polygon.ThinBottom - 1;
    end;
    RenderRows(List, Polygon, Y, Last, RenderSpan, Data, RenderSpans);
    Y := Last + 1;
  end;
end;

//------------------------------------------------------------------------------

procedure TVPR3Rasterizer.RenderPolyPolygon(const Points: TArrayOfArrayOfFloatPoint; const ClipRect: TFloatRect;
  const RenderSpan: TRenderSpanProc; Data: Pointer; const RenderSpans: TVPR3SpansProc);
var
  Polygon: TVPR3Polygon;
begin
  if (FList = nil) then
    FList := TVPR3PolygonList.Create;
  FList.Clear;
  if (FList.Add(Points, ClipRect, Polygon)) then
    RenderPolygon(FList, Polygon, RenderSpan, Data, RenderSpans);
end;


//------------------------------------------------------------------------------
//
//      Bindings
//
//------------------------------------------------------------------------------
var
  Registry: TFunctionRegistry;

procedure RegisterBindings;
begin
  Registry := NewRegistry('GR32_VPR3');
  Registry.RegisterBinding(@@CopyContour, 'CopyContour');
  Registry.RegisterBinding(@@AddEdges, 'AddEdges');
  Registry.RegisterBinding(@@CalcRanges, 'CalcRanges');
  Registry.RegisterBinding(@@SumBlocks, 'SumBlocks');
  Registry.RegisterBinding(@@FindRuns, 'FindRuns');
  Registry.RegisterBinding(@@SolidWinding, 'SolidWinding');
  Registry.RegisterBinding(@@CopyNeeded, 'CopyNeeded');
  Registry.RegisterBinding(@@ThinRows, 'ThinRows');

  Registry[@@CopyContour].Add(  @CopyContour_Pas,       [isPascal]).Name := 'CopyContour_Pas';
  Registry[@@AddEdges].Add(     @AddEdges_Pas,          [isPascal]).Name := 'AddEdges_Pas';
  Registry[@@CalcRanges].Add(   @CalcRanges_Pas,        [isPascal]).Name := 'CalcRanges_Pas';
  Registry[@@SumBlocks].Add(    @SumBlocks_Pas,         [isPascal]).Name := 'SumBlocks_Pas';
  Registry[@@FindRuns].Add(     @FindRuns_Pas,          [isPascal]).Name := 'FindRuns_Pas';
  Registry[@@SolidWinding].Add( @SolidWinding_Pas,      [isPascal]).Name := 'SolidWinding_Pas';
  Registry[@@CopyNeeded].Add(   @CopyNeeded_Pas,        [isPascal]).Name := 'CopyNeeded_Pas';

{$if defined(VPR3_SSE2)}
  Registry[@@CopyContour].Add(  @CopyContour_SSE2,      [isSSE2]).Name := 'CopyContour_SSE2';
  Registry[@@AddEdges].Add(     @AddEdges_SSE2,         [isSSE2]).Name := 'AddEdges_SSE2';
  Registry[@@CalcRanges].Add(   @CalcRanges_SSE2,       [isSSE2]).Name := 'CalcRanges_SSE2';
  Registry[@@SumBlocks].Add(    @SumBlocks_SSE2,        [isSSE2]).Name := 'SumBlocks_SSE2';
  Registry[@@FindRuns].Add(     @FindRuns_SSE2,         [isSSE2]).Name := 'FindRuns_SSE2';
  Registry[@@SolidWinding].Add( @SolidWinding_SSE2,     [isSSE2]).Name := 'SolidWinding_SSE2';
  Registry[@@CopyNeeded].Add(   @CopyNeeded_SSE2,       [isSSE2]).Name := 'CopyNeeded_SSE2';
{$ifndef VPR3_OMIT_FAST_THIN_LINES}
  Registry[@@ThinRows].Add(     @ThinRows_SSE2,         [isSSE2]).Name := 'ThinRows_SSE2';
{$endif}
{$ifend}

  Registry.RebindAll;
end;

//------------------------------------------------------------------------------

initialization
  RegisterBindings;

end.
