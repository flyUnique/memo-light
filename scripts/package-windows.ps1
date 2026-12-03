[CmdletBinding()]
param(
    [string]$OutputDirectory,
    [switch]$AppImage
)

$ErrorActionPreference = 'Stop'
if ($env:OS -ne 'Windows_NT' -or [Environment]::OSVersion.Version.Build -lt 22000) {
    throw 'Build the Windows package on Windows 11.'
}
if ([System.Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture -ne 'X64') {
    throw 'Use x64 PowerShell and an x64 JDK for this distribution.'
}
if (-not $env:JAVA_HOME -or -not (Test-Path (Join-Path $env:JAVA_HOME 'bin/jpackage.exe'))) {
    throw 'Set JAVA_HOME to an x64 JDK 21 with jpackage.'
}
Get-Command dotnet -ErrorAction Stop | Out-Null
if (-not $AppImage) {
    Get-Command candle.exe, light.exe -ErrorAction Stop | Out-Null
}

$Repo = Split-Path -Parent $PSScriptRoot
if (-not $OutputDirectory) { $OutputDirectory = Join-Path $Repo 'dist' }
$OutputDirectory = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputDirectory)
$ComposeOutput = Join-Path $Repo 'desktop/build/compose/binaries/main'
$NativeStaging = Join-Path $Repo 'desktop/build/windows-native'
$Resources = Join-Path $Repo 'desktop/build/nativeResources/windows-x64'
$Project = Join-Path $Repo 'desktop/native/windows/NearbyBridge/NearbyBridge.csproj'
$Gradle = Join-Path $Repo 'android/gradlew.bat'
$GradleProject = Join-Path $Repo 'android'

function Invoke-Checked([string]$Executable, [string[]]$Arguments) {
    & $Executable @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$Executable failed with exit code $LASTEXITCODE." }
}

New-Item -ItemType Directory -Force -Path $NativeStaging, $Resources | Out-Null
Invoke-Checked 'dotnet' @('publish', $Project, '-c', 'Release', '-r', 'win-x64', '--self-contained',
    '-p:PublishSingleFile=true', '-p:DebugType=None', '-o', $NativeStaging)
$NearbyBridge = Join-Path $NativeStaging 'NearbyBridge.exe'
if (-not (Test-Path -LiteralPath $NearbyBridge -PathType Leaf)) { throw 'Missing Windows nearby bridge.' }
Copy-Item -LiteralPath $NearbyBridge -Destination $Resources -Force

$GradleArgs = @('-p', $GradleProject, '-PwindowsOnly', ':windows:test', ':windows:createDistributable')
if (-not $AppImage) { $GradleArgs += ':windows:packageMsi' }
Invoke-Checked $Gradle $GradleArgs
$BundledBridge = Get-ChildItem -LiteralPath (Join-Path $ComposeOutput 'app') -Recurse -Filter 'NearbyBridge.exe' -File
if (-not $BundledBridge) { throw 'Missing nearby bridge in the application image.' }

$Stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$Destination = Join-Path $OutputDirectory ("Memolight-Windows-x64-$Stamp")
New-Item -ItemType Directory -Path $Destination -ErrorAction Stop | Out-Null
if ($AppImage) {
    $App = Join-Path $ComposeOutput 'app/Memolight'
    if (-not (Test-Path (Join-Path $App 'Memolight.exe'))) { throw 'Missing application launcher.' }
    Copy-Item -LiteralPath $App -Destination $Destination -Recurse
} else {
    $Installer = @(Get-ChildItem -LiteralPath (Join-Path $ComposeOutput 'msi') -Filter '*.msi' -File)
    if ($Installer.Count -ne 1) { throw 'Expected one MSI installer.' }
    Copy-Item -LiteralPath $Installer[0].FullName -Destination $Destination
}
Write-Output $Destination
