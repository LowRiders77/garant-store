# Garant Store - elevated helper for temporary Microsoft Store service changes.
# Windows PowerShell 5.1 compatible. ASCII-only source.
#
# Core runs with the user's normal rights and cannot change services. After the
# user explicitly consents, Core starts this script elevated. The helper:
#   1. restores any baseline left behind by an earlier helper that never finished;
#   2. records the current startup types in an administrators-only file;
#   3. enables (Disabled -> Manual) and starts only the Store services;
#   4. reports the outcome to Core through ReadyFile;
#   5. waits until the Core process exits - normally, by error or by the Stop
#      button - and then restores the original startup types.
# Dot-sourcing this file without -CorePid only defines the functions (for tests).

[CmdletBinding()]
param(
    [int]$CorePid = 0,
    [ValidatePattern('^[0-9a-f]{32}$')][string]$ReplyKey,
    [string]$ServiceList,
    [int]$MaxWaitSeconds = 14400
)

$script:GSHelperServices = @('wuauserv','BITS','InstallService','ClipSVC','AppXSvc','DoSvc')

function Set-GSHelperStartup([string]$Name,[ValidateSet('Manual','Disabled')][string]$StartupType){
    $mode=if($StartupType -eq 'Manual'){'demand'}else{'disabled'}
    $null=& (Join-Path $env:SystemRoot 'System32\sc.exe') config $Name start= $mode
    if($LASTEXITCODE -ne 0){throw ('SCM SERVICE_CHANGE_CONFIG '+$Name+' Win32='+$LASTEXITCODE)}
}
function Get-GSHelperServiceRows {
    $rows = @()
    foreach ($name in $script:GSHelperServices) {
        try {
            $service = Get-CimInstance Win32_Service -Filter ("Name='" + $name + "'") -ErrorAction Stop
            if ($null -eq $service) { $rows += [pscustomobject]@{ Name=$name; State='Unavailable'; StartMode='' }; continue }
            $rows += [pscustomobject]@{ Name=$name; State=[string]$service.State; StartMode=[string]$service.StartMode }
        } catch {
            $rows += [pscustomobject]@{ Name=$name; State='Unavailable'; StartMode='' }
        }
    }
    return @($rows)
}

function ConvertTo-GSHelperStartupType([string]$StartMode) {
    switch ($StartMode) {
        'Auto' { return 'Automatic' }
        'Manual' { return 'Manual' }
        'Disabled' { return 'Disabled' }
        default { return $null }
    }
}

function Write-GSHelperJson([string]$Path, $Value) {
    if ([string]::IsNullOrWhiteSpace($Path)) { return }
    $temp = $Path + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    [IO.File]::WriteAllText($temp, (ConvertTo-Json -InputObject $Value -Depth 6 -Compress), (New-Object Text.UTF8Encoding($false)))
    if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Force }
    Move-Item -LiteralPath $temp -Destination $Path -Force
}

function Restore-GSHelperBaseline {
    # Restores only services whose startup type this helper changed, back to the
    # recorded value. Running state is left alone so unrelated system work is not
    # interrupted. Returns the list of restored services.
    param([Parameter(Mandatory=$true)][string]$BaselineFile)
    $restored = @()
    if (-not (Test-Path -LiteralPath $BaselineFile -PathType Leaf)) { return @() }
    $baseline = Get-Content -LiteralPath $BaselineFile -Raw -Encoding UTF8 | ConvertFrom-Json
    $current = @{}
    foreach ($row in @(Get-GSHelperServiceRows)) { $current[[string]$row.Name] = $row }
    foreach ($entry in @($baseline.Changed)) {
        $name = [string]$entry.Name
        $startupType = ConvertTo-GSHelperStartupType ([string]$entry.StartMode)
        if ($startupType -ne 'Disabled' -or -not $current.ContainsKey($name)) { continue }
        if ($current[$name].StartMode -eq 'Unavailable' -or -not $current[$name].StartMode) { throw ('Restore snapshot unavailable for '+$name) }
        if ($current[$name].StartMode -ne 'Manual') { continue }
        Set-GSHelperStartup $name $startupType
        $verified=@(Get-GSHelperServiceRows|Where-Object{$_.Name -eq $name -and $_.StartMode -eq $startupType})
        if(-not $verified.Count){throw ('Restore was not confirmed for '+$name)}
        $restored += ($name + ':' + [string]$current[$name].StartMode + '->' + [string]$entry.StartMode)
    }
    Remove-Item -LiteralPath $BaselineFile -Force -ErrorAction SilentlyContinue
    return @($restored)
}

function Enable-GSHelperServices {
    # Records the baseline before the first change, so a crash after any
    # mutation can still be undone by the next helper run.
    param([Parameter(Mandatory=$true)][string]$BaselineFile,[string[]]$Names=$script:GSHelperServices)
    $before = @(Get-GSHelperServiceRows)
    $disabled = @($before | Where-Object { $_.StartMode -eq 'Disabled' -and $_.Name -in $Names })
    $record = [ordered]@{
        Schema = 1
        Created = (Get-Date).ToString('o')
        Changed = @($disabled | ForEach-Object { [pscustomobject]@{ Name=[string]$_.Name; StartMode=[string]$_.StartMode; State=[string]$_.State } })
    }
    if ($disabled.Count -gt 0) { Write-GSHelperJson -Path $BaselineFile -Value $record }

    $changed = @()
    $errors = @()
    foreach ($row in $disabled) {
        try {
            Set-GSHelperStartup ([string]$row.Name) Manual
            $changed += ([string]$row.Name + ':Disabled->Manual')
        } catch {
            $errors += ([string]$row.Name + ': cannot change startup type: ' + $_.Exception.Message)
        }
    }
    # Let SCM start trigger services for the actual deployment.
    return [pscustomobject]@{ Changed=@($changed); Errors=@($errors); BaselineRecorded=($disabled.Count -gt 0) }
}

function Wait-GSHelperCoreExit {
    param([int]$ProcessId, [int]$MaxWaitSeconds = 14400)
    $process = $null
    try { $process = [Diagnostics.Process]::GetProcessById($ProcessId) } catch { return $true }
    try { return $process.WaitForExit([Math]::Max(1,$MaxWaitSeconds) * 1000) } finally { $process.Dispose() }
}

if ($CorePid -gt 0) {
    $ErrorActionPreference='Stop'
    if(-not $ReplyKey){throw 'Missing service transaction ID.'}
    . (Join-Path $PSScriptRoot 'DriverEngine\SecureRoot.ps1')
    $secureRoot=Initialize-GSSecureDataRoot -Path (Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'GarantStoreEngine')
    $readyFile=Join-Path $secureRoot ('store-reply-'+$ReplyKey+'.json')
    $baselineFile=Join-Path $secureRoot 'store-service-baseline.json'
    $auditFile=Join-Path $secureRoot 'store-service-last-restore.json'
    $lock=$null
    $outcome=[ordered]@{Ok=$false;Elevated=$false;Integrity='unknown';Changed=@();Errors=@();PreviouslyRestored=@();Error=''}
    try{
        $identity=[Security.Principal.WindowsIdentity]::GetCurrent()
        $outcome.Elevated=([Security.Principal.WindowsPrincipal]$identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
        . (Join-Path $PSScriptRoot 'GarantStore.Token.ps1')
        $outcome.Integrity=Get-GSProcessIntegrity
        if(-not $outcome.Elevated){throw 'Administrator token required'}
        $names=@($ServiceList -split ',')
        if(@($names|Where-Object{$_ -notin $script:GSHelperServices}).Count){throw 'Invalid Store service selection'}
        $lock=[IO.File]::Open((Join-Path $secureRoot 'store-service.lock'),'OpenOrCreate','ReadWrite','None')
        $outcome.PreviouslyRestored=@(Restore-GSHelperBaseline $baselineFile)
        . (Join-Path $PSScriptRoot 'GarantStore.Deployment.ps1')
        $policy=Get-GSStorePolicySnapshot
        if(1 -in @($policy.RemoveWindowsStore,$policy.DisableWindowsUpdateAccess,$policy.DoNotConnectToWindowsUpdateInternetLocations,$policy.SetDisableUXWUAccess)){throw 'Administrative policy restricts service changes'}
        if(Wait-GSHelperCoreExit $CorePid 1){throw 'Requesting process already exited'}
        $outcome.Before=@(Get-GSHelperServiceRows)
        $enable=Enable-GSHelperServices $baselineFile $names
        $outcome.Changed=$enable.Changed
        $outcome.Errors=$enable.Errors
        $outcome.Ok=$true
    }catch{$outcome.Error=$_.Exception.Message}
    try{
        Write-GSHelperJson $readyFile $outcome
        if($outcome.Ok){[void](Wait-GSHelperCoreExit $CorePid $MaxWaitSeconds)}
    }finally{
        if($lock){
            try{
                $restored=@(Restore-GSHelperBaseline $baselineFile)
                Write-GSHelperJson $auditFile @{Transaction=$ReplyKey;Restored=$restored;After=@(Get-GSHelperServiceRows);TimeUtc=[datetime]::UtcNow.ToString('o')}
            }catch{Write-GSHelperJson $auditFile @{Transaction=$ReplyKey;RestoreError=$_.Exception.Message}}
            finally{$lock.Dispose()}
        }
        if($outcome.Ok){Remove-Item -LiteralPath $readyFile -ErrorAction SilentlyContinue}
    }
    exit $(if($outcome.Ok){0}else{1})
}
