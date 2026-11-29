; Installateur Space KO Pool (Inno Setup 6)
; - aucun droit administrateur : installation dans le dossier de l'utilisateur
; - le code d'installation est lu dans le nom du fichier téléchargé : SpaceKO_Setup_ABC123.exe
; - démarre avec Windows, se ferme et se relance proprement lors des mises à jour

#define AppName "Space KO Pool"
#ifndef AppVersion
  #define AppVersion "0.0.0"
#endif

[Setup]
AppId={{8F3C2A1E-5B7D-4E9A-9C21-6A0F3D4B7E55}
AppName={#AppName}
AppVersion={#AppVersion}
AppPublisher={#AppName}
DefaultDirName={localappdata}\SpaceKOPool
PrivilegesRequired=lowest
DisableWelcomePage=yes
DisableDirPage=yes
DisableProgramGroupPage=yes
DisableReadyPage=yes
DisableFinishedPage=yes
OutputDir=Output
OutputBaseFilename=SpaceKO_Setup
SetupIconFile=icon.ico
UninstallDisplayIcon={app}\SpaceKO_Live.exe
UninstallDisplayName={#AppName}
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
CloseApplications=force
RestartApplications=no

[Languages]
Name: "fr"; MessagesFile: "compiler:Languages\French.isl"

[Files]
Source: "dist\SpaceKO_Live.exe"; DestDir: "{app}"; Flags: ignoreversion

[Registry]
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: string; ValueName: "SpaceKOPool"; ValueData: """{app}\SpaceKO_Live.exe"""; Flags: uninsdeletevalue

[Run]
; Installation par le joueur : lancement direct (avec le code d'appairage).
Filename: "{app}\SpaceKO_Live.exe"; Parameters: "{code:PairArgs}"; Flags: nowait; Check: not WizardSilent
; Mise à jour automatique (silencieuse) : lancement par l'Explorateur Windows, pour repartir d'un environnement
; propre (sinon « Failed to load Python DLL » quand l'ancien agent a lancé cette mise à jour).
Filename: "{win}\explorer.exe"; Parameters: """{app}\SpaceKO_Live.exe"""; Flags: nowait; Check: WizardSilent

[UninstallRun]
Filename: "{cmd}"; Parameters: "/C taskkill /IM SpaceKO_Live.exe /F"; Flags: runhidden; RunOnceId: "StopAgent"

[UninstallDelete]
Type: filesandordirs; Name: "{app}"

[Code]
const
  Alphabet = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';

{ Code d'installation lu dans le nom de l'installateur : SpaceKO_Setup_ABC123.exe (ou "... (1).exe") }
function PairArgs(Param: String): String;
var
  Name, Code: String;
  P, I: Integer;
begin
  Result := '';
  Name := ExtractFileName(ExpandConstant('{srcexe}'));
  P := Pos('SpaceKO_Setup_', Name);
  if P = 0 then Exit;
  Code := Copy(Name, P + Length('SpaceKO_Setup_'), 6);
  if Length(Code) <> 6 then Exit;
  for I := 1 to 6 do
    if Pos(Code[I], Alphabet) = 0 then Exit;
  Result := '--pair ' + Code;
end;

{ Arrête l'agent en cours avant de remplacer le programme (mise à jour) }
function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  RC: Integer;
begin
  Exec(ExpandConstant('{cmd}'), '/C taskkill /IM SpaceKO_Live.exe /F', '', SW_HIDE, ewWaitUntilTerminated, RC);
  Sleep(800);
  Result := '';
end;
