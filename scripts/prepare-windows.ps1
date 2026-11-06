. "$PSScriptRoot\env.ps1"
Set-Location (Split-Path $PSScriptRoot)
& $flutterCommand --no-version-check pub get --offline
# Directory junctions also satisfy Flutter's plugin links, without changing the
# user's global Developer Mode setting. Only generated plugin paths are linked.
$metadataPath = Join-Path (Get-Location) '.flutter-plugins-dependencies'
if (-not (Test-Path -LiteralPath $metadataPath)) { throw 'Dependency resolution failed.' }
$metadata = Get-Content -LiteralPath $metadataPath -Raw | ConvertFrom-Json
$linkRoot = Join-Path (Get-Location) 'windows\flutter\ephemeral\.plugin_symlinks'
New-Item -ItemType Directory -Force $linkRoot | Out-Null
foreach ($plugin in $metadata.plugins.windows) {
  if ($plugin.name -notmatch '^[a-zA-Z0-9_]+$') { throw 'Unexpected plugin name' }
  $target = [IO.Path]::GetFullPath($plugin.path)
  if (-not (Test-Path -LiteralPath $target)) { throw "Missing plugin: $($plugin.name)" }
  $link = Join-Path $linkRoot $plugin.name
  if (-not (Test-Path -LiteralPath $link)) {
    New-Item -ItemType Junction -Path $link -Value $target | Out-Null
  }
}
& $flutterCommand --no-version-check pub get --offline
if ($LASTEXITCODE) { throw 'Flutter dependency setup failed.' }
