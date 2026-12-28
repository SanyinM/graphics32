unit GR32_Polygons.Threading;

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

uses
  Classes,
  GR32,
  GR32_Polygons;

//------------------------------------------------------------------------------
//
//      TCustomPolygonRenderer32MT
//
//------------------------------------------------------------------------------
// Base class of the multi-threaded polygon renderers. Contains the settings, and
// runs the threads.
//
// Descendants record the polygons between BeginDraw and EndDraw, and render them
// in Flush. The destructor must call Flush.
//------------------------------------------------------------------------------
type
  TWorkerProc = procedure(Index: Integer) of object;

  TCustomPolygonRenderer32MT = class(TPolygonRenderer32VPR, IPolygonRendererBatching)
  private
    FThreadCount: Integer;
    FBandHeight: Integer;
    FMaxBatchSize: Integer;
    FMaxMemory: Integer;
    FMinParallelPixels: Integer;
    FUseThreadPool: Boolean;
  protected
    FBatchLevel: Integer;               // > 0 between BeginDraw and EndDraw

    // Run Worker(0..Count-1) in parallel
    procedure RunWorkers(Count: Integer; Worker: TWorkerProc);
    // The same without waiting. The calling thread isn't used until FinishWorkers, where
    // it runs Worker(0). AcquireWorkers fails if the thread pool can't be used.
    function AcquireWorkers(Count: Integer): Boolean;
    procedure StartWorkers(Count: Integer; Worker: TWorkerProc);
    // There is more to do. Worker is called again in the threads where it has returned.
    procedure NotifyWorkers(Count: Integer);
    function WorkersActive: Boolean;
    procedure FinishWorkers;
    procedure ReleaseWorkers;
    function GetEffectiveThreadCount: Integer;
    procedure SetBitmap(const Value: TCustomBitmap32); override;
  public
    constructor Create; overload; override;

    // IPolygonRendererBatching
    procedure BeginDraw;
    procedure EndDraw;

    // Render the recorded polygons now
    procedure Flush; virtual; abstract;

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
    // starting the threads would cost more than they save.
    // -1 (the default) = Depends on UseThreadPool. 0 = Always use multiple threads
    property MinParallelPixels: Integer read FMinParallelPixels write FMinParallelPixels;
    // Use our own thread pool instead of TParallel.For. It starts much faster.
    // TParallel.For is still used if the pool is in use by another renderer.
    property UseThreadPool: Boolean read FUseThreadPool write FUseThreadPool;
  end;

const
  DefaultBandHeight = 16;

{$if defined(USE_THREAD_POOL)}
var
  // Number of microseconds an idle thread waits for more work before it goes to
  // sleep. Waking a sleeping thread takes longer.
  VPRThreadPoolSpinTime: Integer = 50;
{$ifend}

function AtomicAdd(var Target: Integer; Increment: Integer): Integer; {$IFDEF USEINLINING} inline; {$ENDIF}

// Store Value if Target is Comparand. Returns the previous value.
function AtomicCompareExchange(var Target: Integer; Value, Comparand: Integer): Integer; {$IFDEF USEINLINING} inline; {$ENDIF}

function VolatileRead(var Value: Integer): Integer;


//------------------------------------------------------------------------------
//------------------------------------------------------------------------------
//------------------------------------------------------------------------------

implementation

uses
{$if defined(USE_PPL)}
  System.Threading,
{$ifend}
  SysUtils,
  SyncObjs,
  GR32_System;

const
  DefaultMaxBatchSize = 16384;
  DefaultMaxMemory = 128;               // MB


//------------------------------------------------------------------------------
//
//      Atomic functions
//
//------------------------------------------------------------------------------
function AtomicAdd(var Target: Integer; Increment: Integer): Integer; {$IFDEF USEINLINING} inline; {$ENDIF}
begin
{$if defined(FPC)}
  Result := InterlockedExchangeAdd(Target, Increment) + Increment;
{$else}
  Result := AtomicIncrement(Target, Increment);
{$ifend}
end;

function AtomicCompareExchange(var Target: Integer; Value, Comparand: Integer): Integer; {$IFDEF USEINLINING} inline; {$ENDIF}
begin
{$if defined(FPC)}
  Result := InterlockedCompareExchange(Target, Value, Comparand);
{$else}
  Result := AtomicCmpExchange(Target, Value, Comparand);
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
// like TPolygonRenderer32VPRMT.DoWork does.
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
    procedure Notify(Count: Integer);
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
  Thread: TVPRPoolThread;
begin
  // A DLL can't wait for its threads while it's being unloaded, so keep it loaded
  if (IsLibrary) and (FThreads = nil) then
    SafeLoadLibrary(GetModuleName(HInstance));

  while (Length(FThreads) < Count - 1) do
  begin
    i := Length(FThreads);
    Thread := TVPRPoolThread.Create(Self, i + 1);
    SetLength(FThreads, i + 1);
    FThreads[i] := Thread;
    Thread.FSeen := FGeneration;
    Thread.Start;
  end;
end;

// Start the job in all threads except the calling one
procedure TVPRThreadPool.Start(Count: Integer; const Proc: TWorkerProc);
begin
  FJobProc := Proc;
  FJobCount := Count;
  FError := nil;

  // Open the job and wake the threads
  AtomicExchange(FState, JobOpen);
  Notify(Count);
end;

// Wake the threads. Those that have already finished their part of the job do it again.
procedure TVPRThreadPool.Notify(Count: Integer);
var
  i: Integer;
begin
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
//      TCustomPolygonRenderer32MT
//
//------------------------------------------------------------------------------
constructor TCustomPolygonRenderer32MT.Create;
begin
  inherited Create;
  FBandHeight := DefaultBandHeight;
  FMaxBatchSize := DefaultMaxBatchSize;
  FMaxMemory := DefaultMaxMemory;
  FMinParallelPixels := -1;
  FUseThreadPool := True;
end;

//------------------------------------------------------------------------------

procedure TCustomPolygonRenderer32MT.BeginDraw;
begin
  Inc(FBatchLevel);
end;

procedure TCustomPolygonRenderer32MT.EndDraw;
begin
  Assert(FBatchLevel > 0, 'Unpaired EndDraw');
  Dec(FBatchLevel);
  if (FBatchLevel = 0) then
    Flush;
end;

//------------------------------------------------------------------------------

procedure TCustomPolygonRenderer32MT.SetBitmap(const Value: TCustomBitmap32);
begin
  if (Value <> Bitmap) then
    Flush;
  inherited;
end;

//------------------------------------------------------------------------------

function TCustomPolygonRenderer32MT.GetEffectiveThreadCount: Integer;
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

procedure TCustomPolygonRenderer32MT.RunWorkers(Count: Integer; Worker: TWorkerProc);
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

function TCustomPolygonRenderer32MT.AcquireWorkers(Count: Integer): Boolean;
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

procedure TCustomPolygonRenderer32MT.StartWorkers(Count: Integer; Worker: TWorkerProc);
begin
{$if defined(USE_THREAD_POOL)}
  GThreadPool.Start(Count, Worker);
{$ifend}
end;

procedure TCustomPolygonRenderer32MT.NotifyWorkers(Count: Integer);
begin
{$if defined(USE_THREAD_POOL)}
  GThreadPool.Notify(Count);
{$ifend}
end;

function TCustomPolygonRenderer32MT.WorkersActive: Boolean;
begin
{$if defined(USE_THREAD_POOL)}
  Result := GThreadPool.Active;
{$else}
  Result := False;
{$ifend}
end;

procedure TCustomPolygonRenderer32MT.FinishWorkers;
begin
{$if defined(USE_THREAD_POOL)}
  try
    GThreadPool.Finish;
  finally
    GThreadPool.Release;
  end;
{$ifend}
end;

procedure TCustomPolygonRenderer32MT.ReleaseWorkers;
begin
{$if defined(USE_THREAD_POOL)}
  GThreadPool.Release;
{$ifend}
end;

//------------------------------------------------------------------------------

{$if defined(USE_THREAD_POOL)}
initialization

finalization
  // In a DLL Windows has already ended the threads. TThread.Free would wait forever
  // for a thread that was ended before it started.
  if (not IsLibrary) then
    GThreadPool.Free;
  GThreadPool := nil;
{$ifend}
end.
