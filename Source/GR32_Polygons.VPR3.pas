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
  GR32_LowLevel,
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
//   4) The threads don't wait for EndDraw. As soon as there is enough to do, the polygons
//      recorded so far (a chunk) are passed to them, and the next ones are recorded in
//      another chunk. See RenderWhileRecording.
//
//   5) The threads don't wait for each other either. Each band has its own position in the
//      list of chunks. A thread takes the band with the most work that nobody else renders,
//      and continues there. So one slow band doesn't hold up the others.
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

  // Bands of a command
  TVPR3BandRange = record
    First, Last: Integer;
    Work: Single;                       // Estimate, in pixels
  end;

  // Polygons that are passed to the threads together
  TVPR3Chunk = class
  private
    FPolygons: TVPR3PolygonList;
    FCommands: array of TVPR3Command;
    FBandRanges: array of TVPR3BandRange;
    FCount: Integer;
    FWork: Double;
    FNumber: Integer;                   // See FSequences
    FFirstBand, FLastBand: Integer;
    // i = Band - FFirstBand
    FBandStart: array of Integer;       // FBandItems[FBandStart[i]..FBandStart[i+1]-1]
    FBandItems: array of Integer;       // Command indices, in drawing order
    FPrevious: array of Integer;        // Previous chunk with something in the same band
{$HINTS OFF}
    FPadding1: array[0..63] of Byte;    // False sharing
{$HINTS ON}
    FBandsLeft: Integer;                // Bands that haven't been rendered yet
{$HINTS OFF}
    FPadding2: array[0..63] of Byte;
{$HINTS ON}
  public
    constructor Create;
    destructor Destroy; override;
    procedure Clear;
    procedure BuildBands;
    function Memory: Integer;
  end;

  TVPR3BandProgress = record
    Last: Integer;                      // Number of a chunk, 0 = none
    Work: Single;                       // Sum of all chunks up to this one
  end;

  TVPR3BandState = record
    Rendered: TVPR3BandProgress;
    Locked: Integer;                    // <> 0: A thread renders this band
    Padding: Integer;
  end;

  // One per thread
  TVPR3Worker = class
  private
    FRasterizer: TVPR3Rasterizer;
    FBitmap: TCustomBitmap32;
    FCommand: PVPR3Command;             // Current command
    FAlphaValues: PColor32Array;
    FAlphaCapacity: Integer;
    FNextBand: Integer;                 // Where TakeBand continues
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
    FChunk: TVPR3Chunk;                 // Being recorded
    FPolygons: TVPR3PolygonList;        // FChunk.FPolygons
    FChunks: array of TVPR3Chunk;       // All of them
    FCount: Integer;                    // Polygons in this batch
    FFillers: TList;                    // Fillers in use until the end of the batch
    FChangedRect: TRect;                // For Bitmap.Changed after the batch
    FWorkers: array of TVPR3Worker;
    FJobActive: Boolean;                // The threads are rendering
    FJobThreads: Integer;
    FRounding: TRoundingModes;          // From the thread that started the job

    // The chunks are numbered from 1
    FSequence: Integer;                 // The last one
    FSequences: array[0..255] of TVPR3Chunk; // Number and 255
    FBandSize: Integer;
    FBandShift: Integer;                // Log2(FBandSize), -1 = not a power of two
    FBandOffset: Integer;               // Rows of band 0 above the bitmap
    FFirstBand, FLastBand: Integer;     // Bands in use
    FRecorded: array of TVPR3BandProgress; // Only used by the recording thread
    FPublished: array of TVPR3BandProgress; // The same, for the threads
    FBands: array of TVPR3BandState;
    FBusy: Integer;                     // Threads that are rendering

    procedure AddCommand(const Points: TArrayOfArrayOfFloatPoint; const ClipRect: TFloatRect);
    procedure EndFillers;
    procedure BeginBatch(Top: Integer);
    procedure NextChunk;
    procedure PrepareWorkers(Count: Integer);
    function EnoughWork(DefaultPixels: Integer): Boolean;
    procedure StartJob;
    procedure Publish;
    function TakeBand(Worker: TVPR3Worker; out Band: Integer): Boolean;
    procedure RenderChunks(Worker: TVPR3Worker; Band, Last: Integer);
    procedure RenderBand(Worker: TVPR3Worker; Band: Integer);
    procedure RenderBands(Index: Integer);
    procedure Help;
    procedure RenderSerial;
    procedure Reset;
  protected
    // Adds the polygon to Polygons and sets the callbacks. False = nothing to render.
    function AddPolygon(var Command: TVPR3Command; const Points: TArrayOfArrayOfFloatPoint;
      const ClipRect: TFloatRect): Boolean; virtual;
    // For Bitmap.Changed
    function GetChangedRect(const Command: TVPR3Command): TRect; virtual;
    // Of a polygon, in the coordinates of the rasterizer
    function GetMaxWidth: Integer; virtual;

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
    function GetMaxWidth: Integer; override;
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
  GR32_Blend;

type
  TBitmap32Access = class(TCustomBitmap32);

const
  // Default value of MinParallelPixels
  DefaultMinParallelPixels = 32768;
  // The same for a chunk. Waking the threads too often costs more than it saves.
  DefaultMinChunkPixels = 250000;
  // If none of the threads is waiting for work. Larger chunks take less time.
  DefaultBusyChunkPixels = 1000000;

  // Bands that TakeBand compares. Looking at all of them takes too long if there are many.
  MaxTakeBands = 64;

  // All chunks together, in bytes
  MaxChunkMemory = 16 * 1024 * 1024;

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
// Only for solid colors with MakeAlphaNonZeroUP, it rounds alpha * coverage
procedure CheckThinRows(var Polygon: TVPR3Polygon; const FillProc: TFillProc; Color: TColor32);
begin
  if (@FillProc = @MakeAlphaNonZeroUP) then
    SetThinScale(Polygon, Color shr 24);
end;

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
    CheckThinRows(Polygon, FillProc, Color);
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
constructor TVPR3Chunk.Create;
begin
  inherited Create;
  FPolygons := TVPR3PolygonList.Create;
end;

destructor TVPR3Chunk.Destroy;
begin
  FPolygons.Free;
  inherited;
end;

procedure TVPR3Chunk.Clear;
begin
  FPolygons.Clear;
  FCount := 0;
  FWork := 0;
  FFirstBand := MaxInt;
  FLastBand := -1;
  FBandsLeft := 0;
end;

// Approximately
function TVPR3Chunk.Memory: Integer;
begin
  Result := FPolygons.PointCapacity * SizeOf(TFloatPoint) + Length(FCommands) * SizeOf(TVPR3Command);
end;

// List the commands of each band
procedure TVPR3Chunk.BuildBands;
var
  i, Band, Count: Integer;
begin
  Count := FLastBand - FFirstBand + 1;

  // Counting sort, keeps the drawing order. Count in FBandStart[Band + 2], insert at
  // FBandStart[Band + 1], which ends up as the start of the next band.
  if (Length(FBandStart) < Count + 2) then
  begin
    SetLength(FBandStart, Count + 2);
    SetLength(FPrevious, Count);
  end;
  FillLongWord(FBandStart[0], Count + 2, 0);

  for i := 0 to FCount - 1 do
    for Band := FBandRanges[i].First - FFirstBand to FBandRanges[i].Last - FFirstBand do
      Inc(FBandStart[Band + 2]);

  for Band := 2 to Count + 1 do
    Inc(FBandStart[Band], FBandStart[Band - 1]);

  if (Length(FBandItems) < FBandStart[Count + 1]) then
    SetLength(FBandItems, FBandStart[Count + 1]);

  for i := 0 to FCount - 1 do
    for Band := FBandRanges[i].First - FFirstBand to FBandRanges[i].Last - FFirstBand do
    begin
      FBandItems[FBandStart[Band + 1]] := i;
      Inc(FBandStart[Band + 1]);
    end;
end;

//------------------------------------------------------------------------------

constructor TPolygonRenderer32VPR3MT.Create;
begin
  inherited Create;
  FRenderWhileRecording := True;
  FFillers := TList.Create;
  FFirstBand := MaxInt;
  FLastBand := -1;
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
    for i := 0 to High(FChunks) do
      FChunks[i].Free;
    FChunks := nil;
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

// Top is the first row of the first polygon. One of the bands starts there, so a single
// polygon doesn't need more bands than necessary.
procedure TPolygonRenderer32VPR3MT.BeginBatch(Top: Integer);
var
  BandCount: Integer;
begin
  FBandSize := EnsureRange(BandHeight, 1, VPR3BandHeight);
  FBandOffset := (FBandSize - Top mod FBandSize) mod FBandSize;
  FBandShift := 5;
  while (FBandShift >= 0) and (1 shl FBandShift <> FBandSize) do
    Dec(FBandShift);

  // All zero between batches
  BandCount := (Bitmap.Height + FBandOffset + FBandSize - 1) div FBandSize;
  if (Length(FBands) < BandCount) then
  begin
    SetLength(FRecorded, BandCount);
    SetLength(FPublished, BandCount);
    SetLength(FBands, BandCount);
  end;
end;

// Find a chunk that has been rendered, or add a new one
procedure TPolygonRenderer32VPR3MT.NextChunk;
var
  i, Memory, Limit: Integer;
begin
  Limit := MaxChunkMemory;
  if (MaxMemory > 0) and (MaxMemory < Limit div (1024 * 1024)) then
    Limit := MaxMemory * 1024 * 1024;

  while (FChunk = nil) do
  begin
    Memory := 0;
    for i := 0 to High(FChunks) do
    begin
      if (VolatileRead(FChunks[i].FBandsLeft) = 0) then
      begin
        FChunk := FChunks[i];
        break;
      end;
      Inc(Memory, FChunks[i].Memory);
    end;

    if (FChunk = nil) then
      // Too much memory? Then help the threads until they have completed a chunk.
      if (Memory >= Limit) then
        Help
      else
      begin
        SetLength(FChunks, Length(FChunks) + 1);
        FChunk := TVPR3Chunk.Create;
        FChunks[High(FChunks)] := FChunk;
      end;
  end;

  FChunk.Clear;
  FPolygons := FChunk.FPolygons;
end;

procedure TPolygonRenderer32VPR3MT.AddCommand(const Points: TArrayOfArrayOfFloatPoint; const ClipRect: TFloatRect);
var
  Command: PVPR3Command;
  R: TRect;
  Work: Double;
  Range: ^TVPR3BandRange;
begin
  if (FChunk = nil) then
    NextChunk;
  if (FChunk.FCount = Length(FChunk.FCommands)) then
  begin
    SetLength(FChunk.FCommands, Max(64, FChunk.FCount * 2));
    SetLength(FChunk.FBandRanges, Length(FChunk.FCommands));
  end;
  Command := @FChunk.FCommands[FChunk.FCount];

  UpdateFillProc;
  Command.FillProc := FillProc;
  Command.Color := Color;
  Command.Filler := Filler;
  Command.CombineMode := Bitmap.CombineMode;
  Command.FillMode := FillMode;
  if (not AddPolygon(Command^, Points, ClipRect)) then
    Exit;
  CheckThinRows(Command.Polygon, Command.FillProc, Color);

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

  // Each filler is only started once per batch
  if (Command.Filler <> nil) and (FFillers.IndexOf(Command.Filler) = -1) then
  begin
    Command.Filler.BeginRendering;
    FFillers.Add(Command.Filler);
  end;

  // Guess: Half of the bounding box is covered
  Work := 0.5 * Command.Polygon.Width * Command.Polygon.Height;
  if (not Assigned(Command.RenderSpans)) then
    Work := Work * CostlyPixelWeight;
  Work := Work + PointWeight * Command.Polygon.PointCount + RowWeight * Command.Polygon.Height;
  FChunk.FWork := FChunk.FWork + Work;

  if (FCount = 0) then
    BeginBatch(Command.Polygon.Top);
  Range := @FChunk.FBandRanges[FChunk.FCount];
  Range.First := Command.Polygon.Top + FBandOffset;
  Range.Last := Range.First + Command.Polygon.Height - 1;
  // DIV is slow
  if (FBandShift >= 0) then
  begin
    Range.First := Range.First shr FBandShift;
    Range.Last := Range.Last shr FBandShift;
  end else
  begin
    Range.First := Range.First div FBandSize;
    Range.Last := Range.Last div FBandSize;
  end;
  Range.Work := Work;
  if (Range.First < FChunk.FFirstBand) then
    FChunk.FFirstBand := Range.First;
  if (Range.Last > FChunk.FLastBand) then
    FChunk.FLastBand := Range.Last;

  Inc(FChunk.FCount);
  Inc(FCount);
end;

//------------------------------------------------------------------------------

procedure TPolygonRenderer32VPR3MT.PolyPolygonFS(const Points: TArrayOfArrayOfFloatPoint; const ClipRect: TFloatRect);
begin
  AddCommand(Points, ClipRect);

  // Small chunks only if a thread has nothing to do
  if (FRenderWhileRecording) and (FBatchLevel > 0) and (EnoughWork(DefaultMinChunkPixels)) and
    ((not FJobActive) or (FBusy < FJobThreads - 1) or (FChunk.FWork >= DefaultBusyChunkPixels)) then
  begin
    if (not FJobActive) then
      StartJob;
    if (FJobActive) then
      Publish;
  end;

  // No BeginDraw: Batch of one
  if (FBatchLevel = 0) or (FCount >= MaxBatchSize) or
    ((MaxMemory > 0) and (FChunk <> nil) and
    (FPolygons.PointCount div (1024 * 1024 div SizeOf(TFloatPoint)) >= MaxMemory)) then
    Flush;
end;

//------------------------------------------------------------------------------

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

// Of a polygon, for the buffers
function TPolygonRenderer32VPR3MT.GetMaxWidth: Integer;
begin
  Result := Bitmap.Width;
end;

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
      FWorkers[i].FRasterizer.Reserve(GetMaxWidth, FBandSize);
      FWorkers[i].GetAlphaBuffer(FWorkers[i].FRasterizer.MaxValueCount + LCDWeightPadding);
    end;
  FRounding := GetRoundingModes;
end;

// In the current chunk. MinParallelPixels, or the default value if it hasn't been set.
function TPolygonRenderer32VPR3MT.EnoughWork(DefaultPixels: Integer): Boolean;
begin
  if (MinParallelPixels >= 0) then
    DefaultPixels := MinParallelPixels;
  Result := (FChunk <> nil) and (FChunk.FCount > 0) and (FChunk.FWork >= DefaultPixels);
end;

//------------------------------------------------------------------------------

procedure TPolygonRenderer32VPR3MT.StartJob;
var
  ThreadCount: Integer;
begin
  ThreadCount := GetEffectiveThreadCount;
  if (ThreadCount < 2) or (not AcquireWorkers(ThreadCount)) then
    Exit;
  try
    PrepareWorkers(ThreadCount);
  except
    ReleaseWorkers;
    raise;
  end;

  FJobThreads := ThreadCount;
  FJobActive := True;
  StartWorkers(ThreadCount, RenderBands);
end;

// Pass the current chunk to the threads
procedure TPolygonRenderer32VPR3MT.Publish;
var
  Chunk: TVPR3Chunk;
  i, Band, Sequence: Integer;
  Work: Single;
begin
  // Its position in FSequences can still be used by a chunk that isn't finished
  Sequence := FSequence + 1;
  if (Sequence > Length(FSequences)) then
  begin
    Chunk := FSequences[Sequence and High(FSequences)];
    // Another number: It was finished long ago and is in use again
    while (Chunk.FNumber = Sequence - Length(FSequences)) and (VolatileRead(Chunk.FBandsLeft) <> 0) do
      Help;
  end;

  Chunk := FChunk;
  Chunk.FNumber := Sequence;
  Chunk.BuildBands;
  for i := 0 to Chunk.FCount - 1 do
  begin
    Work := Chunk.FBandRanges[i].Work / (Chunk.FBandRanges[i].Last - Chunk.FBandRanges[i].First + 1);
    for Band := Chunk.FBandRanges[i].First to Chunk.FBandRanges[i].Last do
      FRecorded[Band].Work := FRecorded[Band].Work + Work;
  end;

  FSequence := Sequence;
  FSequences[Sequence and High(FSequences)] := Chunk;

  for Band := Chunk.FFirstBand to Chunk.FLastBand do
  begin
    i := Band - Chunk.FFirstBand;
    if (Chunk.FBandStart[i] < Chunk.FBandStart[i + 1]) then
    begin
      Chunk.FPrevious[i] := FRecorded[Band].Last;
      FRecorded[Band].Last := Sequence;
      Inc(Chunk.FBandsLeft);
    end;
  end;
  FFirstBand := Min(FFirstBand, Chunk.FFirstBand);
  FLastBand := Max(FLastBand, Chunk.FLastBand);
  FChunk := nil;
  FPolygons := nil;

  // From now on the threads can render it
  for Band := Chunk.FFirstBand to Chunk.FLastBand do
    if (FRecorded[Band].Last = Sequence) then
    begin
      FPublished[Band].Work := FRecorded[Band].Work;
      FPublished[Band].Last := Sequence;
    end;

  if (FJobActive) then
    NotifyWorkers(FJobThreads);
end;

//------------------------------------------------------------------------------

// The band with the most work, but not if another thread renders it. Only compares the next
// MaxTakeBands bands, more if none of them has any work.
function TPolygonRenderer32VPR3MT.TakeBand(Worker: TVPR3Worker; out Band: Integer): Boolean;
var
  i, Count, First, Last: Integer;
  Work, MaxWork: Single;
begin
  repeat
    Band := -1;
    MaxWork := -1;
    First := FFirstBand;
    Last := FLastBand;
    i := Worker.FNextBand;
    for Count := 1 to Last - First + 1 do
    begin
      if (i < First) or (i > Last) then
        i := First;
      if (FPublished[i].Last <> FBands[i].Rendered.Last) and (FBands[i].Locked = 0) then
      begin
        Work := FPublished[i].Work - FBands[i].Rendered.Work;
        if (Work > MaxWork) or (Band < 0) then
        begin
          MaxWork := Work;
          Band := i;
        end;
      end;
      if (Count >= MaxTakeBands) and (Band >= 0) then
        break;
      Inc(i);
    end;
    if (Band < 0) then
      Exit(False);
    Worker.FNextBand := Band + 1;
  until (AtomicCompareExchange(FBands[Band].Locked, 1, 0) = 0);
  Result := True;
end;

// Render the chunks up to Last in one of the bands. A chunk is finished when all of its
// bands have been rendered, and can be used again. So only access those with something to
// do in this band.
procedure TPolygonRenderer32VPR3MT.RenderChunks(Worker: TVPR3Worker; Band, Last: Integer);
var
  Chunk: TVPR3Chunk;
  Command: PVPR3Command;
  i, Y, Previous: Integer;
begin
  Chunk := FSequences[Last and High(FSequences)];
  try
    // Drawing order
    Previous := Chunk.FPrevious[Band - Chunk.FFirstBand];
    if (Previous <> FBands[Band].Rendered.Last) then
      RenderChunks(Worker, Band, Previous);

    Y := Band * FBandSize - FBandOffset;
    for i := Chunk.FBandStart[Band - Chunk.FFirstBand] to Chunk.FBandStart[Band - Chunk.FFirstBand + 1] - 1 do
    begin
      Command := @Chunk.FCommands[Chunk.FBandItems[i]];
      Worker.FCommand := Command;
      Worker.FRasterizer.RenderRows(Chunk.FPolygons, Command.Polygon, Y, Y + FBandSize - 1,
        Command.RenderSpan, Worker, Command.RenderSpans);
    end;
  finally
    AtomicAdd(Chunk.FBandsLeft, -1);
  end;
end;

procedure TPolygonRenderer32VPR3MT.RenderBand(Worker: TVPR3Worker; Band: Integer);
var
  Last: Integer;
  Work: Single;
begin
  try
    Last := VolatileRead(FPublished[Band].Last);
    while (Last <> FBands[Band].Rendered.Last) do
    begin
      Work := FPublished[Band].Work;
      try
        RenderChunks(Worker, Band, Last);
      finally
        FBands[Band].Rendered.Work := Work;
        FBands[Band].Rendered.Last := Last;
      end;
      Last := VolatileRead(FPublished[Band].Last);
    end;
  finally
    AtomicAdd(FBands[Band].Locked, -1);
  end;
end;

// Runs in all threads, until there is nothing left. They come back after Publish.
procedure TPolygonRenderer32VPR3MT.RenderBands(Index: Integer);
var
  Band: Integer;
begin
  SetRoundingModes(FRounding);
  AtomicAdd(FBusy, 1);
  try
    while (TakeBand(FWorkers[Index], Band)) do
      RenderBand(FWorkers[Index], Band);
  finally
    AtomicAdd(FBusy, -1);
  end;
end;

// The recording thread has to wait, so it renders one of the bands
procedure TPolygonRenderer32VPR3MT.Help;
var
  Band: Integer;
begin
  if (TakeBand(FWorkers[0], Band)) then
    RenderBand(FWorkers[0], Band)
  else
    TThread.Yield;
end;

// Single thread, one polygon at a time
procedure TPolygonRenderer32VPR3MT.RenderSerial;
var
  Worker: TVPR3Worker;
  Command: PVPR3Command;
  i: Integer;
begin
  Worker := FWorkers[0];
  for i := 0 to FChunk.FCount - 1 do
  begin
    Command := @FChunk.FCommands[i];
    Worker.FCommand := Command;
    Worker.FRasterizer.RenderPolygon(FPolygons, Command.Polygon, Command.RenderSpan, Worker, Command.RenderSpans);
  end;
end;

//------------------------------------------------------------------------------

// Also after an exception
procedure TPolygonRenderer32VPR3MT.Reset;
var
  i, Memory: Integer;
begin
  FCount := 0;
  FSequence := 0;
  FChunk := nil;
  FPolygons := nil;
  for i := FFirstBand to FLastBand do
  begin
    FRecorded[i].Last := 0;
    FRecorded[i].Work := 0;
    FPublished[i] := FRecorded[i];
    FBands[i].Rendered := FRecorded[i];
  end;
  FFirstBand := MaxInt;
  FLastBand := -1;

  // Don't hold on to too much memory
  Memory := 0;
  for i := 0 to High(FChunks) do
  begin
    FChunks[i].Clear;
    Inc(Memory, FChunks[i].Memory);
  end;
  while (Length(FChunks) > 1) and (Memory > MaxChunkMemory) do
  begin
    i := High(FChunks);
    Dec(Memory, FChunks[i].Memory);
    FChunks[i].Free;
    SetLength(FChunks, i);
  end;
end;

procedure TPolygonRenderer32VPR3MT.Flush;
var
  R: TRect;
  ThreadCount: Integer;
begin
  if (FCount = 0) then
    Exit;

  R := FChangedRect;
  try
    if (FJobActive) then
    begin
      try
        if (FChunk <> nil) and (FChunk.FCount > 0) then
          Publish;
      finally
        FJobActive := False;
        FinishWorkers;
      end;
    end else
    begin
      // Not worth it for small batches
      ThreadCount := 1;
      if (EnoughWork(DefaultMinParallelPixels)) then
        ThreadCount := Min(GetEffectiveThreadCount, FChunk.FLastBand - FChunk.FFirstBand + 1);
      PrepareWorkers(ThreadCount);
      if (ThreadCount > 1) then
      begin
        Publish;
        RunWorkers(ThreadCount, RenderBands);
      end else
        RenderSerial;
    end;

  finally
    Reset;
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
function TPolygonRenderer32VPR3LCDMT.GetMaxWidth: Integer;
var
  R: TFloatRect;
  Left, Right: Integer;
begin
  R := GetClipRectLCD(FloatRect(Bitmap.BoundsRect), Bitmap.Width, Left, Right);
  Result := Ceil(R.Right) - Floor(R.Left);
end;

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
