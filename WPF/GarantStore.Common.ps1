# Garant Store v0.8 DEV - Common
# Windows PowerShell 5.1 compatible. ASCII-only source.

Set-StrictMode -Version Latest

$script:GSContext = $null


function Get-GSCacheRoot {
    $root = Join-Path $env:LOCALAPPDATA 'GarantStore\Cache'
    New-Item -ItemType Directory -Force -Path $root | Out-Null
    return $root
}

function Get-GSCacheKey {
    param([Parameter(Mandatory=$true)][string]$Text)

    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes($Text)
        $hash = $sha.ComputeHash($bytes)
        return (($hash | ForEach-Object { $_.ToString('x2') }) -join '')
    } finally {
        $sha.Dispose()
    }
}

function Get-GSCachePath {
    param([Parameter(Mandatory=$true)][string]$Name)
    if ($Name -notmatch '^[A-Za-z0-9._-]{1,160}$') {
        throw 'Invalid cache file name.'
    }
    return (Join-Path (Get-GSCacheRoot) $Name)
}

function Read-GSCacheJson {
    param(
        [Parameter(Mandatory=$true)][string]$Name,
        [int]$MaxAgeSeconds = 60
    )

    $path = Get-GSCachePath -Name $Name
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }

    try {
        $item = Get-Item -LiteralPath $path -ErrorAction Stop
        $age = ((Get-Date) - $item.LastWriteTime).TotalSeconds
        if ($MaxAgeSeconds -ge 0 -and $age -gt $MaxAgeSeconds) {
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
            return $null
        }

        $text = [IO.File]::ReadAllText($path,[Text.Encoding]::UTF8)
        if ([string]::IsNullOrWhiteSpace($text)) { return $null }
        return ($text | ConvertFrom-Json)
    } catch {
        Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        return $null
    }
}

function Write-GSCacheJson {
    param(
        [Parameter(Mandatory=$true)][string]$Name,
        [Parameter(Mandatory=$true)][object]$Value
    )

    $path = Get-GSCachePath -Name $Name
    $temp = $path + '.tmp-' + [Guid]::NewGuid().ToString('N')
    try {
        $json = ConvertTo-Json -InputObject $Value -Depth 12
        [IO.File]::WriteAllText($temp,$json,(New-Object Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $temp -Destination $path -Force
    } finally {
        if (Test-Path -LiteralPath $temp) {
            Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue
        }
    }
}

function Clear-GSCache {
    param([ValidateSet('State','Search','All')][string]$Scope = 'All')

    $root = Get-GSCacheRoot
    $patterns = switch ($Scope) {
        'State' { @('inventory.json','store-snapshot.json') }
        'Search' { @('search-*.json') }
        default { @('*.json') }
    }

    foreach ($pattern in $patterns) {
        Get-ChildItem -LiteralPath $root -Filter $pattern -File -ErrorAction SilentlyContinue |
            Remove-Item -Force -ErrorAction SilentlyContinue
    }
}

function Get-GSCacheStats {
    $root = Get-GSCacheRoot
    $files = @(Get-ChildItem -LiteralPath $root -File -ErrorAction SilentlyContinue)
    $total = 0L
    foreach ($file in $files) { $total += [int64]$file.Length }

    return [pscustomobject]@{
        Directory = $root
        FileCount = $files.Count
        Bytes = $total
        InventoryPresent = (Test-Path -LiteralPath (Join-Path $root 'inventory.json') -PathType Leaf)
        StoreSnapshotPresent = (Test-Path -LiteralPath (Join-Path $root 'store-snapshot.json') -PathType Leaf)
        SearchEntries = @($files | Where-Object { $_.Name -like 'search-*.json' }).Count
    }
}

function New-GSOperationId {
    return ('OP-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + [Guid]::NewGuid().ToString('N').Substring(0,8))
}

function Initialize-GSContext {
    param(
        [Parameter(Mandatory=$true)][string]$OutputFile,
        [Parameter(Mandatory=$true)][string]$Action,
        [string]$OperationId = '',
        [string]$ProgressFile = ''
    )

    if ([string]::IsNullOrWhiteSpace($OperationId)) {
        $OperationId = New-GSOperationId
    }

    $root = Join-Path $env:LOCALAPPDATA 'GarantStore'
    $logs = Join-Path $root 'Logs'
    New-Item -ItemType Directory -Force -Path $logs | Out-Null

    $sessionLog = Join-Path $logs ('session-{0}-{1}.log' -f (Get-Date -Format 'yyyyMMdd-HHmmss'),$OperationId.Substring([Math]::Max(0,$OperationId.Length - 8)))
    $jsonLog = [IO.Path]::ChangeExtension($sessionLog,'.jsonl')

    $script:GSContext = [ordered]@{
        Root = $root
        Logs = $logs
        OutputFile = $OutputFile
        SessionLog = $sessionLog
        JsonLog = $jsonLog
        OperationId = $OperationId
        Action = $Action
        Started = (Get-Date)
        ProgressFile = $ProgressFile
    }

    [IO.File]::WriteAllText($OutputFile,'',(New-Object Text.UTF8Encoding($false)))
    if (-not [string]::IsNullOrWhiteSpace($ProgressFile)) {
        [IO.File]::WriteAllText($ProgressFile,'',(New-Object Text.UTF8Encoding($false)))
    }
    Write-GSLog -Message ('Operation started. Action=' + $Action) -Level 'INFO'
}

function Get-GSContext {
    return $script:GSContext
}

function Write-GSLog {
    param(
        [Parameter(Mandatory=$true)][string]$Message,
        [ValidateSet('DEBUG','INFO','WARN','ERROR','FATAL','WINGET','WINGET-ERR','DEPLOY')][string]$Level = 'INFO',
        [hashtable]$Data = $null
    )

    $timestamp = Get-Date -Format o
    $operationId = ''
    $sessionLog = $null
    $jsonLog = $null
    $outputFile = $null

    if ($script:GSContext) {
        $operationId = [string]$script:GSContext.OperationId
        $sessionLog = [string]$script:GSContext.SessionLog
        $jsonLog = [string]$script:GSContext.JsonLog
        $outputFile = [string]$script:GSContext.OutputFile
    }

    $prefix = if ([string]::IsNullOrWhiteSpace($operationId)) { '' } else { '[' + $operationId + '] ' }
    $line = '{0} [{1}] {2}{3}' -f $timestamp,$Level,$prefix,$Message
    $utf8 = New-Object Text.UTF8Encoding($false)

    if ($sessionLog) {
        [IO.File]::AppendAllText($sessionLog,$line + [Environment]::NewLine,$utf8)
    }
    if ($outputFile) {
        [IO.File]::AppendAllText($outputFile,$line + [Environment]::NewLine,$utf8)
    }

    if ($jsonLog) {
        $record = [ordered]@{
            timestamp = $timestamp
            level = $Level
            operationId = $operationId
            message = $Message
            data = $Data
        }
        $json = ConvertTo-Json -InputObject $record -Depth 8 -Compress
        [IO.File]::AppendAllText($jsonLog,$json + [Environment]::NewLine,$utf8)
    }
}

function Write-GSProgress {
    param(
        [Parameter(Mandatory=$true)][string]$Stage,
        [object]$Percent = $null,
        [bool]$Indeterminate = $true,
        [UInt64]$BytesDownloaded = 0,
        [UInt64]$BytesTotal = 0,
        [double]$SpeedBytesPerSecond = 0,
        [string]$Detail = ''
    )

    $ctx = Get-GSContext
    if ($null -eq $ctx -or [string]::IsNullOrWhiteSpace([string]$ctx.ProgressFile)) {
        return
    }

    $elapsed = [Math]::Max(0,((Get-Date) - [datetime]$ctx.Started).TotalSeconds)

    $record = [ordered]@{
        Schema = 1
        Timestamp = (Get-Date -Format o)
        OperationId = [string]$ctx.OperationId
        Action = [string]$ctx.Action
        Stage = $Stage
        Percent = $Percent
        Indeterminate = $Indeterminate
        BytesDownloaded = $BytesDownloaded
        BytesTotal = $BytesTotal
        SpeedBytesPerSecond = [Math]::Max(0,$SpeedBytesPerSecond)
        ElapsedSeconds = [Math]::Round($elapsed,1)
        Detail = $Detail
    }

    try {
        $json = ConvertTo-Json -InputObject $record -Depth 6 -Compress
        [IO.File]::WriteAllText([string]$ctx.ProgressFile,$json,(New-Object Text.UTF8Encoding($false)))
    } catch {
        # Telemetry must never break the package operation.
    }
}

function Complete-GSProgress {
    Write-GSProgress -Stage 'Completed' -Percent 100 -Indeterminate $false
}

function New-GSResult {
    param(
        [bool]$Success,
        [Parameter(Mandatory=$true)][string]$Status,
        [string]$ErrorCode = '',
        [string]$Message = '',
        [string]$TechnicalMessage = '',
        [string]$PackageId = '',
        [string]$Source = '',
        [string]$OldVersion = '',
        [string]$NewVersion = '',
        [bool]$RequiresRestart = $false,
        [object]$Data = $null
    )

    $ctx = Get-GSContext
    return [pscustomobject][ordered]@{
        Schema = 1
        Success = $Success
        Status = $Status
        ErrorCode = $ErrorCode
        Message = $Message
        TechnicalMessage = $TechnicalMessage
        OperationId = if ($ctx) { [string]$ctx.OperationId } else { '' }
        Action = if ($ctx) { [string]$ctx.Action } else { '' }
        PackageId = $PackageId
        Source = $Source
        OldVersion = $OldVersion
        NewVersion = $NewVersion
        RequiresRestart = $RequiresRestart
        Data = $Data
    }
}

function Write-GSResultFile {
    param(
        [Parameter(Mandatory=$true)][string]$Path,
        [Parameter(Mandatory=$true)][object]$Result
    )

    if ([string]::IsNullOrWhiteSpace($Path)) {
        throw 'GSERR:InternalError:Result file path is missing.'
    }

    $json = ConvertTo-Json -InputObject $Result -Depth 12
    [IO.File]::WriteAllText($Path,$json,(New-Object Text.UTF8Encoding($false)))

    $ctx = Get-GSContext
    if ($ctx) {
        $lastResult = Join-Path ([string]$ctx.Root) 'last-result.json'
        [IO.File]::WriteAllText($lastResult,$json,(New-Object Text.UTF8Encoding($false)))
    }
}

function Test-GSNetworkFailureText {
    # Download / connection failures reported by WinGet, Microsoft Store and
    # Delivery Optimization. Field: 0x80d03805 (Store download made no progress
    # after the connection dropped), 0x8a15003b with a WinHTTP SSL channel error.
    param([AllowEmptyString()][string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $false }
    return ($Text -match '(?i)0x80d0[0-9a-f]{4}|0x80072ee[0-9a-f]|0x80072ef[0-9a-f]|0x80072f[0-9a-f]{2}|0x800704cf|0x8a15003b|WINHTTP_CALLBACK_STATUS|SSL Error|0x80190[0-9a-f]{3}|0x8019019|InternetOpenUrl')
}

function New-GSClassifiedException {
    param(
        [Parameter(Mandatory=$true)][string]$Code,
        [Parameter(Mandatory=$true)][string]$Message
    )
    return New-Object System.Exception(('GSERR:' + $Code + ':' + $Message))
}

function ConvertFrom-GSException {
    param([Parameter(Mandatory=$true)][System.Exception]$Exception)

    $message = [string]$Exception.Message
    $code = 'UnknownError'
    $status = 'Failed'
    $userMessage = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('0J7Qv9C10YDQsNGG0LjRjyDQvdC1INCy0YvQv9C+0LvQvdC10L3QsC4='))

    $explicitError = [regex]::Match($message,'^GSERR:([A-Za-z0-9_]+):(.*)$')
    if ($explicitError.Success) {
        $code = [string]$explicitError.Groups[1].Value
        $message = ([string]$explicitError.Groups[2].Value).Trim()
    } elseif ($message -match '(?i)0x8a15005e|server certificate did not match') {
        $code = 'NeedsPreparation'
    } elseif ($message -match '(?i)0xC0000005|ACCESS_VIOLATION|WINGET_ACCESS_VIOLATION') {
        $code = 'AccessViolation'
    } elseif ($message -match '(?i)0x80073CF3|dependency') {
        $code = 'DependencyMissing'
    } elseif ($message -match '(?i)access.*denied|unauthorized|permission') {
        $code = 'PermissionDenied'
    } elseif ($message -match '(?i)signature.*invalid|not trusted|signer') {
        $code = 'SignatureInvalid'
    } elseif ($message -match '(?i)source.*unavailable|source.*failed|source.*not found') {
        $code = 'SourceUnavailable'
    } elseif (Test-GSNetworkFailureText $message) {
        $code = 'NetworkFailure'
    } elseif ($message -match '(?i)network|dns|tls|resolve.*host|timed out|timeout|connection') {
        $code = 'NetworkFailure'
    } elseif ($message -match '(?i)package.*not found|no package found') {
        $code = 'PackageNotFound'
    }

    switch ($code) {
        'NeedsRepair' {
            $status = 'NeedsRepair'
            $userMessage = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('V2luR2V0INC40LvQuCBBcHAgSW5zdGFsbGVyINC/0L7QstGA0LXQttC00ZHQvS4g0J3QsNC20LzQuNGC0LUgwqvQktC+0YHRgdGC0LDQvdC+0LLQuNGC0YwgV2luR2V0wrsu'))
        }
        'StoreRegistrationInvalid' {
            $userMessage = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('V2luZG93cyDQvdC1INC/0L7QtNGC0LLQtdGA0LTQuNC70LAg0YHQvtGB0YLQvtGP0L3QuNC1INC/0LDQutC10YLQsCBXaGF0c0FwcC4g0J/RgNC+0LLQtdGA0YzRgtC1INGA0LXQs9C40YHRgtGA0LDRhtC40Y4g0L/RgNC40LvQvtC20LXQvdC40Y8g0LTQu9GPINGC0LXQutGD0YnQtdCz0L4g0L/QvtC70YzQt9C+0LLQsNGC0LXQu9GPLg=='))
        }
        'StoreDownloadUnavailable' {
            $userMessage = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('V2luR2V0INC90LUg0L/RgNC10LTQvtGB0YLQsNCy0LjQuyDRgdC+0LLQvNC10YHRgtC40LzRi9C5INC/0LDQutC10YIgV2hhdHNBcHAuINCf0YDQvtCy0LXRgNGM0YLQtSDQvtCx0L3QvtCy0LvQtdC90LjRjyDRg9GB0YLQsNC90L7QstGJ0LjQutCwINC/0YDQuNC70L7QttC10L3QuNC5INC40LvQuCDQuNGB0L/QvtC70YzQt9GD0LnRgtC1INC+0YTQuNGG0LjQsNC70YzQvdGL0Lkg0YPRgdGC0LDQvdC+0LLRidC40Lou'))
        }
        'StorePackageFailure' {
            $userMessage = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('V2luZG93cyDQvtGC0LrQu9C+0L3QuNC70LAg0YPRgdGC0LDQvdC+0LLQutGDINC/0LDQutC10YLQsC4g0JrQvtC0INC+0YjQuNCx0LrQuCBBcHBYINC30LDQv9C40YHQsNC9INCyINC20YPRgNC90LDQuy4='))
        }
        'StoreAppInUse' {
            $userMessage = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('0JfQsNC60YDQvtC50YLQtSBXaGF0c0FwcCwg0LLQutC70Y7Rh9Cw0Y8g0LfQvdCw0YfQvtC6INCyINC+0LHQu9Cw0YHRgtC4INGD0LLQtdC00L7QvNC70LXQvdC40LksINC4INC/0L7QstGC0L7RgNC40YLQtSDQvtCx0L3QvtCy0LvQtdC90LjQtS4='))
        }
        'StoreVersionUnconfirmed' {
            $userMessage = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('0J7QsdC90L7QstC70LXQvdC40LUg0L3QtSDQv9C+0LTRgtCy0LXRgNC20LTQtdC90L4uINCf0L7RgdC70LUg0YPRgdGC0LDQvdC+0LLQutC4IFdpbmRvd3Mg0L3QtSDQv9C+0LrQsNC30LDQu9CwINC+0LbQuNC00LDQtdC80YPRjiDQstC10YDRgdC40Y4u'))
        }
        'StoreDownloadRepairConsentRequired' {
            $userMessage = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('0J/QvtGB0LvQtSDQv9C+0LvRg9GH0LXQvdC40Y8g0LvQuNGG0LXQvdC30LjQuCBTdG9yZSDQvtGC0LrQsNC30LDQuyDQsiDRg9GB0YLQsNC90L7QstC60LUgKDB4ODAwNzAwMDUpLiDQndCwINC60L7QvNC/0YzRjtGC0LXRgNC1INC+0YLQutC70Y7Rh9C10L3RiyDRgdC70YPQttCx0Ysg0LfQsNCz0YDRg9C30LrQuC4='))
        }
        'StoreServiceConsentRequired' {
            $userMessage = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('0JTQu9GPINGD0YHRgtCw0L3QvtCy0LrQuCDQuNC3IE1pY3Jvc29mdCBTdG9yZSDQvdGD0LbQvdC+INCy0YDQtdC80LXQvdC90L4g0LfQsNC/0YPRgdGC0LjRgtGMINGB0LjRgdGC0LXQvNC90YvQtSDRgdC70YPQttCx0YsgV2luZG93cy4gR2FyYW50IFN0b3JlINC90LjRh9C10LPQviDQvdC1INC80LXQvdGP0Lsg4oCUINC/0L7QtNGC0LLQtdGA0LTQuNGC0LUg0YDQsNC30YDQtdGI0LXQvdC40LUg0LIg0YHQu9C10LTRg9GO0YnQtdC8INC+0LrQvdC1Lg=='))
        }
        'NeedsPreparation' {
            $status = 'NeedsPreparation'
            $userMessage = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('0J/QtdGA0LXQtCDRg9GB0YLQsNC90L7QstC60L7QuSDQv9GA0L7Qs9GA0LDQvNC8INC90YPQttC90L4g0L/QvtC00LPQvtGC0L7QstC40YLRjCDRgdC40YHRgtC10LzRgzog0L7QsdC90L7QstC40YLRjCBXaW5HZXQg0Lgg0LrQvtC80L/QvtC90LXQvdGC0YsgTWljcm9zb2Z0IFN0b3JlLiDQndCw0LbQvNC40YLQtSDCq9Cf0L7QtNCz0L7RgtC+0LLQuNGC0Ywg0YHQuNGB0YLQtdC80YPCuy4='))
        }
        'AccessViolation' {
            $status = 'NeedsRepair'
            $userMessage = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('V2luR2V0INGA0LDQsdC+0YLQsNC10YIg0L3QtdGB0YLQsNCx0LjQu9GM0L3Qvi4g0J3QsNC20LzQuNGC0LUgwqvQktC+0YHRgdGC0LDQvdC+0LLQuNGC0YwgV2luR2V0wrsu'))
        }
        'DependencyMissing' {
            $status = 'NeedsDependency'
            $userMessage = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('0J3QtSDRhdCy0LDRgtCw0LXRgiDRgdC40YHRgtC10LzQvdC+0LPQviDQutC+0LzQv9C+0L3QtdC90YLQsCBXaW5kb3dzLiDQndCw0LbQvNC40YLQtSDCq9Cf0L7QtNCz0L7RgtC+0LLQuNGC0Ywg0YHQuNGB0YLQtdC80YPCuyDQuNC70LggwqvQktC+0YHRgdGC0LDQvdC+0LLQuNGC0YwgV2luR2V0wrsu'))
        }
        'PermissionDenied' {
            $userMessage = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('0JTQu9GPINGN0YLQvtC5INC+0L/QtdGA0LDRhtC40Lgg0L3Rg9C20L3RiyDQv9GA0LDQstCwINCw0LTQvNC40L3QuNGB0YLRgNCw0YLQvtGA0LAu'))
        }
        'SignatureInvalid' {
            $userMessage = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('0J3QtSDRg9C00LDQu9C+0YHRjCDQv9GA0L7QstC10YDQuNGC0Ywg0YbQuNGE0YDQvtCy0YPRjiDQv9C+0LTQv9C40YHRjCDQv9Cw0LrQtdGC0LAuINCj0YHRgtCw0L3QvtCy0LrQsCDQvtGB0YLQsNC90L7QstC70LXQvdCwLg=='))
        }
        'SourceUnavailable' {
            $status = 'SourceUnavailable'
            $userMessage = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('0JjRgdGC0L7Rh9C90LjQuiDQv9GA0L7Qs9GA0LDQvNC8INGB0LXQudGH0LDRgSDQvdC10LTQvtGB0YLRg9C/0LXQvS4g0J/QvtCy0YLQvtGA0LjRgtC1INC/0L7Qv9GL0YLQutGDINC/0L7Qt9C20LUu'))
        }
        'NetworkFailure' {
            $status = 'NetworkUnavailable'
            $userMessage = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('0J3QtdGCINGB0LLRj9C30Lgg0YEg0YHQtdGA0LLQtdGA0LDQvNC4IE1pY3Jvc29mdDog0LfQsNCz0YDRg9C30LrQsCDQv9GA0LXRgNCy0LDQu9Cw0YHRjC4g0J/RgNC+0LLQtdGA0YzRgtC1INC40L3RgtC10YDQvdC10YIg4oCUINC/0L7RgdC70LUg0LLQvtGB0YHRgtCw0L3QvtCy0LvQtdC90LjRjyDRgdCy0Y/Qt9C4IEdhcmFudCBTdG9yZSDQv9GA0LXQtNC70L7QttC40YIg0L/RgNC+0LTQvtC70LbQuNGC0Ywu'))
        }
        'InstallerServiceDisabled' {
            $userMessage=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('0KPRgdGC0LDQvdC+0LLRidC40Log0LLQtdGA0L3Rg9C7IDB4ODAwNzA0MjI6INGC0YDQtdCx0YPQtdC80LDRjyDRgdC70YPQttCx0LAg0L7RgtC60LvRjtGH0LXQvdCwLiDQmtCw0LrQsNGPINC40LzQtdC90L3QviDRgdC70YPQttCx0LAsINC/0L4g0Y3RgtC+0LzRgyDQutC+0LTRgyDQvtC/0YDQtdC00LXQu9C40YLRjCDQvdC10LvRjNC30Y8u'))
        }
        'StoreAccessDenied' {
            $userMessage=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('TWljcm9zb2Z0IFN0b3JlINC+0YLQutCw0LfQsNC7INCyINC00L7RgdGC0YPQv9C1ICgweDgwMDcwMDA1KS4g0J/RgNC40YfQuNC90LAg0L7RgtC60LDQt9CwINCyINC20YPRgNC90LDQu9C1INC90LUg0YPRgtC+0YfQvdC10L3QsC4='))
        }
        'StoreDeploymentAccessDenied' {
            $userMessage=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('TWljcm9zb2Z0IFN0b3JlINC/0L7QtNGC0LLQtdGA0LTQuNC7INC70LjRhtC10L3Qt9C40Y4sINC30LDRgtC10Lwg0L7RgtC60LDQt9Cw0Lsg0L/RgNC4INGD0YHRgtCw0L3QvtCy0LrQtSAoMHg4MDA3MDAwNSku'))
        }
        'StoreEntitlementAndDeploymentFailed' {
            $userMessage=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('TWljcm9zb2Z0IFN0b3JlINGB0L7QvtCx0YnQuNC7INC+0LEg0L7RiNC40LHQutC1INC/0L7Qu9GD0YfQtdC90LjRjyDQu9C40YbQtdC90LfQuNC4LCDQt9Cw0YLQtdC8INC+0YLQutCw0LfQsNC7INC/0YDQuCDRg9GB0YLQsNC90L7QstC60LUgKDB4ODAwNzAwMDUpLg=='))
        }
        'StoreServiceDisabled' {
            $status = 'NeedsRepair'
            $userMessage = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('0KHQu9GD0LbQsdCwIFdpbmRvd3MsINC90YPQttC90LDRjyBNaWNyb3NvZnQgU3RvcmUsINC+0YLQutC70Y7Rh9C10L3QsCDQuNC70Lgg0L3QtSDQt9Cw0L/Rg9GB0LrQsNC10YLRgdGPLg=='))
        }
        'StorePolicyBlocked' {
            $status = 'BlockedByPolicy'
            $userMessage = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('0KPRgdGC0LDQvdC+0LLQutCwIE1pY3Jvc29mdCBTdG9yZSDQt9Cw0LHQu9C+0LrQuNGA0L7QstCw0L3QsCDQv9C+0LvQuNGC0LjQutC+0LkgV2luZG93cy4gR2FyYW50IFN0b3JlINC90LUg0LjQt9C80LXQvdGP0Lsg0YHQu9GD0LbQsdGLINC4INC/0L7Qu9C40YLQuNC60LguINCe0LHRgNCw0YLQuNGC0LXRgdGMINC6INCw0LTQvNC40L3QuNGB0YLRgNCw0YLQvtGA0YMgV2luZG93czsg0LXRgdC70LggU3RvcmUg0L7RgtC60LvRjtGH0ZHQvSDQvdCw0LzQtdGA0LXQvdC90L4sINC40YHQv9C+0LvRjNC30YPQudGC0LUgV2hhdHNBcHAgV2ViLg=='))
        }
        'StoreServiceRepairFailed' {
            $status='NeedsRepair'
            $userMessage=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('V2luZG93cyDQt9Cw0L/RgNC10YLQuNC70LAg0LjQt9C80LXQvdC10L3QuNC1INGB0LvRg9C20LHRiyDQuNC70Lgg0L3QtSDRg9C60LDQt9Cw0LvQsCDRgtC+0YfQvdGD0Y4g0LfQsNCy0LjRgdC40LzQvtGB0YLRjC4g'))+$message
        }
        'ServiceElevationDeclined' {
            $status = 'Cancelled'
            $userMessage = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('0JjQt9C80LXQvdC10L3QuNC1INGB0LvRg9C20LEgTWljcm9zb2Z0IFN0b3JlINC+0YLQvNC10L3QtdC90L46INC30LDQv9GA0L7RgSDQv9GA0LDQsiDQsNC00LzQuNC90LjRgdGC0YDQsNGC0L7RgNCwINCx0YvQuyDQvtGC0LrQu9C+0L3RkdC9INC40LvQuCDQvdC1INC/0L7Qu9GD0YfQuNC7INC+0YLQstC10YLQsC4g0KHQu9GD0LbQsdGLINC90LUg0LjQt9C80LXQvdGP0LvQuNGB0Ywu'))
        }
        'PackageAgreementsRequired' {
            $status = 'AgreementsRequired'
            $userMessage = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('0J/QtdGA0LXQtCDRg9GB0YLQsNC90L7QstC60L7QuSDQvdGD0LbQvdC+INC/0YDQuNC90Y/RgtGMINGB0L7Qs9C70LDRiNC10L3QuNC1INC/0LDQutC10YLQsC4='))
        }
        'SourceAgreementsRequired' {
            $status = 'AgreementsRequired'
            $userMessage = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('0J/QtdGA0LXQtCDQuNGB0L/QvtC70YzQt9C+0LLQsNC90LjQtdC8INC90YPQttC90L4g0L/RgNC40L3Rj9GC0Ywg0YPRgdC70L7QstC40Y8g0LjRgdGC0L7Rh9C90LjQutCwLg=='))
        }
        'AgreementHandshakeFailed' {
            $status = 'AgreementsRequired'
            $userMessage = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('V2luR2V0INC90LUg0L/RgNC40L3Rj9C7INGB0L7Qs9C70LDRgdC40LUg0YEg0YPRgdC70L7QstC40Y/QvNC4LiDQn9C+0L/RgNC+0LHRg9C50YLQtSDCq9CS0L7RgdGB0YLQsNC90L7QstC40YLRjCBXaW5HZXTCuy4='))
        }
        'PackageNotFound' {
            $userMessage = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('0J/RgNC+0LPRgNCw0LzQvNCwINC90LUg0L3QsNC50LTQtdC90LAg0LIg0LjRgdGC0L7Rh9C90LjQutC1Lg=='))
        }
        'NoApplicationsFound' {
            $status = 'NotInstalled'
            $userMessage = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('0J/RgNC+0LPRgNCw0LzQvNCwINC90LUg0YPRgdGC0LDQvdC+0LLQu9C10L3QsC4='))
        }
        'UnsupportedArchitecture' {
            $status = 'Unsupported'
            $userMessage = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('0K3RgtCwINCw0YDRhdC40YLQtdC60YLRg9GA0LAg0L/RgNC+0YbQtdGB0YHQvtGA0LAg0L3QtSDQv9C+0LTQtNC10YDQttC40LLQsNC10YLRgdGPLg=='))
        }
        'DeploymentFailure' {
            $userMessage = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('V2luZG93cyDQvdC1INGB0LzQvtCz0LvQsCDRg9GB0YLQsNC90L7QstC40YLRjCDQv9Cw0LrQtdGCLiDQn9C+0LTRgNC+0LHQvdC+0YHRgtC4IOKAlCDQsiDQttGD0YDQvdCw0LvQtSDQvtC/0LXRgNCw0YbQuNC5Lg=='))
        }
        'VerificationInconclusive' {
            $status = 'VerificationInconclusive'
            $userMessage = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('V2luZG93cyDQv9GA0LjQvdGP0LvQsCDQvtC/0LXRgNCw0YbQuNGOLCDQvdC+IEdhcmFudCBTdG9yZSDQvdC1INGB0LzQvtCzINC/0L7QtNGC0LLQtdGA0LTQuNGC0Ywg0YDQtdC30YPQu9GM0YLQsNGCLg=='))
        }
        'WingetError' {
            $userMessage = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('V2luR2V0INCy0LXRgNC90YPQuyDQvtGI0LjQsdC60YMuINCf0L7QtNGA0L7QsdC90L7RgdGC0Lgg4oCUINCyINC20YPRgNC90LDQu9C1INC+0L/QtdGA0LDRhtC40Lku'))
        }
        'InternalError' {
            $userMessage = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('0JLQvdGD0YLRgNC10L3QvdGP0Y8g0L7RiNC40LHQutCwIEdhcmFudCBTdG9yZS4g0KHQvtCx0LXRgNC40YLQtSDQtNC40LDQs9C90L7RgdGC0LjQutGDINC4INC+0YLQv9GA0LDQstGM0YLQtSDQvNCw0YHRgtC10YDRgy4='))
        }
        default {
            $userMessage = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('0J7Qv9C10YDQsNGG0LjRjyDQvdC1INCy0YvQv9C+0LvQvdC10L3QsC4g0J/QvtC00YDQvtCx0L3QvtGB0YLQuCDigJQg0LIg0LbRg9GA0L3QsNC70LUg0L7Qv9C10YDQsNGG0LjQuS4='))
        }
    }

    return [pscustomobject]@{
        Code = $code
        Status = $status
        UserMessage = $userMessage
        TechnicalMessage = $message
    }
}

function Get-GSSystemArchitectureToken {
    $os64 = [Environment]::Is64BitOperatingSystem
    $arch = [string]$env:PROCESSOR_ARCHITECTURE

    if ($arch.ToUpperInvariant() -eq 'ARM64') { return 'arm64' }
    if ($os64) { return 'x64' }
    return 'x86'
}
