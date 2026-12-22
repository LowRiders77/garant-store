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
 New-Item -ItemType Directory -Path $work|Out-Null
 # This test is also available on Server, independently of client installation.
 $ui=[Management.Automation.Language.Parser]::ParseFile((Join-Path $project 'GarantStore.Next.ps1'),[ref]$null,[ref]$null)
 $definition=$ui.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Get-GSStoreHandoff'},$true)
 . ([scriptblock]::Create($definition.Extent.Text))
 $link=Get-GSStoreHandoff '9NKSQGP7F2NH'
 if($link.Uri -cne 'https://get.microsoft.com/installer/download/9NKSQGP7F2NH' -or (Get-GSStoreHandoff '9NF8H0H7WMLT').Uri -notlike 'ms-windows-store://*'){throw 'Store handoff changed product or source'}
 $file=Join-Path $work 'WhatsApp Installer.exe'
 Invoke-WebRequest -UseBasicParsing -Uri $link.Uri -OutFile $file -TimeoutSec 45
 $signature=Get-AuthenticodeSignature -LiteralPath $file
 if($signature.Status -ne 'Valid' -or $signature.SignerCertificate.GetNameInfo('SimpleName',$false) -ne 'Microsoft Corporation'){throw ('Invalid official WhatsApp bootstrapper signature: '+$signature.Status)}
 $record.BootstrapperSHA256=(Get-FileHash $file -Algorithm SHA256).Hash
 Write-Host ('Microsoft bootstrapper Authenticode passed; SHA256='+$record.BootstrapperSHA256)
 if($os.ProductType -ne 1 -or [int]$os.BuildNumber -lt 18362){$record.Evidence='A Windows 10/11 client with Microsoft Store is required';return}
 if(-not $DisposableClient){$record.Evidence='Client is not designated for disposable installations';return}
 if(Get-AppxPackage -Name '5319275A.WhatsAppDesktop'){$record.Evidence='WhatsApp was already registered before installation';return}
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
