[CmdletBinding()]
param([Parameter(Mandatory=$true)][string]$EvidencePath,[switch]$DisposableClient)
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
$os=Get-CimInstance Win32_OperatingSystem -OperationTimeoutSec 10
$record=[ordered]@{Scenario='whatsapp-client';Result='unavailable';OS=[string]$os.Caption;Build=[string]$os.BuildNumber;Evidence='';Services=@();Defender=$null}
$project=Split-Path -Parent $PSScriptRoot
$work=Join-Path $env:TEMP ('gs-whatsapp-'+[guid]::NewGuid().ToString('N'))
function Invoke-ClientCore($Request){
 $resultFile=Join-Path $work ([guid]::NewGuid().ToString('N')+'.json')
 $Request.ResultFile=$resultFile
 $requestFile=Join-Path $work 'request.json'
 $Request|ConvertTo-Json|Set-Content -LiteralPath $requestFile -Encoding UTF8
 $exe=Join-Path $PSHOME 'powershell.exe'
 $core=Join-Path $project 'GarantStore.Core.ps1'
 $log=Join-Path $work 'core.log'
 $p=Start-Process $exe -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "'+$core+'" -RequestFile "'+$requestFile+'" -OutputFile "'+$log+'"') -PassThru
 try{
  if(-not $p.WaitForExit(600000)){& "$env:SystemRoot\System32\taskkill.exe" /PID $p.Id /T /F | Out-Null;throw 'Timed out waiting for Core'}
  $result=Get-Content -Raw -Encoding UTF8 -LiteralPath $resultFile|ConvertFrom-Json
  if(-not $result.Success){throw ([string]$result.ErrorCode+' '+[string]$result.TechnicalMessage)}
  return $result
 }finally{$p.Dispose()}
}
try{
 if($os.ProductType -ne 1 -or [int]$os.BuildNumber -lt 22000){$record.Evidence='A Windows 11 client with Microsoft Store is required';return}
 if(-not $DisposableClient){$record.Evidence='Client is not designated for disposable installations';return}
 if(Get-AppxPackage -Name '5319275A.WhatsAppDesktop'){$record.Evidence='WhatsApp was already registered before installation';return}
 New-Item -ItemType Directory -Path $work|Out-Null
 $record.Services=@(Get-Service wuauserv,BITS,InstallService,ClipSVC,AppXSvc,DoSvc|Select-Object Name,@{n='State';e={[string]$_.Status}},@{n='StartType';e={[string]$_.StartType}})
 try{$record.Defender=(Get-MpComputerStatus).RealTimeProtectionEnabled}catch{}
 [void](Invoke-ClientCore @{Action='prepare'})
 $request=@{Action='install';Id='9NKSQGP7F2NH';Name='WhatsApp';Source='msstore';AgreementConsent=$true}
 $install=Invoke-ClientCore $request
 $app=Get-AppxPackage -Name '5319275A.WhatsAppDesktop'|Where-Object{$_.PackageFamilyName -eq '5319275A.WhatsAppDesktop_cv1g1gvanyjgm'}
 if($install.Status -ne 'InstalledVerified' -or -not $app){throw 'Fresh installation was not confirmed by package family'}
 $restart=Invoke-ClientCore $request
 if($restart.Status -notin @('AlreadyCurrent','StoreUpdateUnknown','UpdateVerified')){throw 'Fresh Core failed to detect the installed application'}
 $record.Result='passed';$record.Evidence='Registration and restart verified, version '+[string]$app.Version
}catch{$record.Result='failed';$record.Evidence=$_.Exception.Message;throw}
finally{
 $record|ConvertTo-Json -Depth 4|Set-Content -LiteralPath $EvidencePath -Encoding UTF8
 Write-Host ('WhatsApp client integration: '+$record.Result+' - '+$record.Evidence)
 if(Test-Path -LiteralPath $work){Remove-Item -LiteralPath $work -Recurse -Force}
}
