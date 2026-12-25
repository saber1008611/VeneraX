# Run from the configured Flutter build environment. Packaging also refreshes
# the exact desktop shortcut target, preserving any unrelated local files.
[CmdletBinding()]
param([switch]$UseExistingRelease)
$ErrorActionPreference='Stop'
$project=(Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$workspace=Split-Path $project -Parent
$dest=(Resolve-Path (Join-Path $workspace 'VeneraX-win-smooth')).Path
$exe=Join-Path $dest 'venera.exe'
$shell=New-Object -ComObject WScript.Shell
$link=Get-ChildItem -LiteralPath ([Environment]::GetFolderPath('Desktop')) -Filter '*.lnk' |
  Where-Object { $shell.CreateShortcut($_.FullName).TargetPath -eq $exe } | Select-Object -First 1
if(!$link){throw 'Desktop shortcut target has changed. Check the installation path before updating.'}
$version=([regex]::Match([IO.File]::ReadAllText((Join-Path $project 'pubspec.yaml')),'(?m)^version:\s*([\d.+]+)')).Groups[1].Value
if(!$version){throw 'Missing app version'}
$dist=Join-Path $workspace 'dist'
$null=New-Item -ItemType Directory -Path $dist -Force
$zip=Join-Path $dist "VeneraX-$version-win64.zip"
$release=Join-Path $project 'build\windows\x64\runner\Release'
if(!$UseExistingRelease){
  Push-Location $project
  try {
    flutter.bat build windows --release --no-pub
    if($LASTEXITCODE){throw 'Windows build failed'}
    dart.bat compile exe tool/windows_updater.dart -o (Join-Path $release 'venera_updater.exe')
    if($LASTEXITCODE){throw 'Updater build failed'}
  } finally { Pop-Location }
}
foreach($required in @('venera.exe','venera_updater.exe','pdfium.dll','data\app.so','data\flutter_assets\NativeAssetsManifest.json')){
  if(!(Test-Path -LiteralPath (Join-Path $release $required) -PathType Leaf)){throw "Missing $required"}
}
if(!([Diagnostics.FileVersionInfo]::GetVersionInfo((Join-Path $release 'venera.exe')).ProductVersion.StartsWith($version.Split('+')[0]))){throw 'Wrong executable version'}
$work=Join-Path $workspace ('_desktop_updates\'+(Get-Date -Format 'yyyyMMdd-HHmmss-fff'))
$stage=Join-Path $work 'release'
$backup=Join-Path $work 'previous'
$null=New-Item -ItemType Directory -Path $stage,$backup
$hashes=@{}
Get-ChildItem -LiteralPath $release -Recurse -File -Force | ForEach-Object {
  $rel=$_.FullName.Substring($release.Length+1)
  if($rel -eq 'native_assets.json'){return}
  $item=Join-Path $stage $rel
  $null=New-Item -ItemType Directory -Path (Split-Path $item -Parent) -Force
  Copy-Item -LiteralPath $_.FullName -Destination $item
  $hashes[$rel]=(Get-FileHash -LiteralPath $_.FullName).Hash
}
Add-Type -AssemblyName System.IO.Compression.FileSystem
$pending=Join-Path $work 'package.zip'
[IO.Compression.ZipFile]::CreateFromDirectory($stage,$pending,[IO.Compression.CompressionLevel]::Optimal,$false)
$package=[IO.Compression.ZipFile]::OpenRead($pending)
try {
  if($package.Entries.Count -ne $hashes.Count){throw 'Incomplete archive'}
  foreach($entry in $package.Entries){
    $stream=$entry.Open()
    try{
      if((Get-FileHash -InputStream $stream).Hash -ne $hashes[$entry.FullName.Replace('/','\')]){throw "Bad ZIP entry $($entry.FullName)"}
    }finally{$stream.Dispose()}
  }
}finally{$package.Dispose()}
$running=@(Get-Process -Name venera -ErrorAction SilentlyContinue|Where-Object {$_.Path -eq $exe})
foreach($proc in $running){
  if(!$proc.CloseMainWindow() -or !$proc.WaitForExit(20000)){throw 'Normal close did not exit VeneraX. Installation not changed.'}
}
try {
  foreach($rel in $hashes.Keys){
    $item=Join-Path $dest $rel
    if(Test-Path -LiteralPath $item){
      $previous=Join-Path $backup $rel
      $null=New-Item -ItemType Directory -Path (Split-Path $previous -Parent) -Force
      Copy-Item -LiteralPath $item -Destination $previous
    }
  }
  foreach($rel in $hashes.Keys){
    $item=Join-Path $dest $rel
    $null=New-Item -ItemType Directory -Path (Split-Path $item -Parent) -Force
    Copy-Item -LiteralPath (Join-Path $stage $rel) -Destination $item -Force
    if((Get-FileHash -LiteralPath $item).Hash -ne $hashes[$rel]){throw "Verification failed for $rel"}
  }
  if(Test-Path -LiteralPath $zip){Copy-Item -LiteralPath $zip -Destination (Join-Path $work 'previous.zip')}
  Copy-Item -LiteralPath $pending -Destination $zip -Force
  if((Get-FileHash -LiteralPath $zip).Hash -ne (Get-FileHash -LiteralPath $pending).Hash){throw 'Archive copy failed'}
} catch {
  Get-ChildItem -LiteralPath $backup -Recurse -File -Force | ForEach-Object {
    Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $dest $_.FullName.Substring($backup.Length+1)) -Force
  }
  throw
} finally {
  if($running.Count){Start-Process -FilePath $link.FullName -WorkingDirectory $dest}
}
"Verified $($hashes.Count) files, deployed to $dest"
"Backup $backup"
"Package $zip"
