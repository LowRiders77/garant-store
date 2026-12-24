Set-StrictMode -Version Latest

function Get-WindowsDriverUpdateMetadata($Update) {
 $metadata=[ordered]@{manufacturer='';model='';hardwareId='';date='';provider='';class=''}
 try{$metadata.manufacturer=[string]$Update.DriverManufacturer}catch{}
 try{$metadata.model=[string]$Update.DriverModel}catch{}
 try{$metadata.hardwareId=[string]$Update.DriverHardwareID}catch{}
 try{$value=[datetime]$Update.DriverVerDate;if($value -gt [datetime]::MinValue){$metadata.date=$value.ToString('yyyy-MM-dd')}}catch{}
 try{$metadata.provider=[string]$Update.DriverProvider}catch{}
 try{$metadata.class=[string]$Update.DriverClass}catch{}
 return [pscustomobject]$metadata
}

function Get-GSWuaComparableHardwareIds($Values) {
 $ids=New-Object System.Collections.Generic.HashSet[string] ([System.StringComparer]::OrdinalIgnoreCase)
 foreach($value in @($Values)) {
  foreach($candidate in ([string]$value -split '[,;\r\n]')) {
   $normalized=$candidate.Trim()
   if(-not $normalized){continue}
   [void]$ids.Add($normalized)
   if(Get-Command Get-NormalIds -ErrorAction SilentlyContinue) {
    $device=[pscustomobject]@{hardwareIds=@($normalized)}
    foreach($expanded in @(Get-NormalIds $device)){if($expanded){[void]$ids.Add([string]$expanded)}}
   }
  }
 }
 return ,$ids
}

function Get-GSWuaInstallOutcome([int]$ResultCode,[int]$HResult){
 # Result 3 requires verification. 0x80070103 means Windows kept an equal or
 # better driver that is already installed: nothing to do, not a failure.
 if($ResultCode -eq 2 -and $HResult -eq 0){return 'Installed'}
 if($HResult -eq -2147024637){return 'NotNeeded'}
 if($HResult -eq -2145124330){return 'PendingRebootOrBusy'}
 if($ResultCode -eq 3){return 'NeedsVerification'}
 return 'Failed'
}
function Format-GSHResult([int]$HResult){return ('0x{0:X8}' -f $HResult)}

function Get-GSWuaErrorExplanation([int]$HResult){
 if($HResult -eq -2145124330){return 'Windows Update не разрешает новую установку: уже выполняется другая установка или Windows ожидает обязательную перезагрузку (0x80240016). Завершите текущую установку и перезагрузите компьютер; автоматический сброс компонентов не выполняется.'}
 return ('Windows Update вернул '+(Format-GSHResult $HResult)+'.')
}

function Get-GSPendingRebootReasons{
 $reasons=New-Object System.Collections.Generic.List[string]
 foreach($path in @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending','HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')){
  if(Test-Path -LiteralPath $path){$reasons.Add($path)}
 }
 try{
  $session=Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name PendingFileRenameOperations -ErrorAction Stop
  if(@($session.PendingFileRenameOperations).Count){$reasons.Add('PendingFileRenameOperations')}
 }catch{}
 try{
  $volatile=Get-ItemPropertyValue -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Updates' -Name UpdateExeVolatile -ErrorAction Stop
  if([int]$volatile -ne 0){$reasons.Add('UpdateExeVolatile='+[int]$volatile)}
 }catch{}
 return @($reasons.ToArray())
}

function Get-GSWuaInstallPreflight($PendingReasons,[int]$SelectionCount){
 $pending=@($PendingReasons|Where-Object{$_})
 if($pending.Count -eq 0){return [pscustomobject]@{CanInstall=$true;NeedReboot=$false;Deferred=0;Phase='Готово';Message=''}}
 $message='Перед установкой драйверов Windows Update требуется перезагрузка. Признаки: '+($pending -join ', ')+'. После перезагрузки снова выполните сканирование и установку. Garant-ПО не сбрасывает компоненты Windows Update и не повторяет установку бесконечно.'
 return [pscustomobject]@{CanInstall=$false;NeedReboot=$true;Deferred=$SelectionCount;Phase='Ожидается перезагрузка';Message=$message}
}

function Get-GSRemainingDriverOutcome([int]$RemainingCount,[bool]$NeedReboot){
 if($RemainingCount -le 0){return 'InstalledVerified'}
 if($NeedReboot){return 'PendingReboot'}
 return 'Failed'
}

function Get-MatchedWindowsDriverUpdateIds($Devices,$Updates) {
 $matched=New-Object System.Collections.Generic.List[string]
 foreach($device in @($Devices)){
  $deviceIds=@()
  $hardwareProperty=$device.PSObject.Properties['hardwareIds'];$hwidProperty=$device.PSObject.Properties['hwid']
  if($hardwareProperty){$deviceIds+=@($hardwareProperty.Value)}
  if($hwidProperty){$deviceIds+=@($hwidProperty.Value)}
  $hardware=Get-GSWuaComparableHardwareIds $deviceIds
  if($hardware.Count -eq 0){continue}
  $amdDisplay=($deviceIds -match '^PCI\\VEN_1002&DEV_' -and (Test-GSAmdDisplay $device))
  $amdHits=@()
  foreach($update in @($Updates)){
   if($update.PSObject.Properties['canSelect'] -and !$update.canSelect){continue}
   $updateHardwareProperty=$update.PSObject.Properties['driverHardwareId']
   $candidateId=if($updateHardwareProperty){[string]$updateHardwareProperty.Value}else{''}
   if(-not $candidateId){continue}
   # Never reduce a candidate's own SUBSYS or REV to a generic PCI ID.
   if($candidateId -match '^PCI\\.*&(SUBSYS|REV)_' -and $hardware -notcontains $candidateId){continue}
   if($amdDisplay){
    if(!$update.PSObject.Properties['driverClass'] -or $update.driverClass -notin @('Display','Display adapters')){continue}
    if($candidateId -notmatch '^PCI\\VEN_1002&DEV_[0-9A-F]{4}&SUBSYS_[0-9A-F]{8}(&REV_[0-9A-F]{2})?$'){continue}
    if($deviceIds -contains $candidateId){$amdHits+=@([string]$update.instanceId)}
    continue
   }
   $updateHardware=Get-GSWuaComparableHardwareIds @($candidateId)
   $isMatched=$false
   foreach($id in $updateHardware){if($hardware.Contains($id)){$isMatched=$true;break}}
   $instanceProperty=$update.PSObject.Properties['instanceId']
   $instanceId=if($instanceProperty){[string]$instanceProperty.Value}else{''}
   if($isMatched -and $instanceId -and -not $matched.Contains($instanceId)){$matched.Add($instanceId)}
  }
  $distinct=@($amdHits|Sort-Object -Unique)
  if($distinct.Count -eq 1 -and !$matched.Contains($distinct[0])){$matched.Add($distinct[0])}
 }
 return @($matched.ToArray())
}


function Export-GSWuaUpdateContent($Update,[string]$Destination) {
 if(-not [bool]$Update.IsDownloaded){throw 'Windows Update не подтвердил завершение загрузки пакета.'}
 New-Item -ItemType Directory -Path $Destination -Force|Out-Null
 $Update.CopyFromCache($Destination,$false)
 $files=@(Get-ChildItem -LiteralPath $Destination -File -Recurse -ErrorAction Stop)
 if($files.Count -eq 0){throw 'Windows Update не экспортировал файлы пакета в папку драйверов.'}
 return $files
}

function Invoke-GSWuaDriverSearch($Searcher) {
 try{return $Searcher.Search("IsInstalled=0 and Type='Driver' and IsHidden=0")}catch{
  $hresult=('{0:X8}' -f ([long]$_.Exception.HResult -band 0xFFFFFFFFL))
  throw ('Windows Update не выполнил поиск драйверов (HRESULT 0x'+$hresult+'): '+$_.Exception.Message)
 }
}

function Get-WindowsDriverUpdates {
 param([scriptblock]$StatusCallback=$null,[scriptblock]$LogCallback=$null)
 if($StatusCallback){& $StatusCallback 'Поиск обновлений' 'Проверяем применимые обновления драйверов через Windows Update.'}
 if($LogCallback){& $LogCallback 'Запущен поиск применимых обновлений типа Driver.'}
 try{
  $wuService=Get-CimInstance -ClassName Win32_Service -Filter "Name='wuauserv'" -ErrorAction Stop
  if($wuService.StartMode -eq 'Disabled'){throw 'Служба Windows Update (wuauserv) отключена. Включите её в службах Windows или используйте источник производителя/DriverPack.'}
 }catch{
  if($_.Exception.Message -like '*wuauserv*'){throw}
  if($LogCallback){& $LogCallback ('Не удалось проверить состояние службы Windows Update: '+$_.Exception.Message)}
 }
 $session=New-Object -ComObject Microsoft.Update.Session
 $session.ClientApplicationID='Garant Store'
 $searcher=$session.CreateUpdateSearcher()
 try{$result=Invoke-GSWuaDriverSearch $searcher}catch{if($LogCallback){& $LogCallback $_.Exception.Message};throw}
 $items=New-Object System.Collections.ArrayList
 for($i=0;$i -lt $result.Updates.Count;$i++){
  [void]$items.Add((ConvertTo-GSWuaDriverRow $result.Updates.Item($i)))
 }
 return @($items.ToArray())
}

function ConvertTo-GSWuaDriverRow($Update) {
 $identity=$update.Identity
  $id=[string]$identity.UpdateID+'|'+[string]$identity.RevisionNumber
  $title=[string]$update.Title
  $metadata=Get-WindowsDriverUpdateMetadata $update
  $manufacturer=$metadata.manufacturer;$model=$metadata.model;$hardware=$metadata.hardwareId;$date=$metadata.date
  $eulaAccepted=$false
  try{$eulaAccepted=[bool]$update.EulaAccepted}catch{}
  $selectable=($eulaAccepted -and -not [string]::IsNullOrWhiteSpace($hardware) -and $metadata.class -notmatch '(?i)firmware' -and $title -notmatch '(?i)\b(BIOS|UEFI|Firmware)\b')
  $detail=@($manufacturer,$model,$(if($date){'Дата драйвера '+$date}),$(if($hardware){'Hardware ID '+$hardware}))|Where-Object{![string]::IsNullOrWhiteSpace([string]$_)}
  return [pscustomobject]@{instanceId=$id;name=$title;hwid=($detail -join ' · ');kind='Update';reason=$(if($selectable){'Применимое предложение Windows Update; установка после подтверждения.'}elseif(-not $eulaAccepted){'Сначала примите условия этого обновления в Центре обновления Windows.'}else{'Автоматическая установка заблокирована: прошивка или недостаточно сведений об оборудовании.'});driverDate=$date;driverManufacturer=$manufacturer;driverModel=$model;driverHardwareId=$hardware;driverProvider=$metadata.provider;driverClass=$metadata.class;eulaAccepted=$eulaAccepted;source='Windows Update';canSelect=$selectable;Selected=$false}
}
