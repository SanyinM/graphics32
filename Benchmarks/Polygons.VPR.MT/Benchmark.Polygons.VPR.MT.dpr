program Benchmark.Polygons.VPR.MT;

// Correctness test and benchmark of TPolygonRenderer32VPRMT.
//
// Each test case is a list of polygons, each drawn with a separate call to
// PolyPolygonFS (like TCanvas32 does), with varying color, fill mode and
// filler. The list is rendered:
//
//   Immediate:  TPolygonRenderer32VPR; One polygon at a time.
//   Tn:         TPolygonRenderer32VPRMT inside BeginDraw/EndDraw, with n
//               threads.
//
// and the results are compared pixel by pixel against Immediate. They must
// be identical.
//
// Options:
//   -nobench       Only test correctness
//   -only:<text>   Only cases whose name contains <text>
//   -ppl           Use TParallel.For instead of the thread pool

{$APPTYPE CONSOLE}

{$I GR32.inc}

uses
  System.SysUtils,
  System.Math,
  System.StrUtils,
  System.Types,
  System.Classes,
  System.Diagnostics,
  GR32,
  GR32_Polygons,
  GR32_Polygons.MT,
  GR32_VectorUtils,
  GR32_ColorGradients;

const
  BitmapWidth = 1000;
  BitmapHeight = 750;

type
  TItem = record
    Points: TArrayOfArrayOfFloatPoint;
    Color: TColor32;
    FillMode: TPolyFillMode;
    UseFiller: Boolean;
    Clipped: Boolean;   // Use a custom clip rect
    ClipRect: TFloatRect;
  end;

  TTestCase = record
    Name: string;
    Items: TArray<TItem>;
    CombineMode: TCombineMode;
    // Pass the points in one array that is overwritten for each polygon
    // (the renderer must not keep a reference to the caller's points)
    ReusePoints: Boolean;
  end;

var
  Cases: TArray<TTestCase>;
  Filler: TLinearGradientPolygonFiller;
  PointBuffer: TArrayOfArrayOfFloatPoint;

function RandomColor(AlphaMin: Integer = 64; AlphaMax: Integer = 220): TColor32;
begin
  Result := Color32(Random(256), Random(256), Random(256), AlphaMin + Random(AlphaMax - AlphaMin + 1));
end;

function Item(const APoints: TArrayOfArrayOfFloatPoint; AColor: TColor32;
  AFillMode: TPolyFillMode = pfWinding; AUseFiller: Boolean = False): TItem;
begin
  Result.Points := APoints;
  Result.Color := AColor;
  Result.FillMode := AFillMode;
  Result.UseFiller := AUseFiller;
  Result.Clipped := False;
end;

procedure AddCase(const AName: string; const AItems: TArray<TItem>; ACombineMode: TCombineMode = cmBlend;
  AReusePoints: Boolean = False);
var
  C: TTestCase;
begin
  C.Name := Format('%s (%d)', [AName, Length(AItems)]);
  C.Items := AItems;
  C.CombineMode := ACombineMode;
  C.ReusePoints := AReusePoints;
  Cases := Cases + [C];
end;

function RandomPoint: TFloatPoint;
begin
  Result := FloatPoint(Random * BitmapWidth, Random * BitmapHeight);
end;

function MakeSmallCircles(Count: Integer; RMin, RMax: TFloat): TArray<TItem>;
var
  i: Integer;
  P: TFloatPoint;
  R: TFloat;
begin
  SetLength(Result, Count);
  for i := 0 to Count - 1 do
  begin
    P := RandomPoint;
    R := RMin + Random * (RMax - RMin);
    Result[i] := Item(PolyPolygon(Circle(P.X, P.Y, R, Max(8, Round(R * 2)))), RandomColor);
  end;
end;

function MakeGlyphs(Count: Integer): TArray<TItem>;
var
  i, Row, Col, Cols: Integer;
  X, Y, S: TFloat;
  Color: TColor32;
begin
  // Text like: Many small shapes with holes, in lines, same color
  SetLength(Result, Count);
  S := 9;
  Cols := Trunc(BitmapWidth / (S * 1.2));
  Color := $E0101010;
  for i := 0 to Count - 1 do
  begin
    Row := i div Cols;
    Col := i mod Cols;
    X := 5 + Col * S * 1.2 + 0.37 * (Row mod 3);
    Y := 5 + Row * S * 1.7 + 0.21 * (Col mod 5);
    case i mod 3 of
      0: Result[i] := Item([Circle(X + S/2, Y + S/2, S/2, 12), ReversePolygon(Circle(X + S/2, Y + S/2, S/4, 8))], Color);
      1: Result[i] := Item(PolyPolygon(Rectangle(FloatRect(X, Y, X + S * 0.3, Y + S))), Color);
      2: Result[i] := Item(PolyPolygon(Star(X + S/2, Y + S/2, S/5, S/2, 5)), Color, pfAlternate);
    end;
  end;
end;

function MakeLines(Count: Integer; Width: TFloat): TArray<TItem>;
var
  i: Integer;
begin
  SetLength(Result, Count);
  for i := 0 to Count - 1 do
    Result[i] := Item(PolyPolygon(BuildPolyline([RandomPoint, RandomPoint], Width)), RandomColor);
end;

function MakeBigShapes(Count: Integer): TArray<TItem>;
var
  i: Integer;
  P: TFloatPoint;
begin
  SetLength(Result, Count);
  for i := 0 to Count - 1 do
  begin
    P := RandomPoint;
    if (i mod 2 = 0) then
      Result[i] := Item(PolyPolygon(Circle(P.X, P.Y, 100 + Random(250), 120)), RandomColor)
    else
      Result[i] := Item(PolyPolygon(Star(P.X, P.Y, 60.0, 300.0, 9)), RandomColor, pfAlternate);
  end;
end;

function MakeMixed(Count: Integer): TArray<TItem>;
var
  i: Integer;
  P: TFloatPoint;
begin
  // Color, fill mode, filler and clip rect changing between the polygons
  SetLength(Result, Count);
  for i := 0 to Count - 1 do
  begin
    P := RandomPoint;
    case i mod 5 of
      0: Result[i] := Item(PolyPolygon(Circle(P.X, P.Y, 5 + Random(60), 40)), RandomColor);
      1: Result[i] := Item(PolyPolygon(Star(P.X, P.Y, 10.0, 80.0, 7)), RandomColor, pfAlternate);
      2: Result[i] := Item(PolyPolygon(Circle(P.X, P.Y, 5 + Random(120), 60)), RandomColor, pfWinding, True);
      3: Result[i] := Item(PolyPolygon(BuildPolyline([RandomPoint, RandomPoint, RandomPoint], 3)), RandomColor);
      4: begin
           Result[i] := Item(PolyPolygon(Circle(P.X, P.Y, 40 + Random(150), 60)), RandomColor);
           Result[i].Clipped := True;
           Result[i].ClipRect := FloatRect(100.5, 50.25, 800.75, 600);
         end;
    end;
  end;
end;

function MakeRotatedRects(Count: Integer): TArray<TItem>;
var
  i: Integer;
  P: TFloatPoint;
  W, H, S, C: TFloat;
begin
  // All with 4 points so a reused point array is overwritten in place. Some
  // cross the bitmap edges (clipped), most are inside (not clipped).
  SetLength(Result, Count);
  for i := 0 to Count - 1 do
  begin
    P := FloatPoint(Random * (BitmapWidth + 80) - 40, Random * (BitmapHeight + 80) - 40);
    W := 4 + Random * 60;
    H := 4 + Random * 60;
    SinCos(Random * Pi, S, C);
    Result[i] := Item(PolyPolygon([
      FloatPoint(P.X, P.Y),
      FloatPoint(P.X + W * C, P.Y + W * S),
      FloatPoint(P.X + W * C - H * S, P.Y + W * S + H * C),
      FloatPoint(P.X - H * S, P.Y + H * C)]), RandomColor);
  end;
end;

function MakeOpaque(Count: Integer): TArray<TItem>;
var
  i: Integer;
begin
  Result := MakeSmallCircles(Count, 3, 40);
  for i := 0 to High(Result) do
    Result[i].Color := Result[i].Color or $FF000000;
end;

procedure InitCases;
begin
  RandSeed := 42;
  AddCase('Small circles r=2..6', MakeSmallCircles(10000, 2, 6));
  AddCase('Circles r=5..30', MakeSmallCircles(3000, 5, 30));
  AddCase('Glyphs', MakeGlyphs(6000));
  AddCase('Thin lines', MakeLines(2000, 1));
  AddCase('Thick lines', MakeLines(500, 12));
  AddCase('Big shapes', MakeBigShapes(40));
  AddCase('Mixed', MakeMixed(2000));
  AddCase('Opaque circles', MakeOpaque(3000));
  AddCase('Merge', MakeSmallCircles(2000, 3, 30), cmMerge);
  AddCase('Reused points', MakeRotatedRects(3000), cmBlend, True);
end;

// Points of an item; For ReusePoints copied into PointBuffer, overwriting the
// previous polygon's points in place.
function ItemPoints(const C: TTestCase; const AItem: TItem): TArrayOfArrayOfFloatPoint;
var
  j: Integer;
begin
  if (not C.ReusePoints) then
    Exit(AItem.Points);

  if (Length(PointBuffer) <> Length(AItem.Points)) then
    SetLength(PointBuffer, Length(AItem.Points));
  for j := 0 to High(AItem.Points) do
  begin
    if (Length(PointBuffer[j]) <> Length(AItem.Points[j])) then
      SetLength(PointBuffer[j], Length(AItem.Points[j]));
    if (Length(AItem.Points[j]) > 0) then
      Move(AItem.Points[j][0], PointBuffer[j][0], Length(AItem.Points[j]) * SizeOf(TFloatPoint));
  end;
  Result := PointBuffer;
end;

//------------------------------------------------------------------------------

procedure Render(const C: TTestCase; Renderer: TPolygonRenderer32VPR);
var
  i: Integer;
begin
  for i := 0 to High(C.Items) do
  begin
    Renderer.Color := C.Items[i].Color;
    Renderer.FillMode := C.Items[i].FillMode;
    if (C.Items[i].UseFiller) then
      Renderer.Filler := Filler
    else
      Renderer.Filler := nil;

    if (C.Items[i].Clipped) then
      Renderer.PolyPolygonFS(ItemPoints(C, C.Items[i]), C.Items[i].ClipRect)
    else
      Renderer.PolyPolygonFS(ItemPoints(C, C.Items[i]));
  end;
end;

procedure RenderMT(const C: TTestCase; Renderer: TPolygonRenderer32VPRMT);
begin
  Renderer.BeginDraw;
  try
    Render(C, Renderer);
  finally
    Renderer.EndDraw;
  end;
end;

procedure ClearBitmap(const C: TTestCase; Bitmap: TBitmap32);
begin
  Bitmap.CombineMode := C.CombineMode;
  if (C.CombineMode = cmMerge) then
    Bitmap.Clear(0)
  else
    Bitmap.Clear($FFF0F0F0);
end;

function CountDiffs(A, B: TBitmap32): Integer;
var
  i: Integer;
begin
  Result := 0;
  for i := 0 to A.Width * A.Height - 1 do
    if (A.Bits[i] <> B.Bits[i]) then
      Inc(Result);
end;

const
  ThreadCounts: array[0..4] of Integer = (1, 2, 4, 8, 0);

function TimeIt(const Proc: TProc): Double;
var
  SW: TStopwatch;
  Run, i, Iterations: Integer;
begin
  // Calibrate to ~100 ms per run, best of 5 runs
  Iterations := 1;
  repeat
    SW := TStopwatch.StartNew;
    for i := 1 to Iterations do
      Proc;
    if (SW.ElapsedMilliseconds >= 20) then
      break;
    Iterations := Iterations * 2;
  until False;
  Iterations := Max(1, Round(Iterations * 100 / Max(1, SW.ElapsedMilliseconds)));

  Result := MaxDouble;
  for Run := 1 to 5 do
  begin
    SW := TStopwatch.StartNew;
    for i := 1 to Iterations do
      Proc;
    Result := Min(Result, SW.Elapsed.TotalMilliseconds * 1000 / Iterations);
  end;
end;

var
  Reference, Bitmap: TBitmap32;
  Immediate: TPolygonRenderer32VPR;
  MT: TPolygonRenderer32VPRMT;
  C: TTestCase;
  t, Diffs: Integer;
  Failed, DoBenchmark: Boolean;
  Filter, Line: string;
  ParamIndex: Integer;
  TImmediate, TMT: Double;
begin
  try
    DoBenchmark := not FindCmdLineSwitch('nobench');
    Filter := '';
    for ParamIndex := 1 to ParamCount do
      if StartsText('-only:', ParamStr(ParamIndex)) then
        Filter := Copy(ParamStr(ParamIndex), 7, MaxInt);

{$if defined(TARGET_x64)}
    Write('Target: x64');
{$else}
    Write('Target: x86');
{$ifend}
    Writeln(', processors: ', TThread.ProcessorCount, ', threads: ', IfThen(FindCmdLineSwitch('ppl'), 'TParallel.For', 'thread pool'));
    Writeln;

    InitCases;

    Filler := TLinearGradientPolygonFiller.Create;
    Reference := TBitmap32.Create(BitmapWidth, BitmapHeight);
    Bitmap := TBitmap32.Create(BitmapWidth, BitmapHeight);
    Immediate := TPolygonRenderer32VPR.Create(Reference);
    MT := TPolygonRenderer32VPRMT.Create;
    try
      Filler.SimpleGradient(FloatPoint(0, 0), $C0FF0000, FloatPoint(BitmapWidth, BitmapHeight), $C00000FF);
      MT.Bitmap := Bitmap;
      MT.UseThreadPool := not FindCmdLineSwitch('ppl');
      Failed := False;

      Line := Format('%-28s', ['Case']);
      for t in ThreadCounts do
        Line := Line + Format(' %6s', [IfThen(t = 0, 'Tmax', 'T' + IntToStr(t))]);
      Writeln('Diffs vs. immediate');
      Writeln(Line);

      for C in Cases do
      begin
        if (Filter <> '') and (not ContainsText(C.Name, Filter)) then
          continue;

        ClearBitmap(C, Reference);
        Render(C, Immediate);

        Line := Format('%-28s', [C.Name]);
        for t in ThreadCounts do
        begin
          MT.ThreadCount := t;
          ClearBitmap(C, Bitmap);
          RenderMT(C, MT);
          Diffs := CountDiffs(Reference, Bitmap);
          if (Diffs <> 0) then
            Failed := True;
          Line := Line + Format(' %6d', [Diffs]);
        end;
        Writeln(Line);
      end;
      Writeln;

      if (DoBenchmark) then
      begin
        Writeln('Time, uS per frame (speed-up vs. immediate)');
        Line := Format('%-28s %9s', ['Case', 'Immediate']);
        for t in ThreadCounts do
          Line := Line + Format(' %16s', [IfThen(t = 0, 'Tmax', 'T' + IntToStr(t))]);
        Writeln(Line);

        for C in Cases do
        begin
          if (Filter <> '') and (not ContainsText(C.Name, Filter)) then
            continue;

          ClearBitmap(C, Reference);
          TImmediate := TimeIt(
            procedure
            begin
              Render(C, Immediate);
            end);
          Line := Format('%-28s %9.0f', [C.Name, TImmediate]);

          for t in ThreadCounts do
          begin
            MT.ThreadCount := t;
            ClearBitmap(C, Bitmap);
            TMT := TimeIt(
              procedure
              begin
                RenderMT(C, MT);
              end);
            Line := Line + Format(' %9.0f %5.2fx', [TMT, TImmediate / TMT]);
          end;
          Writeln(Line);
        end;
        Writeln;
      end;

      if (Failed) then
        Writeln('RESULT: FAILED')
      else
        Writeln('RESULT: OK');

    finally
      MT.Free;
      Immediate.Free;
      Bitmap.Free;
      Reference.Free;
      Filler.Free;
    end;

  except
    on E: Exception do
    begin
      Writeln(E.ClassName, ': ', E.Message);
      ExitCode := 1;
    end;
  end;
end.
