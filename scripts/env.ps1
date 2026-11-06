$ErrorActionPreference = 'Stop'
$flutterRoot = if ($env:FLUTTER_ROOT) { $env:FLUTTER_ROOT } else { 'D:\codex-toolchains\flutter' }
$flutterCommand = Join-Path $flutterRoot 'bin\flutter.bat'
$dartCommand = Join-Path $flutterRoot 'bin\cache\dart-sdk\bin\dart.exe'
if (-not (Test-Path -LiteralPath $flutterCommand)) { throw 'Set FLUTTER_ROOT to the Flutter SDK folder.' }
$env:PUB_CACHE = 'D:\codex-toolchains\pub-cache'
$env:PATH = "$flutterRoot\bin;$env:PATH"
if (Test-Path -LiteralPath 'D:\codex-toolchains\android-sdk') {
  $env:ANDROID_HOME = 'D:\codex-toolchains\android-sdk'
  $env:ANDROID_SDK_ROOT = $env:ANDROID_HOME
}
$jdkCandidate = Get-ChildItem -Path 'D:\codex-toolchains' -Directory -Filter 'jdk-21*' | Select-Object -First 1
if ($jdkCandidate) { $env:JAVA_HOME = $jdkCandidate.FullName }
$env:GRADLE_USER_HOME = 'D:\codex-toolchains\gradle-cache'
$banduToolTemp = 'D:\codex-toolchains\temp\bandu'
New-Item -ItemType Directory -Force $banduToolTemp | Out-Null
$env:TEMP = $banduToolTemp
$env:TMP = $banduToolTemp
