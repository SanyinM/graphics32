unit GR32.VPR3.Pascal;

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
//      Pascal versions of the functions in GR32_VPR3, see there. Internal.
//
//------------------------------------------------------------------------------

uses
  GR32,
  GR32.VPR3.Types;

procedure CopyContour_Pas(Src, Dst: PFloatPoint; Count: Integer; var Bounds: TBounds);
procedure AddEdges_Pas(Buffer: PVPR3Buffer; P: PFloatPoint; Count: Integer);
procedure CalcRanges_Pas(P: PFloatPoint; Range: PVPR3Range; Count: Integer; const Bounds: TFloatRect;
  Origin: Single);
procedure SumBlocks_Pas(Src, Dst: PSingleArray; Map: PByte; Count: Integer; Sum: Single);
function FindRuns_Pas(Map: PByte; Count: Integer; Runs: PInteger): PInteger;
function SolidWinding_Pas(Value: Single): Integer;
function CopyNeeded_Pas(Src, Dst: PFloatPoint; Count: Integer; const Bounds: TFloatRect): PFloatPoint;

implementation

uses
  Math,
  GR32_LowLevel;

{$RANGECHECKS OFF}
{$OVERFLOWCHECKS OFF}
{$POINTERMATH ON}
{$if (not defined(FPC)) and defined(TARGET_x64)}
  {$EXCESSPRECISION OFF}
{$ifend}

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


//------------------------------------------------------------------------------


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

end.
