# Builds TOKPULSE for Windows and packages it (run in PowerShell on Windows 10 1809+/11 with the .NET 8 SDK).
#   .\scripts\build.ps1                 → windows\dist\TokPulse\ (app), TOKPULSE-<v>-Windows-x64.zip, and
#                                          TOKPULSE-<v>-Windows-x64-Setup.exe when Inno Setup 6 (ISCC.exe) is installed
#   .\scripts\build.ps1 -Platform ARM64
param(
  [ValidateSet("x64", "ARM64")][string]$Platform = "x64",
  [string]$Configuration = "Release",
  [switch]$RequireInstaller
)
$ErrorActionPreference = "Stop"
Set-Location (Join-Path $PSScriptRoot "..")
$rid = if ($Platform -eq "ARM64") { "win-arm64" } else { "win-x64" }
$arch = if ($Platform -eq "ARM64") { "arm64" } else { "x64" }
$version = (Get-Content ..\VERSION -Raw).Trim()
$out = "dist\TokPulse"
if (Test-Path $out) { Remove-Item $out -Recurse -Force }

dotnet test tests\TokPulse.Core.Tests -c $Configuration
if ($LASTEXITCODE -ne 0) { throw "tests failed" }

# WinUI 3 app (unpackaged, Windows App SDK self-contained: no runtime installer needed)
dotnet publish src\TokPulse.App -c $Configuration -r $rid -p:Platform=$Platform --self-contained true -o $out
if ($LASTEXITCODE -ne 0) { throw "app publish failed" }

# Status line helper: NativeAOT (~10 ms start-up) when the C++ build tools are present, else single-file.
dotnet publish src\TokPulse.StatusLine -c $Configuration -r $rid -p:PublishAot=true -o $out
if ($LASTEXITCODE -ne 0) {
  Write-Warning "NativeAOT unavailable (needs VS C++ build tools); publishing single-file helper instead"
  dotnet publish src\TokPulse.StatusLine -c $Configuration -r $rid -p:PublishAot=false --self-contained true -p:PublishSingleFile=true -o $out
  if ($LASTEXITCODE -ne 0) { throw "status line helper publish failed" }
}
dotnet publish src\TokPulse.Cli -c $Configuration -r $rid --self-contained true -p:PublishSingleFile=true -o $out
if ($LASTEXITCODE -ne 0) { throw "CLI publish failed" }

# Portable zip
$zip = "dist\TOKPULSE-$version-Windows-$arch.zip"
if (Test-Path $zip) { Remove-Item $zip }
Compress-Archive -Path "$out\*" -DestinationPath $zip
Write-Host "Portable: $zip"

# Installer (Inno Setup 6)
$iscc = (Get-Command ISCC.exe -ErrorAction SilentlyContinue).Source
if (-not $iscc) {
  $iscc = @("${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe", "$env:ProgramFiles\Inno Setup 6\ISCC.exe", "$env:LOCALAPPDATA\Programs\Inno Setup 6\ISCC.exe") |
          Where-Object { Test-Path $_ } | Select-Object -First 1
}
if ($iscc) {
  $messages = "compiler:Languages\ChineseSimplified.isl"
  if (-not (Test-Path (Join-Path (Split-Path $iscc) "Languages\ChineseSimplified.isl"))) {
    # Inno Setup 6.7.1 keeps the Simplified Chinese translation in its source tree.
    $messages = Join-Path (Resolve-Path dist) "ChineseSimplified.isl"
    $translation = "https://raw.githubusercontent.com/jrsoftware/issrc/is-6_7_1/Files/Languages/Unofficial/ChineseSimplified.isl"
    $sha256 = "7d544b9bb1d142cfa11f2e5d3cc8abe2e55f8e066c5124e3772675aa236e1278"
    if (-not (Test-Path $messages) -or (Get-FileHash $messages -Algorithm SHA256).Hash -ne $sha256) {
      Invoke-WebRequest -Uri $translation -OutFile $messages
    }
    if ((Get-FileHash $messages -Algorithm SHA256).Hash -ne $sha256) { throw "unexpected Inno Setup translation checksum" }
  }
  $env:TOKPULSE_VERSION = $version; $env:TOKPULSE_ARCH = $arch
  $installer = "dist\TOKPULSE-$version-Windows-$arch-Setup.exe"
  if (Test-Path $installer) { Remove-Item $installer }
  & $iscc "/DChineseMessages=$messages" installer\TokPulse.iss
  if ($LASTEXITCODE -ne 0 -or -not (Test-Path $installer)) { throw "installer build failed" }
  Write-Host "Installer: $installer"
} elseif ($RequireInstaller) {
  throw "Inno Setup 6 (ISCC.exe) is required to publish an installer"
} else {
  Write-Warning "Inno Setup 6 not found (winget install JRSoftware.InnoSetup) — skipped Setup.exe, zip is ready"
}
Get-FileHash dist\TOKPULSE-* -Algorithm SHA256 | Format-Table Hash, Path -AutoSize
