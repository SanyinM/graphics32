unit GR32.VPR3.Types;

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

//------------------------------------------------------------------------------
//
//      Shared by GR32_VPR3, GR32.VPR3.Pascal and GR32.VPR3.SSE2. Internal.
//
//------------------------------------------------------------------------------

uses
  GR32;

const
  MaxPieces = 64;                       // List of AddEdges_SSE2
  DirectEdges = 4;                      // No list up to this number of edges
  MaxThinColumns = 72;                  // See FindThinRows, a multiple of four
  MaxThinRows = 128;                    // Per call of ThinRows, a multiple of four

  // Pixels per block in the map
  BlockShift = 3;
  BlockSize = 1 shl BlockShift;

  // Shorter gaps become a part of the span
  MinGapBlocks = 4;
  // Rounding error allowed in a gap
  MaxSumError = 1E-3;
  // Result of SolidWinding
  NotSolid = Low(Integer);

  // Edges per TVPR3Range. The SSE2 code needs an even number.
  RangeShift = 4;
  RangeSize = 1 shl RangeShift;

type
  // RangeSize edges that follow each other
  PVPR3Range = ^TVPR3Range;
  TVPR3Range = record
    // Relative to the polygon. The bits of a Single, since positive ones sort like
    // integers. Faster on x86.
    Top, Bottom: Integer;
    Clipped: Integer;                   // <> 0: Partly outside the bounds
    Padding: Integer;
  end;

  // For ThinRows, the same value in all four rows
  TVPR3ThinEdge = record
    Y0, K, X0: array[0..3] of Single;   // X = (Row - Y0) * K + X0
    AbsK, Flat, ErrorK, FlatHeight: array[0..3] of Single; // 0 for steep edges, Flat = 0.5
    SteepMask: array[0..3] of Cardinal;
    HalfSlope: array[0..3] of Single;
    // Of the present rows: Right end, width, area to the left of the right end, and half of the
    // difference between the width and K
    Right, Width, Height, Shift: array[0..3] of Single;
  end;

  TVPR3ThinLine = record
    EdgeL, EdgeR: TVPR3ThinEdge;
    Error: array[0..3] of Single;       // Limit for the rounding errors, without the ones of X
    Columns: Integer;                   // Pixels per row * 16
    Padding: array[0..2] of Integer;
  end;

  // Rows with two edges that go through the whole row. Aligned to 16 bytes.
  PVPR3Thin = ^TVPR3Thin;
  TVPR3Thin = record
    Line: TVPR3ThinLine;
    Rows, Limit: array[0..3] of Single; // The present four rows
    Scale: array[0..3] of Single;
    Columns: array[0..MaxThinColumns - 1, 0..3] of Single;
    // Results: First pixel, and <> 0 if the values of the row are not certain
    Start, Uncertain: array[0..MaxThinRows - 1] of Integer;
    // Constants
    One, Half, Four: array[0..3] of Single;
    AbsMask: array[0..3] of Cardinal;
    Stride: NativeInt;                  // Bytes per row
    Index: NativeInt;
    Count: Integer;
  end;

  PVPR3Buffer = ^TVPR3Buffer;
  TVPR3Buffer = record
    // Used by the SSE2 code, keep the vectors aligned to 16 bytes
    Origin: array[0..3] of Single;      // Left, Top, Left, Top
    X0, Y0, Y1, Sign, K, Slope, HalfSlope, InvK, MinX, MaxX, D, Xl, Xr: array[0..3] of Single;
    Flat, Index, LastPixel, Column: array[0..3] of Integer;
    FirstRow, LastRow: array[0..3] of Single; // FirstRow <= Y < LastRow
    BlocksPerRow: array[0..3] of Single; // MapStride, exact up to 2^24 blocks per band
    One, Half, Four, Ramp, Tiny, MinDY, Huge, Margin: array[0..3] of Single;
    IntOne, Two, SlotRamp, UnusedSlots: array[0..3] of Integer;
    AbsMask: array[0..3] of Cardinal;
    MiddleMask: array[0..7] of Cardinal; // Four times all bits, four times zero
    // Four edges
    PixelValues: array[0..7] of Single;
    PixelPositions, PieceCounts, OtherCounts: array[0..3] of Integer;
    EdgeRows, Top, Bottom: array[0..3] of Single;
    // Pieces with more than one pixel
    PieceRows: array[0..MaxPieces + 23] of Single;
    PieceEdges, PieceSlots: array[0..MaxPieces + 23] of Integer;
    // Results of all pieces, in the original order
    Values4: array[0..(MaxPieces + 24) * 4 - 1] of Single;
    Positions, LastPixels: array[0..MaxPieces + 23] of Integer;
    Slopes: array[0..MaxPieces + 23] of Single;
    Lane, Long, MaxCount, SaveP, SaveCount: Integer;
    BandValues: PByte;
    BandMap: PByte;
    Values: PByte;                      // Row 0 of the polygon, can be outside the buffer
    Map: PByte;
    Stride: NativeInt;                  // Bytes per row
    MapStride: NativeInt;
    IntFirstRow: Integer;
    RowCount: Integer;
  end;

  TBounds = record
    Scale: array[0..3] of Single;       // X, Y, X, Y
    Sum: array[0..3] of Single;         // To detect NaN and infinity
    Rect: TFloatRect;                   // Bounds of the last contour
  end;

function Truncate(Value: Single): Integer; {$IFDEF USEINLINING} inline; {$ENDIF}
function RoundDown(Value: Single): Integer;
function RoundUp(Value: Single): Integer;
function RoundNearest(Value: Single): Integer; {$IFDEF USEINLINING} inline; {$ENDIF}

implementation

uses
  GR32_LowLevel;

{$RANGECHECKS OFF}
{$OVERFLOWCHECKS OFF}
{$POINTERMATH ON}
{$if (not defined(FPC)) and defined(TARGET_x64)}
  {$EXCESSPRECISION OFF}
{$ifend}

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

end.
