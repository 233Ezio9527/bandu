. "$PSScriptRoot\env.ps1"
Set-Location (Split-Path $PSScriptRoot)
New-Item -ItemType Directory -Force 'samples\generated' | Out-Null
New-Item -ItemType Directory -Force 'artifacts' | Out-Null
New-Item -ItemType Directory -Force 'build' | Out-Null
& $dartCommand run tool/benchmark.dart generate samples/generated/novel-3m.txt 3000000
if ($LASTEXITCODE) { exit $LASTEXITCODE }
& $dartCommand run tool/benchmark.dart generate samples/generated/novel-20m.txt 20000000
if ($LASTEXITCODE) { exit $LASTEXITCODE }
& $dartCommand build cli --target tool/benchmark.dart --output build/ingest-native
if ($LASTEXITCODE) { exit $LASTEXITCODE }
& .\build\ingest-native\bundle\bin\benchmark.exe measure samples/generated/novel-3m.txt | Tee-Object artifacts/ingest-3m.json
if ($LASTEXITCODE) { exit $LASTEXITCODE }
& .\build\ingest-native\bundle\bin\benchmark.exe measure samples/generated/novel-20m.txt | Tee-Object artifacts/ingest-20m.json
exit $LASTEXITCODE
