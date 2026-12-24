[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
$project=Split-Path -Parent $PSScriptRoot
. (Join-Path $project 'GarantStore.Common.ps1')
. (Join-Path $project 'GarantStore.Deployment.ps1')

$script:storePolicies=[pscustomobject]@{RemoveWindowsStore=$null;DisableWindowsUpdateAccess=$null;DoNotConnectToWindowsUpdateInternetLocations=$null;SetDisableUXWUAccess=$null}
$script:serviceRows=@()
$script:mutationCount=0
function Write-GSProgress{}
function Write-GSLog{}
function Get-GSStoreServiceSnapshot{return @($script:serviceRows)}
function Get-GSStorePolicySnapshot{return $script:storePolicies}
function Get-GSDeliveryOptimizationConfig{return [pscustomobject]@{Available=$true;DownloadMode='CdnOnly'}}
function Set-Service{$script:mutationCount++}
function Start-Service{$script:mutationCount++}

function Assert-StoreError([string]$Expected,[scriptblock]$Action){
 $actual=''
 try{& $Action}catch{if($_.Exception.Message -match '^GSERR:([^:]+):'){$actual=$Matches[1]}else{throw}}
 if($actual -cne $Expected){throw ('Expected '+$Expected+', got '+$actual)}
}

$script:serviceRows=@(
 [pscustomobject]@{Name='wuauserv';State='Stopped';StartMode='Disabled'},
 [pscustomobject]@{Name='BITS';State='Stopped';StartMode='Manual'},
 [pscustomobject]@{Name='InstallService';State='Stopped';StartMode='Manual'},
 [pscustomobject]@{Name='ClipSVC';State='Stopped';StartMode='Manual'},
 [pscustomobject]@{Name='AppXSvc';State='Running';StartMode='Manual'},
 [pscustomobject]@{Name='DoSvc';State='Stopped';StartMode='Manual'}
)
$script:storePolicies.DisableWindowsUpdateAccess=1
Assert-StoreError 'StorePolicyBlocked' {Ensure-GSStoreServicePrerequisites -DeploymentReportedDisabled -AllowServiceChanges:$true}
if($script:mutationCount -ne 0){throw 'Windows Update policy was bypassed by mutating services.'}
$policyResult=ConvertFrom-GSException (New-GSClassifiedException -Code 'StorePolicyBlocked' -Message 'DisableWindowsUpdateAccess=1')
$expectedPolicyText=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('0L/QvtC70LjRgtC40LrQvtC5IFdpbmRvd3M='))
$expectedFallbackText=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('V2hhdHNBcHAgV2Vi'))
if($policyResult.Status -ne 'BlockedByPolicy' -or $policyResult.UserMessage -notlike ('*'+$expectedPolicyText+'*') -or $policyResult.UserMessage -notlike ('*'+$expectedFallbackText+'*')){throw 'Store policy block does not provide a safe, actionable user message.'}
$result=New-GSResult -Success $false -Status $policyResult.Status -ErrorCode $policyResult.Code -Message $policyResult.UserMessage -TechnicalMessage $policyResult.TechnicalMessage -PackageId '9NKSQGP7F2NH' -Source 'msstore'
if($result.PackageId -ne '9NKSQGP7F2NH' -or $result.Source -ne 'msstore'){throw 'A blocked Store install lost the exact package identity or source in its diagnostic result.'}
$repairSource=Get-Content -LiteralPath (Join-Path $project 'DriverEngine\WindowsUpdateRepair.ps1') -Raw -Encoding UTF8
$policyCheck=$repairSource.IndexOf('DisableWindowsUpdateAccess')
$serviceMutation=$repairSource.IndexOf("Set-Service -Name `$name")
if($policyCheck -lt 0 -or $serviceMutation -lt 0 -or $policyCheck -gt $serviceMutation -or $repairSource -notmatch 'DisableWindowsUpdateAccess=1'){throw 'The explicit Windows Update repair action does not stop before service changes when the admin policy blocks access.'}

$script:storePolicies.DisableWindowsUpdateAccess=$null
# Native installation gets the first attempt even on a disabled WU configuration.
Ensure-GSStoreServicePrerequisites
Assert-StoreError 'StoreServiceConsentRequired' {Ensure-GSStoreServicePrerequisites -DeploymentReportedDisabled}
$script:serviceRows[0].StartMode='Manual'
Ensure-GSStoreServicePrerequisites
Assert-StoreError 'StoreServiceDisabled' {Ensure-GSStoreServicePrerequisites -DeploymentReportedDisabled}
if($script:mutationCount -ne 0){throw 'Services changed before explicit user consent.'}

Write-Host 'Store service policy and explicit-consent gate passed.'

# Exercise the product pipeline through its OS boundaries. Only WinGet, SCM
# and installed-package queries are fixtures here.
. (Join-Path $project 'GarantStore.Store.ps1')
function Confirm-GSWingetPackage {}
function Test-GSWingetOption { return $false }
function Clear-GSInventoryCache {}
function Ensure-GSAgreementCapabilities {}
function Get-GSProcessIntegrity { 'fixture' }
function Get-GSExactPackageState {
 param($Id,$Source,$AcceptAgreements,[switch]$PresenceOnly)
 if($Id -ne '9NKSQGP7F2NH' -or $Source -ne 'msstore'){throw 'Package identity changed'}
 $status=if($PresenceOnly){'Installed'}else{'NotInstalled'}
 [pscustomobject]@{Status=$status;InstalledVersion='';AvailableVersion='';StateOrigin='fixture'}
}
function Invoke-GSWingetPackageAction {
 $script:actions++
 if($script:denial){throw (New-GSClassifiedException -Code $script:denial -Message '0x80070005')}
 if($script:return1058){throw (New-GSClassifiedException -Code StoreServiceDisabled -Message '1058')}
 [pscustomobject]@{ElapsedSeconds=1;Telemetry=$null}
}
function Invoke-GSElevatedServiceHelper {
 param([string[]]$Names)
 if(($Names -join ',') -ne $script:expectedServices){throw ('Unexpected services: '+($Names -join ','))}
 $script:repairs++
 foreach($r in $script:serviceRows){if($r.Name -in $Names){$r.StartMode='Manual'}}
 [pscustomobject]@{Changed=$Names;Errors=@()}
}
$script:denial='';$script:expectedServices='wuauserv';$script:actions=0;$script:repairs=0;$script:return1058=$false
$arguments=@{Name='WhatsApp';Id='9NKSQGP7F2NH';AgreementConsent=$true}
foreach($mode in @('Auto','Manual','Disabled')){
 $script:serviceRows[0].StartMode=$mode
 $outcome=Invoke-GSStorePackagePipeline @arguments
 if($outcome.Outcome -ne 'InstalledVerified' -or $script:repairs){throw 'Successful native installation triggered service changes'}
}
$script:return1058=$true
Assert-StoreError 'StoreServiceConsentRequired' {Invoke-GSStorePackagePipeline @arguments}
if($script:actions -ne 4 -or $script:repairs){throw 'Consent was not requested after the native 1058'}
$script:GSApprovedStoreServices=@('wuauserv');$script:return1058=$false
$outcome=Invoke-GSStorePackagePipeline @arguments -AllowServiceChanges $true
if($outcome.Outcome -ne 'InstalledVerified' -or $script:repairs -ne 1 -or $script:actions -ne 5){throw 'Consented retry did not confirm the selected application'}
Write-Host 'Store service pipeline fixtures passed: native install, disabled service, consent, targeted repair and registration.'

# TANSHI: Store acquired entitlement, deployment returned 0x80070005.
$script:denial='StoreDeploymentAccessDenied'
$script:serviceRows[0].StartMode='Disabled'
$script:serviceRows[5].StartMode='Disabled'
$script:serviceRows[1].StartMode='Auto'
$script:serviceRows[1].State='Running'
$script:eventLog=@()
function Write-GSLog {param($Message,$Level) $script:eventLog+=@($Message)}
function Get-WinEvent {
 [pscustomobject]@{Id=12;TimeCreated=Get-Date}|Add-Member -MemberType ScriptMethod -Name ToXml -Value {'<Event>9NKSQGP7F2NH confidential-account 0x80070005</Event>'} -PassThru
}
try{Invoke-GSStorePackagePipeline @arguments;throw 'Unexpected success'}catch{
 if($_.Exception.Message -ne 'GSERR:StoreDownloadRepairConsentRequired:wuauserv, DoSvc'){throw}
}
if($script:repairs -ne 1 -or $script:actions -ne 6){throw 'Service changes or repeated deployment before consent'}
if(($script:eventLog -join ' ') -match 'confidential-account' -or -not ($script:eventLog -like '*productMatch=True*0x80070005*')){throw 'Event summary lost correlation or disclosed raw event data'}
$script:storePolicies.DisableWindowsUpdateAccess=1
Assert-StoreError 'StorePolicyBlocked' {Invoke-GSStorePackagePipeline @arguments}
$script:storePolicies.DisableWindowsUpdateAccess=$null
$script:denial='StoreAccessDenied'
Assert-StoreError 'StoreAccessDenied' {Invoke-GSStorePackagePipeline @arguments}
$script:denial='StoreEntitlementAndDeploymentFailed'
Assert-StoreError 'StoreEntitlementAndDeploymentFailed' {Invoke-GSStorePackagePipeline @arguments}
$script:denial='StoreDeploymentAccessDenied'
$script:GSApprovedStoreServices=@('wuauserv','DoSvc')
$script:expectedServices='wuauserv,DoSvc'
$script:serviceRows[2].StartMode='Disabled'
Assert-StoreError 'StoreDeploymentAccessDenied' {Invoke-GSStorePackagePipeline @arguments -AllowServiceChanges $true}
if($script:repairs -ne 2 -or $script:serviceRows[2].StartMode -ne 'Disabled'){throw 'Repeat denial triggered more repairs or changed another service'}
Assert-StoreError 'StoreDeploymentAccessDenied' {Invoke-GSStorePackagePipeline @arguments}
$script:denial=''
$script:serviceRows[0].StartMode='Disabled';$script:serviceRows[5].StartMode='Disabled'
$installed=Invoke-GSStorePackagePipeline @arguments -AllowServiceChanges $true
if($installed.Outcome -ne 'InstalledVerified' -or $script:repairs -ne 3){throw 'Repaired pipeline never reached registration verification'}
Write-Host 'TANSHI regression passed: classified error, named consent, policy, verified retry, repeated denial, redacted event evidence.'
