[Setup]
AppId=OrchardMesh
AppName=Orchard Mesh
AppVersion={#AppVersion}
DefaultDirName={localappdata}\Programs\Orchard Mesh
DefaultGroupName=Orchard Mesh
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
OutputDir={#AppDist}
OutputBaseFilename=Orchard-Mesh-{#AppVersion}-Windows-x64-Setup
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
UninstallDisplayIcon={app}\orchard_mesh.exe
CloseApplications=yes

[Files]
Source: "{#AppBundle}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{userprograms}\Orchard Mesh"; Filename: "{app}\orchard_mesh.exe"
