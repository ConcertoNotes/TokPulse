# Exercises the real detached updater, directory swap, and startup acknowledgement in CI.
param([Parameter(Mandatory=$true)][string]$AppPath, [Parameter(Mandatory=$true)][string]$PackagePath,
      [Parameter(Mandatory=$true)][string]$Version, [string]$OutputDirectory = "windows/dist/update-test")
$ErrorActionPreference = "Stop"
$target = Split-Path (Resolve-Path $AppPath)
$package = (Resolve-Path $PackagePath).Path
$work = (New-Item -ItemType Directory -Force $OutputDirectory).FullName
$container = Join-Path (Split-Path $target) (".tokpulse-update-test-" + [guid]::NewGuid().ToString('N'))
$stage = Join-Path $container 'New'
$backup = Join-Path $container 'Previous'
New-Item -ItemType Directory -Force $stage | Out-Null
Copy-Item "$target\*" $stage -Recurse -Force
Expand-Archive $package $stage -Force
$helper = Join-Path $work 'tokpulse-updater.exe'
Copy-Item (Join-Path $target 'tokpulse-cli.exe') $helper -Force
$app = Start-Process $AppPath -PassThru
$plan = @{ Version=$Version; Target=$target; Staged=$stage; Backup=$backup; Workspace=$work; ParentPid=$app.Id }
$planPath = Join-Path $work 'plan.json'
[IO.File]::WriteAllText($planPath, ($plan | ConvertTo-Json), (New-Object Text.UTF8Encoding($false)))
$runner = $null
try {
  $runner = Start-Process $helper -ArgumentList @('apply-update', '--plan', "`"$planPath`"") -PassThru
  $deadline = (Get-Date).AddSeconds(45)
  while (-not (Test-Path (Join-Path $work 'helper-ready'))) {
    if ($runner.HasExited -or (Get-Date) -gt $deadline) { throw 'Updater did not become ready' }
    Start-Sleep -Milliseconds 100
  }
  if ($app.HasExited) { throw 'Original app exited before update handoff' }
  Stop-Process -Id $app.Id -Force
  if (-not $runner.WaitForExit(90000)) { throw 'Updater timed out' }
  if ($runner.ExitCode -ne 0) { throw "Updater failed: $(Get-Content (Join-Path $work 'error.txt') -Raw)" }
  $restarted = Get-Process TokPulse -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $AppPath -and $_.Id -ne $app.Id }
  if (-not $restarted) { throw 'Updated app did not restart' }
  if (-not (Test-Path (Join-Path $target 'unins000.exe'))) { throw 'Installed uninstaller was lost' }
  'PASS: detached updater installed package and restarted app' | Set-Content (Join-Path $work 'result.txt')
} finally {
  Get-Process TokPulse -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $AppPath } | Stop-Process -Force
  if ($runner -and -not $runner.HasExited) { Stop-Process -Id $runner.Id -Force }
}
