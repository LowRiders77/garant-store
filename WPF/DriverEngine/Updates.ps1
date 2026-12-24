[CmdletBinding()]
param([ValidateSet('scan','install','download','fallback','fallback-download')][string]$Mode='scan')
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'Core.ps1')
. (Join-Path $PSScriptRoot 'UpdateCatalog.ps1')

$script:UpdateTask=[ordered]@{action=$(if($Mode -eq 'scan'){'update-scan'}elseif($Mode -eq 'download'){'update-download'}else{'update-install'});scanned=$false;running=$true;phase='Подготовка';message='Подготовка поиска обновлений Windows';percent=-1;total=0;remaining=0;finished=0;downloaded=0;errors=0;deferred=0;needReboot=$false;started=(Get-Date).ToString('o');finishedAt='';lastError=''}
function Update-Status([string]$Phase,[string]$Message){
 $script:UpdateTask.phase=$Phase;$script:UpdateTask.message=$Message
 Save-JsonFile $script:StatusFile $script:UpdateTask
}
function Update-Log([string]$Message){
 $line='['+(Get-Date -Format 'HH:mm:ss')+'] [Windows Update] '+$Message
 Add-Content -LiteralPath $script:LatestLog -Value $line -Encoding UTF8
 Write-Host $line
}
function Set-GSWuaDeferred([int]$Count){
 $script:UpdateTask.deferred=$Count
 $pending=@(Get-GSPendingRebootReasons)
 try{if((New-Object -ComObject Microsoft.Update.SystemInfo).RebootRequired){$pending+='WUA'}}catch{}
 if($pending.Count){$script:UpdateTask.needReboot=$true}
 $phase=if($script:UpdateTask.needReboot){'Ожидается перезагрузка'}else{'Установка отложена'}
 $message=Get-GSWuaErrorExplanation -2145124330
 Update-Log $message
 Update-Status $phase $message
}
function Test-UpdateCancelled {
 if(Test-Path -LiteralPath (Join-Path $script:StateDir 'cancel.flag')){throw [System.OperationCanceledException]::new('Операция остановлена пользователем')}
}
try{
 [IO.File]::WriteAllText($script:LatestLog,"Garant-PO Windows Update | $(Get-Date) | Mode: $Mode`r`n",[Text.UTF8Encoding]::new($false))
 Test-UpdateCancelled
 if($Mode -eq 'scan'){
  $updates=@(Get-WindowsDriverUpdates -StatusCallback {param($p,$m) Update-Status $p $m} -LogCallback {param($m) Update-Log $m})
  Save-JsonFile $script:DeviceFile $updates
  $script:UpdateTask.scanned=$true;$script:UpdateTask.total=$updates.Count;$script:UpdateTask.remaining=$updates.Count;$script:UpdateTask.percent=100
  if($updates.Count){Update-Status 'Готово' ('Windows Update предлагает обновления драйверов: '+$updates.Count)}
  else{Update-Status 'Готово' 'Windows Update не предлагает обновлений драйверов для этого устройства.'}
  Update-Log ('Найдено предложений Windows Update: '+$updates.Count)
 }else{
  $selection=@(Load-JsonFile (Join-Path $script:StateDir 'selection.json') @()|ForEach-Object{[string]$_})
  $excludedUpdates=@()
  if($Mode -in @('fallback','fallback-download')){
   $excludedUpdates=@($selection|Where-Object{$_ -match '^skip-update:'}|ForEach-Object{$_.Substring(12)})
   $selection=@($selection|Where-Object{$_ -notmatch '^skip-update:'})
  }
  if($selection.Count -eq 0){throw 'Не выбраны обновления для установки'}
  if($Mode -in @('install','fallback')){
   $preflight=Get-GSWuaInstallPreflight (Get-GSPendingRebootReasons) $selection.Count
   if(-not $preflight.CanInstall){
    $script:UpdateTask.needReboot=[bool]$preflight.NeedReboot
    $script:UpdateTask.deferred=[int]$preflight.Deferred
    Update-Log ([string]$preflight.Message)
    Update-Status ([string]$preflight.Phase) ([string]$preflight.Message)
    return
   }
  }
  Test-UpdateCancelled
  $session=New-Object -ComObject Microsoft.Update.Session;$session.ClientApplicationID='Garant Store'
  $searcher=$session.CreateUpdateSearcher();$available=(Invoke-GSWuaDriverSearch $searcher).Updates
  if($Mode -in @('fallback','fallback-download')){
   $remainingDevices=@(Load-JsonFile $script:DeviceFile @()|Where-Object{
    $p=if($null -ne $_){$_.PSObject.Properties['instanceId']}else{$null}
    $p -and $selection -contains [string]$p.Value
   })
   $availableRows=@(for($i=0;$i -lt $available.Count;$i++){ConvertTo-GSWuaDriverRow $available.Item($i)})
   $selection=@(Get-MatchedWindowsDriverUpdateIds $remainingDevices $availableRows | Where-Object {$excludedUpdates -notcontains $_})
   Update-Log ('Свежий резервный поиск: проблемных устройств '+$remainingDevices.Count+'; совпадающих предложений Windows Update '+$selection.Count)
   if($Mode -eq 'fallback-download'){
    $Mode='download'
    if(!$selection.Count){throw 'AMD: нет однозначного пакета Display с подходящим SUBSYS для скачивания. Выберите предложение Windows Update вручную или используйте подписанный OEM INF.'}
   }
   if($selection.Count -eq 0){
    $script:UpdateTask.scanned=$true;$script:UpdateTask.percent=100
    Update-Status 'Готово' 'Для оставшихся устройств Windows Update не предложил применимых драйверов.'
    return
   }
  }
  $collection=New-Object -ComObject Microsoft.Update.UpdateColl
  $chosen=New-Object System.Collections.ArrayList
  for($i=0;$i -lt $available.Count;$i++){
   $update=$available.Item($i);$id=[string]$update.Identity.UpdateID+'|'+[string]$update.Identity.RevisionNumber
   if($selection -contains $id){
    if(-not [bool]$update.EulaAccepted){throw ('Для обновления требуется принять лицензионные условия Windows Update: '+[string]$update.Title+'. Откройте Параметры Windows → Центр обновления Windows и проверьте предложение там.')}
    if(!(ConvertTo-GSWuaDriverRow $update).canSelect){throw 'Предложение не прошло повторную проверку безопасности Windows Update.'}
    [void]$collection.Add($update);[void]$chosen.Add($update)
   }
  }
  if($collection.Count -eq 0){throw 'Выбранные обновления больше не предлагаются Windows Update. Выполните поиск заново.'}
  Test-UpdateCancelled
  $script:UpdateTask.total=$collection.Count;$script:UpdateTask.remaining=$collection.Count
  Update-Status 'Скачивание обновлений' ('Загружаем выбранные обновления: '+$collection.Count)
  Update-Log ('Выбрано обновлений: '+$collection.Count)
  $downloader=$session.CreateUpdateDownloader();$downloader.Updates=$collection
  try{$downloadResult=$downloader.Download()}catch{
   $hr=[int]$_.Exception.HResult
   if($hr -eq -2145124330){Set-GSWuaDeferred $collection.Count;return}
   throw
  }
  if([int]$downloadResult.ResultCode -notin @(2,3)){throw ('Windows Update не смог скачать выбранные драйверы. Код результата: '+[int]$downloadResult.ResultCode)}
  if($Mode -eq 'download'){
   $exported=0;$exportFailures=New-Object System.Collections.Generic.List[string]
   foreach($update in $chosen){
    Test-UpdateCancelled
    $identity=[string]$update.Identity.UpdateID
    $title=[string]$update.Title
    $safeTitle=($title -replace '[<>:"/\\|?*]','_' -replace '\s+',' ').Trim()
    if($safeTitle.Length -gt 72){$safeTitle=$safeTitle.Substring(0,72).Trim()}
    $folder=Join-Path $script:DriverDir ($safeTitle+'-'+$identity.Substring(0,8))
    try{
     $files=@(Export-GSWuaUpdateContent $update $folder)
     $exported += $files.Count
     Update-Log ('Пакет Windows Update экспортирован в «'+$folder+'»; файлов: '+$files.Count)
    }catch{
     $script:UpdateTask.errors++
     $exportFailures.Add($title+': '+$_.Exception.Message)
     Update-Log ('Не удалось скопировать пакет Windows Update в папку драйверов. Пакет остаётся в кэше Windows Update. '+$title+' | '+$_.Exception.Message)
    }
   }
   $script:UpdateTask.downloaded=$chosen.Count-$exportFailures.Count;$script:UpdateTask.finished=$chosen.Count;$script:UpdateTask.remaining=0;$script:UpdateTask.percent=100
   if($exportFailures.Count){
    $script:UpdateTask.lastError=$exportFailures -join '; '
    Update-Status 'Завершено с ошибками' ('Windows Update скачал '+$chosen.Count+' пакет(а), но не все удалось скопировать в «Загрузки\Garant Store\Drivers». Смотрите журнал; пакеты остаются в кэше Windows Update.')
   }else{
    Update-Status 'Готово' ('Скачано обновлений Windows Update: '+$chosen.Count+'; файлы скопированы в «Загрузки\Garant Store\Drivers». Установка не выполнялась.')
   }
   Update-Log ('Скачано обновлений Windows Update без установки: '+$chosen.Count+'; экспортировано файлов: '+$exported)
  }else{
  Test-UpdateCancelled
  $installCollection=New-Object -ComObject Microsoft.Update.UpdateColl
  for($i=0;$i -lt $chosen.Count;$i++){
   $update=$chosen[$i]
   if([bool]$update.IsDownloaded){[void]$installCollection.Add($update)}
   else{$script:UpdateTask.errors++;Update-Log ('Не удалось скачать: '+[string]$update.Title)}
  }
  if($installCollection.Count -eq 0){throw 'Windows Update не завершил скачивание ни одного выбранного драйвера'}
  Update-Status 'Установка обновлений' ('Устанавливаем драйверы: '+$installCollection.Count)
  $installer=$session.CreateUpdateInstaller();$installer.Updates=$installCollection
  try{$installResult=$installer.Install()}catch{
   $hr=[int]$_.Exception.HResult
   if($hr -eq -2145124330){Set-GSWuaDeferred $installCollection.Count;return}
   throw
  }
  $script:UpdateTask.needReboot=[bool]$installResult.RebootRequired
  if($script:UpdateTask.needReboot){Update-Log 'Для завершения установки требуется перезагрузка.'}
  # Judge each update on its own: the batch result code is "failed" as soon as
  # one driver is refused, even when every other driver installed fine.
  $installedCount=0;$notNeededCount=0;$deferredCount=0;$failures=New-Object System.Collections.Generic.List[string]
  for($i=0;$i -lt $installCollection.Count;$i++){
   $one=$installResult.GetUpdateResult($i)
   $title=[string]$installCollection.Item($i).Title
   $hresult=0;try{$hresult=[int]$one.HResult}catch{}
   Update-Log ('ID='+$installCollection.Item($i).Identity.UpdateID+' Result='+$one.ResultCode+' HRESULT='+(Format-GSHResult $hresult))
   switch(Get-GSWuaInstallOutcome ([int]$one.ResultCode) $hresult){
    'Installed'{$installedCount++;Update-Log ('Установлено: '+$title)}
    'NotNeeded'{$notNeededCount++;Update-Log ('Не требуется: уже установлен такой же или более подходящий драйвер — '+$title)}
    'PendingRebootOrBusy'{$deferredCount++;Update-Log (Get-GSWuaErrorExplanation $hresult)}
    default{$script:UpdateTask.errors++;$failures.Add($title+' ('+(Format-GSHResult $hresult)+')');Update-Log ('Ошибка обновления '+$title+'; код результата '+[int]$one.ResultCode+'; '+(Format-GSHResult $hresult))}
   }
  }
  $script:UpdateTask.downloaded=$installCollection.Count;$script:UpdateTask.installed=$installedCount;$script:UpdateTask.finished=$installedCount+$notNeededCount
  $remaining=@(Get-WindowsDriverUpdates -StatusCallback {param($p,$m) Update-Status $p $m} -LogCallback {param($m) Update-Log $m})
  Save-JsonFile $script:DeviceFile $remaining
  $script:UpdateTask.scanned=$true;$script:UpdateTask.remaining=$remaining.Count;$script:UpdateTask.percent=100
  $script:UpdateTask.deferred=$deferredCount
  $summary='Установлено: '+$installedCount+'; не требуется: '+$notNeededCount+'; отложено до перезагрузки: '+$deferredCount+'; не удалось: '+$failures.Count+'.'
  if($remaining.Count){$summary+=' Windows Update ещё предлагает драйверов: '+$remaining.Count+' (это не ошибка).'}
  if($failures.Count){$script:UpdateTask.lastError='Не удалось установить: '+($failures -join '; ');Update-Status 'Завершено с ошибками' ($summary+' '+$script:UpdateTask.lastError)}
  elseif($deferredCount){Set-GSWuaDeferred $deferredCount}
  else{Update-Status 'Готово' $summary}
  }
 }
}catch [System.OperationCanceledException]{
 $script:UpdateTask.scanned=$true;Update-Log 'Пользователь запросил остановку операции.';Update-Status 'Остановлено' $_.Exception.Message
}catch{
 $script:UpdateTask.errors++;$script:UpdateTask.lastError=$_.Exception.Message;Update-Log ('ОШИБКА: '+$_.Exception.Message);Update-Status 'Ошибка' $_.Exception.Message
}finally{
 $script:UpdateTask.running=$false;$script:UpdateTask.finishedAt=(Get-Date).ToString('o');Save-JsonFile $script:StatusFile $script:UpdateTask
}
