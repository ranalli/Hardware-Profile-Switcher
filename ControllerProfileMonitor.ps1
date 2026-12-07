#Requires -Version 5.1
<#
  ControllerProfileMonitor.ps1
  Dynamic System Tray application for managing custom hardware & game controller profiles.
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
$script:AppVersion  = '6.0.0'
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

# ---------- Native console hiding ----------
Add-Type -Language CSharp -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class Win32Console
{
    [DllImport("kernel32.dll")] static extern IntPtr GetConsoleWindow();
    [DllImport("user32.dll")]   static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    public static void Hide() { IntPtr h = GetConsoleWindow(); if (h != IntPtr.Zero) ShowWindow(h, 0); }
}
'@

[Win32Console]::Hide()

# ---------- Native audio endpoint enumeration & default switching (Core Audio + IPolicyConfig) ----------
Add-Type -Language CSharp -IgnoreWarnings -TypeDefinition @'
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

    static void OnInput(int vk, bool isDown)
    {
        if (vk <= 0 || vk > 255) return;
        lock (sync)
        {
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

# Form used while recording a push-to-talk hotkey: it swallows keystrokes so pressing Space/Enter/Alt etc.
# doesn't click a button or open the window menu. (The global hook records the key independently.)
Add-Type -ReferencedAssemblies System.Windows.Forms, System.Drawing -Language CSharp -IgnoreWarnings -TypeDefinition @'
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
    try { $script:Timer.Stop() } catch { }
    try { if ($script:UpdateTimer) { $script:UpdateTimer.Stop() } } catch { }
    try { if ($script:MicStateTimer) { $script:MicStateTimer.Stop() } } catch { }
    Save-Config
    Apply-ProfileState -TargetProfileName ''
    try { [PushToTalk]::Shutdown() } catch { }
    try { $script:Mutex.ReleaseMutex() } catch { }
    try { $script:Mutex.Dispose() } catch { }
    $script:Mutex = $null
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

        if ($remoteVer -le $localVer) {
            Write-Log "Update check: up to date (v$localVer)."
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
    FirstRunDone     = $false
    AutoCheckUpdates = $false
    AutoUpdate       = $false
    LogLevel         = 'Info'
}

function Save-Config {
    try {
        $payload = [pscustomobject]@{
            Settings     = $script:AppSettings
            DefaultAudio = $script:DefaultAudio
            GlobalPtt    = $script:GlobalPtt
            Profiles     = @($script:Profiles)
        }
        $payload | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $script:ConfigPath -Encoding UTF8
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
                    $obj = [pscustomobject]@{
                        Name          = [string]$p.Name
                        DeviceIds     = @($p.DeviceIds | Where-Object { $_ })
                        TriggerExes   = @($p.TriggerExes | Where-Object { $_ })
                        SecondaryExes = @($p.SecondaryExes | Where-Object { $_ })
                        AudioOutputId   = [string]$p.AudioOutputId
                        AudioOutputName = [string]$p.AudioOutputName
                        AudioInputId    = [string]$p.AudioInputId
                        AudioInputName  = [string]$p.AudioInputName
                        Ptt             = (ConvertTo-PttSettings $p.Ptt $true)
                    }
                    [void]$script:Profiles.Add($obj)
                }
            }
            if ($raw -and $raw.Settings) {
                $script:AppSettings.FirstRunDone = [bool]$raw.Settings.FirstRunDone
                if ($null -ne $raw.Settings.AutoCheckUpdates) { $script:AppSettings.AutoCheckUpdates = [bool]$raw.Settings.AutoCheckUpdates }
                if ($null -ne $raw.Settings.AutoUpdate) { $script:AppSettings.AutoUpdate = [bool]$raw.Settings.AutoUpdate }
                if ($raw.Settings.LogLevel) {
                    $lv = $script:LogLevels | Where-Object { $_ -ieq [string]$raw.Settings.LogLevel } | Select-Object -First 1
                    if ($lv) { $script:AppSettings.LogLevel = [string]$lv }
                }
                Set-LogLevel $script:AppSettings.LogLevel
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

function Get-AvailableGameControllers {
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

    $devices = Get-PnpDevice -PresentOnly -Class HIDClass -ErrorAction SilentlyContinue | Where-Object {
        $_.FriendlyName -like '*game controller*' -or $_.HardwareID -match 'HID_DEVICE_SYSTEM_GAME'
    } | ForEach-Object {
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

    $newProfile = [pscustomobject]@{
        Name            = $profileName
        DeviceIds       = @($deviceIds)
        TriggerExes     = @($triggerExes)
        SecondaryExes   = @($secondaryExes)
        AudioOutputId   = [string]$audioOutId
        AudioOutputName = [string]$audioOutName
        AudioInputId    = [string]$audioInId
        AudioInputName  = [string]$audioInName
        Ptt             = $ptt
    }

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

function Test-AnyProcessRunning([string[]]$ProcessNames) {
    if (-not $ProcessNames -or $ProcessNames.Count -eq 0) { return $false }
    $targets = $ProcessNames | ForEach-Object { $_.ToLowerInvariant() }
    $found = $false

    foreach ($p in [System.Diagnostics.Process]::GetProcesses()) {
        try {
            if (-not $found -and ($targets -contains $p.ProcessName.ToLowerInvariant())) {
                $found = $true
            }
        } catch { } finally {
            $p.Dispose()
        }
    }
    return $found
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
    foreach ($c in $candidates) {
        if (-not $c.Id) { continue }
        if ($active | Where-Object { $_.Id -eq $c.Id }) { return $c }
        Write-Log "Audio device '$($c.Name)' ($($c.Source)) is not available right now; trying next option." 'Debug'
    }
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

# Pushes the effective push-to-talk settings into the native engine (no-op if nothing changed).
function Update-PttEngine {
    try {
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
                    Write-Log "Closed secondary app '$procName'."
                }
            }
        }
    }

    $script:ActiveProfileName = if ($nextProfile) { $nextProfile.Name } else { '' }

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
    foreach ($id in $targetDeviceSet) {
        Set-DeviceStateById -InstanceId $id -Enable $true
    }

    # Switch Windows default audio devices (profile devices, or the main default when no profile is active)
    Set-AudioForProfile $nextProfile

    # Switch push-to-talk to this profile's settings (custom / off / global)
    Update-PttEngine

    # Launch secondary apps for the newly activated profile
    if ($nextProfile) {
        Start-SecondaryAppsForProfile $nextProfile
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
    $dlg.ClientSize = New-Object System.Drawing.Size(390, 318)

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

    $lblLog = New-Object System.Windows.Forms.Label
    $lblLog.Text = 'Logging:'
    $lblLog.AutoSize = $false
    $lblLog.TextAlign = 'MiddleLeft'
    $lblLog.Size = New-Object System.Drawing.Size(60, 24)
    $lblLog.Location = New-Object System.Drawing.Point(16, 152)

    $cmbLog = New-Object System.Windows.Forms.ComboBox
    $cmbLog.DropDownStyle = 'DropDownList'
    [void]$cmbLog.Items.AddRange(@('Disabled', 'Info', 'Debug'))
    $cmbLog.Size = New-Object System.Drawing.Size(120, 24)
    $cmbLog.Location = New-Object System.Drawing.Point(80, 152)
    $idx = $cmbLog.Items.IndexOf([string]$script:AppSettings.LogLevel)
    $cmbLog.SelectedIndex = $(if ($idx -ge 0) { $idx } else { 1 })

    $lblLogHelp = New-Object System.Windows.Forms.Label
    $lblLogHelp.Text = "Disabled: no log is written.`nInfo: what the app does (profiles, devices, audio, mic hotkeys, updates).`nDebug: Info plus detailed diagnostics.`nLog file: $($script:LogPath)"
    $lblLogHelp.ForeColor = [System.Drawing.SystemColors]::GrayText
    $lblLogHelp.AutoSize = $false
    $lblLogHelp.Size = New-Object System.Drawing.Size(358, 76)
    $lblLogHelp.Location = New-Object System.Drawing.Point(16, 184)

    $btnFolder = New-Object System.Windows.Forms.Button
    $btnFolder.Text = 'Open config and logs folder'
    $btnFolder.Size = New-Object System.Drawing.Size(200, 28)
    $btnFolder.Location = New-Object System.Drawing.Point(16, 276)

    $btnClose = New-Object System.Windows.Forms.Button
    $btnClose.Text = 'Close'
    $btnClose.Size = New-Object System.Drawing.Size(90, 28)
    $btnClose.Location = New-Object System.Drawing.Point(284, 276)
    $btnClose.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $dlg.CancelButton = $btnClose

    $dlg.Controls.AddRange(@($chkStartup, $chkAuto, $chkAutoInst, $btnUpdate, $lblVer, $lblLog, $cmbLog, $lblLogHelp, $btnFolder, $btnClose))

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
}

$script:Menu = New-Object System.Windows.Forms.ContextMenuStrip
$script:Tray.ContextMenuStrip = $script:Menu

function Rebuild-ContextMenu {
    $script:Menu.Items.Clear()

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
        $script:Timer.Stop()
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

# ---------- First run / installed copy ----------
Sync-LocalCopy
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

# Prompt first-time users to create their first profile
if ($script:Profiles.Count -eq 0) {
    $firstRun = [System.Windows.Forms.MessageBox]::Show(
        "No controller profiles exist yet.`n`nWould you like to create your first custom profile now?",
        'Welcome to Controller Profile Monitor',
        [System.Windows.Forms.MessageBoxButtons]::YesNo,
        [System.Windows.Forms.MessageBoxIcon]::Question
    )
    if ($firstRun -eq [System.Windows.Forms.DialogResult]::Yes) {
        New-CustomProfileWizard
    }
}

# ---------- Dynamic Poller Loop ----------
function Check-Pollers {
    if ($script:IsPaused) { return }

    # Enforce manual override if active
    if ($script:ManualOverrideName) {
        $exists = $script:Profiles | Where-Object { $_.Name -eq $script:ManualOverrideName } | Select-Object -First 1
        if ($exists) {
            Apply-ProfileState -TargetProfileName $script:ManualOverrideName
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

    Apply-ProfileState -TargetProfileName $matchedProfileName

    # First poll only: if nothing is running at launch, put audio on the main default
    if (-not $script:AudioStartupApplied) {
        $script:AudioStartupApplied = $true
        if (-not $matchedProfileName) { Set-AudioForProfile $null }
    }
}

$script:Timer = New-Object System.Windows.Forms.Timer
$script:Timer.Interval = $script:PollMs
$script:Timer.Add_Tick({
    try { Check-Pollers }
    catch { Write-Log "Tick error: $($_.Exception.Message)" }
})

Write-Log "Started v$($script:AppVersion). $($script:Profiles.Count) profile(s). Log level: $($script:AppSettings.LogLevel)."
Write-Log "Environment: PowerShell $($PSVersionTable.PSVersion), $([Environment]::OSVersion.VersionString), script: $(if ($script:SourceScriptPath) { $script:SourceScriptPath } else { '(in memory)' })" 'Debug'
Write-Log 'Dynamic Poller Engine Started Successfully.' 'Debug'
Check-Pollers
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
    Write-Log 'Exited.'
}
﻿#Requires -Version 5.1
<#
  ControllerProfileMonitor.ps1
  Dynamic System Tray application for managing custom hardware & game controller profiles.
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
  - First run: saves a copy to %LOCALAPPDATA%\SCMonitor, creates a Desktop shortcut and asks about launching at startup.
  - Updates: checks GitHub for a newer $script:AppVersion (manually, or automatically at startup) and self-updates.
#>

# Bump this before publishing a new release: running copies compare it with the published script to detect updates.
$script:AppVersion  = '6.0.0'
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

# ---------- Native console hiding ----------
Add-Type -Language CSharp -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class Win32Console
{
    [DllImport("kernel32.dll")] static extern IntPtr GetConsoleWindow();
    [DllImport("user32.dll")]   static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    public static void Hide() { IntPtr h = GetConsoleWindow(); if (h != IntPtr.Zero) ShowWindow(h, 0); }
}
'@

[Win32Console]::Hide()

# ---------- Native audio endpoint enumeration & default switching (Core Audio + IPolicyConfig) ----------
Add-Type -Language CSharp -IgnoreWarnings -TypeDefinition @'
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

    static void OnInput(int vk, bool isDown)
    {
        if (vk <= 0 || vk > 255) return;
        lock (sync)
        {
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

# Form used while recording a push-to-talk hotkey: it swallows keystrokes so pressing Space/Enter/Alt etc.
# doesn't click a button or open the window menu. (The global hook records the key independently.)
Add-Type -ReferencedAssemblies System.Windows.Forms, System.Drawing -Language CSharp -IgnoreWarnings -TypeDefinition @'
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

function Write-Log([string]$Message) {
    try {
        if ((Test-Path -LiteralPath $script:LogPath) -and (Get-Item -LiteralPath $script:LogPath).Length -gt 1MB) {
            Remove-Item -LiteralPath $script:LogPath -Force
        }
        Add-Content -LiteralPath $script:LogPath -Value ("{0}  {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message)
    } catch { }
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

function Invoke-FirstRun {
    if ($script:AppSettings.FirstRunDone) { return }
    Write-Log 'First run: installing local copy, Desktop shortcut and startup option.'

    if (Ensure-LocalCopy) {
        [void](Set-DesktopShortcut)
    } else {
        [void][System.Windows.Forms.MessageBox]::Show(
            "Couldn't save a copy of the script to '$($script:AppDir)', so no Desktop shortcut was created. See service_log.txt for details.",
            $script:AppName,
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Warning
        )
    }

    if (-not (Test-Startup)) {
        $ans = [System.Windows.Forms.MessageBox]::Show(
            "Would you like $($script:AppName) to launch automatically when you sign in to Windows?`n`n(You can change this any time from the tray menu: 'Launch at Startup'.)",
            "$($script:AppName) - Launch at Startup",
            [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Question
        )
        if ($ans -eq [System.Windows.Forms.DialogResult]::Yes) {
            try {
                Set-Startup $true
            } catch {
                Write-Log "Startup setup failed: $($_.Exception.Message)"
                [void][System.Windows.Forms.MessageBox]::Show(
                    "Failed to enable Launch at Startup: $($_.Exception.Message)",
                    $script:AppName,
                    [System.Windows.Forms.MessageBoxButtons]::OK,
                    [System.Windows.Forms.MessageBoxIcon]::Error
                )
            }
        }
    }

    $script:AppSettings.FirstRunDone = $true
    Save-Config
}

function Restart-App {
    $target = if (Test-Path -LiteralPath $script:LocalPs1) { $script:LocalPs1 } else { $script:SourceScriptPath }
    Write-Log "Restarting from '$target'..."
    try { $script:Timer.Stop() } catch { }
    try { if ($script:UpdateTimer) { $script:UpdateTimer.Stop() } } catch { }
    try { if ($script:MicStateTimer) { $script:MicStateTimer.Stop() } } catch { }
    Apply-ProfileState -TargetProfileName ''
    try { [PushToTalk]::Shutdown() } catch { }
    # Release the single-instance lock BEFORE launching the new copy
    try { $script:Mutex.ReleaseMutex() } catch { }
    try { $script:Mutex.Dispose() } catch { }
    $script:Mutex = $null
    Start-Process powershell.exe -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden',
        '-File', "`"$target`""
    )
    $script:Tray.Visible = $false
    $script:Tray.Dispose()
    [System.Windows.Forms.Application]::Exit()
}

# $Silent = $true: automatic check (only speaks up when an update is available; errors just go to the log).
function Check-ForUpdate([bool]$Silent = $false) {
    $tmp = Join-Path $env:TEMP ('ControllerProfileMonitor_update_{0}.ps1' -f [guid]::NewGuid().ToString('N'))
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $url = "$($script:RepoScriptUrl)?t=$([DateTime]::UtcNow.Ticks)"   # cache-buster for GitHub raw
        Invoke-WebRequest -Uri $url -OutFile $tmp -UseBasicParsing -TimeoutSec 20 -Headers @{ 'Cache-Control' = 'no-cache' }
        $text = [System.IO.File]::ReadAllText($tmp, [System.Text.Encoding]::UTF8)

        $remote = Get-ScriptVersionFromText $text
        if (-not $remote) { throw "Couldn't find `$script:AppVersion in the published script." }
        $local = [version]$script:AppVersion

        if ($remote -le $local) {
            Write-Log "Update check: v$local is current (published: v$remote)."
            if (-not $Silent) {
                [void][System.Windows.Forms.MessageBox]::Show(
                    "You're running the latest version (v$local).",
                    "$($script:AppName) - Check for Updates",
                    [System.Windows.Forms.MessageBoxButtons]::OK,
                    [System.Windows.Forms.MessageBoxIcon]::Information
                )
            }
            return
        }

        # Never install something that won't even parse
        $tokens = $null; $parseErrors = $null
        [void][System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$tokens, [ref]$parseErrors)
        if ($parseErrors -and $parseErrors.Count -gt 0) {
            throw "The published v$remote failed a syntax check ($($parseErrors[0].Message)); update skipped."
        }

        Write-Log "Update available: v$remote (installed v$local)."
        $ans = [System.Windows.Forms.MessageBox]::Show(
            "Version $remote is available (you have $local).`n`nUpdate now? $($script:AppName) will restart.",
            "$($script:AppName) - Update Available",
            [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Question
        )
        if ($ans -ne [System.Windows.Forms.DialogResult]::Yes) {
            Write-Log "Update to v$remote declined."
            return
        }

        if (-not (Test-Path -LiteralPath $script:AppDir)) {
            New-Item -ItemType Directory -Path $script:AppDir -Force | Out-Null
        }
        [System.IO.File]::WriteAllText($script:LocalPs1, $text, $script:Utf8Bom)
        if ($script:SourceScriptPath -and ($script:SourceScriptPath -ine $script:LocalPs1) -and (Test-Path -LiteralPath $script:SourceScriptPath)) {
            try { [System.IO.File]::WriteAllText($script:SourceScriptPath, $text, $script:Utf8Bom) }
            catch { Write-Log "Couldn't update '$($script:SourceScriptPath)': $($_.Exception.Message)" }
        }
        Write-Log "Installed v$remote."
        Restart-App
    } catch {
        Write-Log "Update check failed: $($_.Exception.Message)"
        if (-not $Silent) {
            [void][System.Windows.Forms.MessageBox]::Show(
                "Update check failed: $($_.Exception.Message)",
                "$($script:AppName) - Check for Updates",
                [System.Windows.Forms.MessageBoxButtons]::OK,
                [System.Windows.Forms.MessageBoxIcon]::Error
            )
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
    FirstRunDone     = $false
    AutoCheckUpdates = $true
}

function Save-Config {
    try {
        $payload = [pscustomobject]@{
            Settings     = $script:AppSettings
            DefaultAudio = $script:DefaultAudio
            GlobalPtt    = $script:GlobalPtt
            Profiles     = @($script:Profiles)
        }
        $payload | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $script:ConfigPath -Encoding UTF8
        Write-Log "Saved $($script:Profiles.Count) profile(s) to profiles_config.json."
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
                    $obj = [pscustomobject]@{
                        Name          = [string]$p.Name
                        DeviceIds     = @($p.DeviceIds | Where-Object { $_ })
                        TriggerExes   = @($p.TriggerExes | Where-Object { $_ })
                        SecondaryExes = @($p.SecondaryExes | Where-Object { $_ })
                        AudioOutputId   = [string]$p.AudioOutputId
                        AudioOutputName = [string]$p.AudioOutputName
                        AudioInputId    = [string]$p.AudioInputId
                        AudioInputName  = [string]$p.AudioInputName
                        Ptt             = (ConvertTo-PttSettings $p.Ptt $true)
                    }
                    [void]$script:Profiles.Add($obj)
                }
            }
            if ($raw -and $raw.Settings) {
                $script:AppSettings.FirstRunDone = [bool]$raw.Settings.FirstRunDone
                if ($null -ne $raw.Settings.AutoCheckUpdates) { $script:AppSettings.AutoCheckUpdates = [bool]$raw.Settings.AutoCheckUpdates }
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

function Get-AvailableGameControllers {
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

    $devices = Get-PnpDevice -PresentOnly -Class HIDClass -ErrorAction SilentlyContinue | Where-Object {
        $_.FriendlyName -like '*game controller*' -or $_.HardwareID -match 'HID_DEVICE_SYSTEM_GAME'
    } | ForEach-Object {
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

    $newProfile = [pscustomobject]@{
        Name            = $profileName
        DeviceIds       = @($deviceIds)
        TriggerExes     = @($triggerExes)
        SecondaryExes   = @($secondaryExes)
        AudioOutputId   = [string]$audioOutId
        AudioOutputName = [string]$audioOutName
        AudioInputId    = [string]$audioInId
        AudioInputName  = [string]$audioInName
        Ptt             = $ptt
    }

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
    } elseif (-not $Enable -and $dev.Status -eq 'OK') {
        Disable-PnpDevice -InstanceId $InstanceId -Confirm:$false -ErrorAction SilentlyContinue
        Write-Log "Disabled device: $InstanceId"
    }
}

function Test-AnyProcessRunning([string[]]$ProcessNames) {
    if (-not $ProcessNames -or $ProcessNames.Count -eq 0) { return $false }
    $targets = $ProcessNames | ForEach-Object { $_.ToLowerInvariant() }
    $found = $false

    foreach ($p in [System.Diagnostics.Process]::GetProcesses()) {
        try {
            if (-not $found -and ($targets -contains $p.ProcessName.ToLowerInvariant())) {
                $found = $true
            }
        } catch { } finally {
            $p.Dispose()
        }
    }
    return $found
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
    foreach ($c in $candidates) {
        if (-not $c.Id) { continue }
        if ($active | Where-Object { $_.Id -eq $c.Id }) { return $c }
        Write-Log "Audio device '$($c.Name)' ($($c.Source)) is not available right now; trying next option."
    }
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

# Pushes the effective push-to-talk settings into the native engine (no-op if nothing changed).
function Update-PttEngine {
    try {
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
                    Write-Log "Closed secondary app '$procName'."
                }
            }
        }
    }

    $script:ActiveProfileName = if ($nextProfile) { $nextProfile.Name } else { '' }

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
    foreach ($id in $targetDeviceSet) {
        Set-DeviceStateById -InstanceId $id -Enable $true
    }

    # Switch Windows default audio devices (profile devices, or the main default when no profile is active)
    Set-AudioForProfile $nextProfile

    # Switch push-to-talk to this profile's settings (custom / off / global)
    Update-PttEngine

    # Launch secondary apps for the newly activated profile
    if ($nextProfile) {
        Start-SecondaryAppsForProfile $nextProfile
    }

    Update-Tooltip
    Rebuild-ContextMenu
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
}

$script:Menu = New-Object System.Windows.Forms.ContextMenuStrip
$script:Tray.ContextMenuStrip = $script:Menu

function Rebuild-ContextMenu {
    $script:Menu.Items.Clear()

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

    $miStartup = New-Object System.Windows.Forms.ToolStripMenuItem('Launch at Startup')
    $miStartup.CheckOnClick = $true
    $miStartup.Checked = Test-Startup
    $miStartup.Add_Click({
        param($sender, $e)
        try {
            Set-Startup $sender.Checked
            $sender.Checked = Test-Startup
        } catch {
            $sender.Checked = Test-Startup
            Write-Log "Startup update failed: $($_.Exception.Message)"
            [void][System.Windows.Forms.MessageBox]::Show(
                "Failed to update startup setting: $($_.Exception.Message)",
                'Controller Profile Monitor',
                [System.Windows.Forms.MessageBoxButtons]::OK,
                [System.Windows.Forms.MessageBoxIcon]::Error
            )
        }
    })

    $miUpdates = New-Object System.Windows.Forms.ToolStripMenuItem("Updates (v$($script:AppVersion))")

    $miCheckUpd = New-Object System.Windows.Forms.ToolStripMenuItem('Check for Updates...')
    $miCheckUpd.Add_Click({ Check-ForUpdate $false })

    $miAutoUpd = New-Object System.Windows.Forms.ToolStripMenuItem('Check for Updates at Startup')
    $miAutoUpd.CheckOnClick = $true
    $miAutoUpd.Checked = [bool]$script:AppSettings.AutoCheckUpdates
    $miAutoUpd.Add_Click({
        param($sender, $e)
        $script:AppSettings.AutoCheckUpdates = $sender.Checked
        Save-Config
        Write-Log "Check for updates at startup: $($sender.Checked)."
    })

    $miShortcut = New-Object System.Windows.Forms.ToolStripMenuItem('Recreate Desktop Shortcut')
    $miShortcut.Add_Click({
        if ((Ensure-LocalCopy) -and (Set-DesktopShortcut)) {
            [void][System.Windows.Forms.MessageBox]::Show(
                "Desktop shortcut created.",
                $script:AppName,
                [System.Windows.Forms.MessageBoxButtons]::OK,
                [System.Windows.Forms.MessageBoxIcon]::Information
            )
        }
    })

    [void]$miUpdates.DropDownItems.Add($miCheckUpd)
    [void]$miUpdates.DropDownItems.Add($miAutoUpd)
    [void]$miUpdates.DropDownItems.Add('-')
    [void]$miUpdates.DropDownItems.Add($miShortcut)

    $miLogs = New-Object System.Windows.Forms.ToolStripMenuItem('Open Config / Logs Folder')
    $miLogs.Add_Click({ Start-Process explorer.exe $script:AppDir })

    $miExit = New-Object System.Windows.Forms.ToolStripMenuItem('Exit')
    $miExit.Add_Click({
        Write-Log 'Exiting Tray Application...'
        $script:Timer.Stop()
        try { $script:MicStateTimer.Stop() } catch { }
        try { if ($script:UpdateTimer) { $script:UpdateTimer.Stop() } } catch { }
        Apply-ProfileState -TargetProfileName ''
        try { [PushToTalk]::Shutdown() } catch { }
        $script:Tray.Visible = $false
        $script:Tray.Dispose()
        [System.Windows.Forms.Application]::Exit()
    })

    [void]$script:Menu.Items.Add($miPause)
    [void]$script:Menu.Items.Add($miStartup)
    [void]$script:Menu.Items.Add($miUpdates)
    [void]$script:Menu.Items.Add($miLogs)
    [void]$script:Menu.Items.Add('-')
    [void]$script:Menu.Items.Add($miExit)
}

# ---------- Start Push-to-Talk engine ----------
try {
    [PushToTalk]::Start()
    if ([PushToTalk]::HookInstalled) {
        Write-Log 'Push-to-talk keyboard hook installed.'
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

# ---------- First run / installed copy ----------
Sync-LocalCopy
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

# Prompt first-time users to create their first profile
if ($script:Profiles.Count -eq 0) {
    $firstRun = [System.Windows.Forms.MessageBox]::Show(
        "No controller profiles exist yet.`n`nWould you like to create your first custom profile now?",
        'Welcome to Controller Profile Monitor',
        [System.Windows.Forms.MessageBoxButtons]::YesNo,
        [System.Windows.Forms.MessageBoxIcon]::Question
    )
    if ($firstRun -eq [System.Windows.Forms.DialogResult]::Yes) {
        New-CustomProfileWizard
    }
}

# ---------- Dynamic Poller Loop ----------
function Check-Pollers {
    if ($script:IsPaused) { return }

    # Enforce manual override if active
    if ($script:ManualOverrideName) {
        $exists = $script:Profiles | Where-Object { $_.Name -eq $script:ManualOverrideName } | Select-Object -First 1
        if ($exists) {
            Apply-ProfileState -TargetProfileName $script:ManualOverrideName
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

    Apply-ProfileState -TargetProfileName $matchedProfileName

    # First poll only: if nothing is running at launch, put audio on the main default
    if (-not $script:AudioStartupApplied) {
        $script:AudioStartupApplied = $true
        if (-not $matchedProfileName) { Set-AudioForProfile $null }
    }
}

$script:Timer = New-Object System.Windows.Forms.Timer
$script:Timer.Interval = $script:PollMs
$script:Timer.Add_Tick({
    try { Check-Pollers }
    catch { Write-Log "Tick error: $($_.Exception.Message)" }
})

Write-Log 'Dynamic Poller Engine Started Successfully.'
Check-Pollers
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
    Write-Log 'Exited.'
}
