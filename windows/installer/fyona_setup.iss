; FYONA ERP — computer edition, one-file setup (owner 11-12).
; Built in CI from build/windows/x64/runner/Release. Installs for the
; current user only (no administrator prompt), keeps the merchant's data
; (it lives in the user's AppData, not here) when updating or removing.
#ifndef AppVersion
  #define AppVersion "1.0.0"
#endif
#ifndef SourceDir
  #define SourceDir "..\..\build\windows\x64\runner\Release"
#endif
#ifndef OutDir
  #define OutDir "..\..\build\windows\installer"
#endif

[Setup]
AppId={{2C3F19B7-6FD9-4E23-A9C4-324CD4EABDEB}
AppName=FYONA ERP
AppVersion={#AppVersion}
AppVerName=FYONA ERP {#AppVersion}
AppPublisher=FYONA
DefaultDirName={localappdata}\Programs\FYONA ERP
DefaultGroupName=FYONA ERP
DisableProgramGroupPage=yes
DisableDirPage=yes
DisableReadyPage=yes
DisableWelcomePage=yes
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0
OutputDir={#OutDir}
OutputBaseFilename=FYONA-ERP-Setup
SetupIconFile=..\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\fyona_flutter.exe
UninstallDisplayName=FYONA ERP
WizardStyle=modern
; Smallest file: LZMA2 at its strongest, all files as one solid block.
Compression=lzma2/ultra64
SolidCompression=yes
LZMAUseSeparateProcess=yes
LZMANumBlockThreads=4
CloseApplications=yes
RestartApplications=no
; With a certificate (docs/WINDOWS_SIGNING_AR.md): the setup and the
; uninstaller are signed too. ISCC /DSigned "/Sfyona=<sign command> $f"
#ifdef Signed
SignTool=fyona
SignedUninstaller=yes
#endif

[Languages]
Name: "en"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"

[Files]
Source: "{#SourceDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{group}\FYONA ERP"; Filename: "{app}\fyona_flutter.exe"
Name: "{autodesktop}\FYONA ERP"; Filename: "{app}\fyona_flutter.exe"; Tasks: desktopicon

[Run]
Filename: "{app}\fyona_flutter.exe"; Description: "{cm:LaunchProgram,FYONA ERP}"; Flags: nowait postinstall skipifsilent
