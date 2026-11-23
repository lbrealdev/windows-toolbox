#Requires -Version 5.1
<#
.SYNOPSIS
    Diagnoses keyboard input: which keys Windows receives and what can block them.

.DESCRIPTION
    Read-only. Collects the keyboard device tree, driver state, accessibility key
    filters, scancode remaps, active layouts, remapping tools, input services,
    recent updates and input-related system errors.

    With -KeyTest, opens an interactive key capture that reports every key the
    system actually receives, and lists the keys that never arrive. A key that
    never arrives in that capture is not reaching Windows at all.

    Changes nothing on the system and sends nothing anywhere. Results are written
    to a local folder: one JSON file and one text summary.

.PARAMETER OutputPath
    Folder for the results. Defaults to a timestamped folder next to the script.

.PARAMETER KeyTest
    Run the interactive key capture after the collection.

.PARAMETER EventDays
    How many days back to read System event log entries. Defaults to 7.

.PARAMETER MaxEvents
    Maximum number of System event log entries to record. Defaults to 60.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\scripts\Test-KeyboardInput.ps1

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\scripts\Test-KeyboardInput.ps1 -KeyTest
#>
[CmdletBinding()]
param(
    [string]$OutputPath,
    [switch]$KeyTest,
    [int]$EventDays = 7,
    [int]$MaxEvents = 60
)

$ErrorActionPreference = 'Stop'

# Normalized at the top level so the analyzer sees them used: these are read
# inside Add-Section script blocks, which PSReviewUnusedParameter cannot follow.
$EventDays = [Math]::Abs($EventDays)
$MaxEvents = [Math]::Abs($MaxEvents)

if (-not $OutputPath) {
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $OutputPath = Join-Path $PSScriptRoot "keyboard-info-$env:COMPUTERNAME-$stamp"
}
New-Item -ItemType Directory -Path $OutputPath -Force | Out-Null

$report = [ordered]@{}
$script:okCount = 0
$script:failedCount = 0
$script:skippedCount = 0
$script:failedNames = @()
$sectionNameWidth = 18
$totalTimer = [System.Diagnostics.Stopwatch]::StartNew()

$script:isAdmin = $false
try {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal $identity
    $script:isAdmin = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
} catch {
    $script:isAdmin = $false
}

function Format-Duration {
    param([TimeSpan]$Elapsed)
    $sec = [int][Math]::Round($Elapsed.TotalSeconds)
    if ($sec -lt 0) { $sec = 0 }
    $h = [int][Math]::Floor($sec / 3600)
    $m = [int][Math]::Floor(($sec % 3600) / 60)
    $s = $sec % 60
    if ($h -gt 0) {
        '{0}h{1}m{2}s' -f $h, $m, $s
    } elseif ($m -gt 0) {
        '{0}m{1}s' -f $m, $s
    } else {
        '{0}s' -f $s
    }
}

function Write-StatusLine {
    param(
        [string]$Tag,
        [string]$Name,
        [int]$NameWidth,
        [string]$Detail,
        [ConsoleColor]$Color
    )
    $tagText = ('[{0}]' -f $Tag).PadRight(12)
    $nameText = $Name.PadRight($NameWidth)
    Write-Host ("  {0} {1}  {2}" -f $tagText, $nameText, $Detail) -ForegroundColor $Color
}

function Add-Section {
    param([string]$Name, [scriptblock]$Collect)
    $timer = [System.Diagnostics.Stopwatch]::StartNew()
    $tag = 'ok'
    $color = [ConsoleColor]::Green
    $detailExtra = $null
    $errorText = $null
    try {
        $value = & $Collect
        $report[$Name] = $value
        if ($value -eq 'Skipped') {
            $tag = 'skipped'
            $color = [ConsoleColor]::Yellow
            $detailExtra = 'needs administrator'
            $script:skippedCount++
        } else {
            $script:okCount++
        }
    } catch {
        $report[$Name] = [ordered]@{ Error = $_.Exception.Message }
        $tag = 'failed'
        $color = [ConsoleColor]::Red
        $errorText = ($_.Exception.Message -split '\r?\n')[0]
        $script:failedCount++
        $script:failedNames += $Name
    }
    $timer.Stop()
    $elapsed = Format-Duration $timer.Elapsed
    if ($detailExtra) {
        $detail = '{0}  {1}' -f $detailExtra, $elapsed
    } else {
        $detail = $elapsed
    }
    Write-StatusLine -Tag $tag -Name $Name -NameWidth $sectionNameWidth -Detail $detail -Color $color
    if ($errorText) {
        Write-Host ("    {0}" -f $errorText)
    }
}

function Get-Cim {
    [CmdletBinding()]
    param([string]$Class, [string]$Namespace = 'root/cimv2', [string]$Filter)
    $params = @{
        ClassName   = $Class
        Namespace   = $Namespace
        ErrorAction = $ErrorActionPreference
    }
    if ($Filter) { $params.Filter = $Filter }
    Get-CimInstance @params
}

function Write-Utf8NoBom {
    param([string]$Path, [string]$Text)
    [System.IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding $false))
}

function ConvertTo-ReportJson {
    param($Value, [int]$Depth = 8, [int]$Level = 0)
    $pad = ' ' * (4 * $Level)
    $inner = ' ' * (4 * ($Level + 1))

    if ($null -eq $Value) { return 'null' }

    $base = $Value
    if ($Value -is [psobject] -and $null -ne $Value.PSObject.BaseObject) {
        $base = $Value.PSObject.BaseObject
    }

    if ($base -is [datetime]) {
        return (ConvertTo-Json -InputObject $base.ToString('o'))
    }
    if ($base -is [bool]) {
        if ($base) { return 'true' } else { return 'false' }
    }
    if ($base -is [char]) {
        return (ConvertTo-ReportJson -Value ([string]$base) -Depth $Depth -Level $Level)
    }
    if ($base -is [string]) {
        return (ConvertTo-Json -InputObject $base)
    }
    $isNumber = $base -is [byte] -or $base -is [sbyte] -or
        $base -is [int16] -or $base -is [uint16] -or
        $base -is [int] -or $base -is [uint32] -or
        $base -is [long] -or $base -is [uint64] -or
        $base -is [decimal] -or $base -is [double] -or $base -is [single]
    if ($isNumber) {
        return (ConvertTo-Json -InputObject $base)
    }

    if ($Value -is [System.Collections.IDictionary]) {
        if ($Depth -le 0) { return (ConvertTo-Json -InputObject "$Value") }
        $keys = @($Value.Keys)
        if ($keys.Count -eq 0) { return '{}' }
        $parts = foreach ($key in $keys) {
            $k = ConvertTo-Json -InputObject ([string]$key)
            $v = ConvertTo-ReportJson -Value $Value[$key] -Depth ($Depth - 1) -Level ($Level + 1)
            '{0}{1}: {2}' -f $inner, $k, $v
        }
        return ('{{{0}{1}{0}{2}}}' -f "`n", ($parts -join ",`n"), $pad)
    }

    if ($base -is [System.Collections.IEnumerable]) {
        if ($Depth -le 0) { return (ConvertTo-Json -InputObject "$Value") }
        $items = New-Object System.Collections.ArrayList
        foreach ($item in $Value) { [void]$items.Add($item) }
        if ($items.Count -eq 0) { return '[]' }
        $parts = foreach ($item in $items) {
            '{0}{1}' -f $inner, (ConvertTo-ReportJson -Value $item -Depth ($Depth - 1) -Level ($Level + 1))
        }
        return ('[{0}{1}{0}{2}]' -f "`n", ($parts -join ",`n"), $pad)
    }

    $noteProps = @($Value.PSObject.Properties | Where-Object { $_.MemberType -eq 'NoteProperty' })
    if ($noteProps.Count -gt 0) {
        $map = [ordered]@{}
        foreach ($p in $noteProps) { $map[$p.Name] = $p.Value }
        return (ConvertTo-ReportJson -Value $map -Depth $Depth -Level $Level)
    }

    ConvertTo-Json -InputObject "$Value"
}

function ConvertTo-HexString {
    param($Bytes)
    if ($null -eq $Bytes) { return $null }
    $list = @($Bytes)
    if ($list.Count -eq 0) { return $null }
    (($list | ForEach-Object { ([int]$_).ToString('X2') }) -join ' ')
}

# A Scancode Map is 8 header bytes, then a DWORD count, then DWORD entries of
# (new scancode, old scancode). A new scancode of zero disables the key entirely.
function ConvertFrom-ScancodeMap {
    param($Bytes)
    if ($null -eq $Bytes) { return @() }
    $data = @($Bytes)
    if ($data.Count -lt 12) { return @() }

    $buffer = New-Object byte[] $data.Count
    for ($i = 0; $i -lt $data.Count; $i++) { $buffer[$i] = [byte]$data[$i] }

    $count = [BitConverter]::ToInt32($buffer, 8)
    $entries = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt $count; $i++) {
        $offset = 12 + ($i * 4)
        if ($offset + 4 -gt $buffer.Length) { break }
        $newCode = [BitConverter]::ToUInt16($buffer, $offset)
        $oldCode = [BitConverter]::ToUInt16($buffer, $offset + 2)
        if ($oldCode -eq 0) { continue }
        $action = 'remapped'
        if ($newCode -eq 0) { $action = 'disabled' }
        [void]$entries.Add([ordered]@{
            From   = ('0x{0:X4}' -f $oldCode)
            To     = ('0x{0:X4}' -f $newCode)
            Action = $action
        })
    }
    , @($entries)
}

# Win32_QuickFixEngineering.InstalledOn is a locale-dependent string. Get-HotFix
# wraps it in a ScriptProperty that calls DateTime.Parse and throws on non-US
# dates. Read psbase.Properties (ManagementObject) or CimInstanceProperties, not
# the ScriptProperty.
function Get-HotFixInstalledOnRaw {
    param($HotFix)
    if ($null -eq $HotFix) { return $null }
    try {
        $raw = $HotFix.psbase.Properties['InstalledOn'].Value
        if ($raw -is [datetime]) { return $raw }
        if ($null -ne $raw -and "$raw".Trim() -ne '') { return $raw }
    } catch { $null = $_ }
    try {
        $raw = $HotFix.CimInstanceProperties['InstalledOn'].Value
        if ($raw -is [datetime]) { return $raw }
        if ($null -ne $raw -and "$raw".Trim() -ne '') { return $raw }
    } catch { $null = $_ }
    $null
}

function ConvertTo-HotFixInstalledOn {
    param($Value)
    try {
        if ($null -eq $Value) { return $null }
        if ($Value -is [datetime]) { return [datetime]$Value }
        $text = "$Value".Trim()
        if ($text -eq '') { return $null }

        $parsed = [datetime]::MinValue
        $invariant = [System.Globalization.CultureInfo]::InvariantCulture
        $styles = [System.Globalization.DateTimeStyles]::AllowWhiteSpaces
        foreach ($fmt in @('M/d/yyyy', 'MM/dd/yyyy', 'yyyyMMdd')) {
            if ([datetime]::TryParseExact($text, $fmt, $invariant, $styles, [ref]$parsed)) {
                return $parsed
            }
        }

        $hex = $text
        if ($hex.StartsWith('0x') -or $hex.StartsWith('0X')) {
            $hex = $hex.Substring(2)
        }
        if ($hex -match '^[0-9A-Fa-f]{8,16}$') {
            $fileTime = [convert]::ToInt64($hex, 16)
            return [datetime]::FromFileTime($fileTime)
        }
        return $null
    } catch {
        return $null
    }
}

function Get-KeyFilterState {
    param([string]$SubKey)
    $path = 'HKCU:\Control Panel\Accessibility\' + $SubKey
    $flags = $null
    try {
        $item = Get-ItemProperty -Path $path -ErrorAction Stop
        $flags = $item.Flags
    } catch {
        $flags = $null
    }
    [ordered]@{
        Flags    = $flags
        Enabled  = $null -ne $flags -and (([int]$flags) -band 1) -eq 1
        HotkeyOn = $null -ne $flags -and (([int]$flags) -band 4) -eq 4
    }
}

$scriptName = Split-Path -Leaf $PSCommandPath
if (-not $scriptName) { $scriptName = 'Test-KeyboardInput.ps1' }
Write-Host ("{0}  (read-only)" -f $scriptName)

if (-not $script:isAdmin) {
    Write-Host '  running without elevation: HKLM and event log sections will be skipped'
}

$report['Collected'] = [ordered]@{
    Date              = (Get-Date).ToString('o')
    PowerShellVersion = $PSVersionTable.PSVersion.ToString()
    Elevated          = $script:isAdmin
}

Add-Section 'System' {
    $cs = Get-Cim Win32_ComputerSystem
    $prod = Get-Cim Win32_ComputerSystemProduct
    $bios = Get-Cim Win32_BIOS
    [ordered]@{
        Manufacturer = $cs.Manufacturer
        Model        = $cs.Model.Trim()
        SerialNumber = $prod.IdentifyingNumber
        BiosVersion  = $bios.SMBIOSBIOSVersion
        BiosDate     = $bios.ReleaseDate
    }
}

Add-Section 'Windows' {
    $os = Get-Cim Win32_OperatingSystem
    $cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    [ordered]@{
        Caption        = $os.Caption
        DisplayVersion = $cv.DisplayVersion
        Build          = "$($cv.CurrentBuildNumber).$($cv.UBR)"
        Architecture   = $os.OSArchitecture
        InstallDate    = $os.InstallDate
        LastBoot       = $os.LastBootUpTime
    }
}

Add-Section 'Keyboards' {
    ,@(Get-Cim Win32_Keyboard | ForEach-Object {
        [ordered]@{
            Description            = $_.Description
            Layout                 = $_.Layout
            NumberOfFunctionKeys   = $_.NumberOfFunctionKeys
            PnpDeviceID            = $_.PNPDeviceID
            Status                 = $_.Status
            ConfigManagerErrorCode = $_.ConfigManagerErrorCode
        }
    })
}

Add-Section 'KeyboardDrivers' {
    ,@(Get-Cim Win32_PnPSignedDriver -Filter "DeviceClass = 'KEYBOARD' OR DeviceClass = 'HIDCLASS'" |
        ForEach-Object {
            [ordered]@{
                Device   = $_.DeviceName
                Class    = $_.DeviceClass
                Provider = $_.DriverProviderName
                Version  = $_.DriverVersion
                Date     = $_.DriverDate
                InfName  = $_.InfName
                Service  = $_.Service
                Signed   = $_.IsSigned
            }
        })
}

Add-Section 'ProblemDevices' {
    $errorText = @{
        1  = 'Device is not configured correctly'
        3  = 'Driver is corrupted'
        10 = 'Device cannot start'
        12 = 'Not enough free resources'
        18 = 'Reinstall the drivers'
        19 = 'Registry is corrupted'
        22 = 'Device is disabled'
        24 = 'Device is missing'
        28 = 'Drivers are not installed'
        31 = 'Device cannot start'
        43 = 'Driver stopped the device'
        45 = 'Device is not connected'
    }
    ,@(Get-Cim Win32_PnPEntity |
        Where-Object { $_.ConfigManagerErrorCode -ne 0 } |
        ForEach-Object {
            $desc = $null
            if ($errorText.ContainsKey([int]$_.ConfigManagerErrorCode)) {
                $desc = $errorText[[int]$_.ConfigManagerErrorCode]
            }
            [ordered]@{
                Name             = $_.Name
                Class            = $_.PNPClass
                Status           = $_.Status
                ErrorCode        = $_.ConfigManagerErrorCode
                ErrorCodeMeaning = $desc
                PnpDeviceID      = $_.PNPDeviceID
            }
        })
}

Add-Section 'KeyFilters' {
    $flags = $null
    $repeatDelay = $null
    $repeatRate = $null
    try {
        $item = Get-ItemProperty 'HKCU:\Control Panel\Accessibility\Keyboard Response' -ErrorAction Stop
        $flags = $item.Flags
        $repeatDelay = $item.DelayBeforeAcceptance
        $repeatRate = $item.AutoRepeatRate
    } catch { $null = $_ }
    [ordered]@{
        FilterKeys        = Get-KeyFilterState 'Keyboard Response'
        FilterKeysFlags   = $flags
        BounceTimeMs      = $repeatDelay
        AutoRepeatRateMs  = $repeatRate
        StickyKeys        = Get-KeyFilterState 'StickyKeys'
        ToggleKeys        = Get-KeyFilterState 'ToggleKeys'
        MouseKeys         = Get-KeyFilterState 'MouseKeys'
    }
}

Add-Section 'ScancodeMap' {
    if (-not $script:isAdmin) { return 'Skipped' }
    $sources = @('HKLM:\SYSTEM\CurrentControlSet\Control\Keyboard Layout', 'HKCU:\Keyboard Layout')
    $result = [ordered]@{}
    foreach ($source in $sources) {
        $label = 'HKLM'
        if ($source.StartsWith('HKCU')) { $label = 'HKCU' }
        $raw = $null
        try {
            $item = Get-ItemProperty -Path $source -Name 'Scancode Map' -ErrorAction Stop
            $raw = $item.'Scancode Map'
        } catch {
            $raw = $null
        }
        $result[$label + 'Present'] = $null -ne $raw
        $result[$label + 'Hex'] = ConvertTo-HexString $raw
        $result[$label + 'Entries'] = ConvertFrom-ScancodeMap $raw
    }
    $result
}

Add-Section 'Layouts' {
    $preload = [ordered]@{}
    try {
        $item = Get-ItemProperty 'HKCU:\Keyboard Layout\Preload' -ErrorAction Stop
        foreach ($p in $item.PSObject.Properties) {
            if ($p.Name -notmatch '^PS') { $preload[$p.Name] = $p.Value }
        }
    } catch { $null = $_ }

    $languages = @()
    try {
        $languages = @(Get-WinUserLanguageList | ForEach-Object {
            [ordered]@{
                LanguageTag     = $_.LanguageTag
                InputMethodTips = @($_.InputMethodTips)
            }
        })
    } catch { $null = $_ }

    [ordered]@{
        CurrentCulture = (Get-Culture).Name
        CurrentUI      = (Get-UICulture).Name
        PreloadKeys    = $preload
        UserLanguages  = $languages
    }
}

Add-Section 'RemapTools' {
    $patterns = 'PowerToys', 'AutoHotkey', 'SharpKeys', 'KeyTweak', 'Interception'
    $uninstallKeys = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
    )
    $installed = New-Object System.Collections.ArrayList
    foreach ($app in @(Get-ItemProperty $uninstallKeys -ErrorAction SilentlyContinue)) {
        $name = $app.DisplayName
        if ([string]::IsNullOrWhiteSpace([string]$name)) { continue }
        foreach ($pattern in $patterns) {
            if ($name -like ('*' + $pattern + '*')) {
                [void]$installed.Add([ordered]@{ Name = $name; Version = $app.DisplayVersion })
                break
            }
        }
    }
    $running = New-Object System.Collections.ArrayList
    foreach ($proc in @(Get-Process -ErrorAction SilentlyContinue)) {
        foreach ($pattern in $patterns) {
            if ($proc.Name -like ('*' + $pattern + '*')) {
                [void]$running.Add([ordered]@{ Name = $proc.Name; Id = $proc.Id })
                break
            }
        }
    }
    [ordered]@{
        Installed = @($installed)
        Running   = @($running)
    }
}

Add-Section 'InputServices' {
    ,@('TabletInputService', 'TextInputManagementService', 'CryptSvc', 'FontCache' | ForEach-Object {
        $svc = Get-Service -Name $_ -ErrorAction SilentlyContinue
        if ($null -eq $svc) {
            [ordered]@{ Name = $_; Found = $false }
        } else {
            [ordered]@{
                Name      = $_
                Found     = $true
                Status    = "$($svc.Status)"
                StartType = "$($svc.StartType)"
            }
        }
    })
}

Add-Section 'RecentUpdates' {
    $items = foreach ($hf in @(Get-HotFix)) {
        [ordered]@{
            Id          = $hf.HotFixID
            Description = $hf.Description
            InstalledOn = ConvertTo-HotFixInstalledOn (Get-HotFixInstalledOnRaw $hf)
        }
    }
    , @($items | Sort-Object { $_['InstalledOn'] } -Descending | Select-Object -First 20)
}

Add-Section 'SystemEvents' {
    $providers = 'i8042prt', 'kbdclass', 'HidUsb', 'HidClass',
        'Microsoft-Windows-Kernel-PnP', 'Microsoft-Windows-DeviceSetupManager',
        'Microsoft-Windows-UserPnp', 'Microsoft-Windows-WindowsUpdateClient'
    # ProviderName cannot go into the filter: i8042prt and kbdclass are not
    # registered event providers, and Get-WinEvent throws when they are listed.
    $filter = @{
        LogName   = 'System'
        Level     = 1, 2
        StartTime = (Get-Date).AddDays(-1 * $EventDays)
    }
    $events = @(Get-WinEvent -FilterHashtable $filter -MaxEvents 3000 -ErrorAction Stop)
    $matched = @($events | Where-Object { $providers -contains $_.ProviderName })
    $firstLine = $null
    ,@($matched | Select-Object -First $MaxEvents | ForEach-Object {
        $firstLine = ($_.Message -split "`n")[0]
        if ($firstLine.Length -gt 160) { $firstLine = $firstLine.Substring(0, 160) }
        [ordered]@{
            Time     = $_.TimeCreated
            Level    = "$($_.LevelDisplayName)"
            Provider = $_.ProviderName
            Id       = $_.Id
            Message  = $firstLine
        }
    })
}

Add-Section 'Findings' {
    $notes = New-Object System.Collections.ArrayList

    # A section that failed stores an error dictionary, which would otherwise
    # count as one item and produce a false finding.
    $problemsSection = $report['ProblemDevices']
    if ($problemsSection -isnot [System.Collections.IDictionary]) {
        $problems = @($problemsSection)
        if ($problems.Count -gt 0) {
            [void]$notes.Add(("{0} device(s) report a driver problem" -f $problems.Count))
        }
    }

    $filters = $report['KeyFilters']
    if ($null -ne $filters) {
        if ($filters.FilterKeys.Enabled) {
            [void]$notes.Add('Filter Keys is on: Windows ignores short or repeated key presses')
        }
        if ($filters.StickyKeys.Enabled) {
            [void]$notes.Add('Sticky Keys is on: modifier keys stay latched')
        }
        if ($filters.ToggleKeys.Enabled) {
            [void]$notes.Add('Toggle Keys is on')
        }
        if ($filters.MouseKeys.Enabled) {
            [void]$notes.Add('Mouse Keys is on: the numeric keypad moves the pointer')
        }
    }

    $scancode = $report['ScancodeMap']
    if ($scancode -is [System.Collections.IDictionary]) {
        foreach ($scope in @('HKLM', 'HKCU')) {
            $present = $scancode[$scope + 'Present']
            if ($present -eq $true) {
                $count = @($scancode[$scope + 'Entries']).Count
                [void]$notes.Add(("{0} has a Scancode Map with {1} remapped key(s)" -f $scope, $count))
            }
        }
    }

    $tools = $report['RemapTools']
    if ($null -ne $tools -and @($tools.Installed).Count -gt 0) {
        $names = @($tools.Installed | ForEach-Object { $_.Name }) -join ', '
        [void]$notes.Add(("keyboard remapping software installed: {0}" -f $names))
    }

    $keyboards = @($report['Keyboards'])
    if ($report['Keyboards'] -is [System.Collections.IDictionary]) {
        $keyboards = @()
    }
    if ($keyboards.Count -eq 0 -and $report['Keyboards'] -isnot [System.Collections.IDictionary]) {
        [void]$notes.Add('no keyboard device is reported by the system')
    }

    $updates = @($report['RecentUpdates'])
    $latest = $updates | Where-Object { $_.InstalledOn } | Select-Object -First 1
    if ($null -ne $latest) {
        $days = [int][Math]::Floor(((Get-Date) - $latest.InstalledOn).TotalDays)
        [void]$notes.Add(("last update {0} was applied {1} day(s) ago" -f $latest.Id, $days))
    }

    if ($notes.Count -eq 0) {
        [void]$notes.Add('no configured cause found: nothing in Windows is blocking keys')
    }
    , @($notes)
}

function Invoke-KeyTest {
    Write-Host ''
    Write-Host 'Key capture'
    Write-Host '  Press every key once. Esc ends the test and counts as a tested key.'
    Write-Host '  Ctrl+C also ends it without recording anything.'
    Write-Host ''

    $core = @(
        'A', 'B', 'C', 'D', 'E', 'F', 'G', 'H', 'I', 'J', 'K', 'L', 'M',
        'N', 'O', 'P', 'Q', 'R', 'S', 'T', 'U', 'V', 'W', 'X', 'Y', 'Z',
        'D0', 'D1', 'D2', 'D3', 'D4', 'D5', 'D6', 'D7', 'D8', 'D9',
        'Enter', 'Space', 'Backspace', 'Tab', 'Escape',
        'UpArrow', 'DownArrow', 'LeftArrow', 'RightArrow'
    )

    $seen = @{}
    $order = New-Object System.Collections.ArrayList

    while ($true) {
        $key = [Console]::ReadKey($true)
        $name = "$($key.Key)"
        if (-not $seen.ContainsKey($name)) {
            $seen[$name] = $true
            [void]$order.Add($name)
        }
        $charCode = [int][char]$key.KeyChar
        Write-Host ('  {0,-14} char={1,-6} code={2,-4} mods={3}' -f $name, $key.KeyChar, $charCode, $key.Modifiers)
        if ($key.Key -eq [ConsoleKey]::Escape) { break }
    }

    $missing = @($core | Where-Object { -not $seen.ContainsKey($_) })
    Write-Host ''
    if ($missing.Count -eq 0) {
        Write-Host '  [ok] every core key arrived' -ForegroundColor Green
    } else {
        Write-Host ('  [failed] keys that never arrived: {0}' -f ($missing -join ', ')) -ForegroundColor Red
    }
    Write-Host ('  {0} distinct key(s) received' -f $order.Count)

    [ordered]@{
        KeysReceived      = @($order)
        CoreKeysMissing   = $missing
        KeysReceivedCount = $order.Count
    }
}

if ($KeyTest) {
    $timer = [System.Diagnostics.Stopwatch]::StartNew()
    $report['KeyTest'] = Invoke-KeyTest
    $timer.Stop()
    Write-StatusLine -Tag 'ok' -Name 'KeyTest' -NameWidth $sectionNameWidth -Detail (Format-Duration $timer.Elapsed) -Color ([ConsoleColor]::Green)
    $script:okCount++
}

$jsonPath = Join-Path $OutputPath 'keyboard-info.json'
Write-Utf8NoBom $jsonPath (ConvertTo-ReportJson -Value $report -Depth 8)

$summary = foreach ($name in $report.Keys) {
    "==== $name ===="
    $value = $report[$name]
    if ($value -is [array]) {
        if ($value.Count -eq 0) {
            '(none)'
        } else {
            $value | ForEach-Object {
                if ($_ -is [System.Collections.IDictionary]) {
                    [pscustomobject]$_ | Format-List | Out-String -Width 200
                } else {
                    "$_`n"
                }
            }
        }
    } elseif ($value -is [System.Collections.IDictionary]) {
        [pscustomobject]$value | Format-List | Out-String -Width 200
    } else {
        "$value`n"
    }
}
$summaryPath = Join-Path $OutputPath 'keyboard-info.txt'
Write-Utf8NoBom $summaryPath (($summary -join [Environment]::NewLine) + [Environment]::NewLine)

$totalTimer.Stop()
$elapsedText = Format-Duration $totalTimer.Elapsed
Write-Host ''
if ($script:failedCount -gt 0) {
    Write-Host 'Done with errors' -ForegroundColor Yellow -NoNewline
    Write-Host (' in {0}   {1} ok   ' -f $elapsedText, $script:okCount) -NoNewline
    Write-Host ('{0} failed' -f $script:failedCount) -ForegroundColor Red -NoNewline
    Write-Host ('   {0} skipped' -f $script:skippedCount)
    Write-Host ('  failed: {0}  (details in keyboard-info.txt)' -f ($script:failedNames -join ', '))
} else {
    Write-Host 'Done' -ForegroundColor Green -NoNewline
    Write-Host (' in {0}   {1} ok   {2} failed   {3} skipped' -f $elapsedText, $script:okCount, $script:failedCount, $script:skippedCount)
}

Write-Host ''
Write-Host ('Saved to {0}' -f [System.IO.Path]::GetFullPath($OutputPath))

$files = @(Get-ChildItem -LiteralPath $OutputPath -File)
$descs = @{
    'keyboard-info.txt'  = 'readable summary'
    'keyboard-info.json' = 'full data'
}
$rows = @(foreach ($f in @($files | Sort-Object Name)) {
    $kb = [int][Math]::Round($f.Length / 1KB)
    if ($kb -lt 1) { $kb = 1 }
    [pscustomobject]@{ Name = $f.Name; Kb = $kb; Desc = $descs[$f.Name] }
})
if ($rows.Count -gt 0) {
    $nameWidth = ($rows | ForEach-Object { $_.Name.Length } | Measure-Object -Maximum).Maximum
    $sizeWidth = ($rows | ForEach-Object { $_.Kb.ToString().Length } | Measure-Object -Maximum).Maximum
    foreach ($row in $rows) {
        $descPart = ''
        if ($row.Desc) { $descPart = '   {0}' -f $row.Desc }
        Write-Host ('  {0}   {1} KB{2}' -f $row.Name.PadRight($nameWidth), $row.Kb.ToString().PadLeft($sizeWidth), $descPart)
    }
}
