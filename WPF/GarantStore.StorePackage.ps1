# Microsoft Store packages downloaded by WinGet, installed for the current user.
# Keep the allow-list narrow. A display name is not a package identity.
function Get-GSStorePublisherId([string]$Publisher) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $digest = $sha.ComputeHash([Text.Encoding]::Unicode.GetBytes($Publisher)) }
    finally { $sha.Dispose() }
    $bits = -join (0..7 | ForEach-Object { [Convert]::ToString($digest[$_],2).PadLeft(8,'0') })
    $bits += '0'
    $alphabet = '0123456789abcdefghjkmnpqrstvwxyz'
    return -join (0..12 | ForEach-Object { $alphabet[[Convert]::ToInt32($bits.Substring(5*$_,5),2)] })
}

function Read-GSStorePackage([string]$Path,[string]$Architecture) {
    $signature = Get-AuthenticodeSignature -LiteralPath $Path -ErrorAction Stop
    if ($signature.Status -ne 'Valid') {
        throw (New-GSClassifiedException -Code SignatureInvalid -Message 'AppX signature is not valid.')
    }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $archive = [IO.Compression.ZipFile]::OpenRead($Path)
    try {
        $manifest = $archive.GetEntry('AppxMetadata/AppxBundleManifest.xml')
        $bundle = $null -ne $manifest
        if (!$bundle) { $manifest = $archive.GetEntry('AppxManifest.xml') }
        if (!$manifest -or $manifest.Length -gt 4MB) { throw 'Missing or oversized package manifest.' }
        $stream = $manifest.Open()
        try {
            $settings = New-Object Xml.XmlReaderSettings
            $settings.DtdProcessing = [Xml.DtdProcessing]::Prohibit
            $reader = [Xml.XmlReader]::Create($stream,$settings)
            try {
                $doc = New-Object Xml.XmlDocument
                $doc.XmlResolver = $null
                $doc.Load($reader)
            } finally { $reader.Dispose() }
        } finally { $stream.Dispose() }
        $identity = $doc.DocumentElement.SelectSingleNode('./*[local-name()="Identity"]')
        $family = $identity.GetAttribute('Name') + '_' + (Get-GSStorePublisherId $identity.GetAttribute('Publisher'))
        $version = [version]$identity.GetAttribute('Version')
        if ($bundle) {
            # Registration reports the application payload version, not the bundle version.
            $apps = @($doc.SelectNodes('/*/*[local-name()="Packages"]/*[local-name()="Package" and @Type="application"]') |
                Where-Object { $_.GetAttribute('Architecture') -in @($Architecture,'neutral') } |
                Sort-Object -Descending -Property @{Expression={ $_.GetAttribute('Architecture') -eq $Architecture }},@{Expression={ [version]$_.GetAttribute('Version') }})
            if (!$apps.Count) { return }
            $version = [version]$apps[0].GetAttribute('Version')
        } elseif ($identity.GetAttribute('ProcessorArchitecture') -notin @($Architecture,'neutral','')) { return }
        $framework = $doc.SelectSingleNode('/*/*[local-name()="Properties"]/*[local-name()="Framework"]')
        return [pscustomobject]@{Path=$Path;Family=$family;Version=$version;Framework=($null -ne $framework -and $framework.InnerText -eq 'true')}
    } finally { $archive.Dispose() }
}

function Get-GSWhatsAppRegistration {
    $packages = @(Get-AppxPackage -Name '5319275A.WhatsAppDesktop' -ErrorAction Stop |
        Where-Object { $_ -and $_.PackageFamilyName -eq '5319275A.WhatsAppDesktop_cv1g1gvanyjgm' -and !$_.IsResourcePackage } |
        Sort-Object -Property @{Expression={ [version]$_.Version }} -Descending)
    if (!$packages.Count) { return }
    if ([string]$packages[0].Status -ne 'Ok' -or [version]$packages[0].Version -le [version]'0.0.0.0') {
        throw (New-GSClassifiedException -Code StoreRegistrationInvalid -Message 'WhatsApp registration is not healthy.')
    }
    return $packages[0]
}

function Select-GSWhatsAppVersion($Product,[string]$Architecture,[int]$Build) {
    if ($Product.ProductId -ne '9NKSQGP7F2NH' -or $Build -lt 1) { return }
    $osVersion = ([long]10 -shl 48) + ([long]$Build -shl 16)
    $versions = foreach ($sku in $Product.DisplaySkuAvailabilities) {
        foreach ($package in $sku.Sku.Properties.Packages) {
            if ($package.PackageFamilyName -ne '5319275A.WhatsAppDesktop_cv1g1gvanyjgm' -or $Architecture -notin $package.Architectures) { continue }
            $desktop = @($package.PlatformDependencies | Where-Object { $_.PlatformName -eq 'Windows.Desktop' })
            if (!$desktop.Count) { $desktop = @($package.PlatformDependencies | Where-Object { $_.PlatformName -eq 'Windows.Universal' }) }
            if (!@($desktop | Where-Object { [long]$_.MinVersion -gt 0 -and [long]$_.MinVersion -le $osVersion }).Count) { continue }
            if ($package.PackageFullName -match '^5319275A\.WhatsAppDesktop_(\d+\.\d+\.\d+\.\d+)_(neutral|x64|arm64)_~?_cv1g1gvanyjgm$') {
                [version]$Matches[1]
            }
        }
    }
    return $versions | Sort-Object -Descending | Select-Object -First 1
}

function Get-GSWhatsAppCatalogVersion([string]$Architecture) {
    # Optional metadata only. Never accept executable URLs from this response.
    try {
        $market = [Globalization.RegionInfo]::CurrentRegion.TwoLetterISORegionName
        if ($market -notmatch '^[A-Z]{2}$') { return }
        $build = [int](Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -Name CurrentBuildNumber -ErrorAction Stop).CurrentBuildNumber
        $uri = 'https://displaycatalog.mp.microsoft.com/v7.0/products/9NKSQGP7F2NH?market='+$market+'&languages=en-US'
        $metadata = Invoke-RestMethod -Uri $uri -Method Get -TimeoutSec 8 -MaximumRedirection 0 -ErrorAction Stop
        return Select-GSWhatsAppVersion $metadata.Product $Architecture $build
    } catch { Write-GSLog -Message 'Store metadata unavailable; using signed package metadata.' -Level WARN }
}

function Invoke-GSWhatsAppPackage {
    param([string]$Id,[bool]$AgreementConsent)
    if ($Id -ne '9NKSQGP7F2NH' -or !$AgreementConsent) { throw 'Invalid Store package request or missing consent.' }
    $policy = Get-GSStorePolicySnapshot
    if (1 -in @($policy.RemoveWindowsStore,$policy.DisableWindowsUpdateAccess,$policy.DoNotConnectToWindowsUpdateInternetLocations,$policy.SetDisableUXWUAccess)) {
        throw (New-GSClassifiedException -Code StorePolicyBlocked -Message 'Store package deployment restricted by policy.')
    }
    $architecture = switch ($env:PROCESSOR_ARCHITECTURE) { 'AMD64' {'x64'} 'ARM64' {'arm64'} default {''} }
    if (!$architecture -or !(Test-GSWingetOption -Command download -Option '--skip-license')) {
        throw (New-GSClassifiedException -Code StoreDownloadUnavailable -Message 'Store download is unavailable with this WinGet or architecture.')
    }
    $before = Get-GSWhatsAppRegistration
    $old = if ($before) { [string]$before.Version } else { '' }
    $published = $null
    if ($before) {
        Write-GSProgress -Stage 'CheckingState' -Indeterminate $true -Detail 'WhatsApp'
        $published = Get-GSWhatsAppCatalogVersion $architecture
        if ($published -and [version]$old -ge $published) {
            Write-GSLog -Message ('WhatsApp current user='+$old+'; compatible Store publication='+$published) -Level INFO
            return [pscustomobject]@{Status='AlreadyCurrent';OldVersion=$old;NewVersion=$old}
        }
    }
    $folder = Join-Path ([IO.Path]::GetTempPath()) ('gs-store-'+[guid]::NewGuid().ToString('N'))
    [void](New-Item -ItemType Directory -Path $folder -ErrorAction Stop)
    try {
        Write-GSProgress -Stage 'Downloading' -Indeterminate $true -Detail 'Microsoft Store / WhatsApp'
        # Omit only the separate enterprise offline-license file. Store licensing
        # and Windows package validation still apply.
        $arguments = @('download','--id',$Id,'--exact','--source','msstore','--architecture',$architecture,
            '--download-directory',$folder,'--skip-license','--disable-interactivity','--accept-package-agreements','--accept-source-agreements')
        try { [void](Invoke-GSWinget -Arguments $arguments -TimeoutSeconds 360 -SuppressOutput) }
        catch {
            if ($_.Exception.Message -match '^GSERR:WingetError:') {
                throw (New-GSClassifiedException -Code StoreDownloadUnavailable -Message 'WinGet could not download this Store package. See WinGet exit code.')
            }
            throw
        }
        Write-GSProgress -Stage 'Verifying' -Indeterminate $true -Detail 'AppX'
        $packages = @(Get-ChildItem -LiteralPath $folder -Recurse -File -ErrorAction Stop |
            Where-Object { $_.Extension -in @('.msix','.msixbundle','.appx','.appxbundle') } |
            ForEach-Object { Read-GSStorePackage $_.FullName $architecture })
        $main = $packages | Where-Object { !$_.Framework -and $_.Family -eq '5319275A.WhatsAppDesktop_cv1g1gvanyjgm' } |
            Sort-Object Version -Descending | Select-Object -First 1
        if (!$main) { throw (New-GSClassifiedException -Code StoreDownloadUnavailable -Message 'No compatible signed WhatsApp package returned by msstore.') }
        Write-GSLog -Message ('Store package '+$Id+'; installed='+$old+'; payload='+$main.Version+'; arch='+$architecture) -Level INFO
        if ($before -and $main.Version -le [version]$old) {
            if ($published -and $published -gt [version]$old) {
                throw (New-GSClassifiedException -Code StoreVersionUnconfirmed -Message 'WinGet payload is older than the compatible Store publication.')
            }
            return [pscustomobject]@{Status='AlreadyCurrent';OldVersion=$old;NewVersion=$old}
        }
        $dependencies = @($packages | Where-Object { $_.Framework -and $_.Family -match '^Microsoft\.[\w.\-]+_8wekyb3d8bbwe$' } |
            Group-Object Family | ForEach-Object {
                $framework = $_.Group | Sort-Object Version -Descending | Select-Object -First 1
                $existing = @(Get-AppxPackage -Name ($framework.Family -replace '_8wekyb3d8bbwe$','') -PackageTypeFilter Framework -ErrorAction Stop |
                    Where-Object { $_ -and $_.PackageFamilyName -eq $framework.Family -and [string]$_.Architecture -in @($architecture,'neutral') -and [version]$_.Version -ge $framework.Version })
                if (!$existing.Count) { $framework.Path }
            })
        $options = @{Path=$main.Path;ErrorAction='Stop'}
        if ($dependencies.Count) { $options.DependencyPath = $dependencies }
        Write-GSProgress -Stage 'Installing' -Indeterminate $true -Detail 'WhatsApp / AppX'
        try { Add-AppxPackage @options }
        catch {
            $codes = @([regex]::Matches($_.Exception.Message,'(?i)0x[0-9a-f]{8}\b') | ForEach-Object { $_.Value } | Select-Object -Unique)
            Write-GSLog -Message ('AppX failed: '+($codes -join ',')+'; HRESULT=0x'+$_.Exception.HResult.ToString('X8')) -Level ERROR
            if ($codes -contains '0x80073D02') { throw (New-GSClassifiedException -Code StoreAppInUse -Message 'Close WhatsApp before updating.') }
            throw (New-GSClassifiedException -Code StorePackageFailure -Message ('AppX HRESULT: '+($codes -join ',')))
        }
        Clear-GSInventoryCache
        Write-GSProgress -Stage 'Verifying' -Indeterminate $true -Detail 'StoreRegistration'
        $after = Get-GSWhatsAppRegistration
        if (!$after -or [version]$after.Version -lt $main.Version) { throw (New-GSClassifiedException -Code StoreVersionUnconfirmed -Message 'Target AppX version was not registered.') }
        $status = if ($before) { 'UpdateVerified' } else { 'InstalledVerified' }
        Write-GSLog -Message ('AppX verified: '+$after.PackageFamilyName+'; version='+$after.Version) -Level INFO
        return [pscustomobject]@{Status=$status;OldVersion=$old;NewVersion=[string]$after.Version}
    } finally {
        Remove-Item -LiteralPath $folder -Force -Recurse -ErrorAction SilentlyContinue
    }
}

function Test-GSFrameworkMatch($Dependency,$Framework,[string]$Architecture){
    return ($Framework.Name -eq $Dependency.Name -and $Framework.IsFramework -and
        $Framework.Status -eq 'Ok' -and [version]$Framework.Version -ge [version]$Dependency.MinVersion -and
        (!$Dependency.Publisher -or $Framework.Publisher -eq $Dependency.Publisher) -and
        $Framework.Architecture -in @('Neutral',$Architecture))
}

function Get-GSWhatsAppLaunchReport([bool]$Launch){
    $app=Get-GSWhatsAppRegistration
    $r=[ordered]@{TimeUtc=[datetime]::UtcNow.ToString('o');Status='NotRegistered';Message='Регистрация WhatsApp не найдена у текущего пользователя.';Dependencies=@();Processes=@()}
    if(!$app){return [pscustomobject]$r}
    $r.Version=[string]$app.Version
    $xml=Get-AppxPackageManifest -Package $app.PackageFullName -ErrorAction Stop
    $missing=@()
    foreach($node in $xml.SelectNodes("/*[local-name()='Package']/*[local-name()='Dependencies']/*[local-name()='PackageDependency']")){
        $dep=[pscustomobject]@{Name=$node.GetAttribute('Name');Publisher=$node.GetAttribute('Publisher');MinVersion=$node.GetAttribute('MinVersion')}
        if(!$dep.MinVersion){$dep.MinVersion='0.0.0.0'}
        $matchesFound=@(Get-AppxPackage -Name $dep.Name -PackageTypeFilter Framework -ErrorAction Stop | Where-Object{Test-GSFrameworkMatch $dep $_ ([string]$app.Architecture)})
        $r.Dependencies+=@([pscustomobject]@{Name=$dep.Name;Minimum=$dep.MinVersion;Versions=@($matchesFound|ForEach-Object{[string]$_.Version})})
        if(!$matchesFound.Count){$missing+=$dep.Name}
    }
    $r.Status='LaunchNotChecked'
    $r.Message='Регистрация обнаружена. Запуск не проверялся.'
    if($missing.Count){
        $r.Status='DependencyUnconfirmed'
        $r.Message='Не подтверждены зависимости манифеста: '+($missing -join ', ')
    }elseif($Launch){
        $entry=$xml.SelectSingleNode("/*[local-name()='Package']/*[local-name()='Applications']/*[local-name()='Application' and @Id='App']")
        if(!$entry -or !$app.InstallLocation){throw 'Не определена точка запуска WhatsApp.'}
        $prefix=$app.InstallLocation.TrimEnd('\')+'\'
        $r.Status='LaunchNotVerified'
        $r.Message='Отзывчивое окно за 60 секунд не обнаружено. Зависание не доказано.'
        $seen=@{}
        $clock=[Diagnostics.Stopwatch]::StartNew()
        do{
            foreach($p in @(Get-Process -Name 'WhatsApp*' -ErrorAction SilentlyContinue)){
                try{
                    if(!$p.Path.StartsWith($prefix,[StringComparison]::OrdinalIgnoreCase)){continue}
                    if(!$seen.ContainsKey($p.Id)){
                        $null=$p.Handle
                        $seen[$p.Id]=$p
                    }
                    if($p.MainWindowHandle -ne 0 -and $p.Responding){
                        $r.Status='WindowObserved'
                        $r.Message='Обнаружено отзывчивое окно WhatsApp. Проверьте содержимое окна и работу приложения.'
                    }
                }catch{continue}
            }
            if($r.Status -eq 'WindowObserved'){break}
            if(!$r.Contains('ActivationRequested')){
                Start-Process -FilePath (Join-Path $env:WINDIR 'explorer.exe') -ArgumentList ('shell:AppsFolder\'+$app.PackageFamilyName+'!App') -ErrorAction Stop
                $r.ActivationRequested=$true
            }
            Start-Sleep -Milliseconds 500
        }while($clock.Elapsed.TotalSeconds -lt 60)
        foreach($p in $seen.Values){
            $exitCode=$null
            try{if($p.HasExited){$exitCode=$p.ExitCode}}catch{}
            $r.Processes+=@([pscustomobject]@{Pid=$p.Id;ExitCode=$exitCode})
        }
        $r.ElapsedMs=$clock.ElapsedMilliseconds
    }
    return [pscustomobject]$r
}
