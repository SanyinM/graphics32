unit TestPolygonsMT;

// Tests of the multi-threaded polygon renderers in GR32_Polygons.MT and
// GR32_Polygons.VPR3.
//
// The renderers must produce exactly the same pixels as the single-threaded
// renderers they are based on, so most of the tests just compare the two.
// Problems that the renderers have in common can't be found that way. They have
// their own tests.

interface

uses
  Classes, Types,
  TestFramework,
  GR32,
  GR32_Polygons,
  GR32_Polygons.Threading,
  GR32_Polygons.MT;

type
  TPolygonRenderer32MTClass = class of TCustomPolygonRenderer32MT;

  TShape = record
    Points: TArrayOfArrayOfFloatPoint;
    Color: TColor32;
    FillMode: TPolyFillMode;
    Filler: TCustomPolygonFiller;
    Clipped: Boolean;
    ClipRect: TFloatRect;
  end;

  TScene = array of TShape;

  TCustomTestPolygonsMT = class(TTestCase)
  private
    FReferenceClass: TPolygonRenderer32Class;
    FRendererClass: TPolygonRenderer32MTClass;
    FExpected: TBitmap32;
    FActual: TBitmap32;
    FRenderer: TCustomPolygonRenderer32MT;
    FFiller: TCustomPolygonFiller;
  protected
    procedure SetUp; override;
    procedure TearDown; override;

    procedure CheckSameBitmap(Expected, Actual: TBitmap32; const Msg: string);
    // Draw the scene with the single-threaded renderer
    procedure DrawExpected(const Scene: TScene);
    // Draw the scene in one batch and compare the result with DrawExpected
    procedure CheckBatch(const Msg: string; const Scene: TScene);
    // VPR3 can start rendering before EndDraw
    procedure SetRenderWhileRecording(Value: Boolean);

    property Renderer: TCustomPolygonRenderer32MT read FRenderer;
  public
    property ReferenceClass: TPolygonRenderer32Class read FReferenceClass write FReferenceClass;
    property RendererClass: TPolygonRenderer32MTClass read FRendererClass write FRendererClass;
  end;

  // Tests for all the multi-threaded renderers
  TTestPolygonsMT = class(TCustomTestPolygonsMT)
  private
    FAreas: array of TRect;
    procedure AreaChangedHandler(Sender: TObject; const Area: TRect; const Info: Cardinal);
  published
    procedure CreateFromClassReference;

    // Same pixels as the single-threaded renderer
    procedure WithoutBatch;
    procedure ThreadCount;
    procedure BandHeight;
    procedure MergeMode;
    procedure LongSpans;
    procedure ReusedPoints;
    procedure ReusedRenderer;

    // Batching
    procedure RenderedByEndDraw;
    procedure FlushInsideBatch;
    procedure MaxBatchSize;
    procedure MaxMemory;

    // Edges
    procedure ClipRect;
    procedure ChangedArea;

    procedure SimultaneousRenderers;
  end;

  // Tests for the renderers with support for fillers
  TTestPolygonsMTFiller = class(TCustomTestPolygonsMT)
  published
    procedure FillerException;
    procedure SimultaneousFillerExceptions;
  end;

  // Tests for the renderers that can render while the polygons are being recorded
  TTestPolygonsMTRecording = class(TCustomTestPolygonsMT)
  published
    procedure SamePixels;
    procedure ManyChunks;
    procedure StartsBeforeEndDraw;
    procedure FlushWaits;
    procedure FillersStartedOnce;
    procedure ContinueAfterException;
    procedure FreedInsideBatch;
    procedure TwoRenderers;
{$ifndef FPC}
    procedure NoAllocationsInThreads;
{$endif}
  end;

  // Tests for the LCD renderers
  TTestPolygonsMTLCD = class(TCustomTestPolygonsMT)
  published
    procedure LeftEdge;
    procedure Filter;
  end;

implementation

uses
{$ifndef FPC}
  Windows,
{$endif}
  SysUtils,
  Math,

  GR32_LowLevel,
  GR32_ColorGradients,
  GR32_VectorUtils,
  GR32_Polygons.VPR3;

{$RANGECHECKS OFF}

const
  BitmapWidth = 320;
  BitmapHeight = 240;

  BackgroundColor = TColor32($FFF0F0F0);

type
  EFillerError = class(Exception);

  // Fills the polygon with a solid color. Raises an exception in one of the rows.
  TFailingFiller = class(TCustomPolygonFiller)
  private
    FFailRow: Integer;
    FDelay: Integer;
    FActive: Integer;
    FStarted: Integer;
    procedure DoFillLine(Dst: PColor32; DstX, DstY, Length: Integer; AlphaValues: PColor32; CombineMode: TCombineMode);
  protected
    function GetFillLine: TFillLineEvent; override;
  public
    procedure BeginRendering; override;
    procedure EndRendering; override;

    property FailRow: Integer read FFailRow write FFailRow;
    property Delay: Integer read FDelay write FDelay; // Milliseconds per row
    property Active: Integer read FActive; // BeginRendering calls without a matching EndRendering
    property Started: Integer read FStarted; // BeginRendering calls
  end;

procedure TFailingFiller.BeginRendering;
begin
  inherited;
  Inc(FActive);
  Inc(FStarted);
end;

procedure TFailingFiller.EndRendering;
begin
  Dec(FActive);
  inherited;
end;

function TFailingFiller.GetFillLine: TFillLineEvent;
begin
  Result := DoFillLine;
end;

procedure TFailingFiller.DoFillLine(Dst: PColor32; DstX, DstY, Length: Integer; AlphaValues: PColor32;
  CombineMode: TCombineMode);
begin
  if (DstY = FFailRow) then
    raise EFillerError.CreateFmt('Filler failed in row %d', [DstY]);
  if (FDelay > 0) then
    Sleep(FDelay);

  FillLongword(Dst^, Length, clRed32);
end;

//------------------------------------------------------------------------------
//
//      Scenes
//
//------------------------------------------------------------------------------
function RandomPoint: TFloatPoint;
begin
  // Some of the shapes are partly outside the bitmap
  Result := FloatPoint(Random * (BitmapWidth + 40) - 20, Random * (BitmapHeight + 40) - 20);
end;

function RandomColor: TColor32;
begin
  // Translucent, so the result depends on the drawing order
  Result := Color32(Random(256), Random(256), Random(256), 64 + Random(156));
end;

function MakeShape(const Points: TArrayOfArrayOfFloatPoint; Color: TColor32; FillMode: TPolyFillMode = pfWinding): TShape;
begin
  Result.Points := Points;
  Result.Color := Color;
  Result.FillMode := FillMode;
  Result.Filler := nil;
  Result.Clipped := False;
end;

// Overlapping shapes of different sizes with changing color, fill mode, filler and
// clip rect
function MakeMixedScene(Count, Seed: Integer; Filler: TCustomPolygonFiller = nil): TScene;
var
  i: Integer;
  P: TFloatPoint;
begin
  RandSeed := Seed;
  SetLength(Result, Count);
  for i := 0 to Count-1 do
  begin
    P := RandomPoint;
    case i mod 6 of
      0: Result[i] := MakeShape(PolyPolygon(Circle(P.X, P.Y, 2 + Random * 5, 12)), RandomColor);
      1: Result[i] := MakeShape(PolyPolygon(Star(P.X, P.Y, 5.0, 40.0, 7)), RandomColor, pfAlternate);
      2: Result[i] := MakeShape(PolyPolygon(BuildPolyline([RandomPoint, RandomPoint, RandomPoint], 1.5)), RandomColor);
      3: // Ring
        Result[i] := MakeShape([Circle(P.X, P.Y, 12, 24), ReversePolygon(Circle(P.X, P.Y, 6, 16))], RandomColor);
      4:
        begin
          Result[i] := MakeShape(PolyPolygon(Circle(P.X, P.Y, 10 + Random(50), 40)), RandomColor);
          Result[i].Filler := Filler;
        end;
      5:
        begin
          Result[i] := MakeShape(PolyPolygon(Circle(P.X, P.Y, 20 + Random(60), 40)), RandomColor);
          Result[i].Clipped := True;
          Result[i].ClipRect := FloatRect(40.5, 30.25, 250.75, 200);
        end;
    end;
  end;
end;

// Shapes with many long edges. They need a lot of memory
function MakeComplexScene(Count: Integer): TScene;
var
  i: Integer;
begin
  RandSeed := 1;
  SetLength(Result, Count);
  for i := 0 to Count-1 do
    Result[i] := MakeShape(PolyPolygon(Star(BitmapWidth / 2 + Random * 20, BitmapHeight / 2 + Random * 20, 5.0, 100.0, 100)),
      RandomColor, pfAlternate);
end;

procedure DrawShape(Renderer: TPolygonRenderer32; const Shape: TShape);
begin
  Renderer.Color := Shape.Color;
  Renderer.FillMode := Shape.FillMode;
  Renderer.Filler := Shape.Filler;
  if (Shape.Clipped) then
    Renderer.PolyPolygonFS(Shape.Points, Shape.ClipRect)
  else
    Renderer.PolyPolygonFS(Shape.Points);
end;

procedure DrawScene(Renderer: TPolygonRenderer32; const Scene: TScene);
var
  i: Integer;
begin
  for i := 0 to High(Scene) do
    DrawShape(Renderer, Scene[i]);
end;

procedure DrawBatch(Renderer: TCustomPolygonRenderer32MT; const Scene: TScene);
begin
  Renderer.BeginDraw;
  try
    DrawScene(Renderer, Scene);
  finally
    Renderer.EndDraw;
  end;
end;

function SameBitmap(A, B: TBitmap32): Boolean;
begin
  Result := (A.Width = B.Width) and (A.Height = B.Height) and
    CompareMem(A.Bits, B.Bits, A.Width * A.Height * SizeOf(TColor32));
end;

//------------------------------------------------------------------------------
//
//      TRenderThread
//
//------------------------------------------------------------------------------
// Draws the same scene many times with its own renderer. Every second batch fails
// if a failing scene is specified.
//------------------------------------------------------------------------------
type
  TRenderThread = class(TThread)
  private
    FRenderer: TCustomPolygonRenderer32MT;
    FBitmap: TBitmap32;
    FExpected: TBitmap32;
    FScene: TScene;
    FFailingScene: TScene;
    FIterations: Integer;
    FError: string;
  protected
    procedure Execute; override;
  public
    constructor Create(RendererClass: TPolygonRenderer32MTClass; UseThreadPool: Boolean; AExpected: TBitmap32;
      const AScene, AFailingScene: TScene; AIterations: Integer);
    destructor Destroy; override;
    property Error: string read FError;
  end;

constructor TRenderThread.Create(RendererClass: TPolygonRenderer32MTClass; UseThreadPool: Boolean;
  AExpected: TBitmap32; const AScene, AFailingScene: TScene; AIterations: Integer);
begin
  inherited Create(True);
  FExpected := AExpected;
  FScene := AScene;
  FFailingScene := AFailingScene;
  FIterations := AIterations;
  FBitmap := TBitmap32.Create(AExpected.Width, AExpected.Height);
  FBitmap.CombineMode := AExpected.CombineMode;
  FRenderer := RendererClass.Create;
  FRenderer.Bitmap := FBitmap;
  FRenderer.UseThreadPool := UseThreadPool;
  FRenderer.ThreadCount := 4;
  FRenderer.MinParallelPixels := 0;
end;

destructor TRenderThread.Destroy;
begin
  inherited; // Waits for the thread
  FRenderer.Free;
  FBitmap.Free;
end;

procedure TRenderThread.Execute;
var
  i: Integer;
  Failed: Boolean;
begin
  try
    for i := 1 to FIterations do
    begin
      if (Length(FFailingScene) > 0) and (Odd(i)) then
      begin
        Failed := False;
        try
          DrawBatch(FRenderer, FFailingScene);
        except
          on E: EFillerError do
            Failed := True;
        end;
        if (not Failed) then
        begin
          FError := Format('Batch %d: The exception was lost', [i]);
          Exit;
        end;
      end;

      FBitmap.Clear(BackgroundColor);
      DrawBatch(FRenderer, FScene);
      if (not SameBitmap(FExpected, FBitmap)) then
      begin
        FError := Format('Batch %d: Wrong pixels', [i]);
        Exit;
      end;
    end;
  except
    on E: Exception do
      FError := Format('%s: %s', [E.ClassName, E.Message]);
  end;
end;

//------------------------------------------------------------------------------
//
//      TCustomTestPolygonsMT
//
//------------------------------------------------------------------------------
procedure TCustomTestPolygonsMT.SetUp;
var
  Gradient: TLinearGradientPolygonFiller;
begin
  inherited;
  FExpected := TBitmap32.Create(BitmapWidth, BitmapHeight);
  FActual := TBitmap32.Create(BitmapWidth, BitmapHeight);

  Gradient := TLinearGradientPolygonFiller.Create;
  FFiller := Gradient;
  Gradient.SimpleGradient(FloatPoint(0, 0), $C0FF0000, FloatPoint(BitmapWidth, BitmapHeight), $C00000FF);

  FRenderer := RendererClass.Create;
  FRenderer.Bitmap := FActual;
  // Use threads even if the computer only has one or two processors, and also for
  // small batches
  FRenderer.ThreadCount := 4;
  FRenderer.MinParallelPixels := 0;
end;

procedure TCustomTestPolygonsMT.TearDown;
begin
  FRenderer.Free;
  FFiller.Free;
  FActual.Free;
  FExpected.Free;
  inherited;
end;

procedure TCustomTestPolygonsMT.CheckSameBitmap(Expected, Actual: TBitmap32; const Msg: string);
var
  X, Y: Integer;
begin
  if (not SameBitmap(Expected, Actual)) then
    for Y := 0 to Expected.Height-1 do
      for X := 0 to Expected.Width-1 do
        if (Expected.Pixel[X, Y] <> Actual.Pixel[X, Y]) then
          CheckEquals(IntToHex(Expected.Pixel[X, Y], 8), IntToHex(Actual.Pixel[X, Y], 8),
            Format('%s, pixel (%d, %d)', [Msg, X, Y]));
  Check(True); // Count the comparison, DUnit can fail tests without any
end;

procedure TCustomTestPolygonsMT.DrawExpected(const Scene: TScene);
var
  Reference: TPolygonRenderer32;
begin
  Reference := ReferenceClass.Create(FExpected);
  try
    FExpected.Clear(BackgroundColor);
    DrawScene(Reference, Scene);
  finally
    Reference.Free;
  end;
end;

procedure TCustomTestPolygonsMT.CheckBatch(const Msg: string; const Scene: TScene);
begin
  DrawExpected(Scene);
  FActual.Clear(BackgroundColor);
  DrawBatch(Renderer, Scene);
  CheckSameBitmap(FExpected, FActual, Msg);
end;

procedure TCustomTestPolygonsMT.SetRenderWhileRecording(Value: Boolean);
begin
  if (Renderer is TPolygonRenderer32VPR3MT) then
    TPolygonRenderer32VPR3MT(Renderer).RenderWhileRecording := Value;
end;

//------------------------------------------------------------------------------
//
//      TTestPolygonsMT
//
//------------------------------------------------------------------------------
procedure TTestPolygonsMT.AreaChangedHandler(Sender: TObject; const Area: TRect; const Info: Cardinal);
begin
  SetLength(FAreas, Length(FAreas) + 1);
  FAreas[High(FAreas)] := Area;
end;

procedure TTestPolygonsMT.CreateFromClassReference;
var
  BaseClass: TPolygonRenderer32Class;
  Instance: TPolygonRenderer32;
  Scene: TScene;
begin
  // Create(Bitmap) is not virtual. It must call the virtual constructor, otherwise
  // the renderer isn't initialized.
  BaseClass := RendererClass;
  Scene := MakeMixedScene(30, 1);
  DrawExpected(Scene);

  FActual.Clear(BackgroundColor);
  Instance := BaseClass.Create(FActual);
  try
    CheckEquals(Renderer.BandHeight, TCustomPolygonRenderer32MT(Instance).BandHeight, 'BandHeight');
    CheckEquals(Renderer.MaxBatchSize, TCustomPolygonRenderer32MT(Instance).MaxBatchSize, 'MaxBatchSize');
    CheckEquals(Renderer.MaxMemory, TCustomPolygonRenderer32MT(Instance).MaxMemory, 'MaxMemory');
    DrawBatch(TCustomPolygonRenderer32MT(Instance), Scene);
  finally
    Instance.Free;
  end;
  CheckSameBitmap(FExpected, FActual, 'Create(Bitmap)');
end;

procedure TTestPolygonsMT.WithoutBatch;
var
  Scene: TScene;
begin
  Scene := MakeMixedScene(120, 2, FFiller);
  DrawExpected(Scene);
  FActual.Clear(BackgroundColor);
  DrawScene(Renderer, Scene);
  CheckSameBitmap(FExpected, FActual, 'Without BeginDraw');
end;

procedure TTestPolygonsMT.ThreadCount;
var
  Scene: TScene;
  Threads: Integer;
  UseThreadPool: Boolean;
begin
  Scene := MakeMixedScene(300, 3, FFiller);
  for UseThreadPool := False to True do
    for Threads in [0, 1, 2, 3, 4, 8, 16] do
    begin
      Renderer.UseThreadPool := UseThreadPool;
      Renderer.ThreadCount := Threads;
      CheckBatch(Format('ThreadCount=%d, UseThreadPool=%s', [Threads, BoolToStr(UseThreadPool)]), Scene);
    end;
end;

procedure TTestPolygonsMT.BandHeight;
const
  Heights: array[0..5] of Integer = (1, 7, 16, 64, BitmapHeight, 1000);
var
  Scene: TScene;
  i: Integer;
begin
  Scene := MakeMixedScene(200, 4, FFiller);
  for i := 0 to High(Heights) do
  begin
    Renderer.BandHeight := Heights[i];
    CheckBatch(Format('BandHeight=%d', [Heights[i]]), Scene);
  end;
end;

procedure TTestPolygonsMT.MergeMode;
begin
  FExpected.CombineMode := cmMerge;
  FActual.CombineMode := cmMerge;
  CheckBatch('cmMerge', MakeMixedScene(200, 5, FFiller));
end;

procedure TTestPolygonsMT.LongSpans;
const
  Alpha: array[Boolean] of Cardinal = ($FF000000, $80000000);
var
  i: Integer;
  P: TFloatPoint;
  Color: TColor32;
  Scene: TScene;
begin
  // Large shapes, with long spans that are completely covered. A renderer can render
  // these in another way than the edges.
  // Opaque pixels reveal small differences in the coverage.
  RandSeed := 6;
  SetLength(Scene, 60);
  for i := 0 to High(Scene) do
  begin
    P := FloatPoint(Random * BitmapWidth, Random * BitmapHeight);
    Color := (RandomColor and $00FFFFFF) or Alpha[Odd(i div 4)];
    case i mod 4 of
      0: Scene[i] := MakeShape(PolyPolygon(Circle(P.X, P.Y, 40 + Random * 100, 200)), Color);
      1: // Ring
        Scene[i] := MakeShape([Circle(P.X, P.Y, 120, 100), ReversePolygon(Circle(P.X, P.Y, 80 + Random * 30, 100))], Color);
      2: // Overlapping, winding number 2 in the middle
        Scene[i] := MakeShape([Circle(P.X, P.Y, 90, 80), Circle(P.X + 60, P.Y, 90, 80)], Color, TPolyFillMode((i div 4) mod 2));
      3: Scene[i] := MakeShape(PolyPolygon(Star(P.X, P.Y, 60.0, 150.0, 5)), Color, pfAlternate);
    end;
  end;

  CheckBatch('Long spans', Scene);
end;

procedure TTestPolygonsMT.ReusedPoints;
var
  Scene: TScene;
  Shape: TShape;
  i, j: Integer;
begin
  // The caller can overwrite the points as soon as PolyPolygonFS returns
  RandSeed := 6;
  SetLength(Scene, 100);
  for i := 0 to High(Scene) do
    Scene[i] := MakeShape(PolyPolygon(BuildPolygonF([
      Random * BitmapWidth, Random * BitmapHeight,
      Random * BitmapWidth, Random * BitmapHeight,
      Random * BitmapWidth, Random * BitmapHeight])), RandomColor);
  DrawExpected(Scene);

  FActual.Clear(BackgroundColor);
  Shape := MakeShape(PolyPolygon(BuildPolygonF([0, 0, 0, 0, 0, 0])), 0);
  Renderer.BeginDraw;
  try
    for i := 0 to High(Scene) do
    begin
      for j := 0 to 2 do
        Shape.Points[0][j] := Scene[i].Points[0][j];
      Shape.Color := Scene[i].Color;
      DrawShape(Renderer, Shape);
    end;
  finally
    Renderer.EndDraw;
  end;
  CheckSameBitmap(FExpected, FActual, 'Overwritten points');
end;

procedure TTestPolygonsMT.ReusedRenderer;
const
  Sizes: array[0..5] of Integer = (300, 1, 40, 500, 0, 100);
var
  i: Integer;
begin
  // The threads keep their memory from one batch to the next
  for i := 0 to High(Sizes) do
    CheckBatch(Format('Batch %d with %d shapes', [i, Sizes[i]]), MakeMixedScene(Sizes[i], 10 + i, FFiller));
end;

procedure TTestPolygonsMT.RenderedByEndDraw;
var
  Scene: TScene;
begin
  SetRenderWhileRecording(False);
  Scene := MakeMixedScene(60, 7);
  FExpected.Clear(BackgroundColor);
  FActual.Clear(BackgroundColor);

  Renderer.BeginDraw;
  try
    Renderer.BeginDraw; // Nested
    try
      DrawScene(Renderer, Scene);
    finally
      Renderer.EndDraw;
    end;
    CheckSameBitmap(FExpected, FActual, 'Before the last EndDraw');
  finally
    Renderer.EndDraw;
  end;

  DrawExpected(Scene);
  CheckSameBitmap(FExpected, FActual, 'After the last EndDraw');
end;

procedure TTestPolygonsMT.FlushInsideBatch;
var
  Reference: TPolygonRenderer32;
  Scene1, Scene2: TScene;
begin
  Scene1 := MakeMixedScene(80, 8, FFiller);
  Scene2 := MakeMixedScene(80, 9, FFiller);

  Reference := ReferenceClass.Create(FExpected);
  try
    FExpected.Clear(BackgroundColor);
    DrawScene(Reference, Scene1);
    FExpected.FillRectTS(50, 50, 200, 150, clLime32);
    DrawScene(Reference, Scene2);
  finally
    Reference.Free;
  end;

  FActual.Clear(BackgroundColor);
  Renderer.BeginDraw;
  try
    DrawScene(Renderer, Scene1);
    Renderer.Flush;
    FActual.FillRectTS(50, 50, 200, 150, clLime32);
    DrawScene(Renderer, Scene2);
  finally
    Renderer.EndDraw;
  end;
  CheckSameBitmap(FExpected, FActual, 'Flush');
end;

procedure TTestPolygonsMT.MaxBatchSize;
const
  Size = 7;
var
  Scene: TScene;
  i: Integer;
begin
  Scene := MakeMixedScene(100, 11, FFiller);
  Renderer.MaxBatchSize := Size;
  CheckBatch('MaxBatchSize', Scene);

  SetRenderWhileRecording(False);

  // The first batch must be rendered when it is full. All the shapes must be visible, since
  // the renderer doesn't have to record the others
  RandSeed := 12;
  SetLength(Scene, Size);
  for i := 0 to High(Scene) do
    Scene[i] := MakeShape(PolyPolygon(Circle(50 + i * 30, 100, 40, 24)), RandomColor);
  DrawExpected(Scene);
  FActual.Clear(BackgroundColor);
  Renderer.BeginDraw;
  try
    for i := 0 to High(Scene) do
      DrawShape(Renderer, Scene[i]);
    CheckSameBitmap(FExpected, FActual, 'Full batch');
  finally
    Renderer.EndDraw;
  end;
end;

procedure TTestPolygonsMT.MaxMemory;
var
  Scene: TScene;
  Empty: TBitmap32;
  Limit: Integer;
  Flushed: Boolean;
begin
  // VPR3 only needs memory for the points
  if (Renderer is TPolygonRenderer32VPR3MT) then
    Scene := MakeComplexScene(700)
  else
    Scene := MakeComplexScene(20);
  for Limit in [0, 1, 2] do
  begin
    Renderer.MaxMemory := Limit;
    CheckBatch(Format('MaxMemory=%d', [Limit]), Scene);
    CheckBatch(Format('MaxMemory=%d, small batch', [Limit]), MakeMixedScene(50, 13));
  end;

  SetRenderWhileRecording(False);

  // Part of the batch must be rendered before EndDraw if there is a limit
  Empty := TBitmap32.Create(BitmapWidth, BitmapHeight);
  try
    Empty.Clear(BackgroundColor);
    for Limit in [0, 1] do
    begin
      Renderer.MaxMemory := Limit;
      FActual.Clear(BackgroundColor);
      Renderer.BeginDraw;
      try
        DrawScene(Renderer, Scene);
        Flushed := not SameBitmap(Empty, FActual);
      finally
        Renderer.EndDraw;
      end;
      CheckEquals(Limit > 0, Flushed, Format('Rendered before EndDraw, MaxMemory=%d', [Limit]));
    end;
  finally
    Empty.Free;
  end;
end;

procedure TTestPolygonsMT.ClipRect;
const
  Clip: TRect = (Left: 60; Top: 50; Right: 200; Bottom: 170);
var
  Scene: TScene;
  i, X, Y: Integer;
begin
  Scene := MakeMixedScene(150, 14, FFiller);
  for i := 0 to High(Scene) do
  begin
    Scene[i].Clipped := True;
    Scene[i].ClipRect := FloatRect(Clip);
  end;
  CheckBatch('ClipRect', Scene);

  for Y := 0 to BitmapHeight-1 do
    for X := 0 to BitmapWidth-1 do
      if (not GR32.PtInRect(Clip, GR32.Point(X, Y))) and (FActual.Pixel[X, Y] <> BackgroundColor) then
        Fail(Format('Pixel (%d, %d) is outside the clip rect', [X, Y]));
end;

procedure TTestPolygonsMT.ChangedArea;
var
  Scene: TScene;
  i, X, Y: Integer;
begin
  FActual.OnAreaChanged := AreaChangedHandler;
  try
    for i := 1 to 200 do
    begin
      Scene := MakeMixedScene(1 + i mod 8, 100 + i);
      FActual.BeginUpdate; // Don't notify about Clear
      FActual.Clear(BackgroundColor);
      FActual.EndUpdate;

      FAreas := nil;
      DrawBatch(Renderer, Scene);
      Check(Length(FAreas) <= 1, 'The bitmap must be notified once per batch');

      for Y := 0 to BitmapHeight-1 do
        for X := 0 to BitmapWidth-1 do
          if (FActual.Pixel[X, Y] <> BackgroundColor) and
            ((Length(FAreas) = 0) or (not GR32.PtInRect(FAreas[0], GR32.Point(X, Y)))) then
            Fail(Format('Scene %d: Pixel (%d, %d) is outside the changed area', [i, X, Y]));
    end;
  finally
    FActual.OnAreaChanged := nil;
  end;
end;

procedure TTestPolygonsMT.SimultaneousRenderers;
var
  Threads: array[0..5] of TRenderThread;
  Scene: TScene;
  i: Integer;
begin
  // Only one renderer at a time can use the thread pool. The others must use
  // TParallel.For instead.
  Scene := MakeMixedScene(150, 15, FFiller);
  DrawExpected(Scene);

  FillChar(Threads, SizeOf(Threads), 0);
  try
    for i := 0 to High(Threads) do
      Threads[i] := TRenderThread.Create(RendererClass, i < 4, FExpected, Scene, nil, 50);
    for i := 0 to High(Threads) do
      Threads[i].Start;
    for i := 0 to High(Threads) do
      Threads[i].WaitFor;
    for i := 0 to High(Threads) do
      CheckEquals('', Threads[i].Error, Format('Renderer %d', [i]));
  finally
    for i := 0 to High(Threads) do
      Threads[i].Free;
  end;
end;

//------------------------------------------------------------------------------
//
//      TTestPolygonsMTFiller
//
//------------------------------------------------------------------------------
procedure TTestPolygonsMTFiller.FillerException;
var
  Filler: TFailingFiller;
  Scene, FailingScene: TScene;
  UseThreadPool, Failed: Boolean;
  Threads, i: Integer;
  Msg: string;
begin
  Filler := TFailingFiller.Create;
  try
    Scene := MakeMixedScene(100, 16, FFiller);
    FailingScene := MakeMixedScene(100, 17, Filler);

    for UseThreadPool := False to True do
      for Threads in [1, 2, 4, 8] do
        for i := 1 to 20 do
        begin
          Renderer.UseThreadPool := UseThreadPool;
          Renderer.ThreadCount := Threads;
          Filler.FailRow := 60 + i * 5;
          Msg := Format('ThreadCount=%d, UseThreadPool=%s, FailRow=%d',
            [Threads, BoolToStr(UseThreadPool), Filler.FailRow]);

          Failed := False;
          try
            DrawBatch(Renderer, FailingScene);
          except
            on E: EFillerError do
              Failed := True;
          end;
          Check(Failed, Msg + ': The exception was lost');
          CheckEquals(0, Filler.Active, Msg + ': EndRendering was not called');

          // The failed batch must not affect the next one
          CheckBatch(Msg, Scene);
        end;
  finally
    // The renderer still references the filler of the last shape
    Renderer.Filler := nil;
    Filler.Free;
  end;
end;

procedure TTestPolygonsMTFiller.SimultaneousFillerExceptions;
var
  Threads: array[0..5] of TRenderThread;
  Fillers: array[0..5] of TFailingFiller;
  Scene: TScene;
  i: Integer;
begin
  Scene := MakeMixedScene(100, 18, FFiller);
  DrawExpected(Scene);

  FillChar(Threads, SizeOf(Threads), 0);
  FillChar(Fillers, SizeOf(Fillers), 0);
  try
    for i := 0 to High(Threads) do
    begin
      Fillers[i] := TFailingFiller.Create;
      Fillers[i].FailRow := 60 + i * 20;
      Threads[i] := TRenderThread.Create(RendererClass, i < 3, FExpected, Scene, MakeMixedScene(100, 19, Fillers[i]), 50);
    end;
    for i := 0 to High(Threads) do
      Threads[i].Start;
    for i := 0 to High(Threads) do
      Threads[i].WaitFor;
    for i := 0 to High(Threads) do
      CheckEquals('', Threads[i].Error, Format('Renderer %d', [i]));
  finally
    for i := 0 to High(Threads) do
      Threads[i].Free;
    for i := 0 to High(Fillers) do
      Fillers[i].Free;
  end;
end;

//------------------------------------------------------------------------------
//
//      Memory manager that counts the allocations in other threads
//
//------------------------------------------------------------------------------
{$ifndef FPC}
var
  OldMemoryManager: TMemoryManagerEx;
  ThreadAllocations: Integer;

procedure CountAllocation;
begin
  if (GetCurrentThreadId <> MainThreadID) then
    AtomicAdd(ThreadAllocations, 1);
end;

function CountingGetMem(Size: NativeInt): Pointer;
begin
  CountAllocation;
  Result := OldMemoryManager.GetMem(Size);
end;

function CountingReallocMem(P: Pointer; Size: NativeInt): Pointer;
begin
  CountAllocation;
  Result := OldMemoryManager.ReallocMem(P, Size);
end;

function CountingAllocMem(Size: NativeInt): Pointer;
begin
  CountAllocation;
  Result := OldMemoryManager.AllocMem(Size);
end;
{$endif}

//------------------------------------------------------------------------------
//
//      TTestPolygonsMTRecording
//
//------------------------------------------------------------------------------
procedure TTestPolygonsMTRecording.SamePixels;
const
  MinPixels: array[0..3] of Integer = (0, 5000, 100000, -1);
var
  Scene: TScene;
  Mode: TCombineMode;
  i, j, k: Integer;
begin
  for Mode := Low(TCombineMode) to High(TCombineMode) do
  begin
    FExpected.CombineMode := Mode;
    FActual.CombineMode := Mode;
    Scene := MakeMixedScene(400, 30 + Ord(Mode), FFiller);
    DrawExpected(Scene);

    for i := 0 to High(MinPixels) do
      for j := 1 to 10 do
      begin
        Renderer.MinParallelPixels := MinPixels[i];
        FActual.Clear(BackgroundColor);
        Renderer.BeginDraw;
        try
          for k := 0 to High(Scene) do
          begin
            DrawShape(Renderer, Scene[k]);
            // Let the threads finish now and then, or fall asleep
            if (k mod 50 = j) then
              Sleep(j mod 3);
          end;
        finally
          Renderer.EndDraw;
        end;
        CheckSameBitmap(FExpected, FActual, Format('MinParallelPixels=%d, batch %d', [MinPixels[i], j]));
      end;
  end;
end;

procedure TTestPolygonsMTRecording.ManyChunks;
var
  Reference: TPolygonRenderer32;
  Filler: TFailingFiller;
  Scene: TScene;
  i, j: Integer;
begin
  Reference := ReferenceClass.Create(FExpected);
  Filler := TFailingFiller.Create;
  try
    Filler.FailRow := -1; // Never
    Filler.Delay := 10;

    // Most polygons are a chunk. The first one takes a long time, so the others have to wait
    // in one of the bands. There are more of them than the renderer can keep track of.
    Renderer.MinParallelPixels := 0;
    Scene := MakeMixedScene(1000, 36, FFiller);
    Scene[0] := MakeShape(PolyPolygon(Circle(160, 120, 5, 12)), clRed32);
    Scene[0].Filler := Filler;
    for i := 1 to 3 do
    begin
      FExpected.Clear(BackgroundColor);
      FActual.Clear(BackgroundColor);
      DrawShape(Reference, Scene[0]);
      Renderer.BeginDraw;
      try
        for j := 0 to High(Scene) do
        begin
          DrawShape(Renderer, Scene[j]);
          // Gives the threads time to finish. If all of them are busy the chunks are larger.
          if (j > 0) then
            DrawShape(Reference, Scene[j]);
        end;
      finally
        Renderer.EndDraw;
      end;
      CheckSameBitmap(FExpected, FActual, Format('Batch %d', [i]));
    end;
  finally
    Filler.Free;
    Reference.Free;
  end;
end;

procedure TTestPolygonsMTRecording.StartsBeforeEndDraw;
var
  Scene: TScene;
  i: Integer;
begin
  SetLength(Scene, 1);
  Scene[0] := MakeShape(PolyPolygon(Circle(160, 120, 100, 100)), clRed32);
  DrawExpected(Scene);
  FActual.Clear(BackgroundColor);

  Renderer.BeginDraw;
  try
    DrawScene(Renderer, Scene);
    i := 0;
    while (i < 5000) and (not SameBitmap(FExpected, FActual)) do
    begin
      Sleep(1);
      Inc(i);
    end;
    CheckSameBitmap(FExpected, FActual, 'Before EndDraw');
  finally
    Renderer.EndDraw;
  end;
  CheckSameBitmap(FExpected, FActual, 'After EndDraw');
end;

procedure TTestPolygonsMTRecording.FlushWaits;
var
  Scene: TScene;
  i, j: Integer;
begin
  // Nothing may be rendered after Flush
  Scene := MakeMixedScene(60, 34, FFiller);
  DrawExpected(Scene);
  Renderer.BeginDraw;
  try
    for i := 1 to 200 do
    begin
      FActual.Clear(BackgroundColor);
      for j := 0 to High(Scene) do
        DrawShape(Renderer, Scene[j]);
      Renderer.Flush;
      CheckSameBitmap(FExpected, FActual, Format('Flush %d', [i]));
    end;
  finally
    Renderer.EndDraw;
  end;
end;

procedure TTestPolygonsMTRecording.FillersStartedOnce;
var
  Fillers: array[0..4] of TFailingFiller;
  Scene: TScene;
  i, j, Expected: Integer;
begin
  // The LCD renderers ignore the filler
  Expected := Ord(not (Renderer is TPolygonRenderer32VPR3LCDMT));

  FillChar(Fillers, SizeOf(Fillers), 0);
  try
    for i := 0 to High(Fillers) do
    begin
      Fillers[i] := TFailingFiller.Create;
      Fillers[i].FailRow := -1; // Never
    end;
    Scene := MakeMixedScene(300, 35);
    for i := 0 to High(Scene) do
      Scene[i].Filler := Fillers[(i * 7) mod Length(Fillers)];

    for i := 1 to 20 do
    begin
      CheckBatch(Format('Batch %d', [i]), Scene);
      for j := 0 to High(Fillers) do
      begin
        // DrawExpected starts them once per polygon
        CheckEquals(0, Fillers[j].Active, 'EndRendering was not called');
        Fillers[j].FStarted := 0;
      end;
      DrawBatch(Renderer, Scene);
      for j := 0 to High(Fillers) do
      begin
        CheckEquals(Expected, Fillers[j].Started, 'BeginRendering calls');
        CheckEquals(0, Fillers[j].Active, 'EndRendering was not called');
      end;
    end;
  finally
    Renderer.Filler := nil;
    for i := 0 to High(Fillers) do
      Fillers[i].Free;
  end;
end;

procedure TTestPolygonsMTRecording.ContinueAfterException;
var
  Filler: TFailingFiller;
  Scene: TScene;
  i, j, Errors: Integer;
begin
  // The caller can handle the exception and draw the rest of the batch
  Filler := TFailingFiller.Create;
  try
    Filler.FailRow := 120;
    for i := 1 to 50 do
    begin
      Scene := MakeMixedScene(100, 50 + i, Filler);
      Errors := 0;
      Renderer.BeginDraw;
      try
        for j := 0 to High(Scene) do
          try
            DrawShape(Renderer, Scene[j]);
          except
            on E: EFillerError do
              Inc(Errors);
          end;
      finally
        try
          Renderer.EndDraw;
        except
          on E: EFillerError do
            Inc(Errors);
        end;
      end;
      // The LCD renderers ignore the filler
      CheckEquals(not (Renderer is TPolygonRenderer32VPR3LCDMT), Errors > 0, 'Exception');
      CheckEquals(0, Filler.Active, 'EndRendering was not called');

      CheckBatch(Format('After batch %d', [i]), MakeMixedScene(50, 38, FFiller));
    end;
  finally
    Renderer.Filler := nil;
    Filler.Free;
  end;
end;

procedure TTestPolygonsMTRecording.FreedInsideBatch;
var
  Scene: TScene;
  Other: TCustomPolygonRenderer32MT;
  i: Integer;
begin
  // The destructor renders the rest. The thread pool must be available afterwards.
  Scene := MakeMixedScene(50, 36, FFiller);
  DrawExpected(Scene);
  for i := 1 to 50 do
  begin
    FActual.Clear(BackgroundColor);
    Other := RendererClass.Create;
    try
      Other.Bitmap := FActual;
      Other.ThreadCount := 4;
      Other.MinParallelPixels := 0;
      Other.BeginDraw;
      DrawScene(Other, Scene);
    finally
      Other.Free;
    end;
    CheckSameBitmap(FExpected, FActual, Format('Renderer %d', [i]));
  end;
  StartsBeforeEndDraw;
end;

procedure TTestPolygonsMTRecording.TwoRenderers;
var
  Scene: TScene;
  Other: TCustomPolygonRenderer32MT;
  Bitmap: TBitmap32;
  i, j: Integer;
begin
  // Two batches at the same time in one thread. Only one of them can use the pool.
  Scene := MakeMixedScene(100, 37, FFiller);
  DrawExpected(Scene);
  Bitmap := TBitmap32.Create(BitmapWidth, BitmapHeight);
  try
    Other := RendererClass.Create;
    try
      Other.Bitmap := Bitmap;
      Other.ThreadCount := 4;
      Other.MinParallelPixels := 0;
      for i := 1 to 20 do
      begin
        FActual.Clear(BackgroundColor);
        Bitmap.Clear(BackgroundColor);
        Renderer.BeginDraw;
        Other.BeginDraw;
        try
          for j := 0 to High(Scene) do
          begin
            DrawShape(Renderer, Scene[j]);
            DrawShape(Other, Scene[j]);
          end;
        finally
          Other.EndDraw;
          Renderer.EndDraw;
        end;
        CheckSameBitmap(FExpected, FActual, 'First renderer');
        CheckSameBitmap(FExpected, Bitmap, 'Second renderer');
      end;
    finally
      Other.Free;
    end;
  finally
    Bitmap.Free;
  end;
end;

{$ifndef FPC}
procedure TTestPolygonsMTRecording.NoAllocationsInThreads;
var
  MemoryManager: TMemoryManagerEx;
  Scenes: array[0..1] of TScene;
  NewRenderer: TCustomPolygonRenderer32MT;
  i, j, k: Integer;
begin
  // The calling thread must allocate all the buffers in advance. If the threads do it
  // themselves, all at the same time, the memory manager puts them to sleep. Then the first
  // batches of a new renderer are correct, but up to 20 times slower.
  Scenes[0] := MakeMixedScene(200, 40, FFiller);
  Scenes[1] := MakeComplexScene(20);

  // Create the threads
  DrawBatch(Renderer, Scenes[0]);

  GetMemoryManager(OldMemoryManager);
  MemoryManager := OldMemoryManager;
  MemoryManager.GetMem := CountingGetMem;
  MemoryManager.ReallocMem := CountingReallocMem;
  MemoryManager.AllocMem := CountingAllocMem;

  ThreadAllocations := 0;
  SetMemoryManager(MemoryManager);
  try
    // A thread can be too late to get any work, so try it more than once
    for i := 1 to 20 do
      for j := 0 to High(Scenes) do
      begin
        NewRenderer := RendererClass.Create;
        try
          NewRenderer.Bitmap := FActual;
          NewRenderer.ThreadCount := 4;
          NewRenderer.MinParallelPixels := 0;
          TPolygonRenderer32VPR3MT(NewRenderer).RenderWhileRecording := Odd(i);
          for k := 1 to 3 do
            DrawBatch(NewRenderer, Scenes[j]);
        finally
          NewRenderer.Free;
        end;
      end;
  finally
    SetMemoryManager(OldMemoryManager);
  end;

  CheckEquals(0, ThreadAllocations, 'Allocations in the threads');
end;
{$endif}

//------------------------------------------------------------------------------
//
//      TTestPolygonsMTLCD
//
//------------------------------------------------------------------------------
// Fill the free memory with garbage, so the tests don't depend on what it happens
// to contain
procedure FillFreeMemory;
var
  Blocks: array[0..399] of Pointer;
  i, Size: Integer;
begin
  for i := 0 to High(Blocks) do
  begin
    Size := 8 + (i mod 40) * 8;
    GetMem(Blocks[i], Size);
    FillChar(Blocks[i]^, Size, $FF);
  end;
  for i := 0 to High(Blocks) do
    FreeMem(Blocks[i]);
end;

procedure TTestPolygonsMTLCD.LeftEdge;
const
  Offset = 10;

  procedure Draw(Bitmap: TBitmap32; Left: TFloat);
  var
    LCD: TCustomPolygonRenderer32MT;
  begin
    Bitmap.Clear(clWhite32);
    // A new renderer, since the threads keep their buffers
    FillFreeMemory;
    LCD := RendererClass.Create;
    try
      LCD.ThreadCount := 1; // Use the memory we have just filled
      LCD.Bitmap := Bitmap;
      LCD.Color := clBlack32;
      LCD.PolygonFS(Rectangle(FloatRect(Left, 0, Left + 5, BitmapHeight)));
    finally
      LCD.Free;
    end;
  end;

var
  i, X, Y: Integer;
begin
  // A shape at the left edge of the bitmap must look like the same shape elsewhere.
  // The offset within the pixel selects which of the three colors it starts with.
  for i := 0 to 15 do
  begin
    Draw(FExpected, i / 8 + Offset);
    Draw(FActual, i / 8);
    for Y := 0 to BitmapHeight-1 do
      for X := 0 to 20 do
        if (FExpected.Pixel[X + Offset, Y] <> FActual.Pixel[X, Y]) then
          CheckEquals(IntToHex(FExpected.Pixel[X + Offset, Y], 8), IntToHex(FActual.Pixel[X, Y], 8),
            Format('Left=%.3f, pixel (%d, %d)', [i / 8, X, Y]));
  end;
  Check(True);
end;

procedure TTestPolygonsMTLCD.Filter;
const
  Width = 64;
  Height = 48;
  Tolerance = 5; // Rounding errors are up to 3
var
  Bitmap, Wide: TBitmap32;
  WideRenderer: TPolygonRenderer32VPR;
  Points: TArrayOfFloatPoint;
  Coverage: array[-2..3 * Width + 3] of Integer;
  Filtered: array[-1..3 * Width + 1] of Double;
  Expected: Double;
  Color: TColor32Entry;
  Actual: array[0..2] of Integer;
  P: TFloatPoint;
  i, j, X, Y: Integer;
begin
  // Calculate what the LCD renderers should draw: The polygon is drawn three times as
  // wide, and each value is the average of the value and the values next to it. The
  // values are used as the red, green and blue of the pixels.
  // TPolygonRenderer32LCD2 calculates the average twice.
  RandSeed := 20;
  FillChar(Coverage, SizeOf(Coverage), 0);
  Bitmap := TBitmap32.Create(Width, Height);
  Wide := TBitmap32.Create(3 * Width, Height);
  WideRenderer := TPolygonRenderer32VPR.Create(Wide);
  try
    WideRenderer.Color := clBlack32;
    Renderer.Bitmap := Bitmap;
    Renderer.Color := clBlack32;
    Renderer.FillMode := pfWinding;

    for i := 0 to 299 do
    begin
      // Some of the shapes are partly outside the bitmap
      P := FloatPoint(Random * Width, Random * Height);
      case i mod 3 of
        0: Points := Circle(P.X, P.Y, 2 + Random * 20, 32);
        1: Points := Star(P.X, P.Y, 4.0, 20.0, 7);
        2: Points := BuildPolygonF([P.X, P.Y, Random * Width, Random * Height, Random * Width, Random * Height]);
      end;

      Wide.Clear(clWhite32);
      WideRenderer.PolyPolygonFS(ScalePolyPolygon(PolyPolygon(Points), 3, 1));

      Bitmap.Clear(clWhite32);
      Renderer.BeginDraw;
      try
        Renderer.PolygonFS(Points);
      finally
        Renderer.EndDraw;
      end;

      for Y := 0 to Height-1 do
      begin
        for j := 0 to 3 * Width - 1 do
          Coverage[j] := 255 - BlueComponent(Wide.Pixel[j, Y]);
        for j := -1 to 3 * Width + 1 do
          Filtered[j] := (Coverage[j - 1] + Coverage[j] + Coverage[j + 1]) / 3;

        for X := 0 to Width-1 do
        begin
          Color := TColor32Entry(Bitmap.Pixel[X, Y]);
          Actual[0] := 255 - Color.R;
          Actual[1] := 255 - Color.G;
          Actual[2] := 255 - Color.B;
          for j := 0 to 2 do
          begin
            Expected := Filtered[3 * X + j];
            if (Renderer is TPolygonRenderer32LCD2MT) or (Renderer is TPolygonRenderer32VPR3LCD2MT) then
              Expected := (Filtered[3 * X + j - 1] + Expected + Filtered[3 * X + j + 1]) / 3;
            if (Abs(Expected - Actual[j]) > Tolerance) then
              CheckEquals(Expected, Actual[j], Tolerance, Format('Shape %d, pixel (%d, %d), color %d', [i, X, Y, j]));
          end;
        end;
      end;
    end;
  finally
    Renderer.Bitmap := FActual;
    WideRenderer.Free;
    Wide.Free;
    Bitmap.Free;
  end;
  Check(True);
end;

//------------------------------------------------------------------------------
//
//      Test suites
//
//------------------------------------------------------------------------------
type
  TPolygonsMTTestSuite = class(TTestSuite)
  private
    FReferenceClass: TPolygonRenderer32Class;
    FRendererClass: TPolygonRenderer32MTClass;
  public
    constructor Create(AReferenceClass: TPolygonRenderer32Class; ARendererClass: TPolygonRenderer32MTClass);
    procedure AddTest(ATest: ITest); override;
  end;

constructor TPolygonsMTTestSuite.Create(AReferenceClass: TPolygonRenderer32Class; ARendererClass: TPolygonRenderer32MTClass);
begin
  inherited Create(ARendererClass.ClassName);
  FReferenceClass := AReferenceClass;
  FRendererClass := ARendererClass;
end;

procedure TPolygonsMTTestSuite.AddTest(ATest: ITest);
begin
  inherited;
  if (ATest is TCustomTestPolygonsMT) then
  begin
    TCustomTestPolygonsMT(ATest).ReferenceClass := FReferenceClass;
    TCustomTestPolygonsMT(ATest).RendererClass := FRendererClass;
  end;
end;

procedure InitializeTestSuites;
var
  TestSuite: TTestSuite;

  procedure AddRenderer(ReferenceClass: TPolygonRenderer32Class; RendererClass: TPolygonRenderer32MTClass;
    SpecialTests: TTestCaseClass);
  var
    RendererTestSuite: TPolygonsMTTestSuite;
  begin
    RendererTestSuite := TPolygonsMTTestSuite.Create(ReferenceClass, RendererClass);
    TestSuite.AddSuite(RendererTestSuite);
    RendererTestSuite.AddTests(TTestPolygonsMT);
    RendererTestSuite.AddTests(SpecialTests);
    if (RendererClass.InheritsFrom(TPolygonRenderer32VPR3MT)) then
      RendererTestSuite.AddTests(TTestPolygonsMTRecording);
  end;

begin
  TestSuite := TTestSuite.Create('GR32_Polygons.MT');
  RegisterTest(TestSuite);

  AddRenderer(TPolygonRenderer32VPR, TPolygonRenderer32VPRMT, TTestPolygonsMTFiller);
  AddRenderer(TPolygonRenderer32LCD, TPolygonRenderer32LCDMT, TTestPolygonsMTLCD);
  AddRenderer(TPolygonRenderer32LCD2, TPolygonRenderer32LCD2MT, TTestPolygonsMTLCD);

  AddRenderer(TPolygonRenderer32VPR3, TPolygonRenderer32VPR3MT, TTestPolygonsMTFiller);
  AddRenderer(TPolygonRenderer32VPR3LCD, TPolygonRenderer32VPR3LCDMT, TTestPolygonsMTLCD);
  AddRenderer(TPolygonRenderer32VPR3LCD2, TPolygonRenderer32VPR3LCD2MT, TTestPolygonsMTLCD);
end;

initialization
  InitializeTestSuites;
end.
