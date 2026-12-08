; TOKPULSE Windows installer (Inno Setup 6). Built by scripts\build.ps1 from windows\dist\TokPulse.
; Per-user install (no admin rights): %LOCALAPPDATA%\Programs\TOKPULSE
#define AppVersion GetEnv("TOKPULSE_VERSION")
#if AppVersion == ""
  #define AppVersion "0.1.0"
#endif
#define Arch GetEnv("TOKPULSE_ARCH")
#if Arch == ""
  #define Arch "x64"
#endif
#ifndef ChineseMessages
  #define ChineseMessages "compiler:Languages\ChineseSimplified.isl"
#endif

[Setup]
AppId={{6E0D8C52-6B2B-4C1B-9F3E-7C1A5D2B9A41}
AppName=序脉 TOKPULSE
AppVersion={#AppVersion}
AppPublisher=TOKPULSE
DefaultDirName={localappdata}\Programs\TOKPULSE
DefaultGroupName=TOKPULSE
PrivilegesRequired=lowest
DisableProgramGroupPage=yes
OutputDir=..\dist
OutputBaseFilename=TOKPULSE-{#AppVersion}-Windows-{#Arch}-Setup
SetupIconFile=..\src\TokPulse.App\Assets\TokPulse.ico
UninstallDisplayIcon={app}\TokPulse.exe
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
ArchitecturesAllowed={#Arch}compatible
ArchitecturesInstallIn64BitMode={#Arch}compatible
CloseApplications=yes
AppMutex=Local\TokPulse.SingleInstance

[Languages]
Name: "chs"; MessagesFile: "{#ChineseMessages}"
Name: "en"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "startup"; Description: "登录 Windows 时自动启动 TOKPULSE"; GroupDescription: "其他："

[Files]
Source: "..\dist\TokPulse\*"; DestDir: "{app}"; Flags: recursesubdirs ignoreversion

[Icons]
Name: "{autoprograms}\TOKPULSE"; Filename: "{app}\TokPulse.exe"
Name: "{autoprograms}\卸载 TOKPULSE"; Filename: "{uninstallexe}"

[Registry]
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: string; ValueName: "TOKPULSE"; ValueData: """{app}\TokPulse.exe"""; Tasks: startup; Flags: uninsdeletevalue

[Run]
Filename: "{app}\TokPulse.exe"; Description: "立即启动 TOKPULSE"; Flags: nowait postinstall skipifsilent

[UninstallRun]
Filename: "{cmd}"; Parameters: "/c taskkill /im TokPulse.exe /f"; Flags: runhidden; RunOnceId: "KillTokPulse"

[Code]
// Usage history (%LOCALAPPDATA%\TOKPULSE) is kept unless the user chooses to remove it.
// If the Claude Code status line integration is enabled, disable it in TOKPULSE settings BEFORE uninstalling
// so the original statusLine is restored.
procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
begin
  if CurUninstallStep = usPostUninstall then
    if MsgBox('是否同时删除本地统计数据（%LOCALAPPDATA%\TOKPULSE）？', mbConfirmation, MB_YESNO) = IDYES then
      DelTree(ExpandConstant('{localappdata}\TOKPULSE'), True, True, True);
end;
