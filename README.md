# Controller Profile Monitor (`ControllerProfileMonitor.ps1`)

A lightweight Windows system tray utility that automatically manages custom HID game controller profiles (such as VIRPIL, Simucube, or Heusinkveld setups), companion apps (such as **JoyToKey**, **SimHub**, or **VoiceAttack**), Windows default audio devices, and microphone hotkeys based on which trigger executables are running.

**Current version: 6.0.0**

## Features

- **Automated profile management:** Polls running processes every 3 seconds. When a profile's trigger executable (`.exe`) is running, the script enables that profile's HID game controllers, disables the other managed controllers, and launches its secondary apps. When the trigger closes, the profile is deactivated and its secondary apps are closed.
- **Audio device switching:** Each profile can set the Windows default **output** (playback) and **input** (recording) device. A **main default** output/input is restored whenever no trigger executable is running and no profile is active.
- **Mic hotkeys (new in v6):** Control any number of audio inputs (microphones, line-in, etc.) with system-wide hotkeys in one of three modes: **Push-to-Talk**, **Push-to-Mute**, or **Toggle**. Supports unlimited hotkeys, modifier combinations, mouse buttons, and a 0–1000 ms release delay. Can be set globally and overridden per profile.
- **First-run setup (new in v6):** On first launch, saves a copy of the script to `%LOCALAPPDATA%\SCMonitor`, creates a Desktop shortcut, and shows a Welcome window for startup and update options.
- **Updates (new in v6):** Checks GitHub for a newer version, either on demand or automatically at startup. It updates itself after asking, or without asking if you turn on automatic installs.
- **Settings and logging (new in v6):** A Settings window for startup, updates, and the log level (**Disabled**, **Info**, or **Debug**).
- **Interactive setup and device picker:** A guided wizard and tray menu let you create and manage profiles, pick controllers by their USB/bus-reported product names (with `[Enabled]`/`[Disabled]` status), and toggle profiles manually on demand.
- **Auto-elevation and stealth:** Requests Administrator privileges automatically (required for PnP device control and the scheduled task) and hides the PowerShell console.
- **Persistent startup:** Registers an elevated Scheduled Task (`ControllerProfileMonitor`) that starts the app at logon without a UAC prompt.
- **Safety:** Enforces single-instance execution. On exit it returns to the idle state and unmutes any inputs it was controlling (see [How It Works](#how-it-works)).

## Quick Start

### Option 1: Run directly from PowerShell (Click the copy button next to the code below, paste into Powershell or Terminal, and press enter.)
```powershell
Start-Process powershell -WindowStyle Hidden -ArgumentList '-NoProfile -ExecutionPolicy Bypass -Command "irm ''https://raw.githubusercontent.com/ranalli/Hardware-Profile-Switcher/refs/heads/main/ControllerProfileMonitor.ps1'' | iex"'
```
Accept the UAC prompt. Avoid launching this through `Win + R`, which is more likely to trigger antivirus warnings.

### Option 2: Local script (antivirus-friendly) (Click the copy button next to the code below, paste into Powershell or Terminal, and press enter.)
```powershell
$dir = Join-Path $env:LOCALAPPDATA 'SCMonitor'
New-Item -ItemType Directory -Path $dir -Force | Out-Null
$ps1 = Join-Path $dir 'ControllerProfileMonitor.ps1'
Invoke-RestMethod 'https://raw.githubusercontent.com/ranalli/Hardware-Profile-Switcher/refs/heads/main/ControllerProfileMonitor.ps1' -OutFile $ps1
Start-Process powershell -ArgumentList "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$ps1`""
```

You can also download the `.ps1` manually and run it with the same `-File` command.

### First run

The first time the app starts, it:

1. Saves a copy of itself to `%LOCALAPPDATA%\SCMonitor\ControllerProfileMonitor.ps1`. If it was started with `irm | iex`, it saves the code it is running, or downloads it from GitHub if that is not available. If the copy can't be saved (for example, when offline), setup is tried again on the next launch.
2. Creates a **Controller Profile Monitor** shortcut on your Desktop. The shortcut starts the local copy. Expect a UAC prompt when you open it, because the app needs Administrator rights.
3. Shows a **Welcome** window with these options, then a **Continue** button:

   | Option | Default |
   |---|---|
   | **Launch at Startup** | On |
   | **Check for updates at startup** | On |
   | **Install updates automatically** | Off (available only when update checks are on) |

   You can change all three later in **Settings**.
4. Offers to create your first profile if none exist.

Users upgrading from v5 will see the first-run steps once.

If you later launch a same-or-newer version from somewhere else (for example `Downloads`), the installed copy in `%LOCALAPPDATA%\SCMonitor` is refreshed automatically.

## Usage

Right-click the tray icon to access:

| Menu item | What it does |
|---|---|
| **Enable '*Profile*' Profile (Manual)** | Forces a profile on, overriding automatic detection. Click again to return to automatic mode. |
| **+ Create New Profile...** | Wizard: controllers, trigger executables, secondary apps, optional audio devices, and optional profile-specific mic hotkeys. |
| **Manage Profiles** | Per profile: select controllers, set audio devices, set mic hotkeys, add/remove trigger executables, add/remove secondary apps, or delete the profile. |
| **Main Default Audio Devices...** | Sets the output/input Windows returns to when no profile is active. |
| **Mic Hotkeys** | Shows the current status, opens **Global Mic Hotkey Settings...**, and has **Suspend Mic Hotkeys**, which unmutes all controlled inputs until you turn it off. |
| **Pause Poller** | Temporarily stops automatic switching. |
| **Settings...** | Launch at Startup, update options, **Check for Updates...**, installed version, log level, and **Open config and logs folder**. See [Settings](#settings). |
| **Exit** | Returns to the idle state and closes the app. |

The tray tooltip shows the active profile and, while mic hotkeys are on, whether the mic is **LIVE** or **MUTED**.

### Audio devices

- Choose a playback device, a recording device, or both. Devices left on **(Use main default)** (per profile) or **(Don't change)** (main default) are not switched for that direction.
- A profile that does not set a device uses the main default for that direction, if one is set.
- If a chosen device is not currently connected, the script falls back to the main default and logs it.
- Audio is switched when a profile activates or deactivates, when toggled manually, on exit, and once at launch if nothing is running. It does not continuously override changes you make while idle.
- By default both the *Default Device* and *Default Communications Device* roles are set. To leave the Communications role alone, set `$script:AudioSetCommunicationsDevice = $false` near the top of the script.
- Audio switching uses Windows' undocumented `IPolicyConfig` interface (the same one the Sound control panel uses). It is long-standing and works on Windows 10 and 11, but Microsoft could change it.

### Mic hotkeys

Pick the inputs to control, one or more hotkeys, and a hotkey mode:

| Mode | Default state | While a hotkey is held |
|---|---|---|
| **Push-to-Talk** | Muted | Live |
| **Push-to-Mute** | Live | Muted |
| **Toggle** | Starts muted | Each press switches between muted and live |

- **Hotkeys:** Add as many as you like; any one of them works. Click **Add Hotkey...** and press the key:
  - Hold **Ctrl / Shift / Alt / Win** and press another key for a combination.
  - Press and release a modifier on its own to use just that key (for example **Left Ctrl**).
  - **Middle** and **side mouse buttons (4 / 5)** work too.
- **Extra modifiers are allowed:** A hotkey of `V` still works while you hold Shift to sprint. A hotkey of `Ctrl + V` requires Ctrl.
- **Release delay (0–1000 ms):** In Push-to-Talk and Push-to-Mute, the held state lasts this long after you release the hotkey, so the end of a sentence isn't cut off. It does not apply to Toggle.
- **Hotkeys are not blocked:** The key still reaches your game or app.
- **Keys from other programs count:** A joystick button mapped to a key with JoyToKey can act as a mic hotkey.
- **Global vs. per profile:** The global settings apply when no profile is active. Each profile can **use the global settings**, use its own **custom** settings (inputs, hotkeys, mode, and delay), or turn mic hotkeys **off** while that profile is active.
- **Mute is applied to the Windows input device itself,** so every app (Discord, the game, etc.) sees the same state. The state is re-applied every 2 seconds, which covers re-plugged microphones but also means manual mute changes to a controlled input don't last while mic hotkeys are on.
- **Inputs are unmuted** when mic hotkeys are turned off or suspended, when an input is removed from the list, and when the app exits. If the app is force-closed while an input is muted, the next launch unmutes it before applying your settings.

### Settings

| Setting | What it does |
|---|---|
| **Launch at Startup** | Enables or disables the elevated logon Scheduled Task. |
| **Check for updates at startup** | Checks GitHub once, 15 seconds after launch. |
| **Install updates automatically** | Lets the startup check install a newer version without asking. Available only when update checks are on. |
| **Check for Updates...** | Checks now and shows the result. The installed version is shown next to it. |
| **Logging** | **Disabled**: no log is written. **Info**: what the app does (profiles, devices, audio, mic hotkeys, updates). **Debug**: Info plus detailed diagnostics. |
| **Open config and logs folder** | Opens `%LOCALAPPDATA%\SCMonitor` with `profiles_config.json` selected. |

### Updates

- **Check for Updates...** downloads the published script from GitHub and compares its `$script:AppVersion` with the running version.
- If a newer version is found and passes a PowerShell syntax check, the app asks before installing. It then replaces the copy it is running from (and the installed copy, if different) and restarts itself.
- The startup check only shows a message if an update is available. Errors are written to the log.
- With **Install updates automatically** on, the startup check installs without asking and restarts. If a profile is active at that moment, the update is postponed to the next start so your session isn't interrupted. A manual **Check for Updates...** always asks first.

## How It Works

- **Profile priority:** Profiles are checked in list order, and the first one with a running trigger executable wins. A manual override takes precedence over detection.
- **Idle state:** When no profile is active, **all controllers assigned to any profile are disabled**, the main default audio devices (if set) are restored, and the global mic hotkey settings apply. Exiting the app also returns to this state and unmutes controlled inputs.
- **Secondary apps:** Launched when a profile activates (if not already running) and force-closed when it deactivates, unless the next profile also uses them.
- **Detection is by process name**, so any `.exe` with the same file name as a trigger will activate the profile.
- **Mic hotkeys run on their own threads** with a low-level keyboard hook, so hotkeys respond immediately even while the poller is busy. The mouse hook is only installed while a mouse-button hotkey is configured.

## Files

Stored in `%LOCALAPPDATA%\SCMonitor\`:

- **`profiles_config.json`:** Profiles (controller IDs, trigger and secondary executables, audio devices, mic hotkey settings), the main default audio devices, global mic hotkey settings, and app settings (first-run flag, update preferences, log level). Configs from v4 and v5 load unchanged; mic hotkeys start turned off and every profile starts on **Use global**.
- **`service_log.txt`:** Activity log, reset when it exceeds 1 MB. Each line is tagged `[INFO ]` or `[DEBUG]`. Set the level in **Settings**.
- **`ControllerProfileMonitor.ps1`:** Installed copy, created on first run. The Desktop shortcut, the startup task, and updates use this copy.
- **`sc.png` / `sc.ico`** *(optional)*: Custom tray icon. Place it here or next to the script. Otherwise the script downloads a default icon or falls back to an embedded one.

A **Controller Profile Monitor** shortcut is also created on your Desktop.

## Requirements

- **OS:** Windows 10 or 11
- **PowerShell:** 5.1 or newer (Windows PowerShell)
- **Permissions:** Administrator rights (the script prompts via UAC)
- **Internet access** *(optional)*: Only needed for update checks, the default icon, and `irm | iex` installs.

## Publishing a new version

1. Raise `$script:AppVersion` near the top of the script (for example `6.0.0` → `6.1.0`).
2. Commit it to the repository as `ControllerProfileMonitor.ps1`. Running copies compare against this file, so the file name must stay the same.

## Notes

- Disabling controllers, changing default audio devices, and muting inputs affect the whole system. Test with a profile you can easily switch back from before relying on it.
