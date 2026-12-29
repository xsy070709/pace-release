param([switch]$OpenAssistant)
$ErrorActionPreference='Stop'
$source=Join-Path $PSScriptRoot 'release/Windows'
if(!(Test-Path -LiteralPath "$source/pace.exe")) { throw '请先构建 Windows 版本。' }
if(!(Test-Path -LiteralPath "$source/assistant/pace-assistant.exe")){throw '缺少内置助手。'}
$dest=Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'Programs/PACE-Native'
$exe=Join-Path $dest 'pace.exe'
if(Get-Process pace -ErrorAction SilentlyContinue | Where-Object Path -eq $exe){throw '请先关闭步调再更新。'}
New-Item -ItemType Directory -Path $dest -Force | Out-Null
Copy-Item "$source/*" -Destination $dest -Recurse -Force
$legacyAsset=Join-Path $dest 'data/flutter_assets/assets/sample.json'
if(Test-Path -LiteralPath $legacyAsset){Remove-Item -LiteralPath $legacyAsset}
$repo=Split-Path $PSScriptRoot
$old=Join-Path $repo '.local/wifi-lab/assistant.sqlite3'
$new=Join-Path ([Environment]::GetFolderPath('ApplicationData')) 'com.pace/pace/assistant/assistant.sqlite3'
if((Test-Path -LiteralPath $old) -and !(Test-Path -LiteralPath $new)){
  & (Join-Path $repo '.venv/Scripts/python.exe') (Join-Path $PSScriptRoot 'import_assistant.py') $old $new
  if($LASTEXITCODE){throw '助手历史导入失败，已保留原文件。'}
}
$link=Join-Path ([Environment]::GetFolderPath('DesktopDirectory')) 'PACE 步调.lnk'
$shortcut=(New-Object -ComObject WScript.Shell).CreateShortcut($link)
if((Test-Path -LiteralPath $link) -and $shortcut.TargetPath -ne $exe){throw '存在其他同名快捷方式，保留原文件。'}
$shortcut.TargetPath=$exe
$shortcut.WorkingDirectory=$dest
$shortcut.IconLocation="$exe,0"
$shortcut.Save()
$options=@{}
if($OpenAssistant){$options.ArgumentList="--assistant"}
$process=Start-Process @options -FilePath $exe -WorkingDirectory $dest -WindowStyle Normal -PassThru
Start-Sleep -Seconds 3
$process.Refresh()
if($process.HasExited){throw "程序启动失败 $($process.ExitCode)"}
$process | Select-Object Id,Path,MainWindowTitle,Responding
Write-Output $link
