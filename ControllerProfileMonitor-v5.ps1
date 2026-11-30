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
#>

$script:IconRepoUrl = 'https://raw.githubusercontent.com/ranalli/Hardware-Profile-Switcher/refs/heads/main/855898.ico'
$script:AppDir      = Join-Path $env:LOCALAPPDATA 'SCMonitor'
$script:LocalPs1    = Join-Path $script:AppDir 'ControllerProfileMonitor.ps1'
$script:ConfigPath  = Join-Path $script:AppDir 'profiles_config.json'
$script:LogPath     = Join-Path $script:AppDir 'service_log.txt'
$script:TaskName    = 'ControllerProfileMonitor'
$script:PollMs      = 3000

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
Add-Type -Language CSharp -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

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

Write-Log "Dynamic Controller Profile Monitor Initializing... (Source: '$($script:SourceScriptPath)')"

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

function Save-Config {
    try {
        $payload = [pscustomobject]@{
            DefaultAudio = $script:DefaultAudio
            Profiles     = @($script:Profiles)
        }
        $payload | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $script:ConfigPath -Encoding UTF8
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
                    }
                    [void]$script:Profiles.Add($obj)
                }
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
        $label = "$($item.ActualProductName)$stateTag  —  ($($item.InstanceId))"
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

    $newProfile = [pscustomobject]@{
        Name            = $profileName
        DeviceIds       = @($deviceIds)
        TriggerExes     = @($triggerExes)
        SecondaryExes   = @($secondaryExes)
        AudioOutputId   = [string]$audioOutId
        AudioOutputName = [string]$audioOutName
        AudioInputId    = [string]$audioInId
        AudioInputName  = [string]$audioInName
    }

    [void]$script:Profiles.Add($newProfile)
    Save-Config
    Rebuild-ContextMenu
    Write-Log "Created profile '$profileName' (Devices: $($deviceIds.Count), Triggers: $($triggerExes.Count), Secondary Apps: $($secondaryExes.Count))."

    if ($script:ActiveProfileName -eq $profileName) {
        Apply-ProfileState -TargetProfileName $profileName -ForceReapply $true
    }

    [void][System.Windows.Forms.MessageBox]::Show(
        "Profile '$profileName' created!`n`n- Controllers associated: $($deviceIds.Count)`n- Trigger executables: $($triggerExes.Count)`n- Secondary apps to launch: $($secondaryExes.Count)`n- Custom audio devices: $audioSummary",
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
            $pSub = New-Object System.Windows.Forms.ToolStripMenuItem("$($pObj.Name)  [Devs: $($pObj.DeviceIds.Count) | Trigs: $($pObj.TriggerExes.Count) | Apps: $($pObj.SecondaryExes.Count) | Audio: $audioTag]")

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

    $miLogs = New-Object System.Windows.Forms.ToolStripMenuItem('Open Config / Logs Folder')
    $miLogs.Add_Click({ Start-Process explorer.exe $script:AppDir })

    $miExit = New-Object System.Windows.Forms.ToolStripMenuItem('Exit')
    $miExit.Add_Click({
        Write-Log 'Exiting Tray Application...'
        $script:Timer.Stop()
        Apply-ProfileState -TargetProfileName ''
        $script:Tray.Visible = $false
        $script:Tray.Dispose()
        [System.Windows.Forms.Application]::Exit()
    })

    [void]$script:Menu.Items.Add($miPause)
    [void]$script:Menu.Items.Add($miStartup)
    [void]$script:Menu.Items.Add($miLogs)
    [void]$script:Menu.Items.Add('-')
    [void]$script:Menu.Items.Add($miExit)
}

Update-Tooltip
Rebuild-ContextMenu
$script:Tray.Visible = $true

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

try {
    [System.Windows.Forms.Application]::Run()
} finally {
    Apply-ProfileState -TargetProfileName ''
    try { $script:Mutex.ReleaseMutex() } catch { }
    Write-Log 'Exited.'
}
