<#
.SYNOPSIS
    Detects "phantom" Microsoft Store updates: apps that the Store offers again every day
    although they are already up to date for you. Read-only.

.DESCRIPTION
    1. Reads the Microsoft Store event log and compares, day by day, the number of updates found
       by the daily device scan (all accounts of the PC) and by the user scan (your account).
    2. Runs both searches now, with automatic install turned off. The device scan runs as SYSTEM
       through a temporary scheduled task, like the Windows Update orchestrator does.
    3. For every app found only by the device scan, lists the other accounts that still have it
       registered and the language / scale packs you have and they lack.
    4. Lists every other account that still has Store apps registered (possible future loops).

    Needs an elevated Windows PowerShell (powershell.exe, not pwsh), opened by the signed-in user.
    Exit code: 0 = no phantom update, 1 = phantom updates found, 2 = error.

.PARAMETER Days
    Days of Store log to summarise (default 14).

.PARAMETER SkipScan
    Only read the log and the registrations; do not run the update searches.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\check.ps1
#>
#Requires -PSEdition Desktop
[CmdletBinding()]
param([int]$Days = 14, [switch]$SkipScan)

Import-Module (Join-Path $PSScriptRoot 'StorePhantom.psm1') -Force -DisableNameChecking
if (-not (Test-IsAdmin)) { Write-Bad 'Run this script from an elevated (administrator) Windows PowerShell.'; exit 2 }
$null = Test-SameAsConsoleUser
$found = $false

# ------------------------------------------------------------------ 1. Store log
Write-Host "`n== Store log: updates found per day (last $Days days) ==" -ForegroundColor Cyan
$history = @(Get-StoreScanHistory -Days $Days | Where-Object Kind -ne 'Other')
if (-not $history) {
    Write-Info 'No scan found in Microsoft-Windows-Store/Operational for this period.'
} else {
    $rows = $history | Group-Object { $_.Time.ToString('yyyy-MM-dd') } | Sort-Object Name | ForEach-Object {
        $d = @($_.Group | Where-Object Kind -eq 'Device'); $u = @($_.Group | Where-Object Kind -eq 'User')
        [pscustomobject]@{
            Date        = $_.Name
            DeviceScan  = if ($d) { ($d | Measure-Object Count -Maximum).Maximum } else { '-' }
            UserScan    = if ($u) { ($u | Measure-Object Count -Maximum).Maximum } else { '-' }
        }
    }
    $rows | Format-Table -AutoSize | Out-String | Write-Host
    $gap = @($rows | Where-Object { $_.DeviceScan -ne '-' -and $_.UserScan -ne '-' -and [int]$_.DeviceScan -gt [int]$_.UserScan })
    if ($gap) {
        Write-Warn "$($gap.Count) day(s) where the device scan found more updates than your user scan."
        Write-Info 'This is only a hint: these counts also include framework updates. The search below decides.'
    } else { Write-Ok 'No day where the device scan found more than the user scan.' }
}

# ------------------------------------------------------------------ 2. Live searches
if (-not $SkipScan) {
    Write-Host "`n== Store update search now ==" -ForegroundColor Cyan
    try { $scan = Get-PhantomUpdate } catch { Write-Bad $_.Exception.Message; exit 2 }
    Write-Info "Your account: $(@($scan.User).Count) update(s)   Device (all accounts): $(@($scan.Device).Count) update(s)"
    if (-not $scan.Phantom.Count) {
        Write-Ok 'No phantom update: the device scan finds nothing that your own scan does not.'
    } else {
        $found = $true
        Write-Bad "$($scan.Phantom.Count) phantom update(s): offered by the device scan, up to date for you"
        foreach ($p in $scan.Phantom) {
            Write-Host ("`n   {0}   (Store ID {1})" -f $p.PackageFamilyName, $p.ProductId) -ForegroundColor White
            $stale = @(Get-StaleRegistration -FamilyName $p.PackageFamilyName)
            if (-not $stale) { Write-Host '      no other account holds it: cause not identified by this script' -ForegroundColor DarkGray }
            foreach ($s in $stale) {
                $miss = if ($s.MissingPacks.Count) { 'missing ' + ($s.MissingPacks -join ', ') } else { 'no pack missing' }
                Write-Host ("      {0}: {1} {2} (yours {3}), {4}" -f $s.Account, $s.State, $s.Version, $s.YourVersion, $miss)
            }
        }
    }
}

# ------------------------------------------------------------------ 3. Other accounts
Write-Host "`n== Other accounts with Store apps registered ==" -ForegroundColor Cyan
$me = Get-CurrentUserSid
$rows = @(Get-AppxPackage -AllUsers -PackageTypeFilter Main, Bundle, Resource -ErrorAction SilentlyContinue |
    Where-Object { -not $_.IsFramework -and $_.SignatureKind -eq 'Store' } | ConvertTo-RegistrationRow)
$other = @($rows | Where-Object { $_.Sid -ne $me -and $_.Sid -ne 'S-1-5-18' -and $_.Type -ne 'Resource' -and $_.State -like 'Installed*' })
$byFamily = $rows | Group-Object Family -AsHashTable -AsString
if (-not $other) { Write-Ok 'No other account has Store apps registered.' }
foreach ($g in ($other | Group-Object Sid)) {
    $families = @($g.Group | ForEach-Object Family | Sort-Object -Unique)
    $withGap = @($families | Where-Object {
        @(Get-StaleRegistration -FamilyName $_ -Rows $byFamily[$_] | Where-Object { $_.Sid -eq $g.Name -and $_.MissingPacks.Count }).Count })
    Write-Info ("{0}: {1} Store app(s) registered, {2} lacking a pack that you have" -f (Get-AccountLabel $g.Name $g.Group[0].UserName), $families.Count, $withGap.Count)
    foreach ($f in $withGap) { Write-Host "       $f" }
}

if ($found) { Write-Host "`nPhantom updates found. See README.md, section 2, or run fix.ps1 -DryRun." -ForegroundColor Red; exit 1 }
Write-Host "`nNo phantom update." -ForegroundColor Green
exit 0
