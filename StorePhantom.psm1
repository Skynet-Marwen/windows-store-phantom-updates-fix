# Shared helpers for check.ps1 and fix.ps1.
# Windows PowerShell 5.1 only (the Store install API is reached through the WinRT projection).

function Write-Ok   ($m) { Write-Host "[OK] $m" -ForegroundColor Green }
function Write-Bad  ($m) { Write-Host "[X]  $m" -ForegroundColor Red }
function Write-Warn ($m) { Write-Host "[!]  $m" -ForegroundColor Yellow }
function Write-Info ($m) { Write-Host "[*]  $m" }

function Test-IsAdmin {
    ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-CurrentUserSid { [Security.Principal.WindowsIdentity]::GetCurrent().User.Value }

# Warns when the elevated PowerShell does not run as the signed-in user
# (UAC with another admin account): the "user" results would then be for the wrong account.
function Test-SameAsConsoleUser {
    $console = (Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue).UserName
    $me = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    if ($console -and ($console -ne $me)) {
        Write-Warn "This PowerShell runs as '$me' but the signed-in user is '$console'."
        Write-Warn "Run it from an administrator PowerShell opened by '$console' itself."
        return $false
    }
    return $true
}

# ----------------------------------------------------------------------------------------------
# Store event log: compare the daily device scans with the user scans
# ----------------------------------------------------------------------------------------------
function Get-StoreScanHistory {
    param([int]$Days = 14)
    $since = (Get-Date).AddDays(-$Days)
    $events = Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-Store/Operational'; StartTime = $since } -ErrorAction SilentlyContinue
    foreach ($e in $events) {
        $text = if ($e.Properties.Count -gt 0) { [string]$e.Properties[0].Value } else { [string]$e.Message }
        if ($text -notlike '*EndScanForUpdates*') { continue }
        if ($text -match 'ClientAppId = (\S+)\s+NumberOfApplicableUpdates = (\d+)') {
            $client = $Matches[1]; $count = [int]$Matches[2]   # read before the next -match overwrites $Matches
            $kind = if ($client -match 'DeviceScan') { 'Device' } elseif ($client -match 'UserScan|ForUser') { 'User' } else { 'Other' }
            [pscustomobject]@{ Time = $e.TimeCreated; Kind = $kind; Count = $count; Client = $client }
        }
    }
}

# ----------------------------------------------------------------------------------------------
# Store update search (same API as the Windows Update orchestrator, auto-install OFF)
# ----------------------------------------------------------------------------------------------
$script:SearchScript = @'
param([Parameter(Mandatory)][string]$Out)
$ErrorActionPreference = 'Stop'
try {
    Add-Type -AssemblyName System.Runtime.WindowsRuntime
    $asTask = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
        $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and
        $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1' })[0]
    $null = [Windows.ApplicationModel.Store.Preview.InstallControl.AppInstallManager, Windows.ApplicationModel.Store.Preview, ContentType = WindowsRuntime]
    $null = [Windows.ApplicationModel.Store.Preview.InstallControl.AppUpdateOptions, Windows.ApplicationModel.Store.Preview, ContentType = WindowsRuntime]
    $manager = New-Object Windows.ApplicationModel.Store.Preview.InstallControl.AppInstallManager
    $options = New-Object Windows.ApplicationModel.Store.Preview.InstallControl.AppUpdateOptions
    $options.AutomaticallyDownloadAndInstallUpdateIfFound = $false
    $options.AllowForcedAppRestart = $false
    $listType = [System.Collections.Generic.IReadOnlyList[Windows.ApplicationModel.Store.Preview.InstallControl.AppInstallItem]]
    $task = $asTask.MakeGenericMethod($listType).Invoke($null, @($manager.SearchForAllUpdatesAsync('', 'store-phantom-check', $options)))
    if (-not $task.Wait(600000)) { throw 'The Store search did not finish within 10 minutes.' }
    $items = @($task.Result | ForEach-Object { [pscustomobject]@{ PackageFamilyName = $_.PackageFamilyName; ProductId = $_.ProductId } })
    [pscustomobject]@{ Ok = $true; Error = $null; Items = $items } | ConvertTo-Json -Depth 4 | Set-Content -Path $Out -Encoding UTF8
} catch {
    [pscustomobject]@{ Ok = $false; Error = $_.Exception.Message; Items = @() } | ConvertTo-Json -Depth 4 | Set-Content -Path $Out -Encoding UTF8
}
'@

function Read-SearchResult([string]$Path) {
    if (-not (Test-Path $Path)) { throw 'The Store search produced no result file.' }
    $r = Get-Content $Path -Raw -Encoding UTF8 | ConvertFrom-Json
    if (-not $r.Ok) { throw "Store search failed: $($r.Error)" }
    @($r.Items | Where-Object { $_ -and $_.PackageFamilyName })
}

# Search as the current user (what "Check for updates" in the Store does for you).
function Invoke-UserStoreSearch {
    $dir = Join-Path $env:TEMP ('store-phantom-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Path $dir | Out-Null
    try {
        $file = Join-Path $dir 'search.ps1'; $out = Join-Path $dir 'result.json'
        Set-Content -Path $file -Value $script:SearchScript -Encoding UTF8
        & "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $file -Out $out | Out-Null
        Read-SearchResult $out
    } finally { Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue }
}

# Search as SYSTEM = the daily "device scan" of the Windows Update orchestrator, which covers
# every account registered on the PC. Runs through a temporary scheduled task.
function Invoke-DeviceStoreSearch {
    param([int]$TimeoutSec = 660)
    $id = [guid]::NewGuid().ToString('N').Substring(0, 8)
    $dir = Join-Path $env:ProgramData "store-phantom-$id"
    $taskName = "store-phantom-check-$id"
    New-Item -ItemType Directory -Path $dir | Out-Null
    try {
        # The script in this folder runs as SYSTEM: only SYSTEM and Administrators may touch it.
        $null = & icacls.exe $dir /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F'
        if ($LASTEXITCODE -ne 0) { throw "icacls failed on $dir" }
        $file = Join-Path $dir 'search.ps1'; $out = Join-Path $dir 'result.json'
        Set-Content -Path $file -Value $script:SearchScript -Encoding UTF8
        $ps = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
        $action = New-ScheduledTaskAction -Execute $ps -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$file`" -Out `"$out`""
        $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 15)
        Register-ScheduledTask -TaskName $taskName -TaskPath '\' -Action $action -Principal $principal -Settings $settings -Force -ErrorAction Stop | Out-Null
        Start-ScheduledTask -TaskName $taskName -TaskPath '\' -ErrorAction Stop
        $sw = [Diagnostics.Stopwatch]::StartNew()
        Start-Sleep -Seconds 3
        while ($sw.Elapsed.TotalSeconds -lt $TimeoutSec) {
            $state = (Get-ScheduledTask -TaskName $taskName -TaskPath '\' -ErrorAction SilentlyContinue).State
            if ($state -ne 'Running' -and $state -ne 'Queued') { break }
            Start-Sleep -Seconds 2
        }
        Read-SearchResult $out
    } finally {
        Unregister-ScheduledTask -TaskName $taskName -TaskPath '\' -Confirm:$false -ErrorAction SilentlyContinue
        Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# Apps that the device scan offers but that are up to date for the current user.
function Get-PhantomUpdate {
    param([switch]$Quiet)
    if (-not $Quiet) { Write-Info 'Searching Store updates for your account...' }
    $user = Invoke-UserStoreSearch
    if (-not $Quiet) { Write-Info 'Searching Store updates for the whole device (as SYSTEM, can take a minute)...' }
    $device = Invoke-DeviceStoreSearch
    $userPfn = @($user | ForEach-Object { $_.PackageFamilyName })
    [pscustomobject]@{
        User    = $user
        Device  = $device
        Phantom = @($device | Where-Object { $userPfn -notcontains $_.PackageFamilyName })
    }
}

# ----------------------------------------------------------------------------------------------
# Per-account AppX registrations of one package family
# ----------------------------------------------------------------------------------------------
$script:AccountLabels = @{}
function Get-AccountLabel([string]$Sid, [string]$Name) {
    if ($script:AccountLabels.ContainsKey($Sid)) { return $script:AccountLabels[$Sid] }
    $script:AccountLabels[$Sid] = Get-AccountLabelUncached $Sid $Name
    $script:AccountLabels[$Sid]
}

function Get-AccountLabelUncached([string]$Sid, [string]$Name) {
    $label = if ($Name) { $Name } else {
        try { (New-Object Security.Principal.SecurityIdentifier $Sid).Translate([Security.Principal.NTAccount]).Value } catch { $null }
    }
    $local = Get-LocalUser -SID $Sid -ErrorAction SilentlyContinue
    $status = if ($local) { if ($local.Enabled) { 'enabled' } else { 'disabled' } }
              elseif (-not $label) { 'deleted account' } else { 'not a local account' }
    if (-not $label) { $label = '(unknown)' }
    $short = if ($Sid -match '^(S-1-5-21-)\d+-\d+-\d+-(\d+)$') { "$($Matches[1])...-$($Matches[2])" } else { $Sid }
    "$label ($short, $status)"
}

# One row per (package, account) pair.
function ConvertTo-RegistrationRow {
    param([Parameter(ValueFromPipeline)]$Package)
    process {
        foreach ($p in @($Package)) {
            if (-not $p) { continue }
            $type = if ($p.IsBundle) { 'Bundle' } elseif ($p.IsResourcePackage) { 'Resource' } else { 'Main' }
            foreach ($u in $p.PackageUserInformation) {
                [pscustomobject]@{
                    Family     = $p.PackageFamilyName
                    Sid        = [string]$u.UserSecurityId.Sid
                    UserName   = [string]$u.UserSecurityId.Username
                    State      = [string]$u.InstallState
                    Type       = $type
                    ResourceId = [string]$p.ResourceId
                    Version    = [string]$p.Version
                    FullName   = $p.PackageFullName
                }
            }
        }
    }
}

function Get-FamilyRegistration {
    param([Parameter(Mandatory)][string]$FamilyName)
    $name = $FamilyName -replace '_[^_]+$', ''
    Get-AppxPackage -AllUsers -Name $name -PackageTypeFilter Main, Bundle, Resource -ErrorAction SilentlyContinue |
        Where-Object { $_.PackageFamilyName -eq $FamilyName } | ConvertTo-RegistrationRow
}

# Other accounts that still hold an "Installed" registration of the family, and the
# resource packs (language, scale) that you have and they lack.
# -Rows: registrations already read (from ConvertTo-RegistrationRow), to avoid one query per app.
function Get-StaleRegistration {
    param([Parameter(Mandatory)][string]$FamilyName, [object[]]$Rows)
    $me = Get-CurrentUserSid
    $rows = if ($PSBoundParameters.ContainsKey('Rows')) { @($Rows | Where-Object Family -eq $FamilyName) }
            else { @(Get-FamilyRegistration -FamilyName $FamilyName) }
    $installed = { param($r) $r.State -like 'Installed*' }
    $mine = @($rows | Where-Object { $_.Sid -eq $me -and $_.Type -eq 'Resource' -and (& $installed $_) } |
        ForEach-Object { $_.ResourceId } | Sort-Object -Unique)
    $myMain = $rows | Where-Object { $_.Sid -eq $me -and $_.Type -eq 'Main' -and (& $installed $_) } | Select-Object -First 1
    $others = $rows | Where-Object { $_.Sid -ne $me -and $_.Sid -ne 'S-1-5-18' -and $_.Type -ne 'Resource' -and (& $installed $_) } |
        Group-Object Sid
    foreach ($g in $others) {
        $theirs = @($rows | Where-Object { $_.Sid -eq $g.Name -and $_.Type -eq 'Resource' -and (& $installed $_) } |
            ForEach-Object { $_.ResourceId } | Sort-Object -Unique)
        $main = $g.Group | Where-Object Type -eq 'Main' | Select-Object -First 1
        [pscustomobject]@{
            Sid          = $g.Name
            Account      = Get-AccountLabel $g.Name ($g.Group[0].UserName)
            State        = ($g.Group | Select-Object -First 1).State
            Version      = if ($main) { $main.Version } else { '?' }
            YourVersion  = if ($myMain) { $myMain.Version } else { '(not installed for you)' }
            MissingPacks = @($mine | Where-Object { $theirs -notcontains $_ })
        }
    }
}

Export-ModuleMember -Function Write-Ok, Write-Bad, Write-Warn, Write-Info, Test-IsAdmin, Get-CurrentUserSid,
    Test-SameAsConsoleUser, Get-StoreScanHistory, Invoke-UserStoreSearch, Invoke-DeviceStoreSearch,
    Get-PhantomUpdate, ConvertTo-RegistrationRow, Get-FamilyRegistration, Get-StaleRegistration, Get-AccountLabel
