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
  GR32_VPR;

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
    FirstRange: Integer;                // -1 = none, see AddRanges
  end;

  // RangeSize edges that follow each other
  PVPR3Range = ^TVPR3Range;
  TVPR3Range = record
    // Relative to the polygon. The bits of a Single, since positive ones sort like
    // integers. Faster on x86.
    Top, Bottom: Integer;
    Clipped: Integer;                   // <> 0: Partly outside the bounds
    Padding: Integer;
  end;

  // Polygons, all in the same arrays
  TVPR3PolygonList = class
  private
    FPoints: PFloatPointArray;          // First point of a contour = last point
    FPointCount: Integer;
    FPointCapacity: Integer;
    FContours: array of Integer;        // Edges per contour
    FContourCount: Integer;
    FRanges: array of TVPR3Range;
    FRangeCount: Integer;
    procedure AddRanges(var Polygon: TVPR3Polygon);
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
  end;

  PVPR3Buffer = ^TVPR3Buffer;
  TVPR3Buffer = record
    // Used by the SSE2 code, keep the vectors aligned to 16 bytes
    Origin: array[0..3] of Single;      // Left, Top, 0, 0
    X0, Y0, Y1, K, InvK, Sign: array[0..3] of Single;
    Column: array[0..3] of Integer;
    MinX, MaxX, Slope, HalfSlope: Single;
    FirstRow, LastRow: array[0..3] of Single; // FirstRow <= Y < LastRow
    One, Half, Four, Ramp, Tiny: array[0..3] of Single;
    AbsMask: array[0..3] of Cardinal;
    Values: PByte;                      // Row 0 of the polygon, can be outside the buffer
    Map: PByte;
    Stride: NativeInt;                  // Bytes per row
    MapStride: NativeInt;
    IntFirstRow: Integer;
    RowCount: Integer;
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
    procedure SetupBand(const Polygon: TVPR3Polygon; Row, RowCount: Integer);
    procedure AddContours(List: TVPR3PolygonList; const Polygon: TVPR3Polygon; Top, Bottom: Single);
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

implementation

uses
  SysUtils,
  Math,
  GR32_LowLevel,
  GR32_Bindings;

{$RANGECHECKS OFF}
{$OVERFLOWCHECKS OFF}
{$POINTERMATH ON}
{$if (not defined(FPC)) and defined(TARGET_x64)}
  {$EXCESSPRECISION OFF}
{$ifend}

// SSE2 not tested with FPC
{$if (not defined(PUREPASCAL)) and (not defined(OMIT_SSE2)) and (not defined(FPC))}
  {$define VPR3_SSE2}
{$ifend}

const
  // Pixels per block in the map
  BlockShift = 3;
  BlockSize = 1 shl BlockShift;

  // Shorter gaps become a part of the span
  MinGapBlocks = 4;
  // Rounding error allowed in a gap
  MaxSumError = 1E-3;
  // Result of SolidWinding
  NotSolid = Low(Integer);
  // Render the spans if there are more than this. The values should fit in the L1 cache.
  MaxValues = 4096;
  MaxSpans = 512;
  // Pixels below this are cut off at the ends of a span. Alpha would be 0 anyway.
  MinCoverage = 1 / 1024;

  // AddEdges_SSE2 does four rows at a time and can write zeros below the band...
  ExtraRows = 3;
  // ...and to the right of it
  ExtraColumns = 4;

  // Edges per TVPR3Range. The SSE2 code needs an even number.
  RangeShift = 4;
  RangeSize = 1 shl RangeShift;

  // Free the points above this. Not too low, allocating them for each batch is slow.
  MaxMemorySize = 16 * 1024 * 1024;

type
  TBounds = record
    Scale: array[0..3] of Single;       // X, Y, X, Y
    Sum: array[0..3] of Single;         // To detect NaN and infinity
    Rect: TFloatRect;                   // Bounds of the last contour
  end;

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

  // One bit per pixel of a block, set if visible
  FindVisible: function(Values: PSingleArray): Integer;

  // The marked blocks of a row, together with the gaps shorter than MinGapBlocks.
  // Writes First and Last + 1 of each run to Runs. Returns the end of the list.
  FindRuns: function(Map: PByte; Count: Integer; Runs: PInteger): PInteger;

  // Nearest integer, or NotSolid if the difference is more than a rounding error
  SolidWinding: function(Value: Single): Integer;

  // Copy a contour without the points that are not needed. Src = Dst is ok.
  // Count: Number of edges. Returns the last point written.
  CopyNeeded: function(Src, Dst: PFloatPoint; Count: Integer; const Bounds: TFloatRect): PFloatPoint;


//------------------------------------------------------------------------------
//
//      FirstBit / LastBit
//
//------------------------------------------------------------------------------
var
  // First and last bit set. 8 and -1 if none.
  FirstBit, LastBit: array[0..255] of ShortInt;

procedure SetupBits;
var
  i, j: Integer;
begin
  for i := 0 to 255 do
  begin
    FirstBit[i] := BlockSize;
    LastBit[i] := -1;
    for j := 0 to BlockSize - 1 do
      if (i and (1 shl j) <> 0) then
      begin
        LastBit[i] := j;
        if (FirstBit[i] = BlockSize) then
          FirstBit[i] := j;
      end;
  end;
end;


//------------------------------------------------------------------------------
//
//      Rounding
//
//------------------------------------------------------------------------------
function Truncate(Value: Single): Integer; {$IFDEF USEINLINING} inline; {$ENDIF}
begin
{$if defined(TARGET_x86) and (not defined(FPC))}
  // Trunc is slow on x86, it changes the FPU rounding mode
  Result := FastTrunc(Value);
{$else}
  Result := Trunc(Value);
{$ifend}
end;

function RoundDown(Value: Single): Integer;
begin
  Result := Truncate(Value);
  if (Result > Value) then
    Dec(Result);
end;

function RoundUp(Value: Single): Integer;
begin
  Result := Truncate(Value);
  if (Result < Value) then
    Inc(Result);
end;

// Round depends on the rounding mode
function RoundNearest(Value: Single): Integer; {$IFDEF USEINLINING} inline; {$ENDIF}
begin
  if (Value >= 0) then
    Result := Truncate(Value + 0.5)
  else
    Result := -Truncate(0.5 - Value);
end;


//------------------------------------------------------------------------------
//
//      CopyContour
//
//------------------------------------------------------------------------------
procedure CopyContour_Pas(Src, Dst: PFloatPoint; Count: Integer; var Bounds: TBounds);
var
  First: PFloatPoint;
  X, Y: Single;
begin
  Bounds.Rect.Left := MaxSingle;
  Bounds.Rect.Top := MaxSingle;
  Bounds.Rect.Right := -MaxSingle;
  Bounds.Rect.Bottom := -MaxSingle;

  First := Dst;
  Inc(Dst);
  while (Count > 0) do
  begin
    X := Src.X * Bounds.Scale[0];
    Y := Src.Y;
    Dst.X := X;
    Dst.Y := Y;

    if (X < Bounds.Rect.Left) then
      Bounds.Rect.Left := X;
    if (X > Bounds.Rect.Right) then
      Bounds.Rect.Right := X;
    if (Y < Bounds.Rect.Top) then
      Bounds.Rect.Top := Y;
    if (Y > Bounds.Rect.Bottom) then
      Bounds.Rect.Bottom := Y;
    Bounds.Sum[0] := Bounds.Sum[0] + X;
    Bounds.Sum[1] := Bounds.Sum[1] + Y;

    Inc(Src);
    Inc(Dst);
    Dec(Count);
  end;
  Dec(Dst);
  First^ := Dst^;
end;

{$if defined(VPR3_SSE2)}
procedure CopyContour_SSE2(Src, Dst: PFloatPoint; Count: Integer; var Bounds: TBounds);
asm
{$if defined(TARGET_x64)}
  // RCX <- Src
  // RDX <- Dst
  // R8D <- Count
  // R9 <- Bounds
        MOV       R10, RDX
        ADD       RDX, 8

        MOVUPS    XMM5, [R9].TBounds.Scale
        MOVUPS    XMM2, [R9].TBounds.Sum
        MOVQ      XMM0, [RCX]
        MOVLHPS   XMM0, XMM0
        MULPS     XMM0, XMM5                    // XMM0 <- Min, starts with the first point
        MOVAPS    XMM1, XMM0                    // XMM1 <- Max

        // Two points at a time
        SUB       R8D, 2
        JL        @Last
@Loop:
        MOVUPS    XMM3, [RCX]
        MULPS     XMM3, XMM5
        MOVUPS    [RDX], XMM3
        MINPS     XMM0, XMM3
        MAXPS     XMM1, XMM3
        ADDPS     XMM2, XMM3
        ADD       RCX, 16
        ADD       RDX, 16
        SUB       R8D, 2
        JGE       @Loop
@Last:
        ADD       R8D, 2
        JZ        @Done
        MOVQ      XMM3, [RCX]
        MOVLHPS   XMM3, XMM3
        MULPS     XMM3, XMM5
        MOVQ      [RDX], XMM3
        MINPS     XMM0, XMM3
        MAXPS     XMM1, XMM3
        ADDPS     XMM2, XMM3
        ADD       RDX, 8
@Done:
        MOVUPS    [R9].TBounds.Sum, XMM2
        MOVHLPS   XMM3, XMM0
        MINPS     XMM0, XMM3
        MOVHLPS   XMM3, XMM1
        MAXPS     XMM1, XMM3
        MOVLHPS   XMM0, XMM1
        MOVUPS    [R9].TBounds.Rect, XMM0

        MOVQ      XMM3, [RDX - 8]
        MOVQ      [R10], XMM3
{$else}
  // EAX <- Src
  // EDX <- Dst
  // ECX <- Count
  // Stack <- Bounds
        PUSH      EBX
        PUSH      EDX
        MOV       EBX, Bounds
        ADD       EDX, 8

        MOVUPS    XMM5, [EBX].TBounds.Scale
        MOVUPS    XMM2, [EBX].TBounds.Sum
        MOVQ      XMM0, [EAX]
        MOVLHPS   XMM0, XMM0
        MULPS     XMM0, XMM5                    // XMM0 <- Min, starts with the first point
        MOVAPS    XMM1, XMM0                    // XMM1 <- Max

        // Two points at a time
        SUB       ECX, 2
        JL        @Last
@Loop:
        MOVUPS    XMM3, [EAX]
        MULPS     XMM3, XMM5
        MOVUPS    [EDX], XMM3
        MINPS     XMM0, XMM3
        MAXPS     XMM1, XMM3
        ADDPS     XMM2, XMM3
        ADD       EAX, 16
        ADD       EDX, 16
        SUB       ECX, 2
        JGE       @Loop
@Last:
        ADD       ECX, 2
        JZ        @Done
        MOVQ      XMM3, [EAX]
        MOVLHPS   XMM3, XMM3
        MULPS     XMM3, XMM5
        MOVQ      [EDX], XMM3
        MINPS     XMM0, XMM3
        MAXPS     XMM1, XMM3
        ADDPS     XMM2, XMM3
        ADD       EDX, 8
@Done:
        MOVUPS    [EBX].TBounds.Sum, XMM2
        MOVHLPS   XMM3, XMM0
        MINPS     XMM0, XMM3
        MOVHLPS   XMM3, XMM1
        MAXPS     XMM1, XMM3
        MOVLHPS   XMM0, XMM1
        MOVUPS    [EBX].TBounds.Rect, XMM0

        MOVQ      XMM3, [EDX - 8]
        POP       EDX
        MOVQ      [EDX], XMM3
        POP       EBX
{$ifend}
end;
{$ifend}


//------------------------------------------------------------------------------
//
//      AddEdges
//
//------------------------------------------------------------------------------
procedure AddEdge_Pas(Buffer: PVPR3Buffer; P1, P2: PFloatPoint);
var
  X0, Y0, X1, Y1: Single;               // Y0 < Y1
  MinX, MaxX: Single;
  Sign, K, Slope: Single;
  LastY: Single;                        // End of the edge or the band
  Ya, Yb, Xa, Xb: Single;               // Part inside the row
  Xl, Xr: Single;                       // Xa and Xb, sorted
  D, F, Previous, Sum: Single;
  Row, Column, LastColumn, i: Integer;
  Values: PSingleArray;
  Map: PByte;
begin
  (*
  ** One row at a time, from (Xa, Ya) to (Xb, Yb). Everything to the right of the edge
  ** is covered (#). The buffer is summed later, so only the change from pixel to pixel
  ** is added.
  **
  ** One pixel, from 0.2 to 0.6:
  **
  **                 X        X + 1
  **            +---------+---------+
  **            | *#######|#########|
  **            |  *######|#########|
  **            |   *#####|#########|
  **            |    *####|#########|
  **            |     *###|#########|
  **            +---------+---------+
  **    Coverage    0.6       1.0
  **    Added       0.6       0.4       F = D * 0.4 (average position)
  **                D - F     F
  **
  ** Several pixels, from 0.5 to 3.5:
  **
  **              Column                  LastColumn
  **            +-------+-------+-------+-------+-------+
  **            |     *#|#######|#######|#######|#######|
  **            |       | *#####|#######|#######|#######|
  **            |       |     *#|#######|#######|#######|
  **            |       |       | *#####|#######|#######|
  **            |       |       |     *#|#######|#######|
  **            |       |       |       | *#####|#######|
  **            +-------+-------+-------+-------+-------+
  **    Coverage   0.04    0.33    0.67    0.96    1.00
  **    Added      0.04    0.29    0.33    0.29    0.04
  **                              Slope
  **
  ** Up = same values, negative.
  *)

  if (P1.Y < P2.Y) then
  begin
    X0 := P1.X - Buffer.Origin[0];
    Y0 := P1.Y - Buffer.Origin[1];
    X1 := P2.X - Buffer.Origin[0];
    Y1 := P2.Y - Buffer.Origin[1];
    Sign := 1;
  end else
  begin
    X0 := P2.X - Buffer.Origin[0];
    Y0 := P2.Y - Buffer.Origin[1];
    X1 := P1.X - Buffer.Origin[0];
    Y1 := P1.Y - Buffer.Origin[1];
    Sign := -1;
  end;

  if (Y0 = Y1) or (Y1 <= Buffer.FirstRow[0]) or (Y0 >= Buffer.LastRow[0]) then
    Exit; // Horizontal or in another band

  Row := Truncate(Y0);
  Column := Truncate(X0);
  if (Row = Truncate(Y1)) and (Column = Truncate(X1)) then
  begin
    // Inside a single pixel, like most edges of small text. No need for the slope.
    D := (Y1 - Y0) * Sign;
    F := D * ((X0 + X1) * 0.5 - Column);
    Values := PSingleArray(Buffer.Values + Row * Buffer.Stride);
    Values[Column] := Values[Column] + (D - F);
    Values[Column + 1] := Values[Column + 1] + F;
    Map := Buffer.Map + Row * Buffer.MapStride;
    Map[Column shr BlockShift] := 1;
    Map[(Column + 1) shr BlockShift] := 1;
    Exit;
  end;

  K := (X1 - X0) / (Y1 - Y0);           // X per row
  if (X0 < X1) then
  begin
    MinX := X0;
    MaxX := X1;
    Slope := Sign / K;                  // Coverage per column
  end else
  begin
    MinX := X1;
    MaxX := X0;
    if (X0 > X1) then
      Slope := -Sign / K
    else
      Slope := 0;
  end;

  LastY := Y1;
  if (LastY > Buffer.LastRow[0]) then
    LastY := Buffer.LastRow[0];

  if (Y0 < Buffer.FirstRow[0]) then
  begin
    Row := Buffer.IntFirstRow;
    Ya := Row;
    // Almost horizontal edges can have large rounding errors
    Xa := X0 + (Ya - Y0) * K;
    if (Xa < MinX) then
      Xa := MinX;
    if (Xa > MaxX) then
      Xa := MaxX;
  end else
  begin
    Row := Truncate(Y0);
    Ya := Y0;
    Xa := X0;
  end;

  Values := PSingleArray(Buffer.Values + Row * Buffer.Stride);
  Map := Buffer.Map + Row * Buffer.MapStride;

  repeat
    Yb := Row + 1;
    if (Yb >= Y1) then
    begin
      Yb := Y1;
      Xb := X1;
    end else
    begin
      Xb := X0 + (Yb - Y0) * K;
      if (Xb < MinX) then
        Xb := MinX;
      if (Xb > MaxX) then
        Xb := MaxX;
    end;

    D := (Yb - Ya) * Sign;
    if (Xa < Xb) then
    begin
      Xl := Xa;
      Xr := Xb;
    end else
    begin
      Xl := Xb;
      Xr := Xa;
    end;
    Column := Truncate(Xl);
    LastColumn := Truncate(Xr);

    if (Column = LastColumn) then
    begin
      F := D * ((Xl + Xr) * 0.5 - Column);
      Values[Column] := Values[Column] + (D - F);
      Values[Column + 1] := Values[Column + 1] + F;
    end else
    begin
      // First pixel is a triangle, then +Slope per pixel, the last one is all but a
      // triangle. Add the differences.
      F := Column + 1 - Xl;
      Previous := 0.5 * Slope * F * F;
      Values[Column] := Values[Column] + Previous;

      if (LastColumn > Column + 1) then
      begin
        Values[Column + 1] := Values[Column + 1] + (Slope * (F + 0.5) - Previous);
        for i := Column + 2 to LastColumn - 1 do
          Values[i] := Values[i] + Slope;
        Previous := Slope * (LastColumn - 0.5 - Xl);
      end;

      F := Xr - LastColumn;
      Sum := 0.5 * Slope * F * F;
      Values[LastColumn] := Values[LastColumn] + (D - Sum - Previous);
      Values[LastColumn + 1] := Values[LastColumn + 1] + Sum;
    end;

    for i := Column shr BlockShift to (LastColumn + 1) shr BlockShift do
      Map[i] := 1;

    Ya := Yb;
    Xa := Xb;
    Inc(Row);
    Inc(PByte(Values), Buffer.Stride);
    Inc(Map, Buffer.MapStride);
  until (Ya >= LastY);
end;

procedure AddEdges_Pas(Buffer: PVPR3Buffer; P: PFloatPoint; Count: Integer);
begin
  while (Count > 0) do
  begin
    AddEdge_Pas(Buffer, P, P + 1);
    Inc(P);
    Dec(Count);
  end;
end;

//------------------------------------------------------------------------------

{$if defined(VPR3_SSE2)}
// Edges inside a single pixel (@Pixel) and edges with Abs(DX) > DY (@Flat) are done like
// in AddEdge_Pas, the others four rows at a time. Those are at most one pixel wide per
// row, so they touch max two pixels and change max three values:
//
//   D      = Height in the row
//   M      = D * average position in the first pixel
//   Q      = Part of M in the second pixel
//
//   Row[X]     := Row[X]     + D - M + Q
//   Row[X + 1] := Row[X + 1] + M - 2 * Q
//   Row[X + 2] := Row[X + 2] + Q
//
//              X   X+1  X+2
//            +----+----+----+
//     Row 0  | \  |    |    |
//     Row 1  |  \ |    |    |
//     Row 2  |   \|    |    |
//     Row 3  |    \    |    |
//            +----+----+----+
//
// From 0.6 to 1.2 with D = 1: M = 0.9, Q = 0.03, adds 0.13, 0.83 and 0.03.
// Q = 0 if the edge stays in the first pixel.
//
// Rows below the edge have D = Q = 0. Keep them out of the map, otherwise the result
// depends on how the bands are split.
procedure AddEdges_SSE2(Buffer: PVPR3Buffer; P: PFloatPoint; Count: Integer);
asm
{$if defined(TARGET_x64)}
  // RCX <- Buffer
  // RDX <- P
  // R8D <- Count
  .PUSHNV RBX
  .PUSHNV RSI
  .SAVENV XMM6
  .SAVENV XMM7

        MOV       RBX, RDX
        MOV       ESI, R8D

@Edge:
        // XMM0 <- Start, relative to the origin
        // XMM3 <- Its pixel
        MOVQ      XMM0, [RBX]
        SUBPS     XMM0, [RCX].TVPR3Buffer.Origin
        CVTTPS2DQ XMM3, XMM0

        MOVQ      XMM1, [RBX + 8]
        SUBPS     XMM1, [RCX].TVPR3Buffer.Origin
        CVTTPS2DQ XMM7, XMM1
        PCMPEQD   XMM7, XMM3
        MOVMSKPS  EAX, XMM7
        CMP       EAX, 15
        JE        @Pixel

@Long:
        // Sort by Y
        MOVAPS    XMM2, XMM1
        MOVAPS    XMM3, XMM0
        SHUFPS    XMM2, XMM2, $55
        SHUFPS    XMM3, XMM3, $55
        CMPLTPS   XMM2, XMM3
        MOVAPS    XMM3, XMM0
        XORPS     XMM3, XMM1
        ANDPS     XMM3, XMM2
        XORPS     XMM0, XMM3                    // XMM0 <- [. . Y0 X0]
        XORPS     XMM1, XMM3                    // XMM1 <- [. . Y1 X1]
        PSLLD     XMM2, 31
        ORPS      XMM2, [RCX].TVPR3Buffer.One   // XMM2 <- Sign

        MOVAPS    XMM5, XMM0
        MOVAPS    XMM6, XMM1
        SHUFPS    XMM5, XMM5, $55               // Y0
        SHUFPS    XMM6, XMM6, $55               // Y1
        MOVAPS    XMM4, XMM6
        SUBPS     XMM4, XMM5                    // DY
        MOVSS     [RCX].TVPR3Buffer.MaxX, XMM1    // For @Flat
        SUBPS     XMM1, XMM0                    // XMM1 <- [. . DY DX]

        // Horizontal or in another band
        UCOMISS   XMM5, XMM6
        JAE       @NextEdge
        UCOMISS   XMM6, DWORD PTR [RCX].TVPR3Buffer.FirstRow
        JBE       @NextEdge
        UCOMISS   XMM5, DWORD PTR [RCX].TVPR3Buffer.LastRow
        JAE       @NextEdge

        // Abs(DX) > DY?
        MOVAPS    XMM3, XMM1
        ANDPS     XMM3, [RCX].TVPR3Buffer.AbsMask
        UCOMISS   XMM3, XMM4
        JA        @Flat

        MOVAPS    [RCX].TVPR3Buffer.Sign, XMM2
        SHUFPS    XMM0, XMM0, 0
        MOVAPS    [RCX].TVPR3Buffer.X0, XMM0
        MOVAPS    [RCX].TVPR3Buffer.Y0, XMM5

        DIVSS     XMM1, XMM4                    // K = DX / DY
        MAXSS     XMM3, DWORD PTR [RCX].TVPR3Buffer.Tiny
        DIVSS     XMM4, XMM3                    // DY / Abs(DX)
        SHUFPS    XMM1, XMM1, 0
        SHUFPS    XMM4, XMM4, 0
        MULPS     XMM4, [RCX].TVPR3Buffer.Half
        MULPS     XMM4, XMM2
        MOVAPS    [RCX].TVPR3Buffer.K, XMM1
        MOVAPS    [RCX].TVPR3Buffer.InvK, XMM4

        MINPS     XMM6, [RCX].TVPR3Buffer.LastRow
        MOVAPS    [RCX].TVPR3Buffer.Y1, XMM6

        // First row
        CVTTSS2SI EAX, XMM5
        CMP       EAX, [RCX].TVPR3Buffer.IntFirstRow
        CMOVL     EAX, [RCX].TVPR3Buffer.IntFirstRow
        CVTSI2SS  XMM7, EAX
        SHUFPS    XMM7, XMM7, 0
        ADDPS     XMM7, [RCX].TVPR3Buffer.Ramp
        MOVSXD    RAX, EAX
        MOV       R10, [RCX].TVPR3Buffer.Stride
        MOV       R8, RAX
        IMUL      R8, R10
        ADD       R8, [RCX].TVPR3Buffer.Values
        MOV       R9, RAX
        IMUL      R9, [RCX].TVPR3Buffer.MapStride
        ADD       R9, [RCX].TVPR3Buffer.Map

@Loop:
        MOVAPS    XMM0, XMM7
        MOVAPS    XMM1, XMM7
        ADDPS     XMM1, [RCX].TVPR3Buffer.One
        MAXPS     XMM0, [RCX].TVPR3Buffer.Y0
        MINPS     XMM0, [RCX].TVPR3Buffer.Y1    // Ya
        MINPS     XMM1, [RCX].TVPR3Buffer.Y1    // Yb
        MOVAPS    XMM2, XMM1
        SUBPS     XMM2, XMM0
        XORPS     XMM4, XMM4
        MOVAPS    XMM6, XMM2
        CMPNEQPS  XMM6, XMM4                    // D <> 0
        PACKSSDW  XMM6, XMM6
        PACKSSWB  XMM6, XMM6
        MOVD      R11D, XMM6                     // One byte per row
        MULPS     XMM2, [RCX].TVPR3Buffer.Sign  // D
        SUBPS     XMM0, [RCX].TVPR3Buffer.Y0
        SUBPS     XMM1, [RCX].TVPR3Buffer.Y0
        MULPS     XMM0, [RCX].TVPR3Buffer.K
        MULPS     XMM1, [RCX].TVPR3Buffer.K
        ADDPS     XMM0, [RCX].TVPR3Buffer.X0    // Xa
        ADDPS     XMM1, [RCX].TVPR3Buffer.X0    // Xb
        MOVAPS    XMM3, XMM0
        MINPS     XMM0, XMM1                    // Xl
        MAXPS     XMM1, XMM3                    // Xr
        CVTTPS2DQ XMM3, XMM0
        MOVDQA    [RCX].TVPR3Buffer.Column, XMM3
        CVTDQ2PS  XMM3, XMM3
        ADDPS     XMM0, XMM1
        MULPS     XMM0, [RCX].TVPR3Buffer.Half
        SUBPS     XMM0, XMM3                    // Average position
        SUBPS     XMM1, XMM3
        SUBPS     XMM1, [RCX].TVPR3Buffer.One
        MAXPS     XMM1, XMM4                    // Width inside the second pixel
        MULPS     XMM1, XMM1
        MULPS     XMM1, [RCX].TVPR3Buffer.InvK  // Q
        MULPS     XMM0, XMM2                    // M
        SUBPS     XMM2, XMM0
        ADDPS     XMM2, XMM1                    // D - M + Q
        SUBPS     XMM0, XMM1
        SUBPS     XMM0, XMM1                    // M - 2 * Q

        // Transpose
        MOVAPS    XMM3, XMM2
        UNPCKLPS  XMM3, XMM0
        UNPCKHPS  XMM2, XMM0
        MOVAPS    XMM5, XMM1
        UNPCKLPS  XMM5, XMM4
        UNPCKHPS  XMM1, XMM4
        MOVAPS    XMM0, XMM3
        MOVLHPS   XMM0, XMM5                    // Row 0
        MOVHLPS   XMM5, XMM3                    // Row 1
        MOVAPS    XMM3, XMM2
        MOVLHPS   XMM3, XMM1                    // Row 2
        MOVHLPS   XMM1, XMM2                    // Row 3

        MOV       EAX, DWORD PTR [RCX + TVPR3Buffer.Column + 0]
        MOVUPS    XMM2, [R8 + RAX * 4]
        ADDPS     XMM2, XMM0
        MOVUPS    [R8 + RAX * 4], XMM2
        LEA       EDX, [EAX + 2]
        SHR       EAX, BlockShift
        SHR       EDX, BlockShift
        OR        BYTE PTR [R9 + RAX], R11B
        OR        BYTE PTR [R9 + RDX], R11B
        SHR       R11D, 8
        ADD       R8, R10
        ADD       R9, [RCX].TVPR3Buffer.MapStride

        MOV       EAX, DWORD PTR [RCX + TVPR3Buffer.Column + 4]
        MOVUPS    XMM2, [R8 + RAX * 4]
        ADDPS     XMM2, XMM5
        MOVUPS    [R8 + RAX * 4], XMM2
        LEA       EDX, [EAX + 2]
        SHR       EAX, BlockShift
        SHR       EDX, BlockShift
        OR        BYTE PTR [R9 + RAX], R11B
        OR        BYTE PTR [R9 + RDX], R11B
        SHR       R11D, 8
        JZ        @NextEdge                     // The edge ends here
        ADD       R8, R10
        ADD       R9, [RCX].TVPR3Buffer.MapStride

        MOV       EAX, DWORD PTR [RCX + TVPR3Buffer.Column + 8]
        MOVUPS    XMM2, [R8 + RAX * 4]
        ADDPS     XMM2, XMM3
        MOVUPS    [R8 + RAX * 4], XMM2
        LEA       EDX, [EAX + 2]
        SHR       EAX, BlockShift
        SHR       EDX, BlockShift
        OR        BYTE PTR [R9 + RAX], R11B
        OR        BYTE PTR [R9 + RDX], R11B
        SHR       R11D, 8
        ADD       R8, R10
        ADD       R9, [RCX].TVPR3Buffer.MapStride

        MOV       EAX, DWORD PTR [RCX + TVPR3Buffer.Column + 12]
        MOVUPS    XMM2, [R8 + RAX * 4]
        ADDPS     XMM2, XMM1
        MOVUPS    [R8 + RAX * 4], XMM2
        LEA       EDX, [EAX + 2]
        SHR       EAX, BlockShift
        SHR       EDX, BlockShift
        OR        BYTE PTR [R9 + RAX], R11B
        OR        BYTE PTR [R9 + RDX], R11B
        SHR       R11D, 8
        ADD       R8, R10
        ADD       R9, [RCX].TVPR3Buffer.MapStride

        ADDPS     XMM7, [RCX].TVPR3Buffer.Four
        UCOMISS   XMM7, DWORD PTR [RCX].TVPR3Buffer.Y1
        JB        @Loop

        JMP       @NextEdge

@Pixel:
        // Inside a single pixel, like most edges of small text. No need to sort.
        // XMM3 <- [. . Row Column]
        MOVAPS    XMM2, XMM0
        UNPCKLPS  XMM2, XMM1                    // [Y1 Y0 X1 X0]
        MOVHLPS   XMM2, XMM2
        MOVAPS    XMM4, XMM2
        SHUFPS    XMM4, XMM4, $55
        UCOMISS   XMM2, XMM4
        JE        @NextEdge                     // Horizontal
        PSHUFD    XMM2, XMM3, $55
        MOVD      EDX, XMM2
        MOV       EAX, EDX
        SUB       EAX, [RCX].TVPR3Buffer.IntFirstRow
        CMP       EAX, [RCX].TVPR3Buffer.RowCount
        JAE       @NextEdge                     // In another band

        MOVD      EAX, XMM3
        MOV       R8, [RCX].TVPR3Buffer.Stride
        IMUL      R8, RDX
        ADD       R8, [RCX].TVPR3Buffer.Values
        LEA       R8, [R8 + RAX * 4]
        IMUL      RDX, [RCX].TVPR3Buffer.MapStride
        ADD       RDX, [RCX].TVPR3Buffer.Map
        LEA       R9D, [EAX + 1]
        SHR       EAX, BlockShift
        SHR       R9D, BlockShift
        MOV       BYTE PTR [RDX + RAX], 1
        MOV       BYTE PTR [RDX + R9], 1
        CVTDQ2PS  XMM5, XMM3

@PixelLoop:
        MOVAPS    XMM2, XMM1
        SUBPS     XMM2, XMM0
        SHUFPS    XMM2, XMM2, $55               // D
        MOVAPS    XMM4, XMM1
        SUBSS     XMM0, XMM5
        SUBSS     XMM4, XMM5
        ADDSS     XMM0, XMM4
        MULSS     XMM0, DWORD PTR [RCX].TVPR3Buffer.Half // Average position
        MULSS     XMM0, XMM2                    // M
        SUBSS     XMM2, XMM0                    // D - M
        ADDSS     XMM2, DWORD PTR [R8]
        MOVSS     DWORD PTR [R8], XMM2
        ADDSS     XMM0, DWORD PTR [R8 + 4]
        MOVSS     DWORD PTR [R8 + 4], XMM0

        // The next one is often in the same pixel
        MOVAPS    XMM0, XMM1
        ADD       RBX, 8
        DEC       ESI
        JZ        @Done
        MOVQ      XMM1, [RBX + 8]
        SUBPS     XMM1, [RCX].TVPR3Buffer.Origin
        CVTTPS2DQ XMM7, XMM1
        PCMPEQD   XMM7, XMM3
        MOVMSKPS  EAX, XMM7
        CMP       EAX, 15
        JE        @PixelLoop
        JMP       @Long

@Flat:
        // Abs(DX) > DY, one row at a time. XMM3 = Abs(DX), MaxX = X1
        MOVSS     DWORD PTR [RCX].TVPR3Buffer.X0, XMM0
        MOVSS     DWORD PTR [RCX].TVPR3Buffer.Y0, XMM5
        MOVSS     DWORD PTR [RCX].TVPR3Buffer.Sign, XMM2
        MOVAPS    XMM7, XMM0
        MINSS     XMM7, [RCX].TVPR3Buffer.MaxX
        MAXSS     XMM0, [RCX].TVPR3Buffer.MaxX
        MOVSS     [RCX].TVPR3Buffer.MinX, XMM7
        MOVSS     [RCX].TVPR3Buffer.MaxX, XMM0

        // K = DX / DY, Slope = Sign * DY / Abs(DX)
        DIVSS     XMM1, XMM4
        MOVSS     DWORD PTR [RCX].TVPR3Buffer.K, XMM1
        MULSS     XMM4, XMM2
        DIVSS     XMM4, XMM3
        MOVSS     [RCX].TVPR3Buffer.Slope, XMM4
        MULSS     XMM4, DWORD PTR [RCX].TVPR3Buffer.Half
        MOVSS     [RCX].TVPR3Buffer.HalfSlope, XMM4

        MINSS     XMM6, DWORD PTR [RCX].TVPR3Buffer.LastRow
        MOVSS     DWORD PTR [RCX].TVPR3Buffer.Y1, XMM6

        // First row
        CVTTSS2SI EAX, XMM5
        CMP       EAX, [RCX].TVPR3Buffer.IntFirstRow
        CMOVL     EAX, [RCX].TVPR3Buffer.IntFirstRow
        MOVSXD    RAX, EAX
        MOV       R8, RAX
        IMUL      R8, [RCX].TVPR3Buffer.Stride
        ADD       R8, [RCX].TVPR3Buffer.Values
        MOV       R9, RAX
        IMUL      R9, [RCX].TVPR3Buffer.MapStride
        ADD       R9, [RCX].TVPR3Buffer.Map
        CVTSI2SS  XMM7, EAX
        ADDSS     XMM7, DWORD PTR [RCX].TVPR3Buffer.One     // XMM7 <- Row + 1

        // Start of the edge or the band
        MOVAPS    XMM0, XMM5
        MAXSS     XMM0, DWORD PTR [RCX].TVPR3Buffer.FirstRow // XMM0 <- Ya
        MOVAPS    XMM1, XMM0
        SUBSS     XMM1, XMM5
        MULSS     XMM1, DWORD PTR [RCX].TVPR3Buffer.K
        ADDSS     XMM1, DWORD PTR [RCX].TVPR3Buffer.X0
        MINSS     XMM1, [RCX].TVPR3Buffer.MaxX
        MAXSS     XMM1, [RCX].TVPR3Buffer.MinX              // XMM1 <- Xa

@FlatLoop:
        // End of the edge in this row
        MOVAPS    XMM2, XMM7
        MINSS     XMM2, DWORD PTR [RCX].TVPR3Buffer.Y1      // Yb
        MOVAPS    XMM3, XMM2
        SUBSS     XMM3, DWORD PTR [RCX].TVPR3Buffer.Y0
        MULSS     XMM3, DWORD PTR [RCX].TVPR3Buffer.K
        ADDSS     XMM3, DWORD PTR [RCX].TVPR3Buffer.X0
        MINSS     XMM3, [RCX].TVPR3Buffer.MaxX
        MAXSS     XMM3, [RCX].TVPR3Buffer.MinX              // Xb
        MOVAPS    XMM4, XMM2
        SUBSS     XMM4, XMM0
        MULSS     XMM4, DWORD PTR [RCX].TVPR3Buffer.Sign    // D
        MOVAPS    XMM0, XMM2                    // Next Ya

        MOVAPS    XMM5, XMM1
        MINSS     XMM5, XMM3                    // Xl
        MAXSS     XMM1, XMM3                    // Xr
        CVTTSS2SI EAX, XMM5                    // Column
        CVTTSS2SI EDX, XMM1                    // LastColumn

        LEA       R10D, [EAX + 1]
        CMP       EDX, R10D
        JG        @Wide

        // One or two pixels, same as in @Loop
        CVTSI2SS  XMM6, EAX
        SUBSS     XMM5, XMM6
        SUBSS     XMM1, XMM6
        ADDSS     XMM5, XMM1
        MULSS     XMM5, DWORD PTR [RCX].TVPR3Buffer.Half
        MULSS     XMM5, XMM4                    // M
        XORPS     XMM6, XMM6
        SUBSS     XMM1, DWORD PTR [RCX].TVPR3Buffer.One
        MAXSS     XMM1, XMM6
        MULSS     XMM1, XMM1
        MULSS     XMM1, [RCX].TVPR3Buffer.HalfSlope         // Q
        SUBSS     XMM4, XMM5
        ADDSS     XMM4, XMM1                    // D - M + Q
        SUBSS     XMM5, XMM1
        SUBSS     XMM5, XMM1                    // M - 2 * Q
        ADDSS     XMM4, DWORD PTR [R8 + RAX * 4]
        ADDSS     XMM5, DWORD PTR [R8 + RAX * 4 + 4]
        ADDSS     XMM1, DWORD PTR [R8 + RAX * 4 + 8]
        MOVSS     DWORD PTR [R8 + RAX * 4], XMM4
        MOVSS     DWORD PTR [R8 + RAX * 4 + 4], XMM5
        MOVSS     DWORD PTR [R8 + RAX * 4 + 8], XMM1

        LEA       EDX, [EAX + 2]
        SHR       EAX, BlockShift
        SHR       EDX, BlockShift
        MOV       BYTE PTR [R9 + RAX], 1
        MOV       BYTE PTR [R9 + RDX], 1
        JMP       @NextRow

@Wide:
        // First pixel, a triangle
        CVTSI2SS  XMM6, R10D
        SUBSS     XMM6, XMM5                    // F
        MOVAPS    XMM2, XMM6
        MULSS     XMM2, XMM2
        MULSS     XMM2, [RCX].TVPR3Buffer.HalfSlope
        ADDSS     XMM6, DWORD PTR [RCX].TVPR3Buffer.Half
        MULSS     XMM6, [RCX].TVPR3Buffer.Slope
        SUBSS     XMM6, XMM2                    // Second pixel
        ADDSS     XMM2, DWORD PTR [R8 + RAX * 4]
        ADDSS     XMM6, DWORD PTR [R8 + RAX * 4 + 4]
        MOVSS     DWORD PTR [R8 + RAX * 4], XMM2
        MOVSS     DWORD PTR [R8 + RAX * 4 + 4], XMM6

        // Last pixel, all but a triangle
        CVTSI2SS  XMM6, EDX
        SUBSS     XMM1, XMM6
        MULSS     XMM1, XMM1
        MULSS     XMM1, [RCX].TVPR3Buffer.HalfSlope
        SUBSS     XMM4, XMM1
        SUBSS     XMM6, DWORD PTR [RCX].TVPR3Buffer.Half
        SUBSS     XMM6, XMM5
        MULSS     XMM6, [RCX].TVPR3Buffer.Slope
        SUBSS     XMM4, XMM6
        ADDSS     XMM4, DWORD PTR [R8 + RDX * 4]
        ADDSS     XMM1, DWORD PTR [R8 + RDX * 4 + 4]
        MOVSS     DWORD PTR [R8 + RDX * 4], XMM4
        MOVSS     DWORD PTR [R8 + RDX * 4 + 4], XMM1

        // Pixels in the middle
        MOVSS     XMM2, [RCX].TVPR3Buffer.Slope
        INC       R10D
        CMP       R10D, EDX
        JGE       @Mark
@Middle:
        MOVSS     XMM6, DWORD PTR [R8 + R10 * 4]
        ADDSS     XMM6, XMM2
        MOVSS     DWORD PTR [R8 + R10 * 4], XMM6
        INC       R10D
        CMP       R10D, EDX
        JL        @Middle

@Mark:
        INC       EDX
        SHR       EAX, BlockShift
        SHR       EDX, BlockShift
@MarkLoop:
        MOV       BYTE PTR [R9 + RAX], 1
        INC       EAX
        CMP       EAX, EDX
        JLE       @MarkLoop

@NextRow:
        MOVAPS    XMM1, XMM3                    // Next Xa
        ADDSS     XMM7, DWORD PTR [RCX].TVPR3Buffer.One
        ADD       R8, [RCX].TVPR3Buffer.Stride
        ADD       R9, [RCX].TVPR3Buffer.MapStride
        UCOMISS   XMM0, DWORD PTR [RCX].TVPR3Buffer.Y1
        JB        @FlatLoop
@NextEdge:
        ADD       RBX, 8
        DEC       ESI
        JNZ       @Edge
@Done:

{$else}
  // EAX <- Buffer
  // EDX <- P
  // ECX <- Count
        PUSH      EBX
        PUSH      ESI
        PUSH      EDI
        PUSH      EBP
        PUSH      ECX                           // [ESP] <- Count
        MOV       EBX, EAX
        MOV       EBP, EDX

@Edge:

        // XMM0 <- Start, relative to the origin
        // XMM3 <- Its pixel
        MOVQ      XMM0, [EBP]
        SUBPS     XMM0, [EBX].TVPR3Buffer.Origin
        CVTTPS2DQ XMM3, XMM0

        MOVQ      XMM1, [EBP + 8]
        SUBPS     XMM1, [EBX].TVPR3Buffer.Origin
        CVTTPS2DQ XMM7, XMM1
        PCMPEQD   XMM7, XMM3
        MOVMSKPS  EAX, XMM7
        CMP       EAX, 15
        JE        @Pixel

@Long:
        // Sort by Y
        MOVAPS    XMM2, XMM1
        MOVAPS    XMM3, XMM0
        SHUFPS    XMM2, XMM2, $55
        SHUFPS    XMM3, XMM3, $55
        CMPLTPS   XMM2, XMM3
        MOVAPS    XMM3, XMM0
        XORPS     XMM3, XMM1
        ANDPS     XMM3, XMM2
        XORPS     XMM0, XMM3                    // XMM0 <- [. . Y0 X0]
        XORPS     XMM1, XMM3                    // XMM1 <- [. . Y1 X1]
        PSLLD     XMM2, 31
        ORPS      XMM2, [EBX].TVPR3Buffer.One   // XMM2 <- Sign

        MOVAPS    XMM5, XMM0
        MOVAPS    XMM6, XMM1
        SHUFPS    XMM5, XMM5, $55               // Y0
        SHUFPS    XMM6, XMM6, $55               // Y1
        MOVAPS    XMM4, XMM6
        SUBPS     XMM4, XMM5                    // DY
        MOVSS     [EBX].TVPR3Buffer.MaxX, XMM1    // For @Flat
        SUBPS     XMM1, XMM0                    // XMM1 <- [. . DY DX]

        // Horizontal or in another band
        UCOMISS   XMM5, XMM6
        JAE       @NextEdge
        UCOMISS   XMM6, DWORD PTR [EBX].TVPR3Buffer.FirstRow
        JBE       @NextEdge
        UCOMISS   XMM5, DWORD PTR [EBX].TVPR3Buffer.LastRow
        JAE       @NextEdge

        // Abs(DX) > DY?
        MOVAPS    XMM3, XMM1
        ANDPS     XMM3, [EBX].TVPR3Buffer.AbsMask
        UCOMISS   XMM3, XMM4
        JA        @Flat

        MOVAPS    [EBX].TVPR3Buffer.Sign, XMM2
        SHUFPS    XMM0, XMM0, 0
        MOVAPS    [EBX].TVPR3Buffer.X0, XMM0
        MOVAPS    [EBX].TVPR3Buffer.Y0, XMM5

        DIVSS     XMM1, XMM4                    // K = DX / DY
        MAXSS     XMM3, DWORD PTR [EBX].TVPR3Buffer.Tiny
        DIVSS     XMM4, XMM3                    // DY / Abs(DX)
        SHUFPS    XMM1, XMM1, 0
        SHUFPS    XMM4, XMM4, 0
        MULPS     XMM4, [EBX].TVPR3Buffer.Half
        MULPS     XMM4, XMM2
        MOVAPS    [EBX].TVPR3Buffer.K, XMM1
        MOVAPS    [EBX].TVPR3Buffer.InvK, XMM4

        MINPS     XMM6, [EBX].TVPR3Buffer.LastRow
        MOVAPS    [EBX].TVPR3Buffer.Y1, XMM6

        // First row
        CVTTSS2SI EAX, XMM5
        CMP       EAX, [EBX].TVPR3Buffer.IntFirstRow
        CMOVL     EAX, [EBX].TVPR3Buffer.IntFirstRow
        CVTSI2SS  XMM7, EAX
        SHUFPS    XMM7, XMM7, 0
        ADDPS     XMM7, [EBX].TVPR3Buffer.Ramp
        MOV       ESI, EAX
        IMUL      ESI, [EBX].TVPR3Buffer.Stride
        ADD       ESI, [EBX].TVPR3Buffer.Values
        MOV       EDI, EAX
        IMUL      EDI, [EBX].TVPR3Buffer.MapStride
        ADD       EDI, [EBX].TVPR3Buffer.Map

@Loop:
        MOVAPS    XMM0, XMM7
        MOVAPS    XMM1, XMM7
        ADDPS     XMM1, [EBX].TVPR3Buffer.One
        MAXPS     XMM0, [EBX].TVPR3Buffer.Y0
        MINPS     XMM0, [EBX].TVPR3Buffer.Y1    // Ya
        MINPS     XMM1, [EBX].TVPR3Buffer.Y1    // Yb
        MOVAPS    XMM2, XMM1
        SUBPS     XMM2, XMM0
        XORPS     XMM4, XMM4
        MOVAPS    XMM6, XMM2
        CMPNEQPS  XMM6, XMM4                    // D <> 0
        PACKSSDW  XMM6, XMM6
        PACKSSWB  XMM6, XMM6
        MOVD      ECX, XMM6                     // One byte per row
        MULPS     XMM2, [EBX].TVPR3Buffer.Sign  // D
        SUBPS     XMM0, [EBX].TVPR3Buffer.Y0
        SUBPS     XMM1, [EBX].TVPR3Buffer.Y0
        MULPS     XMM0, [EBX].TVPR3Buffer.K
        MULPS     XMM1, [EBX].TVPR3Buffer.K
        ADDPS     XMM0, [EBX].TVPR3Buffer.X0    // Xa
        ADDPS     XMM1, [EBX].TVPR3Buffer.X0    // Xb
        MOVAPS    XMM3, XMM0
        MINPS     XMM0, XMM1                    // Xl
        MAXPS     XMM1, XMM3                    // Xr
        CVTTPS2DQ XMM3, XMM0
        MOVDQA    [EBX].TVPR3Buffer.Column, XMM3
        CVTDQ2PS  XMM3, XMM3
        ADDPS     XMM0, XMM1
        MULPS     XMM0, [EBX].TVPR3Buffer.Half
        SUBPS     XMM0, XMM3                    // Average position
        SUBPS     XMM1, XMM3
        SUBPS     XMM1, [EBX].TVPR3Buffer.One
        MAXPS     XMM1, XMM4                    // Width inside the second pixel
        MULPS     XMM1, XMM1
        MULPS     XMM1, [EBX].TVPR3Buffer.InvK  // Q
        MULPS     XMM0, XMM2                    // M
        SUBPS     XMM2, XMM0
        ADDPS     XMM2, XMM1                    // D - M + Q
        SUBPS     XMM0, XMM1
        SUBPS     XMM0, XMM1                    // M - 2 * Q

        // Transpose
        MOVAPS    XMM3, XMM2
        UNPCKLPS  XMM3, XMM0
        UNPCKHPS  XMM2, XMM0
        MOVAPS    XMM5, XMM1
        UNPCKLPS  XMM5, XMM4
        UNPCKHPS  XMM1, XMM4
        MOVAPS    XMM0, XMM3
        MOVLHPS   XMM0, XMM5                    // Row 0
        MOVHLPS   XMM5, XMM3                    // Row 1
        MOVAPS    XMM3, XMM2
        MOVLHPS   XMM3, XMM1                    // Row 2
        MOVHLPS   XMM1, XMM2                    // Row 3

        MOV       EAX, DWORD PTR [EBX + TVPR3Buffer.Column + 0]
        MOVUPS    XMM2, [ESI + EAX * 4]
        ADDPS     XMM2, XMM0
        MOVUPS    [ESI + EAX * 4], XMM2
        LEA       EDX, [EAX + 2]
        SHR       EAX, BlockShift
        SHR       EDX, BlockShift
        OR        BYTE PTR [EDI + EAX], CL
        OR        BYTE PTR [EDI + EDX], CL
        SHR       ECX, 8
        ADD       ESI, [EBX].TVPR3Buffer.Stride
        ADD       EDI, [EBX].TVPR3Buffer.MapStride

        MOV       EAX, DWORD PTR [EBX + TVPR3Buffer.Column + 4]
        MOVUPS    XMM2, [ESI + EAX * 4]
        ADDPS     XMM2, XMM5
        MOVUPS    [ESI + EAX * 4], XMM2
        LEA       EDX, [EAX + 2]
        SHR       EAX, BlockShift
        SHR       EDX, BlockShift
        OR        BYTE PTR [EDI + EAX], CL
        OR        BYTE PTR [EDI + EDX], CL
        SHR       ECX, 8
        JZ        @NextEdge                     // The edge ends here
        ADD       ESI, [EBX].TVPR3Buffer.Stride
        ADD       EDI, [EBX].TVPR3Buffer.MapStride

        MOV       EAX, DWORD PTR [EBX + TVPR3Buffer.Column + 8]
        MOVUPS    XMM2, [ESI + EAX * 4]
        ADDPS     XMM2, XMM3
        MOVUPS    [ESI + EAX * 4], XMM2
        LEA       EDX, [EAX + 2]
        SHR       EAX, BlockShift
        SHR       EDX, BlockShift
        OR        BYTE PTR [EDI + EAX], CL
        OR        BYTE PTR [EDI + EDX], CL
        SHR       ECX, 8
        ADD       ESI, [EBX].TVPR3Buffer.Stride
        ADD       EDI, [EBX].TVPR3Buffer.MapStride

        MOV       EAX, DWORD PTR [EBX + TVPR3Buffer.Column + 12]
        MOVUPS    XMM2, [ESI + EAX * 4]
        ADDPS     XMM2, XMM1
        MOVUPS    [ESI + EAX * 4], XMM2
        LEA       EDX, [EAX + 2]
        SHR       EAX, BlockShift
        SHR       EDX, BlockShift
        OR        BYTE PTR [EDI + EAX], CL
        OR        BYTE PTR [EDI + EDX], CL
        SHR       ECX, 8
        ADD       ESI, [EBX].TVPR3Buffer.Stride
        ADD       EDI, [EBX].TVPR3Buffer.MapStride

        ADDPS     XMM7, [EBX].TVPR3Buffer.Four
        UCOMISS   XMM7, DWORD PTR [EBX].TVPR3Buffer.Y1
        JB        @Loop

        JMP       @NextEdge

@Pixel:
        // Inside a single pixel, like most edges of small text. No need to sort.
        // XMM3 <- [. . Row Column]
        MOVAPS    XMM2, XMM0
        UNPCKLPS  XMM2, XMM1                    // [Y1 Y0 X1 X0]
        MOVHLPS   XMM2, XMM2
        MOVAPS    XMM4, XMM2
        SHUFPS    XMM4, XMM4, $55
        UCOMISS   XMM2, XMM4
        JE        @NextEdge                     // Horizontal
        PSHUFD    XMM2, XMM3, $55
        MOVD      EDX, XMM2
        MOV       EAX, EDX
        SUB       EAX, [EBX].TVPR3Buffer.IntFirstRow
        CMP       EAX, [EBX].TVPR3Buffer.RowCount
        JAE       @NextEdge                     // In another band

        MOVD      EAX, XMM3
        MOV       ESI, [EBX].TVPR3Buffer.Stride
        IMUL      ESI, EDX
        ADD       ESI, [EBX].TVPR3Buffer.Values
        LEA       ESI, [ESI + EAX * 4]
        IMUL      EDX, [EBX].TVPR3Buffer.MapStride
        ADD       EDX, [EBX].TVPR3Buffer.Map
        LEA       ECX, [EAX + 1]
        SHR       EAX, BlockShift
        SHR       ECX, BlockShift
        MOV       BYTE PTR [EDX + EAX], 1
        MOV       BYTE PTR [EDX + ECX], 1
        CVTDQ2PS  XMM5, XMM3

@PixelLoop:
        MOVAPS    XMM2, XMM1
        SUBPS     XMM2, XMM0
        SHUFPS    XMM2, XMM2, $55               // D
        MOVAPS    XMM4, XMM1
        SUBSS     XMM0, XMM5
        SUBSS     XMM4, XMM5
        ADDSS     XMM0, XMM4
        MULSS     XMM0, DWORD PTR [EBX].TVPR3Buffer.Half // Average position
        MULSS     XMM0, XMM2                    // M
        SUBSS     XMM2, XMM0                    // D - M
        ADDSS     XMM2, DWORD PTR [ESI]
        MOVSS     DWORD PTR [ESI], XMM2
        ADDSS     XMM0, DWORD PTR [ESI + 4]
        MOVSS     DWORD PTR [ESI + 4], XMM0

        // The next one is often in the same pixel
        MOVAPS    XMM0, XMM1
        ADD       EBP, 8
        DEC       DWORD PTR [ESP]
        JZ        @Done
        MOVQ      XMM1, [EBP + 8]
        SUBPS     XMM1, [EBX].TVPR3Buffer.Origin
        CVTTPS2DQ XMM7, XMM1
        PCMPEQD   XMM7, XMM3
        MOVMSKPS  EAX, XMM7
        CMP       EAX, 15
        JE        @PixelLoop
        JMP       @Long

@Flat:
        // Abs(DX) > DY, one row at a time. XMM3 = Abs(DX), MaxX = X1
        MOVSS     DWORD PTR [EBX].TVPR3Buffer.X0, XMM0
        MOVSS     DWORD PTR [EBX].TVPR3Buffer.Y0, XMM5
        MOVSS     DWORD PTR [EBX].TVPR3Buffer.Sign, XMM2
        MOVAPS    XMM7, XMM0
        MINSS     XMM7, [EBX].TVPR3Buffer.MaxX
        MAXSS     XMM0, [EBX].TVPR3Buffer.MaxX
        MOVSS     [EBX].TVPR3Buffer.MinX, XMM7
        MOVSS     [EBX].TVPR3Buffer.MaxX, XMM0

        // K = DX / DY, Slope = Sign * DY / Abs(DX)
        DIVSS     XMM1, XMM4
        MOVSS     DWORD PTR [EBX].TVPR3Buffer.K, XMM1
        MULSS     XMM4, XMM2
        DIVSS     XMM4, XMM3
        MOVSS     [EBX].TVPR3Buffer.Slope, XMM4
        MULSS     XMM4, DWORD PTR [EBX].TVPR3Buffer.Half
        MOVSS     [EBX].TVPR3Buffer.HalfSlope, XMM4

        MINSS     XMM6, DWORD PTR [EBX].TVPR3Buffer.LastRow
        MOVSS     DWORD PTR [EBX].TVPR3Buffer.Y1, XMM6

        // First row
        CVTTSS2SI EAX, XMM5
        CMP       EAX, [EBX].TVPR3Buffer.IntFirstRow
        CMOVL     EAX, [EBX].TVPR3Buffer.IntFirstRow
        MOV       ESI, EAX
        IMUL      ESI, [EBX].TVPR3Buffer.Stride
        ADD       ESI, [EBX].TVPR3Buffer.Values
        MOV       EDI, EAX
        IMUL      EDI, [EBX].TVPR3Buffer.MapStride
        ADD       EDI, [EBX].TVPR3Buffer.Map
        CVTSI2SS  XMM7, EAX
        ADDSS     XMM7, DWORD PTR [EBX].TVPR3Buffer.One     // XMM7 <- Row + 1

        // Start of the edge or the band
        MOVAPS    XMM0, XMM5
        MAXSS     XMM0, DWORD PTR [EBX].TVPR3Buffer.FirstRow // XMM0 <- Ya
        MOVAPS    XMM1, XMM0
        SUBSS     XMM1, XMM5
        MULSS     XMM1, DWORD PTR [EBX].TVPR3Buffer.K
        ADDSS     XMM1, DWORD PTR [EBX].TVPR3Buffer.X0
        MINSS     XMM1, [EBX].TVPR3Buffer.MaxX
        MAXSS     XMM1, [EBX].TVPR3Buffer.MinX              // XMM1 <- Xa

@FlatLoop:
        // End of the edge in this row
        MOVAPS    XMM2, XMM7
        MINSS     XMM2, DWORD PTR [EBX].TVPR3Buffer.Y1      // Yb
        MOVAPS    XMM3, XMM2
        SUBSS     XMM3, DWORD PTR [EBX].TVPR3Buffer.Y0
        MULSS     XMM3, DWORD PTR [EBX].TVPR3Buffer.K
        ADDSS     XMM3, DWORD PTR [EBX].TVPR3Buffer.X0
        MINSS     XMM3, [EBX].TVPR3Buffer.MaxX
        MAXSS     XMM3, [EBX].TVPR3Buffer.MinX              // Xb
        MOVAPS    XMM4, XMM2
        SUBSS     XMM4, XMM0
        MULSS     XMM4, DWORD PTR [EBX].TVPR3Buffer.Sign    // D
        MOVAPS    XMM0, XMM2                    // Next Ya

        MOVAPS    XMM5, XMM1
        MINSS     XMM5, XMM3                    // Xl
        MAXSS     XMM1, XMM3                    // Xr
        CVTTSS2SI EAX, XMM5                    // Column
        CVTTSS2SI EDX, XMM1                    // LastColumn

        LEA       ECX, [EAX + 1]
        CMP       EDX, ECX
        JG        @Wide

        // One or two pixels, same as in @Loop
        CVTSI2SS  XMM6, EAX
        SUBSS     XMM5, XMM6
        SUBSS     XMM1, XMM6
        ADDSS     XMM5, XMM1
        MULSS     XMM5, DWORD PTR [EBX].TVPR3Buffer.Half
        MULSS     XMM5, XMM4                    // M
        XORPS     XMM6, XMM6
        SUBSS     XMM1, DWORD PTR [EBX].TVPR3Buffer.One
        MAXSS     XMM1, XMM6
        MULSS     XMM1, XMM1
        MULSS     XMM1, [EBX].TVPR3Buffer.HalfSlope         // Q
        SUBSS     XMM4, XMM5
        ADDSS     XMM4, XMM1                    // D - M + Q
        SUBSS     XMM5, XMM1
        SUBSS     XMM5, XMM1                    // M - 2 * Q
        ADDSS     XMM4, DWORD PTR [ESI + EAX * 4]
        ADDSS     XMM5, DWORD PTR [ESI + EAX * 4 + 4]
        ADDSS     XMM1, DWORD PTR [ESI + EAX * 4 + 8]
        MOVSS     DWORD PTR [ESI + EAX * 4], XMM4
        MOVSS     DWORD PTR [ESI + EAX * 4 + 4], XMM5
        MOVSS     DWORD PTR [ESI + EAX * 4 + 8], XMM1

        LEA       EDX, [EAX + 2]
        SHR       EAX, BlockShift
        SHR       EDX, BlockShift
        MOV       BYTE PTR [EDI + EAX], 1
        MOV       BYTE PTR [EDI + EDX], 1
        JMP       @NextRow

@Wide:
        // First pixel, a triangle
        CVTSI2SS  XMM6, ECX
        SUBSS     XMM6, XMM5                    // F
        MOVAPS    XMM2, XMM6
        MULSS     XMM2, XMM2
        MULSS     XMM2, [EBX].TVPR3Buffer.HalfSlope
        ADDSS     XMM6, DWORD PTR [EBX].TVPR3Buffer.Half
        MULSS     XMM6, [EBX].TVPR3Buffer.Slope
        SUBSS     XMM6, XMM2                    // Second pixel
        ADDSS     XMM2, DWORD PTR [ESI + EAX * 4]
        ADDSS     XMM6, DWORD PTR [ESI + EAX * 4 + 4]
        MOVSS     DWORD PTR [ESI + EAX * 4], XMM2
        MOVSS     DWORD PTR [ESI + EAX * 4 + 4], XMM6

        // Last pixel, all but a triangle
        CVTSI2SS  XMM6, EDX
        SUBSS     XMM1, XMM6
        MULSS     XMM1, XMM1
        MULSS     XMM1, [EBX].TVPR3Buffer.HalfSlope
        SUBSS     XMM4, XMM1
        SUBSS     XMM6, DWORD PTR [EBX].TVPR3Buffer.Half
        SUBSS     XMM6, XMM5
        MULSS     XMM6, [EBX].TVPR3Buffer.Slope
        SUBSS     XMM4, XMM6
        ADDSS     XMM4, DWORD PTR [ESI + EDX * 4]
        ADDSS     XMM1, DWORD PTR [ESI + EDX * 4 + 4]
        MOVSS     DWORD PTR [ESI + EDX * 4], XMM4
        MOVSS     DWORD PTR [ESI + EDX * 4 + 4], XMM1

        // Pixels in the middle
        MOVSS     XMM2, [EBX].TVPR3Buffer.Slope
        INC       ECX
        CMP       ECX, EDX
        JGE       @Mark
@Middle:
        MOVSS     XMM6, DWORD PTR [ESI + ECX * 4]
        ADDSS     XMM6, XMM2
        MOVSS     DWORD PTR [ESI + ECX * 4], XMM6
        INC       ECX
        CMP       ECX, EDX
        JL        @Middle

@Mark:
        INC       EDX
        SHR       EAX, BlockShift
        SHR       EDX, BlockShift
@MarkLoop:
        MOV       BYTE PTR [EDI + EAX], 1
        INC       EAX
        CMP       EAX, EDX
        JLE       @MarkLoop

@NextRow:
        MOVAPS    XMM1, XMM3                    // Next Xa
        ADDSS     XMM7, DWORD PTR [EBX].TVPR3Buffer.One
        ADD       ESI, [EBX].TVPR3Buffer.Stride
        ADD       EDI, [EBX].TVPR3Buffer.MapStride
        UCOMISS   XMM0, DWORD PTR [EBX].TVPR3Buffer.Y1
        JB        @FlatLoop
@NextEdge:
        ADD       EBP, 8
        DEC       DWORD PTR [ESP]
        JNZ       @Edge
@Done:
        POP       ECX
        POP       EBP
        POP       EDI
        POP       ESI
        POP       EBX
{$ifend}
end;
{$ifend}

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
//      CalcRanges
//
//------------------------------------------------------------------------------
// Range i: Points[i * RangeSize]..Points[(i + 1) * RangeSize]. The edges follow each other,
// so with many short edges most ranges are in only one or two bands.
//
// A range can include the end of one contour and the start of the next. It only gets
// larger than necessary.
procedure CalcRanges_Pas(P: PFloatPoint; Range: PVPR3Range; Count: Integer; const Bounds: TFloatRect;
  Origin: Single);
var
  i: Integer;
  R: TFloatRect;
begin
  while (Count > 0) do
  begin
    R.TopLeft := P^;
    R.BottomRight := P^;
    for i := 1 to Min(RangeSize, Count) do
    begin
      Inc(P);
      if (P.X < R.Left) then
        R.Left := P.X;
      if (P.X > R.Right) then
        R.Right := P.X;
      if (P.Y < R.Top) then
        R.Top := P.Y;
      if (P.Y > R.Bottom) then
        R.Bottom := P.Y;
    end;
    Range.Clipped := Ord((R.Left < Bounds.Left) or (R.Top < Bounds.Top) or (R.Right > Bounds.Right) or (R.Bottom > Bounds.Bottom));
    R.Top := Max(R.Top - Origin, 0);
    R.Bottom := Max(R.Bottom - Origin, 0);
    Range.Top := PInteger(@R.Top)^;
    Range.Bottom := PInteger(@R.Bottom)^;
    Inc(Range);
    Dec(Count, RangeSize);
  end;
end;

{$if defined(VPR3_SSE2)}
procedure CalcRanges_SSE2(P: PFloatPoint; Range: PVPR3Range; Count: Integer; const Bounds: TFloatRect;
  Origin: Single);
asm
{$if defined(TARGET_x64)}
  // RCX <- P
  // RDX <- Range
  // R8D <- Count
  // R9 <- Bounds
  // Stack <- Origin
  .SAVENV XMM6
        MOVSS     XMM3, Origin
        SHUFPS    XMM3, XMM3, 0
        XORPS     XMM5, XMM5
        MOVUPS    XMM6, [R9]
        PCMPEQD   XMM4, XMM4
        PSLLD     XMM4, 31
        PSLLDQ    XMM4, 8
        XORPS     XMM6, XMM4                    // XMM6 <- [-Bottom -Right Top Left]
        MOVQ      XMM0, [RCX]
        MOVLHPS   XMM0, XMM0                    // Min
@Range:
        MOVAPS    XMM1, XMM0                    // Max
        MOV       EAX, RangeSize
@Loop:
        CMP       R8D, 1
        JLE       @Last
        MOVUPS    XMM2, [RCX + 8]
        ADD       RCX, 16
        MINPS     XMM0, XMM2
        MAXPS     XMM1, XMM2
        SUB       R8D, 2
        SUB       EAX, 2
        JNZ       @Loop
        JMP       @Store
@Last:
        JL        @Store
        MOVQ      XMM2, [RCX + 8]
        MOVLHPS   XMM2, XMM2
        MINPS     XMM0, XMM2
        MAXPS     XMM1, XMM2
        DEC       R8D
@Store:
        MOVHLPS   XMM4, XMM0
        MINPS     XMM0, XMM4
        MOVHLPS   XMM4, XMM1
        MAXPS     XMM1, XMM4
        MOVAPS    XMM4, XMM0
        UNPCKLPS  XMM4, XMM1                    // [MaxY MinY MaxX MinX]
        SUBPS     XMM4, XMM3
        MAXPS     XMM4, XMM5
        MOVHPS    [RDX], XMM4
        MOVLHPS   XMM0, XMM1
        PCMPEQD   XMM4, XMM4
        PSLLD     XMM4, 31
        PSLLDQ    XMM4, 8
        XORPS     XMM0, XMM4                    // [-MaxY -MaxX MinY MinX]
        CMPLTPS   XMM0, XMM6
        MOVMSKPS  EAX, XMM0
        MOV       [RDX + 8], EAX
        ADD       RDX, 16
        MOVHLPS   XMM0, XMM2                    // Last point = first of the next range
        MOVLHPS   XMM0, XMM0
        TEST      R8D, R8D
        JG        @Range
{$else}
  // EAX <- P
  // EDX <- Range
  // ECX <- Count
        PUSH      EBX
        MOV       EBX, Bounds
        MOVUPS    XMM6, [EBX]
        PCMPEQD   XMM4, XMM4
        PSLLD     XMM4, 31
        PSLLDQ    XMM4, 8
        XORPS     XMM6, XMM4                    // XMM6 <- [-Bottom -Right Top Left]
        MOVSS     XMM3, Origin
        SHUFPS    XMM3, XMM3, 0
        XORPS     XMM5, XMM5
        MOVQ      XMM0, [EAX]
        MOVLHPS   XMM0, XMM0                    // Min
@Range:
        MOVAPS    XMM1, XMM0                    // Max
        MOV       EBX, RangeSize
@Loop:
        CMP       ECX, 1
        JLE       @Last
        MOVUPS    XMM2, [EAX + 8]
        ADD       EAX, 16
        MINPS     XMM0, XMM2
        MAXPS     XMM1, XMM2
        SUB       ECX, 2
        SUB       EBX, 2
        JNZ       @Loop
        JMP       @Store
@Last:
        JL        @Store
        MOVQ      XMM2, [EAX + 8]
        MOVLHPS   XMM2, XMM2
        MINPS     XMM0, XMM2
        MAXPS     XMM1, XMM2
        DEC       ECX
@Store:
        MOVHLPS   XMM4, XMM0
        MINPS     XMM0, XMM4
        MOVHLPS   XMM4, XMM1
        MAXPS     XMM1, XMM4
        MOVAPS    XMM4, XMM0
        UNPCKLPS  XMM4, XMM1                    // [MaxY MinY MaxX MinX]
        SUBPS     XMM4, XMM3
        MAXPS     XMM4, XMM5
        MOVHPS    [EDX], XMM4
        MOVLHPS   XMM0, XMM1
        PCMPEQD   XMM4, XMM4
        PSLLD     XMM4, 31
        PSLLDQ    XMM4, 8
        XORPS     XMM0, XMM4                    // [-MaxY -MaxX MinY MinX]
        CMPLTPS   XMM0, XMM6
        MOVMSKPS  EBX, XMM0
        MOV       [EDX + 8], EBX
        ADD       EDX, 16
        MOVHLPS   XMM0, XMM2                    // Last point = first of the next range
        MOVLHPS   XMM0, XMM0
        TEST      ECX, ECX
        JG        @Range
        POP       EBX
{$ifend}
end;
{$ifend}


//------------------------------------------------------------------------------
//
//      SumBlocks
//
//------------------------------------------------------------------------------
procedure SumBlocks_Pas(Src, Dst: PSingleArray; Map: PByte; Count: Integer; Sum: Single);
var
  i: Integer;
  A, B, C, D: Single;
begin
  (*
  ** One edge down and one up:
  **
  **    Src before    0    0.6  0.4  0    0   -0.3 -0.7  0
  **    Dst           0    0.6  1.0  1.0  1.0  0.7  0    0
  **    Src after     0    0    0    0    0    0    0    0
  **
  ** Sum = coverage to the left of the first block
  *)

  FillChar(Map^, Count, 0);

  (*
  for i := 0 to Count * BlockSize - 1 do
  begin
    Sum := Sum + Src[i];
    Src[i] := 0;
    Dst[i] := Sum;
  end;
  *)

  // Sum four pixels first, then add the coverage to the left of them. Faster than
  // Sum := Sum + Src[i], where each pixel has to wait for the one before.
  i := 0;
  while (i < Count * BlockSize) do
  begin
    A := Src[i];
    B := A + Src[i + 1];
    C := B + Src[i + 2];
    D := C + Src[i + 3];
    Dst[i] := Sum + A;
    Dst[i + 1] := Sum + B;
    Dst[i + 2] := Sum + C;
    Sum := Sum + D;
    Dst[i + 3] := Sum;
    Inc(i, 4);
  end;

  FillChar(Src^, Count * BlockSize * SizeOf(Single), 0);
end;

{$if defined(VPR3_SSE2)}
procedure SumBlocks_SSE2(Src, Dst: PSingleArray; Map: PByte; Count: Integer; Sum: Single);
asm
{$if defined(TARGET_x64)}
  // RCX <- Src
  // RDX <- Dst
  // R8 <- Map
  // R9D <- Count
  // Stack <- Sum
        MOVSS     XMM3, Sum
        SHUFPS    XMM3, XMM3, 0
        XORPS     XMM5, XMM5
@Loop:
        MOVAPS    XMM0, [RCX]                   // [d c b a]
        MOVAPS    XMM1, XMM0
        PSLLDQ    XMM1, 4                       // [c b a 0]
        ADDPS     XMM0, XMM1                    // [d+c c+b b+a a]
        MOVAPS    XMM1, XMM0
        PSLLDQ    XMM1, 8                       // [b+a a 0 0]
        ADDPS     XMM0, XMM1
        ADDPS     XMM0, XMM3
        MOVAPS    [RDX], XMM0
        SHUFPS    XMM0, XMM0, $FF

        MOVAPS    XMM3, [RCX + 16]
        MOVAPS    XMM4, XMM3
        PSLLDQ    XMM4, 4
        ADDPS     XMM3, XMM4
        MOVAPS    XMM4, XMM3
        PSLLDQ    XMM4, 8
        ADDPS     XMM3, XMM4
        ADDPS     XMM3, XMM0
        MOVAPS    [RDX + 16], XMM3
        SHUFPS    XMM3, XMM3, $FF

        MOVAPS    [RCX], XMM5
        MOVAPS    [RCX + 16], XMM5
        MOV       BYTE PTR [R8], 0
        ADD       RCX, 32
        ADD       RDX, 32
        INC       R8
        DEC       R9D
        JNZ       @Loop
{$else}
  // EAX <- Src
  // EDX <- Dst
  // ECX <- Map
  // Stack <- Count, Sum
        PUSH      EBX
        MOV       EBX, Count
        MOVSS     XMM3, Sum
        SHUFPS    XMM3, XMM3, 0
        XORPS     XMM5, XMM5
@Loop:
        MOVAPS    XMM0, [EAX]                   // [d c b a]
        MOVAPS    XMM1, XMM0
        PSLLDQ    XMM1, 4                       // [c b a 0]
        ADDPS     XMM0, XMM1                    // [d+c c+b b+a a]
        MOVAPS    XMM1, XMM0
        PSLLDQ    XMM1, 8                       // [b+a a 0 0]
        ADDPS     XMM0, XMM1
        ADDPS     XMM0, XMM3
        MOVAPS    [EDX], XMM0
        SHUFPS    XMM0, XMM0, $FF

        MOVAPS    XMM3, [EAX + 16]
        MOVAPS    XMM4, XMM3
        PSLLDQ    XMM4, 4
        ADDPS     XMM3, XMM4
        MOVAPS    XMM4, XMM3
        PSLLDQ    XMM4, 8
        ADDPS     XMM3, XMM4
        ADDPS     XMM3, XMM0
        MOVAPS    [EDX + 16], XMM3
        SHUFPS    XMM3, XMM3, $FF

        MOVAPS    [EAX], XMM5
        MOVAPS    [EAX + 16], XMM5
        MOV       BYTE PTR [ECX], 0
        ADD       EAX, 32
        ADD       EDX, 32
        INC       ECX
        DEC       EBX
        JNZ       @Loop
        POP       EBX
{$ifend}
end;
{$ifend}


//------------------------------------------------------------------------------
//
//      FindVisible
//
//------------------------------------------------------------------------------
function FindVisible_Pas(Values: PSingleArray): Integer;
const
  // $3A800000 = MinCoverage (1/1024) as Single. Anything from there on sets bit 31.
  Bias = Cardinal($80000000 - $3A800000);
var
  Bits: PCardinal;
begin
  (*
  ** Left side of a shape:
  **
  **    Pixel       0    1    2    3    4    5    6    7
  **    Coverage    0    0    0    0    0    0.3  0.9  1
  **    Bit         0    0    0    0    0    1    1    1
  **
  ** Result = $E0, FirstBit[$E0] = 5, LastBit[$E0] = 7
  *)

  //  Result := 0;
  //  for i := 0 to BlockSize - 1 do
  //    if (Abs(Values[i]) >= MinCoverage) then
  //      Result := Result or (1 shl i);

  // Faster than loop:
  // Same as Abs(Values[i]) >= MinCoverage. Positive floats sort like integers.
  Bits := PCardinal(Values);
  Result := Integer(
    (((Bits[0] and $7FFFFFFF) + Bias) shr 31) or
    (((Bits[1] and $7FFFFFFF) + Bias) shr 31 shl 1) or
    (((Bits[2] and $7FFFFFFF) + Bias) shr 31 shl 2) or
    (((Bits[3] and $7FFFFFFF) + Bias) shr 31 shl 3) or
    (((Bits[4] and $7FFFFFFF) + Bias) shr 31 shl 4) or
    (((Bits[5] and $7FFFFFFF) + Bias) shr 31 shl 5) or
    (((Bits[6] and $7FFFFFFF) + Bias) shr 31 shl 6) or
    (((Bits[7] and $7FFFFFFF) + Bias) shr 31 shl 7));
end;


{$if defined(VPR3_SSE2)}
const
  // Not aligned
  MinCoverage4: array[0..3] of Single = (MinCoverage, MinCoverage, MinCoverage, MinCoverage);

function FindVisible_SSE2(Values: PSingleArray): Integer;
asm
{$if defined(TARGET_x64)}
  // RCX <- Values
        PCMPEQD   XMM2, XMM2
        PSRLD     XMM2, 1                       // $7FFFFFFF
        MOVUPS    XMM3, [MinCoverage4]
        MOVAPS    XMM0, [RCX]
        MOVAPS    XMM1, [RCX + 16]
        ANDPS     XMM0, XMM2
        ANDPS     XMM1, XMM2
        CMPNLTPS  XMM0, XMM3
        CMPNLTPS  XMM1, XMM3
        MOVMSKPS  EDX, XMM1
        MOVMSKPS  EAX, XMM0
        LEA       EDX, [EDX * 8]
        LEA       EAX, [EAX + EDX * 2]
{$else}
  // EAX <- Values
        PCMPEQD   XMM2, XMM2
        PSRLD     XMM2, 1                       // $7FFFFFFF
        MOVUPS    XMM3, [MinCoverage4]
        MOVAPS    XMM0, [EAX]
        MOVAPS    XMM1, [EAX + 16]
        ANDPS     XMM0, XMM2
        ANDPS     XMM1, XMM2
        CMPNLTPS  XMM0, XMM3
        CMPNLTPS  XMM1, XMM3
        MOVMSKPS  EDX, XMM1
        MOVMSKPS  EAX, XMM0
        LEA       EDX, [EDX * 8]
        LEA       EAX, [EAX + EDX * 2]
{$ifend}
end;
{$ifend}


//------------------------------------------------------------------------------
//
//      FindRuns
//
//------------------------------------------------------------------------------
function FindRuns_Pas(Map: PByte; Count: Integer; Runs: PInteger): PInteger;
var
  Last, Next: Integer;
begin
  Result := Runs;
  Next := 0;
  while (Next < Count) and (Map[Next] = 0) do
    Inc(Next);

  while (Next < Count) do
  begin
    Result[0] := Next;
    repeat
      Last := Next;
      while (Last < Count) and (Map[Last] <> 0) do
        Inc(Last);
      Next := Last;
      while (Next < Count) and (Map[Next] = 0) do
        Inc(Next);
    until (Next = Count) or (Next - Last >= MinGapBlocks);
    Result[1] := Last;
    Inc(Result, 2);
  end;
end;

{$if defined(VPR3_SSE2)}
// 32 blocks at a time, the first bit is the first block. Reads up to 32 bytes past the end
// of the map.
//
//   Map                                 1 0 1 1 0 0 0 0 0 1
//   Z = empty, or past the end          0 1 0 0 1 1 1 1 1 0
//   G = Z and the next three too        0 0 0 0 1 1 0 0 0 0
//   D = G or one of the three before    0 0 0 0 1 1 1 1 1 0     Only the long gaps are left
//   D xor (D shl 1)                     0 0 0 0 1 0 0 0 0 1     End of a run, start of a run
//
// It always starts inside a run, so nothing is needed from the blocks before. The last three
// bits don't have enough neighbours, so the next step is 29.
function FindRuns_SSE2(Map: PByte; Count: Integer; Runs: PInteger): PInteger;
asm
{$if MinGapBlocks <> 4}{$message error 'FindRuns_SSE2 needs MinGapBlocks = 4'}{$ifend}
{$if defined(TARGET_x64)}
  // RCX <- Map
  // EDX <- Count
  // R8 <- Runs
        MOV       R9, RCX
        XOR       R10D, R10D                    // Index
        PXOR      XMM2, XMM2
@Skip:
        CMP       R10D, EDX
        JGE       @Done
        MOVDQU    XMM0, [R9 + R10]
        PCMPEQB   XMM0, XMM2
        PMOVMSKB  EAX, XMM0
        ADD       R10D, 16
        XOR       EAX, $FFFF
        JZ        @Skip
        BSF       EAX, EAX
        LEA       R10D, [R10 + RAX - 16]
        CMP       R10D, EDX
        JGE       @Done
        MOV       [R8], R10D                     // Start of a run
        ADD       R8, 4
@Window:
        // 32 blocks. Inside a run, so the blocks before don't matter.
        MOVDQU    XMM0, [R9 + R10]
        MOVDQU    XMM1, [R9 + R10 + 16]
        PCMPEQB   XMM0, XMM2
        PCMPEQB   XMM1, XMM2
        PMOVMSKB  EAX, XMM0
        PMOVMSKB  ECX, XMM1
        SHL       ECX, 16
        OR        EAX, ECX
        MOV       ECX, EDX
        SUB       ECX, R10D
        CMP       ECX, 31
        JG        @Inside
        MOV       R11D, -1                      // Empty after the last block
        SHL       R11D, CL
        OR        EAX, R11D
@Inside:
        MOV       ECX, EAX                      // Z
        SHR       ECX, 1
        AND       EAX, ECX
        MOV       ECX, EAX
        SHR       ECX, 2
        AND       EAX, ECX                      // G, known for 0..28
        LEA       ECX, [RAX + RAX]
        OR        EAX, ECX
        LEA       ECX, [RAX * 4]
        OR        EAX, ECX                      // D
        MOV       R11D, EAX
        LEA       ECX, [RAX + RAX]
        XOR       EAX, ECX
        AND       EAX, $1FFFFFFF
        JZ        @Next
@Bits:
        BSF       ECX, EAX
        ADD       ECX, R10D
        MOV       [R8], ECX
        ADD       R8, 4
        LEA       ECX, [RAX - 1]
        AND       EAX, ECX
        JNZ       @Bits
@Next:
        ADD       R10D, 29
        TEST      R11D, $10000000              // Inside a gap?
        JZ        @Window
        JMP       @Skip
@Done:
        MOV       RAX, R8
{$else}
  // EAX <- Map
  // EDX <- Count
  // ECX <- Runs
        PUSH      EBX
        PUSH      ESI
        PUSH      EDI
        PUSH      EBP
        MOV       ESI, EAX
        MOV       EDI, ECX
        XOR       EBP, EBP                    // Index
        PXOR      XMM2, XMM2
@Skip:
        CMP       EBP, EDX
        JGE       @Done
        MOVDQU    XMM0, [ESI + EBP]
        PCMPEQB   XMM0, XMM2
        PMOVMSKB  EAX, XMM0
        ADD       EBP, 16
        XOR       EAX, $FFFF
        JZ        @Skip
        BSF       EAX, EAX
        LEA       EBP, [EBP + EAX - 16]
        CMP       EBP, EDX
        JGE       @Done
        MOV       [EDI], EBP                     // Start of a run
        ADD       EDI, 4
@Window:
        // 32 blocks. Inside a run, so the blocks before don't matter.
        MOVDQU    XMM0, [ESI + EBP]
        MOVDQU    XMM1, [ESI + EBP + 16]
        PCMPEQB   XMM0, XMM2
        PCMPEQB   XMM1, XMM2
        PMOVMSKB  EAX, XMM0
        PMOVMSKB  ECX, XMM1
        SHL       ECX, 16
        OR        EAX, ECX
        MOV       ECX, EDX
        SUB       ECX, EBP
        CMP       ECX, 31
        JG        @Inside
        MOV       EBX, -1                      // Empty after the last block
        SHL       EBX, CL
        OR        EAX, EBX
@Inside:
        MOV       ECX, EAX                      // Z
        SHR       ECX, 1
        AND       EAX, ECX
        MOV       ECX, EAX
        SHR       ECX, 2
        AND       EAX, ECX                      // G, known for 0..28
        LEA       ECX, [EAX + EAX]
        OR        EAX, ECX
        LEA       ECX, [EAX * 4]
        OR        EAX, ECX                      // D
        MOV       EBX, EAX
        LEA       ECX, [EAX + EAX]
        XOR       EAX, ECX
        AND       EAX, $1FFFFFFF
        JZ        @Next
@Bits:
        BSF       ECX, EAX
        ADD       ECX, EBP
        MOV       [EDI], ECX
        ADD       EDI, 4
        LEA       ECX, [EAX - 1]
        AND       EAX, ECX
        JNZ       @Bits
@Next:
        ADD       EBP, 29
        TEST      EBX, $10000000              // Inside a gap?
        JZ        @Window
        JMP       @Skip
@Done:
        MOV       EAX, EDI
        POP       EBP
        POP       EDI
        POP       ESI
        POP       EBX
{$ifend}
end;
{$ifend}


//------------------------------------------------------------------------------
//
//      SolidWinding
//
//------------------------------------------------------------------------------
function SolidWinding_Pas(Value: Single): Integer;
begin
  Result := RoundNearest(Value);
  if (not (Abs(Value - Result) < MaxSumError)) then // NaN isn't solid
    Result := NotSolid;
end;

{$if defined(VPR3_SSE2)}
function SolidWinding_SSE2(Value: Single): Integer;
asm
{$if defined(TARGET_x64)}
  // XMM0 <- Value
{$else}
        MOVSS     XMM0, Value
{$ifend}
        // Truncate(Value + 0.5) or Truncate(Value - 0.5)
        MOV       EAX, $80000000
        MOVD      XMM1, EAX
        MOV       EDX, $3F000000                // 0.5
        MOVD      XMM2, EDX
        ANDPS     XMM1, XMM0                    // Sign
        ORPS      XMM1, XMM2
        ADDSS     XMM1, XMM0
        CVTTSS2SI EAX, XMM1

        CVTSI2SS  XMM1, EAX
        SUBSS     XMM0, XMM1
        MOV       EDX, $7FFFFFFF
        MOVD      XMM1, EDX
        ANDPS     XMM0, XMM1                    // Abs(Value - Result)
        MOV       EDX, $3A83126F                // MaxSumError
        MOVD      XMM1, EDX
        UCOMISS   XMM1, XMM0
        JA        @Done                         // Not if NaN
        MOV       EAX, NotSolid
@Done:
end;
{$ifend}


//------------------------------------------------------------------------------
//
//      CopyNeeded
//
//------------------------------------------------------------------------------
// Drop a point if it and both its neighbours are on the same side of the bounds. Only the
// height matters there, and an edge between the neighbours has the same height.
(*
** A..D are to the left:
**
**     A *      |                    A *      |
**        \     |                      |      |
**       B *    |                      |      |
**        /     |  Bounds     ->       |      |  Bounds
**     C *      |                      |      |
**       |      |                      |      |
**     D *      |                    D *      |
**          \   |                         \   |
**             \|                            \|
**              | \                           | \
**              |   * E                       |   * E
**
** B and C are dropped. D stays because of D-E.
*)

// One bit per side of Bounds that the point is outside of (or on)
function GetSides(P: PFloatPoint; const Bounds: TFloatRect): Integer; {$IFDEF USEINLINING} inline; {$ENDIF}
begin
  Result := 0;
  if (P.X <= Bounds.Left) then
    Result := 1
  else
  if (P.X >= Bounds.Right) then
    Result := 2;
  if (P.Y <= Bounds.Top) then
    Result := Result or 4
  else
  if (P.Y >= Bounds.Bottom) then
    Result := Result or 8;
end;

function CopyNeeded_Pas(Src, Dst: PFloatPoint; Count: Integer; const Bounds: TFloatRect): PFloatPoint;
var
  i: Integer;
  Previous, Current, Next: Integer;
begin
  Dst^ := Src^;
  Inc(Src);
  Previous := GetSides(Dst, Bounds);    // Last point kept
  Current := GetSides(Src, Bounds);
  for i := 2 to Count do
  begin
    Next := GetSides(Src + 1, Bounds);
    if (Previous and Current and Next = 0) then
    begin
      Inc(Dst);
      Dst^ := Src^;
      Previous := Current;
    end;
    Current := Next;
    Inc(Src);
  end;
  Inc(Dst);
  Dst^ := Src^;
  Result := Dst;
end;

{$if defined(VPR3_SSE2)}
// Branchless, the points are hard to predict
function CopyNeeded_SSE2(Src, Dst: PFloatPoint; Count: Integer; const Bounds: TFloatRect): PFloatPoint;
asm
{$if defined(TARGET_x64)}
  // RCX <- Src
  // RDX <- Dst
  // R8D <- Count
  // R9 <- Bounds
        PCMPEQD   XMM3, XMM3
        PSLLD     XMM3, 31
        PSLLDQ    XMM3, 8                       // XMM3 <- Sign mask for the last two
        MOVUPS    XMM2, [R9]
        XORPS     XMM2, XMM3                    // XMM2 <- [-Bottom -Right Top Left]

        MOVQ      XMM0, [RCX]
        MOVQ      [RDX], XMM0
        MOVLHPS   XMM0, XMM0
        XORPS     XMM0, XMM3                    // XMM0 <- [-Y -X Y X]
        CMPLEPS   XMM0, XMM2
        MOVMSKPS  EAX, XMM0                     // EAX <- Previous
        ADD       RCX, 8
        MOVQ      XMM1, [RCX]
        MOVAPS    XMM0, XMM1
        MOVLHPS   XMM0, XMM0
        XORPS     XMM0, XMM3
        CMPLEPS   XMM0, XMM2
        MOVMSKPS  R9D, XMM0                     // R9D <- Current
        DEC       R8D
        JLE       @Last
@Loop:
        // XMM1 = Current point. Always written, but only kept if Dst moves
        MOVQ      [RDX + 8], XMM1
        MOVQ      XMM1, [RCX + 8]
        MOVAPS    XMM0, XMM1
        MOVLHPS   XMM0, XMM0
        XORPS     XMM0, XMM3
        CMPLEPS   XMM0, XMM2
        MOVMSKPS  R10D, XMM0                    // R10D <- Next
        MOV       R11D, EAX
        AND       R11D, R9D
        TEST      R11D, R10D
        LEA       R11, [RDX + 8]
        CMOVZ     RDX, R11
        CMOVZ     EAX, R9D
        MOV       R9D, R10D
        ADD       RCX, 8
        DEC       R8D
        JNZ       @Loop
@Last:
        MOVQ      [RDX + 8], XMM1
        LEA       RAX, [RDX + 8]
{$else}
  // EAX <- Src
  // EDX <- Dst
  // ECX <- Count
  // Bounds on the stack
        PUSH      EBX
        PUSH      ESI
        PUSH      EDI
        MOV       EBX, Bounds
        PCMPEQD   XMM3, XMM3
        PSLLD     XMM3, 31
        PSLLDQ    XMM3, 8                       // XMM3 <- Sign mask for the last two
        MOVUPS    XMM2, [EBX]
        XORPS     XMM2, XMM3                    // XMM2 <- [-Bottom -Right Top Left]
        MOV       ESI, EAX
        MOV       EDI, EDX
        PUSH      EBP

        MOVQ      XMM0, [ESI]
        MOVQ      [EDI], XMM0
        MOVLHPS   XMM0, XMM0
        XORPS     XMM0, XMM3                    // XMM0 <- [-Y -X Y X]
        CMPLEPS   XMM0, XMM2
        MOVMSKPS  EAX, XMM0                     // EAX <- Previous
        ADD       ESI, 8
        MOVQ      XMM1, [ESI]
        MOVAPS    XMM0, XMM1
        MOVLHPS   XMM0, XMM0
        XORPS     XMM0, XMM3
        CMPLEPS   XMM0, XMM2
        MOVMSKPS  EDX, XMM0                     // EDX <- Current
        DEC       ECX
        JLE       @Last
@Loop:
        // XMM1 = Current point. Always written, but only kept if Dst moves
        MOVQ      [EDI + 8], XMM1
        MOVQ      XMM1, [ESI + 8]
        MOVAPS    XMM0, XMM1
        MOVLHPS   XMM0, XMM0
        XORPS     XMM0, XMM3
        CMPLEPS   XMM0, XMM2
        MOVMSKPS  EBX, XMM0                     // EBX <- Next
        MOV       EBP, EAX
        AND       EBP, EDX
        TEST      EBP, EBX
        LEA       EBP, [EDI + 8]
        CMOVZ     EDI, EBP
        CMOVZ     EAX, EDX
        MOV       EDX, EBX
        ADD       ESI, 8
        DEC       ECX
        JNZ       @Loop
@Last:
        MOVQ      [EDI + 8], XMM1
        LEA       EAX, [EDI + 8]
        POP       EBP
        POP       EDI
        POP       ESI
        POP       EBX
{$ifend}
end;
{$ifend}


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

  // Don't hold on to too much memory
  if (FPointCapacity > MaxMemorySize div SizeOf(TFloatPoint)) then
  begin
    FreeMem(FPoints);
    FPoints := nil;
    FPointCapacity := 0;
    FRanges := nil;
  end;
end;

procedure TVPR3PolygonList.Remove(const Polygon: TVPR3Polygon);
begin
  FPointCount := Polygon.FirstPoint;
  FContourCount := Polygon.FirstContour;
  if (Polygon.FirstRange >= 0) then
    FRangeCount := Polygon.FirstRange;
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

function TVPR3PolygonList.Add(const Points: TArrayOfArrayOfFloatPoint; const ClipRect: TFloatRect;
  out Polygon: TVPR3Polygon; ScaleX: Single): Boolean;
var
  i, Count, PointCount: Integer;
  Bounds: TBounds;
  MinX, MinY, MaxX, MaxY: Single;
  First, Last: PFloatPoint;
begin
  Result := False;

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

    MinX := Min(MinX, Bounds.Rect.Left);
    MinY := Min(MinY, Bounds.Rect.Top);
    MaxX := Max(MaxX, Bounds.Rect.Right);
    MaxY := Max(MaxY, Bounds.Rect.Bottom);

    // Completely outside
    if (Bounds.Rect.Right <= ClipRect.Left) or (Bounds.Rect.Left >= ClipRect.Right) or
      (Bounds.Rect.Bottom <= ClipRect.Top) or (Bounds.Rect.Top >= ClipRect.Bottom) then
      continue;

    // Partly outside
    if (Bounds.Rect.Left < ClipRect.Left) or (Bounds.Rect.Right > ClipRect.Right) or
      (Bounds.Rect.Top < ClipRect.Top) or (Bounds.Rect.Bottom > ClipRect.Bottom) then
    begin
      Last := CopyNeeded(First, First, Count, ClipRect);
      Count := (PByte(Last) - PByte(First)) div SizeOf(TFloatPoint);
      if (Count <= 1) then
        continue;
    end;

    FContours[FContourCount + Polygon.ContourCount] := Count;
    Inc(Polygon.ContourCount);
    Inc(PointCount, Count + 1);
  end;
  Polygon.PointCount := PointCount;
  if (PointCount = 0) then
    Exit;

  // NaN or infinity in one of the points, can't render that
  if (not (Abs(Bounds.Sum[0]) <= MaxSingle)) or (not (Abs(Bounds.Sum[1]) <= MaxSingle)) or
    (not (Abs(Bounds.Sum[2]) <= MaxSingle)) or (not (Abs(Bounds.Sum[3]) <= MaxSingle)) then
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

  Polygon.FirstRange := -1;
  if (Polygon.Clipped) or ((Polygon.Height > VPR3BandHeight) and (Polygon.PointCount > 2 * RangeSize)) then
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

  FBufferMemory := AllocMem(SizeOf(TVPR3Buffer) + BufferPadding);
  FBuffer := AlignBuffer(FBufferMemory);
  for i := 0 to 3 do
  begin
    FBuffer.One[i] := 1;
    FBuffer.Half[i] := 0.5;
    FBuffer.Four[i] := 4;
    FBuffer.Ramp[i] := i;
    FBuffer.Tiny[i] := 1E-5;
    FBuffer.AbsMask[i] := $7FFFFFFF;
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
  Blocks := (Width + ExtraColumns + BlockSize - 1) shr BlockShift;
  FBuffer.Stride := Blocks * (BlockSize * SizeOf(Single));
  // Always a zero after the last block
  FBuffer.MapStride := (Blocks + 8) and (not 7);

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

procedure TVPR3Rasterizer.SetupBand(const Polygon: TVPR3Polygon; Row, RowCount: Integer);
var
  i: Integer;
begin
  Reserve(Polygon.Width, RowCount);

  FBuffer.Origin[0] := Polygon.Left;
  FBuffer.Origin[1] := Polygon.Top;
  FBuffer.IntFirstRow := Row;
  FBuffer.RowCount := RowCount;
  for i := 0 to 3 do
  begin
    FBuffer.FirstRow[i] := Row;
    FBuffer.LastRow[i] := Row + RowCount;
  end;
  FBuffer.Values := FValues - Row * FBuffer.Stride;
  FBuffer.Map := FMap - Row * FBuffer.MapStride;
end;

//------------------------------------------------------------------------------

// Edges in rows Top..Bottom-1. AddEdges ignores the others in the same range.
procedure TVPR3Rasterizer.AddContours(List: TVPR3PolygonList; const Polygon: TVPR3Polygon; Top, Bottom: Single);
var
  i, Edge, First, Last: Integer;
  Points: PFloatPointArray;
  Range: PVPR3Range;
begin
  Points := @List.FPoints[Polygon.FirstPoint];
  Edge := 0;
  for i := Polygon.FirstContour to Polygon.FirstContour + Polygon.ContourCount - 1 do
  begin
    Last := Edge + List.FContours[i];
    if (Polygon.FirstRange < 0) then
      AddEdges(FBuffer, @Points[Edge], Last - Edge)
    else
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
    Edge := Last + 1;
  end;
end;

//------------------------------------------------------------------------------

// Fillers and LCD. Only the visible pixels, other pixels matter for some fillers
// (TClearPolygonFiller).
procedure RenderVisible(const Span: TVPR3Span; const RenderSpan: TRenderSpanProc; Data: Pointer);
var
  FirstMask, LastMask, First, Last: Integer; // First and Last: Pixels, start of the block
  Values: PSingleArray;
  Visible: TValueSpan;
begin
  Values := PSingleArray(Span.Values);
  First := 0;
  Last := (Span.Count - 1) and (not (BlockSize - 1));

  FirstMask := FindVisible(@Values[First]);
  while (FirstMask = 0) do
  begin
    Inc(First, BlockSize);
    if (First > Last) then
      Exit;
    FirstMask := FindVisible(@Values[First]);
  end;
  LastMask := FindVisible(@Values[Last]);
  while (LastMask = 0) do
  begin
    Dec(Last, BlockSize);
    LastMask := FindVisible(@Values[Last]);
  end;

  Inc(First, FirstBit[FirstMask]);
  Last := Min(Last + LastBit[LastMask], Span.Count - 1);

  Visible.LowX := Span.X + First;
  Visible.HighX := Span.X + Last;
  Visible.Values := @Values[First];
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
          Dst^ := Sum;
          Inc(Dst, BlockSize);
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

procedure TVPR3Rasterizer.RenderRows(List: TVPR3PolygonList; const Polygon: TVPR3Polygon; FirstY, LastY: Integer;
  const RenderSpan: TRenderSpanProc; Data: Pointer; const RenderSpans: TVPR3SpansProc);
var
  RowCount: Integer;
  Completed: Boolean;
begin
  // Called from RenderSpan? The buffers are in use
  if (FActive) then
    raise Exception.Create('TVPR3Rasterizer: Recursive call');

  if (FirstY < Polygon.Top) then
    FirstY := Polygon.Top;
  if (LastY >= Polygon.Top + Polygon.Height) then
    LastY := Polygon.Top + Polygon.Height - 1;
  RowCount := LastY - FirstY + 1;
  if (RowCount <= 0) then
    Exit;

  Completed := False;
  FActive := True;
  try
    SetupBand(Polygon, FirstY - Polygon.Top, RowCount);

    AddContours(List, Polygon, FirstY - Polygon.Top, LastY + 1 - Polygon.Top);
    RenderBand(Polygon, RowCount, RenderSpan, Data, RenderSpans);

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
  Y, Bottom: Integer;
begin
  Y := Polygon.Top;
  Bottom := Polygon.Top + Polygon.Height;
  while (Y < Bottom) do
  begin
    RenderRows(List, Polygon, Y, Y + VPR3BandHeight - 1, RenderSpan, Data, RenderSpans);
    Inc(Y, VPR3BandHeight);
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
  Registry.RegisterBinding(@@FindVisible, 'FindVisible');
  Registry.RegisterBinding(@@FindRuns, 'FindRuns');
  Registry.RegisterBinding(@@SolidWinding, 'SolidWinding');
  Registry.RegisterBinding(@@CopyNeeded, 'CopyNeeded');

  Registry[@@CopyContour].Add(  @CopyContour_Pas,       [isPascal]).Name := 'CopyContour_Pas';
  Registry[@@AddEdges].Add(     @AddEdges_Pas,          [isPascal]).Name := 'AddEdges_Pas';
  Registry[@@CalcRanges].Add(   @CalcRanges_Pas,        [isPascal]).Name := 'CalcRanges_Pas';
  Registry[@@SumBlocks].Add(    @SumBlocks_Pas,         [isPascal]).Name := 'SumBlocks_Pas';
  Registry[@@FindVisible].Add(  @FindVisible_Pas,       [isPascal]).Name := 'FindVisible_Pas';
  Registry[@@FindRuns].Add(     @FindRuns_Pas,          [isPascal]).Name := 'FindRuns_Pas';
  Registry[@@SolidWinding].Add( @SolidWinding_Pas,      [isPascal]).Name := 'SolidWinding_Pas';
  Registry[@@CopyNeeded].Add(   @CopyNeeded_Pas,        [isPascal]).Name := 'CopyNeeded_Pas';

{$if defined(VPR3_SSE2)}
  Registry[@@CopyContour].Add(  @CopyContour_SSE2,      [isSSE2]).Name := 'CopyContour_SSE2';
  Registry[@@AddEdges].Add(     @AddEdges_SSE2,         [isSSE2]).Name := 'AddEdges_SSE2';
  Registry[@@CalcRanges].Add(   @CalcRanges_SSE2,       [isSSE2]).Name := 'CalcRanges_SSE2';
  Registry[@@SumBlocks].Add(    @SumBlocks_SSE2,        [isSSE2]).Name := 'SumBlocks_SSE2';
  Registry[@@FindVisible].Add(  @FindVisible_SSE2,      [isSSE2]).Name := 'FindVisible_SSE2';
  Registry[@@FindRuns].Add(     @FindRuns_SSE2,         [isSSE2]).Name := 'FindRuns_SSE2';
  Registry[@@SolidWinding].Add( @SolidWinding_SSE2,     [isSSE2]).Name := 'SolidWinding_SSE2';
  Registry[@@CopyNeeded].Add(   @CopyNeeded_SSE2,       [isSSE2]).Name := 'CopyNeeded_SSE2';
{$ifend}

  Registry.RebindAll;
end;

//------------------------------------------------------------------------------

initialization
  SetupBits;
  RegisterBindings;

end.
