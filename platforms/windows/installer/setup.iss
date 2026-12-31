; Installer of MySynology Photos for Windows. Build it with scripts/windows/installer.ps1.
; It installs for the current user only, so Windows asks for no administrator.

[Setup]
; Never change the AppId: updates and the uninstaller find the app by it.
AppId={{6B0E2C57-3C0B-4B7E-9C58-7D1B7C6A9F21}
AppName=MySynology Photos
AppVersion={#AppVersion}
AppPublisher=Sahil Agnihotri
AppCopyright=Copyright (c) 2026 Sahil Agnihotri
VersionInfoCompany=Sahil Agnihotri
VersionInfoCopyright=Copyright (c) 2026 Sahil Agnihotri
AppVerName=MySynology Photos {#AppVersion}
VersionInfoVersion={#AppVersion}
DefaultDirName={localappdata}\Programs\MySynologyPhotos
DisableProgramGroupPage=yes
DisableDirPage=yes
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
; Windows 10 version 2004, the oldest one the app supports
MinVersion=10.0.19041
OutputBaseFilename=MySynologyPhotos-Setup-{#AppVersion}
SetupIconFile=..\src\MySynologyPhotos.App\Assets\AppIcon.ico
UninstallDisplayIcon={app}\MySynologyPhotos.exe
WizardStyle=modern
Compression=lzma2/max
SolidCompression=yes
; Closes a running app before an update, through the Windows Restart Manager.
CloseApplications=yes
RestartApplications=no
SignTool=sign
SignedUninstaller=yes

[Tasks]
Name: desktopicon; Description: "Create a &desktop shortcut"; Flags: unchecked

[Files]
Source: "{#AppFolder}\*"; DestDir: "{app}"; Flags: recursesubdirs ignoreversion

[Icons]
Name: "{autoprograms}\MySynology Photos"; Filename: "{app}\MySynologyPhotos.exe"
Name: "{autodesktop}\MySynology Photos"; Filename: "{app}\MySynologyPhotos.exe"; Tasks: desktopicon

[Run]
Filename: "{app}\MySynologyPhotos.exe"; Description: "Start MySynology Photos"; Flags: nowait postinstall skipifsilent

[Code]
// Files of a running app would stay behind. No AppMutex in [Setup]: it would
// also stop a silent update, which closes the app by itself.
function InitializeUninstall: Boolean;
begin
  Result := True;
  while CheckForMutexes('MySynologyPhotos.Running') do
  begin
    Result := (not UninstallSilent) and
      (MsgBox('MySynology Photos is running. Close it, then choose Retry.', mbError, MB_RETRYCANCEL) = IDRETRY);
    if not Result then
      Exit;
  end;
end;

// The question comes before the files go, because the app itself does the cleaning.
// A silent uninstall keeps everything, since nobody was asked.
procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
var
  Code: Integer;
begin
  if (CurUninstallStep <> usUninstall) or UninstallSilent then
    Exit;
  if MsgBox('Also remove your saved sign in, settings and the photo copies kept on this PC?' + #13#10#13#10 +
    'The photos on your NAS are not touched.', mbConfirmation, MB_YESNO or MB_DEFBUTTON2) <> IDYES then
    Exit;
  if (not Exec(ExpandConstant('{app}\MySynologyPhotos.exe'), 'forget', '', SW_HIDE, ewWaitUntilTerminated, Code)) or (Code <> 0) then
    MsgBox('Not everything could be removed. Look for "MySynologyPhotos" in Windows Credential Manager and in ' +
      ExpandConstant('{localappdata}') + '.', mbError, MB_OK);
end;
