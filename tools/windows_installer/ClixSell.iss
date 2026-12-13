; ClixSell POS - Windows installer (Inno Setup 6.3 or newer), P-A2.3. *** TEST BUILD ***
; Built ONLY by Build-ClixSellInstaller.ps1, which verifies a layout-3 release folder first and passes the
; values below with /D. No developer-specific path is written here.
;
; Program files:  {autopf}\ClixSell\versions\<VerDir>\...   + "current" junction + service\ (made by the helper)
; Store data:     {commonappdata}\ClixSell\...               (C:\ProgramData\ClixSell) - NEVER deleted by setup
;                                                             or uninstall; existing files are never overwritten
; No firewall rule, no LocalSystem service, no demo settings, no passwords in this script or its logs.
; Every mode also gets the automatic updater service ClixSellUpdater (NT SERVICE\ClixSellUpdater, least privilege;
; production updates stay OFF until an approved production key is built into the updater).
;
; Unattended (test machines): /VERYSILENT /SUPPRESSMSGBOXES /MODE=server|cashier
;   server:  /BINDADDRESS=127.0.0.1|0.0.0.0  /ADMINPASSWORDFILE=<file with the sysadmin password> (new store only)
;   cashier: /SERVERHOST=<address> /SERVERPORT=<port>
;   TEST update installations only: /UPDATECONFIG=<updater.json, environment "test"> /UPDATETRUST=<test public keys>

#ifndef ReleaseDir
  #error ReleaseDir is not defined: build with tools\windows_installer\Build-ClixSellInstaller.ps1
#endif
#ifndef AppVersion
  #error AppVersion is not defined
#endif
#ifndef AppBuild
  #error AppBuild is not defined
#endif
#ifndef ShortCommit
  #error ShortCommit is not defined
#endif
#ifndef SchemaNumber
  #error SchemaNumber is not defined
#endif
#ifndef VerDir
  #error VerDir is not defined
#endif

[Setup]
; Fixed identity: upgrades find the existing installation through it. Never change it.
AppId={{8E3B6C2A-5F41-4C7B-9D2E-7A1C0B4F9E61}
AppName=ClixSell POS
AppVersion={#AppVersion}
AppVerName=ClixSell POS {#AppVersion} (TEST BUILD {#ShortCommit})
AppPublisher=ClixSell
AppPublisherURL=https://github.com/omartaweel03-oss/clixsell-pos
AppSupportURL=https://github.com/omartaweel03-oss/clixsell-pos
VersionInfoCompany=ClixSell
VersionInfoCopyright=Copyright (C) 2026 ClixSell
VersionInfoOriginalFileName=ClixSell_Setup.exe
VersionInfoVersion={#AppVersion}.{#AppBuild}
VersionInfoDescription=ClixSell POS Setup - TEST BUILD (not for production use)
VersionInfoProductName=ClixSell POS (TEST BUILD)
DefaultDirName={autopf}\ClixSell
DisableDirPage=yes
DefaultGroupName=ClixSell POS
DisableProgramGroupPage=yes
PrivilegesRequired=admin
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
; Windows 10 version 1809 or newer (Windows 11 included)
MinVersion=10.0.17763
OutputBaseFilename=ClixSell_Setup
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
UninstallDisplayName=ClixSell POS (TEST BUILD)
UninstallDisplayIcon={app}\versions\{#VerDir}\app\ClixSellPOS.exe
SetupLogging=yes
CloseApplications=yes
RestartApplications=no

[Messages]
WelcomeLabel2=This installs ClixSell POS {#AppVersion} (build {#AppBuild}, source {#ShortCommit}).%n%nTHIS IS A TEST BUILD. It is not signed and not approved for use in a real store yet.%n%nStore data in C:\ProgramData\ClixSell is never deleted by setup or uninstall.

[Tasks]
Name: "desktopicon"; Description: "Create a ClixSell POS shortcut on the desktop"; GroupDescription: "Shortcuts:"

[Files]
; A version folder is IMMUTABLE (review M-02): a file that is already there is never replaced, so re-running setup
; of the same version cannot swap files under a running program; the helper then verifies the whole folder against
; its SHA256SUMS and reports a damaged one instead of half replacing it.
; app: every mode
Source: "{#ReleaseDir}\app\*"; DestDir: "{app}\versions\{#VerDir}\app"; Flags: recursesubdirs createallsubdirs onlyifdoesntexist
; server: store server only
Source: "{#ReleaseDir}\server\*"; DestDir: "{app}\versions\{#VerDir}\server"; Flags: recursesubdirs createallsubdirs onlyifdoesntexist; Check: IsServerMode
; Java runtime, service wrapper and the automatic updater: every mode (the updater runs on this runtime)
Source: "{#ReleaseDir}\runtime\*"; DestDir: "{app}\versions\{#VerDir}\runtime"; Flags: recursesubdirs createallsubdirs onlyifdoesntexist
Source: "{#ReleaseDir}\service\*"; DestDir: "{app}\versions\{#VerDir}\service"; Flags: recursesubdirs createallsubdirs onlyifdoesntexist
Source: "{#ReleaseDir}\updater\*"; DestDir: "{app}\versions\{#VerDir}\updater"; Flags: recursesubdirs createallsubdirs onlyifdoesntexist
; release information (traceability)
Source: "{#ReleaseDir}\VERSION"; DestDir: "{app}\versions\{#VerDir}"; Flags: onlyifdoesntexist
Source: "{#ReleaseDir}\release.json"; DestDir: "{app}\versions\{#VerDir}"; Flags: onlyifdoesntexist
Source: "{#ReleaseDir}\SHA256SUMS"; DestDir: "{app}\versions\{#VerDir}"; Flags: onlyifdoesntexist
Source: "{#ReleaseDir}\THIRD-PARTY-NOTICES.txt"; DestDir: "{app}\versions\{#VerDir}"; Flags: onlyifdoesntexist
; the setup helper (also used by uninstall)
Source: "ClixSellSetupHelper.ps1"; DestDir: "{app}\installer"; Flags: ignoreversion

[Icons]
; through "current": shortcuts keep working when a later version becomes current
Name: "{autoprograms}\ClixSell POS"; Filename: "{app}\current\app\ClixSellPOS.exe"; WorkingDir: "{app}\current\app"; IconFilename: "{app}\versions\{#VerDir}\app\ClixSellPOS.exe"
Name: "{autodesktop}\ClixSell POS"; Filename: "{app}\current\app\ClixSellPOS.exe"; WorkingDir: "{app}\current\app"; IconFilename: "{app}\versions\{#VerDir}\app\ClixSellPOS.exe"; Tasks: desktopicon

[UninstallRun]
; stops and unregisters the updater, then OUR server service, removes the "current" link; never touches ProgramData
Filename: "{sys}\WindowsPowerShell\v1.0\powershell.exe"; Parameters: "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File ""{app}\installer\ClixSellSetupHelper.ps1"" -Action Uninstall -AppDir ""{app}"""; Flags: runhidden waituntilterminated; RunOnceId: "ClixSellUninstallService"

[UninstallDelete]
; only files the helper created inside the PROGRAM folder; nothing under {commonappdata}
Type: files; Name: "{app}\service\ClixSellServer.xml"
Type: files; Name: "{app}\service\ClixSellServer.exe"
Type: files; Name: "{app}\service\ClixSellUpdater.xml"
Type: files; Name: "{app}\service\ClixSellUpdater.exe"
; versions the automatic updater added (program files only; store data is elsewhere and kept)
Type: filesandordirs; Name: "{app}\versions"
Type: dirifempty; Name: "{app}\service"
Type: dirifempty; Name: "{app}\installer"
Type: dirifempty; Name: "{app}\versions"
Type: dirifempty; Name: "{app}"

[Code]
const
  RegKey = 'Software\ClixSell';
  ServiceKey = 'SYSTEM\CurrentControlSet\Services\ClixSellServer';
  UpdaterKey = 'SYSTEM\CurrentControlSet\Services\ClixSellUpdater';

var
  ModePage: TInputOptionWizardPage;
  NetworkPage: TInputOptionWizardPage;
  PasswordPage: TInputQueryWizardPage;
  CashierPage: TInputQueryWizardPage;
  ExistingMode: String;
  ExistingBind: String;
  InstallFailed: Boolean;
  { setup may have stopped the store server / updater before copying files: restarted if it ends before configuring }
  PreparedStop: Boolean;
  ConfigureRan: Boolean;

function DataDir(): String;
begin
  Result := ExpandConstant('{commonappdata}\ClixSell');
end;

function DatabaseExists(): Boolean;
begin
  Result := FileExists(DataDir() + '\data\clixsell.db');
end;

function ClientConfigExists(): Boolean;
begin
  Result := FileExists(DataDir() + '\config\clixsell-client.json');
end;

function IsServerMode(): Boolean;
begin
  if ExistingMode = 'server' then
    Result := True
  else if ExistingMode = 'cashier' then
    Result := False
  else
    Result := ModePage.SelectedValueIndex = 0;
end;

{ /PARAM=value on the setup command line (unattended test installations) }
function CmdParam(Name: String): String;
begin
  Result := ExpandConstant('{param:' + Name + '|}');
end;

function IsCashierMode(): Boolean;
begin
  Result := not IsServerMode();
end;

function InitializeSetup(): Boolean;
var
  ImagePath, Expected: String;
  OldBuild, OldSchema: Cardinal;
begin
  Result := True;
  if not RegQueryStringValue(HKLM, RegKey, 'InstallMode', ExistingMode) then ExistingMode := '';
  if not RegQueryStringValue(HKLM, RegKey, 'BindAddress', ExistingBind) then ExistingBind := '127.0.0.1';
  { a ClixSellServer service that is not ours: never install a second store server next to it }
  if RegQueryStringValue(HKLM, ServiceKey, 'ImagePath', ImagePath) then
  begin
    Expected := Lowercase(ExpandConstant('{autopf}\ClixSell\service\ClixSellServer.exe'));
    if Pos(Expected, Lowercase(ImagePath)) = 0 then
    begin
      SuppressibleMsgBox('A Windows service named ClixSellServer already exists and does not belong to this ClixSell installation:' + #13#10 + ImagePath + #13#10#13#10 +
        'Setup stops so that no second store server is installed.', mbCriticalError, MB_OK, IDOK);
      Result := False;
      exit;
    end;
  end;
  if RegQueryStringValue(HKLM, UpdaterKey, 'ImagePath', ImagePath) then
  begin
    Expected := Lowercase(ExpandConstant('{autopf}\ClixSell\service\ClixSellUpdater.exe'));
    if Pos(Expected, Lowercase(ImagePath)) = 0 then
    begin
      SuppressibleMsgBox('A Windows service named ClixSellUpdater already exists and does not belong to this ClixSell installation:' + #13#10 + ImagePath + #13#10#13#10 +
        'Setup stops.', mbCriticalError, MB_OK, IDOK);
      Result := False;
      exit;
    end;
  end;
  { never install an older build or schema over a newer one (a migrated database must not meet older programs) }
  if RegQueryDWordValue(HKLM, RegKey, 'Build', OldBuild) and (OldBuild > {#AppBuild}) then
  begin
    SuppressibleMsgBox('A newer ClixSell build (' + IntToStr(OldBuild) + ') is installed. Setup does not install older versions.', mbCriticalError, MB_OK, IDOK);
    Result := False;
    exit;
  end;
  if RegQueryDWordValue(HKLM, RegKey, 'Schema', OldSchema) and (OldSchema > {#SchemaNumber}) then
  begin
    SuppressibleMsgBox('The installed ClixSell uses a newer database version (V' + IntToStr(OldSchema) + '). Setup does not install older versions.', mbCriticalError, MB_OK, IDOK);
    Result := False;
    exit;
  end;
end;

procedure InitializeWizard();
begin
  ModePage := CreateInputOptionPage(wpWelcome, 'Installation type', 'Which computer is this?',
    'Choose one. Every store has exactly one store server; all other computers are cashier computers.', True, False);
  ModePage.Add('Store server - the store''s main computer (local server, store data and the ClixSell app)');
  ModePage.Add('Cashier computer - the ClixSell app only; it connects to the store''s main computer');
  ModePage.SelectedValueIndex := 0;

  NetworkPage := CreateInputOptionPage(ModePage.ID, 'Store network', 'Will cashier computers connect to this computer?',
    'Leave this unticked if ClixSell is used only on this computer. When ticked, the server also listens on the store ' +
    'network; Windows Firewall still blocks other computers until you add the rule shown at the end of setup (private networks only). ' +
    'The server is never opened to the internet.', False, False);
  NetworkPage.Add('Yes, cashier computers on this store network will connect to this computer');
  NetworkPage.Values[0] := False;

  PasswordPage := CreateInputQueryPage(NetworkPage.ID, 'System administrator', 'Choose the password of the "sysadmin" account',
    'This creates the store database and its first administrator. 8 to 72 characters (letters, digits and symbols, no spaces). ' +
    'Keep it safe: it is not stored anywhere by setup.');
  PasswordPage.Add('Password:', True);
  PasswordPage.Add('Repeat the password:', True);

  CashierPage := CreateInputQueryPage(ModePage.ID, 'Store server', 'Where is the store''s main computer?',
    'Enter the network address of the computer where "Store server" was installed (for example 192.168.1.20). ' +
    'Ask the store administrator if you do not know it.');
  CashierPage.Add('Address:', False);
  CashierPage.Add('Port:', False);
  CashierPage.Values[1] := '8080';
  { unattended test installations: the same pages, filled from the command line }
  if Lowercase(CmdParam('MODE')) = 'cashier' then ModePage.SelectedValueIndex := 1;
  if CmdParam('BINDADDRESS') = '0.0.0.0' then NetworkPage.Values[0] := True;
  if CmdParam('SERVERHOST') <> '' then CashierPage.Values[0] := CmdParam('SERVERHOST');
  if CmdParam('SERVERPORT') <> '' then CashierPage.Values[1] := CmdParam('SERVERPORT');
end;

function ShouldSkipPage(PageID: Integer): Boolean;
begin
  Result := False;
  if (PageID = ModePage.ID) and (ExistingMode <> '') then Result := True;
  if (PageID = NetworkPage.ID) and ((not IsServerMode()) or (ExistingMode <> '')) then Result := True;
  if (PageID = PasswordPage.ID) and ((not IsServerMode()) or DatabaseExists()) then Result := True;
  if (PageID = CashierPage.ID) and ((not IsCashierMode()) or ClientConfigExists()) then Result := True;
end;

function IsDemoPassword(P: String): Boolean;
var
  L: String;
begin
  L := Lowercase(P);
  Result := (L = 'admin12345') or (L = 'admin-pass-1') or (L = 'admin-pass-2') or (L = 'cashier-pass-1');
end;

function IsPrintableAscii(S: String): Boolean;
var
  I: Integer;
begin
  Result := True;
  for I := 1 to Length(S) do
    if (Ord(S[I]) < 33) or (Ord(S[I]) > 126) then Result := False;
end;

function IsHostName(S: String): Boolean;
var
  I: Integer;
  C: Char;
begin
  Result := (Length(S) > 0) and (Length(S) <= 253);
  for I := 1 to Length(S) do
  begin
    C := S[I];
    if not (((C >= 'a') and (C <= 'z')) or ((C >= 'A') and (C <= 'Z')) or ((C >= '0') and (C <= '9')) or (C = '.') or (C = '-')) then
      Result := False;
  end;
end;

function PasswordProblem(P, Repeated: String): String;
begin
  Result := '';
  if (Length(P) < 8) or (Length(P) > 72) then Result := 'The password must be 8 to 72 characters long.'
  else if not IsPrintableAscii(P) then Result := 'Use letters, digits and symbols only (no spaces or non-Latin characters).'
  else if P <> Repeated then Result := 'The two passwords are not the same.'
  else if IsDemoPassword(P) then Result := 'This is a publicly known demo password. Choose your own.';
end;

{ unattended: the password comes from a file (first line), checked with the same rules as the wizard page }
function UnattendedPassword(var P: String): Boolean;
var
  Lines: TArrayOfString;
begin
  Result := False;
  if (CmdParam('ADMINPASSWORDFILE') = '') or not LoadStringsFromFile(CmdParam('ADMINPASSWORDFILE'), Lines) or (GetArrayLength(Lines) < 1) then exit;
  P := Trim(Lines[0]);
  Result := PasswordProblem(P, P) = '';
end;

function NextButtonClick(CurPageID: Integer): Boolean;
var
  P: String;
  PortNumber: Integer;
begin
  Result := True;
  { silent: the page is empty; /ADMINPASSWORDFILE is checked with the same rules in PrepareToInstall }
  if (CurPageID = PasswordPage.ID) and not WizardSilent() then
  begin
    P := PasswordProblem(PasswordPage.Values[0], PasswordPage.Values[1]);
    if P <> '' then
    begin
      SuppressibleMsgBox(P, mbError, MB_OK, IDOK); Result := False;
    end;
  end;
  if CurPageID = CashierPage.ID then
  begin
    PortNumber := StrToIntDef(CashierPage.Values[1], 0);
    if not IsHostName(CashierPage.Values[0]) then
    begin
      SuppressibleMsgBox('Enter the address as numbers and dots (for example 192.168.1.20) or a computer name, without http://.', mbError, MB_OK, IDOK); Result := False;
    end
    else if (PortNumber < 1) or (PortNumber > 65535) then
    begin
      SuppressibleMsgBox('The port must be a number from 1 to 65535 (normally 8080).', mbError, MB_OK, IDOK); Result := False;
    end;
  end;
end;

function BindAddress(): String;
begin
  if ExistingMode = 'server' then
    Result := ExistingBind
  else if NetworkPage.Values[0] then
    Result := '0.0.0.0'
  else
    Result := '127.0.0.1';
end;

{ the automatic updater must not run while setup changes program files (it records its step and repairs it at
  its next start); setup starts it again at the end }
function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  Code: Integer;
  P, ResultFile, Mode: String;
  Reason: AnsiString;
begin
  Result := '';
  if IsServerMode() and not DatabaseExists() and WizardSilent() then
    if not UnattendedPassword(P) then
    begin
      Result := 'Unattended store server setup needs /ADMINPASSWORDFILE= with a valid password (8 to 72 characters, not a demo password).';
      exit;
    end;
  if RegKeyExists(HKLM, UpdaterKey) then
    if not Exec(ExpandConstant('{sys}\WindowsPowerShell\v1.0\powershell.exe'),
        '-NoProfile -NonInteractive -Command "Stop-Service -Name ClixSellUpdater -ErrorAction Stop"', '', SW_HIDE, ewWaitUntilTerminated, Code) or (Code <> 0) then
    begin
      Result := 'The ClixSell automatic updater service could not be stopped. Try again in a few minutes.';
      exit;
    end;
  { an existing installation: BEFORE any file is copied, the helper of THIS release repairs an interrupted automatic
    update, refuses while another update runs, and stops a running store server only through its update gate
    (no open cash shift, no sale in progress or in the last minute). Refused = nothing changed. (M-01, M-03) }
  if RegKeyExists(HKLM, UpdaterKey) or RegKeyExists(HKLM, ServiceKey) then
  begin
    ExtractTemporaryFile('ClixSellSetupHelper.ps1');
    ResultFile := ExpandConstant('{tmp}\prepare-result.txt');
    if IsServerMode() then Mode := 'server' else Mode := 'cashier';
    PreparedStop := True;
    if not Exec(ExpandConstant('{sys}\WindowsPowerShell\v1.0\powershell.exe'),
        '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + ExpandConstant('{tmp}\ClixSellSetupHelper.ps1') + '" -Action Prepare -AppDir "' +
        ExpandConstant('{app}') + '" -InstallMode ' + Mode + ' -ResultFile "' + ResultFile + '"', '', SW_HIDE, ewWaitUntilTerminated, Code) then
      Code := -1;
    if Code <> 0 then
    begin
      PreparedStop := False;   { the helper itself started the updater again; the server was not stopped }
      if (Code = 10) and LoadStringFromFile(ResultFile, Reason) and (Reason <> '') then
        Result := 'ClixSell was not changed: ' + Reason
      else
        Result := 'ClixSell setup could not prepare this computer (code ' + IntToStr(Code) + '). Nothing was changed. Details: ' + DataDir() + '\logs\setup-latest.log';
    end;
  end;
end;

{ setup ended (cancelled, or the file copy failed) after Prepare stopped the services, but before the helper
  configured anything: the previous installation is started again as it was (H-05) }
procedure DeinitializeSetup();
var
  Code: Integer;
begin
  if PreparedStop and not ConfigureRan then
    Exec(ExpandConstant('{sys}\WindowsPowerShell\v1.0\powershell.exe'),
      '-NoProfile -NonInteractive -Command "Start-Service -Name ClixSellServer -ErrorAction SilentlyContinue; Start-Service -Name ClixSellUpdater -ErrorAction SilentlyContinue"',
      '', SW_HIDE, ewWaitUntilTerminated, Code);
end;

function RunHelper(Params: String): Integer;
var
  Code: Integer;
begin
  if not Exec(ExpandConstant('{sys}\WindowsPowerShell\v1.0\powershell.exe'),
      '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + ExpandConstant('{app}\installer\ClixSellSetupHelper.ps1') + '" ' + Params,
      '', SW_HIDE, ewWaitUntilTerminated, Code) then
    Code := -1;
  Result := Code;
end;

procedure CurStepChanged(CurStep: TSetupStep);
var
  Params, SecretFile, P: String;
  Code: Integer;
begin
  if CurStep <> ssPostInstall then exit;
  ConfigureRan := True;   { from here the helper recovers its own failures (H-05) }
  Params := '-AppDir "' + ExpandConstant('{app}') + '" -VersionDir "{#VerDir}"';
  if IsServerMode() then
  begin
    Params := '-Action InstallServer ' + Params + ' -BindAddress ' + BindAddress();
    if not DatabaseExists() then
    begin
      { one-time hand-off of the password to the helper: a file in setup's private temporary folder, read and
        deleted by the helper before the server starts; the password is never on a command line or in a log }
      SecretFile := ExpandConstant('{tmp}\clixsell-first-admin.txt');
      if WizardSilent() and UnattendedPassword(P) then
        SaveStringToFile(SecretFile, P, False)
      else
        SaveStringToFile(SecretFile, PasswordPage.Values[0], False);
      P := '';
      Params := Params + ' -PasswordFile "' + SecretFile + '"';
    end;
  end
  else
  begin
    Params := '-Action InstallCashier ' + Params;
    if not ClientConfigExists() then
      Params := Params + ' -ServerHost "' + CashierPage.Values[0] + '" -ServerPort ' + IntToStr(StrToIntDef(CashierPage.Values[1], 8080));
  end;
  if CmdParam('UPDATECONFIG') <> '' then
    Params := Params + ' -UpdateConfigFile "' + CmdParam('UPDATECONFIG') + '" -UpdateTrustFile "' + CmdParam('UPDATETRUST') + '"';
  WizardForm.StatusLabel.Caption := 'Configuring ClixSell (this can take a few minutes)...';
  Code := RunHelper(Params);
  if FileExists(ExpandConstant('{tmp}\clixsell-first-admin.txt')) then DeleteFile(ExpandConstant('{tmp}\clixsell-first-admin.txt'));
  if Code <> 0 then
  begin
    InstallFailed := True;
    SuppressibleMsgBox('ClixSell could not finish setting up this computer (code ' + IntToStr(Code) + ').' + #13#10 +
      'Store data was not deleted. Details: ' + DataDir() + '\logs\setup-latest.log' + #13#10 +
      'Fix the reported problem and run setup again.', mbCriticalError, MB_OK, IDOK);
    exit;
  end;
  if IsServerMode() then RegWriteStringValue(HKLM, RegKey, 'InstallMode', 'server') else RegWriteStringValue(HKLM, RegKey, 'InstallMode', 'cashier');
  RegWriteStringValue(HKLM, RegKey, 'BindAddress', BindAddress());
  RegWriteStringValue(HKLM, RegKey, 'Version', '{#AppVersion}');
  RegWriteStringValue(HKLM, RegKey, 'VersionDir', '{#VerDir}');
  RegWriteDWordValue(HKLM, RegKey, 'Build', {#AppBuild});
  RegWriteDWordValue(HKLM, RegKey, 'Schema', {#SchemaNumber});
  { only now (after setup's own record) may the updater run }
  Code := RunHelper('-Action StartUpdater -AppDir "' + ExpandConstant('{app}') + '"');
  if Code <> 0 then
    SuppressibleMsgBox('ClixSell is installed, but its automatic updater did not start (code ' + IntToStr(Code) + '). Details: ' + DataDir() + '\logs', mbError, MB_OK, IDOK);
  if IsServerMode() and (BindAddress() = '0.0.0.0') and (ExistingMode = '') then
    SuppressibleMsgBox('Cashier computers can connect only after you allow ClixSell through Windows Firewall on PRIVATE networks.' + #13#10 +
      'Setup did not change the firewall. When you are ready, run in PowerShell as administrator:' + #13#10#13#10 +
      'New-NetFirewallRule -DisplayName "ClixSell Store Server" -Direction Inbound -Protocol TCP -LocalPort 8080 -Profile Private -RemoteAddress LocalSubnet -Action Allow',
      mbInformation, MB_OK, IDOK);
end;

{ unattended installs (/VERYSILENT) must not report success when the configuration step failed }
function GetCustomSetupExitCode: Integer;
begin
  if InstallFailed then Result := 8 else Result := 0;
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
begin
  if CurUninstallStep = usPostUninstall then
  begin
    RegDeleteKeyIncludingSubkeys(HKLM, RegKey);
    SuppressibleMsgBox('ClixSell programs were removed. Store data was kept in ' + ExpandConstant('{commonappdata}\ClixSell') +
      ' (database, keys, backups, settings).', mbInformation, MB_OK, IDOK);
  end;
end;
