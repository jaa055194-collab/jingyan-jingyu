# R3/D1 互开证据：真实应用窗口捕获与对话框枚举的 Win32 辅助。
# 仅供 tool/interop/*.ps1 点源使用；不修改任何样件。
Add-Type -AssemblyName System.Windows.Forms, System.Drawing

if (-not ('Win32Interop' -as [type])) {
  Add-Type @"
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

public class Win32Interop {
  public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr hWnd, StringBuilder sb, int max);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetClassNameW(IntPtr hWnd, StringBuilder sb, int max);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern bool BringWindowToTop(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);
  [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr hWnd, IntPtr hdcBlt, uint nFlags);
  [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndAfter, int X, int Y, int cx, int cy, uint flags);
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }

  public static List<string> ListWindows(uint targetPid) {
    var list = new List<string>();
    EnumWindows(delegate(IntPtr hWnd, IntPtr lParam) {
      uint pid;
      GetWindowThreadProcessId(hWnd, out pid);
      if (targetPid != 0 && pid != targetPid) return true;
      var sb = new StringBuilder(512);
      GetWindowTextW(hWnd, sb, 512);
      var cb = new StringBuilder(256);
      GetClassNameW(hWnd, cb, 256);
      list.Add(hWnd.ToInt64() + "|" + pid + "|" + cb.ToString() + "|" + sb.ToString() + "|" + IsWindowVisible(hWnd));
      return true;
    }, IntPtr.Zero);
    return list;
  }
}
"@
}

function Get-AppWindows {
  param([int]$ProcessId = 0)
  $rows = @()
  foreach ($line in [Win32Interop]::ListWindows([uint32]$ProcessId)) {
    $parts = $line -split '\|', 5
    $rows += [pscustomobject]@{
      hwnd    = [int64]$parts[0]
      pid     = [int]$parts[1]
      class   = $parts[2]
      title   = $parts[3]
      visible = [bool]::Parse($parts[4])
    }
  }
  return $rows
}

function Get-AppDialogs {
  param([int]$ProcessId)
  return @(Get-AppWindows -ProcessId $ProcessId | Where-Object { $_.class -eq '#32770' -and $_.visible })
}

function Show-AppWindow {
  param(
    [IntPtr]$Hwnd,
    [int]$X = 40,
    [int]$Y = 30,
    [int]$Width = 1500,
    [int]$Height = 950
  )
  [Win32Interop]::ShowWindow($Hwnd, 9) | Out-Null       # SW_RESTORE
  [Win32Interop]::SetWindowPos($Hwnd, [IntPtr]::Zero, $X, $Y, $Width, $Height, 0x0040) | Out-Null
  [Win32Interop]::BringWindowToTop($Hwnd) | Out-Null
  [Win32Interop]::SetForegroundWindow($Hwnd) | Out-Null
  Start-Sleep -Milliseconds 800
}

function Capture-AppWindow {
  <#
    用 PrintWindow(PW_RENDERFULLCONTENT) 抓取真实应用窗口自身的渲染内容，
    不受其他置顶窗口遮挡；返回元数据（含窗口矩形与字节数）。
  #>
  param(
    [IntPtr]$Hwnd,
    [string]$OutFile,
    [int]$WaitMs = 1200
  )
  Start-Sleep -Milliseconds $WaitMs
  $r = New-Object Win32Interop+RECT
  [Win32Interop]::GetWindowRect($Hwnd, [ref]$r) | Out-Null
  $w = $r.Right - $r.Left
  $h = $r.Bottom - $r.Top
  if ($w -le 0 -or $h -le 0) { throw "窗口矩形无效: $w x $h" }
  $bmp = New-Object System.Drawing.Bitmap($w, $h)
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  $hdc = $g.GetHdc()
  $ok = [Win32Interop]::PrintWindow($Hwnd, $hdc, 2)
  $g.ReleaseHdc($hdc)
  $g.Dispose()
  $dir = Split-Path $OutFile -Parent
  if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
  $bmp.Save($OutFile, [System.Drawing.Imaging.ImageFormat]::Png)
  $bmp.Dispose()
  return [pscustomobject]@{
    file      = $OutFile
    method    = 'PrintWindow(PW_RENDERFULLCONTENT=2)'
    ok        = [bool]$ok
    width     = $w
    height    = $h
    rect      = "$($r.Left),$($r.Top),$($r.Right),$($r.Bottom)"
    bytes     = (Get-Item $OutFile).Length
    timestamp = (Get-Date).ToString('o')
  }
}

function Write-JsonFile {
  <# 写 UTF-8（无 BOM）JSON，避免 Windows PowerShell 5.1 的 Out-File -Encoding utf8 写出 BOM。 #>
  param([string]$Path, [object]$Value, [int]$Depth = 12)
  $json = $Value | ConvertTo-Json -Depth $Depth
  $dir = Split-Path $Path -Parent
  if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
  [System.IO.File]::WriteAllText($Path, $json, (New-Object System.Text.UTF8Encoding($false)))
}

function Escape-WordText {
  param([string]$Text)
  if ($null -eq $Text) { return '' }
  return ($Text -replace "`r", '<CR>' -replace "`n", '<LF>' -replace "`v", '<VT>' -replace "`t", '<TAB>')
}
