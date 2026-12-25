; Fensy Windows installer — Inno Setup 6
; Builds Fensy-2.0.0-setup.exe from the flutter windows release output.

#define AppName "Fensy"
#define AppVersion "2.2.8"
#define AppPublisher "me.fensy"
#define AppExe "Fensy.exe"
#ifndef ReleaseDir
#define ReleaseDir "..\..\..\release\windows-build\Release"
#endif

[Setup]
AppId={{7F3A6C42-9B1D-4E28-8C4A-F2E5B1D30A16}
AppName={#AppName}
AppVersion={#AppVersion}
AppPublisher={#AppPublisher}
DefaultDirName={autopf}\{#AppName}
DefaultGroupName={#AppName}
DisableProgramGroupPage=yes
OutputDir=..\..\..\release
OutputBaseFilename=Fensy-{#AppVersion}-setup
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
ArchitecturesInstallIn64BitMode=x64compatible
PrivilegesRequired=admin
UninstallDisplayIcon={app}\{#AppExe}
SetupIconFile=..\..\windows\runner\resources\app_icon.ico
MinVersion=10.0

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; \
    GroupDescription: "{cm:AdditionalIcons}"; Flags: checkedonce

[Files]
; Branded core binary and QUIC presence helper beside Fensy.exe at the install root.
Source: "{#ReleaseDir}\data\flutter_assets\assets\bin\fensyCore.exe"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#ReleaseDir}\data\flutter_assets\assets\bin\fensyQuic.exe"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#ReleaseDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{group}\{#AppName}"; Filename: "{app}\{#AppExe}"
Name: "{autodesktop}\{#AppName}"; Filename: "{app}\{#AppExe}"; Tasks: desktopicon

[Run]
Filename: "{app}\{#AppExe}"; Description: "{cm:LaunchProgram,{#AppName}}"; \
    Flags: nowait postinstall skipifsilent

[UninstallDelete]
; App data lives in %APPDATA%\Fensy (plugins, databases, downloads, logs).
; Left untouched on uninstall on purpose — add a task here if that changes.
Type: files; Name: "{app}\Fensy.url"
