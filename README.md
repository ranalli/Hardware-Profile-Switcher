# Controller Profile Monitor (`ControllerProfileMonitor.ps1`)

A lightweight Windows system tray utility that automatically manages custom HID game controller profiles (such as VIRPIL, Simucube, or Heusinkveld setups) and companion apps (such as **JoyToKey**, **SimHub**, or **VoiceAttack**) based on active trigger executables.

## Features

- **Automated Profile Management:** Polls processes every 3 seconds to enable/disable assigned HID game controllers and launch/close secondary apps in sync with each profile's trigger executables (`.exe`).
- **Auto-Elevation & Stealth:** Automatically requests Administrator privileges (necessary for PnP device control) and hides the PowerShell console.
- **Persistent Startup:** Option in the tray menu to save a local copy to `%LOCALAPPDATA%\SCMonitor` and register an elevated Windows Scheduled Task (`ControllerProfileMonitor`).
- **Interactive Setup & Device Picker:** Guided wizard and tray menu to create/manage custom profiles, pick controllers by their actual USB/bus-reported product names (with `[Enabled]`/`[Disabled]` status), and toggle profiles manually on demand.
- **Built-in Assets & Safety:** Uses an embedded fallback tray icon, enforces single-instance execution, and safely resets active profiles and secondary apps upon exit.

## Quick Start

### Option 1: Run from PowerShell (Recommended)
```powershell
Start-Process powershell -WindowStyle Hidden -ArgumentList '-NoProfile -ExecutionPolicy Bypass -Command "\(f=\"\)env:TEMP\ControllerProfileMonitor.ps1\"; irm ''https://raw.githubusercontent.com/ranalli/Hardware-Profile-Switcher/refs/heads/main/DeviceHardwareSwitcher.ps1'' -OutFile \(f; &\)f"'
```
*(Accept the UAC prompt. Avoid running directly via `Win + R` to prevent antivirus flags).*

### Option 2: Local Script (Antivirus-Friendly)
```powershell
mkdir "\$env:LOCALAPPDATA\SCMonitor" -Force | Out-Null
irm "https://raw.githubusercontent.com/ranalli/Hardware-Profile-Switcher/refs/heads/main/DeviceHardwareSwitcher.ps1" -OutFile "\$env:LOCALAPPDATA\SCMonitor\ControllerProfileMonitor.ps1"
Start-Process powershell -ArgumentList '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%LOCALAPPDATA%\SCMonitor\ControllerProfileMonitor.ps1"'
```

## Usage & Configuration

Right-click the system tray icon to manually toggle profiles, create or manage profiles (controllers, trigger `.exe` files, and secondary apps), pause monitoring, toggle startup persistence, or open the config/logs folder.

Files are stored in `%LOCALAPPDATA%\SCMonitor\`:
- **`profiles_config.json`**: Saved custom profiles, device IDs, trigger executables, and secondary app paths.
- **`service_log.txt`**: Rotating activity log (up to 1 MB).
- **`ControllerProfileMonitor.ps1`**: Local script copy saved when **Launch at Startup** is enabled.

## Requirements

- **OS:** Windows 10 or 11 (64-bit)
- **PowerShell:** 5.1 or newer
- **Permissions:** Administrator rights
