unit GR32_Polygons.VPR3;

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
 * The Original Code is VPR3 Polygon Renderers for Graphics32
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
  Classes,
  Math,
  GR32,
  GR32_Polygons,
  GR32_Polygons.Threading,
  GR32_VPR,
  GR32_VPR3;

//------------------------------------------------------------------------------
//
//      TPolygonRenderer32VPR3
//
//------------------------------------------------------------------------------
// Drop-in replacement for TPolygonRenderer32VPR, using GR32_VPR3.
//
// The pixels can differ slightly from TPolygonRenderer32VPR. The coverage is more
// accurate, and rounded to nearest instead of down.
//
// The buffers are kept, so don't create a new renderer for each polygon.
//
// Polygons with NaN or infinite coordinates are ignored.
//
// A filler must not draw with the renderer that called it (exception), and can be
// called several times per row.
//------------------------------------------------------------------------------
type
  TPolygonRenderer32VPR3 = class(TPolygonRenderer32VPR)
  private
    FRasterizer: TVPR3Rasterizer;
    FPolygons: TVPR3PolygonList;
    procedure RenderSpans(Span: PVPR3Span; SpanCount: Integer; Values: PSingleArray; ValueCount: Integer);
    function CanRenderSpans: Boolean;
  protected
    // False = nothing to render
    function AddPolygon(const Points: TArrayOfArrayOfFloatPoint; const ClipRect: TFloatRect;
      out Polygon: TVPR3Polygon): Boolean; virtual;
    // For Bitmap.Changed
    function GetChangedRect(const Polygon: TVPR3Polygon): TRect; virtual;

    property Polygons: TVPR3PolygonList read FPolygons;
  public
    constructor Create; overload; override;
    destructor Destroy; override;

    procedure PolyPolygonFS(const Points: TArrayOfArrayOfFloatPoint;
      const ClipRect: TFloatRect); override;
  end;

//------------------------------------------------------------------------------
//
//      TPolygonRenderer32VPR3LCD
//
//------------------------------------------------------------------------------
// VPR3 versions of TPolygonRenderer32LCD and TPolygonRenderer32LCD2. Filler and
// CombineMode are ignored there too.
//------------------------------------------------------------------------------
type
  TPolygonRenderer32VPR3LCD = class(TPolygonRenderer32VPR3)
  private
    FClipLeft: Integer;                 // Only draw FClipLeft..FClipRight-1
    FClipRight: Integer;
  protected
    class function SoftFilter: Boolean; virtual;
    function AddPolygon(const Points: TArrayOfArrayOfFloatPoint; const ClipRect: TFloatRect;
      out Polygon: TVPR3Polygon): Boolean; override;
    function GetChangedRect(const Polygon: TVPR3Polygon): TRect; override;
    procedure RenderSpan(const Span: TValueSpan; DstY: Integer); override;
    function GetRenderSpan: TRenderSpanEvent; override;
  end;

  TPolygonRenderer32VPR3LCD2 = class(TPolygonRenderer32VPR3LCD)
  protected
    class function SoftFilter: Boolean; override;
  end;

//------------------------------------------------------------------------------
//
//      TPolygonRenderer32VPR3MT
//
//------------------------------------------------------------------------------
// Multi-threaded TPolygonRenderer32VPR3. Same pixels.
//
// BeginDraw/EndDraw work like in TPolygonRenderer32VPRMT, with the same
// restrictions: The polygons are recorded, and rendered by EndDraw or Flush.
// Without them each polygon is a batch of its own, which still helps if it's large.
//
//   1) The bitmap is split into horizontal bands. A thread takes one band at a
//      time, so no two threads write to the same row.
//
//   2) Inside a band the polygons are rendered in drawing order. Each thread has
//      its own rasterizer and only adds the edges inside the band. Nothing to
//      prepare, nothing to wait for.
//
//   3) Larger polygons have the top and bottom of every 16 edges, so a thread can skip
//      most of the edges in other bands.
//
//   4) The threads don't wait for EndDraw. As soon as they are idle and there is enough
//      to do, they render what has been recorded so far (a chunk). Meanwhile the next
//      polygons are recorded in a second list. See RenderWhileRecording.
//
// So the bitmap can change at any time between BeginDraw and EndDraw. Call Flush before
// accessing, resizing or freeing it. An exception in a filler can also be raised by
// PolyPolygonFS, not only by EndDraw.
//------------------------------------------------------------------------------
type
  TRoundingModes = record
    FPU: TRoundingMode;
    SSE: TRoundingMode;                 // x86 only
  end;

  PVPR3Command = ^TVPR3Command;
  TVPR3Command = record
    Polygon: TVPR3Polygon;
    Color: TColor32;
    FillProc: TFillProc;
    Filler: TCustomPolygonFiller;
    CombineMode: TCombineMode;
    RenderSpan: TRenderSpanProc;
    RenderSpans: TVPR3SpansProc;        // nil if not supported
    // LCD only
    FillMode: TPolyFillMode;
    ClipLeft, ClipRight: Integer;
  end;

  TVPR3Commands = array of TVPR3Command;

  // One per thread
  TVPR3Worker = class
  private
    FRasterizer: TVPR3Rasterizer;
    FBitmap: TCustomBitmap32;
    FCommand: PVPR3Command;             // Current command
    FAlphaValues: PColor32Array;
    FAlphaCapacity: Integer;
{$HINTS OFF}
    FPadding: array[0..63] of Byte;     // False sharing
{$HINTS ON}
    function GetAlphaBuffer(Count: Integer): PColor32Array;
  public
    constructor Create;
    destructor Destroy; override;
  end;

  TPolygonRenderer32VPR3MT = class(TCustomPolygonRenderer32MT)
  private
    FRenderWhileRecording: Boolean;
    // Being recorded
    FPolygons: TVPR3PolygonList;
    FCommands: TVPR3Commands;
    FCount: Integer;
    FWork: Double;                      // Estimate, in pixels
    FMaxWidth: Integer;                 // Widest polygon so far
    // Being rendered
    FActivePolygons: TVPR3PolygonList;
    FActiveCommands: TVPR3Commands;
    FChunkActive: Boolean;              // Started by StartChunk
    FFillers: TList;                    // Fillers in use until the end of the batch
    FChangedRect: TRect;                // For Bitmap.Changed after the batch
    FWorkers: array of TVPR3Worker;
    // Flush state
    FBandSize: Integer;                 // Band height used by this flush
    FBandTop: Integer;                  // First row of the first band
    FBandCount: Integer;
    FBandStart: array of Integer;       // Band i: FBandItems[FBandStart[i]..FBandStart[i+1]-1]
    FBandItems: array of Integer;       // Command indices, in drawing order
    FNextBand: Integer;                 // Next band to render
    FRounding: TRoundingModes;          // From the thread that called Flush

    procedure AddCommand(const Points: TArrayOfArrayOfFloatPoint; const ClipRect: TFloatRect);
    procedure BeginFillers;
    procedure EndFillers;
    procedure BuildBands;
    procedure PrepareWorkers(Count: Integer);
    function EnoughWork(DefaultPixels: Integer): Boolean;
    procedure ActivateList;
    procedure StartChunk;
    procedure FinishChunk;
    procedure RenderBands(Index: Integer);
    procedure RenderSerial;
    procedure RenderBatch;
  protected
    // Adds the polygon to Polygons and sets the callbacks. False = nothing to render.
    function AddPolygon(var Command: TVPR3Command; const Points: TArrayOfArrayOfFloatPoint;
      const ClipRect: TFloatRect): Boolean; virtual;
    // For Bitmap.Changed
    function GetChangedRect(const Command: TVPR3Command): TRect; virtual;

    property Polygons: TVPR3PolygonList read FPolygons;
  public
    constructor Create; overload; override;
    destructor Destroy; override;

    procedure Flush; override;

    procedure PolyPolygonFS(const Points: TArrayOfArrayOfFloatPoint;
      const ClipRect: TFloatRect); override;

    // Start rendering before EndDraw. Much faster for text and small shapes.
    // False = The bitmap doesn't change before the batch is rendered.
    // Needs the thread pool, see UseThreadPool. If MinParallelPixels is set it's also the
    // smallest amount of work to start with.
    property RenderWhileRecording: Boolean read FRenderWhileRecording write FRenderWhileRecording;
  end;

  TPolygonRenderer32VPR3LCDMT = class(TPolygonRenderer32VPR3MT)
  protected
    function AddPolygon(var Command: TVPR3Command; const Points: TArrayOfArrayOfFloatPoint;
      const ClipRect: TFloatRect): Boolean; override;
    function GetChangedRect(const Command: TVPR3Command): TRect; override;
  end;

  TPolygonRenderer32VPR3LCD2MT = class(TPolygonRenderer32VPR3LCDMT)
  protected
    function AddPolygon(var Command: TVPR3Command; const Points: TArrayOfArrayOfFloatPoint;
      const ClipRect: TFloatRect): Boolean; override;
  end;


//------------------------------------------------------------------------------
//------------------------------------------------------------------------------
//------------------------------------------------------------------------------

implementation

uses
  Types,
  GR32_Blend,
  GR32_LowLevel;

type
  TBitmap32Access = class(TCustomBitmap32);

const
  // Default value of MinParallelPixels
  DefaultMinParallelPixels = 32768;
  // The same for a chunk. Waking the threads too often costs more than it saves.
  DefaultMinChunkPixels = 250000;

  // Rough costs, 1 = a solid pixel
  PointWeight = 64;                     // A vertex
  RowWeight = 64;                       // A row
  CostlyPixelWeight = 4;                // A pixel with a filler or cmMerge

//------------------------------------------------------------------------------

{$if defined(TARGET_x86) and (not defined(FPC))}
  {$define SEPARATE_SSE_ROUNDING}
  {$WARN SYMBOL_PLATFORM OFF} // GetSSERoundMode
{$ifend}

function GetRoundingModes: TRoundingModes;
begin
  Result.FPU := GetRoundMode;
{$if defined(SEPARATE_SSE_ROUNDING)}
  Result.SSE := GetSSERoundMode;
{$else}
  Result.SSE := Result.FPU;
{$ifend}
end;

// All threads must round the same way, or the pixels depend on the thread. A thread can
// start with the wrong mode because SetRoundMode (used by GR32_VPR) also changes the
// default for new threads. No need to restore it, the old mode was the wrong one.
procedure SetRoundingModes(const Modes: TRoundingModes);
begin
  if (GetRoundMode <> Modes.FPU) then
    SetRoundMode(Modes.FPU);
{$if defined(SEPARATE_SSE_ROUNDING)}
  if (GetSSERoundMode <> Modes.SSE) then
    SetSSERoundMode(Modes.SSE);
{$ifend}
end;

//------------------------------------------------------------------------------

// Three values per pixel, and the filter adds a pixel on both sides
function GetChangedRectLCD(const Polygon: TVPR3Polygon; ClipLeft, ClipRight: Integer): TRect;
begin
  Result.Left := Max(Floor(Polygon.Left / 3) - 1, ClipLeft);
  Result.Right := Min(Ceil((Polygon.Left + Polygon.Width) / 3) + 1, ClipRight);
  Result.Top := Polygon.Top;
  Result.Bottom := Polygon.Top + Polygon.Height;
end;


//------------------------------------------------------------------------------
//
//      TPolygonRenderer32VPR3
//
//------------------------------------------------------------------------------
constructor TPolygonRenderer32VPR3.Create;
begin
  inherited Create;
  FRasterizer := TVPR3Rasterizer.Create;
  FPolygons := TVPR3PolygonList.Create;
end;

destructor TPolygonRenderer32VPR3.Destroy;
begin
  FRasterizer.Free;
  FPolygons.Free;
  inherited;
end;

//------------------------------------------------------------------------------

function TPolygonRenderer32VPR3.AddPolygon(const Points: TArrayOfArrayOfFloatPoint; const ClipRect: TFloatRect;
  out Polygon: TVPR3Polygon): Boolean;
begin
  Result := FPolygons.Add(Points, ClipRect, Polygon);
end;

function TPolygonRenderer32VPR3.GetChangedRect(const Polygon: TVPR3Polygon): TRect;
begin
  Result.Left := Polygon.Left;
  Result.Top := Polygon.Top;
  Result.Right := Polygon.Left + Polygon.Width;
  Result.Bottom := Polygon.Top + Polygon.Height;
end;

//------------------------------------------------------------------------------

// The spans of a band. AlphaValues[i] belongs to Values[i].
procedure BlendSpans(Bitmap: TCustomBitmap32; Span: PVPR3Span; SpanCount: Integer; Values: PSingleArray;
  AlphaValues: PColor32Array);
var
  i: Integer;
  Src, Dst: PColor32;
begin
  for i := 0 to SpanCount - 1 do
  begin
    Dst := @Bitmap.Bits[Span.Y * Bitmap.Width + Span.X];
    Src := PColor32(PByte(AlphaValues) + (PByte(Span.Values) - PByte(Values)));
    if (Span.Count < 0) then
      BlendMems(Src^, Dst, -Span.Count)
    else
      BlendLine(Src, Dst, Span.Count);
    Inc(Span);
  end;
end;

procedure TPolygonRenderer32VPR3.RenderSpans(Span: PVPR3Span; SpanCount: Integer; Values: PSingleArray;
  ValueCount: Integer);
var
  AlphaValues: PColor32Array;
begin
  AlphaValues := GetAlphaBuffer(ValueCount * SizeOf(TColor32));
  FillProc(Values, AlphaValues, ValueCount, Color);
  BlendSpans(Bitmap, Span, SpanCount, Values, AlphaValues);
end;

function TPolygonRenderer32VPR3.CanRenderSpans: Boolean;
var
  RenderSpanEvent: TRenderSpanEvent;
begin
  // Don't bypass RenderSpan if a descendant has overridden it
  RenderSpanEvent := GetRenderSpan();
  Result := (TMethod(RenderSpanEvent).Code = @TPolygonRenderer32VPR.RenderSpan) and (Bitmap.CombineMode = cmBlend);
end;

//------------------------------------------------------------------------------

procedure TPolygonRenderer32VPR3.PolyPolygonFS(const Points: TArrayOfArrayOfFloatPoint; const ClipRect: TFloatRect);
var
  Polygon: TVPR3Polygon;
  RenderSpanEvent: TRenderSpanEvent;
  RenderSpansProc: TVPR3SpansProc;
begin
  FPolygons.Clear;
  if (not AddPolygon(Points, ClipRect, Polygon)) then
    Exit;

  if (not Bitmap.MeasuringMode) then
  begin
    UpdateFillProc;
    RenderSpanEvent := GetRenderSpan();
    if (CanRenderSpans) then
      RenderSpansProc := @TPolygonRenderer32VPR3.RenderSpans
    else
      RenderSpansProc := nil;

    if (Filler <> nil) then
      Filler.BeginRendering;
    try

      // Method = procedure with Self as the first parameter
      FRasterizer.RenderPolygon(FPolygons, Polygon,
        TRenderSpanProc(TMethod(RenderSpanEvent).Code), TMethod(RenderSpanEvent).Data,
        RenderSpansProc);

    finally
      if (Filler <> nil) then
        Filler.EndRendering;
    end;
  end;

{$IFDEF CHANGENOTIFICATIONS}
  if (TBitmap32Access(Bitmap).LockUpdateCount = 0) and
    ((Bitmap.MeasuringMode) or (TBitmap32Access(Bitmap).UpdateCount = 0)) then
    Bitmap.Changed(GetChangedRect(Polygon));
{$ENDIF}
end;


//------------------------------------------------------------------------------
//
//      TPolygonRenderer32VPR3LCD
//
//------------------------------------------------------------------------------
class function TPolygonRenderer32VPR3LCD.SoftFilter: Boolean;
begin
  Result := False;
end;

function TPolygonRenderer32VPR3LCD.AddPolygon(const Points: TArrayOfArrayOfFloatPoint; const ClipRect: TFloatRect;
  out Polygon: TVPR3Polygon): Boolean;
begin
  Result := Polygons.Add(Points, GetClipRectLCD(ClipRect, Bitmap.Width, FClipLeft, FClipRight), Polygon, 3);
end;

function TPolygonRenderer32VPR3LCD.GetChangedRect(const Polygon: TVPR3Polygon): TRect;
begin
  Result := GetChangedRectLCD(Polygon, FClipLeft, FClipRight);
end;

function TPolygonRenderer32VPR3LCD.GetRenderSpan: TRenderSpanEvent;
begin
  Result := RenderSpan;
end;

procedure TPolygonRenderer32VPR3LCD.RenderSpan(const Span: TValueSpan; DstY: Integer);
begin
  RenderSpanLCD(Span, PColor32Array(Bitmap.ScanLine[DstY]),
    GetAlphaBuffer(Span.HighX - Span.LowX + 1 + LCDWeightPadding),
    Color, FillMode, SoftFilter, FClipLeft, FClipRight);
end;

//------------------------------------------------------------------------------

class function TPolygonRenderer32VPR3LCD2.SoftFilter: Boolean;
begin
  Result := True;
end;


//------------------------------------------------------------------------------
//
//      TVPR3Worker
//
//------------------------------------------------------------------------------
constructor TVPR3Worker.Create;
begin
  inherited Create;
  FRasterizer := TVPR3Rasterizer.Create;
end;

destructor TVPR3Worker.Destroy;
begin
  FRasterizer.Free;
  FreeMem(FAlphaValues);
  inherited;
end;

function TVPR3Worker.GetAlphaBuffer(Count: Integer): PColor32Array;
begin
  if (Count > FAlphaCapacity) then
  begin
    FreeMem(FAlphaValues);
    FAlphaValues := nil;
    FAlphaCapacity := 0;
    GetMem(FAlphaValues, Count * SizeOf(TColor32));
    FAlphaCapacity := Count;
  end;
  Result := FAlphaValues;
end;

//------------------------------------------------------------------------------

// RenderSpan and FillSpan of TPolygonRenderer32VPR and RenderSpans of
// TPolygonRenderer32VPR3, but with the recorded values.
// Data = TVPR3Worker.
procedure WorkerRenderSpan(Data: Pointer; const Span: TValueSpan; DstY: Integer);
var
  Worker: TVPR3Worker absolute Data;
  Command: PVPR3Command;
  Count: Integer;
  AlphaValues: PColor32Array;
  Dst: PColor32;
begin
  Command := Worker.FCommand;
  Count := Span.HighX - Span.LowX + 1;
  Dst := @Worker.FBitmap.ScanLine[DstY][Span.LowX];

  AlphaValues := Worker.GetAlphaBuffer(Count);
  Command.FillProc(Span.Values, AlphaValues, Count, Command.Color);

  if (Command.Filler <> nil) then
    Command.Filler.FillLine(Dst, Span.LowX, DstY, Count, PColor32(AlphaValues), Command.CombineMode)
  else
  if (Command.CombineMode = cmMerge) then
    MergeLine(PColor32(AlphaValues), Dst, Count)
  else
    BlendLine(PColor32(AlphaValues), Dst, Count);
end;

procedure WorkerRenderSpans(Data: Pointer; Span: PVPR3Span; SpanCount: Integer; Values: PSingleArray;
  ValueCount: Integer);
var
  Worker: TVPR3Worker absolute Data;
  AlphaValues: PColor32Array;
begin
  AlphaValues := Worker.GetAlphaBuffer(ValueCount);
  Worker.FCommand.FillProc(Values, AlphaValues, ValueCount, Worker.FCommand.Color);
  BlendSpans(Worker.FBitmap, Span, SpanCount, Values, AlphaValues);
end;

procedure DoRenderSpanLCD(Worker: TVPR3Worker; const Span: TValueSpan; DstY: Integer; Soft: Boolean);
var
  Command: PVPR3Command;
  Count: Integer;
begin
  Command := Worker.FCommand;
  // Bytes to TColor32s
  Count := (Span.HighX - Span.LowX + 1 + LCDWeightPadding) div SizeOf(TColor32) + 1;
  RenderSpanLCD(Span, PColor32Array(Worker.FBitmap.ScanLine[DstY]), Worker.GetAlphaBuffer(Count),
    Command.Color, Command.FillMode, Soft, Command.ClipLeft, Command.ClipRight);
end;

procedure WorkerRenderSpanLCD(Data: Pointer; const Span: TValueSpan; DstY: Integer);
begin
  DoRenderSpanLCD(TVPR3Worker(Data), Span, DstY, False);
end;

procedure WorkerRenderSpanLCD2(Data: Pointer; const Span: TValueSpan; DstY: Integer);
begin
  DoRenderSpanLCD(TVPR3Worker(Data), Span, DstY, True);
end;


//------------------------------------------------------------------------------
//
//      TPolygonRenderer32VPR3MT
//
//------------------------------------------------------------------------------
constructor TPolygonRenderer32VPR3MT.Create;
begin
  inherited Create;
  FRenderWhileRecording := True;
  FPolygons := TVPR3PolygonList.Create;
  FActivePolygons := TVPR3PolygonList.Create;
  FFillers := TList.Create;
end;

destructor TPolygonRenderer32VPR3MT.Destroy;
var
  i: Integer;
begin
  try
    Flush;
  finally
    for i := 0 to High(FWorkers) do
      FWorkers[i].Free;
    FWorkers := nil;
    FPolygons.Free;
    FActivePolygons.Free;
    FFillers.Free;
    inherited;
  end;
end;

//------------------------------------------------------------------------------

function TPolygonRenderer32VPR3MT.AddPolygon(var Command: TVPR3Command; const Points: TArrayOfArrayOfFloatPoint;
  const ClipRect: TFloatRect): Boolean;
begin
  Command.RenderSpan := WorkerRenderSpan;
  if (Command.Filler = nil) and (Command.CombineMode = cmBlend) then
    Command.RenderSpans := WorkerRenderSpans
  else
    Command.RenderSpans := nil;

  Result := FPolygons.Add(Points, ClipRect, Command.Polygon);
end;

function TPolygonRenderer32VPR3MT.GetChangedRect(const Command: TVPR3Command): TRect;
begin
  Result.Left := Command.Polygon.Left;
  Result.Top := Command.Polygon.Top;
  Result.Right := Command.Polygon.Left + Command.Polygon.Width;
  Result.Bottom := Command.Polygon.Top + Command.Polygon.Height;
end;

//------------------------------------------------------------------------------

procedure TPolygonRenderer32VPR3MT.AddCommand(const Points: TArrayOfArrayOfFloatPoint; const ClipRect: TFloatRect);
var
  Command: PVPR3Command;
  R: TRect;
  Area: Double;
begin
  if (FCount = Length(FCommands)) then
    SetLength(FCommands, Max(64, FCount * 2));
  Command := @FCommands[FCount];

  UpdateFillProc;
  Command.FillProc := FillProc;
  Command.Color := Color;
  Command.Filler := Filler;
  Command.CombineMode := Bitmap.CombineMode;
  Command.FillMode := FillMode;
  if (not AddPolygon(Command^, Points, ClipRect)) then
    Exit;

{$IFDEF CHANGENOTIFICATIONS}
  // Check the update state now, but notify only once, after the batch
  if (TBitmap32Access(Bitmap).LockUpdateCount = 0) and
    ((Bitmap.MeasuringMode) or (TBitmap32Access(Bitmap).UpdateCount = 0)) then
  begin
    R := GetChangedRect(Command^);
    if (Bitmap.MeasuringMode) then
      Bitmap.Changed(R)
    else
    if (FChangedRect.Left >= FChangedRect.Right) then
      FChangedRect := R
    else
      GR32.UnionRect(FChangedRect, FChangedRect, R);
  end;
{$ENDIF}

  // Measuring only
  if (Bitmap.MeasuringMode) then
  begin
    FPolygons.Remove(Command.Polygon);
    Exit;
  end;

  // Guess: Half of the bounding box is covered
  Area := 0.5 * Command.Polygon.Width * Command.Polygon.Height;
  if (not Assigned(Command.RenderSpans)) then
    Area := Area * CostlyPixelWeight;
  FWork := FWork + PointWeight * Command.Polygon.PointCount + RowWeight * Command.Polygon.Height + Area;

  FMaxWidth := Max(FMaxWidth, Command.Polygon.Width);
  Inc(FCount);
end;

//------------------------------------------------------------------------------

procedure TPolygonRenderer32VPR3MT.PolyPolygonFS(const Points: TArrayOfArrayOfFloatPoint; const ClipRect: TFloatRect);
var
  PointCount: Integer;
begin
  AddCommand(Points, ClipRect);

  if (FRenderWhileRecording) and (FBatchLevel > 0) and (FCount > 0) then
    StartChunk;

  // No BeginDraw: Batch of one
  PointCount := FPolygons.PointCount + FActivePolygons.PointCount;
  if (FBatchLevel = 0) or (FCount >= MaxBatchSize) or
    ((MaxMemory > 0) and (PointCount div (1024 * 1024 div SizeOf(TFloatPoint)) >= MaxMemory)) then
    Flush;
end;

//------------------------------------------------------------------------------

// Each filler is only started once per batch, even if it's used in several chunks
procedure TPolygonRenderer32VPR3MT.BeginFillers;
var
  i: Integer;
  Filler, Previous: TCustomPolygonFiller;
begin
  Previous := nil;
  for i := 0 to FCount - 1 do
  begin
    // Usually nil or the same as the previous one
    Filler := FCommands[i].Filler;
    if (Filler <> nil) and (Filler <> Previous) and (FFillers.IndexOf(Filler) = -1) then
    begin
      Filler.BeginRendering;
      FFillers.Add(Filler);
    end;
    Previous := Filler;
  end;
end;

procedure TPolygonRenderer32VPR3MT.EndFillers;
var
  i: Integer;
begin
  try
    for i := 0 to FFillers.Count - 1 do
      TCustomPolygonFiller(FFillers[i]).EndRendering;
  finally
    FFillers.Clear;
  end;
end;

//------------------------------------------------------------------------------

// List the commands of each band
procedure TPolygonRenderer32VPR3MT.BuildBands;
var
  i, Band, Top, Bottom: Integer;
  FirstBand, LastBand: Integer;
begin
  FBandSize := EnsureRange(BandHeight, 1, VPR3BandHeight);

  Top := MaxInt;
  Bottom := -MaxInt;
  for i := 0 to FCount - 1 do
  begin
    Top := Min(Top, FCommands[i].Polygon.Top);
    Bottom := Max(Bottom, FCommands[i].Polygon.Top + FCommands[i].Polygon.Height);
  end;
  FBandTop := Top;
  FBandCount := (Bottom - FBandTop + FBandSize - 1) div FBandSize;

  // Counting sort, keeps the drawing order. Count in FBandStart[Band + 2], insert at
  // FBandStart[Band + 1], which ends up as the start of the next band.
  if (Length(FBandStart) < FBandCount + 2) then
    SetLength(FBandStart, FBandCount + 2);
  FillLongWord(FBandStart[0], FBandCount + 2, 0);

  for i := 0 to FCount - 1 do
  begin
    FirstBand := (FCommands[i].Polygon.Top - FBandTop) div FBandSize;
    LastBand := (FCommands[i].Polygon.Top + FCommands[i].Polygon.Height - 1 - FBandTop) div FBandSize;
    for Band := FirstBand to LastBand do
      Inc(FBandStart[Band + 2]);
  end;

  for Band := 2 to FBandCount + 1 do
    Inc(FBandStart[Band], FBandStart[Band - 1]);

  if (Length(FBandItems) < FBandStart[FBandCount + 1]) then
    SetLength(FBandItems, FBandStart[FBandCount + 1]);

  for i := 0 to FCount - 1 do
  begin
    FirstBand := (FCommands[i].Polygon.Top - FBandTop) div FBandSize;
    LastBand := (FCommands[i].Polygon.Top + FCommands[i].Polygon.Height - 1 - FBandTop) div FBandSize;
    for Band := FirstBand to LastBand do
    begin
      FBandItems[FBandStart[Band + 1]] := i;
      Inc(FBandStart[Band + 1]);
    end;
  end;
end;

//------------------------------------------------------------------------------

// Workers are kept between batches
procedure TPolygonRenderer32VPR3MT.PrepareWorkers(Count: Integer);
var
  i: Integer;
begin
  i := Length(FWorkers);
  if (i < Count) then
    SetLength(FWorkers, Count);
  while (i < Count) do
  begin
    FWorkers[i] := TVPR3Worker.Create;
    Inc(i);
  end;
  for i := 0 to Count - 1 do
    FWorkers[i].FBitmap := Bitmap;

  // Allocate the buffers here. If all threads did it at the same time the memory manager
  // would put them to sleep (Sleep(1)), which takes much longer than the rendering.
  if (Count > 1) then
    for i := 0 to Count - 1 do
    begin
      FWorkers[i].FRasterizer.Reserve(FMaxWidth, FBandSize);
      FWorkers[i].GetAlphaBuffer(FWorkers[i].FRasterizer.MaxValueCount + LCDWeightPadding);
    end;
end;

// MinParallelPixels, or the default value if it hasn't been set
function TPolygonRenderer32VPR3MT.EnoughWork(DefaultPixels: Integer): Boolean;
begin
  if (MinParallelPixels >= 0) then
    DefaultPixels := MinParallelPixels;
  Result := (FWork >= DefaultPixels);
end;

// Pass the recorded polygons to RenderBands, and start a new list
procedure TPolygonRenderer32VPR3MT.ActivateList;
var
  Polygons: TVPR3PolygonList;
  Commands: TVPR3Commands;
begin
  Polygons := FPolygons;
  FPolygons := FActivePolygons;
  FActivePolygons := Polygons;

  Commands := FCommands;
  FCommands := FActiveCommands;
  FActiveCommands := Commands;

  FCount := 0;
  FWork := 0;
  FNextBand := 0;
  FRounding := GetRoundingModes;
end;

//------------------------------------------------------------------------------

// Runs in all threads, until there are no more bands
procedure TPolygonRenderer32VPR3MT.RenderBands(Index: Integer);
var
  Worker: TVPR3Worker;
  Command: PVPR3Command;
  Band, i, Y: Integer;
begin
  SetRoundingModes(FRounding);
  Worker := FWorkers[Index];

  Band := AtomicAdd(FNextBand, 1) - 1;
  while (Band < FBandCount) do
  begin
    Y := FBandTop + Band * FBandSize;
    for i := FBandStart[Band] to FBandStart[Band + 1] - 1 do
    begin
      Command := @FActiveCommands[FBandItems[i]];
      Worker.FCommand := Command;
      Worker.FRasterizer.RenderRows(FActivePolygons, Command.Polygon, Y, Y + FBandSize - 1,
        Command.RenderSpan, Worker, Command.RenderSpans);
    end;
    Band := AtomicAdd(FNextBand, 1) - 1;
  end;
end;

// Single thread, one polygon at a time
procedure TPolygonRenderer32VPR3MT.RenderSerial;
var
  Worker: TVPR3Worker;
  Command: PVPR3Command;
  i: Integer;
begin
  Worker := FWorkers[0];
  for i := 0 to FCount - 1 do
  begin
    Command := @FCommands[i];
    Worker.FCommand := Command;
    Worker.FRasterizer.RenderPolygon(FPolygons, Command.Polygon, Command.RenderSpan, Worker, Command.RenderSpans);
  end;
end;

//------------------------------------------------------------------------------

// Let the threads render the recorded polygons, if they have nothing else to do
procedure TPolygonRenderer32VPR3MT.StartChunk;
var
  ThreadCount: Integer;
begin
  if (not EnoughWork(DefaultMinChunkPixels)) then
    Exit;

  if (FChunkActive) then
  begin
    // The chunks must be rendered one after the other. Keep recording.
    if (FNextBand < FBandCount) or (WorkersActive) then
      Exit;
    FinishChunk;
  end;

  ThreadCount := GetEffectiveThreadCount;
  if (ThreadCount < 2) or (not AcquireWorkers(ThreadCount)) then
    Exit;
  try
    BeginFillers;
    BuildBands;
    // Don't wake more threads than there are bands. This thread is busy recording.
    ThreadCount := Min(ThreadCount, FBandCount + 1);
    PrepareWorkers(ThreadCount);
  except
    ReleaseWorkers;
    raise;
  end;

  ActivateList;
  FChunkActive := True;
  StartWorkers(ThreadCount, RenderBands);
end;

// Help with the remaining bands, and wait for the other threads. Raises the exception if
// one of them failed.
procedure TPolygonRenderer32VPR3MT.FinishChunk;
begin
  if (not FChunkActive) then
    Exit;

  FChunkActive := False;
  try
    FinishWorkers;
  finally
    FActivePolygons.Clear;
  end;
end;

//------------------------------------------------------------------------------

procedure TPolygonRenderer32VPR3MT.RenderBatch;
var
  ThreadCount: Integer;
begin
  // Not worth it for small batches
  ThreadCount := 1;
  if (EnoughWork(DefaultMinParallelPixels)) then
    ThreadCount := GetEffectiveThreadCount;

  if (ThreadCount > 1) then
  begin
    BuildBands;
    ThreadCount := Min(ThreadCount, FBandCount);
  end;

  PrepareWorkers(ThreadCount);

  if (ThreadCount > 1) then
  begin
    ActivateList;
    RunWorkers(ThreadCount, RenderBands);
  end else
    RenderSerial;
end;

procedure TPolygonRenderer32VPR3MT.Flush;
var
  R: TRect;
begin
  if (FCount = 0) and (not FChunkActive) then
    Exit;

  R := FChangedRect;
  try
    FinishChunk;

    if (FCount > 0) then
    begin
      BeginFillers;
      RenderBatch;
    end;

  finally
    // Reset, also after an exception
    FCount := 0;
    FWork := 0;
    FPolygons.Clear;
    FActivePolygons.Clear;
    FillChar(FChangedRect, SizeOf(FChangedRect), 0);
    EndFillers;
  end;

  if (R.Left < R.Right) then
    Bitmap.Changed(R);
end;


//------------------------------------------------------------------------------
//
//      TPolygonRenderer32VPR3LCDMT
//
//------------------------------------------------------------------------------
function TPolygonRenderer32VPR3LCDMT.AddPolygon(var Command: TVPR3Command; const Points: TArrayOfArrayOfFloatPoint;
  const ClipRect: TFloatRect): Boolean;
var
  R: TFloatRect;
begin
  Command.Filler := nil;
  Command.RenderSpan := WorkerRenderSpanLCD;
  Command.RenderSpans := nil;
  R := GetClipRectLCD(ClipRect, Bitmap.Width, Command.ClipLeft, Command.ClipRight);
  Result := Polygons.Add(Points, R, Command.Polygon, 3);
end;

function TPolygonRenderer32VPR3LCDMT.GetChangedRect(const Command: TVPR3Command): TRect;
begin
  Result := GetChangedRectLCD(Command.Polygon, Command.ClipLeft, Command.ClipRight);
end;

//------------------------------------------------------------------------------

function TPolygonRenderer32VPR3LCD2MT.AddPolygon(var Command: TVPR3Command; const Points: TArrayOfArrayOfFloatPoint;
  const ClipRect: TFloatRect): Boolean;
begin
  Result := inherited AddPolygon(Command, Points, ClipRect);
  Command.RenderSpan := WorkerRenderSpanLCD2;
end;

//------------------------------------------------------------------------------

initialization
  RegisterPolygonRenderer(TPolygonRenderer32VPR3);
  RegisterPolygonRenderer(TPolygonRenderer32VPR3LCD);
  RegisterPolygonRenderer(TPolygonRenderer32VPR3LCD2);
  RegisterPolygonRenderer(TPolygonRenderer32VPR3MT);
  RegisterPolygonRenderer(TPolygonRenderer32VPR3LCDMT);
  RegisterPolygonRenderer(TPolygonRenderer32VPR3LCD2MT);

end.
