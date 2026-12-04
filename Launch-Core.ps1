<#
    Rockstar Games Launcher -> Steam auto-launch engine
    github.com/theantipopau/gta5-rockstar-steam-launcher
    Created by Matt Hurley - matthurley.dev

    This file is NOT meant to be pointed at directly from Steam. It's shared logic used
    by the small per-game wrapper scripts (LaunchGTAV.ps1, LaunchRDR2.ps1, etc.), which
    set $GameProcessName and $TemplateImageName before dot-sourcing this file. To add
    support for another Rockstar title, copy one of the wrapper scripts and change those
    two values -- see the README.
#>

$scriptDir = $PSScriptRoot
$logFile = Join-Path $scriptDir "launch_log.txt"
$scriptVersion = "2.0.1"

function Log($msg) {
    try {
        "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff')  $msg" | Out-File -FilePath $logFile -Append -Encoding utf8
    } catch {
        # if we can't even write the log, there's nothing more we can do about it
    }
}

Log "=== Script started (gta5-rockstar-steam-launcher / Launch-Core.ps1, Version $scriptVersion) ==="

if ([string]::IsNullOrWhiteSpace($GameProcessName)) {
    Log "FATAL: `$GameProcessName was not set by the wrapper script that dot-sourced this file. Nothing to do."
    exit 1
}
if ([string]::IsNullOrWhiteSpace($TemplateImageName)) {
    Log "FATAL: `$TemplateImageName was not set by the wrapper script that dot-sourced this file. Nothing to do."
    exit 1
}

Log "GameProcessName = $GameProcessName"
Log "TemplateImageName = $TemplateImageName"

$launcherExe = "C:\Program Files\Rockstar Games\Launcher\Launcher.exe"
$templatePath = Join-Path $scriptDir $TemplateImageName

# Everything from here on is wrapped so that ANY unexpected failure gets logged with full
# detail instead of the window just flashing closed with no trace of what happened.
try {

if (-not (Test-Path $launcherExe)) {
    Log "FATAL: Rockstar Games Launcher not found at '$launcherExe'. If it's installed somewhere"
    Log "else, edit `$launcherExe near the top of Launch-Core.ps1."
    exit 1
}

Add-Type @"
using System;
using System.Runtime.InteropServices;
public struct RECT { public int Left; public int Top; public int Right; public int Bottom; }
public class Win32Auto {
    [DllImport("user32.dll")]
    public static extern bool SetForegroundWindow(IntPtr hWnd);
    [DllImport("user32.dll")]
    public static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);
    [DllImport("user32.dll")]
    public static extern bool SetCursorPos(int X, int Y);
    [DllImport("user32.dll")]
    public static extern void mouse_event(uint dwFlags, uint dx, uint dy, uint dwData, UIntPtr dwExtraInfo);
    [DllImport("user32.dll")]
    public static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);
    [DllImport("user32.dll")]
    public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);
    [DllImport("user32.dll")]
    public static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll")]
    public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll", CharSet = CharSet.Auto)]
    public static extern int GetWindowText(IntPtr hWnd, System.Text.StringBuilder lpString, int nMaxCount);
    [DllImport("user32.dll")]
    public static extern int GetWindowTextLength(IntPtr hWnd);
    [DllImport("user32.dll")]
    public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")]
    public static extern bool IsIconic(IntPtr hWnd);
    public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);
}
public static class ImageMatcher {
    // Searches template t inside screen capture s (both as ARGB pixels).
    // Returns { x, y, mean difference * 100 } of the best position; x = -1 if nothing comes close.
    public static int[] Find(int[] s, int sw, int sh, int[] t, int tw, int th) {
        int n = ((tw + 1) / 2) * ((th + 1) / 2);
        long best = 60L * n;
        int bx = -1, by = -1;
        for (int y = 0; y <= sh - th; y++) {
            for (int x = 0; x <= sw - tw; x++) {
                long sum = 0;
                for (int ty = 0; ty < th && sum < best; ty += 2) {
                    for (int tx = 0; tx < tw; tx += 2) {
                        int a = s[(y + ty) * sw + x + tx];
                        int b = t[ty * tw + tx];
                        sum += Math.Abs(((a >> 16) & 255) - ((b >> 16) & 255))
                             + Math.Abs(((a >> 8) & 255) - ((b >> 8) & 255))
                             + Math.Abs((a & 255) - (b & 255));
                        if (sum >= best) break;
                    }
                }
                if (sum < best) { best = sum; bx = x; by = y; }
            }
        }
        return new int[] { bx, by, (int)(best * 100 / n) };
    }
}
"@
# Without this, Windows reports virtualized coordinates when display scaling is above 100%
[Win32Auto]::SetProcessDPIAware() | Out-Null
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes

function Try-ClickPlayViaUIA($hwnd) {
    try {
        $root = [System.Windows.Automation.AutomationElement]::FromHandle($hwnd)
        if (-not $root) { Log "UIA: could not get root element"; return $false }
        $condition = New-Object System.Windows.Automation.PropertyCondition(
            [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
            [System.Windows.Automation.ControlType]::Button
        )
        $buttons = $root.FindAll([System.Windows.Automation.TreeScope]::Descendants, $condition)
        Log "UIA: found $($buttons.Count) button(s)"
        foreach ($btn in $buttons) {
            if ($btn.Current.Name.Trim() -ieq "PLAY") {
                Log "UIA: exact match on 'PLAY', invoking"
                $pattern = $btn.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern)
                $pattern.Invoke()
                return $true
            }
        }
        Log "UIA: no exact 'PLAY' button match found"
    } catch {
        Log "UIA: exception - $($_.Exception.Message)"
    }
    return $false
}

# Reads all pixels of a bitmap into an int array (much faster than GetPixel)
function Get-Pixels($bitmap) {
    $area = New-Object System.Drawing.Rectangle 0, 0, $bitmap.Width, $bitmap.Height
    $data = $bitmap.LockBits($area, [System.Drawing.Imaging.ImageLockMode]::ReadOnly, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $pixels = New-Object int[] ($bitmap.Width * $bitmap.Height)
    [System.Runtime.InteropServices.Marshal]::Copy($data.Scan0, $pixels, 0, $pixels.Length)
    $bitmap.UnlockBits($data)
    return ,$pixels
}

# Searches ONLY within the given screen rectangle (never the whole desktop) for the template image.
function Find-TemplateInRect($templatePath, $rect, $maxDifference = 15) {
    if (-not (Test-Path $templatePath)) { Log "Template image not found: $templatePath"; return $null }
    $template = [System.Drawing.Bitmap]::FromFile($templatePath)
    $tw = $template.Width
    $th = $template.Height

    $rectW = $rect.Right - $rect.Left
    $rectH = $rect.Bottom - $rect.Top
    if ($tw -ge $rectW -or $th -ge $rectH) {
        Log "Template (${tw}x${th}) is not smaller than the window (${rectW}x${rectH})"
        $template.Dispose(); return $null
    }

    $capture = New-Object System.Drawing.Bitmap $rectW, $rectH
    $g = [System.Drawing.Graphics]::FromImage($capture)
    $g.CopyFromScreen($rect.Left, $rect.Top, 0, 0, $capture.Size)
    $g.Dispose()

    $result = [ImageMatcher]::Find((Get-Pixels $capture), $rectW, $rectH, (Get-Pixels $template), $tw, $th)
    $score = $result[2] / 100

    $found = $null
    if ($result[0] -ge 0 -and $score -le $maxDifference) {
        $found = New-Object System.Drawing.Point (($rect.Left + $result[0] + [int]($tw / 2)), ($rect.Top + $result[1] + [int]($th / 2)))
        Log "Image match: difference $score (allowed $maxDifference)"
    } else {
        Log "Image match: nothing good enough (best difference $score, allowed $maxDifference)"
        # for troubleshooting: save the searched launcher window area only
        $capture.Save((Join-Path $scriptDir "debug_launcher.png"), [System.Drawing.Imaging.ImageFormat]::Png)
    }

    $template.Dispose()
    $capture.Dispose()
    return $found
}

function Click-At($x, $y) {
    [Win32Auto]::SetCursorPos($x, $y)
    Start-Sleep -Milliseconds 150
    [Win32Auto]::mouse_event(0x0002, 0, 0, 0, [UIntPtr]::Zero) # left down
    Start-Sleep -Milliseconds 80
    [Win32Auto]::mouse_event(0x0004, 0, 0, 0, [UIntPtr]::Zero) # left up
}

# Finds the visible launcher window. The title alone is not enough (browser tabs etc. can
# contain it), so the window must also belong to a Rockstar process.
$script:ignoredWindows = @{}
function Find-LauncherWindow {
    $script:foundHwnd = [IntPtr]::Zero
    $callback = [Win32Auto+EnumWindowsProc]{
        param($hWnd, $lParam)
        if ([Win32Auto]::IsWindowVisible($hWnd)) {
            $len = [Win32Auto]::GetWindowTextLength($hWnd)
            if ($len -gt 0) {
                $sb = New-Object System.Text.StringBuilder ($len + 1)
                [Win32Auto]::GetWindowText($hWnd, $sb, $sb.Capacity) | Out-Null
                if ($sb.ToString() -like "*Rockstar Games Launcher*") {
                    [uint32]$procId = 0
                    [Win32Auto]::GetWindowThreadProcessId($hWnd, [ref]$procId) | Out-Null
                    $proc = Get-Process -Id ([int]$procId) -ErrorAction SilentlyContinue
                    if ($proc -and ($proc.ProcessName -eq "Launcher" -or $proc.Path -like "C:\Program Files\Rockstar Games\*")) {
                        $script:foundHwnd = $hWnd
                        return $false
                    }
                    if (-not $script:ignoredWindows.ContainsKey("$hWnd")) {
                        $script:ignoredWindows["$hWnd"] = $true
                        Log "Ignoring foreign window of process '$($proc.ProcessName)': $($sb.ToString())"
                    }
                }
            }
        }
        return $true
    }
    [Win32Auto]::EnumWindows($callback, [IntPtr]::Zero) | Out-Null
    return $script:foundHwnd
}

function Minimize-SteamWindows {
    $steamProcs = Get-Process -Name "steam" -ErrorAction SilentlyContinue
    if (-not $steamProcs) { return }
    $script:steamPids = $steamProcs | ForEach-Object { $_.Id }
    $callback = [Win32Auto+EnumWindowsProc]{
        param($hWnd, $lParam)
        $procId = 0
        [Win32Auto]::GetWindowThreadProcessId($hWnd, [ref]$procId) | Out-Null
        if ($script:steamPids -contains $procId -and [Win32Auto]::IsWindowVisible($hWnd)) {
            [Win32Auto]::ShowWindow($hWnd, 6) # SW_MINIMIZE
        }
        return $true
    }
    [Win32Auto]::EnumWindows($callback, [IntPtr]::Zero) | Out-Null
}

# 1. Launch Rockstar Games Launcher
Log "Launching Rockstar Games Launcher..."
Start-Process -FilePath $launcherExe

# 2. Wait for its window to appear (by title and process, not Process.MainWindowHandle -- unreliable for CEF apps)
$deadline = (Get-Date).AddSeconds(60)
$hwnd = [IntPtr]::Zero
while ((Get-Date) -lt $deadline) {
    $hwnd = Find-LauncherWindow
    if ($hwnd -ne [IntPtr]::Zero) { break }
    Start-Sleep -Milliseconds 500
}

if ($hwnd -ne [IntPtr]::Zero) {
    Log "Launcher window found (HWND $hwnd)"
    Start-Sleep -Seconds 10

    # re-find the window fresh right before interacting -- it may have been replaced by a new
    # window as the CEF UI finished loading during the wait above
    $liveHwnd = Find-LauncherWindow
    if ($liveHwnd -eq [IntPtr]::Zero) { $liveHwnd = $hwnd }
    Log "Using live HWND: $liveHwnd"

    $clicked = Try-ClickPlayViaUIA($liveHwnd)

    # Keep searching for the button for up to 60 seconds. No blind fallback click.
    $searchEnd = (Get-Date).AddSeconds(60)
    while (-not $clicked -and (Get-Date) -lt $searchEnd) {
        $current = Find-LauncherWindow
        if ($current -ne [IntPtr]::Zero) { $liveHwnd = $current }
        if ([Win32Auto]::IsIconic($liveHwnd)) { [Win32Auto]::ShowWindow($liveHwnd, 9) | Out-Null } # SW_RESTORE
        [Win32Auto]::SetForegroundWindow($liveHwnd) | Out-Null
        Start-Sleep -Milliseconds 500

        $rect = New-Object RECT
        $gotRect = [Win32Auto]::GetWindowRect($liveHwnd, [ref]$rect)
        Log "GetWindowRect returned $gotRect -- L=$($rect.Left) T=$($rect.Top) R=$($rect.Right) B=$($rect.Bottom)"
        if ($gotRect) {
            $point = Find-TemplateInRect $templatePath $rect
            if ($point) {
                Log "Play button image matched at ($($point.X), $($point.Y)), clicking"
                Click-At $point.X $point.Y
                $clicked = $true
            }
        }
        if (-not $clicked) { Start-Sleep -Seconds 2 }
    }
    if (-not $clicked) { Log "PLAY button not found -- not clicking anything. Click PLAY manually." }
} else {
    Log "Launcher window never appeared within 60s"
}

# 3. Wait for the real game process to appear (up to 3 minutes)
Log "Waiting for $GameProcessName to appear..."
$deadline = (Get-Date).AddSeconds(180)
$gameProc = $null
while ((Get-Date) -lt $deadline) {
    $gameProc = Get-Process -Name $GameProcessName -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($gameProc) { break }
    Start-Sleep -Seconds 1
}
if ($gameProc) {
    Log "$GameProcessName detected (PID $($gameProc.Id))"
} else {
    Log "$GameProcessName never appeared within 180s -- check that `$GameProcessName in the wrapper"
    Log "script matches the ACTUAL running process name (Task Manager > Details tab, while the"
    Log "game is running, without the .exe extension)."
}

# 4. Bring the game to the front and get Big Picture out of the way (it won't auto-hide since it
#    doesn't recognize this process as "its" game), then wait for exit so Steam's "Playing" status
#    stays accurate for the whole session
if ($gameProc) {
    Start-Sleep -Seconds 3
    $gameProc.Refresh()
    Log "Minimizing Steam windows and foregrounding game (game HWND: $($gameProc.MainWindowHandle))"
    Minimize-SteamWindows
    if ($gameProc.MainWindowHandle -ne 0) {
        [Win32Auto]::SetForegroundWindow($gameProc.MainWindowHandle)
    }
    $gameProc.WaitForExit()
    Log "$GameProcessName exited"
}

# 5. Clean up leftover Epic/Rockstar helper processes -- only if the game actually ran
if ($gameProc) {
    Start-Sleep -Seconds 30   # give cloud saves time to sync
    taskkill /F /IM EpicWebHelper.exe /T 2>$null
    taskkill /F /IM EOSOverlayRenderer-Win64-Shipping.exe 2>$null
    taskkill /F /IM EOSOverlayRenderer-Win32-Shipping.exe 2>$null
    Get-Process -Name "Launcher" -ErrorAction SilentlyContinue |
        Where-Object { $_.Path -eq $launcherExe } |
        Stop-Process -Force -ErrorAction SilentlyContinue
}
Log "=== Script finished normally ==="

} catch {
    Log "=== UNHANDLED ERROR: $($_.Exception.GetType().FullName): $($_.Exception.Message) ==="
    Log "At: $($_.InvocationInfo.PositionMessage)"
    Log "Stack trace:`n$($_.ScriptStackTrace)"
    exit 1
}
