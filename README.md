# Controller Profile Monitor (`ControllerProfileMonitor-v5.ps1`)

A lightweight Windows system tray utility that automatically manages custom HID game controller profiles (such as VIRPIL, Simucube, or Heusinkveld setups), companion apps (such as **JoyToKey**, **SimHub**, or **VoiceAttack**), and Windows default audio devices based on which trigger executables are running.

## Features

- **Automated profile management:** Polls running processes every 3 seconds. When a profile's trigger executable (`.exe`) is running, the script enables that profile's HID game controllers, disables the other managed controllers, and launches its secondary apps. When the trigger closes, the profile is deactivated and its secondary apps are closed.
- **Audio device switching (new in v5):** Each profile can set the Windows default **output** (playback) and **input** (recording) device. A **main default** output/input is restored whenever no trigger executable is running and no profile is active.
- **Interactive setup and device picker:** A guided wizard and tray menu let you create and manage profiles, pick controllers by their USB/bus-reported product names (with `[Enabled]`/`[Disabled]` status), and toggle profiles manually on demand.
- **Auto-elevation and stealth:** Requests Administrator privileges automatically (required for PnP device control and the scheduled task) and hides the PowerShell console.
- **Persistent startup:** A tray option copies the script to `%LOCALAPPDATA%\SCMonitor` and registers an elevated Scheduled Task (`ControllerProfileMonitor`) that starts it at logon.
- **Safety:** Enforces single-instance execution, and on exit returns to the idle state (see [How It Works](#how-it-works)).

## Quick Start

### Option 1: Run directly from PowerShell
```powershell
Start-Process powershell -WindowStyle Hidden -ArgumentList '-NoProfile -ExecutionPolicy Bypass -Command "irm ''https://raw.githubusercontent.com/ranalli/Hardware-Profile-Switcher/refs/heads/main/ControllerProfileMonitor-v5.ps1'' | iex"'
```
Accept the UAC prompt. Avoid launching this through `Win + R`, which is more likely to trigger antivirus warnings.

### Option 2: Local script (antivirus-friendly)
```powershell
$dir = Join-Path $env:LOCALAPPDATA 'SCMonitor'
New-Item -ItemType Directory -Path $dir -Force | Out-Null
$ps1 = Join-Path $dir 'ControllerProfileMonitor.ps1'
Invoke-RestMethod 'https://raw.githubusercontent.com/ranalli/Hardware-Profile-Switcher/refs/heads/main/ControllerProfileMonitor-v5.ps1' -OutFile $ps1
Start-Process powershell -ArgumentList "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$ps1`""
```

You can also download the `.ps1` manually and run it with the same `-File` command.

## Usage

Right-click the tray icon to access:

| Menu item | What it does |
|---|---|
| **Enable '*Profile*' Profile (Manual)** | Forces a profile on, overriding automatic detection. Click again to return to automatic mode. |
| **+ Create New Profile...** | Wizard: controllers, trigger executables, secondary apps, and optional audio devices. |
| **Manage Profiles** | Per profile: select controllers, set audio devices, add/remove trigger executables, add/remove secondary apps, or delete the profile. |
| **Main Default Audio Devices...** | Sets the output/input Windows returns to when no profile is active. |
| **Pause Poller** | Temporarily stops automatic switching. |
| **Launch at Startup** | Enables or disables the elevated logon Scheduled Task. |
| **Open Config / Logs Folder** | Opens `%LOCALAPPDATA%\SCMonitor`. |
| **Exit** | Returns to the idle state and closes the app. |

### Audio devices

- Choose a playback device, a recording device, or both. Devices left on **(Use main default)** (per profile) or **(Don't change)** (main default) are not switched for that direction.
- A profile that does not set a device uses the main default for that direction, if one is set.
- If a chosen device is not currently connected, the script falls back to the main default and logs it.
- Audio is switched when a profile activates or deactivates, when toggled manually, on exit, and once at launch if nothing is running. It does not continuously override changes you make while idle.
- By default both the *Default Device* and *Default Communications Device* roles are set. To leave the Communications role alone, set `$script:AudioSetCommunicationsDevice = $false` near the top of the script.
- Audio switching uses Windows' undocumented `IPolicyConfig` interface (the same one the Sound control panel uses). It is long-standing and works on Windows 10 and 11, but Microsoft could change it.

## How It Works

- **Profile priority:** Profiles are checked in list order, and the first one with a running trigger executable wins. A manual override takes precedence over detection.
- **Idle state:** When no profile is active, **all controllers assigned to any profile are disabled**, and the main default audio devices (if set) are restored. Exiting the app also returns to this state.
- **Secondary apps:** Launched when a profile activates (if not already running) and force-closed when it deactivates, unless the next profile also uses them.
- **Detection is by process name**, so any `.exe` with the same file name as a trigger will activate the profile.

## Files

Stored in `%LOCALAPPDATA%\SCMonitor\`:

- **`profiles_config.json`:** Profiles (controller IDs, trigger and secondary executables, audio devices) and the main default audio devices. Configs from v4 load unchanged; profiles simply have no audio devices until you set them.
- **`service_log.txt`:** Activity log, reset when it exceeds 1 MB.
- **`ControllerProfileMonitor.ps1`:** Local copy created when **Launch at Startup** is enabled.
- **`sc.png` / `sc.ico`** *(optional)*: Custom tray icon. Place it here or next to the script. Otherwise the script downloads a default icon or falls back to an embedded one.

## Requirements

- **OS:** Windows 10 or 11
- **PowerShell:** 5.1 or newer (Windows PowerShell)
- **Permissions:** Administrator rights (the script prompts via UAC)

## Notes

- Disabling controllers and changing default audio devices affects the whole system. Test with a profile you can easily switch back from before relying on it.
