/// <summary>
/// DX.Comply.Tests.MapFile.Reader
/// DUnitX tests for TMapFileReader.
/// </summary>
///
/// <remarks>
/// Uses synthetic detailed map-file snippets to verify unit extraction from
/// "Line numbers for ..." sections.
/// </remarks>
///
/// <copyright>
/// Copyright © 2026 Olaf Monien
/// Licensed under MIT
/// </copyright>

unit DX.Comply.Tests.MapFile.Reader;

interface

uses
  DUnitX.TestFramework,
  DX.Comply.MapFile.Reader;

type
  /// <summary>
  /// DUnitX fixture for the map file reader.
  /// </summary>
  [TestFixture]
  TMapFileReaderTests = class
  public
    /// <summary>
    /// The reader must extract unique unit names from line-number sections.
    /// </summary>
    [Test]
    procedure ReadUnitNames_DetailedMap_ExtractsUniqueUnitNames;

    /// <summary>
    /// An ARM/LLVM linker map is not the classic Delphi map. Unit names must
    /// not be guessed from object-file or symbol lines. Issue #100.
    /// </summary>
    [Test]
    procedure ReadUnitNames_LlvmMap_ReturnsNoUnits;

    /// <summary>
    /// The reader must extract unit names from segment entries (M=UnitName).
    /// </summary>
    [Test]
    procedure ReadUnitNames_SegmentMap_ExtractsUnitNamesFromSegments;

    /// <summary>
    /// The reader must merge units from both line-number and segment sections.
    /// </summary>
    [Test]
    procedure ReadUnitNames_MixedMap_MergesLineNumbersAndSegments;

    /// <summary>
    /// The reader must produce unique unit names across both extraction methods.
    /// </summary>
    [Test]
    procedure ReadUnitNames_SegmentMap_DeduplicatesAcrossSections;

    /// <summary>
    /// Units come back in the order of their first appearance.
    /// </summary>
    [Test]
    procedure ReadUnitNames_ManyUnits_KeepsFirstAppearanceOrder;

    /// <summary>
    /// Names that differ only in case count once, with the first spelling.
    /// </summary>
    [Test]
    procedure ReadUnitNames_DifferentCase_KeepsFirstSpelling;

    /// <summary>
    /// 40,000 distinct units must not take quadratic time. The old list scan
    /// needed about 90 seconds here. The test measures the CPU time of the
    /// thread, not wall-clock time, so a busy build machine does not fail it.
    /// </summary>
    [Test]
    [Category('Performance')]
    procedure ReadUnitNames_FortyThousandUnits_DedupesInLinearTime;

    /// <summary>
    /// The "Line numbers for" header is matched case-insensitively.
    /// </summary>
    [Test]
    procedure ReadUnitNames_LowerCaseHeader_ExtractsUnitName;

    /// <summary>
    /// A large map file must be read without compiling a regex per line. The
    /// test measures the CPU time of the thread, so a busy build machine does
    /// not fail it.
    /// </summary>
    [Test]
    [Category('Performance')]
    procedure ReadUnitNames_LargeMap_ReadsQuickly;

    /// <summary>
    /// The Delphi 13 linker writes the map in UTF-8 without a BOM. A unit with
    /// a non-ASCII name must be found in both the segment entries and the
    /// line-number sections. The lines come from a real dcc64 -GD map.
    /// </summary>
    [Test]
    procedure ReadUnitNames_Utf8MapWithoutBom_ExtractsNonAsciiUnitName;

    /// <summary>
    /// A line-number section alone must yield a unit with a non-ASCII name.
    /// </summary>
    [Test]
    procedure ReadUnitNames_Utf8LineNumbersOnly_ExtractsNonAsciiUnitName;

    /// <summary>
    /// A name that ends in a non-ASCII letter must not be cut short.
    /// </summary>
    [Test]
    procedure ReadUnitNames_NameEndsInNonAsciiLetter_KeepsWholeName;

    /// <summary>
    /// Older linkers wrote the map in the ANSI code page. Those bytes are not
    /// valid UTF-8, so the reader must fall back to the ANSI code page.
    /// </summary>
    [Test]
    procedure ReadUnitNames_AnsiMap_ExtractsNonAsciiUnitName;

    /// <summary>
    /// An ASCII-only map from dcc64 must yield exactly the units it lists.
    /// </summary>
    [Test]
    procedure ReadUnitNames_AsciiMap_ExtractsSameUnits;
  end;

implementation

uses
  Winapi.Windows,
  System.IOUtils,
  System.SysUtils;

/// <summary>
/// CPU time of the calling thread in milliseconds (user plus kernel). Unlike
/// wall-clock time it does not grow when other processes load the machine.
/// </summary>
function ThreadCpuMilliseconds: Int64;
var
  LCreation: TFileTime;
  LExit: TFileTime;
  LKernel: TFileTime;
  LUser: TFileTime;
begin
  if not GetThreadTimes(GetCurrentThread, LCreation, LExit, LKernel, LUser) then
    RaiseLastOSError;
  var LKernel100ns := Int64(LKernel.dwHighDateTime) shl 32 or LKernel.dwLowDateTime;
  var LUser100ns := Int64(LUser.dwHighDateTime) shl 32 or LUser.dwLowDateTime;
  Result := (LKernel100ns + LUser100ns) div 10000;
end;

procedure TMapFileReaderTests.ReadUnitNames_LlvmMap_ReturnsNoUnits;
var
  LMapFilePath: string;
  LUnitNames: TArray<string>;
begin
  LMapFilePath := TPath.GetTempFileName;
  try
    TFile.WriteAllText(LMapFilePath,
      'Archive member included to satisfy reference by file (symbol)' + sLineBreak +
      'Linker script and memory map' + sLineBreak +
      '.text           0x0000000000010000' + sLineBreak +
      ' .text.Unit1    0x0000000000010000       Unit1.o' + sLineBreak +
      '                0x0000000000010000       System.SysUtils.Initialize' + sLineBreak +
      'libAndroidApp.so.map' + sLineBreak,
      TEncoding.UTF8);
    LUnitNames := TMapFileReader.ReadUnitNames(LMapFilePath);
    Assert.AreEqual(NativeInt(0), NativeInt(Length(LUnitNames)),
      'An LLVM map must not yield guessed unit names');
  finally
    if TFile.Exists(LMapFilePath) then
      TFile.Delete(LMapFilePath);
  end;
end;

procedure TMapFileReaderTests.ReadUnitNames_DetailedMap_ExtractsUniqueUnitNames;
var
  LMapContent: string;
  LMapFilePath: string;
  LUnitNames: TArray<string>;
begin
  LMapContent :=
    '  Detailed map of segments' + sLineBreak +
    sLineBreak +
    '  Line numbers for DX.Comply.Engine(DX.Comply.Engine.pas) segment CODE' + sLineBreak +
    '  Line numbers for System.SysUtils(System.SysUtils.pas) segment CODE' + sLineBreak +
    '  Line numbers for DX.Comply.Engine(DX.Comply.Engine.pas) segment DATA';

  LMapFilePath := TPath.GetTempFileName;
  try
    TFile.WriteAllText(LMapFilePath, LMapContent, TEncoding.UTF8);
    LUnitNames := TMapFileReader.ReadUnitNames(LMapFilePath);

    Assert.AreEqual(NativeInt(2), NativeInt(Length(LUnitNames)),
      'The map file reader must return unique unit names only once');
    Assert.AreEqual('DX.Comply.Engine', LUnitNames[0],
      'The first extracted unit name must match the first line-number section');
    Assert.AreEqual('System.SysUtils', LUnitNames[1],
      'The second extracted unit name must match the next unique line-number section');
  finally
    if TFile.Exists(LMapFilePath) then
      TFile.Delete(LMapFilePath);
  end;
end;

procedure TMapFileReaderTests.ReadUnitNames_SegmentMap_ExtractsUnitNamesFromSegments;
var
  LMapContent: string;
  LMapFilePath: string;
  LUnitNames: TArray<string>;
begin
  LMapContent :=
    'Start         Length     Name                   Class' + sLineBreak +
    ' 0001:00401000 00683DB8H .text                   CODE' + sLineBreak +
    sLineBreak +
    'Detailed map of segments' + sLineBreak +
    sLineBreak +
    ' 0001:00000000 00010F9C C=CODE     S=.text    G=(none)   M=System   ACBP=A9' + sLineBreak +
    ' 0001:00010F9C 00000C98 C=CODE     S=.text    G=(none)   M=SysInit  ACBP=A9' + sLineBreak +
    ' 0001:00011C34 0000547C C=CODE     S=.text    G=(none)   M=System.Types ACBP=A9' + sLineBreak +
    ' 0001:000170B0 00000C68 C=CODE     S=.text    G=(none)   M=System.UITypes ACBP=A9';

  LMapFilePath := TPath.GetTempFileName;
  try
    TFile.WriteAllText(LMapFilePath, LMapContent, TEncoding.UTF8);
    LUnitNames := TMapFileReader.ReadUnitNames(LMapFilePath);

    Assert.AreEqual(NativeInt(4), NativeInt(Length(LUnitNames)),
      'The reader must extract unit names from M= segment entries');
    Assert.AreEqual('System', LUnitNames[0]);
    Assert.AreEqual('SysInit', LUnitNames[1]);
    Assert.AreEqual('System.Types', LUnitNames[2]);
    Assert.AreEqual('System.UITypes', LUnitNames[3]);
  finally
    if TFile.Exists(LMapFilePath) then
      TFile.Delete(LMapFilePath);
  end;
end;

procedure TMapFileReaderTests.ReadUnitNames_MixedMap_MergesLineNumbersAndSegments;
var
  LMapContent: string;
  LMapFilePath: string;
  LUnitNames: TArray<string>;
begin
  LMapContent :=
    'Detailed map of segments' + sLineBreak +
    ' 0001:00000000 00010F9C C=CODE     S=.text    G=(none)   M=System   ACBP=A9' + sLineBreak +
    ' 0001:00010F9C 00000C98 C=CODE     S=.text    G=(none)   M=SysInit  ACBP=A9' + sLineBreak +
    sLineBreak +
    '  Line numbers for DX.Comply.Engine(DX.Comply.Engine.pas) segment CODE' + sLineBreak +
    '  Line numbers for DX.Comply.Utils(DX.Comply.Utils.pas) segment CODE';

  LMapFilePath := TPath.GetTempFileName;
  try
    TFile.WriteAllText(LMapFilePath, LMapContent, TEncoding.UTF8);
    LUnitNames := TMapFileReader.ReadUnitNames(LMapFilePath);

    Assert.AreEqual(NativeInt(4), NativeInt(Length(LUnitNames)),
      'The reader must collect units from both segment entries and line-number sections');
  finally
    if TFile.Exists(LMapFilePath) then
      TFile.Delete(LMapFilePath);
  end;
end;

procedure TMapFileReaderTests.ReadUnitNames_SegmentMap_DeduplicatesAcrossSections;
var
  LMapContent: string;
  LMapFilePath: string;
  LUnitNames: TArray<string>;
begin
  LMapContent :=
    'Detailed map of segments' + sLineBreak +
    ' 0001:00000000 00010F9C C=CODE     S=.text    G=(none)   M=System.SysUtils ACBP=A9' + sLineBreak +
    ' 0001:00010F9C 00000C98 C=CODE     S=.text    G=(none)   M=System.SysUtils ACBP=A9' + sLineBreak +
    sLineBreak +
    '  Line numbers for System.SysUtils(System.SysUtils.pas) segment CODE';

  LMapFilePath := TPath.GetTempFileName;
  try
    TFile.WriteAllText(LMapFilePath, LMapContent, TEncoding.UTF8);
    LUnitNames := TMapFileReader.ReadUnitNames(LMapFilePath);

    Assert.AreEqual(NativeInt(1), NativeInt(Length(LUnitNames)),
      'Duplicate unit names from segments and line-number sections must be deduplicated');
    Assert.AreEqual('System.SysUtils', LUnitNames[0]);
  finally
    if TFile.Exists(LMapFilePath) then
      TFile.Delete(LMapFilePath);
  end;
end;

procedure TMapFileReaderTests.ReadUnitNames_ManyUnits_KeepsFirstAppearanceOrder;
begin
  var LMapContent :=
    '  Line numbers for Zeta.Unit(Zeta.Unit.pas) segment CODE' + sLineBreak +
    ' 0001:00000000 00000010 C=CODE     S=.text    G=(none)   M=Alpha.Unit ACBP=A9' + sLineBreak +
    '  Line numbers for Zeta.Unit(Zeta.Unit.pas) segment ICODE' + sLineBreak +
    ' 0001:00000010 00000010 C=CODE     S=.text    G=(none)   M=Mid.Unit ACBP=A9' + sLineBreak +
    '  Line numbers for Alpha.Unit(Alpha.Unit.pas) segment CODE';

  var LMapFilePath := TPath.GetTempFileName;
  try
    TFile.WriteAllText(LMapFilePath, LMapContent, TEncoding.UTF8);
    var LUnitNames := TMapFileReader.ReadUnitNames(LMapFilePath);

    Assert.AreEqual(NativeInt(3), NativeInt(Length(LUnitNames)));
    Assert.AreEqual('Zeta.Unit', LUnitNames[0]);
    Assert.AreEqual('Alpha.Unit', LUnitNames[1]);
    Assert.AreEqual('Mid.Unit', LUnitNames[2]);
  finally
    if TFile.Exists(LMapFilePath) then
    begin
      TFile.Delete(LMapFilePath);
    end;
  end;
end;

procedure TMapFileReaderTests.ReadUnitNames_DifferentCase_KeepsFirstSpelling;
begin
  var LMapContent :=
    ' 0001:00000000 00000010 C=CODE     S=.text    G=(none)   M=Vcl.Forms ACBP=A9' + sLineBreak +
    ' 0001:00000010 00000010 C=CODE     S=.text    G=(none)   M=VCL.FORMS ACBP=A9' + sLineBreak +
    '  Line numbers for vcl.forms(Vcl.Forms.pas) segment CODE';

  var LMapFilePath := TPath.GetTempFileName;
  try
    TFile.WriteAllText(LMapFilePath, LMapContent, TEncoding.UTF8);
    var LUnitNames := TMapFileReader.ReadUnitNames(LMapFilePath);

    Assert.AreEqual(NativeInt(1), NativeInt(Length(LUnitNames)),
      'Unit names that differ only in case must be deduplicated');
    Assert.AreEqual('Vcl.Forms', LUnitNames[0]);
  finally
    if TFile.Exists(LMapFilePath) then
    begin
      TFile.Delete(LMapFilePath);
    end;
  end;
end;

procedure TMapFileReaderTests.ReadUnitNames_FortyThousandUnits_DedupesInLinearTime;
const
  cUnitCount = 40000;
  cMaxMilliseconds = 20000;
begin
  var LMapFilePath := TPath.GetTempFileName;
  try
    var LBuilder := TStringBuilder.Create;
    try
      for var i := 0 to cUnitCount - 1 do
      begin
        // One segment entry per unit keeps the line count, and with it the
        // regex cost, low, so the time is mostly the dedupe.
        LBuilder.AppendFormat(' 0001:00000000 00000010 C=CODE     S=.text    G=(none)   M=Unit%d ACBP=A9', [i]);
        LBuilder.AppendLine;
      end;
      TFile.WriteAllText(LMapFilePath, LBuilder.ToString, TEncoding.UTF8);
    finally
      LBuilder.Free;
    end;

    var LCpuStart := ThreadCpuMilliseconds;
    var LUnitNames := TMapFileReader.ReadUnitNames(LMapFilePath);
    var LCpuMilliseconds := ThreadCpuMilliseconds - LCpuStart;

    Assert.AreEqual(NativeInt(cUnitCount), NativeInt(Length(LUnitNames)),
      'Every synthetic unit must be extracted once');
    Assert.AreEqual('Unit0', LUnitNames[0]);
    Assert.AreEqual('Unit' + IntToStr(cUnitCount - 1), LUnitNames[cUnitCount - 1]);
    Assert.IsTrue(LCpuMilliseconds < cMaxMilliseconds,
      Format('Reading %d units took %d ms CPU time, limit is %d ms',
        [cUnitCount, LCpuMilliseconds, cMaxMilliseconds]));
  finally
    if TFile.Exists(LMapFilePath) then
    begin
      TFile.Delete(LMapFilePath);
    end;
  end;
end;

procedure TMapFileReaderTests.ReadUnitNames_LowerCaseHeader_ExtractsUnitName;
var
  LMapFilePath: string;
  LUnitNames: TArray<string>;
begin
  LMapFilePath := TPath.GetTempFileName;
  try
    TFile.WriteAllText(LMapFilePath,
      '  line numbers for DX.Comply.Engine(DX.Comply.Engine.pas) segment CODE',
      TEncoding.UTF8);
    LUnitNames := TMapFileReader.ReadUnitNames(LMapFilePath);

    Assert.AreEqual(NativeInt(1), NativeInt(Length(LUnitNames)),
      'A lower-case "line numbers for" header must still be recognized');
    Assert.AreEqual('DX.Comply.Engine', LUnitNames[0]);
  finally
    if TFile.Exists(LMapFilePath) then
    begin
      TFile.Delete(LMapFilePath);
    end;
  end;
end;

procedure TMapFileReaderTests.ReadUnitNames_LargeMap_ReadsQuickly;
const
  cLineCount = 500000;
  cLinesPerUnit = 500;
  cMaxMilliseconds = 6000;
var
  LBuilder: TStringBuilder;
  LCpuMilliseconds: Int64;
  LCpuStart: Int64;
  LLine: Integer;
  LMapFilePath: string;
  LUnitNames: TArray<string>;
begin
  LMapFilePath := TPath.GetTempFileName;
  try
    LBuilder := TStringBuilder.Create;
    try
      for LLine := 0 to cLineCount - 1 do
      begin
        if LLine mod cLinesPerUnit = 0 then
        begin
          LBuilder.AppendFormat('  Line numbers for Unit%0:d(Unit%0:d.pas) segment .text',
            [LLine div cLinesPerUnit]);
        end
        else
        begin
          LBuilder.Append('    12 0001:00001234    13 0001:00001240    14 0001:0000124C');
        end;

        LBuilder.AppendLine;
      end;

      TFile.WriteAllText(LMapFilePath, LBuilder.ToString, TEncoding.UTF8);
    finally
      LBuilder.Free;
    end;

    LCpuStart := ThreadCpuMilliseconds;
    LUnitNames := TMapFileReader.ReadUnitNames(LMapFilePath);
    LCpuMilliseconds := ThreadCpuMilliseconds - LCpuStart;

    Assert.AreEqual(NativeInt(cLineCount div cLinesPerUnit), NativeInt(Length(LUnitNames)),
      'Every synthetic unit must be extracted');
    Assert.IsTrue(LCpuMilliseconds < cMaxMilliseconds,
      Format('Reading %d lines took %d ms CPU time, limit is %d ms',
        [cLineCount, LCpuMilliseconds, cMaxMilliseconds]));
  finally
    if TFile.Exists(LMapFilePath) then
    begin
      TFile.Delete(LMapFilePath);
    end;
  end;
end;

const
  cNonAsciiUnitName = 'Über.Größe';

/// <summary>
/// Map lines from a dcc64 -GD build of a program that uses the unit
/// Über.Größe, trimmed to the sections the reader parses. With
/// AIncludeNonAsciiUnit False the lines of that unit are left out.
/// </summary>
function Dcc64MapContent(const AIncludeNonAsciiUnit: Boolean): string;
var
  LBuilder: TStringBuilder;
begin
  LBuilder := TStringBuilder.Create;
  try
    LBuilder.AppendLine;
    LBuilder.AppendLine(' Start                 Length     Name                   Class');
    LBuilder.AppendLine(' 0001:0000000140001000 0000EEA0H .text                   CODE');
    LBuilder.AppendLine;
    LBuilder.AppendLine;
    LBuilder.AppendLine('Detailed map of segments');
    LBuilder.AppendLine;
    LBuilder.AppendLine(' 0001:00000000 0000CCFC C=CODE     S=.text    G=(none)   M=System   ALIGN=4');
    LBuilder.AppendLine(' 0001:0000CCFC 00001854 C=CODE     S=.text    G=(none)   M=SysInit  ALIGN=4');
    if AIncludeNonAsciiUnit then
      LBuilder.AppendLine(' 0001:0000E550 00000030 C=CODE     S=.text    G=(none)   M=' + cNonAsciiUnitName + ' ALIGN=4');
    LBuilder.AppendLine(' 0001:0000E580 00000920 C=CODE     S=.text    G=(none)   M=Probe    ALIGN=4');
    LBuilder.AppendLine;
    LBuilder.AppendLine;
    LBuilder.AppendLine('  Address             Publics by Name');
    LBuilder.AppendLine;
    if AIncludeNonAsciiUnit then
      LBuilder.AppendLine(' 0001:0000E560       ' + cNonAsciiUnitName + '.Finalization');
    LBuilder.AppendLine(' 0005:0000114C       Probe.$pdata$_ZN5Probe12FinalizationEv');
    LBuilder.AppendLine;
    LBuilder.AppendLine;
    if AIncludeNonAsciiUnit then
    begin
      LBuilder.AppendLine('Line numbers for ' + cNonAsciiUnitName + '(' + cNonAsciiUnitName + '.pas) segment .text');
      LBuilder.AppendLine;
      LBuilder.AppendLine('    11 0001:0000E550    12 0001:0000E555    14 0001:0000E570');
      LBuilder.AppendLine;
    end;
    LBuilder.AppendLine('Line numbers for Probe(Probe.dpr) segment .text');
    LBuilder.AppendLine;
    LBuilder.AppendLine('     5 0001:0000E590     6 0001:0000E5AF     7 0001:0000E5CF');
    LBuilder.AppendLine;
    LBuilder.AppendLine('Bound resource files');
    Result := LBuilder.ToString;
  finally
    LBuilder.Free;
  end;
end;

/// <summary>
/// Writes AContent in AEncoding without a preamble (BOM), as the linker does.
/// </summary>
procedure WriteWithoutBom(const AMapFilePath, AContent: string; const AEncoding: TEncoding);
begin
  TFile.WriteAllBytes(AMapFilePath, AEncoding.GetBytes(AContent));
end;

procedure TMapFileReaderTests.ReadUnitNames_Utf8MapWithoutBom_ExtractsNonAsciiUnitName;
begin
  var LMapFilePath := TPath.GetTempFileName;
  try
    WriteWithoutBom(LMapFilePath, Dcc64MapContent(True), TEncoding.UTF8);
    var LUnitNames := TMapFileReader.ReadUnitNames(LMapFilePath);

    Assert.AreEqual(NativeInt(4), NativeInt(Length(LUnitNames)),
      'Every unit of the map must be extracted');
    Assert.AreEqual('System', LUnitNames[0]);
    Assert.AreEqual('SysInit', LUnitNames[1]);
    Assert.AreEqual(cNonAsciiUnitName, LUnitNames[2], False);
    Assert.AreEqual('Probe', LUnitNames[3]);
  finally
    if TFile.Exists(LMapFilePath) then
    begin
      TFile.Delete(LMapFilePath);
    end;
  end;
end;

procedure TMapFileReaderTests.ReadUnitNames_Utf8LineNumbersOnly_ExtractsNonAsciiUnitName;
begin
  var LMapFilePath := TPath.GetTempFileName;
  try
    WriteWithoutBom(LMapFilePath,
      'Line numbers for ' + cNonAsciiUnitName + '(' + cNonAsciiUnitName + '.pas) segment .text', TEncoding.UTF8);
    var LUnitNames := TMapFileReader.ReadUnitNames(LMapFilePath);

    Assert.AreEqual(NativeInt(1), NativeInt(Length(LUnitNames)),
      'A line-number section with a non-ASCII unit name must be recognized');
    Assert.AreEqual(cNonAsciiUnitName, LUnitNames[0], False);
  finally
    if TFile.Exists(LMapFilePath) then
    begin
      TFile.Delete(LMapFilePath);
    end;
  end;
end;

procedure TMapFileReaderTests.ReadUnitNames_NameEndsInNonAsciiLetter_KeepsWholeName;
begin
  var LMapFilePath := TPath.GetTempFileName;
  try
    WriteWithoutBom(LMapFilePath,
      ' 0001:0000E550 00000030 C=CODE     S=.text    G=(none)   M=Maß ALIGN=4', TEncoding.UTF8);
    var LUnitNames := TMapFileReader.ReadUnitNames(LMapFilePath);

    Assert.AreEqual(NativeInt(1), NativeInt(Length(LUnitNames)));
    Assert.AreEqual('Maß', LUnitNames[0], False);
  finally
    if TFile.Exists(LMapFilePath) then
    begin
      TFile.Delete(LMapFilePath);
    end;
  end;
end;

procedure TMapFileReaderTests.ReadUnitNames_AnsiMap_ExtractsNonAsciiUnitName;
begin
  // The unit name must survive the ANSI code page of this machine, as it
  // does in Windows-1252.
  if TEncoding.ANSI.GetString(TEncoding.ANSI.GetBytes(cNonAsciiUnitName)) <> cNonAsciiUnitName then
  begin
    Assert.Pass('The ANSI code page cannot represent ' + cNonAsciiUnitName);
    Exit;
  end;

  var LMapFilePath := TPath.GetTempFileName;
  try
    WriteWithoutBom(LMapFilePath, Dcc64MapContent(True), TEncoding.ANSI);
    var LUnitNames := TMapFileReader.ReadUnitNames(LMapFilePath);

    Assert.AreEqual(NativeInt(4), NativeInt(Length(LUnitNames)),
      'Every unit of an ANSI map must be extracted');
    Assert.AreEqual(cNonAsciiUnitName, LUnitNames[2], False);
  finally
    if TFile.Exists(LMapFilePath) then
    begin
      TFile.Delete(LMapFilePath);
    end;
  end;
end;

procedure TMapFileReaderTests.ReadUnitNames_AsciiMap_ExtractsSameUnits;
begin
  var LMapFilePath := TPath.GetTempFileName;
  try
    WriteWithoutBom(LMapFilePath, Dcc64MapContent(False), TEncoding.UTF8);
    var LUnitNames := TMapFileReader.ReadUnitNames(LMapFilePath);

    Assert.AreEqual(NativeInt(3), NativeInt(Length(LUnitNames)),
      'An ASCII map must yield exactly the units it lists');
    Assert.AreEqual('System', LUnitNames[0]);
    Assert.AreEqual('SysInit', LUnitNames[1]);
    Assert.AreEqual('Probe', LUnitNames[2]);
  finally
    if TFile.Exists(LMapFilePath) then
    begin
      TFile.Delete(LMapFilePath);
    end;
  end;
end;

initialization
  TDUnitX.RegisterTestFixture(TMapFileReaderTests);

end.