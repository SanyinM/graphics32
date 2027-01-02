unit GR32.VPR3.SSE2;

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

// The x64 code needs the Windows calling convention
{$if (not defined(PUREPASCAL)) and (not defined(OMIT_SSE2)) and (defined(MSWINDOWS))}
  {$define VPR3_SSE2}
{$ifend}

//------------------------------------------------------------------------------
//
//      SSE2 versions of the functions in GR32_VPR3, see there. Internal.
//
//------------------------------------------------------------------------------

{$if defined(VPR3_SSE2)}

uses
  GR32,
  GR32.VPR3.Types;

procedure CopyContour_SSE2(Src, Dst: PFloatPoint; Count: Integer; var Bounds: TBounds);
procedure AddEdges_SSE2(Buffer: PVPR3Buffer; P: PFloatPoint; Count: Integer);
procedure CalcRanges_SSE2(P: PFloatPoint; Range: PVPR3Range; Count: Integer; const Bounds: TFloatRect;
  Origin: Single);
procedure SumBlocks_SSE2(Src, Dst: PSingleArray; Map: PByte; Count: Integer; Sum: Single);
function FindRuns_SSE2(Map: PByte; Count: Integer; Runs: PInteger): PInteger;
function SolidWinding_SSE2(Value: Single): Integer;
function CopyNeeded_SSE2(Src, Dst: PFloatPoint; Count: Integer; const Bounds: TFloatRect): PFloatPoint;
procedure ThinRows_SSE2(Thin: PVPR3Thin; Dst: PSingle);

{$ifend}

implementation

{$if defined(VPR3_SSE2)}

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
procedure CopyContour_SSE2(Src, Dst: PFloatPoint; Count: Integer; var Bounds: TBounds); {$if defined(TARGET_x86) and defined(FPC)}assembler;{$ifend} {$if defined(TARGET_x64) and defined(FPC)}assembler; nostackframe;{$ifend}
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


//------------------------------------------------------------------------------
//
//      AddEdges
//
//------------------------------------------------------------------------------
// Four neighbouring edges at once. The kinds of edges change all the time, especially in
// text, and the CPU can't predict jumps that depend on them. So the edges are cut into
// pieces, one per row, and only the counters depend on the kind of edge:
//
//   1. Calculate the values as if all edges were inside a single pixel (@Group).
//   2. Put the pieces of the other edges into a list (@Lane). Always four pieces, the next
//      edge overwrites what is too much.
//   3. Calculate the list, four pieces at once from any edges (@Pieces).
//   4. Add all values in the original order (@Write), otherwise the rounding would change.
//
// Edges with more than four rows are done alone (@Long), also if there are only a few
// edges. Steep ones write four rows at a time directly (@Steep, @Column), flat ones with
// Abs(DX) > DY use steps 3 and 4.
//
// Most pieces touch max two pixels and change max three values:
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
// Pieces with more pixels (@Wide) get the same values as in AddEdge_Pas.
procedure AddEdges_SSE2(Buffer: PVPR3Buffer; P: PFloatPoint; Count: Integer); {$if defined(TARGET_x86) and defined(FPC)}assembler;{$ifend}
{$if defined(TARGET_x64) and defined(FPC)}begin{$ifend}
asm
{$if defined(TARGET_x64)}
  // RCX <- Buffer
  // RDX <- P
  // R8D <- Count
{$if not defined(FPC)}
  .PUSHNV RBX
  .PUSHNV RSI
  .PUSHNV RDI
  .PUSHNV R12
  .PUSHNV R13
  .SAVENV XMM6
  .SAVENV XMM7
{$ifend}

        MOV       RBX, RDX
        XOR       R9D, R9D                      // R9 <- Number of pieces * 4
        XOR       R10D, R10D                    // R10 <- Offset of the edge
        XOR       R11D, R11D                    // R11 <- Pieces with more than one pixel * 4
        TEST      R8D, R8D
        JLE       @Done
        // With only a few edges a list isn't worth it
        XOR       EDX, EDX
        MOV       R13D, 16                      // R13 <- Max rows * 4 in the list
        CMP       R8D, DirectEdges
        CMOVLE    R13D, EDX
        CMP       R8D, 4
        JL        @Few

@Group:
        // Step 1: Four edges at once, as if they were inside a single pixel, like most edges
        // of small text
        XOR       EDX, EDX                      // First edge
        LEA       RAX, [RBX + R10]
        CMP       R8D, 4
        JL        @Tail
@Load:
        // Five points are four edges, the end of an edge is the start of the next one
        MOVUPS    XMM0, [RAX]
        MOVUPS    XMM1, [RAX + 16]
        MOVUPS    XMM2, [RAX + 8]
        MOVUPS    XMM3, [RAX + 24]
@Loaded:
        // Relative to the polygon. XMM0, XMM4, XMM2, XMM5 <- X0, Y0, X1, Y1 of the four edges
        SUBPS     XMM0, [RCX].TVPR3Buffer.Origin
        SUBPS     XMM1, [RCX].TVPR3Buffer.Origin
        SUBPS     XMM2, [RCX].TVPR3Buffer.Origin
        SUBPS     XMM3, [RCX].TVPR3Buffer.Origin
        MOVAPS    XMM4, XMM0
        MOVAPS    XMM5, XMM2
        SHUFPS    XMM0, XMM1, 136               // X0
        SHUFPS    XMM4, XMM1, 221               // Y0
        SHUFPS    XMM2, XMM3, 136               // X1
        SHUFPS    XMM5, XMM3, 221               // Y1

        // Parts inside the band
        MOVAPS    XMM6, XMM4
        MOVAPS    XMM7, XMM4
        MINPS     XMM6, XMM5
        MAXPS     XMM7, XMM5
        MAXPS     XMM6, [RCX].TVPR3Buffer.FirstRow // Top
        MINPS     XMM7, [RCX].TVPR3Buffer.LastRow // Bottom
        MOVAPS    [RCX].TVPR3Buffer.Top, XMM6
        MOVAPS    [RCX].TVPR3Buffer.Bottom, XMM7
        CMPLTPS   XMM6, XMM7
        MOVMSKPS  EAX, XMM6
        TEST      EAX, EAX
        JZ        @SkipGroup                    // All horizontal or in another band

        // Values of a single pixel: D - M and M
        CVTTPS2DQ XMM1, XMM0                    // Column
        CVTTPS2DQ XMM3, XMM2
        PCMPEQD   XMM3, XMM1
        CVTTPS2DQ XMM6, XMM4                    // Row
        CVTTPS2DQ XMM7, XMM5
        PCMPEQD   XMM7, XMM6
        PAND      XMM3, XMM7                    // XMM3 <- inside a single pixel
        CVTDQ2PS  XMM7, XMM1
        SUBPS     XMM0, XMM7
        SUBPS     XMM2, XMM7
        ADDPS     XMM0, XMM2
        MULPS     XMM0, [RCX].TVPR3Buffer.Half // Average position
        MOVAPS    XMM2, XMM5
        SUBPS     XMM2, XMM4                    // D
        MULPS     XMM0, XMM2                    // M
        SUBPS     XMM2, XMM0                    // D - M
        MOVAPS    XMM7, XMM2
        UNPCKLPS  XMM7, XMM0
        UNPCKHPS  XMM2, XMM0
        MOVAPS    [RCX + TVPR3Buffer.PixelValues + 0], XMM7
        MOVAPS    [RCX + TVPR3Buffer.PixelValues + 16], XMM2

        // Position of the values * 4 + 1 = one pixel
        CVTDQ2PS  XMM6, XMM6
        SUBPS     XMM6, [RCX].TVPR3Buffer.FirstRow
        MULPS     XMM6, [RCX].TVPR3Buffer.BlocksPerRow
        CVTPS2DQ  XMM6, XMM6
        PSLLD     XMM6, BlockShift
        PADDD     XMM6, XMM1
        PSLLD     XMM6, 2
        POR       XMM6, [RCX].TVPR3Buffer.IntOne
        MOVDQA    [RCX].TVPR3Buffer.PixelPositions, XMM6

        // Rows of the edges inside the band
        MOVAPS    XMM4, [RCX].TVPR3Buffer.Top
        MOVAPS    XMM5, [RCX].TVPR3Buffer.Bottom
        CVTTPS2DQ XMM1, XMM5
        CVTDQ2PS  XMM2, XMM1
        CMPLTPS   XMM2, XMM5
        PSUBD     XMM1, XMM2                    // Bottom, rounded up
        CVTTPS2DQ XMM2, XMM4
        PSUBD     XMM1, XMM2
        CMPLTPS   XMM4, XMM5
        PAND      XMM1, XMM4                    // 0 = horizontal or in another band
        PSLLD     XMM1, 2
        CVTDQ2PS  XMM2, XMM2
        MOVAPS    [RCX].TVPR3Buffer.EdgeRows, XMM2
        MOVDQA    [RCX].TVPR3Buffer.PieceCounts, XMM1 // * 4
        PANDN     XMM3, XMM1
        MOVDQA    [RCX].TVPR3Buffer.OtherCounts, XMM3 // * 4, without those inside a single pixel

@Lane:
        // Step 2: Put the pieces of one edge into the list. Always store the values and four
        // pieces, the next edge overwrites what is too much. No other jumps, so it doesn't
        // matter how the edges are mixed.
        MOV       EAX, DWORD PTR [RCX + RDX + TVPR3Buffer.OtherCounts]
        CMP       EAX, R13D
        JG        @Long
        MOVQ      XMM0, [RCX + RDX * 2 + TVPR3Buffer.PixelValues]
        MOVAPS    [RCX + R9 * 4 + TVPR3Buffer.Values4], XMM0
        MOVSS     XMM1, DWORD PTR [RCX + RDX + TVPR3Buffer.PixelPositions]
        MOVSS     DWORD PTR [RCX + R9 + TVPR3Buffer.Positions], XMM1
        MOVSS     XMM1, DWORD PTR [RCX + RDX + TVPR3Buffer.EdgeRows]
        SHUFPS    XMM1, XMM1, 0
        ADDPS     XMM1, [RCX].TVPR3Buffer.Ramp
        MOVUPS    [RCX + R11 + TVPR3Buffer.PieceRows], XMM1
        MOVD      XMM2, R10D
        PSHUFD    XMM2, XMM2, 0
        MOVDQU    [RCX + R11 + TVPR3Buffer.PieceEdges], XMM2
        MOVD      XMM3, R9D
        PSHUFD    XMM3, XMM3, 0
        PADDD     XMM3, [RCX].TVPR3Buffer.SlotRamp
        MOVDQU    [RCX + R11 + TVPR3Buffer.PieceSlots], XMM3
        ADD       R11D, EAX
        ADD       R9D, DWORD PTR [RCX + RDX + TVPR3Buffer.PieceCounts]
@NextLane:
        // Next edge. Calculate the list when it's full or there are no more edges.
        ADD       R10D, 8
        ADD       EDX, 4
        DEC       R8D
        JZ        @Calculate
        CMP       EDX, 16
        JB        @Lane
        CMP       R9D, MaxPieces * 4
        JB        @Group

@Calculate:
        // Calculate all pieces in the list and add them to the band
        MOV       [RCX].TVPR3Buffer.Lane, EDX
        TEST      R9D, R9D
        JZ        @Next
        MOV       [RCX].TVPR3Buffer.Long, 0
        TEST      R11D, R11D
        JZ        @Write
        // Fill the last group, the results are not used
        MOVSS     XMM0, DWORD PTR [RCX + R11 + TVPR3Buffer.PieceRows - 4]
        MOVSS     XMM1, DWORD PTR [RCX + R11 + TVPR3Buffer.PieceEdges - 4]
        SHUFPS    XMM0, XMM0, 0
        SHUFPS    XMM1, XMM1, 0
        MOVUPS    [RCX + R11 + TVPR3Buffer.PieceRows], XMM0
        MOVUPS    [RCX + R11 + TVPR3Buffer.PieceEdges], XMM1
        MOVAPS    XMM2, [RCX].TVPR3Buffer.UnusedSlots
        MOVUPS    [RCX + R11 + TVPR3Buffer.PieceSlots], XMM2
        XOR       R12D, R12D
        JMP       @Pieces

@Long:
        // More than four rows or only a few edges, this edge alone. First the edges before it.
        TEST      R9D, R9D
        JNZ       @Calculate
        MOV       [RCX].TVPR3Buffer.Lane, EDX
        MOVUPS    XMM4, [RBX + R10]
        SUBPS     XMM4, [RCX].TVPR3Buffer.Origin // XMM4 <- [Y1 X1 Y0 X0]
        MOVSS     XMM7, DWORD PTR [RCX + RDX + TVPR3Buffer.EdgeRows]
        SHUFPS    XMM7, XMM7, 0
        ADDPS     XMM7, [RCX].TVPR3Buffer.Ramp // XMM7 <- Rows
        PSHUFD    XMM5, XMM4, 78                // XMM5 <- [Y0 X0 Y1 X1]
        MOVAPS    XMM6, XMM5
        SUBPS     XMM6, XMM4                    // XMM6 <- [. . DY DX]
        MOVAPS    XMM0, XMM6
        ANDPS     XMM0, [RCX].TVPR3Buffer.AbsMask
        MOVAPS    XMM1, XMM0
        SHUFPS    XMM1, XMM1, $55
        UCOMISS   XMM0, XMM1
        JA        @LongFlat                     // Abs(DX) > DY

        // Does it stay inside one column of pixels? Leave some room for rounding errors, but
        // not if it's vertical.
        MOVAPS    XMM2, XMM4
        MOVAPS    XMM3, XMM4
        MINSS     XMM2, XMM5
        MAXSS     XMM3, XMM5
        CMPNEQSS  XMM5, XMM4
        ANDPS     XMM5, [RCX].TVPR3Buffer.Margin
        SUBSS     XMM2, XMM5
        ADDSS     XMM3, XMM5
        CVTTSS2SI R11D, XMM2
        CVTTSS2SI EDX, XMM3
        SUB       R11D, EDX                     // 0 = one column, EDX

        // K = DX / DY. Sort by Y, no change for K.
        MOVAPS    XMM2, XMM6
        SHUFPS    XMM2, XMM2, $55
        MOVAPS    XMM3, XMM2
        PSRAD     XMM3, 31                      // XMM3 <- Y1 < Y0
        DIVSS     XMM6, XMM2
        SHUFPS    XMM6, XMM6, 0
        MOVAPS    [RCX].TVPR3Buffer.K, XMM6
        PSHUFD    XMM5, XMM4, 78
        MOVAPS    XMM2, XMM5
        MAXPS     XMM2, XMM4
        SHUFPS    XMM2, XMM2, $55
        MINPS     XMM2, [RCX].TVPR3Buffer.LastRow
        MOVAPS    [RCX].TVPR3Buffer.Y1, XMM2
        XORPS     XMM5, XMM4
        ANDPS     XMM5, XMM3
        XORPS     XMM4, XMM5
        MOVAPS    XMM5, XMM4
        SHUFPS    XMM4, XMM4, 0
        SHUFPS    XMM5, XMM5, $55
        MOVAPS    [RCX].TVPR3Buffer.X0, XMM4
        MOVAPS    [RCX].TVPR3Buffer.Y0, XMM5
        PSLLD     XMM3, 31
        ORPS      XMM3, [RCX].TVPR3Buffer.One
        MOVAPS    [RCX].TVPR3Buffer.Sign, XMM3
        CVTTSS2SI EAX, XMM7
        MOVSXD    RAX, EAX
        MOV       R12, [RCX].TVPR3Buffer.Stride
        MOV       RSI, RAX
        IMUL      RSI, R12
        ADD       RSI, [RCX].TVPR3Buffer.Values
        MOV       RDI, RAX
        IMUL      RDI, [RCX].TVPR3Buffer.MapStride
        ADD       RDI, [RCX].TVPR3Buffer.Map
        TEST      R11D, R11D
        JZ        @Column
        // DY / Abs(DX)
        MAXSS     XMM0, DWORD PTR [RCX].TVPR3Buffer.Tiny
        DIVSS     XMM1, XMM0
        SHUFPS    XMM1, XMM1, 0
        MULPS     XMM1, [RCX].TVPR3Buffer.Half
        MULPS     XMM1, XMM3
        MOVAPS    [RCX].TVPR3Buffer.InvK, XMM1

@Steep:
        // Steep edge, max two pixels per row. Four rows at once, added directly to the band.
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
        MOVD      R11D, XMM6                    // One byte per row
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

        // Add the rows and mark the blocks. The bytes of the mask are 0 below the edge.
        MOV       EAX, DWORD PTR [RCX + TVPR3Buffer.Column + 0]
        MOVUPS    XMM2, [RSI + RAX * 4]
        ADDPS     XMM2, XMM0
        MOVUPS    [RSI + RAX * 4], XMM2
        LEA       EDX, [EAX + 2]
        SHR       EAX, BlockShift
        SHR       EDX, BlockShift
        OR        BYTE PTR [RDI + RAX], R11B
        OR        BYTE PTR [RDI + RDX], R11B
        SHR       R11D, 8
        ADD       RSI, R12
        ADD       RDI, [RCX].TVPR3Buffer.MapStride

        MOV       EAX, DWORD PTR [RCX + TVPR3Buffer.Column + 4]
        MOVUPS    XMM2, [RSI + RAX * 4]
        ADDPS     XMM2, XMM5
        MOVUPS    [RSI + RAX * 4], XMM2
        LEA       EDX, [EAX + 2]
        SHR       EAX, BlockShift
        SHR       EDX, BlockShift
        OR        BYTE PTR [RDI + RAX], R11B
        OR        BYTE PTR [RDI + RDX], R11B
        SHR       R11D, 8
        JZ        @LongDone                     // The edge ends here
        ADD       RSI, R12
        ADD       RDI, [RCX].TVPR3Buffer.MapStride

        MOV       EAX, DWORD PTR [RCX + TVPR3Buffer.Column + 8]
        MOVUPS    XMM2, [RSI + RAX * 4]
        ADDPS     XMM2, XMM3
        MOVUPS    [RSI + RAX * 4], XMM2
        LEA       EDX, [EAX + 2]
        SHR       EAX, BlockShift
        SHR       EDX, BlockShift
        OR        BYTE PTR [RDI + RAX], R11B
        OR        BYTE PTR [RDI + RDX], R11B
        SHR       R11D, 8
        ADD       RSI, R12
        ADD       RDI, [RCX].TVPR3Buffer.MapStride

        MOV       EAX, DWORD PTR [RCX + TVPR3Buffer.Column + 12]
        MOVUPS    XMM2, [RSI + RAX * 4]
        ADDPS     XMM2, XMM1
        MOVUPS    [RSI + RAX * 4], XMM2
        LEA       EDX, [EAX + 2]
        SHR       EAX, BlockShift
        SHR       EDX, BlockShift
        OR        BYTE PTR [RDI + RAX], R11B
        OR        BYTE PTR [RDI + RDX], R11B
        SHR       R11D, 8
        ADD       RSI, R12
        ADD       RDI, [RCX].TVPR3Buffer.MapStride

        ADDPS     XMM7, [RCX].TVPR3Buffer.Four
        UCOMISS   XMM7, DWORD PTR [RCX].TVPR3Buffer.Y1
        JB        @Steep
        JMP       @LongDone

@Column:
        // Steep edge inside one column of pixels, there's no second pixel.
        // EDX = Column, XMM6 = Column
        CVTSI2SS  XMM6, EDX
        SHUFPS    XMM6, XMM6, 0
        LEA       RSI, [RSI + RDX * 4]
        MOV       EAX, [RCX].TVPR3Buffer.Lane
        MOV       R11D, DWORD PTR [RCX + RAX + TVPR3Buffer.PieceCounts]
        LEA       EAX, [EDX + 2]
        SHR       EAX, BlockShift
        SHR       EDX, BlockShift
@MarkColumn:
        // Mark the blocks of all rows
        MOV       BYTE PTR [RDI + RDX], 1
        MOV       BYTE PTR [RDI + RAX], 1
        ADD       RDI, [RCX].TVPR3Buffer.MapStride
        SUB       R11D, 4
        JNZ       @MarkColumn
        MOV       RAX, [RCX].TVPR3Buffer.Stride
@ColumnLoop:
        // Four rows at once, two values per row
        MOVAPS    XMM0, XMM7
        MOVAPS    XMM1, XMM7
        ADDPS     XMM1, [RCX].TVPR3Buffer.One
        MAXPS     XMM0, [RCX].TVPR3Buffer.Y0
        MINPS     XMM0, [RCX].TVPR3Buffer.Y1   // Ya
        MINPS     XMM1, [RCX].TVPR3Buffer.Y1   // Yb
        MOVAPS    XMM2, XMM1
        SUBPS     XMM2, XMM0
        MULPS     XMM2, [RCX].TVPR3Buffer.Sign // D, 0 below the edge
        SUBPS     XMM0, [RCX].TVPR3Buffer.Y0
        SUBPS     XMM1, [RCX].TVPR3Buffer.Y0
        MULPS     XMM0, [RCX].TVPR3Buffer.K
        MULPS     XMM1, [RCX].TVPR3Buffer.K
        ADDPS     XMM0, [RCX].TVPR3Buffer.X0   // Xa
        ADDPS     XMM1, [RCX].TVPR3Buffer.X0   // Xb
        ADDPS     XMM0, XMM1
        MULPS     XMM0, [RCX].TVPR3Buffer.Half
        SUBPS     XMM0, XMM6                    // Average position
        MULPS     XMM0, XMM2                    // M
        SUBPS     XMM2, XMM0                    // D - M
        MOVAPS    XMM1, XMM2
        UNPCKLPS  XMM1, XMM0                    // Row 0 and 1
        UNPCKHPS  XMM2, XMM0                    // Row 2 and 3
        MOVQ      XMM0, [RSI]
        MOVHPS    XMM0, [RSI + RAX]
        ADDPS     XMM0, XMM1
        MOVLPS    [RSI], XMM0
        MOVHPS    [RSI + RAX], XMM0
        LEA       RSI, [RSI + RAX * 2]
        MOVQ      XMM0, [RSI]
        MOVHPS    XMM0, [RSI + RAX]
        ADDPS     XMM0, XMM2
        MOVLPS    [RSI], XMM0
        MOVHPS    [RSI + RAX], XMM0
        LEA       RSI, [RSI + RAX * 2]
        ADDPS     XMM7, [RCX].TVPR3Buffer.Four
        UCOMISS   XMM7, DWORD PTR [RCX].TVPR3Buffer.Y1
        JB        @ColumnLoop

@LongDone:
        // The list is empty, continue with the next edge
        XOR       R9D, R9D
        XOR       R11D, R11D
        MOV       EDX, [RCX].TVPR3Buffer.Lane
        JMP       @NextLane

@LongFlat:
        // Flat edge, each row is a piece. Four rows at a time, the next ones in @NextRows.
        MOV       [RCX].TVPR3Buffer.Long, EAX
        MOV       R9D, 16
        CMP       R9D, EAX
        CMOVG     R9D, EAX
        XOR       R12D, R12D
        MOVAPS    [RCX + TVPR3Buffer.PieceRows], XMM7
        MOVAPS    XMM1, [RCX].TVPR3Buffer.SlotRamp
        MOVAPS    [RCX + TVPR3Buffer.PieceSlots], XMM1
        MOVAPS    XMM0, XMM4
        MOVAPS    XMM2, XMM4
        MOVAPS    XMM5, XMM4
        SHUFPS    XMM0, XMM0, 0
        SHUFPS    XMM2, XMM2, $55
        SHUFPS    XMM5, XMM5, $FF
        SHUFPS    XMM4, XMM4, $AA
        JMP       @Sort

@Pieces:
        // Step 3: Get the edges of the next four pieces
        MOV       EAX, DWORD PTR [RCX + R12 + TVPR3Buffer.PieceEdges]
        MOVUPS    XMM0, [RBX + RAX]
        MOV       EAX, DWORD PTR [RCX + R12 + TVPR3Buffer.PieceEdges + 4]
        MOVUPS    XMM1, [RBX + RAX]
        MOV       EAX, DWORD PTR [RCX + R12 + TVPR3Buffer.PieceEdges + 8]
        MOVUPS    XMM2, [RBX + RAX]
        MOV       EAX, DWORD PTR [RCX + R12 + TVPR3Buffer.PieceEdges + 12]
        MOVUPS    XMM3, [RBX + RAX]
        SUBPS     XMM0, [RCX].TVPR3Buffer.Origin
        SUBPS     XMM1, [RCX].TVPR3Buffer.Origin
        SUBPS     XMM2, [RCX].TVPR3Buffer.Origin
        SUBPS     XMM3, [RCX].TVPR3Buffer.Origin
        MOVAPS    XMM4, XMM0
        UNPCKLPS  XMM0, XMM1
        UNPCKHPS  XMM4, XMM1
        MOVAPS    XMM5, XMM2
        UNPCKLPS  XMM2, XMM3
        UNPCKHPS  XMM5, XMM3
        MOVAPS    XMM1, XMM0
        MOVLHPS   XMM0, XMM2                    // X0
        MOVHLPS   XMM2, XMM1                    // Y0
        MOVAPS    XMM3, XMM4
        MOVLHPS   XMM4, XMM5                    // X1
        MOVHLPS   XMM5, XMM3                    // Y1

@Sort:
        // Prepare the edges of the four pieces. Sort by Y.
        MOVAPS    XMM3, XMM5
        CMPLTPS   XMM3, XMM2
        MOVAPS    XMM1, XMM2
        MINPS     XMM2, XMM5
        MAXPS     XMM5, XMM1
        MOVAPS    XMM1, XMM0
        XORPS     XMM1, XMM4
        ANDPS     XMM1, XMM3
        XORPS     XMM0, XMM1
        XORPS     XMM4, XMM1
        MOVAPS    [RCX].TVPR3Buffer.X0, XMM0
        MOVAPS    [RCX].TVPR3Buffer.Y0, XMM2
        MOVAPS    [RCX].TVPR3Buffer.Y1, XMM5
        PSLLD     XMM3, 31
        ORPS      XMM3, [RCX].TVPR3Buffer.One
        MOVAPS    [RCX].TVPR3Buffer.Sign, XMM3

        // K = DX / DY
        MOVAPS    XMM6, XMM5
        SUBPS     XMM6, XMM2                    // DY
        MOVAPS    XMM7, XMM4
        SUBPS     XMM7, XMM0
        MOVAPS    XMM2, XMM7
        ANDPS     XMM2, [RCX].TVPR3Buffer.AbsMask // Abs(DX)
        MOVAPS    XMM5, XMM6
        MAXPS     XMM5, [RCX].TVPR3Buffer.MinDY
        DIVPS     XMM7, XMM5
        MOVAPS    [RCX].TVPR3Buffer.K, XMM7

        // Almost horizontal edges can have large rounding errors, keep them between X0
        // and X1. No limits if Abs(DX) <= DY.
        MOVAPS    XMM5, XMM6
        CMPLTPS   XMM5, XMM2
        MOVAPS    [RCX].TVPR3Buffer.Flat, XMM5
        ANDNPS    XMM5, [RCX].TVPR3Buffer.Huge
        MOVAPS    XMM7, XMM0
        MINPS     XMM7, XMM4
        SUBPS     XMM7, XMM5
        MOVAPS    [RCX].TVPR3Buffer.MinX, XMM7
        MAXPS     XMM4, XMM0
        ADDPS     XMM4, XMM5
        MOVAPS    [RCX].TVPR3Buffer.MaxX, XMM4

        // Slope = Sign * DY / Abs(DX)
        MAXPS     XMM2, [RCX].TVPR3Buffer.Tiny
        DIVPS     XMM6, XMM2
        MULPS     XMM6, XMM3
        MOVAPS    [RCX].TVPR3Buffer.Slope, XMM6
        MULPS     XMM6, [RCX].TVPR3Buffer.Half
        MOVAPS    [RCX].TVPR3Buffer.HalfSlope, XMM6
        MOVAPS    XMM7, [RCX + R12 + TVPR3Buffer.PieceRows]

@Rows:
        // Calculate one row of each piece. XMM7 = Rows
        MOVAPS    XMM0, XMM7
        MOVAPS    XMM1, XMM7
        ADDPS     XMM1, [RCX].TVPR3Buffer.One
        MAXPS     XMM0, [RCX].TVPR3Buffer.Y0   // Ya
        MINPS     XMM1, [RCX].TVPR3Buffer.Y1   // Yb
        MOVAPS    XMM2, XMM1
        SUBPS     XMM2, XMM0
        MULPS     XMM2, [RCX].TVPR3Buffer.Sign
        MOVAPS    [RCX].TVPR3Buffer.D, XMM2    // D
        SUBPS     XMM0, [RCX].TVPR3Buffer.Y0
        SUBPS     XMM1, [RCX].TVPR3Buffer.Y0
        MULPS     XMM0, [RCX].TVPR3Buffer.K
        MULPS     XMM1, [RCX].TVPR3Buffer.K
        ADDPS     XMM0, [RCX].TVPR3Buffer.X0
        ADDPS     XMM1, [RCX].TVPR3Buffer.X0
        MINPS     XMM0, [RCX].TVPR3Buffer.MaxX
        MINPS     XMM1, [RCX].TVPR3Buffer.MaxX
        MAXPS     XMM0, [RCX].TVPR3Buffer.MinX // Xa
        MAXPS     XMM1, [RCX].TVPR3Buffer.MinX // Xb
        MOVAPS    XMM3, XMM0
        MINPS     XMM0, XMM1
        MAXPS     XMM1, XMM3
        MOVAPS    [RCX].TVPR3Buffer.Xl, XMM0
        MOVAPS    [RCX].TVPR3Buffer.Xr, XMM1
        CVTTPS2DQ XMM3, XMM0                    // Column

        // Position of the values * 4 + 2 = two pixels
        SUBPS     XMM7, [RCX].TVPR3Buffer.FirstRow
        MULPS     XMM7, [RCX].TVPR3Buffer.BlocksPerRow
        CVTPS2DQ  XMM7, XMM7
        PSLLD     XMM7, BlockShift
        PADDD     XMM7, XMM3
        PSLLD     XMM7, 2
        POR       XMM7, [RCX].TVPR3Buffer.Two
        CVTDQ2PS  XMM3, XMM3

        // Average position. If Abs(DX) > DY subtract the column first, more accurate.
        MOVAPS    XMM5, XMM3
        ANDPS     XMM5, [RCX].TVPR3Buffer.Flat
        SUBPS     XMM0, XMM5
        MOVAPS    XMM6, XMM1
        SUBPS     XMM6, XMM5
        ADDPS     XMM0, XMM6
        MULPS     XMM0, [RCX].TVPR3Buffer.Half
        SUBPS     XMM5, XMM3
        ADDPS     XMM0, XMM5
        MULPS     XMM0, XMM2                    // M
        SUBPS     XMM1, XMM3
        SUBPS     XMM1, [RCX].TVPR3Buffer.One
        XORPS     XMM4, XMM4
        MAXPS     XMM1, XMM4                    // Width inside the second pixel
        MOVAPS    XMM5, [RCX].TVPR3Buffer.One
        CMPLEPS   XMM5, XMM1
        ANDPS     XMM5, [RCX].TVPR3Buffer.Flat
        MOVMSKPS  EAX, XMM5
        MULPS     XMM1, XMM1
        MULPS     XMM1, [RCX].TVPR3Buffer.HalfSlope // Q
        SUBPS     XMM2, XMM0
        ADDPS     XMM2, XMM1                    // D - M + Q
        SUBPS     XMM0, XMM1
        SUBPS     XMM0, XMM1                    // M - 2 * Q
        TEST      EAX, EAX
        JNZ       @Wide

@Transpose:
        // Four values per piece. PieceSlots is the place in the original order.
        MOVDQA    [RCX].TVPR3Buffer.Index, XMM7
        MOVAPS    XMM3, XMM2
        UNPCKLPS  XMM3, XMM0
        UNPCKHPS  XMM2, XMM0
        MOVAPS    XMM5, XMM1
        UNPCKLPS  XMM5, XMM4
        UNPCKHPS  XMM1, XMM4
        MOVAPS    XMM0, XMM3
        MOVLHPS   XMM0, XMM5                    // Piece 0
        MOVHLPS   XMM5, XMM3                    // Piece 1
        MOVAPS    XMM3, XMM2
        MOVLHPS   XMM3, XMM1                    // Piece 2
        MOVHLPS   XMM1, XMM2                    // Piece 3
        MOV       EAX, DWORD PTR [RCX + R12 + TVPR3Buffer.PieceSlots + 0]
        MOV       EDX, DWORD PTR [RCX + TVPR3Buffer.Index + 0]
        MOVAPS    [RCX + RAX * 4 + TVPR3Buffer.Values4], XMM0
        MOV       DWORD PTR [RCX + RAX + TVPR3Buffer.Positions], EDX
        MOV       EAX, DWORD PTR [RCX + R12 + TVPR3Buffer.PieceSlots + 4]
        MOV       EDX, DWORD PTR [RCX + TVPR3Buffer.Index + 4]
        MOVAPS    [RCX + RAX * 4 + TVPR3Buffer.Values4], XMM5
        MOV       DWORD PTR [RCX + RAX + TVPR3Buffer.Positions], EDX
        MOV       EAX, DWORD PTR [RCX + R12 + TVPR3Buffer.PieceSlots + 8]
        MOV       EDX, DWORD PTR [RCX + TVPR3Buffer.Index + 8]
        MOVAPS    [RCX + RAX * 4 + TVPR3Buffer.Values4], XMM3
        MOV       DWORD PTR [RCX + RAX + TVPR3Buffer.Positions], EDX
        MOV       EAX, DWORD PTR [RCX + R12 + TVPR3Buffer.PieceSlots + 12]
        MOV       EDX, DWORD PTR [RCX + TVPR3Buffer.Index + 12]
        MOVAPS    [RCX + RAX * 4 + TVPR3Buffer.Values4], XMM1
        MOV       DWORD PTR [RCX + RAX + TVPR3Buffer.Positions], EDX
        ADD       R12D, 16
        CMP       R12D, R11D
        JB        @Pieces

@Write:
        // Step 4: Add the values in the original order, the rounding depends on it
        MOV       RSI, [RCX].TVPR3Buffer.BandValues
        MOV       RDI, [RCX].TVPR3Buffer.BandMap
        XOR       R12D, R12D
@WritePiece:
        // Max three pixels. Position and 3 = offset of the last value, for the map.
        MOV       EAX, DWORD PTR [RCX + R12 + TVPR3Buffer.Positions]
        TEST      EAX, EAX
        JS        @WriteWide
        MOV       EDX, EAX
        AND       EDX, 3
        SHR       EAX, 2
        ADD       EDX, EAX
        SHR       EDX, BlockShift
        MOV       BYTE PTR [RDI + RDX], 1
        MOVUPS    XMM0, [RSI + RAX * 4]
        ADDPS     XMM0, [RCX + R12 * 4 + TVPR3Buffer.Values4]
        MOVUPS    [RSI + RAX * 4], XMM0
        SHR       EAX, BlockShift
        MOV       BYTE PTR [RDI + RAX], 1
@NextPiece:
        ADD       R12D, 4
        CMP       R12D, R9D
        JB        @WritePiece

        // More rows of a flat edge?
        MOV       EAX, [RCX].TVPR3Buffer.Long
        SUB       EAX, 16
        JG        @NextRows
        MOV       EDX, [RCX].TVPR3Buffer.Lane
        XOR       R9D, R9D
        XOR       R11D, R11D
        CMP       [RCX].TVPR3Buffer.Long, 0
        JNE       @NextLane
@Next:
        // Continue with the next edge of this group or with the next group
        TEST      R8D, R8D
        JZ        @Done
        CMP       EDX, 16
        JB        @Lane
        JMP       @Group

@NextRows:
        // Next four rows of a flat edge
        MOV       [RCX].TVPR3Buffer.Long, EAX
        CMP       R9D, EAX
        CMOVG     R9D, EAX
        XOR       R11D, R11D
        XOR       R12D, R12D
        MOVAPS    XMM7, [RCX + TVPR3Buffer.PieceRows]
        ADDPS     XMM7, [RCX].TVPR3Buffer.Four
        MOVAPS    [RCX + TVPR3Buffer.PieceRows], XMM7
        JMP       @Rows

@SkipGroup:
        // Nothing to add for these four edges
        ADD       R10D, 32
        SUB       R8D, 4
        JG        @Group
        XOR       R8D, R8D
        MOV       EDX, 16
        JMP       @Calculate

@Tail:
        // Less than four edges left. Take some of those before them again, but skip them.
        MOV       EDX, 4
        SUB       EDX, R8D
        SHL       EDX, 3
        SUB       RAX, RDX
        SHR       EDX, 1
        JMP       @Load

@Few:
        // Less than four edges at all, don't read behind the last point
        XOR       EDX, EDX
        LEA       RAX, [RBX + R10]
        XORPS     XMM1, XMM1
        XORPS     XMM3, XMM3
        MOVUPS    XMM0, [RAX]
        MOVQ      XMM2, [RAX + 8]
        CMP       R8D, 2
        JB        @Loaded
        MOVQ      XMM1, [RAX + 16]
        MOVHPS    XMM2, [RAX + 16]
        JE        @Loaded
        MOVHPS    XMM1, [RAX + 24]
        MOVQ      XMM3, [RAX + 24]
        JMP       @Loaded

@Wide:
        // More than two pixels. XMM5 = Mask of these pieces, the others keep their values.
        // The first pixel is a triangle.
        ADDPS     XMM3, [RCX].TVPR3Buffer.One
        SUBPS     XMM3, [RCX].TVPR3Buffer.Xl   // F
        MOVDQA    [RCX].TVPR3Buffer.Index, XMM7
        MOVAPS    XMM7, XMM3
        MULPS     XMM7, XMM7
        MULPS     XMM7, [RCX].TVPR3Buffer.HalfSlope
        ADDPS     XMM3, [RCX].TVPR3Buffer.Half
        MULPS     XMM3, [RCX].TVPR3Buffer.Slope
        SUBPS     XMM3, XMM7                    // Second pixel
        XORPS     XMM7, XMM2
        ANDPS     XMM7, XMM5
        XORPS     XMM2, XMM7
        XORPS     XMM3, XMM0
        ANDPS     XMM3, XMM5
        XORPS     XMM0, XMM3

        // Three pixels are written like the others
        CVTTPS2DQ XMM3, [RCX].TVPR3Buffer.Xr   // Last pixel
        CVTTPS2DQ XMM4, [RCX].TVPR3Buffer.Xl
        MOVDQA    XMM6, XMM3
        PSUBD     XMM6, XMM4                    // Pixels - 1
        MOVDQA    XMM7, [RCX].TVPR3Buffer.Index
        PSUBD     XMM7, XMM5
        MOVDQA    XMM4, XMM6
        PCMPGTD   XMM4, [RCX].TVPR3Buffer.Two
        PAND      XMM4, XMM5
        MOVMSKPS  EAX, XMM4
        PSLLD     XMM4, 31
        POR       XMM7, XMM4                    // Sign bit = @WriteWide
        MOVDQA    [RCX].TVPR3Buffer.LastPixel, XMM6

        // Last pixel, all but a triangle
        CVTDQ2PS  XMM3, XMM3
        MOVAPS    XMM4, [RCX].TVPR3Buffer.Xr
        SUBPS     XMM4, XMM3
        MULPS     XMM4, XMM4
        MULPS     XMM4, [RCX].TVPR3Buffer.HalfSlope
        SUBPS     XMM3, [RCX].TVPR3Buffer.Half
        SUBPS     XMM3, [RCX].TVPR3Buffer.Xl
        MULPS     XMM3, [RCX].TVPR3Buffer.Slope
        MOVAPS    XMM6, [RCX].TVPR3Buffer.D
        SUBPS     XMM6, XMM4
        SUBPS     XMM6, XMM3
        XORPS     XMM6, XMM1
        ANDPS     XMM6, XMM5
        XORPS     XMM1, XMM6
        ANDPS     XMM4, XMM5
        TEST      EAX, EAX
        JZ        @Transpose
        XOR       EDX, EDX
@StoreWide:
        // More than three pixels: @WriteWide also needs the last pixel and the slope
        LEA       EAX, [R12D + EDX]
        MOV       EAX, DWORD PTR [RCX + RAX + TVPR3Buffer.PieceSlots]
        MOVSS     XMM3, DWORD PTR [RCX + RDX + TVPR3Buffer.LastPixel]
        MOVSS     DWORD PTR [RCX + RAX + TVPR3Buffer.LastPixels], XMM3
        MOVSS     XMM3, DWORD PTR [RCX + RDX + TVPR3Buffer.Slope]
        MOVSS     DWORD PTR [RCX + RAX + TVPR3Buffer.Slopes], XMM3
        ADD       EDX, 4
        CMP       EDX, 16
        JB        @StoreWide
        JMP       @Transpose

@WriteWide:
        // More than three pixels. Two values at the start, two at the end, and Slope for all
        // pixels between them.
        AND       EAX, $7FFFFFFF
        SHR       EAX, 2
        MOV       EDX, DWORD PTR [RCX + R12 + TVPR3Buffer.LastPixels]
        ADD       EDX, EAX                      // Last pixel
        MOVQ      XMM0, [RCX + R12 * 4 + TVPR3Buffer.Values4]
        MOVQ      XMM1, [RSI + RAX * 4]
        ADDPS     XMM0, XMM1
        MOVQ      [RSI + RAX * 4], XMM0
        MOVQ      XMM0, [RCX + R12 * 4 + TVPR3Buffer.Values4 + 8]
        MOVQ      XMM1, [RSI + RDX * 4]
        ADDPS     XMM0, XMM1
        MOVQ      [RSI + RDX * 4], XMM0
        MOVSS     XMM2, DWORD PTR [RCX + R12 + TVPR3Buffer.Slopes]
        SHUFPS    XMM2, XMM2, 0
        ADD       EAX, 6
        CMP       EAX, EDX
        JGE       @MiddleLast
@Middle:
        // Four pixels at a time
        MOVUPS    XMM0, [RSI + RAX * 4 - 16]
        ADDPS     XMM0, XMM2
        MOVUPS    [RSI + RAX * 4 - 16], XMM0
        ADD       EAX, 4
        CMP       EAX, EDX
        JL        @Middle
@MiddleLast:
        // One to four pixels, zero is added to the others
        SUB       EAX, EDX
        MOVUPS    XMM1, [RCX + RAX * 4 + TVPR3Buffer.MiddleMask]
        ADD       EAX, EDX
        ANDPS     XMM1, XMM2
        MOVUPS    XMM0, [RSI + RAX * 4 - 16]
        ADDPS     XMM0, XMM1
        MOVUPS    [RSI + RAX * 4 - 16], XMM0
        INC       EDX
        SHR       EDX, BlockShift
        MOV       EAX, DWORD PTR [RCX + R12 + TVPR3Buffer.Positions]
        AND       EAX, $7FFFFFFF
        SHR       EAX, 2 + BlockShift
@Mark:
        // Mark all blocks from the first to the last pixel
        MOV       BYTE PTR [RDI + RAX], 1
        INC       EAX
        CMP       EAX, EDX
        JLE       @Mark
        JMP       @NextPiece
@Done:

{$else}
  // EAX <- Buffer
  // EDX <- P
  // ECX <- Count
        PUSH      EBX
        PUSH      ESI
        PUSH      EDI
        PUSH      EBP
        MOV       EBX, EAX
        MOV       EBP, EDX                      // EBP <- Edge
        XOR       ESI, ESI                      // ESI <- Number of pieces * 4
        XOR       EDI, EDI                      // EDI <- Pieces with more than one pixel * 4
        TEST      ECX, ECX
        JLE       @Done
        // With only a few edges a list isn't worth it
        XOR       EDX, EDX
        MOV       EAX, 16
        CMP       ECX, DirectEdges
        CMOVLE    EAX, EDX
        MOV       [EBX].TVPR3Buffer.MaxCount, EAX
        CMP       ECX, 4
        JL        @Few

@Group:
        // Step 1: Four edges at once, as if they were inside a single pixel, like most edges
        // of small text
        XOR       EDX, EDX                      // First edge
        MOV       EAX, EBP
        CMP       ECX, 4
        JL        @Tail
@Load:
        // Five points are four edges, the end of an edge is the start of the next one
        MOVUPS    XMM0, [EAX]
        MOVUPS    XMM1, [EAX + 16]
        MOVUPS    XMM2, [EAX + 8]
        MOVUPS    XMM3, [EAX + 24]
@Loaded:
        // Relative to the polygon. XMM0, XMM4, XMM2, XMM5 <- X0, Y0, X1, Y1 of the four edges
        SUBPS     XMM0, [EBX].TVPR3Buffer.Origin
        SUBPS     XMM1, [EBX].TVPR3Buffer.Origin
        SUBPS     XMM2, [EBX].TVPR3Buffer.Origin
        SUBPS     XMM3, [EBX].TVPR3Buffer.Origin
        MOVAPS    XMM4, XMM0
        MOVAPS    XMM5, XMM2
        SHUFPS    XMM0, XMM1, 136               // X0
        SHUFPS    XMM4, XMM1, 221               // Y0
        SHUFPS    XMM2, XMM3, 136               // X1
        SHUFPS    XMM5, XMM3, 221               // Y1

        // Parts inside the band
        MOVAPS    XMM6, XMM4
        MOVAPS    XMM7, XMM4
        MINPS     XMM6, XMM5
        MAXPS     XMM7, XMM5
        MAXPS     XMM6, [EBX].TVPR3Buffer.FirstRow // Top
        MINPS     XMM7, [EBX].TVPR3Buffer.LastRow // Bottom
        MOVAPS    [EBX].TVPR3Buffer.Top, XMM6
        MOVAPS    [EBX].TVPR3Buffer.Bottom, XMM7
        CMPLTPS   XMM6, XMM7
        MOVMSKPS  EAX, XMM6
        TEST      EAX, EAX
        JZ        @SkipGroup                    // All horizontal or in another band

        // Values of a single pixel: D - M and M
        CVTTPS2DQ XMM1, XMM0                    // Column
        CVTTPS2DQ XMM3, XMM2
        PCMPEQD   XMM3, XMM1
        CVTTPS2DQ XMM6, XMM4                    // Row
        CVTTPS2DQ XMM7, XMM5
        PCMPEQD   XMM7, XMM6
        PAND      XMM3, XMM7                    // XMM3 <- inside a single pixel
        CVTDQ2PS  XMM7, XMM1
        SUBPS     XMM0, XMM7
        SUBPS     XMM2, XMM7
        ADDPS     XMM0, XMM2
        MULPS     XMM0, [EBX].TVPR3Buffer.Half // Average position
        MOVAPS    XMM2, XMM5
        SUBPS     XMM2, XMM4                    // D
        MULPS     XMM0, XMM2                    // M
        SUBPS     XMM2, XMM0                    // D - M
        MOVAPS    XMM7, XMM2
        UNPCKLPS  XMM7, XMM0
        UNPCKHPS  XMM2, XMM0
        MOVAPS    [EBX + TVPR3Buffer.PixelValues + 0], XMM7
        MOVAPS    [EBX + TVPR3Buffer.PixelValues + 16], XMM2

        // Position of the values * 4 + 1 = one pixel
        CVTDQ2PS  XMM6, XMM6
        SUBPS     XMM6, [EBX].TVPR3Buffer.FirstRow
        MULPS     XMM6, [EBX].TVPR3Buffer.BlocksPerRow
        CVTPS2DQ  XMM6, XMM6
        PSLLD     XMM6, BlockShift
        PADDD     XMM6, XMM1
        PSLLD     XMM6, 2
        POR       XMM6, [EBX].TVPR3Buffer.IntOne
        MOVDQA    [EBX].TVPR3Buffer.PixelPositions, XMM6

        // Rows of the edges inside the band
        MOVAPS    XMM4, [EBX].TVPR3Buffer.Top
        MOVAPS    XMM5, [EBX].TVPR3Buffer.Bottom
        CVTTPS2DQ XMM1, XMM5
        CVTDQ2PS  XMM2, XMM1
        CMPLTPS   XMM2, XMM5
        PSUBD     XMM1, XMM2                    // Bottom, rounded up
        CVTTPS2DQ XMM2, XMM4
        PSUBD     XMM1, XMM2
        CMPLTPS   XMM4, XMM5
        PAND      XMM1, XMM4                    // 0 = horizontal or in another band
        PSLLD     XMM1, 2
        CVTDQ2PS  XMM2, XMM2
        MOVAPS    [EBX].TVPR3Buffer.EdgeRows, XMM2
        MOVDQA    [EBX].TVPR3Buffer.PieceCounts, XMM1 // * 4
        PANDN     XMM3, XMM1
        MOVDQA    [EBX].TVPR3Buffer.OtherCounts, XMM3 // * 4, without those inside a single pixel

@Lane:
        // Step 2: Put the pieces of one edge into the list. Always store the values and four
        // pieces, the next edge overwrites what is too much. No other jumps, so it doesn't
        // matter how the edges are mixed.
        MOV       EAX, DWORD PTR [EBX + EDX + TVPR3Buffer.OtherCounts]
        CMP       EAX, [EBX].TVPR3Buffer.MaxCount
        JG        @Long
        MOVQ      XMM0, [EBX + EDX * 2 + TVPR3Buffer.PixelValues]
        MOVAPS    [EBX + ESI * 4 + TVPR3Buffer.Values4], XMM0
        MOVSS     XMM1, DWORD PTR [EBX + EDX + TVPR3Buffer.PixelPositions]
        MOVSS     DWORD PTR [EBX + ESI + TVPR3Buffer.Positions], XMM1
        MOVSS     XMM1, DWORD PTR [EBX + EDX + TVPR3Buffer.EdgeRows]
        SHUFPS    XMM1, XMM1, 0
        ADDPS     XMM1, [EBX].TVPR3Buffer.Ramp
        MOVUPS    [EBX + EDI + TVPR3Buffer.PieceRows], XMM1
        MOVD      XMM2, EBP
        PSHUFD    XMM2, XMM2, 0
        MOVDQU    [EBX + EDI + TVPR3Buffer.PieceEdges], XMM2
        MOVD      XMM3, ESI
        PSHUFD    XMM3, XMM3, 0
        PADDD     XMM3, [EBX].TVPR3Buffer.SlotRamp
        MOVDQU    [EBX + EDI + TVPR3Buffer.PieceSlots], XMM3
        ADD       EDI, EAX
        ADD       ESI, DWORD PTR [EBX + EDX + TVPR3Buffer.PieceCounts]
@NextLane:
        // Next edge. Calculate the list when it's full or there are no more edges.
        ADD       EBP, 8
        ADD       EDX, 4
        DEC       ECX
        JZ        @Calculate
        CMP       EDX, 16
        JB        @Lane
        CMP       ESI, MaxPieces * 4
        JB        @Group

@Calculate:
        // Calculate all pieces in the list and add them to the band
        MOV       [EBX].TVPR3Buffer.Lane, EDX
        TEST      ESI, ESI
        JZ        @Next
        MOV       [EBX].TVPR3Buffer.SaveP, EBP
        MOV       [EBX].TVPR3Buffer.SaveCount, ECX
        MOV       [EBX].TVPR3Buffer.Long, 0
        TEST      EDI, EDI
        JZ        @Write
        // Fill the last group, the results are not used
        MOVSS     XMM0, DWORD PTR [EBX + EDI + TVPR3Buffer.PieceRows - 4]
        MOVSS     XMM1, DWORD PTR [EBX + EDI + TVPR3Buffer.PieceEdges - 4]
        SHUFPS    XMM0, XMM0, 0
        SHUFPS    XMM1, XMM1, 0
        MOVUPS    [EBX + EDI + TVPR3Buffer.PieceRows], XMM0
        MOVUPS    [EBX + EDI + TVPR3Buffer.PieceEdges], XMM1
        MOVAPS    XMM2, [EBX].TVPR3Buffer.UnusedSlots
        MOVUPS    [EBX + EDI + TVPR3Buffer.PieceSlots], XMM2
        XOR       EBP, EBP
        JMP       @Pieces

@Long:
        // More than four rows or only a few edges, this edge alone. First the edges before it.
        TEST      ESI, ESI
        JNZ       @Calculate
        MOV       [EBX].TVPR3Buffer.Lane, EDX
        MOVUPS    XMM4, [EBP]
        SUBPS     XMM4, [EBX].TVPR3Buffer.Origin // XMM4 <- [Y1 X1 Y0 X0]
        MOVSS     XMM7, DWORD PTR [EBX + EDX + TVPR3Buffer.EdgeRows]
        SHUFPS    XMM7, XMM7, 0
        ADDPS     XMM7, [EBX].TVPR3Buffer.Ramp // XMM7 <- Rows
        PSHUFD    XMM5, XMM4, 78                // XMM5 <- [Y0 X0 Y1 X1]
        MOVAPS    XMM6, XMM5
        SUBPS     XMM6, XMM4                    // XMM6 <- [. . DY DX]
        MOVAPS    XMM0, XMM6
        ANDPS     XMM0, [EBX].TVPR3Buffer.AbsMask
        MOVAPS    XMM1, XMM0
        SHUFPS    XMM1, XMM1, $55
        UCOMISS   XMM0, XMM1
        JA        @LongFlat                     // Abs(DX) > DY
        MOV       [EBX].TVPR3Buffer.SaveCount, ECX

        // Does it stay inside one column of pixels? Leave some room for rounding errors, but
        // not if it's vertical.
        MOVAPS    XMM2, XMM4
        MOVAPS    XMM3, XMM4
        MINSS     XMM2, XMM5
        MAXSS     XMM3, XMM5
        CMPNEQSS  XMM5, XMM4
        ANDPS     XMM5, [EBX].TVPR3Buffer.Margin
        SUBSS     XMM2, XMM5
        ADDSS     XMM3, XMM5
        CVTTSS2SI ECX, XMM2
        CVTTSS2SI EDX, XMM3
        SUB       ECX, EDX                      // 0 = one column, EDX

        // K = DX / DY. Sort by Y, no change for K.
        MOVAPS    XMM2, XMM6
        SHUFPS    XMM2, XMM2, $55
        MOVAPS    XMM3, XMM2
        PSRAD     XMM3, 31                      // XMM3 <- Y1 < Y0
        DIVSS     XMM6, XMM2
        SHUFPS    XMM6, XMM6, 0
        MOVAPS    [EBX].TVPR3Buffer.K, XMM6
        PSHUFD    XMM5, XMM4, 78
        MOVAPS    XMM2, XMM5
        MAXPS     XMM2, XMM4
        SHUFPS    XMM2, XMM2, $55
        MINPS     XMM2, [EBX].TVPR3Buffer.LastRow
        MOVAPS    [EBX].TVPR3Buffer.Y1, XMM2
        XORPS     XMM5, XMM4
        ANDPS     XMM5, XMM3
        XORPS     XMM4, XMM5
        MOVAPS    XMM5, XMM4
        SHUFPS    XMM4, XMM4, 0
        SHUFPS    XMM5, XMM5, $55
        MOVAPS    [EBX].TVPR3Buffer.X0, XMM4
        MOVAPS    [EBX].TVPR3Buffer.Y0, XMM5
        PSLLD     XMM3, 31
        ORPS      XMM3, [EBX].TVPR3Buffer.One
        MOVAPS    [EBX].TVPR3Buffer.Sign, XMM3
        CVTTSS2SI EAX, XMM7
        MOV       ESI, EAX
        IMUL      ESI, [EBX].TVPR3Buffer.Stride
        ADD       ESI, [EBX].TVPR3Buffer.Values
        MOV       EDI, EAX
        IMUL      EDI, [EBX].TVPR3Buffer.MapStride
        ADD       EDI, [EBX].TVPR3Buffer.Map
        TEST      ECX, ECX
        JZ        @Column
        // DY / Abs(DX)
        MAXSS     XMM0, DWORD PTR [EBX].TVPR3Buffer.Tiny
        DIVSS     XMM1, XMM0
        SHUFPS    XMM1, XMM1, 0
        MULPS     XMM1, [EBX].TVPR3Buffer.Half
        MULPS     XMM1, XMM3
        MOVAPS    [EBX].TVPR3Buffer.InvK, XMM1

@Steep:
        // Steep edge, max two pixels per row. Four rows at once, added directly to the band.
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

        // Add the rows and mark the blocks. The bytes of the mask are 0 below the edge.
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
        JZ        @LongDone                     // The edge ends here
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
        JB        @Steep
        JMP       @LongDone

@Column:
        // Steep edge inside one column of pixels, there's no second pixel.
        // EDX = Column, XMM6 = Column
        CVTSI2SS  XMM6, EDX
        SHUFPS    XMM6, XMM6, 0
        LEA       ESI, [ESI + EDX * 4]
        MOV       EAX, [EBX].TVPR3Buffer.Lane
        MOV       ECX, DWORD PTR [EBX + EAX + TVPR3Buffer.PieceCounts]
        LEA       EAX, [EDX + 2]
        SHR       EAX, BlockShift
        SHR       EDX, BlockShift
@MarkColumn:
        // Mark the blocks of all rows
        MOV       BYTE PTR [EDI + EDX], 1
        MOV       BYTE PTR [EDI + EAX], 1
        ADD       EDI, [EBX].TVPR3Buffer.MapStride
        SUB       ECX, 4
        JNZ       @MarkColumn
        MOV       EAX, [EBX].TVPR3Buffer.Stride
@ColumnLoop:
        // Four rows at once, two values per row
        MOVAPS    XMM0, XMM7
        MOVAPS    XMM1, XMM7
        ADDPS     XMM1, [EBX].TVPR3Buffer.One
        MAXPS     XMM0, [EBX].TVPR3Buffer.Y0
        MINPS     XMM0, [EBX].TVPR3Buffer.Y1   // Ya
        MINPS     XMM1, [EBX].TVPR3Buffer.Y1   // Yb
        MOVAPS    XMM2, XMM1
        SUBPS     XMM2, XMM0
        MULPS     XMM2, [EBX].TVPR3Buffer.Sign // D, 0 below the edge
        SUBPS     XMM0, [EBX].TVPR3Buffer.Y0
        SUBPS     XMM1, [EBX].TVPR3Buffer.Y0
        MULPS     XMM0, [EBX].TVPR3Buffer.K
        MULPS     XMM1, [EBX].TVPR3Buffer.K
        ADDPS     XMM0, [EBX].TVPR3Buffer.X0   // Xa
        ADDPS     XMM1, [EBX].TVPR3Buffer.X0   // Xb
        ADDPS     XMM0, XMM1
        MULPS     XMM0, [EBX].TVPR3Buffer.Half
        SUBPS     XMM0, XMM6                    // Average position
        MULPS     XMM0, XMM2                    // M
        SUBPS     XMM2, XMM0                    // D - M
        MOVAPS    XMM1, XMM2
        UNPCKLPS  XMM1, XMM0                    // Row 0 and 1
        UNPCKHPS  XMM2, XMM0                    // Row 2 and 3
        MOVQ      XMM0, [ESI]
        MOVHPS    XMM0, [ESI + EAX]
        ADDPS     XMM0, XMM1
        MOVLPS    [ESI], XMM0
        MOVHPS    [ESI + EAX], XMM0
        LEA       ESI, [ESI + EAX * 2]
        MOVQ      XMM0, [ESI]
        MOVHPS    XMM0, [ESI + EAX]
        ADDPS     XMM0, XMM2
        MOVLPS    [ESI], XMM0
        MOVHPS    [ESI + EAX], XMM0
        LEA       ESI, [ESI + EAX * 2]
        ADDPS     XMM7, [EBX].TVPR3Buffer.Four
        UCOMISS   XMM7, DWORD PTR [EBX].TVPR3Buffer.Y1
        JB        @ColumnLoop

@LongDone:
        // The list is empty, continue with the next edge
        XOR       ESI, ESI
        XOR       EDI, EDI
        MOV       ECX, [EBX].TVPR3Buffer.SaveCount
        MOV       EDX, [EBX].TVPR3Buffer.Lane
        JMP       @NextLane

@LongFlat:
        // Flat edge, each row is a piece. Four rows at a time, the next ones in @NextRows.
        MOV       [EBX].TVPR3Buffer.SaveP, EBP
        MOV       [EBX].TVPR3Buffer.SaveCount, ECX
        MOV       [EBX].TVPR3Buffer.Long, EAX
        MOV       ESI, 16
        CMP       ESI, EAX
        CMOVG     ESI, EAX
        XOR       EBP, EBP
        MOVAPS    [EBX + TVPR3Buffer.PieceRows], XMM7
        MOVAPS    XMM1, [EBX].TVPR3Buffer.SlotRamp
        MOVAPS    [EBX + TVPR3Buffer.PieceSlots], XMM1
        MOVAPS    XMM0, XMM4
        MOVAPS    XMM2, XMM4
        MOVAPS    XMM5, XMM4
        SHUFPS    XMM0, XMM0, 0
        SHUFPS    XMM2, XMM2, $55
        SHUFPS    XMM5, XMM5, $FF
        SHUFPS    XMM4, XMM4, $AA
        JMP       @Sort

@Pieces:
        // Step 3: Get the edges of the next four pieces
        MOV       EAX, DWORD PTR [EBX + EBP + TVPR3Buffer.PieceEdges]
        MOVUPS    XMM0, [EAX]
        MOV       EAX, DWORD PTR [EBX + EBP + TVPR3Buffer.PieceEdges + 4]
        MOVUPS    XMM1, [EAX]
        MOV       EAX, DWORD PTR [EBX + EBP + TVPR3Buffer.PieceEdges + 8]
        MOVUPS    XMM2, [EAX]
        MOV       EAX, DWORD PTR [EBX + EBP + TVPR3Buffer.PieceEdges + 12]
        MOVUPS    XMM3, [EAX]
        SUBPS     XMM0, [EBX].TVPR3Buffer.Origin
        SUBPS     XMM1, [EBX].TVPR3Buffer.Origin
        SUBPS     XMM2, [EBX].TVPR3Buffer.Origin
        SUBPS     XMM3, [EBX].TVPR3Buffer.Origin
        MOVAPS    XMM4, XMM0
        UNPCKLPS  XMM0, XMM1
        UNPCKHPS  XMM4, XMM1
        MOVAPS    XMM5, XMM2
        UNPCKLPS  XMM2, XMM3
        UNPCKHPS  XMM5, XMM3
        MOVAPS    XMM1, XMM0
        MOVLHPS   XMM0, XMM2                    // X0
        MOVHLPS   XMM2, XMM1                    // Y0
        MOVAPS    XMM3, XMM4
        MOVLHPS   XMM4, XMM5                    // X1
        MOVHLPS   XMM5, XMM3                    // Y1

@Sort:
        // Prepare the edges of the four pieces. Sort by Y.
        MOVAPS    XMM3, XMM5
        CMPLTPS   XMM3, XMM2
        MOVAPS    XMM1, XMM2
        MINPS     XMM2, XMM5
        MAXPS     XMM5, XMM1
        MOVAPS    XMM1, XMM0
        XORPS     XMM1, XMM4
        ANDPS     XMM1, XMM3
        XORPS     XMM0, XMM1
        XORPS     XMM4, XMM1
        MOVAPS    [EBX].TVPR3Buffer.X0, XMM0
        MOVAPS    [EBX].TVPR3Buffer.Y0, XMM2
        MOVAPS    [EBX].TVPR3Buffer.Y1, XMM5
        PSLLD     XMM3, 31
        ORPS      XMM3, [EBX].TVPR3Buffer.One
        MOVAPS    [EBX].TVPR3Buffer.Sign, XMM3

        // K = DX / DY
        MOVAPS    XMM6, XMM5
        SUBPS     XMM6, XMM2                    // DY
        MOVAPS    XMM7, XMM4
        SUBPS     XMM7, XMM0
        MOVAPS    XMM2, XMM7
        ANDPS     XMM2, [EBX].TVPR3Buffer.AbsMask // Abs(DX)
        MOVAPS    XMM5, XMM6
        MAXPS     XMM5, [EBX].TVPR3Buffer.MinDY
        DIVPS     XMM7, XMM5
        MOVAPS    [EBX].TVPR3Buffer.K, XMM7

        // Almost horizontal edges can have large rounding errors, keep them between X0
        // and X1. No limits if Abs(DX) <= DY.
        MOVAPS    XMM5, XMM6
        CMPLTPS   XMM5, XMM2
        MOVAPS    [EBX].TVPR3Buffer.Flat, XMM5
        ANDNPS    XMM5, [EBX].TVPR3Buffer.Huge
        MOVAPS    XMM7, XMM0
        MINPS     XMM7, XMM4
        SUBPS     XMM7, XMM5
        MOVAPS    [EBX].TVPR3Buffer.MinX, XMM7
        MAXPS     XMM4, XMM0
        ADDPS     XMM4, XMM5
        MOVAPS    [EBX].TVPR3Buffer.MaxX, XMM4

        // Slope = Sign * DY / Abs(DX)
        MAXPS     XMM2, [EBX].TVPR3Buffer.Tiny
        DIVPS     XMM6, XMM2
        MULPS     XMM6, XMM3
        MOVAPS    [EBX].TVPR3Buffer.Slope, XMM6
        MULPS     XMM6, [EBX].TVPR3Buffer.Half
        MOVAPS    [EBX].TVPR3Buffer.HalfSlope, XMM6
        MOVAPS    XMM7, [EBX + EBP + TVPR3Buffer.PieceRows]

@Rows:
        // Calculate one row of each piece. XMM7 = Rows
        MOVAPS    XMM0, XMM7
        MOVAPS    XMM1, XMM7
        ADDPS     XMM1, [EBX].TVPR3Buffer.One
        MAXPS     XMM0, [EBX].TVPR3Buffer.Y0   // Ya
        MINPS     XMM1, [EBX].TVPR3Buffer.Y1   // Yb
        MOVAPS    XMM2, XMM1
        SUBPS     XMM2, XMM0
        MULPS     XMM2, [EBX].TVPR3Buffer.Sign
        MOVAPS    [EBX].TVPR3Buffer.D, XMM2    // D
        SUBPS     XMM0, [EBX].TVPR3Buffer.Y0
        SUBPS     XMM1, [EBX].TVPR3Buffer.Y0
        MULPS     XMM0, [EBX].TVPR3Buffer.K
        MULPS     XMM1, [EBX].TVPR3Buffer.K
        ADDPS     XMM0, [EBX].TVPR3Buffer.X0
        ADDPS     XMM1, [EBX].TVPR3Buffer.X0
        MINPS     XMM0, [EBX].TVPR3Buffer.MaxX
        MINPS     XMM1, [EBX].TVPR3Buffer.MaxX
        MAXPS     XMM0, [EBX].TVPR3Buffer.MinX // Xa
        MAXPS     XMM1, [EBX].TVPR3Buffer.MinX // Xb
        MOVAPS    XMM3, XMM0
        MINPS     XMM0, XMM1
        MAXPS     XMM1, XMM3
        MOVAPS    [EBX].TVPR3Buffer.Xl, XMM0
        MOVAPS    [EBX].TVPR3Buffer.Xr, XMM1
        CVTTPS2DQ XMM3, XMM0                    // Column

        // Position of the values * 4 + 2 = two pixels
        SUBPS     XMM7, [EBX].TVPR3Buffer.FirstRow
        MULPS     XMM7, [EBX].TVPR3Buffer.BlocksPerRow
        CVTPS2DQ  XMM7, XMM7
        PSLLD     XMM7, BlockShift
        PADDD     XMM7, XMM3
        PSLLD     XMM7, 2
        POR       XMM7, [EBX].TVPR3Buffer.Two
        CVTDQ2PS  XMM3, XMM3

        // Average position. If Abs(DX) > DY subtract the column first, more accurate.
        MOVAPS    XMM5, XMM3
        ANDPS     XMM5, [EBX].TVPR3Buffer.Flat
        SUBPS     XMM0, XMM5
        MOVAPS    XMM6, XMM1
        SUBPS     XMM6, XMM5
        ADDPS     XMM0, XMM6
        MULPS     XMM0, [EBX].TVPR3Buffer.Half
        SUBPS     XMM5, XMM3
        ADDPS     XMM0, XMM5
        MULPS     XMM0, XMM2                    // M
        SUBPS     XMM1, XMM3
        SUBPS     XMM1, [EBX].TVPR3Buffer.One
        XORPS     XMM4, XMM4
        MAXPS     XMM1, XMM4                    // Width inside the second pixel
        MOVAPS    XMM5, [EBX].TVPR3Buffer.One
        CMPLEPS   XMM5, XMM1
        ANDPS     XMM5, [EBX].TVPR3Buffer.Flat
        MOVMSKPS  EAX, XMM5
        MULPS     XMM1, XMM1
        MULPS     XMM1, [EBX].TVPR3Buffer.HalfSlope // Q
        SUBPS     XMM2, XMM0
        ADDPS     XMM2, XMM1                    // D - M + Q
        SUBPS     XMM0, XMM1
        SUBPS     XMM0, XMM1                    // M - 2 * Q
        TEST      EAX, EAX
        JNZ       @Wide

@Transpose:
        // Four values per piece. PieceSlots is the place in the original order.
        MOVDQA    [EBX].TVPR3Buffer.Index, XMM7
        MOVAPS    XMM3, XMM2
        UNPCKLPS  XMM3, XMM0
        UNPCKHPS  XMM2, XMM0
        MOVAPS    XMM5, XMM1
        UNPCKLPS  XMM5, XMM4
        UNPCKHPS  XMM1, XMM4
        MOVAPS    XMM0, XMM3
        MOVLHPS   XMM0, XMM5                    // Piece 0
        MOVHLPS   XMM5, XMM3                    // Piece 1
        MOVAPS    XMM3, XMM2
        MOVLHPS   XMM3, XMM1                    // Piece 2
        MOVHLPS   XMM1, XMM2                    // Piece 3
        MOV       EAX, DWORD PTR [EBX + EBP + TVPR3Buffer.PieceSlots + 0]
        MOV       EDX, DWORD PTR [EBX + TVPR3Buffer.Index + 0]
        MOVAPS    [EBX + EAX * 4 + TVPR3Buffer.Values4], XMM0
        MOV       DWORD PTR [EBX + EAX + TVPR3Buffer.Positions], EDX
        MOV       EAX, DWORD PTR [EBX + EBP + TVPR3Buffer.PieceSlots + 4]
        MOV       EDX, DWORD PTR [EBX + TVPR3Buffer.Index + 4]
        MOVAPS    [EBX + EAX * 4 + TVPR3Buffer.Values4], XMM5
        MOV       DWORD PTR [EBX + EAX + TVPR3Buffer.Positions], EDX
        MOV       EAX, DWORD PTR [EBX + EBP + TVPR3Buffer.PieceSlots + 8]
        MOV       EDX, DWORD PTR [EBX + TVPR3Buffer.Index + 8]
        MOVAPS    [EBX + EAX * 4 + TVPR3Buffer.Values4], XMM3
        MOV       DWORD PTR [EBX + EAX + TVPR3Buffer.Positions], EDX
        MOV       EAX, DWORD PTR [EBX + EBP + TVPR3Buffer.PieceSlots + 12]
        MOV       EDX, DWORD PTR [EBX + TVPR3Buffer.Index + 12]
        MOVAPS    [EBX + EAX * 4 + TVPR3Buffer.Values4], XMM1
        MOV       DWORD PTR [EBX + EAX + TVPR3Buffer.Positions], EDX
        ADD       EBP, 16
        CMP       EBP, EDI
        JB        @Pieces

@Write:
        // Step 4: Add the values in the original order, the rounding depends on it
        MOV       EDI, [EBX].TVPR3Buffer.BandValues
        MOV       ECX, [EBX].TVPR3Buffer.BandMap
        XOR       EBP, EBP
@WritePiece:
        // Max three pixels. Position and 3 = offset of the last value, for the map.
        MOV       EAX, DWORD PTR [EBX + EBP + TVPR3Buffer.Positions]
        TEST      EAX, EAX
        JS        @WriteWide
        MOV       EDX, EAX
        AND       EDX, 3
        SHR       EAX, 2
        ADD       EDX, EAX
        SHR       EDX, BlockShift
        MOV       BYTE PTR [ECX + EDX], 1
        MOVUPS    XMM0, [EDI + EAX * 4]
        ADDPS     XMM0, [EBX + EBP * 4 + TVPR3Buffer.Values4]
        MOVUPS    [EDI + EAX * 4], XMM0
        SHR       EAX, BlockShift
        MOV       BYTE PTR [ECX + EAX], 1
@NextPiece:
        ADD       EBP, 4
        CMP       EBP, ESI
        JB        @WritePiece

        // More rows of a flat edge?
        MOV       EAX, [EBX].TVPR3Buffer.Long
        SUB       EAX, 16
        JG        @NextRows
        MOV       EBP, [EBX].TVPR3Buffer.SaveP
        MOV       ECX, [EBX].TVPR3Buffer.SaveCount
        MOV       EDX, [EBX].TVPR3Buffer.Lane
        XOR       ESI, ESI
        XOR       EDI, EDI
        CMP       [EBX].TVPR3Buffer.Long, 0
        JNE       @NextLane
@Next:
        // Continue with the next edge of this group or with the next group
        TEST      ECX, ECX
        JZ        @Done
        CMP       EDX, 16
        JB        @Lane
        JMP       @Group

@NextRows:
        // Next four rows of a flat edge
        MOV       [EBX].TVPR3Buffer.Long, EAX
        CMP       ESI, EAX
        CMOVG     ESI, EAX
        XOR       EDI, EDI
        XOR       EBP, EBP
        MOVAPS    XMM7, [EBX + TVPR3Buffer.PieceRows]
        ADDPS     XMM7, [EBX].TVPR3Buffer.Four
        MOVAPS    [EBX + TVPR3Buffer.PieceRows], XMM7
        JMP       @Rows

@SkipGroup:
        // Nothing to add for these four edges
        ADD       EBP, 32
        SUB       ECX, 4
        JG        @Group
        XOR       ECX, ECX
        MOV       EDX, 16
        JMP       @Calculate

@Tail:
        // Less than four edges left. Take some of those before them again, but skip them.
        MOV       EDX, 4
        SUB       EDX, ECX
        SHL       EDX, 3
        SUB       EAX, EDX
        SHR       EDX, 1
        JMP       @Load

@Few:
        // Less than four edges at all, don't read behind the last point
        XOR       EDX, EDX
        MOV       EAX, EBP
        XORPS     XMM1, XMM1
        XORPS     XMM3, XMM3
        MOVUPS    XMM0, [EAX]
        MOVQ      XMM2, [EAX + 8]
        CMP       ECX, 2
        JB        @Loaded
        MOVQ      XMM1, [EAX + 16]
        MOVHPS    XMM2, [EAX + 16]
        JE        @Loaded
        MOVHPS    XMM1, [EAX + 24]
        MOVQ      XMM3, [EAX + 24]
        JMP       @Loaded

@Wide:
        // More than two pixels. XMM5 = Mask of these pieces, the others keep their values.
        // The first pixel is a triangle.
        ADDPS     XMM3, [EBX].TVPR3Buffer.One
        SUBPS     XMM3, [EBX].TVPR3Buffer.Xl   // F
        MOVDQA    [EBX].TVPR3Buffer.Index, XMM7
        MOVAPS    XMM7, XMM3
        MULPS     XMM7, XMM7
        MULPS     XMM7, [EBX].TVPR3Buffer.HalfSlope
        ADDPS     XMM3, [EBX].TVPR3Buffer.Half
        MULPS     XMM3, [EBX].TVPR3Buffer.Slope
        SUBPS     XMM3, XMM7                    // Second pixel
        XORPS     XMM7, XMM2
        ANDPS     XMM7, XMM5
        XORPS     XMM2, XMM7
        XORPS     XMM3, XMM0
        ANDPS     XMM3, XMM5
        XORPS     XMM0, XMM3

        // Three pixels are written like the others
        CVTTPS2DQ XMM3, [EBX].TVPR3Buffer.Xr   // Last pixel
        CVTTPS2DQ XMM4, [EBX].TVPR3Buffer.Xl
        MOVDQA    XMM6, XMM3
        PSUBD     XMM6, XMM4                    // Pixels - 1
        MOVDQA    XMM7, [EBX].TVPR3Buffer.Index
        PSUBD     XMM7, XMM5
        MOVDQA    XMM4, XMM6
        PCMPGTD   XMM4, [EBX].TVPR3Buffer.Two
        PAND      XMM4, XMM5
        MOVMSKPS  EAX, XMM4
        PSLLD     XMM4, 31
        POR       XMM7, XMM4                    // Sign bit = @WriteWide
        MOVDQA    [EBX].TVPR3Buffer.LastPixel, XMM6

        // Last pixel, all but a triangle
        CVTDQ2PS  XMM3, XMM3
        MOVAPS    XMM4, [EBX].TVPR3Buffer.Xr
        SUBPS     XMM4, XMM3
        MULPS     XMM4, XMM4
        MULPS     XMM4, [EBX].TVPR3Buffer.HalfSlope
        SUBPS     XMM3, [EBX].TVPR3Buffer.Half
        SUBPS     XMM3, [EBX].TVPR3Buffer.Xl
        MULPS     XMM3, [EBX].TVPR3Buffer.Slope
        MOVAPS    XMM6, [EBX].TVPR3Buffer.D
        SUBPS     XMM6, XMM4
        SUBPS     XMM6, XMM3
        XORPS     XMM6, XMM1
        ANDPS     XMM6, XMM5
        XORPS     XMM1, XMM6
        ANDPS     XMM4, XMM5
        TEST      EAX, EAX
        JZ        @Transpose
        XOR       EDX, EDX
@StoreWide:
        // More than three pixels: @WriteWide also needs the last pixel and the slope
        LEA       EAX, [EBP + EDX]
        MOV       EAX, DWORD PTR [EBX + EAX + TVPR3Buffer.PieceSlots]
        MOVSS     XMM3, DWORD PTR [EBX + EDX + TVPR3Buffer.LastPixel]
        MOVSS     DWORD PTR [EBX + EAX + TVPR3Buffer.LastPixels], XMM3
        MOVSS     XMM3, DWORD PTR [EBX + EDX + TVPR3Buffer.Slope]
        MOVSS     DWORD PTR [EBX + EAX + TVPR3Buffer.Slopes], XMM3
        ADD       EDX, 4
        CMP       EDX, 16
        JB        @StoreWide
        JMP       @Transpose

@WriteWide:
        // More than three pixels. Two values at the start, two at the end, and Slope for all
        // pixels between them.
        AND       EAX, $7FFFFFFF
        SHR       EAX, 2
        MOV       EDX, DWORD PTR [EBX + EBP + TVPR3Buffer.LastPixels]
        ADD       EDX, EAX                      // Last pixel
        MOVQ      XMM0, [EBX + EBP * 4 + TVPR3Buffer.Values4]
        MOVQ      XMM1, [EDI + EAX * 4]
        ADDPS     XMM0, XMM1
        MOVQ      [EDI + EAX * 4], XMM0
        MOVQ      XMM0, [EBX + EBP * 4 + TVPR3Buffer.Values4 + 8]
        MOVQ      XMM1, [EDI + EDX * 4]
        ADDPS     XMM0, XMM1
        MOVQ      [EDI + EDX * 4], XMM0
        MOVSS     XMM2, DWORD PTR [EBX + EBP + TVPR3Buffer.Slopes]
        SHUFPS    XMM2, XMM2, 0
        ADD       EAX, 6
        CMP       EAX, EDX
        JGE       @MiddleLast
@Middle:
        // Four pixels at a time
        MOVUPS    XMM0, [EDI + EAX * 4 - 16]
        ADDPS     XMM0, XMM2
        MOVUPS    [EDI + EAX * 4 - 16], XMM0
        ADD       EAX, 4
        CMP       EAX, EDX
        JL        @Middle
@MiddleLast:
        // One to four pixels, zero is added to the others
        SUB       EAX, EDX
        MOVUPS    XMM1, [EBX + EAX * 4 + TVPR3Buffer.MiddleMask]
        ADD       EAX, EDX
        ANDPS     XMM1, XMM2
        MOVUPS    XMM0, [EDI + EAX * 4 - 16]
        ADDPS     XMM0, XMM1
        MOVUPS    [EDI + EAX * 4 - 16], XMM0
        INC       EDX
        SHR       EDX, BlockShift
        MOV       EAX, DWORD PTR [EBX + EBP + TVPR3Buffer.Positions]
        AND       EAX, $7FFFFFFF
        SHR       EAX, 2 + BlockShift
@Mark:
        // Mark all blocks from the first to the last pixel
        MOV       BYTE PTR [ECX + EAX], 1
        INC       EAX
        CMP       EAX, EDX
        JLE       @Mark
        JMP       @NextPiece
@Done:
        POP       EBP
        POP       EDI
        POP       ESI
        POP       EBX
{$ifend}
{$if defined(TARGET_x64) and defined(FPC)}
end['RBX', 'RSI', 'RDI', 'R12', 'R13', 'XMM6', 'XMM7'];
{$ifend}
end;


//------------------------------------------------------------------------------
//
//      CalcRanges
//
//------------------------------------------------------------------------------
procedure CalcRanges_SSE2(P: PFloatPoint; Range: PVPR3Range; Count: Integer; const Bounds: TFloatRect;
  Origin: Single); {$if defined(TARGET_x86) and defined(FPC)}assembler;{$ifend}
{$if defined(TARGET_x64) and defined(FPC)}begin{$ifend}
asm
{$if defined(TARGET_x64)}
  // RCX <- P
  // RDX <- Range
  // R8D <- Count
  // R9 <- Bounds
  // Stack <- Origin
{$if not defined(FPC)}
  .SAVENV XMM6
{$ifend}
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
{$if defined(TARGET_x64) and defined(FPC)}
end['XMM6'];
{$ifend}
end;


//------------------------------------------------------------------------------
//
//      SumBlocks
//
//------------------------------------------------------------------------------
procedure SumBlocks_SSE2(Src, Dst: PSingleArray; Map: PByte; Count: Integer; Sum: Single); {$if defined(TARGET_x86) and defined(FPC)}assembler;{$ifend}
{$if defined(TARGET_x64) and defined(FPC)}begin{$ifend}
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
{$if defined(TARGET_x64) and defined(FPC)}
end;
{$ifend}
end;


//------------------------------------------------------------------------------
//
//      FindRuns
//
//------------------------------------------------------------------------------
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
function FindRuns_SSE2(Map: PByte; Count: Integer; Runs: PInteger): PInteger; {$if defined(TARGET_x86) and defined(FPC)}assembler;{$ifend} {$if defined(TARGET_x64) and defined(FPC)}assembler; nostackframe;{$ifend}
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


//------------------------------------------------------------------------------
//
//      SolidWinding
//
//------------------------------------------------------------------------------
function SolidWinding_SSE2(Value: Single): Integer; {$if defined(TARGET_x86) and defined(FPC)}assembler;{$ifend} {$if defined(TARGET_x64) and defined(FPC)}assembler; nostackframe;{$ifend}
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


//------------------------------------------------------------------------------
//
//      CopyNeeded
//
//------------------------------------------------------------------------------
// Branchless, the points are hard to predict
function CopyNeeded_SSE2(Src, Dst: PFloatPoint; Count: Integer; const Bounds: TFloatRect): PFloatPoint; {$if defined(TARGET_x86) and defined(FPC)}assembler;{$ifend} {$if defined(TARGET_x64) and defined(FPC)}assembler; nostackframe;{$ifend}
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


//------------------------------------------------------------------------------
//
//      ThinRows
//
//------------------------------------------------------------------------------
// Four rows at once, one column of pixels after the other: The area between the edges up to the
// right side of the pixels, the differences are the coverage. All rows have Line.Columns values.
//
// The coverage isn't exactly the same as with AddEdges, but the ends of the edges have the same
// rounding errors, and there is a limit for all other differences. If Scale * coverage is so close
// to the middle between two integers that the limit matters, the row is marked as uncertain.
const
  ThinEdgeSize = SizeOf(TVPR3ThinEdge);

procedure ThinRows_SSE2(Thin: PVPR3Thin; Dst: PSingle); {$if defined(TARGET_x86) and defined(FPC)}assembler;{$ifend}
{$if defined(TARGET_x64)}
{$if defined(FPC)}begin{$ifend}
asm
        // RCX = Thin, RDX = Dst
{$if not defined(FPC)}
        .SAVENV XMM6
        .SAVENV XMM7
{$ifend}
@Rows:
        // Both ends of the edges, same as in AddEdges. First the right edge.
        XORPS     XMM7, XMM7                    // XMM7 <- Errors of flat edges
        MOV       R9D, ThinEdgeSize
@Edge:
        MOVAPS    XMM0, [RCX].TVPR3Thin.Rows
        MOVAPS    XMM1, XMM0
        ADDPS     XMM1, [RCX].TVPR3Thin.One
        SUBPS     XMM0, [RCX + R9 + TVPR3Thin.Line.EdgeL.Y0]
        SUBPS     XMM1, [RCX + R9 + TVPR3Thin.Line.EdgeL.Y0]
        MULPS     XMM0, [RCX + R9 + TVPR3Thin.Line.EdgeL.K]
        MULPS     XMM1, [RCX + R9 + TVPR3Thin.Line.EdgeL.K]
        ADDPS     XMM0, [RCX + R9 + TVPR3Thin.Line.EdgeL.X0]
        ADDPS     XMM1, [RCX + R9 + TVPR3Thin.Line.EdgeL.X0]
        MOVAPS    XMM2, XMM0
        MINPS     XMM2, XMM1                    // XMM2 <- Left end
        MAXPS     XMM1, XMM0                    // XMM1 <- Right end
        MOVAPS    [RCX + R9 + TVPR3Thin.Line.EdgeL.Right], XMM1
        MOVAPS    XMM3, XMM1
        SUBPS     XMM3, XMM2
        MOVAPS    [RCX + R9 + TVPR3Thin.Line.EdgeL.Width], XMM3
        // Area to the left of the right end, for steep edges with the same rounding as in AddEdges
        MOVAPS    XMM0, XMM1
        ADDPS     XMM0, XMM2
        MULPS     XMM0, [RCX].TVPR3Thin.Half
        SUBPS     XMM1, XMM0
        ANDPS     XMM1, [RCX + R9 + TVPR3Thin.Line.EdgeL.SteepMask]
        ADDPS     XMM1, [RCX + R9 + TVPR3Thin.Line.EdgeL.FlatHeight]
        MOVAPS    [RCX + R9 + TVPR3Thin.Line.EdgeL.Height], XMM1
        // Flat edges: Rounding errors of the ends make the width different from K. In the middle
        // between both ends only half of it is left.
        SUBPS     XMM3, [RCX + R9 + TVPR3Thin.Line.EdgeL.AbsK]
        MULPS     XMM3, [RCX + R9 + TVPR3Thin.Line.EdgeL.Flat]
        MOVAPS    [RCX + R9 + TVPR3Thin.Line.EdgeL.Shift], XMM3
        ANDPS     XMM3, [RCX].TVPR3Thin.AbsMask
        MULPS     XMM3, [RCX + R9 + TVPR3Thin.Line.EdgeL.ErrorK]
        ADDPS     XMM7, XMM3
        SUB       R9D, ThinEdgeSize
        JNS       @Edge

        ADDPS     XMM7, [RCX].TVPR3Thin.Line.Error
        MULPS     XMM7, [RCX].TVPR3Thin.Scale
        MOVAPS    [RCX].TVPR3Thin.Limit, XMM7
        CVTTPS2DQ XMM0, XMM2                    // The left edge starts in the first pixel
        MOV       R9, [RCX].TVPR3Thin.Index
        MOVDQA    [RCX + R9 + TVPR3Thin.Start], XMM0
        CVTDQ2PS  XMM0, XMM0
        // Distances to the right ends
        MOVAPS    XMM6, [RCX].TVPR3Thin.Line.EdgeL.Right
        SUBPS     XMM6, XMM0
        SUBPS     XMM6, [RCX].TVPR3Thin.Line.EdgeL.Shift
        MOVAPS    XMM5, [RCX].TVPR3Thin.Line.EdgeR.Right
        SUBPS     XMM5, XMM0
        SUBPS     XMM5, [RCX].TVPR3Thin.Line.EdgeR.Shift
        XORPS     XMM4, XMM4
        SUBPS     XMM4, [RCX].TVPR3Thin.Line.EdgeL.Height // XMM4 <- Area of the previous pixels
        XORPS     XMM7, XMM7
        XOR       R8D, R8D
@Column:
        // One pixel of each row. Area to the right of an edge, up to the right side of the pixel:
        // Height - V + Max(V, 0)^2 * HalfSlope, V = distance to the right end
        SUBPS     XMM6, [RCX].TVPR3Thin.One
        SUBPS     XMM5, [RCX].TVPR3Thin.One
        XORPS     XMM0, XMM0
        MAXPS     XMM0, XMM6
        MULPS     XMM0, XMM0
        MULPS     XMM0, [RCX].TVPR3Thin.Line.EdgeL.HalfSlope
        SUBPS     XMM0, XMM6
        XORPS     XMM2, XMM2
        MAXPS     XMM2, XMM5
        MULPS     XMM2, XMM2
        MULPS     XMM2, [RCX].TVPR3Thin.Line.EdgeR.HalfSlope
        SUBPS     XMM2, XMM5
        ADDPS     XMM2, [RCX].TVPR3Thin.Line.EdgeR.Height
        MOVAPS    XMM3, XMM5
        CMPLTPS   XMM3, [RCX].TVPR3Thin.Line.EdgeR.Width
        ANDPS     XMM2, XMM3                    // 0 before the right edge
        SUBPS     XMM0, XMM2                    // Area between the edges
        MOVAPS    XMM1, XMM0
        SUBPS     XMM0, XMM4                    // Coverage
        MOVAPS    XMM4, XMM1
        MOVAPS    [RCX + R8 + TVPR3Thin.Columns], XMM0
        MULPS     XMM0, [RCX].TVPR3Thin.Scale
        CVTPS2DQ  XMM2, XMM0
        CVTDQ2PS  XMM1, XMM2
        SUBPS     XMM0, XMM1
        ANDPS     XMM0, [RCX].TVPR3Thin.AbsMask
        MAXPS     XMM7, XMM0                    // Largest distance to an integer
        ADD       R8D, 16
        CMP       R8D, [RCX].TVPR3Thin.Line.Columns
        JB        @Column

        // AddEdges could round to the other side
        ADDPS     XMM7, [RCX].TVPR3Thin.Limit
        CMPNLTPS  XMM7, [RCX].TVPR3Thin.Half
        MOVAPS    [RCX + R9 + TVPR3Thin.Uncertain], XMM7
        ADD       R9, 16
        MOV       [RCX].TVPR3Thin.Index, R9

        // Columns to rows
        MOV       R10, [RCX].TVPR3Thin.Stride
        XOR       R8D, R8D
@Block:
        MOVAPS    XMM0, [RCX + R8 + TVPR3Thin.Columns]
        MOVAPS    XMM1, [RCX + R8 + TVPR3Thin.Columns + 16]
        MOVAPS    XMM2, [RCX + R8 + TVPR3Thin.Columns + 32]
        MOVAPS    XMM3, [RCX + R8 + TVPR3Thin.Columns + 48]
        MOVAPS    XMM4, XMM0
        MOVAPS    XMM5, XMM2
        UNPCKLPS  XMM0, XMM1
        UNPCKHPS  XMM4, XMM1
        UNPCKLPS  XMM2, XMM3
        UNPCKHPS  XMM5, XMM3
        MOVAPS    XMM1, XMM0
        MOVAPS    XMM3, XMM4
        MOVLHPS   XMM0, XMM2
        MOVHLPS   XMM2, XMM1
        MOVLHPS   XMM4, XMM5
        MOVHLPS   XMM5, XMM3
        LEA       RAX, [RDX + R10]
        MOVUPS    [RDX], XMM0
        MOVUPS    [RAX], XMM2
        MOVUPS    [RDX + R10 * 2], XMM4
        MOVUPS    [RAX + R10 * 2], XMM5
        ADD       RDX, 16
        ADD       R8D, 64
        CMP       R8D, [RCX].TVPR3Thin.Line.Columns
        JB        @Block
        // Already one row further
        LEA       RDX, [RDX + R10 * 2]
        ADD       RDX, R10

        MOVAPS    XMM0, [RCX].TVPR3Thin.Rows
        ADDPS     XMM0, [RCX].TVPR3Thin.Four
        MOVAPS    [RCX].TVPR3Thin.Rows, XMM0
        SUB       [RCX].TVPR3Thin.Count, 4
        JG        @Rows
{$if defined(FPC)}
end['XMM6', 'XMM7'];
{$ifend}
end;
{$else}
asm
        // EAX = Thin, EDX = Dst
        PUSH      EBX
        PUSH      ESI
        PUSH      EDI
@Rows:
        // Both ends of the edges, same as in AddEdges. First the right edge.
        XORPS     XMM7, XMM7                    // XMM7 <- Errors of flat edges
        MOV       EBX, ThinEdgeSize
@Edge:
        MOVAPS    XMM0, [EAX].TVPR3Thin.Rows
        MOVAPS    XMM1, XMM0
        ADDPS     XMM1, [EAX].TVPR3Thin.One
        SUBPS     XMM0, [EAX + EBX + TVPR3Thin.Line.EdgeL.Y0]
        SUBPS     XMM1, [EAX + EBX + TVPR3Thin.Line.EdgeL.Y0]
        MULPS     XMM0, [EAX + EBX + TVPR3Thin.Line.EdgeL.K]
        MULPS     XMM1, [EAX + EBX + TVPR3Thin.Line.EdgeL.K]
        ADDPS     XMM0, [EAX + EBX + TVPR3Thin.Line.EdgeL.X0]
        ADDPS     XMM1, [EAX + EBX + TVPR3Thin.Line.EdgeL.X0]
        MOVAPS    XMM2, XMM0
        MINPS     XMM2, XMM1                    // XMM2 <- Left end
        MAXPS     XMM1, XMM0                    // XMM1 <- Right end
        MOVAPS    [EAX + EBX + TVPR3Thin.Line.EdgeL.Right], XMM1
        MOVAPS    XMM3, XMM1
        SUBPS     XMM3, XMM2
        MOVAPS    [EAX + EBX + TVPR3Thin.Line.EdgeL.Width], XMM3
        // Area to the left of the right end, for steep edges with the same rounding as in AddEdges
        MOVAPS    XMM0, XMM1
        ADDPS     XMM0, XMM2
        MULPS     XMM0, [EAX].TVPR3Thin.Half
        SUBPS     XMM1, XMM0
        ANDPS     XMM1, [EAX + EBX + TVPR3Thin.Line.EdgeL.SteepMask]
        ADDPS     XMM1, [EAX + EBX + TVPR3Thin.Line.EdgeL.FlatHeight]
        MOVAPS    [EAX + EBX + TVPR3Thin.Line.EdgeL.Height], XMM1
        // Flat edges: Rounding errors of the ends make the width different from K. In the middle
        // between both ends only half of it is left.
        SUBPS     XMM3, [EAX + EBX + TVPR3Thin.Line.EdgeL.AbsK]
        MULPS     XMM3, [EAX + EBX + TVPR3Thin.Line.EdgeL.Flat]
        MOVAPS    [EAX + EBX + TVPR3Thin.Line.EdgeL.Shift], XMM3
        ANDPS     XMM3, [EAX].TVPR3Thin.AbsMask
        MULPS     XMM3, [EAX + EBX + TVPR3Thin.Line.EdgeL.ErrorK]
        ADDPS     XMM7, XMM3
        SUB       EBX, ThinEdgeSize
        JNS       @Edge

        ADDPS     XMM7, [EAX].TVPR3Thin.Line.Error
        MULPS     XMM7, [EAX].TVPR3Thin.Scale
        MOVAPS    [EAX].TVPR3Thin.Limit, XMM7
        CVTTPS2DQ XMM0, XMM2                    // The left edge starts in the first pixel
        MOV       EBX, [EAX].TVPR3Thin.Index
        MOVDQA    [EAX + EBX + TVPR3Thin.Start], XMM0
        CVTDQ2PS  XMM0, XMM0
        // Distances to the right ends
        MOVAPS    XMM6, [EAX].TVPR3Thin.Line.EdgeL.Right
        SUBPS     XMM6, XMM0
        SUBPS     XMM6, [EAX].TVPR3Thin.Line.EdgeL.Shift
        MOVAPS    XMM5, [EAX].TVPR3Thin.Line.EdgeR.Right
        SUBPS     XMM5, XMM0
        SUBPS     XMM5, [EAX].TVPR3Thin.Line.EdgeR.Shift
        XORPS     XMM4, XMM4
        SUBPS     XMM4, [EAX].TVPR3Thin.Line.EdgeL.Height // XMM4 <- Area of the previous pixels
        XORPS     XMM7, XMM7
        XOR       ECX, ECX
@Column:
        // One pixel of each row. Area to the right of an edge, up to the right side of the pixel:
        // Height - V + Max(V, 0)^2 * HalfSlope, V = distance to the right end
        SUBPS     XMM6, [EAX].TVPR3Thin.One
        SUBPS     XMM5, [EAX].TVPR3Thin.One
        XORPS     XMM0, XMM0
        MAXPS     XMM0, XMM6
        MULPS     XMM0, XMM0
        MULPS     XMM0, [EAX].TVPR3Thin.Line.EdgeL.HalfSlope
        SUBPS     XMM0, XMM6
        XORPS     XMM2, XMM2
        MAXPS     XMM2, XMM5
        MULPS     XMM2, XMM2
        MULPS     XMM2, [EAX].TVPR3Thin.Line.EdgeR.HalfSlope
        SUBPS     XMM2, XMM5
        ADDPS     XMM2, [EAX].TVPR3Thin.Line.EdgeR.Height
        MOVAPS    XMM3, XMM5
        CMPLTPS   XMM3, [EAX].TVPR3Thin.Line.EdgeR.Width
        ANDPS     XMM2, XMM3                    // 0 before the right edge
        SUBPS     XMM0, XMM2                    // Area between the edges
        MOVAPS    XMM1, XMM0
        SUBPS     XMM0, XMM4                    // Coverage
        MOVAPS    XMM4, XMM1
        MOVAPS    [EAX + ECX + TVPR3Thin.Columns], XMM0
        MULPS     XMM0, [EAX].TVPR3Thin.Scale
        CVTPS2DQ  XMM2, XMM0
        CVTDQ2PS  XMM1, XMM2
        SUBPS     XMM0, XMM1
        ANDPS     XMM0, [EAX].TVPR3Thin.AbsMask
        MAXPS     XMM7, XMM0                    // Largest distance to an integer
        ADD       ECX, 16
        CMP       ECX, [EAX].TVPR3Thin.Line.Columns
        JB        @Column

        // AddEdges could round to the other side
        ADDPS     XMM7, [EAX].TVPR3Thin.Limit
        CMPNLTPS  XMM7, [EAX].TVPR3Thin.Half
        MOVAPS    [EAX + EBX + TVPR3Thin.Uncertain], XMM7
        ADD       EBX, 16
        MOV       [EAX].TVPR3Thin.Index, EBX

        // Columns to rows
        MOV       EDI, [EAX].TVPR3Thin.Stride
        XOR       ECX, ECX
@Block:
        MOVAPS    XMM0, [EAX + ECX + TVPR3Thin.Columns]
        MOVAPS    XMM1, [EAX + ECX + TVPR3Thin.Columns + 16]
        MOVAPS    XMM2, [EAX + ECX + TVPR3Thin.Columns + 32]
        MOVAPS    XMM3, [EAX + ECX + TVPR3Thin.Columns + 48]
        MOVAPS    XMM4, XMM0
        MOVAPS    XMM5, XMM2
        UNPCKLPS  XMM0, XMM1
        UNPCKHPS  XMM4, XMM1
        UNPCKLPS  XMM2, XMM3
        UNPCKHPS  XMM5, XMM3
        MOVAPS    XMM1, XMM0
        MOVAPS    XMM3, XMM4
        MOVLHPS   XMM0, XMM2
        MOVHLPS   XMM2, XMM1
        MOVLHPS   XMM4, XMM5
        MOVHLPS   XMM5, XMM3
        LEA       ESI, [EDX + EDI]
        MOVUPS    [EDX], XMM0
        MOVUPS    [ESI], XMM2
        MOVUPS    [EDX + EDI * 2], XMM4
        MOVUPS    [ESI + EDI * 2], XMM5
        ADD       EDX, 16
        ADD       ECX, 64
        CMP       ECX, [EAX].TVPR3Thin.Line.Columns
        JB        @Block
        // Already one row further
        LEA       EDX, [EDX + EDI * 2]
        ADD       EDX, EDI

        MOVAPS    XMM0, [EAX].TVPR3Thin.Rows
        ADDPS     XMM0, [EAX].TVPR3Thin.Four
        MOVAPS    [EAX].TVPR3Thin.Rows, XMM0
        SUB       [EAX].TVPR3Thin.Count, 4
        JG        @Rows
        POP       EDI
        POP       ESI
        POP       EBX
end;
{$ifend}

{$ifend}

end.
