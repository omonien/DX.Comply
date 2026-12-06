/// <summary>
/// DX.Comply.ProjectScanner
/// Scans and parses Delphi .dproj project files.
/// </summary>
///
/// <remarks>
/// This unit provides TProjectScanner which extracts metadata from .dproj files:
/// - Project name and version
/// - Platform and configuration settings
/// - Output directories
/// - Runtime package dependencies
///
/// Uses a lightweight regex-based XML reader that works in all environments
/// (IDE, CLI, test runners) without requiring MSXML or COM registration.
///
/// Edge cases handled:
/// - UTF-8 BOM in .dproj files
/// - Multi-platform projects (Win32, Win64, macOS, etc.)
/// - Config hierarchy mapping (Debug/Release to Cfg_N, and CfgParent down to Base)
/// - .dproj, .groupproj, .dpk, .dpr, and .bdsproj file extensions
/// - MSBuild variable replacement ($(Platform), $(Config), $(ProductVersion), $(MSBuildProjectName))
/// - Missing/empty PropertyGroups with defensive fallbacks
/// - Forward/backslash normalization
/// </remarks>
///
/// <copyright>
/// Copyright (c) 2026 Olaf Monien
/// Licensed under MIT
/// </copyright>

unit DX.Comply.ProjectScanner;

interface

uses
  System.SysUtils,
  System.StrUtils,
  System.Classes,
  System.IOUtils,
  System.RegularExpressions,
  System.Generics.Collections,
  System.Generics.Defaults,
  System.Win.Registry,
  Winapi.Windows,
  DX.Comply.Engine.Intf,
  DX.Comply.LegacyProject;

type
  /// <summary>
  /// Looks up the value of a $(Name) variable. Returns False when the
  /// variable is not defined. Used for the IDE environment variable overrides.
  /// </summary>
  TEnvironmentLookup = reference to function(const AName: string;
    out AValue: string): Boolean;

  /// <summary>
  /// Implementation of IProjectScanner for scanning .dproj files.
  /// Uses regex-based parsing — no MSXML or COM dependencies.
  /// </summary>
  TProjectScanner = class(TInterfacedObject, IProjectScanner)
  private
    const
      cDefaultPlatform = 'Win32';
      cDefaultConfig = 'Debug';
      /// <summary>How deep values that contain $(Name) tokens are expanded.</summary>
      cMaxVariableDepth = 8;
      /// <summary>Valid Delphi project file extensions.</summary>
      cValidExtensions: array[0..4] of string = (
        '.dproj', '.groupproj', '.dpk', '.dpr', '.bdsproj');
  private
    FXmlText: string;
    FCurrentPlatform: string;
    FCurrentConfig: string;
    FConfigKey: string;
    FWarnings: TList<string>;
    /// <summary>
    /// Optional Delphi 7 root passed in before Scan. Empty uses the registry.
    /// </summary>
    FDelphi7Root: string;
    /// <summary>
    /// BDS version used for $(ProductVersion), for example 37.0.
    /// Set at the start of each scan. Empty when no install is found.
    /// </summary>
    FBdsProductVersion: string;
    /// <summary>
    /// IDE environment variable overrides for FBdsProductVersion, loaded once
    /// per scan. Nil until the first unresolved $(Name) needs them.
    /// </summary>
    FIdeOverrides: TDictionary<string, string>;
    /// <summary>
    /// Replaces the registry lookup of IDE overrides. Set by tests.
    /// </summary>
    FIdeOverrideLookup: TEnvironmentLookup;
    /// <summary>
    /// Replaces the IDE library path from the registry. Set by tests.
    /// </summary>
    FIdeLibrarySearchPath: string;
    /// <summary>
    /// BDS version passed in with SetBdsVersion, for example 23.0. Empty
    /// means the BDS environment variable, then the newest installed Delphi.
    /// </summary>
    FBdsVersionOverride: string;
    /// <summary>
    /// Variable names already reported as unresolved in this scan.
    /// </summary>
    FReportedUnresolved: TDictionary<string, Boolean>;
    FPlatformExplicit: Boolean;
    FConfigurationExplicit: Boolean;
    /// <summary>
    /// Detects the Cfg_N key that corresponds to the requested configuration
    /// name (e.g. Debug -> Cfg_1, Release -> Cfg_2) by inspecting
    /// BuildConfiguration items.
    /// </summary>
    function DetectConfigKey(const AConfigName: string): string;
    /// <summary>
    /// Returns all PropertyGroup blocks whose Condition attribute contains
    /// ACondition (case-insensitive). If ACondition is empty, returns the first
    /// unconditional PropertyGroup. Returns all matches (not just the first).
    /// </summary>
    function GetPropertyGroupContents(const ACondition: string): TArray<string>;
    /// <summary>
    /// Returns the text content of the first PropertyGroup whose Condition
    /// attribute contains ACondition (case-insensitive). Empty string = any.
    /// </summary>
    function GetPropertyGroupContent(const ACondition: string): string;
    /// <summary>
    /// Returns the content of the first PropertyGroup without a Condition attribute.
    /// Used for legacy Delphi 2007 projects where defaults live in unconditional blocks.
    /// </summary>
    function GetUnconditionalPropertyGroupContent: string;
    /// <summary>
    /// Reads the text content of element AName from AXmlBlock.
    /// </summary>
    function GetElementValue(const AXmlBlock, AName: string): string;
    /// <summary>
    /// True when AXmlBlock holds an AName element, also an empty one such as
    /// &lt;AName&gt;&lt;/AName&gt; or &lt;AName/&gt;. AValue is the trimmed text.
    /// </summary>
    function TryGetElementValue(const AXmlBlock, AName: string; out AValue: string): Boolean;
    /// <summary>
    /// CfgParent of the BuildConfiguration whose Key is AConfigKey.
    /// Empty when that item has no parent. Base is returned as Base.
    /// </summary>
    function ConfigParentKey(const AConfigKey: string): string;
    /// <summary>
    /// Parent keys of FConfigKey, from the one under Base to the immediate
    /// parent. Base is not included. A repeated key stops the walk.
    /// </summary>
    function AncestorConfigKeys: TArray<string>;
    /// <summary>
    /// Applies the configuration property group for AConfigKey, then the
    /// group for the active platform. Later groups override earlier ones.
    /// </summary>
    procedure ApplyConfigPropertyGroups(const AConfigKey, AName: string;
      var AValueSoFar: string; var AFound: Boolean);
    /// <summary>
    /// Reads AName from property groups matching Base, platform, each
    /// CfgParent from Base toward the selected configuration, and that
    /// configuration (later groups override earlier ones). A $(AName) in a
    /// later value is replaced with the value of the earlier groups, as
    /// MSBuild does.
    /// </summary>
    function GetPropertyValue(const AName: string; const ADefault: string = ''): string;
    /// <summary>
    /// Takes the value of AName in AXmlBlock, a later property group, over
    /// AValueSoFar, the value of the earlier groups. As in MSBuild, $(AName) in
    /// the value stands for AValueSoFar, so x;$(DCC_UnitSearchPath) extends the
    /// base group instead of replacing it. Before any group defines AName,
    /// $(AName) is the environment variable of the same name, or empty.
    /// A missing element changes nothing. An empty element clears the value.
    /// AFound becomes True once a group defines AName.
    /// </summary>
    procedure TakeValue(const AName, AXmlBlock: string; var AValueSoFar: string;
      var AFound: Boolean);
    /// <summary>
    /// Extracts runtime packages from DCC_UsePackage when UsePackages is true.
    /// A readable PE output keeps only packages named in its import table.
    /// </summary>
    function ExtractRuntimePackages(const AOutputFilePath, ADllSuffix: string): TList<string>;
    /// <summary>
    /// True when UsePackages resolves to true for the active config and platform.
    /// </summary>
    function LinksWithRuntimePackages: Boolean;
    /// <summary>
    /// True when a version is set by SetBdsVersion and the BDS environment
    /// variable names another one.
    /// </summary>
    function EnvironmentIsOtherBdsVersion: Boolean;
    /// <summary>
    /// Value of a variable the IDE defines itself, for example BDSLIB or
    /// BDSUSERDIR. rsvars.bat does not set all of them.
    /// </summary>
    function TryGetIdeVariable(const AName: string; out AValue: string): Boolean;
    /// <summary>
    /// Looks up AName in the process environment first, then in the IDE
    /// environment variable overrides, then among the variables the IDE
    /// defines itself. With a version set by SetBdsVersion, a variable the
    /// IDE defines is not read from the environment of another version. An
    /// empty value counts as not found.
    /// </summary>
    function TryLookupVariable(const AName: string; out AValue: string): Boolean;
    /// <summary>
    /// Replaces $(Name) tokens from the process environment and the IDE
    /// overrides. Values that contain tokens themselves are expanded up to
    /// ADepth levels. Unknown tokens stay in place and are reported once.
    /// </summary>
    function ExpandVariableTokens(const AInput: string; ADepth: Integer): string;
    /// <summary>
    /// Replaces known MSBuild tokens, then environment variables, without
    /// touching path separators. AValue may hold a list separated by ';'.
    /// </summary>
    function ExpandMsBuildVariables(const AValue, AProjectName: string;
      AEmptyProductVersion: Boolean): string;
    /// <summary>
    /// BDS version for this scan and, in ASource, where it came from:
    /// SetBdsVersion, the BDS environment variable, or the newest install.
    /// </summary>
    function SelectBdsVersion(out ASource: string): string;
    /// <summary>
    /// Replaces known MSBuild tokens, then environment variables.
    /// When AEmptyProductVersion is true, $(ProductVersion) and its aliases
    /// become empty instead of the detected BDS version.
    /// </summary>
    function ExpandMsBuildPath(const APath, AProjectName: string;
      AEmptyProductVersion: Boolean): string;
    /// <summary>
    /// Replaces MSBuild variable tokens with actual platform/config values.
    /// </summary>
    function NormalizePath(const APath, AProjectName: string): string;
    /// <summary>
    /// Resolves a configured build path to a normalized absolute path.
    /// </summary>
    function ResolveBuildPath(const ARawPath, AProjectDir, AProjectName: string): string;
    /// <summary>
    /// Resolves an output directory, preferring a candidate that exists on disk.
    /// ANotes receives one progress line when the raw path contains a token.
    /// </summary>
    function ResolveOutputDirectory(const ARawPath, AProjectDir, AProjectName,
      ALabel: string; const ANotes: TList<string>): string;
    /// <summary>
    /// Returns application, library, or package from AppType or the main
    /// source. The platform decides the file name.
    /// </summary>
    function DetectOutputKind(const AMainSourcePath: string): TPrimaryOutputKind;
    /// <summary>
    /// Reads DllSuffix for the active configuration. Returns False when the
    /// value still contains an unresolved $(...) token.
    /// </summary>
    function TryResolveDllSuffix(const AProjectName: string; out ASuffix: string): Boolean;
    /// <summary>
    /// Reads DCC_OutputExt, expands its variables, and normalises it to an
    /// extension with a leading dot. False, with a warning, when a variable
    /// stays unresolved and a Windows target would use the value.
    /// </summary>
    function TryResolveOutputExt(const AProjectName: string; out AExt: string): Boolean;
    /// <summary>
    /// Fills ArtefactOutputDir and OutputFilePath from the active output
    /// directories, AppType, and DllSuffix.
    /// </summary>
    procedure ResolveOutputFile(var AProjectInfo: TProjectInfo);
    /// <summary>
    /// Builds the expected map file path for the selected project build.
    /// </summary>
    function BuildExpectedMapFilePath(const AProjectInfo: TProjectInfo): string;
    /// <summary>
    /// Delphi folder and property-group suffix for the platform being scanned.
    /// Android32 becomes Android. Android64 stays Android64.
    /// </summary>
    function PlatformToken: string;
    /// <summary>
    /// ADirectory with the Delphi platform folder replaced by the name the
    /// caller passed, when those names differ. Used when the build is still
    /// in the other folder.
    /// </summary>
    function AlternateOutputDirectory(const ADirectory: string): string;
    /// <summary>
    /// Adds semicolon-delimited values to a list, optionally normalizing them as paths.
    /// Path entries are expanded first; one that still holds a $(Name) is skipped.
    /// In a list of names, entries that start with $ are skipped.
    /// </summary>
    procedure AddDelimitedValues(const AValue: string; const AValues: TList<string>;
      const AProjectDir, AProjectName: string; ANormalizeAsPath: Boolean);
    /// <summary>
    /// Adds a path to the list only when it exists and is not already present.
    /// </summary>
    procedure AddExistingPath(const APath: string; const AValues: TList<string>);
    /// <summary>
    /// Adds a project unit reference if it is not already present.
    /// </summary>
    procedure AddProjectUnitReference(const AReference: TProjectUnitReference;
      const AReferences: TProjectUnitReferenceList);
    /// <summary>
    /// Copies unique string values from one list into another.
    /// </summary>
    procedure CopyUniqueValues(const ASource, ATarget: TList<string>);
    /// <summary>
    /// Builds global Delphi library/source search roots for the detected toolchain,
    /// including IDE Library Paths from the registry (third-party components).
    /// </summary>
    function BuildGlobalSearchPaths(const AToolchain: TDelphiToolchainInfo;
      AUsesDebugDCUs: Boolean): TList<string>;
    /// <summary>
    /// Reads the IDE Library Search Path from the Windows registry for the
    /// given BDS version and platform (contains third-party component paths).
    /// </summary>
    function ReadIdeLibrarySearchPath(const ABdsVersion, APlatform: string): string;
    /// <summary>
    /// Detects Delphi toolchain metadata for the current machine.
    /// </summary>
    function DetectToolchainInfo: TDelphiToolchainInfo;
    /// <summary>
    /// Extracts DCCReference include paths from the .dproj file.
    /// </summary>
    function ExtractDprojUnitReferences(const AProjectDir, AProjectName: string): TProjectUnitReferenceList;
    /// <summary>
    /// Extracts explicit unit references from all available project metadata sources.
    /// </summary>
    function ExtractExplicitUnitReferences(const AProjectPath, AProjectDir,
      AProjectName, AMainSourcePath: string): TProjectUnitReferenceList;
    /// <summary>
    /// Extracts explicit unit references from the main .dpr / .dpk source file.
    /// </summary>
    function ExtractMainSourceUnitReferences(const AMainSourcePath, AProjectDir,
      AProjectName: string): TProjectUnitReferenceList;
    /// <summary>
    /// Resolves the main source file of the project.
    /// </summary>
    function ExtractMainSourcePath(const AProjectPath, AProjectDir, AProjectName: string): string;
    /// <summary>
    /// Extracts the effective unit search paths for the current platform/configuration.
    /// </summary>
    function ExtractSearchPaths(const AProjectDir, AProjectName: string): TList<string>;
    /// <summary>
    /// Determines whether the selected build uses Delphi debug DCUs.
    /// </summary>
    function ExtractUseDebugDCUs: Boolean;
    /// <summary>
    /// Returns the root directory of the supplied Delphi version.
    /// </summary>
    function GetBdsRootDirForVersion(const AVersion: string): string;
    /// <summary>
    /// Extracts the effective unit scope names for the current platform/configuration.
    /// </summary>
    function ExtractUnitScopeNames: TList<string>;
    /// <summary>
    /// Reads the fixed file version of the specified executable.
    /// </summary>
    function GetFileVersionText(const AFilePath: string): string;
    /// <summary>
    /// Detects targeted platforms from two sources and merges them:
    /// (1) the TargetedPlatforms numeric bitmask, and
    /// (2) named &lt;Platform value="X"&gt;True&lt;/Platform&gt; entries in
    /// &lt;BorlandProject&gt;&lt;Platforms&gt; — used by LLVM/mobile targets.
    /// </summary>
    function DetectTargetedPlatforms: TArray<string>;
    /// <summary>
    /// Loads the .dproj file content, handling BOM and encoding correctly.
    /// </summary>
    procedure LoadProjectFile(const AProjectPath: string);
    /// <summary>
    /// Normalizes and resolves explicit project unit paths.
    /// </summary>
    function ResolveUnitReferencePath(const APath, AProjectDir, AProjectName: string): string;
    /// <summary>
    /// Resolves a legacy output or search directory. Empty input returns an
    /// empty string. A path that still contains $(...) falls back to the
    /// project directory when ARequired is True.
    /// </summary>
    function ResolveLegacyDirectory(const ARawPath, AProjectDir, AProjectName,
      ADelphiRoot: string; ARequired: Boolean): string;
    /// <summary>
    /// Fills AProjectInfo from a .dpr, .dpk, or .bdsproj and its sibling
    /// .dof/.cfg. .dof values win over .cfg values.
    /// </summary>
    procedure PopulateLegacyProject(var AProjectInfo: TProjectInfo;
      const APlatform, AConfiguration: string);
    /// <summary>
    /// Adds Delphi 7 Lib/Source directories and the IDE library search path.
    /// </summary>
    procedure AddDelphi7LibraryPaths(const AProjectInfo: TProjectInfo;
      const ARoot, ALibrarySearchPath, AProjectName: string);
  public
    constructor Create;
    destructor Destroy; override;
    // IProjectScanner
    function Scan(const AProjectPath, APlatform, AConfiguration: string): TProjectInfo;
    function Validate(const AProjectPath: string): Boolean;
    procedure SetDelphi7Root(const ARoot: string);
    procedure SetBdsVersion(const AVersion: string);
    procedure SetExplicitTargetRequest(APlatformExplicit,
      AConfigurationExplicit: Boolean);
    /// <summary>
    /// Replaces the registry lookup of the IDE environment variable overrides,
    /// for tests. Nil restores the registry lookup.
    /// </summary>
    procedure SetIdeOverrideLookup(const ALookup: TEnvironmentLookup);
    /// <summary>
    /// Replaces the IDE library path read from the registry, for tests.
    /// An empty value restores the registry lookup.
    /// </summary>
    procedure SetIdeLibrarySearchPath(const ASearchPath: string);
  end;

/// <summary>
/// BDS version DX.Comply records for the detected Delphi install,
/// for example 37.0. Empty when no install is found.
/// $(ProductVersion), $(BDSVersion), and $(BDSVER) expand to this value.
/// </summary>
function DetectBdsProductVersion: string;

/// <summary>
/// Trims AVersion and adds .0 when it has no dot, so 23 becomes 23.0.
/// </summary>
function NormalizeBdsVersion(const AVersion: string): string;

/// <summary>
/// Reads the user overrides from Tools, Options, Environment Variables of the
/// given BDS version (HKCU\Software\Embarcadero\BDS\&lt;ver&gt;\Environment
/// Variables). The IDE applies them only to its own process, so a standalone
/// CLI run has to read them here. Names are case-insensitive. The caller owns
/// the result, which is empty when the key does not exist.
/// </summary>
function ReadIdeEnvironmentOverrides(const ABdsVersion: string): TDictionary<string, string>;

/// <summary>
/// When AProjectPath is a .dpr and a .dproj with the same base name is in
/// the same folder, returns True and that .dproj in ADprojPath. Delphi
/// opens the .dproj in that case too. A .dpr without a .dproj (a Delphi 7
/// project) and any other extension return False and an empty ADprojPath.
/// </summary>
function TryFindDprojForDpr(const AProjectPath: string;
  out ADprojPath: string): Boolean;

/// <summary>
/// Info text for a .dpr that was replaced by its .dproj, for example
/// "Using Foo.dproj found next to Foo.dpr."
/// </summary>
function DprojForDprMessage(const ADprPath, ADprojPath: string): string;

/// <summary>
/// Reads DLL names from a PE import directory (PE32 and PE32+).
/// Returns False when the file is missing, unreadable, or not a valid PE.
/// ANames is empty on failure. A valid PE with no imports returns True and
/// an empty list. Never raises.
/// </summary>
function TryReadPeImportNames(const AFilePath: string;
  out ANames: TArray<string>): Boolean;

/// <summary>
/// Returns the value of AKey from a .dproj VerInfo_Keys string such as
/// CompanyName=Acme;FileVersion=1.0.0.0. The key match ignores case.
/// Returns an empty string when the key is missing, empty, or still holds an
/// unexpanded $(...) macro.
/// </summary>
function ExtractVerInfoKeyValue(const AVerInfoKeys, AKey: string): string;

/// <summary>
/// Trims a dotted version and keeps every character of each component.
/// 16.0.0.7 stays 16.0.0.7. A component is not reduced to its first digit.
/// A value with no dot is trimmed and returned as it is.
/// </summary>
function PreserveDottedVersion(const AValue: string): string;

implementation

/// <summary>
/// True when AText ends in an XML entity that still lacks its ';', such as
/// "Smith &amp" or "A &#38". Splitting VerInfo_Keys on ';' cuts there.
/// </summary>
function EndsWithOpenXmlEntity(const AText: string): Boolean;
var
  LAmpPos, I: Integer;
  LName: string;
begin
  Result := False;
  LAmpPos := LastDelimiter('&', AText);
  if LAmpPos = 0 then
    Exit;
  LName := Copy(AText, LAmpPos + 1, MaxInt);
  if (LName = 'amp') or (LName = 'lt') or (LName = 'gt') or (LName = 'quot') or
    (LName = 'apos') then
    Exit(True);
  // Numeric reference: #38 or #x26.
  if (Length(LName) < 2) or (Length(LName) > 8) or (LName[1] <> '#') then
    Exit;
  for I := 2 to Length(LName) do
    if not CharInSet(LName[I], ['0'..'9', 'a'..'f', 'A'..'F', 'x', 'X']) then
      Exit;
  Result := True;
end;

/// <summary>
/// Decodes the XML entities of a value taken from the raw .dproj text:
/// the five named ones and numeric references. Unknown text stays as it is.
/// </summary>
function DecodeXmlEntities(const AValue: string): string;
var
  I, LEnd, LCode: Integer;
  LName: string;
begin
  if Pos('&', AValue) = 0 then
    Exit(AValue);
  Result := '';
  I := 1;
  while I <= Length(AValue) do
  begin
    if AValue[I] = '&' then
    begin
      LEnd := Pos(';', AValue, I + 1);
      if (LEnd > 0) and (LEnd - I <= 9) then
      begin
        LName := Copy(AValue, I + 1, LEnd - I - 1);
        LCode := -1;
        if LName = 'amp' then
          LCode := Ord('&')
        else if LName = 'lt' then
          LCode := Ord('<')
        else if LName = 'gt' then
          LCode := Ord('>')
        else if LName = 'quot' then
          LCode := Ord('"')
        else if LName = 'apos' then
          LCode := Ord('''')
        else if (Length(LName) > 2) and (LName[1] = '#') and CharInSet(LName[2], ['x', 'X']) then
          LCode := StrToIntDef('$' + Copy(LName, 3, MaxInt), -1)
        else if (Length(LName) > 1) and (LName[1] = '#') then
          LCode := StrToIntDef(Copy(LName, 2, MaxInt), -1);
        if (LCode > 0) and (LCode <= $FFFF) then
        begin
          Result := Result + Char(LCode);
          I := LEnd + 1;
          Continue;
        end;
      end;
    end;
    Result := Result + AValue[I];
    Inc(I);
  end;
end;

function ExtractVerInfoKeyValue(const AVerInfoKeys, AKey: string): string;
var
  LPair: string;
  LEqualPos, I: Integer;
  LParts: TArray<string>;
  LPairs: TList<string>;
begin
  Result := '';
  // The value comes from the raw .dproj text, so "&" is written "&amp;".
  // The ';' of an entity is not a separator: such pieces are joined again
  // before the pairs are read, and the value is decoded (issue #88).
  LParts := AVerInfoKeys.Split([';']);
  LPairs := TList<string>.Create;
  try
    I := 0;
    while I <= High(LParts) do
    begin
      LPair := LParts[I];
      while (I < High(LParts)) and EndsWithOpenXmlEntity(LPair) do
      begin
        Inc(I);
        LPair := LPair + ';' + LParts[I];
      end;
      // The last piece of the list has no following ';' to give back.
      if (I = High(LParts)) and EndsWithOpenXmlEntity(LPair) and
        AVerInfoKeys.EndsWith(';') then
        LPair := LPair + ';';
      LPairs.Add(LPair);
      Inc(I);
    end;
    LParts := LPairs.ToArray;
  finally
    LPairs.Free;
  end;
  for LPair in LParts do
  begin
    LEqualPos := Pos('=', LPair);
    if LEqualPos < 2 then
    begin
      Continue;
    end;
    if SameText(Trim(Copy(LPair, 1, LEqualPos - 1)), AKey) then
    begin
      Result := Trim(DecodeXmlEntities(Copy(LPair, LEqualPos + 1, MaxInt)));
      if Pos('$(', Result) > 0 then
      begin
        Result := '';
      end;
      Exit;
    end;
  end;
end;

function PreserveDottedVersion(const AValue: string): string;
var
  LIndex: Integer;
  LPart: string;
  LParts: TArray<string>;
begin
  Result := Trim(AValue);
  if Pos('.', Result) = 0 then
    Exit;

  // Split on the dots and join the trimmed components. "16" stays "16".
  LParts := Result.Split(['.']);
  Result := '';
  for LIndex := 0 to High(LParts) do
  begin
    LPart := Trim(LParts[LIndex]);
    if LPart = '' then
      Continue;
    if Result <> '' then
      Result := Result + '.';
    Result := Result + LPart;
  end;
end;

function ReplacePathSegment(const APath, AFrom, ATo: string): string;
var
  I: Integer;
  LParts: TArray<string>;
begin
  Result := APath;
  if (AFrom = '') or (ATo = '') or SameText(AFrom, ATo) then
    Exit;

  LParts := APath.Split(['\', '/']);
  for I := 0 to High(LParts) do
    if SameText(LParts[I], AFrom) then
      LParts[I] := ATo;
  Result := string.Join('\', LParts);
end;

function ReadLatestInstalledBdsVersion: string;
var
  LMajor: Integer;
  LMaxMajor: Integer;
  LRegistry: TRegistry;
  LVersionName: string;
  LVersionNames: TStringList;
  procedure CollectVersions(const AAccess: REGSAM);
  begin
    LRegistry.Access := KEY_READ or AAccess;
    if not LRegistry.OpenKeyReadOnly('\SOFTWARE\Embarcadero\BDS') then
      Exit;
    try
      LRegistry.GetKeyNames(LVersionNames);
    finally
      LRegistry.CloseKey;
    end;
  end;
begin
  Result := '';
  LMaxMajor := -1;
  LRegistry := TRegistry.Create;
  LVersionNames := TStringList.Create;
  try
    LRegistry.RootKey := HKEY_LOCAL_MACHINE;
    CollectVersions(KEY_WOW64_32KEY);
    CollectVersions(KEY_WOW64_64KEY);

    for LVersionName in LVersionNames do
    begin
      LMajor := StrToIntDef(LVersionName.Split(['.'])[0], -1);
      if LMajor > LMaxMajor then
      begin
        LMaxMajor := LMajor;
        Result := LVersionName;
      end;
    end;
  finally
    LVersionNames.Free;
    LRegistry.Free;
  end;
end;

function ReadIdeEnvironmentOverrides(const ABdsVersion: string): TDictionary<string, string>;
var
  LName: string;
  LNames: TStringList;
  LRegistry: TRegistry;
begin
  Result := TDictionary<string, string>.Create(TIStringComparer.Ordinal);
  if Trim(ABdsVersion) = '' then
  begin
    Exit;
  end;

  LRegistry := TRegistry.Create(KEY_READ);
  LNames := TStringList.Create;
  try
    LRegistry.RootKey := HKEY_CURRENT_USER;
    if not LRegistry.OpenKeyReadOnly('\Software\Embarcadero\BDS\' + Trim(ABdsVersion) +
      '\Environment Variables') then
    begin
      Exit;
    end;

    try
      LRegistry.GetValueNames(LNames);
      for LName in LNames do
      begin
        if LRegistry.GetDataType(LName) in [rdString, rdExpandString] then
        begin
          Result.AddOrSetValue(LName, LRegistry.ReadString(LName));
        end;
      end;
    finally
      LRegistry.CloseKey;
    end;
  finally
    LNames.Free;
    LRegistry.Free;
  end;
end;

function TryFindDprojForDpr(const AProjectPath: string;
  out ADprojPath: string): Boolean;
var
  LCandidate: string;
begin
  ADprojPath := '';
  Result := False;
  if Trim(AProjectPath) = '' then
    Exit;
  if not SameText(ExtractFileExt(AProjectPath), '.dpr') then
    Exit;
  LCandidate := ChangeFileExt(AProjectPath, '.dproj');
  if TFile.Exists(LCandidate) then
  begin
    ADprojPath := LCandidate;
    Result := True;
  end;
end;

function DprojForDprMessage(const ADprPath, ADprojPath: string): string;
begin
  Result := 'Using ' + ExtractFileName(ADprojPath) + ' found next to ' +
    ExtractFileName(ADprPath) + '.';
end;

function NormalizeBdsVersion(const AVersion: string): string;
begin
  Result := Trim(AVersion);
  if (Result <> '') and (Pos('.', Result) = 0) then
  begin
    Result := Result + '.0';
  end;
end;

/// <summary>
/// Turns '/' into '\', collapses doubled separators (keeping a UNC prefix),
/// and removes a trailing separator unless the path is a drive root.
/// </summary>
function NormalizePathText(const APath: string): string;
var
  LBody: string;
  LPrefix: string;
  LPrev: string;
begin
  Result := StringReplace(APath, '/', '\', [rfReplaceAll]);
  // A leading \\ is a UNC prefix and must survive collapsing.
  if Result.StartsWith('\\') then
  begin
    LPrefix := '\\';
    LBody := Copy(Result, 3, MaxInt);
  end
  else
  begin
    LPrefix := '';
    LBody := Result;
  end;
  repeat
    LPrev := LBody;
    LBody := StringReplace(LBody, '\\', '\', [rfReplaceAll]);
  until LBody = LPrev;
  Result := LPrefix + LBody;
  // Remove trailing backslash, but keep a drive root such as C:\
  if (Length(Result) > 1) and (Result[Length(Result)] = '\') and not Result.EndsWith(':\') then
  begin
    Result := Copy(Result, 1, Length(Result) - 1);
  end;
end;

function DetectBdsProductVersion: string;
var
  LBdsPath: string;
begin
  Result := '';
  LBdsPath := Trim(GetEnvironmentVariable('BDS'));
  if (LBdsPath <> '') and TDirectory.Exists(LBdsPath) then
  begin
    Result := TPath.GetFileName(ExcludeTrailingPathDelimiter(
      TPath.GetFullPath(LBdsPath)));
    Exit;
  end;
  Result := ReadLatestInstalledBdsVersion;
end;

function TryReadU16At(AStream: TStream; AOffset: Int64; out AValue: Word): Boolean;
var
  LBytes: array[0..1] of Byte;
begin
  Result := False;
  AValue := 0;
  if (AStream = nil) or (AOffset < 0) or (AStream.Size < 2) or
     (AOffset > AStream.Size - 2) then
    Exit;
  try
    AStream.Position := AOffset;
    if AStream.Read(LBytes[0], 2) <> 2 then
      Exit;
  except
    Exit;
  end;
  AValue := Word(LBytes[0]) or (Word(LBytes[1]) shl 8);
  Result := True;
end;

function TryReadU32At(AStream: TStream; AOffset: Int64; out AValue: Cardinal): Boolean;
var
  LBytes: array[0..3] of Byte;
begin
  Result := False;
  AValue := 0;
  if (AStream = nil) or (AOffset < 0) or (AStream.Size < 4) or
     (AOffset > AStream.Size - 4) then
    Exit;
  try
    AStream.Position := AOffset;
    if AStream.Read(LBytes[0], 4) <> 4 then
      Exit;
  except
    Exit;
  end;
  AValue := Cardinal(LBytes[0]) or (Cardinal(LBytes[1]) shl 8) or
    (Cardinal(LBytes[2]) shl 16) or (Cardinal(LBytes[3]) shl 24);
  Result := True;
end;

function TryReadAsciiZ(AStream: TStream; AOffset: Int64; out AText: string): Boolean;
const
  cMaxNameLength = 512;
var
  LByte: Byte;
  LCount: Integer;
begin
  Result := False;
  AText := '';
  if (AStream = nil) or (AOffset < 0) or (AOffset >= AStream.Size) then
    Exit;

  LCount := 0;
  while LCount < cMaxNameLength do
  begin
    if AOffset + LCount >= AStream.Size then
      Exit;
    try
      AStream.Position := AOffset + LCount;
      if AStream.Read(LByte, 1) <> 1 then
        Exit;
    except
      Exit;
    end;
    if LByte = 0 then
    begin
      Result := True;
      Exit;
    end;
    // Import names are ANSI DLL file names. Anything else is not trusted.
    if (LByte < 32) or (LByte > 126) then
      Exit;
    AText := AText + Chr(LByte);
    Inc(LCount);
  end;
end;

type
  TPeSectionSpan = record
    VirtualAddress: Cardinal;
    SizeOfRawData: Cardinal;
    PointerToRawData: Cardinal;
  end;

function RvaToFileOffset(const ASections: TArray<TPeSectionSpan>; ARva: Cardinal;
  out AOffset: Int64): Boolean;
var
  LSection: TPeSectionSpan;
  LStart: Int64;
  LEnd: Int64;
begin
  Result := False;
  AOffset := 0;
  for LSection in ASections do
  begin
    if LSection.SizeOfRawData = 0 then
      Continue;
    LStart := Int64(LSection.VirtualAddress);
    LEnd := LStart + Int64(LSection.SizeOfRawData);
    if (Int64(ARva) >= LStart) and (Int64(ARva) < LEnd) then
    begin
      AOffset := Int64(LSection.PointerToRawData) + (Int64(ARva) - LStart);
      if AOffset < 0 then
        Exit;
      Result := True;
      Exit;
    end;
  end;
end;

function ReadPeImportNamesFromStream(AStream: TStream; out ANames: TArray<string>): Boolean;
const
  cDosMagic = $5A4D;
  cPeSignature = $00004550;
  cPe32Magic = $010B;
  cPe32PlusMagic = $020B;
  cMaxSections = 96;
  cMaxImports = 4096;
var
  LNames: TList<string>;
  LSections: TArray<TPeSectionSpan>;
  LMagic: Word;
  LOptMagic: Word;
  LSectionCount: Word;
  LOptSize: Word;
  LLfanew: Cardinal;
  LPeSig: Cardinal;
  LNumberOfRva: Cardinal;
  LImportRva: Cardinal;
  LImportSize: Cardinal;
  LNameRva: Cardinal;
  LOriginalFirstThunk: Cardinal;
  LFirstThunk: Cardinal;
  LSectionVa: Cardinal;
  LSectionRawSize: Cardinal;
  LSectionRawPtr: Cardinal;
  LCoff: Int64;
  LOpt: Int64;
  LSectionTable: Int64;
  LImportOffset: Int64;
  LNameOffset: Int64;
  LDescriptor: Int64;
  LNumberOffset: Integer;
  LDataOffset: Integer;
  LRemain: Cardinal;
  LGuard: Integer;
  I: Integer;
  LDllName: string;
begin
  Result := False;
  SetLength(ANames, 0);
  if AStream = nil then
    Exit;

  LNames := TList<string>.Create;
  try
    try
      if not TryReadU16At(AStream, 0, LMagic) or (LMagic <> cDosMagic) then
        Exit;
      if not TryReadU32At(AStream, $3C, LLfanew) then
        Exit;
      if (LLfanew < $40) or (Int64(LLfanew) > AStream.Size) then
        Exit;
      if not TryReadU32At(AStream, LLfanew, LPeSig) or (LPeSig <> cPeSignature) then
        Exit;

      LCoff := Int64(LLfanew) + 4;
      if not TryReadU16At(AStream, LCoff + 2, LSectionCount) then
        Exit;
      if not TryReadU16At(AStream, LCoff + 16, LOptSize) then
        Exit;
      if (LSectionCount > cMaxSections) or (LOptSize < 24) then
        Exit;

      LOpt := LCoff + 20;
      if not TryReadU16At(AStream, LOpt, LOptMagic) then
        Exit;
      if LOptMagic = cPe32Magic then
      begin
        LNumberOffset := 92;
        LDataOffset := 96;
      end
      else if LOptMagic = cPe32PlusMagic then
      begin
        LNumberOffset := 108;
        LDataOffset := 112;
      end
      else
        Exit;

      // The import entry is data directory index 1 (8 bytes at LDataOffset + 8).
      if LOptSize < LDataOffset + 16 then
        Exit;
      if not TryReadU32At(AStream, LOpt + LNumberOffset, LNumberOfRva) then
        Exit;
      if LNumberOfRva < 2 then
      begin
        Result := True;
        Exit;
      end;
      if not TryReadU32At(AStream, LOpt + LDataOffset + 8, LImportRva) then
        Exit;
      if not TryReadU32At(AStream, LOpt + LDataOffset + 12, LImportSize) then
        Exit;
      if (LImportRva = 0) or (LImportSize = 0) then
      begin
        Result := True;
        Exit;
      end;
      if LImportSize < 20 then
        Exit;

      LSectionTable := LOpt + LOptSize;
      SetLength(LSections, LSectionCount);
      for I := 0 to LSectionCount - 1 do
      begin
        if not TryReadU32At(AStream, LSectionTable + Int64(I) * 40 + 12, LSectionVa) then
          Exit;
        if not TryReadU32At(AStream, LSectionTable + Int64(I) * 40 + 16, LSectionRawSize) then
          Exit;
        if not TryReadU32At(AStream, LSectionTable + Int64(I) * 40 + 20, LSectionRawPtr) then
          Exit;
        LSections[I].VirtualAddress := LSectionVa;
        LSections[I].SizeOfRawData := LSectionRawSize;
        LSections[I].PointerToRawData := LSectionRawPtr;
      end;

      if not RvaToFileOffset(LSections, LImportRva, LImportOffset) then
        Exit;

      LRemain := LImportSize;
      LGuard := 0;
      LDescriptor := LImportOffset;
      while (LRemain >= 20) and (LGuard < cMaxImports) do
      begin
        if not TryReadU32At(AStream, LDescriptor, LOriginalFirstThunk) then
          Exit;
        if not TryReadU32At(AStream, LDescriptor + 12, LNameRva) then
          Exit;
        if not TryReadU32At(AStream, LDescriptor + 16, LFirstThunk) then
          Exit;
        if (LOriginalFirstThunk = 0) and (LNameRva = 0) and (LFirstThunk = 0) then
          Break;

        if LNameRva <> 0 then
        begin
          if not RvaToFileOffset(LSections, LNameRva, LNameOffset) then
            Exit;
          if not TryReadAsciiZ(AStream, LNameOffset, LDllName) then
            Exit;
          if (LDllName <> '') and not LNames.Contains(LDllName) then
            LNames.Add(LDllName);
        end;

        LDescriptor := LDescriptor + 20;
        Dec(LRemain, 20);
        Inc(LGuard);
      end;

      ANames := LNames.ToArray;
      Result := True;
    except
      Result := False;
      SetLength(ANames, 0);
    end;
  finally
    LNames.Free;
  end;
end;

function TryReadPeImportNames(const AFilePath: string; out ANames: TArray<string>): Boolean;
var
  LStream: TFileStream;
begin
  Result := False;
  SetLength(ANames, 0);
  if Trim(AFilePath) = '' then
    Exit;
  try
    if not TFile.Exists(AFilePath) then
      Exit;
    LStream := TFileStream.Create(AFilePath, fmOpenRead or fmShareDenyNone);
    try
      Result := ReadPeImportNamesFromStream(LStream, ANames);
      if not Result then
        SetLength(ANames, 0);
    finally
      LStream.Free;
    end;
  except
    Result := False;
    SetLength(ANames, 0);
  end;
end;

function IsDecimalSuffix(const AValue: string): Boolean;
var
  LChar: Char;
begin
  Result := AValue <> '';
  for LChar in AValue do
    if not CharInSet(LChar, ['0'..'9']) then
      Exit(False);
end;

function ImportDllBaseName(const AImport: string): string;
var
  LNormalized: string;
  LSep: Integer;
begin
  LNormalized := StringReplace(AImport, '/', '\', [rfReplaceAll]);
  LSep := LastDelimiter('\', LNormalized);
  Result := Copy(LNormalized, LSep + 1, MaxInt);
end;

function RuntimePackageImported(const APackageName, ADllSuffix: string;
  const AImports: TArray<string>): Boolean;
var
  LImport: string;
  LFileName: string;
  LPackage: string;
  LRest: string;
  LSuffix: string;
begin
  Result := False;
  LPackage := LowerCase(Trim(APackageName));
  if LPackage = '' then
    Exit;

  // An unresolved $(...) suffix is not a file-name suffix.
  LSuffix := Trim(ADllSuffix);
  if Pos('$', LSuffix) > 0 then
    LSuffix := '';
  LSuffix := LowerCase(LSuffix);

  for LImport in AImports do
  begin
    LFileName := LowerCase(ImportDllBaseName(LImport));
    if not LFileName.EndsWith('.bpl') then
      Continue;
    if not LFileName.StartsWith(LPackage) then
      Continue;
    // Delphi lists "rtl" and imports rtl370.bpl (or rtl.bpl). The digits are
    // the compiler package version. Delphi 12 uses 290 while its BDS version
    // is 23.0, so any numeric suffix is accepted, plus a resolved DllSuffix.
    LRest := Copy(LFileName, Length(LPackage) + 1,
      Length(LFileName) - Length(LPackage) - Length('.bpl'));
    if LRest = '' then
      Exit(True);
    if (LSuffix <> '') and (LRest = LSuffix) then
      Exit(True);
    if IsDecimalSuffix(LRest) then
      Exit(True);
  end;
end;

{ TProjectScanner }

procedure TProjectScanner.AddExistingPath(const APath: string; const AValues: TList<string>);
var
  LResolvedPath: string;
begin
  if not Assigned(AValues) then
    Exit;

  LResolvedPath := Trim(APath);
  if (LResolvedPath = '') or not TDirectory.Exists(LResolvedPath) then
    Exit;

  if not AValues.Contains(LResolvedPath) then
    AValues.Add(LResolvedPath);
end;

procedure TProjectScanner.AddDelimitedValues(const AValue: string; const AValues: TList<string>;
  const AProjectDir, AProjectName: string; ANormalizeAsPath: Boolean);
var
  LItem: string;
  LResolvedItem: string;
  LItems: TArray<string>;
  LValue: string;
begin
  if not Assigned(AValues) then
    Exit;

  if Trim(AValue) = '' then
    Exit;

  LValue := AValue;
  if ANormalizeAsPath then
  begin
    // MSBuild expands variables on the whole value before it splits on ';',
    // so a variable that holds C:\A;C:\B yields two entries.
    LValue := ExpandMsBuildVariables(LValue, AProjectName, False);
  end;

  LItems := LValue.Split([';']);
  for LItem in LItems do
  begin
    LResolvedItem := Trim(LItem);
    if LResolvedItem = '' then
      Continue;

    // In a list of names, an entry that starts with $ refers to another
    // property and is not a name.
    if not ANormalizeAsPath and (LResolvedItem[1] = '$') then
    begin
      Continue;
    end;

    if ANormalizeAsPath then
    begin
      LResolvedItem := NormalizePathText(LResolvedItem);
      // A path that still holds a $(Name) after expansion cannot exist on disk.
      // ExpandVariableTokens has already reported the variable.
      if Pos('$(', LResolvedItem) > 0 then
      begin
        Continue;
      end;

      if (LResolvedItem <> '') and TPath.IsRelativePath(LResolvedItem) then
        LResolvedItem := TPath.Combine(AProjectDir, LResolvedItem);

      try
        LResolvedItem := TPath.GetFullPath(LResolvedItem);
      except
        FWarnings.Add('Could not resolve search path: ' + LResolvedItem);
      end;
    end;

    if not AValues.Contains(LResolvedItem) then
      AValues.Add(LResolvedItem);
  end;
end;

procedure TProjectScanner.AddProjectUnitReference(const AReference: TProjectUnitReference;
  const AReferences: TProjectUnitReferenceList);
var
  LExistingReference: TProjectUnitReference;
begin
  if not Assigned(AReferences) or (Trim(AReference.UnitName) = '') then
    Exit;

  for LExistingReference in AReferences do
  begin
    if SameText(LExistingReference.UnitName, AReference.UnitName) and
       SameText(LExistingReference.FilePath, AReference.FilePath) then
      Exit;
  end;

  AReferences.Add(AReference);
end;

procedure TProjectScanner.CopyUniqueValues(const ASource, ATarget: TList<string>);
var
  LValue: string;
begin
  if not Assigned(ASource) or not Assigned(ATarget) then
    Exit;

  for LValue in ASource do
  begin
    if not ATarget.Contains(LValue) then
      ATarget.Add(LValue);
  end;
end;

constructor TProjectScanner.Create;
begin
  inherited Create;
  FWarnings := TList<string>.Create;
  FBdsProductVersion := '';
  FReportedUnresolved := TDictionary<string, Boolean>.Create(TIStringComparer.Ordinal);
end;

destructor TProjectScanner.Destroy;
begin
  FIdeOverrides.Free;
  FReportedUnresolved.Free;
  FWarnings.Free;
  inherited;
end;

procedure TProjectScanner.LoadProjectFile(const AProjectPath: string);
var
  LBytes: TBytes;
  LEncoding: TEncoding;
  LPreambleSize: Integer;
begin
  LBytes := TFile.ReadAllBytes(AProjectPath);

  // Detect BOM. Fall back to UTF-8 because .dproj files are XML and modern
  // Delphi versions save them as UTF-8 (with or without BOM). Legacy ANSI
  // project files that contain only ASCII will decode identically under UTF-8.
  LEncoding := nil;
  LPreambleSize := TEncoding.GetBufferEncoding(LBytes, LEncoding, TEncoding.UTF8);

  FXmlText := LEncoding.GetString(LBytes, LPreambleSize, Length(LBytes) - LPreambleSize);
end;

function TProjectScanner.DetectConfigKey(const AConfigName: string): string;
var
  LPattern: string;
  LMatches: TMatchCollection;
  LMatch: TMatch;
  LInclude, LKey: string;
begin
  // Default mapping: Debug = Cfg_1, Release = Cfg_2
  Result := '';
  if SameText(AConfigName, 'Debug') then
    Result := 'Cfg_1'
  else if SameText(AConfigName, 'Release') then
    Result := 'Cfg_2';

  // Try to find the actual mapping from BuildConfiguration items
  // Pattern: <BuildConfiguration Include="Debug"><Key>Cfg_1</Key>
  LPattern := '<BuildConfiguration\s+Include="([^"]*)"[^>]*>.*?<Key>([^<]*)</Key>.*?</BuildConfiguration>';
  LMatches := TRegEx.Matches(FXmlText, LPattern, [roIgnoreCase, roSingleLine]);

  for LMatch in LMatches do
  begin
    if LMatch.Groups.Count >= 3 then
    begin
      LInclude := LMatch.Groups[1].Value;
      LKey := LMatch.Groups[2].Value;
      if SameText(LInclude, AConfigName) then
      begin
        Result := LKey;
        Exit;
      end;
    end;
  end;

  // If config name not found in BuildConfiguration, check if it's a custom config
  if Result = '' then
  begin
    FWarnings.Add('Configuration "' + AConfigName +
      '" not found in BuildConfiguration items. Using heuristic mapping.');
    // Fall back to searching for properties with the config name in conditions
    Result := AConfigName;
  end;
end;

function TProjectScanner.DetectToolchainInfo: TDelphiToolchainInfo;
var
  LBdsPath: string;
  LVersion: string;
begin
  Result := Default(TDelphiToolchainInfo);

  // Same version string $(ProductVersion) expands to.
  LVersion := FBdsProductVersion;
  LBdsPath := Trim(GetEnvironmentVariable('BDS'));
  // A version chosen with SetBdsVersion uses its own install, not BDS.
  if (FBdsVersionOverride = '') and (LBdsPath <> '') and TDirectory.Exists(LBdsPath) then
    Result.RootDir := ExcludeTrailingPathDelimiter(TPath.GetFullPath(LBdsPath))
  else
    Result.RootDir := GetBdsRootDirForVersion(LVersion);
  Result.Version := LVersion;

  if Result.RootDir = '' then
    Exit;

  if Result.Version = '' then
    Result.Version := TPath.GetFileName(Result.RootDir);

  Result.ProductName := 'Embarcadero Delphi';
  Result.BuildVersion := GetFileVersionText(TPath.Combine(Result.RootDir, 'bin\bds.exe'));
end;

function TProjectScanner.ExtractDprojUnitReferences(const AProjectDir,
  AProjectName: string): TProjectUnitReferenceList;
var
  LIncludePath: string;
  LMatch: TMatch;
  LMatches: TMatchCollection;
  LReference: TProjectUnitReference;
begin
  Result := TProjectUnitReferenceList.Create;
  LMatches := TRegEx.Matches(FXmlText,
    '<DCCReference\s+Include="([^"]+\.pas)"\s*/?>', [roIgnoreCase, roSingleLine]);
  for LMatch in LMatches do
  begin
    if LMatch.Groups.Count < 2 then
      Continue;

    LIncludePath := Trim(LMatch.Groups[1].Value);
    LReference := Default(TProjectUnitReference);
    LReference.UnitName := TPath.GetFileNameWithoutExtension(LIncludePath);
    LReference.FilePath := ResolveUnitReferencePath(LIncludePath, AProjectDir, AProjectName);
    LReference.Source := 'DPROJ';
    AddProjectUnitReference(LReference, Result);
  end;
end;

function TProjectScanner.ExtractExplicitUnitReferences(const AProjectPath, AProjectDir,
  AProjectName, AMainSourcePath: string): TProjectUnitReferenceList;
var
  LReference: TProjectUnitReference;
  LReferences: TProjectUnitReferenceList;
begin
  Result := TProjectUnitReferenceList.Create;

  if SameText(TPath.GetExtension(AProjectPath), '.dproj') then
  begin
    LReferences := ExtractDprojUnitReferences(AProjectDir, AProjectName);
    try
      for LReference in LReferences do
        AddProjectUnitReference(LReference, Result);
    finally
      LReferences.Free;
    end;
  end;

  LReferences := ExtractMainSourceUnitReferences(AMainSourcePath, AProjectDir, AProjectName);
  try
    for LReference in LReferences do
      AddProjectUnitReference(LReference, Result);
  finally
    LReferences.Free;
  end;
end;

function TProjectScanner.ExtractMainSourcePath(const AProjectPath, AProjectDir,
  AProjectName: string): string;
var
  LCandidatePath: string;
  LExtension: string;
begin
  Result := '';
  LExtension := LowerCase(TPath.GetExtension(AProjectPath));
  if (LExtension = '.dpr') or (LExtension = '.dpk') then
    Exit(TPath.GetFullPath(AProjectPath));

  LCandidatePath := GetElementValue(FXmlText, 'MainSource');
  if LCandidatePath <> '' then
    Result := ResolveUnitReferencePath(LCandidatePath, AProjectDir, AProjectName);

  if (Result <> '') and TFile.Exists(Result) then
    Exit;

  LCandidatePath := TPath.Combine(AProjectDir, AProjectName + '.dpr');
  if TFile.Exists(LCandidatePath) then
    Exit(TPath.GetFullPath(LCandidatePath));

  LCandidatePath := TPath.Combine(AProjectDir, AProjectName + '.dpk');
  if TFile.Exists(LCandidatePath) then
    Exit(TPath.GetFullPath(LCandidatePath));

  Result := '';
end;

function TProjectScanner.ExtractMainSourceUnitReferences(const AMainSourcePath,
  AProjectDir, AProjectName: string): TProjectUnitReferenceList;
var
  LContent: string;
  LMatch: TMatch;
  LMatches: TMatchCollection;
  LReference: TProjectUnitReference;
begin
  Result := TProjectUnitReferenceList.Create;
  if (Trim(AMainSourcePath) = '') or not TFile.Exists(AMainSourcePath) then
    Exit;

  LContent := TFile.ReadAllText(AMainSourcePath);
  LMatches := TRegEx.Matches(LContent,
    '([\p{L}\p{Nd}_.]+)\s+in\s+''([^'']+\.(?:pas|dcu|dcp|bpl))''',
    [roIgnoreCase, roSingleLine]);

  for LMatch in LMatches do
  begin
    if LMatch.Groups.Count < 3 then
      Continue;

    LReference := Default(TProjectUnitReference);
    LReference.UnitName := Trim(LMatch.Groups[1].Value);
    LReference.FilePath := ResolveUnitReferencePath(LMatch.Groups[2].Value,
      AProjectDir, AProjectName);
    LReference.Source := 'MainSource';
    AddProjectUnitReference(LReference, Result);
  end;
end;

function TProjectScanner.BuildGlobalSearchPaths(const AToolchain: TDelphiToolchainInfo;
  AUsesDebugDCUs: Boolean): TList<string>;
var
  LAlternateConfigDir: string;
  LBaseLibDir: string;
  LIdeSearchPath: string;
  LPathEntry: string;
  LPreferredConfigDir: string;
  LResolvedPath: string;
begin
  Result := TList<string>.Create;
  if Trim(AToolchain.RootDir) = '' then
    Exit;

  // Delphi installation lib directories
  LBaseLibDir := TPath.Combine(AToolchain.RootDir, 'lib\' + PlatformToken);
  if AUsesDebugDCUs then
  begin
    LPreferredConfigDir := TPath.Combine(LBaseLibDir, 'debug');
    LAlternateConfigDir := TPath.Combine(LBaseLibDir, 'release');
  end
  else
  begin
    LPreferredConfigDir := TPath.Combine(LBaseLibDir, 'release');
    LAlternateConfigDir := TPath.Combine(LBaseLibDir, 'debug');
  end;

  AddExistingPath(LPreferredConfigDir, Result);
  AddExistingPath(LBaseLibDir, Result);
  AddExistingPath(LAlternateConfigDir, Result);
  AddExistingPath(TPath.Combine(AToolchain.RootDir, 'source'), Result);

  // IDE Library Search Path from registry (third-party components)
  LIdeSearchPath := ReadIdeLibrarySearchPath(AToolchain.Version, PlatformToken);
  if LIdeSearchPath <> '' then
  begin
    // Expanded before the split, as in AddDelimitedValues: a variable can
    // hold several paths.
    // In the IDE $(DELPHI) is the same folder as $(BDS). It is not a general
    // variable here, because a Delphi 7 project uses it for its own root.
    LIdeSearchPath := StringReplace(LIdeSearchPath, '$(DELPHI)', '$(BDS)',
      [rfIgnoreCase, rfReplaceAll]);
    LIdeSearchPath := ExpandMsBuildVariables(LIdeSearchPath, '', False);
    for LPathEntry in LIdeSearchPath.Split([';']) do
    begin
      LResolvedPath := NormalizePathText(Trim(LPathEntry));
      // An entry that still holds a $(Name) cannot exist on disk.
      // ExpandVariableTokens has already reported the variable.
      if (LResolvedPath = '') or (Pos('$(', LResolvedPath) > 0) then
        Continue;
      if TPath.HasValidPathChars(LResolvedPath, False) then
        LResolvedPath := TPath.GetFullPath(LResolvedPath);
      AddExistingPath(LResolvedPath, Result);
    end;
  end;
end;

function TProjectScanner.ReadIdeLibrarySearchPath(
  const ABdsVersion, APlatform: string): string;
var
  LRegistry: TRegistry;
  LKeyPath: string;
  procedure TryRead(ARootKey: HKEY; const AAccess: REGSAM);
  begin
    if Result <> '' then
      Exit;

    LRegistry.RootKey := ARootKey;
    LRegistry.Access := KEY_READ or AAccess;
    if not LRegistry.OpenKeyReadOnly(LKeyPath) then
      Exit;
    try
      Result := Trim(LRegistry.ReadString('Search Path'));
    finally
      LRegistry.CloseKey;
    end;
  end;
begin
  if FIdeLibrarySearchPath <> '' then
    Exit(FIdeLibrarySearchPath);

  Result := '';
  if (ABdsVersion = '') or (APlatform = '') then
    Exit;

  LKeyPath := '\SOFTWARE\Embarcadero\BDS\' + ABdsVersion + '\Library\' + APlatform;
  LRegistry := TRegistry.Create;
  try
    // IDE settings are typically stored in HKCU
    TryRead(HKEY_CURRENT_USER, KEY_WOW64_32KEY);
    TryRead(HKEY_CURRENT_USER, KEY_WOW64_64KEY);
    // Fallback to HKLM
    TryRead(HKEY_LOCAL_MACHINE, KEY_WOW64_32KEY);
    TryRead(HKEY_LOCAL_MACHINE, KEY_WOW64_64KEY);
  finally
    LRegistry.Free;
  end;
end;

function TProjectScanner.DetectTargetedPlatforms: TArray<string>;
var
  LValue: string;
  LBitmask: Integer;
  LPlatforms: TList<string>;
  LMatch: TMatch;
  LMatches: TMatchCollection;
  LPlatformName: string;
begin
  LPlatforms := TList<string>.Create;
  try
    // Primary source: TargetedPlatforms numeric bitmask
    // Delphi IDE writes this element for Win/Mac/desktop targets.
    LValue := GetElementValue(FXmlText, 'TargetedPlatforms');
    if LValue <> '' then
    begin
      LBitmask := StrToIntDef(LValue, 1);
      if (LBitmask and 1) <> 0 then LPlatforms.Add('Win32');
      if (LBitmask and 2) <> 0 then LPlatforms.Add('Win64');
      if (LBitmask and 4) <> 0 then LPlatforms.Add('OSX32');
      if (LBitmask and 8) <> 0 then LPlatforms.Add('iOSSimulator');
      if (LBitmask and 16) <> 0 then LPlatforms.Add('iOSDevice32');
      // Bit 32 is 32-bit Android. Delphi names that platform Android, and
      // the output folder is Android, not Android32.
      if (LBitmask and 32) <> 0 then LPlatforms.Add('Android');
      if (LBitmask and 64) <> 0 then LPlatforms.Add('Linux64');
      if (LBitmask and 128) <> 0 then LPlatforms.Add('iOSDevice64');
      if (LBitmask and 256) <> 0 then LPlatforms.Add('Android64');
      if (LBitmask and 512) <> 0 then LPlatforms.Add('OSX64');
      if (LBitmask and 1024) <> 0 then LPlatforms.Add('OSXARM64');
    end;

    // Supplemental source: named <Platform value="X">True</Platform> entries
    // in the <BorlandProject><Platforms> section.  Mobile / LLVM-backend targets
    // (iOSDevice64, Android64, LinuxArm64, …) are often absent from the
    // TargetedPlatforms bitmask but listed here instead.  Add any platform
    // that is enabled (True) and not already present from the bitmask above.
    LMatches := TRegEx.Matches(FXmlText,
      '<Platform\s+value="([^"]+)"[^>]*>\s*(True|False)\s*</Platform>',
      [roIgnoreCase]);
    for LMatch in LMatches do
    begin
      if (LMatch.Groups.Count >= 3) and
         SameText(LMatch.Groups[2].Value, 'True') then
      begin
        LPlatformName := LMatch.Groups[1].Value;
        if (LPlatformName <> '') and not LPlatforms.Contains(LPlatformName) then
          LPlatforms.Add(LPlatformName);
      end;
    end;

    if LPlatforms.Count = 0 then
      LPlatforms.Add('Win32'); // Default fallback

    Result := LPlatforms.ToArray;
  finally
    LPlatforms.Free;
  end;
end;

function TProjectScanner.GetPropertyGroupContents(const ACondition: string): TArray<string>;
var
  LPattern: string;
  LMatch: TMatch;
  LConditionMatch: TMatch;
  LMatches: TMatchCollection;
  LResult: TList<string>;
begin
  LResult := TList<string>.Create;
  try
    LPattern := '<PropertyGroup(?:\s[^>]*)?>.*?</PropertyGroup>';
    LMatches := TRegEx.Matches(FXmlText, LPattern, [roIgnoreCase, roSingleLine]);

    for LMatch in LMatches do
    begin
      if ACondition = '' then
      begin
        // Return first unconditional PropertyGroup
        LConditionMatch := TRegEx.Match(LMatch.Value, 'Condition\s*=\s*"', [roIgnoreCase]);
        if not LConditionMatch.Success then
        begin
          LResult.Add(LMatch.Value);
          Break;
        end;
        Continue;
      end;

      LConditionMatch := TRegEx.Match(LMatch.Value,
        'Condition\s*=\s*"([^"]*)"', [roIgnoreCase]);
      if LConditionMatch.Success then
      begin
        if Pos(UpperCase(ACondition), UpperCase(LConditionMatch.Groups[1].Value)) > 0 then
          LResult.Add(LMatch.Value);
      end;
    end;

    Result := LResult.ToArray;
  finally
    LResult.Free;
  end;
end;

function TProjectScanner.GetPropertyGroupContent(const ACondition: string): string;
var
  LPattern: string;
  LMatch: TMatch;
  LConditionMatch: TMatch;
  LMatches: TMatchCollection;
begin
  Result := '';
  LPattern := '<PropertyGroup(?:\s[^>]*)?>.*?</PropertyGroup>';
  LMatches := TRegEx.Matches(FXmlText, LPattern, [roIgnoreCase, roSingleLine]);

  for LMatch in LMatches do
  begin
    if ACondition = '' then
    begin
      Result := LMatch.Value;
      Exit;
    end;

    LConditionMatch := TRegEx.Match(LMatch.Value,
      'Condition\s*=\s*"([^"]*)"', [roIgnoreCase]);
    if LConditionMatch.Success then
    begin
      if Pos(UpperCase(ACondition), UpperCase(LConditionMatch.Groups[1].Value)) > 0 then
      begin
        Result := LMatch.Value;
        Exit;
      end;
    end;
  end;
end;

function TProjectScanner.GetUnconditionalPropertyGroupContent: string;
var
  LPattern: string;
  LMatch: TMatch;
  LMatches: TMatchCollection;
begin
  Result := '';
  LPattern := '<PropertyGroup(?:\s[^>]*)?>.*?</PropertyGroup>';
  LMatches := TRegEx.Matches(FXmlText, LPattern, [roIgnoreCase, roSingleLine]);

  for LMatch in LMatches do
  begin
    // Skip groups that have a Condition attribute
    if TRegEx.IsMatch(LMatch.Value, 'Condition\s*=\s*"', [roIgnoreCase]) then
      Continue;
    // Skip the Project Extensions group
    if Pos('<ProjectExtensions', LMatch.Value) > 0 then
      Continue;
    Result := LMatch.Value;
    Exit;
  end;
end;

function TProjectScanner.GetElementValue(const AXmlBlock, AName: string): string;
begin
  TryGetElementValue(AXmlBlock, AName, Result);
end;

function TProjectScanner.TryGetElementValue(const AXmlBlock, AName: string;
  out AValue: string): Boolean;
var
  LMatch: TMatch;
  LName: string;
begin
  AValue := '';
  Result := False;
  if AXmlBlock = '' then
  begin
    Exit;
  end;

  // Match <Name>value</Name> with an optional namespace prefix and attributes.
  LName := TRegEx.Escape(AName);
  LMatch := TRegEx.Match(AXmlBlock, '<(?:\w+:)?' + LName + '(?:\s[^>]*)?>([^<]*)</(?:\w+:)?' + LName + '>',
    [roIgnoreCase]);
  if LMatch.Success then
  begin
    AValue := Trim(LMatch.Groups[1].Value);
    Exit(True);
  end;

  // <Name/> is an explicit empty value.
  Result := TRegEx.IsMatch(AXmlBlock, '<(?:\w+:)?' + LName + '(?:\s[^>]*)?/>', [roIgnoreCase]);
end;

function TProjectScanner.GetBdsRootDirForVersion(const AVersion: string): string;
var
  LRegistry: TRegistry;
  procedure TryOpen(const AAccess: REGSAM);
  begin
    if Result <> '' then
      Exit;

    LRegistry.Access := KEY_READ or AAccess;
    if not LRegistry.OpenKeyReadOnly('\SOFTWARE\Embarcadero\BDS\' + AVersion) then
      Exit;
    try
      Result := Trim(LRegistry.ReadString('RootDir'));
    finally
      LRegistry.CloseKey;
    end;
  end;
begin
  Result := '';
  if Trim(AVersion) = '' then
    Exit;

  LRegistry := TRegistry.Create;
  try
    LRegistry.RootKey := HKEY_LOCAL_MACHINE;
    TryOpen(KEY_WOW64_32KEY);
    TryOpen(KEY_WOW64_64KEY);
    if (Result <> '') and TDirectory.Exists(Result) then
      Result := ExcludeTrailingPathDelimiter(TPath.GetFullPath(Result))
    else
      Result := '';
  finally
    LRegistry.Free;
  end;
end;

function TProjectScanner.GetFileVersionText(const AFilePath: string): string;
var
  LDummyHandle: DWORD;
  LFixedInfo: PVSFixedFileInfo;
  LInfoSize: DWORD;
  LValueLength: UINT;
  LVersionBuffer: TBytes;
begin
  Result := '';
  if not TFile.Exists(AFilePath) then
    Exit;

  LDummyHandle := 0;
  LInfoSize := GetFileVersionInfoSize(PChar(AFilePath), LDummyHandle);
  if LInfoSize = 0 then
    Exit;

  SetLength(LVersionBuffer, LInfoSize);
  if not GetFileVersionInfo(PChar(AFilePath), 0, LInfoSize, @LVersionBuffer[0]) then
    Exit;

  if not VerQueryValue(@LVersionBuffer[0], '\', Pointer(LFixedInfo), LValueLength) then
    Exit;

  if LValueLength < SizeOf(TVSFixedFileInfo) then
    Exit;

  Result := Format('%d.%d.%d.%d', [
    HiWord(LFixedInfo.dwFileVersionMS),
    LoWord(LFixedInfo.dwFileVersionMS),
    HiWord(LFixedInfo.dwFileVersionLS),
    LoWord(LFixedInfo.dwFileVersionLS)]);
end;

procedure TProjectScanner.TakeValue(const AName, AXmlBlock: string;
  var AValueSoFar: string; var AFound: Boolean);
var
  LValue: string;
begin
  if not TryGetElementValue(AXmlBlock, AName, LValue) then
  begin
    Exit;
  end;

  // An explicit empty element clears the inherited value, as in MSBuild.
  if LValue = '' then
  begin
    AValueSoFar := '';
    AFound := True;
    Exit;
  end;

  var LPrevious := AValueSoFar;
  var LSelfReference := '$(' + AName + ')';
  // Before any group defines AName, MSBuild reads $(AName) from the
  // environment variable of the same name, or empty when there is none.
  if not AFound and (Pos(UpperCase(LSelfReference), UpperCase(LValue)) > 0) then
  begin
    if not TryLookupVariable(AName, LPrevious) then
    begin
      LPrevious := '';
    end;
  end;

  AValueSoFar := StringReplace(LValue, LSelfReference, LPrevious, [rfReplaceAll, rfIgnoreCase]);
  AFound := True;
end;

function TProjectScanner.ConfigParentKey(const AConfigKey: string): string;
var
  LInner: string;
  LKey: string;
  LMatch: TMatch;
  LMatches: TMatchCollection;
  LParent: string;
begin
  Result := '';
  if Trim(AConfigKey) = '' then
    Exit;

  // One BuildConfiguration item per configuration. CfgParent stores the
  // parent Key (Cfg_2), or Base. The name (Release) is the Include.
  LMatches := TRegEx.Matches(FXmlText,
    '<BuildConfiguration\s+Include="[^"]*"[^>]*>(.*?)</BuildConfiguration>',
    [roIgnoreCase, roSingleLine]);
  for LMatch in LMatches do
  begin
    if LMatch.Groups.Count < 2 then
      Continue;
    LInner := LMatch.Groups[1].Value;
    if not TryGetElementValue(LInner, 'Key', LKey) then
      Continue;
    if not SameText(Trim(LKey), AConfigKey) then
      Continue;
    if TryGetElementValue(LInner, 'CfgParent', LParent) then
      Result := Trim(LParent);
    Exit;
  end;
end;

function TProjectScanner.AncestorConfigKeys: TArray<string>;
const
  cMaxDepth = 32;
var
  I: Integer;
  LKey: string;
  LNearestFirst: TList<string>;
  LParent: string;
  LSeen: TDictionary<string, Boolean>;
begin
  // Nearest parent first, then reverse so the ancestor under Base is applied
  // before the immediate parent. The selected key is already in LSeen, so a
  // cycle (Cfg_3 -> Cfg_4 -> Cfg_3) stops instead of applying a key twice.
  LNearestFirst := TList<string>.Create;
  LSeen := TDictionary<string, Boolean>.Create;
  try
    if FConfigKey <> '' then
      LSeen.Add(UpperCase(FConfigKey), True);
    LKey := FConfigKey;
    while (LKey <> '') and (LNearestFirst.Count < cMaxDepth) do
    begin
      LParent := ConfigParentKey(LKey);
      if (LParent = '') or SameText(LParent, 'Base') then
        Break;
      if LSeen.ContainsKey(UpperCase(LParent)) then
        Break;
      LSeen.Add(UpperCase(LParent), True);
      LNearestFirst.Add(LParent);
      LKey := LParent;
    end;

    SetLength(Result, LNearestFirst.Count);
    for I := 0 to LNearestFirst.Count - 1 do
      Result[I] := LNearestFirst[LNearestFirst.Count - 1 - I];
  finally
    LSeen.Free;
    LNearestFirst.Free;
  end;
end;

procedure TProjectScanner.ApplyConfigPropertyGroups(const AConfigKey, AName: string;
  var AValueSoFar: string; var AFound: Boolean);
var
  I: Integer;
  LBlocks: TArray<string>;
  LConfigPlatformPrefix: string;
  LConfigToken: string;
begin
  if AConfigKey = '' then
    Exit;

  LConfigToken := '$(' + AConfigKey + ')';
  // A platform group such as $(Cfg_2_Win32) is the next step, and only for
  // the active platform. Skip it here when the block also names that prefix.
  LConfigPlatformPrefix := '$(' + AConfigKey + '_';
  LBlocks := GetPropertyGroupContents(LConfigToken);
  for I := 0 to High(LBlocks) do
  begin
    if Pos(UpperCase(LConfigPlatformPrefix), UpperCase(LBlocks[I])) > 0 then
      Continue;
    TakeValue(AName, LBlocks[I], AValueSoFar, AFound);
  end;

  if PlatformToken <> '' then
  begin
    // The closing parenthesis keeps Cfg_1_Android from also matching the
    // Cfg_1_Android64 group, and Cfg_1_Win64 from matching Cfg_1_Win64x.
    LBlocks := GetPropertyGroupContents('$(' + AConfigKey + '_' + PlatformToken + ')');
    for I := 0 to High(LBlocks) do
      TakeValue(AName, LBlocks[I], AValueSoFar, AFound);
  end;
end;

function TProjectScanner.GetPropertyValue(const AName, ADefault: string): string;
var
  LAncestor: string;
  LAncestors: TArray<string>;
  LBlock: string;
  LBlocks: TArray<string>;
  LFound: Boolean;
  LValueSoFar: string;
  I: Integer;
begin
  Result := ADefault;
  LFound := False;
  LValueSoFar := '';

  // 0. Unconditional PropertyGroup (no Condition attribute — Delphi 2007 default)
  LBlock := GetUnconditionalPropertyGroupContent;
  if LBlock <> '' then
  begin
    TakeValue(AName, LBlock, LValueSoFar, LFound);
  end;

  // 1. Base PropertyGroup (Condition contains '$(Base)')
  LBlocks := GetPropertyGroupContents('$(Base)');
  for I := 0 to High(LBlocks) do
  begin
    LBlock := LBlocks[I];
    // Skip Base_ groups (Base_Win32 etc.) — they are handled in step 2
    if (Pos('Base_', LBlock) > 0) and (Pos('''$(Base)''!=''''', LBlock) = 0) then
      Continue;
    TakeValue(AName, LBlock, LValueSoFar, LFound);
  end;

  // 2. Platform-specific (Condition contains '$(Base_Android)' etc.)
  // Android32 is read as Base_Android, which is the group Delphi writes.
  if PlatformToken <> '' then
  begin
    LBlocks := GetPropertyGroupContents('$(Base_' + PlatformToken + ')');
    for I := 0 to High(LBlocks) do
    begin
      TakeValue(AName, LBlocks[I], LValueSoFar, LFound);
    end;
  end;

  // 3. Each CfgParent from the one under Base toward the selected
  // configuration, then the selected configuration. A child value replaces
  // the parent. Base and Base_<platform> were applied above, so a key of
  // Base is not applied again. A cycle applies each key once.
  if (FConfigKey <> '') and not SameText(FConfigKey, 'Base') then
  begin
    LAncestors := AncestorConfigKeys;
    for LAncestor in LAncestors do
      ApplyConfigPropertyGroups(LAncestor, AName, LValueSoFar, LFound);
    ApplyConfigPropertyGroups(FConfigKey, AName, LValueSoFar, LFound);
  end;

  // 4. Legacy format (Delphi 2007): $(Configuration)|$(Platform) conditions
  //    e.g. Condition="'$(Configuration)|$(Platform)'=='Release|Win32'"
  if FCurrentConfig <> '' then
  begin
    if PlatformToken <> '' then
    begin
      LBlock := GetPropertyGroupContent(FCurrentConfig + '|' + PlatformToken);
      if LBlock <> '' then
      begin
        TakeValue(AName, LBlock, LValueSoFar, LFound);
      end;
    end;
    // AnyCPU fallback — used by old .dproj files without platform-specific blocks
    LBlock := GetPropertyGroupContent(FCurrentConfig + '|AnyCPU');
    if LBlock <> '' then
    begin
      TakeValue(AName, LBlock, LValueSoFar, LFound);
    end;
  end;

  // An empty value counts as not set, as in MSBuild.
  if LFound and (LValueSoFar <> '') then
  begin
    Result := LValueSoFar;
  end;
end;

function TProjectScanner.LinksWithRuntimePackages: Boolean;
var
  LValue: string;
begin
  // Missing UsePackages means the IDE default, which is false. The same
  // property precedence as DCC_ExeOutput applies (Base, platform, config).
  LValue := Trim(GetPropertyValue('UsePackages', ''));
  Result := SameText(LValue, 'true') or SameText(LValue, '1');
end;

function TProjectScanner.ExtractRuntimePackages(const AOutputFilePath,
  ADllSuffix: string): TList<string>;
var
  LPackages: TList<string>;
  LKept: TList<string>;
  LBlock, LPackageStr: string;
  LBlocks: TArray<string>;
  LPackageArray: TArray<string>;
  LImports: TArray<string>;
  LPlatformPackages: string;
  LPackageName: string;
  I: Integer;
begin
  LPackages := TList<string>.Create;

  // Delphi writes the default package list into every .dproj. Those packages
  // are linked only when UsePackages is true for this config and platform.
  if not LinksWithRuntimePackages then
    Exit(LPackages);

  // DCC_UsePackage in base PropertyGroup
  LBlock := GetPropertyGroupContent('$(Base)');
  LPackageStr := GetElementValue(LBlock, 'DCC_UsePackage');
  if LPackageStr = '' then
    LPackageStr := GetElementValue(FXmlText, 'RuntimePackage');

  // Also check platform-specific UsePackage
  if PlatformToken <> '' then
  begin
    LBlocks := GetPropertyGroupContents('$(Base_' + PlatformToken + ')');
    for I := 0 to High(LBlocks) do
    begin
      LPlatformPackages := GetElementValue(LBlocks[I], 'DCC_UsePackage');
      if LPlatformPackages <> '' then
      begin
        if LPackageStr <> '' then
          LPackageStr := LPackageStr + ';' + LPlatformPackages
        else
          LPackageStr := LPlatformPackages;
      end;
    end;
  end;

  if LPackageStr <> '' then
  begin
    LPackageArray := LPackageStr.Split([';']);
    for I := 0 to High(LPackageArray) do
    begin
      LPackageStr := Trim(LPackageArray[I]);
      // Strip MSBuild variable references like $(DCC_UsePackage)
      if (LPackageStr <> '') and (LPackageStr[1] <> '$') then
      begin
        // Avoid duplicates
        if not LPackages.Contains(LPackageStr) then
          LPackages.Add(LPackageStr);
      end;
    end;
  end;

  // A readable PE keeps only packages whose BPL is actually imported.
  // A missing or malformed file keeps the UsePackages list.
  if (AOutputFilePath = '') or not TFile.Exists(AOutputFilePath) then
    Exit(LPackages);
  if not TryReadPeImportNames(AOutputFilePath, LImports) then
    Exit(LPackages);

  LKept := TList<string>.Create;
  try
    for LPackageName in LPackages do
      if RuntimePackageImported(LPackageName, ADllSuffix, LImports) then
        LKept.Add(LPackageName);
    LPackages.Clear;
    for LPackageName in LKept do
      LPackages.Add(LPackageName);
  finally
    LKept.Free;
  end;
  Result := LPackages;
end;

function TProjectScanner.ExtractSearchPaths(const AProjectDir, AProjectName: string): TList<string>;
var
  LSearchPathValue: string;
begin
  Result := TList<string>.Create;
  AddExistingPath(AProjectDir, Result);
  LSearchPathValue := GetPropertyValue('DCC_UnitSearchPath', '');
  AddDelimitedValues(LSearchPathValue, Result, AProjectDir, AProjectName, True);
end;

function TProjectScanner.ExtractUseDebugDCUs: Boolean;
var
  LValue: string;
begin
  LValue := Trim(GetPropertyValue('DCC_DebugDCUs', ''));
  if LValue = '' then
    Exit(SameText(FCurrentConfig, 'Debug'));

  Result := SameText(LValue, 'true') or SameText(LValue, '1');
end;

function TProjectScanner.ExtractUnitScopeNames: TList<string>;
var
  LNamespaceValue: string;
begin
  Result := TList<string>.Create;
  LNamespaceValue := GetPropertyValue('DCC_Namespace', '');
  AddDelimitedValues(LNamespaceValue, Result, '', '', False);
end;

function TProjectScanner.ExpandMsBuildVariables(const AValue, AProjectName: string;
  AEmptyProductVersion: Boolean): string;
var
  LProductVersion: string;
begin
  Result := AValue;
  // Standard MSBuild variables
  // $(Platform) is the Delphi folder. Android32 expands to Android.
  Result := StringReplace(Result, '$(Platform)', PlatformToken, [rfIgnoreCase, rfReplaceAll]);
  Result := StringReplace(Result, '$(Config)', FCurrentConfig, [rfIgnoreCase, rfReplaceAll]);
  Result := StringReplace(Result, '$(Configuration)', FCurrentConfig, [rfIgnoreCase, rfReplaceAll]);
  Result := StringReplace(Result, '$(MSBuildProjectName)', AProjectName, [rfIgnoreCase, rfReplaceAll]);
  Result := StringReplace(Result, '$(ProjectName)', AProjectName, [rfIgnoreCase, rfReplaceAll]);
  // $(ProductVersion) is the BDS version the IDE substitutes (37.0 on Delphi 13).
  // A command-line build with no rsvars leaves it empty. BDSVER and BDSVersion
  // are the same value. Replace the longer alias before $(BDSVER).
  if AEmptyProductVersion or (FBdsProductVersion <> '') then
  begin
    if AEmptyProductVersion then
    begin
      LProductVersion := '';
    end
    else
    begin
      LProductVersion := FBdsProductVersion;
    end;
    Result := StringReplace(Result, '$(ProductVersion)', LProductVersion, [rfIgnoreCase, rfReplaceAll]);
    Result := StringReplace(Result, '$(BDSVersion)', LProductVersion, [rfIgnoreCase, rfReplaceAll]);
    Result := StringReplace(Result, '$(BDSVER)', LProductVersion, [rfIgnoreCase, rfReplaceAll]);
  end;
  // Resolve user-defined $(VarName) placeholders against environment variables.
  if Pos('$(', Result) > 0 then
  begin
    Result := ExpandVariableTokens(Result, cMaxVariableDepth);
  end;
end;

function TProjectScanner.ExpandMsBuildPath(const APath, AProjectName: string;
  AEmptyProductVersion: Boolean): string;
begin
  Result := NormalizePathText(ExpandMsBuildVariables(APath, AProjectName, AEmptyProductVersion));
end;

function TProjectScanner.NormalizePath(const APath, AProjectName: string): string;
begin
  Result := ExpandMsBuildPath(APath, AProjectName, False);
end;

function ContainsProductVersionToken(const APath: string): Boolean;
var
  LUpper: string;
begin
  LUpper := UpperCase(APath);
  Result := (Pos('$(PRODUCTVERSION)', LUpper) > 0) or
    (Pos('$(BDSVERSION)', LUpper) > 0) or
    (Pos('$(BDSVER)', LUpper) > 0);
end;

function StripMsBuildTokens(const APath: string): string;
var
  LStart: Integer;
  LEnd: Integer;
begin
  Result := APath;
  LStart := Pos('$(', Result);
  while LStart > 0 do
  begin
    LEnd := PosEx(')', Result, LStart + 2);
    if LEnd = 0 then
      Break;
    Result := Copy(Result, 1, LStart - 1) + Copy(Result, LEnd + 1, MaxInt);
    LStart := PosEx('$(', Result, LStart);
  end;
end;

function TProjectScanner.ResolveOutputDirectory(const ARawPath, AProjectDir,
  AProjectName, ALabel: string; const ANotes: TList<string>): string;
var
  LRaw: string;
  LExpanded: string;
  LEmptyProduct: string;
  LStripped: string;
  LCandidateA: string;
  LCandidateB: string;
  LCandidateC: string;
  LFailedA: Boolean;
  LFailedB: Boolean;
  LFailedC: Boolean;
  LChosenFailed: Boolean;
  LHasProductToken: Boolean;
  LReason: string;

  function TryToAbsolute(const APath: string; out AFullPath: string): Boolean;
  var
    LPath: string;
  begin
    Result := True;
    LPath := APath;
    if (LPath <> '') and TPath.IsRelativePath(LPath) then
    begin
      try
        LPath := TPath.Combine(AProjectDir, LPath);
      except
        Result := False;
      end;
    end;
    try
      AFullPath := TPath.GetFullPath(LPath);
    except
      AFullPath := LPath;
      Result := False;
    end;
  end;

  function DirectoryExistsSafe(const APath: string): Boolean;
  begin
    Result := False;
    if Trim(APath) = '' then
      Exit;
    try
      Result := TDirectory.Exists(APath);
    except
      Result := False;
    end;
  end;

  function CleanStripped(const APath: string): string;
  var
    LPrefix: string;
    LBody: string;
    LPrev: string;
  begin
    Result := StringReplace(APath, '/', '\', [rfReplaceAll]);
    if Result.StartsWith('\\') then
    begin
      LPrefix := '\\';
      LBody := Copy(Result, 3, MaxInt);
    end
    else
    begin
      LPrefix := '';
      LBody := Result;
    end;
    repeat
      LPrev := LBody;
      LBody := StringReplace(LBody, '\\', '\', [rfReplaceAll]);
    until LBody = LPrev;
    Result := LPrefix + LBody;
    if (Length(Result) > 1) and (Result[Length(Result)] = '\') and
       not Result.EndsWith(':\') then
      Result := Copy(Result, 1, Length(Result) - 1);
  end;

begin
  Result := '';
  LRaw := Trim(ARawPath);
  if LRaw = '' then
    Exit;

  // A: known properties expanded, unknown tokens left.
  // B: A with every remaining $(...) token removed.
  // C: same as A, but $(ProductVersion) and its aliases are empty.
  // The first directory that exists wins. A, then B, then C. Otherwise A is kept.
  LExpanded := ExpandMsBuildPath(LRaw, AProjectName, False);
  LHasProductToken := ContainsProductVersionToken(LRaw) and (FBdsProductVersion <> '');
  if LHasProductToken then
    LEmptyProduct := ExpandMsBuildPath(LRaw, AProjectName, True)
  else
    LEmptyProduct := '';
  LStripped := CleanStripped(StripMsBuildTokens(LExpanded));

  LFailedA := not TryToAbsolute(LExpanded, LCandidateA);
  if LHasProductToken then
    LFailedC := not TryToAbsolute(LEmptyProduct, LCandidateC)
  else
  begin
    LFailedC := False;
    LCandidateC := '';
  end;
  LFailedB := not TryToAbsolute(LStripped, LCandidateB);

  if DirectoryExistsSafe(LCandidateA) then
  begin
    Result := LCandidateA;
    LChosenFailed := LFailedA;
    LReason := 'expanded properties; the directory exists';
  end
  else if DirectoryExistsSafe(LCandidateB) and not SameText(LCandidateB, LCandidateA) then
  begin
    Result := LCandidateB;
    LChosenFailed := LFailedB;
    LReason := 'unresolved $(...) removed; that directory exists';
  end
  else if LHasProductToken and DirectoryExistsSafe(LCandidateC) and
     not SameText(LCandidateC, LCandidateA) and
     not SameText(LCandidateC, LCandidateB) then
  begin
    Result := LCandidateC;
    LChosenFailed := LFailedC;
    LReason := '$(ProductVersion) left empty; that directory exists';
  end
  else
  begin
    Result := LCandidateA;
    LChosenFailed := LFailedA;
    LReason := 'expanded properties; no candidate directory exists';
  end;

  if LChosenFailed then
    FWarnings.Add('Could not resolve output path: ' + Result);

  // One line, and only when a product-version token or an unresolved token
  // was involved. Ordinary $(Platform) and $(Config) paths stay quiet.
  // The CLI prints the line only with --verbose.
  if Assigned(ANotes) and (ContainsProductVersionToken(LRaw) or
     (Pos('$(', LExpanded) > 0) or not SameText(Result, LCandidateA)) then
    ANotes.Add(ALabel + ' resolved to ' + Result + ' (' + LReason + ').');
end;

function TProjectScanner.ResolveUnitReferencePath(const APath, AProjectDir,
  AProjectName: string): string;
var
  LPath: string;
begin
  Result := '';
  if Trim(APath) = '' then
    Exit;

  LPath := NormalizePath(APath, AProjectName);
  if (LPath <> '') and TPath.IsRelativePath(LPath) then
    LPath := TPath.Combine(AProjectDir, LPath);

  try
    Result := TPath.GetFullPath(LPath);
  except
    Result := LPath;
    FWarnings.Add('Could not resolve explicit unit reference path: ' + LPath);
  end;
end;

function TProjectScanner.DetectOutputKind(const AMainSourcePath: string): TPrimaryOutputKind;
begin
  var LAppType := Trim(GetPropertyValue('AppType', ''));
  if SameText(LAppType, 'Library') then
    Exit(pokLibrary);
  if SameText(LAppType, 'Package') then
    Exit(pokPackage);
  if SameText(LAppType, 'Application') or SameText(LAppType, 'Console') then
    Exit(pokApplication);

  if SameText(TPath.GetExtension(AMainSourcePath), '.dpk') then
    Exit(pokPackage);

  if (AMainSourcePath <> '') and TFile.Exists(AMainSourcePath) then
  begin
    var LText := '';
    try
      LText := TFile.ReadAllText(AMainSourcePath);
    except
      LText := '';
    end;
    // The first program/library/package keyword decides the output when the
    // .dproj does not say AppType. A leading comment or blank line is skipped
    // because ^ matches each line.
    var LMatch := TRegEx.Match(LText, '^\s*(program|library|package)\b',
      [roIgnoreCase, roMultiLine]);
    if LMatch.Success then
    begin
      var LKeyword := LowerCase(LMatch.Groups[1].Value);
      if LKeyword = 'library' then
        Exit(pokLibrary);
      if LKeyword = 'package' then
        Exit(pokPackage);
      Exit(pokApplication);
    end;
  end;

  Result := pokApplication;
end;

function TProjectScanner.TryResolveDllSuffix(const AProjectName: string;
  out ASuffix: string): Boolean;
var
  LRaw: string;
begin
  ASuffix := '';
  LRaw := Trim(GetPropertyValue('DllSuffix', ''));
  if LRaw = '' then
    Exit(True);

  ASuffix := NormalizePath(LRaw, AProjectName);
  if Pos('$', ASuffix) > 0 then
  begin
    FWarnings.Add('Could not resolve DllSuffix "' + LRaw +
      '". The output file name was left unset; the output directory is still scanned.');
    ASuffix := '';
    Exit(False);
  end;
  Result := True;
end;

function TProjectScanner.TryResolveOutputExt(const AProjectName: string;
  out AExt: string): Boolean;
var
  LRaw: string;
  LExpanded: string;
begin
  AExt := '';
  LRaw := Trim(GetPropertyValue('DCC_OutputExt', ''));
  if LRaw = '' then
    Exit(True);

  LExpanded := NormalizePath(LRaw, AProjectName);
  if Pos('$', LExpanded) > 0 then
  begin
    // Only the Windows names use the extension. Another platform keeps its
    // own name, so there is nothing to report.
    if PlatformOutputFamily(Trim(FCurrentPlatform)) <> 'Windows' then
      Exit(True);
    FWarnings.Add('Could not resolve DCC_OutputExt "' + LRaw +
      '". The output file name was left unset; the output directory is still scanned.');
    Exit(False);
  end;
  AExt := NormalizeOutputExtension(LExpanded);
  Result := True;
end;

procedure TProjectScanner.ResolveOutputFile(var AProjectInfo: TProjectInfo);
begin
  AProjectInfo.OutputFilePath := '';
  var LKind := DetectOutputKind(AProjectInfo.MainSourcePath);
  AProjectInfo.OutputKind := LKind;

  // DCC_OutputExt (-TX) changes the extension of the binary and so the name
  // of the MAP (issue #216). Only the Windows names use it. Variables such as
  // $(Platform) are expanded first (issue #223).
  var LExtResolved := TryResolveOutputExt(AProjectInfo.ProjectName, AProjectInfo.OutputExt);

  // Packages are written to the BPL output on every platform. Applications
  // and libraries use the exe output. OutputDir prefers DCC_ExeOutput, so a
  // package whose BPL folder differs must not be scanned from the exe folder
  // (issue #38). The file name itself is platform-specific (issue #99).
  var LDir := '';
  if LKind = pokPackage then
    LDir := AProjectInfo.BplOutputDir;
  if LDir = '' then
    LDir := AProjectInfo.OutputDir;
  AProjectInfo.ArtefactOutputDir := LDir;

  // DllSuffix applies to libraries and packages. An application keeps its
  // own name even when the .dproj still carries a suffix.
  var LSuffix := '';
  var LSuffixResolved := True;
  if LKind <> pokApplication then
    LSuffixResolved := TryResolveDllSuffix(AProjectInfo.ProjectName, LSuffix);
  if not LSuffixResolved or not LExtResolved then
    Exit;
  if AProjectInfo.ProjectName = '' then
    Exit;

  var LFileName := PrimaryOutputFileName(AProjectInfo.Platform,
    AProjectInfo.ProjectName, LSuffix, LKind, AProjectInfo.OutputExt);
  if LFileName = '' then
    Exit;

  if LDir = '' then
    AProjectInfo.OutputFilePath := LFileName
  else
    AProjectInfo.OutputFilePath := TPath.Combine(LDir, LFileName);

  // The Delphi folder is the path above. When that file is not on disk and
  // the same name exists under the caller's platform folder (Android32),
  // use the file that is there.
  if (LDir <> '') and not TFile.Exists(AProjectInfo.OutputFilePath) then
  begin
    var LAltDir := AlternateOutputDirectory(LDir);
    if not SameText(LAltDir, LDir) then
    begin
      var LAltFile := TPath.Combine(LAltDir, LFileName);
      if TFile.Exists(LAltFile) then
      begin
        AProjectInfo.OutputFilePath := LAltFile;
        AProjectInfo.ArtefactOutputDir := LAltDir;
        if SameText(AProjectInfo.OutputDir, LDir) then
          AProjectInfo.OutputDir := LAltDir;
        if SameText(AProjectInfo.BplOutputDir, LDir) then
          AProjectInfo.BplOutputDir := LAltDir;
      end;
    end;
  end;
end;

function TProjectScanner.PlatformToken: string;
begin
  Result := PlatformOutputDirectoryName(FCurrentPlatform);
end;

function TProjectScanner.AlternateOutputDirectory(const ADirectory: string): string;
begin
  Result := ReplacePathSegment(ADirectory, PlatformToken, Trim(FCurrentPlatform));
end;

function TProjectScanner.TryLookupVariable(const AName: string; out AValue: string): Boolean;
var
  LIdeValue: string;
  LIsIdeVariable: Boolean;
begin
  LIsIdeVariable := TryGetIdeVariable(AName, LIdeValue);

  // Process environment first: inside the IDE and under rsvars it already
  // holds the overrides, and an explicitly set variable should win. A version
  // chosen with SetBdsVersion uses its own install, so the folders of the IDE
  // are then not taken from the environment of another version.
  if not LIsIdeVariable or not EnvironmentIsOtherBdsVersion then
  begin
    AValue := GetEnvironmentVariable(AName);
    if AValue <> '' then
    begin
      Exit(True);
    end;
  end;

  if Assigned(FIdeOverrideLookup) then
  begin
    Result := FIdeOverrideLookup(AName, AValue) and (AValue <> '');
  end
  else
  begin
    if FIdeOverrides = nil then
    begin
      FIdeOverrides := ReadIdeEnvironmentOverrides(FBdsProductVersion);
    end;
    Result := FIdeOverrides.TryGetValue(AName, AValue) and (AValue <> '');
  end;

  if not Result and LIsIdeVariable then
  begin
    AValue := LIdeValue;
    Result := True;
  end;
end;

function TProjectScanner.EnvironmentIsOtherBdsVersion: Boolean;
var
  LBdsPath: string;
begin
  LBdsPath := ExcludeTrailingPathDelimiter(Trim(GetEnvironmentVariable('BDS')));
  Result := (FBdsVersionOverride <> '') and (LBdsPath <> '') and
    not SameText(TPath.GetFileName(LBdsPath), FBdsVersionOverride);
end;

function TProjectScanner.TryGetIdeVariable(const AName: string; out AValue: string): Boolean;
var
  LCommonDir: string;
  LRootDir: string;
  LUserDir: string;
begin
  AValue := '';
  if not StartsText('BDS', AName) or (FBdsProductVersion = '') then
    Exit(False);

  LRootDir := DetectToolchainInfo.RootDir;
  if LRootDir <> '' then
  begin
    if SameText(AName, 'BDS') then
      AValue := LRootDir
    else if SameText(AName, 'BDSBIN') then
      AValue := TPath.Combine(LRootDir, 'bin')
    else if SameText(AName, 'BDSLIB') then
      AValue := TPath.Combine(LRootDir, 'lib')
    else if SameText(AName, 'BDSINCLUDE') then
      AValue := TPath.Combine(LRootDir, 'include');
  end;

  // A service account can have no documents folder.
  LCommonDir := TPath.GetSharedDocumentsPath;
  if LCommonDir <> '' then
    LCommonDir := TPath.Combine(LCommonDir, 'Embarcadero\Studio\' + FBdsProductVersion);
  LUserDir := TPath.GetDocumentsPath;
  if LUserDir <> '' then
    LUserDir := TPath.Combine(LUserDir, 'Embarcadero\Studio\' + FBdsProductVersion);

  if SameText(AName, 'BDSCOMMONDIR') then
    AValue := LCommonDir
  else if SameText(AName, 'BDSUSERDIR') then
    AValue := LUserDir
  else if SameText(AName, 'BDSCatalogRepository') and (LUserDir <> '') then
    AValue := TPath.Combine(LUserDir, 'CatalogRepository')
  else if SameText(AName, 'BDSCatalogRepositoryAllUsers') and (LCommonDir <> '') then
    AValue := TPath.Combine(LCommonDir, 'CatalogRepository');

  Result := AValue <> '';
end;

function TProjectScanner.ExpandVariableTokens(const AInput: string; ADepth: Integer): string;
var
  LEnd: Integer;
  LIdx: Integer;
  LName: string;
  LStart: Integer;
  LValue: string;
begin
  Result := AInput;
  LIdx := 1;
  while LIdx < Length(Result) do
  begin
    LStart := PosEx('$(', Result, LIdx);
    if LStart = 0 then
      Break;
    LEnd := PosEx(')', Result, LStart + 2);
    if LEnd = 0 then
      Break;

    LName := Copy(Result, LStart + 2, LEnd - LStart - 2);
    // An empty value is treated like an undefined one. Substituting '' would
    // collapse path segments and produce a wrong path. See issue #27.
    if TryLookupVariable(LName, LValue) then
    begin
      if (Pos('$(', LValue) > 0) and (ADepth > 1) then
      begin
        LValue := ExpandVariableTokens(LValue, ADepth - 1);
      end;
      Result := Copy(Result, 1, LStart - 1) + LValue + Copy(Result, LEnd + 1, MaxInt);
      // Continue after the substituted value, so a value is never rescanned here.
      LIdx := LStart + Length(LValue);
    end
    else
    begin
      if (LName <> '') and not FReportedUnresolved.ContainsKey(LName) then
      begin
        FReportedUnresolved.Add(LName, True);
        FWarnings.Add('Variable $(' + LName + ') is not set in the environment or in the IDE ' +
          'environment variable overrides (HKCU\Software\Embarcadero\BDS\' + FBdsProductVersion +
          '\Environment Variables). Project paths and IDE library path entries that use it cannot be resolved.');
      end;
      LIdx := LEnd + 1;
    end;
  end;
end;

procedure TProjectScanner.SetIdeOverrideLookup(const ALookup: TEnvironmentLookup);
begin
  FIdeOverrideLookup := ALookup;
end;

procedure TProjectScanner.SetIdeLibrarySearchPath(const ASearchPath: string);
begin
  FIdeLibrarySearchPath := Trim(ASearchPath);
end;

function TProjectScanner.ResolveBuildPath(const ARawPath, AProjectDir, AProjectName: string): string;
var
  LPath: string;
begin
  Result := '';
  if Trim(ARawPath) = '' then
    Exit;

  LPath := NormalizePath(ARawPath, AProjectName);
  if (LPath <> '') and TPath.IsRelativePath(LPath) then
    LPath := TPath.Combine(AProjectDir, LPath);

  try
    Result := TPath.GetFullPath(LPath);
  except
    Result := LPath;
    FWarnings.Add('Could not resolve output path: ' + LPath);
  end;
end;

function TProjectScanner.BuildExpectedMapFilePath(const AProjectInfo: TProjectInfo): string;
var
  LAltDir: string;
  LMapFileName: string;
  LCandidate: string;
  LCandidateDirs: TArray<string>;
  LDir: string;
  LBuildDir: string;
  LPlatformDir: string;
begin
  Result := '';
  if AProjectInfo.ProjectName = '' then
    Exit;

  LMapFileName := AProjectInfo.ExpectedMapFileName;

  // Build candidate directories in priority order:
  // 1. Configured output directory (from .dproj, $(Platform) already expanded)
  // 2. Project\<Delphi platform>\<Config>, and the caller's folder name when
  //    that name is different (Android32 next to Android)
  // 3. Project directory (older projects with no output directory)
  // 4. Standard build structure relative to project (../build/Platform/Config)
  // 5. BPL output directory (for packages)
  LCandidateDirs := [];
  if AProjectInfo.OutputDir <> '' then
    LCandidateDirs := LCandidateDirs + [AProjectInfo.OutputDir];
  if (AProjectInfo.ProjectDir <> '') and (FCurrentConfig <> '') and (PlatformToken <> '') then
  begin
    LPlatformDir := TPath.Combine(AProjectInfo.ProjectDir,
      TPath.Combine(PlatformToken, FCurrentConfig));
    LCandidateDirs := LCandidateDirs + [LPlatformDir];
    LAltDir := AlternateOutputDirectory(LPlatformDir);
    if not SameText(LAltDir, LPlatformDir) then
      LCandidateDirs := LCandidateDirs + [LAltDir];
  end;
  if AProjectInfo.ProjectDir <> '' then
    LCandidateDirs := LCandidateDirs + [AProjectInfo.ProjectDir];
  if AProjectInfo.ProjectDir <> '' then
  begin
    LBuildDir := ResolveBuildPath('..\build\$(Platform)\$(Config)',
      AProjectInfo.ProjectDir, AProjectInfo.ProjectName);
    if LBuildDir <> '' then
      LCandidateDirs := LCandidateDirs + [LBuildDir];
  end;
  if (AProjectInfo.BplOutputDir <> '') and
     (AProjectInfo.BplOutputDir <> AProjectInfo.OutputDir) then
    LCandidateDirs := LCandidateDirs + [AProjectInfo.BplOutputDir];

  // Return the first candidate where the MAP file actually exists.
  for LDir in LCandidateDirs do
  begin
    LCandidate := TPath.Combine(LDir, LMapFileName);
    if TFile.Exists(LCandidate) then
      Exit(LCandidate);
  end;

  // The configured directory did not have the map. A build that still used
  // the caller's platform folder (Android32) is accepted when that file exists.
  for LDir in LCandidateDirs do
  begin
    LAltDir := AlternateOutputDirectory(LDir);
    if SameText(LAltDir, LDir) then
      Continue;
    LCandidate := TPath.Combine(LAltDir, LMapFileName);
    if TFile.Exists(LCandidate) then
      Exit(LCandidate);
  end;

  // Nothing on disk yet. The first candidate is where Delphi will write it.
  if Length(LCandidateDirs) > 0 then
    Result := TPath.Combine(LCandidateDirs[0], LMapFileName);
end;

procedure TProjectScanner.SetDelphi7Root(const ARoot: string);
begin
  FDelphi7Root := Trim(ARoot);
end;

procedure TProjectScanner.SetBdsVersion(const AVersion: string);
begin
  FBdsVersionOverride := NormalizeBdsVersion(AVersion);
end;

function TProjectScanner.SelectBdsVersion(out ASource: string): string;
var
  LBdsPath: string;
begin
  if FBdsVersionOverride <> '' then
  begin
    ASource := 'set with --bds-version or bdsVersion';
    Exit(FBdsVersionOverride);
  end;

  LBdsPath := Trim(GetEnvironmentVariable('BDS'));
  if (LBdsPath <> '') and TDirectory.Exists(LBdsPath) then
  begin
    ASource := 'from the BDS environment variable';
  end
  else
  begin
    ASource := 'newest installed Delphi, because BDS is not set';
  end;
  Result := DetectBdsProductVersion;
end;

procedure TProjectScanner.SetExplicitTargetRequest(APlatformExplicit,
  AConfigurationExplicit: Boolean);
begin
  FPlatformExplicit := APlatformExplicit;
  FConfigurationExplicit := AConfigurationExplicit;
end;

function TProjectScanner.ResolveLegacyDirectory(const ARawPath, AProjectDir,
  AProjectName, ADelphiRoot: string; ARequired: Boolean): string;
var
  LPath: string;
begin
  Result := '';
  LPath := Trim(ARawPath);
  if LPath = '' then
  begin
    if ARequired then
      Result := AProjectDir;
    Exit;
  end;

  LPath := ExpandLegacyMacros(LPath, ADelphiRoot);
  if Pos('$(', LPath) > 0 then
  begin
    FWarnings.Add('Could not resolve path "' + ARawPath +
      '" because no Delphi 7 root was found.');
    if ARequired then
      Result := AProjectDir;
    Exit;
  end;

  Result := ResolveBuildPath(LPath, AProjectDir, AProjectName);
  if (Result = '') and ARequired then
    Result := AProjectDir;
end;

procedure TProjectScanner.AddDelphi7LibraryPaths(const AProjectInfo: TProjectInfo;
  const ARoot, ALibrarySearchPath, AProjectName: string);
var
  LExpanded: string;
  LItem: string;
begin
  if ARoot <> '' then
  begin
    AddExistingPath(TPath.Combine(ARoot, 'Lib'), AProjectInfo.GlobalSearchPaths);
    AddExistingPath(TPath.Combine(ARoot, 'Source'), AProjectInfo.GlobalSearchPaths);
    AddExistingPath(TPath.Combine(ARoot, 'Source\Rtl\Sys'), AProjectInfo.GlobalSearchPaths);
    AddExistingPath(TPath.Combine(ARoot, 'Source\Rtl\Common'), AProjectInfo.GlobalSearchPaths);
    AddExistingPath(TPath.Combine(ARoot, 'Source\Vcl'), AProjectInfo.GlobalSearchPaths);
  end;

  if Trim(ALibrarySearchPath) = '' then
    Exit;

  LExpanded := ExpandLegacyMacros(ALibrarySearchPath, ARoot);
  for LItem in LExpanded.Split([';']) do
  begin
    if (Trim(LItem) = '') or (Pos('$(', LItem) > 0) then
      Continue;
    AddExistingPath(ResolveLegacyDirectory(LItem, AProjectInfo.ProjectDir,
      AProjectName, ARoot, False), AProjectInfo.GlobalSearchPaths);
  end;
end;

procedure TProjectScanner.PopulateLegacyProject(var AProjectInfo: TProjectInfo;
  const APlatform, AConfiguration: string);
var
  LCfg: TLegacyOptionSet;
  LDof: TLegacyOptionSet;
  LExt: string;
  LLibrarySearchPath: string;
  LOptions: TLegacyOptionSet;
  LOutputDir: string;
  LPackageDplOutput: string;
  LPackageItem: string;
  LPackageList: string;
  LPackageName: string;
  LRegistryPackageDir: string;
  LRegistryRoot: string;
  LRoot: string;
  LTargetMessage: string;
  LSearchPath: string;
  LSources: TLegacySources;
  LUsesPackages: Boolean;
  LWarning: string;
begin
  FCurrentPlatform := 'Win32';
  FCurrentConfig := 'Default';
  AProjectInfo.IsLegacyProject := True;
  AProjectInfo.Platform := 'Win32';
  AProjectInfo.Configuration := 'Default';
  AProjectInfo.UsesDebugDCUs := False;
  LTargetMessage := LegacyTargetMessage(APlatform, AConfiguration,
    FPlatformExplicit, FConfigurationExplicit);
  if LTargetMessage <> '' then
    FWarnings.Add(LTargetMessage);

  LSources := ResolveLegacySources(AProjectInfo.ProjectPath);
  if LSources.ProjectName <> '' then
    AProjectInfo.ProjectName := LSources.ProjectName;
  AProjectInfo.MainSourcePath := LSources.MainSourcePath;
  AProjectInfo.DllSuffix := LSources.LibSuffix;

  if (LSources.DofPath = '') and (LSources.CfgPath = '') then
    FWarnings.Add('No .dof or .cfg found next to the project. ' +
      'Output paths, search paths, and version info fall back to Delphi 7 defaults ' +
      '(the binary is written in the project directory).');

  try
    LDof := ParseDofOptions(LSources.DofPath);
  except
    on E: Exception do
    begin
      LDof := Default(TLegacyOptionSet);
      FWarnings.Add('Could not read .dof: ' + E.Message);
    end;
  end;

  try
    LCfg := ParseCfgOptions(LSources.CfgPath);
  except
    on E: Exception do
    begin
      LCfg := Default(TLegacyOptionSet);
      FWarnings.Add('Could not read .cfg: ' + E.Message);
    end;
  end;

  LOptions := MergeLegacyOptions(LDof, LCfg);

  if not TryResolveDelphi7Install(FDelphi7Root, LRoot, LLibrarySearchPath,
    LRegistryRoot, LPackageDplOutput, FWarnings) then
    LRoot := '';

  if LRoot <> '' then
  begin
    AProjectInfo.Toolchain.ProductName := 'Borland Delphi';
    AProjectInfo.Toolchain.Version := '7.0';
    AProjectInfo.Toolchain.RootDir := LRoot;
    AProjectInfo.Toolchain.BuildVersion :=
      GetFileVersionText(TPath.Combine(LRoot, 'bin\dcc32.exe'));
  end;

  if LOptions.HasUnitOutputDir and (Trim(LOptions.UnitOutputDir) <> '') then
    AProjectInfo.DcuOutputDir := ResolveLegacyDirectory(LOptions.UnitOutputDir,
      AProjectInfo.ProjectDir, AProjectInfo.ProjectName, LRoot, False);
  if LOptions.HasPackageDcpOutputDir and (Trim(LOptions.PackageDcpOutputDir) <> '') then
    AProjectInfo.DcpOutputDir := ResolveLegacyDirectory(LOptions.PackageDcpOutputDir,
      AProjectInfo.ProjectDir, AProjectInfo.ProjectName, LRoot, False);
  if LOptions.HasPackageDllOutputDir and (Trim(LOptions.PackageDllOutputDir) <> '') then
    AProjectInfo.BplOutputDir := ResolveLegacyDirectory(LOptions.PackageDllOutputDir,
      AProjectInfo.ProjectDir, AProjectInfo.ProjectName, LRoot, False);

  LOutputDir := '';
  if LOptions.HasOutputDir and (Trim(LOptions.OutputDir) <> '') then
    LOutputDir := ResolveLegacyDirectory(LOptions.OutputDir,
      AProjectInfo.ProjectDir, AProjectInfo.ProjectName, LRoot, False);
  AProjectInfo.OutputDir := LOutputDir;

  LExt := ModuleKindOutputExtension(LSources.ModuleKind);
  // A package is written to PackageDLLOutputDir (-LE). OutputDir (-E) is the
  // exe/dll directory and is not a fallback for the BPL.
  if SameText(LExt, '.bpl') then
  begin
    if AProjectInfo.BplOutputDir <> '' then
      AProjectInfo.ArtefactOutputDir := AProjectInfo.BplOutputDir
    else
    begin
      // PackageDLLOutputDir / -LE was blank. Delphi 7 writes the BPL to the
      // IDE's global directory when that registry install was found.
      LRegistryPackageDir := '';
      if LRegistryRoot <> '' then
        LRegistryPackageDir := ResolveLegacyDirectory(LPackageDplOutput,
          LRegistryRoot, AProjectInfo.ProjectName, LRegistryRoot, False);
      AProjectInfo.BplOutputDir := ResolveBlankPackageOutputDir(
        AProjectInfo.ProjectDir, LRegistryPackageDir, LRegistryRoot <> '');
      AProjectInfo.ArtefactOutputDir := AProjectInfo.BplOutputDir;
      if LRegistryPackageDir = '' then
        FWarnings.Add('No package output directory in the .dof or .cfg, and no ' +
          'Delphi 7 Package DPL Output value was found. Using the project directory.');
    end;
  end
  else if LOutputDir <> '' then
    AProjectInfo.ArtefactOutputDir := LOutputDir
  else
  begin
    AProjectInfo.ArtefactOutputDir := AProjectInfo.ProjectDir;
    if not LOptions.HasOutputDir then
      FWarnings.Add('No output directory in the .dof or .cfg. Using the project directory.');
  end;

  if AProjectInfo.OutputDir = '' then
    AProjectInfo.OutputDir := AProjectInfo.ArtefactOutputDir;

  if SameText(LExt, '.dll') then
    AProjectInfo.OutputKind := pokLibrary
  else if SameText(LExt, '.bpl') then
    AProjectInfo.OutputKind := pokPackage
  else
    AProjectInfo.OutputKind := pokApplication;

  if AProjectInfo.ProjectName <> '' then
  begin
    if SameText(LExt, '.exe') then
      AProjectInfo.OutputFilePath := TPath.Combine(AProjectInfo.ArtefactOutputDir,
        AProjectInfo.ProjectName + LExt)
    else
      AProjectInfo.OutputFilePath := TPath.Combine(AProjectInfo.ArtefactOutputDir,
        AProjectInfo.ProjectName + AProjectInfo.DllSuffix + LExt);
    AProjectInfo.MapFilePath := TPath.ChangeExtension(AProjectInfo.OutputFilePath, '.map');
  end;

  if Assigned(AProjectInfo.ExplicitUnitReferences) then
  begin
    AProjectInfo.ExplicitUnitReferences.Free;
    AProjectInfo.ExplicitUnitReferences := nil;
  end;
  AProjectInfo.ExplicitUnitReferences := ExtractMainSourceUnitReferences(
    AProjectInfo.MainSourcePath, AProjectInfo.ProjectDir, AProjectInfo.ProjectName);

  LSearchPath := '';
  if LOptions.HasSearchPath then
    LSearchPath := ExpandLegacyMacros(LOptions.SearchPath, LRoot);
  if (LRoot = '') and (Pos('$(DELPHI)', UpperCase(LSearchPath)) > 0) then
    FWarnings.Add('A search path entry uses $(DELPHI), but no Delphi 7 root was found. ' +
      'That entry was skipped.');

  AddExistingPath(AProjectInfo.ProjectDir, AProjectInfo.ProjectSearchPaths);
  AddDelimitedValues(LSearchPath, AProjectInfo.ProjectSearchPaths,
    AProjectInfo.ProjectDir, AProjectInfo.ProjectName, True);

  AddDelphi7LibraryPaths(AProjectInfo, LRoot, LLibrarySearchPath, AProjectInfo.ProjectName);

  CopyUniqueValues(AProjectInfo.ProjectSearchPaths, AProjectInfo.SearchPaths);
  CopyUniqueValues(AProjectInfo.GlobalSearchPaths, AProjectInfo.SearchPaths);

  LUsesPackages := ResolveRuntimePackages(LDof, LCfg, LPackageList);
  if LUsesPackages then
    for LPackageItem in LPackageList.Split([';']) do
    begin
      LPackageName := Trim(LPackageItem);
      if (LPackageName = '') or (LPackageName[1] = '$') then
        Continue;
      if not AProjectInfo.RuntimePackages.Contains(LPackageName) then
        AProjectInfo.RuntimePackages.Add(LPackageName);
    end;

  AProjectInfo.ConditionalDefines := LOptions.Conditionals;
  AProjectInfo.Version := LegacyVersionText(LOptions);
  if LOptions.HasCompanyName then
    AProjectInfo.CompanyName := Trim(LOptions.CompanyName);

  for LWarning in FWarnings do
    AProjectInfo.Warnings.Add(LWarning);
end;

function TProjectScanner.Scan(const AProjectPath, APlatform, AConfiguration: string): TProjectInfo;
var
  LBplOutputDir: string;
  LDetectedPlatform: string;
  LHasMatchingPlatform: Boolean;
  LDcpOutputDir: string;
  LDcuOutputDir: string;
  LExeOutputDir: string;
  LTargetedPlatforms: TArray<string>;
  LDelphiDefault: string;
  LKeys: string;
  LVersionName: string;
  LVersionStr: string;
  LMajor, LMinor, LRelease, LBuild: string;
  LWarning: string;
  LBdsSource: string;
begin
  FWarnings.Clear;
  FReportedUnresolved.Clear;
  FreeAndNil(FIdeOverrides);
  Result := TProjectInfo.Create;
  try
    FBdsProductVersion := SelectBdsVersion(LBdsSource);
    Result.ProjectPath := AProjectPath;
    // Resolve the project directory from an absolute path so it is never empty.
    // A project path without a directory part (e.g. "MyProj.dproj" passed on a
    // CI agent with a different working directory) would otherwise yield an
    // empty ProjectDir, which cascades into an empty OutputDir and crashes the
    // file scanner with EInOutArgumentException (issue #47).
    // TPath.GetFullPath itself raises on an empty or syntactically invalid path,
    // so guard it: fall back to the raw directory part rather than propagating
    // an exception out of Scan.
    try
      Result.ProjectDir := TPath.GetDirectoryName(TPath.GetFullPath(AProjectPath));
    except
      on EInOutArgumentException do
        Result.ProjectDir := TPath.GetDirectoryName(AProjectPath);
    end;
    Result.ProjectName := TPath.GetFileNameWithoutExtension(AProjectPath);

    if IsLegacyProjectFile(AProjectPath) then
    begin
      PopulateLegacyProject(Result, APlatform, AConfiguration);
      Exit;
    end;

    if APlatform <> '' then
      FCurrentPlatform := APlatform
    else
      FCurrentPlatform := cDefaultPlatform;

    if AConfiguration <> '' then
      FCurrentConfig := AConfiguration
    else
      FCurrentConfig := cDefaultConfig;

    Result.Platform := FCurrentPlatform;
    Result.Configuration := FCurrentConfig;

    // Load the .dproj file with BOM-aware encoding detection
    LoadProjectFile(AProjectPath);
    Result.MainSourcePath := ExtractMainSourcePath(AProjectPath, Result.ProjectDir, Result.ProjectName);

    LTargetedPlatforms := DetectTargetedPlatforms;
    LHasMatchingPlatform := False;
    for LDetectedPlatform in LTargetedPlatforms do
    begin
      // Android32 and Android are the same Delphi target. The folder name
      // is what the .dproj lists.
      if SameText(PlatformOutputDirectoryName(LDetectedPlatform),
         PlatformOutputDirectoryName(Result.Platform)) then
      begin
        LHasMatchingPlatform := True;
        Break;
      end;
    end;

    if not LHasMatchingPlatform then
      FWarnings.Add('Requested platform "' + Result.Platform +
        '" is not listed in TargetedPlatforms.');

    // Detect the Cfg_N key for the requested configuration
    FConfigKey := DetectConfigKey(FCurrentConfig);
    Result.UsesDebugDCUs := ExtractUseDebugDCUs;

    // Extract version — try VerInfo_MajorVer first (newer format), then MajorVer
    LMajor := GetPropertyValue('VerInfo_MajorVer', '');
    if LMajor = '' then
      LMajor := GetPropertyValue('MajorVer', '1');

    LMinor := GetPropertyValue('VerInfo_MinorVer', '');
    if LMinor = '' then
      LMinor := GetPropertyValue('MinorVer', '0');

    LRelease := GetPropertyValue('VerInfo_Release', '');
    if LRelease = '' then
      LRelease := GetPropertyValue('Release', '0');

    LBuild := GetPropertyValue('VerInfo_Build', '');
    if LBuild = '' then
      LBuild := GetPropertyValue('Build', '0');

    Result.Version := LMajor + '.' + LMinor + '.' + LRelease + '.' + LBuild;

    // FileVersion is a VerInfo_Keys entry, and some projects also write it
    // as its own element. A dotted value replaces the four numeric parts.
    // Each component is kept in full, so 16.0.0.7 does not become 1.0.0.7.
    LKeys := GetPropertyValue('VerInfo_Keys', '');
    LVersionStr := PreserveDottedVersion(GetPropertyValue('FileVersion', ''));
    if Pos('.', LVersionStr) = 0 then
      LVersionStr := PreserveDottedVersion(ExtractVerInfoKeyValue(LKeys, 'FileVersion'));
    if Pos('.', LVersionStr) > 0 then
      Result.Version := LVersionStr
    else if StartsText('Android', PlatformToken) then
    begin
      // Android writes versionName (and versionCode) instead of FileVersion.
      // The keys come from Base_Android or Cfg_N_Android, not from a Windows group.
      LVersionName := PreserveDottedVersion(ExtractVerInfoKeyValue(LKeys, 'versionName'));
      if Pos('.', LVersionName) > 0 then
        Result.Version := LVersionName;
    end;

    // CompanyName from Project Options > Version Info. The engine uses it as
    // the SBOM supplier when the configuration sets none (issue #88).
    Result.CompanyName := ExtractVerInfoKeyValue(LKeys, 'CompanyName');

    // Extract output directory. Try the expanded path, then the same path
    // with unknown tokens removed, then a path with $(ProductVersion) empty.
    LExeOutputDir := ResolveOutputDirectory(GetPropertyValue('DCC_ExeOutput', ''),
      Result.ProjectDir, Result.ProjectName, 'DCC_ExeOutput', Result.ProgressNotes);
    LBplOutputDir := ResolveOutputDirectory(GetPropertyValue('DCC_BplOutput', ''),
      Result.ProjectDir, Result.ProjectName, 'DCC_BplOutput', Result.ProgressNotes);
    LDcpOutputDir := ResolveOutputDirectory(GetPropertyValue('DCC_DcpOutput', ''),
      Result.ProjectDir, Result.ProjectName, 'DCC_DcpOutput', Result.ProgressNotes);
    LDcuOutputDir := ResolveOutputDirectory(GetPropertyValue('DCC_DcuOutput', ''),
      Result.ProjectDir, Result.ProjectName, 'DCC_DcuOutput', Result.ProgressNotes);

    Result.BplOutputDir := LBplOutputDir;
    Result.DcpOutputDir := LDcpOutputDir;
    Result.DcuOutputDir := LDcuOutputDir;

    Result.OutputDir := LExeOutputDir;
    // A package is written to the BPL folder, so that folder is the fallback
    // for a package only. An application or a library with a blank output
    // folder is written next to the project, never to the BPL, DCP, or DCU
    // folder.
    if (Result.OutputDir = '') and
       (DetectOutputKind(Result.MainSourcePath) = pokPackage) then
      Result.OutputDir := Result.BplOutputDir;

    if Result.OutputDir = '' then
    begin
      // Delphi's own default is .\$(Platform)\$(Config). Use that directory
      // when it is already on disk. Otherwise an older project writes the
      // binary in the project directory.
      LDelphiDefault := ResolveOutputDirectory('.\$(Platform)\$(Config)',
        Result.ProjectDir, Result.ProjectName, 'DCC_ExeOutput', nil);
      if (LDelphiDefault <> '') and TDirectory.Exists(LDelphiDefault) then
        Result.OutputDir := LDelphiDefault
      else
      begin
        Result.OutputDir := Result.ProjectDir;
        FWarnings.Add('No output directory found in .dproj. Using project directory as default.');
      end;
    end;

    Result.DllSuffix := GetPropertyValue('DllSuffix', '');
    // 3 is Detailed. A child configuration inherits the parent's setting
    // when it does not repeat DCC_MapFile (issue #191, #206).
    Result.MapFileSetting := GetPropertyValue('DCC_MapFile', '');
    ResolveOutputFile(Result);
    Result.MapFilePath := BuildExpectedMapFilePath(Result);

    // Extract explicit project unit references.
    if Assigned(Result.ExplicitUnitReferences) then
      Result.ExplicitUnitReferences.Free;
    Result.ExplicitUnitReferences := ExtractExplicitUnitReferences(
      AProjectPath, Result.ProjectDir, Result.ProjectName, Result.MainSourcePath);

    // Resolve project-local and toolchain-level search roots.
    if Assigned(Result.ProjectSearchPaths) then
      Result.ProjectSearchPaths.Free;
    Result.ProjectSearchPaths := ExtractSearchPaths(Result.ProjectDir, Result.ProjectName);

    // Say which Delphi version the paths and IDE overrides come from. The
    // Info: prefix makes the CLI print it without --verbose.
    if FBdsProductVersion = '' then
    begin
      Result.ProgressNotes.Add('Info: Delphi BDS version: none found (' + LBdsSource +
        '). $(ProductVersion) and IDE environment variable overrides are not available.');
    end
    else
    begin
      Result.ProgressNotes.Add('Info: Delphi BDS version: ' + FBdsProductVersion + ' (' + LBdsSource +
        '). IDE environment variable overrides are read from HKCU\Software\Embarcadero\BDS\' +
        FBdsProductVersion + '\Environment Variables. Use --bds-version to choose another version.');
    end;
    if (FBdsVersionOverride <> '') and (GetBdsRootDirForVersion(FBdsVersionOverride) = '') then
    begin
      FWarnings.Add('Delphi BDS version ' + FBdsVersionOverride + ' was requested but is not installed. ' +
        'Library paths of that version cannot be read.');
    end;
    Result.Toolchain := DetectToolchainInfo;

    if Assigned(Result.GlobalSearchPaths) then
      Result.GlobalSearchPaths.Free;
    Result.GlobalSearchPaths := BuildGlobalSearchPaths(Result.Toolchain,
      Result.UsesDebugDCUs);

    // Build the effective search path list in priority order: project first, toolchain second.
    if Assigned(Result.SearchPaths) then
      Result.SearchPaths.Free;
    Result.SearchPaths := TList<string>.Create;
    CopyUniqueValues(Result.ProjectSearchPaths, Result.SearchPaths);
    CopyUniqueValues(Result.GlobalSearchPaths, Result.SearchPaths);

    if Assigned(Result.UnitScopeNames) then
      Result.UnitScopeNames.Free;
    Result.UnitScopeNames := ExtractUnitScopeNames;

    // Extract runtime packages. UsePackages gates the list. A readable output
    // binary then keeps only packages named in the PE import directory.
    if Assigned(Result.RuntimePackages) then
      Result.RuntimePackages.Free;
    Result.RuntimePackages := ExtractRuntimePackages(Result.OutputFilePath,
      Result.DllSuffix);

    for LWarning in FWarnings do
      Result.Warnings.Add(LWarning);
  except
    on E: Exception do
    begin
      Result.Free;
      raise;
    end;
  end;
end;

function TProjectScanner.Validate(const AProjectPath: string): Boolean;
var
  LExt: string;
  I: Integer;
  LIsValidExt: Boolean;
begin
  Result := False;
  if not TFile.Exists(AProjectPath) then
    Exit;

  LExt := LowerCase(TPath.GetExtension(AProjectPath));
  LIsValidExt := False;
  for I := 0 to High(cValidExtensions) do
  begin
    if LExt = cValidExtensions[I] then
    begin
      LIsValidExt := True;
      Break;
    end;
  end;

  Result := LIsValidExt;
end;

end.
