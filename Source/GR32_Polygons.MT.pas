unit GR32_Polygons.MT;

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
 * The Original Code is Multi-threaded VPR Polygon Renderer for Graphics32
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

{$if (not defined(FPC)) and (CompilerVersion >= 28.0)}
  {$define USE_PPL} // Parallel Programming Library (TParallel) was introduced in Delphi XE7
{$ifend}

{$if (not defined(FPC))}
  {$define USE_THREAD_POOL} // Use our own pool (TVPRThreadPool)
{$ifend}

{$if (not defined(PUREPASCAL)) and (defined(TARGET_x86) or defined(TARGET_x64))}
  {$define ROUNDING_ASM} // Set the rounding mode of the current thread only
{$ifend}

uses
  Classes,
  SyncObjs,
  GR32,
  GR32_Polygons,
  GR32_VPR;

//------------------------------------------------------------------------------
//
//      TPolygonRenderer32VPRMT
//
//------------------------------------------------------------------------------
// Multi-threaded VPR polygon renderer.
//
// Without BeginDraw/EndDraw each polygon is rendered immediately, exactly like
// TPolygonRenderer32VPR
//
// Between BeginDraw and EndDraw the polygons are only recorded. EndDraw (or
// Flush) then renders them using multiple threads:
//
//   1) The polygons are divided into scanlines, in parallel
//
//   2) The bitmap is divided into horizontal bands which are rendered in
//      parallel. Within a band the polygons are rendered in the order they were
//      drawn, so the result is the same as without batching
//
// While a batch is active:
//
// - Call Flush before accessing the bitmap in any other way (e.g. FillRect,
//   Draw or another renderer). The recorded polygons have not been rendered yet
//
// - Do not modify or destroy a filler that is used by a recorded polygon.
//
// - Fillers must be thread safe, including the samplers they use.
//   TSelectiveConvolver and TInvertedDistanceWeightingSampler are not thread
//   safe. The result of TDisturbanceTransformation depends on the order in which
//   the pixels are drawn
//
// - Different fillers must not share a sampler or a TColor32LookupTable, because
//   all the fillers are active at the same time. The same filler can be used for
//   several polygons.
//
// Color, FillMode and Filler can be changed between the polygons.
//
// The bitmap is notified about the changed area once, when the batch has been
// rendered, and not for each polygon
//------------------------------------------------------------------------------
type
  // A polygon divided into scanlines. Contains no scanlines if Top > Bottom
  TVPRPolygon = record
    Top, Bottom: Integer;               // First and last scanline
    ScanLines: PScanLineArray;          // ScanLines[i].Y = Top + i
    ClipX1, ClipX2: Integer;
  end;

  PVPRBatchCommand = ^TVPRBatchCommand;
  TVPRBatchCommand = record
    Points: TArrayOfArrayOfFloatPoint;  // Clipped
    ClipRect: TFloatRect;
    Polygon: TVPRPolygon;
    Bitmap: TCustomBitmap32;
    Color: TColor32;
    FillProc: TFillProc;
    Filler: TCustomPolygonFiller;
    CombineMode: TCombineMode;
    RenderSpan: TRenderSpanProc;
    // Only used by the LCD renderers
    FillMode: TPolyFillMode;
    SoftFilter: Boolean;
    ClipLeft, ClipRight: Integer;
  end;

  TVPRMemoryBlock = record
    Data: Pointer;
    Size: Integer;
    LastBatch: Cardinal;                // The last batch that used the block
  end;

  // The memory of a renderer. The blocks are shared by the workers and are
  // reused by the next batch.
  TVPRMemoryPool = class
  private
    FLock: TCriticalSection;
    FBlocks: array of TVPRMemoryBlock;  // The free blocks, sorted by size
    FCount: Integer;                    // Number of free blocks
    FTotalSize: Int64;                  // Size of all blocks, free or not
    FBatch: Cardinal;                   // Current batch
    procedure DeleteBlock(Index: Integer);
    function FindBlock(Size: Integer): Integer;
  public
    constructor Create;
    destructor Destroy; override;

    function Acquire(Size: Integer): TVPRMemoryBlock;
    procedure Release(const Block: TVPRMemoryBlock);
    procedure EndBatch(MaxSize: Int64);
  end;

  // The memory of a worker. Makes many small allocations which are all freed at
  // once (arena allocator)
  TVPRWorkerMemory = record
    Pool: TVPRMemoryPool;
    Current: TVPRMemoryBlock;           // The block used for small allocations
    Used: Integer;                      // Bytes used in the current block
    Blocks: array of TVPRMemoryBlock;   // The other blocks in use
    Count: Integer;
  end;

  // State of a worker
  // Each worker has its own memory - the threads rarely have to wait for each other
  PVPRBatchWorker = ^TVPRBatchWorker;
  TVPRBatchWorker = record
    Memory: TVPRWorkerMemory;           // Memory of the prepared polygons
    SpanData: PSingleArray;             // Coverage values. Only zeros between calls to RenderRows
    SpanCapacity: Integer;
    AlphaValues: PColor32Array;
    AlphaCapacity: Integer;
    Command: PVPRBatchCommand;          // Command being rendered
    Padding: array[0..63] of Byte;      // Avoid false sharing between workers
  end;

  TWorkerProc = procedure(Index: Integer) of object;

  // Batch statistics, used to estimate the work
  TVPRBatchStats = record
    Points: Integer;
    Rows: Double;                       // Sum of the heights of all edges
    Area: Double;                       // Sum of the areas of all contours, weighted by CostlyPixelWeight
  end;

  TPolygonRenderer32VPRMT = class(TPolygonRenderer32VPR, IPolygonRendererBatching)
  private
    FCommands: array of TVPRBatchCommand;
    FCount: Integer;
    FThreadCount: Integer;
    FBandHeight: Integer;
    FMaxBatchSize: Integer;
    FMaxMemory: Integer;
    FMinParallelPixels: Integer;
    FUseThreadPool: Boolean;
    FStats: TVPRBatchStats;
    FChangedBounds: TFloatRect;         // Area to pass to Bitmap.Changed when the batch has been rendered
    // Flush state
    FNext: Integer;                     // Next command to prepare
    FPrepared: Integer;                 // Number of commands prepared
    {$IFNDEF FPC}[Volatile]{$ENDIF} FBandsReady: Integer; // <> 0 when the bands have been built
    FNextBand: Integer;                 // Next band to render
    {$IFNDEF FPC}[Volatile]{$ENDIF} FAborted: Integer;    // <> 0 if a thread failed
    FBandBase: Integer;                 // Y of the first band
    FBandSize: Integer;                 // Band height used by this flush
    FBandCount: Integer;
    FBandStart: array of Integer;       // Band i: FBandItems[FBandStart[i]..FBandStart[i+1]-1]
    FBandItems: array of Integer;       // Command indices, in drawing order
    FWorkers: array of TVPRBatchWorker;
    FMemoryPool: TVPRMemoryPool;

    procedure UpdateStats(const Points: TArrayOfArrayOfFloatPoint);
    procedure UpdateChangedBounds(const Command: TVPRBatchCommand);
    function BatchIsFull: Boolean;
    procedure DoWork(Index: Integer);
    procedure RenderSerial;
    function WaitForFlag(var Flag: Integer): Boolean;
    procedure BuildBands;
  protected
    FBatchLevel: Integer;
    // Run Worker(0..Count-1) in parallel
    procedure RunWorkers(Count: Integer; Worker: TWorkerProc);
    // The same without waiting. The calling thread isn't used until FinishWorkers, where
    // it runs Worker(0). AcquireWorkers fails if the thread pool can't be used.
    function AcquireWorkers(Count: Integer): Boolean;
    procedure StartWorkers(Count: Integer; Worker: TWorkerProc);
    function WorkersActive: Boolean;
    procedure FinishWorkers;
    procedure ReleaseWorkers;
    function GetEffectiveThreadCount: Integer;
    procedure SetBitmap(const Value: TCustomBitmap32); override;
    // Set the points of a command, and what else depends on the type of renderer
    procedure SetPoints(var Command: TVPRBatchCommand; const Points: TArrayOfArrayOfFloatPoint;
      const ClipRect: TFloatRect); virtual;
    // The area changed by a command, in pixels
    function GetChangedBounds(const Command: TVPRBatchCommand): TFloatRect; virtual;
  public
    constructor Create; overload; override;
    destructor Destroy; override;

    // IPolygonRendererBatching
    procedure BeginDraw;
    procedure EndDraw;

    // Render the recorded polygons now
    procedure Flush; virtual;

    procedure PolyPolygonFS(const Points: TArrayOfArrayOfFloatPoint;
      const ClipRect: TFloatRect); override;

    // Number of threads. 0 (the default) = Number of processors
    property ThreadCount: Integer read FThreadCount write FThreadCount;
    // Height of the bands, in scanlines.
    property BandHeight: Integer read FBandHeight write FBandHeight;
    // The batch is rendered when this many polygons have been recorded
    property MaxBatchSize: Integer read FMaxBatchSize write FMaxBatchSize;
    // Approximate memory limit, in MB. 0 = No limit.
    // The batch is rendered when the recorded polygons are estimated to need more
    // memory than this. The limit can be exceeded since the estimate isn't exact
    // A low value makes batches of large, complex polygons slower.
    property MaxMemory: Integer read FMaxMemory write FMaxMemory;
    // Batches with less work than this are rendered by a single thread, since
    // starting the threads would cost more than they save. See EstimateWork
    // -1 (the default) = Depends on UseThreadPool. 0 = Always use multiple threads
    property MinParallelPixels: Integer read FMinParallelPixels write FMinParallelPixels;
    // Use our own thread pool instead of TParallel.For. It starts much faster.
    // TParallel.For is still used if the pool is in use by another renderer.
    property UseThreadPool: Boolean read FUseThreadPool write FUseThreadPool;

    // Estimated work of a batch, in pixels. Includes the cost of vertices and edges
    class function EstimateWork(const Stats: TVPRBatchStats): Double;
  end;

//------------------------------------------------------------------------------
//
//      TPolygonRenderer32LCDMT
//
//------------------------------------------------------------------------------
// Multi-threaded versions of TPolygonRenderer32LCD and TPolygonRenderer32LCD2
// Like those they ignore Filler and the CombineMode of the bitmap
//------------------------------------------------------------------------------
type
  TPolygonRenderer32LCDMT = class(TPolygonRenderer32VPRMT)
  protected
    procedure SetPoints(var Command: TVPRBatchCommand; const Points: TArrayOfArrayOfFloatPoint;
      const ClipRect: TFloatRect); override;
    function GetChangedBounds(const Command: TVPRBatchCommand): TFloatRect; override;
  public
    procedure PolyPolygonFS(const Points: TArrayOfArrayOfFloatPoint;
      const ClipRect: TFloatRect); override;
  end;

  TPolygonRenderer32LCD2MT = class(TPolygonRenderer32LCDMT)
  protected
    procedure SetPoints(var Command: TVPRBatchCommand; const Points: TArrayOfArrayOfFloatPoint;
      const ClipRect: TFloatRect); override;
  end;

{$if defined(USE_THREAD_POOL)}
var
  // Number of microseconds an idle thread waits for more work before it goes to
  // sleep. Waking a sleeping thread takes longer.
  VPRThreadPoolSpinTime: Integer = 50;
{$ifend}


//------------------------------------------------------------------------------
//------------------------------------------------------------------------------
//------------------------------------------------------------------------------

implementation

uses
{$if defined(USE_PPL)}
  System.Threading,
{$ifend}
  SysUtils,
  Types,
  Math,
  Generics.Collections,
  GR32_System,
  GR32_Blend,
  GR32_LowLevel,
  GR32_VectorUtils,
  GR32.Types.SIMD;


//------------------------------------------------------------------------------
//
//      How the batch is rendered
//
//------------------------------------------------------------------------------
(*
  TPolygonRenderer32VPRMT uses the same rasterizer as TPolygonRenderer32VPR. The
  two steps of RenderPolyPolygon in GR32_VPR (BuildScanLines and RenderScanline)
  are just done by different threads at different times:

  1. PolyPolygonFS records the polygon instead of rendering it:
      (a) the points are clipped and copied, and the color, filler, fill mode
          and combine mode are saved with them;
      (b) the statistics of the batch are updated (see UpdateStats);
      (c) if the batch is full (too many polygons or too much memory) it is
          rendered with Flush.

  2. Flush decides how many threads to use. Small batches are rendered by a
     single thread (see EstimateWork), since starting the threads would cost
     more than they save. RenderSerial then just renders the polygons one by one.

  3. Otherwise all the threads run DoWork, which has two phases:
      (a) prepare: the threads take two polygons at a time and divide them into
          scanlines (BuildScanLines). The scanlines are allocated from the
          memory of the thread, since the memory manager is slow when several
          threads use it at the same time;
      (b) the thread that prepares the last polygon divides the bitmap into
          horizontal bands of BandHeight rows, and makes a list of the polygons
          that overlap each band, in the order they were drawn (BuildBands);
      (c) render: the threads take one band at a time and render the rows of
          each of its polygons (RenderScanline), in the order they were drawn.

  No two threads write to the same row, and within a row the polygons are drawn
  in the original order, so the result is the same as with a single thread.
  No locks are needed: the threads only share a few counters, which are updated
  with atomic operations.

  Example with 3 polygons and 2 threads. Polygon B overlaps both bands, so both
  threads render a part of it:

        +----------------------+
        |  A A A     B B       |  band 0: A, B     <- thread 1
        |  A A A     B B       |
        +----------------------+
        |   C C C    B B       |  band 1: B, C     <- thread 2
        |   C C C              |
        +----------------------+
*)

type
  TBitmap32Access = class(TCustomBitmap32);

const
  DefaultBandHeight = 16;
  DefaultMaxBatchSize = 16384;
  DefaultMaxMemory = 128;               // MB
  // Default values of MinParallelPixels, with TParallel.For and with the thread pool
  MinParallelPixelsPPL = 196608;
  MinParallelPixelsPool = 32768;

  // Approximate costs, relative to a pixel filled with a solid color
  PointWeight = 64;                     // A vertex
  RowWeight = 32;                       // A row of an edge
  CostlyPixelWeight = 4;                // A pixel with a filler or cmMerge

  // Number of polygons a thread prepares at a time
  PolygonsPerTask = 2;

  MemoryBlockSize = 256 * 1024;
  // Larger allocations get their own block. The size is rounded up so the block
  // is easier to reuse.
  MaxSmallSize = MemoryBlockSize div 4;
  LargeBlockAlign = 64 * 1024;
  // Don't waste a large block on an allocation that is much smaller than the block
  MaxBlockSizeRatio = 4;

  // Contains no points
  EmptyBounds: TFloatRect = (Left: MaxSingle; Top: MaxSingle; Right: -MaxSingle; Bottom: -MaxSingle);

//------------------------------------------------------------------------------
//
//      TVPRMemoryPool
//
//------------------------------------------------------------------------------
constructor TVPRMemoryPool.Create;
begin
  inherited Create;
  FLock := TCriticalSection.Create;
end;

destructor TVPRMemoryPool.Destroy;
begin
  EndBatch(0);
  FLock.Free;
  inherited;
end;

// Returns the index of the smallest free block of at least the specified size
function TVPRMemoryPool.FindBlock(Size: Integer): Integer;
var
  Last, Middle: Integer;
begin
  Result := 0;
  Last := FCount;
  while (Result < Last) do
  begin
    Middle := (Result + Last) div 2;
    if (FBlocks[Middle].Size < Size) then
      Result := Middle + 1
    else
      Last := Middle;
  end;
end;

procedure TVPRMemoryPool.DeleteBlock(Index: Integer);
begin
  Dec(FCount);
  if (Index < FCount) then
    Move(FBlocks[Index + 1], FBlocks[Index], (FCount - Index) * SizeOf(TVPRMemoryBlock));
end;

function TVPRMemoryPool.Acquire(Size: Integer): TVPRMemoryBlock;
var
  i: Integer;
begin
  FLock.Enter;
  try
    i := FindBlock(Size);
    if (i < FCount) and (FBlocks[i].Size div MaxBlockSizeRatio <= Size) then
    begin
      Result := FBlocks[i];
      DeleteBlock(i);
      Exit;
    end;
  finally
    FLock.Leave;
  end;

  GetMem(Result.Data, Size);
  Result.Size := Size;

  FLock.Enter;
  Inc(FTotalSize, Size);
  FLock.Leave;
end;

procedure TVPRMemoryPool.Release(const Block: TVPRMemoryBlock);
var
  i: Integer;
begin
  FLock.Enter;
  try
    if (FCount = Length(FBlocks)) then
      SetLength(FBlocks, Max(16, FCount * 2));

    i := FindBlock(Block.Size);
    if (i < FCount) then
      Move(FBlocks[i], FBlocks[i + 1], (FCount - i) * SizeOf(TVPRMemoryBlock));
    FBlocks[i] := Block;
    FBlocks[i].LastBatch := FBatch;
    Inc(FCount);
  finally
    FLock.Leave;
  end;
end;

// Free blocks until no more than MaxSize bytes are left. The blocks that were not
// used by the last batch are freed first, starting with the largest.
// Must only be called when no blocks are in use.
procedure TVPRMemoryPool.EndBatch(MaxSize: Int64);
var
  i: Integer;
  FreeAll: Boolean;
begin
  for FreeAll := False to True do
    for i := FCount - 1 downto 0 do
    begin
      if (FTotalSize <= MaxSize) then
        break;
      if (FreeAll) or (FBlocks[i].LastBatch <> FBatch) then
      begin
        FreeMem(FBlocks[i].Data);
        Dec(FTotalSize, FBlocks[i].Size);
        DeleteBlock(i);
      end;
    end;
  Inc(FBatch);
end;

//------------------------------------------------------------------------------
//
//      TVPRWorkerMemory
//
//------------------------------------------------------------------------------
function WorkerMemoryAlloc(Data: Pointer; Size: Integer): Pointer;
var
  Memory: ^TVPRWorkerMemory absolute Data;
  Block: TVPRMemoryBlock;
begin
  Size := (Size + 15) and not 15;

  if (Size <= Memory.Current.Size - Memory.Used) then
  begin
    Result := @PByteArray(Memory.Current.Data)[Memory.Used];
    Inc(Memory.Used, Size);
    Exit;
  end;

  if (Memory.Count = Length(Memory.Blocks)) then
    SetLength(Memory.Blocks, Max(16, Memory.Count * 2));

  if (Size > MaxSmallSize) then
  begin
    // Keep using the current block for the small allocations
    Block := Memory.Pool.Acquire((Size + LargeBlockAlign - 1) and not (LargeBlockAlign - 1));
    Memory.Blocks[Memory.Count] := Block;
    Inc(Memory.Count);
  end else
  begin
    Block := Memory.Pool.Acquire(MemoryBlockSize);
    if (Memory.Current.Data <> nil) then
    begin
      Memory.Blocks[Memory.Count] := Memory.Current;
      Inc(Memory.Count);
    end;
    Memory.Current := Block;
    Memory.Used := Size;
  end;
  Result := Block.Data;
end;

// Free the allocations. The current block is kept.
procedure WorkerMemoryReset(var Memory: TVPRWorkerMemory);
begin
  Memory.Used := 0;
  while (Memory.Count > 0) do
  begin
    Dec(Memory.Count);
    Memory.Pool.Release(Memory.Blocks[Memory.Count]);
  end;
end;

// Free the allocations and return all the blocks to the pool
procedure WorkerMemoryRelease(var Memory: TVPRWorkerMemory);
begin
  WorkerMemoryReset(Memory);
  if (Memory.Current.Data <> nil) then
  begin
    Memory.Pool.Release(Memory.Current);
    Memory.Current.Data := nil;
    Memory.Current.Size := 0;
  end;
end;

//------------------------------------------------------------------------------

// Add Increment to Target and return the new value
function AtomicAdd(var Target: Integer; Increment: Integer): Integer; {$IFDEF USEINLINING} inline; {$ENDIF}
begin
{$if defined(FPC)}
  Result := InterlockedExchangeAdd(Target, Increment) + Increment;
{$else}
  Result := AtomicIncrement(Target, Increment);
{$ifend}
end;

// Read a value written by other threads.
// Must not be inlined, so the value is read from memory each time.
// The barrier is only needed on CPUs that can reorder reads (e.g. ARM).
function VolatileRead(var Value: Integer): Integer;
begin
  Result := Value;
{$if (not defined(TARGET_x86)) and (not defined(TARGET_x64))}
{$if defined(FPC)}
  ReadBarrier;
{$else}
  MemoryBarrier;
{$ifend}
{$ifend}
end;


{$if defined(USE_THREAD_POOL) or defined(USE_PPL)}
// Keep the first exception raised by the threads
procedure SetError(var Error: TObject; E: TObject);
begin
  if (AtomicCmpExchange(Pointer(Error), Pointer(E), nil) <> nil) then
    E.Free;
end;
{$ifend}


{$if defined(USE_THREAD_POOL)}
//------------------------------------------------------------------------------
//
//      TVPRThreadPool
//
//------------------------------------------------------------------------------
// A pool of threads that are kept alive between batches.
//
// Run(Count, Proc) calls Proc(0) in the calling thread and Proc(1..Count-1) in
// the threads of the pool. It does not wait for threads that have not started
// when Proc(0) has completed. Proc must therefore divide the work dynamically,
// like DoWork does.
//
// Idle threads wait for VPRThreadPoolSpinTime microseconds and then go to sleep.
//------------------------------------------------------------------------------
type
  TVPRThreadPool = class;

  TVPRPoolThread = class(TThread)
  private
    FPool: TVPRThreadPool;
    FIndex: Integer;                    // Index passed to the job, starting at 1
    FEvent: TEvent;
    FSleeping: Integer;                 // <> 0 while sleeping on FEvent
    FSeen: Integer;                     // Generation of the last job seen
    procedure WaitForJob;
  protected
    procedure Execute; override;
  public
    constructor Create(APool: TVPRThreadPool; AIndex: Integer);
    destructor Destroy; override;
    procedure Wake(Force: Boolean = False);
  end;

{$HINTS OFF} // The padding fields aren't used
  TVPRThreadPool = class
  private
    [Volatile] FGeneration: Integer;    // Incremented for each job
    FPad1: array[0..59] of Byte;        // Keep FGeneration and FState in separate cache lines
    [Volatile] FState: Integer;         // JobOpen + number of threads in the job
    FPad2: array[0..59] of Byte;
{$HINTS ON}
    FBusy: Integer;                     // <> 0 while used by a renderer
    [Volatile] FTerminating: Integer;
    FJobProc: TWorkerProc;
    FJobCount: Integer;
    FThreads: array of TVPRPoolThread;
    FError: TObject;
    function Enter: Boolean;
    procedure Leave;
  public
    destructor Destroy; override;
    function TryAcquire: Boolean;
    procedure Release;
    procedure CreateThreads(Count: Integer);
    procedure Start(Count: Integer; const Proc: TWorkerProc);
    function Active: Boolean;
    procedure Finish;
    procedure Run(Count: Integer; const Proc: TWorkerProc);
  end;

const
  JobOpen = $40000000;

var
  GThreadPool: TVPRThreadPool = nil;

const
  // Number of microseconds WaitWhileNonZero spins before it starts to give
  // the CPU to other threads. The workers have often almost finished.
  WaitWhileNonZeroSpinTime = 400;

procedure WaitWhileNonZero(var Value: Integer);
var
  Start, Limit: Int64;
  i: Integer;
begin
  // VolatileRead ensures that we also see what the other threads have written
  if (VolatileRead(Value) = 0) then
    Exit;

  // Spin for a while.
  // The timestamp is only read once per 32 pauses (reading it costs more than a pause)
  Limit := (TStopwatch.Frequency * WaitWhileNonZeroSpinTime) div 1000000;
  Start := TStopwatch.GetTimeStamp;
  repeat
    for i := 1 to 32 do
    begin
      YieldProcessor; // PAUSE - tells the CPU that we are spinning
      if (VolatileRead(Value) = 0) then
        Exit;
    end;
  until (TStopwatch.GetTimeStamp - Start > Limit);

  // Keep waiting, but let other threads run between the checks
  while (VolatileRead(Value) <> 0) do
    TThread.Yield;
end;

(*
// Old version: fixed number of spins
procedure WaitWhileNonZero(var Value: Integer);
var
  Spins: Integer;
begin
  // VolatileRead ensures that we also see what the other threads have written
  Spins := 0;
  while (VolatileRead(Value) <> 0) do
  begin
    Inc(Spins);
    if (Spins < 10000) then
      YieldProcessor
    else
      TThread.Yield;
  end;
end;
*)

//------------------------------------------------------------------------------

constructor TVPRPoolThread.Create(APool: TVPRThreadPool; AIndex: Integer);
begin
  FPool := APool;
  FIndex := AIndex;
  FEvent := TEvent.Create(nil, False, False, '');
  inherited Create(True);
  FreeOnTerminate := False;
end;

destructor TVPRPoolThread.Destroy;
begin
  inherited; // Waits for the thread
  FEvent.Free;
end;

procedure TVPRPoolThread.Wake(Force: Boolean);
begin
  if (AtomicExchange(FSleeping, 0) <> 0) or (Force) then
    FEvent.SetEvent;
end;

procedure TVPRPoolThread.WaitForJob;
var
  Start, Limit: Int64;
  i: Integer;
begin
  if (VolatileRead(FPool.FGeneration) <> FSeen) then
    Exit;

  // Wait for a while before going to sleep. The next batch often follows soon.
  if (VPRThreadPoolSpinTime > 0) then
  begin
    // Convert the spin time from microseconds to timestamp ticks.
    Limit := (TStopwatch.Frequency * VPRThreadPoolSpinTime) div 1000000;
    Start := TStopwatch.GetTimeStamp;
    repeat
      // Check for a new job between short pauses.
      // The timestamp is only read once per 32 pauses (reading it costs more than a pause)
      for i := 1 to 32 do
      begin
        YieldProcessor; // PAUSE - tells the CPU that we are spinning
        if (VolatileRead(FPool.FGeneration) <> FSeen) then
          Exit; // A new job has arrived
      end;
    until (TStopwatch.GetTimeStamp - Start > Limit); // Spin time has elapsed
  end;

  // Wake clears FSleeping before it signals the event. Either we see the new
  // generation here or Wake sees that we are sleeping
  repeat
    AtomicExchange(FSleeping, 1);
    if (VolatileRead(FPool.FGeneration) <> FSeen) then
    begin
      // If Wake has already cleared FSleeping then the event will be signaled
      // The next wait then returns immediately and we just wait again
      AtomicExchange(FSleeping, 0);
      Exit;
    end;
    FEvent.WaitFor(INFINITE);
  until (VolatileRead(FPool.FGeneration) <> FSeen);
end;

procedure TVPRPoolThread.Execute;
var
  Proc: TWorkerProc;
begin
  while True do
  begin
    WaitForJob;

    if (VolatileRead(FPool.FTerminating) <> 0) then
      break;

    FSeen := VolatileRead(FPool.FGeneration);

    // Enter is atomic so FJobProc and FJobCount are valid after it
    if (not FPool.Enter) then
      continue; // Too late. The job has been completed

    try
      // The generation can't change while we are in the job
      FSeen := VolatileRead(FPool.FGeneration);
      if (FIndex < FPool.FJobCount) then
      begin
        Proc := FPool.FJobProc;
        try
          Proc(FIndex);
        except
          SetError(FPool.FError, AcquireExceptionObject);
        end;
      end;
    finally
      FPool.Leave;
    end;
  end;
end;

//------------------------------------------------------------------------------

destructor TVPRThreadPool.Destroy;
var
  i: Integer;
begin
  AtomicExchange(FTerminating, 1);
  AtomicIncrement(FGeneration);
  for i := 0 to High(FThreads) do
    FThreads[i].Wake(True);
  for i := 0 to High(FThreads) do
    FThreads[i].Free;
  FThreads := nil;
  inherited;
end;

function TVPRThreadPool.TryAcquire: Boolean;
begin
  Result := (AtomicCmpExchange(FBusy, 1, 0) = 0);
end;

procedure TVPRThreadPool.Release;
begin
  AtomicExchange(FBusy, 0);
end;

function TVPRThreadPool.Enter: Boolean;
var
  State: Integer;
begin
  repeat
    State := VolatileRead(FState);
    if (State and JobOpen = 0) then
      Exit(False);
  until (AtomicCmpExchange(FState, State + 1, State) = State);
  Result := True;
end;

procedure TVPRThreadPool.Leave;
begin
  AtomicDecrement(FState);
end;

// Create the threads that are missing
procedure TVPRThreadPool.CreateThreads(Count: Integer);
var
  i: Integer;
begin
  // A DLL can't wait for its threads while it's being unloaded, so keep it loaded
  if (IsLibrary) and (FThreads = nil) then
    SafeLoadLibrary(GetModuleName(HInstance));

  while (Length(FThreads) < Count - 1) do
  begin
    i := Length(FThreads);
    SetLength(FThreads, i + 1);
    FThreads[i] := TVPRPoolThread.Create(Self, i + 1);
    FThreads[i].FSeen := FGeneration;
    FThreads[i].Start;
  end;
end;

// Start the job in all threads except the calling one
procedure TVPRThreadPool.Start(Count: Integer; const Proc: TWorkerProc);
var
  i: Integer;
begin
  FJobProc := Proc;
  FJobCount := Count;
  FError := nil;

  // Open the job and wake the threads
  AtomicExchange(FState, JobOpen);
  AtomicIncrement(FGeneration);
  for i := 0 to Count - 2 do
    FThreads[i].Wake;
end;

// Is a thread working on the job? A thread that hasn't started yet doesn't count.
function TVPRThreadPool.Active: Boolean;
begin
  Result := (VolatileRead(FState) <> JobOpen);
end;

// Do the part of the calling thread and wait for the others
procedure TVPRThreadPool.Finish;
var
  State: Integer;
  Error: TObject;
begin
  try
    FJobProc(0);
  except
    SetError(FError, AcquireExceptionObject);
  end;

  // Close the job so no more threads can join, and wait for those that have
  repeat
    State := VolatileRead(FState);
  until (AtomicCmpExchange(FState, State and not JobOpen, State) = State);
  WaitWhileNonZero(FState);

  FJobProc := nil;
  Error := FError;
  FError := nil;
  if (Error <> nil) then
    raise Error;
end;

procedure TVPRThreadPool.Run(Count: Integer; const Proc: TWorkerProc);
begin
  CreateThreads(Count);
  Start(Count, Proc);
  Finish;
end;

//------------------------------------------------------------------------------

// Returns nil if the pool is in use by another renderer
function AcquireThreadPool: TVPRThreadPool;
var
  Pool: TVPRThreadPool;
begin
  if (GThreadPool = nil) then
  begin
    Pool := TVPRThreadPool.Create;
    if (AtomicCmpExchange(Pointer(GThreadPool), Pointer(Pool), nil) <> nil) then
      Pool.Free;
  end;

  if (GThreadPool.TryAcquire) then
    Result := GThreadPool
  else
    Result := nil;
end;
{$ifend}


//------------------------------------------------------------------------------
//
//      BeginRounding / EndRounding
//
//------------------------------------------------------------------------------
// Set and restore the rounding mode required by GR32_VPR
//------------------------------------------------------------------------------
type
  TRounding = record
{$if defined(ROUNDING_ASM)}
    SavedMXCSR: Cardinal;
{$if defined(TARGET_x86)}
    Saved8087CW: Word;
{$ifend}
{$else}
    SavedRoundingMode: TRoundingMode;
{$if defined(TARGET_x86)}
    SavedRoundingModeSSE2: TRoundingMode;
{$ifend}
{$ifend}
  end;

{$if defined(ROUNDING_ASM)}
// The RTL functions (SetRoundMode, SetSSERoundMode, etc.) are not thread safe
// because they also store the value in a global variable
procedure LoadMXCSR(Value: Cardinal); {$IFDEF FPC} assembler; {$ENDIF}
var
  Temp: Cardinal;
asm
        MOV     Temp, Value
        LDMXCSR Temp
end;

function StoreMXCSR: Cardinal; {$IFDEF FPC} assembler; {$ENDIF}
var
  Temp: Cardinal;
asm
        STMXCSR Temp
        MOV     EAX, Temp
end;

{$if defined(TARGET_x86)}
procedure Load8087CW(Value: Word); {$IFDEF FPC} assembler; {$ENDIF}
var
  Temp: Word;
asm
        MOV     Temp, Value
        FLDCW   Temp
end;
{$ifend}

procedure BeginRounding(out Rounding: TRounding);
begin
  // IntegrateSegment_SSE2 uses CVTPS2DQ so we must set the SSE2 rounding mode (MXCSR)
  Rounding.SavedMXCSR := StoreMXCSR;
  LoadMXCSR((Rounding.SavedMXCSR and MXCSR.MASK) or MXCSR.DOWN);

{$if defined(TARGET_x86)}
  // Set x87 FPU rounding mode so Round() behaves like Floor()
  Rounding.Saved8087CW := Get8087CW;
  Load8087CW((Rounding.Saved8087CW and $F3FF) or $0400); // RC = Round down
{$ifend}
end;

procedure EndRounding(const Rounding: TRounding);
begin
  LoadMXCSR(Rounding.SavedMXCSR);
{$if defined(TARGET_x86)}
  Load8087CW(Rounding.Saved8087CW);
{$ifend}
end;

{$else}

procedure BeginRounding(out Rounding: TRounding);
begin
{$if defined(TARGET_x86)}
  Rounding.SavedRoundingModeSSE2 := SetSSERoundMode(rmDown);
{$ifend}
  Rounding.SavedRoundingMode := SetRoundMode(rmDown);
end;

procedure EndRounding(const Rounding: TRounding);
begin
  SetRoundMode(Rounding.SavedRoundingMode);
{$if defined(TARGET_x86)}
  SetSSERoundMode(Rounding.SavedRoundingModeSSE2);
{$ifend}
end;
{$ifend}


//------------------------------------------------------------------------------
//
//      PreparePolygon / RenderRows
//
//------------------------------------------------------------------------------
// Same as RenderPolyPolygon in GR32_VPR, but divided into two steps so a polygon
// can be rendered by several threads
// Must be called between BeginRounding and EndRounding
//------------------------------------------------------------------------------
function ClipPolyPolygon(const Points: TArrayOfArrayOfFloatPoint; const ClipRect: TFloatRect): TArrayOfArrayOfFloatPoint;
var
  i: Integer;
begin
  SetLength(Result, Length(Points));
  for i := 0 to High(Points) do
    Result[i] := ClipPolygon(Points[i], ClipRect);
end;

// The scanlines are allocated in the memory of the worker. The memory manager is
// very slow when several threads use it at the same time
procedure PreparePolygon(Worker: PVPRBatchWorker; Command: PVPRBatchCommand);
var
  Count: Integer;
begin
  BuildScanLines(Command.Points, Command.Polygon.ScanLines, Count, WorkerMemoryAlloc, @Worker.Memory);

  if (Count = 0) then
  begin
    Command.Polygon.Top := 0;
    Command.Polygon.Bottom := -1;
    Exit;
  end;

  Command.Polygon.Top := Command.Polygon.ScanLines[0].Y;
  Command.Polygon.Bottom := Command.Polygon.Top + Count - 1;
  Command.Polygon.ClipX1 := Floor(Command.ClipRect.Left);
  Command.Polygon.ClipX2 := Ceil(Command.ClipRect.Right) - 1;
end;

procedure FreeSpanData(Worker: PVPRBatchWorker);
begin
  FreeMem(Worker.SpanData);
  Worker.SpanData := nil;
  Worker.SpanCapacity := 0;
end;

// Render the rows FirstY..LastY of the current command of the worker
procedure RenderRows(Worker: PVPRBatchWorker; FirstY, LastY: Integer);
var
  Command: PVPRBatchCommand;
  i, Size: Integer;
  ClipX1, ClipX2: Integer;
  SpanData: PSingleArray;
begin
  Command := Worker.Command;

  FirstY := Max(FirstY, Command.Polygon.Top);
  LastY := Min(LastY, Command.Polygon.Bottom);
  if (FirstY > LastY) then
    Exit;

  ClipX1 := Command.Polygon.ClipX1;
  ClipX2 := Command.Polygon.ClipX2;

  // The buffer covers [ClipX1-1..ClipX2+2]
  Size := ClipX2 - ClipX1 + 4;
  if (Size > Worker.SpanCapacity) then
  begin
    FreeSpanData(Worker);
    GetMem(Worker.SpanData, Size * SizeOf(Single));
    FillLongWord(Worker.SpanData^, Size, 0);
    Worker.SpanCapacity := Size;
  end;
  SpanData := @Worker.SpanData[-ClipX1 + 1];

  for i := FirstY - Command.Polygon.Top to LastY - Command.Polygon.Top do
    RenderScanline(Command.Polygon.ScanLines[i], Command.RenderSpan, Worker, SpanData, ClipX1, ClipX2);

  // RenderScanline only clears the values inside the clip range
  // Clear the values outside it too so the buffer can be reused
  Worker.SpanData[0] := 0;
  Worker.SpanData[Size - 2] := 0;
  Worker.SpanData[Size - 1] := 0;
end;


//------------------------------------------------------------------------------
//
//      BatchRenderSpan
//
//------------------------------------------------------------------------------
// Same as TPolygonRenderer32VPR.RenderSpan/FillSpan but uses the values recorded
// with the polygon. Data is the worker (PVPRBatchWorker)
//------------------------------------------------------------------------------
procedure GrowAlphaValues(Worker: PVPRBatchWorker; Count: Integer);
begin
  FreeMem(Worker.AlphaValues);
  Worker.AlphaValues := nil;
  Worker.AlphaCapacity := 0;
  GetMem(Worker.AlphaValues, Count * SizeOf(TColor32));
  Worker.AlphaCapacity := Count;
end;

procedure BatchRenderSpan(Data: Pointer; const Span: TValueSpan; DstY: Integer);
var
  Worker: PVPRBatchWorker absolute Data;
  Command: PVPRBatchCommand;
  Count: Integer;
  Dst: PColor32;
begin
  Command := Worker.Command;
  Count := Span.HighX - Span.LowX + 1;
  Dst := @Command.Bitmap.ScanLine[DstY][Span.LowX];

  if (Count > Worker.AlphaCapacity) then
    GrowAlphaValues(Worker, Count);

  Command.FillProc(Span.Values, Worker.AlphaValues, Count, Command.Color);

  if (Command.Filler <> nil) then
    Command.Filler.FillLine(Dst, Span.LowX, DstY, Count, PColor32(Worker.AlphaValues), Command.CombineMode)
  else
  if (Command.CombineMode = cmMerge) then
    MergeLine(@Worker.AlphaValues[0], Dst, Count)
  else
    BlendLine(@Worker.AlphaValues[0], Dst, Count);
end;

//------------------------------------------------------------------------------

// Same as TPolygonRenderer32LCD.RenderSpan
procedure BatchRenderSpanLCD(Data: Pointer; const Span: TValueSpan; DstY: Integer);
var
  Worker: PVPRBatchWorker absolute Data;
  Command: PVPRBatchCommand;
  Count: Integer;
begin
  Command := Worker.Command;

  // One byte per value is needed but the size of the buffer is in TColor32s
  Count := (Span.HighX - Span.LowX + 1 + LCDWeightPadding) div SizeOf(TColor32) + 1;
  if (Count > Worker.AlphaCapacity) then
    GrowAlphaValues(Worker, Count);

  RenderSpanLCD(Span, PColor32Array(Command.Bitmap.ScanLine[DstY]), Worker.AlphaValues, Command.Color,
    Command.FillMode, Command.SoftFilter, Command.ClipLeft, Command.ClipRight);
end;


//------------------------------------------------------------------------------
//
//      TPolygonRenderer32VPRMT
//
//------------------------------------------------------------------------------
constructor TPolygonRenderer32VPRMT.Create;
begin
  inherited Create;
  FBandHeight := DefaultBandHeight;
  FMaxBatchSize := DefaultMaxBatchSize;
  FMaxMemory := DefaultMaxMemory;
  FMinParallelPixels := -1;
  FUseThreadPool := True;
  FChangedBounds := EmptyBounds;
  FMemoryPool := TVPRMemoryPool.Create;
end;

destructor TPolygonRenderer32VPRMT.Destroy;
var
  i: Integer;
begin
  try
    Flush;
  finally
    for i := 0 to High(FWorkers) do
    begin
      FreeSpanData(@FWorkers[i]);
      FreeMem(FWorkers[i].AlphaValues);
    end;
    FWorkers := nil;
    FMemoryPool.Free;
    inherited;
  end;
end;

//------------------------------------------------------------------------------

procedure TPolygonRenderer32VPRMT.BeginDraw;
begin
  Inc(FBatchLevel);
end;

procedure TPolygonRenderer32VPRMT.EndDraw;
begin
  Assert(FBatchLevel > 0, 'Unpaired EndDraw');
  Dec(FBatchLevel);
  if (FBatchLevel = 0) then
    Flush;
end;

//------------------------------------------------------------------------------

procedure TPolygonRenderer32VPRMT.SetBitmap(const Value: TCustomBitmap32);
begin
  if (Value <> Bitmap) then
    Flush;
  inherited;
end;

//------------------------------------------------------------------------------

function TPolygonRenderer32VPRMT.GetEffectiveThreadCount: Integer;
begin
{$if defined(USE_PPL) or defined(USE_THREAD_POOL)}
  Result := FThreadCount;
  if (Result <= 0) then
    Result := TThread.ProcessorCount;
  if (Result < 1) then
    Result := 1;
{$else}
  // No threads available, render serially
  Result := 1;
{$ifend}
end;

//------------------------------------------------------------------------------

class function TPolygonRenderer32VPRMT.EstimateWork(const Stats: TVPRBatchStats): Double;
begin
  // Cost of the vertices, the rows of each edge and the pixels
  Result := PointWeight * Stats.Points + RowWeight * Stats.Rows + Stats.Area;
end;

//------------------------------------------------------------------------------

// Add a polygon to the statistics of the batch:
// the number of vertices, the number of rows crossed by
// the edges and the area (shoelace formula)
// They are used to estimate the memory and the work of the batch,
// so the area is only approximate (holes are added, clipping is ignored).
procedure TPolygonRenderer32VPRMT.UpdateStats(const Points: TArrayOfArrayOfFloatPoint);
var
  i, j, n: Integer;
  P: PFloatPointArray;
  Rows, Area, ContourArea: TFloat;
begin
  Rows := 0;
  Area := 0;
  for i := 0 to High(Points) do
  begin
    n := Length(Points[i]);
    if (n < 3) then
      continue;

    Inc(FStats.Points, n);
    P := @Points[i][0];

    // Sum of Abs(dY) and the area (shoelace formula), closing edge first
    ContourArea := (P[n-1].X - P[0].X) * (P[n-1].Y + P[0].Y);
    Rows := Rows + Abs(P[n-1].Y - P[0].Y);
    for j := 1 to n - 1 do
    begin
      ContourArea := ContourArea + (P[j-1].X - P[j].X) * (P[j-1].Y + P[j].Y);
      Rows := Rows + Abs(P[j].Y - P[j-1].Y);
    end;
    Area := Area + Abs(ContourArea);
  end;

  if (Filler <> nil) or (Bitmap.CombineMode = cmMerge) then
    Area := Area * CostlyPixelWeight;

  FStats.Rows := FStats.Rows + Rows;
  FStats.Area := FStats.Area + Area * 0.5;
end;

//------------------------------------------------------------------------------

function TPolygonRenderer32VPRMT.GetChangedBounds(const Command: TVPRBatchCommand): TFloatRect;
var
  i, j: Integer;
  P: TFloatPoint;
begin
  Result := EmptyBounds;
  for i := 0 to High(Command.Points) do
    for j := 0 to High(Command.Points[i]) do
    begin
      P := Command.Points[i][j];
      if (P.X < Result.Left) then
        Result.Left := P.X;
      if (P.X > Result.Right) then
        Result.Right := P.X;
      if (P.Y < Result.Top) then
        Result.Top := P.Y;
      if (P.Y > Result.Bottom) then
        Result.Bottom := P.Y;
    end;
end;

procedure TPolygonRenderer32VPRMT.UpdateChangedBounds(const Command: TVPRBatchCommand);
var
  Bounds: TFloatRect;
begin
  Bounds := GetChangedBounds(Command);
  if (Bounds.Left < FChangedBounds.Left) then
    FChangedBounds.Left := Bounds.Left;
  if (Bounds.Right > FChangedBounds.Right) then
    FChangedBounds.Right := Bounds.Right;
  if (Bounds.Top < FChangedBounds.Top) then
    FChangedBounds.Top := Bounds.Top;
  if (Bounds.Bottom > FChangedBounds.Bottom) then
    FChangedBounds.Bottom := Bounds.Bottom;
end;

//------------------------------------------------------------------------------

function TPolygonRenderer32VPRMT.BatchIsFull: Boolean;
const
  // One line segment per row of each edge, and one line segment and a copy of the
  // point per vertex
  RowSize = SizeOf(TLineSegment);
  PointSize = SizeOf(TLineSegment) + SizeOf(TFloatPoint);
begin
  Result := (FCount >= FMaxBatchSize);
  if (not Result) and (FMaxMemory > 0) then
    Result := (RowSize * FStats.Rows + PointSize * FStats.Points > FMaxMemory * (1024.0 * 1024.0));
end;

//------------------------------------------------------------------------------

procedure TPolygonRenderer32VPRMT.SetPoints(var Command: TVPRBatchCommand;
  const Points: TArrayOfArrayOfFloatPoint; const ClipRect: TFloatRect);
var
  i: Integer;
begin
  // We need a copy - the caller can modify the points once we return
  // ClipPolygon returns the original array if nothing was clipped
  Command.Points := ClipPolyPolygon(Points, ClipRect);
  for i := 0 to High(Command.Points) do
    if (Pointer(Command.Points[i]) = Pointer(Points[i])) then
      Command.Points[i] := Copy(Points[i]);
  Command.ClipRect := ClipRect;
  Command.RenderSpan := BatchRenderSpan;
end;

//------------------------------------------------------------------------------

procedure TPolygonRenderer32VPRMT.PolyPolygonFS(const Points: TArrayOfArrayOfFloatPoint;
  const ClipRect: TFloatRect);
var
  Command: PVPRBatchCommand;
begin
  // Nothing is rendered in measuring mode, the bitmap is just notified
  if (FBatchLevel = 0) or (Bitmap.MeasuringMode) then
  begin
    inherited;
    Exit;
  end;

  if (Length(Points) = 0) then
    Exit;

  if (FCount = Length(FCommands)) then
    SetLength(FCommands, Max(64, FCount * 2));

  Command := @FCommands[FCount];

  UpdateFillProc;
  Command.FillProc := FillProc;
  Command.Bitmap := Bitmap;
  Command.Color := Color;
  Command.Filler := Filler;
  Command.CombineMode := Bitmap.CombineMode;
  SetPoints(Command^, Points, ClipRect);

  UpdateStats(Command.Points);

{$IFDEF CHANGENOTIFICATIONS}
  // The update state is checked now, when the polygon is drawn, like in
  // TPolygonRenderer32VPR. Flush notifies a single rectangle around all the
  // polygons, which can be larger than the polygons (e.g. the space between
  // two polygons far apart).
  if (TBitmap32Access(Bitmap).LockUpdateCount = 0) and (TBitmap32Access(Bitmap).UpdateCount = 0) then
    UpdateChangedBounds(Command^);
{$ENDIF}

  Inc(FCount);

  if (BatchIsFull) then
    Flush;
end;

//------------------------------------------------------------------------------

procedure TPolygonRenderer32VPRMT.RunWorkers(Count: Integer; Worker: TWorkerProc);
{$if defined(USE_THREAD_POOL)}
var
  Pool: TVPRThreadPool;
{$ifend}
{$if defined(USE_PPL)}
  Error: TObject;
{$ifend}
begin
{$if defined(USE_THREAD_POOL)}
  if (Count > 1) and (FUseThreadPool) then
  begin
    Pool := AcquireThreadPool;
    // Use TParallel.For if the pool is in use by another renderer
    if (Pool <> nil) then
    begin
      try
        Pool.Run(Count, Worker);
      finally
        Pool.Release;
      end;
      Exit;
    end;
  end;
{$ifend}

{$if defined(USE_PPL)}
  if (Count > 1) then
  begin
    // TParallel.For can return before all iterations have completed if one of them
    // raises an exception, so we must handle the exceptions ourselves
    Error := nil;
    TParallel.For(0, Count - 1,
      procedure(Index: Integer)
      begin
        try
          Worker(Index);
        except
          SetError(Error, AcquireExceptionObject);
        end;
      end);
    if (Error <> nil) then
      raise Error;
    Exit;
  end;
{$ifend}
  Worker(0);
end;

//------------------------------------------------------------------------------

function TPolygonRenderer32VPRMT.AcquireWorkers(Count: Integer): Boolean;
begin
{$if defined(USE_THREAD_POOL)}
  Result := (FUseThreadPool) and (AcquireThreadPool <> nil);
  if (Result) then
    try
      GThreadPool.CreateThreads(Count);
    except
      GThreadPool.Release;
      raise;
    end;
{$else}
  Result := False;
{$ifend}
end;

procedure TPolygonRenderer32VPRMT.StartWorkers(Count: Integer; Worker: TWorkerProc);
begin
{$if defined(USE_THREAD_POOL)}
  GThreadPool.Start(Count, Worker);
{$ifend}
end;

function TPolygonRenderer32VPRMT.WorkersActive: Boolean;
begin
{$if defined(USE_THREAD_POOL)}
  Result := GThreadPool.Active;
{$else}
  Result := False;
{$ifend}
end;

procedure TPolygonRenderer32VPRMT.FinishWorkers;
begin
{$if defined(USE_THREAD_POOL)}
  try
    GThreadPool.Finish;
  finally
    GThreadPool.Release;
  end;
{$ifend}
end;

procedure TPolygonRenderer32VPRMT.ReleaseWorkers;
begin
{$if defined(USE_THREAD_POOL)}
  GThreadPool.Release;
{$ifend}
end;

//------------------------------------------------------------------------------

procedure TPolygonRenderer32VPRMT.BuildBands;
var
  i, Band, Top, Bottom: Integer;
  FirstBand, LastBand: Integer;
begin
  // Vertical extent of the batch
  Top := MaxInt;
  Bottom := -MaxInt;
  for i := 0 to FCount - 1 do
    if (FCommands[i].Polygon.Top <= FCommands[i].Polygon.Bottom) then
    begin
      Top := Min(Top, FCommands[i].Polygon.Top);
      Bottom := Max(Bottom, FCommands[i].Polygon.Bottom);
    end;

  if (Top > Bottom) then
  begin
    FBandCount := 0;
    Exit;
  end;

  FBandBase := Top;
  FBandCount := (Bottom - Top) div FBandSize + 1;

  // Distribute the commands into the bands they overlap, using a counting sort
  // The drawing order is preserved within each band.
  FBandStart := nil;
  SetLength(FBandStart, FBandCount + 1);

  for i := 0 to FCount - 1 do
    if (FCommands[i].Polygon.Top <= FCommands[i].Polygon.Bottom) then
    begin
      FirstBand := (FCommands[i].Polygon.Top - FBandBase) div FBandSize;
      LastBand := (FCommands[i].Polygon.Bottom - FBandBase) div FBandSize;
      for Band := FirstBand to LastBand do
        Inc(FBandStart[Band + 1]);
    end;

  for Band := 1 to FBandCount do
    Inc(FBandStart[Band], FBandStart[Band - 1]);

  SetLength(FBandItems, FBandStart[FBandCount]);

  for i := 0 to FCount - 1 do
    if (FCommands[i].Polygon.Top <= FCommands[i].Polygon.Bottom) then
    begin
      FirstBand := (FCommands[i].Polygon.Top - FBandBase) div FBandSize;
      LastBand := (FCommands[i].Polygon.Bottom - FBandBase) div FBandSize;
      for Band := FirstBand to LastBand do
      begin
        // FBandStart[Band] is used as the insertion point
        FBandItems[FBandStart[Band]] := i;
        Inc(FBandStart[Band]);
      end;
    end;

  // FBandStart[Band] now contains the end of the band
  // Shift to get the start
  for Band := FBandCount downto 1 do
    FBandStart[Band] := FBandStart[Band - 1];
  FBandStart[0] := 0;
end;

//------------------------------------------------------------------------------

procedure TPolygonRenderer32VPRMT.DoWork(Index: Integer);
var
  Rounding: TRounding;
  i, First, Last: Integer;
  Band, k: Integer;
  FirstY, LastY: Integer;
  Worker: PVPRBatchWorker;
begin
  // Both phases use the same threads so they only have to be started once
  Worker := @FWorkers[Index];

  BeginRounding(Rounding);
  try
    try


      // 1) Prepare the polygons, PolygonsPerTask polygons at a time

      repeat
        First := AtomicAdd(FNext, PolygonsPerTask) - PolygonsPerTask;
        if (First >= FCount) then
          break;
        Last := Min(First + PolygonsPerTask, FCount) - 1;

        for i := First to Last do
          PreparePolygon(Worker, @FCommands[i]);

        // The thread that prepares the last polygon builds the bands
        if (AtomicAdd(FPrepared, Last - First + 1) = FCount) then
        begin
          BuildBands;
          AtomicAdd(FBandsReady, 1);
        end;
      until False;

      // Wait for the other threads to complete their polygons
      if (not WaitForFlag(FBandsReady)) then
        Exit;


      // 2) Render the bands

      repeat
        Band := AtomicAdd(FNextBand, 1) - 1;
        if (Band >= FBandCount) then
          break;

        FirstY := FBandBase + Band * FBandSize;
        LastY := FirstY + FBandSize - 1;

        for k := FBandStart[Band] to FBandStart[Band + 1] - 1 do
        begin
          Worker.Command := @FCommands[FBandItems[k]];
          RenderRows(Worker, FirstY, LastY);
        end;
      until False;

    except
      // Release threads waiting for us
      AtomicAdd(FAborted, 1);
      raise;
    end;
  finally
    EndRounding(Rounding);
  end;
end;

//------------------------------------------------------------------------------

procedure TPolygonRenderer32VPRMT.RenderSerial;
var
  Rounding: TRounding;
  i: Integer;
  Worker: PVPRBatchWorker;
begin
  // Render each polygon as soon as it has been prepared, while the data is still
  // in the cache
  Worker := @FWorkers[0];
  BeginRounding(Rounding);
  try
    for i := 0 to FCount - 1 do
    begin
      Worker.Command := @FCommands[i];
      PreparePolygon(Worker, Worker.Command);
      RenderRows(Worker, Worker.Command.Polygon.Top, Worker.Command.Polygon.Bottom);
      WorkerMemoryReset(Worker.Memory);
    end;
  finally
    EndRounding(Rounding);
  end;
end;

//------------------------------------------------------------------------------

const
  // Number of microseconds WaitForFlag spins before it starts to give the CPU
  // to other threads
  // The wait is usually very short
  WaitForFlagSpinTime = 40;

// Returns False if another thread failed
function TPolygonRenderer32VPRMT.WaitForFlag(var Flag: Integer): Boolean;
{$if not defined(FPC)}
var
  Start, Limit: Int64;
  i: Integer;
{$ifend}
begin
  // TSpinWait isn't used since it calls Sleep(1) (which can take up to 15 ms)
{$if defined(FPC)}
  while (VolatileRead(Flag) = 0) do
  begin
    if (VolatileRead(FAborted) <> 0) then
      Exit(False);
    ThreadSwitch;
  end;
{$else}
  if (VolatileRead(Flag) = 0) then
  begin
    // Spin for a while
    // The timestamp is only read once per 32 pauses (reading it costs more than a pause)
    Limit := (TStopwatch.Frequency * WaitForFlagSpinTime) div 1000000;
    Start := TStopwatch.GetTimeStamp;
    repeat
      for i := 1 to 32 do
      begin
        if (VolatileRead(FAborted) <> 0) then
          Exit(False);
        YieldProcessor; // PAUSE - tells the CPU that we are spinning
        if (VolatileRead(Flag) <> 0) then
          Exit(True);
      end;
    until (TStopwatch.GetTimeStamp - Start > Limit);

    // Keep waiting, but let other threads run between the checks
    while (VolatileRead(Flag) = 0) do
    begin
      if (VolatileRead(FAborted) <> 0) then
        Exit(False);
      TThread.Yield;
    end;
  end;
{$ifend}
  Result := True;
end;

(* Old version: fixed number of spins
function TPolygonRenderer32VPRMT.WaitForFlag(var Flag: Integer): Boolean;
var
  Spins: Integer;
begin
  // The wait is usually very short.
  // TSpinWait isn't used since it calls Sleep(1) which can take up to 15 mS.
  Spins := 0;
  while (VolatileRead(Flag) = 0) do
  begin
    if (VolatileRead(FAborted) <> 0) then
      Exit(False);
    Inc(Spins);
{$if defined(FPC)}
    ThreadSwitch;
{$else}
    if (Spins < 1000) then
      YieldProcessor
    else
      TThread.Yield;
{$ifend}
  end;
  Result := True;
end;
*)

//------------------------------------------------------------------------------

procedure TPolygonRenderer32VPRMT.Flush;
var
  i, j: Integer;
  ThreadCount: Integer;
  Threshold: Integer;
  Fillers: array of TCustomPolygonFiller;
  FillerCount: Integer;
  LastFiller: TCustomPolygonFiller;
  FillerSet: TDictionary<TCustomPolygonFiller, Boolean>;
  ChangedBounds: TFloatRect;
begin
  if (FCount = 0) then
    Exit;

  // Copy, since FChangedBounds is reset below.
  // if rendering fails, the exception skips the notification.
  ChangedBounds := FChangedBounds;

  try
    if (FBandHeight < 1) then
      FBandHeight := DefaultBandHeight;

    ThreadCount := GetEffectiveThreadCount;

    // Small batches are faster with a single thread
    Threshold := FMinParallelPixels;
    if (Threshold < 0) then
    begin
{$if defined(USE_THREAD_POOL)}
      if (FUseThreadPool) then
        Threshold := MinParallelPixelsPool
      else
{$ifend}
        Threshold := MinParallelPixelsPPL;
    end;
    if (ThreadCount > 1) and (EstimateWork(FStats) < Threshold) then
      ThreadCount := 1;

    // The workers are kept between batches
    if (Length(FWorkers) < ThreadCount) then
    begin
      j := Length(FWorkers);
      SetLength(FWorkers, ThreadCount);
      for i := j to ThreadCount - 1 do
      begin
        FWorkers[i].SpanData := nil;
        FWorkers[i].SpanCapacity := 0;
        FWorkers[i].AlphaValues := nil;
        FWorkers[i].AlphaCapacity := 0;
      end;
    end;
    for i := 0 to ThreadCount - 1 do
      FWorkers[i].Memory.Pool := FMemoryPool;

    FBandSize := FBandHeight;

    // Make a list of the fillers used
    // Consecutive polygons usually use the same filler (we only look it up when it changes)
    Fillers := nil;
    FillerCount := 0;
    LastFiller := nil;
    FillerSet := nil;
    try
      for i := 0 to FCount - 1 do
        if (FCommands[i].Filler <> nil) and (FCommands[i].Filler <> LastFiller) then
        begin
          LastFiller := FCommands[i].Filler;

          if (FillerCount > 0) then
          begin
            if (FillerSet = nil) then
            begin
              FillerSet := TDictionary<TCustomPolygonFiller, Boolean>.Create;
              FillerSet.Add(Fillers[0], True);
            end;
            if (FillerSet.ContainsKey(LastFiller)) then
              continue;
            FillerSet.Add(LastFiller, True);
          end;

          if (FillerCount = Length(Fillers)) then
            SetLength(Fillers, Max(4, FillerCount * 2));
          Fillers[FillerCount] := LastFiller;
          Inc(FillerCount);
        end;
    finally
      FillerSet.Free;
    end;

    for i := 0 to FillerCount - 1 do
      Fillers[i].BeginRendering;
    try

      try

        if (ThreadCount = 1) then
          RenderSerial
        else
        begin
          // Prepare the polygons and render the bands in parallel (see DoWork)
          FNext := 0;
          FPrepared := 0;
          FBandsReady := 0;
          FNextBand := 0;
          FAborted := 0;
          FBandCount := 0;
          RunWorkers(ThreadCount, DoWork);
        end;

      except
        // The exception may have left values in the span buffers
        // Free them so the next batch starts with empty buffers
        for i := 0 to High(FWorkers) do
          FreeSpanData(@FWorkers[i]);
        raise;
      end;

    finally
      for i := 0 to FillerCount - 1 do
        Fillers[i].EndRendering;
    end;

  finally
    for i := 0 to FCount - 1 do
    begin
      FCommands[i].Points := nil;
      FCommands[i].Filler := nil;
      FCommands[i].Bitmap := nil;
    end;
    FCount := 0;
    FBandItems := nil;
    FChangedBounds := EmptyBounds;
    FillChar(FStats, SizeOf(FStats), 0);
    for i := 0 to High(FWorkers) do
      WorkerMemoryRelease(FWorkers[i].Memory);
    if (FMaxMemory > 0) then
      FMemoryPool.EndBatch(Int64(FMaxMemory) * 1024 * 1024)
    else
      FMemoryPool.EndBatch(High(Int64));
  end;

  if (ChangedBounds.Left <= ChangedBounds.Right) then
    Bitmap.Changed(MakeRect(ChangedBounds, rrOutside));
end;


//------------------------------------------------------------------------------
//
//      TPolygonRenderer32LCDMT
//
//------------------------------------------------------------------------------
procedure TPolygonRenderer32LCDMT.SetPoints(var Command: TVPRBatchCommand;
  const Points: TArrayOfArrayOfFloatPoint; const ClipRect: TFloatRect);
begin
  Command.ClipRect := GetClipRectLCD(ClipRect, Bitmap.Width, Command.ClipLeft, Command.ClipRight);
  // ScalePolyPolygon returns a copy of the points
  Command.Points := ClipPolyPolygon(ScalePolyPolygon(Points, 3, 1), Command.ClipRect);
  Command.Filler := nil;
  Command.FillMode := FillMode;
  Command.SoftFilter := False;
  Command.RenderSpan := BatchRenderSpanLCD;
end;

function TPolygonRenderer32LCDMT.GetChangedBounds(const Command: TVPRBatchCommand): TFloatRect;
begin
  Result := inherited GetChangedBounds(Command);
  if (Result.Left > Result.Right) then
    Exit;

  // The points are scaled, and the LCD filter also affects the pixels to the left
  // and right
  Result.Left := Max(Floor(Result.Left / 3) - 1, Command.ClipLeft);
  Result.Right := Min(Ceil(Result.Right / 3) + 1, Command.ClipRight);
end;

procedure TPolygonRenderer32LCDMT.PolyPolygonFS(const Points: TArrayOfArrayOfFloatPoint;
  const ClipRect: TFloatRect);
{$IFDEF CHANGENOTIFICATIONS}
var
  Command: TVPRBatchCommand;
  Bounds: TFloatRect;
{$ENDIF}
begin
  if (Bitmap.MeasuringMode) then
  begin
{$IFDEF CHANGENOTIFICATIONS}
    // Nothing is rendered in measuring mode, the bitmap is just notified
    if (TBitmap32Access(Bitmap).LockUpdateCount = 0) then
    begin
      SetPoints(Command, Points, ClipRect);
      Bounds := GetChangedBounds(Command);
      if (Bounds.Left <= Bounds.Right) then
        Bitmap.Changed(MakeRect(Bounds, rrOutside));
    end;
{$ENDIF}
    Exit;
  end;

  // Without an active batch the polygon is rendered as a batch of one
  BeginDraw;
  try
    inherited;
  finally
    EndDraw;
  end;
end;

//------------------------------------------------------------------------------

procedure TPolygonRenderer32LCD2MT.SetPoints(var Command: TVPRBatchCommand;
  const Points: TArrayOfArrayOfFloatPoint; const ClipRect: TFloatRect);
begin
  inherited;
  Command.SoftFilter := True;
end;

//------------------------------------------------------------------------------

initialization
  RegisterPolygonRenderer(TPolygonRenderer32VPRMT);
  RegisterPolygonRenderer(TPolygonRenderer32LCDMT);
  RegisterPolygonRenderer(TPolygonRenderer32LCD2MT);

finalization
{$if defined(USE_THREAD_POOL)}
  GThreadPool.Free;
  GThreadPool := nil;
{$ifend}
end.
