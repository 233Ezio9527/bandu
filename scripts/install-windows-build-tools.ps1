# Run this script once in an Administrator PowerShell terminal.
$ErrorActionPreference = 'Stop'
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = [Security.Principal.WindowsPrincipal]::new($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
  throw 'Windows C++ build tools require an Administrator terminal.'
}
$installer = 'D:\codex-toolchains\downloads\vs_BuildTools.exe'
if (-not (Test-Path -LiteralPath $installer)) {
  New-Item -ItemType Directory -Force -Path (Split-Path $installer) | Out-Null
  Invoke-WebRequest 'https://aka.ms/vs/17/release/vs_BuildTools.exe' -OutFile $installer
}
$arguments = @('--passive', '--wait', '--norestart', '--installPath', 'D:\codex-toolchains\vs-build-tools',
  '--add', 'Microsoft.VisualStudio.Workload.VCTools',
  '--add', 'Microsoft.VisualStudio.Component.VC.Tools.x86.x64',
  '--add', 'Microsoft.VisualStudio.Component.VC.CMake.Project',
  '--add', 'Microsoft.VisualStudio.Component.Windows11SDK.26100')
$process = Start-Process -FilePath $installer -ArgumentList $arguments -PassThru -Wait -WindowStyle Hidden
if ($process.ExitCode -notin @(0, 3010)) { throw "Installer exited with code $($process.ExitCode)" }
Write-Output 'Windows C++ build tools installed. Restart the terminal before building.'
