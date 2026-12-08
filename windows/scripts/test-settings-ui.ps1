# Runs against the packaged application on an otherwise clean Windows CI desktop.
param(
  [Parameter(Mandatory = $true)][string]$AppPath,
  [string]$OutputDirectory = "dist\settings-ui"
)
$ErrorActionPreference = "Stop"
if ($env:GITHUB_ACTIONS -ne "true") { throw "Run this smoke test on an isolated GitHub Actions Windows runner." }
$AppPath = (Resolve-Path $AppPath).Path
$null = New-Item -ItemType Directory -Force $OutputDirectory
$OutputDirectory = (Resolve-Path $OutputDirectory).Path
Start-Transcript -Path (Join-Path $OutputDirectory "test.log") -Force
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes, WindowsBase, System.Drawing
Add-Type -ReferencedAssemblies System.Drawing -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using System.Text;
public static class SettingsUiNative {
  public delegate bool EnumProc(IntPtr window, IntPtr parameter);
  [StructLayout(LayoutKind.Sequential)] public struct Rect { public int Left, Top, Right, Bottom; }
  public class Info {
    public long Handle; public string Title; public string ClassName; public bool Visible;
    public int X, Y, Width, Height;
  }
  [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc callback, IntPtr parameter);
  [DllImport("user32.dll")] static extern bool EnumChildWindows(IntPtr parent, EnumProc callback, IntPtr parameter);
  [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr window, out uint processId);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr window, StringBuilder text, int size);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassName(IntPtr window, StringBuilder text, int size);
  [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr window);
  [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr window, out Rect rect);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern bool PostMessage(IntPtr window, uint message, IntPtr wParam, IntPtr lParam);
  [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
  [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr window, IntPtr after, int x, int y, int width, int height, uint flags);
  [DllImport("user32.dll")] public static extern void mouse_event(uint flags, uint x, uint y, uint data, UIntPtr extra);
  static Info Describe(IntPtr window) {
    var title = new StringBuilder(512); var cls = new StringBuilder(256); Rect rect;
    GetWindowText(window, title, title.Capacity); GetClassName(window, cls, cls.Capacity); GetWindowRect(window, out rect);
    return new Info { Handle = window.ToInt64(), Title = title.ToString(), ClassName = cls.ToString(), Visible = IsWindowVisible(window),
      X = rect.Left, Y = rect.Top, Width = rect.Right - rect.Left, Height = rect.Bottom - rect.Top };
  }
  public static Info[] Windows(int processId) {
    var result = new List<Info>();
    EnumWindows(delegate(IntPtr window, IntPtr parameter) {
      uint owner; GetWindowThreadProcessId(window, out owner);
      if (owner == processId) {
        result.Add(Describe(window));
        EnumChildWindows(window, delegate(IntPtr child, IntPtr unused) { result.Add(Describe(child)); return true; }, IntPtr.Zero);
      }
      return true;
    }, IntPtr.Zero);
    return result.ToArray();
  }
  public static int Capture(long handle, string path) {
    Rect rect; GetWindowRect(new IntPtr(handle), out rect);
    using (var bitmap = new Bitmap(rect.Right - rect.Left, rect.Bottom - rect.Top)) {
      using (var graphics = Graphics.FromImage(bitmap)) {
        graphics.CopyFromScreen(rect.Left, rect.Top, 0, 0, bitmap.Size);
      }
      bitmap.Save(path, ImageFormat.Png);
      var colors = new HashSet<int>();
      // Exclude window borders and title bar: a title alone must not pass the render check.
      for (int y = 50; y < bitmap.Height - 15; y += 3)
        for (int x = 15; x < bitmap.Width - 15; x += 3) colors.Add(bitmap.GetPixel(x, y).ToArgb());
      return colors.Count;
    }
  }
}
'@
$appProcess = $null
function Wait-For([scriptblock]$Condition, [string]$Description) {
  for ($i = 0; $i -lt 40; $i++) {
    if ($appProcess.HasExited) { throw "TOKPULSE exited with code $($appProcess.ExitCode) while waiting for $Description" }
    try { $result = & $Condition } catch { $result = $null; Write-Host "Waiting for $Description : $_" }
    if ($result) { return $result }
    Start-Sleep -Milliseconds 500
  }
  throw "Timed out waiting for $Description"
}
function Get-Elements($Window) {
  $root = [System.Windows.Automation.AutomationElement]::FromHandle([IntPtr]$Window.Handle)
  return $root.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition)
}
function Save-State([string]$Name, $Window) {
  if ($appProcess.HasExited) { throw "TOKPULSE exited with code $($appProcess.ExitCode) before capturing $Name" }
  [SettingsUiNative]::Windows($appProcess.Id) | ConvertTo-Json -Depth 5 | Set-Content -Encoding UTF8 (Join-Path $OutputDirectory "$Name-windows.json")
  if ($null -eq $Window) { return }
  $colorCount = [SettingsUiNative]::Capture($Window.Handle, (Join-Path $OutputDirectory "$Name.png"))
  try { $elements = Get-Elements $Window } catch { $elements = @(); Write-Host "Cannot inspect $Name accessibility tree: $_" }
  $tree = @(foreach ($element in $elements) {
    try {
      $c = $element.Current
      [PSCustomObject]@{ Name = $c.Name; AutomationId = $c.AutomationId; Type = $c.ControlType.ProgrammaticName;
        HelpText = $c.HelpText; Offscreen = $c.IsOffscreen; Bounds = $c.BoundingRectangle.ToString() }
    } catch { }
  })
  $tree | ConvertTo-Json -Depth 5 | Set-Content -Encoding UTF8 (Join-Path $OutputDirectory "$Name-tree.json")
  Write-Host "$Name : $($tree.Count) UI Automation elements, $colorCount client-area colors"
  return $colorCount
}
function Get-Gear($Window) {
  $buttons = @()
  foreach ($element in (Get-Elements $Window)) {
    $c = $element.Current
    if ($c.ControlType -eq [System.Windows.Automation.ControlType]::Button -and
        ($c.Name -eq "设置" -or $c.Name -eq [string][char]0xE713 -or $c.HelpText -eq "设置")) { return $element }
    if ($c.ControlType -eq [System.Windows.Automation.ControlType]::Button -and -not $c.IsOffscreen) { $buttons += $element }
  }
  # Older releases did not give FontIcon buttons an automation name. The settings
  # button is the last button at the bottom right of the fixed panel footer.
  if ($buttons.Count -gt 0) {
    return $buttons | Sort-Object @{ Expression = { $_.Current.BoundingRectangle.Bottom }; Descending = $true }, @{ Expression = { $_.Current.BoundingRectangle.Right }; Descending = $true } | Select-Object -First 1
  }
  return $null
}
function Open-Settings {
  $pet = Wait-For { [SettingsUiNative]::Windows($appProcess.Id) | Where-Object { $_.ClassName -eq "TokPulse.PetWindow" -and $_.Visible } | Select-Object -First 1 } "pet window"
  $null = [SettingsUiNative]::PostMessage([IntPtr]$pet.Handle, 0x0201, [IntPtr]1, [IntPtr]0)
  $null = [SettingsUiNative]::PostMessage([IntPtr]$pet.Handle, 0x0202, [IntPtr]0, [IntPtr]0)
  $panel = Wait-For { [SettingsUiNative]::Windows($appProcess.Id) | Where-Object { $_.ClassName -eq "WinUIDesktopWin32WindowClass" -and $_.Visible -and $_.Title -eq "TOKPULSE" } | Select-Object -First 1 } "health panel"
  Start-Sleep -Seconds 2
  $null = Save-State "panel" $panel
  $gear = Wait-For { Get-Gear $panel } "settings button"
  $bounds = $gear.Current.BoundingRectangle
  Write-Host "Clicking settings button at $bounds"
  $null = [SettingsUiNative]::SetCursorPos([int]($bounds.X + $bounds.Width / 2), [int]($bounds.Y + $bounds.Height / 2))
  [SettingsUiNative]::mouse_event(0x0002, 0, 0, 0, [UIntPtr]::Zero)
  [SettingsUiNative]::mouse_event(0x0004, 0, 0, 0, [UIntPtr]::Zero)
  return Wait-For { [SettingsUiNative]::Windows($appProcess.Id) | Where-Object { $_.Visible -and $_.Title -eq "TOKPULSE 设置" } | Select-Object -First 1 } "settings window"
}
try {
  if (Get-Process TokPulse -ErrorAction SilentlyContinue) { throw "Another TOKPULSE instance is already running." }
  # The hosted runner's console covers the screen. Keep fullscreen detection from
  # intentionally hiding the pet when focus returns to that console after close.
  $dataDirectory = Join-Path $env:LOCALAPPDATA 'TOKPULSE'
  $null = New-Item -ItemType Directory -Force $dataDirectory
  '{"hideInFullscreen":false}' | Set-Content -Encoding UTF8 (Join-Path $dataDirectory 'settings.json')
  $assembly = [Reflection.AssemblyName]::GetAssemblyName((Join-Path (Split-Path $AppPath) "TokPulse.dll"))
  Write-Host "Testing $AppPath version $($assembly.Version)"
  $appProcess = Start-Process -FilePath $AppPath -PassThru
  foreach ($attempt in 1..2) {
    $settings = Open-Settings
    Write-Host "Settings window found: $($settings.Handle), attempt $attempt"
    # Fit the window on the hosted runner's small desktop before taking a screenshot.
    $null = [SettingsUiNative]::SetWindowPos([IntPtr]$settings.Handle, [IntPtr]0, 10, 10, 560, 600, 0x0004)
    Start-Sleep -Seconds 3
    $colors = Save-State "settings-$attempt" $settings
    $heading = @(Get-Elements $settings | Where-Object { $_.Current.Name -eq "健康状态" -and -not $_.Current.IsOffscreen })
    if ($heading.Count -eq 0 -or $colors -lt 16) { throw "Settings window did not render its form (heading count $($heading.Count), client colors $colors)." }
    $null = [SettingsUiNative]::PostMessage([IntPtr]$settings.Handle, 0x0010, [IntPtr]0, [IntPtr]0)
    $null = Wait-For { -not ([SettingsUiNative]::Windows($appProcess.Id) | Where-Object { $_.Visible -and $_.Title -eq "TOKPULSE 设置" }) } "settings window to close"
    Start-Sleep -Milliseconds 500
  }
  if ($appProcess.HasExited) { throw "TOKPULSE exited after closing settings" }
  Write-Host "PASS: packaged TOKPULSE rendered its settings on both initial open and reopen."
} finally {
  if ($null -ne $appProcess) {
    if ($appProcess.HasExited) { Write-Host "App exited with code $($appProcess.ExitCode)" }
    else { Write-Host "App is still running" }
    [SettingsUiNative]::Windows($appProcess.Id) | ConvertTo-Json -Depth 5 | Set-Content -Encoding UTF8 (Join-Path $OutputDirectory "final-windows.json")
    if (-not $appProcess.HasExited) { Stop-Process -Id $appProcess.Id -Force }
  }
  $errorLog = Join-Path $env:LOCALAPPDATA "TOKPULSE\settings-error.log"
  if (Test-Path $errorLog) { Copy-Item $errorLog $OutputDirectory }
  $uiErrorLog = Join-Path $env:LOCALAPPDATA "TOKPULSE\ui-error.log"
  if (Test-Path $uiErrorLog) { Copy-Item $uiErrorLog $OutputDirectory }
  Get-WinEvent -FilterHashtable @{ LogName = 'Application'; StartTime = (Get-Date).AddMinutes(-4) } -ErrorAction SilentlyContinue |
    Where-Object { $_.ProviderName -in '.NET Runtime', 'Application Error', 'Windows Error Reporting' } |
    Format-List TimeCreated, ProviderName, Message | Out-File (Join-Path $OutputDirectory 'events.txt') -Encoding UTF8
  Stop-Transcript
}
