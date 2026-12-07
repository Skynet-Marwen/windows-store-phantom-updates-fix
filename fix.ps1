<#
.SYNOPSIS
    Ends "phantom" Microsoft Store updates: removes the stale registrations that another account
    still holds, then reinstalls the app for you.

.DESCRIPTION
    For each app that only the device scan offers (see check.ps1), or each package given with -Name:
    1. Shows which accounts hold it and which packs they lack
    2. Closes the app and copies your data of the app (%LOCALAPPDATA%\Packages\<family>) to a backup folder
    3. Removes the app for every account (Remove-AppxPackage -AllUsers). Removing it for the other
       account alone is not enough when that account never signs in: it stays "pending removal".
    4. Opens the Microsoft Store page of the app: you click Get / Install
    5. Waits for the package and registers it for your account if the Store only staged it
       (Add-AppxPackage -RegisterByFamilyName)
    6. Runs the device scan again

    Needs an elevated Windows PowerShell (powershell.exe, not pwsh), opened by the signed-in user.

.PARAMETER Name
    Package name(s) to fix, e.g. Microsoft.MicrosoftStickyNotes. Default: every app that the
    device scan offers and your own scan does not.

.PARAMETER DryRun
    Show what would be done. Changes nothing.

.PARAMETER BackupPath
    Where to copy your app data before removal. Default: a "backup" folder next to this script.

.PARAMETER WaitMinutes
    How long to wait for the Store reinstall of each app (default 15).

.PARAMETER Force
    Do not ask for confirmation.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\fix.ps1 -DryRun

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\fix.ps1
#>
#Requires -PSEdition Desktop
[CmdletBinding()]
param(
    [string[]]$Name,
    [switch]$DryRun,
    [string]$BackupPath,
    [int]$WaitMinutes = 15,
    [switch]$Force
)

Import-Module (Join-Path $PSScriptRoot 'StorePhantom.psm1') -Force -DisableNameChecking
if (-not (Test-IsAdmin)) { Write-Bad 'Run this script from an elevated (administrator) Windows PowerShell.'; exit 2 }
if (-not (Test-SameAsConsoleUser) -and -not $DryRun) { exit 2 }
if (-not $BackupPath) { $BackupPath = Join-Path $PSScriptRoot 'backup' }

function Get-FamilyPackages([string]$Family, [string]$Type) {
    $n = $Family -replace '_[^_]+$', ''
    @(Get-AppxPackage -AllUsers -Name $n -PackageTypeFilter $Type -ErrorAction SilentlyContinue | Where-Object PackageFamilyName -eq $Family)
}

# ------------------------------------------------------------------ 1. What to fix
try { $scan = Get-PhantomUpdate } catch { Write-Bad $_.Exception.Message; exit 2 }
if ($Name) {
    $targets = foreach ($n in $Name) {
        $pk = Get-AppxPackage -AllUsers -Name $n -PackageTypeFilter Main, Bundle -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $pk) { Write-Warn "$n is not registered on this PC: skipped"; continue }
        $hit = $scan.Device | Where-Object PackageFamilyName -eq $pk.PackageFamilyName | Select-Object -First 1
        [pscustomobject]@{ PackageFamilyName = $pk.PackageFamilyName; ProductId = if ($hit) { $hit.ProductId } else { $null } }
    }
    $targets = @($targets)
} else {
    $targets = @($scan.Phantom)
}
if (-not $targets.Count) { Write-Ok 'No phantom update found: nothing to fix.'; exit 0 }

# ------------------------------------------------------------------ 2. Plan
Write-Host "`n== Plan ==" -ForegroundColor Cyan
foreach ($t in $targets) {
    $fam = $t.PackageFamilyName
    Write-Host ("`n   {0}   (Store ID {1})" -f $fam, $(if ($t.ProductId) { $t.ProductId } else { 'unknown' })) -ForegroundColor White
    $stale = @(Get-StaleRegistration -FamilyName $fam)
    foreach ($s in $stale) {
        $miss = if ($s.MissingPacks.Count) { 'missing ' + ($s.MissingPacks -join ', ') } else { 'no pack missing' }
        Write-Host ("      held by {0}: {1} {2}, {3}" -f $s.Account, $s.State, $s.Version, $miss)
        if ($s.Account -match ', enabled\)$') {
            Write-Warn "      $($s.Account) is an active account: the app and its data will be removed for it too."
        }
    }
    $remove = @(Get-FamilyPackages $fam 'Bundle') + @(Get-FamilyPackages $fam 'Main')
    foreach ($p in $remove) { Write-Host "      remove for all accounts: $($p.PackageFullName)" }
    $data = Join-Path $env:LOCALAPPDATA "Packages\$fam"
    if (Test-Path $data) { Write-Host "      back up your data: $data" }
    Write-Host '      then reinstall from the Store and register it for your account'
}

if ($DryRun) { Write-Host "`nDry run: nothing was changed." -ForegroundColor Yellow; exit 0 }
if (-not $Force) {
    $answer = Read-Host "`nType YES to remove these apps for every account and reinstall them for you"
    if ($answer -notin 'YES', 'OUI') { Write-Info 'Cancelled.'; exit 1 }
}

# ------------------------------------------------------------------ 3. Fix each app
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$failed = $false
foreach ($t in $targets) {
    $fam = $t.PackageFamilyName
    $pkgName = $fam -replace '_[^_]+$', ''
    Write-Host "`n== $fam ==" -ForegroundColor Cyan

    # Close the app
    Get-Process -ErrorAction SilentlyContinue | Where-Object {
        try { $_.Path -like "*\WindowsApps\$($pkgName)_*" } catch { $false } } | Stop-Process -Force -ErrorAction SilentlyContinue

    # Back up your data of the app (removal deletes it)
    $data = Join-Path $env:LOCALAPPDATA "Packages\$fam"
    if (Test-Path $data) {
        $dest = Join-Path $BackupPath "$stamp\$fam"
        $null = & robocopy.exe $data $dest /E /R:1 /W:1 /XD AC TempState /NFL /NDL /NJH /NJS /NP
        if ($LASTEXITCODE -ge 8) { Write-Bad "Backup of $data failed (robocopy $LASTEXITCODE): app skipped"; $failed = $true; continue }
        Write-Ok "Data backed up to $dest"
    }

    # Remove for every account
    try {
        foreach ($p in (Get-FamilyPackages $fam 'Bundle')) { Remove-AppxPackage -Package $p.PackageFullName -AllUsers -ErrorAction Stop }
        foreach ($p in (Get-FamilyPackages $fam 'Main'))   { Remove-AppxPackage -Package $p.PackageFullName -AllUsers -ErrorAction Stop }
    } catch { Write-Bad "Removal failed: $($_.Exception.Message)"; $failed = $true; continue }
    $left = @(Get-FamilyRegistration -FamilyName $fam | Where-Object { $_.Type -ne 'Resource' -and $_.State -like 'Installed*' })
    if ($left) { Write-Warn "Still registered after removal: $(@($left | ForEach-Object { $_.Sid + ' ' + $_.State }) -join '; ')" }
    else { Write-Ok 'Removed for every account' }

    # Reinstall from the Store (restart the Store so it drops its stale "Update" entry)
    Get-Process WinStore.App -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    $uri = if ($t.ProductId) { "ms-windows-store://pdp/?ProductId=$($t.ProductId)" } else { 'ms-windows-store://downloadsandupdates' }
    Start-Process $uri
    Write-Host "   >> In the Microsoft Store, click Get / Install (or Update) for $pkgName." -ForegroundColor Yellow
    if (-not $t.ProductId) { Write-Host '      Not listed? Search for the app in the Store.' -ForegroundColor Yellow }
    Write-Info "Waiting for the package (up to $WaitMinutes min)..."

    $deadline = (Get-Date).AddMinutes($WaitMinutes)
    $stagedSince = $null; $lastError = $null; $ok = $false
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 5
        $mine = Get-AppxPackage -Name $pkgName -ErrorAction SilentlyContinue | Where-Object PackageFamilyName -eq $fam | Select-Object -First 1
        if ($mine) { $ok = $true; break }
        if (Get-FamilyPackages $fam 'Main') {
            # Staged on the PC but not registered for you: give the Store 20 s, then register it ourselves
            if (-not $stagedSince) { $stagedSince = Get-Date; continue }
            if (((Get-Date) - $stagedSince).TotalSeconds -lt 20) { continue }
            try { Add-AppxPackage -RegisterByFamilyName -MainPackage $fam -ErrorAction Stop } catch { $lastError = $_.Exception.Message }
        }
    }
    if ($ok) {
        $res = @(Get-AppxPackage -Name $pkgName -PackageTypeFilter Resource -ErrorAction SilentlyContinue | Where-Object PackageFamilyName -eq $fam | ForEach-Object ResourceId)
        Write-Ok ("Installed for you: {0} {1}{2}" -f $pkgName, $mine.Version, $(if ($res) { ' + ' + ($res -join ', ') } else { '' }))
    } else {
        Write-Bad "Not installed for you after $WaitMinutes min."
        if ($lastError) { Write-Bad "Last registration error: $lastError" }
        Write-Host "      When the Store has downloaded it, run:  Add-AppxPackage -RegisterByFamilyName -MainPackage $fam"
        $failed = $true
    }
}

# ------------------------------------------------------------------ 4. Check again
Write-Host "`n== Device scan after the fix ==" -ForegroundColor Cyan
try {
    $after = Get-PhantomUpdate -Quiet
    if ($after.Phantom.Count) {
        Write-Bad "Still offered: $(@($after.Phantom | ForEach-Object PackageFamilyName) -join ', ')"; $failed = $true
    } else { Write-Ok 'No phantom update left.' }
} catch { Write-Bad $_.Exception.Message; $failed = $true }
Write-Info 'Close and reopen the Microsoft Store if it still shows an old "Update" entry.'
if (Test-Path (Join-Path $BackupPath $stamp)) { Write-Info "Your previous app data is in $(Join-Path $BackupPath $stamp)" }
if ($failed) { exit 1 }
exit 0
