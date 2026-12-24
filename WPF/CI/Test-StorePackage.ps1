[CmdletBinding()]
param()
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
$project=Split-Path -Parent $PSScriptRoot
foreach($module in @('Common','Parser','State','Store','Bundles')){. (Join-Path $project ('GarantStore.'+$module+'.ps1'))}
Add-Type -AssemblyName System.IO.Compression.FileSystem
$script:archBefore=$env:PROCESSOR_ARCHITECTURE
$env:PROCESSOR_ARCHITECTURE='AMD64'
$script:id='9NKSQGP7F2NH'
$script:publisher='CN=24803D75-212C-471A-BC57-9EF86AB91435'
$script:family='5319275A.WhatsAppDesktop_cv1g1gvanyjgm'
$script:version=''
$script:payload='2.2648.101.0'
$script:arch='x64'
$script:trusted=$true
$script:block=0
$script:deployments=0
$script:downloads=0
$script:registration='Ok'
$script:noChange=$false
$script:wrongFamily=$false
function Get-GSWhatsAppCatalogVersion { return $script:published }
$script:published=$null
function Write-GSLog {}
function Write-GSProgress {}
function Clear-GSInventoryCache {}
function Get-GSStorePolicySnapshot { [pscustomobject]@{RemoveWindowsStore=$script:block;DisableWindowsUpdateAccess=0;DoNotConnectToWindowsUpdateInternetLocations=0;SetDisableUXWUAccess=0} }
function Test-GSWingetOption {return $true}
function Get-AuthenticodeSignature {param($LiteralPath) [pscustomobject]@{Status=$(if($script:trusted){'Valid'}else{'NotSigned'})}}
function Get-AppxPackage {
 param($Name,$PackageTypeFilter)
 if ($script:version -and $Name -eq '5319275A.WhatsAppDesktop') {
  [pscustomobject]@{PackageFamilyName=$script:family;Status=$script:registration;IsResourcePackage=$false;Version=$script:version}
 }
}
function New-TestArchive($Path,$Entry,$Text){
 $zip=[IO.Compression.ZipFile]::Open($Path,'Create')
 try {
  $writer=New-Object IO.StreamWriter($zip.CreateEntry($Entry).Open())
  try{$writer.Write($Text)}finally{$writer.Dispose()}
 }finally{$zip.Dispose()}
}
function Invoke-GSWinget {
 param($Arguments,$TimeoutSeconds,[switch]$SuppressOutput)
 if(($Arguments[0..6] -join ' ') -ne 'download --id 9NKSQGP7F2NH --exact --source msstore --architecture' -or '--skip-license' -notin $Arguments -or $TimeoutSeconds -gt 360){throw 'Wrong WinGet request'}
 $script:downloads++
 $script:lastPath=$Arguments[([array]::IndexOf($Arguments,'--download-directory')+1)]
 $name=if($script:wrongFamily){'Other'}else{'5319275A.WhatsAppDesktop'}
 $xml='<Bundle xmlns="urn:bundle"><Identity Name="'+$name+'" Publisher="'+$script:publisher+'" Version="99.99.0.0"/><Packages><Package Type="resource" Architecture="neutral" Version="98.0.0.0"/><Package Type="application" Architecture="'+$script:arch+'" Version="'+$script:payload+'"/></Packages></Bundle>'
 New-TestArchive (Join-Path $script:lastPath 'app.msixbundle') 'AppxMetadata/AppxBundleManifest.xml' $xml
 $framework='<Package xmlns="urn:appx"><Identity Name="Microsoft.VCLibs.140.00" Publisher="CN=Microsoft Corporation, O=Microsoft Corporation, L=Redmond, S=Washington, C=US" Version="14.0.0.0" ProcessorArchitecture="x64"/><Properties><Framework>true</Framework></Properties></Package>'
 New-TestArchive (Join-Path $script:lastPath 'vc.appx') 'AppxManifest.xml' $framework
}
function Add-AppxPackage {
 param($Path,$DependencyPath)
 if ((Split-Path $Path -Leaf) -ne 'app.msixbundle' -or $DependencyPath.Count -ne 1 -or (Split-Path $DependencyPath[0] -Leaf) -ne 'vc.appx'){throw 'Wrong AppX selection'}
 $script:deployments++
 if(!$script:noChange){$script:version=$script:payload}
}
function Assert-PackageFailure($Code,[scriptblock]$Operation){
 try{[void](& $Operation)}catch{if($_.Exception.Message -like ('GSERR:'+$Code+':*')){return};throw}
 throw ('Expected failure: '+$Code)
}
function Invoke-SelectedPackage {Invoke-GSWhatsAppPackage -Id $script:id -AgreementConsent $true}
try {
 $packages=foreach($pair in @(@(18362,'2.2648.1.0'),@(19041,'2.2648.101.0'))){
  [pscustomobject]@{PackageFamilyName=$script:family;PackageFullName=('5319275A.WhatsAppDesktop_'+$pair[1]+'_neutral_~_cv1g1gvanyjgm');Architectures=@('x64','arm64');PlatformDependencies=@(@{PlatformName='Windows.Desktop';MinVersion=([long]10 -shl 48)+([long]$pair[0] -shl 16)})}
 }
 $product=@{ProductId=$script:id;DisplaySkuAvailabilities=@(@{Sku=@{Properties=@{Packages=$packages}}})}
 if ([string](Select-GSWhatsAppVersion $product x64 18362) -ne '2.2648.1.0' -or [string](Select-GSWhatsAppVersion $product x64 26100) -ne '2.2648.101.0'){throw 'Windows build targeting failed'}
 if ((Select-GSWhatsAppVersion $product x86 26100) -or (Select-GSWhatsAppVersion $product x64 17763)){throw 'Unsupported platform selected'}
 if ((Get-GSStorePublisherId $script:publisher) -ne 'cv1g1gvanyjgm'){throw 'Wrong WhatsApp publisher'}
 $script:block=1
 Assert-PackageFailure StorePolicyBlocked {Invoke-SelectedPackage}
 if ($script:downloads){throw 'Policy bypassed'}
 $script:block=0
 $script:trusted=$false
 Assert-PackageFailure SignatureInvalid {Invoke-SelectedPackage}
 $script:trusted=$true
 $script:arch='arm64'
 Assert-PackageFailure StoreDownloadUnavailable {Invoke-SelectedPackage}
 $script:arch='x64';$script:wrongFamily=$true
 Assert-PackageFailure StoreDownloadUnavailable {Invoke-SelectedPackage}
 $script:wrongFamily=$false
 if ($script:deployments){throw 'Rejected package reached deployment'}
 if ((Invoke-SelectedPackage).Status -ne 'InstalledVerified'){throw 'Failed first registration'}
 if ((Invoke-SelectedPackage).Status -ne 'AlreadyCurrent' -or $script:deployments -ne 1){throw 'Reinstalled same package'}
 $script:published=[version]$script:payload
 $count=$script:downloads
 if ((Invoke-SelectedPackage).Status -ne 'AlreadyCurrent' -or $script:downloads -ne $count){throw 'Downloaded current version again'}
 $script:version='2.2600.0.0'
 $script:noChange=$true
 Assert-PackageFailure StoreVersionUnconfirmed {Invoke-SelectedPackage}
 $script:noChange=$false
 function Get-GSExactPackageStateFromWinget {throw 'No available version'}
 function Confirm-GSWingetPackage {}
 $state=Get-GSExactPackageState -Id $script:id -Source msstore
 if ($state.Status -ne 'StoreUpdateUnknown'){throw 'Missing source version reported as current'}
 $update=Invoke-GSPackageInstall -Id $script:id -Source msstore -Name WhatsApp -AgreementConsent $true
 if ($update.Status -ne 'UpdateVerified' -or $update.NewVersion -ne $script:payload -or $update.OldVersion -ne '2.2600.0.0'){throw 'Unknown version update failed'}
 $script:registration='Modified'
 Assert-PackageFailure StoreRegistrationInvalid {Invoke-SelectedPackage}
 $script:registration='Ok'
 $script:version=''
 function Ensure-GSStoreServicePrerequisites {}
 function Ensure-GSAgreementCapabilities {}
 function Get-GSProcessIntegrity {'fixture'}
 function Write-GSStoreDenialEvidence {}
 function Invoke-GSWingetPackageAction {throw (New-GSClassifiedException -Code StoreDeploymentAccessDenied -Message '0x80070005')}
 $result=Invoke-GSPackageInstall -Id $script:id -Source msstore -Name WhatsApp -AgreementConsent $true
 if($result.Status -ne 'InstalledVerified' -or $result.Data.Command -ne 'download+AppX'){throw 'Confirmed Store denial did not take signed fallback'}
 if(Test-Path -LiteralPath $script:lastPath){throw 'Working directory retained'}
 $before=[pscustomobject]@{InstalledVersion='24.01';AvailableVersion='26.05'}
 foreach($version in @('24.01','24.02','Unknown','23.00','26.05','26.06')){
  $after=[pscustomobject]@{InstalledVersion=$version;Status='Installed'}
  if ((Test-GSUpgradeResult $before $after) -ne ($version -in @('26.05','26.06'))){throw ('Incorrect upgrade result: '+$version)}
 }
 Write-Host 'PASS: signed-package route fixtures, package identity, architecture, dependency selection, version check, consented Store fallback, policy and cleanup.'
} finally {$env:PROCESSOR_ARCHITECTURE=$script:archBefore}

$need=[pscustomobject]@{Name='Example.Runtime.2';Publisher='CN=Test';MinVersion='2.1.0.0'}
$fw=[pscustomobject]@{Name=$need.Name;IsFramework=$true;Publisher=$need.Publisher;Status='Ok';Version='2.2.0.0';Architecture='x64'}
if(!(Test-GSFrameworkMatch $need $fw 'x64')){throw 'Compatible runtime rejected'}
if(Test-GSFrameworkMatch $need $fw 'x86'){throw 'Wrong architecture'}
$fw.Version='2.0.0.0'
if(Test-GSFrameworkMatch $need $fw 'x64'){throw 'Outdated framework accepted'}
$fw.Version='2.2.0.0';$fw.Publisher='CN=Other'
if(Test-GSFrameworkMatch $need $fw 'x64'){throw 'Wrong framework publisher'}
