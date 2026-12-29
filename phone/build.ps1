param([string]$Sdk=$env:ANDROID_HOME)
$ErrorActionPreference='Stop'
$root=Split-Path $PSScriptRoot -Parent
$android=Join-Path $Sdk 'platforms/android-36/android.jar'
$tools=Join-Path $Sdk 'build-tools/36.0.0'
$work=Join-Path $root '.local'
$build=Join-Path $work ('apk-'+[guid]::NewGuid())
$classes=Join-Path $build 'classes'
$dex=Join-Path $build 'dex'
New-Item -Type Directory -Path $classes,$dex -Force | Out-Null
function Invoke-PaceBuildTool($program,[string[]]$arguments) {
    & $program @arguments
    if ($LASTEXITCODE) { throw "Failed: $program" }
}
$sources=@(Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot src) -Filter '*.java' -Recurse | ForEach-Object FullName)
Invoke-PaceBuildTool javac (@('-encoding','UTF-8','--release','17','-classpath',$android,'-d',$classes)+$sources)
$files=@(Get-ChildItem $classes -Recurse -Filter '*.class' | ForEach-Object FullName)
Invoke-PaceBuildTool "$tools/d8.bat" (@('--min-api','26','--lib',$android,'--output',$dex)+$files)
Invoke-PaceBuildTool "$tools/aapt2.exe" @('link','-I',$android,'--manifest',"$PSScriptRoot/AndroidManifest.xml",'--min-sdk-version','26','--target-sdk-version','34','-o',"$build/app.apk")
Invoke-PaceBuildTool jar @('uf',"$build/app.apk",'-C',$dex,'classes.dex')
Invoke-PaceBuildTool "$tools/zipalign.exe" @('-p','4',"$build/app.apk","$build/aligned.apk")
$key="$work/pace-debug.keystore"
if (!(Test-Path $key)) {
    Invoke-PaceBuildTool keytool @('-genkeypair','-keystore',$key,'-storepass','android','-keypass','android','-alias','pacedebug','-dname','CN=PACE Debug','-keyalg','RSA','-validity','10000')
}
Invoke-PaceBuildTool "$tools/apksigner.bat" @('sign','--ks',$key,'--ks-pass','pass:android','--out',"$work/pace.apk","$build/aligned.apk")
Invoke-PaceBuildTool "$tools/apksigner.bat" @('verify',"$work/pace.apk")
Write-Output "$work/pace.apk"
