# Test-KeyboardInput.ps1

Read-only diagnosis of keyboard input on Windows: which keys the system actually receives, and what in Windows could be swallowing the rest.

Use it when some keys stop working after an update, a driver change, or a remap tool was installed. It separates a hardware key failure from a software cause.

## Requirements

- Windows PowerShell 5.1 or PowerShell 7+
- Administrator for the full picture (HKLM scancode map and the event log are skipped without it)

## Usage

```powershell
git clone https://github.com/lbrealdev/windows-toolbox.git
cd windows-toolbox

# Collect only
powershell -ExecutionPolicy Bypass -File .\scripts\Test-KeyboardInput.ps1

# Collect, then press keys interactively
powershell -ExecutionPolicy Bypass -File .\scripts\Test-KeyboardInput.ps1 -KeyTest

# Narrow the event window
powershell -ExecutionPolicy Bypass -File .\scripts\Test-KeyboardInput.ps1 -EventDays 2 -MaxEvents 20

# Write the results somewhere else
powershell -ExecutionPolicy Bypass -File .\scripts\Test-KeyboardInput.ps1 -OutputPath C:\Temp\keyboard-info
```

Without git, download the script from GitHub and run the same command from the folder it is in. `-ExecutionPolicy Bypass` applies only to that run and does not change the system policy.

## Parameters

- `-OutputPath`: folder where the results are written. Defaults to `keyboard-info-<COMPUTERNAME>-<timestamp>` next to the script.
- `-KeyTest`: run the interactive key capture after the collection.
- `-EventDays`: how many days back to read System event log entries. Defaults to `7`.
- `-MaxEvents`: maximum number of System event log entries to record. Defaults to `60`.

## What it collects

- `System`: model, serial number, BIOS version and date
- `Windows`: edition, build, install date, last boot
- `Keyboards`: every keyboard device the system reports, with its status
- `KeyboardDrivers`: keyboard and HID driver versions, providers and signing state
- `ProblemDevices`: every device with a non-zero device manager error code, and what that code means
- `KeyFilters`: Filter Keys, Sticky Keys, Toggle Keys and Mouse Keys state, plus repeat rate
- `ScancodeMap`: HKLM and HKCU scancode remaps, decoded into from/to/action. A `disabled` entry is a key someone turned off in the registry
- `Layouts`: active layouts, preloaded keyboard layouts and installed input methods
- `RemapTools`: keyboard remapping software installed (PowerToys, AutoHotkey, SharpKeys, KeyTweak, Interception), and whether it is running
- `InputServices`: state of the input-related services
- `RecentUpdates`: installed updates, newest first
- `SystemEvents`: input, plug-and-play and Windows Update errors and warnings from the System log
- `Findings`: a short list of what in Windows could be causing missing keys

## The key capture

`-KeyTest` reads keys through the console and prints every key it receives with its name, character code, virtual key code and modifiers. Press every key once; `Esc` ends the test and counts as a tested key.

It then compares what arrived against a core set of keys (letters, digits, `Enter`, `Space`, `Backspace`, `Tab`, `Esc` and the four arrows) and lists the ones that never arrived.

**How to read the result:**

- A key that **arrives** here is reaching Windows. If it does nothing in an application, the problem is in that application, not the keyboard.
- A key that **never arrives** here is not reaching Windows at all. That points at the keyboard hardware, the ribbon cable, or the firmware.

One caveat: the console reports physical key names, not the layout mapping. `Ñ`, for example, arrives as the key in the `;` position on a Spanish layout — that is a normal pass.

To confirm a hardware failure, rerun the key capture in a different environment: the BIOS setup screen (press `F2` at power-on and move around with the arrows) or the built-in diagnostics (`F12` → Diagnostics). If keys also fail there, before any Windows driver is loaded, Windows is not the cause.

## Output

The output folder contains:

- `keyboard-info.json`: all collected data
- `keyboard-info.txt`: human-readable summary

If a section fails, the error is recorded in that section and the script continues with the rest. On a non-Windows host most sections fail that way, by design.

## Privacy

It changes nothing on the system and sends nothing over the network. Everything runs locally.

Serial numbers appear in the output. Do not commit or share it publicly. `.gitignore` already excludes `keyboard-info-*/`.
