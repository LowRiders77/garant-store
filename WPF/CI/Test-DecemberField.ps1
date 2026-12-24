[CmdletBinding()]
param([string]$ArchiveDirectory)
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
$project=Split-Path -Parent $PSScriptRoot
. (Join-Path $project 'DriverEngine/DriverSafety.ps1')
. (Join-Path $project 'DriverEngine/Catalog.ps1')
. (Join-Path $project 'GarantStore.Winget.ps1')
$board=[pscustomobject]@{Product='MAG B650 TOMAHAWK WIFI (MS-7D75)';Manufacturer='Micro-Star International Co., Ltd.'}
$temp=Join-Path ([IO.Path]::GetTempPath()) ('gs-msi-radio-'+[guid]::NewGuid().ToString('N'))
[void](New-Item $temp -ItemType Directory)
try{
 $cases=@(
  @{name='WLAN';id='PCI\VEN_14C3&DEV_0616&SUBSYS_061614C3';category='';inf='mtkwl6ex.inf'},
  @{name='Bluetooth';id='USB\VID_0E8D&PID_0616&MI_00';category='Bluetooth';inf='mtkbtfilter.inf'}
 )
 foreach($case in $cases){
  $device=[pscustomobject]@{hardwareIds=@($case.id);compatibleIds=@();instanceId=$case.id;name=$case.name;category=$case.category;hwid=$case.id}
  $package=Get-GSMsiRadioPackage $device $board AMD64 26100
  if(!$package -or $package.ids[0] -ne $case.id){throw ('Missing OEM match: '+$case.name)}
  if((Get-GSMsiRadioPackage $device $board ARM64 26100) -or (Get-GSMsiRadioPackage $device $board AMD64 19041)){throw 'OEM package offered outside tested platform'}
  if(Get-GSMsiRadioPackage $device ([pscustomobject]@{Manufacturer='MSI';Product='MS-7C95'}) AMD64 26100){throw 'OEM package offered for a different motherboard'}
  $leaf=([uri]$package.url).Segments[-1]
  if($ArchiveDirectory){$archive=Join-Path $ArchiveDirectory $leaf}
  else{
   $archive=Join-Path $temp $leaf
   Invoke-WebRequest -UseBasicParsing -Uri $package.url -OutFile $archive -TimeoutSec 60
  }
  if(!(Test-GSPackageDigest $archive $package)){throw ('Unexpected OEM package SHA-256: '+$leaf)}
  $folder=Join-Path $temp $case.name
  $null=Expand-GSSafeArchive $archive $folder
  $models=@(Get-ChildItem $folder -Filter '*.inf' -Recurse | ForEach-Object{Get-GSInfModel $_.FullName x64 26100})
  $match=Select-GSInfForDevice -Device $device -Models $models -PackageName $leaf
  if(!$match.Model -or (Split-Path $match.Model.Path -Leaf) -ne $case.inf -or $match.MatchedId -ne $case.id){throw ('Production INF selection rejected '+$case.name+': '+$match.Reason)}
  if($env:OS -eq 'Windows_NT'){
   $trust=Test-GSInfPackageTrust $match.Model
   if(!$trust.Trusted){throw ('Windows did not verify OEM catalog: '+$trust.Reason)}
   Write-Host ('Windows catalog signer: '+$trust.Signer)
  }
  Write-Host ($leaf+' => '+$case.inf+'; '+$match.MatchedId+'; '+$package.version)
 }
 $wrong=[pscustomobject]@{hardwareIds=@('ACPI\MBAD0002');compatibleIds=@($cases[0].id)}
 if(Get-GSMsiRadioPackage $wrong $board AMD64 26100){throw 'Accepted an unrelated component'}
 $id='9NKSQGP7F2NH'
 foreach($test in @(@{line='Get entitlement succeeded.';code='StoreDeploymentAccessDenied'},@{line='Get entitlement failed. Network error.';code='StoreEntitlementAndDeploymentFailed'})){
  $native=@(('Getting entitlement for ProductId: '+$id),$test.line,('MSStore install failed. ProductId: '+$id+' HResult: 0x80070005')) -join [Environment]::NewLine
  if((Get-GSStoreDenialCode $id $native) -ne $test.code){throw 'Incorrect Store failure stage'}
  if((Get-GSStoreDenialCode '9NF8H0H7WMLT' $native) -ne 'StoreAccessDenied'){throw 'Attributed another Store operation to this product'}
 }
 Write-Host 'December field regression passed.'
}finally{Remove-Item -LiteralPath $temp -Recurse -Force}
