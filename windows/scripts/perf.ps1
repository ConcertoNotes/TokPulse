# Measures TOKPULSE resident memory for the WHOLE process tree (TokPulse.exe + any children such as
# short-lived claude / codex calls) and idle CPU. Prints measured values only.
param([string]$Exe = "$PSScriptRoot\..\dist\TokPulse\TokPulse.exe", [int]$IdleSeconds = 60)
Get-Process TokPulse -ErrorAction SilentlyContinue | Stop-Process -Force
$p = Start-Process $Exe -PassThru
function Tree($id) {
  $all = Get-CimInstance Win32_Process
  $ids = @($id); $q = @($id)
  while ($q.Count) { $c = $q[0]; $q = $q[1..($q.Count)]; $kids = $all | Where-Object ParentProcessId -eq $c | ForEach-Object ProcessId; $ids += $kids; $q += $kids }
  $ids | ForEach-Object { Get-Process -Id $_ -ErrorAction SilentlyContinue }
}
function Sample($label) {
  $procs = Tree $p.Id
  $ws = ($procs | Measure-Object WorkingSet64 -Sum).Sum / 1MB
  $priv = ($procs | Measure-Object PrivateMemorySize64 -Sum).Sum / 1MB
  "{0,-34} workingSet={1,6:N1} MB  private={2,6:N1} MB  processes={3}" -f $label, $ws, $priv, $procs.Count
}
Start-Sleep 20; Sample "idle (panel hidden)"
$cpu0 = (Get-Process -Id $p.Id).TotalProcessorTime
Start-Sleep $IdleSeconds
$cpu1 = (Get-Process -Id $p.Id).TotalProcessorTime
"CPU over {0}s idle: {1:N2} s" -f $IdleSeconds, ($cpu1 - $cpu0).TotalSeconds
Write-Host "Now click the pet to open the panel, then press Enter"; [void](Read-Host); Sample "panel open"
Write-Host "Close the panel (Esc), wait 5 s, then press Enter"; [void](Read-Host); Sample "panel closed"
