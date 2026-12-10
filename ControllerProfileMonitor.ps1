#Requires -Version 5.1
<#
  ControllerProfileMonitor.ps1
  Dynamic System Tray application for managing custom hardware & game controller profiles.
  - Manager window (tray double-click or 'Open Manager...'): Profiles, Devices, Audio, Mic Hotkeys, Tweaks and Log
    tabs. Slow scans run in the background with progress bars.
  - Controller order: a profile can re-enable its controllers one by one in a set order when it activates, which
    sets the order games and joy.cpl number them in.
  - Per-profile performance options while active: power plan, USB selective suspend off, mouse acceleration off,
    DNS flush, trigger program priority, and apps to close (restarted afterwards). All put back when it ends.
  - System-wide tweaks (Tweaks tab) with backup and revert: Game Mode, Game DVR off, MMCSS games priority, network
    throttling off, Nagle off, USB selective suspend off, mouse acceleration off, Ultimate Performance plan.
  - Import / export profiles, duplicate, reorder, profile change notifications.
  - Controller Test tab: live stick plots, every axis (with range reached and jitter), hats, a button grid that tracks
    which buttons have been tested, report rate, an input event list (optionally with keyboard/mouse keys), and a
    rumble test for Xbox-style controllers. Reads raw HID input, so it works while a game has focus.
  - Create custom named profiles (e.g., Space, Racing, Flight, Arcade).
  - Select specific game controllers by their actual USB/bus-reported product names for any profile.
  - Assign trigger executables (.exe) to automatically activate a profile when launched.
  - Assign optional secondary applications (.exe) to launch when a profile activates and close when it deactivates.
  - Add or remove controllers, trigger executables, secondary apps, or entire profiles dynamically via the tray menu.
  - Toggle any profile manually on-demand from the right-click menu.
  - Optionally set Windows' default audio OUTPUT and INPUT devices per profile. When no trigger exe is running
    and no profile is active, Windows returns to a MAIN DEFAULT output/input that you choose.
  - Mic hotkeys: pick any number of audio inputs (mics, line-in, etc.) and control them with hotkeys in one of three
    modes: Push-to-Talk (muted until held), Push-to-Mute (live until held) or Toggle (each press flips muted/live).
    Unlimited hotkeys (keyboard keys with optional Ctrl/Shift/Alt/Win modifiers, modifier keys on their own, or
    middle/side mouse buttons), plus a 0-1000 ms release delay. Global settings apply by default; each profile can use
    the global settings, its own custom settings (including its own mode), or turn mic hotkeys off.
  - Settings (tray menu > Settings...): Launch at Startup, update checks, automatic installs and log level
    (Disabled / Info / Debug).
  - First run: saves a copy to %LOCALAPPDATA%\SCMonitor, adds a Desktop shortcut and shows a Welcome window
    (Launch at Startup, Check for updates at startup, Install updates automatically).
  - Updates: "Check for Updates..." compares $script:AppVersion (below) with the copy on GitHub. When you publish a
    new copy, bump $script:AppVersion in it so existing installs see the update.
#>

# Bump this before publishing a new release: running copies compare it with the published script to detect updates.
$script:AppVersion  = '6.9.5'
$script:AppName     = 'Controller Profile Monitor'
# Published copy of this script, used by Check for Updates (and as the install source when run via irm | iex).
$script:RepoScriptUrl = 'https://raw.githubusercontent.com/ranalli/Hardware-Profile-Switcher/refs/heads/main/ControllerProfileMonitor.ps1'
$script:IconRepoUrl = 'https://raw.githubusercontent.com/ranalli/Hardware-Profile-Switcher/refs/heads/main/855898.ico'
$script:AppDir      = Join-Path $env:LOCALAPPDATA 'SCMonitor'
$script:LocalPs1    = Join-Path $script:AppDir 'ControllerProfileMonitor.ps1'
$script:ConfigPath  = Join-Path $script:AppDir 'profiles_config.json'
$script:LogPath     = Join-Path $script:AppDir 'service_log.txt'
$script:TaskName    = 'ControllerProfileMonitor'
$script:PollMs      = 3000
$script:DesktopLnk  = Join-Path ([Environment]::GetFolderPath('Desktop')) "$($script:AppName).lnk"

# Audio: also set the "Default Communication Device" role when switching (set $false to leave that role alone)
$script:AudioSetCommunicationsDevice = $true

# Resolve source script path immediately at top-level execution
$script:SourceScriptPath = $null
foreach ($candidate in @(
    $PSCommandPath,
    $MyInvocation.MyCommand.Path,
    $script:MyInvocation.MyCommand.Path
)) {
    if (-not [string]::IsNullOrWhiteSpace($candidate) -and (Test-Path -LiteralPath $candidate)) {
        $script:SourceScriptPath = (Resolve-Path -LiteralPath $candidate).ProviderPath
        break
    }
}

if (-not $script:SourceScriptPath) {
    $cmdLine = [Environment]::CommandLine
    if ($cmdLine -match '(?i)-File\s+(?:"([^"]+\.ps1)"|([^\s]+\.ps1))') {
        $extracted = if ($Matches[1]) { $Matches[1] } else { $Matches[2] }
        if (Test-Path -LiteralPath $extracted) {
            $script:SourceScriptPath = (Resolve-Path -LiteralPath $extracted).ProviderPath
        }
    }
}

$script:CapturedScriptBody = if ($MyInvocation.MyCommand.ScriptBlock) {
    $MyInvocation.MyCommand.ScriptBlock.ToString()
} else {
    $null
}

# ---------- Auto-elevate (required for PnP device toggling & Scheduled Task) ----------
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator
)

if (-not $isAdmin) {
    if ($script:SourceScriptPath -and (Test-Path -LiteralPath $script:SourceScriptPath)) {
        Start-Process powershell.exe -Verb RunAs -ArgumentList @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden',
            '-File', "`"$($script:SourceScriptPath)`""
        )
    } elseif ($script:CapturedScriptBody) {
        if (-not (Test-Path -LiteralPath $script:AppDir)) {
            New-Item -ItemType Directory -Path $script:AppDir -Force | Out-Null
        }
        Set-Content -LiteralPath $script:LocalPs1 -Value $script:CapturedScriptBody -Encoding UTF8
        Start-Process powershell.exe -Verb RunAs -ArgumentList @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden',
            '-File', "`"$($script:LocalPs1)`""
        )
    } else {
        Add-Type -AssemblyName System.Windows.Forms
        [void][System.Windows.Forms.MessageBox]::Show(
            'Please save this script to a .ps1 file and run it again so it can self-elevate.',
            'Elevation Required'
        )
    }
    exit
}

# ---------- Single instance ----------
$script:Mutex = New-Object System.Threading.Mutex($false, 'Local\ControllerProfileMonitor_SingleInstance')
if (-not $script:Mutex.WaitOne(0)) {
    Add-Type -AssemblyName System.Windows.Forms
    [void][System.Windows.Forms.MessageBox]::Show(
        'Controller Profile Monitor is already running (check the system tray).',
        'Controller Profile Monitor'
    )
    exit
}

Add-Type -AssemblyName System.Windows.Forms, System.Drawing
Add-Type -AssemblyName Microsoft.VisualBasic
[System.Windows.Forms.Application]::EnableVisualStyles()

# ---------- Compiled-helper cache ----------
# The C# helpers below are compiled from the source text in this script. Normally that happens on every launch
# (several seconds). With the cache on, the result is kept in %LOCALAPPDATA%\SCMonitor\cache and reused:
#  - each DLL is named after a SHA-256 hash of its C# source, so editing or updating the script rebuilds it;
#  - the DLL's own SHA-256 is stored beside it and checked before every load; a changed file is discarded and rebuilt.
# The source of truth stays in this .ps1. Turn the cache off in Settings to compile in memory every time instead.
$script:TypeCacheDir = Join-Path $script:AppDir 'cache'
$script:UseTypeCache = $true
try {
    if (Test-Path -LiteralPath $script:ConfigPath) {
        $cfgPeek = Get-Content -LiteralPath $script:ConfigPath -Raw -ErrorAction Stop | ConvertFrom-Json
        if ($cfgPeek.Settings -and $null -ne $cfgPeek.Settings.CacheCompiledHelpers) { $script:UseTypeCache = [bool]$cfgPeek.Settings.CacheCompiledHelpers }
    }
} catch { }

function Get-TextSha256([string]$Text) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Text))) -replace '-', '') }
    finally { $sha.Dispose() }
}

# Loads (or builds, then loads) a cached helper DLL. Returns the DLL path, or $null when compiled in memory instead.
# -NoLoad: only make sure the DLL exists (used for helpers that run in a separate process).
function Import-CachedType([string]$Name, [string]$Source, [string[]]$References = @(), [string]$ProbeType = '', [switch]$NoLoad) {
    $compileInMemory = {
        $p = @{ Language = 'CSharp'; IgnoreWarnings = $true; TypeDefinition = $Source; ErrorAction = 'Stop' }
        if ($References.Count) { $p.ReferencedAssemblies = $References }
        Add-Type @p
    }
    if (-not $script:UseTypeCache) { if (-not $NoLoad) { & $compileInMemory }; return $null }
    try {
        $key = (Get-TextSha256 ($Source + '|' + ($References -join ',') + '|' + $PSVersionTable.PSVersion + '|' + [Environment]::Version)).Substring(0, 16)
        if (-not (Test-Path -LiteralPath $script:TypeCacheDir)) { New-Item -ItemType Directory -Path $script:TypeCacheDir -Force | Out-Null }
        $dll = Join-Path $script:TypeCacheDir "$Name-$key.dll"
        $sig = "$dll.sha256"
        $valid = $false
        if ((Test-Path -LiteralPath $dll) -and (Test-Path -LiteralPath $sig)) {
            $valid = ((Get-FileHash -LiteralPath $dll -Algorithm SHA256).Hash -eq (Get-Content -LiteralPath $sig -Raw).Trim())
            if (-not $valid) { Remove-Item -LiteralPath $dll, $sig -Force -ErrorAction SilentlyContinue }
        }
        if (-not $valid) {
            # Old builds of this helper (left by earlier versions of the script)
            Get-ChildItem -LiteralPath $script:TypeCacheDir -Filter "$Name-*.dll*" -ErrorAction SilentlyContinue |
                Where-Object { $_.FullName -ne $dll -and $_.FullName -ne $sig } | Remove-Item -Force -ErrorAction SilentlyContinue
            $p = @{ Language = 'CSharp'; IgnoreWarnings = $true; TypeDefinition = $Source; OutputAssembly = $dll; OutputType = 'Library'; ErrorAction = 'Stop' }
            if ($References.Count) { $p.ReferencedAssemblies = $References }
            Add-Type @p
            Set-Content -LiteralPath $sig -Value (Get-FileHash -LiteralPath $dll -Algorithm SHA256).Hash -Encoding ASCII
        }
        if (-not $NoLoad -and -not ($ProbeType -and ($ProbeType -as [type]))) { Add-Type -LiteralPath $dll -ErrorAction Stop }
        return $dll
    } catch {
        # Any cache problem: fall back to the normal in-memory compile
        if (-not $NoLoad -and -not ($ProbeType -and ($ProbeType -as [type]))) { & $compileInMemory }
        return $null
    }
}

# ---------- Native console hiding ----------
$script:SrcConsole = @'
using System;
using System.Runtime.InteropServices;

public static class Win32Console
{
    [DllImport("kernel32.dll")] static extern IntPtr GetConsoleWindow();
    [DllImport("user32.dll")]   static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    public static void Hide() { IntPtr h = GetConsoleWindow(); if (h != IntPtr.Zero) ShowWindow(h, 0); }
}

// Mouse acceleration ("Enhance pointer precision"): SPI_GETMOUSE / SPI_SETMOUSE take {threshold1, threshold2, acceleration}
public static class Win32Tweaks
{
    [DllImport("user32.dll", SetLastError = true)]
    static extern bool SystemParametersInfo(uint action, uint param, int[] values, uint winIni);

    public static int[] GetMouse()
    {
        int[] v = new int[3];
        if (!SystemParametersInfo(0x0003, 0, v, 0)) return null;
        return v;
    }

    public static bool SetMouse(int threshold1, int threshold2, int accel)
    {
        int[] v = new int[] { threshold1, threshold2, accel };
        return SystemParametersInfo(0x0004, 0, v, 0x01 | 0x02);   // SPIF_UPDATEINIFILE | SPIF_SENDCHANGE
    }
}
'@
Import-CachedType 'Console' $script:SrcConsole @() 'Win32Console' | Out-Null

[Win32Console]::Hide()

# ---------- Native audio endpoint enumeration & default switching (Core Audio + IPolicyConfig) ----------
$script:SrcAudio = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

public class AudioEndpoint
{
    public string Id;
    public string Name;
}

[StructLayout(LayoutKind.Sequential)]
internal struct AudioPropertyKey
{
    public Guid fmtid;
    public uint pid;
}

// Padded so it is large enough for the native PROPVARIANT on both x86 (16 bytes) and x64 (24 bytes)
[StructLayout(LayoutKind.Explicit)]
internal struct AudioPropVariant
{
    [FieldOffset(0)]  public ushort vt;
    [FieldOffset(8)]  public IntPtr pointerValue;
    [FieldOffset(16)] public IntPtr padding;
}

[ComImport, Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
internal interface IAudioMMDeviceEnumerator
{
    [PreserveSig] int EnumAudioEndpoints(int dataFlow, int stateMask, out IAudioMMDeviceCollection devices);
    [PreserveSig] int GetDefaultAudioEndpoint(int dataFlow, int role, out IAudioMMDevice endpoint);
    [PreserveSig] int GetDevice([MarshalAs(UnmanagedType.LPWStr)] string id, out IAudioMMDevice device);
    [PreserveSig] int RegisterEndpointNotificationCallback(IntPtr client);
    [PreserveSig] int UnregisterEndpointNotificationCallback(IntPtr client);
}

[ComImport, Guid("0BD7A1BE-7A1A-44DB-8397-CC5392387B5E"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
internal interface IAudioMMDeviceCollection
{
    [PreserveSig] int GetCount(out int count);
    [PreserveSig] int Item(int index, out IAudioMMDevice device);
}

[ComImport, Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
internal interface IAudioMMDevice
{
    [PreserveSig] int Activate(ref Guid iid, int clsCtx, IntPtr activationParams, [MarshalAs(UnmanagedType.IUnknown)] out object iface);
    [PreserveSig] int OpenPropertyStore(int access, out IAudioPropertyStore properties);
    [PreserveSig] int GetId([MarshalAs(UnmanagedType.LPWStr)] out string id);
    [PreserveSig] int GetState(out int state);
}

[ComImport, Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
internal interface IAudioPropertyStore
{
    [PreserveSig] int GetCount(out int count);
    [PreserveSig] int GetAt(int index, out AudioPropertyKey key);
    [PreserveSig] int GetValue(ref AudioPropertyKey key, out AudioPropVariant value);
}

// Undocumented but long-stable interface used by the Windows Sound control panel.
// Slots 1-10 are placeholders that preserve the vtable layout; only SetDefaultEndpoint is called.
[ComImport, Guid("F8679F50-850A-41CF-9C72-430F290290C8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
internal interface IAudioPolicyConfig
{
    [PreserveSig] int Slot1();
    [PreserveSig] int Slot2();
    [PreserveSig] int Slot3();
    [PreserveSig] int Slot4();
    [PreserveSig] int Slot5();
    [PreserveSig] int Slot6();
    [PreserveSig] int Slot7();
    [PreserveSig] int Slot8();
    [PreserveSig] int Slot9();
    [PreserveSig] int Slot10();
    [PreserveSig] int SetDefaultEndpoint([MarshalAs(UnmanagedType.LPWStr)] string deviceId, int role);
}

// IAudioEndpointVolume - used by push-to-talk to mute / unmute capture endpoints.
[ComImport, Guid("5CDF2C82-841E-4546-9722-0CF74078229A"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
internal interface IAudioEndpointVolumeCtl
{
    [PreserveSig] int RegisterControlChangeNotify(IntPtr notify);
    [PreserveSig] int UnregisterControlChangeNotify(IntPtr notify);
    [PreserveSig] int GetChannelCount(out uint count);
    [PreserveSig] int SetMasterVolumeLevel(float levelDb, ref Guid eventContext);
    [PreserveSig] int SetMasterVolumeLevelScalar(float level, ref Guid eventContext);
    [PreserveSig] int GetMasterVolumeLevel(out float levelDb);
    [PreserveSig] int GetMasterVolumeLevelScalar(out float level);
    [PreserveSig] int SetChannelVolumeLevel(uint channel, float levelDb, ref Guid eventContext);
    [PreserveSig] int SetChannelVolumeLevelScalar(uint channel, float level, ref Guid eventContext);
    [PreserveSig] int GetChannelVolumeLevel(uint channel, out float levelDb);
    [PreserveSig] int GetChannelVolumeLevelScalar(uint channel, out float level);
    [PreserveSig] int SetMute([MarshalAs(UnmanagedType.Bool)] bool mute, ref Guid eventContext);
    [PreserveSig] int GetMute([MarshalAs(UnmanagedType.Bool)] out bool mute);
}

// ---------------------------------------------------------------------------------------------
// Push-to-talk engine.
//  - A dedicated thread owns low-level keyboard (and, only when needed, mouse) hooks, so the
//    PowerShell UI thread being busy (device polling, dialogs) never delays or drops key events.
//  - A second worker thread does the actual mute/unmute calls and the release-delay timing.
//  - Keys are never swallowed: the hotkey still reaches the game / app.
// ---------------------------------------------------------------------------------------------
public static class PushToTalk
{
    delegate IntPtr LowLevelProc(int nCode, IntPtr wParam, IntPtr lParam);

    [StructLayout(LayoutKind.Sequential)]
    struct KbdLLHookStruct { public uint vkCode; public uint scanCode; public uint flags; public uint time; public IntPtr dwExtraInfo; }

    [StructLayout(LayoutKind.Sequential)]
    struct MsLLHookStruct { public int x; public int y; public uint mouseData; public uint flags; public uint time; public IntPtr dwExtraInfo; }

    [StructLayout(LayoutKind.Sequential)]
    struct NativeMsg { public IntPtr hwnd; public uint message; public IntPtr wParam; public IntPtr lParam; public uint time; public int ptX; public int ptY; }

    [DllImport("user32.dll", SetLastError = true)] static extern IntPtr SetWindowsHookEx(int idHook, LowLevelProc fn, IntPtr hMod, uint threadId);
    [DllImport("user32.dll")] static extern bool UnhookWindowsHookEx(IntPtr hhk);
    [DllImport("user32.dll")] static extern IntPtr CallNextHookEx(IntPtr hhk, int nCode, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll")] static extern int GetMessage(out NativeMsg msg, IntPtr hwnd, uint filterMin, uint filterMax);
    [DllImport("user32.dll")] static extern bool PeekMessage(out NativeMsg msg, IntPtr hwnd, uint filterMin, uint filterMax, uint remove);
    [DllImport("user32.dll")] static extern bool PostThreadMessage(uint threadId, uint msg, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll")] static extern uint MapVirtualKey(uint code, uint mapType);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetKeyNameText(int lParam, StringBuilder buffer, int size);
    [DllImport("kernel32.dll")] static extern uint GetCurrentThreadId();
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern IntPtr GetModuleHandle(string name);
    [DllImport("winmm.dll")] static extern uint timeBeginPeriod(uint ms);
    [DllImport("winmm.dll")] static extern uint timeEndPeriod(uint ms);

    const int WH_KEYBOARD_LL = 13, WH_MOUSE_LL = 14;
    const int WM_KEYDOWN = 0x0100, WM_KEYUP = 0x0101, WM_SYSKEYDOWN = 0x0104, WM_SYSKEYUP = 0x0105;
    const int WM_MBUTTONDOWN = 0x0207, WM_MBUTTONUP = 0x0208, WM_XBUTTONDOWN = 0x020B, WM_XBUTTONUP = 0x020C;
    const uint WM_QUIT = 0x0012, WM_APP_REFRESH = 0x8001;

    public const int ModCtrl = 1, ModShift = 2, ModAlt = 4, ModWin = 8;
    static readonly int[] ModifierVks = new int[] { 0x10, 0x11, 0x12, 0xA0, 0xA1, 0xA2, 0xA3, 0xA4, 0xA5, 0x5B, 0x5C };

    static readonly Guid IID_EndpointVolume = new Guid("5CDF2C82-841E-4546-9722-0CF74078229A");
    static readonly Guid CLSID_DeviceEnumerator = new Guid("BCDE0395-E52F-467C-8E3D-C4579291692E");

    static readonly object sync = new object();
    static readonly LowLevelProc kbProc = KeyboardProc;
    static readonly LowLevelProc msProc = MouseProc;
    static readonly ManualResetEvent hookReady = new ManualResetEvent(false);
    static readonly Stopwatch clock = Stopwatch.StartNew();

    static Thread hookThread, workerThread;
    static volatile uint hookThreadId;
    static IntPtr kbHook = IntPtr.Zero, msHook = IntPtr.Zero;
    static bool started, shutdownRequested;

    static readonly bool[] keyDown = new bool[256];

    // Active configuration
    static bool enabled;
    static string[] deviceIds = new string[0];
    static int[] hkVk = new int[0];
    static int[] hkMods = new int[0];
    static bool[] hkLatched = new bool[0];
    static int delayMs = 150;
    static int mode = ModePushToTalk;

    // Hotkey modes
    public const int ModePushToTalk = 0, ModePushToMute = 1, ModeToggle = 2;

    // Runtime state
    static bool talking, signal, configDirty;
    static bool toggleOpen;              // Toggle mode: true = inputs live
    static volatile bool micOpen;        // current applied state of the managed inputs (true = unmuted)
    static volatile bool engineActive;   // true while inputs are being managed

    public static bool IsMicOpen { get { return micOpen; } }
    public static bool IsManaging { get { return engineActive; } }
    static readonly HashSet<string> managed = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

    // Hotkey recording (used by the "Add Hotkey" dialog)
    static bool capturing, captureReady;
    static int captureVk, captureMods, captureLastMod;

    public static bool HookInstalled { get { return kbHook != IntPtr.Zero; } }
    public static bool IsTalking { get { lock (sync) { return talking; } } }

    static int ModGroup(int vk)
    {
        switch (vk)
        {
            case 0x10: case 0xA0: case 0xA1: return ModShift;
            case 0x11: case 0xA2: case 0xA3: return ModCtrl;
            case 0x12: case 0xA4: case 0xA5: return ModAlt;
            case 0x5B: case 0x5C: return ModWin;
        }
        return 0;
    }

    static int CurrentModsLocked()
    {
        int m = 0;
        foreach (int vk in ModifierVks) if (keyDown[vk]) m |= ModGroup(vk);
        return m;
    }

    static void UpdateTalkingLocked()
    {
        bool any = false;
        for (int i = 0; i < hkLatched.Length; i++) { if (hkLatched[i]) { any = true; break; } }
        if (any != talking)
        {
            // Toggle mode flips on each new press (key repeat is ignored because hotkeys latch).
            if (any && enabled && mode == ModeToggle) toggleOpen = !toggleOpen;
            talking = any;
            signal = true;
            Monitor.PulseAll(sync);
        }
    }

    // Key/mouse-button feed for the Test tab (only collected while that tab asks for it)
    public static bool KeyEventsEnabled;
    static readonly List<int> keyEvents = new List<int>();

    public static int[] DrainKeyEvents()
    {
        lock (sync) { int[] a = keyEvents.ToArray(); keyEvents.Clear(); return a; }
    }

    static void OnInput(int vk, bool isDown)
    {
        if (vk <= 0 || vk > 255) return;
        lock (sync)
        {
            if (KeyEventsEnabled && keyDown[vk] != isDown && keyEvents.Count < 2000) keyEvents.Add(isDown ? vk : -vk);
            if (isDown)
            {
                if (capturing)
                {
                    if (ModGroup(vk) != 0) { captureLastMod = vk; }
                    else
                    {
                        captureVk = vk; captureMods = CurrentModsLocked();
                        captureReady = true; capturing = false;
                    }
                }
                keyDown[vk] = true;
                if (enabled)
                {
                    int mods = CurrentModsLocked();
                    for (int i = 0; i < hkVk.Length; i++)
                    {
                        // Required modifiers must be held; extra modifiers are allowed (e.g. sprinting with Shift).
                        if (!hkLatched[i] && hkVk[i] == vk && (mods & hkMods[i]) == hkMods[i]) hkLatched[i] = true;
                    }
                }
            }
            else
            {
                if (capturing && captureLastMod != 0 && vk == captureLastMod)
                {
                    // A modifier pressed and released on its own becomes the hotkey (e.g. "Left Ctrl").
                    captureVk = vk; captureMods = CurrentModsLocked() & ~ModGroup(vk);
                    captureReady = true; capturing = false;
                }
                keyDown[vk] = false;
                for (int i = 0; i < hkVk.Length; i++) { if (hkVk[i] == vk) hkLatched[i] = false; }
            }
            UpdateTalkingLocked();
        }
    }

    static IntPtr KeyboardProc(int nCode, IntPtr wParam, IntPtr lParam)
    {
        if (nCode >= 0)
        {
            int msg = wParam.ToInt32();
            if (msg == WM_KEYDOWN || msg == WM_SYSKEYDOWN || msg == WM_KEYUP || msg == WM_SYSKEYUP)
            {
                KbdLLHookStruct data = (KbdLLHookStruct)Marshal.PtrToStructure(lParam, typeof(KbdLLHookStruct));
                OnInput((int)(data.vkCode & 0xFF), msg == WM_KEYDOWN || msg == WM_SYSKEYDOWN);
            }
        }
        return CallNextHookEx(IntPtr.Zero, nCode, wParam, lParam);
    }

    static IntPtr MouseProc(int nCode, IntPtr wParam, IntPtr lParam)
    {
        if (nCode >= 0)
        {
            int msg = wParam.ToInt32();
            if (msg == WM_MBUTTONDOWN || msg == WM_MBUTTONUP)
            {
                OnInput(0x04, msg == WM_MBUTTONDOWN);
            }
            else if (msg == WM_XBUTTONDOWN || msg == WM_XBUTTONUP)
            {
                MsLLHookStruct data = (MsLLHookStruct)Marshal.PtrToStructure(lParam, typeof(MsLLHookStruct));
                int button = (int)((data.mouseData >> 16) & 0xFFFF);
                int vk = button == 1 ? 0x05 : (button == 2 ? 0x06 : 0);
                if (vk != 0) OnInput(vk, msg == WM_XBUTTONDOWN);
            }
        }
        return CallNextHookEx(IntPtr.Zero, nCode, wParam, lParam);
    }

    static void RefreshMouseHook(IntPtr hMod)
    {
        // The mouse hook is only installed while a mouse-button hotkey is configured or a hotkey is being
        // recorded, so high-polling-rate mice don't pay for it otherwise.
        bool need;
        lock (sync)
        {
            need = capturing;
            if (enabled) { foreach (int vk in hkVk) { if (vk >= 0x04 && vk <= 0x06) need = true; } }
        }
        if (need && msHook == IntPtr.Zero) msHook = SetWindowsHookEx(WH_MOUSE_LL, msProc, hMod, 0);
        else if (!need && msHook != IntPtr.Zero) { UnhookWindowsHookEx(msHook); msHook = IntPtr.Zero; }
    }

    static void RequestHookRefresh()
    {
        if (hookThreadId != 0) PostThreadMessage(hookThreadId, WM_APP_REFRESH, IntPtr.Zero, IntPtr.Zero);
    }

    static void HookThreadMain()
    {
        NativeMsg msg;
        PeekMessage(out msg, IntPtr.Zero, 0x0400, 0x0400, 0); // force creation of this thread's message queue
        hookThreadId = GetCurrentThreadId();
        IntPtr hMod = GetModuleHandle("user32.dll");
        kbHook = SetWindowsHookEx(WH_KEYBOARD_LL, kbProc, hMod, 0);
        RefreshMouseHook(hMod);
        hookReady.Set();
        while (GetMessage(out msg, IntPtr.Zero, 0, 0) > 0)
        {
            if (msg.message == WM_APP_REFRESH) RefreshMouseHook(hMod);
        }
        if (msHook != IntPtr.Zero) { UnhookWindowsHookEx(msHook); msHook = IntPtr.Zero; }
        if (kbHook != IntPtr.Zero) { UnhookWindowsHookEx(kbHook); kbHook = IntPtr.Zero; }
        hookThreadId = 0;
    }

    static void SetMute(List<string> ids, bool mute)
    {
        if (ids == null || ids.Count == 0) return;
        IAudioMMDeviceEnumerator en = null;
        try
        {
            en = (IAudioMMDeviceEnumerator)Activator.CreateInstance(Type.GetTypeFromCLSID(CLSID_DeviceEnumerator));
            foreach (string id in ids)
            {
                IAudioMMDevice dev = null;
                object obj = null;
                try
                {
                    if (en.GetDevice(id, out dev) != 0 || dev == null) continue;
                    int state;
                    if (dev.GetState(out state) != 0 || state != 1) continue; // 1 = DEVICE_STATE_ACTIVE
                    Guid iid = IID_EndpointVolume;
                    if (dev.Activate(ref iid, 23, IntPtr.Zero, out obj) != 0 || obj == null) continue;
                    IAudioEndpointVolumeCtl vol = (IAudioEndpointVolumeCtl)obj;
                    Guid ctx = Guid.Empty;
                    vol.SetMute(mute, ref ctx);
                }
                catch { }
                finally
                {
                    if (obj != null) Marshal.ReleaseComObject(obj);
                    if (dev != null) Marshal.ReleaseComObject(dev);
                }
            }
        }
        catch { }
        finally
        {
            if (en != null) Marshal.ReleaseComObject(en);
        }
    }

    static void WorkerMain()
    {
        long nextReassert = 0;
        long releaseAt = -1;
        bool open = false;       // true while our managed inputs are unmuted
        bool held = false;       // hotkey held, including the release-delay hold-over
        bool forceApply = false;
        bool hiRes = false;

        while (true)
        {
            List<string> toMute = new List<string>();
            List<string> toUnmute = new List<string>();
            bool exit = false;
            bool wantHiRes = false;
            int waitMs = 1000;

            lock (sync)
            {
                signal = false;
                long now = clock.ElapsedMilliseconds;
                if (shutdownRequested)
                {
                    toUnmute.AddRange(managed);
                    managed.Clear();
                    micOpen = false;
                    engineActive = false;
                    exit = true;
                }
                else
                {
                    if (configDirty)
                    {
                        configDirty = false;
                        HashSet<string> want = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                        if (enabled) { foreach (string id in deviceIds) { if (!string.IsNullOrEmpty(id)) want.Add(id); } }
                        foreach (string id in new List<string>(managed))
                        {
                            if (!want.Contains(id)) { toUnmute.Add(id); managed.Remove(id); } // hand back inputs we no longer manage
                        }
                        foreach (string id in want) managed.Add(id);
                        forceApply = true;
                        releaseAt = -1;
                        held = talking;
                    }

                    if (managed.Count > 0)
                    {
                        if (talking) { held = true; releaseAt = -1; }
                        else if (held)
                        {
                            if (mode == ModeToggle) { held = false; releaseAt = -1; }
                            else
                            {
                                // Release delay: the "held" state lingers this long after the hotkey is let go.
                                if (releaseAt < 0) releaseAt = now + delayMs;
                                if (now >= releaseAt) { held = false; releaseAt = -1; }
                                else { waitMs = (int)(releaseAt - now); wantHiRes = true; }
                            }
                        }

                        bool wantOpen;
                        if (mode == ModePushToMute) wantOpen = !held;
                        else if (mode == ModeToggle) wantOpen = toggleOpen;
                        else wantOpen = held;

                        // Re-assert the state every 2 s (covers re-plugged mics or other apps toggling mute).
                        if (wantOpen != open || forceApply || now >= nextReassert)
                        {
                            if (wantOpen) toUnmute.AddRange(managed); else toMute.AddRange(managed);
                            open = wantOpen;
                            forceApply = false;
                            nextReassert = now + 2000;
                        }
                        waitMs = (int)Math.Max(1, Math.Min((long)waitMs, nextReassert - now));
                    }
                    else
                    {
                        open = false;
                        held = false;
                        releaseAt = -1;
                    }
                    micOpen = open;
                    engineActive = managed.Count > 0;
                }
            }

            // 1 ms timer resolution only while a release delay is counting down, for accurate short delays.
            if (wantHiRes && !hiRes) { timeBeginPeriod(1); hiRes = true; }
            else if (!wantHiRes && hiRes) { timeEndPeriod(1); hiRes = false; }

            SetMute(toUnmute, false);
            SetMute(toMute, true);

            if (exit)
            {
                if (hiRes) timeEndPeriod(1);
                break;
            }

            lock (sync)
            {
                if (!signal && !shutdownRequested) Monitor.Wait(sync, waitMs);
            }
        }
    }

    static bool SameStrings(string[] a, string[] b)
    {
        if (a.Length != b.Length) return false;
        for (int i = 0; i < a.Length; i++) { if (!string.Equals(a[i], b[i], StringComparison.OrdinalIgnoreCase)) return false; }
        return true;
    }

    static bool SameInts(int[] a, int[] b)
    {
        if (a.Length != b.Length) return false;
        for (int i = 0; i < a.Length; i++) { if (a[i] != b[i]) return false; }
        return true;
    }

    public static void Start()
    {
        lock (sync)
        {
            if (started) return;
            started = true;
            shutdownRequested = false;
        }
        hookReady.Reset();
        workerThread = new Thread(WorkerMain);
        workerThread.IsBackground = true;
        workerThread.Name = "PTT worker";
        workerThread.SetApartmentState(ApartmentState.MTA);
        workerThread.Start();

        hookThread = new Thread(HookThreadMain);
        hookThread.IsBackground = true;
        hookThread.Name = "PTT hook";
        hookThread.Start();
        hookReady.WaitOne(3000);
    }

    public static void Shutdown()
    {
        lock (sync)
        {
            if (!started) return;
            started = false;
            shutdownRequested = true;
            enabled = false;
            signal = true;
            Monitor.PulseAll(sync);
        }
        if (workerThread != null) workerThread.Join(3000);
        if (hookThreadId != 0) PostThreadMessage(hookThreadId, WM_QUIT, IntPtr.Zero, IntPtr.Zero);
        if (hookThread != null) hookThread.Join(2000);
    }

    // enable=false (or no inputs / no hotkeys) releases every managed input (unmutes it).
    // hotkeyMode: 0 = push-to-talk, 1 = push-to-mute, 2 = toggle (Toggle starts MUTED whenever it is (re)entered).
    public static void Configure(bool enable, string[] ids, int[] vks, int[] mods, int delay, int hotkeyMode)
    {
        if (ids == null) ids = new string[0];
        if (vks == null) vks = new int[0];
        int[] m = new int[vks.Length];
        for (int i = 0; i < vks.Length; i++) m[i] = (mods != null && i < mods.Length) ? mods[i] : 0;
        if (delay < 0) delay = 0;
        if (delay > 1000) delay = 1000;
        if (hotkeyMode < 0 || hotkeyMode > 2) hotkeyMode = ModePushToTalk;

        lock (sync)
        {
            if (enable == enabled && delay == delayMs && hotkeyMode == mode && SameStrings(ids, deviceIds) && SameInts(vks, hkVk) && SameInts(m, hkMods)) return;

            if (!enabled || hotkeyMode != mode) toggleOpen = false;
            mode = hotkeyMode;
            enabled = enable;
            delayMs = delay;
            deviceIds = (string[])ids.Clone();
            hkVk = (int[])vks.Clone();
            hkMods = m;
            hkLatched = new bool[hkVk.Length];
            if (enabled)
            {
                // Keep talking through a profile switch if a (new) hotkey is already held.
                int cur = CurrentModsLocked();
                for (int i = 0; i < hkVk.Length; i++)
                {
                    int vk = hkVk[i];
                    if (vk > 0 && vk < 256 && keyDown[vk] && (cur & hkMods[i]) == hkMods[i]) hkLatched[i] = true;
                }
            }
            configDirty = true;
            signal = true;
            UpdateTalkingLocked();
            Monitor.PulseAll(sync);
        }
        RequestHookRefresh();
    }

    // Unmutes the given inputs right away (used at startup in case a previous run was killed while muted).
    public static void ReleaseDevices(string[] ids)
    {
        if (ids == null || ids.Length == 0) return;
        SetMute(new List<string>(ids), false);
    }

    public static void BeginCapture()
    {
        lock (sync) { capturing = true; captureReady = false; captureLastMod = 0; }
        RequestHookRefresh();
    }

    public static void CancelCapture()
    {
        lock (sync) { capturing = false; captureReady = false; captureLastMod = 0; }
        RequestHookRefresh();
    }

    public static bool TryGetCapture(out int vk, out int mods)
    {
        lock (sync)
        {
            vk = captureVk;
            mods = captureMods;
            if (captureReady) { captureReady = false; return true; }
            return false;
        }
    }

    public static string GetKeyName(int vk)
    {
        uint scan = MapVirtualKey((uint)vk, 0);
        if (scan == 0) return null;
        int lp = (int)(scan << 16);
        switch (vk)
        {
            case 0x21: case 0x22: case 0x23: case 0x24: case 0x25: case 0x26: case 0x27: case 0x28:
            case 0x2D: case 0x2E: case 0x6F: case 0x90: case 0xA3: case 0xA5: case 0x5B: case 0x5C: case 0x5D:
                lp |= 1 << 24; // extended key
                break;
        }
        StringBuilder sb = new StringBuilder(64);
        int n = GetKeyNameText(lp, sb, sb.Capacity);
        return n > 0 ? sb.ToString() : null;
    }
}

public static class AudioSwitcher
{
    static readonly Guid FriendlyNameFmt = new Guid("A45C254E-DF1C-4EFD-8020-67D146A850E0");

    [DllImport("ole32.dll")]
    static extern int PropVariantClear(ref AudioPropVariant pv);

    static IAudioMMDeviceEnumerator CreateEnumerator()
    {
        Type t = Type.GetTypeFromCLSID(new Guid("BCDE0395-E52F-467C-8E3D-C4579291692E"));
        return (IAudioMMDeviceEnumerator)Activator.CreateInstance(t);
    }

    static string GetFriendlyName(IAudioMMDevice dev)
    {
        IAudioPropertyStore store = null;
        try
        {
            if (dev.OpenPropertyStore(0, out store) != 0 || store == null) return null;
            AudioPropertyKey key = new AudioPropertyKey();
            key.fmtid = FriendlyNameFmt;
            key.pid = 14;
            AudioPropVariant pv;
            if (store.GetValue(ref key, out pv) != 0) return null;
            string name = null;
            if (pv.vt == 31 && pv.pointerValue != IntPtr.Zero) name = Marshal.PtrToStringUni(pv.pointerValue);
            PropVariantClear(ref pv);
            return name;
        }
        finally
        {
            if (store != null) Marshal.ReleaseComObject(store);
        }
    }

    // capture = false -> playback (output) devices; capture = true -> recording (input) devices. Active devices only.
    public static List<AudioEndpoint> GetEndpoints(bool capture)
    {
        List<AudioEndpoint> list = new List<AudioEndpoint>();
        IAudioMMDeviceEnumerator en = null;
        IAudioMMDeviceCollection col = null;
        try
        {
            en = CreateEnumerator();
            if (en.EnumAudioEndpoints(capture ? 1 : 0, 1, out col) != 0 || col == null) return list;
            int count;
            col.GetCount(out count);
            for (int i = 0; i < count; i++)
            {
                IAudioMMDevice dev = null;
                try
                {
                    if (col.Item(i, out dev) != 0 || dev == null) continue;
                    string id;
                    if (dev.GetId(out id) != 0) continue;
                    string name = GetFriendlyName(dev);
                    AudioEndpoint ep = new AudioEndpoint();
                    ep.Id = id;
                    ep.Name = string.IsNullOrEmpty(name) ? id : name;
                    list.Add(ep);
                }
                finally
                {
                    if (dev != null) Marshal.ReleaseComObject(dev);
                }
            }
        }
        finally
        {
            if (col != null) Marshal.ReleaseComObject(col);
            if (en != null) Marshal.ReleaseComObject(en);
        }
        return list;
    }

    // Roles: 0 = Console (default device), 1 = Multimedia, 2 = Communications
    public static bool SetDefault(string deviceId, bool includeCommunications)
    {
        if (string.IsNullOrEmpty(deviceId)) return false;
        IAudioPolicyConfig policy = null;
        try
        {
            Type t = Type.GetTypeFromCLSID(new Guid("870AF99C-171D-4F9E-AF0D-E63DF40C2BC9"));
            policy = (IAudioPolicyConfig)Activator.CreateInstance(t);
            int[] roles = includeCommunications ? new int[] { 0, 1, 2 } : new int[] { 0, 1 };
            bool ok = true;
            foreach (int role in roles)
            {
                if (policy.SetDefaultEndpoint(deviceId, role) < 0) ok = false;
            }
            return ok;
        }
        finally
        {
            if (policy != null) Marshal.ReleaseComObject(policy);
        }
    }
}
'@
Import-CachedType 'Audio' $script:SrcAudio @() 'AudioSwitcher' | Out-Null

# Form used while recording a push-to-talk hotkey: it swallows keystrokes so pressing Space/Enter/Alt etc.
# doesn't click a button or open the window menu. (The global hook records the key independently.)
$script:SrcPttForm = @'
using System;
using System.Windows.Forms;

public class PttCaptureForm : Form
{
    protected override bool ProcessCmdKey(ref Message msg, Keys keyData) { return true; }
    protected override bool ProcessDialogKey(Keys keyData) { return true; }
    protected override void WndProc(ref Message m)
    {
        // Ignore SC_KEYMENU (Alt / F10 activating the window menu)
        if (m.Msg == 0x0112 && (m.WParam.ToInt64() & 0xFFF0) == 0xF100) return;
        base.WndProc(ref m);
    }
}
'@
Import-CachedType 'PttForm' $script:SrcPttForm @('System.Windows.Forms', 'System.Drawing') 'PttCaptureForm' | Out-Null

# ---------- Controller test: raw HID input + XInput, read directly (works while a game has focus) ----------
# Compiled separately and inside try/catch: if it fails, only the Test tab is unavailable.
$script:JoySource = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Runtime.InteropServices;
using System.Text;
using System.Windows.Forms;

public class JoyAxis
{
    public string Name;
    public ushort UsagePage;
    public ushort Usage;
    public ushort LinkCollection;
    public byte ReportId;
    public int BitSize;
    public int Min;
    public int Max;
    public int Value;
    public bool HasValue;
    public int SeenMin;
    public int SeenMax;
    public int Noise;
    internal int WinMin;
    internal int WinMax;
    internal long WinStart;
}

public class JoyDevice
{
    public string Key;
    public string Name;
    public string Path;
    public string InstanceId;
    public int Vid;
    public int Pid;
    public bool IsXInput;
    public int XIndex;
    public bool Connected = true;
    public List<JoyAxis> Axes = new List<JoyAxis>();
    public List<JoyAxis> Hats = new List<JoyAxis>();
    public int[] HatAngles = new int[0];
    public bool[] Buttons = new bool[0];
    public bool[] Tested = new bool[0];
    public string[] ButtonNames = new string[0];
    public double Hz;
    public long Reports;
    internal IntPtr Handle;
    internal IntPtr Preparsed;
    internal bool UsesReportIds;
    internal int[] ButtonReport = new int[0];
    internal Dictionary<int, int> UsageToIndex = new Dictionary<int, int>();
    internal long RateStart;
    internal long RateCount;
    internal uint XPacket;
    internal HashSet<int> Baselined = new HashSet<int>();   // report IDs whose first state was taken silently
}

public class JoyMonitor : NativeWindow
{
    [StructLayout(LayoutKind.Sequential)]
    struct RawInputDevice { public ushort UsagePage; public ushort Usage; public uint Flags; public IntPtr Target; }
    [StructLayout(LayoutKind.Sequential)]
    struct RawInputDeviceList { public IntPtr Device; public uint Type; }
    [StructLayout(LayoutKind.Sequential)]
    struct XState { public uint Packet; public ushort Buttons; public byte LT; public byte RT; public short LX; public short LY; public short RX; public short RY; }
    [StructLayout(LayoutKind.Sequential)]
    struct XVibration { public ushort Left; public ushort Right; }

    [DllImport("user32.dll", SetLastError = true)] static extern bool RegisterRawInputDevices(RawInputDevice[] devices, uint count, uint size);
    [DllImport("user32.dll", SetLastError = true)] static extern uint GetRawInputDeviceList([Out] RawInputDeviceList[] list, ref uint count, uint size);
    [DllImport("user32.dll", SetLastError = true, EntryPoint = "GetRawInputDeviceInfoW")] static extern uint GetRawInputDeviceInfo(IntPtr device, uint command, IntPtr data, ref uint size);
    [DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Unicode, EntryPoint = "GetRawInputDeviceInfoW")] static extern uint GetRawInputDeviceName(IntPtr device, uint command, StringBuilder data, ref uint size);
    [DllImport("user32.dll", SetLastError = true)] static extern uint GetRawInputData(IntPtr rawInput, uint command, IntPtr data, ref uint size, uint headerSize);
    [DllImport("hid.dll")] static extern int HidP_GetCaps(IntPtr preparsed, byte[] caps);
    [DllImport("hid.dll")] static extern int HidP_GetButtonCaps(int reportType, byte[] caps, ref ushort length, IntPtr preparsed);
    [DllImport("hid.dll")] static extern int HidP_GetValueCaps(int reportType, byte[] caps, ref ushort length, IntPtr preparsed);
    [DllImport("hid.dll")] static extern int HidP_GetUsages(int reportType, ushort usagePage, ushort linkCollection, [Out] ushort[] usages, ref uint usageLength, IntPtr preparsed, byte[] report, uint reportLength);
    [DllImport("hid.dll")] static extern int HidP_GetUsageValue(int reportType, ushort usagePage, ushort linkCollection, ushort usage, out uint value, IntPtr preparsed, byte[] report, uint reportLength);
    [DllImport("hid.dll", CharSet = CharSet.Unicode)] static extern bool HidD_GetProductString(IntPtr file, StringBuilder buffer, int length);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern IntPtr CreateFile(string name, uint access, uint share, IntPtr security, uint creation, uint flags, IntPtr template);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
    [DllImport("xinput1_4.dll")] static extern int XInputGetState(int index, out XState state);
    [DllImport("xinput1_4.dll")] static extern int XInputSetState(int index, ref XVibration vibration);

    const int WM_INPUT = 0x00FF, WM_INPUT_DEVICE_CHANGE = 0x00FE;
    const uint RID_INPUT = 0x10000003, RIDI_DEVICENAME = 0x20000007, RIDI_DEVICEINFO = 0x2000000B, RIDI_PREPARSEDDATA = 0x20000005;
    const uint RIDEV_REMOVE = 0x1, RIDEV_INPUTSINK = 0x100, RIDEV_DEVNOTIFY = 0x2000;
    const int HIDP_STATUS_SUCCESS = 0x00110000;
    static readonly ushort[] WatchedUsages = new ushort[] { 4, 5, 8 };   // joystick, gamepad, multi-axis controller

    static JoyMonitor instance;
    static readonly Dictionary<IntPtr, JoyDevice> devices = new Dictionary<IntPtr, JoyDevice>();
    static readonly JoyDevice[] xdevs = new JoyDevice[4];
    static readonly List<string> events = new List<string>();
    static readonly List<System.Threading.Timer> rumbleTimers = new List<System.Threading.Timer>();
    static readonly Stopwatch clock = Stopwatch.StartNew();
    static bool xinputOk = true;
    static bool xFirstPoll = true;
    public static int Version;
    public static string LastError = "";
    public static bool Running { get { return instance != null; } }

    public static bool Start()
    {
        if (instance != null) return true;
        try
        {
            instance = new JoyMonitor();
            instance.CreateHandle(new CreateParams());
            RawInputDevice[] reg = new RawInputDevice[WatchedUsages.Length];
            for (int i = 0; i < WatchedUsages.Length; i++)
            {
                reg[i].UsagePage = 1; reg[i].Usage = WatchedUsages[i];
                reg[i].Flags = RIDEV_INPUTSINK | RIDEV_DEVNOTIFY; reg[i].Target = instance.Handle;
            }
            if (!RegisterRawInputDevices(reg, (uint)reg.Length, (uint)Marshal.SizeOf(typeof(RawInputDevice))))
                LastError = "RegisterRawInputDevices failed (error " + Marshal.GetLastWin32Error() + ")";
            EnumerateExisting();
            xFirstPoll = true;
            Version++;
            return true;
        }
        catch (Exception ex) { LastError = ex.Message; return false; }
    }

    public static void Stop()
    {
        if (instance == null) return;
        try
        {
            RawInputDevice[] reg = new RawInputDevice[WatchedUsages.Length];
            for (int i = 0; i < WatchedUsages.Length; i++) { reg[i].UsagePage = 1; reg[i].Usage = WatchedUsages[i]; reg[i].Flags = RIDEV_REMOVE; reg[i].Target = IntPtr.Zero; }
            RegisterRawInputDevices(reg, (uint)reg.Length, (uint)Marshal.SizeOf(typeof(RawInputDevice)));
            instance.DestroyHandle();
        }
        catch { }
        foreach (JoyDevice d in devices.Values) { if (d.Preparsed != IntPtr.Zero) { Marshal.FreeHGlobal(d.Preparsed); d.Preparsed = IntPtr.Zero; } }
        devices.Clear();
        for (int i = 0; i < 4; i++) xdevs[i] = null;
        instance = null;
        Version++;
    }

    static void EnumerateExisting()
    {
        uint count = 0;
        uint size = (uint)Marshal.SizeOf(typeof(RawInputDeviceList));
        GetRawInputDeviceList(null, ref count, size);
        if (count == 0) return;
        RawInputDeviceList[] list = new RawInputDeviceList[count];
        if (GetRawInputDeviceList(list, ref count, size) == unchecked((uint)-1)) return;
        for (int i = 0; i < count; i++) { if (list[i].Type == 2) { try { AddDevice(list[i].Device, false); } catch { } } }
    }

    static string AxisName(ushort page, ushort usage)
    {
        if (page == 1)
        {
            switch (usage)
            {
                case 0x30: return "X";
                case 0x31: return "Y";
                case 0x32: return "Z";
                case 0x33: return "Rx";
                case 0x34: return "Ry";
                case 0x35: return "Rz";
                case 0x36: return "Slider";
                case 0x37: return "Dial";
                case 0x38: return "Wheel";
            }
        }
        if (page == 2)
        {
            switch (usage)
            {
                case 0xBA: return "Rudder";
                case 0xBB: return "Throttle";
                case 0xC4: return "Accelerator";
                case 0xC5: return "Brake";
                case 0xC6: return "Clutch";
                case 0xC8: return "Steering";
            }
            return "Sim 0x" + usage.ToString("X2");
        }
        return "0x" + page.ToString("X2") + ":0x" + usage.ToString("X2");
    }

    static void AddDevice(IntPtr h, bool announce)
    {
        if (devices.ContainsKey(h)) return;
        int vid = 0, pid = 0; ushort page = 0, usage = 0;
        uint size = 32;
        IntPtr info = Marshal.AllocHGlobal(32);
        try
        {
            Marshal.WriteInt32(info, 0, 32);
            if (GetRawInputDeviceInfo(h, RIDI_DEVICEINFO, info, ref size) == unchecked((uint)-1)) return;
            if (Marshal.ReadInt32(info, 4) != 2) return;
            vid = Marshal.ReadInt32(info, 8); pid = Marshal.ReadInt32(info, 12);
            page = (ushort)Marshal.ReadInt16(info, 20); usage = (ushort)Marshal.ReadInt16(info, 22);
        }
        finally { Marshal.FreeHGlobal(info); }
        if (page != 1 || Array.IndexOf(WatchedUsages, usage) < 0) return;

        JoyDevice d = new JoyDevice();
        d.Handle = h; d.Vid = vid & 0xFFFF; d.Pid = pid & 0xFFFF;
        d.Key = "HID:" + h.ToInt64().ToString("X");

        uint chars = 0;
        GetRawInputDeviceName(h, RIDI_DEVICENAME, null, ref chars);
        if (chars > 0)
        {
            StringBuilder sb = new StringBuilder((int)chars + 2);
            if (GetRawInputDeviceName(h, RIDI_DEVICENAME, sb, ref chars) != unchecked((uint)-1)) d.Path = sb.ToString();
        }
        if (!string.IsNullOrEmpty(d.Path))
        {
            string p = d.Path;
            if (p.StartsWith(@"\\?\")) p = p.Substring(4);
            int brace = p.IndexOf("#{");
            if (brace > 0) p = p.Substring(0, brace);
            d.InstanceId = p.Replace('#', '\\').ToUpperInvariant();
            IntPtr file = CreateFile(d.Path, 0, 3, IntPtr.Zero, 3, 0, IntPtr.Zero);
            if (file != IntPtr.Zero && file != new IntPtr(-1))
            {
                StringBuilder name = new StringBuilder(128);
                if (HidD_GetProductString(file, name, 256)) d.Name = name.ToString().Trim();
                CloseHandle(file);
            }
        }
        if (string.IsNullOrEmpty(d.Name)) d.Name = "Controller " + d.Vid.ToString("X4") + ":" + d.Pid.ToString("X4");

        uint psize = 0;
        GetRawInputDeviceInfo(h, RIDI_PREPARSEDDATA, IntPtr.Zero, ref psize);
        if (psize == 0) return;
        d.Preparsed = Marshal.AllocHGlobal((int)psize);
        if (GetRawInputDeviceInfo(h, RIDI_PREPARSEDDATA, d.Preparsed, ref psize) == unchecked((uint)-1)) { Marshal.FreeHGlobal(d.Preparsed); return; }

        byte[] caps = new byte[64];
        if (HidP_GetCaps(d.Preparsed, caps) != HIDP_STATUS_SUCCESS) { Marshal.FreeHGlobal(d.Preparsed); return; }
        ushort nBtn = BitConverter.ToUInt16(caps, 46);
        ushort nVal = BitConverter.ToUInt16(caps, 48);

        // Buttons (usage page 9): numbered in usage order, so Button 1 = usage 1
        List<int> usages = new List<int>();
        Dictionary<int, int> usageReport = new Dictionary<int, int>();
        if (nBtn > 0)
        {
            byte[] bc = new byte[72 * nBtn];
            ushort len = nBtn;
            if (HidP_GetButtonCaps(0, bc, ref len, d.Preparsed) == HIDP_STATUS_SUCCESS)
            {
                for (int i = 0; i < len; i++)
                {
                    int o = i * 72;
                    ushort bpage = BitConverter.ToUInt16(bc, o);
                    if (bpage != 9) continue;
                    byte rid = bc[o + 2];
                    if (rid != 0) d.UsesReportIds = true;
                    bool isRange = bc[o + 12] != 0;
                    int umin = BitConverter.ToUInt16(bc, o + 56);
                    int umax = isRange ? BitConverter.ToUInt16(bc, o + 58) : umin;
                    for (int u = umin; u <= umax && u - umin < 512; u++)
                    {
                        if (!usageReport.ContainsKey(u)) { usages.Add(u); usageReport[u] = rid; }
                    }
                }
            }
        }
        usages.Sort();
        d.Buttons = new bool[usages.Count];
        d.Tested = new bool[usages.Count];
        d.ButtonNames = new string[usages.Count];
        d.ButtonReport = new int[usages.Count];
        for (int i = 0; i < usages.Count; i++)
        {
            d.UsageToIndex[usages[i]] = i;
            d.ButtonNames[i] = (i + 1).ToString();
            d.ButtonReport[i] = usageReport[usages[i]];
        }

        // Axes and hat switches
        if (nVal > 0)
        {
            byte[] vc = new byte[72 * nVal];
            ushort len = nVal;
            if (HidP_GetValueCaps(0, vc, ref len, d.Preparsed) == HIDP_STATUS_SUCCESS)
            {
                for (int i = 0; i < len; i++)
                {
                    int o = i * 72;
                    ushort vpage = BitConverter.ToUInt16(vc, o);
                    byte rid = vc[o + 2];
                    if (rid != 0) d.UsesReportIds = true;
                    ushort link = BitConverter.ToUInt16(vc, o + 6);
                    bool isRange = vc[o + 12] != 0;
                    int bits = BitConverter.ToUInt16(vc, o + 18);
                    int count = BitConverter.ToUInt16(vc, o + 20);
                    int lmin = BitConverter.ToInt32(vc, o + 40);
                    int lmax = BitConverter.ToInt32(vc, o + 44);
                    int umin = BitConverter.ToUInt16(vc, o + 56);
                    int umax = isRange ? BitConverter.ToUInt16(vc, o + 58) : umin;
                    if (count > 1 && !isRange) continue;
                    if (lmax < lmin) { lmin = 0; lmax = bits >= 31 ? int.MaxValue : (1 << bits) - 1; }
                    for (int u = umin; u <= umax && u - umin < 32; u++)
                    {
                        bool hat = (vpage == 1 && u == 0x39);
                        bool axis = (vpage == 1 && u >= 0x30 && u <= 0x38) || vpage == 2;
                        if (!hat && !axis) continue;
                        JoyAxis a = new JoyAxis();
                        a.UsagePage = vpage; a.Usage = (ushort)u; a.LinkCollection = link; a.ReportId = rid;
                        a.BitSize = bits; a.Min = lmin; a.Max = lmax;
                        a.Name = hat ? "Hat" : AxisName(vpage, (ushort)u);
                        if (hat) d.Hats.Add(a); else d.Axes.Add(a);
                    }
                }
            }
        }
        d.Axes.Sort(delegate(JoyAxis x, JoyAxis y) { int c = x.UsagePage.CompareTo(y.UsagePage); return c != 0 ? c : x.Usage.CompareTo(y.Usage); });
        Dictionary<string, int> seen = new Dictionary<string, int>();
        foreach (JoyAxis a in d.Axes)
        {
            int n;
            if (seen.TryGetValue(a.Name, out n)) { seen[a.Name] = n + 1; a.Name = a.Name + " " + (n + 1); }
            else seen[a.Name] = 1;
        }
        d.HatAngles = new int[d.Hats.Count];
        for (int i = 0; i < d.HatAngles.Length; i++) d.HatAngles[i] = -1;
        d.RateStart = clock.ElapsedMilliseconds;
        devices[h] = d;
        Version++;
        if (announce) AddEvent(d, "connected (" + d.Axes.Count + " axes, " + d.Buttons.Length + " buttons, " + d.Hats.Count + " hats)");
    }

    static void RemoveDevice(IntPtr h)
    {
        JoyDevice d;
        if (!devices.TryGetValue(h, out d)) return;
        d.Connected = false;
        if (d.Preparsed != IntPtr.Zero) { Marshal.FreeHGlobal(d.Preparsed); d.Preparsed = IntPtr.Zero; }
        devices.Remove(h);
        Version++;
        AddEvent(d, "disconnected");
    }

    protected override void WndProc(ref Message m)
    {
        if (m.Msg == WM_INPUT) { try { OnRawInput(m.LParam); } catch { } }
        else if (m.Msg == WM_INPUT_DEVICE_CHANGE)
        {
            try
            {
                int what = m.WParam.ToInt32();
                if (what == 1) AddDevice(m.LParam, true); else if (what == 2) RemoveDevice(m.LParam);
            }
            catch { }
        }
        base.WndProc(ref m);
    }

    static void OnRawInput(IntPtr raw)
    {
        uint header = (uint)(8 + IntPtr.Size * 2);
        uint size = 0;
        GetRawInputData(raw, RID_INPUT, IntPtr.Zero, ref size, header);
        if (size == 0) return;
        IntPtr buf = Marshal.AllocHGlobal((int)size);
        try
        {
            if (GetRawInputData(raw, RID_INPUT, buf, ref size, header) != size) return;
            if (Marshal.ReadInt32(buf, 0) != 2) return;
            IntPtr hdev = Marshal.ReadIntPtr(buf, 8);
            JoyDevice d;
            if (!devices.TryGetValue(hdev, out d))
            {
                AddDevice(hdev, true);
                if (!devices.TryGetValue(hdev, out d)) return;
            }
            int off = (int)header;
            int sizeHid = Marshal.ReadInt32(buf, off);
            int count = Marshal.ReadInt32(buf, off + 4);
            if (sizeHid <= 0 || count <= 0) return;
            for (int i = 0; i < count; i++)
            {
                byte[] report = new byte[sizeHid];
                Marshal.Copy(IntPtr.Add(buf, off + 8 + i * sizeHid), report, 0, sizeHid);
                ParseReport(d, report);
            }
        }
        finally { Marshal.FreeHGlobal(buf); }
    }

    static void CountReport(JoyDevice d, long now)
    {
        d.Reports++;
        d.RateCount++;
        if (now - d.RateStart >= 1000)
        {
            d.Hz = d.RateCount * 1000.0 / (now - d.RateStart);
            d.RateStart = now;
            d.RateCount = 0;
        }
    }

    static void SetAxis(JoyAxis a, int val, long now)
    {
        a.Value = val;
        if (!a.HasValue)
        {
            a.HasValue = true;
            a.SeenMin = val; a.SeenMax = val;
            a.WinMin = val; a.WinMax = val; a.WinStart = now;
            return;
        }
        if (val < a.SeenMin) a.SeenMin = val;
        if (val > a.SeenMax) a.SeenMax = val;
        if (now - a.WinStart > 600)
        {
            a.Noise = a.WinMax - a.WinMin;
            a.WinMin = val; a.WinMax = val; a.WinStart = now;
        }
        else
        {
            if (val < a.WinMin) a.WinMin = val;
            if (val > a.WinMax) a.WinMax = val;
        }
    }

    // silent = the first state seen for a device: record it, but it isn't new input, so no event
    static void SetButtons(JoyDevice d, bool[] state, bool silent)
    {
        for (int b = 0; b < state.Length; b++)
        {
            if (state[b] == d.Buttons[b]) continue;
            d.Buttons[b] = state[b];
            if (silent) continue;
            if (state[b]) d.Tested[b] = true;
            AddEvent(d, "Button " + d.ButtonNames[b] + (state[b] ? " pressed" : " released"));
        }
    }

    static void SetHat(JoyDevice d, int index, int angle, bool silent)
    {
        if (d.HatAngles[index] == angle) return;
        d.HatAngles[index] = angle;
        if (silent) return;
        AddEvent(d, "Hat " + (index + 1) + (angle < 0 ? " centered" : " " + angle + " deg"));
    }

    static void ParseReport(JoyDevice d, byte[] report)
    {
        long now = clock.ElapsedMilliseconds;
        CountReport(d, now);
        int rid = d.UsesReportIds ? report[0] : 0;
        uint rlen = (uint)report.Length;
        bool silent = !d.Baselined.Contains(rid);
        d.Baselined.Add(rid);

        if (d.Buttons.Length > 0 && Array.IndexOf(d.ButtonReport, rid) >= 0)
        {
            uint n = (uint)d.Buttons.Length + 16;
            ushort[] list = new ushort[n];
            if (HidP_GetUsages(0, 9, 0, list, ref n, d.Preparsed, report, rlen) == HIDP_STATUS_SUCCESS)
            {
                bool[] state = new bool[d.Buttons.Length];
                for (int b = 0; b < state.Length; b++) { if (d.ButtonReport[b] != rid) state[b] = d.Buttons[b]; }
                for (int k = 0; k < n; k++)
                {
                    int idx;
                    if (d.UsageToIndex.TryGetValue(list[k], out idx)) state[idx] = true;
                }
                SetButtons(d, state, silent);
            }
        }
        foreach (JoyAxis a in d.Axes)
        {
            int v;
            if (ReadValue(d, a, report, rid, out v)) SetAxis(a, v, now);
        }
        for (int i = 0; i < d.Hats.Count; i++)
        {
            JoyAxis a = d.Hats[i];
            int v;
            if (!ReadValue(d, a, report, rid, out v)) continue;
            a.Value = v; a.HasValue = true;
            int angle = (v < a.Min || v > a.Max) ? -1 : (int)((v - a.Min) * 360L / (a.Max - a.Min + 1));
            SetHat(d, i, angle, silent);
        }
    }

    static bool ReadValue(JoyDevice d, JoyAxis a, byte[] report, int rid, out int value)
    {
        value = 0;
        if (d.UsesReportIds && a.ReportId != rid) return false;
        uint raw;
        if (HidP_GetUsageValue(0, a.UsagePage, a.LinkCollection, a.Usage, out raw, d.Preparsed, report, (uint)report.Length) != HIDP_STATUS_SUCCESS) return false;
        long v = raw;
        if (a.Min < 0 && a.BitSize > 0 && a.BitSize < 32)
        {
            long sign = 1L << (a.BitSize - 1);
            if ((v & sign) != 0) v -= (1L << a.BitSize);
        }
        value = (int)v;
        return true;
    }

    // ----- XInput (Xbox-compatible controllers): polled by the view -----
    static readonly ushort[] XMasks = new ushort[] { 0x1000, 0x2000, 0x4000, 0x8000, 0x0100, 0x0200, 0x0020, 0x0010, 0x0040, 0x0080 };
    static readonly string[] XNames = new string[] { "A", "B", "X", "Y", "LB", "RB", "Back", "Start", "LS", "RS" };

    static JoyDevice NewXDevice(int index)
    {
        JoyDevice d = new JoyDevice();
        d.IsXInput = true; d.XIndex = index;
        d.Key = "XI:" + index;
        d.Name = "Xbox controller " + (index + 1) + " (XInput)";
        string[] names = new string[] { "Left X", "Left Y", "Right X", "Right Y", "Left trigger", "Right trigger" };
        for (int i = 0; i < names.Length; i++)
        {
            JoyAxis a = new JoyAxis();
            a.Name = names[i];
            if (i < 4) { a.Min = -32768; a.Max = 32767; } else { a.Min = 0; a.Max = 255; }
            d.Axes.Add(a);
        }
        JoyAxis hat = new JoyAxis(); hat.Name = "D-pad"; hat.Min = 0; hat.Max = 7;
        d.Hats.Add(hat);
        d.HatAngles = new int[] { -1 };
        d.Buttons = new bool[XNames.Length];
        d.Tested = new bool[XNames.Length];
        d.ButtonNames = (string[])XNames.Clone();
        d.RateStart = clock.ElapsedMilliseconds;
        return d;
    }

    public static void PollXInput()
    {
        if (!xinputOk) return;
        long now = clock.ElapsedMilliseconds;
        for (int i = 0; i < 4; i++)
        {
            XState s = new XState();
            int r;
            try { r = XInputGetState(i, out s); }
            catch { xinputOk = false; return; }
            if (r != 0)
            {
                if (xdevs[i] != null) { AddEvent(xdevs[i], "disconnected"); xdevs[i].Connected = false; xdevs[i] = null; Version++; }
                continue;
            }
            JoyDevice d = xdevs[i];
            if (d == null) { d = NewXDevice(i); xdevs[i] = d; Version++; if (!xFirstPoll) AddEvent(d, "connected"); }
            bool silent = !d.Baselined.Contains(0);
            d.Baselined.Add(0);
            if (s.Packet != d.XPacket) { d.XPacket = s.Packet; CountReport(d, now); }
            else if (now - d.RateStart >= 1000) { d.Hz = d.RateCount * 1000.0 / (now - d.RateStart); d.RateStart = now; d.RateCount = 0; }
            SetAxis(d.Axes[0], s.LX, now); SetAxis(d.Axes[1], s.LY, now);
            SetAxis(d.Axes[2], s.RX, now); SetAxis(d.Axes[3], s.RY, now);
            SetAxis(d.Axes[4], s.LT, now); SetAxis(d.Axes[5], s.RT, now);
            bool[] state = new bool[XMasks.Length];
            for (int b = 0; b < XMasks.Length; b++) state[b] = (s.Buttons & XMasks[b]) != 0;
            SetButtons(d, state, silent);
            bool up = (s.Buttons & 1) != 0, down = (s.Buttons & 2) != 0, left = (s.Buttons & 4) != 0, right = (s.Buttons & 8) != 0;
            int angle = -1;
            if (up && right) angle = 45; else if (right && down) angle = 135; else if (down && left) angle = 225; else if (left && up) angle = 315;
            else if (up) angle = 0; else if (right) angle = 90; else if (down) angle = 180; else if (left) angle = 270;
            SetHat(d, 0, angle, silent);
        }
        xFirstPoll = false;
    }

    public static bool Rumble(int index, int left, int right, int milliseconds)
    {
        if (!xinputOk) return false;
        try
        {
            XVibration v = new XVibration();
            v.Left = (ushort)Math.Max(0, Math.Min(65535, left)); v.Right = (ushort)Math.Max(0, Math.Min(65535, right));
            if (XInputSetState(index, ref v) != 0) return false;
            System.Threading.Timer t = null;
            t = new System.Threading.Timer(delegate(object o)
            {
                XVibration z = new XVibration();
                try { XInputSetState(index, ref z); } catch { }
                lock (rumbleTimers) { rumbleTimers.Remove(t); }
                t.Dispose();
            }, null, milliseconds, System.Threading.Timeout.Infinite);
            lock (rumbleTimers) { rumbleTimers.Add(t); }
            return true;
        }
        catch { return false; }
    }

    // ----- Access for the window -----
    static void AddEvent(JoyDevice d, string text)
    {
        lock (events)
        {
            events.Add(d.Key + "\t" + DateTime.Now.ToString("HH:mm:ss.fff") + "   " + d.Name + ":  " + text);
            if (events.Count > 500) events.RemoveRange(0, events.Count - 500);
        }
    }

    public static string[] DrainEvents()
    {
        lock (events) { string[] a = events.ToArray(); events.Clear(); return a; }
    }

    public static JoyDevice[] GetDevices()
    {
        List<JoyDevice> list = new List<JoyDevice>(devices.Values);
        list.Sort(delegate(JoyDevice a, JoyDevice b) { return string.Compare(a.Name, b.Name, StringComparison.OrdinalIgnoreCase); });
        for (int i = 0; i < 4; i++) { if (xdevs[i] != null) list.Add(xdevs[i]); }
        return list.ToArray();
    }

    public static JoyDevice GetDevice(string key)
    {
        if (string.IsNullOrEmpty(key)) return null;
        foreach (JoyDevice d in devices.Values) { if (d.Key == key) return d; }
        for (int i = 0; i < 4; i++) { if (xdevs[i] != null && xdevs[i].Key == key) return xdevs[i]; }
        return null;
    }

    public static void ResetStats(string key)
    {
        JoyDevice d = GetDevice(key);
        if (d == null) return;
        foreach (JoyAxis a in d.Axes) { a.SeenMin = a.Value; a.SeenMax = a.Value; a.Noise = 0; }
        for (int i = 0; i < d.Tested.Length; i++) d.Tested[i] = d.Buttons[i];
    }
}

// Live view of one controller: stick plots, axis bars, hats and a button grid
public class JoystickView : Control
{
    public string DeviceKey;
    public string[] DeviceKeys;   // when set: show every listed controller, stacked (compact layout)
    public string Note;          // shown above the stacked controllers (e.g. which ones aren't connected)
    public string EmptyText = "Pick a controller above. If yours isn't listed, move a stick or press a button.";
    readonly Timer timer = new Timer();
    readonly List<PointF> trail1 = new List<PointF>();
    readonly List<PointF> trail2 = new List<PointF>();
    string lastKey;
    static readonly Color Accent = Color.FromArgb(0, 120, 215);
    static readonly Color TestedFill = Color.FromArgb(205, 238, 214);
    static readonly Color IdleFill = Color.FromArgb(236, 238, 241);
    static readonly Color Ink = Color.FromArgb(30, 34, 42);
    static readonly Color Muted = Color.FromArgb(115, 122, 135);

    public JoystickView()
    {
        SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
        BackColor = Color.White;
        timer.Interval = 33;
        timer.Tick += delegate(object s, EventArgs e) { JoyMonitor.PollXInput(); Invalidate(); };
    }

    public void StartView() { timer.Start(); }
    public void StopView() { timer.Stop(); }

    protected override void Dispose(bool disposing)
    {
        if (disposing) timer.Dispose();
        base.Dispose(disposing);
    }

    static JoyAxis Find(JoyDevice d, string a, string b)
    {
        foreach (JoyAxis x in d.Axes) { if (x.Name == a || (b != null && x.Name == b)) return x; }
        return null;
    }

    static double Norm(JoyAxis a)
    {
        if (a.Max <= a.Min) return 0.5;
        double n = (double)(a.Value - a.Min) / (a.Max - a.Min);
        return Math.Max(0, Math.Min(1, n));
    }

    void DrawPlot(Graphics g, Rectangle r, JoyAxis ax, JoyAxis ay, List<PointF> trail, bool invertY, Font small)
    {
        using (SolidBrush mutedBrush = new SolidBrush(Muted))
        using (Pen grid = new Pen(Color.FromArgb(225, 228, 233)))
        using (Pen border = new Pen(Color.FromArgb(190, 196, 204)))
        {
            g.DrawString(ax.Name + " / " + ay.Name, small, mutedBrush, r.X, r.Y - 16);
            g.FillRectangle(Brushes.White, r);
            g.DrawLine(grid, r.X + r.Width / 2, r.Y, r.X + r.Width / 2, r.Bottom);
            g.DrawLine(grid, r.X, r.Y + r.Height / 2, r.Right, r.Y + r.Height / 2);
            g.DrawEllipse(grid, r);
            g.DrawRectangle(border, r);
            if (!ax.HasValue && !ay.HasValue) return;
            double nx = Norm(ax), ny = Norm(ay);
            if (invertY) ny = 1 - ny;
            PointF p = new PointF((float)(r.X + nx * r.Width), (float)(r.Y + ny * r.Height));
            if (trail.Count == 0 || Math.Abs(trail[trail.Count - 1].X - p.X) + Math.Abs(trail[trail.Count - 1].Y - p.Y) > 0.5f) trail.Add(p);
            while (trail.Count > 50) trail.RemoveAt(0);
            for (int i = 1; i < trail.Count; i++)
            {
                int alpha = 30 + 160 * i / trail.Count;
                using (Pen tp = new Pen(Color.FromArgb(alpha, Accent), 2f)) g.DrawLine(tp, trail[i - 1], trail[i]);
            }
            using (SolidBrush dot = new SolidBrush(Color.FromArgb(196, 48, 58))) g.FillEllipse(dot, p.X - 5, p.Y - 5, 10, 10);
        }
    }

    void DrawHat(Graphics g, Rectangle r, int angle, string label, Font small)
    {
        using (SolidBrush mutedBrush = new SolidBrush(Muted))
        using (Pen ring = new Pen(Color.FromArgb(190, 196, 204), 2f))
        {
            g.DrawString(label, small, mutedBrush, r.X, r.Y - 16);
            g.FillEllipse(Brushes.White, r);
            g.DrawEllipse(ring, r);
            float cx = r.X + r.Width / 2f, cy = r.Y + r.Height / 2f;
            if (angle >= 0)
            {
                double rad = angle * Math.PI / 180.0;
                float ex = cx + (float)(Math.Sin(rad) * (r.Width / 2f - 6)), ey = cy - (float)(Math.Cos(rad) * (r.Height / 2f - 6));
                using (Pen arrow = new Pen(Accent, 4f)) { arrow.EndCap = LineCap.Round; arrow.StartCap = LineCap.Round; g.DrawLine(arrow, cx, cy, ex, ey); }
                g.DrawString(angle + " deg", small, mutedBrush, r.X, r.Bottom + 2);
            }
            else
            {
                g.FillEllipse(mutedBrush, cx - 3, cy - 3, 6, 6);
                g.DrawString("centered", small, mutedBrush, r.X, r.Bottom + 2);
            }
        }
    }

    void DrawAxisRow(Graphics g, JoyAxis a, int x, int y, int labelW, int barW, bool compact, Font small, Brush ink, Brush muted,
                     Brush track, Brush range, Brush fill, Pen center)
    {
        g.DrawString(a.Name, compact ? small : Font, ink, x, y + 2);
        Rectangle bar = new Rectangle(x + labelW, y + 4, barW, compact ? 12 : 14);
        g.FillRectangle(track, bar);
        if (a.HasValue && a.Max > a.Min)
        {
            double span = a.Max - a.Min;
            int rx1 = bar.X + (int)(bar.Width * (a.SeenMin - a.Min) / span);
            int rx2 = bar.X + (int)(bar.Width * (a.SeenMax - a.Min) / span);
            g.FillRectangle(range, rx1, bar.Y, Math.Max(1, rx2 - rx1), bar.Height);
            int vx = bar.X + (int)(bar.Width * Norm(a));
            g.FillRectangle(fill, bar.X, bar.Y + 3, Math.Max(1, vx - bar.X), bar.Height - 6);
            g.FillRectangle(fill, vx - 2, bar.Y - 2, 4, bar.Height + 4);
            int pct = (int)Math.Round(Norm(a) * 100);
            string txt = compact
                ? a.Value + " (" + pct + "%)   jitter " + a.Noise
                : a.Value + "   (" + pct + "%)     seen " + a.SeenMin + " .. " + a.SeenMax + "     jitter " + a.Noise;
            g.DrawString(txt, small, muted, bar.Right + 8, y + (compact ? 2 : 4));
        }
        else
        {
            g.DrawString("waiting for input...", small, muted, bar.Right + 8, y + (compact ? 2 : 4));
        }
        g.DrawLine(center, bar.X + bar.Width / 2, bar.Y - 2, bar.X + bar.Width / 2, bar.Bottom + 2);
    }

    // One controller in the stacked (all-controllers) layout; returns the next free y
    int DrawSection(Graphics g, JoyDevice d, int x, int y, int width, Font small, Font bold, Brush ink, Brush muted)
    {
        g.DrawString(d.Name, bold, ink, x, y);
        string info = (d.IsXInput ? "XInput slot " + (d.XIndex + 1) : "VID " + d.Vid.ToString("X4") + "  PID " + d.Pid.ToString("X4"))
            + "   |   " + Math.Round(d.Hz) + " reports/s   |   " + d.Axes.Count + " axes, " + d.Buttons.Length + " buttons, " + d.Hats.Count + " hat(s)";
        g.DrawString(info, small, muted, x, y + 20);
        y += 42;

        // Axes in two columns when there is room
        int cols = width >= 900 ? 2 : 1;
        int colW = (width - (cols - 1) * 24) / cols;
        int labelW = 78, textW = 170;
        int barW = Math.Max(80, colW - labelW - textW);
        using (SolidBrush track = new SolidBrush(IdleFill))
        using (SolidBrush range = new SolidBrush(Color.FromArgb(200, 222, 248)))
        using (SolidBrush fill = new SolidBrush(Accent))
        using (Pen center = new Pen(Color.FromArgb(160, 166, 176)))
        {
            for (int i = 0; i < d.Axes.Count; i++)
            {
                int cx = x + (i % cols) * (colW + 24);
                int cy = y + (i / cols) * 22;
                DrawAxisRow(g, d.Axes[i], cx, cy, labelW, barW, true, small, ink, muted, track, range, fill, center);
            }
        }
        if (d.Axes.Count > 0) y += ((d.Axes.Count + cols - 1) / cols) * 22 + 6;

        // Hats in a row
        if (d.HatAngles.Length > 0)
        {
            for (int h = 0; h < d.HatAngles.Length; h++)
            {
                Rectangle hr = new Rectangle(x + h * 110, y + 16, 44, 44);
                DrawHat(g, hr, d.HatAngles[h], d.IsXInput ? "D-pad" : "Hat " + (h + 1), small);
            }
            y += 84;
        }

        // Buttons
        if (d.Buttons.Length > 0)
        {
            int cell = 30;
            int bcols = Math.Max(1, width / cell);
            StringFormat sf = new StringFormat();
            sf.Alignment = StringAlignment.Center; sf.LineAlignment = StringAlignment.Center;
            using (SolidBrush on = new SolidBrush(Accent))
            using (SolidBrush tested = new SolidBrush(TestedFill))
            using (SolidBrush idle = new SolidBrush(IdleFill))
            using (Pen edge = new Pen(Color.FromArgb(200, 205, 212)))
            {
                for (int i = 0; i < d.Buttons.Length; i++)
                {
                    Rectangle r = new Rectangle(x + (i % bcols) * cell, y + (i / bcols) * cell, cell - 4, cell - 4);
                    g.FillRectangle(d.Buttons[i] ? on : (d.Tested[i] ? tested : idle), r);
                    g.DrawRectangle(edge, r);
                    g.DrawString(d.ButtonNames[i], small, d.Buttons[i] ? Brushes.White : ink, r, sf);
                }
            }
            sf.Dispose();
            int done = 0;
            foreach (bool t in d.Tested) { if (t) done++; }
            y += ((d.Buttons.Length + bcols - 1) / bcols) * cell + 2;
            g.DrawString(done + " of " + d.Buttons.Length + " buttons tested", small, muted, x, y);
            y += 18;
        }
        return y;
    }

    protected override void OnPaint(PaintEventArgs e)
    {
        Graphics g = e.Graphics;
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.Clear(BackColor);
        if (DeviceKey != lastKey) { lastKey = DeviceKey; trail1.Clear(); trail2.Clear(); }
        JoyDevice d = JoyMonitor.GetDevice(DeviceKey);
        using (Font small = new Font(Font.FontFamily, 8f))
        using (Font bold = new Font(Font.FontFamily, 10.5f, FontStyle.Bold))
        using (SolidBrush ink = new SolidBrush(Ink))
        using (SolidBrush muted = new SolidBrush(Muted))
        {
            int pad = 14;
            if (DeviceKeys != null)
            {
                int my = pad;
                if (!string.IsNullOrEmpty(Note)) { g.DrawString(Note, small, muted, pad, my); my += 22; }
                int shown = 0;
                using (Pen sep = new Pen(Color.FromArgb(225, 228, 233)))
                {
                    foreach (string k in DeviceKeys)
                    {
                        JoyDevice md = JoyMonitor.GetDevice(k);
                        if (md == null) continue;
                        if (shown > 0) { g.DrawLine(sep, pad, my, Width - pad, my); my += 12; }
                        my = DrawSection(g, md, pad, my, Width - 2 * pad, small, bold, ink, muted) + 12;
                        shown++;
                    }
                }
                if (shown == 0) { g.DrawString("None of this profile's controllers are sending input right now.", Font, muted, pad, my); my += 30; }
                int mneed = my + pad;
                if (Math.Abs(Height - mneed) > 2) Height = mneed;
                return;
            }
            if (d == null)
            {
                g.DrawString(EmptyText, Font, muted, pad, pad);
                if (Height != 80) Height = 80;
                return;
            }
            int y = pad;
            g.DrawString(d.Name + (d.Connected ? "" : "   (disconnected)"), bold, ink, pad, y);
            y += 24;
            string info = (d.IsXInput ? "XInput slot " + (d.XIndex + 1) : "VID " + d.Vid.ToString("X4") + "   PID " + d.Pid.ToString("X4"))
                + "     |     " + Math.Round(d.Hz) + " reports/s"
                + "     |     " + d.Axes.Count + " axes, " + d.Buttons.Length + " buttons, " + d.Hats.Count + " hat(s)";
            g.DrawString(info, small, muted, pad, y);
            y += 30;
            int top = y;

            // Left column: stick plots and hats
            int plot = 150, leftW = 0, ly = top;
            JoyAxis ax1 = Find(d, "X", "Left X"), ay1 = Find(d, "Y", "Left Y");
            JoyAxis ax2 = Find(d, "Rx", "Right X"), ay2 = Find(d, "Ry", "Right Y");
            if (ax2 == null || ay2 == null) { ax2 = Find(d, "Z", null); ay2 = Find(d, "Rz", null); }
            if (ax1 != null && ay1 != null) { DrawPlot(g, new Rectangle(pad, ly + 16, plot, plot), ax1, ay1, trail1, d.IsXInput, small); ly += plot + 34; leftW = plot; }
            if (ax2 != null && ay2 != null) { DrawPlot(g, new Rectangle(pad, ly + 16, plot, plot), ax2, ay2, trail2, d.IsXInput, small); ly += plot + 34; leftW = plot; }
            for (int h = 0; h < d.HatAngles.Length; h++)
            {
                Rectangle hr = new Rectangle(pad + (h % 2) * 80, ly + 16 + (h / 2) * 104, 64, 64);
                DrawHat(g, hr, d.HatAngles[h], d.IsXInput ? "D-pad" : "Hat " + (h + 1), small);
            }
            if (d.HatAngles.Length > 0) { ly += ((d.HatAngles.Length + 1) / 2) * 104 + 8; leftW = Math.Max(leftW, d.HatAngles.Length > 1 ? 144 : 64); }
            int x0 = leftW > 0 ? pad + leftW + 30 : pad;

            // Axis bars
            int ry = top;
            int labelW = 92, textW = 300;
            int barW = Math.Max(120, Width - x0 - labelW - textW - pad);
            g.DrawString("Axes  (light blue = range reached, jitter = movement in the last 0.6 s; hands off should be near 0)", small, muted, x0, ry);
            ry += 20;
            using (SolidBrush track = new SolidBrush(IdleFill))
            using (SolidBrush range = new SolidBrush(Color.FromArgb(200, 222, 248)))
            using (SolidBrush fill = new SolidBrush(Accent))
            using (Pen center = new Pen(Color.FromArgb(160, 166, 176)))
            {
                foreach (JoyAxis a in d.Axes)
                {
                    DrawAxisRow(g, a, x0, ry, labelW, barW, false, small, ink, muted, track, range, fill, center);
                    ry += 28;
                }
            }
            if (d.Axes.Count == 0) { g.DrawString("This controller reports no axes.", small, muted, x0, ry); ry += 20; }
            ry += 12;

            // Button grid
            if (d.Buttons.Length > 0)
            {
                g.DrawString("Buttons  (blue = held now, green = pressed at least once since you opened this or clicked Reset)", small, muted, x0, ry);
                ry += 20;
                int cell = 36;
                int cols = Math.Max(1, (Width - x0 - pad) / cell);
                StringFormat sf = new StringFormat();
                sf.Alignment = StringAlignment.Center; sf.LineAlignment = StringAlignment.Center;
                using (SolidBrush on = new SolidBrush(Accent))
                using (SolidBrush tested = new SolidBrush(TestedFill))
                using (SolidBrush idle = new SolidBrush(IdleFill))
                using (Pen edge = new Pen(Color.FromArgb(200, 205, 212)))
                {
                    for (int i = 0; i < d.Buttons.Length; i++)
                    {
                        Rectangle r = new Rectangle(x0 + (i % cols) * cell, ry + (i / cols) * cell, cell - 5, cell - 5);
                        g.FillRectangle(d.Buttons[i] ? on : (d.Tested[i] ? tested : idle), r);
                        g.DrawRectangle(edge, r);
                        g.DrawString(d.ButtonNames[i], small, d.Buttons[i] ? Brushes.White : ink, r, sf);
                    }
                }
                sf.Dispose();
                int tested2 = 0;
                foreach (bool t in d.Tested) { if (t) tested2++; }
                ry += ((d.Buttons.Length + cols - 1) / cols) * cell + 4;
                g.DrawString(tested2 + " of " + d.Buttons.Length + " buttons tested", small, muted, x0, ry);
                ry += 20;
            }
            int need = Math.Max(ly, ry) + pad;
            if (Math.Abs(Height - need) > 2) Height = need;
        }
    }
}
'@

$script:JoyAvailable = $false
$script:JoyError = ''
try {
    [void](Import-CachedType 'JoySource' $script:JoySource @('System.Windows.Forms', 'System.Drawing') 'JoyMonitor')
    $script:JoyAvailable = $true
} catch {
    $script:JoyError = ($_.Exception.Message -split "`n" | Select-Object -First 6) -join ' '
}

# ---------- Joystick ID probe (winmm): which of the 16 joystick IDs Windows can actually use ----------
# Like the DirectInput check, this runs only in the helper process (Invoke-DiHelper), never inside the app.
$script:JoyIdApiOk = $true
$script:JoyIdProbeSource = @'
using System;
using System.Runtime.InteropServices;

public static class JoyIdProbe
{
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct JOYCAPS
    {
        public ushort wMid; public ushort wPid;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string szPname;
        public uint wXmin, wXmax, wYmin, wYmax, wZmin, wZmax, wNumButtons, wPeriodMin, wPeriodMax;
        public uint wRmin, wRmax, wUmin, wUmax, wVmin, wVmax, wCaps, wMaxAxes, wNumAxes, wMaxButtons;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string szRegKey;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string szOEMVxD;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct JOYINFOEX
    {
        public uint dwSize, dwFlags, dwXpos, dwYpos, dwZpos, dwRpos, dwUpos, dwVpos, dwButtons, dwButtonNumber, dwPOV, dwReserved1, dwReserved2;
    }

    [DllImport("winmm.dll", CharSet = CharSet.Unicode)] static extern int joyGetDevCapsW(int id, ref JOYCAPS caps, int size);
    [DllImport("winmm.dll")] static extern int joyGetPosEx(int id, ref JOYINFOEX info);
    [DllImport("winmm.dll")] static extern int joyConfigChanged(int flags);

    // Result: 0 = working, 165 = no usable device at this ID, 167 = unplugged
    public static int Probe(int id, out int vid, out int pid, out int axes, out int buttons)
    {
        vid = 0; pid = 0; axes = 0; buttons = 0;
        JOYINFOEX info = new JOYINFOEX();
        info.dwSize = (uint)Marshal.SizeOf(typeof(JOYINFOEX));
        info.dwFlags = 255;
        int r = joyGetPosEx(id, ref info);
        JOYCAPS caps = new JOYCAPS();
        if (joyGetDevCapsW(id, ref caps, Marshal.SizeOf(typeof(JOYCAPS))) == 0)
        {
            vid = caps.wMid; pid = caps.wPid; axes = (int)caps.wNumAxes; buttons = (int)caps.wNumButtons;
        }
        return r;
    }

    // Tells winmm / DirectInput the joystick table changed
    public static void NotifyChanged()
    {
        try { joyConfigChanged(0); } catch { }
    }
}
'@

# ---------- DirectInput enumeration + HID open test (what games actually see) ----------
# This C# is NOT loaded into the app. A DirectInput driver fault would kill the whole process with no error,
# so it runs in a short-lived helper process (Invoke-DiHelper) and only its text output comes back.
$script:DiProbeSource = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

[ComImport, Guid("BF798031-483A-4DA2-AA99-5D64ED369700"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IDirectInput8WMin
{
    [PreserveSig] int CreateDevice(ref Guid rguid, out IntPtr dev, IntPtr outer);
    [PreserveSig] int EnumDevices(int devType, [MarshalAs(UnmanagedType.FunctionPtr)] DiEnumCallback cb, IntPtr pvRef, int flags);
    [PreserveSig] int GetDeviceStatus(ref Guid rguid);
}

[UnmanagedFunctionPointer(CallingConvention.StdCall)]
public delegate int DiEnumCallback(IntPtr lpddi, IntPtr pvRef);

public class DiDeviceInfo
{
    public string Name;
    public string Product;
    public string Instance;
    public int Vid;
    public int Pid;
    public int UsagePage;
    public int Usage;
    public int DevType;
}

public static class DiProbe
{
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct DIDEVICEINSTANCEW
    {
        public int dwSize;
        public Guid guidInstance;
        public Guid guidProduct;
        public int dwDevType;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string tszInstanceName;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string tszProductName;
        public Guid guidFFDriver;
        public ushort wUsagePage;
        public ushort wUsage;
    }

    [DllImport("dinput8.dll")]
    static extern int DirectInput8Create(IntPtr hinst, int version, ref Guid riid, [MarshalAs(UnmanagedType.IUnknown)] out object ppv, IntPtr outer);
    [DllImport("kernel32.dll")] static extern IntPtr GetModuleHandle(IntPtr name);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr CreateFileW(string path, uint access, uint share, IntPtr sec, uint disp, uint flags, IntPtr tmpl);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);

    public static string LastError = "";
    static List<DiDeviceInfo> found;

    static int OnDevice(IntPtr p, IntPtr r)
    {
        DIDEVICEINSTANCEW d = (DIDEVICEINSTANCEW)Marshal.PtrToStructure(p, typeof(DIDEVICEINSTANCEW));
        DiDeviceInfo i = new DiDeviceInfo();
        i.Name = d.tszInstanceName; i.Product = d.tszProductName; i.Instance = d.guidInstance.ToString();
        byte[] b = d.guidProduct.ToByteArray();
        i.Vid = b[0] | (b[1] << 8); i.Pid = b[2] | (b[3] << 8);
        i.UsagePage = d.wUsagePage; i.Usage = d.wUsage; i.DevType = d.dwDevType;
        found.Add(i);
        return 1;
    }

    // Game controllers DirectInput can see right now (DI8DEVCLASS_GAMECTRL, attached only)
    public static DiDeviceInfo[] Enumerate() { return Enumerate(1); }

    // flags: 1 = DIEDFL_ATTACHEDONLY, 0 = every device DirectInput knows (attached or not)
    public static DiDeviceInfo[] Enumerate(int flags)
    {
        found = new List<DiDeviceInfo>();
        LastError = "";
        try
        {
            Guid iid = new Guid("BF798031-483A-4DA2-AA99-5D64ED369700");
            object o;
            int hr = DirectInput8Create(GetModuleHandle(IntPtr.Zero), 0x0800, ref iid, out o, IntPtr.Zero);
            if (hr != 0 || o == null) { LastError = "DirectInput8Create failed: 0x" + hr.ToString("X8"); return found.ToArray(); }
            IDirectInput8WMin di = (IDirectInput8WMin)o;
            DiEnumCallback cb = new DiEnumCallback(OnDevice);
            hr = di.EnumDevices(4, cb, IntPtr.Zero, flags);
            GC.KeepAlive(cb);
            if (hr != 0) LastError = "EnumDevices failed: 0x" + hr.ToString("X8");
            Marshal.ReleaseComObject(o);
        }
        catch (Exception ex) { LastError = ex.Message; }
        return found.ToArray();
    }

    [DllImport("hid.dll")] static extern bool HidD_GetPreparsedData(IntPtr h, out IntPtr pp);
    [DllImport("hid.dll")] static extern bool HidD_FreePreparsedData(IntPtr pp);
    [DllImport("hid.dll")] static extern int HidP_GetCaps(IntPtr pp, IntPtr caps);
    [DllImport("hid.dll")] static extern int HidP_GetButtonCaps(int type, IntPtr caps, ref ushort len, IntPtr pp);
    [DllImport("hid.dll")] static extern int HidP_GetValueCaps(int type, IntPtr caps, ref ushort len, IntPtr pp);

    // "page:usage|buttons|axis,axis,..." (axis = page:usage) or "ERR..." - how the device describes itself
    public static string ReadCaps(string path)
    {
        IntPtr h = CreateFileW(path, 0, 3, IntPtr.Zero, 3, 0, IntPtr.Zero);
        if (h == new IntPtr(-1)) return "ERR open " + Marshal.GetLastWin32Error();
        IntPtr pp = IntPtr.Zero;
        IntPtr buf = Marshal.AllocHGlobal(64);
        try
        {
            if (!HidD_GetPreparsedData(h, out pp)) return "ERR preparsed " + Marshal.GetLastWin32Error();
            HidP_GetCaps(pp, buf);
            int usage = (ushort)Marshal.ReadInt16(buf, 0);
            int page = (ushort)Marshal.ReadInt16(buf, 2);
            int nBtnCaps = (ushort)Marshal.ReadInt16(buf, 46);
            int nValCaps = (ushort)Marshal.ReadInt16(buf, 48);
            int buttons = 0;
            System.Text.StringBuilder axes = new System.Text.StringBuilder();
            if (nBtnCaps > 0)
            {
                ushort n = (ushort)nBtnCaps;
                IntPtr bc = Marshal.AllocHGlobal(72 * n);
                try
                {
                    if (HidP_GetButtonCaps(0, bc, ref n, pp) == 0x110000)
                        for (int i = 0; i < n; i++)
                        {
                            IntPtr c = new IntPtr(bc.ToInt64() + 72 * i);
                            bool range = Marshal.ReadByte(c, 12) != 0;
                            int lo = (ushort)Marshal.ReadInt16(c, 56), hi = (ushort)Marshal.ReadInt16(c, 58);
                            buttons += range ? (hi - lo + 1) : 1;
                        }
                }
                finally { Marshal.FreeHGlobal(bc); }
            }
            if (nValCaps > 0)
            {
                ushort n = (ushort)nValCaps;
                IntPtr vc = Marshal.AllocHGlobal(72 * n);
                try
                {
                    if (HidP_GetValueCaps(0, vc, ref n, pp) == 0x110000)
                        for (int i = 0; i < n; i++)
                        {
                            IntPtr c = new IntPtr(vc.ToInt64() + 72 * i);
                            int vp = (ushort)Marshal.ReadInt16(c, 0);
                            bool range = Marshal.ReadByte(c, 12) != 0;
                            int lo = (ushort)Marshal.ReadInt16(c, 56), hi = range ? (ushort)Marshal.ReadInt16(c, 58) : lo;
                            int bits = (ushort)Marshal.ReadInt16(c, 18);
                            for (int u = lo; u <= hi && u - lo < 32; u++)
                            {
                                if (axes.Length > 0) axes.Append(",");
                                axes.Append(vp.ToString("X2") + ":" + u.ToString("X2") + "/" + bits);
                            }
                        }
                }
                finally { Marshal.FreeHGlobal(vc); }
            }
            return page.ToString("X2") + ":" + usage.ToString("X2") + "|" + buttons + "|" + axes.ToString();
        }
        finally
        {
            if (pp != IntPtr.Zero) HidD_FreePreparsedData(pp);
            Marshal.FreeHGlobal(buf);
            CloseHandle(h);
        }
    }

    // 0 = opened fine; 5 = access denied (hidden / filtered); 32 = another program has it open exclusively; 2/3 = not found
    public static int TryOpen(string path, bool readWrite)
    {
        uint access = readWrite ? 0xC0000000u : 0u;
        IntPtr h = CreateFileW(path, access, 3, IntPtr.Zero, 3, 0, IntPtr.Zero);
        if (h == new IntPtr(-1)) return Marshal.GetLastWin32Error();
        CloseHandle(h);
        return 0;
    }
}
'@

# ---------- USB tree (cfgmgr32): which controller, hub and port every device is plugged into ----------
$script:UsbTreeOk = $false
try {
    $script:SrcDevTree = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

public class DevNodeInfo
{
    public string Id;
    public string ParentId;
    public string Desc;
    public string Friendly;
    public string Location;
    public string Service;
    public int Depth;
    public int Problem;
}

public static class DevTree
{
    [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)] static extern int CM_Locate_DevNodeW(out uint dn, string id, uint flags);
    [DllImport("cfgmgr32.dll")] static extern int CM_Get_Child(out uint child, uint dn, uint flags);
    [DllImport("cfgmgr32.dll")] static extern int CM_Get_Sibling(out uint sib, uint dn, uint flags);
    [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)] static extern int CM_Get_Device_IDW(uint dn, StringBuilder buf, int len, uint flags);
    [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)] static extern int CM_Get_DevNode_Registry_PropertyW(uint dn, uint prop, IntPtr type, byte[] buf, ref uint len, uint flags);
    [DllImport("cfgmgr32.dll")] static extern int CM_Get_DevNode_Status(out uint status, out uint problem, uint dn, uint flags);

    static string Id(uint dn)
    {
        StringBuilder sb = new StringBuilder(512);
        return CM_Get_Device_IDW(dn, sb, sb.Capacity, 0) == 0 ? sb.ToString() : "";
    }

    static string Prop(uint dn, uint prop)
    {
        uint len = 0;
        CM_Get_DevNode_Registry_PropertyW(dn, prop, IntPtr.Zero, null, ref len, 0);
        if (len == 0) return "";
        byte[] buf = new byte[len];
        if (CM_Get_DevNode_Registry_PropertyW(dn, prop, IntPtr.Zero, buf, ref len, 0) != 0) return "";
        string s = Encoding.Unicode.GetString(buf, 0, (int)len);
        int z = s.IndexOf('\0');
        return z >= 0 ? s.Substring(0, z) : s;
    }

    // Every present device node in the system, parents before children
    public static DevNodeInfo[] Walk()
    {
        List<DevNodeInfo> list = new List<DevNodeInfo>();
        uint root;
        if (CM_Locate_DevNodeW(out root, null, 0) != 0) return list.ToArray();
        Stack<KeyValuePair<uint, int>> stack = new Stack<KeyValuePair<uint, int>>();
        Dictionary<uint, string> ids = new Dictionary<uint, string>();
        stack.Push(new KeyValuePair<uint, int>(root, 0));
        Dictionary<uint, uint> parentOf = new Dictionary<uint, uint>();
        while (stack.Count > 0 && list.Count < 20000)
        {
            KeyValuePair<uint, int> cur = stack.Pop();
            uint dn = cur.Key;
            DevNodeInfo n = new DevNodeInfo();
            n.Id = Id(dn);
            ids[dn] = n.Id;
            uint p;
            n.ParentId = parentOf.TryGetValue(dn, out p) && ids.ContainsKey(p) ? ids[p] : "";
            n.Desc = Prop(dn, 0x1);       // CM_DRP_DEVICEDESC
            n.Friendly = Prop(dn, 0xD);   // CM_DRP_FRIENDLYNAME
            n.Location = Prop(dn, 0xE);   // CM_DRP_LOCATION_INFORMATION
            n.Service = Prop(dn, 0x5);    // CM_DRP_SERVICE
            n.Depth = cur.Value;
            uint st, prob;
            n.Problem = CM_Get_DevNode_Status(out st, out prob, dn, 0) == 0 ? (int)prob : -1;
            list.Add(n);
            // children, pushed in reverse so they come out in order
            List<uint> kids = new List<uint>();
            uint c;
            if (CM_Get_Child(out c, dn, 0) == 0)
            {
                kids.Add(c);
                uint s;
                while (CM_Get_Sibling(out s, c, 0) == 0) { kids.Add(s); c = s; }
            }
            for (int i = kids.Count - 1; i >= 0; i--) { parentOf[kids[i]] = dn; stack.Push(new KeyValuePair<uint, int>(kids[i], cur.Value + 1)); }
        }
        return list.ToArray();
    }
}
'@
    [void](Import-CachedType 'DevTree' $script:SrcDevTree @() 'DevTree')
    $script:UsbTreeOk = $true
} catch {
    $script:UsbTreeError = $_.Exception.Message
}

# ---------- Process start/stop events (so the poller only works when something actually changed) ----------
$script:ProcWatchSource = @'
using System;
using System.Management;
using System.Runtime.InteropServices;

public static class ProcWatch
{
    static volatile bool dirty = true;
    static ManagementEventWatcher startW, stopW;

    public static string LastError = "";
    public static string Mode = "";

    // WMI event subscriptions are set up on an MTA thread (the UI thread is STA, where this can fail)
    public static bool Start()
    {
        bool ok = false;
        System.Threading.Thread t = new System.Threading.Thread(delegate ()
        {
            ok = TryStart("SELECT ProcessName FROM Win32_ProcessStartTrace", "SELECT ProcessName FROM Win32_ProcessStopTrace", "process trace events");
            if (!ok)
            {
                string first = LastError;
                // Fallback: WMI checks for new/ended processes itself every 2 s (still far cheaper than scanning from PowerShell)
                ok = TryStart("SELECT * FROM __InstanceCreationEvent WITHIN 2 WHERE TargetInstance ISA 'Win32_Process'",
                              "SELECT * FROM __InstanceDeletionEvent WITHIN 2 WHERE TargetInstance ISA 'Win32_Process'", "WMI process events (2 s)");
                if (!ok) LastError = first + " | fallback: " + LastError;
            }
        });
        t.SetApartmentState(System.Threading.ApartmentState.MTA);
        t.IsBackground = true;
        t.Start();
        t.Join(15000);
        return ok;
    }

    static bool TryStart(string startQuery, string stopQuery, string mode)
    {
        try
        {
            startW = new ManagementEventWatcher(new ManagementScope(@"\\.\root\cimv2"), new WqlEventQuery(startQuery));
            stopW = new ManagementEventWatcher(new ManagementScope(@"\\.\root\cimv2"), new WqlEventQuery(stopQuery));
            startW.EventArrived += OnEvent;
            stopW.EventArrived += OnEvent;
            startW.Start();
            stopW.Start();
            Mode = mode;
            return true;
        }
        catch (Exception ex) { LastError = ex.GetType().Name + ": " + ex.Message; Stop(); return false; }
    }

    static void OnEvent(object sender, EventArrivedEventArgs e) { dirty = true; }

    // True once after any process started or stopped
    public static bool TakeDirty() { bool d = dirty; dirty = false; return d; }

    public static void Stop()
    {
        try { if (startW != null) { startW.Stop(); startW.Dispose(); } } catch { }
        try { if (stopW != null) { stopW.Stop(); stopW.Dispose(); } } catch { }
        startW = null; stopW = null;
    }

    [DllImport("psapi.dll")] static extern bool EmptyWorkingSet(IntPtr hProcess);

    // Hands unused memory back to Windows (used when the manager window is closed to the tray)
    public static void TrimMemory()
    {
        GC.Collect();
        GC.WaitForPendingFinalizers();
        GC.Collect();
        try { EmptyWorkingSet(System.Diagnostics.Process.GetCurrentProcess().Handle); } catch { }
    }
}
'@
$script:ProcWatchOk = $false
try {
    [void](Import-CachedType 'ProcWatch' $script:ProcWatchSource @('System.Management') 'ProcWatch')
    $script:ProcWatchLoaded = $true
} catch { $script:ProcWatchLoaded = $false }
$script:LastFullPoll = [DateTime]::MinValue
$script:PollHeartbeatSec = 15

# ---------- Input activity watcher (raw input from every keyboard, mouse, controller and media-key device) ----------
$script:InputActivitySource = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
using System.Windows.Forms;

public class InputActivity : NativeWindow
{
    [StructLayout(LayoutKind.Sequential)] struct RAWINPUTDEVICE { public ushort usUsagePage; public ushort usUsage; public uint dwFlags; public IntPtr hwndTarget; }
    [StructLayout(LayoutKind.Sequential)] struct RAWINPUTHEADER { public uint dwType; public uint dwSize; public IntPtr hDevice; public IntPtr wParam; }
    [StructLayout(LayoutKind.Sequential)] struct LASTINPUTINFO { public uint cbSize; public uint dwTime; }

    [DllImport("user32.dll", SetLastError = true)] static extern bool RegisterRawInputDevices(RAWINPUTDEVICE[] devices, uint count, uint size);
    [DllImport("user32.dll")] static extern uint GetRawInputData(IntPtr hRawInput, uint command, out RAWINPUTHEADER data, ref uint size, uint headerSize);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern uint GetRawInputDeviceInfo(IntPtr hDevice, uint command, StringBuilder data, ref uint size);
    [DllImport("user32.dll")] static extern bool GetLastInputInfo(ref LASTINPUTINFO info);

    static readonly ushort[,] Usages = { { 1, 1 }, { 1, 2 }, { 1, 4 }, { 1, 5 }, { 1, 6 }, { 1, 7 }, { 1, 8 }, { 0x0C, 1 } };
    readonly Dictionary<IntPtr, string> names = new Dictionary<IntPtr, string>();
    readonly Dictionary<string, int> counts = new Dictionary<string, int>();
    readonly Dictionary<string, int> lastTick = new Dictionary<string, int>();
    readonly Dictionary<string, uint> types = new Dictionary<string, uint>();
    public string LastError = "";

    public bool Start()
    {
        CreateHandle(new CreateParams());
        int n = Usages.GetLength(0);
        RAWINPUTDEVICE[] devs = new RAWINPUTDEVICE[n];
        for (int i = 0; i < n; i++) { devs[i].usUsagePage = Usages[i, 0]; devs[i].usUsage = Usages[i, 1]; devs[i].dwFlags = 0x100; devs[i].hwndTarget = Handle; }
        if (!RegisterRawInputDevices(devs, (uint)n, (uint)Marshal.SizeOf(typeof(RAWINPUTDEVICE)))) { LastError = "RegisterRawInputDevices failed: " + Marshal.GetLastWin32Error(); return false; }
        return true;
    }

    public void Stop()
    {
        int n = Usages.GetLength(0);
        RAWINPUTDEVICE[] devs = new RAWINPUTDEVICE[n];
        for (int i = 0; i < n; i++) { devs[i].usUsagePage = Usages[i, 0]; devs[i].usUsage = Usages[i, 1]; devs[i].dwFlags = 0x1; devs[i].hwndTarget = IntPtr.Zero; }
        RegisterRawInputDevices(devs, (uint)n, (uint)Marshal.SizeOf(typeof(RAWINPUTDEVICE)));
        if (Handle != IntPtr.Zero) DestroyHandle();
    }

    string NameOf(IntPtr h)
    {
        if (h == IntPtr.Zero) return "";   // injected by software (SendInput): JoyToKey, Steam Input, macro tools...
        string s;
        if (names.TryGetValue(h, out s)) return s;
        uint size = 0;
        GetRawInputDeviceInfo(h, 0x20000007, null, ref size);
        StringBuilder sb = new StringBuilder((int)size + 2);
        GetRawInputDeviceInfo(h, 0x20000007, sb, ref size);
        s = sb.ToString();
        names[h] = s;
        return s;
    }

    protected override void WndProc(ref Message m)
    {
        if (m.Msg == 0x00FF)
        {
            RAWINPUTHEADER hdr;
            uint size = (uint)Marshal.SizeOf(typeof(RAWINPUTHEADER));
            if (GetRawInputData(m.LParam, 0x10000005, out hdr, ref size, (uint)Marshal.SizeOf(typeof(RAWINPUTHEADER))) != unchecked((uint)-1))
            {
                string key = NameOf(hdr.hDevice);
                int c;
                counts.TryGetValue(key, out c);
                counts[key] = c + 1;
                lastTick[key] = Environment.TickCount;
                types[key] = hdr.dwType;
            }
        }
        base.WndProc(ref m);
    }

    // "type|count|msAgo|devicePath" (type 0 = mouse, 1 = keyboard, 2 = other HID; empty path = input from software)
    public string[] Results()
    {
        List<string> list = new List<string>();
        int now = Environment.TickCount;
        foreach (KeyValuePair<string, int> kv in counts)
            list.Add(types[kv.Key] + "|" + kv.Value + "|" + (now - lastTick[kv.Key]) + "|" + kv.Key);
        return list.ToArray();
    }

    // Milliseconds since Windows last counted user input (what the sleep timer uses)
    public static long IdleMs()
    {
        LASTINPUTINFO li = new LASTINPUTINFO();
        li.cbSize = (uint)Marshal.SizeOf(typeof(LASTINPUTINFO));
        if (!GetLastInputInfo(ref li)) return -1;
        return (long)(uint)(Environment.TickCount - (int)li.dwTime);
    }
}
'@
$script:InputActivityOk = $false
try { [void](Import-CachedType 'InputActivity' $script:InputActivitySource @('System.Windows.Forms') 'InputActivity'); $script:InputActivityOk = $true } catch { $script:InputActivityError = $_.Exception.Message }

# ---------- Paths & Logging ----------
$baseDir = if ($script:SourceScriptPath) { Split-Path -Parent $script:SourceScriptPath } else { $script:AppDir }
$script:BaseIconPng = Join-Path $baseDir 'sc.png'
$script:BaseIconIco = Join-Path $baseDir 'sc.ico'
$script:AppIconPng  = Join-Path $script:AppDir 'sc.png'
$script:AppIconIco  = Join-Path $script:AppDir 'sc.ico'

$script:EmbeddedIconBase64 = 'iVBORw0KGgoAAAANSUhEUgAAACAAAAAgCAYAAABzenr0AAAHBUlEQVR4nJWX229cVxXGf2vvc87MeMZ2xrd46iaeJiGOnaRAmlI16kWqKiEVUdonJCSe+Wt4hxegQHmq4AEhikBVJSi90UZN06TESdzEl4nHju3x3DznshcPx5NMHONJtjSjozWz1/7Ot791ExFRDliKAXEPWABEAblv0u7zPSOgBqF378PLO/DXfZao3AOB9trTw1X22XSQv34MPM5SVUQeD0FfBkyXXk2vw1iDqoIY7tGtitME3/dwcYJqch9UHzymHwAxgrUWFTDW4BCcCi5RnApqPJyxBLk8YjwSdVjfA9nF2Gf1ZcCh6bfAeGmS4zOzOISJiUlWV6v4gU+j2eT57z3Llctf8MmH/6az00INWGNw8cEiPBijgNr0g1NK5WmOHCtzZ3WVsakpBsdGee3NN3n2wgW2Wk2GJ8Y5cvwYSRiBgZj+8joAgCBi8D0fwWDzOa5duYITw2S5TGWtylS5TJDNMVEq8cTRaU7NnmZtfR2by2CshyYpfwfpwFPphlCKxyDpqyOIE0xksUaImm3OvfQqxfFJFleqXPz0M0ZHJvjrH//MdPkoY4fH8X2PsbESG5U1MhIQWJ8djVFNgYi4NFL0PjOCEe0FICKImi4HGM8jFuG5F1/Ay+e5u1mj2WgwfmiE4aFDtFtt6o1tNrY2UVHOzJ4iajZ5/+//YCDwaYZt2E1Gwh4AAma/LNClLQFCVc5duMBUuczS0jIkCYHxuHTxIut37lBdWeHm1a8p5HIcefJJbt1e5KmZGZ576UWaYQfpEwoPJCLdZaAbP5o4yt95hnPnz3P16hU867FWWWUgm6V8pMzcqVN0wpDrN27w1eVLqDVMH3+KOImZmTnFB//6J0tXLiHWouoejQEVQARFyQwVOHn6NNWNLYzxuDl/g+mjR/nR629w+eLHVFYrrNxZ4frXX/LyK6+QqPLNwjcYP2Bxtcq3Tp/By+cRwHoe1lr26tFArwh39WcErDA4MopiqNebbG83IHZYY3nrN7+mWlniyIljTB2bZnHhGu/+7V3K5TKNeovNzRrNdodcfpBicQTnkjR7dv3vBfDA4SJgDYhQLI6w0+6wvnaXu2ubFMcmmP/vPBvra5ROzvHaGz/k+6//gJGnTlDfrjF/7TrZXJ6N9U1qW3XCMKJQGNyl1uFc8hACr6e2dUWR/kcVG3hEUUy70aI4PMzkxDi+X+L5l1/gxz/9CeOlEocDn5//8hf84VdvsXTzFs4J9Vab7do2qJDJ5VJGEdQ9zICX7J7XvQaNEsRYsJbYORrtNqFGRK0GuYal1djm6/mr2IE8PytNo6q88/Y7fP7RJwSBT5DNUqvXyBSGaXdCnJf6chhIEsQpomnZVsBjLwWAOgVPaDab2EJMLp+judVmbb1KqfQEK19e5k+/f5sTJ+eIw4i//PZ3UBhgZm6GpeUl1AYUBgu0Ox1arVbPDfd0MPtqQHvYUGF7q4YjwfoeheFhaptbCHD6u+cgivjw/ff54L33sAMFZs6cpdXeYafVpjgyihohjDvUarXUr+vppB6QnRFF07oPZrcAeYhvUc9n4uQsuYE8ja0arrPDxp1Vjp2YYWJklJGxcZLYUavXqawsc2vxGyanpsgUCnjZDGEYsnT5MwhDSBy4ZBdIWl1VwMMYcA4UjEhafp2iiaI42tvbFIeLRJkMJpvD2oBbCwvcra4yMjZGHDtqG1s4lCeOTJMrDOL5lmw2y8LyItqJQBVxDnGKFSHpRpwxD/YDhpR6B5AoRpTmapVWfojZuTNs1mrUsw2Ko6PcXauiRkkkIVccZGLyScSkB2cCj4X5azSr6ynliSIOTI8K7kXBXkuqAU0Th1N0J6KycIt84RCzZ79Nvd2k1a5TPl7G9w0uTkjUEDvDwMAgHsLFjz+icuMmGnfApW/f9d0jt10A+xhB0xLqYqxnSaKIq5e+oNZscmL2FDevzzNxeAx1EZnMAIilUllj7vTTfPqfz1mdnwdN8BBil6Bpc7/njC7riUN2G8+YhIQEJwmQoEmEKeQ4/9LzHDtZZqdxl+tffU5OHHnfY/HGAq2tbc6enGE4sDSqywwEytz5p5l95mkST0ATRBJUUt8xSdobKODc/ylG97A6LAJJQnV5mdHBIUYGh2jW6/gqTI6OM5QdYL1SIQlDRg4N48IOh0eLlI8eRVB6u/69nZFo37lAsNkCE6USYRQRx3Gaoq0lyGQIOx3yhSEODQ9z+/ZtRsfGaDQa7OzsEAQBWxsbRM1N5IDesD+AIIfbpSsIAsIwxHoezjkkNeP7Ps45jDHEcZSmchTnHC5qcdCs0heAYNP+wLm0u5E0VYsRVEF2mxjVVOndkfF++Y15WHqPDOBBMA87EtCeCWnfbfGBXh9jON0Pp3YLx6O7eVwA2peggyefftv/B05/UBJGARpNAAAAAElFTkSuQmCC'

if (-not (Test-Path -LiteralPath $script:AppDir)) {
    New-Item -ItemType Directory -Path $script:AppDir -Force | Out-Null
}

# Log levels: Disabled = nothing is written, Info = what the app did, Debug = Info plus detailed diagnostics
$script:LogLevels    = @('Disabled', 'Info', 'Debug')
$script:LogRank      = @{ Disabled = 0; Info = 1; Debug = 2 }
$script:LogLevelRank = 1
$script:LogOnce      = @{}

function Set-LogLevel([string]$Level) {
    if ($script:LogRank.ContainsKey($Level)) { $script:LogLevelRank = [int]$script:LogRank[$Level] }
}

function Write-Log([string]$Message, [string]$Level = 'Info') {
    try {
        $want = [int]$script:LogRank[$Level]
        if ($script:LogLevelRank -lt 1 -or $want -gt $script:LogLevelRank) { return }
        if ((Test-Path -LiteralPath $script:LogPath) -and (Get-Item -LiteralPath $script:LogPath).Length -gt 1MB) {
            Remove-Item -LiteralPath $script:LogPath -Force
        }
        $tag = if ($want -ge 2) { 'DEBUG' } else { 'INFO ' }
        Add-Content -LiteralPath $script:LogPath -Value ("{0}  [{1}]  {2}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $tag, $Message)
    } catch { }
}

# Debug message that is written only once per key (keeps repeating poll-loop failures out of the log)
function Write-LogOnce([string]$Key, [string]$Message) {
    if ($script:LogOnce.ContainsKey($Key)) { return }
    $script:LogOnce[$Key] = $true
    Write-Log $Message 'Debug'
}

Write-Log "Dynamic Controller Profile Monitor v$($script:AppVersion) Initializing... (Source: '$($script:SourceScriptPath)')"

# ---------- Launch at Startup ----------
function Test-Startup {
    $task = Get-ScheduledTask -TaskName $script:TaskName -ErrorAction SilentlyContinue
    return ($null -ne $task) -and (Test-Path -LiteralPath $script:LocalPs1)
}

function Set-Startup([bool]$Enable) {
    if ($Enable) {
        if (-not (Test-Path -LiteralPath $script:AppDir)) {
            New-Item -ItemType Directory -Path $script:AppDir -Force | Out-Null
        }

        if ($script:SourceScriptPath -and (Test-Path -LiteralPath $script:SourceScriptPath)) {
            if ($script:SourceScriptPath -ine $script:LocalPs1) {
                Copy-Item -LiteralPath $script:SourceScriptPath -Destination $script:LocalPs1 -Force
            }
        } elseif ($script:CapturedScriptBody) {
            Set-Content -LiteralPath $script:LocalPs1 -Value $script:CapturedScriptBody -Encoding UTF8
        } elseif (-not (Test-Path -LiteralPath $script:LocalPs1)) {
            $dlg = New-Object System.Windows.Forms.OpenFileDialog
            $dlg.Filter = 'PowerShell Scripts (*.ps1)|*.ps1'
            $dlg.Title = 'Locate ControllerProfileMonitor.ps1 to Copy for Startup'
            if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
                Copy-Item -LiteralPath $dlg.FileName -Destination $script:LocalPs1 -Force
                $script:SourceScriptPath = $dlg.FileName
            }
            $dlg.Dispose()
        }

        if (-not (Test-Path -LiteralPath $script:LocalPs1)) {
            throw "Could not copy script to '$($script:LocalPs1)' because no source file was selected or resolved."
        }

        $user = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
        if ([string]::IsNullOrWhiteSpace($user)) {
            $user = if ($env:USERDOMAIN) { "$env:USERDOMAIN\$env:USERNAME" } else { $env:USERNAME }
        }

        $action = New-ScheduledTaskAction -Execute (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') `
            -Argument ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}"' -f $script:LocalPs1)
        $trigger = New-ScheduledTaskTrigger -AtLogOn -User $user
        $trigger.Delay = 'PT15S'
        $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Highest
        $settings = New-ScheduledTaskSettingsSet `
            -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
            -ExecutionTimeLimit ([TimeSpan]::Zero) `
            -MultipleInstances IgnoreNew

        Register-ScheduledTask -TaskName $script:TaskName -Action $action -Trigger $trigger `
            -Principal $principal -Settings $settings -Force -ErrorAction Stop | Out-Null
        Write-Log "Launch at Startup enabled for '$user' -> '$($script:LocalPs1)'."
    } else {
        Unregister-ScheduledTask -TaskName $script:TaskName -Confirm:$false -ErrorAction SilentlyContinue
        Write-Log 'Launch at Startup disabled.'
    }
}

# ---------- Install copy, Desktop shortcut, first run & updates ----------
$script:Utf8Bom = New-Object System.Text.UTF8Encoding($true)

function Get-ScriptVersionFromText([string]$Text) {
    if ($Text -and $Text -match '(?m)^\s*\$script:AppVersion\s*=\s*''([0-9]+(?:\.[0-9]+){1,3})''') {
        try { return [version]$Matches[1] } catch { }
    }
    return $null
}

function Get-ScriptVersionFromFile([string]$Path) {
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return $null }
    try { return Get-ScriptVersionFromText ([System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)) } catch { return $null }
}

# Makes sure %LOCALAPPDATA%\SCMonitor\ControllerProfileMonitor.ps1 exists (the copy used by the shortcut, startup task and updates).
function Ensure-LocalCopy {
    if (-not (Test-Path -LiteralPath $script:AppDir)) {
        New-Item -ItemType Directory -Path $script:AppDir -Force | Out-Null
    }
    try {
        if ($script:SourceScriptPath -and (Test-Path -LiteralPath $script:SourceScriptPath)) {
            if ($script:SourceScriptPath -ine $script:LocalPs1) {
                Copy-Item -LiteralPath $script:SourceScriptPath -Destination $script:LocalPs1 -Force
                Write-Log "Saved a copy of the script to '$($script:LocalPs1)'."
            }
        } elseif ($script:CapturedScriptBody) {
            [System.IO.File]::WriteAllText($script:LocalPs1, $script:CapturedScriptBody, $script:Utf8Bom)
            Write-Log "Saved a copy of the script to '$($script:LocalPs1)'."
        } elseif (-not (Test-Path -LiteralPath $script:LocalPs1)) {
            [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
            $text = (Invoke-WebRequest -Uri "$($script:RepoScriptUrl)?t=$([DateTime]::UtcNow.Ticks)" -UseBasicParsing -TimeoutSec 20).Content
            [System.IO.File]::WriteAllText($script:LocalPs1, $text, $script:Utf8Bom)
            Write-Log "Downloaded the script to '$($script:LocalPs1)'."
        }
    } catch {
        Write-Log "Could not save the local copy: $($_.Exception.Message)"
    }
    return (Test-Path -LiteralPath $script:LocalPs1)
}

# Keeps the installed copy current when a same-or-newer version is launched from somewhere else (e.g. Downloads).
function Sync-LocalCopy {
    if (-not $script:SourceScriptPath -or $script:SourceScriptPath -ieq $script:LocalPs1) { return }
    if (-not (Test-Path -LiteralPath $script:LocalPs1)) { return }   # first run handles a missing copy
    $installed = Get-ScriptVersionFromFile $script:LocalPs1
    if (-not $installed -or [version]$script:AppVersion -ge $installed) {
        try {
            Copy-Item -LiteralPath $script:SourceScriptPath -Destination $script:LocalPs1 -Force
            Write-Log "Refreshed installed copy with v$($script:AppVersion) from '$($script:SourceScriptPath)'."
        } catch {
            Write-Log "Could not refresh installed copy: $($_.Exception.Message)"
        }
    }
}

function Ensure-AppIcon {
    if (Test-Path -LiteralPath $script:AppIconIco) { return }
    try {
        if (Test-Path -LiteralPath $script:BaseIconIco) {
            Copy-Item -LiteralPath $script:BaseIconIco -Destination $script:AppIconIco -Force
            return
        }
    } catch { }
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest -Uri $script:IconRepoUrl -OutFile $script:AppIconIco -UseBasicParsing -TimeoutSec 20
        return
    } catch { }
    try {
        # Last resort: save the tray icon that is already loaded
        $fs = [System.IO.File]::Create($script:AppIconIco)
        try { $script:Tray.Icon.Save($fs) } finally { $fs.Dispose() }
    } catch { }
}

function New-AppShortcut([string]$Path) {
    $shell = New-Object -ComObject WScript.Shell
    try {
        $lnk = $shell.CreateShortcut($Path)
        $lnk.TargetPath = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $lnk.Arguments = ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}"' -f $script:LocalPs1)
        $lnk.WorkingDirectory = $script:AppDir
        $lnk.WindowStyle = 7
        $lnk.Description = "$($script:AppName) v$($script:AppVersion)"
        if (Test-Path -LiteralPath $script:AppIconIco) { $lnk.IconLocation = "$($script:AppIconIco),0" }
        $lnk.Save()
    } finally {
        [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($shell)
    }
}

function Set-DesktopShortcut {
    try {
        Ensure-AppIcon
        New-AppShortcut -Path $script:DesktopLnk
        Write-Log "Desktop shortcut created: '$($script:DesktopLnk)'."
        return $true
    } catch {
        Write-Log "Desktop shortcut failed: $($_.Exception.Message)"
        return $false
    }
}

# First-run window: three options confirmed with Continue (same as cs2tility)
function Show-FirstRunDialog {
    $d = New-Object System.Windows.Forms.Form
    $d.Text = "$($script:AppName) - Welcome"
    $d.FormBorderStyle = 'FixedDialog'
    $d.ControlBox = $false
    $d.MinimizeBox = $false
    $d.MaximizeBox = $false
    $d.StartPosition = 'CenterScreen'
    $d.TopMost = $true
    $d.ClientSize = New-Object System.Drawing.Size(420, 298)
    try { $d.Icon = $script:Tray.Icon } catch { }

    $lbl = New-Object System.Windows.Forms.Label
    $lbl.Text = "Welcome to $($script:AppName).  A tray app that switches your controllers, companion apps, audio devices and mic hotkeys per game profile.  Thank you for downloading! You can access the app any time via your systray.`n`nIt was saved to $($script:AppDir) and a shortcut was added to your Desktop.`n`nChoose your first-run settings (you can change them later in Settings):"
    $lbl.AutoSize = $false
    $lbl.Size = New-Object System.Drawing.Size(392, 132)
    $lbl.Location = New-Object System.Drawing.Point(14, 12)

    $c1 = New-Object System.Windows.Forms.CheckBox
    $c1.Text = 'Launch at Startup'
    $c1.AutoSize = $true
    $c1.Checked = $true
    $c1.Location = New-Object System.Drawing.Point(20, 152)

    $c2 = New-Object System.Windows.Forms.CheckBox
    $c2.Text = 'Check for updates at startup'
    $c2.AutoSize = $true
    $c2.Checked = $true
    $c2.Location = New-Object System.Drawing.Point(20, 182)

    $c3 = New-Object System.Windows.Forms.CheckBox
    $c3.Text = 'Install updates automatically'
    $c3.AutoSize = $true
    $c3.Checked = $false
    $c3.Location = New-Object System.Drawing.Point(44, 212)

    $c2.Add_CheckedChanged({
        $c3.Enabled = $c2.Checked
        if (-not $c2.Checked) { $c3.Checked = $false }
    })

    $btn = New-Object System.Windows.Forms.Button
    $btn.Text = 'Continue'
    $btn.Size = New-Object System.Drawing.Size(110, 30)
    $btn.Location = New-Object System.Drawing.Point(296, 252)
    $btn.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $d.AcceptButton = $btn

    $d.Controls.AddRange(@($lbl, $c1, $c2, $c3, $btn))
    [void]$d.ShowDialog()
    $result = [pscustomobject]@{ Startup = $c1.Checked; CheckUpdates = $c2.Checked; AutoUpdate = ($c2.Checked -and $c3.Checked) }
    $d.Dispose()
    return $result
}

# First run: save a local copy, add the Desktop shortcut and show the Welcome window (asked only once)
function Invoke-FirstRun {
    if ([bool]$script:AppSettings.FirstRunDone) { return }
    Write-Log 'First run: setting up the local copy and the Desktop shortcut.'
    $ok = $false
    try { $ok = [bool](Ensure-LocalCopy) } catch { Write-Log "First run: could not save a local copy: $($_.Exception.Message)" }
    if (-not $ok) { return }   # e.g. offline when started via irm | iex: try again next start

    try {
        if (-not (Test-Path -LiteralPath $script:DesktopLnk)) { [void](Set-DesktopShortcut) }
    } catch { Write-Log "First run: Desktop shortcut failed: $($_.Exception.Message)" }

    $choice = Show-FirstRunDialog
    if ($choice.Startup -and -not (Test-Startup)) {
        try { Set-Startup $true }
        catch {
            Write-Log "First run: Launch at Startup failed: $($_.Exception.Message)"
            [void][System.Windows.Forms.MessageBox]::Show("Could not enable Launch at Startup:`n$($_.Exception.Message)", $script:AppName)
        }
    } elseif (-not $choice.Startup) {
        Write-Log 'First run: Launch at Startup declined.'
    }
    $script:AppSettings.AutoCheckUpdates = [bool]$choice.CheckUpdates
    $script:AppSettings.AutoUpdate = ([bool]$choice.CheckUpdates -and [bool]$choice.AutoUpdate)
    Write-Log "First run: launch at startup=$($choice.Startup), check for updates at startup=$($script:AppSettings.AutoCheckUpdates), auto-update=$($script:AppSettings.AutoUpdate)."
    $script:AppSettings.FirstRunDone = $true
    Save-Config
}

function Restart-App([string]$ScriptPath) {
    # Same clean-up as Exit, then start the new copy once the single-instance mutex is released
    if (-not $ScriptPath) { $ScriptPath = if (Test-Path -LiteralPath $script:LocalPs1) { $script:LocalPs1 } else { $script:SourceScriptPath } }
    Write-Log "Restarting from '$ScriptPath'..."
    $script:Exiting = $true
    try { $script:Timer.Stop() } catch { }
    try { $script:BgTimer.Stop() } catch { }
    try { if ($script:UI) { Stop-JoyTest; $script:UI.LogTimer.Stop(); $script:UI.Form.Close() } } catch { }
    try { if ($script:UpdateTimer) { $script:UpdateTimer.Stop() } } catch { }
    try { if ($script:MicStateTimer) { $script:MicStateTimer.Stop() } } catch { }
    Save-Config
    Apply-ProfileState -TargetProfileName ''
    try { [PushToTalk]::Shutdown() } catch { }
    try { $script:Mutex.ReleaseMutex() } catch { }
    try { $script:Mutex.Dispose() } catch { }
    $script:Mutex = $null
    if ($script:SessionMarker) { Clear-SessionMarker }
    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    Start-Process -FilePath $psExe -WindowStyle Hidden -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}"' -f $ScriptPath)
    $script:Tray.Visible = $false
    $script:Tray.Dispose()
    [System.Windows.Forms.Application]::Exit()
}

# $Silent = $true: the automatic startup check (only speaks up when an update is available; errors go to the log).
function Check-ForUpdate([bool]$Silent = $false) {
    $tmp = Join-Path $script:AppDir 'ControllerProfileMonitor.update.tmp'
    try {
        if (-not (Test-Path -LiteralPath $script:AppDir)) { New-Item -ItemType Directory -Path $script:AppDir -Force | Out-Null }
        try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }

        # Query string defeats GitHub's short-lived raw-file cache
        $url = '{0}?nocache={1}' -f $script:RepoScriptUrl, [DateTime]::UtcNow.Ticks
        Write-Log ("Update check started ({0}): {1}" -f $(if ($Silent) { 'startup' } else { 'manual' }), $script:RepoScriptUrl)
        Invoke-WebRequest -Uri $url -OutFile $tmp -UseBasicParsing -TimeoutSec 20 -Headers @{ 'Cache-Control' = 'no-cache'; 'Pragma' = 'no-cache' } -ErrorAction Stop

        $text = [System.IO.File]::ReadAllText($tmp, [System.Text.Encoding]::UTF8)
        $remoteVer = Get-ScriptVersionFromText $text
        if (-not $remoteVer) { throw 'The published script has no version number.' }
        $localVer = [version]$script:AppVersion
        Write-Log "Update check: installed v$localVer, published v$remoteVer."
        if ($remoteVer -gt $localVer) { $script:LastUpdateResult = "v$remoteVer available (checked $(Get-Date -Format 'HH:mm'))" }

        if ($remoteVer -le $localVer) {
            Write-Log "Update check: up to date (v$localVer)."
            $script:LastUpdateResult = "Up to date (checked $(Get-Date -Format 'HH:mm'))"
            if (-not $Silent) {
                [void][System.Windows.Forms.MessageBox]::Show("You're up to date.`n`nInstalled version: $localVer`nLatest published version: $remoteVer`n`n(Checked: $($script:RepoScriptUrl))", $script:AppName)
            }
            return
        }

        # Never replace the running script with something that does not parse
        $tokens = $null
        $errs = $null
        [void][System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$tokens, [ref]$errs)
        if ($errs -and $errs.Count -gt 0) { throw 'The downloaded script failed a syntax check, so the update was skipped.' }

        # Auto-update (startup check only): install without asking, but never while a profile is active
        $auto = $Silent -and [bool]$script:AppSettings.AutoCheckUpdates -and [bool]$script:AppSettings.AutoUpdate
        if ($auto) {
            if ($script:ActiveProfileName) {
                Write-Log "Auto-update to v$remoteVer postponed: profile '$($script:ActiveProfileName)' is active. It will be retried at the next start."
                return
            }
            Write-Log "Auto-update: installing v$remoteVer."
        } else {
            $ans = [System.Windows.Forms.MessageBox]::Show(
                "A new version is available.`n`nInstalled: $localVer`nLatest: $remoteVer`n`nDownload it and restart now?",
                "$($script:AppName) - Update",
                [System.Windows.Forms.MessageBoxButtons]::YesNo,
                [System.Windows.Forms.MessageBoxIcon]::Question)
            if ($ans -ne [System.Windows.Forms.DialogResult]::Yes) { Write-Log "Update to v$remoteVer declined."; return }
        }

        # Replace the script that is running (or the AppData copy when started via irm | iex)
        $primary = if ($script:SourceScriptPath -and (Test-Path -LiteralPath $script:SourceScriptPath)) { $script:SourceScriptPath } else { $script:LocalPs1 }
        [System.IO.File]::WriteAllText($primary, $text, $script:Utf8Bom)
        # Keep the startup / shortcut copy in step as well
        if (($primary -ine $script:LocalPs1) -and (Test-Path -LiteralPath $script:LocalPs1)) {
            try { [System.IO.File]::WriteAllText($script:LocalPs1, $text, $script:Utf8Bom) }
            catch { Write-Log "Could not update startup copy: $($_.Exception.Message)" }
        }
        Write-Log "Updated v$localVer -> v$remoteVer ($primary). Restarting."
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        Restart-App $primary
    } catch {
        Write-Log "Update check failed: $($_.Exception.Message)"
        $script:LastUpdateResult = "Check failed at $(Get-Date -Format 'HH:mm')"
        if (-not $Silent) {
            [void][System.Windows.Forms.MessageBox]::Show("Update check failed:`n$($_.Exception.Message)", $script:AppName)
        }
    } finally {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    }
}

# ---------- Configuration Management ----------
$script:Profiles = [System.Collections.ArrayList]::new()

# Main default audio devices Windows returns to when no trigger exe is running and no profile is active.
# An empty Id means "don't manage that device type".
$script:DefaultAudio = [pscustomobject]@{
    OutputId   = ''
    OutputName = ''
    InputId    = ''
    InputName  = ''
}

# ---------- Push-to-Talk settings model ----------
# Global:  { Enabled; Inputs=@({Id;Name}); Hotkeys=@({Vk;Mods}); DelayMs }
# Profile: { Mode = 'Global' | 'Custom' | 'Off'; Inputs; Hotkeys; DelayMs }
# Mods bit flags: 1 = Ctrl, 2 = Shift, 4 = Alt, 8 = Win. Vk = Windows virtual-key code (0x04-0x06 = mouse buttons).
$script:PttDefaultDelayMs = 150
$script:PttSuspended      = $false
$script:PttStatus         = 'Off'
$script:PttActive         = $false

# HotkeyMode: 'PushToTalk' (muted until held), 'PushToMute' (live until held), 'Toggle' (each press flips muted/live)
$script:PttHotkeyModes = @('PushToTalk', 'PushToMute', 'Toggle')

function New-PttSettings([bool]$IsProfile = $false) {
    if ($IsProfile) {
        return [pscustomobject]@{ Mode = 'Global'; HotkeyMode = 'PushToTalk'; Inputs = @(); Hotkeys = @(); DelayMs = $script:PttDefaultDelayMs }
    }
    return [pscustomobject]@{ Enabled = $false; HotkeyMode = 'PushToTalk'; Inputs = @(); Hotkeys = @(); DelayMs = $script:PttDefaultDelayMs }
}

function Get-PttHotkeyModeText([string]$HotkeyMode) {
    switch ($HotkeyMode) {
        'PushToMute' { return 'Push-to-Mute' }
        'Toggle'     { return 'Toggle' }
    }
    return 'Push-to-Talk'
}

function ConvertTo-PttSettings($Raw, [bool]$IsProfile = $false) {
    $s = New-PttSettings -IsProfile $IsProfile
    if (-not $Raw) { return $s }
    if ($IsProfile) {
        if (@('Global', 'Custom', 'Off') -contains [string]$Raw.Mode) { $s.Mode = [string]$Raw.Mode }
    } else {
        $s.Enabled = [bool]$Raw.Enabled
    }
    if ($script:PttHotkeyModes -contains [string]$Raw.HotkeyMode) { $s.HotkeyMode = [string]$Raw.HotkeyMode }
    $s.Inputs = @($Raw.Inputs | Where-Object { $_ -and $_.Id } | ForEach-Object {
        [pscustomobject]@{ Id = [string]$_.Id; Name = [string]$_.Name }
    })
    $s.Hotkeys = @($Raw.Hotkeys | Where-Object { $_ -and ([int]$_.Vk -gt 0) } | ForEach-Object {
        [pscustomobject]@{ Vk = [int]$_.Vk; Mods = [int]$_.Mods }
    })
    $delay = $script:PttDefaultDelayMs
    if ($null -ne $Raw.DelayMs) { $delay = [int]$Raw.DelayMs }
    $s.DelayMs = [Math]::Max(0, [Math]::Min(1000, $delay))
    return $s
}

$script:GlobalPtt = New-PttSettings -IsProfile $false

# App-level settings (first-run flag, update preference)
$script:AppSettings = [pscustomobject]@{
    FirstRunDone      = $false
    AutoCheckUpdates  = $false
    AutoUpdate        = $false
    LogLevel          = 'Info'
    ShowNotifications = $true
    AutoFixInterfaces = $true
    CacheCompiledHelpers = $true
    SafetyCheck15s    = $true
}

# ---------- Profile model ----------
# Per-profile performance options (applied while the profile is active, reverted when it ends)
$script:PriorityChoices = @('Default', 'Normal', 'AboveNormal', 'High')

function New-PerfSettings {
    return [pscustomobject]@{
        PowerPlan         = ''      # power plan GUID ('' = don't change)
        PowerPlanName     = ''
        UsbSuspendOff     = $false  # USB selective suspend off (stops controllers dropping out)
        MouseAccelOff     = $false  # "Enhance pointer precision" off
        FlushDns          = $false  # clear the DNS cache when the profile activates
        TriggerPriority   = 'Default'
        CloseApps         = @()     # .exe paths/names closed while the profile is active
        RestartClosedApps = $true
    }
}

function ConvertTo-PerfSettings($Raw) {
    $s = New-PerfSettings
    if (-not $Raw) { return $s }
    $s.PowerPlan     = [string]$Raw.PowerPlan
    $s.PowerPlanName = [string]$Raw.PowerPlanName
    $s.UsbSuspendOff = [bool]$Raw.UsbSuspendOff
    $s.MouseAccelOff = [bool]$Raw.MouseAccelOff
    $s.FlushDns      = [bool]$Raw.FlushDns
    if ($script:PriorityChoices -contains [string]$Raw.TriggerPriority) { $s.TriggerPriority = [string]$Raw.TriggerPriority }
    $s.CloseApps = @($Raw.CloseApps | Where-Object { $_ } | ForEach-Object { [string]$_ })
    if ($null -ne $Raw.RestartClosedApps) { $s.RestartClosedApps = [bool]$Raw.RestartClosedApps }
    return $s
}

function New-ProfileObject([string]$Name) {
    return [pscustomobject]@{
        Name               = $Name
        DeviceIds          = @()
        TriggerExes        = @()
        SecondaryExes      = @()
        AudioOutputId      = ''
        AudioOutputName    = ''
        AudioInputId       = ''
        AudioInputName     = ''
        Ptt                = (New-PttSettings -IsProfile $true)
        EnforceDeviceOrder = $false   # re-enable the controllers one by one, in DeviceIds order
        DeviceOrderDelayMs = 750
        Perf               = (New-PerfSettings)
    }
}

function ConvertTo-ProfileObject($Raw) {
    $o = New-ProfileObject ([string]$Raw.Name)
    $o.DeviceIds       = @($Raw.DeviceIds | Where-Object { $_ } | ForEach-Object { [string]$_ })
    $o.TriggerExes     = @($Raw.TriggerExes | Where-Object { $_ } | ForEach-Object { [string]$_ })
    $o.SecondaryExes   = @($Raw.SecondaryExes | Where-Object { $_ } | ForEach-Object { [string]$_ })
    $o.AudioOutputId   = [string]$Raw.AudioOutputId
    $o.AudioOutputName = [string]$Raw.AudioOutputName
    $o.AudioInputId    = [string]$Raw.AudioInputId
    $o.AudioInputName  = [string]$Raw.AudioInputName
    $o.Ptt             = ConvertTo-PttSettings $Raw.Ptt $true
    $o.EnforceDeviceOrder = [bool]$Raw.EnforceDeviceOrder
    if ($null -ne $Raw.DeviceOrderDelayMs) { $o.DeviceOrderDelayMs = [Math]::Max(100, [Math]::Min(5000, [int]$Raw.DeviceOrderDelayMs)) }
    $o.Perf = ConvertTo-PerfSettings $Raw.Perf
    return $o
}

# Deep copy through JSON (used by Duplicate and Export)
function Copy-ProfileObject($ProfileObj, [string]$NewName) {
    $c = ConvertTo-ProfileObject (($ProfileObj | ConvertTo-Json -Depth 10) | ConvertFrom-Json)
    if ($NewName) { $c.Name = $NewName }
    return $c
}

function Get-UniqueProfileName([string]$Base) {
    $name = $Base
    $n = 2
    while ($script:Profiles | Where-Object { $_.Name -ieq $name }) { $name = "$Base ($n)"; $n++ }
    return $name
}

# Usage statistics per profile (persisted) and for this session
$script:ProfileStats    = @{}          # name -> { Activations; TotalSeconds; LastActive (ISO time) }
$script:SessionStart    = Get-Date
$script:SessionSwitches = 0
$script:ActiveSince     = $null
$script:LastUpdateResult = 'Not checked this session'

function Get-ProfileStat([string]$Name) {
    if (-not $script:ProfileStats.ContainsKey($Name)) {
        $script:ProfileStats[$Name] = [pscustomobject]@{ Activations = 0; TotalSeconds = 0; LastActive = '' }
    }
    return $script:ProfileStats[$Name]
}

# Called whenever the active profile changes
function Update-ProfileStats([string]$Prev, [string]$Next) {
    $now = Get-Date
    if ($Prev -and $script:ActiveSince) {
        $st = Get-ProfileStat $Prev
        $st.TotalSeconds = [int]$st.TotalSeconds + [int]($now - $script:ActiveSince).TotalSeconds
        $st.LastActive = $now.ToString('o')
    }
    if ($Next) {
        $st = Get-ProfileStat $Next
        $st.Activations = [int]$st.Activations + 1
        $st.LastActive = $now.ToString('o')
        $script:ActiveSince = $now
    } else {
        $script:ActiveSince = $null
    }
    $script:SessionSwitches++
}

function Get-ProfileActiveSeconds([string]$Name) {
    $total = 0
    if ($script:ProfileStats.ContainsKey($Name)) { $total = [int]$script:ProfileStats[$Name].TotalSeconds }
    if ($Name -eq $script:ActiveProfileName -and $script:ActiveSince) { $total += [int]((Get-Date) - $script:ActiveSince).TotalSeconds }
    return $total
}

function Format-Duration([double]$Seconds) {
    $t = [TimeSpan]::FromSeconds([Math]::Max(0, $Seconds))
    if ($t.TotalHours -ge 1) { return ('{0}h {1:00}m' -f [int][Math]::Floor($t.TotalHours), $t.Minutes) }
    if ($t.TotalMinutes -ge 1) { return ('{0}m {1:00}s' -f $t.Minutes, $t.Seconds) }
    return ('{0}s' -f $t.Seconds)
}

function Format-Ago([string]$Iso) {
    if (-not $Iso) { return 'never' }
    try { $d = [DateTime]::Parse($Iso, $null, [System.Globalization.DateTimeStyles]::RoundtripKind) } catch { return '' }
    $span = (Get-Date) - $d
    if ($span.TotalMinutes -lt 1) { return 'just now' }
    if ($span.TotalHours -lt 1) { return "$([int]$span.TotalMinutes) min ago" }
    if ($span.TotalDays -lt 1) { return "$([int]$span.TotalHours) h ago" }
    return $d.ToString('yyyy-MM-dd HH:mm')
}

# Registry backups for the system-wide tweaks (tweak id -> list of original values)
$script:TweakBackups = @{}
# What the active profile changed (power plan, USB suspend, mouse, closed apps), so it can be put back
$script:PerfState = $null

function Save-Config {
    try {
        $payload = [pscustomobject]@{
            Settings     = $script:AppSettings
            DefaultAudio = $script:DefaultAudio
            GlobalPtt    = $script:GlobalPtt
            TweakBackups = $script:TweakBackups
            ProfileStats = $script:ProfileStats
            PerfRestore  = $script:PerfState
            Profiles     = @($script:Profiles)
        }
        $payload | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $script:ConfigPath -Encoding UTF8
        Write-Log "Saved $($script:Profiles.Count) profile(s) to profiles_config.json." 'Debug'
    } catch {
        Write-Log "Config save failed: $($_.Exception.Message)"
    }
}

function Load-Config {
    $script:Profiles.Clear()
    if (Test-Path -LiteralPath $script:ConfigPath) {
        try {
            $raw = Get-Content -LiteralPath $script:ConfigPath -Raw | ConvertFrom-Json
            if ($raw -and $raw.Profiles) {
                foreach ($p in $raw.Profiles) {
                    if (-not $p.Name) { continue }
                    [void]$script:Profiles.Add((ConvertTo-ProfileObject $p))
                }
            }
            if ($raw -and $raw.Settings) {
                $script:AppSettings.FirstRunDone = [bool]$raw.Settings.FirstRunDone
                if ($null -ne $raw.Settings.AutoCheckUpdates) { $script:AppSettings.AutoCheckUpdates = [bool]$raw.Settings.AutoCheckUpdates }
                if ($null -ne $raw.Settings.AutoUpdate) { $script:AppSettings.AutoUpdate = [bool]$raw.Settings.AutoUpdate }
                if ($null -ne $raw.Settings.ShowNotifications) { $script:AppSettings.ShowNotifications = [bool]$raw.Settings.ShowNotifications }
                if ($null -ne $raw.Settings.AutoFixInterfaces) { $script:AppSettings.AutoFixInterfaces = [bool]$raw.Settings.AutoFixInterfaces }
                if ($null -ne $raw.Settings.CacheCompiledHelpers) { $script:AppSettings.CacheCompiledHelpers = [bool]$raw.Settings.CacheCompiledHelpers }
                if ($null -ne $raw.Settings.SafetyCheck15s) { $script:AppSettings.SafetyCheck15s = [bool]$raw.Settings.SafetyCheck15s }
                if ($raw.Settings.LogLevel) {
                    $lv = $script:LogLevels | Where-Object { $_ -ieq [string]$raw.Settings.LogLevel } | Select-Object -First 1
                    if ($lv) { $script:AppSettings.LogLevel = [string]$lv }
                }
                Set-LogLevel $script:AppSettings.LogLevel
            }
            if ($raw -and $raw.TweakBackups) {
                foreach ($prop in $raw.TweakBackups.PSObject.Properties) { $script:TweakBackups[$prop.Name] = @($prop.Value) }
            }
            if ($raw -and $raw.PerfRestore) { $script:PerfState = $raw.PerfRestore }
            if ($raw -and $raw.ProfileStats) {
                foreach ($prop in $raw.ProfileStats.PSObject.Properties) {
                    $script:ProfileStats[$prop.Name] = [pscustomobject]@{
                        Activations  = [int]$prop.Value.Activations
                        TotalSeconds = [int]$prop.Value.TotalSeconds
                        LastActive   = [string]$prop.Value.LastActive
                    }
                }
            }
            if ($raw -and $raw.GlobalPtt) {
                $script:GlobalPtt = ConvertTo-PttSettings $raw.GlobalPtt $false
            }
            if ($raw -and $raw.DefaultAudio) {
                $script:DefaultAudio = [pscustomobject]@{
                    OutputId   = [string]$raw.DefaultAudio.OutputId
                    OutputName = [string]$raw.DefaultAudio.OutputName
                    InputId    = [string]$raw.DefaultAudio.InputId
                    InputName  = [string]$raw.DefaultAudio.InputName
                }
            }
            Write-Log "Loaded $($script:Profiles.Count) profile(s) from profiles_config.json."
        } catch {
            Write-Log "Config load failed: $($_.Exception.Message)"
        }
    }
}

# ---------- Controller Discovery & UI Dialog Helpers ----------
function Get-DeviceDisplayStatus($DeviceObj) {
    if (-not $DeviceObj) { return 'Unknown' }
    if ($DeviceObj.Status -eq 'OK') { return 'Enabled' }

    # Check Windows ConfigManagerErrorCode (22 = CM_PROB_DISABLED)
    $errCode = $DeviceObj.ConfigManagerErrorCode
    if ($null -eq $errCode -and $DeviceObj.InstanceId) {
        $probProp = Get-PnpDeviceProperty -InstanceId $DeviceObj.InstanceId -KeyName 'DEVPKEY_Device_ProblemCode' -ErrorAction SilentlyContinue
        if ($probProp) { $errCode = $probProp.Data }
    }

    if ($errCode -eq 22) { return 'Disabled' }
    return [string]$DeviceObj.Status
}

function Get-AvailableGameControllers([switch]$All) {
    $oemNames = @{}
    $oemPaths = @(
        'HKCU:\System\CurrentControlSet\Control\MediaProperties\PrivateProperties\Joystick\OEM\*',
        'HKLM:\SYSTEM\CurrentControlSet\Control\MediaProperties\PrivateProperties\Joystick\OEM\*'
    )
    Get-ItemProperty -Path $oemPaths -ErrorAction SilentlyContinue | ForEach-Object {
        if ($_.PSChildName -match 'VID_[0-9A-F]{4}&PID_[0-9A-F]{4}' -and $_.OEMName) {
            $oemNames[$Matches[0]] = $_.OEMName
        }
    }

    $hidAll = @(Get-PnpDevice -PresentOnly -Class HIDClass -ErrorAction SilentlyContinue)
    $isGame = { param($d) $d.FriendlyName -like '*game controller*' -or $d.HardwareID -match 'HID_DEVICE_SYSTEM_GAME' }
    # VID/PIDs of game controllers: other HID interfaces of the same device (e.g. a dash's LED/display interface) are listed too
    $gameVps = @{}
    foreach ($h in $hidAll) { if ((& $isGame $h) -and $h.InstanceId -match 'VID_[0-9A-F]{4}&PID_[0-9A-F]{4}') { $gameVps[$Matches[0].ToUpperInvariant()] = $true } }
    $devices = $hidAll | Where-Object {
        (& $isGame $_) -or
        ($All -and $_.InstanceId -match '^HID\\VID_[0-9A-F]{4}&PID_[0-9A-F]{4}') -or
        ($_.InstanceId -match '^HID\\(VID_[0-9A-F]{4}&PID_[0-9A-F]{4})' -and $gameVps.ContainsKey($Matches[1].ToUpperInvariant()))
    }
    if ($All) {
        $devices = @($devices) + @(Get-PnpDevice -PresentOnly -Class Keyboard, Mouse -ErrorAction SilentlyContinue | Where-Object { $_.InstanceId -match '^HID\\' })
    }
    $devices = $devices | ForEach-Object {
        $busDesc = (Get-PnpDeviceProperty -InstanceId $_.InstanceId -KeyName 'DEVPKEY_Device_BusReportedDeviceDesc' -ErrorAction SilentlyContinue).Data
        $parentId = (Get-PnpDeviceProperty -InstanceId $_.InstanceId -KeyName 'DEVPKEY_Device_Parent' -ErrorAction SilentlyContinue).Data
        $parentBusDesc = if ($parentId) {
            (Get-PnpDeviceProperty -InstanceId $parentId -KeyName 'DEVPKEY_Device_BusReportedDeviceDesc' -ErrorAction SilentlyContinue).Data
        }
        $parentName = if ($parentId) {
            (Get-PnpDevice -InstanceId $parentId -ErrorAction SilentlyContinue).FriendlyName
        }

        $vidPid = if ($_.InstanceId -match 'VID_[0-9A-F]{4}&PID_[0-9A-F]{4}') { $Matches[0] } else { $null }
        $oemName = if ($vidPid) { $oemNames[$vidPid] } else { $null }

        $actualProductName = ($busDesc, $parentBusDesc, $parentName, $oemName, $_.FriendlyName | Where-Object { $_ } | Select-Object -First 1)

        [PSCustomObject]@{
            DeviceManagerName = $_.FriendlyName
            ActualProductName = [string]$actualProductName
            InstanceId        = [string]$_.InstanceId
            Status            = (Get-DeviceDisplayStatus $_)
            VidPid            = [string]$vidPid
            IsGameController  = [bool]($_.FriendlyName -like '*game controller*' -or $_.HardwareID -match 'HID_DEVICE_SYSTEM_GAME')
            IsRelated         = [bool]($_.Class -eq 'HIDClass' -and -not ($_.FriendlyName -like '*game controller*' -or $_.HardwareID -match 'HID_DEVICE_SYSTEM_GAME') -and $vidPid -and $gameVps.ContainsKey(([string]$vidPid).ToUpperInvariant()))
            Kind              = $(if ($_.Class -eq 'Keyboard') { 'Keyboard' } elseif ($_.Class -eq 'Mouse') { 'Mouse' } elseif ($_.FriendlyName -like '*game controller*' -or $_.HardwareID -match 'HID_DEVICE_SYSTEM_GAME') { 'Game controller' } elseif ($vidPid -and $gameVps.ContainsKey(([string]$vidPid).ToUpperInvariant())) { 'Extra interface' } else { 'HID device' })
            Interface         = $(if ($_.InstanceId -match '&(MI_[0-9A-F]{2})') { $Matches[1] } else { '' })
        }
    }

    return @($devices | Sort-Object ActualProductName, InstanceId)
}

function Show-ControllerPickerDialog([string]$ProfileName, [string[]]$PreselectedIds = @()) {
    $controllers = Get-AvailableGameControllers

    # Preserve any previously saved InstanceIds that might currently be unplugged/offline
    $knownMap = @{}
    foreach ($c in $controllers) { $knownMap[$c.InstanceId] = $c }

    $displayList = [System.Collections.ArrayList]::new()
    foreach ($c in $controllers) {
        [void]$displayList.Add($c)
    }
    foreach ($savedId in $PreselectedIds) {
        if ($savedId -and -not $knownMap.ContainsKey($savedId)) {
            $dev = Get-PnpDevice -InstanceId $savedId -ErrorAction SilentlyContinue
            $fallbackName = if ($dev -and $dev.FriendlyName) { $dev.FriendlyName } else { 'Offline / Disconnected Device' }
            [void]$displayList.Add([PSCustomObject]@{
                DeviceManagerName = $fallbackName
                ActualProductName = "$fallbackName (Offline)"
                InstanceId        = [string]$savedId
                Status            = (Get-DeviceDisplayStatus $dev)
            })
        }
    }

    if ($displayList.Count -eq 0) {
        [void][System.Windows.Forms.MessageBox]::Show(
            "No HID-compliant game controllers were detected on this system.`n`nMake sure your controllers are plugged in and try again.",
            "Select Controllers - $ProfileName",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Warning
        )
        return $null
    }

    $preselectedSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($id in $PreselectedIds) {
        if ($id) { [void]$preselectedSet.Add($id) }
    }

    $form = New-Object System.Windows.Forms.Form
    $form.Text = "Select Controllers for '$ProfileName'"
    $form.Size = New-Object System.Drawing.Size(660, 410)
    $form.StartPosition = 'CenterScreen'
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox = $false
    $form.MinimizeBox = $false
    $form.TopMost = $true

    $lbl = New-Object System.Windows.Forms.Label
    $lbl.Text = "Check all game controllers that should be ENABLED when '$ProfileName' is active (unchecked devices in other profiles will be disabled):"
    $lbl.Location = New-Object System.Drawing.Point(12, 12)
    $lbl.Size = New-Object System.Drawing.Size(620, 32)
    $form.Controls.Add($lbl)

    $clb = New-Object System.Windows.Forms.CheckedListBox
    $clb.Location = New-Object System.Drawing.Point(12, 48)
    $clb.Size = New-Object System.Drawing.Size(620, 265)
    $clb.CheckOnClick = $true
    $clb.HorizontalScrollbar = $true

    $indexToId = @{}
    for ($i = 0; $i -lt $displayList.Count; $i++) {
        $item = $displayList[$i]
        $stateTag = if ($item.Status) { " [$($item.Status)]" } else { '' }
        $label = "$($item.ActualProductName)$stateTag  -  ($($item.InstanceId))"
        $idx = $clb.Items.Add($label)
        $indexToId[$idx] = $item.InstanceId
        if ($preselectedSet.Contains($item.InstanceId)) {
            $clb.SetItemChecked($idx, $true)
        }
    }
    $form.Controls.Add($clb)

    $btnSave = New-Object System.Windows.Forms.Button
    $btnSave.Text = 'Save Selection'
    $btnSave.Location = New-Object System.Drawing.Point(416, 326)
    $btnSave.Size = New-Object System.Drawing.Size(120, 30)
    $btnSave.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $form.Controls.Add($btnSave)

    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Text = 'Cancel'
    $btnCancel.Location = New-Object System.Drawing.Point(544, 326)
    $btnCancel.Size = New-Object System.Drawing.Size(88, 30)
    $btnCancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $form.Controls.Add($btnCancel)

    $form.AcceptButton = $btnSave
    $form.CancelButton = $btnCancel

    $result = $form.ShowDialog()
    $selectedIds = $null
    if ($result -eq [System.Windows.Forms.DialogResult]::OK) {
        $picked = @()
        foreach ($checkedIdx in $clb.CheckedIndices) {
            $picked += $indexToId[$checkedIdx]
        }
        $selectedIds = @($picked)
    }
    $form.Dispose()
    return ,$selectedIds
}

function Select-MultipleExes([string]$DialogTitle) {
    $dlg = New-Object System.Windows.Forms.OpenFileDialog
    $dlg.Filter = 'Executables (*.exe)|*.exe'
    $dlg.Title = $DialogTitle
    $dlg.Multiselect = $true

    $selected = @()
    if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
        $selected = @($dlg.FileNames)
    }
    $dlg.Dispose()
    return $selected
}

function Show-RemoveItemsDialog([string]$Title, [string]$PromptText, [string[]]$Items) {
    if (-not $Items -or $Items.Count -eq 0) {
        [void][System.Windows.Forms.MessageBox]::Show(
            'There are no items configured to remove.',
            $Title,
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Information
        )
        return $null
    }

    $form = New-Object System.Windows.Forms.Form
    $form.Text = $Title
    $form.Size = New-Object System.Drawing.Size(540, 360)
    $form.StartPosition = 'CenterScreen'
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox = $false
    $form.MinimizeBox = $false
    $form.TopMost = $true

    $lbl = New-Object System.Windows.Forms.Label
    $lbl.Text = $PromptText
    $lbl.Location = New-Object System.Drawing.Point(12, 12)
    $lbl.Size = New-Object System.Drawing.Size(500, 24)
    $form.Controls.Add($lbl)

    $clb = New-Object System.Windows.Forms.CheckedListBox
    $clb.Location = New-Object System.Drawing.Point(12, 40)
    $clb.Size = New-Object System.Drawing.Size(500, 225)
    $clb.CheckOnClick = $true
    $clb.HorizontalScrollbar = $true
    foreach ($item in $Items) {
        [void]$clb.Items.Add($item)
    }
    $form.Controls.Add($clb)

    $btnRemove = New-Object System.Windows.Forms.Button
    $btnRemove.Text = 'Remove Selected'
    $btnRemove.Location = New-Object System.Drawing.Point(296, 278)
    $btnRemove.Size = New-Object System.Drawing.Size(120, 30)
    $btnRemove.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $form.Controls.Add($btnRemove)

    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Text = 'Cancel'
    $btnCancel.Location = New-Object System.Drawing.Point(424, 278)
    $btnCancel.Size = New-Object System.Drawing.Size(88, 30)
    $btnCancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $form.Controls.Add($btnCancel)

    $form.AcceptButton = $btnRemove
    $form.CancelButton = $btnCancel

    $result = $form.ShowDialog()
    $remaining = $null
    if ($result -eq [System.Windows.Forms.DialogResult]::OK) {
        $toRemove = @($clb.CheckedItems)
        $remaining = @($Items | Where-Object { $toRemove -notcontains $_ })
    }
    $form.Dispose()
    return ,$remaining
}

# ---------- Audio Device Picker ----------
# Audio names without Windows' "2- ", "3- " numbering, which changes when a USB audio device moves port or is reinstalled
function Get-AudioNameKey([string]$Name) {
    if (-not $Name) { return '' }
    return (($Name -replace '\(\d+-\s*', '(' -replace '^\d+-\s*', '') -replace '\s+', ' ').Trim().ToLowerInvariant()
}

# Finds the connected endpoint for a saved device: same ID, or else the one device with the same name
function Find-AudioEndpoint($Endpoints, [string]$Id, [string]$Name) {
    $byId = @($Endpoints | Where-Object { $_.Id -eq $Id })
    if ($byId.Count) { return $byId[0] }
    $key = Get-AudioNameKey $Name
    if (-not $key) { return $null }
    $byName = @($Endpoints | Where-Object { (Get-AudioNameKey ([string]$_.Name)) -eq $key })
    if ($byName.Count -eq 1) { return $byName[0] }
    return $null
}

function Initialize-AudioCombo($Combo, $Endpoints, [string]$NoneLabel, [string]$CurrentId, [string]$CurrentName) {
    $ids = [System.Collections.ArrayList]::new()
    [void]$Combo.Items.Add($NoneLabel)
    [void]$ids.Add('')
    foreach ($ep in $Endpoints) {
        [void]$Combo.Items.Add([string]$ep.Name)
        [void]$ids.Add([string]$ep.Id)
    }

    $selected = 0
    if ($CurrentId) {
        $found = $ids.IndexOf($CurrentId)
        if ($found -lt 0) {
            # Same device under a new ID (moved port / reinstalled): select it by name
            $match = Find-AudioEndpoint $Endpoints $CurrentId $CurrentName
            if ($match) { $found = $ids.IndexOf([string]$match.Id) }
        }
        if ($found -lt 0) {
            # Previously saved device that is currently unplugged / disabled: keep it selectable
            $label = if ($CurrentName) { $CurrentName } else { $CurrentId }
            [void]$Combo.Items.Add("$label (Not connected)")
            [void]$ids.Add($CurrentId)
            $found = $ids.Count - 1
        }
        $selected = $found
    }
    $Combo.SelectedIndex = $selected
    return ,$ids
}

function Show-AudioPickerDialog {
    param(
        [string]$Title,
        [string]$PromptText,
        [string]$NoneLabel,
        [string]$CurrentOutputId = '',
        [string]$CurrentOutputName = '',
        [string]$CurrentInputId = '',
        [string]$CurrentInputName = ''
    )

    $outs = @([AudioSwitcher]::GetEndpoints($false))
    $ins  = @([AudioSwitcher]::GetEndpoints($true))

    $form = New-Object System.Windows.Forms.Form
    $form.Text = $Title
    $form.Size = New-Object System.Drawing.Size(620, 300)
    $form.StartPosition = 'CenterScreen'
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox = $false
    $form.MinimizeBox = $false
    $form.TopMost = $true

    $lbl = New-Object System.Windows.Forms.Label
    $lbl.Text = $PromptText
    $lbl.Location = New-Object System.Drawing.Point(12, 12)
    $lbl.Size = New-Object System.Drawing.Size(580, 52)
    $form.Controls.Add($lbl)

    $lblOut = New-Object System.Windows.Forms.Label
    $lblOut.Text = 'Output (playback) device:'
    $lblOut.Location = New-Object System.Drawing.Point(12, 72)
    $lblOut.Size = New-Object System.Drawing.Size(580, 18)
    $form.Controls.Add($lblOut)

    $cboOut = New-Object System.Windows.Forms.ComboBox
    $cboOut.Location = New-Object System.Drawing.Point(12, 94)
    $cboOut.Size = New-Object System.Drawing.Size(580, 24)
    $cboOut.DropDownStyle = 'DropDownList'
    $form.Controls.Add($cboOut)
    $outIds = Initialize-AudioCombo $cboOut $outs $NoneLabel $CurrentOutputId $CurrentOutputName

    $lblIn = New-Object System.Windows.Forms.Label
    $lblIn.Text = 'Input (recording) device:'
    $lblIn.Location = New-Object System.Drawing.Point(12, 130)
    $lblIn.Size = New-Object System.Drawing.Size(580, 18)
    $form.Controls.Add($lblIn)

    $cboIn = New-Object System.Windows.Forms.ComboBox
    $cboIn.Location = New-Object System.Drawing.Point(12, 152)
    $cboIn.Size = New-Object System.Drawing.Size(580, 24)
    $cboIn.DropDownStyle = 'DropDownList'
    $form.Controls.Add($cboIn)
    $inIds = Initialize-AudioCombo $cboIn $ins $NoneLabel $CurrentInputId $CurrentInputName

    $btnSave = New-Object System.Windows.Forms.Button
    $btnSave.Text = 'Save Selection'
    $btnSave.Location = New-Object System.Drawing.Point(372, 200)
    $btnSave.Size = New-Object System.Drawing.Size(120, 30)
    $btnSave.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $form.Controls.Add($btnSave)

    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Text = 'Cancel'
    $btnCancel.Location = New-Object System.Drawing.Point(500, 200)
    $btnCancel.Size = New-Object System.Drawing.Size(92, 30)
    $btnCancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $form.Controls.Add($btnCancel)

    $form.AcceptButton = $btnSave
    $form.CancelButton = $btnCancel

    $result = $form.ShowDialog()
    $picked = $null
    if ($result -eq [System.Windows.Forms.DialogResult]::OK) {
        $oi = $cboOut.SelectedIndex
        $ii = $cboIn.SelectedIndex
        $outId = if ($oi -ge 0) { [string]$outIds[$oi] } else { '' }
        $inId  = if ($ii -ge 0) { [string]$inIds[$ii] } else { '' }
        $outName = if ($outId) { ([string]$cboOut.Items[$oi]) -replace '\s\(Not connected\)$', '' } else { '' }
        $inName  = if ($inId)  { ([string]$cboIn.Items[$ii])  -replace '\s\(Not connected\)$', '' } else { '' }
        $picked = [pscustomobject]@{
            OutputId   = $outId
            OutputName = $outName
            InputId    = $inId
            InputName  = $inName
        }
    }
    $form.Dispose()
    return $picked
}

# ---------- Push-to-Talk Dialogs ----------
function Get-PttKeyName([int]$Vk) {
    switch ($Vk) {
        0x04 { return 'Middle Mouse Button' }
        0x05 { return 'Mouse Button 4 (Back)' }
        0x06 { return 'Mouse Button 5 (Forward)' }
        0xA0 { return 'Left Shift' }
        0xA1 { return 'Right Shift' }
        0xA2 { return 'Left Ctrl' }
        0xA3 { return 'Right Ctrl' }
        0xA4 { return 'Left Alt' }
        0xA5 { return 'Right Alt' }
        0x5B { return 'Left Win' }
        0x5C { return 'Right Win' }
    }
    $name = $null
    try { $name = [PushToTalk]::GetKeyName($Vk) } catch { }
    if (-not [string]::IsNullOrWhiteSpace($name)) { return $name }
    try { return ([System.Windows.Forms.Keys]$Vk).ToString() } catch { return ('VK 0x{0:X2}' -f $Vk) }
}

function Get-PttHotkeyText($Hotkey) {
    $parts = @()
    $m = [int]$Hotkey.Mods
    if ($m -band 1) { $parts += 'Ctrl' }
    if ($m -band 2) { $parts += 'Shift' }
    if ($m -band 4) { $parts += 'Alt' }
    if ($m -band 8) { $parts += 'Win' }
    $parts += (Get-PttKeyName ([int]$Hotkey.Vk))
    return ($parts -join ' + ')
}

function Get-PttProfileSummary($ProfileObj) {
    if (-not $ProfileObj -or -not $ProfileObj.Ptt) { return 'Global' }
    switch ($ProfileObj.Ptt.Mode) {
        'Off'    { return 'Off' }
        'Custom' { return "Custom - $(Get-PttHotkeyModeText $ProfileObj.Ptt.HotkeyMode), $(@($ProfileObj.Ptt.Hotkeys).Count) key(s)" }
    }
    return 'Global'
}

# Records one hotkey through the global hook. Returns [pscustomobject]@{Vk;Mods} or $null.
function Show-HotkeyCaptureDialog {
    if (-not [PushToTalk]::HookInstalled) {
        [void][System.Windows.Forms.MessageBox]::Show(
            'The keyboard hook is not running, so hotkeys cannot be recorded. Check service_log.txt for details.',
            'Record Mic Hotkey',
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Error
        )
        return $null
    }

    $form = New-Object PttCaptureForm
    $form.Text = 'Record Mic Hotkey'
    $form.Size = New-Object System.Drawing.Size(470, 230)
    $form.StartPosition = 'CenterScreen'
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox = $false
    $form.MinimizeBox = $false
    $form.TopMost = $true

    $lbl = New-Object System.Windows.Forms.Label
    $lbl.Text = "Press the key or key combination to use as a mic hotkey.`n`n" +
        "- Hold Ctrl / Shift / Alt / Win, then press another key for a combination.`n" +
        "- Press and release a modifier on its own to use just that key (e.g. Left Ctrl).`n" +
        "- Middle and side mouse buttons (4 / 5) work too."
    $lbl.Location = New-Object System.Drawing.Point(12, 12)
    $lbl.Size = New-Object System.Drawing.Size(430, 76)
    $form.Controls.Add($lbl)

    $lblResult = New-Object System.Windows.Forms.Label
    $lblResult.Text = 'Waiting for a key...'
    $lblResult.Font = New-Object System.Drawing.Font('Segoe UI', 11, [System.Drawing.FontStyle]::Bold)
    $lblResult.Location = New-Object System.Drawing.Point(12, 94)
    $lblResult.Size = New-Object System.Drawing.Size(430, 28)
    $form.Controls.Add($lblResult)

    $btnAgain = New-Object System.Windows.Forms.Button
    $btnAgain.Text = 'Record Again'
    $btnAgain.Location = New-Object System.Drawing.Point(12, 140)
    $btnAgain.Size = New-Object System.Drawing.Size(110, 30)
    $form.Controls.Add($btnAgain)

    $btnOk = New-Object System.Windows.Forms.Button
    $btnOk.Text = 'Use This Hotkey'
    $btnOk.Location = New-Object System.Drawing.Point(222, 140)
    $btnOk.Size = New-Object System.Drawing.Size(120, 30)
    $btnOk.Enabled = $false
    $btnOk.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $form.Controls.Add($btnOk)

    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Text = 'Cancel'
    $btnCancel.Location = New-Object System.Drawing.Point(350, 140)
    $btnCancel.Size = New-Object System.Drawing.Size(92, 30)
    $btnCancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $form.Controls.Add($btnCancel)

    $captured = @{ Vk = 0; Mods = 0 }

    $btnAgain.Add_Click({
        $captured.Vk = 0; $captured.Mods = 0
        $btnOk.Enabled = $false
        $lblResult.Text = 'Waiting for a key...'
        [PushToTalk]::BeginCapture()
    })

    $pollTimer = New-Object System.Windows.Forms.Timer
    $pollTimer.Interval = 30
    $pollTimer.Add_Tick({
        $vk = 0; $mods = 0
        if ([PushToTalk]::TryGetCapture([ref]$vk, [ref]$mods)) {
            $captured.Vk = $vk; $captured.Mods = $mods
            $lblResult.Text = Get-PttHotkeyText ([pscustomobject]@{ Vk = $vk; Mods = $mods })
            $btnOk.Enabled = $true
        }
    })

    [PushToTalk]::BeginCapture()
    $pollTimer.Start()
    $result = $form.ShowDialog()
    $pollTimer.Stop()
    $pollTimer.Dispose()
    [PushToTalk]::CancelCapture()
    $form.Dispose()

    if ($result -eq [System.Windows.Forms.DialogResult]::OK -and $captured.Vk -gt 0) {
        return [pscustomobject]@{ Vk = [int]$captured.Vk; Mods = [int]$captured.Mods }
    }
    return $null
}

# Edits global (IsProfile = $false) or per-profile mic hotkey settings. Returns a new settings object, or $null on cancel.
function Show-PttSettingsDialog {
    param(
        [string]$Title,
        $Current,
        [bool]$IsProfile = $false,
        [string]$ProfileName = ''
    )
    if (-not $Current) { $Current = New-PttSettings -IsProfile $IsProfile }
    $endpoints = @([AudioSwitcher]::GetEndpoints($true))

    $form = New-Object System.Windows.Forms.Form
    $form.Text = $Title
    $form.Size = New-Object System.Drawing.Size(660, 600)
    $form.StartPosition = 'CenterScreen'
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox = $false
    $form.MinimizeBox = $false
    $form.TopMost = $true

    $editControls = [System.Collections.ArrayList]::new()

    # --- Top: profile mode or global enable ---
    $cboMode = $null
    $chkEnable = $null
    if ($IsProfile) {
        $lblMode = New-Object System.Windows.Forms.Label
        $lblMode.Text = "Mic hotkeys while '$ProfileName' is active:"
        $lblMode.Location = New-Object System.Drawing.Point(12, 14)
        $lblMode.Size = New-Object System.Drawing.Size(250, 20)
        $form.Controls.Add($lblMode)

        $cboMode = New-Object System.Windows.Forms.ComboBox
        $cboMode.DropDownStyle = 'DropDownList'
        $cboMode.Location = New-Object System.Drawing.Point(266, 11)
        $cboMode.Size = New-Object System.Drawing.Size(366, 24)
        [void]$cboMode.Items.Add('Use the global mic hotkey settings')
        [void]$cboMode.Items.Add('Custom mic hotkey settings for this profile')
        [void]$cboMode.Items.Add('Mic hotkeys OFF while this profile is active')
        $cboMode.SelectedIndex = switch ($Current.Mode) { 'Custom' { 1 } 'Off' { 2 } default { 0 } }
        $form.Controls.Add($cboMode)
    } else {
        $chkEnable = New-Object System.Windows.Forms.CheckBox
        $chkEnable.Text = "Enable global mic hotkeys (used when no profile is active, and by profiles set to 'Use global')"
        $chkEnable.Location = New-Object System.Drawing.Point(12, 12)
        $chkEnable.Size = New-Object System.Drawing.Size(620, 24)
        $chkEnable.Checked = [bool]$Current.Enabled
        $form.Controls.Add($chkEnable)
    }

    # --- Hotkey mode ---
    $lblHkMode = New-Object System.Windows.Forms.Label
    $lblHkMode.Text = 'Hotkey mode:'
    $lblHkMode.Location = New-Object System.Drawing.Point(12, 52)
    $lblHkMode.Size = New-Object System.Drawing.Size(100, 20)
    $form.Controls.Add($lblHkMode)

    $cboHkMode = New-Object System.Windows.Forms.ComboBox
    $cboHkMode.DropDownStyle = 'DropDownList'
    $cboHkMode.Location = New-Object System.Drawing.Point(116, 49)
    $cboHkMode.Size = New-Object System.Drawing.Size(516, 24)
    [void]$cboHkMode.Items.Add('Push-to-Talk  -  inputs stay MUTED, and are live only while a hotkey is held')
    [void]$cboHkMode.Items.Add('Push-to-Mute  -  inputs stay LIVE, and are muted only while a hotkey is held')
    [void]$cboHkMode.Items.Add('Toggle  -  each hotkey press switches muted / live (starts muted)')
    $cboHkMode.SelectedIndex = [Math]::Max(0, [array]::IndexOf($script:PttHotkeyModes, [string]$Current.HotkeyMode))
    $form.Controls.Add($cboHkMode)
    [void]$editControls.Add($lblHkMode)
    [void]$editControls.Add($cboHkMode)

    # --- Inputs ---
    $lblIn = New-Object System.Windows.Forms.Label
    $lblIn.Text = 'Inputs controlled by the hotkeys (microphones, line-in, etc.):'
    $lblIn.Location = New-Object System.Drawing.Point(12, 88)
    $lblIn.Size = New-Object System.Drawing.Size(620, 18)
    $form.Controls.Add($lblIn)

    $clbIn = New-Object System.Windows.Forms.CheckedListBox
    $clbIn.Location = New-Object System.Drawing.Point(12, 110)
    $clbIn.Size = New-Object System.Drawing.Size(620, 124)
    $clbIn.CheckOnClick = $true
    $clbIn.HorizontalScrollbar = $true
    $form.Controls.Add($clbIn)

    $inIds = [System.Collections.ArrayList]::new()
    $inNames = [System.Collections.ArrayList]::new()
    $savedIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($inp in @($Current.Inputs)) { if ($inp -and $inp.Id) { [void]$savedIds.Add([string]$inp.Id) } }
    foreach ($ep in $endpoints) {
        $idx = $clbIn.Items.Add([string]$ep.Name)
        [void]$inIds.Add([string]$ep.Id)
        [void]$inNames.Add([string]$ep.Name)
        if ($savedIds.Contains([string]$ep.Id)) { $clbIn.SetItemChecked($idx, $true) }
    }
    foreach ($inp in @($Current.Inputs)) {
        if ($inp -and $inp.Id -and -not ($inIds -contains [string]$inp.Id)) {
            # Saved input that is currently unplugged / disabled: keep it selectable
            $label = if ($inp.Name) { [string]$inp.Name } else { [string]$inp.Id }
            $idx = $clbIn.Items.Add("$label (Not connected)")
            [void]$inIds.Add([string]$inp.Id)
            [void]$inNames.Add($label)
            $clbIn.SetItemChecked($idx, $true)
        }
    }
    [void]$editControls.Add($lblIn)
    [void]$editControls.Add($clbIn)

    # --- Hotkeys ---
    $lblHk = New-Object System.Windows.Forms.Label
    $lblHk.Text = 'Hotkeys - any one of them works:'
    $lblHk.Location = New-Object System.Drawing.Point(12, 246)
    $lblHk.Size = New-Object System.Drawing.Size(620, 18)
    $form.Controls.Add($lblHk)

    $lstHk = New-Object System.Windows.Forms.ListBox
    $lstHk.Location = New-Object System.Drawing.Point(12, 268)
    $lstHk.Size = New-Object System.Drawing.Size(470, 134)
    $form.Controls.Add($lstHk)

    $hotkeys = [System.Collections.ArrayList]::new()
    foreach ($hk in @($Current.Hotkeys)) {
        if ($hk -and [int]$hk.Vk -gt 0) {
            [void]$hotkeys.Add([pscustomobject]@{ Vk = [int]$hk.Vk; Mods = [int]$hk.Mods })
            [void]$lstHk.Items.Add((Get-PttHotkeyText $hk))
        }
    }

    $btnAddHk = New-Object System.Windows.Forms.Button
    $btnAddHk.Text = 'Add Hotkey...'
    $btnAddHk.Location = New-Object System.Drawing.Point(492, 268)
    $btnAddHk.Size = New-Object System.Drawing.Size(140, 30)
    $form.Controls.Add($btnAddHk)

    $btnRemHk = New-Object System.Windows.Forms.Button
    $btnRemHk.Text = 'Remove Selected'
    $btnRemHk.Location = New-Object System.Drawing.Point(492, 304)
    $btnRemHk.Size = New-Object System.Drawing.Size(140, 30)
    $form.Controls.Add($btnRemHk)

    $btnAddHk.Add_Click({
        $form.TopMost = $false
        $newHk = Show-HotkeyCaptureDialog
        $form.TopMost = $true
        if ($newHk) {
            $dup = $hotkeys | Where-Object { $_.Vk -eq $newHk.Vk -and $_.Mods -eq $newHk.Mods }
            if ($dup) {
                [void][System.Windows.Forms.MessageBox]::Show(
                    "'$(Get-PttHotkeyText $newHk)' is already in the list.",
                    'Duplicate Hotkey',
                    [System.Windows.Forms.MessageBoxButtons]::OK,
                    [System.Windows.Forms.MessageBoxIcon]::Information
                )
            } else {
                [void]$hotkeys.Add($newHk)
                [void]$lstHk.Items.Add((Get-PttHotkeyText $newHk))
            }
        }
    })

    $btnRemHk.Add_Click({
        $sel = $lstHk.SelectedIndex
        if ($sel -ge 0) {
            $hotkeys.RemoveAt($sel)
            $lstHk.Items.RemoveAt($sel)
        }
    })

    [void]$editControls.Add($lblHk)
    [void]$editControls.Add($lstHk)
    [void]$editControls.Add($btnAddHk)
    [void]$editControls.Add($btnRemHk)

    # --- Release delay (Push-to-Talk / Push-to-Mute only) ---
    $lblDelay = New-Object System.Windows.Forms.Label
    $lblDelay.Text = 'Release delay (ms) - the held state lasts this long after the hotkey is released (0 - 1000):'
    $lblDelay.Location = New-Object System.Drawing.Point(12, 418)
    $lblDelay.Size = New-Object System.Drawing.Size(520, 20)
    $form.Controls.Add($lblDelay)

    $numDelay = New-Object System.Windows.Forms.NumericUpDown
    $numDelay.Location = New-Object System.Drawing.Point(540, 415)
    $numDelay.Size = New-Object System.Drawing.Size(92, 24)
    $numDelay.Minimum = 0
    $numDelay.Maximum = 1000
    $numDelay.Increment = 10
    $numDelay.Value = [Math]::Max(0, [Math]::Min(1000, [int]$Current.DelayMs))
    $form.Controls.Add($numDelay)

    $lblNote = New-Object System.Windows.Forms.Label
    $lblNote.Text = 'Hotkeys are not blocked: the key still reaches your game/app. Inputs are unmuted again when mic hotkeys are turned off, suspended or the app exits.'
    $lblNote.Location = New-Object System.Drawing.Point(12, 452)
    $lblNote.Size = New-Object System.Drawing.Size(620, 34)
    $lblNote.ForeColor = [System.Drawing.SystemColors]::GrayText
    $form.Controls.Add($lblNote)

    # --- Buttons ---
    $btnSave = New-Object System.Windows.Forms.Button
    $btnSave.Text = 'Save'
    $btnSave.Location = New-Object System.Drawing.Point(432, 506)
    $btnSave.Size = New-Object System.Drawing.Size(100, 30)
    $btnSave.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $form.Controls.Add($btnSave)

    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Text = 'Cancel'
    $btnCancel.Location = New-Object System.Drawing.Point(540, 506)
    $btnCancel.Size = New-Object System.Drawing.Size(92, 30)
    $btnCancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $form.Controls.Add($btnCancel)

    $form.AcceptButton = $btnSave
    $form.CancelButton = $btnCancel

    # Enable/disable controls: profile mode must be Custom; the delay doesn't apply to Toggle.
    $applyUiState = {
        $editable = if ($IsProfile) { $cboMode.SelectedIndex -eq 1 } else { $true }
        foreach ($c in $editControls) { $c.Enabled = $editable }
        $delayOn = $editable -and ($cboHkMode.SelectedIndex -ne 2)
        $lblDelay.Enabled = $delayOn
        $numDelay.Enabled = $delayOn
    }
    & $applyUiState
    $cboHkMode.Add_SelectedIndexChanged({ & $applyUiState })
    if ($IsProfile) { $cboMode.Add_SelectedIndexChanged({ & $applyUiState }) }

    $result = $form.ShowDialog()
    $picked = $null
    if ($result -eq [System.Windows.Forms.DialogResult]::OK) {
        $picked = New-PttSettings -IsProfile $IsProfile
        if ($IsProfile) {
            $picked.Mode = switch ($cboMode.SelectedIndex) { 1 { 'Custom' } 2 { 'Off' } default { 'Global' } }
        } else {
            $picked.Enabled = $chkEnable.Checked
        }
        $picked.HotkeyMode = $script:PttHotkeyModes[[Math]::Max(0, $cboHkMode.SelectedIndex)]
        $selInputs = @()
        foreach ($ci in $clbIn.CheckedIndices) {
            $selInputs += [pscustomobject]@{ Id = [string]$inIds[$ci]; Name = [string]$inNames[$ci] }
        }
        $picked.Inputs  = @($selInputs)
        $picked.Hotkeys = @($hotkeys | ForEach-Object { [pscustomobject]@{ Vk = [int]$_.Vk; Mods = [int]$_.Mods } })
        $picked.DelayMs = [int]$numDelay.Value

        $isOn = if ($IsProfile) { $picked.Mode -eq 'Custom' } else { $picked.Enabled }
        if ($isOn -and ($picked.Inputs.Count -eq 0 -or $picked.Hotkeys.Count -eq 0)) {
            [void][System.Windows.Forms.MessageBox]::Show(
                "Saved, but mic hotkeys won't do anything here until at least one input AND one hotkey are selected.",
                $Title,
                [System.Windows.Forms.MessageBoxButtons]::OK,
                [System.Windows.Forms.MessageBoxIcon]::Information
            )
        }
    }
    $form.Dispose()
    return $picked
}

function New-CustomProfileWizard {
    $rawName = [Microsoft.VisualBasic.Interaction]::InputBox(
        "Enter a name for the new profile (e.g., Space, Racing, Flight):",
        "Create New Controller Profile",
        ""
    )
    $profileName = $rawName.Trim()
    if ([string]::IsNullOrWhiteSpace($profileName)) { return }

    if ($script:Profiles | Where-Object { $_.Name -ieq $profileName }) {
        [void][System.Windows.Forms.MessageBox]::Show(
            "A profile named '$profileName' already exists. Please choose a unique name.",
            'Duplicate Profile Name',
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Warning
        )
        return
    }

    # Step 1: Pick game controllers from the interactive device list
    $pickedIds = Show-ControllerPickerDialog -ProfileName $profileName
    if ($null -eq $pickedIds) {
        $continueWithoutDevs = [System.Windows.Forms.MessageBox]::Show(
            "No controllers were selected for '$profileName'. Do you still want to continue creating this profile?",
            "Continue Without Controllers?",
            [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Question
        )
        if ($continueWithoutDevs -ne [System.Windows.Forms.DialogResult]::Yes) { return }
        $deviceIds = @()
    } else {
        $deviceIds = @($pickedIds)
    }

    # Step 2: Select trigger executables
    $triggerExes = @()
    $trigPrompt = [System.Windows.Forms.MessageBox]::Show(
        "Would you like to select trigger game/launcher executables (.exe) that automatically activate '$profileName'?",
        "Trigger Executables for '$profileName'",
        [System.Windows.Forms.MessageBoxButtons]::YesNo,
        [System.Windows.Forms.MessageBoxIcon]::Question
    )
    if ($trigPrompt -eq [System.Windows.Forms.DialogResult]::Yes) {
        $triggerExes = Select-MultipleExes "Select Trigger Executables for '$profileName' (Hold Ctrl for multiple)"
    }

    # Step 3: Ask if there are secondary applications to launch
    $secondaryExes = @()
    $secPrompt = [System.Windows.Forms.MessageBox]::Show(
        "Are there any secondary applications (e.g., JoyToKey, SimHub, CrewChief, VoiceAttack) to launch automatically when '$profileName' activates?",
        "Secondary Applications for '$profileName'",
        [System.Windows.Forms.MessageBoxButtons]::YesNo,
        [System.Windows.Forms.MessageBoxIcon]::Question
    )
    if ($secPrompt -eq [System.Windows.Forms.DialogResult]::Yes) {
        $secondaryExes = Select-MultipleExes "Select Secondary Applications to Launch for '$profileName'"
    }

    # Step 4: Optional Windows default audio devices while this profile is active
    $audioOutId = ''; $audioOutName = ''; $audioInId = ''; $audioInName = ''
    $audioPrompt = [System.Windows.Forms.MessageBox]::Show(
        "Would you like Windows' default audio output/input devices to change while '$profileName' is active?",
        "Audio Devices for '$profileName'",
        [System.Windows.Forms.MessageBoxButtons]::YesNo,
        [System.Windows.Forms.MessageBoxIcon]::Question
    )
    if ($audioPrompt -eq [System.Windows.Forms.DialogResult]::Yes) {
        $audioRes = Show-AudioPickerDialog -Title "Audio Devices - $profileName" `
            -PromptText "Choose the audio devices Windows should use while '$profileName' is active. '(Use main default)' falls back to the main default audio setting." `
            -NoneLabel '(Use main default)'
        if ($null -ne $audioRes) {
            $audioOutId = $audioRes.OutputId; $audioOutName = $audioRes.OutputName
            $audioInId  = $audioRes.InputId;  $audioInName  = $audioRes.InputName
        }
    }
    $audioSummary = if ($audioOutId -or $audioInId) { 'Yes' } else { 'No (uses main default)' }

    # Step 5: Optional profile-specific mic hotkeys (push-to-talk / push-to-mute / toggle)
    $ptt = New-PttSettings -IsProfile $true
    $pttPrompt = [System.Windows.Forms.MessageBox]::Show(
        "Would you like '$profileName' to use its own mic hotkeys (Push-to-Talk, Push-to-Mute or Toggle)?`n`nChoose No to use the global mic hotkey settings (you can change this later from Manage Profiles).",
        "Mic Hotkeys for '$profileName'",
        [System.Windows.Forms.MessageBoxButtons]::YesNo,
        [System.Windows.Forms.MessageBoxIcon]::Question
    )
    if ($pttPrompt -eq [System.Windows.Forms.DialogResult]::Yes) {
        $seed = New-PttSettings -IsProfile $true
        $seed.Mode = 'Custom'
        $pttRes = Show-PttSettingsDialog -Title "Mic Hotkeys - $profileName" -Current $seed -IsProfile $true -ProfileName $profileName
        if ($null -ne $pttRes) { $ptt = $pttRes }
    }

    $newProfile = New-ProfileObject $profileName
    $newProfile.DeviceIds       = @($deviceIds)
    $newProfile.TriggerExes     = @($triggerExes)
    $newProfile.SecondaryExes   = @($secondaryExes)
    $newProfile.AudioOutputId   = [string]$audioOutId
    $newProfile.AudioOutputName = [string]$audioOutName
    $newProfile.AudioInputId    = [string]$audioInId
    $newProfile.AudioInputName  = [string]$audioInName
    $newProfile.Ptt             = $ptt

    [void]$script:Profiles.Add($newProfile)
    Save-Config
    Rebuild-ContextMenu
    Write-Log "Created profile '$profileName' (Devices: $($deviceIds.Count), Triggers: $($triggerExes.Count), Secondary Apps: $($secondaryExes.Count))."

    if ($script:ActiveProfileName -eq $profileName) {
        Apply-ProfileState -TargetProfileName $profileName -ForceReapply $true
    }
    Update-PttEngine

    [void][System.Windows.Forms.MessageBox]::Show(
        "Profile '$profileName' created!`n`n- Controllers associated: $($deviceIds.Count)`n- Trigger executables: $($triggerExes.Count)`n- Secondary apps to launch: $($secondaryExes.Count)`n- Custom audio devices: $audioSummary`n- Mic hotkeys: $(Get-PttProfileSummary $newProfile)",
        'Profile Created',
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Information
    )
}

Load-Config

# ---------- Hardware & Secondary App Execution Engine ----------
$script:ActiveProfileName   = ''
$script:ManualOverrideName  = ''
$script:IsPaused            = $false

$script:AudioStartupApplied = $false

function Get-AllManagedDeviceIds {
    $allIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($prof in $script:Profiles) {
        foreach ($id in $prof.DeviceIds) {
            if ($id) { [void]$allIds.Add($id) }
        }
    }
    return @($allIds)
}

function Set-DeviceStateById([string]$InstanceId, [bool]$Enable) {
    $dev = Get-PnpDevice -InstanceId $InstanceId -ErrorAction SilentlyContinue
    if (-not $dev -or $dev.Status -eq 'Unknown') { return }

    if ($Enable -and $dev.Status -ne 'OK') {
        Enable-PnpDevice -InstanceId $InstanceId -Confirm:$false -ErrorAction SilentlyContinue
        Write-Log "Enabled device: $InstanceId"
    } elseif ($Enable) {
        Write-Log "Device already enabled: $InstanceId" 'Debug'
    } elseif (-not $Enable -and $dev.Status -eq 'OK') {
        Disable-PnpDevice -InstanceId $InstanceId -Confirm:$false -ErrorAction SilentlyContinue
        Write-Log "Disabled device: $InstanceId"
    }
}

# Names of running processes, lower-case; one snapshot is shared by every check made within ~1 s
$script:ProcSnap = $null
$script:ProcSnapTime = [DateTime]::MinValue
function Get-RunningProcessNames {
    if ($null -eq $script:ProcSnap -or ([DateTime]::UtcNow - $script:ProcSnapTime).TotalMilliseconds -gt 1000) {
        $set = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($p in [System.Diagnostics.Process]::GetProcesses()) {
            try { [void]$set.Add($p.ProcessName) } catch { } finally { $p.Dispose() }
        }
        $script:ProcSnap = $set
        $script:ProcSnapTime = [DateTime]::UtcNow
    }
    return ,$script:ProcSnap
}

function Test-AnyProcessRunning([string[]]$ProcessNames) {
    if (-not $ProcessNames -or $ProcessNames.Count -eq 0) { return $false }
    $set = Get-RunningProcessNames
    foreach ($n in $ProcessNames) { if ($n -and $set.Contains($n)) { return $true } }
    return $false
}

function Get-ProcessNamesFromPaths([string[]]$ExePaths) {
    if (-not $ExePaths) { return @() }
    return @($ExePaths | Where-Object { $_ } | ForEach-Object { [System.IO.Path]::GetFileNameWithoutExtension($_) })
}

function Stop-SecondaryAppsForProfile($ProfileObj) {
    if (-not $ProfileObj -or -not $ProfileObj.SecondaryExes) { return }
    foreach ($exePath in $ProfileObj.SecondaryExes) {
        if (-not $exePath) { continue }
        $procName = [System.IO.Path]::GetFileNameWithoutExtension($exePath)
        if (Test-AnyProcessRunning @($procName)) {
            Stop-Process -Name $procName -Force -ErrorAction SilentlyContinue
            Write-Log "Closed secondary app '$procName' for profile '$($ProfileObj.Name)'."
        }
    }
}

function Start-SecondaryAppsForProfile($ProfileObj) {
    if (-not $ProfileObj -or -not $ProfileObj.SecondaryExes) { return }
    foreach ($exePath in $ProfileObj.SecondaryExes) {
        if (-not $exePath -or -not (Test-Path -LiteralPath $exePath)) { continue }
        $procName = [System.IO.Path]::GetFileNameWithoutExtension($exePath)
        if (-not (Test-AnyProcessRunning @($procName))) {
            try {
                Start-Process -FilePath $exePath
                Write-Log "Launched secondary app '$procName' for profile '$($ProfileObj.Name)'."
            } catch {
                Write-Log "Failed to launch '$exePath': $($_.Exception.Message)"
            }
        }
    }
}

# Picks the audio device to use for one direction: the profile's choice first, then the main default.
# A choice is skipped if that device is not currently connected/active.
function Resolve-AudioTarget([bool]$Capture, $ProfileObj) {
    $candidates = @()
    if ($ProfileObj) {
        if ($Capture) {
            $candidates += [pscustomobject]@{ Id = [string]$ProfileObj.AudioInputId; Name = [string]$ProfileObj.AudioInputName; Source = "profile '$($ProfileObj.Name)'" }
        } else {
            $candidates += [pscustomobject]@{ Id = [string]$ProfileObj.AudioOutputId; Name = [string]$ProfileObj.AudioOutputName; Source = "profile '$($ProfileObj.Name)'" }
        }
    }
    if ($Capture) {
        $candidates += [pscustomobject]@{ Id = [string]$script:DefaultAudio.InputId; Name = [string]$script:DefaultAudio.InputName; Source = 'main default' }
    } else {
        $candidates += [pscustomobject]@{ Id = [string]$script:DefaultAudio.OutputId; Name = [string]$script:DefaultAudio.OutputName; Source = 'main default' }
    }

    $active = @([AudioSwitcher]::GetEndpoints($Capture))
    $kind = if ($Capture) { 'input' } else { 'output' }
    foreach ($c in $candidates) {
        if (-not $c.Id) { continue }
        if ($active | Where-Object { $_.Id -eq $c.Id }) { return $c }
        # Windows gives a USB audio device a new ID (and a "2- " name) when it moves port or is reinstalled
        $match = Find-AudioEndpoint $active $c.Id $c.Name
        if ($match) {
            Write-Log "Audio $kind '$($c.Name)' ($($c.Source)) has a new Windows ID; using '$($match.Name)' and updating the saved setting."
            if ($c.Source -like 'profile*' -and $ProfileObj) {
                if ($Capture) { $ProfileObj.AudioInputId = [string]$match.Id; $ProfileObj.AudioInputName = [string]$match.Name }
                else { $ProfileObj.AudioOutputId = [string]$match.Id; $ProfileObj.AudioOutputName = [string]$match.Name }
            } else {
                if ($Capture) { $script:DefaultAudio.InputId = [string]$match.Id; $script:DefaultAudio.InputName = [string]$match.Name }
                else { $script:DefaultAudio.OutputId = [string]$match.Id; $script:DefaultAudio.OutputName = [string]$match.Name }
            }
            try { Save-Config } catch { }
            return [pscustomobject]@{ Id = [string]$match.Id; Name = [string]$match.Name; Source = $c.Source }
        }
        Write-Log "Audio $kind '$($c.Name)' ($($c.Source)) isn't connected; trying the next option."
    }
    Write-Log "Audio $kind left unchanged: none of the chosen devices is connected." 'Debug'
    return $null
}

# Sets Windows default audio output + input for the given profile (or the main default when $ProfileObj is $null).
function Set-AudioForProfile($ProfileObj) {
    foreach ($capture in @($false, $true)) {
        $kind = if ($capture) { 'input' } else { 'output' }
        try {
            $target = Resolve-AudioTarget -Capture $capture -ProfileObj $ProfileObj
            if (-not $target) { continue }
            if ([AudioSwitcher]::SetDefault($target.Id, $script:AudioSetCommunicationsDevice)) {
                Write-Log "Default audio $kind set to '$($target.Name)' ($($target.Source))."
            } else {
                Write-Log "Failed to set default audio $kind to '$($target.Name)' ($($target.Source))."
            }
        } catch {
            Write-Log "Audio $kind switch error: $($_.Exception.Message)"
        }
    }
}

# ---------- Performance tweaks: power plans, USB selective suspend, mouse acceleration ----------
$script:UsbSubGroup   = '2a737441-1930-4402-8d77-b2bebba308a3'
$script:UsbSuspendSet = '48e6b7a6-50f5-4782-a5d4-53bb8f07e226'
$script:UltimatePlanTemplate = 'e9a42b02-d5df-448d-aa00-03f14749eb61'
$script:GuidPattern = '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'

function Get-PowerPlans {
    $plans = @()
    try {
        foreach ($line in @(& powercfg.exe /list 2>$null)) {
            if ($line -match "($($script:GuidPattern))\s+\((.+?)\)(\s*\*)?") {
                $plans += [pscustomobject]@{ Guid = $Matches[1].ToLowerInvariant(); Name = $Matches[2]; Active = [bool]$Matches[3] }
            }
        }
    } catch { Write-Log "Power plan list failed: $($_.Exception.Message)" }
    return $plans
}

function Get-ActivePowerPlan {
    try {
        $out = (& powercfg.exe /getactivescheme 2>$null) -join ' '
        if ($out -match $script:GuidPattern) { return $Matches[0].ToLowerInvariant() }
    } catch { }
    return $null
}

function Set-ActivePowerPlan([string]$Guid) {
    if (-not $Guid) { return }
    & powercfg.exe /setactive $Guid 2>$null | Out-Null
    Write-Log "Power plan set to $Guid."
}

# Returns @(ac, dc) for USB selective suspend on a plan (1 = enabled, 0 = disabled), or $null
function Get-UsbSuspendValues([string]$Scheme) {
    try {
        $out = (& powercfg.exe /q $Scheme $script:UsbSubGroup $script:UsbSuspendSet 2>$null) -join "`n"
        $hex = @([regex]::Matches($out, ':\s*0x([0-9a-fA-F]{8})') | ForEach-Object { [Convert]::ToInt32($_.Groups[1].Value, 16) })
        if ($hex.Count -ge 2) { return @($hex[$hex.Count - 2], $hex[$hex.Count - 1]) }
    } catch { }
    return $null
}

function Set-UsbSuspendValues([string]$Scheme, [int]$Ac, [int]$Dc) {
    & powercfg.exe /setacvalueindex $Scheme $script:UsbSubGroup $script:UsbSuspendSet $Ac 2>$null | Out-Null
    & powercfg.exe /setdcvalueindex $Scheme $script:UsbSubGroup $script:UsbSuspendSet $Dc 2>$null | Out-Null
    if ($Scheme -eq (Get-ActivePowerPlan)) { & powercfg.exe /setactive $Scheme 2>$null | Out-Null }   # re-apply so it takes effect now
}

function Get-MouseAccel {
    try { return @([Win32Tweaks]::GetMouse()) } catch { return $null }
}

function Set-MouseAccel([int[]]$Values) {
    try {
        if ([Win32Tweaks]::SetMouse($Values[0], $Values[1], $Values[2])) { return $true }
    } catch { Write-Log "Mouse setting failed: $($_.Exception.Message)" }
    return $false
}

# Puts back everything the previous profile changed (also used at startup after a crash)
function Restore-PerfState {
    $st = $script:PerfState
    if (-not $st) { return }
    try {
        if ($st.UsbScheme -and $null -ne $st.UsbAc) {
            Set-UsbSuspendValues ([string]$st.UsbScheme) ([int]$st.UsbAc) ([int]$st.UsbDc)
            Write-Log "USB selective suspend restored on plan $($st.UsbScheme)."
        }
        if ($st.PowerPrev -and ((Get-ActivePowerPlan) -ne [string]$st.PowerPrev)) {
            Set-ActivePowerPlan ([string]$st.PowerPrev)
        }
        if ($st.MousePrev -and @($st.MousePrev).Count -eq 3) {
            if (Set-MouseAccel ([int[]]@($st.MousePrev))) { Write-Log 'Mouse acceleration restored.' }
        }
        if ($st.RestartClosed) {
            foreach ($path in @($st.Closed)) {
                if (-not $path -or -not (Test-Path -LiteralPath $path)) { continue }
                $pn = [System.IO.Path]::GetFileNameWithoutExtension($path)
                if (-not (Test-AnyProcessRunning @($pn))) {
                    try { Start-Process -FilePath $path; Write-Log "Restarted '$pn' (closed while the profile was active)." }
                    catch { Write-Log "Couldn't restart '$path': $($_.Exception.Message)" }
                }
            }
        }
    } catch {
        Write-Log "Restoring performance settings failed: $($_.Exception.Message)"
    }
    $script:PerfState = $null
    $script:PrioritySet = @{}
    Save-Config
}

function Apply-PerfForProfile($ProfileObj) {
    if (-not $ProfileObj -or -not $ProfileObj.Perf) { return }
    $perf = $ProfileObj.Perf
    $st = [pscustomobject]@{ PowerPrev = $null; UsbScheme = $null; UsbAc = $null; UsbDc = $null; MousePrev = $null; Closed = @(); RestartClosed = [bool]$perf.RestartClosedApps }
    $changed = $false

    if ($perf.PowerPlan) {
        $cur = Get-ActivePowerPlan
        if ($cur -and $cur -ne $perf.PowerPlan) {
            $st.PowerPrev = $cur
            Set-ActivePowerPlan $perf.PowerPlan
            $changed = $true
        }
    }
    if ($perf.UsbSuspendOff) {
        $scheme = Get-ActivePowerPlan
        $vals = if ($scheme) { Get-UsbSuspendValues $scheme } else { $null }
        if ($vals -and ($vals[0] -ne 0 -or $vals[1] -ne 0)) {
            $st.UsbScheme = $scheme; $st.UsbAc = $vals[0]; $st.UsbDc = $vals[1]
            Set-UsbSuspendValues $scheme 0 0
            Write-Log "USB selective suspend turned off for '$($ProfileObj.Name)'."
            $changed = $true
        }
    }
    if ($perf.MouseAccelOff) {
        $m = Get-MouseAccel
        if ($m -and ($m[0] -ne 0 -or $m[1] -ne 0 -or $m[2] -ne 0)) {
            $st.MousePrev = $m
            if (Set-MouseAccel @(0, 0, 0)) { Write-Log "Mouse acceleration turned off for '$($ProfileObj.Name)'."; $changed = $true }
        }
    }
    if ($perf.FlushDns) {
        try { Clear-DnsClientCache -ErrorAction Stop; Write-Log 'DNS cache flushed.' }
        catch { & ipconfig.exe /flushdns | Out-Null; Write-Log 'DNS cache flushed (ipconfig).' }
    }
    $closed = @()
    foreach ($app in @($perf.CloseApps)) {
        if (-not $app) { continue }
        $pn = [System.IO.Path]::GetFileNameWithoutExtension($app)
        foreach ($proc in @(Get-Process -Name $pn -ErrorAction SilentlyContinue)) {
            $path = $null
            try { $path = $proc.MainModule.FileName } catch { }
            if (-not $path -and (Test-Path -LiteralPath $app)) { $path = $app }
            try {
                $proc | Stop-Process -Force -ErrorAction Stop
                if ($path -and ($closed -notcontains $path)) { $closed += $path }
            } catch { Write-Log "Couldn't close '$pn': $($_.Exception.Message)" }
        }
        if (@(Get-Process -Name $pn -ErrorAction SilentlyContinue).Count -eq 0) { Write-Log "Closed '$pn' while '$($ProfileObj.Name)' is active." 'Debug' }
    }
    if ($closed.Count -gt 0) { $st.Closed = $closed; $changed = $true; Write-Log "Closed $($closed.Count) app(s) for '$($ProfileObj.Name)'." }

    if ($changed) {
        $script:PerfState = $st
        Save-Config   # persisted so a crash can still be undone at the next start
    }
}

# Raises / lowers the priority of the active profile's trigger processes (each process once)
$script:PrioritySet = @{}
function Update-TriggerPriority {
    $prof = $script:Profiles | Where-Object { $_.Name -eq $script:ActiveProfileName } | Select-Object -First 1
    if (-not $prof -or -not $prof.Perf -or $prof.Perf.TriggerPriority -eq 'Default') { return }
    $names = Get-ProcessNamesFromPaths $prof.TriggerExes
    foreach ($n in $names) {
        foreach ($proc in @(Get-Process -Name $n -ErrorAction SilentlyContinue)) {
            if ($script:PrioritySet.ContainsKey($proc.Id)) { continue }
            try {
                $proc.PriorityClass = [System.Diagnostics.ProcessPriorityClass]$prof.Perf.TriggerPriority
                Write-Log "Priority of $($proc.ProcessName) (PID $($proc.Id)) set to $($prof.Perf.TriggerPriority)."
            } catch {
                Write-LogOnce "prio-$($proc.Id)" "Couldn't set priority of $($proc.ProcessName) (PID $($proc.Id)): $($_.Exception.Message)"
            }
            $script:PrioritySet[$proc.Id] = $true
        }
    }
}

# Disables the profile's controllers, then re-enables them one at a time in the profile's order.
# Windows and most games number controllers in the order they appear, so this sets that order.
function Invoke-DeviceOrder($ProfileObj) {
    $ids = @($ProfileObj.DeviceIds | Where-Object { $_ })
    if ($ids.Count -lt 2) { return }
    $delay = [Math]::Max(100, [int]$ProfileObj.DeviceOrderDelayMs)
    Write-Log "Re-enabling $($ids.Count) controller(s) in order for '$($ProfileObj.Name)' ($delay ms apart)."
    Set-Busy "Re-ordering controllers for '$($ProfileObj.Name)'..."
    try {
        foreach ($id in $ids) {
            $dev = Get-PnpDevice -InstanceId $id -ErrorAction SilentlyContinue
            if ($dev -and $dev.Status -eq 'OK') {
                Disable-PnpDevice -InstanceId $id -Confirm:$false -ErrorAction SilentlyContinue
            }
            [System.Windows.Forms.Application]::DoEvents()
        }
        $n = 0
        foreach ($id in $ids) {
            $n++
            $dev = Get-PnpDevice -InstanceId $id -ErrorAction SilentlyContinue
            if (-not $dev -or $dev.Status -eq 'Unknown') { Write-Log "Order #${n}: $id not connected, skipped." 'Debug'; continue }
            Enable-PnpDevice -InstanceId $id -Confirm:$false -ErrorAction SilentlyContinue
            Write-Log "Order #${n}: enabled $id" 'Debug'
            $until = [DateTime]::UtcNow.AddMilliseconds($delay)
            while ([DateTime]::UtcNow -lt $until) { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 25 }
        }
    } finally {
        Clear-Busy
    }
}

# ---------- System-wide tweaks (Tweaks tab) ----------
# Registry items: Hive (HKCU/HKLM), Key, Name, Kind (DWord/String), Value (tweaked), Default (Windows default, $null = value absent)
function Get-NagleItems {
    $items = @()
    $base = 'SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces'
    try {
        $root = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($base)
        if ($root) {
            foreach ($sub in $root.GetSubKeyNames()) {
                $k = $root.OpenSubKey($sub)
                if (-not $k) { continue }
                $ip = [string](@($k.GetValue('DhcpIPAddress')) -join '')
                $static = [string](@($k.GetValue('IPAddress')) -join '')
                $k.Close()
                if (($ip -and $ip -ne '0.0.0.0') -or ($static -and $static -ne '0.0.0.0')) {
                    $items += @{ Hive = 'HKLM'; Key = "$base\$sub"; Name = 'TcpAckFrequency'; Kind = 'DWord'; Value = 1; Default = $null }
                    $items += @{ Hive = 'HKLM'; Key = "$base\$sub"; Name = 'TCPNoDelay'; Kind = 'DWord'; Value = 1; Default = $null }
                }
            }
            $root.Close()
        }
    } catch { Write-Log "Network interface scan failed: $($_.Exception.Message)" }
    return $items
}

$script:TweakDefs = @(
    @{ Id = 'GameMode'; Name = 'Windows Game Mode on'; Category = 'Gaming'; Restart = ''
       Description = 'Lets Windows prioritise the game you are playing and pause Windows Update installs and driver installs while it runs.'
       Kind = 'Registry'; Items = { @(
           @{ Hive = 'HKCU'; Key = 'Software\Microsoft\GameBar'; Name = 'AutoGameModeEnabled'; Kind = 'DWord'; Value = 1; Default = 1 },
           @{ Hive = 'HKCU'; Key = 'Software\Microsoft\GameBar'; Name = 'AllowAutoGameMode'; Kind = 'DWord'; Value = 1; Default = 1 }) } },
    @{ Id = 'GameDvrOff'; Name = 'Xbox Game Bar background recording off'; Category = 'Gaming'; Restart = 'Sign out'
       Description = 'Turns off Game DVR / background capture, which records gameplay in the background and can cost frames.'
       Kind = 'Registry'; Items = { @(
           @{ Hive = 'HKCU'; Key = 'System\GameConfigStore'; Name = 'GameDVR_Enabled'; Kind = 'DWord'; Value = 0; Default = 1 },
           @{ Hive = 'HKCU'; Key = 'Software\Microsoft\Windows\CurrentVersion\GameDVR'; Name = 'AppCaptureEnabled'; Kind = 'DWord'; Value = 0; Default = $null }) } },
    @{ Id = 'GamesTaskPriority'; Name = 'Higher multimedia scheduling priority for games'; Category = 'Gaming'; Restart = 'Restart'
       Description = 'Raises the MMCSS "Games" task (CPU priority 6, High scheduling and I/O category), which games registered with MMCSS use.'
       Kind = 'Registry'; Items = { @(
           @{ Hive = 'HKLM'; Key = 'SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile\Tasks\Games'; Name = 'Priority'; Kind = 'DWord'; Value = 6; Default = 2 },
           @{ Hive = 'HKLM'; Key = 'SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile\Tasks\Games'; Name = 'Scheduling Category'; Kind = 'String'; Value = 'High'; Default = 'Medium' },
           @{ Hive = 'HKLM'; Key = 'SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile\Tasks\Games'; Name = 'SFIO Priority'; Kind = 'String'; Value = 'High'; Default = 'Normal' }) } },
    @{ Id = 'NetThrottling'; Name = 'Network throttling off'; Category = 'Network'; Restart = 'Restart'
       Description = 'Stops Windows limiting network packet processing while multimedia is playing, and reserves less CPU for background tasks (SystemResponsiveness 10).'
       Kind = 'Registry'; Items = { @(
           @{ Hive = 'HKLM'; Key = 'SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile'; Name = 'NetworkThrottlingIndex'; Kind = 'DWord'; Value = -1; Default = 10 },
           @{ Hive = 'HKLM'; Key = 'SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile'; Name = 'SystemResponsiveness'; Kind = 'DWord'; Value = 10; Default = 20 }) } },
    @{ Id = 'NagleOff'; Name = "Nagle's algorithm off (all connected adapters)"; Category = 'Network'; Restart = 'Restart'
       Description = 'Sends small TCP packets immediately instead of batching them (TcpAckFrequency=1, TCPNoDelay=1). Can lower latency in games that use TCP; most modern games use UDP and are unaffected.'
       Kind = 'Registry'; Items = { Get-NagleItems } },
    @{ Id = 'UsbSuspendOff'; Name = 'USB selective suspend off (current power plan)'; Category = 'Input'; Restart = ''
       Description = 'Stops Windows powering down idle USB ports, a common cause of controllers and wheels disconnecting or lagging on wake.'
       Kind = 'UsbSuspend' },
    @{ Id = 'MouseAccelOff'; Name = 'Mouse acceleration off (Enhance pointer precision)'; Category = 'Input'; Restart = ''
       Description = 'Makes mouse movement 1:1 with your hand speed, which helps aim consistency. Applies immediately.'
       Kind = 'Mouse' },
    @{ Id = 'UltimatePlan'; Name = 'Add the Ultimate Performance power plan'; Category = 'Power'; Restart = ''
       Description = "Adds Windows' hidden Ultimate Performance plan, which you can then pick for a profile on its Performance page. Uses more power."
       Kind = 'UltimatePlan' }
)

function Get-RegValueInfo($Item) {
    $hive = if ($Item.Hive -eq 'HKCU') { [Microsoft.Win32.Registry]::CurrentUser } else { [Microsoft.Win32.Registry]::LocalMachine }
    $k = $hive.OpenSubKey($Item.Key)
    if (-not $k) { return @{ Exists = $false; Value = $null } }
    try {
        $names = $k.GetValueNames()
        if ($names -notcontains $Item.Name) { return @{ Exists = $false; Value = $null } }
        return @{ Exists = $true; Value = $k.GetValue($Item.Name) }
    } finally { $k.Close() }
}

function Set-RegValueInfo($Item, $Value, [bool]$Delete = $false) {
    $hive = if ($Item.Hive -eq 'HKCU') { [Microsoft.Win32.Registry]::CurrentUser } else { [Microsoft.Win32.Registry]::LocalMachine }
    if ($Delete) {
        $k = $hive.OpenSubKey($Item.Key, $true)
        if ($k) { try { $k.DeleteValue($Item.Name, $false) } finally { $k.Close() } }
        return
    }
    $k = $hive.CreateSubKey($Item.Key)
    try {
        if ($Item.Kind -eq 'String') { $k.SetValue($Item.Name, [string]$Value, [Microsoft.Win32.RegistryValueKind]::String) }
        else { $k.SetValue($Item.Name, [int]$Value, [Microsoft.Win32.RegistryValueKind]::DWord) }
    } finally { $k.Close() }
}

function Test-RegItemApplied($Item) {
    $info = Get-RegValueInfo $Item
    if (-not $info.Exists) { return $false }
    if ($Item.Kind -eq 'String') { return ([string]$info.Value -eq [string]$Item.Value) }
    return ([int]$info.Value -eq [int]$Item.Value)
}

function Get-TweakStatus($Def) {
    try {
        switch ($Def.Kind) {
            'Registry' {
                $items = @(& $Def.Items)
                if ($items.Count -eq 0) { return 'Not available' }
                $hits = @($items | Where-Object { Test-RegItemApplied $_ }).Count
                if ($hits -eq $items.Count) { return 'Applied' }
                if ($hits -gt 0) { return 'Partly applied' }
                return 'Not applied'
            }
            'UsbSuspend' {
                $v = Get-UsbSuspendValues (Get-ActivePowerPlan)
                if (-not $v) { return 'Not available' }
                if ($v[0] -eq 0 -and $v[1] -eq 0) { return 'Applied' }
                if ($v[0] -eq 0 -or $v[1] -eq 0) { return 'Partly applied' }
                return 'Not applied'
            }
            'Mouse' {
                $m = Get-MouseAccel
                if (-not $m) { return 'Not available' }
                if ($m[2] -eq 0) { return 'Applied' }
                return 'Not applied'
            }
            'UltimatePlan' {
                if (Get-PowerPlans | Where-Object { $_.Name -match 'Ultimate' }) { return 'Applied' }
                return 'Not applied'
            }
        }
    } catch { Write-Log "Tweak status '$($Def.Id)' failed: $($_.Exception.Message)" 'Debug' }
    return 'Unknown'
}

function Invoke-TweakApply($Def) {
    $backup = @()
    switch ($Def.Kind) {
        'Registry' {
            foreach ($item in @(& $Def.Items)) {
                $info = Get-RegValueInfo $item
                $backup += [pscustomobject]@{ Hive = $item.Hive; Key = $item.Key; Name = $item.Name; Kind = $item.Kind; Existed = [bool]$info.Exists; Value = $info.Value }
                Set-RegValueInfo $item $item.Value
                Write-Log "  $($item.Hive)\$($item.Key)\$($item.Name): $(if ($info.Exists) { $info.Value } else { '(not set)' }) -> $($item.Value)" 'Debug'
                if (-not (Test-RegItemApplied $item)) { throw "Windows did not keep $($item.Hive)\$($item.Key)\$($item.Name)." }
            }
        }
        'UsbSuspend' {
            $scheme = Get-ActivePowerPlan
            $v = Get-UsbSuspendValues $scheme
            if (-not $v) { throw 'USB selective suspend is not available on this power plan.' }
            $backup += [pscustomobject]@{ Scheme = $scheme; Ac = $v[0]; Dc = $v[1] }
            Set-UsbSuspendValues $scheme 0 0
            $after = Get-UsbSuspendValues $scheme
            Write-Log "  USB selective suspend on plan ${scheme}: AC $($v[0])/DC $($v[1]) -> AC $($after[0])/DC $($after[1])" 'Debug'
        }
        'Mouse' {
            $m = Get-MouseAccel
            if ($m) { $backup += [pscustomobject]@{ Mouse = @($m) } }
            if (-not (Set-MouseAccel @(0, 0, 0))) { throw 'Windows did not accept the mouse setting.' }
        }
        'UltimatePlan' {
            $out = (& powercfg.exe -duplicatescheme $script:UltimatePlanTemplate 2>&1) -join ' '
            if ($out -match $script:GuidPattern) { $backup += [pscustomobject]@{ Plan = $Matches[0].ToLowerInvariant() } }
            else { throw "powercfg could not add the plan: $out" }
        }
    }
    # Keep the oldest backup: re-applying must not overwrite the true original values
    if (-not $script:TweakBackups.ContainsKey($Def.Id)) { $script:TweakBackups[$Def.Id] = @($backup) }
    Save-Config
    Write-Log "Tweak applied: $($Def.Name)."
}

function Invoke-TweakRevert($Def) {
    $backup = if ($script:TweakBackups.ContainsKey($Def.Id)) { @($script:TweakBackups[$Def.Id]) } else { @() }
    switch ($Def.Kind) {
        'Registry' {
            if ($backup.Count -gt 0) {
                foreach ($b in $backup) {
                    $item = @{ Hive = $b.Hive; Key = $b.Key; Name = $b.Name; Kind = $b.Kind }
                    if ($b.Existed) { Set-RegValueInfo $item $b.Value } else { Set-RegValueInfo $item $null $true }
                    Write-Log "  $($b.Hive)\$($b.Key)\$($b.Name) restored to $(if ($b.Existed) { $b.Value } else { '(not set)' })" 'Debug'
                }
            } else {
                # Applied outside this app: go back to Windows defaults
                foreach ($item in @(& $Def.Items)) {
                    if ($null -eq $item.Default) { Set-RegValueInfo $item $null $true } else { Set-RegValueInfo $item $item.Default }
                }
            }
        }
        'UsbSuspend' {
            if ($backup.Count -gt 0) { Set-UsbSuspendValues ([string]$backup[0].Scheme) ([int]$backup[0].Ac) ([int]$backup[0].Dc) }
            else { $s = Get-ActivePowerPlan; Set-UsbSuspendValues $s 1 1 }
        }
        'Mouse' {
            $vals = if ($backup.Count -gt 0 -and $backup[0].Mouse) { [int[]]@($backup[0].Mouse) } else { @(6, 10, 1) }
            [void](Set-MouseAccel $vals)
        }
        'UltimatePlan' {
            $plans = @()
            if ($backup.Count -gt 0 -and $backup[0].Plan) { $plans = @([string]$backup[0].Plan) }
            else { $plans = @(Get-PowerPlans | Where-Object { $_.Name -match 'Ultimate' } | ForEach-Object { $_.Guid }) }
            foreach ($g in $plans) {
                if ($g -eq (Get-ActivePowerPlan)) { throw 'The Ultimate Performance plan is active. Switch to another plan first.' }
                & powercfg.exe /delete $g 2>$null | Out-Null
            }
        }
    }
    $script:TweakBackups.Remove($Def.Id)
    Save-Config
    Write-Log "Tweak reverted: $($Def.Name)."
}

# ---------- Busy indicator (status bar in the manager window) ----------
$script:BusyCount = 0
function Set-Busy([string]$Text) {
    $script:BusyCount++
    if ($script:UI -and $script:UI.Form -and -not $script:UI.Form.IsDisposed) {
        $script:UI.StatusText.Text = $Text
        $script:UI.StatusProgress.Visible = $true
        [System.Windows.Forms.Application]::DoEvents()
    }
}

function Clear-Busy([string]$Text = 'Ready') {
    $script:BusyCount = [Math]::Max(0, $script:BusyCount - 1)
    if ($script:UI -and $script:UI.Form -and -not $script:UI.Form.IsDisposed) {
        if ($script:BusyCount -eq 0) { $script:UI.StatusProgress.Visible = $false }
        $script:UI.StatusText.Text = $Text
    }
}

# ---------- Joystick IDs: Windows' 16-slot table (joy.cpl "ID", DirectInput order, winmm IDs) ----------
# Slot N in the registry = joy.cpl ID N = winmm ID N-1. Each slot is keyed by VID&PID only.
$script:JoyTableKey  = 'System\CurrentControlSet\Control\MediaResources\Joystick\DINPUT.DLL\CurrentJoystickSettings'
$script:JoyPropsBase = 'System\CurrentControlSet\Control\MediaProperties\PrivateProperties'
$script:JoyBackupDir = Join-Path $script:AppDir 'Backups'

function Get-RegHive([string]$Root) {
    if ($Root -eq 'HKLM') { return [Microsoft.Win32.Registry]::LocalMachine }
    return [Microsoft.Win32.Registry]::CurrentUser
}

# Registry roots that hold a joystick table (Windows 10/11 use HKCU; older setups may also have HKLM)
function Get-JoyTableRoots {
    $roots = @()
    foreach ($r in @('HKCU', 'HKLM')) {
        $k = (Get-RegHive $r).OpenSubKey($script:JoyTableKey)
        if ($k) { $roots += $r; $k.Close() }
    }
    if ($roots.Count -eq 0) { $roots = @('HKCU') }
    return $roots
}

# slot -> @{ OEMName; Values = @{ suffix -> @{ Kind; Data } } }
function Read-JoyTable([string]$Root) {
    $t = @{}
    $k = (Get-RegHive $Root).OpenSubKey($script:JoyTableKey)
    if (-not $k) { return $t }
    try {
        foreach ($n in $k.GetValueNames()) {
            if ($n -notmatch '^Joystick(\d+)(\D.*)$') { continue }
            $slot = [int]$Matches[1]; $suffix = $Matches[2]
            if ($slot -lt 1 -or $slot -gt 16) { continue }
            if (-not $t.ContainsKey($slot)) { $t[$slot] = @{ OEMName = ''; Values = @{} } }
            $t[$slot].Values[$suffix] = @{ Kind = $k.GetValueKind($n); Data = $k.GetValue($n) }
            if ($suffix -eq 'OEMName') { $t[$slot].OEMName = ([string]$k.GetValue($n)).ToUpperInvariant() }
        }
    } finally { $k.Close() }
    return $t
}

function Clear-JoySlot([string]$Root, [int]$Slot) {
    $k = (Get-RegHive $Root).OpenSubKey($script:JoyTableKey, $true)
    if (-not $k) { return }
    try {
        foreach ($n in $k.GetValueNames()) {
            if ($n -match '^Joystick(\d+)\D' -and [int]$Matches[1] -eq $Slot) { $k.DeleteValue($n, $false) }
        }
    } finally { $k.Close() }
}

function Write-JoySlot([string]$Root, [int]$Slot, $Entry) {
    if (-not $Entry) { return }
    $k = (Get-RegHive $Root).CreateSubKey($script:JoyTableKey)
    try {
        foreach ($suffix in $Entry.Values.Keys) {
            $v = $Entry.Values[$suffix]
            $k.SetValue("Joystick$Slot$suffix", $v.Data, $v.Kind)
        }
    } finally { $k.Close() }
}

# Exports the joystick table (and optionally DirectInput's per-device entries) to .reg files before any change
function Backup-JoyRegistry([string]$Reason, [string[]]$VidPids = @()) {
    if (-not (Test-Path -LiteralPath $script:JoyBackupDir)) { New-Item -ItemType Directory -Path $script:JoyBackupDir -Force | Out-Null }
    $stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
    $files = @()
    $keys = @()
    foreach ($r in @('HKCU', 'HKLM')) { $keys += @{ Root = $r; Path = $script:JoyTableKey; Tag = "$($r)_JoystickIDs" } }
    foreach ($vp in $VidPids) {
        $keys += @{ Root = 'HKCU'; Path = "$($script:JoyPropsBase)\DirectInput\$vp"; Tag = "HKCU_DirectInput_$vp" }
        $keys += @{ Root = 'HKCU'; Path = "$($script:JoyPropsBase)\Joystick\OEM\$vp"; Tag = "HKCU_OEM_$vp" }
        $keys += @{ Root = 'HKLM'; Path = "$($script:JoyPropsBase)\Joystick\OEM\$vp"; Tag = "HKLM_OEM_$vp" }
    }
    foreach ($key in $keys) {
        $k = (Get-RegHive $key.Root).OpenSubKey($key.Path)
        if (-not $k) { continue }
        $k.Close()
        $file = Join-Path $script:JoyBackupDir ("{0}_{1}_{2}.reg" -f $stamp, ($Reason -replace '[^A-Za-z0-9]', ''), ($key.Tag -replace '[^A-Za-z0-9_]', '_'))
        & reg.exe export "$($key.Root)\$($key.Path)" $file /y 2>&1 | Out-Null
        if (Test-Path -LiteralPath $file) { $files += $file }
    }
    Write-Log "Joystick IDs: backed up $($files.Count) registry key(s) before '$Reason' to $($script:JoyBackupDir)."
    return $files
}

function Get-OemDisplayName([string]$VidPid) {
    foreach ($r in @('HKCU', 'HKLM')) {
        $k = (Get-RegHive $r).OpenSubKey("$($script:JoyPropsBase)\Joystick\OEM\$VidPid")
        if ($k) {
            try { $n = [string]$k.GetValue('OEMName'); if ($n) { return $n } } finally { $k.Close() }
        }
    }
    return ''
}

# Other HID interfaces of the same USB device that are still active (e.g. a dash's second interface)
$script:PnpIfaceCache = $null
function Get-OtherActiveInterfaces([string]$VidPid, [string[]]$ExcludeIds) {
    if ($null -eq $script:PnpIfaceCache -or ([DateTime]::UtcNow - $script:PnpIfaceCache.Time).TotalSeconds -gt 10) {
        $script:PnpIfaceCache = @{ Time = [DateTime]::UtcNow; List = @(Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Where-Object { $_.InstanceId -like 'HID\*' -and $_.Status -eq 'OK' }) }
    }
    $ex = @($ExcludeIds | ForEach-Object { $_.ToUpperInvariant() })
    return @($script:PnpIfaceCache.List | Where-Object { $_.InstanceId.ToUpperInvariant().Contains($VidPid) -and $ex -notcontains $_.InstanceId.ToUpperInvariant() })
}

# One row per ID slot (1-16) plus rows for connected controllers that have no ID
# ---------- Saved joystick IDs (DirectInput's per-model record) ----------
# DirectInput remembers the joystick ID it gave each controller under
#   HKCU\...\MediaProperties\PrivateProperties\DirectInput\VID_xxxx&PID_xxxx\Calibration\<n>   value "Joystick Id"
# (one <n> per connected controller of that model, 0-based IDs: 0 = joy.cpl ID 1). If two connected controllers have
# the same saved ID, DirectInput lists only one of them, so the other disappears from games and joy.cpl.
# Older setups may keep it under the device's own "Device Parameters" key instead; both are read.
$script:EnumBase = 'SYSTEM\CurrentControlSet\Enum'

function Read-RegJoyIdValue($Key) {
    if (-not $Key) { return $null }
    $v = $Key.GetValue('Joystick Id')
    if ($v -is [byte[]] -and $v.Length -ge 4) { return [BitConverter]::ToInt32($v, 0) }
    if ($v -is [int]) { return $v }
    return $null
}

# Every Calibration entry for every model: @{ Root; VidPid; Index; Id; Path }
function Get-DiCalibEntries([string]$OnlyVidPid = '') {
    $out = @()
    foreach ($root in @('HKCU', 'HKLM')) {
        $base = (Get-RegHive $root).OpenSubKey("$($script:JoyPropsBase)\DirectInput")
        if (-not $base) { continue }
        try {
            foreach ($model in $base.GetSubKeyNames()) {
                if ($model -notmatch '^VID_[0-9A-F]{4}&PID_[0-9A-F]{4}$') { continue }
                if ($OnlyVidPid -and $model -ne $OnlyVidPid) { continue }
                $cal = $base.OpenSubKey("$model\Calibration")
                if (-not $cal) { continue }
                try {
                    foreach ($n in @($cal.GetSubKeyNames() | Sort-Object { [int]($_ -replace '\D', '0') })) {
                        $ck = $cal.OpenSubKey($n)
                        try {
                            $out += [pscustomobject]@{ Root = $root; VidPid = $model.ToUpperInvariant(); Index = $n; Id = (Read-RegJoyIdValue $ck); Path = "$($script:JoyPropsBase)\DirectInput\$model\Calibration\$n" }
                        } finally { if ($ck) { $ck.Close() } }
                    }
                } finally { $cal.Close() }
            }
        } finally { $base.Close() }
    }
    return $out
}

# The Calibration entry that belongs to a device: the k-th entry of its model for the k-th connected device of that model
function Get-DeviceCalibEntry([string]$InstanceId) {
    if ($InstanceId -notmatch 'VID_[0-9A-F]{4}&PID_[0-9A-F]{4}') { return $null }
    $vp = $Matches[0].ToUpperInvariant()
    $same = @($script:DeviceCache | Where-Object { $_ -and $_.IsGameController -and ([string]$_.VidPid).ToUpperInvariant() -eq $vp } | Sort-Object InstanceId)
    $k = 0
    for ($i = 0; $i -lt $same.Count; $i++) { if ($same[$i].InstanceId -eq $InstanceId) { $k = $i } }
    $entries = @(Get-DiCalibEntries $vp | Where-Object { $_.Root -eq 'HKCU' })
    if ($entries.Count -eq 0) { $entries = @(Get-DiCalibEntries $vp | Where-Object { $_.Root -eq 'HKLM' }) }
    if ($entries.Count -eq 0) { return $null }
    if ($k -ge $entries.Count) { $k = $entries.Count - 1 }
    return $entries[$k]
}

function Get-DeviceJoyId([string]$InstanceId) {
    if (-not $InstanceId) { return $null }
    $e = Get-DeviceCalibEntry $InstanceId
    if ($e -and $null -ne $e.Id) { return [int]$e.Id }
    $k = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey("$($script:EnumBase)\$InstanceId\Device Parameters")
    if (-not $k) { return $null }
    try { return (Read-RegJoyIdValue $k) } finally { $k.Close() }
}

function Write-RegJoyIdValue($Key, $Id) {
    if ($null -eq $Id) { $Key.DeleteValue('Joystick Id', $false); return }
    $isDword = $false
    try { $isDword = ($Key.GetValueKind('Joystick Id') -eq [Microsoft.Win32.RegistryValueKind]::DWord) } catch { }
    if ($isDword) { $Key.SetValue('Joystick Id', [int]$Id, [Microsoft.Win32.RegistryValueKind]::DWord) }
    else { $Key.SetValue('Joystick Id', [BitConverter]::GetBytes([int]$Id), [Microsoft.Win32.RegistryValueKind]::Binary) }
}

function Set-DeviceJoyId([string]$InstanceId, $Id) {
    $done = $false
    $e = Get-DeviceCalibEntry $InstanceId
    if ($e) {
        $k = (Get-RegHive $e.Root).OpenSubKey($e.Path, $true)
        if ($k) { try { Write-RegJoyIdValue $k $Id; $done = $true } finally { $k.Close() } }
    }
    # Also keep a device-level value in step if Windows created one
    $dk = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey("$($script:EnumBase)\$InstanceId\Device Parameters", $true)
    if ($dk) {
        try { if ($null -ne (Read-RegJoyIdValue $dk)) { Write-RegJoyIdValue $dk $Id; $done = $true } } finally { $dk.Close() }
    }
    if (-not $done) { Write-Log "Joystick IDs: no saved ID entry exists yet for $InstanceId." 'Debug' }
}

# ---------- ID table vs saved IDs: Windows' 16-slot table and DirectInput's saved IDs must agree ----------
# Each enabled controller: saved ID (DirectInput), which model the table holds at that ID, and whether games see it
function Get-JoyTableAlignment($DiSees) {
    $table = Read-JoyTable (@(Get-JoyTableRoots)[0])
    $out = @()
    $enabled = @($script:DeviceCache | Where-Object { $_ -and $_.IsGameController -and $_.Status -eq 'Enabled' })
    foreach ($d in $enabled) {
        $vp = ([string]$d.VidPid).ToUpperInvariant()
        if (-not $vp) { continue }
        $saved = Get-DeviceJoyId ([string]$d.InstanceId)
        $slot = if ($null -ne $saved) { [int]$saved + 1 } else { 0 }
        $owner = if ($slot -ge 1 -and $slot -le 16 -and $table[$slot]) { [string]$table[$slot].OEMName } else { '' }
        $homeSlots = @($table.Keys | Where-Object { $table[$_].OEMName -eq $vp } | Sort-Object)
        $visible = ($null -ne $DiSees -and @($DiSees | Where-Object { $_ -eq $vp }).Count -gt 0)
        $out += [pscustomobject]@{ Device = $d; VidPid = $vp; Saved = $saved; Slot = $slot; SlotOwner = $owner; HomeSlots = $homeSlots; Visible = $visible; Aligned = ($owner -eq $vp) }
    }
    return $out
}

# Rewrites the table so every enabled controller sits at the slot of its saved ID (other entries are kept where free)
function Sync-JoyTableToSavedIds([object[]]$Alignment) {
    foreach ($root in @(Get-JoyTableRoots)) {
        $t = Read-JoyTable $root
        $template = $null
        foreach ($k in @($t.Keys | Sort-Object)) { if ($t[$k].Values.ContainsKey('Configuration')) { $template = $t[$k]; break } }
        $new = @{}
        foreach ($a in @($Alignment | Where-Object { $_.Slot -ge 1 -and $_.Slot -le 16 })) {
            $src = $null
            foreach ($h in @($a.HomeSlots)) { if ($t[$h]) { $src = $t[$h]; break } }
            if (-not $src -and $template) {
                $vals = @{}
                foreach ($sfx in $template.Values.Keys) { $vals[$sfx] = @{ Kind = $template.Values[$sfx].Kind; Data = $template.Values[$sfx].Data } }
                $vals['OEMName'] = @{ Kind = [Microsoft.Win32.RegistryValueKind]::String; Data = $a.VidPid }
                $src = @{ OEMName = $a.VidPid; Values = $vals }
                Write-Log "Joystick IDs: created a table entry for $($a.VidPid) from a template." 'Debug'
            }
            if ($src -and -not $new.ContainsKey($a.Slot)) { $new[$a.Slot] = $src }
        }
        $placed = @($new.Values | ForEach-Object { $_.OEMName })
        foreach ($k in @($t.Keys | Sort-Object)) {
            if ($new.ContainsKey($k)) { continue }
            if ($placed -contains $t[$k].OEMName) { continue }
            $new[$k] = $t[$k]
        }
        for ($s = 1; $s -le 16; $s++) { Clear-JoySlot $root $s }
        foreach ($k in $new.Keys) { Write-JoySlot $root $k $new[$k] }
    }
    Write-Log "Joystick IDs: lined up the ID table with the saved IDs ($(@($Alignment | ForEach-Object { "$($_.VidPid)=ID $($_.Slot)" }) -join ', '))."
}

# Removes saved IDs that only reserve numbers: models that aren't connected, and extra entries of connected models
function Clear-StaleSavedJoyIds {
    $present = @{}
    foreach ($g in @($script:DeviceCache | Where-Object { $_ -and $_.IsGameController })) {
        $vp = ([string]$g.VidPid).ToUpperInvariant()
        if ($vp) { $present[$vp] = 1 + [int]$present[$vp] }
    }
    $cleared = 0
    foreach ($grp in @(Get-DiCalibEntries | Where-Object { $null -ne $_.Id } | Group-Object Root, VidPid)) {
        $entries = @($grp.Group)
        $keep = if ($present.ContainsKey($entries[0].VidPid)) { $present[$entries[0].VidPid] } else { 0 }
        for ($i = $keep; $i -lt $entries.Count; $i++) {
            $e = $entries[$i]
            $k = (Get-RegHive $e.Root).OpenSubKey($e.Path, $true)
            if ($k) { try { $k.DeleteValue('Joystick Id', $false); $cleared++ } finally { $k.Close() } }
        }
    }
    Write-Log "Joystick IDs: cleared $cleared saved ID(s) held by controllers that aren't connected or by duplicate entries."
    return $cleared
}

function Backup-DirectInputKey([string]$Reason) {
    if (-not (Test-Path -LiteralPath $script:JoyBackupDir)) { New-Item -ItemType Directory -Path $script:JoyBackupDir -Force | Out-Null }
    $file = Join-Path $script:JoyBackupDir ("{0}_{1}_HKCU_DirectInput_all.reg" -f (Get-Date -Format 'yyyyMMdd_HHmmss'), ($Reason -replace '[^A-Za-z0-9]', ''))
    & reg.exe export "HKCU\$($script:JoyPropsBase)\DirectInput" $file /y 2>&1 | Out-Null
}

function Format-RegValue($v) {
    if ($v -is [byte[]]) {
        if ($v.Length -eq 16) { return ([Guid]::new($v)).ToString() }
        return (($v | ForEach-Object { $_.ToString('X2') }) -join ' ')
    }
    return [string]$v
}

# Every value under a model's Calibration\<n> and DeviceInstances keys, flattened: @{ VidPid; Where; Name; Value }
function Get-DiModelRecords([string]$VidPid) {
    $out = @()
    $base = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey("$($script:JoyPropsBase)\DirectInput\$VidPid")
    if (-not $base) { return $out }
    try {
        foreach ($sub in @('Calibration', 'DeviceInstances')) {
            $k = $base.OpenSubKey($sub)
            if (-not $k) { continue }
            try {
                foreach ($n in $k.GetValueNames()) { $out += [pscustomobject]@{ VidPid = $VidPid; Where = $sub; Name = $n; Value = (Format-RegValue $k.GetValue($n)) } }
                foreach ($child in $k.GetSubKeyNames()) {
                    $ck = $k.OpenSubKey($child)
                    if (-not $ck) { continue }
                    try {
                        foreach ($n in $ck.GetValueNames()) {
                            if ($n -eq 'Joystick Id') { continue }
                            $out += [pscustomobject]@{ VidPid = $VidPid; Where = "$sub\$child"; Name = $n; Value = (Format-RegValue $ck.GetValue($n)) }
                        }
                    } finally { $ck.Close() }
                }
            } finally { $k.Close() }
        }
    } finally { $base.Close() }
    return $out
}

# GUID-looking values shared between two different connected models (DirectInput lists only one device per GUID)
function Get-DiGuidClashes {
    $models = @($script:DeviceCache | Where-Object { $_ -and $_.IsGameController } | ForEach-Object { ([string]$_.VidPid).ToUpperInvariant() } | Where-Object { $_ } | Select-Object -Unique)
    $recs = @()
    foreach ($m in $models) { $recs += @(Get-DiModelRecords $m | Where-Object { $_.Value -match '^[0-9a-f]{8}-[0-9a-f]{4}-' }) }
    $out = @()
    foreach ($g in @($recs | Group-Object Value | Where-Object { @($_.Group | ForEach-Object { $_.VidPid } | Select-Object -Unique).Count -gt 1 })) {
        $out += [pscustomobject]@{ Guid = $g.Name; Records = @($g.Group) }
    }
    return $out
}

# Deletes every saved value holding the given GUID in one model's DirectInput records (Windows makes a new one)
function Remove-DiGuidRecords([string]$VidPid, [string]$Guid) {
    $base = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey("$($script:JoyPropsBase)\DirectInput\$VidPid", $true)
    if (-not $base) { return 0 }
    $n = 0
    try {
        foreach ($sub in @('Calibration', 'DeviceInstances')) {
            $k = $base.OpenSubKey($sub, $true)
            if (-not $k) { continue }
            try {
                $keys = @(@($k) + @($k.GetSubKeyNames() | ForEach-Object { $k.OpenSubKey($_, $true) } | Where-Object { $_ }))
                foreach ($kk in $keys) {
                    foreach ($vn in $kk.GetValueNames()) {
                        if ((Format-RegValue $kk.GetValue($vn)) -eq $Guid) { $kk.DeleteValue($vn, $false); $n++ }
                    }
                    if ($kk -ne $k) { $kk.Close() }
                }
            } finally { $k.Close() }
        }
        try { $base.DeleteSubKeyTree('DeviceInstances', $false) } catch { }
    } finally { $base.Close() }
    Write-Log "Joystick IDs: removed $n saved record(s) with GUID $Guid from $VidPid."
    return $n
}

# ---------- Multi-interface controllers: make DirectInput register the joystick interface, not a sibling ----------
# Some devices (dashes, button boxes) expose a joystick interface (MI_00) plus a vendor interface (MI_01) under the same
# VID/PID. DirectInput keeps one record per model; if it registers the vendor interface, games never see the joystick.

# Other present HID interfaces that share this joystick's VID/PID (the joystick itself excluded)
function Get-SiblingInterfaces([string]$JoyId) {
    if ($JoyId -notmatch 'VID_[0-9A-F]{4}&PID_[0-9A-F]{4}') { return @() }
    $vp = $Matches[0].ToUpperInvariant()
    return @(Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Where-Object {
        $_.InstanceId -like 'HID\*' -and $_.InstanceId.ToUpperInvariant().Contains($vp) -and $_.InstanceId -ne $JoyId
    })
}

# True when DirectInput's record for this model lists another interface but not this joystick
function Test-WrongDiInterface([string]$JoyId) {
    if ($JoyId -notmatch 'VID_[0-9A-F]{4}&PID_[0-9A-F]{4}') { return $false }
    $vp = $Matches[0].ToUpperInvariant()
    $regTails = @(Get-DiModelRecords $vp | Where-Object { $_.Where -eq 'DeviceInstances' } | ForEach-Object { ([string]$_.Name).ToUpperInvariant() })
    if ($regTails.Count -eq 0) { return $false }
    $myTail = ($JoyId -split '\\')[-1].ToUpperInvariant()
    if ($regTails -contains $myTail) { return $false }
    $sib = @(Get-SiblingInterfaces $JoyId | Where-Object { $regTails -contains (($_.InstanceId -split '\\')[-1].ToUpperInvariant()) })
    return ($sib.Count -gt 0)
}

# Switches the sibling interfaces off, re-registers the joystick, then switches them back on. Returns $true if games see it.
function Invoke-JoystickReRegister([string]$JoyId, [string]$Name = '') {
    if ($JoyId -notmatch 'VID_[0-9A-F]{4}&PID_[0-9A-F]{4}') { return $false }
    $vp = $Matches[0].ToUpperInvariant()
    if (-not $Name) { $Name = $vp }
    $sibs = @(Get-SiblingInterfaces $JoyId | Where-Object { $_.Status -eq 'OK' })
    if ($sibs.Count -eq 0) { Write-Log "Re-register $($Name): no other active interface found." 'Debug'; return $false }
    [void](Backup-JoyRegistry 'reregister' @($vp))
    $myTail = ($JoyId -split '\\')[-1].ToUpperInvariant()
    # Forget the sibling interfaces in DirectInput's record for this model
    $k = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey("$($script:JoyPropsBase)\DirectInput\$vp\DeviceInstances", $true)
    if ($k) {
        try { foreach ($n in $k.GetValueNames()) { if ($n.ToUpperInvariant() -ne $myTail) { $k.DeleteValue($n, $false) } } } finally { $k.Close() }
    }
    Write-Log "Re-registering $Name's joystick: switching off $($sibs.Count) other interface(s) briefly ($(@($sibs | ForEach-Object { $_.InstanceId }) -join ', '))."
    $seen = $false
    try {
        foreach ($s in $sibs) { Disable-PnpDevice -InstanceId $s.InstanceId -Confirm:$false -ErrorAction SilentlyContinue }
        Disable-PnpDevice -InstanceId $JoyId -Confirm:$false -ErrorAction SilentlyContinue
        Start-Sleep -Milliseconds 600
        Enable-PnpDevice -InstanceId $JoyId -Confirm:$false -ErrorAction SilentlyContinue
        $until = [DateTime]::UtcNow.AddMilliseconds(2000)
        while ([DateTime]::UtcNow -lt $until) { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 25 }
        [void](Invoke-DiHelper 'notify')
        $di = Get-DirectInputVidPids -Fresh
        $seen = ($null -ne $di -and @($di | Where-Object { $_ -eq $vp }).Count -gt 0)
    } finally {
        foreach ($s in $sibs) { Enable-PnpDevice -InstanceId $s.InstanceId -Confirm:$false -ErrorAction SilentlyContinue }
    }
    Start-Sleep -Milliseconds 1500
    $di2 = Get-DirectInputVidPids -Fresh
    $after = ($null -ne $di2 -and @($di2 | Where-Object { $_ -eq $vp }).Count -gt 0)
    Write-Log "Re-register $($Name): games see it $(if ($after) { 'YES' } else { 'NO' }) (with other interfaces off: $(if ($seen) { 'yes' } else { 'no' }))."
    return $after
}

# Called when a profile activates: re-registers any of its controllers whose sibling interface took DirectInput's record
function Repair-ProfileJoystickInterfaces($Prof) {
    if (-not $Prof -or -not $script:AppSettings.AutoFixInterfaces) { return }
    foreach ($id in @($Prof.DeviceIds | Where-Object { $_ })) {
        try {
            if (Test-WrongDiInterface $id) {
                Write-Log "Profile '$($Prof.Name)': $id is hidden by another interface of the same device; re-registering it."
                [void](Invoke-JoystickReRegister $id)
            }
        } catch { Write-Log "Interface check for $id failed: $($_.Exception.Message)" 'Debug' }
    }
}

function Backup-DeviceJoyIds([string]$Reason, [string[]]$InstanceIds) {
    $vps = @($InstanceIds | Where-Object { $_ -match 'VID_[0-9A-F]{4}&PID_[0-9A-F]{4}' } | ForEach-Object { [regex]::Match($_, 'VID_[0-9A-F]{4}&PID_[0-9A-F]{4}').Value.ToUpperInvariant() } | Select-Object -Unique)
    if ($vps.Count) { [void](Backup-JoyRegistry $Reason $vps) }
}

# Saved IDs for the present game controllers: list of @{ Device; Id }
function Get-SavedJoyIds {
    $list = @()
    foreach ($g in @($script:DeviceCache | Where-Object { $_ -and $_.IsGameController })) {
        $list += [pscustomobject]@{ Device = $g; Id = (Get-DeviceJoyId ([string]$g.InstanceId)) }
    }
    return $list
}

# Enabled controllers whose saved ID is shared with another connected controller and that games can't see
function Get-JoyIdClashes($DiSees) {
    $saved = @(Get-SavedJoyIds | Where-Object { $null -ne $_.Id })
    $out = @()
    foreach ($grp in @($saved | Group-Object Id | Where-Object { $_.Count -gt 1 })) {
        $members = @($grp.Group | Where-Object { $_.Device.Status -eq 'Enabled' })
        if ($members.Count -lt 2) { continue }
        # The controller(s) games can already see keep the ID; if that can't be checked, the first one keeps it
        $keepers = @($members | Where-Object { $m = $_; $null -ne $DiSees -and @($DiSees | Where-Object { $_ -eq ([string]$m.Device.VidPid).ToUpperInvariant() }).Count -gt 0 })
        if ($keepers.Count -eq 0) { $keepers = @($members[0]) }
        if ($keepers.Count -ge $members.Count) { continue }
        foreach ($m in $members) {
            if (@($keepers | Where-Object { $_.Device.InstanceId -eq $m.Device.InstanceId }).Count) { continue }
            $others = @($grp.Group | Where-Object { $_.Device.InstanceId -ne $m.Device.InstanceId } | ForEach-Object { $_.Device.ActualProductName })
            $out += [pscustomobject]@{ Device = $m.Device; Id = [int]$m.Id; With = ($others -join ', ') }
        }
    }
    return $out
}

function Get-FreeJoyId([int[]]$Used) {
    for ($i = 0; $i -lt 16; $i++) { if ($Used -notcontains $i) { return $i } }
    return $null
}

function Get-JoyIdRows {
    $roots = @(Get-JoyTableRoots)
    $table = Read-JoyTable $roots[0]
    $games = @($script:DeviceCache | Where-Object { $_ -and $_.IsGameController })
    $rows = [System.Collections.Generic.List[object]]::new()
    $diSees = Get-DirectInputVidPids
    $slotsByVp = @{}

    for ($slot = 1; $slot -le 16; $slot++) {
        $e = $table[$slot]
        $oem = if ($e) { [string]$e.OEMName } else { '' }
        $vid = 0; $pv = 0; $axes = 0; $btns = 0
        $sc = $script:SlotCache[$slot]
        $r = if ($sc) { $axes = $sc.Axes; $btns = $sc.Buttons; $sc.Result } else { -1 }
        $found = @($games | Where-Object { ([string]$_.VidPid).ToUpperInvariant() -eq $oem })
        $enabled = @($found | Where-Object { $_.Status -eq 'Enabled' })
        if (-not $oem) {
            $status = if ($r -eq 0) { 'In use (not in table)' } else { 'Empty' }
            $kind = if ($r -eq 0) { 'Other' } else { 'Empty' }
        } elseif ($r -eq 0 -and $found.Count -gt 0 -and $enabled.Count -eq 0) {
            # The controller is disabled, yet Windows still finds something at this ID: another interface of the same device
            $other = @(Get-OtherActiveInterfaces $oem @($found | ForEach-Object { [string]$_.InstanceId }))
            $what = if ($other.Count) { (@($other | ForEach-Object { $_.FriendlyName }) | Select-Object -Unique) -join ', ' } else { 'another part of the device' }
            $status = "Disabled - but Windows still sees $what"; $kind = 'Partial'
        } elseif ($r -eq 0) {
            $status = 'OK'; $kind = 'OK'
        } elseif ($enabled.Count -gt 0) {
            if ($null -ne $diSees -and @($diSees | Where-Object { $_ -eq $oem }).Count -gt 0) {
                # Games (DirectInput) see it; only the old winmm joystick API can't open this slot
                $status = 'OK - games see it (old joystick API can''t use this ID)'; $kind = 'OK'
            } else {
                $status = "BROKEN - connected, but Windows can't use this ID"; $kind = 'Broken'
            }
        } elseif ($found.Count -gt 0) {
            $status = 'Reserved - controller disabled by a profile'; $kind = 'Reserved'
        } else {
            $status = 'Stale - controller not connected'; $kind = 'Stale'
        }
        $name = ''
        if ($found.Count -gt 0) { $name = [string]$found[0].ActualProductName }
        if (-not $name -and $oem) { $name = Get-OemDisplayName $oem }
        if (-not $name -and $oem) { $name = '(unknown device)' }
        $sees = if ($r -eq 0) { "$axes axes, $btns buttons" } elseif ($r -eq 167) { 'unplugged' } elseif ($r -eq 165) { 'nothing usable' } elseif ($r -lt 0) { '(not checked)' } else { "error $r" }
        $users = (@($found | ForEach-Object { Get-DeviceUsers ([string]$_.InstanceId) } | Where-Object { $_ }) | Select-Object -Unique) -join ', '
        if ($oem) {
            if (-not $slotsByVp.ContainsKey($oem)) { $slotsByVp[$oem] = [System.Collections.Generic.List[int]]::new() }
            $slotsByVp[$oem].Add($slot)
        }
        $rows.Add([pscustomobject]@{ Slot = $slot; VidPid = $oem; Kind = $kind; Status = $status; Name = $name; Sees = $sees; Users = $users; Devices = $found })
    }

    # Duplicates: more slots for a VID&PID than controllers of that type that are present
    foreach ($vp in $slotsByVp.Keys) {
        $present = @($games | Where-Object { ([string]$_.VidPid).ToUpperInvariant() -eq $vp }).Count
        $slots = @($slotsByVp[$vp])
        if ($slots.Count -le [Math]::Max(1, $present)) { continue }
        $keep = [Math]::Max(1, $present)
        # keep the working ones first, then the lowest numbers
        $ordered = @($slots | Sort-Object @{ Expression = { if ($rows[$_ - 1].Kind -eq 'OK') { 0 } else { 1 } } }, @{ Expression = { $_ } })
        foreach ($s in @($ordered | Select-Object -Skip $keep)) {
            $row = $rows[$s - 1]
            if ($row.Kind -ne 'OK') { $row.Kind = 'Duplicate'; $row.Status = 'Duplicate - extra ID for the same controller type' }
        }
    }

    # Enabled controllers that have no ID at all
    $clashes = @(Get-JoyIdClashes $diSees)
    $counted = @{}
    foreach ($g in @($games | Where-Object { $_.Status -eq 'Enabled' })) {
        $vp = ([string]$g.VidPid).ToUpperInvariant()
        if (-not $vp) { continue }
        $counted[$vp] = 1 + [int]$counted[$vp]
        $have = if ($slotsByVp.ContainsKey($vp)) { $slotsByVp[$vp].Count } else { 0 }
        if ($counted[$vp] -gt $have) {
            if ($null -ne $diSees -and @($diSees | Where-Object { $_ -eq $vp }).Count -gt 0) {
                $rows.Add([pscustomobject]@{ Slot = 0; VidPid = $vp; Kind = 'NoIdOk'; Status = 'No ID yet - games can see it'; Name = [string]$g.ActualProductName; Sees = 'DirectInput: yes'; Users = (Get-DeviceUsers ([string]$g.InstanceId)); Devices = @($g) })
            } else {
                $diText = if ($null -eq $diSees) { '' } else { 'DirectInput: NO' }
                $cl = @($clashes | Where-Object { $_.Device.InstanceId -eq $g.InstanceId } | Select-Object -First 1)
                if ($cl.Count) {
                    $rows.Add([pscustomobject]@{ Slot = 0; VidPid = $vp; Kind = 'Clash'; Status = "ID CLASH - shares saved ID $($cl[0].Id + 1) with $($cl[0].With) - click Fix problems"; Name = [string]$g.ActualProductName; Sees = $diText; Users = (Get-DeviceUsers ([string]$g.InstanceId)); Devices = @($g) })
                } else {
                    $rows.Add([pscustomobject]@{ Slot = 0; VidPid = $vp; Kind = 'Missing'; Status = 'NOT SEEN BY GAMES - click Diagnose'; Name = [string]$g.ActualProductName; Sees = $diText; Users = (Get-DeviceUsers ([string]$g.InstanceId)); Devices = @($g) })
                }
            }
        }
    }
    # Disabled controllers with no slot: listed too, so every connected game controller appears
    $listed = @{}
    foreach ($row in $rows) { foreach ($d in @($row.Devices)) { if ($d) { $listed[[string]$d.InstanceId] = $true } } }
    foreach ($g in @($games | Where-Object { $_.Status -ne 'Enabled' -and -not $listed.ContainsKey([string]$_.InstanceId) } | Sort-Object ActualProductName)) {
        $sv = Get-DeviceJoyId ([string]$g.InstanceId)
        $svText = if ($null -ne $sv) { "saved ID $($sv + 1)" } else { 'no saved ID yet' }
        $rows.Add([pscustomobject]@{ Slot = 0; VidPid = ([string]$g.VidPid).ToUpperInvariant(); Kind = 'Reserved'; Status = "Reserved - disabled by a profile, not in the ID table ($svText)"; Name = [string]$g.ActualProductName; Sees = ''; Users = (Get-DeviceUsers ([string]$g.InstanceId)); Devices = @($g) })
    }
    return $rows
}

# Turns the given (enabled) controllers off and back on one at a time, so Windows re-registers them
function Invoke-ControllerReconnect([object[]]$Devices, [int]$DelayMs = 1500, [string]$Why = 'Reconnecting controllers') {
    $list = @($Devices | Where-Object { $_ -and $_.InstanceId })
    if ($list.Count -eq 0) { return }
    Set-Busy "$Why..."
    try {
        foreach ($d in $list) {
            Disable-PnpDevice -InstanceId ([string]$d.InstanceId) -Confirm:$false -ErrorAction SilentlyContinue
            [System.Windows.Forms.Application]::DoEvents()
        }
        Start-Sleep -Milliseconds 500
        $n = 0
        foreach ($d in $list) {
            $n++
            if ($script:UI) { $script:UI.StatusText.Text = "$Why ($n of $($list.Count)): $($d.ActualProductName)" }
            Enable-PnpDevice -InstanceId ([string]$d.InstanceId) -Confirm:$false -ErrorAction SilentlyContinue
            Write-Log "Joystick IDs: reconnected $($d.ActualProductName) ($($d.InstanceId))." 'Debug'
            $until = [DateTime]::UtcNow.AddMilliseconds($DelayMs)
            while ([DateTime]::UtcNow -lt $until) { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 25 }
        }
        [void](Invoke-DiHelper 'notify')
        [void](Get-DirectInputVidPids -Fresh)
    } finally { Clear-Busy "$Why finished." }
}

# Runs a change with the poller held off (so it can't switch profiles mid-way)
function Invoke-WithPollerHeld([scriptblock]$Work) {
    $was = $script:InPoll
    $script:InPoll = $true
    try { & $Work } finally { $script:InPoll = $was }
}

# ---------- Joystick ID repair actions ----------
function Get-PresentGameControllers([switch]$EnabledOnly) {
    $g = @($script:DeviceCache | Where-Object { $_ -and $_.IsGameController })
    if ($EnabledOnly) { $g = @($g | Where-Object { $_.Status -eq 'Enabled' }) }
    return $g
}

function Confirm-Action([string]$Title, [string]$Text) {
    $ans = [System.Windows.Forms.MessageBox]::Show($Text, "$($script:AppName) - $Title",
        [System.Windows.Forms.MessageBoxButtons]::OKCancel, [System.Windows.Forms.MessageBoxIcon]::Warning)
    return ($ans -eq [System.Windows.Forms.DialogResult]::OK)
}

# Puts the active profile's device / app state back after a repair touched controllers
function Restore-ProfileDeviceState {
    Apply-ProfileState -TargetProfileName $script:ActiveProfileName -ForceReapply $true
}

# Move a slot's entry to another ID (or swap the two)
function Move-JoySlot([int]$From, [int]$To) {
    if ($From -eq $To -or $From -lt 1 -or $To -lt 1 -or $From -gt 16 -or $To -gt 16) { return }
    $roots = @(Get-JoyTableRoots)
    $rows = @(Get-JoyIdRows)
    $a = $rows | Where-Object { $_.Slot -eq $From } | Select-Object -First 1
    $b = $rows | Where-Object { $_.Slot -eq $To } | Select-Object -First 1
    $what = if ($b -and $b.VidPid) { "Swap ID $From ($($a.Name)) with ID $To ($($b.Name))" } else { "Move $($a.Name) from ID $From to ID $To" }
    if (-not (Confirm-Action 'Joystick IDs' "$what?`n`nThe affected controllers reconnect briefly so Windows picks up the change. Games that saved bindings by ID may need those bindings checked.`n`nA backup is saved first.")) { return }
    [void](Backup-JoyRegistry "move$From-$To")
    Invoke-WithPollerHeld {
        foreach ($root in $roots) {
            $t = Read-JoyTable $root
            $ea = $t[$From]; $eb = $t[$To]
            Clear-JoySlot $root $From
            Clear-JoySlot $root $To
            if ($ea) { Write-JoySlot $root $To $ea }
            if ($eb) { Write-JoySlot $root $From $eb }
        }
        $moveIds = @()
        if ($a) { foreach ($d in @($a.Devices)) { $moveIds += [string]$d.InstanceId } }
        if ($b) { foreach ($d in @($b.Devices)) { $moveIds += [string]$d.InstanceId } }
        Backup-DeviceJoyIds "move$From-$To" $moveIds
        if ($a) { foreach ($d in @($a.Devices)) { try { Set-DeviceJoyId ([string]$d.InstanceId) ($To - 1) } catch { } } }
        if ($b) { foreach ($d in @($b.Devices)) { try { Set-DeviceJoyId ([string]$d.InstanceId) ($From - 1) } catch { } } }
        Write-Log "Joystick IDs: $what."
        $devs = @()
        foreach ($row in @($a, $b)) { if ($row) { $devs += @($row.Devices | Where-Object { $_.Status -eq 'Enabled' }) } }
        Invoke-ControllerReconnect $devs 1000 'Applying the new IDs'
    }
}

# Gives one connected controller a specific joystick ID (1-16). Whoever holds that ID gets the controller's old ID
# (or the first free one). Updates DirectInput's saved IDs and the ID table, then reconnects both.
function Move-ControllerToId($Row, [int]$To) {
    $dev = @($Row.Devices | Sort-Object @{ Expression = { if ($_.Status -eq 'Enabled') { 0 } else { 1 } } } | Select-Object -First 1)
    if ($dev.Count -eq 0) { return }
    $dev = $dev[0]
    $saved = @(Get-SavedJoyIds)
    $fromId = Get-DeviceJoyId ([string]$dev.InstanceId)
    if ($null -eq (Get-DeviceCalibEntry ([string]$dev.InstanceId))) {
        [void][System.Windows.Forms.MessageBox]::Show("Windows hasn't created a saved ID for $($dev.ActualProductName) yet, so it can't be moved. Open Game Controllers once with it connected, then try again.", $script:AppName)
        return
    }
    $occ = @($saved | Where-Object { $null -ne $_.Id -and [int]$_.Id -eq ($To - 1) -and $_.Device.InstanceId -ne $dev.InstanceId } | Select-Object -First 1)
    $occNew = $null
    if ($occ.Count) {
        if ($null -ne $fromId -and [int]$fromId -ne ($To - 1)) { $occNew = [int]$fromId }
        else {
            $used = @($saved | Where-Object { $null -ne $_.Id -and $_.Device.InstanceId -ne $dev.InstanceId -and $_.Device.InstanceId -ne $occ[0].Device.InstanceId } | ForEach-Object { [int]$_.Id }) + @($To - 1)
            $occNew = Get-FreeJoyId $used
        }
    }
    $what = "Give $($dev.ActualProductName) joystick ID $To"
    if ($occ.Count) { $what += "; $($occ[0].Device.ActualProductName) moves from ID $To to ID $($occNew + 1)" }
    if (-not (Confirm-Action 'Joystick IDs' "$what?`n`nBoth controllers reconnect briefly. Games that bind by joystick number may need bindings checked. A backup is saved first.")) { return }
    $vps = @(@($dev.VidPid) + @($occ | ForEach-Object { $_.Device.VidPid }) | Where-Object { $_ } | ForEach-Object { ([string]$_).ToUpperInvariant() } | Select-Object -Unique)
    [void](Backup-JoyRegistry "setid$To" $vps)
    Invoke-WithPollerHeld {
        $devs = @($dev) + @($occ | ForEach-Object { $_.Device })
        $on = @($devs | Where-Object { $_.Status -eq 'Enabled' })
        foreach ($d in $on) { Disable-PnpDevice -InstanceId ([string]$d.InstanceId) -Confirm:$false -ErrorAction SilentlyContinue }
        Set-DeviceJoyId ([string]$dev.InstanceId) ($To - 1)
        if ($occ.Count -and $null -ne $occNew) { Set-DeviceJoyId ([string]$occ[0].Device.InstanceId) $occNew }
        Write-Log "Joystick IDs: $what."
        # Line the table up with the new saved IDs (as if every listed controller were enabled)
        $align = @(Get-JoyTableAlignment $null)
        $table = Read-JoyTable (@(Get-JoyTableRoots)[0])
        $extra = @()
        foreach ($d in $devs) {
            if (@($align | Where-Object { $_.Device.InstanceId -eq $d.InstanceId }).Count) { continue }
            $sv = Get-DeviceJoyId ([string]$d.InstanceId)
            $vp = ([string]$d.VidPid).ToUpperInvariant()
            $extra += [pscustomobject]@{ Device = $d; VidPid = $vp; Saved = $sv; Slot = $(if ($null -ne $sv) { [int]$sv + 1 } else { 0 }); SlotOwner = ''; HomeSlots = @($table.Keys | Where-Object { $table[$_].OEMName -eq $vp }); Visible = $false; Aligned = $false }
        }
        Sync-JoyTableToSavedIds (@($align) + @($extra))
        [void](Invoke-DiHelper 'notify')
        Start-Sleep -Milliseconds 500
        foreach ($d in ($on | Sort-Object @{ Expression = { if ($_.InstanceId -eq $dev.InstanceId) { 0 } else { 1 } } })) {
            Enable-PnpDevice -InstanceId ([string]$d.InstanceId) -Confirm:$false -ErrorAction SilentlyContinue
            $until = [DateTime]::UtcNow.AddMilliseconds(2000)
            while ([DateTime]::UtcNow -lt $until) { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 25 }
        }
    }
    $di = Get-DirectInputVidPids -Fresh
    $lines = @()
    foreach ($d in @(@($dev) + @($occ | ForEach-Object { $_.Device }))) {
        $now = Get-DeviceJoyId ([string]$d.InstanceId)
        $seen = ($null -ne $di -and @($di | Where-Object { $_ -eq ([string]$d.VidPid).ToUpperInvariant() }).Count -gt 0)
        $lines += "$($d.ActualProductName): saved ID $(if ($null -ne $now) { $now + 1 } else { 'none' }), $(if ($seen) { 'games see it' } else { 'games do NOT see it' })"
    }
    [void][System.Windows.Forms.MessageBox]::Show(($lines -join "`n"), "$($script:AppName) - ID changed")
}

function Clear-JoySlotFromUi([int]$Slot) {
    $row = @(Get-JoyIdRows) | Where-Object { $_.Slot -eq $Slot } | Select-Object -First 1
    if (-not $row -or -not $row.VidPid) { return }
    if (-not (Confirm-Action 'Joystick IDs' "Clear ID $Slot ($($row.Name))?`n`nIf that controller is connected, it is reconnected and Windows gives it a fresh ID.`n`nA backup is saved first.")) { return }
    [void](Backup-JoyRegistry "clear$Slot")
    Invoke-WithPollerHeld {
        foreach ($root in @(Get-JoyTableRoots)) { Clear-JoySlot $root $Slot }
        Write-Log "Joystick IDs: cleared ID $Slot ($($row.Name))."
        Invoke-ControllerReconnect @($row.Devices | Where-Object { $_.Status -eq 'Enabled' }) 1500 'Re-registering the controller'
    }
}

# ---------- Programs that hold or hide controllers (closed during repairs, profile apps relaunched after) ----------
# Process names (regex, case-insensitive) of tools that commonly open controllers exclusively or remap them
$script:ControllerGrabberPattern = '^(JoyToKey.*|VPC.*|Virpil.*|.*Joystick.?Gremlin.*|vJoyConf.*|vJoyList|x360ce.*|DS4Windows|UCR|FreePIE.*|HidHideClient|TARGETGUI|TARGET Script Editor|ThrustmasterTARGET.*|SimHub.*|AntiMicroX|JoystickCurves|Opentrack)$'

function Get-ActiveProfileObject {
    if (-not $script:ActiveProfileName) { return $null }
    return ($script:Profiles | Where-Object { $_.Name -eq $script:ActiveProfileName } | Select-Object -First 1)
}

# Running programs that may hold controllers: known tools plus the active profile's companion apps
function Get-ControllerGrabberProcesses {
    $names = @{}
    $prof = Get-ActiveProfileObject
    if ($prof) {
        foreach ($exe in @($prof.SecondaryExes | Where-Object { $_ })) { $names[[System.IO.Path]::GetFileNameWithoutExtension($exe).ToLowerInvariant()] = $true }
    }
    $self = $PID
    $list = @(Get-Process -ErrorAction SilentlyContinue | Where-Object {
        $_.Id -ne $self -and ($_.ProcessName -match $script:ControllerGrabberPattern -or $names.ContainsKey($_.ProcessName.ToLowerInvariant()))
    })
    $out = @()
    foreach ($g in @($list | Group-Object ProcessName)) {
        $p = $g.Group[0]
        $path = ''
        try { $path = [string]$p.Path } catch { }
        $isProfileApp = $names.ContainsKey($p.ProcessName.ToLowerInvariant())
        $title = $p.ProcessName
        try { if ($p.MainModule.FileVersionInfo.FileDescription) { $title = "$($p.MainModule.FileVersionInfo.FileDescription) ($($p.ProcessName))" } } catch { }
        $out += [pscustomobject]@{ Name = $p.ProcessName; Title = $title; Path = $path; ProfileApp = $isProfileApp; Ids = @($g.Group | ForEach-Object { $_.Id }) }
    }
    return $out
}

# Closes them politely (window close), then forcefully after a short wait
function Close-ControllerGrabbers([object[]]$Apps) {
    foreach ($a in @($Apps)) {
        foreach ($procId in $a.Ids) {
            try { $p = Get-Process -Id $procId -ErrorAction Stop; if ($p.MainWindowHandle -ne [IntPtr]::Zero) { [void]$p.CloseMainWindow() } } catch { }
        }
    }
    $until = [DateTime]::UtcNow.AddSeconds(3)
    while ([DateTime]::UtcNow -lt $until) {
        $left = @($Apps | ForEach-Object { $_.Ids } | Where-Object { Get-Process -Id $_ -ErrorAction SilentlyContinue })
        if ($left.Count -eq 0) { break }
        [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 100
    }
    foreach ($a in @($Apps)) {
        foreach ($procId in $a.Ids) { Stop-Process -Id $procId -Force -ErrorAction SilentlyContinue }
        Write-Log "Joystick IDs: closed '$($a.Name)' before the repair."
    }
    $script:ProcSnap = $null
    Start-Sleep -Milliseconds 500
}

# Relaunches the active profile's companion apps (only those that were closed and aren't running again)
function Restore-ControllerGrabbers([object[]]$Apps) {
    $prof = Get-ActiveProfileObject
    $reopened = @()
    if ($prof) {
        $closedProfileApps = @($Apps | Where-Object { $_.ProfileApp })
        if ($closedProfileApps.Count) {
            Start-SecondaryAppsForProfile $prof
            $reopened = @($closedProfileApps | ForEach-Object { $_.Name })
        }
    }
    return $reopened
}

# Automatic repair: clear broken / stale / duplicate IDs, then reconnect controllers that need an ID
function Invoke-JoyIdFix {
    $rows = @(Get-JoyIdRows)
    $clear = @($rows | Where-Object { $_.Slot -gt 0 -and $_.Kind -in @('Broken', 'Stale', 'Duplicate') })
    $missing = @($rows | Where-Object { $_.Kind -in @('Missing', 'Clash') })
    $clashes = @(Get-JoyIdClashes (Get-DirectInputVidPids -Fresh))
    $missingVps = @($missing | ForEach-Object { $_.VidPid })
    $guidFixes = @()
    foreach ($g in @(Get-DiGuidClashes)) {
        foreach ($rc in @($g.Records | Where-Object { $missingVps -contains $_.VidPid })) { $guidFixes += [pscustomobject]@{ VidPid = $rc.VidPid; Guid = $g.Guid } }
    }
    $guidFixes = @($guidFixes | Sort-Object VidPid, Guid -Unique)
    $alignment = @(Get-JoyTableAlignment (Get-DirectInputVidPids))
    $needSync = (@($alignment | Where-Object { -not $_.Aligned -and $_.Slot -ge 1 }).Count -gt 0)
    $ifaceFix = @()
    foreach ($r in $missing) { foreach ($d in @($r.Devices | Where-Object { $_.Status -eq 'Enabled' })) { if (Test-WrongDiInterface ([string]$d.InstanceId)) { $ifaceFix += $d } } }
    $apps = @(Get-ControllerGrabberProcesses)
    if ($clear.Count -eq 0 -and $missing.Count -eq 0 -and $clashes.Count -eq 0 -and -not $needSync) {
        $msg = 'No problems found.'
        if (@($rows | Where-Object { $_.Kind -eq 'Reserved' }).Count -gt 0) {
            $msg += "`n`nSome IDs belong to controllers that a profile has disabled, so they can't be checked right now. Activate the profile that uses them, then check again."
        }
        [void][System.Windows.Forms.MessageBox]::Show($msg, "$($script:AppName) - Joystick IDs")
        return
    }
    $plan = @()
    foreach ($a in $apps) { $plan += "Close $($a.Title)$(if ($a.ProfileApp) { ' (reopened afterwards)' })" }
    foreach ($r in $clear) { $plan += "Clear ID $($r.Slot): $($r.Name) - $($r.Kind.ToLower())" }
    if ($needSync) {
        foreach ($al in @($alignment | Where-Object { -not $_.Aligned -and $_.Slot -ge 1 })) { $plan += "Put $($al.Device.ActualProductName) in ID table slot $($al.Slot) to match its saved ID (now: $(if ($al.SlotOwner) { $al.SlotOwner } else { 'empty' }))" }
    }
    foreach ($d in $ifaceFix) { $plan += "Re-register $($d.ActualProductName)'s joystick: its other interface is switched off briefly so Windows registers the joystick, then back on" }
    foreach ($gf in $guidFixes) { $plan += "Remove the GUID $($gf.Guid) that $($gf.VidPid) shares with another controller (Windows creates a new one)" }
    # Free saved IDs: not used by any other connected controller (enabled or disabled) or by another model's table slot
    $newIds = @{}
    if ($clashes.Count) {
        $clashIds = @($clashes | ForEach-Object { [string]$_.Device.InstanceId })
        $used = @(Get-SavedJoyIds | Where-Object { $null -ne $_.Id -and $clashIds -notcontains [string]$_.Device.InstanceId } | ForEach-Object { [int]$_.Id })
        $clashVps = @($clashes | ForEach-Object { ([string]$_.Device.VidPid).ToUpperInvariant() })
        $tbl = Read-JoyTable (@(Get-JoyTableRoots)[0])
        foreach ($slot in @($tbl.Keys)) { if ($clashVps -notcontains $tbl[$slot].OEMName -and @($clear | Where-Object { $_.Slot -eq $slot }).Count -eq 0) { $used += ($slot - 1) } }
        foreach ($c in $clashes) {
            $free = Get-FreeJoyId $used
            if ($null -eq $free) { continue }
            $used += $free
            $newIds[[string]$c.Device.InstanceId] = $free
            $plan += "Give $($c.Device.ActualProductName) joystick ID $($free + 1) (it shares ID $($c.Id + 1) with $($c.With))"
        }
    }
    $reconnect = @()
    foreach ($r in @($clear | Where-Object { $_.Kind -eq 'Broken' }) + $missing) { $reconnect += @($r.Devices | Where-Object { $_.Status -eq 'Enabled' }) }
    $reconnect += @($alignment | Where-Object { -not $_.Visible } | ForEach-Object { $_.Device })
    $reconnect = @($reconnect | Sort-Object InstanceId -Unique)
    foreach ($d in $reconnect) { $plan += "Reconnect $($d.ActualProductName) so Windows registers it again" }
    $plan += 'Check again whether games can see every controller'
    if (-not (Confirm-Action 'Fix joystick IDs' "These steps will run:`n`n- $($plan -join "`n- ")`n`nClose any game first. Working IDs are left alone. A backup is saved first.")) { return }
    [void](Backup-JoyRegistry 'fix' @(@($clear | ForEach-Object { $_.VidPid }) + @($guidFixes | ForEach-Object { $_.VidPid }) | Select-Object -Unique))
    if ($newIds.Count) { Backup-DeviceJoyIds 'fix' @($newIds.Keys) }
    $state = @{ Reopened = @() }
    Invoke-WithPollerHeld {
        try {
            if ($apps.Count) {
                Set-Busy "Closing $($apps.Count) program(s) that can hold controllers..."
                try { Close-ControllerGrabbers $apps } finally { Clear-Busy }
            }
            foreach ($root in @(Get-JoyTableRoots)) { foreach ($r in $clear) { Clear-JoySlot $root $r.Slot } }
            foreach ($gf in $guidFixes) { try { [void](Remove-DiGuidRecords $gf.VidPid $gf.Guid) } catch { Write-Log "Joystick IDs: couldn't remove GUID records: $($_.Exception.Message)" } }
            foreach ($inst in @($newIds.Keys)) {
                try {
                    Set-DeviceJoyId $inst $newIds[$inst]
                    Write-Log "Joystick IDs: set the saved joystick ID of $inst to $($newIds[$inst] + 1) (was clashing)."
                } catch { Write-Log "Joystick IDs: couldn't set the saved ID of $($inst): $($_.Exception.Message)" }
            }
            # Line the table up with the saved IDs as they are now (after any new IDs above)
            $alignNow = @(Get-JoyTableAlignment $null)
            if (@($alignNow | Where-Object { -not $_.Aligned -and $_.Slot -ge 1 }).Count) {
                try { Sync-JoyTableToSavedIds $alignNow } catch { Write-Log "Joystick IDs: couldn't line up the table: $($_.Exception.Message)" }
            }
            Write-Log "Joystick IDs: fix closed $($apps.Count) program(s), cleared $($clear.Count) ID(s) and reconnects $($reconnect.Count) controller(s)."
            Invoke-ControllerReconnect @($reconnect | Where-Object { $ifaceFix.InstanceId -notcontains $_.InstanceId }) 1500 'Re-registering controllers'
            foreach ($d in $ifaceFix) {
                Set-Busy "Re-registering $($d.ActualProductName)..."
                try { [void](Invoke-JoystickReRegister ([string]$d.InstanceId) ([string]$d.ActualProductName)) } finally { Clear-Busy }
            }
        } finally {
            # Relaunch the profile's companion apps even if the repair failed part-way
            if ($apps.Count) { $state.Reopened = @(Restore-ControllerGrabbers $apps) }
        }
    }

    # Report: does DirectInput see the controllers now?
    $di = Get-DirectInputVidPids -Fresh
    $lines = @()
    if ($null -ne $di) {
        foreach ($d in $reconnect) {
            $ok = @($di | Where-Object { $_ -eq ([string]$d.VidPid).ToUpperInvariant() }).Count -gt 0
            $lines += "$($d.ActualProductName): $(if ($ok) { 'games can see it now' } else { 'games still can''t see it' })"
        }
    }
    $closedOnly = @($apps | Where-Object { -not $_.ProfileApp } | ForEach-Object { $_.Title })
    $reopened = @($state.Reopened)
    if ($reopened.Count) { $lines += "Reopened: $($reopened -join ', ')" }
    if ($closedOnly.Count) { $lines += "Left closed (open again if you need it): $($closedOnly -join ', ')" }
    if (@($lines | Where-Object { $_ -match "still can't" }).Count) { $lines += "`nSelect the controller and click Diagnose to find what is still blocking it." }
    if ($lines.Count) { [void][System.Windows.Forms.MessageBox]::Show(($lines -join "`n"), "$($script:AppName) - Fix finished") }
}

# Full rebuild: empty the table, then bring every controller back one by one in the current ID order
function Invoke-JoyIdRebuild {
    $rows = @(Get-JoyIdRows)
    $all = @(Get-PresentGameControllers)
    if ($all.Count -eq 0) { [void][System.Windows.Forms.MessageBox]::Show('No game controllers found. Rescan devices first.', $script:AppName); return }
    # Order: controllers that already have a working ID keep their relative order, then everything else by name
    $ordered = [System.Collections.Generic.List[object]]::new()
    foreach ($r in @($rows | Where-Object { $_.Slot -gt 0 -and $_.VidPid } | Sort-Object Slot)) {
        foreach ($d in @($r.Devices)) { if (-not ($ordered | Where-Object { $_.InstanceId -eq $d.InstanceId })) { $ordered.Add($d) } }
    }
    foreach ($d in @($all | Sort-Object @{ Expression = { if ($_.Status -eq 'Enabled') { 0 } else { 1 } } }, ActualProductName)) { if (-not ($ordered | Where-Object { $_.InstanceId -eq $d.InstanceId })) { $ordered.Add($d) } }
    $names = @($ordered | ForEach-Object { $_.ActualProductName })
    $text = "Rebuild all joystick IDs?`n`nSaved IDs held by controllers that aren't connected (and duplicate entries) are cleared, so the numbers run 1, 2, 3... without gaps.`n`nThe ID table is emptied, then every game controller is switched off and brought back one at a time, which takes about 2 seconds each. They get new IDs in this order:`n`n"
    for ($i = 0; $i -lt $names.Count; $i++) { $text += "  ID $($i + 1): $($names[$i])`n" }
    $text += "`nControllers that a profile keeps disabled are switched on briefly so they get an ID too, then your current profile state is put back. Games that saved bindings by ID may need those bindings checked. A backup is saved first."
    if (-not (Confirm-Action 'Rebuild joystick IDs' $text)) { return }
    [void](Backup-JoyRegistry 'rebuild')
    Invoke-WithPollerHeld {
        Set-Busy 'Rebuilding joystick IDs...'
        try {
            foreach ($d in $ordered) {
                Disable-PnpDevice -InstanceId ([string]$d.InstanceId) -Confirm:$false -ErrorAction SilentlyContinue
                [System.Windows.Forms.Application]::DoEvents()
            }
            foreach ($root in @(Get-JoyTableRoots)) { for ($s = 1; $s -le 16; $s++) { Clear-JoySlot $root $s } }
            Backup-DeviceJoyIds 'rebuild' @($ordered | ForEach-Object { [string]$_.InstanceId })
            Backup-DirectInputKey 'rebuild'
            [void](Clear-StaleSavedJoyIds)
            $i = 0
            foreach ($d in $ordered) {
                # Assign IDs in the new order up front, so no two controllers can end up sharing one
                try { Set-DeviceJoyId ([string]$d.InstanceId) $i } catch { }
                $i++
            }
            [void](Invoke-DiHelper 'notify')
            Start-Sleep -Milliseconds 800
            $n = 0
            foreach ($d in $ordered) {
                $n++
                $script:UI.StatusText.Text = "Rebuilding joystick IDs ($n of $($ordered.Count)): $($d.ActualProductName)"
                Enable-PnpDevice -InstanceId ([string]$d.InstanceId) -Confirm:$false -ErrorAction SilentlyContinue
                $until = [DateTime]::UtcNow.AddMilliseconds(2000)
                while ([DateTime]::UtcNow -lt $until) { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 25 }
            }
            Write-Log "Joystick IDs: rebuilt the table for $($ordered.Count) controller(s): $($names -join ', ')."
            Restore-ProfileDeviceState
        } finally { Clear-Busy 'Joystick IDs rebuilt.' }
    }
}

# Removes DirectInput's cached per-device data (calibration, OEM entries) so Windows recreates it
function Reset-DirectInputCache([string[]]$VidPids) {
    $vps = @($VidPids | Where-Object { $_ } | ForEach-Object { $_.ToUpperInvariant() } | Select-Object -Unique)
    if ($vps.Count -eq 0) { return }
    $names = @($vps | ForEach-Object { $vp = $_; $n = (@(Get-PresentGameControllers) | Where-Object { ([string]$_.VidPid).ToUpperInvariant() -eq $vp } | Select-Object -First 1).ActualProductName; if ($n) { "$n ($vp)" } else { $vp } })
    if (-not (Confirm-Action 'Reset DirectInput cache' "Reset Windows' cached game-controller data for:`n`n- $($names -join "`n- ")`n`nThis removes any calibration made in Game Controllers (joy.cpl); calibration done in the maker's own software is not affected. The controllers then reconnect so Windows rebuilds the data. A backup is saved first.")) { return }
    [void](Backup-JoyRegistry 'dinputreset' $vps)
    Invoke-WithPollerHeld {
        foreach ($vp in $vps) {
            foreach ($loc in @(@('HKCU', "$($script:JoyPropsBase)\DirectInput\$vp"), @('HKCU', "$($script:JoyPropsBase)\Joystick\OEM\$vp"), @('HKLM', "$($script:JoyPropsBase)\Joystick\OEM\$vp"))) {
                try { (Get-RegHive $loc[0]).DeleteSubKeyTree($loc[1], $false) } catch { Write-Log "DirectInput reset: couldn't remove $($loc[0])\$($loc[1]): $($_.Exception.Message)" }
            }
        }
        Write-Log "Joystick IDs: reset DirectInput cache for $($vps -join ', ')."
        $devs = @(Get-PresentGameControllers -EnabledOnly | Where-Object { $vps -contains ([string]$_.VidPid).ToUpperInvariant() })
        Invoke-ControllerReconnect $devs 1500 'Reconnecting controllers'
    }
}

# ---------- Reset all DirectInput data: Windows rebuilds every joystick record from the connected controllers ----------
function Reset-AllDirectInputData {
    $all = @(Get-PresentGameControllers)
    $enabled = @($all | Where-Object { $_.Status -eq 'Enabled' })
    if ($enabled.Count -eq 0) { [void][System.Windows.Forms.MessageBox]::Show('No enabled game controllers found. Click Enable all controllers (Controller Test tab) or activate a profile first.', $script:AppName); return }
    $apps = @(Get-ControllerGrabberProcesses)
    # Bring them back in their current working-ID order, then the rest by name
    $order = @($enabled | Sort-Object @{ Expression = { $x = Get-DeviceJoyId ([string]$_.InstanceId); if ($null -eq $x) { 99 } else { $x } } }, ActualProductName)
    $text = "Reset ALL of Windows' game controller data for your account?`n`nThis deletes the joystick ID table, DirectInput's saved records (IDs, GUIDs, joy.cpl calibration) and the per-model entries for every controller Windows has ever seen, then reconnects your enabled controllers one at a time so Windows rebuilds everything from scratch:`n`n"
    for ($i = 0; $i -lt $order.Count; $i++) { $text += "  $($i + 1). $($order[$i].ActualProductName)`n" }
    if ($apps.Count) { $text += "`nThese programs are closed first: $((@($apps | ForEach-Object { $_.Name })) -join ', ') (your profile's apps are reopened)." }
    $text += "`n`nCalibration made in Game Controllers (joy.cpl) is lost; calibration in VPC, Heusinkveld, Simucube or other makers' software is NOT affected. Games that bind by joystick number may need bindings checked. Everything is backed up first and can be restored. Close all games first."
    if (-not (Confirm-Action 'Reset all DirectInput data' $text)) { return }

    if (-not (Test-Path -LiteralPath $script:JoyBackupDir)) { New-Item -ItemType Directory -Path $script:JoyBackupDir -Force | Out-Null }
    $stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
    $keys = @(
        @{ Path = "HKCU\System\CurrentControlSet\Control\MediaProperties"; Tag = 'HKCU_MediaProperties' },
        @{ Path = "HKCU\System\CurrentControlSet\Control\MediaResources\Joystick"; Tag = 'HKCU_MediaResources_Joystick' }
    )
    foreach ($k in $keys) {
        $file = Join-Path $script:JoyBackupDir ("{0}_resetall_{1}.reg" -f $stamp, $k.Tag)
        & reg.exe export $k.Path $file /y 2>&1 | Out-Null
    }
    Write-Log "Reset all DirectInput data: backed up to $($script:JoyBackupDir) ($stamp)."

    $state = @{ Reopened = @() }
    Invoke-WithPollerHeld {
        try {
            if ($apps.Count) { Set-Busy 'Closing controller tools...'; try { Close-ControllerGrabbers $apps } finally { Clear-Busy } }
            Set-Busy 'Resetting all game controller data...'
            try {
                foreach ($d in $order) { Disable-PnpDevice -InstanceId ([string]$d.InstanceId) -Confirm:$false -ErrorAction SilentlyContinue; [System.Windows.Forms.Application]::DoEvents() }
                Start-Sleep -Milliseconds 800
                $hk = [Microsoft.Win32.Registry]::CurrentUser
                foreach ($p in @("$($script:JoyPropsBase)\DirectInput", "$($script:JoyPropsBase)\Joystick", 'System\CurrentControlSet\Control\MediaResources\Joystick')) {
                    try { $hk.DeleteSubKeyTree($p, $false); Write-Log "Reset all DirectInput data: deleted HKCU\$p." } catch { Write-Log "Reset all DirectInput data: couldn't delete HKCU\$($p): $($_.Exception.Message)" }
                }
                [void](Invoke-DiHelper 'notify')
                $n = 0
                foreach ($d in $order) {
                    $n++
                    $script:UI.StatusText.Text = "Rebuilding ($n of $($order.Count)): $($d.ActualProductName)"
                    Enable-PnpDevice -InstanceId ([string]$d.InstanceId) -Confirm:$false -ErrorAction SilentlyContinue
                    $until = [DateTime]::UtcNow.AddMilliseconds(2500)
                    while ([DateTime]::UtcNow -lt $until) { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 25 }
                    # Let DirectInput register this one before the next arrives
                    [void](Get-DirectInputVidPids -Fresh)
                }
            } finally { Clear-Busy 'Game controller data reset.' }
        } finally {
            if ($apps.Count) { $state.Reopened = @(Restore-ControllerGrabbers $apps) }
        }
    }
    $di = Get-DirectInputVidPids -Fresh
    $lines = @()
    foreach ($d in $order) {
        $ok = ($null -ne $di -and @($di | Where-Object { $_ -eq ([string]$d.VidPid).ToUpperInvariant() }).Count -gt 0)
        $lines += "$($d.ActualProductName): $(if ($ok) { 'games see it' } else { 'still NOT seen by games' })"
    }
    if (@($state.Reopened).Count) { $lines += "`nReopened: $(@($state.Reopened) -join ', ')" }
    if (@($lines | Where-Object { $_ -match 'NOT seen' }).Count) { $lines += "`nRestart Windows once and check again: some of this data is only reloaded at sign-in." }
    Write-Log "Reset all DirectInput data finished. $($lines -join ' | ')"
    [void][System.Windows.Forms.MessageBox]::Show(($lines -join "`n"), "$($script:AppName) - Reset finished")
}

# ---------- Repair & reboot: everything that fixed hidden controllers, in one go ----------
# For each enabled controller games can't see: close controller tools, remove its leftover (ghost) device entries,
# reset Windows' cached data for the model (DirectInput record, OEM entry incl. OEMData flags, ID-table slots),
# reconnect it, then offer a restart (some of this data is only reloaded at sign-in).
function Invoke-FullControllerRepair {
    $rows = @(Get-JoyIdRows)
    $targets = @()
    foreach ($r in @($rows | Where-Object { $_.Kind -in @('Broken', 'Missing', 'Clash') })) {
        foreach ($d in @($r.Devices | Where-Object { $_.Status -eq 'Enabled' })) { $targets += $d }
    }
    $targets = @($targets | Sort-Object InstanceId -Unique)
    if ($targets.Count -eq 0) {
        [void][System.Windows.Forms.MessageBox]::Show("Games can already see every enabled controller.`n`nIf a controller is missing, activate the profile that uses it (or click Enable all controllers on the Controller Test tab) so it can be checked, then try again.", "$($script:AppName) - Repair")
        return
    }
    $vps = @($targets | ForEach-Object { ([string]$_.VidPid).ToUpperInvariant() } | Where-Object { $_ } | Select-Object -Unique)
    $ghosts = @()
    Set-Busy 'Looking for leftover device entries...'
    try {
        $ghosts = @(Get-PnpDevice -ErrorAction SilentlyContinue | Where-Object {
            -not $_.Present -and $_.InstanceId -match '^(USB|HID)\\' -and $(foreach ($vp in $vps) { if ($_.InstanceId.ToUpperInvariant().Contains($vp)) { $true; break } })
        })
    } finally { Clear-Busy }
    $apps = @(Get-ControllerGrabberProcesses)

    $plan = @()
    if ($apps.Count) { $plan += "Close: $((@($apps | ForEach-Object { $_.Name })) -join ', ') (reopened afterwards if you don't restart)" }
    foreach ($d in $targets) {
        $vp = ([string]$d.VidPid).ToUpperInvariant()
        $g = @($ghosts | Where-Object { $_.InstanceId.ToUpperInvariant().Contains($vp) }).Count
        $plan += "$($d.ActualProductName): $(if ($g) { "remove $g leftover entr$(if ($g -eq 1) { 'y' } else { 'ies' }) from old ports, " })reset Windows' saved data for it (DirectInput record, OEM settings, joystick ID slots), then reconnect it"
    }
    $text = "Repair the controllers games can't see?`n`n- $($plan -join "`n- ")`n`nCalibration made in Game Controllers (joy.cpl) for these controllers is reset; calibration in the makers' own software is not. Everything is backed up first. Close any game before continuing.`n`nYou'll be asked whether to restart Windows at the end."
    if (-not (Confirm-Action 'Repair controllers' $text)) { return }

    [void](Backup-JoyRegistry 'repair' $vps)
    Write-Log "Repair: starting for $((@($targets | ForEach-Object { $_.ActualProductName })) -join ', ')."
    $state = @{ Removed = 0 }
    Invoke-WithPollerHeld {
        if ($apps.Count) { Set-Busy 'Closing controller tools...'; try { Close-ControllerGrabbers $apps } finally { Clear-Busy } }
        Set-Busy 'Repairing controllers...'
        try {
            # 1. Leftover device entries from old ports
            foreach ($gh in $ghosts) {
                $script:UI.StatusText.Text = "Removing leftover entry: $($gh.FriendlyName)"
                & pnputil.exe /remove-device "$($gh.InstanceId)" 2>&1 | Out-Null
                if ($LASTEXITCODE -eq 0) { $state.Removed++ }
                [System.Windows.Forms.Application]::DoEvents()
            }
            # 2. Windows' saved data for each model (OEMData flags included), and its ID-table slots
            foreach ($d in $targets) { Disable-PnpDevice -InstanceId ([string]$d.InstanceId) -Confirm:$false -ErrorAction SilentlyContinue }
            foreach ($vp in $vps) {
                foreach ($loc in @(@('HKCU', "$($script:JoyPropsBase)\DirectInput\$vp"), @('HKCU', "$($script:JoyPropsBase)\Joystick\OEM\$vp"), @('HKLM', "$($script:JoyPropsBase)\Joystick\OEM\$vp"))) {
                    try { (Get-RegHive $loc[0]).DeleteSubKeyTree($loc[1], $false) } catch { Write-Log "Repair: couldn't remove $($loc[0])\$($loc[1]): $($_.Exception.Message)" }
                }
                foreach ($root in @(Get-JoyTableRoots)) {
                    $t = Read-JoyTable $root
                    foreach ($slot in @($t.Keys)) { if ($t[$slot].OEMName -eq $vp) { Clear-JoySlot $root $slot } }
                }
            }
            Write-Log "Repair: removed $($state.Removed) leftover entr$(if ($state.Removed -eq 1) { 'y' } else { 'ies' }) and reset saved data for $($vps -join ', ')."
            & pnputil.exe /scan-devices 2>&1 | Out-Null
            Start-Sleep -Milliseconds 800
            # 3. Bring them back one at a time
            $n = 0
            foreach ($d in $targets) {
                $n++
                $script:UI.StatusText.Text = "Reconnecting ($n of $($targets.Count)): $($d.ActualProductName)"
                Enable-PnpDevice -InstanceId ([string]$d.InstanceId) -Confirm:$false -ErrorAction SilentlyContinue
                $until = [DateTime]::UtcNow.AddMilliseconds(2500)
                while ([DateTime]::UtcNow -lt $until) { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 25 }
                # A second interface of the same device (e.g. a dash's LED interface) must not take the joystick's place
                try { if (Test-WrongDiInterface ([string]$d.InstanceId)) { [void](Invoke-JoystickReRegister ([string]$d.InstanceId) ([string]$d.ActualProductName)) } } catch { }
            }
            [void](Invoke-DiHelper 'notify')
        } finally { Clear-Busy 'Repair finished.' }
    }

    $di = Get-DirectInputVidPids -Fresh
    $lines = @()
    foreach ($d in $targets) {
        $ok = ($null -ne $di -and @($di | Where-Object { $_ -eq ([string]$d.VidPid).ToUpperInvariant() }).Count -gt 0)
        $lines += "$($d.ActualProductName): $(if ($ok) { 'games see it now' } else { 'not seen yet (a restart usually finishes the job)' })"
    }
    Write-Log "Repair finished: $($lines -join ' | ')"

    $ask = "Repair finished.`n`n$($lines -join "`n")`n`nSome of Windows' controller data is only reloaded at startup. Restart Windows now?`n`nSave your work in other programs before choosing Yes."
    $ans = [System.Windows.Forms.MessageBox]::Show($ask, "$($script:AppName) - Restart Windows?", [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Question, [System.Windows.Forms.MessageBoxDefaultButton]::Button1)
    if ($ans -eq [System.Windows.Forms.DialogResult]::Yes) {
        Write-Log 'Repair: restarting Windows at the user''s request.'
        try { Save-Config } catch { }
        & shutdown.exe /r /t 5 /c "$($script:AppName): restarting to finish the controller repair." 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) { try { Restart-Computer -Force -ErrorAction Stop } catch { [void][System.Windows.Forms.MessageBox]::Show("Couldn't restart automatically: $($_.Exception.Message)`nPlease restart Windows yourself.", $script:AppName) } }
        return
    }
    # Not restarting: put the profile's apps back
    if ($apps.Count) { [void](Restore-ControllerGrabbers $apps) }
    Write-Log 'Repair: restart postponed by the user.'
}

# Lists USB / HID devices Windows remembers but that aren't connected, and removes the ones you tick
# ---------- Unplug & clean up: remove every remembered entry of one controller, then plug it back in ----------
function Get-DeviceNodesFor([string]$VidPid, [bool]$AnyPid, [bool]$PresentOnly) {
    $vid = ($VidPid -split '&')[0]
    $pat = if ($AnyPid) { [regex]::Escape($vid) + '&PID_[0-9A-F]{4}' } else { [regex]::Escape($VidPid) }
    $all = @(Get-PnpDevice -ErrorAction SilentlyContinue | Where-Object { $_.InstanceId -match "^(USB|HID)\\$pat" })
    if ($PresentOnly) { return @($all | Where-Object { $_.Present }) }
    return $all
}

function Show-UnplugCleanup($Row) {
    $vp = if ($Row -and $Row.VidPid) { [string]$Row.VidPid } else { '' }
    if (-not $vp) { [void][System.Windows.Forms.MessageBox]::Show('Select a controller in the list first.', $script:AppName); return }
    $name = if ($Row.Name) { [string]$Row.Name } else { $vp }
    $C = @{ VidPid = $vp; Name = $name; Step = 'unplug'; Removed = 0; Failed = @(); Ghosts = @() }
    $script:Cln = $C

    $f = New-Object System.Windows.Forms.Form
    $f.Text = "Unplug & clean up - $name"; $f.Size = UiSz 820 600; $f.StartPosition = 'CenterParent'; $f.Font = $script:UI.Font
    $f.MinimizeBox = $false; $f.ShowInTaskbar = $false
    $C.Form = $f
    $C.Info = New-UiLabel '' 12 10 780 70 'Top,Left,Right'
    $C.State = New-UiLabel '' 12 84 780 24 'Top,Left,Right'
    $C.State.Font = New-Object System.Drawing.Font($script:UI.Font, [System.Drawing.FontStyle]::Bold)
    $C.AnyPid = New-Object System.Windows.Forms.CheckBox
    $C.AnyPid.Text = "Also remove old entries for other models from this maker ($(($vp -split '&')[0]), e.g. an older PID after a firmware or config change). Connected devices are never removed."
    $C.AnyPid.Location = UiPt 12 112; $C.AnyPid.Size = UiSz 780 36; $C.AnyPid.Anchor = 'Top,Left,Right'; $C.AnyPid.Checked = $true
    $C.ResetDi = New-Object System.Windows.Forms.CheckBox
    $C.ResetDi.Text = 'Also clear its joystick IDs and DirectInput cache (backed up first)'
    $C.ResetDi.Location = UiPt 12 148; $C.ResetDi.Size = UiSz 780 24; $C.ResetDi.Anchor = 'Top,Left,Right'; $C.ResetDi.Checked = $true
    $C.List = New-Object System.Windows.Forms.CheckedListBox
    $C.List.Location = UiPt 12 178; $C.List.Size = UiSz 780 320; $C.List.Anchor = 'Top,Bottom,Left,Right'; $C.List.CheckOnClick = $true; $C.List.HorizontalScrollbar = $true
    $C.Go = New-UiButton 'Clean up' 576 512 110 32 'Bottom,Right' $true
    $C.Close = New-UiButton 'Close' 692 512 100 32 'Bottom,Right'
    $C.Close.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $f.CancelButton = $C.Close
    $f.Controls.AddRange(@($C.Info, $C.State, $C.AnyPid, $C.ResetDi, $C.List, $C.Go, $C.Close))

    $C.Info.Text = "1. Close any game, then UNPLUG $name from USB now.`n2. When it shows as unplugged, check the list and click Clean up. This removes every greyed-out entry Windows remembers for it (HID-compliant game controller, USB Input Device, $name, ...).`n3. Plug it back into the SAME USB port. Windows sets it up from scratch."
    $C.Go.Enabled = $false

    $C.Refresh = {
        $c = $script:Cln
        if ($c.Step -eq 'unplug') {
            $present = @(Get-DeviceNodesFor $c.VidPid $false $true)
            $ghosts = @(Get-DeviceNodesFor $c.VidPid $c.AnyPid.Checked $false | Where-Object { -not $_.Present } | Sort-Object InstanceId)
            $keep = @{}
            for ($i = 0; $i -lt $c.List.Items.Count; $i++) { if (-not $c.List.GetItemChecked($i)) { $keep[[string]$c.Ghosts[$i].InstanceId] = $true } }
            $sig = ($ghosts | ForEach-Object { $_.InstanceId }) -join '|'
            if ($sig -ne $c.Sig) {
                $c.Sig = $sig
                $c.Ghosts = $ghosts
                $c.List.BeginUpdate(); $c.List.Items.Clear()
                foreach ($g in $ghosts) {
                    $i = $c.List.Items.Add("$($g.FriendlyName)   [$($g.Class)]   $($g.InstanceId)")
                    $c.List.SetItemChecked($i, -not $keep.ContainsKey([string]$g.InstanceId))
                }
                $c.List.EndUpdate()
            }
            if ($present.Count -gt 0) {
                $c.State.Text = "Still connected ($($present.Count) entr$(if ($present.Count -eq 1) { 'y' } else { 'ies' })). Unplug $($c.Name) to continue..."
                $c.State.ForeColor = $script:Theme.Warn
                $c.Go.Enabled = $false
            } else {
                $c.State.Text = "Unplugged. $($ghosts.Count) remembered entr$(if ($ghosts.Count -eq 1) { 'y' } else { 'ies' }) found. Click Clean up."
                $c.State.ForeColor = $script:Theme.Ok
                $c.Go.Enabled = $ghosts.Count -gt 0 -or $c.ResetDi.Checked
            }
        } elseif ($c.Step -eq 'plugin') {
            $present = @(Get-DeviceNodesFor $c.VidPid $false $true)
            $hid = @($present | Where-Object { $_.InstanceId -like 'HID\*' -and $_.Status -eq 'OK' })
            if ($hid.Count -gt 0) {
                $c.Step = 'done'
                $c.Timer.Stop()
                $c.State.Text = "$($c.Name) is back and set up again."
                $c.State.ForeColor = $script:Theme.Ok
                $c.Close.Text = 'Done'
                & $c.Finish $hid
            } else {
                $c.State.Text = "Waiting for $($c.Name) to be plugged back in..."
                $c.State.ForeColor = $script:Theme.Accent
            }
        }
    }

    $C.Finish = {
        param($hid)
        $c = $script:Cln
        $ids = @($hid | ForEach-Object { [string]$_.InstanceId })
        Write-Log "Unplug & clean up: $($c.Name) is back ($($ids -join ', ')). Re-applying the active profile..."
        $lost = @()
        foreach ($p in @($script:Profiles | Where-Object { @($_.DeviceIds | Where-Object { $_ -match [regex]::Escape($c.VidPid) }).Count -gt 0 })) {
            $old = @($p.DeviceIds | Where-Object { $_ -match [regex]::Escape($c.VidPid) })
            if (@($old | Where-Object { $ids -contains $_ }).Count -eq 0) { $lost += $p.Name }
        }
        $msg = "Removed $($c.Removed) remembered entries."
        if ($c.Failed.Count) { $msg += " $($c.Failed.Count) couldn't be removed." }
        if ($lost.Count) {
            $msg += "`n`nWindows gave it a new device ID, so these profiles no longer include it: $($lost -join ', '). Open the profile's Controllers page, tick $($c.Name) again and save. (Plugging into the original USB port usually keeps the old ID.)"
        } else {
            $msg += "`n`nYour profiles still recognise it."
        }
        $msg += "`n`nOpen Game Controllers to check that it's listed."
        Write-Log "Unplug & clean up for $($c.Name) finished: $($c.Removed) removed, $($c.Failed.Count) failed, new IDs $($ids -join ', ')."
        $c.Info.Text = $msg
        Restore-ProfileDeviceState
        Write-Log 'Unplug & clean up: profile re-applied, rescanning devices.' 'Debug'
        Request-DeviceScan $false
    }

    $C.Timer = New-Object System.Windows.Forms.Timer
    $C.Timer.Interval = 2000
    $C.Timer.Add_Tick({ try { & $script:Cln.Refresh } catch { Write-Log "Clean up refresh: $($_.Exception.Message)" 'Debug' } })
    $C.AnyPid.Add_CheckedChanged({ $script:Cln.Sig = $null; & $script:Cln.Refresh })

    $C.Go.Add_Click({
        $c = $script:Cln
        $picked = @()
        foreach ($i in $c.List.CheckedIndices) { $picked += $c.Ghosts[$i] }
        $c.Go.Enabled = $false
        $c.Timer.Stop()
        Set-Busy "Removing $($picked.Count) remembered entr$(if ($picked.Count -eq 1) { 'y' } else { 'ies' })..."
        $was = $script:InPoll
        $script:InPoll = $true
        try {
            if ($c.ResetDi.Checked) {
                $vps = @($c.VidPid) + @($picked | ForEach-Object { if ($_.InstanceId -match 'VID_[0-9A-F]{4}&PID_[0-9A-F]{4}') { $Matches[0].ToUpperInvariant() } }) | Where-Object { $_ } | Select-Object -Unique
                [void](Backup-JoyRegistry 'cleanup' @($vps))
                foreach ($root in @(Get-JoyTableRoots)) {
                    $t = Read-JoyTable $root
                    foreach ($slot in @($t.Keys)) { if ($vps -contains $t[$slot].OEMName) { Clear-JoySlot $root $slot } }
                }
                foreach ($v in $vps) {
                    foreach ($loc in @(@('HKCU', "$($script:JoyPropsBase)\DirectInput\$v"), @('HKCU', "$($script:JoyPropsBase)\Joystick\OEM\$v"), @('HKLM', "$($script:JoyPropsBase)\Joystick\OEM\$v"))) {
                        try { (Get-RegHive $loc[0]).DeleteSubKeyTree($loc[1], $false) } catch { }
                    }
                }
                Write-Log "Unplug & clean up: cleared joystick IDs and DirectInput cache for $($vps -join ', ')."
            }
            # Children first (HID before USB interface before USB parent) so nothing is re-created mid-way
            $ordered = @($picked | Sort-Object @{ Expression = { if ($_.InstanceId -like 'HID\*') { 0 } elseif ($_.InstanceId -match '&MI_') { 1 } else { 2 } } })
            $n = 0
            foreach ($g in $ordered) {
                $n++
                $script:UI.StatusText.Text = "Removing $n of $($ordered.Count): $($g.FriendlyName)"
                $out = (& pnputil.exe /remove-device "$($g.InstanceId)" 2>&1) -join ' '
                if ($LASTEXITCODE -eq 0) { $c.Removed++; Write-Log "Removed remembered device $($g.FriendlyName) ($($g.InstanceId))." 'Debug' }
                else { $c.Failed += "$($g.FriendlyName): $out" }
                [System.Windows.Forms.Application]::DoEvents()
            }
            [void](Invoke-DiHelper 'notify')
        } finally {
            $script:InPoll = $was
            Clear-Busy "Removed $($c.Removed) remembered entr$(if ($c.Removed -eq 1) { 'y' } else { 'ies' })."
        }
        $c.List.Items.Clear()
        $c.AnyPid.Enabled = $false; $c.ResetDi.Enabled = $false
        $txt = "Cleaned up: removed $($c.Removed) entr$(if ($c.Removed -eq 1) { 'y' } else { 'ies' })."
        if ($c.Failed.Count) { $txt += " Couldn't remove $($c.Failed.Count): $(($c.Failed | Select-Object -First 3) -join '; ')" }
        $c.Info.Text = "$txt`n`nNow plug $($c.Name) back into the same USB port. Windows will install it fresh; this window notices when it's ready."
        $c.Step = 'plugin'
        $c.Timer.Start()
        & $c.Refresh
    })

    $f.Add_FormClosed({ try { $script:Cln.Timer.Stop(); $script:Cln.Timer.Dispose() } catch { } })
    & $C.Refresh
    $C.Timer.Start()
    [void]$f.ShowDialog($script:UI.Form)
    $f.Dispose()
    $script:Cln = $null
}

function Remove-GhostDevices {
    Set-Busy 'Looking for ghost devices...'
    $ghosts = @()
    try {
        $ghosts = @(Get-PnpDevice -ErrorAction SilentlyContinue | Where-Object {
            -not $_.Present -and $_.InstanceId -match '^(HID|USB)\\VID_[0-9A-F]{4}&PID_[0-9A-F]{4}'
        } | Sort-Object FriendlyName)
    } finally { Clear-Busy }
    if ($ghosts.Count -eq 0) {
        [void][System.Windows.Forms.MessageBox]::Show('No ghost USB or HID devices found.', "$($script:AppName) - Ghost devices")
        return
    }
    $f = New-Object System.Windows.Forms.Form
    $f.Text = 'Remove ghost devices'; $f.Size = UiSz 760 520; $f.StartPosition = 'CenterParent'; $f.Font = $script:UI.Font
    $f.MinimizeBox = $false; $f.ShowInTaskbar = $false
    $lbl = New-UiLabel "These USB and HID devices are remembered by Windows but not connected. Removing them is safe: anything you plug in again is set up fresh. Untick any you want to keep." 12 10 720 36
    $clb = New-Object System.Windows.Forms.CheckedListBox
    $clb.Location = UiPt 12 50; $clb.Size = UiSz 720 380; $clb.Anchor = 'Top,Bottom,Left,Right'; $clb.CheckOnClick = $true; $clb.HorizontalScrollbar = $true
    foreach ($g in $ghosts) { $i = $clb.Items.Add("$($g.FriendlyName)   [$($g.Class)]   $($g.InstanceId)"); $clb.SetItemChecked($i, $true) }
    $ok = New-UiButton 'Remove ticked' 520 440 120 30 'Bottom,Right' $true
    $ok.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $cancel = New-UiButton 'Cancel' 646 440 86 30 'Bottom,Right'
    $cancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $f.AcceptButton = $ok; $f.CancelButton = $cancel
    $f.Controls.AddRange(@($lbl, $clb, $ok, $cancel))
    $picked = @()
    if ($f.ShowDialog($script:UI.Form) -eq [System.Windows.Forms.DialogResult]::OK) {
        foreach ($ci in $clb.CheckedIndices) { $picked += $ghosts[$ci] }
    }
    $f.Dispose()
    if ($picked.Count -eq 0) { return }
    $removed = 0; $failed = @()
    Set-Busy "Removing $($picked.Count) ghost device(s)..."
    try {
        foreach ($g in $picked) {
            $out = (& pnputil.exe /remove-device "$($g.InstanceId)" 2>&1) -join ' '
            if ($LASTEXITCODE -eq 0) { $removed++ } else { $failed += "$($g.FriendlyName): $out" }
            [System.Windows.Forms.Application]::DoEvents()
        }
        & pnputil.exe /scan-devices 2>&1 | Out-Null
    } finally { Clear-Busy "Removed $removed ghost device(s)." }
    Write-Log "Removed $removed ghost device(s); $($failed.Count) failed."
    $msg = "Removed $removed of $($picked.Count) ghost device(s)."
    if ($failed.Count -gt 0) { $msg += "`n`nCouldn't remove:`n- $(($failed | Select-Object -First 8) -join "`n- ")" }
    [void][System.Windows.Forms.MessageBox]::Show($msg, "$($script:AppName) - Ghost devices")
}

function Restore-JoyBackup {
    if (-not (Test-Path -LiteralPath $script:JoyBackupDir)) {
        [void][System.Windows.Forms.MessageBox]::Show('No backups have been made yet.', $script:AppName)
        return
    }
    $dlg = New-Object System.Windows.Forms.OpenFileDialog
    $dlg.InitialDirectory = $script:JoyBackupDir
    $dlg.Filter = 'Registry backups (*.reg)|*.reg'
    $dlg.Multiselect = $true
    $dlg.Title = 'Pick the backup file(s) to restore (files from the same time belong together)'
    $files = @()
    if ($dlg.ShowDialog($script:UI.Form) -eq [System.Windows.Forms.DialogResult]::OK) { $files = @($dlg.FileNames) }
    $dlg.Dispose()
    if ($files.Count -eq 0) { return }
    if (-not (Confirm-Action 'Restore backup' "Restore $($files.Count) backup file(s)?`n`n$(($files | ForEach-Object { Split-Path $_ -Leaf }) -join "`n")`n`nRestoring an ID table backup first clears the current table so no extra IDs are left over. Enabled controllers reconnect afterwards.")) { return }
    Invoke-WithPollerHeld {
        if ($files | Where-Object { $_ -match '_JoystickIDs\.reg$' }) {
            foreach ($root in @(Get-JoyTableRoots)) { for ($s = 1; $s -le 16; $s++) { Clear-JoySlot $root $s } }
        }
        foreach ($file in $files) {
            & reg.exe import $file 2>&1 | Out-Null
            Write-Log "Joystick IDs: restored backup $(Split-Path $file -Leaf)."
        }
        Invoke-ControllerReconnect @(Get-PresentGameControllers -EnabledOnly) 1500 'Reconnecting controllers'
    }
}

# ---------- Background tasks (slow scans run in a separate runspace so the window stays responsive) ----------
$script:BgTasks = [System.Collections.ArrayList]::new()
$script:BgTimer = New-Object System.Windows.Forms.Timer
$script:BgTimer.Interval = 120
$script:BgTimer.Add_Tick({
    foreach ($t in @($script:BgTasks)) {
        if (-not $t.Handle.IsCompleted) { continue }
        [void]$script:BgTasks.Remove($t)
        $result = $null; $err = $null
        try {
            $result = @($t.PS.EndInvoke($t.Handle))
            if ($t.PS.Streams.Error.Count -gt 0) { $err = [string]$t.PS.Streams.Error[0] }
        } catch { $err = $_.Exception.Message }
        try { $t.PS.Runspace.Dispose(); $t.PS.Dispose() } catch { }
        Clear-Busy $(if ($err) { "$($t.Name) finished with an error." } else { "$($t.Name) finished." })
        if ($err) { Write-Log "$($t.Name): $err" 'Debug' }
        try { & $t.OnDone $result $err } catch { Write-Log "$($t.Name) result handling failed: $($_.Exception.Message)" }
    }
    if ($script:BgTasks.Count -eq 0) { $script:BgTimer.Stop() }
})

function Start-BgTask([string]$Name, [string]$Script, [hashtable]$Parameters, [scriptblock]$OnDone) {
    $rs = [runspacefactory]::CreateRunspace()
    $rs.Open()
    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    [void]$ps.AddScript($Script)
    if ($Parameters) { foreach ($k in $Parameters.Keys) { [void]$ps.AddParameter($k, $Parameters[$k]) } }
    $handle = $ps.BeginInvoke()
    [void]$script:BgTasks.Add(@{ Name = $Name; PS = $ps; Handle = $handle; OnDone = $OnDone })
    Set-Busy "$Name..."
    if (-not $script:BgTimer.Enabled) { $script:BgTimer.Start() }
}

# Device scan in the background: the scan functions are passed in as text and defined inside the runspace
$script:DeviceScanScript = @'
param([string]$Defs, [bool]$All)
. ([scriptblock]::Create($Defs))
Get-AvailableGameControllers -All:$All
'@

function Start-DeviceScan([bool]$All, [scriptblock]$OnDone) {
    $defs = "function Get-DeviceDisplayStatus {`n$(${function:Get-DeviceDisplayStatus})`n}`nfunction Get-AvailableGameControllers {`n$(${function:Get-AvailableGameControllers})`n}"
    Start-BgTask -Name 'Scanning USB controllers' -Script $script:DeviceScanScript -Parameters @{ Defs = $defs; All = $All } -OnDone $OnDone
}

# ---------- Push-to-Talk engine glue ----------
# Which push-to-talk settings apply right now: the active profile's custom settings, OFF, or the global settings.
function Get-EffectivePtt {
    if ($script:PttSuspended) { return $null }
    $prof = $script:Profiles | Where-Object { $_.Name -eq $script:ActiveProfileName } | Select-Object -First 1
    if ($prof -and $prof.Ptt) {
        if ($prof.Ptt.Mode -eq 'Off')    { return $null }
        if ($prof.Ptt.Mode -eq 'Custom') { return [pscustomobject]@{ Settings = $prof.Ptt; Source = "profile '$($prof.Name)'" } }
    }
    if ($script:GlobalPtt.Enabled) { return [pscustomobject]@{ Settings = $script:GlobalPtt; Source = 'global' } }
    return $null
}

function Get-AllPttInputIds {
    $ids = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($inp in @($script:GlobalPtt.Inputs)) { if ($inp -and $inp.Id) { [void]$ids.Add([string]$inp.Id) } }
    foreach ($prof in $script:Profiles) {
        if ($prof.Ptt) { foreach ($inp in @($prof.Ptt.Inputs)) { if ($inp -and $inp.Id) { [void]$ids.Add([string]$inp.Id) } } }
    }
    return @($ids)
}

# Mic hotkey inputs are saved by Windows ID; when Windows gives a microphone a new ID (port change, reinstall,
# "2- " in its name) find it again by name, and update every saved copy (global and per-profile)
function Repair-PttInputIds {
    $eps = @()
    try { $eps = @([AudioSwitcher]::GetEndpoints($true)) } catch { return }
    if ($eps.Count -eq 0) { return }
    $changed = $false
    foreach ($inp in @($script:GlobalPtt.Inputs) + @($script:Profiles | Where-Object { $_.Ptt } | ForEach-Object { @($_.Ptt.Inputs) })) {
        if (-not $inp -or -not $inp.Id) { continue }
        if (@($eps | Where-Object { $_.Id -eq [string]$inp.Id }).Count) { continue }
        $m = Find-AudioEndpoint $eps ([string]$inp.Id) ([string]$inp.Name)
        if ($m) {
            Write-Log "Mic hotkeys: '$($inp.Name)' has a new Windows ID; now controlling '$($m.Name)'."
            $inp.Id = [string]$m.Id
            $inp.Name = [string]$m.Name
            $changed = $true
        }
    }
    if ($changed) { try { Save-Config } catch { } }
}

# Pushes the effective push-to-talk settings into the native engine (no-op if nothing changed).
function Update-PttEngine {
    try {
        Repair-PttInputIds
        $eff = Get-EffectivePtt
        $inputs  = if ($eff) { @($eff.Settings.Inputs | Where-Object { $_ -and $_.Id }) } else { @() }
        $hotkeys = if ($eff) { @($eff.Settings.Hotkeys | Where-Object { $_ -and [int]$_.Vk -gt 0 }) } else { @() }

        if ($eff -and $inputs.Count -gt 0 -and $hotkeys.Count -gt 0) {
            $ids  = [string[]]@($inputs | ForEach-Object { [string]$_.Id })
            $vks  = [int[]]@($hotkeys | ForEach-Object { [int]$_.Vk })
            $mods = [int[]]@($hotkeys | ForEach-Object { [int]$_.Mods })
            $modeIdx = [Math]::Max(0, [array]::IndexOf($script:PttHotkeyModes, [string]$eff.Settings.HotkeyMode))
            [PushToTalk]::Configure($true, $ids, $vks, $mods, [int]$eff.Settings.DelayMs, [int]$modeIdx)
            $status = "$(Get-PttHotkeyModeText $eff.Settings.HotkeyMode) ($($eff.Source))"
            $script:PttActive = $true
        } else {
            [PushToTalk]::Configure($false, [string[]]@(), [int[]]@(), [int[]]@(), 0, 0)
            $status = if ($script:PttSuspended) { 'Suspended' } else { 'Off' }
            $script:PttActive = $false
        }

        if ($status -ne $script:PttStatus) {
            if ($script:PttActive) {
                $names = ($inputs | ForEach-Object { $_.Name }) -join ', '
                $keys  = ($hotkeys | ForEach-Object { Get-PttHotkeyText $_ }) -join ', '
                Write-Log "Mic hotkeys: $status - inputs: [$names], hotkeys: [$keys], release delay: $($eff.Settings.DelayMs) ms."
            } else {
                Write-Log "Mic hotkeys: $status (managed inputs unmuted)."
            }
        }
        $script:PttStatus = $status
    } catch {
        Write-Log "Push-to-talk update error: $($_.Exception.Message)"
    }
}

function Apply-ProfileState([string]$TargetProfileName, [bool]$ForceReapply = $false) {
    if (-not $ForceReapply -and ($script:ActiveProfileName -eq $TargetProfileName)) { return }

    $prevProfile = $script:Profiles | Where-Object { $_.Name -eq $script:ActiveProfileName } | Select-Object -First 1
    $nextProfile = $script:Profiles | Where-Object { $_.Name -eq $TargetProfileName } | Select-Object -First 1

    Write-Log "Switching active profile from '$($script:ActiveProfileName)' to '$TargetProfileName'."
    if ($nextProfile) {
        Write-Log ("Profile '{0}': devices [{1}], secondary apps [{2}], audio out '{3}', audio in '{4}', mic hotkeys {5}" -f $nextProfile.Name, (@($nextProfile.DeviceIds) -join ', '), (@($nextProfile.SecondaryExes) -join ', '), $nextProfile.AudioOutputName, $nextProfile.AudioInputName, (Get-PttProfileSummary $nextProfile)) 'Debug'
    }

    # Close secondary apps from previous profile that aren't shared with the new profile
    if ($prevProfile) {
        $nextSecSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        if ($nextProfile) {
            foreach ($s in $nextProfile.SecondaryExes) { if ($s) { [void]$nextSecSet.Add($s) } }
        }
        foreach ($oldExe in $prevProfile.SecondaryExes) {
            if ($oldExe -and -not $nextSecSet.Contains($oldExe)) {
                $procName = [System.IO.Path]::GetFileNameWithoutExtension($oldExe)
                if (Test-AnyProcessRunning @($procName)) {
                    Stop-Process -Name $procName -Force -ErrorAction SilentlyContinue
                    $script:ProcSnap = $null
                    Write-Log "Closed secondary app '$procName'."
                }
            }
        }
    }

    # Put back what the previous profile's performance options changed
    Restore-PerfState

    $prevName = $script:ActiveProfileName
    $script:ActiveProfileName = if ($nextProfile) { $nextProfile.Name } else { '' }
    if ($prevName -ne $script:ActiveProfileName) {
        Update-ProfileStats $prevName $script:ActiveProfileName
        Save-Config
    }

    $targetDeviceSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    if ($nextProfile) {
        foreach ($id in $nextProfile.DeviceIds) { if ($id) { [void]$targetDeviceSet.Add($id) } }
    }

    # Disable all managed devices NOT in the target profile first, then enable target profile devices
    $allManagedIds = Get-AllManagedDeviceIds
    foreach ($id in $allManagedIds) {
        if (-not $targetDeviceSet.Contains($id)) {
            Set-DeviceStateById -InstanceId $id -Enable $false
        }
    }
    if ($nextProfile -and $nextProfile.EnforceDeviceOrder -and @($nextProfile.DeviceIds).Count -gt 1) {
        Invoke-DeviceOrder $nextProfile
    } else {
        foreach ($id in $targetDeviceSet) {
            Set-DeviceStateById -InstanceId $id -Enable $true
        }
    }

    # Switch Windows default audio devices (profile devices, or the main default when no profile is active)
    Set-AudioForProfile $nextProfile

    # Switch push-to-talk to this profile's settings (custom / off / global)
    Update-PttEngine

    # Performance options (power plan, USB suspend, mouse, DNS, closing apps)
    if ($nextProfile) { Apply-PerfForProfile $nextProfile }

    # Controllers hidden by a second interface of the same device (e.g. a dash's LED interface): re-register the joystick
    if ($nextProfile) { Repair-ProfileJoystickInterfaces $nextProfile }

    # Launch secondary apps for the newly activated profile
    if ($nextProfile) {
        Start-SecondaryAppsForProfile $nextProfile
    }

    if ($script:AppSettings.ShowNotifications -and ($prevName -ne $script:ActiveProfileName) -and $script:StartupDone) {
        try {
            $msg = if ($nextProfile) { "Profile '$($nextProfile.Name)' is now active." } else { "No profile active (idle)." }
            $script:Tray.ShowBalloonTip(3000, $script:AppName, $msg, [System.Windows.Forms.ToolTipIcon]::Info)
        } catch { }
    }

    Update-Tooltip
    Rebuild-ContextMenu
}

# ---------- Settings window (same layout as cs2tility) ----------
$script:SettingsDialog = $null
function Show-SettingsDialog {
    if ($script:SettingsDialog -and -not $script:SettingsDialog.IsDisposed) {
        $script:SettingsDialog.Activate()
        return
    }
    Write-Log 'Settings opened.' 'Debug'

    $dlg = New-Object System.Windows.Forms.Form
    $script:SettingsDialog = $dlg
    $dlg.Text = "$($script:AppName) - Settings"
    $dlg.FormBorderStyle = 'FixedDialog'
    $dlg.MinimizeBox = $false
    $dlg.MaximizeBox = $false
    $dlg.StartPosition = 'CenterScreen'
    $dlg.TopMost = $true
    try { $dlg.Icon = $script:Tray.Icon } catch { }
    $dlg.ClientSize = New-Object System.Drawing.Size(390, 428)

    $chkStartup = New-Object System.Windows.Forms.CheckBox
    $chkStartup.Text = 'Launch at Startup'
    $chkStartup.AutoSize = $true
    $chkStartup.Location = New-Object System.Drawing.Point(16, 16)
    $chkStartup.Checked = (Test-Startup)

    $chkAuto = New-Object System.Windows.Forms.CheckBox
    $chkAuto.Text = 'Check for updates at startup'
    $chkAuto.AutoSize = $true
    $chkAuto.Location = New-Object System.Drawing.Point(16, 46)
    $chkAuto.Checked = [bool]$script:AppSettings.AutoCheckUpdates

    $chkAutoInst = New-Object System.Windows.Forms.CheckBox
    $chkAutoInst.Text = 'Install updates automatically'
    $chkAutoInst.AutoSize = $true
    $chkAutoInst.Location = New-Object System.Drawing.Point(40, 70)
    $chkAutoInst.Checked = [bool]$script:AppSettings.AutoUpdate -and [bool]$script:AppSettings.AutoCheckUpdates
    $chkAutoInst.Enabled = $chkAuto.Checked

    $btnUpdate = New-Object System.Windows.Forms.Button
    $btnUpdate.Text = 'Check for Updates...'
    $btnUpdate.Size = New-Object System.Drawing.Size(160, 28)
    $btnUpdate.Location = New-Object System.Drawing.Point(16, 104)

    $lblVer = New-Object System.Windows.Forms.Label
    $lblVer.Text = "Installed version: $($script:AppVersion)"
    $lblVer.ForeColor = [System.Drawing.SystemColors]::GrayText
    $lblVer.AutoSize = $false
    $lblVer.TextAlign = 'MiddleLeft'
    $lblVer.Size = New-Object System.Drawing.Size(190, 28)
    $lblVer.Location = New-Object System.Drawing.Point(188, 104)

    $chkNotify = New-Object System.Windows.Forms.CheckBox
    $chkNotify.Text = 'Show a notification when the active profile changes'
    $chkNotify.AutoSize = $true
    $chkNotify.Location = New-Object System.Drawing.Point(16, 144)
    $chkNotify.Checked = [bool]$script:AppSettings.ShowNotifications

    $chkIface = New-Object System.Windows.Forms.CheckBox
    $chkIface.Text = 'Fix joysticks hidden by a second interface on activation'
    $chkIface.AutoSize = $true
    $chkIface.Location = New-Object System.Drawing.Point(16, 170)
    $chkIface.Checked = [bool]$script:AppSettings.AutoFixInterfaces

    $chkCache = New-Object System.Windows.Forms.CheckBox
    $chkCache.Text = 'Cache compiled helpers for faster startup (hash-checked)'
    $chkCache.AutoSize = $true
    $chkCache.Location = New-Object System.Drawing.Point(16, 196)
    $chkCache.Checked = [bool]$script:AppSettings.CacheCompiledHelpers

    $chkSafety = New-Object System.Windows.Forms.CheckBox
    $chkSafety.Text = 'Extra profile check every 15 s while process events are active'
    $chkSafety.AutoSize = $true
    $chkSafety.Location = New-Object System.Drawing.Point(16, 222)
    $chkSafety.Checked = [bool]$script:AppSettings.SafetyCheck15s

    $lblLog = New-Object System.Windows.Forms.Label
    $lblLog.Text = 'Logging:'
    $lblLog.AutoSize = $false
    $lblLog.TextAlign = 'MiddleLeft'
    $lblLog.Size = New-Object System.Drawing.Size(60, 24)
    $lblLog.Location = New-Object System.Drawing.Point(16, 260)

    $cmbLog = New-Object System.Windows.Forms.ComboBox
    $cmbLog.DropDownStyle = 'DropDownList'
    [void]$cmbLog.Items.AddRange(@('Disabled', 'Info', 'Debug'))
    $cmbLog.Size = New-Object System.Drawing.Size(120, 24)
    $cmbLog.Location = New-Object System.Drawing.Point(80, 260)
    $idx = $cmbLog.Items.IndexOf([string]$script:AppSettings.LogLevel)
    $cmbLog.SelectedIndex = $(if ($idx -ge 0) { $idx } else { 1 })

    $lblLogHelp = New-Object System.Windows.Forms.Label
    $lblLogHelp.Text = "Disabled: no log is written.`nInfo: what the app does (profiles, devices, audio, mic hotkeys, updates).`nDebug: Info plus detailed diagnostics.`nLog file: $($script:LogPath)"
    $lblLogHelp.ForeColor = [System.Drawing.SystemColors]::GrayText
    $lblLogHelp.AutoSize = $false
    $lblLogHelp.Size = New-Object System.Drawing.Size(358, 76)
    $lblLogHelp.Location = New-Object System.Drawing.Point(16, 292)

    $btnFolder = New-Object System.Windows.Forms.Button
    $btnFolder.Text = 'Open config and logs folder'
    $btnFolder.Size = New-Object System.Drawing.Size(200, 28)
    $btnFolder.Location = New-Object System.Drawing.Point(16, 384)

    $btnClose = New-Object System.Windows.Forms.Button
    $btnClose.Text = 'Close'
    $btnClose.Size = New-Object System.Drawing.Size(90, 28)
    $btnClose.Location = New-Object System.Drawing.Point(284, 384)
    $btnClose.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $dlg.CancelButton = $btnClose

    $dlg.Controls.AddRange(@($chkStartup, $chkAuto, $chkAutoInst, $btnUpdate, $lblVer, $chkNotify, $chkIface, $chkCache, $chkSafety, $lblLog, $cmbLog, $lblLogHelp, $btnFolder, $btnClose))
    $tip = New-Object System.Windows.Forms.ToolTip
    $tip.AutoPopDelay = 20000; $tip.InitialDelay = 500; $tip.ShowAlways = $true
    $tip.SetToolTip($chkStartup, 'Starts the app (with admin rights) when you sign in to Windows, via a scheduled task.')
    $tip.SetToolTip($chkAuto, 'Looks for a newer version on GitHub each time the app starts.')
    $tip.SetToolTip($chkAutoInst, 'Installs a newer version automatically when one is found, then restarts the app.')
    $tip.SetToolTip($btnUpdate, 'Checks GitHub for a newer version now.')
    $tip.SetToolTip($chkNotify, 'Shows a tray notification whenever the active profile changes.')
    $tip.SetToolTip($chkIface, 'When a profile activates, re-registers controllers whose second interface (e.g. a dash''s lights) hides them from games.')
    $tip.SetToolTip($chkCache, 'Keeps the compiled C# helpers in the app folder (checked against SHA-256 hashes) so the app starts faster. Untick to compile in memory every start.')
    $tip.SetToolTip($chkSafety, 'With process events active, also re-checks profiles every 15 s in case Windows missed a program starting or stopping.')
    $tip.SetToolTip($cmbLog, 'Disabled: nothing is logged. Info: normal activity. Debug: everything, for troubleshooting.')
    $tip.SetToolTip($btnFolder, 'Opens the folder with the settings, log, backups and cache.')
    $tip.SetToolTip($btnClose, 'Closes this window. Changes are saved as you make them.')

    $chkStartup.Add_Click({
        try { Set-Startup $chkStartup.Checked }
        catch {
            $chkStartup.Checked = (Test-Startup)
            Write-Log "Startup toggle failed: $($_.Exception.Message)"
            [void][System.Windows.Forms.MessageBox]::Show("Failed to update the startup setting:`n$($_.Exception.Message)", $script:AppName)
        }
    })
    $chkAuto.Add_Click({
        $script:AppSettings.AutoCheckUpdates = $chkAuto.Checked
        # Automatic installation only makes sense while the startup check is on
        $chkAutoInst.Enabled = $chkAuto.Checked
        if (-not $chkAuto.Checked) { $chkAutoInst.Checked = $false; $script:AppSettings.AutoUpdate = $false }
        Save-Config
        Write-Log "Setting changed: check for updates at startup = $($chkAuto.Checked)"
    })
    $chkAutoInst.Add_Click({
        $script:AppSettings.AutoUpdate = $chkAutoInst.Checked
        Save-Config
        Write-Log "Setting changed: install updates automatically = $($chkAutoInst.Checked)"
    })
    $chkSafety.Add_Click({
        $script:AppSettings.SafetyCheck15s = $chkSafety.Checked
        Save-Config
        Write-Log "Setting changed: extra 15 s profile check = $($chkSafety.Checked)"
        if ($script:UI -and $script:UI.Ready) { Update-ManagerHeader }
    })
    $chkCache.Add_Click({
        $script:AppSettings.CacheCompiledHelpers = $chkCache.Checked
        Save-Config
        if (-not $chkCache.Checked) {
            try { Get-ChildItem -LiteralPath $script:TypeCacheDir -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue } catch { }
        }
        Write-Log "Setting changed: cache compiled helpers = $($chkCache.Checked) (takes effect at next start)"
    })
    $chkIface.Add_Click({
        $script:AppSettings.AutoFixInterfaces = $chkIface.Checked
        Save-Config
        Write-Log "Setting changed: fix joysticks hidden by a second interface = $($chkIface.Checked)"
    })
    $chkNotify.Add_Click({
        $script:AppSettings.ShowNotifications = $chkNotify.Checked
        Save-Config
        Write-Log "Setting changed: profile change notifications = $($chkNotify.Checked)"
    })
    $btnUpdate.Add_Click({ Check-ForUpdate $false })
    $btnFolder.Add_Click({
        try {
            if (-not (Test-Path -LiteralPath $script:AppDir)) { New-Item -ItemType Directory -Path $script:AppDir -Force | Out-Null }
            Save-Config   # make sure profiles_config.json exists before the folder opens
            Write-Log "Opening $($script:AppDir) in Explorer." 'Debug'
            if (Test-Path -LiteralPath $script:ConfigPath) {
                Start-Process -FilePath 'explorer.exe' -ArgumentList ('/select,"{0}"' -f $script:ConfigPath)
            } else {
                Start-Process -FilePath 'explorer.exe' -ArgumentList ('"{0}"' -f $script:AppDir)
            }
        } catch {
            Write-Log "Could not open the folder: $($_.Exception.Message)"
            [void][System.Windows.Forms.MessageBox]::Show("Could not open the folder:`n$($_.Exception.Message)", $script:AppName)
        }
    })
    $cmbLog.Add_SelectedIndexChanged({
        $new = [string]$cmbLog.SelectedItem
        if (-not $new -or $new -eq [string]$script:AppSettings.LogLevel) { return }
        Write-Log "Log level changing from $($script:AppSettings.LogLevel) to $new."
        $script:AppSettings.LogLevel = $new
        Set-LogLevel $new
        Save-Config
        Write-Log "Log level is now $new."
        if ($script:UI -and $script:UI.LogLevel) { $script:UI.LogLevel.SelectedItem = $new }
    })

    [void]$dlg.ShowDialog()
    $dlg.Dispose()
    $script:SettingsDialog = $null
}

# ---------- System Tray Icon & Menu ----------
function Convert-BitmapToIcon([System.Drawing.Bitmap]$SourceBmp) {
    $bmp = New-Object System.Drawing.Bitmap(32, 32)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.InterpolationMode = 'HighQualityBicubic'
    $g.SmoothingMode = 'HighQuality'
    $g.DrawImage($SourceBmp, 0, 0, 32, 32)
    $g.Dispose()
    return [System.Drawing.Icon]::FromHandle($bmp.GetHicon())
}

$script:Tray = New-Object System.Windows.Forms.NotifyIcon
$script:Tray.Icon = [System.Drawing.SystemIcons]::Information

$hasLocalIcon = (Test-Path -LiteralPath $script:BaseIconPng) -or (Test-Path -LiteralPath $script:BaseIconIco) -or (Test-Path -LiteralPath $script:AppIconPng) -or (Test-Path -LiteralPath $script:AppIconIco)
if (-not $hasLocalIcon) {
    try {
        Invoke-WebRequest -Uri $script:IconRepoUrl -OutFile $script:AppIconIco -UseBasicParsing
    } catch { }
}

$iconLoaded = $false
foreach ($pngCandidate in @($script:BaseIconPng, $script:AppIconPng)) {
    if (-not $iconLoaded -and (Test-Path -LiteralPath $pngCandidate)) {
        try {
            $src = New-Object System.Drawing.Bitmap($pngCandidate)
            $script:Tray.Icon = Convert-BitmapToIcon $src
            $src.Dispose()
            $iconLoaded = $true
        } catch { }
    }
}
foreach ($icoCandidate in @($script:BaseIconIco, $script:AppIconIco)) {
    if (-not $iconLoaded -and (Test-Path -LiteralPath $icoCandidate)) {
        try {
            $script:Tray.Icon = New-Object System.Drawing.Icon($icoCandidate)
            $iconLoaded = $true
        } catch { }
    }
}
if (-not $iconLoaded -and $script:EmbeddedIconBase64) {
    try {
        $bytes = [Convert]::FromBase64String($script:EmbeddedIconBase64)
        $ms = New-Object System.IO.MemoryStream(, $bytes)
        $src = New-Object System.Drawing.Bitmap($ms)
        $script:Tray.Icon = Convert-BitmapToIcon $src
        $src.Dispose()
        $ms.Dispose()
    } catch { }
}

function Update-Tooltip {
    $status = if ($script:IsPaused) {
        'Paused'
    } elseif ($script:ManualOverrideName) {
        "Manual: $($script:ManualOverrideName)"
    } elseif ($script:ActiveProfileName) {
        "Active: $($script:ActiveProfileName)"
    } else {
        'Idle'
    }
    $text = "Controller Monitor - $status"
    if ($script:PttActive) {
        $micState = '?'
        try { $micState = if ([PushToTalk]::IsMicOpen) { 'LIVE' } else { 'MUTED' } } catch { }
        $text += " | Mic: $micState"
    }
    if ($text.Length -gt 63) { $text = $text.Substring(0, 63) }
    $script:Tray.Text = $text
    if ($script:UI -and $script:UI.Ready -and -not $script:UI.Form.IsDisposed -and $script:UI.Form.Visible) { Update-ManagerHeader }
}

$script:Menu = New-Object System.Windows.Forms.ContextMenuStrip
$script:Tray.ContextMenuStrip = $script:Menu

function Rebuild-ContextMenu {
    $script:Menu.Items.Clear()

    $miOpen = New-Object System.Windows.Forms.ToolStripMenuItem('Open Manager...')
    $miOpen.Font = New-Object System.Drawing.Font($miOpen.Font, [System.Drawing.FontStyle]::Bold)
    $miOpen.Add_Click({ Show-Manager })
    [void]$script:Menu.Items.Add($miOpen)
    [void]$script:Menu.Items.Add('-')

    # 1. Standalone On-Demand Manual Profile Toggles
    if ($script:Profiles.Count -eq 0) {
        $miEmpty = New-Object System.Windows.Forms.ToolStripMenuItem('(No Profiles Created Yet)')
        $miEmpty.Enabled = $false
        [void]$script:Menu.Items.Add($miEmpty)
    } else {
        foreach ($prof in $script:Profiles) {
            $pName = $prof.Name
            $miManual = New-Object System.Windows.Forms.ToolStripMenuItem("Enable '$pName' Profile (Manual)")
            $miManual.Checked = ($script:ManualOverrideName -eq $pName)
            $miManual.Tag = $pName
            $miManual.Add_Click({
                param($sender, $e)
                $clickedName = [string]$sender.Tag
                if ($script:ManualOverrideName -eq $clickedName) {
                    $script:ManualOverrideName = ''
                    Write-Log "Manual override disabled for '$clickedName'."
                    Check-Pollers
                    Rebuild-ContextMenu
                } else {
                    $script:ManualOverrideName = $clickedName
                    Write-Log "Manual override enabled for '$clickedName'."
                    Apply-ProfileState -TargetProfileName $clickedName -ForceReapply $true
                }
                Update-Tooltip
            })
            [void]$script:Menu.Items.Add($miManual)
        }
    }

    [void]$script:Menu.Items.Add('-')

    # 2. Create New Profile Action
    $miNewProfile = New-Object System.Windows.Forms.ToolStripMenuItem('+ Create New Profile...')
    $miNewProfile.Add_Click({ New-CustomProfileWizard })
    [void]$script:Menu.Items.Add($miNewProfile)

    # 3. Manage Existing Profiles Submenu
    $miManage = New-Object System.Windows.Forms.ToolStripMenuItem('Manage Profiles')
    if ($script:Profiles.Count -eq 0) {
        $miManage.Enabled = $false
    } else {
        foreach ($prof in $script:Profiles) {
            $pObj = $prof
            $audioTag = if ($pObj.AudioOutputId -or $pObj.AudioInputId) { 'Custom' } else { 'Default' }
            $pSub = New-Object System.Windows.Forms.ToolStripMenuItem("$($pObj.Name)  [Devs: $($pObj.DeviceIds.Count) | Trigs: $($pObj.TriggerExes.Count) | Apps: $($pObj.SecondaryExes.Count) | Audio: $audioTag | PTT: $(Get-PttProfileSummary $pObj)]")

            # Select / Modify Controllers via Picker
            $miPickDevs = New-Object System.Windows.Forms.ToolStripMenuItem('Select Controllers for This Profile...')
            $miPickDevs.Tag = $pObj
            $miPickDevs.Add_Click({
                param($sender, $e)
                $target = $sender.Tag
                $picked = Show-ControllerPickerDialog -ProfileName $target.Name -PreselectedIds $target.DeviceIds
                if ($null -ne $picked) {
                    $target.DeviceIds = @($picked)
                    Save-Config
                    Rebuild-ContextMenu
                    Write-Log "Updated '$($target.Name)' with $($picked.Count) controller(s)."
                    if ($script:ActiveProfileName -eq $target.Name) {
                        Apply-ProfileState -TargetProfileName $target.Name -ForceReapply $true
                    }
                }
            })

            # Set Audio Devices for this profile
            $miAudio = New-Object System.Windows.Forms.ToolStripMenuItem('Set Audio Devices for This Profile...')
            $miAudio.Tag = $pObj
            $miAudio.Add_Click({
                param($sender, $e)
                $target = $sender.Tag
                $res = Show-AudioPickerDialog -Title "Audio Devices - $($target.Name)" `
                    -PromptText "Choose the audio devices Windows should use while '$($target.Name)' is active. '(Use main default)' falls back to the main default audio setting." `
                    -NoneLabel '(Use main default)' `
                    -CurrentOutputId $target.AudioOutputId -CurrentOutputName $target.AudioOutputName `
                    -CurrentInputId $target.AudioInputId -CurrentInputName $target.AudioInputName
                if ($null -ne $res) {
                    $target.AudioOutputId   = $res.OutputId
                    $target.AudioOutputName = $res.OutputName
                    $target.AudioInputId    = $res.InputId
                    $target.AudioInputName  = $res.InputName
                    Save-Config
                    Rebuild-ContextMenu
                    Write-Log "Updated audio devices for '$($target.Name)' (Output: '$($res.OutputName)', Input: '$($res.InputName)')."
                    if ($script:ActiveProfileName -eq $target.Name) {
                        Apply-ProfileState -TargetProfileName $target.Name -ForceReapply $true
                    }
                }
            })

            # Push-to-talk for this profile
            $miPttProf = New-Object System.Windows.Forms.ToolStripMenuItem('Set Mic Hotkeys (PTT / PTM / Toggle) for This Profile...')
            $miPttProf.Tag = $pObj
            $miPttProf.Add_Click({
                param($sender, $e)
                $target = $sender.Tag
                $res = Show-PttSettingsDialog -Title "Mic Hotkeys - $($target.Name)" -Current $target.Ptt -IsProfile $true -ProfileName $target.Name
                if ($null -ne $res) {
                    if ($target.PSObject.Properties['Ptt']) { $target.Ptt = $res }
                    else { $target | Add-Member -NotePropertyName Ptt -NotePropertyValue $res }
                    Save-Config
                    Write-Log "Updated mic hotkeys for '$($target.Name)' (Mode: $($res.Mode), HotkeyMode: $($res.HotkeyMode), Inputs: $(@($res.Inputs).Count), Hotkeys: $(@($res.Hotkeys).Count), Delay: $($res.DelayMs) ms)."
                    Update-PttEngine
                    Update-Tooltip
                    Rebuild-ContextMenu
                }
            })

            # Add Trigger Exes
            $miAddTrig = New-Object System.Windows.Forms.ToolStripMenuItem('Add Trigger Executables (.exe)...')
            $miAddTrig.Tag = $pObj
            $miAddTrig.Add_Click({
                param($sender, $e)
                $target = $sender.Tag
                $files = Select-MultipleExes "Add Trigger Executables for '$($target.Name)'"
                if ($files.Count -gt 0) {
                    $merged = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
                    foreach ($existing in $target.TriggerExes) { if ($existing) { [void]$merged.Add($existing) } }
                    foreach ($f in $files) { [void]$merged.Add($f) }
                    $target.TriggerExes = @($merged)
                    Save-Config
                    Rebuild-ContextMenu
                    Write-Log "Added trigger executable(s) to '$($target.Name)'."
                }
            })

            # Remove Trigger Exes
            $miRemTrig = New-Object System.Windows.Forms.ToolStripMenuItem('Remove Trigger Executables...')
            $miRemTrig.Tag = $pObj
            $miRemTrig.Add_Click({
                param($sender, $e)
                $target = $sender.Tag
                $remaining = Show-RemoveItemsDialog -Title "Remove Trigger Executables - $($target.Name)" -PromptText "Check the trigger executables you want to remove:" -Items $target.TriggerExes
                if ($null -ne $remaining) {
                    $target.TriggerExes = @($remaining)
                    Save-Config
                    Rebuild-ContextMenu
                    Write-Log "Updated trigger executables for '$($target.Name)'."
                }
            })

            # Add Secondary Apps
            $miAddSec = New-Object System.Windows.Forms.ToolStripMenuItem('Add Secondary Apps to Launch (.exe)...')
            $miAddSec.Tag = $pObj
            $miAddSec.Add_Click({
                param($sender, $e)
                $target = $sender.Tag
                $files = Select-MultipleExes "Add Secondary Applications to Launch for '$($target.Name)'"
                if ($files.Count -gt 0) {
                    $merged = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
                    foreach ($existing in $target.SecondaryExes) { if ($existing) { [void]$merged.Add($existing) } }
                    foreach ($f in $files) { [void]$merged.Add($f) }
                    $target.SecondaryExes = @($merged)
                    Save-Config
                    Rebuild-ContextMenu
                    Write-Log "Added secondary app(s) to '$($target.Name)'."
                }
            })

            # Remove Secondary Apps
            $miRemSec = New-Object System.Windows.Forms.ToolStripMenuItem('Remove Secondary Apps...')
            $miRemSec.Tag = $pObj
            $miRemSec.Add_Click({
                param($sender, $e)
                $target = $sender.Tag
                $remaining = Show-RemoveItemsDialog -Title "Remove Secondary Apps - $($target.Name)" -PromptText "Check the secondary applications you want to remove:" -Items $target.SecondaryExes
                if ($null -ne $remaining) {
                    $target.SecondaryExes = @($remaining)
                    Save-Config
                    Rebuild-ContextMenu
                    Write-Log "Updated secondary apps for '$($target.Name)'."
                }
            })

            # Delete Profile
            $miDelProf = New-Object System.Windows.Forms.ToolStripMenuItem("Delete '$($pObj.Name)' Profile")
            $miDelProf.Tag = $pObj
            $miDelProf.Add_Click({
                param($sender, $e)
                $target = $sender.Tag
                $confirm = [System.Windows.Forms.MessageBox]::Show(
                    "Are you sure you want to delete the '$($target.Name)' profile?",
                    'Delete Profile',
                    [System.Windows.Forms.MessageBoxButtons]::YesNo,
                    [System.Windows.Forms.MessageBoxIcon]::Warning
                )
                if ($confirm -eq [System.Windows.Forms.DialogResult]::Yes) {
                    if ($script:ManualOverrideName -eq $target.Name) { $script:ManualOverrideName = '' }
                    if ($script:ActiveProfileName -eq $target.Name) {
                        Apply-ProfileState -TargetProfileName ''
                    }
                    [void]$script:Profiles.Remove($target)
                    Save-Config
                    Rebuild-ContextMenu
                    Update-Tooltip
                    Write-Log "Deleted profile '$($target.Name)'."
                }
            })

            [void]$pSub.DropDownItems.Add($miPickDevs)
            [void]$pSub.DropDownItems.Add($miAudio)
            [void]$pSub.DropDownItems.Add($miPttProf)
            [void]$pSub.DropDownItems.Add('-')
            [void]$pSub.DropDownItems.Add($miAddTrig)
            [void]$pSub.DropDownItems.Add($miRemTrig)
            [void]$pSub.DropDownItems.Add('-')
            [void]$pSub.DropDownItems.Add($miAddSec)
            [void]$pSub.DropDownItems.Add($miRemSec)
            [void]$pSub.DropDownItems.Add('-')
            [void]$pSub.DropDownItems.Add($miDelProf)

            [void]$miManage.DropDownItems.Add($pSub)
        }
    }
    [void]$script:Menu.Items.Add($miManage)

    # Main default audio devices (used when no trigger exe is running and no profile is active)
    $miMainAudio = New-Object System.Windows.Forms.ToolStripMenuItem('Main Default Audio Devices...')
    $miMainAudio.Add_Click({
        param($sender, $e)
        $res = Show-AudioPickerDialog -Title 'Main Default Audio Devices' `
            -PromptText "Windows returns to these default devices whenever no trigger executable is running and no profile is active. Choose '(Don't change)' to leave that device type alone." `
            -NoneLabel "(Don't change)" `
            -CurrentOutputId $script:DefaultAudio.OutputId -CurrentOutputName $script:DefaultAudio.OutputName `
            -CurrentInputId $script:DefaultAudio.InputId -CurrentInputName $script:DefaultAudio.InputName
        if ($null -ne $res) {
            $script:DefaultAudio.OutputId   = $res.OutputId
            $script:DefaultAudio.OutputName = $res.OutputName
            $script:DefaultAudio.InputId    = $res.InputId
            $script:DefaultAudio.InputName  = $res.InputName
            Save-Config
            Write-Log "Updated main default audio (Output: '$($res.OutputName)', Input: '$($res.InputName)')."
            $activeObj = $script:Profiles | Where-Object { $_.Name -eq $script:ActiveProfileName } | Select-Object -First 1
            Set-AudioForProfile $activeObj
        }
    })
    [void]$script:Menu.Items.Add($miMainAudio)

    # Push-to-talk submenu
    $miPtt = New-Object System.Windows.Forms.ToolStripMenuItem('Mic Hotkeys')

    $miPttStatus = New-Object System.Windows.Forms.ToolStripMenuItem("Status: $($script:PttStatus)")
    $miPttStatus.Enabled = $false

    $miPttGlobal = New-Object System.Windows.Forms.ToolStripMenuItem('Global Mic Hotkey Settings...')
    $miPttGlobal.Add_Click({
        param($sender, $e)
        $res = Show-PttSettingsDialog -Title 'Global Mic Hotkey Settings' -Current $script:GlobalPtt -IsProfile $false
        if ($null -ne $res) {
            $script:GlobalPtt = $res
            Save-Config
            Write-Log "Updated global mic hotkeys (Enabled: $($res.Enabled), HotkeyMode: $($res.HotkeyMode), Inputs: $(@($res.Inputs).Count), Hotkeys: $(@($res.Hotkeys).Count), Delay: $($res.DelayMs) ms)."
            Update-PttEngine
            Update-Tooltip
            Rebuild-ContextMenu
        }
    })

    $miPttSuspend = New-Object System.Windows.Forms.ToolStripMenuItem('Suspend Mic Hotkeys (unmute inputs)')
    $miPttSuspend.CheckOnClick = $true
    $miPttSuspend.Checked = $script:PttSuspended
    $miPttSuspend.Add_Click({
        param($sender, $e)
        $script:PttSuspended = $sender.Checked
        Write-Log $(if ($script:PttSuspended) { 'Mic hotkeys suspended by user.' } else { 'Mic hotkeys resumed by user.' })
        Update-PttEngine
        Update-Tooltip
        Rebuild-ContextMenu
    })

    [void]$miPtt.DropDownItems.Add($miPttStatus)
    [void]$miPtt.DropDownItems.Add('-')
    [void]$miPtt.DropDownItems.Add($miPttGlobal)
    [void]$miPtt.DropDownItems.Add($miPttSuspend)
    [void]$script:Menu.Items.Add($miPtt)

    [void]$script:Menu.Items.Add('-')

    # 4. Standard System Tray Controls
    $miPause = New-Object System.Windows.Forms.ToolStripMenuItem('Pause Poller')
    $miPause.CheckOnClick = $true
    $miPause.Checked = $script:IsPaused
    $miPause.Add_Click({
        param($sender, $e)
        $script:IsPaused = $sender.Checked
        Update-Tooltip
        Write-Log $(if ($script:IsPaused) { 'Polling paused by user.' } else { 'Polling resumed by user.' })
    })

    $miSettings = New-Object System.Windows.Forms.ToolStripMenuItem('Settings...')
    $miSettings.Add_Click({ try { Show-SettingsDialog } catch { Write-Log "Settings error: $($_.Exception.Message)" } })

    $miExit = New-Object System.Windows.Forms.ToolStripMenuItem('Exit')
    $miExit.Add_Click({
        Write-Log 'Exiting Tray Application...'
        $script:Exiting = $true
        $script:Timer.Stop()
        try { $script:BgTimer.Stop() } catch { }
        try { if ($script:UI) { Stop-JoyTest; $script:UI.LogTimer.Stop(); $script:UI.Form.Close() } } catch { }
        Save-Config
        try { $script:MicStateTimer.Stop() } catch { }
        try { if ($script:UpdateTimer) { $script:UpdateTimer.Stop() } } catch { }
        Apply-ProfileState -TargetProfileName ''
        try { [PushToTalk]::Shutdown() } catch { }
        $script:Tray.Visible = $false
        $script:Tray.Dispose()
        [System.Windows.Forms.Application]::Exit()
    })

    [void]$script:Menu.Items.Add($miPause)
    [void]$script:Menu.Items.Add($miSettings)
    [void]$script:Menu.Items.Add('-')
    [void]$script:Menu.Items.Add($miExit)

    if ($script:UI -and $script:UI.Ready -and -not $script:UI.Form.IsDisposed -and $script:UI.Form.Visible) { Refresh-ProfileList }
}

# =====================================================================================================
#  MANAGER WINDOW
#  Every control lives in $script:UI, because WinForms event handlers run after the building function
#  has returned and can only reach script-scope variables.
# =====================================================================================================
$script:UI = $null
$script:DeviceCache = $null       # last controller scan (array of device objects)
$script:Exiting = $false

$script:Theme = @{
    Header    = [System.Drawing.Color]::FromArgb(22, 28, 40)
    HeaderSub = [System.Drawing.Color]::FromArgb(150, 160, 178)
    Accent    = [System.Drawing.Color]::FromArgb(0, 120, 215)
    AccentBg  = [System.Drawing.Color]::FromArgb(226, 238, 252)
    Ok        = [System.Drawing.Color]::FromArgb(30, 150, 85)
    Warn      = [System.Drawing.Color]::FromArgb(214, 140, 20)
    Bad       = [System.Drawing.Color]::FromArgb(196, 48, 58)
    Muted     = [System.Drawing.Color]::FromArgb(115, 122, 135)
    Page      = [System.Drawing.Color]::FromArgb(246, 247, 249)
}

function UiPt([int]$X, [int]$Y) { return New-Object System.Drawing.Point($X, $Y) }
function UiSz([int]$W, [int]$H) { return New-Object System.Drawing.Size($W, $H) }

function New-UiCanvas([int]$W, [int]$H) {
    $p = New-Object System.Windows.Forms.Panel
    $p.Size = UiSz $W $H
    $p.Location = UiPt 0 0
    return $p
}

function Attach-UiCanvas($Page, $Canvas) {
    # If the window (or a page inside it) ends up smaller than the design size, show scrollbars rather than cut controls off
    $Canvas.AutoScrollMinSize = $Canvas.Size
    $Canvas.AutoScroll = $true
    $Canvas.Dock = 'Fill'
    $Page.Controls.Add($Canvas)
    $Canvas.BringToFront()
}

function New-UiLabel([string]$Text, [int]$X, [int]$Y, [int]$W, [int]$H = 20, [string]$Anchor = 'Top,Left') {
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $Text; $l.Location = UiPt $X $Y; $l.Size = UiSz $W $H; $l.Anchor = $Anchor; $l.AutoSize = $false
    return $l
}

function New-UiButton([string]$Text, [int]$X, [int]$Y, [int]$W = 110, [int]$H = 30, [string]$Anchor = 'Top,Left', [bool]$Primary = $false) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $Text; $b.Location = UiPt $X $Y; $b.Size = UiSz $W $H; $b.Anchor = $Anchor
    if ($Primary) {
        $b.FlatStyle = 'Flat'
        $b.FlatAppearance.BorderSize = 0
        $b.BackColor = $script:Theme.Accent
        $b.ForeColor = [System.Drawing.Color]::White
    }
    return $b
}

function New-UiListView([int]$X, [int]$Y, [int]$W, [int]$H, [object[]]$Columns, [bool]$CheckBoxes = $false, [string]$Anchor = 'Top,Bottom,Left,Right') {
    $lv = New-Object System.Windows.Forms.ListView
    $lv.View = 'Details'; $lv.FullRowSelect = $true; $lv.HideSelection = $false; $lv.GridLines = $false
    $lv.CheckBoxes = $CheckBoxes; $lv.Location = UiPt $X $Y; $lv.Size = UiSz $W $H; $lv.Anchor = $Anchor
    for ($i = 0; $i -lt $Columns.Count; $i += 2) { [void]$lv.Columns.Add([string]$Columns[$i], [int]$Columns[$i + 1]) }
    try { $lv.GetType().GetProperty('DoubleBuffered', [System.Reflection.BindingFlags]'Instance,NonPublic').SetValue($lv, $true, $null) } catch { }
    return $lv
}

# Inline "working" indicator: a marquee bar + text placed inside a page (in addition to the window status bar)
function New-UiScanIndicator([System.Windows.Forms.Control]$Parent, [int]$X, [int]$Y, [string]$Anchor = 'Bottom,Left') {
    $bar = New-Object System.Windows.Forms.ProgressBar
    $bar.Style = 'Marquee'; $bar.MarqueeAnimationSpeed = 25
    $bar.Location = UiPt $X ($Y + 3); $bar.Size = UiSz 160 14; $bar.Anchor = $Anchor; $bar.Visible = $false
    $lbl = New-UiLabel '' ($X + 168) $Y 420 20 $Anchor
    $lbl.ForeColor = $script:Theme.Muted
    $Parent.Controls.Add($bar); $Parent.Controls.Add($lbl)
    return @{ Bar = $bar; Label = $lbl }
}

function Set-ScanIndicators([bool]$On, [string]$Text = '') {
    if (-not $script:UI) { return }
    foreach ($ind in @($script:UI.CtlScan, $script:UI.DevScan)) {
        if (-not $ind) { continue }
        $ind.Bar.Visible = $On
        $ind.Label.Text = $Text
    }
}

# ---------- Data helpers ----------
function Get-SelectedProfile {
    if (-not $script:UI) { return $null }
    $i = $script:UI.ProfileList.SelectedIndex
    if ($i -lt 0 -or $i -ge $script:Profiles.Count) { return $null }
    return $script:Profiles[$i]
}

function Get-DeviceUsers([string]$InstanceId) {
    return @($script:Profiles | Where-Object { @($_.DeviceIds) -contains $InstanceId } | ForEach-Object { $_.Name }) -join ', '
}

function Get-ProfileSubtitle($ProfileObj) {
    $parts = @("$(@($ProfileObj.DeviceIds).Count) controller(s)", "$(@($ProfileObj.TriggerExes).Count) trigger(s)")
    $mic = Get-PttProfileSummary $ProfileObj
    if ($mic -ne 'Global') { $parts += "Mic: $mic" }
    if ($ProfileObj.EnforceDeviceOrder) { $parts += 'ordered' }
    return ($parts -join '  |  ')
}

# Starts a controller scan; results go to the Controllers page and the Devices tab
function Request-DeviceScan([bool]$All = $false) {
    if ($script:UI.ScanRunning) { return }
    $script:UI.ScanRunning = $true
    $script:UI.ScanWasAll = $All
    Set-ScanIndicators $true 'Looking for USB game controllers... this can take a few seconds.'
    Start-DeviceScan -All $All -OnDone {
        param($result, $err)
        $script:UI.ScanRunning = $false
        $script:DeviceCache = @($result | Where-Object { $_ -and $_.InstanceId })
        $script:UI.LastScanTime = Get-Date -Format 'HH:mm:ss'
        $msg = "Found $($script:DeviceCache.Count) device(s) at $(Get-Date -Format 'HH:mm:ss')."
        if ($err) { $msg += " (Some details could not be read: $err)" }
        Set-ScanIndicators $false $msg
        Fill-ControllerList
        Fill-DeviceList
        if ($script:UI.Tabs.SelectedTab -and $script:UI.Tabs.SelectedTab.Name -eq 'Ids') { Fill-JoyIdList }
        if ($script:UI.Tabs.SelectedTab -and $script:UI.Tabs.SelectedTab.Name -eq 'Usb') { Fill-UsbTree }
    }
}

# ---------- Header ----------
function Update-ManagerHeader {
    $ui = $script:UI
    if (-not $ui -or -not $ui.Ready -or $ui.Form.IsDisposed) { return }
    if ($script:IsPaused) {
        $ui.ProfilePill.Text = 'POLLER PAUSED'; $ui.ProfilePill.BackColor = $script:Theme.Warn
    } elseif ($script:ManualOverrideName) {
        $ui.ProfilePill.Text = "MANUAL: $($script:ManualOverrideName)"; $ui.ProfilePill.BackColor = $script:Theme.Accent
    } elseif ($script:ActiveProfileName) {
        $ui.ProfilePill.Text = "ACTIVE: $($script:ActiveProfileName)"; $ui.ProfilePill.BackColor = $script:Theme.Ok
    } else {
        $ui.ProfilePill.Text = 'IDLE'; $ui.ProfilePill.BackColor = $script:Theme.Muted
    }
    if (-not $script:PttActive) {
        $ui.MicPill.Text = 'MIC HOTKEYS OFF'; $ui.MicPill.BackColor = $script:Theme.Muted
    } elseif ([PushToTalk]::IsMicOpen) {
        $ui.MicPill.Text = 'MIC LIVE'; $ui.MicPill.BackColor = $script:Theme.Bad
    } else {
        $ui.MicPill.Text = 'MIC MUTED'; $ui.MicPill.BackColor = $script:Theme.Ok
    }
    $ui.BtnPause.Text = if ($script:IsPaused) { 'Resume poller' } else { 'Pause poller' }
    $pollText = if ($script:IsPaused) { 'Poller paused' } elseif ($script:ProcWatchOk) { if ($script:AppSettings.SafetyCheck15s) { "Event-driven (check every $($script:PollHeartbeatSec) s)" } else { 'Event-driven only' } } else { "Polling every $([int]($script:PollMs / 1000)) s" }
    $ui.StatusRight.Text = "$pollText  |  v$($script:AppVersion)"
    $ui.ProfileList.Invalidate()
    if ($ui.ProfileManual) {
        $p = Get-SelectedProfile
        $ui.ProfileManual.Text = if ($p -and $script:ManualOverrideName -eq $p.Name) { 'Release manual override' } else { 'Activate now (manual)' }
    }
    Update-MicTab
}

# ---------- Profiles list ----------
function Refresh-ProfileList($SelectProfile = $null) {
    $ui = $script:UI
    if (-not $ui -or -not $ui.Ready) { return }
    $current = if ($SelectProfile) { $SelectProfile } else { Get-SelectedProfile }
    $ui.SuppressSelect = $true
    try {
        $ui.ProfileList.BeginUpdate()
        $ui.ProfileList.Items.Clear()
        foreach ($p in $script:Profiles) { [void]$ui.ProfileList.Items.Add($p.Name) }
        $ui.ProfileList.EndUpdate()
        $idx = if ($current) { $script:Profiles.IndexOf($current) } else { -1 }
        if ($idx -lt 0 -and $script:Profiles.Count -gt 0) { $idx = 0 }
        $ui.ProfileList.SelectedIndex = $idx
    } finally { $ui.SuppressSelect = $false }
    if ((Get-SelectedProfile) -ne $ui.EditorProfile) { Load-ProfileEditor }
    Fill-MicProfileList
    if ($ui.DashProfile -and $ui.DashProfile.Items.Count -ne $script:Profiles.Count) { Fill-DashProfileCombo }
}

function Load-ProfileEditor {
    $ui = $script:UI
    $p = Get-SelectedProfile
    $ui.EditorProfile = $p
    $has = [bool]$p
    $ui.ProfileTabs.Enabled = $has
    foreach ($b in @($ui.BtnDup, $ui.BtnRename, $ui.BtnDelete, $ui.BtnUp, $ui.BtnDown, $ui.ProfileManual)) { $b.Enabled = $has }
    if (-not $has) {
        $ui.ProfileTitle.Text = 'No profiles yet - click New to create one'
        $ui.ProfileSub.Text = 'A profile is a set of controllers, programs, audio devices and options that switch on together when a game starts.'
        $ui.CtlList.Items.Clear()
        foreach ($lb in @($ui.TrigList, $ui.SecList, $ui.CloseList)) { $lb.Items.Clear() }
        return
    }
    $ui.ProfileTitle.Text = $p.Name
    $ui.ProfileSub.Text = Get-ProfileSubtitle $p
    $ui.ProfileManual.Text = if ($script:ManualOverrideName -eq $p.Name) { 'Release manual override' } else { 'Activate now (manual)' }

    # Controllers
    $ui.CtlEnforce.Checked = [bool]$p.EnforceDeviceOrder
    $ui.CtlDelay.Value = [Math]::Max(100, [Math]::Min(5000, [int]$p.DeviceOrderDelayMs))
    $ui.CtlDirty = $false
    Fill-ControllerList -FromProfile

    # Triggers & apps
    Fill-PathList $ui.TrigList $p.TriggerExes
    Fill-PathList $ui.SecList $p.SecondaryExes
    Fill-PathList $ui.CloseList $p.Perf.CloseApps
    $ui.CloseRestart.Checked = [bool]$p.Perf.RestartClosedApps

    # Audio & mic
    Fill-ProfileAudio
    $ui.MicSummary.Text = "Mic hotkeys for this profile: $(Get-PttProfileSummary $p)"

    # Performance
    Fill-PowerPlanCombo $ui.PerfPlan $p.Perf.PowerPlan $p.Perf.PowerPlanName
    $ui.PerfUsb.Checked   = [bool]$p.Perf.UsbSuspendOff
    $ui.PerfMouse.Checked = [bool]$p.Perf.MouseAccelOff
    $ui.PerfDns.Checked   = [bool]$p.Perf.FlushDns
    $ui.PerfPrio.SelectedIndex = [Math]::Max(0, [array]::IndexOf($script:PriorityChoices, [string]$p.Perf.TriggerPriority))
}

function Fill-PathList($ListBox, $Paths) {
    $ListBox.Items.Clear()
    foreach ($x in @($Paths)) { if ($x) { [void]$ListBox.Items.Add([string]$x) } }
}

# ---------- Controllers page ----------
function Get-CheckedControllerOrder {
    $ids = @()
    $lv = $script:UI.CtlList
    for ($i = 0; $i -lt $lv.Items.Count; $i++) {
        $it = $lv.Items[$i]
        if ($it -and $it.Checked -and $it.Tag) { $ids += [string]$it.Tag }
    }
    return $ids
}

# True only when the Controllers page really differs from what is saved for the profile.
# (A flag set by tick events isn't reliable: Windows re-sends ticks when it creates or rebuilds the list.)
function Test-ControllerPageDirty {
    $ui = $script:UI
    if (-not $ui -or -not $ui.Ready) { return $false }
    $p = $ui.EditorProfile
    if (-not $p) { return $false }
    if ([bool]$ui.CtlEnforce.Checked -ne [bool]$p.EnforceDeviceOrder) { return $true }
    if ([int]$ui.CtlDelay.Value -ne [Math]::Max(100, [Math]::Min(5000, [int]$p.DeviceOrderDelayMs))) { return $true }
    $now = @(Get-CheckedControllerOrder)
    $saved = @($p.DeviceIds | Where-Object { $_ })
    if ($now.Count -ne $saved.Count) { return $true }
    for ($i = 0; $i -lt $now.Count; $i++) { if ([string]$now[$i] -ine [string]$saved[$i]) { return $true } }
    return $false
}

function Update-ControllerOrderNumbers {
    $n = 0
    $lv = $script:UI.CtlList
    for ($i = 0; $i -lt $lv.Items.Count; $i++) {
        $it = $lv.Items[$i]
        if (-not $it -or -not $it.SubItems -or $it.SubItems.Count -eq 0) { continue }
        if ($it.Checked) { $n++; $it.SubItems[0].Text = [string]$n } else { $it.SubItems[0].Text = '' }
    }
}

function Fill-ControllerList([switch]$FromProfile) {
    $ui = $script:UI
    if (-not $ui -or -not $ui.Ready) { return }
    $p = $ui.EditorProfile
    $lv = $ui.CtlList
    # Keep unsaved ticks/order when the list is only being refreshed by a new scan
    $order = if (-not $FromProfile -and (Test-ControllerPageDirty)) { @(Get-CheckedControllerOrder) } elseif ($p) { @($p.DeviceIds) } else { @() }
    $ui.SuppressCheck = $true
    $lv.BeginUpdate()
    try {
        $lv.Items.Clear()
        if (-not $p) { return }
        $byId = @{}
        foreach ($d in @($script:DeviceCache)) { if ($d) { $byId[[string]$d.InstanceId] = $d } }
        $added = @{}
        $rows = @()
        foreach ($id in $order) { if ($id -and -not $added.ContainsKey($id)) { $rows += ,@($id, $true); $added[$id] = $true } }
        foreach ($d in @($script:DeviceCache)) {
            if (-not $d) { continue }
            $id = [string]$d.InstanceId
            if ($added.ContainsKey($id)) { continue }
            if (-not $ui.CtlAllHid.Checked -and -not $d.IsGameController) { continue }
            if ($d.Kind -in @('Keyboard', 'Mouse')) { continue }   # never let a profile disable a keyboard or mouse
            $rows += ,@($id, $false); $added[$id] = $true
        }
        foreach ($r in $rows) {
            $id = $r[0]
            $d = $byId[$id]
            $name = if ($d) { [string]$d.ActualProductName } else { '(not connected)' }
            $status = if ($d) { [string]$d.Status } elseif ($null -eq $script:DeviceCache) { '(scanning...)' } else { 'Not connected' }
            $vp = if ($d -and $d.VidPid) { ([string]$d.VidPid) -replace '&', ' ' } elseif ($id -match 'VID_[0-9A-F]{4}&PID_[0-9A-F]{4}') { $Matches[0] -replace '&', ' ' } else { '' }
            $it = New-Object System.Windows.Forms.ListViewItem('')
            [void]$it.SubItems.Add($name)
            [void]$it.SubItems.Add($status)
            [void]$it.SubItems.Add($vp)
            [void]$it.SubItems.Add($id)
            $it.Tag = $id
            $it.UseItemStyleForSubItems = $false
            if ($status -eq 'Enabled') { $it.SubItems[2].ForeColor = $script:Theme.Ok }
            elseif ($status -eq 'Disabled') { $it.SubItems[2].ForeColor = $script:Theme.Muted }
            else { $it.SubItems[2].ForeColor = $script:Theme.Warn }
            [void]$lv.Items.Add($it)
            $it.Checked = [bool]$r[1]
        }
        Update-ControllerOrderNumbers
    } finally {
        $lv.EndUpdate()
        $ui.SuppressCheck = $false
    }
}

function Move-ControllerItem([int]$Delta) {
    $lv = $script:UI.CtlList
    if ($lv.SelectedIndices.Count -eq 0) { return }
    $i = $lv.SelectedIndices[0]
    $j = $i + $Delta
    if ($j -lt 0 -or $j -ge $lv.Items.Count) { return }
    $script:UI.SuppressCheck = $true
    try {
        $it = $lv.Items[$i]
        $chk = $it.Checked
        $lv.Items.RemoveAt($i)
        $lv.Items.Insert($j, $it)
        $it.Checked = $chk
        $it.Selected = $true
        $it.Focused = $true
        $it.EnsureVisible()
    } finally { $script:UI.SuppressCheck = $false }
    $script:UI.CtlDirty = $true
    Update-ControllerOrderNumbers
}

function Save-ControllerPage {
    $ui = $script:UI
    $p = $ui.EditorProfile
    if (-not $p) { return }
    $p.DeviceIds = @(Get-CheckedControllerOrder)
    $p.EnforceDeviceOrder = $ui.CtlEnforce.Checked
    $p.DeviceOrderDelayMs = [int]$ui.CtlDelay.Value
    $ui.CtlDirty = $false
    Save-Config
    Write-Log "Updated '$($p.Name)': $(@($p.DeviceIds).Count) controller(s), ordered: $($p.EnforceDeviceOrder)."
    if ($script:ActiveProfileName -eq $p.Name) {
        Set-Busy "Applying controllers for '$($p.Name)'..."
        try { Apply-ProfileState -TargetProfileName $p.Name -ForceReapply $true } finally { Clear-Busy 'Controllers saved and applied.' }
    } else {
        Rebuild-ContextMenu
        Clear-Busy 'Controllers saved.'
    }
    $ui.ProfileSub.Text = Get-ProfileSubtitle $p
    Fill-DeviceList
}

# ---------- Devices tab ----------
# ---------- What keeps the PC awake (Devices tab) ----------
$script:AwakeInfo = @{}      # instance id (upper) -> text for the "Keeps PC awake" column
$script:AwakeWatch = $null

# Raw input device path -> PnP instance id:  \\?\HID#VID_x&PID_y&MI_00#8&abc&0&0000#{guid}  ->  HID\VID_x&PID_y&MI_00\8&ABC&0&0000
function ConvertFrom-RawInputPath([string]$Path) {
    $p = $Path -replace '^\\\\\?\\', ''
    $p = $p -replace '#\{[0-9A-Fa-f-]+\}.*$', ''
    return ($p -replace '#', '\').ToUpperInvariant()
}

# powercfg /requests -> @{ Section; Kind (DRIVER/PROCESS/SERVICE); Name; Reason }
function Get-PowerRequests {
    $out = @()
    try {
        $lines = @(& powercfg.exe /requests 2>&1 | ForEach-Object { [string]$_ })
        $section = ''
        for ($i = 0; $i -lt $lines.Count; $i++) {
            $l = $lines[$i].Trim()
            if ($l -match '^([A-Z]+):$') { $section = $Matches[1]; continue }
            if ($l -match '^\[(DRIVER|PROCESS|SERVICE)\]\s*(.+)$') {
                $reason = if ($i + 1 -lt $lines.Count -and $lines[$i + 1].Trim() -and $lines[$i + 1].Trim() -notmatch '^\[|^[A-Z]+:$') { $lines[$i + 1].Trim() } else { '' }
                $out += [pscustomobject]@{ Section = $section; Kind = $Matches[1]; Name = $Matches[2].Trim(); Reason = $reason }
            }
        }
    } catch { Write-Log "powercfg /requests failed: $($_.Exception.Message)" 'Debug' }
    return $out
}

# Instance ids (upper) of devices allowed to wake the PC from sleep
function Get-WakeEnabledIds {
    $set = @{}
    try {
        foreach ($w in @(Get-CimInstance -Namespace root\wmi -ClassName MSPower_DeviceWakeEnable -ErrorAction Stop)) {
            if ($w.Enable) { $set[(([string]$w.InstanceName) -replace '_\d+$', '').ToUpperInvariant()] = $true }
        }
    } catch { Write-Log "Wake settings couldn't be read: $($_.Exception.Message)" 'Debug' }
    return $set
}

# HID\VID_x&PID_y&MI_01&COL02\... -> VID_X&PID_Y&MI_01 (collection and instance dropped)
function Get-HidInterfaceKey([string]$Id) {
    $parts = $Id.ToUpperInvariant() -split '\\'
    if ($parts.Count -lt 2) { return '' }
    return ($parts[1] -replace '&COL[0-9A-F]{2}', '')
}

function Start-AwakeCheck {
    $ui = $script:UI
    if ($script:AwakeWatch) { return }
    if (-not $script:InputActivityOk) { [void][System.Windows.Forms.MessageBox]::Show("The input watcher couldn't be loaded: $($script:InputActivityError)", $script:AppName); return }
    if (-not $ui.DevAllHid.Checked) { $ui.DevAllHid.Checked = $true }   # keyboards and mice are the usual suspects
    # The controller reader uses the same raw-input channels; it restarts next time the Controller Test tab opens
    try { Stop-JoyTest } catch { }
    $w = New-Object InputActivity
    if (-not $w.Start()) { [void][System.Windows.Forms.MessageBox]::Show("Couldn't start watching input: $($w.LastError)", $script:AppName); return }
    $script:AwakeWatch = @{ Watcher = $w; Until = [DateTime]::UtcNow.AddSeconds(10) }
    $ui.BtnDevAwake.Enabled = $false
    $ui.DevAwakeNote.Text = 'Watching input for 10 s. Leave the keyboard, mouse and controllers alone...'
    $ui.DevAwakeNote.ForeColor = $script:Theme.Accent
    $t = New-Object System.Windows.Forms.Timer
    $t.Interval = 500
    $t.Add_Tick({
        $aw = $script:AwakeWatch
        if (-not $aw) { return }
        $left = [Math]::Ceiling(($aw.Until - [DateTime]::UtcNow).TotalSeconds)
        if ($left -gt 0) { $script:UI.BtnDevAwake.Text = "Watching... $left s"; return }
        $aw.Timer.Stop(); $aw.Timer.Dispose()
        try { Complete-AwakeCheck } catch { Write-Log "Keeps-awake check failed: $($_.Exception.Message)"; $script:UI.DevAwakeNote.Text = "Check failed: $($_.Exception.Message)" }
    })
    $script:AwakeWatch.Timer = $t
    $t.Start()
}

function Complete-AwakeCheck {
    $ui = $script:UI
    $aw = $script:AwakeWatch
    $results = @($aw.Watcher.Results())
    try { $aw.Watcher.Stop() } catch { }
    $script:AwakeWatch = $null
    $idleMs = [InputActivity]::IdleMs()
    $ui.BtnDevAwake.Text = 'What keeps the PC awake? (10 s)'
    $ui.BtnDevAwake.Enabled = $true

    Set-Busy 'Reading power requests and wake settings...'
    try {
        $requests = @(Get-PowerRequests)
        $wake = Get-WakeEnabledIds
    } finally { Clear-Busy }

    $info = @{}
    $add = { param($id, $text) if (-not $info.ContainsKey($id)) { $info[$id] = [System.Collections.Generic.List[string]]::new() }; $info[$id].Add($text) }
    $byId = @{}
    foreach ($d in @($script:DeviceCache | Where-Object { $_ })) { $byId[([string]$d.InstanceId).ToUpperInvariant()] = $d }

    # 1. Input seen during the watch
    $injected = 0; $unlisted = @()
    foreach ($r in $results) {
        $x = $r -split '\|', 4
        $type = [int]$x[0]; $count = [int]$x[1]; $path = $x[3]
        if (-not $path) { $injected += $count; continue }
        $id = ConvertFrom-RawInputPath $path
        $dev = $byId[$id]
        if (-not $dev) {
            # Another collection (&COLnn) of the same interface: match on VID/PID + interface
            $ik = Get-HidInterfaceKey $id
            $dev = @($byId.Values | Where-Object { (Get-HidInterfaceKey ([string]$_.InstanceId)) -eq $ik -and $ik }) | Select-Object -First 1
        }
        $resets = ($type -eq 0 -or $type -eq 1)
        $text = if ($resets) { "INPUT: $count event(s) in 10 s - keeps the PC awake" } else { "Input: $count report(s) in 10 s$(if ($dev -and $dev.IsGameController) { ' (controller input alone doesn''t keep the PC awake)' })" }
        if ($dev) { & $add ([string]$dev.InstanceId).ToUpperInvariant() $text }
        else { $unlisted += "$id ($count)" }
    }

    # 2. Power requests from drivers (matched by VID/PID)
    $procReq = @()
    foreach ($q in $requests) {
        if ($q.Kind -eq 'DRIVER' -and $q.Name -match 'VID_[0-9A-F]{4}&PID_[0-9A-F]{4}') {
            $vp = $Matches[0].ToUpperInvariant()
            foreach ($d in @($byId.Values | Where-Object { ([string]$_.VidPid).ToUpperInvariant() -eq $vp })) {
                & $add ([string]$d.InstanceId).ToUpperInvariant() "Power request ($($q.Section)$(if ($q.Reason) { ": $($q.Reason)" }))"
            }
        } else {
            $procReq += "$($q.Section): [$($q.Kind)] $($q.Name)$(if ($q.Reason) { " - $($q.Reason)" })"
        }
    }

    # 3. Allowed to wake the PC from sleep
    foreach ($d in @($byId.Values)) {
        $uid = ([string]$d.InstanceId).ToUpperInvariant()
        if ($wake.ContainsKey($uid)) { & $add $uid 'Can wake the PC from sleep' }
    }

    $script:AwakeInfo = @{}
    foreach ($k in $info.Keys) { $script:AwakeInfo[$k] = (@($info[$k]) -join '; ') }
    Fill-DeviceList

    # Summary under the list
    $notes = @()
    $notes += "Windows last counted user input $([Math]::Round($idleMs / 1000.0, 1)) s ago."
    if ($injected -gt 0) { $notes += "Programs sent $injected keyboard/mouse event(s) (e.g. JoyToKey, Steam Input, macro tools) - this keeps the PC awake." }
    if ($procReq.Count) { $notes += "Other stay-awake requests: $($procReq -join ' | ')" }
    if ($unlisted.Count) { $notes += "Input from devices not in the list: $(($unlisted | Select-Object -First 4) -join ', ')" }
    if (-not $info.Count -and $injected -eq 0 -and -not $procReq.Count) { $notes += 'Nothing found keeping the PC awake.' }
    $ui.DevAwakeNote.Text = $notes -join '  '
    $ui.DevAwakeNote.ForeColor = if ($injected -gt 0 -or @($script:AwakeInfo.Values | Where-Object { $_ -match 'INPUT:|Power request' }).Count) { $script:Theme.Warn } else { $script:Theme.Ok }
    Write-Log "Keeps-awake check: $($notes -join ' ') Devices: $((@($script:AwakeInfo.Keys | ForEach-Object { "$_ = $($script:AwakeInfo[$_])" })) -join ' | ')"
}

function Fill-DeviceList {
    $ui = $script:UI
    if (-not $ui -or -not $ui.Ready) { return }
    $lv = $ui.DevList
    $lv.BeginUpdate()
    try {
        $lv.Items.Clear()
        foreach ($d in @($script:DeviceCache)) {
            if (-not $d) { continue }
            if (-not $ui.DevAllHid.Checked -and -not $d.IsGameController -and -not $d.IsRelated) { continue }
            $label = [string]$d.ActualProductName
            if ($d.IsRelated) { $label = "    $label ($(if ($d.Interface) { "$($d.Interface), " })$($d.DeviceManagerName))" }
            $it = New-Object System.Windows.Forms.ListViewItem($label)
            [void]$it.SubItems.Add([string]$d.Status)
            [void]$it.SubItems.Add((([string]$d.VidPid) -replace '&', ' '))
            [void]$it.SubItems.Add($(if ($d.Kind) { [string]$d.Kind } elseif ($d.IsGameController) { 'Game controller' } else { 'HID device' }))
            $awake = [string]$script:AwakeInfo[([string]$d.InstanceId).ToUpperInvariant()]
            [void]$it.SubItems.Add($awake)
            [void]$it.SubItems.Add((Get-DeviceUsers ([string]$d.InstanceId)))
            [void]$it.SubItems.Add([string]$d.InstanceId)
            $it.Tag = [string]$d.InstanceId
            $it.UseItemStyleForSubItems = $false
            $it.SubItems[1].ForeColor = if ($d.Status -eq 'Enabled') { $script:Theme.Ok } elseif ($d.Status -eq 'Disabled') { $script:Theme.Muted } else { $script:Theme.Warn }
            if ($awake -match 'INPUT:|Power request') { $it.SubItems[4].ForeColor = $script:Theme.Bad } elseif ($awake) { $it.SubItems[4].ForeColor = $script:Theme.Muted }
            [void]$lv.Items.Add($it)
        }
    } finally { $lv.EndUpdate() }
    $ui.DevCount.Text = if ($null -eq $script:DeviceCache) { 'Not scanned yet' } else { "$($lv.Items.Count) device(s) shown" }
}

function Set-SelectedDevicesState([bool]$Enable) {
    $lv = $script:UI.DevList
    $ids = @($lv.SelectedItems | ForEach-Object { [string]$_.Tag })
    if ($ids.Count -eq 0) { return }
    $protected = @($script:DeviceCache | Where-Object { $_ -and $_.Kind -in @('Keyboard', 'Mouse') } | ForEach-Object { [string]$_.InstanceId })
    if (-not $Enable -and @($ids | Where-Object { $protected -contains $_ }).Count) {
        [void][System.Windows.Forms.MessageBox]::Show('Keyboards and mice are shown for information only and are never disabled by this app (you could lock yourself out). Use Device Manager if you really need to.', $script:AppName)
        $ids = @($ids | Where-Object { $protected -notcontains $_ })
        if ($ids.Count -eq 0) { return }
    }
    Set-Busy "$(if ($Enable) { 'Enabling' } else { 'Disabling' }) $($ids.Count) device(s)..."
    try {
        foreach ($id in $ids) {
            if ($Enable) { Enable-PnpDevice -InstanceId $id -Confirm:$false -ErrorAction SilentlyContinue }
            else { Disable-PnpDevice -InstanceId $id -Confirm:$false -ErrorAction SilentlyContinue }
            Write-Log "Manually $(if ($Enable) { 'enabled' } else { 'disabled' }) $id."
            [System.Windows.Forms.Application]::DoEvents()
        }
    } finally { Clear-Busy 'Done. Rescanning...' }
    Request-DeviceScan $script:UI.DevAllHid.Checked
}

# ---------- Audio ----------
function Fill-ProfileAudio {
    $ui = $script:UI
    $p = $ui.EditorProfile
    $outs = @([AudioSwitcher]::GetEndpoints($false))
    $ins  = @([AudioSwitcher]::GetEndpoints($true))
    $ui.PAudOut.Items.Clear(); $ui.PAudIn.Items.Clear()
    $ui.PAudOutIds = Initialize-AudioCombo $ui.PAudOut $outs '(Use main default)' $p.AudioOutputId $p.AudioOutputName
    $ui.PAudInIds  = Initialize-AudioCombo $ui.PAudIn $ins '(Use main default)' $p.AudioInputId $p.AudioInputName
}

function Fill-MainAudio {
    $ui = $script:UI
    $outs = @([AudioSwitcher]::GetEndpoints($false))
    $ins  = @([AudioSwitcher]::GetEndpoints($true))
    $ui.MAudOut.Items.Clear(); $ui.MAudIn.Items.Clear()
    $ui.MAudOutIds = Initialize-AudioCombo $ui.MAudOut $outs "(Don't change)" $script:DefaultAudio.OutputId $script:DefaultAudio.OutputName
    $ui.MAudInIds  = Initialize-AudioCombo $ui.MAudIn $ins "(Don't change)" $script:DefaultAudio.InputId $script:DefaultAudio.InputName
    $lv = $ui.AudList
    $lv.BeginUpdate()
    $lv.Items.Clear()
    foreach ($pair in @(@('Output', $outs), @('Input', $ins))) {
        foreach ($ep in @($pair[1])) {
            $users = @($script:Profiles | Where-Object { $_.AudioOutputId -eq $ep.Id -or $_.AudioInputId -eq $ep.Id } | ForEach-Object { $_.Name })
            if ($script:DefaultAudio.OutputId -eq $ep.Id -or $script:DefaultAudio.InputId -eq $ep.Id) { $users = @('(main default)') + $users }
            $mic = @($script:GlobalPtt.Inputs | Where-Object { $_.Id -eq $ep.Id }).Count -gt 0
            $it = New-Object System.Windows.Forms.ListViewItem([string]$pair[0])
            [void]$it.SubItems.Add([string]$ep.Name)
            [void]$it.SubItems.Add(($users -join ', '))
            [void]$it.SubItems.Add($(if ($mic) { 'Global mic hotkeys' } else { '' }))
            [void]$lv.Items.Add($it)
        }
    }
    $lv.EndUpdate()
}

function Get-ComboAudioChoice($Combo, $Ids) {
    $i = $Combo.SelectedIndex
    $id = if ($i -ge 0) { [string]$Ids[$i] } else { '' }
    $name = if ($id) { ([string]$Combo.Items[$i]) -replace '\s\(Not connected\)$', '' } else { '' }
    return @{ Id = $id; Name = $name }
}

# ---------- Performance ----------
function Fill-PowerPlanCombo($Combo, [string]$CurrentGuid, [string]$CurrentName) {
    $Combo.Items.Clear()
    $ids = [System.Collections.ArrayList]::new()
    [void]$Combo.Items.Add("(Don't change)"); [void]$ids.Add('')
    $plans = $script:UI.PlanCache
    if ($null -eq $plans) { $plans = @(Get-PowerPlans); $script:UI.PlanCache = $plans }
    foreach ($pl in $plans) {
        [void]$Combo.Items.Add("$($pl.Name)$(if ($pl.Active) { '  (current)' })"); [void]$ids.Add($pl.Guid)
    }
    $sel = 0
    if ($CurrentGuid) {
        $sel = $ids.IndexOf($CurrentGuid.ToLowerInvariant())
        if ($sel -lt 0) { [void]$Combo.Items.Add("$CurrentName (missing)"); [void]$ids.Add($CurrentGuid); $sel = $ids.Count - 1 }
    }
    $Combo.SelectedIndex = $sel
    $script:UI.PlanIds = $ids
}

# ---------- Mic tab ----------
function Fill-MicProfileList {
    $ui = $script:UI
    if (-not $ui -or -not $ui.MicList) { return }
    $ui.MicList.BeginUpdate()
    $ui.MicList.Items.Clear()
    foreach ($p in $script:Profiles) {
        $it = New-Object System.Windows.Forms.ListViewItem([string]$p.Name)
        [void]$it.SubItems.Add((Get-PttProfileSummary $p))
        $it.Tag = $p
        [void]$ui.MicList.Items.Add($it)
    }
    $ui.MicList.EndUpdate()
}

function Update-MicTab {
    $ui = $script:UI
    if (-not $ui -or -not $ui.MicBig) { return }
    if (-not $script:PttActive) {
        $ui.MicBig.Text = 'OFF'; $ui.MicBig.ForeColor = $script:Theme.Muted
    } elseif ([PushToTalk]::IsMicOpen) {
        $ui.MicBig.Text = 'LIVE'; $ui.MicBig.ForeColor = $script:Theme.Bad
    } else {
        $ui.MicBig.Text = 'MUTED'; $ui.MicBig.ForeColor = $script:Theme.Ok
    }
    $g = $script:GlobalPtt
    $ui.MicStatus.Text = "Now: $($script:PttStatus)`nGlobal: $(if ($g.Enabled) { 'on' } else { 'off' }) - $(Get-PttHotkeyModeText $g.HotkeyMode), $(@($g.Inputs).Count) input(s), $(@($g.Hotkeys).Count) hotkey(s): $((@($g.Hotkeys) | ForEach-Object { Get-PttHotkeyText $_ }) -join ', ')"
    $ui.MicSuspend.Checked = $script:PttSuspended
}

# ---------- Tweaks tab ----------
function Set-TweakRow($Item, $Def) {
    # Fills one row: the checkbox shows whether the tweak is currently on
    $status = Get-TweakStatus $Def
    $Item.SubItems[2].Text = $status
    $Item.SubItems[4].Text = if ($script:TweakBackups.ContainsKey($Def.Id)) { 'Yes' } else { '' }
    $Item.SubItems[2].ForeColor = switch ($status) { 'Applied' { $script:Theme.Ok } 'Partly applied' { $script:Theme.Warn } 'Not applied' { $script:Theme.Muted } default { $script:Theme.Bad } }
    $script:UI.SuppressTweak = $true
    try { $Item.Checked = ($status -eq 'Applied') } finally { $script:UI.SuppressTweak = $false }
    Write-Log "Tweak status: $($Def.Name) = $status" 'Debug'
    return $status
}

function Refresh-TweakList {
    $ui = $script:UI
    Set-Busy 'Reading tweak status...'
    try {
        $ui.SuppressTweak = $true
        $ui.TweakList.BeginUpdate()
        $ui.TweakList.Items.Clear()
        foreach ($def in $script:TweakDefs) {
            $it = New-Object System.Windows.Forms.ListViewItem([string]$def.Name)
            [void]$it.SubItems.Add([string]$def.Category)
            [void]$it.SubItems.Add('...')
            [void]$it.SubItems.Add($(if ($def.Restart) { $def.Restart } else { 'Immediately' }))
            [void]$it.SubItems.Add('')
            $it.Tag = $def
            $it.UseItemStyleForSubItems = $false
            [void]$ui.TweakList.Items.Add($it)
        }
        $ui.TweakList.EndUpdate()
        foreach ($it in @($ui.TweakList.Items)) {
            [void](Set-TweakRow $it $it.Tag)
            [System.Windows.Forms.Application]::DoEvents()
        }
    } finally {
        $ui.SuppressTweak = $false
        Clear-Busy 'Tweak status updated. Tick a tweak to turn it on, untick it to turn it off.'
    }
}

# Called when the user ticks or unticks a tweak: ticked = apply, unticked = revert
function Set-TweakFromItem($Item) {
    $ui = $script:UI
    $def = $Item.Tag
    $on = [bool]$Item.Checked
    $verb = if ($on) { 'Applying' } else { 'Reverting' }
    Write-Log "Tweak '$($def.Name)': $($verb.ToLower()) (requested in the Tweaks tab)."
    $ui.TweakBusy = $true
    Set-Busy "$verb '$($def.Name)'..."
    $failed = $null
    try {
        if ($on) { Invoke-TweakApply $def } else { Invoke-TweakRevert $def }
    } catch {
        $failed = $_.Exception.Message
        Write-Log "Tweak '$($def.Name)' $($verb.ToLower()) failed: $failed"
    } finally {
        $ui.TweakBusy = $false
    }
    $status = Set-TweakRow $Item $def
    if ($failed) {
        Clear-Busy "Couldn't change '$($def.Name)'."
        [void][System.Windows.Forms.MessageBox]::Show("Couldn't change '$($def.Name)':`n$failed", "$($script:AppName) - Tweaks",
            [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning)
        return
    }
    $expected = if ($on) { 'Applied' } else { 'Not applied' }
    if ($status -ne $expected -and $status -ne 'Partly applied') {
        Write-Log "Tweak '$($def.Name)': Windows reports '$status' after the change (expected '$expected')."
    }
    $when = if ($def.Restart) { " Takes full effect after: $($def.Restart.ToLower())." } else { '' }
    Clear-Busy "'$($def.Name)' is now: $status.$when"
    if ($def.Id -eq 'UltimatePlan') {
        $ui.PlanCache = $null
        if ($ui.EditorProfile) { Fill-PowerPlanCombo $ui.PerfPlan $ui.EditorProfile.Perf.PowerPlan $ui.EditorProfile.Perf.PowerPlanName }
    }
}

function Undo-AllTweaks {
    $ids = @($script:TweakBackups.Keys)
    if ($ids.Count -eq 0) {
        [void][System.Windows.Forms.MessageBox]::Show('This app has no saved tweak backups, so there is nothing to undo.', "$($script:AppName) - Tweaks")
        return
    }
    $defs = @($script:TweakDefs | Where-Object { $ids -contains $_.Id })
    $ans = [System.Windows.Forms.MessageBox]::Show(
        "Put back the original values for:`n`n- $((($defs | ForEach-Object { $_.Name }) -join "`n- "))",
        "$($script:AppName) - Tweaks", [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Question)
    if ($ans -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    Write-Log "Undoing all $($defs.Count) tweak(s) made by this app."
    foreach ($def in $defs) {
        try { Invoke-TweakRevert $def } catch { Write-Log "Tweak '$($def.Name)' revert failed: $($_.Exception.Message)" }
    }
    Refresh-TweakList
}

# Elevated with a different (admin) account? Then per-user tweaks land in that account, not yours.
function Get-InteractiveUserWarning {
    try {
        $ex = Get-CimInstance Win32_Process -Filter "Name='explorer.exe'" -ErrorAction Stop | Select-Object -First 1
        if (-not $ex) { return '' }
        $owner = Invoke-CimMethod -InputObject $ex -MethodName GetOwner -ErrorAction Stop
        if ($owner.User -and $owner.User -ine [Environment]::UserName) {
            Write-Log "Running as '$([Environment]::UserName)' but signed in as '$($owner.User)': per-user tweaks apply to '$([Environment]::UserName)'."
            return "Note: this app runs as '$([Environment]::UserName)' but you're signed in as '$($owner.User)'. Per-user tweaks (Game Mode, Game Bar recording, mouse acceleration) would change the '$([Environment]::UserName)' account, not yours."
        }
    } catch { Write-Log "Couldn't check the signed-in user: $($_.Exception.Message)" 'Debug' }
    return ''
}

# ---------- "Why can't games see this controller?" ----------
# Controllers DirectInput (games, joy.cpl) can see, as VID_xxxx&PID_xxxx strings
$script:DiApiOk = $true
$script:DiApiError = ''
$script:DiCache = $null
$script:SlotCache = @{}
$script:DiCacheTime = [DateTime]::MinValue

# Runs the DirectInput helper in its own PowerShell process and returns its output lines (or $null on failure)
function Invoke-DiHelper([string]$Mode, [string]$DevicePath = '') {
    $file = Join-Path $script:AppDir 'diprobe.ps1'
    # The helper loads the cached, hash-checked DLLs when available (fast); otherwise it compiles the source itself
    $dllDi = ''; $dllJoy = ''
    if ($script:UseTypeCache) {
        try { $dllDi = [string](Import-CachedType 'DiProbe' $script:DiProbeSource @() '' -NoLoad) } catch { }
        try { $dllJoy = [string](Import-CachedType 'JoyIdProbe' $script:JoyIdProbeSource @() '' -NoLoad) } catch { }
    }
    $text = "param([string]`$Mode, [string]`$DevicePath, [string]`$DllDi, [string]`$DllJoy)`r`n`$src = @'`r`n$($script:DiProbeSource)`r`n'@`r`n`$src2 = @'`r`n$($script:JoyIdProbeSource)`r`n'@`r`n" + @'
try {
    if ($DllDi -and (Test-Path -LiteralPath $DllDi)) { Add-Type -LiteralPath $DllDi -ErrorAction Stop } else { Add-Type -Language CSharp -IgnoreWarnings -ErrorAction Stop -TypeDefinition $src }
    if ($DllJoy -and (Test-Path -LiteralPath $DllJoy)) { Add-Type -LiteralPath $DllJoy -ErrorAction Stop } else { Add-Type -Language CSharp -IgnoreWarnings -ErrorAction Stop -TypeDefinition $src2 }
} catch { "ERR|compile: $($_.Exception.Message)"; exit 2 }
if ($Mode -eq 'notify') {
    [JoyIdProbe]::NotifyChanged()
    'DONE'
} elseif ($Mode -eq 'open') {
    "OPEN|$([DiProbe]::TryOpen($DevicePath, $false))|$([DiProbe]::TryOpen($DevicePath, $true))"
    "CAPS|$([DiProbe]::ReadCaps($DevicePath))"
} else {
    for ($id = 0; $id -lt 16; $id++) {
        $v = 0; $p = 0; $a = 0; $b = 0
        $r = [JoyIdProbe]::Probe($id, [ref]$v, [ref]$p, [ref]$a, [ref]$b)
        'SLOT|{0}|{1}|{2}|{3}' -f ($id + 1), $r, $a, $b
    }
    foreach ($d in @([DiProbe]::Enumerate())) { 'DEV|{0:X4}|{1:X4}|{2}|{3}' -f $d.Vid, $d.Pid, $d.Instance, $d.Product }
    if ([DiProbe]::LastError) { "ERR|$([DiProbe]::LastError)" }
    foreach ($d in @([DiProbe]::Enumerate(0))) { 'ALL|{0:X4}|{1:X4}|{2}|{3}' -f $d.Vid, $d.Pid, $d.Instance, $d.Product }
    'DONE'
}
'@
    try {
        $old = if (Test-Path -LiteralPath $file) { [System.IO.File]::ReadAllText($file) } else { '' }
        if ($old -ne $text) { [System.IO.File]::WriteAllText($file, $text, (New-Object System.Text.UTF8Encoding($true))) }
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = Join-Path $PSHOME 'powershell.exe'
        $psi.Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$file`" -Mode $Mode" + $(if ($DevicePath) { " -DevicePath `"$DevicePath`"" } else { '' }) + $(if ($dllDi) { " -DllDi `"$dllDi`"" } else { '' }) + $(if ($dllJoy) { " -DllJoy `"$dllJoy`"" } else { '' })
        $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true
        $proc = [System.Diagnostics.Process]::Start($psi)
        $read = $proc.StandardOutput.ReadToEndAsync()
        $until = [DateTime]::UtcNow.AddSeconds(15)
        while (-not $proc.HasExited -and [DateTime]::UtcNow -lt $until) { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 40 }
        if (-not $proc.HasExited) {
            try { $proc.Kill() } catch { }
            $script:DiApiError = 'the DirectInput check timed out'
            Write-Log "DirectInput check: helper timed out."
            return $null
        }
        $lines = @(($read.Result -split "`r?`n") | Where-Object { $_ })
        $code = $proc.ExitCode
        $proc.Dispose()
        $err = @($lines | Where-Object { $_ -like 'ERR|*' } | ForEach-Object { $_.Substring(4) })
        if ($Mode -ne 'open' -and -not ($lines -contains 'DONE')) {
            if ($Mode -eq 'notify') { return $null }
            $script:DiApiError = if ($err.Count) { $err -join '; ' } else { "the DirectInput check helper crashed (exit code 0x{0:X8})" -f $code }
            Write-Log "DirectInput check failed: $($script:DiApiError)"
            return $null
        }
        if ($err.Count) { Write-Log "DirectInput check: $($err -join '; ')" 'Debug' }
        $script:DiApiError = ''
        return ,$lines
    } catch {
        $script:DiApiError = $_.Exception.Message
        Write-Log "DirectInput check couldn't run: $($_.Exception.Message)"
        return $null
    }
}

# Controllers DirectInput (games, joy.cpl) can see, as VID_xxxx&PID_xxxx strings. $null = check failed.
function Get-DirectInputVidPids([switch]$Fresh) {
    if (-not $Fresh -and $null -ne $script:DiCache -and ([DateTime]::UtcNow - $script:DiCacheTime).TotalSeconds -lt 5) { return ,$script:DiCache }
    $lines = Invoke-DiHelper 'enum'
    if ($null -eq $lines) { $script:DiCache = $null; $script:SlotCache = @{}; return $null }
    $list = @($lines | Where-Object { $_ -like 'DEV|*' } | ForEach-Object { $x = $_ -split '\|'; "VID_$($x[1])&PID_$($x[2])" })
    $slots = @{}
    foreach ($l in @($lines | Where-Object { $_ -like 'SLOT|*' })) {
        $x = $l -split '\|'
        $slots[[int]$x[1]] = @{ Result = [int]$x[2]; Axes = [int]$x[3]; Buttons = [int]$x[4] }
    }
    $script:SlotCache = $slots
    $script:DiKnownAll = @($lines | Where-Object { $_ -like 'ALL|*' } | ForEach-Object { $x = $_ -split '\|', 5; [pscustomobject]@{ VidPid = "VID_$($x[1])&PID_$($x[2])"; Guid = $x[3]; Name = $x[4] } })
    $script:DiInstances = @($lines | Where-Object { $_ -like 'DEV|*' } | ForEach-Object { $x = $_ -split '\|', 5; [pscustomobject]@{ VidPid = "VID_$($x[1])&PID_$($x[2])"; Guid = $x[3]; Name = $x[4] } })
    $script:DiCache = $list
    $script:DiCacheTime = [DateTime]::UtcNow
    return ,$list
}

function Get-HidInterfacePath([string]$InstanceId) {
    # HID\VID_x&PID_y&MI_00\C&123&0&0000 -> \\?\HID#VID_x&PID_y&MI_00#C&123&0&0000#{4d1e55b2-...}
    return '\\?\' + ($InstanceId -replace '\\', '#') + '#{4d1e55b2-f16f-11cf-88cb-001111000030}'
}

function Get-RegMultiString([string]$Path, [string]$Name) {
    try { return @((Get-ItemProperty -LiteralPath $Path -Name $Name -ErrorAction Stop).$Name) } catch { return @() }
}

# Turns "01:04|0|01:32/16,01:36/16" into readable lines, and adds likely causes DirectInput is known for
function Get-HidCapsReport([string]$Caps, $Causes) {
    $lines = @()
    if ($Caps -like 'ERR*') { return @("[?] Couldn't read how the controller describes itself ($Caps).") }
    $parts = $Caps -split '\|', 3
    $top = $parts[0]; $buttons = [int]$parts[1]
    $axes = @($parts[2] -split ',' | Where-Object { $_ })
    $usageNames = @{
        '01:30' = 'X'; '01:31' = 'Y'; '01:32' = 'Z'; '01:33' = 'Rx'; '01:34' = 'Ry'; '01:35' = 'Rz'
        '01:36' = 'Slider'; '01:37' = 'Dial'; '01:38' = 'Wheel'; '01:39' = 'Hat switch'
        '02:BA' = 'Rudder'; '02:BB' = 'Throttle'; '02:C4' = 'Accelerator'; '02:C5' = 'Brake'; '02:C8' = 'Steering'
    }
    $topName = switch ($top) { '01:04' { 'Joystick' } '01:05' { 'Gamepad' } '01:08' { 'Multi-axis controller' } default { "page/usage $top" } }
    $axisNames = @($axes | ForEach-Object { $u = ($_ -split '/')[0]; $n = $usageNames[$u]; if ($n) { "$n ($($_ -split '/' | Select-Object -Last 1)-bit)" } else { "unknown $u" } })
    $lines += "Device type: $topName ($top)"
    $lines += "Reports: $($axes.Count) value(s): $(if ($axisNames.Count) { $axisNames -join ', ' } else { 'none' }); $buttons button(s)"
    if ($top -notin @('01:04', '01:05', '01:08')) {
        $lines += '[PROBLEM] It does not identify as a joystick or gamepad, so DirectInput skips it.'
        $Causes.Add("The controller describes itself as $topName, not a joystick. Check the device type in the VPC Configuration tool.")
    }
    $unknown = @($axes | Where-Object { -not $usageNames[(($_ -split '/')[0])] })
    if ($unknown.Count) {
        $lines += "[!] $($unknown.Count) value(s) use usages DirectInput may not map: $($unknown -join ', ')"
        $Causes.Add('Some axes use usages DirectInput may not understand. In the VPC Configuration tool, assign the pedal axes to standard axes such as Z, Rx, Ry, Rz or Slider.')
    }
    $sim = @($axes | Where-Object { $_ -like '02:*' })
    if ($sim.Count -and $sim.Count -eq $axes.Count) {
        $lines += '[!] Every axis uses Simulation usages (Rudder/Brake/etc.). DirectInput can be picky with these.'
        $Causes.Add('All pedal axes use Simulation usages. Try switching them to standard axes (for example Rz for rudder, X/Y for toe brakes) in the VPC Configuration tool.')
    }
    if ($buttons -eq 0) {
        $lines += '[!] The controller reports no buttons. On some PCs DirectInput leaves such devices out of Game Controllers.'
        $Causes.Add('The pedals report no buttons. Adding one button (even unused) in the VPC Configuration tool is a known workaround, as is Reset cache for this controller afterwards.')
    }
    return $lines
}

function Invoke-ControllerDiagnosis($Row) {
    $dev = @($Row.Devices | Where-Object { $_.Status -eq 'Enabled' } | Select-Object -First 1)
    if ($dev.Count -eq 0) { $dev = @($Row.Devices | Select-Object -First 1) }
    $d = if ($dev.Count) { $dev[0] } else { $null }
    $out = [System.Collections.Generic.List[string]]::new()
    $causes = [System.Collections.Generic.List[string]]::new()
    $vp = [string]$Row.VidPid
    Set-Busy "Checking $($Row.Name)..."
    try {
        $out.Add("Controller: $($Row.Name)  ($vp)")
        if ($d) { $out.Add("Device: $($d.InstanceId)  [$($d.Status)]") } else { $out.Add('Device: not connected') }
        $out.Add("Joystick ID: $(if ($Row.Slot -gt 0) { $Row.Slot } else { 'none' })  -  $($Row.Status)")
        $out.Add('')

        # 1. DirectInput: the real "can games see it" test
        $di = Get-DirectInputVidPids -Fresh
        if ($null -eq $di) {
            $out.Add("[PROBLEM] DirectInput check failed: $($script:DiApiError)")
            if ($script:DiApiError -match 'crashed') { $causes.Add("The DirectInput check couldn't finish, so this report can't say whether games see the controller. If Game Controllers (joy.cpl) opens without crashing, DirectInput itself is working; please share this report.") }
        } else {
            $seen = @($di | Where-Object { $_ -eq $vp }).Count
            $out.Add("DirectInput (games, joy.cpl) sees $(@($di).Count) controller(s): $((@($di | Select-Object -Unique)) -join ', ')")
            if ($seen -gt 0) { $out.Add("[OK] DirectInput sees this controller.") }
            else {
                $out.Add("[PROBLEM] DirectInput does NOT see this controller.")
                $known = @($script:DiKnownAll | Where-Object { $_.VidPid -eq $vp })
                if ($known.Count) {
                    $out.Add("[!] DirectInput does know it ($($known[0].Guid) $($known[0].Name)) but reports it as NOT ATTACHED.")
                    $causes.Add("DirectInput has the controller on record but treats it as unplugged. Its saved records point at a device instance or ID that no longer matches; Reset all DirectInput data (with the controller's extra interfaces disabled) usually clears this.")
                } else {
                    $out.Add('[!] DirectInput has no record of it at all (not even as unplugged).')
                    $causes.Add('DirectInput cannot use the controller (see the checks below).')
                }
            }
        }
        $out.Add('')

        if ($d -and $d.Status -eq 'Enabled' -and $d.InstanceId -match '^HID\\') {
            # 2. Can the HID device be opened the way DirectInput opens it?
            $path = Get-HidInterfacePath $d.InstanceId
            $open = Invoke-DiHelper 'open' $path
            $parts = @(@($open) | Where-Object { $_ -like 'OPEN|*' } | Select-Object -First 1 | ForEach-Object { $_ -split '\|' })
            $q = if ($parts.Count -ge 3) { [int]$parts[1] } else { -1 }
            $rw = if ($parts.Count -ge 3) { [int]$parts[2] } else { -1 }
            $out.Add("Open test: query=$q, read/write=$rw  (0 = fine)")
            if ($q -ne 0) { $out.Add("[?] Couldn't open the device path at all (error $q).") }
            elseif ($rw -eq 32) { $out.Add('[PROBLEM] Another program has the controller open exclusively (sharing violation).'); $causes.Add('Another program holds the controller exclusively. Close the VPC Configuration tool, JoyToKey, Steam, Joystick Gremlin and similar tools, then click Reconnect controllers.') }
            elseif ($rw -eq 5) { $out.Add('[PROBLEM] Access denied when opening the controller. Something hides or blocks it (HidHide, HidGuardian or a filter driver).'); $causes.Add('The controller is blocked from normal programs (access denied).') }
            elseif ($rw -ne 0) { $out.Add("[?] Read/write open failed with error $rw.") }
            else { $out.Add('[OK] The controller can be opened normally.') }
            $capsLine = @(@($open) | Where-Object { $_ -like 'CAPS|*' } | Select-Object -First 1)
            if ($capsLine.Count) { foreach ($l in @(Get-HidCapsReport ($capsLine[0].Substring(5)) $causes)) { $out.Add($l) } }
            $out.Add('')
        }

        # 3. HidHide / HidGuardian
        $hh = 'HKLM:\SYSTEM\CurrentControlSet\Services\HidHide'
        if (Test-Path -LiteralPath $hh) {
            $active = $null
            try { $active = (Get-ItemProperty -LiteralPath "$hh\Parameters" -Name 'Active' -ErrorAction Stop).Active } catch { }
            $black = @(Get-RegMultiString "$hh\Parameters" 'BlacklistedDeviceInstancePaths')
            $hit = @($black | Where-Object { $_ -and $_ -match [regex]::Escape($vp) })
            $out.Add("HidHide is installed (hiding $(if ($active -eq 1) { 'ON' } elseif ($active -eq 0) { 'OFF' } else { 'state unknown' }), $($black.Count) device(s) on its hide list).")
            if ($hit.Count -gt 0) {
                $out.Add("[PROBLEM] This controller is on HidHide's hide list: $($hit -join '; ')")
                if ($active -ne 0) { $causes.Add('HidHide is hiding this controller. Open HidHide Configuration Client and untick it on the Devices tab, or untick "Enable device hiding".') }
            } else { $out.Add('[OK] Not on the HidHide hide list.') }
            $out.Add('')
        }
        if (Test-Path -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services\HidGuardian') {
            $out.Add('[!] HidGuardian (old ViGEm hider) is installed. It can hide controllers from games; uninstall it if you no longer use it.')
            $causes.Add('HidGuardian is installed and may be hiding the controller.')
            $out.Add('')
        }

        # 4. Filter drivers on the device, its parent and the HID class
        if ($d) {
            $ids = @([string]$d.InstanceId)
            try { $par = (Get-PnpDeviceProperty -InstanceId $d.InstanceId -KeyName 'DEVPKEY_Device_Parent' -ErrorAction Stop).Data; if ($par) { $ids += [string]$par } } catch { }
            foreach ($id in $ids) {
                foreach ($k in @('DEVPKEY_Device_UpperFilters', 'DEVPKEY_Device_LowerFilters', 'DEVPKEY_Device_Service')) {
                    try {
                        $v = @((Get-PnpDeviceProperty -InstanceId $id -KeyName $k -ErrorAction Stop).Data | Where-Object { $_ })
                        if ($v.Count) { $out.Add("$($k -replace 'DEVPKEY_Device_', '') on $id : $($v -join ', ')") }
                    } catch { }
                }
            }
        }
        $cls = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{745a17a0-74d3-11d0-b6fe-00a0c90f57da}'
        foreach ($n in @('UpperFilters', 'LowerFilters')) {
            $v = @(Get-RegMultiString $cls $n | Where-Object { $_ })
            if ($v.Count) {
                $out.Add("HID class $n : $($v -join ', ')")
                if ($v -match 'HidHide|HidGuardian|vjoy') { $causes.Add("A HID class filter ($($v -join ', ')) is installed and can hide controllers.") }
            }
        }
        $out.Add('')

        # 5. Programs known to grab or hide controllers
        $known = 'JoyToKey|VPC|VirpilConfigurator|joystick.?gremlin|Gremlin|steam|HidHide|DS4Windows|x360ce|vJoy|UCR|FreePIE|SimHub|TARGET|LGHUB|vpcSoftware'
        $procs = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -match $known } | ForEach-Object { $_.ProcessName } | Select-Object -Unique)
        if ($procs.Count) { $out.Add("Running programs that can hold or hide controllers: $($procs -join ', ')") }
        $out.Add('')

        # 6. Saved joystick IDs of every connected controller
        $saved = @(Get-SavedJoyIds)
        if ($saved.Count) {
            $out.Add('Saved joystick IDs (DirectInput):')
            foreach ($sv in $saved) {
                $mine = if ($d -and $sv.Device.InstanceId -eq $d.InstanceId) { '  <- this controller' } else { '' }
                $out.Add("  $(if ($null -ne $sv.Id) { "ID $($sv.Id + 1)" } else { 'none' })  $($sv.Device.ActualProductName) [$($sv.Device.Status)]$mine")
            }
            if ($d) {
                $myId = Get-DeviceJoyId ([string]$d.InstanceId)
                $enabledCount = @($saved | Where-Object { $_.Device.Status -eq 'Enabled' }).Count
                if ($null -ne $myId -and $myId -ge $enabledCount) {
                    $out.Add("[!] This controller has saved ID $($myId + 1) although only $enabledCount controller(s) are enabled. Lower IDs are reserved by other or unplugged devices.")
                    $causes.Insert(0, "Its saved joystick ID ($($myId + 1)) sits behind IDs reserved by unplugged or disabled devices. Click Rebuild all IDs: it clears saved IDs of devices that aren't connected and numbers the connected ones 1, 2, 3... with enabled controllers first.")
                }
                $dupe = @($saved | Where-Object { $null -ne $myId -and $_.Id -eq $myId -and $_.Device.InstanceId -ne $d.InstanceId -and $_.Device.Status -eq 'Enabled' })
                if ($dupe.Count) {
                    $out.Add("[PROBLEM] Saved ID $($myId + 1) is also used by $((@($dupe | ForEach-Object { $_.Device.ActualProductName })) -join ', '). Only one of them is shown to games.")
                    $causes.Insert(0, 'Joystick ID clash: this controller has the same saved ID as another connected controller, so DirectInput shows only one of them. Click Fix problems to give it a free ID.')
                }
            }
            $out.Add('')
        }
        $allCal = @(Get-DiCalibEntries)
        if ($allCal.Count) {
            $out.Add('All saved DirectInput IDs (every model Windows remembers):')
            foreach ($ce in $allCal) {
                $nm = Get-OemDisplayName $ce.VidPid
                $present = @($script:DeviceCache | Where-Object { $_ -and ([string]$_.VidPid).ToUpperInvariant() -eq $ce.VidPid } | Select-Object -First 1)
                $st = if ($present.Count) { "[$($present[0].Status)]" } else { '[not connected]' }
                $out.Add("  $($ce.Root) $($ce.VidPid) #$($ce.Index): $(if ($null -ne $ce.Id) { "ID $($ce.Id + 1)" } else { 'no ID' })  $nm $st")
            }
            $out.Add('')
        } else {
            $out.Add('No saved DirectInput IDs found at all.')
            $out.Add('')
        }

        # 6b. Does the ID table agree with the saved IDs?
        $align = @(Get-JoyTableAlignment $di)
        if ($align.Count) {
            $out.Add('Saved ID vs ID table vs games (enabled controllers):')
            foreach ($al in @($align | Sort-Object Slot)) {
                $ownerName = if (-not $al.SlotOwner) { 'empty' } elseif ($al.Aligned) { 'this controller' } else { "$($al.SlotOwner) $(Get-OemDisplayName $al.SlotOwner)" }
                $out.Add(("  ID {0,-3} {1,-36} table slot: {2,-40} games see it: {3}" -f $(if ($al.Slot) { $al.Slot } else { '-' }), $al.Device.ActualProductName, $ownerName, $(if ($al.Visible) { 'yes' } else { 'NO' })))
            }
            $hidden = @($align | Where-Object { -not $_.Visible })
            $visibleOk = @($align | Where-Object { $_.Visible })
            if ($hidden.Count -and @($hidden | Where-Object { $_.Aligned }).Count -eq 0) {
                $out.Add('[PROBLEM] Every controller games can''t see has an ID-table slot that is empty or holds a different controller.')
                $causes.Insert(0, "The ID table is out of step with the saved IDs: the slot for this controller's saved ID is empty or holds another controller. Click Fix problems to line the table up with the saved IDs.")
            }
            $out.Add('')
        }

        # 7. Instance GUIDs: DirectInput lists only one controller per GUID
        if ($script:DiInstances) {
            $out.Add('DirectInput instance GUIDs (controllers games see):')
            foreach ($inst in $script:DiInstances) { $out.Add("  $($inst.Guid)  $($inst.VidPid)  $($inst.Name)") }
        }
        $vpcModels = @(@($vp) + @($script:DeviceCache | Where-Object { $_ -and $_.IsGameController -and $_.Status -eq 'Enabled' } | ForEach-Object { ([string]$_.VidPid).ToUpperInvariant() }) | Where-Object { $_ } | Select-Object -Unique)
        $out.Add('Saved DirectInput records for the enabled controllers:')
        foreach ($m in $vpcModels) {
            $recs = @(Get-DiModelRecords $m)
            if ($recs.Count -eq 0) { $out.Add("  $m : (none)"); continue }
            foreach ($rc in $recs) { $out.Add("  $m  $($rc.Where)  $($rc.Name) = $($rc.Value)") }
        }
        # Is THIS interface the one DirectInput registered for the model, or another interface of the same device?
        if ($d) {
            $myTail = ([string]$d.InstanceId -split '\\')[-1].ToUpperInvariant()
            $regTails = @(Get-DiModelRecords $vp | Where-Object { $_.Where -eq 'DeviceInstances' } | ForEach-Object { ([string]$_.Name).ToUpperInvariant() })
            $script:PnpIfaceCache = $null
            $others = @(Get-OtherActiveInterfaces $vp @([string]$d.InstanceId))
            $allIf = @(Get-PnpDevice -ErrorAction SilentlyContinue | Where-Object { $_.Present -and $_.InstanceId -like 'HID\*' -and $_.InstanceId.ToUpperInvariant().Contains($vp) -and $_.InstanceId -ne $d.InstanceId })
            if ($allIf.Count) {
                $out.Add("Other HID interfaces of this device:")
                foreach ($o in $allIf) {
                    $tail = ($o.InstanceId -split '\\')[-1].ToUpperInvariant()
                    $mark = if ($regTails -contains $tail) { '  <- registered with DirectInput for this model' } else { '' }
                    $out.Add("  $($o.FriendlyName) [$($o.Status)]  $($o.InstanceId)$mark")
                }
            }
            if ($regTails.Count -and $regTails -notcontains $myTail) {
                $wrong = @($allIf | Where-Object { $regTails -contains (($_.InstanceId -split '\\')[-1].ToUpperInvariant()) })
                if ($wrong.Count) {
                    $out.Add("[PROBLEM] DirectInput registered another interface of this device ($($wrong[0].InstanceId)) instead of its joystick interface.")
                    $causes.Insert(0, "Two HID interfaces of this device share its VID/PID, and DirectInput registered the other one ($($wrong[0].FriendlyName)) instead of the joystick. Disable that interface (Devices tab: tick Show all USB HID devices, select it, click Disable), then click Reconnect controllers. If the device loses a feature (lights, display), re-enable it.")
                } else {
                    $out.Add("[!] DirectInput's record for this model lists instance(s) $($regTails -join ', '), not this one ($myTail).")
                }
            }
            $out.Add('')
        }
        $gc = @(Get-DiGuidClashes)
        foreach ($g in $gc) {
            $who = (@($g.Records | ForEach-Object { "$($_.VidPid) $($_.Where)\$($_.Name)" }) -join '; ')
            $out.Add("[PROBLEM] The same GUID $($g.Guid) is saved for different controllers: $who")
            if (@($g.Records | Where-Object { $_.VidPid -eq $vp }).Count) {
                $causes.Insert(0, "GUID clash: this controller's saved DirectInput GUID is also saved for another connected controller, so DirectInput shows only one of them. Click Fix problems to give it a new one.")
            }
        }
        $out.Add('')

        # 8. DirectInput's per-model settings
        foreach ($loc in @("HKCU:\$($script:JoyPropsBase)\Joystick\OEM\$vp", "HKLM:\$($script:JoyPropsBase)\Joystick\OEM\$vp", "HKCU:\$($script:JoyPropsBase)\DirectInput\$vp")) {
            if (-not (Test-Path -LiteralPath $loc)) { continue }
            $p = Get-ItemProperty -LiteralPath $loc
            $vals = @($p.PSObject.Properties | Where-Object { $_.Name -notmatch '^PS' } | ForEach-Object {
                $val = if ($_.Value -is [byte[]]) { ($_.Value | ForEach-Object { $_.ToString('X2') }) -join ' ' } else { [string]$_.Value }
                "$($_.Name)=$val"
            })
            $subs = @(Get-ChildItem -LiteralPath $loc -ErrorAction SilentlyContinue | ForEach-Object { $_.PSChildName })
            $out.Add("$($loc -replace 'System\\CurrentControlSet\\Control\\MediaProperties\\PrivateProperties', '...'): $($vals -join '; ')$(if ($subs.Count) { "  [subkeys: $($subs -join ', ')]" })")
        }
    } finally { Clear-Busy 'Check finished.' }

    $diVisible = ($null -ne $di -and @($di | Where-Object { $_ -eq $vp }).Count -gt 0)
    if ($diVisible -and $causes.Count) {
        $out.Insert(0, '(The [!] / [PROBLEM] notes below are informational: games can already see this controller.)')
        $causes.Clear()
    }
    $summary = if ($causes.Count) { "Likely cause:`n- $($causes -join "`n- ")" }
               elseif ($diVisible) { 'No problem: games can see this controller through DirectInput, and it should be listed in Game Controllers (joy.cpl).' }
               else { "No known blocker was found. Try Reset cache for this controller, then Rebuild all IDs. If it still fails, copy this report and share it." }
    Write-Log "Diagnosis for $($Row.Name): $($summary -replace "`n", ' ')"
    $out.Insert(0, '')
    $out.Insert(0, $summary)
    Show-DiagnosisWindow "Why can't games see $($Row.Name)?" ($out -join "`r`n")
}

function Show-DiagnosisWindow([string]$Title, [string]$Text) {
    $f = New-Object System.Windows.Forms.Form
    $f.Text = $Title; $f.Size = UiSz 860 560; $f.StartPosition = 'CenterParent'; $f.Font = $script:UI.Font
    $f.MinimizeBox = $false; $f.ShowInTaskbar = $false
    $tb = New-Object System.Windows.Forms.TextBox
    $tb.Multiline = $true; $tb.ReadOnly = $true; $tb.ScrollBars = 'Both'; $tb.WordWrap = $true
    $tb.Font = New-Object System.Drawing.Font('Consolas', 9); $tb.BackColor = [System.Drawing.Color]::White
    $tb.Location = UiPt 12 12; $tb.Size = UiSz 820 450; $tb.Anchor = 'Top,Bottom,Left,Right'; $tb.Text = $Text
    $copy = New-UiButton 'Copy report' 616 472 110 30 'Bottom,Right'
    $copy.Add_Click({ [System.Windows.Forms.Clipboard]::SetText($this.FindForm().Controls[0].Text) })
    $close = New-UiButton 'Close' 732 472 100 30 'Bottom,Right' $true
    $close.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $f.AcceptButton = $close; $f.CancelButton = $close
    $f.Controls.AddRange(@($tb, $copy, $close))
    [void]$f.ShowDialog($script:UI.Form)
    $f.Dispose()
}

# ---------- Joystick IDs tab ----------
function Fill-JoyIdList {
    $ui = $script:UI
    if (-not $ui -or -not $ui.Ready -or -not $ui.IdList) { return }
    if ($null -eq $script:DeviceCache) {
        $ui.IdProblems.Text = 'Looking for controllers...'
        return
    }
    $rows = @(Get-JoyIdRows)
    $ui.IdRows = $rows
    $keep = -1
    if ($ui.IdList.SelectedIndices.Count -gt 0) { $keep = $ui.IdList.SelectedIndices[0] }
    $lv = $ui.IdList
    $lv.BeginUpdate()
    try {
        $lv.Items.Clear()
        foreach ($r in $rows) {
            if ($r.Kind -eq 'Empty' -and -not $ui.IdShowEmpty.Checked) { continue }
            $idText = if ($r.Slot -gt 0) { [string]$r.Slot } else { '-' }
            $it = New-Object System.Windows.Forms.ListViewItem($idText)
            [void]$it.SubItems.Add($r.Status)
            [void]$it.SubItems.Add([string]$r.Name)
            [void]$it.SubItems.Add(($r.VidPid -replace '^VID_', '' -replace '&PID_', ':'))
            [void]$it.SubItems.Add([string]$r.Sees)
            [void]$it.SubItems.Add([string]$r.Users)
            $it.UseItemStyleForSubItems = $false
            $it.Tag = $r
            switch ($r.Kind) {
                'OK'        { $it.SubItems[1].ForeColor = $script:Theme.Ok }
                'Broken'    { $it.SubItems[1].ForeColor = $script:Theme.Bad }
                'Missing'   { $it.SubItems[1].ForeColor = $script:Theme.Bad }
                'Clash'     { $it.SubItems[1].ForeColor = $script:Theme.Bad }
                'NoIdOk'    { $it.SubItems[1].ForeColor = $script:Theme.Ok }
                'Duplicate' { $it.SubItems[1].ForeColor = $script:Theme.Warn }
                'Stale'     { $it.SubItems[1].ForeColor = $script:Theme.Warn }
                'Partial'   { $it.SubItems[1].ForeColor = $script:Theme.Warn }
                default     { $it.SubItems[1].ForeColor = $script:Theme.Muted }
            }
            [void]$lv.Items.Add($it)
        }
        if ($keep -ge 0 -and $keep -lt $lv.Items.Count) { $lv.Items[$keep].Selected = $true }
    } finally { $lv.EndUpdate() }

    $bad = @($rows | Where-Object { $_.Kind -in @('Broken', 'Missing', 'Clash') })
    $warn = @($rows | Where-Object { $_.Kind -in @('Stale', 'Duplicate') })
    $res = @($rows | Where-Object { $_.Kind -eq 'Reserved' })
    $lines = @()
    if ($script:SlotCache.Count -eq 0) { $lines += "Windows' joystick check couldn't run, so IDs are listed without testing them." }
    if ($script:DiApiError) { $lines += "DirectInput check failed: $($script:DiApiError)." }
    $badNames = (@($bad | ForEach-Object { $_.Name }) | Select-Object -Unique) -join ', '
    $clashRows = @($bad | Where-Object { $_.Kind -eq 'Clash' })
    if ($clashRows.Count -gt 0) { $lines += "$((@($clashRows | ForEach-Object { $_.Name })) -join ', ') can't be seen by games because another connected controller has the same saved joystick ID. Click Fix problems to give it a free ID." }
    elseif (@($bad | Where-Object { $_.Kind -eq 'Broken' }).Count -gt 0) { $lines += "Controller(s) with a broken ID: $badNames. Click Fix problems." }
    elseif ($bad.Count -gt 0) { $lines += "Games can't see: $badNames. Click Fix problems (it closes tools such as JoyToKey and the VPC software, reconnects the controller, then reopens your profile's apps). If that doesn't help, click Diagnose." }
    $noid = @($rows | Where-Object { $_.Kind -eq 'NoIdOk' })
    if ($noid.Count -gt 0) { $lines += "$((@($noid | ForEach-Object { $_.Name })) -join ', ') can be seen by games but has no joy.cpl ID yet. Opening Game Controllers usually assigns one." }
    if ($warn.Count -gt 0) { $lines += "$($warn.Count) leftover ID(s) for controllers that aren't connected or are listed twice. Fix problems clears them." }
    if ($res.Count -gt 0) { $lines += "$($res.Count) ID(s) belong to controllers a profile has disabled, so they can't be tested now. Activate the profile that uses them to check them." }
    if ($lines.Count -eq 0) { $lines += 'No problems found. Every connected controller has a working ID.' }
    $ui.IdProblems.Text = $lines -join "`n"
    $ui.IdProblems.ForeColor = if ($bad.Count -gt 0) { $script:Theme.Bad } elseif ($warn.Count -gt 0) { $script:Theme.Warn } else { $script:Theme.Ok }
    $ui.BtnIdFix.Enabled = ($bad.Count + $warn.Count) -gt 0
    Update-JoyIdButtons
}

function Get-SelectedJoyIdRow {
    $ui = $script:UI
    if (-not $ui -or $ui.IdList.SelectedItems.Count -eq 0) { return $null }
    return $ui.IdList.SelectedItems[0].Tag
}

function Update-JoyIdButtons {
    $ui = $script:UI
    $r = Get-SelectedJoyIdRow
    $hasEntry = ($r -and $r.Slot -gt 0 -and $r.VidPid)
    $canMove = ($hasEntry -or ($r -and @($r.Devices).Count -gt 0))
    $ui.BtnIdMove.Enabled = [bool]$canMove
    $ui.IdMoveTo.Enabled = [bool]$canMove
    $ui.BtnIdClear.Enabled = [bool]$hasEntry
    $ui.BtnIdReset.Enabled = [bool]($r -and $r.VidPid)
    $ui.BtnIdDiag.Enabled = [bool]($r -and $r.VidPid)
}

# Re-reads devices, then the table (the table alone is cheap; a full rescan catches plug/unplug changes)
function Refresh-JoyIds([bool]$Rescan = $true) {
    if ($Rescan) { Request-DeviceScan $false } else { Fill-JoyIdList }
}

# Runs a repair, then rescans so the list shows the result
function Invoke-JoyIdAction([scriptblock]$Action) {
    if ($script:UI.ScanRunning) {
        [void][System.Windows.Forms.MessageBox]::Show('A device scan is still running. Try again in a moment.', $script:AppName)
        return
    }
    try { & $Action } catch {
        Write-Log "Joystick IDs action failed: $($_.Exception.Message)"
        [void][System.Windows.Forms.MessageBox]::Show("That didn't work: $($_.Exception.Message)", "$($script:AppName) - Joystick IDs")
    }
    Refresh-JoyIds $true
}

# ---------- USB Ports tab ----------
function Get-UsbNodeName($N) {
    $name = if ($N.Friendly) { $N.Friendly } elseif ($N.Desc) { $N.Desc } else { $N.Id }
    return ($name -replace '^@[^;]+;', '')
}

function Test-UsbHub($N) {
    return ($N.Id -match '^USB\\ROOT_HUB' -or $N.Service -match '^(usbhub|usbhub3|USBHUB3)$' -or (Get-UsbNodeName $N) -match '(?i)\bhub\b')
}

function Get-UsbPortText($N) {
    if ($N.Location -match 'Port_#0*(\d+)\.Hub_#0*(\d+)') { return "port $($Matches[1])" }
    return ''
}

# Builds the USB part of the device tree: @{ Nodes = id -> node; Kids = id -> [ids]; Roots = [host controller ids] }
function Get-UsbTree {
    $all = @([DevTree]::Walk())
    $byId = @{}
    $kids = @{}
    foreach ($n in $all) {
        $byId[$n.Id] = $n
        if ($n.ParentId) {
            if (-not $kids.ContainsKey($n.ParentId)) { $kids[$n.ParentId] = [System.Collections.Generic.List[string]]::new() }
            $kids[$n.ParentId].Add($n.Id)
        }
    }
    $roots = @($all | Where-Object { $_.Id -match '^USB\\ROOT_HUB' } | ForEach-Object { $_.ParentId } | Where-Object { $_ } | Select-Object -Unique)
    return @{ Nodes = $byId; Kids = $kids; Roots = $roots }
}

function Get-GameControllerIdSet {
    $set = @{}
    foreach ($g in @($script:DeviceCache | Where-Object { $_ -and $_.IsGameController })) { $set[([string]$g.InstanceId).ToUpperInvariant()] = $g }
    return $set
}

# True if the node or anything below it is a game controller
function Test-UsbBranchHasGame([hashtable]$Tree, [string]$Id, [hashtable]$Games, [hashtable]$Memo) {
    if ($Memo.ContainsKey($Id)) { return $Memo[$Id] }
    $hit = $Games.ContainsKey($Id.ToUpperInvariant())
    if (-not $hit -and $Tree.Kids.ContainsKey($Id)) {
        foreach ($k in $Tree.Kids[$Id]) { if (Test-UsbBranchHasGame $Tree $k $Games $Memo) { $hit = $true; break } }
    }
    $Memo[$Id] = $hit
    return $hit
}

# Counts USB devices (not hubs, not interfaces) below a node
function Get-UsbDeviceCount([hashtable]$Tree, [string]$Id) {
    $count = 0
    if (-not $Tree.Kids.ContainsKey($Id)) { return 0 }
    foreach ($k in $Tree.Kids[$Id]) {
        $n = $Tree.Nodes[$k]
        if ($n.Id -like 'USB\*' -and $n.Id -notmatch '&MI_[0-9A-F]{2}\\' -and -not (Test-UsbHub $n)) { $count++ }
        if ($n.Id -like 'USB\*') { $count += Get-UsbDeviceCount $Tree $k }
    }
    return $count
}

function Fill-UsbTree {
    $ui = $script:UI
    if (-not $ui -or -not $ui.UsbTree) { return }
    if (-not $script:UsbTreeOk) { $ui.UsbSummary.Text = "The USB tree couldn't be loaded: $($script:UsbTreeError)"; return }
    Set-Busy 'Reading the USB tree...'
    try {
        $tree = Get-UsbTree
        $games = Get-GameControllerIdSet
        $memo = @{}
        $onlyGames = $ui.UsbOnlyGames.Checked
        $details = $ui.UsbDetails.Checked
        $tv = $ui.UsbTree
        $tv.BeginUpdate()
        $tv.Nodes.Clear()
        $lines = [System.Collections.Generic.List[string]]::new()
        $script:UsbTreeText = [System.Collections.Generic.List[string]]::new()
        $script:UsbPaths = @{}

        $addNode = $null
        $addNode = {
            param($ParentNodes, [string]$Id, [string[]]$Path, [int]$Indent)
            $n = $tree.Nodes[$Id]
            $isGame = $games.ContainsKey($Id.ToUpperInvariant())
            $isHub = Test-UsbHub $n
            $isUsb = $Id -like 'USB\*'
            $isHid = $Id -like 'HID\*'
            $isIface = ($Id -match '&MI_[0-9A-F]{2}\\')
            $hasGame = Test-UsbBranchHasGame $tree $Id $games $memo
            if ($onlyGames -and -not $hasGame) { return }
            $show = $isGame -or $isHub -or ($isUsb -and (-not $isIface -or $details -or $hasGame)) -or ($details -and ($isHid -or $isUsb))
            $name = Get-UsbNodeName $n
            $port = Get-UsbPortText $n
            $label = $name
            if ($isHub -and $Id -notmatch '^USB\\ROOT_HUB') {
                $c = Get-UsbDeviceCount $tree $Id
                $label = "[HUB] $name  ($c device(s) below)"
            } elseif ($Id -match '^USB\\ROOT_HUB') {
                $label = "[ROOT HUB] $name"
            } elseif ($isGame) {
                $g = $games[$Id.ToUpperInvariant()]
                $label = "[GAME CONTROLLER] $($g.ActualProductName)$(if ($g.Status -ne 'Enabled') { '  (disabled)' })"
            }
            if ($port) { $label += "   - $port" }
            if ($n.Problem -gt 0 -and $n.Problem -ne 22) { $label += "   ! problem code $($n.Problem)" }
            $here = $ParentNodes
            $newPath = $Path
            if ($show) {
                $tn = New-Object System.Windows.Forms.TreeNode($label)
                $tn.Tag = $Id
                $tn.ToolTipText = "$Id`n$($n.Location)"
                if ($isGame) { $tn.ForeColor = $script:Theme.Accent; $tn.BackColor = $script:Theme.AccentBg }
                elseif ($isHub) { $tn.ForeColor = [System.Drawing.Color]::FromArgb(120, 80, 0) }
                elseif ($n.Problem -eq 22) { $tn.ForeColor = $script:Theme.Muted }
                [void]$ParentNodes.Add($tn)
                if ($hasGame) { $tn.Expand() }
                $here = $tn.Nodes
                $script:UsbTreeText.Add((' ' * ($Indent * 2)) + $label)
                $step = if ($isGame) { $null } elseif ($isHub -or ($isUsb -and -not $isIface)) { "$name$(if ($port) { " ($port)" })" } else { $null }
                if ($step) { $newPath = @($Path) + @($step) }
                if ($isGame) { $script:UsbPaths[$Id.ToUpperInvariant()] = @($Path) }
                $Indent++
            } elseif ($isGame) {
                $script:UsbPaths[$Id.ToUpperInvariant()] = @($Path)
            }
            if ($tree.Kids.ContainsKey($Id)) {
                foreach ($k in $tree.Kids[$Id]) { & $addNode $here $k $newPath $Indent }
            }
        }

        $ctlNo = 0
        foreach ($r in $tree.Roots) {
            $ctlNo++
            $rn = $tree.Nodes[$r]
            $hasGame = Test-UsbBranchHasGame $tree $r $games $memo
            if ($onlyGames -and -not $hasGame) { continue }
            $devCount = Get-UsbDeviceCount $tree $r
            $label = "[USB CONTROLLER $ctlNo] $(Get-UsbNodeName $rn)  ($devCount USB device(s))"
            $tn = New-Object System.Windows.Forms.TreeNode($label)
            $tn.Tag = $r; $tn.ForeColor = $script:Theme.Header
            [void]$tv.Nodes.Add($tn)
            $tn.Expand()
            $script:UsbTreeText.Add($label)
            foreach ($k in @($tree.Kids[$r])) { & $addNode $tn.Nodes $k @("USB controller $ctlNo") 1 }
        }
        $tv.EndUpdate()

        # Summary: where each game controller is plugged in
        foreach ($g in @($script:DeviceCache | Where-Object { $_ -and $_.IsGameController } | Sort-Object ActualProductName)) {
            $p = $script:UsbPaths[([string]$g.InstanceId).ToUpperInvariant()]
            if ($null -eq $p) { $lines.Add("$($g.ActualProductName): not found in the USB tree (not connected?)"); continue }
            $hubs = @($p | Where-Object { $_ -match '(?i)hub' -and $_ -notmatch '(?i)root hub' })
            $note = if ($hubs.Count) { "  [through $($hubs.Count) hub(s)]" } else { '  [direct]' }
            $lines.Add("$($g.ActualProductName)$(if ($g.Status -ne 'Enabled') { ' (disabled)' }): $($p -join ' > ')$note")
        }
        $total = 0; foreach ($r in $tree.Roots) { $total += Get-UsbDeviceCount $tree $r }
        $lines.Insert(0, "$($tree.Roots.Count) USB controller(s), $total USB device(s) connected in total.")
        # Per controller: how busy it is and which game controllers sit on it (pick a quiet one for problem devices)
        $ctl = 0
        $perCtl = @()
        foreach ($r in $tree.Roots) {
            $ctl++
            $cnt = Get-UsbDeviceCount $tree $r
            $onIt = @($script:DeviceCache | Where-Object { $_ -and $_.IsGameController -and $script:UsbPaths[([string]$_.InstanceId).ToUpperInvariant()] -and $script:UsbPaths[([string]$_.InstanceId).ToUpperInvariant()][0] -eq "USB controller $ctl" } | ForEach-Object { $_.ActualProductName })
            $busy = if ($cnt -ge 12) { '  << busy' } elseif ($cnt -le 2) { '  << quiet: good for a problem device' } else { '' }
            $perCtl += "  USB controller $($ctl): $cnt device(s)$(if ($onIt.Count) { "; game controllers: $($onIt -join ', ')" })$busy"
        }
        $lines.Insert(1, ($perCtl -join "`r`n"))
        $lines.Insert(2, '')
        $ui.UsbSummary.Text = $lines -join "`r`n"
        Write-Log "USB tree read: $($tree.Roots.Count) controller(s), $total device(s)." 'Debug'
    } catch {
        $ui.UsbSummary.Text = "Couldn't read the USB tree: $($_.Exception.Message)"
        Write-Log "USB tree error: $($_.Exception.Message)"
    } finally {
        try { $ui.UsbTree.EndUpdate() } catch { }
        Clear-Busy 'USB tree updated.'
    }
}

# ---------- Log tab ----------
function Refresh-LogView {
    $ui = $script:UI
    if (-not $ui -or -not $ui.LogBox) { return }
    $text = ''
    if (Test-Path -LiteralPath $script:LogPath) {
        try { $text = (Get-Content -LiteralPath $script:LogPath -Tail 500 -ErrorAction Stop) -join "`r`n" } catch { $text = "Couldn't read the log: $($_.Exception.Message)" }
    } else { $text = '(The log is empty.)' }
    if ($ui.LogBox.Text -ne $text) {
        $ui.LogBox.Text = $text
        $ui.LogBox.SelectionStart = $ui.LogBox.TextLength
        $ui.LogBox.ScrollToCaret()
    }
}

# ---------- Running-process picker (for triggers and apps to close) ----------
function Show-ProcessPicker([string]$Title) {
    Set-Busy 'Listing running programs...'
    $rows = @()
    try {
        $seen = @{}
        foreach ($proc in [System.Diagnostics.Process]::GetProcesses()) {
            try {
                if ($proc.Id -le 4 -or $seen.ContainsKey($proc.ProcessName)) { continue }
                $path = $null
                try { $path = $proc.MainModule.FileName } catch { }
                if (-not $path -or $path -like "$env:SystemRoot\*") { continue }
                $seen[$proc.ProcessName] = $true
                $rows += [pscustomobject]@{ Name = $proc.ProcessName; Title = [string]$proc.MainWindowTitle; Path = $path }
            } catch { } finally { $proc.Dispose() }
        }
    } finally { Clear-Busy }
    $rows = @($rows | Sort-Object @{ Expression = { if ($_.Title) { 0 } else { 1 } } }, Name)

    $f = New-Object System.Windows.Forms.Form
    $f.Text = $Title
    $f.Size = UiSz 760 520
    $f.StartPosition = 'CenterParent'
    $f.MinimizeBox = $false
    $f.ShowInTaskbar = $false
    $f.Font = $script:UI.Font
    $lbl = New-UiLabel 'Programs with a window are listed first. Tick one or more, then click Add.' 12 12 720
    $txt = New-Object System.Windows.Forms.TextBox
    $txt.Location = UiPt 12 36; $txt.Size = UiSz 720 24; $txt.Anchor = 'Top,Left,Right'
    $lv = New-UiListView 12 66 720 360 @('Program', 160, 'Window title', 220, 'Path', 320) $true
    $ok = New-UiButton 'Add' 532 438 100 30 'Bottom,Right' $true
    $ok.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $cancel = New-UiButton 'Cancel' 640 438 92 30 'Bottom,Right'
    $cancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $f.AcceptButton = $ok; $f.CancelButton = $cancel
    $f.Controls.AddRange(@($lbl, $txt, $lv, $ok, $cancel))

    $fill = {
        $lv.BeginUpdate(); $lv.Items.Clear()
        foreach ($r in $rows) {
            if ($txt.Text -and ("$($r.Name) $($r.Title) $($r.Path)" -notlike "*$($txt.Text)*")) { continue }
            $it = New-Object System.Windows.Forms.ListViewItem([string]$r.Name)
            [void]$it.SubItems.Add([string]$r.Title); [void]$it.SubItems.Add([string]$r.Path)
            $it.Tag = $r.Path
            [void]$lv.Items.Add($it)
        }
        $lv.EndUpdate()
    }
    & $fill
    $txt.Add_TextChanged({ & $fill })
    $picked = @()
    if ($f.ShowDialog($script:UI.Form) -eq [System.Windows.Forms.DialogResult]::OK) {
        $picked = @($lv.CheckedItems | ForEach-Object { [string]$_.Tag })
        if ($picked.Count -eq 0 -and $lv.SelectedItems.Count -gt 0) { $picked = @([string]$lv.SelectedItems[0].Tag) }
    }
    $f.Dispose()
    return $picked
}

# Adds paths to one of a profile's lists (TriggerExes / SecondaryExes / Perf.CloseApps) and saves
function Add-ProfilePaths([string]$Which, [string[]]$Paths) {
    $p = $script:UI.EditorProfile
    if (-not $p -or -not $Paths -or $Paths.Count -eq 0) { return }
    $current = switch ($Which) { 'Trig' { @($p.TriggerExes) } 'Sec' { @($p.SecondaryExes) } 'Close' { @($p.Perf.CloseApps) } }
    $set = [System.Collections.Generic.List[string]]::new()
    foreach ($x in $current) { if ($x -and -not ($set -contains $x)) { $set.Add([string]$x) } }
    foreach ($x in $Paths) { if ($x -and -not ($set -contains $x)) { $set.Add([string]$x) } }
    switch ($Which) {
        'Trig'  { $p.TriggerExes = @($set); Fill-PathList $script:UI.TrigList $p.TriggerExes }
        'Sec'   { $p.SecondaryExes = @($set); Fill-PathList $script:UI.SecList $p.SecondaryExes }
        'Close' { $p.Perf.CloseApps = @($set); Fill-PathList $script:UI.CloseList $p.Perf.CloseApps }
    }
    Save-Config
    Rebuild-ContextMenu
    $script:UI.ProfileSub.Text = Get-ProfileSubtitle $p
    Write-Log "Updated '$($p.Name)' ($Which): $($Paths -join ', ')."
}

function Remove-ProfilePaths([string]$Which, $ListBox) {
    $p = $script:UI.EditorProfile
    if (-not $p -or $ListBox.SelectedItems.Count -eq 0) { return }
    $remove = @($ListBox.SelectedItems | ForEach-Object { [string]$_ })
    switch ($Which) {
        'Trig'  { $p.TriggerExes = @($p.TriggerExes | Where-Object { $remove -notcontains $_ }); Fill-PathList $ListBox $p.TriggerExes }
        'Sec'   { $p.SecondaryExes = @($p.SecondaryExes | Where-Object { $remove -notcontains $_ }); Fill-PathList $ListBox $p.SecondaryExes }
        'Close' { $p.Perf.CloseApps = @($p.Perf.CloseApps | Where-Object { $remove -notcontains $_ }); Fill-PathList $ListBox $p.Perf.CloseApps }
    }
    Save-Config
    Rebuild-ContextMenu
    $script:UI.ProfileSub.Text = Get-ProfileSubtitle $p
}

# One column of the Triggers & Apps page: group box, list, and buttons
function New-PathGroup([string]$Title, [string]$Hint, [string]$Which) {
    $gb = New-Object System.Windows.Forms.GroupBox
    $gb.Text = $Title; $gb.Dock = 'Fill'; $gb.Padding = New-Object System.Windows.Forms.Padding(8)
    $hintLabel = New-Object System.Windows.Forms.Label
    $hintLabel.Text = $Hint; $hintLabel.Dock = 'Top'; $hintLabel.Height = 36; $hintLabel.ForeColor = $script:Theme.Muted
    $lb = New-Object System.Windows.Forms.ListBox
    $lb.Dock = 'Fill'; $lb.SelectionMode = 'MultiExtended'; $lb.HorizontalScrollbar = $true; $lb.IntegralHeight = $false
    $flow = New-Object System.Windows.Forms.FlowLayoutPanel
    $flow.Dock = 'Bottom'; $flow.Height = 76; $flow.Padding = New-Object System.Windows.Forms.Padding(0, 6, 0, 0)
    $bFile = New-UiButton 'Add .exe...' 0 0 96 28
    $bRun = New-UiButton 'Add running...' 0 0 104 28
    $bRem = New-UiButton 'Remove' 0 0 76 28
    $bFile.Tag = $Which; $bRun.Tag = $Which; $bRem.Tag = $Which
    if ($script:UI.Tip) {
        $what = switch ($Which) { 'Trig' { 'trigger program' } 'Sec' { 'companion app' } default { 'program to close' } }
        $script:UI.Tip.SetToolTip($bFile, "Pick a $what from its .exe file.")
        $script:UI.Tip.SetToolTip($bRun, "Pick a $what from the programs running right now.")
        $script:UI.Tip.SetToolTip($bRem, 'Removes the selected entries from this list.')
        $script:UI.Tip.SetToolTip($lb, $Hint)
    }
    $flow.Controls.AddRange(@($bFile, $bRun, $bRem))
    $gb.Controls.Add($lb); $gb.Controls.Add($flow); $gb.Controls.Add($hintLabel)
    $lb.BringToFront()

    $bFile.Add_Click({
        param($s, $e)
        $files = Select-MultipleExes 'Select program(s)'
        if ($files.Count -gt 0) { Add-ProfilePaths ([string]$s.Tag) $files }
    })
    $bRun.Add_Click({
        param($s, $e)
        $files = Show-ProcessPicker 'Add a running program'
        if ($files.Count -gt 0) { Add-ProfilePaths ([string]$s.Tag) $files }
    })
    $bRem.Add_Click({
        param($s, $e)
        $lb = switch ([string]$s.Tag) { 'Trig' { $script:UI.TrigList } 'Sec' { $script:UI.SecList } 'Close' { $script:UI.CloseList } }
        Remove-ProfilePaths ([string]$s.Tag) $lb
    })
    return @{ Group = $gb; List = $lb; Flow = $flow }
}

# ---------- Dashboard tab ----------
function New-DashCard([System.Windows.Forms.Control]$Parent, [string]$Title, [int]$X, [int]$Y, [int]$W, [int]$H) {
    $p = New-Object System.Windows.Forms.Panel
    $p.Location = UiPt $X $Y; $p.Size = UiSz $W $H; $p.BackColor = [System.Drawing.Color]::White; $p.BorderStyle = 'FixedSingle'
    $bar = New-Object System.Windows.Forms.Panel
    $bar.Location = UiPt 0 0; $bar.Size = UiSz 4 $H; $bar.BackColor = $script:Theme.Muted
    $t = New-UiLabel $Title.ToUpper() 14 8 ($W - 20) 16
    $t.ForeColor = $script:Theme.Muted; $t.Font = $script:UI.FontSmall
    $v = New-UiLabel '' 13 24 ($W - 20) 28
    $v.Font = $script:UI.FontH2; $v.AutoEllipsis = $true
    $sb = New-UiLabel '' 14 54 ($W - 20) ($H - 58)
    $sb.ForeColor = $script:Theme.Muted; $sb.Font = $script:UI.FontSmall
    $p.Controls.AddRange(@($bar, $t, $v, $sb))
    $Parent.Controls.Add($p)
    return @{ Panel = $p; Bar = $bar; Value = $v; Sub = $sb }
}

function Set-DashCard($Card, [string]$Value, [string]$Sub, [System.Drawing.Color]$Color) {
    if ($Card.Value.Text -ne $Value) { $Card.Value.Text = $Value }
    if ($Card.Sub.Text -ne $Sub) { $Card.Sub.Text = $Sub }
    $Card.Bar.BackColor = $Color
    $Card.Value.ForeColor = if ($Color -eq $script:Theme.Muted) { [System.Drawing.Color]::FromArgb(25, 30, 40) } else { $Color }
}

# Names of every running process (lower case), for "trigger running" checks
function Get-RunningProcessSet {
    $set = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($p in [System.Diagnostics.Process]::GetProcesses()) {
        try { [void]$set.Add($p.ProcessName) } catch { } finally { $p.Dispose() }
    }
    return ,$set
}

function Fill-DashProfileCombo {
    $ui = $script:UI
    $prev = [string]$ui.DashProfile.SelectedItem
    $ui.DashProfile.Items.Clear()
    foreach ($p in $script:Profiles) { [void]$ui.DashProfile.Items.Add([string]$p.Name) }
    $want = if ($script:ManualOverrideName) { $script:ManualOverrideName } elseif ($script:ActiveProfileName) { $script:ActiveProfileName } else { $prev }
    $idx = if ($want) { $ui.DashProfile.Items.IndexOf($want) } else { -1 }
    if ($idx -lt 0 -and $ui.DashProfile.Items.Count -gt 0) { $idx = 0 }
    $ui.DashProfile.SelectedIndex = $idx
}

function Update-DashActivateButton {
    $ui = $script:UI
    $name = [string]$ui.DashProfile.SelectedItem
    $ui.BtnDashActivate.Enabled = [bool]$name
    $ui.BtnDashActivate.Text = if ($name -and $script:ManualOverrideName -eq $name) { 'Release manual override' } else { 'Activate (manual)' }
    $ui.BtnDashPause.Text = if ($script:IsPaused) { 'Resume poller' } else { 'Pause poller' }
}

function Update-Dashboard {
    $ui = $script:UI
    if (-not $ui -or -not $ui.Ready -or -not $ui.DashProfiles) { return }
    $now = Get-Date
    $running = Get-RunningProcessSet
    $T = $script:Theme

    # ----- Profile card -----
    if ($script:IsPaused) {
        $val = if ($script:ActiveProfileName) { $script:ActiveProfileName } else { 'Idle' }
        Set-DashCard $ui.CardProfile $val "Poller paused - profiles won't switch automatically.`nSession: $($script:SessionSwitches) switch(es) since $($script:SessionStart.ToString('HH:mm'))" $T.Warn
    } elseif ($script:ActiveProfileName) {
        $how = if ($script:ManualOverrideName) { 'Manual override' } else {
            $p = $script:Profiles | Where-Object { $_.Name -eq $script:ActiveProfileName } | Select-Object -First 1
            $hit = @(Get-ProcessNamesFromPaths $p.TriggerExes | Where-Object { $running.Contains($_) })
            if ($hit.Count -gt 0) { "Triggered by $($hit[0]).exe" } else { 'Automatic' }
        }
        $since = if ($script:ActiveSince) { Format-Duration ($now - $script:ActiveSince).TotalSeconds } else { '' }
        Set-DashCard $ui.CardProfile $script:ActiveProfileName "$how - active for $since`nSession: $($script:SessionSwitches) switch(es) since $($script:SessionStart.ToString('HH:mm'))" $(if ($script:ManualOverrideName) { $T.Accent } else { $T.Ok })
    } else {
        Set-DashCard $ui.CardProfile 'Idle' "No trigger program is running.`nSession: $($script:SessionSwitches) switch(es) since $($script:SessionStart.ToString('HH:mm'))" $T.Muted
    }

    # ----- Controllers card -----
    $managed = @(Get-AllManagedDeviceIds)
    if ($null -eq $script:DeviceCache) {
        Set-DashCard $ui.CardCtl "$($managed.Count) managed" "Not scanned yet. Click Rescan devices." $T.Muted
    } else {
        $games = @($script:DeviceCache | Where-Object { $_ -and $_.IsGameController })
        $enabled = @($games | Where-Object { $_.Status -eq 'Enabled' }).Count
        $connectedManaged = @($managed | Where-Object { $id = $_; $script:DeviceCache | Where-Object { $_ -and ([string]$_.InstanceId) -ieq $id } }).Count
        $missing = $managed.Count - $connectedManaged
        $sub = "$($games.Count) connected, $($managed.Count) used by profiles"
        if ($missing -gt 0) { $sub += "`n$missing profile controller(s) not connected" } else { $sub += "`nLast scan $($ui.LastScanTime)" }
        Set-DashCard $ui.CardCtl "$enabled of $($games.Count) enabled" $sub $(if ($missing -gt 0) { $T.Warn } else { $T.Ok })
    }

    # ----- Mic card -----
    if (-not $script:PttActive) {
        $why = if ($script:PttSuspended) { 'Suspended from the Mic Hotkeys tab' } else { 'Not set up for the current profile' }
        Set-DashCard $ui.CardMic 'Off' $why $T.Muted
    } else {
        $open = [PushToTalk]::IsMicOpen
        Set-DashCard $ui.CardMic $(if ($open) { 'LIVE' } else { 'MUTED' }) "$($script:PttStatus)" $(if ($open) { $T.Bad } else { $T.Ok })
    }

    # ----- System card (refreshed less often: powercfg is slower) -----
    if (-not $ui.DashPlanTime -or ($now - $ui.DashPlanTime).TotalSeconds -ge 10) {
        $ui.DashPlanTime = $now
        $active = Get-PowerPlans | Where-Object { $_.Active } | Select-Object -First 1
        $ui.DashPlanName = if ($active) { $active.Name } else { 'Unknown plan' }
    }
    $changes = @()
    if ($script:PerfState) {
        if ($script:PerfState.PowerPrev) { $changes += 'power plan' }
        if ($script:PerfState.UsbScheme) { $changes += 'USB suspend off' }
        if ($script:PerfState.MousePrev) { $changes += 'mouse accel off' }
        $closedApps = @($script:PerfState.Closed | Where-Object { $_ })
        if ($closedApps.Count -gt 0) { $changes += "$($closedApps.Count) app(s) closed" }
    }
    $perfLine = if ($changes.Count -gt 0) { "Profile changes: $($changes -join ', ')" } else { 'No profile performance changes active' }
    Set-DashCard $ui.CardSys $ui.DashPlanName "$perfLine`n$($script:TweakBackups.Count) tweak(s) applied here  |  $($script:LastUpdateResult)" $(if ($changes.Count -gt 0) { $T.Accent } else { $T.Muted })

    # ----- Audio line -----
    $ap = $script:Profiles | Where-Object { $_.Name -eq $script:ActiveProfileName } | Select-Object -First 1
    $outN = if ($ap -and $ap.AudioOutputName) { $ap.AudioOutputName } elseif ($script:DefaultAudio.OutputName) { "$($script:DefaultAudio.OutputName) (main default)" } else { "(not managed)" }
    $inN  = if ($ap -and $ap.AudioInputName) { $ap.AudioInputName } elseif ($script:DefaultAudio.InputName) { "$($script:DefaultAudio.InputName) (main default)" } else { "(not managed)" }
    $ui.DashAudio.Text = "Audio:  output $outN    |    input $inN"

    # ----- Profiles table -----
    $lv = $ui.DashProfiles
    $lv.BeginUpdate()
    try {
        while ($lv.Items.Count -gt $script:Profiles.Count) { $lv.Items.RemoveAt($lv.Items.Count - 1) }
        for ($i = 0; $i -lt $script:Profiles.Count; $i++) {
            $p = $script:Profiles[$i]
            if ($i -ge $lv.Items.Count) {
                $it = New-Object System.Windows.Forms.ListViewItem('')
                for ($c = 0; $c -lt 6; $c++) { [void]$it.SubItems.Add('') }
                $it.UseItemStyleForSubItems = $false
                [void]$lv.Items.Add($it)
            }
            $it = $lv.Items[$i]
            $trig = @(Get-ProcessNamesFromPaths $p.TriggerExes | Where-Object { $running.Contains($_) })
            if ($script:ActiveProfileName -eq $p.Name) {
                $status = if ($script:ManualOverrideName -eq $p.Name) { 'Active (manual)' } else { 'Active' }
                $color = if ($script:ManualOverrideName -eq $p.Name) { $T.Accent } else { $T.Ok }
            } elseif ($trig.Count -gt 0) { $status = 'Trigger running'; $color = $T.Warn }
            else { $status = 'Idle'; $color = $T.Muted }
            $ids = @($p.DeviceIds)
            $ctl = if ($null -eq $script:DeviceCache) { "?/$($ids.Count)" } else {
                $conn = @($ids | Where-Object { $id = $_; $script:DeviceCache | Where-Object { $_ -and ([string]$_.InstanceId) -ieq $id } }).Count
                "$conn/$($ids.Count)"
            }
            $st = if ($script:ProfileStats.ContainsKey($p.Name)) { $script:ProfileStats[$p.Name] } else { $null }
            $vals = @(
                [string]$p.Name,
                $status,
                $ctl,
                $(if ($trig.Count -gt 0) { ($trig | ForEach-Object { "$_.exe" }) -join ', ' } else { '-' }),
                [string]$(if ($st) { $st.Activations } else { 0 }),
                (Format-Duration (Get-ProfileActiveSeconds $p.Name)),
                $(if ($script:ActiveProfileName -eq $p.Name) { 'now' } elseif ($st) { Format-Ago $st.LastActive } else { 'never' })
            )
            for ($c = 0; $c -lt $vals.Count; $c++) { if ($it.SubItems[$c].Text -ne $vals[$c]) { $it.SubItems[$c].Text = $vals[$c] } }
            $it.SubItems[1].ForeColor = $color
        }
    } finally { $lv.EndUpdate() }

    # ----- Recent activity (from the log) -----
    if (-not $ui.DashLogTime -or ($now - $ui.DashLogTime).TotalSeconds -ge 3) {
        $ui.DashLogTime = $now
        $lines = @()
        if (Test-Path -LiteralPath $script:LogPath) {
            try { $lines = @(Get-Content -LiteralPath $script:LogPath -Tail 80 -ErrorAction Stop | Where-Object { $_ -notmatch '\[DEBUG\]' }) } catch { }
        }
        [array]::Reverse($lines)
        $lines = @($lines | Select-Object -First 40 | ForEach-Object { $_ -replace '^\d{4}-\d{2}-\d{2} (\d{2}:\d{2}:\d{2})\s+\[INFO \]\s+', '$1   ' })
        $key = $lines -join "`n"
        if ($key -ne $ui.DashLogKey) {
            $ui.DashLogKey = $key
            $ui.DashActivity.BeginUpdate()
            $ui.DashActivity.Items.Clear()
            foreach ($l in $lines) { [void]$ui.DashActivity.Items.Add($l) }
            if ($lines.Count -eq 0) { [void]$ui.DashActivity.Items.Add('(Nothing logged yet, or logging is set to Disabled.)') }
            $ui.DashActivity.EndUpdate()
        }
    }
    Update-DashActivateButton
}

# ---------- Controller Test tab ----------
function Get-JoyLabel($Dev) {
    $name = [string]$Dev.Name
    $extra = ''
    if (-not $Dev.IsXInput) {
        if ($Dev.InstanceId) {
            $cached = @($script:DeviceCache) | Where-Object { $_ -and ([string]$_.InstanceId) -ieq [string]$Dev.InstanceId } | Select-Object -First 1
            if ($cached -and $cached.ActualProductName) { $name = [string]$cached.ActualProductName }
            $users = Get-DeviceUsers ([string]$Dev.InstanceId)
            if ($users) { $extra = "   - used by: $users" }
        }
        $name += '   [{0:X4}:{1:X4}]' -f [int]$Dev.Vid, [int]$Dev.Pid
    }
    return "$name$extra"
}

# The profile picked next to "Display all joystick axes enabled for this profile" (item 0 = whichever is active)
function Get-JoyTargetProfile {
    $ui = $script:UI
    $i = $ui.JoyProfile.SelectedIndex
    if ($i -le 0) { return $script:Profiles | Where-Object { $_.Name -eq $script:ActiveProfileName } | Select-Object -First 1 }
    if ($i - 1 -lt $script:Profiles.Count) { return $script:Profiles[$i - 1] }
    return $null
}

function Fill-JoyProfileCombo {
    $ui = $script:UI
    $prev = [string]$ui.JoyProfile.SelectedItem
    $ui.JoySuppress = $true
    try {
        $ui.JoyProfile.Items.Clear()
        [void]$ui.JoyProfile.Items.Add('(Active profile)')
        foreach ($p in $script:Profiles) { [void]$ui.JoyProfile.Items.Add([string]$p.Name) }
        $idx = if ($prev) { $ui.JoyProfile.Items.IndexOf($prev) } else { -1 }
        $ui.JoyProfile.SelectedIndex = if ($idx -ge 0) { $idx } else { 0 }
    } finally { $ui.JoySuppress = $false }
}

# Shows "Activate 'X'" when the chosen profile isn't active (its controllers are disabled), or "Release" when it's on manually
# ---------- Test mode: every game controller switched on, poller paused, profile state put back afterwards ----------
$script:AllOnTest = $null

function Update-AllOnButton {
    $ui = $script:UI
    if (-not $ui -or -not $ui.BtnJoyAllOn) { return }
    if ($script:AllOnTest) {
        $ui.BtnJoyAllOn.Text = 'Restore profile state'
        $ui.BtnJoyAllOn.FlatStyle = 'Flat'; $ui.BtnJoyAllOn.BackColor = $script:Theme.Warn; $ui.BtnJoyAllOn.ForeColor = [System.Drawing.Color]::White
    } else {
        $ui.BtnJoyAllOn.Text = 'Enable all controllers'
        $ui.BtnJoyAllOn.FlatStyle = 'Standard'; $ui.BtnJoyAllOn.BackColor = [System.Drawing.SystemColors]::Control; $ui.BtnJoyAllOn.ForeColor = [System.Drawing.SystemColors]::ControlText
    }
}

function Enable-AllControllersForTest {
    if ($script:AllOnTest) { return }
    if ($null -eq $script:DeviceCache) {
        [void][System.Windows.Forms.MessageBox]::Show('The controller list is still loading. Try again in a few seconds.', $script:AppName)
        Request-DeviceScan $false
        return
    }
    $off = @(Get-PresentGameControllers | Where-Object { $_.Status -ne 'Enabled' })
    $script:AllOnTest = @{ WasPaused = $script:IsPaused; Enabled = @($off | ForEach-Object { [string]$_.InstanceId }) }
    $script:IsPaused = $true
    Write-Log "Test mode: enabling all game controllers ($($off.Count) were disabled); poller paused."
    Set-Busy 'Enabling all controllers...'
    try {
        $n = 0
        foreach ($d in $off) {
            $n++
            $script:UI.StatusText.Text = "Enabling $n of $($off.Count): $($d.ActualProductName)"
            Enable-PnpDevice -InstanceId ([string]$d.InstanceId) -Confirm:$false -ErrorAction SilentlyContinue
            [System.Windows.Forms.Application]::DoEvents()
        }
    } finally { Clear-Busy "All controllers enabled ($($off.Count) switched on). The poller is paused until you click Restore profile state." }
    Update-AllOnButton
    Update-ManagerHeader
    Request-DeviceScan $false
}

function Restore-AfterAllControllersTest {
    $t = $script:AllOnTest
    if (-not $t) { return }
    $script:AllOnTest = $null
    $script:IsPaused = [bool]$t.WasPaused
    Set-Busy 'Putting the profile state back...'
    try {
        Restore-ProfileDeviceState
        # Anything we switched on that no profile state covers (e.g. no profile active) goes back off
        if (-not $script:ActiveProfileName) {
            foreach ($id in @($t.Enabled)) { Disable-PnpDevice -InstanceId $id -Confirm:$false -ErrorAction SilentlyContinue }
        }
    } finally { Clear-Busy 'Profile state restored.' }
    Write-Log 'Test mode ended: profile state restored.'
    Update-AllOnButton
    Update-ManagerHeader
    Request-DeviceScan $false
}

function Update-JoyActivateButton($Prof) {
    $ui = $script:UI
    $b = $ui.BtnJoyActivate
    if (-not $ui.JoyAll.Checked -or -not $ui.JoyRunning -or -not $Prof) { $b.Visible = $false; return }
    if ($script:ManualOverrideName -eq $Prof.Name) {
        $b.Text = "Release '$($Prof.Name)'"; $b.Tag = 'release'; $b.Visible = $true
        $b.BackColor = [System.Drawing.SystemColors]::Control; $b.ForeColor = [System.Drawing.SystemColors]::ControlText; $b.FlatStyle = 'Standard'
    } elseif ($script:ActiveProfileName -ne $Prof.Name) {
        $b.Text = "Activate '$($Prof.Name)'"; $b.Tag = 'activate'; $b.Visible = $true
        $b.FlatStyle = 'Flat'; $b.BackColor = $script:Theme.Accent; $b.ForeColor = [System.Drawing.Color]::White
    } else {
        $b.Visible = $false   # already active automatically (a trigger program is running)
    }
}

function Set-JoySelection {
    $ui = $script:UI
    $ui.JoyLastActive = $script:ActiveProfileName
    $ui.JoyLastManual = $script:ManualOverrideName
    $ui.BtnJoyActivate.Visible = $false
    if ($ui.JoyAll.Checked) {
        # Every controller of the chosen profile, in the profile's order
        $ui.JoyCombo.Enabled = $false
        $ui.JoyProfile.Enabled = $true
        $prof = Get-JoyTargetProfile
        $devs = @([JoyMonitor]::GetDevices())
        $keys = @(); $missing = @()
        if ($prof) {
            foreach ($id in @($prof.DeviceIds)) {
                $m = $devs | Where-Object { $_.InstanceId -and ([string]$_.InstanceId) -ieq [string]$id } | Select-Object -First 1
                if ($m) { $keys += [string]$m.Key }
                else {
                    $c = @($script:DeviceCache) | Where-Object { $_ -and ([string]$_.InstanceId) -ieq [string]$id } | Select-Object -First 1
                    $missing += $(if ($c) { [string]$c.ActualProductName } else { [string]$id })
                }
            }
            $note = "Profile '$($prof.Name)': showing $($keys.Count) of $(@($prof.DeviceIds).Count) controller(s)."
            if ($missing.Count -gt 0) {
                if ($script:ActiveProfileName -ne $prof.Name) {
                    $note += "  '$($prof.Name)' isn't active, so its controllers are disabled. Click Activate '$($prof.Name)' above to switch it on."
                } else {
                    $note += "  Not sending input (unplugged or disabled): $($missing -join ', ')."
                }
            }
            Update-JoyActivateButton $prof
        } else {
            $note = if ($ui.JoyProfile.SelectedIndex -le 0) { 'No profile is active right now. Pick a profile from the list, or activate one.' } else { 'Pick a profile.' }
        }
        $ui.JoyShownKeys = $keys
        $ui.JoyView.Note = $note
        $ui.JoyView.DeviceKeys = [string[]]$keys
        $ui.BtnJoyRumble.Enabled = $false
        $ui.BtnJoyReset.Enabled = ($keys.Count -gt 0)
    } else {
        $ui.JoyCombo.Enabled = $true
        $ui.JoyProfile.Enabled = $false
        $ui.JoyView.DeviceKeys = $null
        $ui.JoyView.Note = $null
        $i = $ui.JoyCombo.SelectedIndex
        $key = if ($i -ge 0 -and $i -lt $ui.JoyComboKeys.Count) { [string]$ui.JoyComboKeys[$i] } else { '' }
        $ui.JoyView.DeviceKey = $key
        $ui.JoyShownKeys = @()
        $dev = [JoyMonitor]::GetDevice($key)
        $ui.BtnJoyRumble.Enabled = [bool]($dev -and $dev.IsXInput)
        $ui.BtnJoyReset.Enabled = [bool]$dev
    }
    $ui.JoyView.Invalidate()
}

function Fill-JoyCombo {
    if (-not $script:JoyAvailable) { return }
    $ui = $script:UI
    $devs = @([JoyMonitor]::GetDevices())
    $current = $ui.JoyView.DeviceKey
    if ($ui.JoyWantInstance) {
        $match = $devs | Where-Object { $_.InstanceId -and ([string]$_.InstanceId) -ieq [string]$ui.JoyWantInstance } | Select-Object -First 1
        if ($match) { $current = $match.Key }
        $ui.JoyWantInstance = $null
    }
    $ui.JoySuppress = $true
    try {
        $ui.JoyCombo.Items.Clear()
        $ui.JoyComboKeys = [System.Collections.ArrayList]::new()
        $seen = @{}
        foreach ($d in $devs) {
            $label = Get-JoyLabel $d
            if ($seen.ContainsKey($label)) { $seen[$label]++; $label = "$label   #$($seen[$label])" } else { $seen[$label] = 1 }
            [void]$ui.JoyCombo.Items.Add($label)
            [void]$ui.JoyComboKeys.Add([string]$d.Key)
        }
        if ($devs.Count -eq 0) {
            [void]$ui.JoyCombo.Items.Add('(No controllers found yet - move a stick or press a button)')
            [void]$ui.JoyComboKeys.Add('')
        }
        $idx = $ui.JoyComboKeys.IndexOf([string]$current)
        $ui.JoyCombo.SelectedIndex = if ($idx -ge 0) { $idx } else { 0 }
    } finally { $ui.JoySuppress = $false }
    $ui.JoyVersion = [JoyMonitor]::Version
    Set-JoySelection
}

# Shows whether the reader is running and enables the controls that need it
function Update-JoyReaderUi {
    $ui = $script:UI
    if (-not $script:JoyAvailable -or -not $ui -or -not $ui.BtnJoyReader) { return }
    $on = [bool]$ui.JoyRunning
    $ui.BtnJoyReader.Text = if ($on) { 'Stop reader' } else { 'Start reader' }
    if ($on) {
        $ui.JoyReaderState.Text = 'Reader: running'
        $ui.JoyReaderState.ForeColor = $script:Theme.Ok
        $ui.JoyView.EmptyText = "Pick a controller above. If yours isn't listed, move a stick or press a button."
        $ui.BtnJoyRefresh.Enabled = $true
        $ui.JoyAll.Enabled = $true
    } else {
        $ui.JoyReaderState.Text = if ($ui.JoyUserStopped) { 'Reader: stopped' } else { 'Reader: not started' }
        $ui.JoyReaderState.ForeColor = $script:Theme.Muted
        $ui.JoyView.DeviceKeys = $null
        $ui.JoyView.DeviceKey = ''
        $ui.JoyView.EmptyText = 'The reader is stopped, so controllers are not being read. Click Start reader to begin again.'
        foreach ($c in @($ui.JoyCombo, $ui.BtnJoyRefresh, $ui.BtnJoyReset, $ui.BtnJoyRumble, $ui.JoyAll, $ui.JoyProfile)) { $c.Enabled = $false }
        $ui.BtnJoyActivate.Visible = $false
        $ui.JoyView.Invalidate()
    }
}

function Start-JoyTest([switch]$Force) {
    $ui = $script:UI
    if (-not $script:JoyAvailable) { return }
    if ($ui.JoyUserStopped -and -not $Force) { Update-JoyReaderUi; return }   # stopped by the user: stay stopped
    if ($ui.JoyRunning) {
        # Coming back to the tab: the reader kept running, just resume the view
        if (-not $ui.JoyViewing) {
            $ui.JoyViewing = $true
            [void][PushToTalk]::DrainKeyEvents()
            [PushToTalk]::KeyEventsEnabled = $ui.JoyKeys.Checked
            $ui.JoyView.StartView()
            $ui.JoyTimer.Start()
            Update-JoyReaderUi
            Fill-JoyProfileCombo
            Fill-JoyCombo
        }
        return
    }
    if (-not [JoyMonitor]::Start()) {
        $ui.StatusText.Text = "Controller test couldn't start: $([JoyMonitor]::LastError)"
        Write-Log "Controller test couldn't start: $([JoyMonitor]::LastError)"
        return
    }
    if ([JoyMonitor]::LastError) { Write-Log "Controller test: $([JoyMonitor]::LastError)" }
    $ui.JoyRunning = $true
    $ui.JoyViewing = $true
    [void][PushToTalk]::DrainKeyEvents()
    [PushToTalk]::KeyEventsEnabled = $ui.JoyKeys.Checked
    $ui.JoyView.StartView()
    $ui.JoyTimer.Start()
    Update-JoyReaderUi
    Fill-JoyProfileCombo
    Fill-JoyCombo
    Write-Log 'Controller test started.' 'Debug'
}

# Leaving the tab: stop drawing and stop listing keys, but keep reading controllers (no re-detection on return)
function Suspend-JoyTest {
    $ui = $script:UI
    if (-not $script:JoyAvailable -or -not $ui -or -not $ui.JoyViewing) { return }
    $ui.JoyViewing = $false
    try { $ui.JoyView.StopView(); $ui.JoyTimer.Stop() } catch { }
    [PushToTalk]::KeyEventsEnabled = $false
}

function Stop-JoyTest {
    $ui = $script:UI
    if (-not $script:JoyAvailable -or -not $ui -or -not $ui.JoyRunning) { return }
    $ui.JoyRunning = $false
    $ui.JoyViewing = $false
    try { $ui.JoyView.StopView(); $ui.JoyTimer.Stop() } catch { }
    [PushToTalk]::KeyEventsEnabled = $false
    [JoyMonitor]::Stop()
    Update-JoyReaderUi
    Write-Log 'Controller test stopped.' 'Debug'
}

function Update-JoyEvents {
    $ui = $script:UI
    if (-not $ui.JoyRunning) { return }
    if ([JoyMonitor]::Version -ne $ui.JoyVersion) { Fill-JoyCombo }
    elseif ($ui.JoyAll.Checked -and ($ui.JoyLastActive -ne $script:ActiveProfileName -or $ui.JoyLastManual -ne $script:ManualOverrideName)) { Set-JoySelection }
    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($raw in [JoyMonitor]::DrainEvents()) {
        $tab = ([string]$raw).IndexOf("`t")
        $key = if ($tab -gt 0) { ([string]$raw).Substring(0, $tab) } else { '' }
        $text = if ($tab -gt 0) { ([string]$raw).Substring($tab + 1) } else { [string]$raw }
        if ($ui.JoyAll.Checked -and $key -and ($ui.JoyShownKeys -notcontains $key)) { continue }
        $lines.Add($text)
    }
    $keys = [PushToTalk]::DrainKeyEvents()
    if ($ui.JoyKeys.Checked) {
        $stamp = Get-Date -Format 'HH:mm:ss.fff'
        foreach ($c in $keys) {
            $vk = [Math]::Abs([int]$c)
            $lines.Add("$stamp   Keyboard/mouse:  $(Get-PttKeyName $vk) $(if ($c -gt 0) { 'pressed' } else { 'released' })")
        }
    }
    if ($lines.Count -eq 0) { return }
    $lb = $ui.JoyEvents
    $lb.BeginUpdate()
    foreach ($l in $lines) { $lb.Items.Insert(0, $l) }
    while ($lb.Items.Count -gt 400) { $lb.Items.RemoveAt($lb.Items.Count - 1) }
    $lb.EndUpdate()
}

# ---------- Window construction ----------
# ---------- Tooltips: what every tab, button and option does ----------
$script:UiTipText = [ordered]@{
    # Header
    BtnPause        = 'Stops (or restarts) the automatic profile switching. While paused, nothing is enabled or disabled automatically.'
    BtnSettings     = 'Startup, updates, notifications, logging and performance options.'
    ProfilePill     = 'The profile that is active right now. MANUAL means you activated it yourself; IDLE means no profile is active.'
    MicPill         = 'Microphone state from the mic hotkeys: MUTED, LIVE, or OFF when no hotkey mode is active.'
    # Dashboard
    DashProfile     = 'Pick a profile to activate by hand with the button next to it.'
    BtnDashActivate = 'Turns the chosen profile on now, whatever is running. It stays on until you release it.'
    BtnDashPause    = 'Stops (or restarts) the automatic profile switching.'
    BtnDashScan     = 'Looks for connected controllers again (useful after plugging something in).'
    BtnDashTest     = 'Opens the Controller Test tab to see live axes and buttons.'
    BtnDashUpdate   = 'Checks GitHub for a newer version of this app.'
    DashProfiles    = 'Every profile with its status, controllers, trigger programs and usage stats.'
    # Profiles
    ProfileList     = 'Your profiles. When several trigger programs run at once, the profile nearest the top wins.'
    BtnNew          = 'Creates a new, empty profile.'
    BtnDup          = 'Copies the selected profile (controllers, apps, audio, mic and performance settings).'
    BtnDelete       = 'Deletes the selected profile.'
    BtnUp           = 'Moves the selected profile up (higher priority when several trigger programs run).'
    BtnDown         = 'Moves the selected profile down (lower priority).'
    BtnRename       = 'Renames the selected profile.'
    BtnImport       = 'Loads profiles from a file exported earlier (or on another PC).'
    BtnExport       = 'Saves the selected profile(s) to a file you can back up or share.'
    ProfileManual   = 'Activates the selected profile now, or releases it if it is already active by hand.'
    CtlList         = 'Tick the controllers this profile uses. Ticked ones are enabled while it is active; the order of ticked rows is the order used below.'
    BtnCtlUp        = 'Moves the selected controller earlier in the order.'
    BtnCtlDown      = 'Moves the selected controller later in the order.'
    BtnCtlRefresh   = 'Looks for connected controllers again.'
    CtlAllHid       = 'Also lists other HID devices (not just game controllers), so they can be added to this profile. Keyboards and mice are never offered.'
    CtlEnforce      = 'When the profile activates, re-enables its controllers one at a time in the order above, so games number them the same way every time.'
    CtlDelay        = 'Pause between controllers when re-enabling them in order (milliseconds).'
    BtnOrderNow     = 'Re-enables this profile''s controllers in order right now.'
    BtnJoy          = 'Opens Windows'' Game Controllers (joy.cpl) to check what games see.'
    BtnCtlSave      = 'Saves this profile''s controller selection and order.'
    CloseRestart    = 'Reopens the programs closed by this profile once it ends.'
    PAudOut         = 'Default speakers/headphones while this profile is active (leave empty to keep the main default).'
    PAudIn          = 'Default microphone while this profile is active (leave empty to keep the main default).'
    BtnPAudRefresh  = 'Reloads the list of audio devices.'
    BtnPAudSave     = 'Saves this profile''s audio choices.'
    BtnMicProfile   = 'Edits the mic hotkeys of the profile selected in the list below.'
    MicList         = 'Mic hotkeys of each profile. Double-click a profile to edit them.'
    PerfPlan        = 'Windows power plan to use while this profile is active.'
    PerfUsb         = 'Turns off USB selective suspend while active, so controllers aren''t put to sleep mid-game.'
    PerfMouse       = 'Turns off mouse acceleration (Enhance pointer precision) while active.'
    PerfDns         = 'Flushes the DNS cache when the profile activates.'
    PerfPrio        = 'CPU priority given to the trigger program while it runs.'
    BtnPerfSave     = 'Saves this profile''s performance settings.'
    # Devices
    BtnDevRefresh   = 'Looks for connected controllers and devices again.'
    DevAllHid       = 'Also lists every other USB HID device, keyboards and mice included (those are shown for information only).'
    BtnDevEnable    = 'Enables the selected device(s) in Windows.'
    BtnDevDisable   = 'Disables the selected device(s) in Windows. Keyboards and mice are never disabled.'
    BtnDevCopy      = 'Copies the selected device''s instance ID to the clipboard.'
    BtnDevJoy       = 'Opens Windows'' Game Controllers (joy.cpl).'
    BtnDevMgr       = 'Opens Windows Device Manager.'
    BtnDevTest      = 'Opens the selected controller in the Controller Test tab.'
    DevList         = 'Connected devices. Extra interfaces of a controller are listed indented under it. Keeps PC awake fills in after the 10-second check.'
    BtnDevAwake     = 'Watches all input for 10 seconds (don''t touch anything), then shows which devices send input, hold stay-awake requests, or can wake the PC.'
    # Controller Test
    JoyCombo        = 'The controller to show. Move a stick or press a button if yours isn''t listed.'
    BtnJoyAllOn     = 'Switches every game controller on and pauses the poller, for testing. Click again to put the profile state back.'
    BtnJoyRefresh   = 'Reloads the list of controllers.'
    BtnJoyReset     = 'Forgets the lowest/highest values seen on each axis.'
    BtnJoyRumble    = 'Sends a short vibration to the controller (if it supports it).'
    JoyKeys         = 'Also lists keyboard keys and mouse buttons in the event list (handy with JoyToKey).'
    JoyAll          = 'Shows every controller enabled for the chosen profile at once, with their input events combined.'
    JoyProfile      = 'Profile whose controllers are shown together.'
    BtnJoyActivate  = 'Activates the chosen profile so its controllers are enabled and can be tested.'
    BtnJoyReader    = 'Stops or starts reading controller input.'
    JoyEvents       = 'Live list of button, axis and hat changes.'
    BtnJoyClear     = 'Clears the event list.'
    BtnJoyCopy      = 'Copies the event list to the clipboard.'
    # Joystick IDs
    IdList          = 'Windows'' joystick ID list (1-16) plus every connected controller. Right-click for more actions; double-click to diagnose.'
    BtnIdRepair     = 'One click fix for controllers games can''t see: closes controller tools, removes leftovers, resets Windows'' saved data for them, reconnects them, then offers a restart.'
    IdShowEmpty     = 'Also lists unused IDs.'
    BtnIdRefresh    = 'Rescans controllers and re-checks every ID.'
    IdMoveTo        = 'ID to give the selected controller.'
    BtnIdMove       = 'Gives the selected controller the chosen ID. Whoever had it gets the old one (or a free one).'
    BtnIdClear      = 'Removes the selected ID entry; the controller gets a fresh ID when it reconnects.'
    BtnIdReset      = 'Deletes Windows'' cached data for the selected controller model (joy.cpl calibration, OEM settings) so it''s rebuilt.'
    BtnIdDiag       = 'Explains why games can or can''t see the selected controller, with a copyable report.'
    BtnIdResetAll   = 'Deletes ALL of Windows'' saved game controller data for your account and rebuilds it from the connected controllers.'
    BtnIdFix        = 'Fixes broken, stale, duplicate or clashing IDs and reconnects affected controllers. Lists every step first.'
    BtnIdReconnect  = 'Switches every enabled controller off and on again, one at a time.'
    BtnIdRebuild    = 'Clears leftover IDs and renumbers every connected controller 1, 2, 3... (enabled ones first).'
    BtnIdGhosts     = 'Lists USB/HID devices Windows remembers but that aren''t connected, and removes the ones you tick.'
    BtnIdUnplug     = 'Guided clean reinstall: unplug the controller, remove everything Windows remembers about it, plug it back in.'
    BtnIdRestore    = 'Restores registry backups made before earlier changes.'
    BtnIdBackups    = 'Opens the folder with the .reg backups.'
    BtnIdJoyCpl     = 'Opens Windows'' Game Controllers (joy.cpl).'
    # USB Ports
    BtnUsbRefresh   = 'Reads the USB tree again (do this after moving a cable).'
    UsbOnlyGames    = 'Hides everything that isn''t on the way to a game controller.'
    UsbDetails      = 'Also shows each device''s interfaces and HID entries.'
    BtnUsbExpand    = 'Expands every branch.'
    BtnUsbCollapse  = 'Collapses every branch.'
    BtnUsbCopy      = 'Copies the tree and summary as text.'
    UsbTree         = 'USB controllers, hubs and ports. Hover over an entry for its device ID and location.'
    UsbSummary      = 'Load on each USB controller, and where each game controller is plugged in.'
    # Audio, Mic, Tweaks, Log
    MAudOut         = 'Default speakers/headphones when no profile sets its own.'
    MAudIn          = 'Default microphone when no profile sets its own.'
    BtnMAudRefresh  = 'Reloads the list of audio devices.'
    BtnMAudSave     = 'Saves the main default audio devices.'
    BtnMicGlobal    = 'Hotkeys and mode used when no profile has its own mic settings.'
    BtnMicEdit      = 'Sets push-to-talk / push-to-mute / toggle hotkeys and the inputs they control, just for this profile.'
    MicSuspend      = 'Turns every mic hotkey off and unmutes all the inputs they control, until you untick it.'
    TweakList       = 'Tick a tweak to apply it, untick to undo it. Status shows what Windows currently has.'
    BtnTweakRefresh = 'Re-reads the current state of every tweak.'
    BtnTweakRevert  = 'Undoes every tweak this app applied, restoring the saved original values.'
    BtnRestorePoint = 'Creates a Windows System Restore point before you change tweaks.'
    LogLevel        = 'How much is written to the log: Disabled, Info or Debug.'
    LogAuto         = 'Keeps the log view updating as new lines arrive.'
    LogBox          = 'The app''s log, newest lines at the bottom.'
    BtnLogRefresh   = 'Reloads the log.'
    BtnLogClear     = 'Empties the log file.'
    BtnLogFolder    = 'Opens the folder with the log, settings and backups.'
}

$script:UiTabTips = @{
    Dashboard   = 'Overview: active profile, controllers, mic, power and recent activity.'
    Profiles    = 'Create and edit profiles: controllers, trigger programs, companion apps, audio, mic and performance.'
    Devices     = 'All detected controllers (and other HID devices), enable/disable them, and see what keeps the PC awake.'
    Test        = 'Live view of a controller''s axes, buttons and hats.'
    Ids         = 'Windows'' joystick IDs: find and fix controllers that games or joy.cpl can''t see.'
    Usb         = 'Which USB controller, hub and port each device is plugged into.'
    Audio       = 'Default speakers and microphone when no profile sets its own.'
    Mic         = 'Push-to-talk, push-to-mute and toggle hotkeys for your microphones.'
    Tweaks      = 'Optional Windows gaming and network tweaks, each reversible.'
    Log         = 'What the app has been doing, for troubleshooting.'
    Controllers = 'Which controllers this profile enables, and in what order.'
    Apps        = 'Programs that trigger this profile, apps it starts, and apps it closes.'
    AudioMic    = 'Audio devices and mic hotkeys used while this profile is active.'
    Perf        = 'Power plan, USB suspend, mouse acceleration and priority while this profile is active.'
}

function Set-UiTips {
    $ui = $script:UI
    if (-not $ui.Tip) { return }
    foreach ($k in $script:UiTipText.Keys) {
        $c = $ui[$k]
        if ($c -is [System.Windows.Forms.Control]) { $ui.Tip.SetToolTip($c, $script:UiTipText[$k]) }
    }
    foreach ($tc in @($ui.Tabs, $ui.ProfileTabs)) {
        if (-not $tc) { continue }
        $tc.ShowToolTips = $true
        foreach ($pg in $tc.TabPages) { if ($script:UiTabTips.ContainsKey($pg.Name)) { $pg.ToolTipText = $script:UiTabTips[$pg.Name] } }
    }
}

function Initialize-ManagerWindow {
    $ui = @{}
    $script:UI = $ui
    $ui.Tip = New-Object System.Windows.Forms.ToolTip
    $ui.Tip.AutoPopDelay = 20000; $ui.Tip.InitialDelay = 500; $ui.Tip.ReshowDelay = 150; $ui.Tip.ShowAlways = $true
    $ui.Font      = New-Object System.Drawing.Font('Segoe UI', 9)
    $ui.FontBold  = New-Object System.Drawing.Font('Segoe UI Semibold', 9.75)
    $ui.FontSmall = New-Object System.Drawing.Font('Segoe UI', 8.25)
    $ui.FontTitle = New-Object System.Drawing.Font('Segoe UI Semibold', 15)
    $ui.FontH2    = New-Object System.Drawing.Font('Segoe UI Semibold', 13)
    $ui.SuppressSelect = $false; $ui.SuppressCheck = $false; $ui.CtlDirty = $false
    $ui.ScanRunning = $false; $ui.ScanWasAll = $false; $ui.EditorProfile = $null
    $ui.PlanCache = $null; $ui.TweaksLoaded = $false
    $ui.JoyRunning = $false; $ui.JoyViewing = $false; $ui.JoyUserStopped = $false; $ui.JoySuppress = $false; $ui.JoyVersion = -1; $ui.JoyWantInstance = $null
    $ui.JoyComboKeys = [System.Collections.ArrayList]::new()
    $ui.JoyShownKeys = @(); $ui.JoyLastActive = $null; $ui.JoyLastManual = $null
    $ui.SuppressTweak = $false; $ui.TweakBusy = $false; $ui.TweakDblClick = $false

    $W = 1104; $H = 616   # usable tab-page size at the default window size; anchors handle resizing

    $f = New-Object System.Windows.Forms.Form
    $ui.Form = $f
    $f.Text = "$($script:AppName) v$($script:AppVersion)"
    $f.ClientSize = UiSz 1120 740
    $f.MinimumSize = $f.Size   # never smaller than the size the pages are laid out for
    $f.StartPosition = 'CenterScreen'
    $f.Font = $ui.Font
    $f.ShowInTaskbar = $true
    try { $f.Icon = $script:Tray.Icon } catch { }

    # ----- Header -----
    $hdr = New-Object System.Windows.Forms.Panel
    $hdr.Size = UiSz 1120 68; $hdr.BackColor = $script:Theme.Header
    $title = New-UiLabel $script:AppName 18 9 480 32
    $title.Font = $ui.FontTitle; $title.ForeColor = [System.Drawing.Color]::White
    $sub = New-UiLabel "v$($script:AppVersion)  |  controllers, companion apps, audio, mic hotkeys and performance per game" 20 42 520 18
    $sub.ForeColor = $script:Theme.HeaderSub
    $ui.ProfilePill = New-UiLabel 'IDLE' 506 21 220 26 'Top,Right'
    $ui.MicPill = New-UiLabel 'MIC HOTKEYS OFF' 734 21 150 26 'Top,Right'
    foreach ($pill in @($ui.ProfilePill, $ui.MicPill)) {
        $pill.TextAlign = 'MiddleCenter'; $pill.ForeColor = [System.Drawing.Color]::White; $pill.Font = $ui.FontBold
    }
    $ui.BtnPause = New-UiButton 'Pause poller' 892 19 112 30 'Top,Right'
    $ui.BtnSettings = New-UiButton 'Settings' 1012 19 92 30 'Top,Right'
    foreach ($hb in @($ui.BtnPause, $ui.BtnSettings)) {
        $hb.FlatStyle = 'Flat'; $hb.ForeColor = [System.Drawing.Color]::White
        $hb.BackColor = [System.Drawing.Color]::FromArgb(42, 52, 70)
        $hb.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(78, 90, 112)
    }
    $hdr.Controls.AddRange(@($title, $sub, $ui.ProfilePill, $ui.MicPill, $ui.BtnPause, $ui.BtnSettings))
    $hdr.Dock = 'Top'   # docked only after its children are placed, so their anchors measure from the real width

    # ----- Status bar -----
    $strip = New-Object System.Windows.Forms.StatusStrip
    $ui.StatusText = New-Object System.Windows.Forms.ToolStripStatusLabel('Ready')
    $ui.StatusText.Spring = $true; $ui.StatusText.TextAlign = 'MiddleLeft'
    $ui.StatusProgress = New-Object System.Windows.Forms.ToolStripProgressBar
    $ui.StatusProgress.Style = 'Marquee'; $ui.StatusProgress.MarqueeAnimationSpeed = 30
    $ui.StatusProgress.Size = UiSz 170 16; $ui.StatusProgress.Visible = $false
    $ui.StatusRight = New-Object System.Windows.Forms.ToolStripStatusLabel('')
    $ui.StatusRight.ForeColor = $script:Theme.Muted
    [void]$strip.Items.Add($ui.StatusText); [void]$strip.Items.Add($ui.StatusProgress); [void]$strip.Items.Add($ui.StatusRight)

    # ----- Main tabs -----
    $tabs = New-Object System.Windows.Forms.TabControl
    $ui.Tabs = $tabs
    $tabs.Dock = 'Fill'; $tabs.Padding = UiPt 14 6
    $pgDash = New-Object System.Windows.Forms.TabPage('Dashboard');       $pgDash.Name = 'Dashboard'
    $pgProf = New-Object System.Windows.Forms.TabPage('Profiles');        $pgProf.Name = 'Profiles'
    $pgDev  = New-Object System.Windows.Forms.TabPage('Devices');         $pgDev.Name = 'Devices'
    $pgTest = New-Object System.Windows.Forms.TabPage('Controller Test'); $pgTest.Name = 'Test'
    $pgIds  = New-Object System.Windows.Forms.TabPage('Joystick IDs');    $pgIds.Name = 'Ids'
    $pgUsb  = New-Object System.Windows.Forms.TabPage('USB Ports');       $pgUsb.Name = 'Usb'
    $pgAud  = New-Object System.Windows.Forms.TabPage('Audio');           $pgAud.Name = 'Audio'
    $pgMic  = New-Object System.Windows.Forms.TabPage('Mic Hotkeys');     $pgMic.Name = 'Mic'
    $pgTw   = New-Object System.Windows.Forms.TabPage('Tweaks');          $pgTw.Name = 'Tweaks'
    $pgLog  = New-Object System.Windows.Forms.TabPage('Log');             $pgLog.Name = 'Log'
    foreach ($pg in @($pgDash, $pgProf, $pgDev, $pgTest, $pgIds, $pgUsb, $pgAud, $pgMic, $pgTw, $pgLog)) { $pg.UseVisualStyleBackColor = $true; [void]$tabs.TabPages.Add($pg) }

    $f.Controls.Add($tabs); $f.Controls.Add($strip); $f.Controls.Add($hdr)
    $tabs.BringToFront()

    # Controls anchored Right/Bottom remember their distance to the parent's edges when they are added.
    # Tab pages are still tiny at that moment, so everything is placed on a panel of the intended size first
    # and the panel is docked into its page afterwards (Attach-UiCanvas at the end).
    $cProf = New-UiCanvas $W $H; $cDev = New-UiCanvas $W $H; $cAud = New-UiCanvas $W $H
    $cMic = New-UiCanvas $W $H;  $cTw = New-UiCanvas $W $H;  $cLog = New-UiCanvas $W $H
    $cTest = New-UiCanvas $W $H
    $cIds = New-UiCanvas $W $H
    $cUsb = New-UiCanvas $W $H
    $cDash = New-UiCanvas $W $H

    # ================= Dashboard tab =================
    $cw = [int](($W - 24 - 36) / 4)
    $ui.CardProfile = New-DashCard $cDash 'Active profile' 12 12 $cw 104
    $ui.CardCtl     = New-DashCard $cDash 'Controllers' (24 + $cw) 12 $cw 104
    $ui.CardMic     = New-DashCard $cDash 'Mic hotkeys' (36 + 2 * $cw) 12 $cw 104
    $ui.CardSys     = New-DashCard $cDash 'Power and tweaks' (48 + 3 * $cw) 12 $cw 104
    $ui.DashAudio = New-UiLabel '' 12 124 ($W - 24) 20 'Top,Left,Right'
    $ui.DashAudio.ForeColor = $script:Theme.Muted
    $lqa = New-UiLabel 'Profile:' 12 156 52 20
    $ui.DashProfile = New-Object System.Windows.Forms.ComboBox
    $ui.DashProfile.DropDownStyle = 'DropDownList'; $ui.DashProfile.Location = UiPt 66 153; $ui.DashProfile.Size = UiSz 200 24
    $ui.BtnDashActivate = New-UiButton 'Activate (manual)' 272 150 170 30 'Top,Left' $true
    $ui.BtnDashPause = New-UiButton 'Pause poller' 450 150 116 30
    $ui.BtnDashScan = New-UiButton 'Rescan devices' 572 150 126 30
    $ui.BtnDashTest = New-UiButton 'Controller test' 704 150 126 30
    $ui.BtnDashUpdate = New-UiButton 'Check for updates' 836 150 140 30
    $lpt = New-UiLabel 'Profiles' 12 192 300 20
    $lpt.Font = $ui.FontBold
    $ui.DashProfiles = New-UiListView 12 214 680 ($H - 226) @('Profile', 120, 'Status', 110, 'Controllers', 80, 'Trigger running', 130, 'Activations', 80, 'Time active', 80, 'Last active', 110) $false 'Top,Bottom,Left,Right'
    $ui.DashProfiles.MultiSelect = $false
    $lra = New-UiLabel 'Recent activity' 704 192 300 20 'Top,Right'
    $lra.Font = $ui.FontBold
    $ui.DashActivity = New-Object System.Windows.Forms.ListBox
    $ui.DashActivity.Location = UiPt 704 214; $ui.DashActivity.Size = UiSz ($W - 716) ($H - 226); $ui.DashActivity.Anchor = 'Top,Bottom,Right'
    $ui.DashActivity.IntegralHeight = $false; $ui.DashActivity.HorizontalScrollbar = $true; $ui.DashActivity.Font = $ui.FontSmall
    $cDash.Controls.AddRange(@($ui.DashAudio, $lqa, $ui.DashProfile, $ui.BtnDashActivate, $ui.BtnDashPause, $ui.BtnDashScan, $ui.BtnDashTest, $ui.BtnDashUpdate, $lpt, $ui.DashProfiles, $lra, $ui.DashActivity))
    $ui.DashTimer = New-Object System.Windows.Forms.Timer
    $ui.DashTimer.Interval = 1500

    # ================= Profiles tab =================
    $l1 = New-UiLabel 'PROFILES' 12 12 262 18
    $l1.Font = $ui.FontBold; $l1.ForeColor = $script:Theme.Muted
    $l2 = New-UiLabel 'When several games run, the profile nearest the top wins.' 12 30 262 30
    $l2.ForeColor = $script:Theme.Muted; $l2.Font = $ui.FontSmall
    $lb = New-Object System.Windows.Forms.ListBox
    $ui.ProfileList = $lb
    $lb.Location = UiPt 12 62; $lb.Size = UiSz 262 398; $lb.Anchor = 'Top,Bottom,Left'
    $lb.DrawMode = 'OwnerDrawFixed'; $lb.ItemHeight = 44; $lb.IntegralHeight = $false; $lb.BorderStyle = 'FixedSingle'
    $y0 = 468
    $ui.BtnNew    = New-UiButton 'New' 12 $y0 84 30 'Bottom,Left' $true
    $ui.BtnDup    = New-UiButton 'Duplicate' 100 $y0 84 30 'Bottom,Left'
    $ui.BtnDelete = New-UiButton 'Delete' 188 $y0 86 30 'Bottom,Left'
    $ui.BtnUp     = New-UiButton ([string][char]0x25B2 + ' Move up') 12 ($y0 + 36) 129 30 'Bottom,Left'
    $ui.BtnDown   = New-UiButton ([string][char]0x25BC + ' Move down') 145 ($y0 + 36) 129 30 'Bottom,Left'
    $ui.BtnRename = New-UiButton 'Rename' 12 ($y0 + 72) 84 30 'Bottom,Left'
    $ui.BtnImport = New-UiButton 'Import...' 100 ($y0 + 72) 84 30 'Bottom,Left'
    $ui.BtnExport = New-UiButton 'Export...' 188 ($y0 + 72) 86 30 'Bottom,Left'
    $ui.ProfileManual = New-UiButton 'Activate now (manual)' 12 ($y0 + 108) 262 30 'Bottom,Left'
    $cProf.Controls.AddRange(@($l1, $l2, $lb, $ui.BtnNew, $ui.BtnDup, $ui.BtnDelete, $ui.BtnUp, $ui.BtnDown, $ui.BtnRename, $ui.BtnImport, $ui.BtnExport, $ui.ProfileManual))

    $ui.ProfileTitle = New-UiLabel '' 290 8 802 30 'Top,Left,Right'
    $ui.ProfileTitle.Font = $ui.FontH2
    $ui.ProfileSub = New-UiLabel '' 292 38 802 20 'Top,Left,Right'
    $ui.ProfileSub.ForeColor = $script:Theme.Muted
    $pt = New-Object System.Windows.Forms.TabControl
    $ui.ProfileTabs = $pt
    $pt.Location = UiPt 290 64; $pt.Size = UiSz 802 544; $pt.Anchor = 'Top,Bottom,Left,Right'
    $pc  = New-Object System.Windows.Forms.TabPage('Controllers');      $pc.Name = 'Controllers'
    $pa  = New-Object System.Windows.Forms.TabPage('Triggers & Apps');  $pa.Name = 'Apps'
    $pau = New-Object System.Windows.Forms.TabPage('Audio & Mic');      $pau.Name = 'AudioMic'
    $pp  = New-Object System.Windows.Forms.TabPage('Performance');      $pp.Name = 'Perf'
    foreach ($pg in @($pc, $pa, $pau, $pp)) { $pg.UseVisualStyleBackColor = $true; [void]$pt.TabPages.Add($pg) }
    $cProf.Controls.AddRange(@($ui.ProfileTitle, $ui.ProfileSub, $pt))
    $PW = 794; $PH = 516
    $cPc = New-UiCanvas $PW $PH; $cPau = New-UiCanvas $PW $PH; $cPp = New-UiCanvas $PW $PH

    # ----- Controllers page -----
    $ctlHint = New-UiLabel 'Tick the controllers this profile uses. They are enabled while it is active; controllers that only other profiles use are disabled. The order of the ticked rows is the order used below.' 10 6 ($PW - 20) 36 'Top,Left,Right'
    $ctlHint.ForeColor = $script:Theme.Muted
    $ui.CtlList = New-UiListView 10 44 ($PW - 140) 342 @('#', 36, 'Controller', 230, 'Status', 90, 'VID / PID', 110, 'Instance ID', 330) $true
    $ui.BtnCtlUp = New-UiButton ([string][char]0x25B2 + ' Up') ($PW - 120) 44 110 30 'Top,Right'
    $ui.BtnCtlDown = New-UiButton ([string][char]0x25BC + ' Down') ($PW - 120) 80 110 30 'Top,Right'
    $ui.BtnCtlRefresh = New-UiButton 'Rescan' ($PW - 120) 128 110 30 'Top,Right'
    $ui.CtlAllHid = New-Object System.Windows.Forms.CheckBox
    $ui.CtlAllHid.Text = 'Show all USB HID devices'; $ui.CtlAllHid.Location = UiPt ($PW - 120) 166; $ui.CtlAllHid.Size = UiSz 112 40; $ui.CtlAllHid.Anchor = 'Top,Right'
    $cPc.Controls.AddRange(@($ctlHint, $ui.CtlList, $ui.BtnCtlUp, $ui.BtnCtlDown, $ui.BtnCtlRefresh, $ui.CtlAllHid))
    $ui.CtlScan = New-UiScanIndicator $cPc 10 392
    $ui.CtlEnforce = New-Object System.Windows.Forms.CheckBox
    $ui.CtlEnforce.Text = 'Re-enable the ticked controllers one by one, in this order, whenever the profile activates (fixes the order games and joy.cpl see)'
    $ui.CtlEnforce.Location = UiPt 10 418; $ui.CtlEnforce.Size = UiSz ($PW - 20) 22; $ui.CtlEnforce.Anchor = 'Bottom,Left,Right'
    $ld = New-UiLabel 'Delay between controllers (ms):' 28 450 190 20 'Bottom,Left'
    $ui.CtlDelay = New-Object System.Windows.Forms.NumericUpDown
    $ui.CtlDelay.Location = UiPt 220 447; $ui.CtlDelay.Size = UiSz 80 24; $ui.CtlDelay.Anchor = 'Bottom,Left'
    $ui.CtlDelay.Minimum = 100; $ui.CtlDelay.Maximum = 5000; $ui.CtlDelay.Increment = 50; $ui.CtlDelay.Value = 750
    $ui.BtnOrderNow = New-UiButton 'Apply order now' 312 444 140 30 'Bottom,Left'
    $ui.BtnJoy = New-UiButton 'Game Controllers...' 460 444 150 30 'Bottom,Left'
    $ui.BtnCtlSave = New-UiButton 'Save controllers' ($PW - 150) 478 140 30 'Bottom,Right' $true
    $cPc.Controls.AddRange(@($ui.CtlEnforce, $ld, $ui.CtlDelay, $ui.BtnOrderNow, $ui.BtnJoy, $ui.BtnCtlSave))

    # ----- Triggers & Apps page -----
    $tbl = New-Object System.Windows.Forms.TableLayoutPanel
    $tbl.Dock = 'Fill'; $tbl.ColumnCount = 3; $tbl.RowCount = 1; $tbl.Padding = New-Object System.Windows.Forms.Padding(4)
    $pa.AutoScroll = $true; $tbl.MinimumSize = UiSz 760 300
    for ($i = 0; $i -lt 3; $i++) { [void]$tbl.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 33.33))) }
    [void]$tbl.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    $g1 = New-PathGroup 'Trigger programs' 'The profile turns on while any of these programs is running.' 'Trig'
    $g2 = New-PathGroup 'Companion apps' 'Started when the profile turns on and closed when it ends (JoyToKey, SimHub, VoiceAttack...).' 'Sec'
    $g3 = New-PathGroup 'Close while active' 'Closed when the profile turns on (browsers, launchers, RGB or sync apps...).' 'Close'
    $ui.TrigList = $g1.List; $ui.SecList = $g2.List; $ui.CloseList = $g3.List
    $ui.CloseRestart = New-Object System.Windows.Forms.CheckBox
    $ui.CloseRestart.Text = 'Restart them when the profile ends'; $ui.CloseRestart.AutoSize = $true
    $g3.Flow.Controls.Add($ui.CloseRestart)
    $tbl.Controls.Add($g1.Group, 0, 0); $tbl.Controls.Add($g2.Group, 1, 0); $tbl.Controls.Add($g3.Group, 2, 0)
    $pa.Controls.Add($tbl)

    # ----- Audio & Mic page -----
    $gbA = New-Object System.Windows.Forms.GroupBox
    $gbA.Text = 'Windows default audio while this profile is active'; $gbA.Location = UiPt 10 10; $gbA.Size = UiSz ($PW - 20) 172; $gbA.Anchor = 'Top,Left,Right'
    $la1 = New-UiLabel 'Output (playback):' 16 30 140
    $ui.PAudOut = New-Object System.Windows.Forms.ComboBox
    $ui.PAudOut.DropDownStyle = 'DropDownList'; $ui.PAudOut.Location = UiPt 160 27; $ui.PAudOut.Size = UiSz ($PW - 220) 24; $ui.PAudOut.Anchor = 'Top,Left,Right'
    $la2 = New-UiLabel 'Input (recording):' 16 64 140
    $ui.PAudIn = New-Object System.Windows.Forms.ComboBox
    $ui.PAudIn.DropDownStyle = 'DropDownList'; $ui.PAudIn.Location = UiPt 160 61; $ui.PAudIn.Size = UiSz ($PW - 220) 24; $ui.PAudIn.Anchor = 'Top,Left,Right'
    $ui.BtnPAudRefresh = New-UiButton 'Refresh devices' 160 100 130 30
    $ui.BtnPAudSave = New-UiButton 'Save audio' 300 100 130 30 'Top,Left' $true
    $la3 = New-UiLabel "'(Use main default)' falls back to the main default set on the Audio tab." 16 140 ($PW - 60) 20
    $la3.ForeColor = $script:Theme.Muted
    $gbA.Controls.AddRange(@($la1, $ui.PAudOut, $la2, $ui.PAudIn, $ui.BtnPAudRefresh, $ui.BtnPAudSave, $la3))
    $gbM = New-Object System.Windows.Forms.GroupBox
    $gbM.Text = 'Mic hotkeys (push-to-talk, push-to-mute or toggle)'; $gbM.Location = UiPt 10 194; $gbM.Size = UiSz ($PW - 20) 110; $gbM.Anchor = 'Top,Left,Right'
    $ui.MicSummary = New-UiLabel '' 16 28 ($PW - 60) 20
    $ui.BtnMicEdit = New-UiButton 'Edit mic hotkeys...' 16 58 170 30 'Top,Left' $true
    $gbM.Controls.AddRange(@($ui.MicSummary, $ui.BtnMicEdit))
    $cPau.Controls.AddRange(@($gbA, $gbM))

    # ----- Performance page -----
    $lp0 = New-UiLabel 'While this profile is active:' 10 10 400 20
    $lp0.Font = $ui.FontBold
    $lp1 = New-UiLabel 'Power plan:' 16 46 120
    $ui.PerfPlan = New-Object System.Windows.Forms.ComboBox
    $ui.PerfPlan.DropDownStyle = 'DropDownList'; $ui.PerfPlan.Location = UiPt 140 43; $ui.PerfPlan.Size = UiSz 340 24
    $lp2 = New-UiLabel "Tip: the Tweaks tab can add Windows' Ultimate Performance plan." 492 46 290 34
    $lp2.ForeColor = $script:Theme.Muted
    $ui.PerfUsb = New-Object System.Windows.Forms.CheckBox
    $ui.PerfUsb.Text = 'Turn off USB selective suspend (stops controllers and wheels dropping out or lagging)'; $ui.PerfUsb.Location = UiPt 16 84; $ui.PerfUsb.Size = UiSz 740 24
    $ui.PerfMouse = New-Object System.Windows.Forms.CheckBox
    $ui.PerfMouse.Text = 'Turn off mouse acceleration (Enhance pointer precision)'; $ui.PerfMouse.Location = UiPt 16 112; $ui.PerfMouse.Size = UiSz 740 24
    $ui.PerfDns = New-Object System.Windows.Forms.CheckBox
    $ui.PerfDns.Text = 'Flush the DNS cache when the profile turns on'; $ui.PerfDns.Location = UiPt 16 140; $ui.PerfDns.Size = UiSz 740 24
    $lp3 = New-UiLabel 'Priority of the trigger programs:' 16 180 210
    $ui.PerfPrio = New-Object System.Windows.Forms.ComboBox
    $ui.PerfPrio.DropDownStyle = 'DropDownList'; $ui.PerfPrio.Location = UiPt 230 177; $ui.PerfPrio.Size = UiSz 200 24
    [void]$ui.PerfPrio.Items.AddRange(@("Default (don't change)", 'Normal', 'Above normal', 'High'))
    $lp4 = New-UiLabel "Everything on this page is put back when the profile ends, or at the next start if the app was closed unexpectedly. Apps to close are on the Triggers & Apps page. High priority can make voice chat or streaming software less responsive." 16 220 ($PW - 40) 54 'Top,Left,Right'
    $lp4.ForeColor = $script:Theme.Muted
    $ui.BtnPerfSave = New-UiButton 'Save performance' ($PW - 150) 478 140 30 'Bottom,Right' $true
    $cPp.Controls.AddRange(@($lp0, $lp1, $ui.PerfPlan, $lp2, $ui.PerfUsb, $ui.PerfMouse, $ui.PerfDns, $lp3, $ui.PerfPrio, $lp4, $ui.BtnPerfSave))

    # ================= Devices tab =================
    $ui.BtnDevRefresh = New-UiButton 'Rescan' 12 12 100 30 'Top,Left' $true
    $ui.DevAllHid = New-Object System.Windows.Forms.CheckBox
    $ui.DevAllHid.Text = 'Show all USB HID devices'; $ui.DevAllHid.Location = UiPt 122 17; $ui.DevAllHid.Size = UiSz 180 22
    $ui.BtnDevEnable = New-UiButton 'Enable' 306 12 80 30
    $ui.BtnDevDisable = New-UiButton 'Disable' 392 12 80 30
    $ui.BtnDevCopy = New-UiButton 'Copy instance ID' 478 12 124 30
    $ui.BtnDevJoy = New-UiButton 'Game Controllers...' 608 12 136 30
    $ui.BtnDevMgr = New-UiButton 'Device Manager' 750 12 120 30
    $ui.BtnDevTest = New-UiButton 'Test input' 876 12 100 30
    $ui.DevCount = New-UiLabel 'Not scanned yet' ($W - 116) 18 104 20 'Top,Right'
    $ui.DevCount.TextAlign = 'MiddleRight'; $ui.DevCount.ForeColor = $script:Theme.Muted
    $ui.DevList = New-UiListView 12 50 ($W - 24) ($H - 86) @('Device', 230, 'Status', 80, 'VID / PID', 100, 'Type', 104, 'Keeps PC awake', 300, 'Used by profiles', 130, 'Instance ID', 320)
    $ui.BtnDevAwake = New-UiButton 'What keeps the PC awake? (10 s)' ($W - 252) ($H - 34) 240 30 'Bottom,Right'
    $ui.DevAwakeNote = New-UiLabel 'Click the button to see which devices send input, hold stay-awake requests or can wake the PC.' 300 ($H - 34) ($W - 564) 32 'Bottom,Left,Right'
    $ui.DevAwakeNote.ForeColor = $script:Theme.Muted
    $ui.DevList.MultiSelect = $true
    $cDev.Controls.AddRange(@($ui.BtnDevRefresh, $ui.DevAllHid, $ui.BtnDevEnable, $ui.BtnDevDisable, $ui.BtnDevCopy, $ui.BtnDevJoy, $ui.BtnDevMgr, $ui.BtnDevTest, $ui.DevCount, $ui.DevList, $ui.BtnDevAwake, $ui.DevAwakeNote))
    $ui.DevScan = New-UiScanIndicator $cDev 12 ($H - 28)

    # ================= Controller Test tab =================
    $ui.JoyCombo = New-Object System.Windows.Forms.ComboBox
    $ui.JoyCombo.DropDownStyle = 'DropDownList'; $ui.JoyCombo.Location = UiPt 12 13; $ui.JoyCombo.Size = UiSz 300 24
    $ui.BtnJoyRefresh = New-UiButton 'Refresh list' 320 10 96 30
    $ui.BtnJoyReset = New-UiButton 'Reset min/max' 422 10 116 30
    $ui.BtnJoyRumble = New-UiButton 'Rumble test' 544 10 106 30
    $ui.BtnJoyAllOn = New-UiButton 'Enable all controllers' 656 10 160 30
    $ui.JoyKeys = New-Object System.Windows.Forms.CheckBox
    $ui.JoyKeys.Text = 'Also list keyboard and mouse keys'; $ui.JoyKeys.Location = UiPt 822 15; $ui.JoyKeys.Size = UiSz 270 22
    $ui.JoyAll = New-Object System.Windows.Forms.CheckBox
    $ui.JoyAll.Text = 'Display all joystick axes enabled for this profile:'; $ui.JoyAll.Location = UiPt 12 47; $ui.JoyAll.Size = UiSz 330 22
    $ui.JoyProfile = New-Object System.Windows.Forms.ComboBox
    $ui.JoyProfile.DropDownStyle = 'DropDownList'; $ui.JoyProfile.Location = UiPt 346 45; $ui.JoyProfile.Size = UiSz 260 24
    $ui.BtnJoyActivate = New-UiButton 'Activate profile' 614 42 180 30 'Top,Left' $true
    $ui.BtnJoyActivate.Visible = $false
    $ui.BtnJoyReader = New-UiButton 'Stop reader' 802 42 110 30
    $ui.JoyReaderState = New-UiLabel 'Reader: not started' 920 48 172 20
    $ui.JoyReaderState.Font = $ui.FontBold; $ui.JoyReaderState.ForeColor = $script:Theme.Muted
    $jh = New-UiLabel "Reads controllers directly, so it keeps working while a game has focus. Controllers disabled by the active profile won't appear. Xbox-style controllers also get a rumble test." 12 78 ($W - 24) 20 'Top,Left,Right'
    $jh.ForeColor = $script:Theme.Muted
    $evW = 340
    $ui.JoyPanel = New-Object System.Windows.Forms.Panel
    $ui.JoyPanel.Location = UiPt 12 102; $ui.JoyPanel.Size = UiSz ($W - 36 - $evW) ($H - 114); $ui.JoyPanel.Anchor = 'Top,Bottom,Left,Right'
    $ui.JoyPanel.AutoScroll = $true; $ui.JoyPanel.BorderStyle = 'FixedSingle'; $ui.JoyPanel.BackColor = [System.Drawing.Color]::White
    $lje = New-UiLabel 'Input events (newest first)' ($W - 12 - $evW) 102 $evW 20 'Top,Right'
    $lje.Font = $ui.FontBold
    $ui.JoyEvents = New-Object System.Windows.Forms.ListBox
    $ui.JoyEvents.Location = UiPt ($W - 12 - $evW) 124; $ui.JoyEvents.Size = UiSz $evW ($H - 170); $ui.JoyEvents.Anchor = 'Top,Bottom,Right'
    $ui.JoyEvents.IntegralHeight = $false; $ui.JoyEvents.HorizontalScrollbar = $true; $ui.JoyEvents.Font = $ui.FontSmall
    $ui.BtnJoyClear = New-UiButton 'Clear' ($W - 12 - $evW) ($H - 40) 90 30 'Bottom,Right'
    $ui.BtnJoyCopy = New-UiButton 'Copy events' ($W - 12 - $evW + 96) ($H - 40) 110 30 'Bottom,Right'
    $cTest.Controls.AddRange(@($ui.JoyCombo, $ui.BtnJoyAllOn, $ui.BtnJoyRefresh, $ui.BtnJoyReset, $ui.BtnJoyRumble, $ui.JoyKeys, $ui.JoyAll, $ui.JoyProfile, $ui.BtnJoyActivate, $ui.BtnJoyReader, $ui.JoyReaderState, $jh, $ui.JoyPanel, $lje, $ui.JoyEvents, $ui.BtnJoyClear, $ui.BtnJoyCopy))
    if ($script:JoyAvailable) {
        $ui.JoyView = New-Object JoystickView
        $ui.JoyView.Dock = 'Top'; $ui.JoyView.Height = 400; $ui.JoyView.Font = $ui.Font
        $ui.JoyPanel.Controls.Add($ui.JoyView)
    } else {
        $jerr = New-UiLabel "The controller test couldn't be loaded on this PC:`n$($script:JoyError)" 12 12 700 120
        $jerr.ForeColor = $script:Theme.Bad
        $ui.JoyPanel.Controls.Add($jerr)
        foreach ($jc in @($ui.JoyCombo, $ui.BtnJoyRefresh, $ui.BtnJoyReset, $ui.BtnJoyRumble, $ui.JoyKeys, $ui.JoyAll, $ui.JoyProfile, $ui.BtnJoyReader)) { $jc.Enabled = $false }
    }
    $ui.JoyTimer = New-Object System.Windows.Forms.Timer
    $ui.JoyTimer.Interval = 100

    # ================= Audio tab =================
    $gbMain = New-Object System.Windows.Forms.GroupBox
    $gbMain.Text = 'Main default devices - Windows returns to these when no profile is active'; $gbMain.Location = UiPt 12 12; $gbMain.Size = UiSz ($W - 24) 140; $gbMain.Anchor = 'Top,Left,Right'
    $lm1 = New-UiLabel 'Output (playback):' 16 30 140
    $ui.MAudOut = New-Object System.Windows.Forms.ComboBox
    $ui.MAudOut.DropDownStyle = 'DropDownList'; $ui.MAudOut.Location = UiPt 160 27; $ui.MAudOut.Size = UiSz ($W - 220) 24; $ui.MAudOut.Anchor = 'Top,Left,Right'
    $lm2 = New-UiLabel 'Input (recording):' 16 64 140
    $ui.MAudIn = New-Object System.Windows.Forms.ComboBox
    $ui.MAudIn.DropDownStyle = 'DropDownList'; $ui.MAudIn.Location = UiPt 160 61; $ui.MAudIn.Size = UiSz ($W - 220) 24; $ui.MAudIn.Anchor = 'Top,Left,Right'
    $ui.BtnMAudRefresh = New-UiButton 'Refresh devices' 160 98 130 30
    $ui.BtnMAudSave = New-UiButton 'Save main defaults' ($W - 210) 98 160 30 'Top,Right' $true
    $gbMain.Controls.AddRange(@($lm1, $ui.MAudOut, $lm2, $ui.MAudIn, $ui.BtnMAudRefresh, $ui.BtnMAudSave))
    $lm3 = New-UiLabel 'Connected audio devices and where they are used' 12 164 600 20
    $lm3.Font = $ui.FontBold
    $ui.AudList = New-UiListView 12 188 ($W - 24) ($H - 200) @('Type', 80, 'Device', 380, 'Used by', 300, 'Mic hotkeys', 180)
    $cAud.Controls.AddRange(@($gbMain, $lm3, $ui.AudList))

    # ================= Mic Hotkeys tab =================
    $ui.MicBig = New-UiLabel 'OFF' 12 10 300 64
    $ui.MicBig.Font = New-Object System.Drawing.Font('Segoe UI Semibold', 30)
    $ui.MicStatus = New-UiLabel '' 14 78 ($W - 28) 40 'Top,Left,Right'
    $ui.MicStatus.ForeColor = $script:Theme.Muted
    $ui.BtnMicGlobal = New-UiButton 'Global mic hotkey settings...' 12 126 230 30 'Top,Left' $true
    $ui.MicSuspend = New-Object System.Windows.Forms.CheckBox
    $ui.MicSuspend.Text = 'Suspend mic hotkeys (unmute all controlled inputs)'; $ui.MicSuspend.Location = UiPt 256 130; $ui.MicSuspend.Size = UiSz 380 24
    $lmc = New-UiLabel 'Per-profile mic hotkeys (double-click to edit)' 12 176 500 20
    $lmc.Font = $ui.FontBold
    $ui.MicList = New-UiListView 12 200 ($W - 24) ($H - 250) @('Profile', 280, 'Mic hotkeys', 500)
    $ui.MicList.MultiSelect = $false
    $ui.BtnMicProfile = New-UiButton "Edit selected profile's mic hotkeys..." 12 ($H - 40) 260 30 'Bottom,Left'
    $cMic.Controls.AddRange(@($ui.MicBig, $ui.MicStatus, $ui.BtnMicGlobal, $ui.MicSuspend, $lmc, $ui.MicList, $ui.BtnMicProfile))

    # ================= Tweaks tab =================
    $lt = New-UiLabel 'Tick a tweak to turn it on, untick it to turn it off. The change happens straight away and is logged. Original values are backed up the first time, so unticking puts them back. Tweaks stay in effect when this app is closed.' 12 8 ($W - 24) 40 'Top,Left,Right'
    $lt.ForeColor = $script:Theme.Muted
    $ui.TweakList = New-UiListView 12 52 ($W - 24) ($H - 150) @('Tweak (ticked = on)', 360, 'Category', 90, 'Status', 110, 'Takes effect', 130, 'Backup saved', 100) $true
    $ui.TweakList.MultiSelect = $false
    $ui.TweakDesc = New-UiLabel 'Select a tweak to see what it does.' 12 ($H - 92) ($W - 24) 44 'Bottom,Left,Right'
    $ui.TweakDesc.BorderStyle = 'FixedSingle'; $ui.TweakDesc.Padding = New-Object System.Windows.Forms.Padding(6); $ui.TweakDesc.BackColor = [System.Drawing.Color]::White
    $ui.BtnTweakRefresh = New-UiButton 'Refresh status' 12 ($H - 40) 130 30 'Bottom,Left' $true
    $ui.BtnTweakRevert = New-UiButton 'Undo all tweaks made here' 150 ($H - 40) 190 30 'Bottom,Left'
    $ui.BtnRestorePoint = New-UiButton 'Create restore point' 348 ($H - 40) 170 30 'Bottom,Left'
    $ui.TweakUserNote = New-UiLabel '' 528 ($H - 44) ($W - 540) 40 'Bottom,Left,Right'
    $ui.TweakUserNote.ForeColor = $script:Theme.Bad
    $cTw.Controls.AddRange(@($lt, $ui.TweakList, $ui.TweakDesc, $ui.BtnTweakRefresh, $ui.BtnTweakRevert, $ui.BtnRestorePoint, $ui.TweakUserNote))

    # ================= Log tab =================
    $ui.BtnLogRefresh = New-UiButton 'Refresh' 12 10 90 30
    $ui.BtnLogFolder = New-UiButton 'Open logs folder' 108 10 130 30
    $ui.BtnLogClear = New-UiButton 'Clear log' 244 10 90 30
    $ll = New-UiLabel 'Level:' 350 16 44
    $ui.LogLevel = New-Object System.Windows.Forms.ComboBox
    $ui.LogLevel.DropDownStyle = 'DropDownList'; $ui.LogLevel.Location = UiPt 396 13; $ui.LogLevel.Size = UiSz 110 24
    [void]$ui.LogLevel.Items.AddRange(@('Disabled', 'Info', 'Debug'))
    $ui.LogLevel.SelectedItem = [string]$script:AppSettings.LogLevel
    $ui.LogAuto = New-Object System.Windows.Forms.CheckBox
    $ui.LogAuto.Text = 'Refresh automatically'; $ui.LogAuto.Location = UiPt 522 15; $ui.LogAuto.Size = UiSz 180 22; $ui.LogAuto.Checked = $true
    $ui.LogBox = New-Object System.Windows.Forms.TextBox
    $ui.LogBox.Multiline = $true; $ui.LogBox.ReadOnly = $true; $ui.LogBox.ScrollBars = 'Both'; $ui.LogBox.WordWrap = $false
    $ui.LogBox.Font = New-Object System.Drawing.Font('Consolas', 9); $ui.LogBox.BackColor = [System.Drawing.Color]::FromArgb(250, 250, 251)
    $ui.LogBox.Location = UiPt 12 48; $ui.LogBox.Size = UiSz ($W - 24) ($H - 60); $ui.LogBox.Anchor = 'Top,Bottom,Left,Right'
    $cLog.Controls.AddRange(@($ui.BtnLogRefresh, $ui.BtnLogFolder, $ui.BtnLogClear, $ll, $ui.LogLevel, $ui.LogAuto, $ui.LogBox))
    $ui.LogTimer = New-Object System.Windows.Forms.Timer
    $ui.LogTimer.Interval = 2000

    # ================= Joystick IDs tab =================
    $ih = New-UiLabel "Windows gives every game controller an ID (1-16). Games and Game Controllers (joy.cpl) only see controllers whose ID works. Each ID is checked here; problems can be fixed, IDs can be moved or swapped, and the whole list can be rebuilt. Every change saves a backup first." 12 8 ($W - 24) 36 'Top,Left,Right'
    $ui.IdList = New-UiListView 12 48 ($W - 24) 300 @('ID', 44, 'Status', 300, 'Controller', 250, 'VID:PID', 90, 'Windows sees', 130, 'Used by profiles', 240) $false
    $ui.IdProblems = New-UiLabel '' 12 ($H - 260) ($W - 200) 60 'Bottom,Left,Right'
    $ui.BtnIdRepair = New-UiButton 'Repair && reboot...' ($W - 176) ($H - 258) 164 36 'Bottom,Right' $true
    $ui.IdShowEmpty = New-Object System.Windows.Forms.CheckBox
    $ui.IdShowEmpty.Text = 'Show empty IDs'; $ui.IdShowEmpty.Location = UiPt 12 ($H - 196); $ui.IdShowEmpty.Size = UiSz 160 24; $ui.IdShowEmpty.Anchor = 'Bottom,Left'
    $ui.IdUserNote = New-UiLabel '' 180 ($H - 194) ($W - 192) 40 'Bottom,Left,Right'
    $ui.IdUserNote.ForeColor = $script:Theme.Warn

    $y1 = $H - 150
    $ui.BtnIdRefresh = New-UiButton 'Refresh' 12 $y1 100 30 'Bottom,Left'
    $lmv = New-UiLabel 'Move selected to ID' 128 ($y1 + 6) 130 20 'Bottom,Left'
    $ui.IdMoveTo = New-Object System.Windows.Forms.ComboBox
    $ui.IdMoveTo.DropDownStyle = 'DropDownList'; $ui.IdMoveTo.Location = UiPt 260 ($y1 + 3); $ui.IdMoveTo.Size = UiSz 56 24; $ui.IdMoveTo.Anchor = 'Bottom,Left'
    for ($n = 1; $n -le 16; $n++) { [void]$ui.IdMoveTo.Items.Add([string]$n) }
    $ui.IdMoveTo.SelectedIndex = 0
    $ui.BtnIdMove = New-UiButton 'Move / swap' 322 $y1 110 30 'Bottom,Left'
    $ui.BtnIdClear = New-UiButton 'Clear ID' 438 $y1 100 30 'Bottom,Left'
    $ui.BtnIdReset = New-UiButton 'Reset cache' 544 $y1 100 30 'Bottom,Left'
    $ui.BtnIdDiag = New-UiButton 'Diagnose' 650 $y1 96 30 'Bottom,Left'
    $ui.BtnIdResetAll = New-UiButton 'Reset all DirectInput data' 752 $y1 190 30 'Bottom,Left'
    $ui.BtnIdFix = New-UiButton 'Fix problems' ($W - 152) $y1 140 30 'Bottom,Right' $true

    $y2 = $H - 108
    $lr = New-UiLabel 'Reset tools:' 12 ($y2 + 6) 90 20 'Bottom,Left'
    $ui.BtnIdReconnect = New-UiButton 'Reconnect controllers' 104 $y2 150 30 'Bottom,Left'
    $ui.BtnIdRebuild = New-UiButton 'Rebuild all IDs' 260 $y2 120 30 'Bottom,Left'
    $ui.BtnIdGhosts = New-UiButton 'Remove ghost devices' 386 $y2 160 30 'Bottom,Left'
    $ui.BtnIdUnplug = New-UiButton 'Unplug && clean up...' 552 $y2 160 30 'Bottom,Left'
    $ui.BtnIdRestore = New-UiButton 'Restore backup' 718 $y2 116 30 'Bottom,Left'
    $ui.BtnIdBackups = New-UiButton 'Backups' 840 $y2 90 30 'Bottom,Left'
    $ui.BtnIdJoyCpl = New-UiButton 'Game Controllers' ($W - 152) $y2 140 30 'Bottom,Right'

    $ui.IdTips = New-UiLabel "Tips: activate the profile that uses a controller before fixing it (disabled controllers can't be tested). IDs are stored per controller model, so two identical controllers can't be told apart. Moving IDs can change which controller a game treats as joystick 1, so check your bindings afterwards." 12 ($H - 64) ($W - 24) 54 'Bottom,Left,Right'
    $ui.IdTips.ForeColor = $script:Theme.Muted
    $cIds.Controls.AddRange(@($ih, $ui.IdList, $ui.IdProblems, $ui.BtnIdRepair, $ui.IdShowEmpty, $ui.IdUserNote, $ui.BtnIdRefresh, $lmv, $ui.IdMoveTo, $ui.BtnIdMove, $ui.BtnIdClear, $ui.BtnIdReset, $ui.BtnIdDiag, $ui.BtnIdResetAll, $ui.BtnIdFix, $lr, $ui.BtnIdReconnect, $ui.BtnIdRebuild, $ui.BtnIdGhosts, $ui.BtnIdUnplug, $ui.BtnIdRestore, $ui.BtnIdBackups, $ui.BtnIdJoyCpl, $ui.IdTips))
    $ui.IdList.Size = UiSz ($W - 24) ($H - 260 - 48 - 8)

    # ================= USB Ports tab =================
    $uh = New-UiLabel "Every USB controller, hub and port, with game controllers highlighted. Too many devices on one controller, or controllers behind several hubs, can make Windows drop devices. Hover over an entry to see its device ID and location." 12 8 ($W - 24) 36 'Top,Left,Right'
    $ui.BtnUsbRefresh = New-UiButton 'Refresh' 12 48 100 30
    $ui.UsbOnlyGames = New-Object System.Windows.Forms.CheckBox
    $ui.UsbOnlyGames.Text = 'Only branches with game controllers'; $ui.UsbOnlyGames.Location = UiPt 124 52; $ui.UsbOnlyGames.Size = UiSz 260 24
    $ui.UsbDetails = New-Object System.Windows.Forms.CheckBox
    $ui.UsbDetails.Text = 'Show interfaces and HID details'; $ui.UsbDetails.Location = UiPt 390 52; $ui.UsbDetails.Size = UiSz 240 24
    $ui.BtnUsbExpand = New-UiButton 'Expand all' 640 48 100 30
    $ui.BtnUsbCollapse = New-UiButton 'Collapse' 746 48 90 30
    $ui.BtnUsbCopy = New-UiButton 'Copy as text' ($W - 132) 48 120 30 'Top,Right'
    $ui.UsbTree = New-Object System.Windows.Forms.TreeView
    $ui.UsbTree.Location = UiPt 12 86; $ui.UsbTree.Size = UiSz ($W - 24) ($H - 86 - 150); $ui.UsbTree.Anchor = 'Top,Bottom,Left,Right'
    $ui.UsbTree.ShowNodeToolTips = $true; $ui.UsbTree.HideSelection = $false; $ui.UsbTree.Font = $ui.Font
    $lus = New-UiLabel 'Where each game controller is plugged in:' 12 ($H - 142) 400 20 'Bottom,Left'
    $lus.Font = $ui.FontBold
    $ui.UsbSummary = New-Object System.Windows.Forms.TextBox
    $ui.UsbSummary.Multiline = $true; $ui.UsbSummary.ReadOnly = $true; $ui.UsbSummary.ScrollBars = 'Vertical'; $ui.UsbSummary.WordWrap = $true
    $ui.UsbSummary.Location = UiPt 12 ($H - 118); $ui.UsbSummary.Size = UiSz ($W - 24) 106; $ui.UsbSummary.Anchor = 'Bottom,Left,Right'
    $ui.UsbSummary.Font = New-Object System.Drawing.Font('Consolas', 9); $ui.UsbSummary.BackColor = [System.Drawing.Color]::White
    $cUsb.Controls.AddRange(@($uh, $ui.BtnUsbRefresh, $ui.UsbOnlyGames, $ui.UsbDetails, $ui.BtnUsbExpand, $ui.BtnUsbCollapse, $ui.BtnUsbCopy, $ui.UsbTree, $lus, $ui.UsbSummary))

    # Dock every canvas into its page now that all controls are placed
    foreach ($pair in @(@($pgDash, $cDash), @($pgProf, $cProf), @($pgDev, $cDev), @($pgTest, $cTest), @($pgIds, $cIds), @($pgUsb, $cUsb), @($pgAud, $cAud), @($pgMic, $cMic), @($pgTw, $cTw), @($pgLog, $cLog), @($pc, $cPc), @($pau, $cPau), @($pp, $cPp))) {
        Attach-UiCanvas $pair[0] $pair[1]
    }

    Set-UiTips
    Register-ManagerEvents
    $ui.Ready = $true
    Write-Log 'Manager window created.' 'Debug'
}

function Show-Manager([string]$Tab = '') {
    try {
        if (-not $script:UI -or -not $script:UI.Ready -or $script:UI.Form.IsDisposed) {
            # A window left half-built by an earlier error is thrown away and built again
            if ($script:UI -and $script:UI.Form) { try { $script:Exiting = $true; $script:UI.Form.Dispose() } catch { } finally { $script:Exiting = $false } }
            $script:UI = $null
            Initialize-ManagerWindow
        }
        $f = $script:UI.Form
        if (-not $f.Visible) { $f.Show() }
        if ($f.WindowState -eq [System.Windows.Forms.FormWindowState]::Minimized) { $f.WindowState = 'Normal' }
        $f.Activate()
        if ($Tab) { $script:UI.Tabs.SelectedTab = $script:UI.Tabs.TabPages[$Tab] }
        Refresh-ProfileList
        Update-ManagerHeader
        $script:UI.LogTimer.Start()
        $script:UI.DashTimer.Start()
        if ($script:UI.Tabs.SelectedTab.Name -eq 'Dashboard') { Fill-DashProfileCombo; Update-Dashboard }
        if ($script:UI.Tabs.SelectedTab.Name -eq 'Test') { Start-JoyTest }
        if ($null -eq $script:DeviceCache -and -not $script:UI.ScanRunning) { Request-DeviceScan $false }
    } catch {
        $msg = $_.Exception.Message
        $where = $_.InvocationInfo.PositionMessage
        Write-Log "Manager window error: $msg $where"
        [void][System.Windows.Forms.MessageBox]::Show("The manager window couldn't open:`n$msg`n`n$where`n`nDetails are in service_log.txt.", $script:AppName,
            [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error)
    }
}

# ---------- Profile actions ----------
function New-ProfileFromUi {
    $raw = [Microsoft.VisualBasic.Interaction]::InputBox('Name for the new profile (e.g. Space, Racing, Flight):', $script:AppName, '')
    $name = ([string]$raw).Trim()
    if (-not $name) { return }
    if ($script:Profiles | Where-Object { $_.Name -ieq $name }) {
        [void][System.Windows.Forms.MessageBox]::Show("A profile named '$name' already exists.", $script:AppName)
        return
    }
    $np = New-ProfileObject $name
    [void]$script:Profiles.Add($np)
    Save-Config
    Write-Log "Created profile '$name' (manager)."
    Rebuild-ContextMenu
    Refresh-ProfileList $np
    $script:UI.ProfileTabs.SelectedIndex = 0
    $script:UI.StatusText.Text = "Profile '$name' created. Tick its controllers, then add the programs that should trigger it."
}

function Rename-ProfileFromUi {
    $p = Get-SelectedProfile
    if (-not $p) { return }
    $raw = [Microsoft.VisualBasic.Interaction]::InputBox('New name for the profile:', $script:AppName, $p.Name)
    $name = ([string]$raw).Trim()
    if (-not $name -or $name -ceq $p.Name) { return }
    if ($script:Profiles | Where-Object { $_.Name -ieq $name -and $_ -ne $p }) {
        [void][System.Windows.Forms.MessageBox]::Show("A profile named '$name' already exists.", $script:AppName)
        return
    }
    if ($script:ActiveProfileName -eq $p.Name) { $script:ActiveProfileName = $name }
    if ($script:ManualOverrideName -eq $p.Name) { $script:ManualOverrideName = $name }
    if ($script:ProfileStats.ContainsKey($p.Name)) {
        $script:ProfileStats[$name] = $script:ProfileStats[$p.Name]
        $script:ProfileStats.Remove($p.Name)
    }
    Write-Log "Renamed profile '$($p.Name)' to '$name'."
    $p.Name = $name
    Save-Config
    Rebuild-ContextMenu
    Refresh-ProfileList $p
    $script:UI.ProfileTitle.Text = $name
    Update-Tooltip
}

function Remove-ProfileFromUi {
    $p = Get-SelectedProfile
    if (-not $p) { return }
    $ans = [System.Windows.Forms.MessageBox]::Show("Delete the profile '$($p.Name)'?", $script:AppName,
        [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Warning)
    if ($ans -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    if ($script:ManualOverrideName -eq $p.Name) { $script:ManualOverrideName = '' }
    if ($script:ActiveProfileName -eq $p.Name) { Apply-ProfileState -TargetProfileName '' }
    [void]$script:Profiles.Remove($p)
    $script:ProfileStats.Remove($p.Name)
    $script:UI.CtlDirty = $false
    Save-Config
    Write-Log "Deleted profile '$($p.Name)' (manager)."
    Rebuild-ContextMenu
    Refresh-ProfileList
    Update-Tooltip
}

function Move-ProfileFromUi([int]$Delta) {
    $p = Get-SelectedProfile
    if (-not $p) { return }
    $i = $script:Profiles.IndexOf($p)
    $j = $i + $Delta
    if ($j -lt 0 -or $j -ge $script:Profiles.Count) { return }
    $script:Profiles.RemoveAt($i)
    $script:Profiles.Insert($j, $p)
    Save-Config
    Rebuild-ContextMenu
    Refresh-ProfileList $p
}

function Copy-ProfileFromUi {
    $p = Get-SelectedProfile
    if (-not $p) { return }
    $c = Copy-ProfileObject $p (Get-UniqueProfileName "$($p.Name) copy")
    [void]$script:Profiles.Insert($script:Profiles.IndexOf($p) + 1, $c)
    Save-Config
    Rebuild-ContextMenu
    Refresh-ProfileList $c
}

function Export-ProfilesFromUi([bool]$All) {
    $list = if ($All) { @($script:Profiles) } else { @(Get-SelectedProfile | Where-Object { $_ }) }
    if ($list.Count -eq 0) { return }
    $dlg = New-Object System.Windows.Forms.SaveFileDialog
    $dlg.Filter = 'Profile export (*.json)|*.json'
    $safeName = ([string]$list[0].Name) -replace '[\\/:*?<>|"]', '_'
    $dlg.FileName = if ($All) { 'ControllerProfiles.json' } else { "$safeName.json" }
    if ($dlg.ShowDialog($script:UI.Form) -eq [System.Windows.Forms.DialogResult]::OK) {
        try {
            $payload = [pscustomobject]@{ ExportedFrom = $script:AppName; Version = $script:AppVersion; Profiles = $list }
            $payload | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $dlg.FileName -Encoding UTF8
            Write-Log "Exported $($list.Count) profile(s) to '$($dlg.FileName)'."
            $script:UI.StatusText.Text = "Exported $($list.Count) profile(s)."
        } catch {
            [void][System.Windows.Forms.MessageBox]::Show("Export failed: $($_.Exception.Message)", $script:AppName)
        }
    }
    $dlg.Dispose()
}

function Import-ProfilesFromUi {
    $dlg = New-Object System.Windows.Forms.OpenFileDialog
    $dlg.Filter = 'Profile export (*.json)|*.json|All files (*.*)|*.*'
    if ($dlg.ShowDialog($script:UI.Form) -eq [System.Windows.Forms.DialogResult]::OK) {
        try {
            $raw = Get-Content -LiteralPath $dlg.FileName -Raw | ConvertFrom-Json
            $items = if ($raw.Profiles) { @($raw.Profiles) } elseif ($raw.Name) { @($raw) } else { @() }
            $added = @()
            foreach ($r in $items) {
                if (-not $r.Name) { continue }
                $np = ConvertTo-ProfileObject $r
                $np.Name = Get-UniqueProfileName $np.Name
                [void]$script:Profiles.Add($np)
                $added += $np
            }
            Save-Config
            Rebuild-ContextMenu
            if ($added.Count -gt 0) { Refresh-ProfileList $added[0] }
            Write-Log "Imported $($added.Count) profile(s) from '$($dlg.FileName)'."
            [void][System.Windows.Forms.MessageBox]::Show(
                "Imported $($added.Count) profile(s).`n`nController IDs are specific to the PC they came from. If these profiles came from another PC, re-tick the controllers on each profile's Controllers page.",
                $script:AppName)
        } catch {
            [void][System.Windows.Forms.MessageBox]::Show("Import failed: $($_.Exception.Message)", $script:AppName)
        }
    }
    $dlg.Dispose()
}

function Confirm-ControllerChanges {
    # Asks about unsaved controller ticks before the editor switches to another profile
    $ui = $script:UI
    if (-not $ui.EditorProfile -or -not (Test-ControllerPageDirty)) { $ui.CtlDirty = $false; return }
    $ans = [System.Windows.Forms.MessageBox]::Show("Save the controller changes for '$($ui.EditorProfile.Name)'?", $script:AppName,
        [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Question)
    if ($ans -eq [System.Windows.Forms.DialogResult]::Yes) { Save-ControllerPage }
    $ui.CtlDirty = $false
}

function Edit-ProfileMic($ProfileObj) {
    if (-not $ProfileObj) { return }
    $res = Show-PttSettingsDialog -Title "Mic Hotkeys - $($ProfileObj.Name)" -Current $ProfileObj.Ptt -IsProfile $true -ProfileName $ProfileObj.Name
    if ($null -eq $res) { return }
    $ProfileObj.Ptt = $res
    Save-Config
    Write-Log "Updated mic hotkeys for '$($ProfileObj.Name)' (Mode: $($res.Mode), HotkeyMode: $($res.HotkeyMode))."
    Update-PttEngine
    Update-Tooltip
    Rebuild-ContextMenu
    if ($script:UI.EditorProfile -eq $ProfileObj) { $script:UI.MicSummary.Text = "Mic hotkeys for this profile: $(Get-PttProfileSummary $ProfileObj)" }
    Fill-MicProfileList
}

# ---------- Event wiring ----------
function Register-ManagerEvents {
    $ui = $script:UI

    # ----- USB Ports tab -----
    $ui.BtnUsbRefresh.Add_Click({ if ($null -eq $script:DeviceCache) { Request-DeviceScan $false } else { Fill-UsbTree } })
    $ui.UsbOnlyGames.Add_CheckedChanged({ Fill-UsbTree })
    $ui.UsbDetails.Add_CheckedChanged({ Fill-UsbTree })
    $ui.BtnUsbExpand.Add_Click({ $script:UI.UsbTree.ExpandAll() })
    $ui.BtnUsbCollapse.Add_Click({ $script:UI.UsbTree.CollapseAll() })
    $ui.BtnUsbCopy.Add_Click({
        $t = @($script:UsbTreeText) -join "`r`n"
        $t += "`r`n`r`n" + $script:UI.UsbSummary.Text
        if ($t.Trim()) { [System.Windows.Forms.Clipboard]::SetText($t); $script:UI.StatusText.Text = 'USB tree copied to the clipboard.' }
    })


    # ----- Joystick IDs tab -----
    $ui.IdList.Add_SelectedIndexChanged({
        Update-JoyIdButtons
        $r = Get-SelectedJoyIdRow
        if ($r -and $r.Slot -gt 0) { $script:UI.IdMoveTo.SelectedIndex = $r.Slot - 1 }
    })
    $ui.IdShowEmpty.Add_CheckedChanged({ Fill-JoyIdList })
    $ui.BtnIdRefresh.Add_Click({ Refresh-JoyIds $true })
    $ui.BtnIdMove.Add_Click({
        $r = Get-SelectedJoyIdRow
        if (-not $r) { return }
        $to = $script:UI.IdMoveTo.SelectedIndex + 1
        if ($r.Slot -gt 0 -and $to -eq $r.Slot) { [void][System.Windows.Forms.MessageBox]::Show("It's already ID $to. Pick a different ID.", $script:AppName); return }
        if (@($r.Devices).Count -gt 0) { Invoke-JoyIdAction { Move-ControllerToId $r $to } }
        elseif ($r.Slot -gt 0) { Invoke-JoyIdAction { Move-JoySlot $r.Slot $to } }
    })
    $ui.BtnIdClear.Add_Click({
        $r = Get-SelectedJoyIdRow
        if ($r -and $r.Slot -gt 0) { Invoke-JoyIdAction { Clear-JoySlotFromUi $r.Slot } }
    })
    $ui.BtnIdReset.Add_Click({
        $r = Get-SelectedJoyIdRow
        if ($r -and $r.VidPid) { Invoke-JoyIdAction { Reset-DirectInputCache @($r.VidPid) } }
    })
    $ui.BtnIdFix.Add_Click({ Invoke-JoyIdAction { Invoke-JoyIdFix } })
    $ui.BtnIdResetAll.Add_Click({ Invoke-JoyIdAction { Reset-AllDirectInputData } })
    $ui.BtnIdRepair.Add_Click({ Invoke-JoyIdAction { Invoke-FullControllerRepair } })
    $ui.BtnIdDiag.Add_Click({
        $r = Get-SelectedJoyIdRow
        if ($r -and $r.VidPid) { try { Invoke-ControllerDiagnosis $r } catch { Write-Log "Diagnose failed: $($_.Exception.Message)"; [void][System.Windows.Forms.MessageBox]::Show("Diagnose failed: $($_.Exception.Message)", $script:AppName) } }
    })
    $ui.IdList.Add_DoubleClick({ $script:UI.BtnIdDiag.PerformClick() })
    $idMenu = New-Object System.Windows.Forms.ContextMenuStrip
    $miRereg = $idMenu.Items.Add('Re-register joystick (switch its other interfaces off briefly)')
    $miDiag = $idMenu.Items.Add('Diagnose')
    $miRereg.Add_Click({
        $r = Get-SelectedJoyIdRow
        $d = @($r.Devices | Where-Object { $_.Status -eq 'Enabled' } | Select-Object -First 1)
        if ($d.Count -eq 0) { [void][System.Windows.Forms.MessageBox]::Show('Select an enabled controller first.', $script:AppName); return }
        Invoke-JoyIdAction {
            Invoke-WithPollerHeld {
                Set-Busy "Re-registering $($d[0].ActualProductName)..."
                $ok = $false
                try { $ok = Invoke-JoystickReRegister ([string]$d[0].InstanceId) ([string]$d[0].ActualProductName) } finally { Clear-Busy }
                $msg = if ($ok) { "$($d[0].ActualProductName) is now seen by games." } else { "$($d[0].ActualProductName) is still not seen by games (or it has no other interface to switch off). Run Diagnose for details." }
                [void][System.Windows.Forms.MessageBox]::Show($msg, "$($script:AppName) - Re-register")
            }
        }
    })
    $miDiag.Add_Click({ $script:UI.BtnIdDiag.PerformClick() })
    $ui.IdList.ContextMenuStrip = $idMenu
    $ui.BtnIdReconnect.Add_Click({
        $devs = @(Get-PresentGameControllers -EnabledOnly)
        if ($devs.Count -eq 0) { [void][System.Windows.Forms.MessageBox]::Show('No enabled game controllers found.', $script:AppName); return }
        if (-not (Confirm-Action 'Reconnect controllers' "Switch these controllers off and back on, one at a time?`n`n- $((@($devs | ForEach-Object { $_.ActualProductName })) -join "`n- ")`n`nClose games first; they may lose the controllers until restarted.")) { return }
        Invoke-JoyIdAction { Invoke-WithPollerHeld { Invoke-ControllerReconnect $devs 1500 'Reconnecting controllers' } }
    })
    $ui.BtnIdRebuild.Add_Click({ Invoke-JoyIdAction { Invoke-JoyIdRebuild } })
    $ui.BtnIdGhosts.Add_Click({ Invoke-JoyIdAction { Remove-GhostDevices } })
    $ui.BtnIdUnplug.Add_Click({
        $r = Get-SelectedJoyIdRow
        if (-not $r -or -not $r.VidPid) { [void][System.Windows.Forms.MessageBox]::Show('Select the controller to clean up in the list first.', $script:AppName); return }
        Invoke-JoyIdAction { Show-UnplugCleanup $r }
    })
    $ui.BtnIdRestore.Add_Click({ Invoke-JoyIdAction { Restore-JoyBackup } })
    $ui.BtnIdBackups.Add_Click({
        if (-not (Test-Path -LiteralPath $script:JoyBackupDir)) { New-Item -ItemType Directory -Path $script:JoyBackupDir -Force | Out-Null }
        Start-Process explorer.exe $script:JoyBackupDir
    })
    $ui.BtnIdJoyCpl.Add_Click({ Start-Process control.exe 'joy.cpl' })


    $ui.Form.Add_FormClosing({
        param($s, $e)
        if (-not $script:Exiting -and $e.CloseReason -eq [System.Windows.Forms.CloseReason]::UserClosing) {
            Confirm-ControllerChanges
            $e.Cancel = $true
            Stop-JoyTest
            $script:UI.Form.Hide()
            $script:UI.LogTimer.Stop()
            $script:UI.DashTimer.Stop()
            if ($script:ProcWatchLoaded) { try { [ProcWatch]::TrimMemory() } catch { } }
        }
    })

    $ui.BtnPause.Add_Click({
        $script:IsPaused = -not $script:IsPaused
        Write-Log $(if ($script:IsPaused) { 'Polling paused by user.' } else { 'Polling resumed by user.' })
        Update-Tooltip
        Rebuild-ContextMenu
    })
    $ui.BtnSettings.Add_Click({ try { Show-SettingsDialog } catch { Write-Log "Settings error: $($_.Exception.Message)" } })

    $ui.Tabs.Add_SelectedIndexChanged({
        $name = $script:UI.Tabs.SelectedTab.Name
        if ($name -eq 'Test') { Start-JoyTest } else { Suspend-JoyTest }
        switch ($name) {
            'Dashboard' { Fill-DashProfileCombo; Update-Dashboard }
            'Devices' { if ($null -eq $script:DeviceCache) { Request-DeviceScan $script:UI.DevAllHid.Checked } else { Fill-DeviceList } }
            'Usb'     { if ($null -eq $script:DeviceCache) { if (-not $script:UI.ScanRunning) { Request-DeviceScan $false } } else { Fill-UsbTree } }
            'Ids'     {
                if ($null -eq $script:DeviceCache) { if (-not $script:UI.ScanRunning) { Request-DeviceScan $false } } else { Fill-JoyIdList }
                if (-not $script:UI.IdUserChecked) {
                    $script:UI.IdUserChecked = $true
                    if (Get-InteractiveUserWarning) { $script:UI.IdUserNote.Text = "This app runs as '$([Environment]::UserName)', not the signed-in account. Joystick IDs are stored per account, so changes here affect '$([Environment]::UserName)'. Run the app as the signed-in user for ID changes to reach your games." }
                }
            }
            'Audio'   { Fill-MainAudio }
            'Mic'     { Fill-MicProfileList; Update-MicTab }
            'Tweaks'  {
                if (-not $script:UI.TweaksLoaded) {
                    $script:UI.TweaksLoaded = $true
                    $script:UI.TweakUserNote.Text = Get-InteractiveUserWarning
                    Refresh-TweakList
                }
            }
            'Log'     { Refresh-LogView }
        }
    })

    # ----- Profiles list -----
    $ui.ProfileList.Add_DrawItem({
        param($s, $e)
        try {
            if ($e.Index -lt 0 -or $e.Index -ge $script:Profiles.Count) { return }
            $p = $script:Profiles[$e.Index]
            $g = $e.Graphics
            $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
            $b = $e.Bounds
            $sel = (($e.State -band [System.Windows.Forms.DrawItemState]::Selected) -ne 0)
            $bg = if ($sel) { $script:Theme.AccentBg } else { [System.Drawing.Color]::White }
            $br = New-Object System.Drawing.SolidBrush($bg); $g.FillRectangle($br, $b); $br.Dispose()
            if ($sel) { $br = New-Object System.Drawing.SolidBrush($script:Theme.Accent); $g.FillRectangle($br, $b.X, $b.Y, 4, $b.Height); $br.Dispose() }
            $dot = if ($script:ManualOverrideName -eq $p.Name) { $script:Theme.Accent } elseif ($script:ActiveProfileName -eq $p.Name) { $script:Theme.Ok } else { [System.Drawing.Color]::FromArgb(205, 209, 215) }
            $br = New-Object System.Drawing.SolidBrush($dot); $g.FillEllipse($br, ($b.X + 12), ($b.Y + 16), 10, 10); $br.Dispose()
            [System.Windows.Forms.TextRenderer]::DrawText($g, [string]$p.Name, $script:UI.FontBold, (UiPt ($b.X + 30) ($b.Y + 4)), [System.Drawing.Color]::FromArgb(25, 30, 40))
            [System.Windows.Forms.TextRenderer]::DrawText($g, (Get-ProfileSubtitle $p), $script:UI.FontSmall, (UiPt ($b.X + 30) ($b.Y + 24)), $script:Theme.Muted)
            $pen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(236, 238, 241))
            $g.DrawLine($pen, $b.X, ($b.Bottom - 1), $b.Right, ($b.Bottom - 1)); $pen.Dispose()
        } catch { }
    })
    $ui.ProfileList.Add_SelectedIndexChanged({
        if ($script:UI.SuppressSelect) { return }
        $p = Get-SelectedProfile
        if ($p -eq $script:UI.EditorProfile) { return }
        Confirm-ControllerChanges
        Load-ProfileEditor
        Update-ManagerHeader
    })
    $ui.ProfileList.Add_DoubleClick({ Rename-ProfileFromUi })

    $ui.BtnNew.Add_Click({ Confirm-ControllerChanges; New-ProfileFromUi })
    $ui.BtnDup.Add_Click({ Confirm-ControllerChanges; Copy-ProfileFromUi })
    $ui.BtnDelete.Add_Click({ Remove-ProfileFromUi })
    $ui.BtnUp.Add_Click({ Move-ProfileFromUi -1 })
    $ui.BtnDown.Add_Click({ Move-ProfileFromUi 1 })
    $ui.BtnRename.Add_Click({ Rename-ProfileFromUi })
    $ui.BtnImport.Add_Click({ Confirm-ControllerChanges; Import-ProfilesFromUi })
    $ui.ExportMenu = New-Object System.Windows.Forms.ContextMenuStrip
    $miExpOne = $ui.ExportMenu.Items.Add('Export the selected profile...')
    $miExpAll = $ui.ExportMenu.Items.Add('Export all profiles...')
    $miExpOne.Add_Click({ Export-ProfilesFromUi $false })
    $miExpAll.Add_Click({ Export-ProfilesFromUi $true })
    $ui.BtnExport.Add_Click({ $script:UI.ExportMenu.Show($script:UI.BtnExport, (UiPt 0 $script:UI.BtnExport.Height)) })
    $ui.ProfileManual.Add_Click({
        $p = Get-SelectedProfile
        if (-not $p) { return }
        if ($script:ManualOverrideName -eq $p.Name) {
            $script:ManualOverrideName = ''
            Write-Log "Manual override disabled for '$($p.Name)'."
            Check-Pollers
        } else {
            $script:ManualOverrideName = $p.Name
            Write-Log "Manual override enabled for '$($p.Name)'."
            Set-Busy "Activating '$($p.Name)'..."
            try { Apply-ProfileState -TargetProfileName $p.Name -ForceReapply $true } finally { Clear-Busy "'$($p.Name)' is active (manual)." }
        }
        Update-Tooltip
        Rebuild-ContextMenu
    })

    $ui.ProfileTabs.Add_SelectedIndexChanged({
        if ($script:UI.ProfileTabs.SelectedTab.Name -eq 'Controllers' -and $null -eq $script:DeviceCache) { Request-DeviceScan $false }
    })

    # ----- Controllers page -----
    $ui.CtlList.Add_ItemChecked({
        param($s, $e)
        # Windows replays every tick while it creates the list on screen (first visit to the tab): not a user change
        if ($script:UI.SuppressCheck -or -not $s.Created) { return }
        $script:UI.CtlDirty = $true
        Update-ControllerOrderNumbers
    })
    $ui.BtnCtlUp.Add_Click({ Move-ControllerItem -1 })
    $ui.BtnCtlDown.Add_Click({ Move-ControllerItem 1 })
    $ui.BtnCtlRefresh.Add_Click({ Request-DeviceScan ($script:UI.CtlAllHid.Checked -or $script:UI.DevAllHid.Checked) })
    $ui.CtlAllHid.Add_CheckedChanged({
        if ($script:UI.CtlAllHid.Checked -and -not $script:UI.ScanWasAll) { Request-DeviceScan $true } else { Fill-ControllerList }
    })
    $ui.CtlEnforce.Add_Click({ $script:UI.CtlDirty = $true })
    $ui.CtlDelay.Add_ValueChanged({ $script:UI.CtlDirty = $true })
    $ui.BtnCtlSave.Add_Click({ Save-ControllerPage })
    $ui.BtnOrderNow.Add_Click({
        $p = $script:UI.EditorProfile
        if (-not $p) { return }
        if ($script:ActiveProfileName -ne $p.Name) {
            [void][System.Windows.Forms.MessageBox]::Show("'$($p.Name)' isn't active right now. Start one of its trigger programs or click 'Activate now (manual)' first, so its controllers are the ones in use.", $script:AppName)
            return
        }
        if (Test-ControllerPageDirty) { Save-ControllerPage }
        if (@($p.DeviceIds).Count -lt 2) {
            [void][System.Windows.Forms.MessageBox]::Show('Tick at least two controllers to set an order.', $script:AppName)
            return
        }
        Invoke-DeviceOrder $p
        $script:UI.StatusText.Text = "Controllers re-enabled in order. Check the order in Game Controllers (joy.cpl) or in your game."
        Request-DeviceScan $script:UI.ScanWasAll
    })
    $joy = { try { Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\control.exe') -ArgumentList 'joy.cpl' } catch { } }
    $ui.BtnJoy.Add_Click($joy)
    $ui.BtnDevJoy.Add_Click($joy)

    # ----- Triggers & Apps page -----
    $ui.CloseRestart.Add_Click({
        $p = $script:UI.EditorProfile
        if (-not $p) { return }
        $p.Perf.RestartClosedApps = $script:UI.CloseRestart.Checked
        Save-Config
    })

    # ----- Audio & Mic page -----
    $ui.BtnPAudRefresh.Add_Click({ if ($script:UI.EditorProfile) { Fill-ProfileAudio } })
    $ui.BtnPAudSave.Add_Click({
        $p = $script:UI.EditorProfile
        if (-not $p) { return }
        $o = Get-ComboAudioChoice $script:UI.PAudOut $script:UI.PAudOutIds
        $i = Get-ComboAudioChoice $script:UI.PAudIn $script:UI.PAudInIds
        $p.AudioOutputId = $o.Id; $p.AudioOutputName = $o.Name
        $p.AudioInputId = $i.Id; $p.AudioInputName = $i.Name
        Save-Config
        Rebuild-ContextMenu
        Write-Log "Updated audio devices for '$($p.Name)' (Output: '$($o.Name)', Input: '$($i.Name)')."
        if ($script:ActiveProfileName -eq $p.Name) { Set-AudioForProfile $p }
        $script:UI.StatusText.Text = 'Audio saved.'
    })
    $ui.BtnMicEdit.Add_Click({ Edit-ProfileMic $script:UI.EditorProfile })

    # ----- Performance page -----
    $ui.BtnPerfSave.Add_Click({
        $p = $script:UI.EditorProfile
        if (-not $p) { return }
        $idx = $script:UI.PerfPlan.SelectedIndex
        $guid = if ($idx -ge 0) { [string]$script:UI.PlanIds[$idx] } else { '' }
        $p.Perf.PowerPlan = $guid
        $p.Perf.PowerPlanName = if ($guid) { ([string]$script:UI.PerfPlan.Items[$idx]) -replace '\s+\((current|missing)\)$', '' } else { '' }
        $p.Perf.UsbSuspendOff = $script:UI.PerfUsb.Checked
        $p.Perf.MouseAccelOff = $script:UI.PerfMouse.Checked
        $p.Perf.FlushDns = $script:UI.PerfDns.Checked
        $p.Perf.TriggerPriority = $script:PriorityChoices[[Math]::Max(0, $script:UI.PerfPrio.SelectedIndex)]
        Save-Config
        Write-Log "Updated performance options for '$($p.Name)' (plan '$($p.Perf.PowerPlanName)', USB suspend off $($p.Perf.UsbSuspendOff), mouse accel off $($p.Perf.MouseAccelOff), DNS flush $($p.Perf.FlushDns), priority $($p.Perf.TriggerPriority))."
        if ($script:ActiveProfileName -eq $p.Name) {
            Set-Busy "Applying performance options for '$($p.Name)'..."
            try { Restore-PerfState; Apply-PerfForProfile $p; Update-TriggerPriority } finally { Clear-Busy 'Performance options saved and applied.' }
            $script:UI.PlanCache = $null
        } else {
            $script:UI.StatusText.Text = 'Performance options saved. They apply when the profile activates.'
        }
    })

    # ----- Devices tab -----
    $ui.BtnDevRefresh.Add_Click({ Request-DeviceScan ($script:UI.CtlAllHid.Checked -or $script:UI.DevAllHid.Checked) })
    $ui.DevAllHid.Add_CheckedChanged({
        if ($script:UI.DevAllHid.Checked -and -not $script:UI.ScanWasAll) { Request-DeviceScan $true } else { Fill-DeviceList }
    })
    $ui.BtnDevEnable.Add_Click({ Set-SelectedDevicesState $true })
    $ui.BtnDevDisable.Add_Click({ Set-SelectedDevicesState $false })
    $ui.BtnDevCopy.Add_Click({
        $ids = @($script:UI.DevList.SelectedItems | ForEach-Object { [string]$_.Tag })
        if ($ids.Count -gt 0) { [System.Windows.Forms.Clipboard]::SetText(($ids -join "`r`n")); $script:UI.StatusText.Text = "Copied $($ids.Count) instance ID(s)." }
    })
    $ui.BtnDevMgr.Add_Click({ try { Start-Process -FilePath 'devmgmt.msc' } catch { } })

    # ----- Audio tab -----
    $ui.BtnMAudRefresh.Add_Click({ Fill-MainAudio })
    $ui.BtnMAudSave.Add_Click({
        $o = Get-ComboAudioChoice $script:UI.MAudOut $script:UI.MAudOutIds
        $i = Get-ComboAudioChoice $script:UI.MAudIn $script:UI.MAudInIds
        $script:DefaultAudio.OutputId = $o.Id; $script:DefaultAudio.OutputName = $o.Name
        $script:DefaultAudio.InputId = $i.Id; $script:DefaultAudio.InputName = $i.Name
        Save-Config
        Write-Log "Updated main default audio (Output: '$($o.Name)', Input: '$($i.Name)')."
        $activeObj = $script:Profiles | Where-Object { $_.Name -eq $script:ActiveProfileName } | Select-Object -First 1
        Set-AudioForProfile $activeObj
        Fill-MainAudio
        $script:UI.StatusText.Text = 'Main default audio saved.'
    })

    # ----- Mic tab -----
    $ui.BtnMicGlobal.Add_Click({
        $res = Show-PttSettingsDialog -Title 'Global Mic Hotkey Settings' -Current $script:GlobalPtt -IsProfile $false
        if ($null -ne $res) {
            $script:GlobalPtt = $res
            Save-Config
            Write-Log "Updated global mic hotkeys (Enabled: $($res.Enabled), HotkeyMode: $($res.HotkeyMode))."
            Update-PttEngine
            Update-Tooltip
            Rebuild-ContextMenu
            Update-MicTab
        }
    })
    $ui.MicSuspend.Add_Click({
        $script:PttSuspended = $script:UI.MicSuspend.Checked
        Write-Log $(if ($script:PttSuspended) { 'Mic hotkeys suspended by user.' } else { 'Mic hotkeys resumed by user.' })
        Update-PttEngine
        Update-Tooltip
        Rebuild-ContextMenu
    })
    $editMic = {
        if ($script:UI.MicList.SelectedItems.Count -gt 0) { Edit-ProfileMic $script:UI.MicList.SelectedItems[0].Tag }
    }
    $ui.MicList.Add_DoubleClick($editMic)
    $ui.BtnMicProfile.Add_Click($editMic)

    # ----- Tweaks tab -----
    $ui.TweakList.Add_SelectedIndexChanged({
        if ($script:UI.TweakList.SelectedItems.Count -eq 0) { return }
        $d = $script:UI.TweakList.SelectedItems[0].Tag
        $script:UI.TweakDesc.Text = "$($d.Description)$(if ($d.Restart) { "  Takes full effect after: $($d.Restart.ToLower())." })"
    })
    # Ticking applies, unticking reverts. Double-clicking a row must not flip the checkbox (ListView default).
    $ui.TweakList.Add_MouseDown({
        param($s, $e)
        $script:UI.TweakDblClick = ($e.Clicks -gt 1)
    })
    $ui.TweakList.Add_ItemCheck({
        param($s, $e)
        if ($script:UI.SuppressTweak -or -not $s.Created) { return }
        if ($script:UI.TweakDblClick -or $script:UI.TweakBusy) { $e.NewValue = $e.CurrentValue }
    })
    $ui.TweakList.Add_ItemChecked({
        param($s, $e)
        # Never apply a tweak because Windows replayed a tick while creating the list
        if ($script:UI.SuppressTweak -or $script:UI.TweakBusy -or -not $s.Created -or -not $e.Item -or -not $e.Item.Tag) { return }
        Set-TweakFromItem $e.Item
    })
    $ui.BtnTweakRevert.Add_Click({ Undo-AllTweaks })
    $ui.BtnTweakRefresh.Add_Click({ Refresh-TweakList })
    $ui.BtnRestorePoint.Add_Click({
        $script:UI.BtnRestorePoint.Enabled = $false
        Start-BgTask -Name 'Creating a restore point' -Script "Checkpoint-Computer -Description 'Controller Profile Monitor tweaks' -RestorePointType MODIFY_SETTINGS -ErrorAction Stop; 'OK'" -Parameters @{} -OnDone {
            param($result, $err)
            $script:UI.BtnRestorePoint.Enabled = $true
            if ($err) {
                Write-Log "Restore point failed: $err"
                [void][System.Windows.Forms.MessageBox]::Show("The restore point could not be created:`n$err`n`nSystem Protection may be turned off for your system drive.", $script:AppName)
            } else {
                Write-Log 'Restore point created.'
                [void][System.Windows.Forms.MessageBox]::Show("Restore point requested. (Windows skips it if another restore point was created in the last 24 hours.)", $script:AppName)
            }
        }
    })

    # ----- Dashboard tab -----
    $ui.DashTimer.Add_Tick({
        $u = $script:UI
        if ($u.Form.Visible -and $u.Tabs.SelectedTab.Name -eq 'Dashboard') {
            try { Update-Dashboard } catch { Write-Log "Dashboard update error: $($_.Exception.Message)" 'Debug' }
        }
    })
    $ui.DashProfile.Add_SelectedIndexChanged({ Update-DashActivateButton })
    $ui.BtnDashActivate.Add_Click({
        $name = [string]$script:UI.DashProfile.SelectedItem
        if (-not $name) { return }
        if ($script:ManualOverrideName -eq $name) {
            $script:ManualOverrideName = ''
            Write-Log "Manual override disabled for '$name'."
            Check-Pollers
        } else {
            $script:ManualOverrideName = $name
            Write-Log "Manual override enabled for '$name'."
            Set-Busy "Activating '$name'..."
            try { Apply-ProfileState -TargetProfileName $name -ForceReapply $true } finally { Clear-Busy "'$name' is active (manual)." }
        }
        Update-Tooltip
        Rebuild-ContextMenu
        Update-Dashboard
    })
    $ui.BtnDashPause.Add_Click({
        $script:IsPaused = -not $script:IsPaused
        Write-Log $(if ($script:IsPaused) { 'Polling paused by user.' } else { 'Polling resumed by user.' })
        Update-Tooltip
        Rebuild-ContextMenu
        Update-Dashboard
    })
    $ui.BtnDashScan.Add_Click({ Request-DeviceScan ($script:UI.CtlAllHid.Checked -or $script:UI.DevAllHid.Checked) })
    $ui.BtnDashTest.Add_Click({ $script:UI.Tabs.SelectedTab = $script:UI.Tabs.TabPages['Test'] })
    $ui.BtnDashUpdate.Add_Click({ Check-ForUpdate $false; Update-Dashboard })
    $ui.DashProfiles.Add_DoubleClick({
        # Double-click a profile: open it on the Profiles tab
        if ($script:UI.DashProfiles.SelectedIndices.Count -eq 0) { return }
        $i = $script:UI.DashProfiles.SelectedIndices[0]
        if ($i -lt $script:Profiles.Count) {
            $script:UI.Tabs.SelectedTab = $script:UI.Tabs.TabPages['Profiles']
            $script:UI.ProfileList.SelectedIndex = $i
        }
    })

    # ----- Controller Test tab -----
    $ui.JoyTimer.Add_Tick({ try { Update-JoyEvents } catch { Write-Log "Controller test update error: $($_.Exception.Message)" 'Debug' } })
    $ui.JoyCombo.Add_SelectedIndexChanged({ if (-not $script:UI.JoySuppress -and $script:JoyAvailable) { Set-JoySelection } })
    $ui.BtnJoyRefresh.Add_Click({
        Stop-JoyTest
        Start-JoyTest -Force
    })
    $ui.BtnJoyAllOn.Add_Click({
        try { if ($script:AllOnTest) { Restore-AfterAllControllersTest } else { Enable-AllControllersForTest } }
        catch { Write-Log "Enable all controllers failed: $($_.Exception.Message)"; Clear-Busy }
    })
    $ui.BtnJoyActivate.Add_Click({
        $prof = Get-JoyTargetProfile
        if (-not $prof) { return }
        if ([string]$script:UI.BtnJoyActivate.Tag -eq 'release') {
            $script:ManualOverrideName = ''
            Write-Log "Manual override disabled for '$($prof.Name)' (Controller Test)."
            Check-Pollers
            $script:UI.StatusText.Text = "Released '$($prof.Name)'. Profiles switch automatically again."
        } else {
            $script:ManualOverrideName = $prof.Name
            Write-Log "Manual override enabled for '$($prof.Name)' (Controller Test)."
            Set-Busy "Activating '$($prof.Name)' and enabling its controllers..."
            try { Apply-ProfileState -TargetProfileName $prof.Name -ForceReapply $true }
            finally { Clear-Busy "'$($prof.Name)' is active (manual). Its controllers appear here as Windows finishes enabling them." }
        }
        Update-Tooltip
        Rebuild-ContextMenu
        Set-JoySelection
    })
    $ui.BtnJoyReader.Add_Click({
        if ($script:UI.JoyRunning) {
            $script:UI.JoyUserStopped = $true
            Stop-JoyTest
            $script:UI.StatusText.Text = 'Controller reader stopped.'
            Write-Log 'Controller reader stopped by user.'
        } else {
            $script:UI.JoyUserStopped = $false
            Start-JoyTest -Force
            $script:UI.StatusText.Text = 'Controller reader started.'
            Write-Log 'Controller reader started by user.'
        }
    })
    $ui.BtnJoyReset.Add_Click({
        if ($script:UI.JoyAll.Checked) { foreach ($k in @($script:UI.JoyShownKeys)) { [JoyMonitor]::ResetStats([string]$k) } }
        else { [JoyMonitor]::ResetStats($script:UI.JoyView.DeviceKey) }
        $script:UI.JoyView.Invalidate()
    })
    $ui.JoyAll.Add_Click({
        if (-not $script:JoyAvailable) { return }
        $script:UI.JoyEvents.Items.Clear()
        Set-JoySelection
        $script:UI.JoyPanel.AutoScrollPosition = UiPt 0 0
    })
    $ui.JoyProfile.Add_SelectedIndexChanged({
        if ($script:UI.JoySuppress -or -not $script:JoyAvailable) { return }
        if ($script:UI.JoyAll.Checked) { $script:UI.JoyEvents.Items.Clear(); Set-JoySelection }
    })
    $ui.BtnJoyRumble.Add_Click({
        $dev = [JoyMonitor]::GetDevice($script:UI.JoyView.DeviceKey)
        if ($dev -and $dev.IsXInput) {
            if ([JoyMonitor]::Rumble($dev.XIndex, 50000, 50000, 800)) { $script:UI.StatusText.Text = 'Rumble sent (0.8 s, both motors).' }
            else { $script:UI.StatusText.Text = "The controller didn't accept the rumble command." }
        }
    })
    $ui.JoyKeys.Add_Click({
        [void][PushToTalk]::DrainKeyEvents()
        [PushToTalk]::KeyEventsEnabled = ($script:UI.JoyKeys.Checked -and $script:UI.JoyViewing)
    })
    $ui.BtnJoyClear.Add_Click({ $script:UI.JoyEvents.Items.Clear() })
    $ui.BtnJoyCopy.Add_Click({
        $all = @($script:UI.JoyEvents.Items | ForEach-Object { [string]$_ })
        if ($all.Count -gt 0) {
            [array]::Reverse($all)
            [System.Windows.Forms.Clipboard]::SetText(($all -join "`r`n"))
            $script:UI.StatusText.Text = "Copied $($all.Count) event(s)."
        }
    })
    $ui.BtnDevAwake.Add_Click({ try { Start-AwakeCheck } catch { Write-Log "Keeps-awake check failed: $($_.Exception.Message)"; $script:UI.BtnDevAwake.Enabled = $true } })
    $ui.BtnDevTest.Add_Click({
        if ($script:UI.DevList.SelectedItems.Count -gt 0) { $script:UI.JoyWantInstance = [string]$script:UI.DevList.SelectedItems[0].Tag }
        $script:UI.JoyAll.Checked = $false
        if ($script:UI.Tabs.SelectedTab.Name -eq 'Test') { Fill-JoyCombo }
        else { $script:UI.Tabs.SelectedTab = $script:UI.Tabs.TabPages['Test'] }
    })

    # ----- Log tab -----
    $ui.BtnLogRefresh.Add_Click({ Refresh-LogView })
    $ui.BtnLogFolder.Add_Click({ try { Start-Process explorer.exe $script:AppDir } catch { } })
    $ui.BtnLogClear.Add_Click({
        try { Remove-Item -LiteralPath $script:LogPath -Force -ErrorAction SilentlyContinue } catch { }
        Write-Log 'Log cleared by user.'
        Refresh-LogView
    })
    $ui.LogLevel.Add_SelectedIndexChanged({
        $new = [string]$script:UI.LogLevel.SelectedItem
        if (-not $new -or $new -eq [string]$script:AppSettings.LogLevel) { return }
        Write-Log "Log level changing from $($script:AppSettings.LogLevel) to $new."
        $script:AppSettings.LogLevel = $new
        Set-LogLevel $new
        Save-Config
        Write-Log "Log level is now $new."
        Refresh-LogView
    })
    $ui.LogTimer.Add_Tick({
        $u = $script:UI
        if ($u.Form.Visible -and $u.LogAuto.Checked -and $u.Tabs.SelectedTab.Name -eq 'Log') { Refresh-LogView }
    })
}

# ---------- Start Push-to-Talk engine ----------
try {
    [PushToTalk]::Start()
    if ([PushToTalk]::HookInstalled) {
        Write-Log 'Mic hotkey keyboard hook installed.' 'Debug'
    } else {
        Write-Log 'WARNING: Push-to-talk keyboard hook could not be installed; mic hotkeys will not work.'
    }
    # If a previous run was killed while inputs were muted, unmute everything push-to-talk may have touched.
    $pttKnownIds = Get-AllPttInputIds
    if ($pttKnownIds.Count -gt 0) { [PushToTalk]::ReleaseDevices([string[]]$pttKnownIds) }
} catch {
    Write-Log "Push-to-talk engine start error: $($_.Exception.Message)"
}
Update-PttEngine

Update-Tooltip
Rebuild-ContextMenu
$script:Tray.Visible = $true

$script:Tray.Add_DoubleClick({ Show-Manager })

# ---------- First run / installed copy ----------
Sync-LocalCopy
$script:WasFirstRun = -not [bool]$script:AppSettings.FirstRunDone
Invoke-FirstRun
Rebuild-ContextMenu   # reflect any 'Launch at Startup' change made during first run

# Keep the tray tooltip's Mic: LIVE / MUTED in step with the engine
$script:LastMicOpen = $null
$script:MicStateTimer = New-Object System.Windows.Forms.Timer
$script:MicStateTimer.Interval = 200
$script:MicStateTimer.Add_Tick({
    try {
        $open = [PushToTalk]::IsMicOpen
        if ($open -ne $script:LastMicOpen) {
            $script:LastMicOpen = $open
            Update-Tooltip
        }
    } catch { }
})
$script:MicStateTimer.Start()

# First run, or nothing set up yet: open the manager so profiles can be created
if ($script:Profiles.Count -eq 0 -or $script:WasFirstRun) {
    try { Show-Manager 'Profiles' } catch { Write-Log "Manager window error: $($_.Exception.Message)" }
}

# Undo performance changes a previous session left behind (e.g. it was killed while a profile was active)
if ($script:PerfState) {
    Write-Log 'Restoring performance settings left over from the previous session.'
    Restore-PerfState
}

# ---------- Dynamic Poller Loop ----------
function Check-Pollers {
    if ($script:IsPaused) { return }
    $script:ProcSnap = $null   # fresh process snapshot for this check
    # First poll after launch: enforce the state fully (devices may be left over from before a reboot or a crash)
    $force = -not $script:StartupStateApplied
    $script:StartupStateApplied = $true
    if ($force) { Write-Log 'Startup: enforcing the current profile state on all managed controllers.' }

    # Enforce manual override if active
    if ($script:ManualOverrideName) {
        $exists = $script:Profiles | Where-Object { $_.Name -eq $script:ManualOverrideName } | Select-Object -First 1
        if ($exists) {
            Apply-ProfileState -TargetProfileName $script:ManualOverrideName -ForceReapply $force
            Update-TriggerPriority
            return
        } else {
            $script:ManualOverrideName = ''
        }
    }

    # Check profiles in list order for any running trigger executable
    $matchedProfileName = ''
    foreach ($prof in $script:Profiles) {
        $procNames = Get-ProcessNamesFromPaths $prof.TriggerExes
        if (Test-AnyProcessRunning $procNames) {
            $matchedProfileName = $prof.Name
            break
        }
    }
    if ($matchedProfileName -ne $script:ActiveProfileName) {
        Write-Log "Poller: trigger match changed to '$matchedProfileName' (was '$($script:ActiveProfileName)')." 'Debug'
    }

    Apply-ProfileState -TargetProfileName $matchedProfileName -ForceReapply $force
    Update-TriggerPriority

    # First poll only: if nothing is running at launch, put audio on the main default
    if (-not $script:AudioStartupApplied) {
        $script:AudioStartupApplied = $true
        if (-not $matchedProfileName) { Set-AudioForProfile $null }
    }
}

$script:Timer = New-Object System.Windows.Forms.Timer
$script:Timer.Interval = $script:PollMs
$script:InPoll = $false
$script:Timer.Add_Tick({
    # Re-entrancy guard: ordered controller enabling and busy dialogs pump messages, which can fire this timer again
    if ($script:InPoll) { return }
    # With process events running, only do the full check when a program started/stopped, or every 15 s as a safety net
    if ($script:ProcWatchOk -and -not ([ProcWatch]::TakeDirty()) -and (-not $script:AppSettings.SafetyCheck15s -or ([DateTime]::UtcNow - $script:LastFullPoll).TotalSeconds -lt $script:PollHeartbeatSec)) { return }
    $script:LastFullPoll = [DateTime]::UtcNow
    $script:InPoll = $true
    try { Check-Pollers }
    catch { Write-Log "Tick error: $($_.Exception.Message)" }
    finally { $script:InPoll = $false }
})

# ---------- Crash check: did the last session end without exiting normally? ----------
$script:SessionMarker = Join-Path $script:AppDir 'session.running'
function Test-PreviousCrash {
    if (-not (Test-Path -LiteralPath $script:SessionMarker)) { return }
    try {
        $m = (Get-Content -LiteralPath $script:SessionMarker -Raw -ErrorAction Stop) -split '\|'
        $oldPid = [int]$m[0]
        $since = [DateTime]::Parse($m[1], [Globalization.CultureInfo]::InvariantCulture)
        $hexPid = '0x{0:x}' -f $oldPid
        $events = @(Get-WinEvent -FilterHashtable @{ LogName = 'Application'; Id = @(1000, 1026); StartTime = $since } -ErrorAction SilentlyContinue |
            Where-Object { $_.Message -match 'powershell' -and ($_.Message -match "(?i)$hexPid\b" -or $_.Message -match "\b$oldPid\b") } | Select-Object -First 2)
        if ($events.Count -eq 0) {
            Write-Log "The previous session (started $($since.ToString('yyyy-MM-dd HH:mm:ss'))) closed without exiting normally. Windows recorded no error for it (it may have been ended from Task Manager or by a shutdown)."
        } else {
            foreach ($ev in $events) {
                $body = (@($ev.Message -split "`r?`n" | Where-Object { $_.Trim() }) | Select-Object -First 14) -join ' | '
                Write-Log "The previous session crashed at $($ev.TimeCreated.ToString('yyyy-MM-dd HH:mm:ss')) (Windows event $($ev.Id)): $body"
            }
        }
    } catch { Write-Log "Couldn't check how the previous session ended: $($_.Exception.Message)" 'Debug' }
}
# Removes the marker only if it belongs to this process (a restarted copy writes its own)
function Clear-SessionMarker {
    try {
        if (-not (Test-Path -LiteralPath $script:SessionMarker)) { return }
        $owner = ((Get-Content -LiteralPath $script:SessionMarker -Raw) -split '\|')[0]
        if ([int]$owner -eq $PID) { Remove-Item -LiteralPath $script:SessionMarker -Force -ErrorAction SilentlyContinue }
    } catch { }
}
Test-PreviousCrash
try { Set-Content -LiteralPath $script:SessionMarker -Value ("{0}|{1}" -f $PID, (Get-Date).ToString('o', [Globalization.CultureInfo]::InvariantCulture)) -ErrorAction Stop } catch { }
try { [System.Windows.Forms.Application]::SetUnhandledExceptionMode([System.Windows.Forms.UnhandledExceptionMode]::CatchException) } catch { }
[System.Windows.Forms.Application]::add_ThreadException({ param($s, $e) Write-Log "Unhandled UI error: $($e.Exception.GetType().Name): $($e.Exception.Message) | $($e.Exception.StackTrace -replace '\r?\n', ' ')" })
[AppDomain]::CurrentDomain.add_UnhandledException({ param($s, $e) Write-Log "Fatal error: $($e.ExceptionObject)" })

Write-Log "Started v$($script:AppVersion). $($script:Profiles.Count) profile(s). Log level: $($script:AppSettings.LogLevel)."
Write-Log "Environment: PowerShell $($PSVersionTable.PSVersion), $([Environment]::OSVersion.VersionString), script: $(if ($script:SourceScriptPath) { $script:SourceScriptPath } else { '(in memory)' })" 'Debug'
Write-Log 'Dynamic Poller Engine Started Successfully.' 'Debug'
if (-not $script:JoyAvailable) { Write-Log "Controller test unavailable: $($script:JoyError)" }
Check-Pollers
if ($script:ProcWatchLoaded) {
    try { $script:ProcWatchOk = [ProcWatch]::Start() } catch { $script:ProcWatchOk = $false }
    if ($script:ProcWatchOk) { Write-Log "Process events active ($([ProcWatch]::Mode)): the poller only runs when a program starts or stops, plus a check every $($script:PollHeartbeatSec) s." }
    else { Write-Log "Process events unavailable ($([ProcWatch]::LastError)); polling every $([int]($script:PollMs / 1000)) s instead." }
}
$script:StartupDone = $true
$script:Timer.Start()

# Automatic update check, once, 15 seconds after startup
if ([bool]$script:AppSettings.AutoCheckUpdates) {
    $script:UpdateTimer = New-Object System.Windows.Forms.Timer
    $script:UpdateTimer.Interval = 15000
    $script:UpdateTimer.Add_Tick({
        $script:UpdateTimer.Stop()
        try { Check-ForUpdate $true } catch { Write-Log "Auto update check error: $($_.Exception.Message)" }
    })
    $script:UpdateTimer.Start()
}

try {
    [System.Windows.Forms.Application]::Run()
} finally {
    Apply-ProfileState -TargetProfileName ''
    try { [PushToTalk]::Shutdown() } catch { }
    try { $script:Mutex.ReleaseMutex() } catch { }
    if ($script:ProcWatchOk) { try { [ProcWatch]::Stop() } catch { } }
    Clear-SessionMarker
    Write-Log 'Exited.'
}
