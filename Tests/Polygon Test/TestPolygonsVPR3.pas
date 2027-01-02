unit TestPolygonsVPR3;

// GR32_VPR3 and the single-threaded renderers in GR32_Polygons.VPR3. See TestPolygonsMT
// for the multi-threaded ones.

interface

uses
  Classes, Types,
  TestFramework,
  GR32,
  GR32_Polygons,
  GR32_VPR,
  GR32_VPR3,
  GR32_Polygons.VPR3;

type
  // TVPR3Rasterizer
  TTestVPR3Rasterizer = class(TTestCase)
  private
    FRasterizer: TVPR3Rasterizer;
    procedure CheckCoverage(const Msg: string; const Points: TArrayOfArrayOfFloatPoint; const ClipRect: TFloatRect;
      Solid: Boolean);
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    // Compare with the exact area
    procedure RandomPolygons;
    procedure Rectangles;
    procedure SmallShapes;
    procedure ThinLines;
    procedure ThinRows;
    procedure ManyEdges;
    procedure Clipped;
    procedure ClippedShortEdges;

    procedure DistantPoints;
    procedure InvalidCoordinates;
    procedure RecursiveCall;
    procedure ExceptionInRenderSpan;
  end;

  // Renderers
  TTestPolygonsVPR3 = class(TTestCase)
  private
    FExpected: TBitmap32;
    FActual: TBitmap32;
    FAreas: array of TRect;
    procedure AreaChangedHandler(Sender: TObject; const Area: TRect; const Info: Cardinal);
    procedure CheckSimilar(const Msg: string; MaxDifference: Integer);
    procedure CompareRenderers(ReferenceClass, RendererClass: TPolygonRenderer32Class);
    procedure CheckChangedArea(RendererClass: TPolygonRenderer32Class);
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    procedure CompareVPR;
    procedure CompareVPRMerge;
    procedure CompareLCD;
    procedure CompareLCD2;
    procedure ChangedArea;
    procedure ChangedAreaLCD;
    procedure ClearFiller;
    procedure ReplacedRenderSpan;
    procedure WideBitmap;
    procedure FloatingPointExceptions;
  end;

implementation

uses
  SysUtils,
  Math,

  GR32_VectorUtils;

{$RANGECHECKS OFF}

const
  // Not a multiple of the block or band size
  BitmapWidth = 323;
  BitmapHeight = 237;

type
  ETestError = class(Exception);

  // Coverage per pixel
  TCoverage = array[0..BitmapHeight-1, 0..BitmapWidth-1] of Double;

  PCoverageInfo = ^TCoverageInfo;
  TCoverageInfo = record
    Coverage: TCoverage;
    Rendered: array[0..BitmapHeight-1, 0..BitmapWidth-1] of Boolean;
    ClipRect: TRect;
    Error: string;
  end;

//------------------------------------------------------------------------------
//
//      Exact coverage
//
//------------------------------------------------------------------------------
// Adds the area to the right of the edge to each pixel, in double precision
procedure AddExactEdge(var Coverage: TCoverage; X0, Y0, X1, Y1: Double);

  // Integral of a value that increases from zero
  function Triangle(Slope, X: Double): Double;
  begin
    if (X > 0) then
      Result := 0.5 * Slope * X * X
    else
      Result := 0;
  end;

var
  Sign, K, Ya, Yb, Xa, Xb, Slope, Value: Double;
  X, Y: Integer;
begin
  if (Y0 = Y1) then
    Exit;

  Sign := 1;
  if (Y1 < Y0) then
  begin
    Value := X0; X0 := X1; X1 := Value;
    Value := Y0; Y0 := Y1; Y1 := Value;
    Sign := -1;
  end;
  K := (X1 - X0) / (Y1 - Y0);

  for Y := Max(0, Floor(Y0)) to Min(BitmapHeight, Ceil(Y1)) - 1 do
  begin
    Ya := Max(Y0, Y);
    Yb := Min(Y1, Y + 1);
    Xa := X0 + (Ya - Y0) * K;
    Xb := X0 + (Yb - Y0) * K;
    if (Xa > Xb) then
    begin
      Value := Xa; Xa := Xb; Xb := Value;
    end;

    for X := 0 to BitmapWidth-1 do
    begin
      if (X + 1 <= Xa) then
        continue;

      if (X >= Xb) then
        Value := Yb - Ya
      else
      if (Xb - Xa < 1E-9) then
        Value := (Yb - Ya) * (X + 1 - Xa)
      else
      begin
        Slope := (Yb - Ya) / (Xb - Xa);
        Value := Triangle(Slope, X + 1 - Xa) - Triangle(Slope, X - Xa) -
          Triangle(Slope, X + 1 - Xb) + Triangle(Slope, X - Xb);
      end;
      Coverage[Y, X] := Coverage[Y, X] + Sign * Value;
    end;
  end;
end;

procedure CalculateExact(var Coverage: TCoverage; const Points: TArrayOfArrayOfFloatPoint);
var
  i, j, Next: Integer;
begin
  FillChar(Coverage, SizeOf(Coverage), 0);
  for i := 0 to High(Points) do
    for j := 0 to High(Points[i]) do
    begin
      Next := (j + 1) mod Length(Points[i]);
      AddExactEdge(Coverage, Points[i][j].X, Points[i][j].Y, Points[i][Next].X, Points[i][Next].Y);
    end;
end;

//------------------------------------------------------------------------------
//
//      Callbacks of the rasterizer
//
//------------------------------------------------------------------------------
procedure StoreValue(var Info: TCoverageInfo; X, Y: Integer; Value: Single);
begin
  if (X < Info.ClipRect.Left) or (X >= Info.ClipRect.Right) or (Y < Info.ClipRect.Top) or (Y >= Info.ClipRect.Bottom) then
    Info.Error := Format('Pixel (%d, %d) is outside the clip rect', [X, Y])
  else
  if (Info.Rendered[Y, X]) then
    Info.Error := Format('Pixel (%d, %d) was rendered twice', [X, Y])
  else
  begin
    Info.Rendered[Y, X] := True;
    Info.Coverage[Y, X] := Value;
  end;
end;

procedure StoreSpan(Data: Pointer; const Span: TValueSpan; DstY: Integer);
var
  X: Integer;
begin
  for X := Span.LowX to Span.HighX do
    StoreValue(PCoverageInfo(Data)^, X, DstY, Span.Values[X - Span.LowX]);
end;

procedure StoreSpans(Data: Pointer; Span: PVPR3Span; SpanCount: Integer; Values: PSingleArray; ValueCount: Integer);
var
  i, X: Integer;
begin
  for i := 0 to SpanCount - 1 do
  begin
    for X := 0 to Abs(Span.Count) - 1 do
      if (Span.Count < 0) then
        StoreValue(PCoverageInfo(Data)^, Span.X + X, Span.Y, Span.Values^)
      else
        StoreValue(PCoverageInfo(Data)^, Span.X + X, Span.Y, PSingleArray(Span.Values)[X]);
    Inc(Span);
  end;
end;

procedure FailingSpan(Data: Pointer; const Span: TValueSpan; DstY: Integer);
begin
  if (DstY >= PInteger(Data)^) then
    raise ETestError.Create('RenderSpan failed');
end;

type
  TRecursiveInfo = record
    Rasterizer: TVPR3Rasterizer;
    Points: TArrayOfArrayOfFloatPoint;
  end;
  PRecursiveInfo = ^TRecursiveInfo;

procedure RecursiveSpan(Data: Pointer; const Span: TValueSpan; DstY: Integer);
begin
  PRecursiveInfo(Data).Rasterizer.RenderPolyPolygon(PRecursiveInfo(Data).Points,
    FloatRect(0, 0, BitmapWidth, BitmapHeight), RecursiveSpan, Data);
end;

//------------------------------------------------------------------------------

function RandomPoints(Count: Integer; Scale: Single = 1): TArrayOfFloatPoint;
var
  i: Integer;
begin
  // Scale > 1: Some points are outside, on all sides
  SetLength(Result, Count);
  for i := 0 to Count-1 do
    Result[i] := FloatPoint(((Random - 0.5) * Scale + 0.5) * BitmapWidth, ((Random - 0.5) * Scale + 0.5) * BitmapHeight);
end;

function BitmapRect: TFloatRect;
begin
  Result := FloatRect(0, 0, BitmapWidth, BitmapHeight);
end;

//------------------------------------------------------------------------------
//
//      TTestVPR3Rasterizer
//
//------------------------------------------------------------------------------
procedure TTestVPR3Rasterizer.SetUp;
begin
  inherited;
  FRasterizer := TVPR3Rasterizer.Create;
end;

procedure TTestVPR3Rasterizer.TearDown;
begin
  FRasterizer.Free;
  inherited;
end;

procedure TTestVPR3Rasterizer.CheckCoverage(const Msg: string; const Points: TArrayOfArrayOfFloatPoint;
  const ClipRect: TFloatRect; Solid: Boolean);
const
  // Coverage below 1/1024 is cut off at the ends of a span
  Tolerance = 1 / 1024 + 2E-4;
var
  Expected: ^TCoverage;
  Info: PCoverageInfo;
  X, Y: Integer;
begin
  New(Expected);
  New(Info);
  try
    CalculateExact(Expected^, Points);

    FillChar(Info.Coverage, SizeOf(Info.Coverage), 0);
    FillChar(Info.Rendered, SizeOf(Info.Rendered), 0);
    Info.ClipRect := MakeRect(ClipRect, rrOutside);
    if (Solid) then
      FRasterizer.RenderPolyPolygon(Points, ClipRect, StoreSpan, Info, StoreSpans)
    else
      FRasterizer.RenderPolyPolygon(Points, ClipRect, StoreSpan, Info);

    CheckEquals('', Info.Error, Msg);
    for Y := Info.ClipRect.Top to Info.ClipRect.Bottom-1 do
      for X := Info.ClipRect.Left to Info.ClipRect.Right-1 do
        if (Abs(Expected[Y, X] - Info.Coverage[Y, X]) > Tolerance) then
          CheckEquals(Expected[Y, X], Info.Coverage[Y, X], Tolerance, Format('%s, pixel (%d, %d)', [Msg, X, Y]));
  finally
    Dispose(Info);
    Dispose(Expected);
  end;
  Check(True);
end;

procedure TTestVPR3Rasterizer.RandomPolygons;
var
  i, j: Integer;
  Points: TArrayOfArrayOfFloatPoint;
begin
  RandSeed := 1;
  for i := 0 to 99 do
  begin
    SetLength(Points, 1 + i mod 3);
    for j := 0 to High(Points) do
      Points[j] := RandomPoints(3 + Random(10));
    CheckCoverage(Format('Polygon %d', [i]), Points, BitmapRect, Odd(i));
  end;
end;

procedure TTestVPR3Rasterizer.Rectangles;
var
  i: Integer;
  X, Y, Scale: Single;
begin
  // First and last row are partly covered without any edges in the middle. Every second
  // rectangle has integer coordinates.
  RandSeed := 2;
  for i := 0 to 199 do
  begin
    X := Random * BitmapWidth;
    Y := Random * BitmapHeight;
    Scale := Random;
    if (Odd(i)) then
      CheckCoverage(Format('Rectangle %d', [i]),
        PolyPolygon(Rectangle(FloatRect(X * Scale, Y * Scale, X, Y))), BitmapRect, i mod 4 < 2)
    else
      CheckCoverage(Format('Rectangle %d', [i]),
        PolyPolygon(Rectangle(FloatRect(Round(X * Scale), Round(Y * Scale), Round(X), Round(Y)))), BitmapRect, i mod 4 < 2);
  end;
end;

procedure TTestVPR3Rasterizer.SmallShapes;
var
  i: Integer;
begin
  RandSeed := 3;
  for i := 0 to 199 do
    CheckCoverage(Format('Circle %d', [i]),
      PolyPolygon(Circle(Random * BitmapWidth, Random * BitmapHeight, 0.05 + Random * 8, 3 + Random(20))), BitmapRect, Odd(i));
end;

procedure TTestVPR3Rasterizer.ThinLines;
var
  i: Integer;
  P: TArrayOfFloatPoint;
begin
  // 1/3 almost horizontal, 1/3 almost vertical
  RandSeed := 4;
  for i := 0 to 199 do
  begin
    P := RandomPoints(2);
    case i mod 3 of
      0: P[1].Y := P[0].Y + Random - 0.5;
      1: P[1].X := P[0].X + Random - 0.5;
    end;
    CheckCoverage(Format('Line %d', [i]), PolyPolygon(BuildPolyline(P, 0.1 + Random * 2)), BitmapRect, Odd(i));
  end;
end;

procedure TTestVPR3Rasterizer.ThinRows;
var
  List: TVPR3PolygonList;
  Polygon: TVPR3Polygon;
  Points: TArrayOfFloatPoint;
  Infos: array[0..1] of PCoverageInfo;
  ClipRect: TFloatRect;
  i, j, X, Y, Alpha, Count: Integer;
  Values: array[0..1] of Integer;
  Msg: string;
begin
  // SetThinScale allows another way to calculate the coverage. Alpha * coverage must be
  // rounded to the same value.
  RandSeed := 16;
  Count := 0;
  List := TVPR3PolygonList.Create;
  New(Infos[0]);
  New(Infos[1]);
  try
    for i := 0 to 599 do
    begin
      Msg := Format('Line %d', [i]);
      Points := RandomPoints(2);
      // Most of them high enough, and some vertical ones
      if (i mod 4 <> 0) then
      begin
        Points[0].Y := Random * 40;
        Points[1].Y := BitmapHeight - Random * 40;
      end;
      if (i mod 5 = 0) then
        Points[1].X := Points[0].X + (Random(3) - 1) * 0.01;
      if (Odd(i)) then
        Points := BuildPolyline(Points, 0.1 + Sqr(Random) * 45)
      else
        Points := BuildPolyline(Points, 0.1 + Random * 4, jsMiter, esRound);
      if (i mod 7 = 0) then
        for j := 0 to High(Points) do
          Points[j] := FloatPoint(Round(Points[j].X), Round(Points[j].Y));
      ClipRect := BitmapRect;
      if (i mod 3 = 0) then
        ClipRect := FloatRect(41, 33, 250, 201);
      Alpha := 1 + Random(255);

      List.Clear;
      if (not List.Add(PolyPolygon(Points), ClipRect, Polygon)) then
        continue;
      if (Polygon.ThinTop < Polygon.ThinBottom) then
        Inc(Count);
      for j := 0 to 1 do
      begin
        FillChar(Infos[j].Coverage, SizeOf(Infos[j].Coverage), 0);
        FillChar(Infos[j].Rendered, SizeOf(Infos[j].Rendered), 0);
        Infos[j].ClipRect := MakeRect(ClipRect, rrOutside);
        SetThinScale(Polygon, j * Alpha);
        FRasterizer.RenderPolygon(List, Polygon, StoreSpan, Infos[j], StoreSpans);
        CheckEquals('', Infos[j].Error, Msg);
      end;

      for Y := 0 to BitmapHeight-1 do
        for X := 0 to BitmapWidth-1 do
        begin
          for j := 0 to 1 do
            Values[j] := Round(Alpha * Min(Abs(Infos[j].Coverage[Y, X]), 1));
          if (Values[0] <> Values[1]) then
            CheckEquals(Values[0], Values[1], Format('%s, pixel (%d, %d)', [Msg, X, Y]));
        end;
    end;
  finally
    Dispose(Infos[1]);
    Dispose(Infos[0]);
    List.Free;
  end;

{$if defined(PUREPASCAL) or defined(OMIT_SSE2) or defined(VPR3_OMIT_FAST_THIN_LINES)}
  CheckEquals(0, Count, 'Lines with thin rows');
{$else}
  Check(Count > 200, Format('Only %d lines with thin rows', [Count]));
{$ifend}
end;

procedure TTestVPR3Rasterizer.ManyEdges;
var
  i: Integer;
begin
  // Enough edges for CalcRanges
  RandSeed := 5;
  for i := 0 to 19 do
  begin
    CheckCoverage(Format('Random %d', [i]), PolyPolygon(RandomPoints(60)), BitmapRect, Odd(i));
    CheckCoverage(Format('Circle %d', [i]),
      PolyPolygon(Circle(Random * BitmapWidth, Random * BitmapHeight, 80 + Random * 100, 300)), BitmapRect, Odd(i));
  end;
end;

procedure TTestVPR3Rasterizer.Clipped;
var
  i: Integer;
  Scale: Single;
begin
  RandSeed := 6;
  for i := 0 to 149 do
  begin
    case i mod 3 of
      0: Scale := 2;
      1: Scale := 20;
    else
      Scale := 1;
    end;
    CheckCoverage(Format('Bitmap %d', [i]), PolyPolygon(RandomPoints(3 + Random(30), Scale)), BitmapRect, Odd(i));
    // Whole numbers only, fractions would clip the coverage too
    CheckCoverage(Format('ClipRect %d', [i]), PolyPolygon(RandomPoints(3 + Random(30), Scale)),
      FloatRect(41, 33, 250, 201), Odd(i));
  end;
end;

procedure TTestVPR3Rasterizer.ClippedShortEdges;
var
  i, j: Integer;
  X, Y: Single;
  Points: TArrayOfArrayOfFloatPoint;
  ClipRect: TFloatRect;
begin
  // Like text partly outside the bitmap: Many contours with short edges, some of them
  // completely outside. Every fourth one can surround a corner, or the whole clip rect.
  RandSeed := 14;
  for i := 0 to 59 do
  begin
    SetLength(Points, 10);
    for j := 0 to High(Points) do
    begin
      X := (Random * 2 - 0.5) * BitmapWidth;
      Y := (Random * 2 - 0.5) * BitmapHeight;
      if (j mod 4 = 0) then
        Points[j] := Circle(X, Y, 50 + Random * 300, 200)
      else
        Points[j] := Star(X, Y, 5 + Random * 20, 10 + Random * 30, 40);
      if (Odd(j)) then
        Points[j] := ReversePolygon(Points[j]);
    end;

    if (Odd(i)) then
      ClipRect := BitmapRect
    else
      ClipRect := FloatRect(41, 33, 250, 201);
    CheckCoverage(Format('Shape %d', [i]), Points, ClipRect, i mod 4 < 2);
  end;
end;

procedure TTestVPR3Rasterizer.DistantPoints;
var
  i: Integer;
  X, Y, Height: Single;
  Points: TArrayOfFloatPoint;
begin
  // Edges are almost completely outside. What's left can be horizontal in single precision.
  RandSeed := 13;
  for i := 0 to 199 do
  begin
    X := Random * 2;
    Y := 20 + Random * 100;
    Height := Random * 50;
    Points := BuildPolygonF([X, Y, -1E7, Y + Height, -1E7, Y - Height]);
    if (Odd(i)) then
      Points[0].X := BitmapWidth - X;
    CheckCoverage(Format('Left %d', [i]), PolyPolygon(Points), BitmapRect, i mod 4 < 2);

    Points := BuildPolygonF([BitmapWidth - X, Y, 1E7, Y - Height, 1E7, Y + Height]);
    CheckCoverage(Format('Right %d', [i]), PolyPolygon(Points), BitmapRect, i mod 4 < 2);
  end;
end;

procedure TTestVPR3Rasterizer.InvalidCoordinates;
const
  Values: array[0..5] of Single = (NaN, Infinity, NegInfinity, 3E38, -3E38, 1E13);
var
  i, j, k: Integer;
  Points: TArrayOfFloatPoint;
  Info: PCoverageInfo;
begin
  // Any result is ok, as long as there are no exceptions, nothing is drawn outside the
  // bitmap, and the next polygon is correct
  New(Info);
  try
    RandSeed := 7;
    for i := 0 to 299 do
    begin
      Points := RandomPoints(3 + Random(30));
      for j := 0 to Random(3) do
      begin
        k := Random(Length(Points));
        if (j <> 1) then
          Points[k].X := Values[i mod Length(Values)];
        if (j <> 2) then
          Points[k].Y := Values[i mod Length(Values)];
      end;

      Info.Error := '';
      FillChar(Info.Rendered, SizeOf(Info.Rendered), 0);
      Info.ClipRect := MakeRect(BitmapRect, rrOutside);
      FRasterizer.RenderPolyPolygon(PolyPolygon(Points), BitmapRect, StoreSpan, Info, StoreSpans);
      CheckEquals('', Info.Error, Format('Polygon %d', [i]));

      CheckCoverage(Format('After polygon %d', [i]), PolyPolygon(RandomPoints(5)), BitmapRect, Odd(i));
    end;

    // Nothing to render
    FillChar(Info.Rendered, SizeOf(Info.Rendered), 0);
    Info.ClipRect := MakeRect(BitmapRect, rrOutside);
    FRasterizer.RenderPolyPolygon(nil, BitmapRect, StoreSpan, Info);
    FRasterizer.RenderPolyPolygon([nil], BitmapRect, StoreSpan, Info);
    FRasterizer.RenderPolyPolygon(PolyPolygon(RandomPoints(1)), BitmapRect, StoreSpan, Info);
    FRasterizer.RenderPolyPolygon(PolyPolygon(RandomPoints(2)), BitmapRect, StoreSpan, Info);
    FRasterizer.RenderPolyPolygon(PolyPolygon(RandomPoints(5)), FloatRect(10, 10, 10, 10), StoreSpan, Info);
    CheckEquals('', Info.Error, 'Empty polygons');
  finally
    Dispose(Info);
  end;
end;

procedure TTestVPR3Rasterizer.RecursiveCall;
var
  Info: TRecursiveInfo;
  Failed: Boolean;
begin
  RandSeed := 8;
  Info.Rasterizer := FRasterizer;
  Info.Points := PolyPolygon(RandomPoints(5));
  Failed := False;
  try
    FRasterizer.RenderPolyPolygon(Info.Points, BitmapRect, RecursiveSpan, @Info);
  except
    Failed := True;
  end;
  Check(Failed, 'The rasterizer does not support recursive calls');
  CheckCoverage('After the exception', Info.Points, BitmapRect, False);
end;

procedure TTestVPR3Rasterizer.ExceptionInRenderSpan;
var
  Row: Integer;
  Failed: Boolean;
begin
  RandSeed := 9;
  Row := 0;
  while (Row < 200) do
  begin
    Failed := False;
    try
      // Many edges in the first polygon and few in the second
      if (Odd(Row)) then
        FRasterizer.RenderPolyPolygon(PolyPolygon(Circle(150, 110, 100, 200)), BitmapRect, FailingSpan, @Row)
      else
        FRasterizer.RenderPolyPolygon(PolyPolygon(Circle(150, 110, 100, 5)), BitmapRect, FailingSpan, @Row);
    except
      on E: ETestError do
        Failed := True;
    end;
    Check(Failed, 'The exception was lost');
    CheckCoverage(Format('After an exception in row %d', [Row]), PolyPolygon(RandomPoints(20)), BitmapRect, True);
    Inc(Row, 13);
  end;
end;

//------------------------------------------------------------------------------
//
//      TTestPolygonsVPR3
//
//------------------------------------------------------------------------------
type
  // Records the coverage of all pixels, also inside long spans
  TCoverageRenderer = class(TPolygonRenderer32VPR3)
  private
    FArea: Double;
  protected
    procedure RenderSpan(const Span: TValueSpan; DstY: Integer); override;
    function GetRenderSpan: TRenderSpanEvent; override;
  end;

procedure TCoverageRenderer.RenderSpan(const Span: TValueSpan; DstY: Integer);
var
  X: Integer;
begin
  for X := Span.LowX to Span.HighX do
    FArea := FArea + Span.Values[X - Span.LowX];
end;

function TCoverageRenderer.GetRenderSpan: TRenderSpanEvent;
begin
  Result := RenderSpan;
end;

procedure TTestPolygonsVPR3.SetUp;
begin
  inherited;
  FExpected := TBitmap32.Create(BitmapWidth, BitmapHeight);
  FActual := TBitmap32.Create(BitmapWidth, BitmapHeight);
end;

procedure TTestPolygonsVPR3.TearDown;
begin
  FActual.Free;
  FExpected.Free;
  inherited;
end;

procedure TTestPolygonsVPR3.AreaChangedHandler(Sender: TObject; const Area: TRect; const Info: Cardinal);
begin
  SetLength(FAreas, Length(FAreas) + 1);
  FAreas[High(FAreas)] := Area;
end;

procedure TTestPolygonsVPR3.CheckSimilar(const Msg: string; MaxDifference: Integer);
var
  X, Y: Integer;
  A, B: TColor32Entry;
begin
  for Y := 0 to FExpected.Height-1 do
    for X := 0 to FExpected.Width-1 do
    begin
      A := TColor32Entry(FExpected.Pixel[X, Y]);
      B := TColor32Entry(FActual.Pixel[X, Y]);
      if (Abs(A.R - B.R) > MaxDifference) or (Abs(A.G - B.G) > MaxDifference) or (Abs(A.B - B.B) > MaxDifference) then
        CheckEquals(IntToHex(A.ARGB, 8), IntToHex(B.ARGB, 8), Format('%s, pixel (%d, %d)', [Msg, X, Y]));
    end;
  Check(True);
end;

procedure TTestPolygonsVPR3.CompareRenderers(ReferenceClass, RendererClass: TPolygonRenderer32Class);
var
  Renderers: array[0..1] of TPolygonRenderer32;
  Points: TArrayOfArrayOfFloatPoint;
  Center: TFloatPoint;
  i, j: Integer;
begin
  // Clear for each shape, so the differences don't add up
  RandSeed := 10;
  Renderers[0] := ReferenceClass.Create(FExpected);
  Renderers[1] := RendererClass.Create(FActual);
  try
    for i := 0 to 299 do
    begin
      Center := RandomPoints(1, 1.2)[0];
      case i mod 6 of
        0: Points := PolyPolygon(Circle(Center.X, Center.Y, 1 + Random * 20, 20));
        1: Points := PolyPolygon(Circle(Center.X, Center.Y, 50 + Random * 100, 100));
        2: Points := PolyPolygon(Star(Center.X, Center.Y, 20.0, 80.0, 9));
        3: Points := [Circle(Center.X, Center.Y, 90, 80), ReversePolygon(Circle(Center.X, Center.Y, 60 + Random * 25, 60))];
        4: Points := PolyPolygon(BuildPolyline(RandomPoints(3), 1.5));
        5: Points := PolyPolygon(RandomPoints(6));
      end;

      for j := 0 to 1 do
      begin
        Renderers[j].Bitmap.Clear(clWhite32);
        Renderers[j].Color := clBlack32;
        if (i mod 6 = 5) then
          Renderers[j].FillMode := pfAlternate
        else
          Renderers[j].FillMode := pfWinding;
        if (Odd(i div 6)) then
          Renderers[j].PolyPolygonFS(Points, FloatRect(41, 33, 250, 201))
        else
          Renderers[j].PolyPolygonFS(Points);
      end;
      CheckSimilar(Format('Shape %d', [i]), 5);
    end;
  finally
    Renderers[1].Free;
    Renderers[0].Free;
  end;
end;

procedure TTestPolygonsVPR3.CompareVPR;
begin
  CompareRenderers(TPolygonRenderer32VPR, TPolygonRenderer32VPR3);
end;

procedure TTestPolygonsVPR3.CompareVPRMerge;
begin
  FExpected.CombineMode := cmMerge;
  FActual.CombineMode := cmMerge;
  CompareRenderers(TPolygonRenderer32VPR, TPolygonRenderer32VPR3);
end;

procedure TTestPolygonsVPR3.CompareLCD;
begin
  CompareRenderers(TPolygonRenderer32LCD, TPolygonRenderer32VPR3LCD);
end;

procedure TTestPolygonsVPR3.CompareLCD2;
begin
  CompareRenderers(TPolygonRenderer32LCD2, TPolygonRenderer32VPR3LCD2);
end;

procedure TTestPolygonsVPR3.CheckChangedArea(RendererClass: TPolygonRenderer32Class);
var
  Renderer: TPolygonRenderer32;
  i, X, Y: Integer;
begin
  RandSeed := 11;
  Renderer := RendererClass.Create(FActual);
  try
    Renderer.Color := clBlack32;
    FActual.OnAreaChanged := AreaChangedHandler;
    for i := 0 to 199 do
    begin
      FActual.BeginUpdate; // Don't notify about Clear
      FActual.Clear(clWhite32);
      FActual.EndUpdate;

      FAreas := nil;
      Renderer.PolygonFS(RandomPoints(3 + Random(4), 0.2 + Random * 1.5));
      Check(Length(FAreas) <= 1, 'The bitmap must be notified once per polygon');

      for Y := 0 to BitmapHeight-1 do
        for X := 0 to BitmapWidth-1 do
          if (FActual.Pixel[X, Y] <> clWhite32) and
            ((Length(FAreas) = 0) or (not GR32.PtInRect(FAreas[0], GR32.Point(X, Y)))) then
            Fail(Format('Polygon %d: Pixel (%d, %d) is outside the changed area', [i, X, Y]));
    end;
  finally
    FActual.OnAreaChanged := nil;
    Renderer.Free;
  end;
end;

procedure TTestPolygonsVPR3.ChangedArea;
begin
  CheckChangedArea(TPolygonRenderer32VPR3);
end;

procedure TTestPolygonsVPR3.ChangedAreaLCD;
begin
  CheckChangedArea(TPolygonRenderer32VPR3LCD);
  CheckChangedArea(TPolygonRenderer32VPR3LCD2);
end;

procedure TTestPolygonsVPR3.ClearFiller;
var
  Renderer: TPolygonRenderer32VPR3;
  Filler: TClearPolygonFiller;
  Points: TArrayOfArrayOfFloatPoint;
  Exact: ^TCoverage;
  i, X, Y: Integer;
begin
  // The filler also replaces pixels that aren't covered. So there must be none at the ends
  // of a span, or in the middle of a ring.
  RandSeed := 12;
  Filler := TClearPolygonFiller.Create(clRed32);
  Renderer := TPolygonRenderer32VPR3.Create(FActual);
  New(Exact);
  try
    Renderer.Filler := Filler;
    for i := 0 to 59 do
    begin
      if (Odd(i)) then
        Points := PolyPolygon(Circle(Random * BitmapWidth, Random * BitmapHeight, 0.5 + Random * 90, 60))
      else
        Points := [Circle(160, 118, 100 + Random * 10, 100), ReversePolygon(Circle(160, 118, 80 + Random * 10, 100))];

      FActual.Clear(clWhite32);
      Renderer.PolyPolygonFS(Points);
      CalculateExact(Exact^, Points);

      for Y := 0 to BitmapHeight-1 do
        for X := 0 to BitmapWidth-1 do
        begin
          if (Abs(Exact[Y, X]) > 1 / 255) and (FActual.Pixel[X, Y] <> clRed32) then
            Fail(Format('Shape %d: Pixel (%d, %d) was not filled', [i, X, Y]));

          // Short gaps are filled, only check wide ones
          if (FActual.Pixel[X, Y] <> clWhite32) and (Abs(Exact[Y, X]) < 1E-6) and
            ((Odd(i)) or (Sqr(X - 160) + Sqr(Y - 118) > 100 * 100) or (Abs(Y - 118) < 40)) then
            Fail(Format('Shape %d: Pixel (%d, %d) is outside the shape', [i, X, Y]));
        end;
    end;
  finally
    Dispose(Exact);
    Renderer.Free;
    Filler.Free;
  end;
end;

procedure TTestPolygonsVPR3.ReplacedRenderSpan;
var
  Renderer: TCoverageRenderer;
begin
  Renderer := TCoverageRenderer.Create(FActual);
  try
    Renderer.PolygonFS(Rectangle(FloatRect(10.25, 20.5, 300.75, 200.25)));
    // Sign = direction of the edges
    CheckEquals(290.5 * 179.75, Abs(Renderer.FArea), 1, 'Area');
  finally
    Renderer.Free;
  end;
end;

procedure TTestPolygonsVPR3.WideBitmap;
const
  Width = 20000;
  Height = 40;
var
  Points: TArrayOfArrayOfFloatPoint;
  Reference, Renderer: TPolygonRenderer32;
begin
  // Almost horizontal edges, far from the origin
  FExpected.SetSize(Width, Height);
  FActual.SetSize(Width, Height);
  Points := [
    BuildPolygonF([1.5, 2.25, Width - 1.5, 7.75, Width - 3.5, 12.5, 4.5, 9.25]),
    BuildPolygonF([Width - 200.5, 15.5, Width - 0.5, 20.25, Width - 100.25, 38.5])];

  Reference := TPolygonRenderer32VPR.Create(FExpected);
  Renderer := TPolygonRenderer32VPR3.Create(FActual);
  try
    FExpected.Clear(clWhite32);
    Reference.Color := clBlack32;
    Reference.PolyPolygonFS(Points);
    FActual.Clear(clWhite32);
    Renderer.Color := clBlack32;
    Renderer.PolyPolygonFS(Points);
    CheckSimilar('Wide bitmap', 5);
  finally
    Renderer.Free;
    Reference.Free;
  end;
end;

procedure TTestPolygonsVPR3.FloatingPointExceptions;
const
  Width = 2000;
  Height = 40;
  ExceptionBits = $0680; // Invalid operation, division by zero and overflow
  RendererClasses: array[0..2] of TPolygonRenderer32Class = (TPolygonRenderer32VPR3, TPolygonRenderer32VPR3LCD,
    TPolygonRenderer32VPR3LCD2);
var
  SaveMask: TFPUExceptionMask;
  SaveMXCSR: Cardinal;
  Renderer: TPolygonRenderer32;
  Points: TArrayOfArrayOfFloatPoint;
  i, j, k: Integer;
begin
  // The exceptions are enabled by default up to Delphi 11. Valid polygons must not raise any.
  RandSeed := 15;
  FActual.SetSize(Width, Height);
  SaveMXCSR := GetMXCSR;
  SaveMask := SetExceptionMask([exDenormalized, exUnderflow, exPrecision]);
  try
    SetMXCSR(GetMXCSR and (not ExceptionBits)); // SetExceptionMask only changes the FPU on x86

    for i := 0 to High(RendererClasses) do
    begin
      Renderer := RendererClasses[i].Create(FActual);
      try
        for j := 0 to 299 do
        begin
          case j mod 3 of
            // The spans of a narrow shape are stored in memory that the next one, with many solid
            // spans per row, uses for its coverage. What is left of them must not be calculated.
            0: Points := PolyPolygon(Rectangle(FloatRect(100.5, 0, 160 + Random * 20, Height)));
            1:
              begin
                SetLength(Points, 30);
                for k := 0 to High(Points) do
                  Points[k] := Rectangle(FloatRect(k * 64 + Random * 8, 0, k * 64 + 50 + Random * 8, Height));
              end;
          else
            Points := [RandomPoints(3 + Random(8), 3), RandomPoints(3 + Random(8))];
          end;

          Renderer.FillMode := TPolyFillMode(Random(2));
          try
            Renderer.PolyPolygonFS(Points);
          except
            on E: Exception do
              Fail(Format('%s, polygon %d: %s', [Renderer.ClassName, j, E.Message]));
          end;
        end;
      finally
        Renderer.Free;
      end;
    end;
  finally
    SetExceptionMask(SaveMask);
    SetMXCSR(SaveMXCSR);
  end;
  Check(True);
end;

//------------------------------------------------------------------------------

procedure InitializeTestSuites;
var
  TestSuite: TTestSuite;
begin
  TestSuite := TTestSuite.Create('GR32_VPR3');
  RegisterTest(TestSuite);
  TestSuite.AddTests(TTestVPR3Rasterizer);
  TestSuite.AddTests(TTestPolygonsVPR3);
end;

initialization
  InitializeTestSuites;
end.
