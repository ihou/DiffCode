; The Windows installer, built with Inno Setup 6 by .github/workflows/windows.yml:
;   ISCC /DAppVersion=0.83.0 /DAppBuild=146 windows\installer\DiffCode.iss
; after, in windows\, `cargo build -p diffcode --release` and `python installer\notices.py target\THIRD-PARTY-NOTICES.txt`.
;
; It installs for the current user (no administrator prompt) into %LOCALAPPDATA%\Programs\DiffCode, with a Start
; menu entry and, if asked, a desktop shortcut; /ALLUSERS on the command line installs for everyone instead.
; A folder opens in a DiffCode window of its own from Explorer's address bar (DiffCode), its context menu and a
; terminal (DiffCode [folder]), a text or code file in one too from its Open with, as installed below.
; Settings live in %APPDATA%\DiffCode and stay when DiffCode is uninstalled, as they do on the Mac.

#ifndef AppVersion
  #define AppVersion "0.0.0"
#endif
#ifndef AppBuild
  #define AppBuild "0"
#endif
#ifndef AppExe
  #define AppExe "..\target\release\DiffCode.exe"
#endif

; The files whose Open with lists DiffCode, by extension: every language it colours (crates/core/src/syntax.rs, whose
; tests compare the two), then other text and code.
#define FileTypes ""
#define FileTypes FileTypes + "kt kts java aidl swift js jsx ts tsx mjs cjs mts cts ets vue svelte py pyi pyw bzl bazel go rs "
#define FileTypes FileTypes + "c h cc cpp cxx hpp hh hxx m mm inl metal glsl vert frag hlsl cs dart gradle groovy rb podspec "
#define FileTypes FileTypes + "gemspec rake php sh bash zsh fish command ps1 psm1 psd1 bat cmd sql css scss less sass lua proto "
#define FileTypes FileTypes + "json json5 jsonc webmanifest map arb cmake xml html htm xhtml svg plist storyboard xib iml xsd "
#define FileTypes FileTypes + "xsl xslt pom csproj jsp xaml vcxproj props targets resx manifest yaml yml md markdown mdx "
#define FileTypes FileTypes + "properties ini toml cfg conf env pro gitconfig editorconfig lock "
#define FileTypes FileTypes + "txt text log csv tsv diff patch mdown mkd mkdn rst adoc tex scala clj ex exs erl hs jl r pl pm "
#define FileTypes FileTypes + "tf hcl graphql nix zig asm s gitignore gitattributes gitmodules bashrc bash_profile zshrc "

[Setup]
; Never change the AppId: Windows knows an installed DiffCode, to upgrade or remove it, by this.
AppId={{B34CFEDD-3263-436E-AE18-FAFB2E68772B}
AppName=DiffCode
AppVersion={#AppVersion}
AppVerName=DiffCode {#AppVersion}
AppPublisher=DiffCode
AppCopyright=Copyright (C) DiffCode. GPL-3.0, https://github.com/ihou/DiffCode
AppPublisherURL=https://ihou.github.io/DiffCode/
AppSupportURL=https://github.com/ihou/DiffCode/issues
AppUpdatesURL=https://github.com/ihou/DiffCode/releases
VersionInfoVersion={#AppVersion}.{#AppBuild}
VersionInfoProductName=DiffCode
VersionInfoDescription=DiffCode Setup
DefaultDirName={autopf}\DiffCode
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
PrivilegesRequiredOverridesAllowed=commandline
; 64-bit Windows 10 1809 or later: the integrated terminal needs the pseudo console that version brought.
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0.17763
; The locks DiffCode holds while it runs: every window's (Local\DiffCode.Running), and the main window's, all
; that versions before 0.7.6 held (Local\DiffCode.Instance).
AppMutex=DiffCode.Instance,DiffCode.Running
; PATH changed: Explorer, and the terminals started from now on, see it. Only when this run adds to it: telling every
; window waits on each one slow to answer, half a minute on a busy desktop, which an update would spend for nothing.
ChangesEnvironment=PathAdded
; Explorer looks again at which programs Open with lists.
ChangesAssociations=yes
CloseApplications=yes
RestartApplications=no
; Setup starts DiffCode at the end, and what Setup starts inherits this protection of its own: DiffCode and every terminal in
; it then could not follow links between folders, which Scoop's programs are found by (#220). It guards an elevated Setup that
; writes where others can put links; this one writes into the user's own folders, or into Program Files for everyone. Known
; from Inno Setup 6.7 on.
#if Ver >= EncodeVer(6, 7, 0)
RedirectionGuard=no
#endif
SetupIconFile=..\crates\app\res\DiffCode.ico
UninstallDisplayIcon={app}\DiffCode.exe
UninstallDisplayName=DiffCode
WizardStyle=modern dynamic
WizardImageFile=WizardImage.png
WizardSmallImageFile=WizardSmall.png
ShowLanguageDialog=auto
OutputDir=..\target\dist
OutputBaseFilename=DiffCode-Setup-x64
Compression=lzma2/ultra64
SolidCompression=yes

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"
; Inno Setup 7 ships Simplified Chinese; 6 has it only as a user translation, kept here (from Inno Setup 6.7.1's
; Files/Languages/Unofficial).
#if FileExists(AddBackslash(CompilerPath) + "Languages\ChineseSimplified.isl")
Name: "chinesesimplified"; MessagesFile: "compiler:Languages\ChineseSimplified.isl"
#else
Name: "chinesesimplified"; MessagesFile: "ChineseSimplified.isl"
#endif

[CustomMessages]
english.OpenFolders=Open folders in DiffCode:
chinesesimplified.OpenFolders=在 DiffCode 中打开文件夹：
english.ContextMenu=Add "Open in DiffCode" to the context menu of folders
chinesesimplified.ContextMenu=在文件夹的右键菜单中添加“在 DiffCode 中打开”
english.AddToPath=Add DiffCode to PATH, to type DiffCode in a terminal (terminals opened afterwards)
chinesesimplified.AddToPath=添加到 PATH，可在终端中输入 DiffCode（之后打开的终端生效）
english.OpenInDiffCode=Open in DiffCode
chinesesimplified.OpenInDiffCode=在 DiffCode 中打开

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked
Name: "contextmenu"; Description: "{cm:ContextMenu}"; GroupDescription: "{cm:OpenFolders}"
Name: "addtopath"; Description: "{cm:AddToPath}"; GroupDescription: "{cm:OpenFolders}"

[Files]
Source: "{#AppExe}"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\..\LICENSE"; DestDir: "{app}"; DestName: "LICENSE.txt"; Flags: ignoreversion
Source: "..\target\THIRD-PARTY-NOTICES.txt"; DestDir: "{app}"; Flags: ignoreversion

[Icons]
; Started in its own folder: DiffCode started in another folder opens that folder's repositories instead.
Name: "{autoprograms}\DiffCode"; Filename: "{app}\DiffCode.exe"; WorkingDir: "{app}"
; Started in no folder of its own (StartInNoFolder, below): Explorer's address bar takes DiffCode typed there for this
; shortcut, which then starts in the folder shown. Opened from the desktop, it starts there, and DiffCode knows that.
Name: "{autodesktop}\DiffCode"; Filename: "{app}\DiffCode.exe"; Tasks: desktopicon

[Registry]
; DiffCode by name in Explorer's address bar and the Run box, started in the folder Explorer shows.
Root: HKA; Subkey: "Software\Microsoft\Windows\CurrentVersion\App Paths\DiffCode.exe"; ValueType: string; ValueName: ""; ValueData: "{app}\DiffCode.exe"; Flags: uninsdeletekey
; Open in DiffCode on a folder, and on the empty part of a folder's window (Windows 11: under Show more options).
Root: HKA; Subkey: "Software\Classes\Directory\shell\DiffCode"; ValueType: string; ValueName: ""; ValueData: "{cm:OpenInDiffCode}"; Flags: uninsdeletekey; Tasks: contextmenu
Root: HKA; Subkey: "Software\Classes\Directory\shell\DiffCode"; ValueType: string; ValueName: "Icon"; ValueData: """{app}\DiffCode.exe"""; Tasks: contextmenu
Root: HKA; Subkey: "Software\Classes\Directory\shell\DiffCode\command"; ValueType: string; ValueName: ""; ValueData: """{app}\DiffCode.exe"" ""%V"""; Tasks: contextmenu
Root: HKA; Subkey: "Software\Classes\Directory\Background\shell\DiffCode"; ValueType: string; ValueName: ""; ValueData: "{cm:OpenInDiffCode}"; Flags: uninsdeletekey; Tasks: contextmenu
Root: HKA; Subkey: "Software\Classes\Directory\Background\shell\DiffCode"; ValueType: string; ValueName: "Icon"; ValueData: """{app}\DiffCode.exe"""; Tasks: contextmenu
Root: HKA; Subkey: "Software\Classes\Directory\Background\shell\DiffCode\command"; ValueType: string; ValueName: ""; ValueData: """{app}\DiffCode.exe"" ""%V"""; Tasks: contextmenu
; Open with lists DiffCode for text and code, while a double click opens what it did. That takes both the types here and
; DiffCode in each type's OpenWithList: with one of them alone, only the dialog behind "Choose another app" has it. Not a
; name in OpenWithProgids, as many editors have: Explorer opens a file with the only program named there, and asks as
; soon as there are two.
Root: HKA; Subkey: "Software\Classes\Applications\DiffCode.exe"; Flags: uninsdeletekey
Root: HKA; Subkey: "Software\Classes\Applications\DiffCode.exe\shell\open\command"; ValueType: string; ValueName: ""; ValueData: """{app}\DiffCode.exe"" ""%1"""
Root: HKA; Subkey: "Software\Classes\Applications\DiffCode.exe\SupportedTypes"; Flags: deletekey
#sub SupportedType
  #define FileType Copy(FileTypes, 1, Pos(" ", FileTypes) - 1)
  #expr FileTypes = Copy(FileTypes, Len(FileType) + 2)
Root: HKA; Subkey: "Software\Classes\Applications\DiffCode.exe\SupportedTypes"; ValueType: string; ValueName: ".{#FileType}"; ValueData: ""
Root: HKA; Subkey: "Software\Classes\.{#FileType}"; Flags: uninsdeletekeyifempty; Check: IsNewFileType('.{#FileType}')
Root: HKA; Subkey: "Software\Classes\.{#FileType}\OpenWithList"; Flags: uninsdeletekeyifempty; Check: IsNewFileType('.{#FileType}')
Root: HKA; Subkey: "Software\Classes\.{#FileType}\OpenWithList\DiffCode.exe"; Flags: uninsdeletekey; Check: IsNewFileType('.{#FileType}')
#endsub
#for {0; Len(FileTypes) > 0; 0} SupportedType
; DiffCode in a terminal: the user's PATH, or everyone's when installed for everyone; taken out on uninstall (below).
Root: HKCU; Subkey: "Environment"; ValueType: expandsz; ValueName: "Path"; ValueData: "{olddata};{app}"; Check: (not IsAdminInstallMode) and NeedsAddPath(ExpandConstant('{app}')); Tasks: addtopath
Root: HKLM; Subkey: "SYSTEM\CurrentControlSet\Control\Session Manager\Environment"; ValueType: expandsz; ValueName: "Path"; ValueData: "{olddata};{app}"; Check: IsAdminInstallMode and NeedsAddPath(ExpandConstant('{app}')); Tasks: addtopath

[Run]
Filename: "{app}\DiffCode.exe"; Description: "{cm:LaunchProgram,DiffCode}"; WorkingDir: "{app}"; Flags: nowait postinstall skipifsilent
; DiffCode updating itself runs Setup quietly with /RELAUNCH=1 once it has closed, and comes back afterwards (#67);
; as the user who started it, not as administrator.
Filename: "{app}\DiffCode.exe"; WorkingDir: "{app}"; Flags: nowait postinstall skipifnotsilent runasoriginaluser; Check: RelaunchAfterUpdate

[Code]
var
  PathWasMissing: Boolean;

{ Setup was started by DiffCode updating itself, which asks to be opened again at the end. }
function RelaunchAfterUpdate: Boolean;
begin
  Result := ExpandConstant('{param:RELAUNCH|0}') = '1';
end;

{ Whether a file type's Open with does not have DiffCode yet. An update leaves those that have it alone: it would note
  all of them for the uninstaller once more, and the uninstaller's file would grow with every update. }
function IsNewFileType(Extension: String): Boolean;
begin
  Result := not RegKeyExists(HKEY_AUTO, 'Software\Classes\' + Extension + '\OpenWithList\DiffCode.exe');
end;

{ The PATH this installation adds to: the user's, or everyone's when installed for everyone. }
function EnvironmentRoot: Integer;
begin
  if IsAdminInstallMode then
    Result := HKEY_LOCAL_MACHINE
  else
    Result := HKEY_CURRENT_USER;
end;

function EnvironmentKey: String;
begin
  if IsAdminInstallMode then
    Result := 'SYSTEM\CurrentControlSet\Control\Session Manager\Environment'
  else
    Result := 'Environment';
end;

{ Where Folder is in Path (between semicolons, in any case) as a position in ';' + Path + ';', or 0. }
function PathPosition(Path, Folder: String): Integer;
begin
  Result := Pos(';' + Uppercase(Folder) + ';', ';' + Uppercase(Path) + ';');
end;

function NeedsAddPath(Folder: String): Boolean;
var
  Path: String;
begin
  if not RegQueryStringValue(EnvironmentRoot, EnvironmentKey, 'Path', Path) then
    Result := True
  else
    Result := (PathPosition(Path, Folder) = 0) and (PathPosition(Path, Folder + '\') = 0);
end;

{ Takes Folder out of PATH, leaving the rest as it was. }
procedure RemovePath(Folder: String);
var
  Path: String;
  P: Integer;
begin
  if not RegQueryStringValue(EnvironmentRoot, EnvironmentKey, 'Path', Path) then
    exit;
  P := PathPosition(Path, Folder);
  if P = 0 then
    exit;
  Path := ';' + Path + ';';
  Delete(Path, P, Length(Folder) + 1);
  Path := Copy(Path, 2, Length(Path) - 2);
  RegWriteExpandStringValue(EnvironmentRoot, EnvironmentKey, 'Path', Path);
end;

{ Takes the start folder out of a shortcut: Setup gives every shortcut one, the program's folder, when its entry
  names none. }
procedure StartInNoFolder(Link: String);
var
  Shell, Shortcut: Variant;
begin
  if not FileExists(Link) then
    exit;
  try
    Shell := CreateOleObject('WScript.Shell');
    Shortcut := Shell.CreateShortcut(Link);
    Shortcut.WorkingDirectory := '';
    Shortcut.Save;
  except
    Log('Could not take the start folder out of ' + Link + ': ' + GetExceptionMessage);
  end;
end;

{ Whether this run adds DiffCode to PATH (ChangesEnvironment), as found before anything was installed. }
function PathAdded: Boolean;
begin
  Result := PathWasMissing;
end;

procedure CurStepChanged(CurStep: TSetupStep);
begin
  if CurStep = ssInstall then
    PathWasMissing := WizardIsTaskSelected('addtopath') and NeedsAddPath(ExpandConstant('{app}'));
  if CurStep = ssPostInstall then
    StartInNoFolder(ExpandConstant('{autodesktop}\DiffCode.lnk'));
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
begin
  if CurUninstallStep = usPostUninstall then
    RemovePath(ExpandConstant('{app}'));
end;
