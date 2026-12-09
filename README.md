# Controller Profile Monitor (`ControllerProfileMonitor.ps1`)

A lightweight Windows system tray utility that automatically manages custom HID game controller profiles (such as VIRPIL, Simucube, or Heusinkveld setups), companion apps (such as **JoyToKey**, **SimHub**, or **VoiceAttack**), Windows default audio devices, and microphone hotkeys based on which trigger executables are running.

**Current version: 6.2.0**

## Features

- **Dashboard (new in 6.2):** The manager opens on a status overview: active profile, controllers, mic hotkeys, power plan and tweaks, audio, per-profile usage stats, recent activity, and quick actions.
- **Manager window (new in 6.1):** One window to create and manage everything, with tabs for Profiles, Devices, Audio, Mic Hotkeys, Tweaks, and Log. Device scans run in the background with progress bars, so the window stays responsive.
- **Controller order (new in 6.1):** A profile can re-enable its controllers one at a time in an order you choose when it activates. Games and `joy.cpl` generally number controllers in the order they appear, so this keeps your stick, throttle, and pedals in the same slots.
- **Per-profile performance options (new in 6.1):** While a profile is active: switch power plan, turn off USB selective suspend, turn off mouse acceleration, flush DNS, raise the game's process priority, and close background apps (restarting them afterwards). Everything is put back when the profile ends.
- **System-wide tweaks (new in 6.1):** Well-known gaming and network tweaks with one-click apply and revert. Original values are backed up first.
- **Controller test (new in 6.1.4):** See every axis, button and hat switch live, check which buttons have been tested, spot jittery axes, and watch an input event log. It works while a game has focus, and Xbox-style controllers get a rumble test.
- **Profile tools (new in 6.1):** Duplicate, rename, reorder (priority), import/export, and notifications when the active profile changes.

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

### Option 1: Run directly from PowerShell
```powershell
Start-Process powershell -WindowStyle Hidden -ArgumentList '-NoProfile -ExecutionPolicy Bypass -Command "irm ''https://raw.githubusercontent.com/ranalli/Hardware-Profile-Switcher/refs/heads/main/ControllerProfileMonitor.ps1'' | iex"'
```
Accept the UAC prompt. Avoid launching this through `Win + R`, which is more likely to trigger antivirus warnings.

### Option 2: Local script (antivirus-friendly)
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

### Manager window

Double-click the tray icon, or right-click it and choose **Open Manager...**. Closing the window keeps the app running in the tray.

The header shows the active profile and the mic state, with **Pause poller** and **Settings** buttons. The status bar at the bottom shows what the app is doing, with a progress bar during slow tasks.

| Tab | What it's for |
|---|---|
| **Dashboard** | Everything at a glance, plus quick actions. See [Dashboard](#dashboard). |
| **Profiles** | Create, duplicate, rename, delete, reorder, import and export profiles, or activate one manually. The profile nearest the top wins when several trigger programs run. Each profile has four pages, described below. |
| **Devices** | All connected game controllers (optionally every USB HID device) with status, VID/PID, and which profiles use them. Enable or disable devices, copy instance IDs, open Game Controllers (`joy.cpl`) or Device Manager, or click **Test input** to open the selected device in the Controller Test tab. |
| **Controller Test** | Live diagnostics for one controller at a time. See [Controller test](#controller-test). |
| **Audio** | The main default output and input, plus every connected audio device and where it is used. |
| **Mic Hotkeys** | A large LIVE / MUTED / OFF indicator, the global mic hotkey settings, a suspend switch, and each profile's mic hotkey mode. |
| **Tweaks** | System-wide gaming and network tweaks. See [Tweaks](#tweaks). |
| **Log** | The last 500 lines of the log, refreshed automatically, with the log level and a Clear button. |

### Dashboard

The first tab, refreshed every 1.5 seconds while it's open.

| Area | What it shows |
|---|---|
| **Active profile** | The active profile, whether it's manual or automatic (and which program triggered it), how long it has been active, and how many profile switches happened this session. Turns orange while the poller is paused. |
| **Controllers** | How many game controllers are enabled out of those connected, how many the profiles use, and any profile controllers that aren't connected. |
| **Mic hotkeys** | LIVE / MUTED / Off, with the current mode and where the settings come from. |
| **Power and tweaks** | The current power plan, which performance changes the active profile has made, how many system tweaks this app applied, and the last update check result. |
| **Audio** | The output and input Windows should be using right now. |
| **Quick actions** | Activate any profile manually (or release it), pause or resume the poller, rescan devices, open the Controller Test, and check for updates. |
| **Profiles table** | Each profile's status (Active, Active (manual), Trigger running, or Idle), controllers connected, which trigger programs are running, how many times it has been activated, total time active, and when it was last active. Double-click a row to open that profile. |
| **Recent activity** | The latest Info-level log entries, newest first. |

Activation counts and time active are saved in `profiles_config.json`, so they add up across sessions. They follow a profile when you rename it.

#### Profile pages

| Page | What it does |
|---|---|
| **Controllers** | Tick the controllers the profile uses and put them in order with **Up** / **Down**. Optionally re-enable them one by one in that order whenever the profile activates, with an adjustable delay. **Apply order now** runs it straight away for the active profile. |
| **Triggers & Apps** | **Trigger programs** turn the profile on. **Companion apps** start with it and close after. **Close while active** closes background apps when it starts, and can restart them when it ends. Add programs by file or by picking from what is running now. |
| **Audio & Mic** | Default output and input while the profile is active, and its mic hotkeys. |
| **Performance** | Power plan, USB selective suspend off, mouse acceleration off, DNS flush, and the trigger programs' priority. |

### Tray menu

Right-click the tray icon to access:

| Menu item | What it does |
|---|---|
| **Open Manager...** | Opens the manager window (also double-click the icon). |
| **Enable '*Profile*' Profile (Manual)** | Forces a profile on, overriding automatic detection. Click again to return to automatic mode. |
| **+ Create New Profile...** | Wizard: controllers, trigger executables, secondary apps, optional audio devices, and optional profile-specific mic hotkeys. |
| **Manage Profiles** | Per profile: select controllers, set audio devices, set mic hotkeys, add/remove trigger executables, add/remove secondary apps, or delete the profile. |
| **Main Default Audio Devices...** | Sets the output/input Windows returns to when no profile is active. |
| **Mic Hotkeys** | Shows the current status, opens **Global Mic Hotkey Settings...**, and has **Suspend Mic Hotkeys**, which unmutes all controlled inputs until you turn it off. |
| **Pause Poller** | Temporarily stops automatic switching. |
| **Settings...** | Profile change notifications, Launch at Startup, update options, **Check for Updates...**, installed version, log level, and **Open config and logs folder**. See [Settings](#settings). |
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
| **Show a notification when the active profile changes** | A tray notification each time a profile turns on or off. On by default. |
| **Logging** | **Disabled**: no log is written. **Info**: what the app does (profiles, devices, audio, mic hotkeys, updates). **Debug**: Info plus detailed diagnostics. |
| **Open config and logs folder** | Opens `%LOCALAPPDATA%\SCMonitor` with `profiles_config.json` selected. |

### Updates

- **Check for Updates...** downloads the published script from GitHub and compares its `$script:AppVersion` with the running version.
- If a newer version is found and passes a PowerShell syntax check, the app asks before installing. It then replaces the copy it is running from (and the installed copy, if different) and restarts itself.
- The startup check only shows a message if an update is available. Errors are written to the log.
- With **Install updates automatically** on, the startup check installs without asking and restarts. If a profile is active at that moment, the update is postponed to the next start so your session isn't interrupted. A manual **Check for Updates...** always asks first.

### Controller test

Pick a controller from the list on the **Controller Test** tab (or select one on the **Devices** tab and click **Test input**). The view shows:

| Area | What it shows |
|---|---|
| **Header** | Name, VID/PID (or XInput slot), how many reports per second the device sends, and how many axes, buttons and hats it has. |
| **Stick plots** | X/Y, plus Rx/Ry (or Z/Rz) as a moving dot with a short trail, to check centring and circularity. |
| **Axis bars** | Every axis, including sliders, dials, throttle, rudder, brake and clutch. Each shows the raw value and percent, the range reached so far (light blue), and **jitter**: how much it moved in the last 0.6 s. Leave the control untouched; jitter should be at or near 0. A larger number points to a worn or noisy pot or sensor. |
| **Hats** | Each hat switch as a compass, with its angle. |
| **Button grid** | Every button the device reports, with no 32-button limit. Blue means held now, green means pressed at least once, and a counter shows how many you've tested. |
| **Input events** | A timestamped list of button presses, releases, hat moves and connects/disconnects. Optionally it also lists keyboard and mouse keys, which helps when testing macro or JoyToKey mappings. **Copy events** puts the list on the clipboard. |

- If the profile picked for **Display all joystick axes enabled for this profile** isn't active, its controllers are disabled and can't be read. An **Activate '*profile*'** button appears next to the picker. It switches the profile on manually, so its controllers are enabled and appear in the view as Windows brings them up. While it's on manually, the button changes to **Release '*profile*'**.
- **Display all joystick axes enabled for this profile** shows every controller the chosen profile uses in one scrolling view, in the profile's controller order. Each controller gets compact axis bars (two columns on wide windows), its hats and its button grid. The event list then shows only input from those controllers. Pick **(Active profile)** to follow whichever profile is active, or pick a specific profile. Controllers that aren't sending input (unplugged or disabled) are listed at the top.
- **Reset min/max** clears the range reached, the jitter readings and the tested buttons (for every shown controller in the all-controllers view).
- **Rumble test** runs both motors for 0.8 s on Xbox-style (XInput) controllers.
- The test reads input directly from Windows, so it keeps working while a game has focus.
- The reader starts automatically the first time you open the tab and keeps running while you switch tabs (so controllers aren't detected again each time). **Stop reader** turns it off and it stays off, even when you come back to the tab, until you click **Start reader**. It also stops when you close the manager window.
- Controllers that the active profile has disabled won't appear. Activate a profile that uses them, or enable them on the Devices tab.
- Keyboard and mouse keys are only collected while that option is ticked and the tab is open, and they're never saved.

### Controller order

Windows can't renumber a device directly. Instead, the app disables the profile's ticked controllers, then enables them one at a time, top to bottom, waiting the set delay between each (750 ms by default). Most games, and the Game Controllers control panel, number controllers in the order they appear, so this sets that order.

- Turn it on per profile on the **Controllers** page, then **Save controllers**.
- Check the result in **Game Controllers...** (`joy.cpl`) or in the game. If a controller still lands in the wrong slot, increase the delay.
- Some games keep their own device list keyed by device ID and ignore order. Those games are unaffected, for better or worse.
- Ordering happens each time the profile activates, so the controllers briefly disconnect and reconnect at that moment.

### Performance options

Set on each profile's **Performance** page and **Triggers & Apps** page. They apply when the profile activates and are put back when it ends:

| Option | Effect |
|---|---|
| **Power plan** | Switches to the chosen plan, then back to the previous one. |
| **USB selective suspend off** | Stops Windows powering down idle USB ports on the active plan, a common cause of controllers dropping out. |
| **Mouse acceleration off** | Turns off *Enhance pointer precision*. |
| **Flush DNS** | Clears the DNS cache when the profile starts. |
| **Trigger program priority** | Sets the game's process priority (Normal, Above normal, or High). |
| **Close while active** | Closes the listed programs, and restarts them afterwards if you choose. |

If the app is closed unexpectedly while a profile is active, these are put back the next time it starts.

### Tweaks

System-wide settings that stay in effect even when the app isn't running. Each checkbox shows whether a tweak is currently on: **tick it to turn it on, untick it to turn it off**. The change happens straight away, the status column updates, and the change is written to the log (with every registry value at the **Debug** log level).

- The app saves the original values the first time you turn a tweak on, and unticking restores them (or Windows' defaults if the tweak was turned on some other way).
- **Undo all tweaks made here** restores everything the app has a backup for.
- **Create restore point** makes a Windows restore point, if System Protection is on.
- If the app is elevated with a different administrator account than the one you're signed in with, the tab warns you: per-user tweaks (Game Mode, Game Bar recording, mouse acceleration) would change that other account.

| Tweak | What it changes | Takes effect |
|---|---|---|
| **Windows Game Mode on** | `AutoGameModeEnabled` / `AllowAutoGameMode` | Immediately |
| **Xbox Game Bar background recording off** | `GameDVR_Enabled` / `AppCaptureEnabled` | After sign-out |
| **Higher multimedia scheduling priority for games** | MMCSS *Games* task: Priority 6, Scheduling and SFIO High | After restart |
| **Network throttling off** | `NetworkThrottlingIndex` = 0xFFFFFFFF, `SystemResponsiveness` = 10 | After restart |
| **Nagle's algorithm off** | `TcpAckFrequency` / `TCPNoDelay` = 1 on connected adapters. Only affects games that use TCP. | After restart |
| **USB selective suspend off** | Current power plan, plugged in and on battery | Immediately |
| **Mouse acceleration off** | *Enhance pointer precision* | Immediately |
| **Add the Ultimate Performance power plan** | Adds Windows' hidden plan so profiles can use it | Immediately |

These are widely used tweaks, but results vary by system, and some (like Nagle) only matter for certain games. Apply them one at a time if you want to measure the difference.

## How It Works

- **Profile priority:** Profiles are checked in list order, and the first one with a running trigger executable wins. A manual override takes precedence over detection.
- **Idle state:** When no profile is active, **all controllers assigned to any profile are disabled**, the main default audio devices (if set) are restored, and the global mic hotkey settings apply. Exiting the app also returns to this state and unmutes controlled inputs.
- **Secondary apps:** Launched when a profile activates (if not already running) and force-closed when it deactivates, unless the next profile also uses them.
- **Detection is by process name**, so any `.exe` with the same file name as a trigger will activate the profile.
- **Mic hotkeys run on their own threads** with a low-level keyboard hook, so hotkeys respond immediately even while the poller is busy. The mouse hook is only installed while a mouse-button hotkey is configured.

## Files

Stored in `%LOCALAPPDATA%\SCMonitor\`:

- **`profiles_config.json`:** Profiles (controller IDs and order, trigger and secondary executables, audio devices, mic hotkey settings, performance options), the main default audio devices, global mic hotkey settings, tweak backups, profile usage stats, and app settings (first-run flag, update preferences, log level, notifications). Configs from v4 and v5 load unchanged; mic hotkeys start turned off and every profile starts on **Use global**.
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
