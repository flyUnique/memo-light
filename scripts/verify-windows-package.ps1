# Installs the package. Run only on a disposable Windows runner.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Source,
    [Parameter(Mandatory)][string]$Destination,
    [switch]$RequireSignPath
)

$ErrorActionPreference = 'Stop'

function Assert-SignPathSignature([string]$Path) {
    $signature = Get-AuthenticodeSignature -LiteralPath $Path
    if ($signature.Status -ne 'Valid' -or $signature.SignatureType -ne 'Authenticode' -or
        -not $signature.TimeStamperCertificate) {
        throw "Expected valid timestamped Authenticode on $(Split-Path $Path -Leaf)."
    }
    $certificate = $signature.SignerCertificate
    if ($certificate.GetNameInfo('SimpleName', $false) -cne 'SignPath Foundation') {
        throw "Unexpected publisher on $(Split-Path $Path -Leaf)."
    }
    return $certificate.Thumbprint
}

if (-not $IsWindows -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted') {
    throw 'Run this installation test on a disposable GitHub-hosted Windows runner.'
}

$project = Join-Path $PSScriptRoot '../desktop/native/windows/NearbyBridge/NearbyBridge.csproj'
$version = ([xml](Get-Content -LiteralPath $project -Raw)).Project.PropertyGroup.Version
if ($version -notmatch '^\d+\.\d+\.\d+$') { throw 'Expected a three-part product version.' }
$base = "Memolight-$version-Windows-x64"
$packages = @(Get-ChildItem -LiteralPath $Source -File -Filter '*.msi' -Recurse)
if ($packages.Count -ne 1) { throw 'Expected exactly one MSI.' }
$installer = $packages[0].FullName
if ($RequireSignPath) {
    if ($packages[0].Name -cne "$base.msi") { throw 'Unexpected signed installer name.' }
    $signer = Assert-SignPathSignature $installer
}

$arguments = '/i "{0}" /qn /norestart /L*v install.log' -f $installer
$result = Start-Process msiexec.exe -ArgumentList $arguments -Wait -PassThru
if ($result.ExitCode -ne 0) {
    Get-Content install.log -Tail 30
    throw "MSI installation failed with code $($result.ExitCode)."
}

# Only package the program directory. LocalAppData\Memolight is reserved for user data.
$app = Join-Path $env:LOCALAPPDATA 'Programs\Memolight'
$launcher = Get-Item -LiteralPath (Join-Path $app 'Memolight.exe')
$helpers = @(Get-ChildItem -LiteralPath $app -Filter NearbyBridge.exe -File -Recurse)
if ($helpers.Count -ne 1) { throw 'Expected one installed Bluetooth bridge.' }
foreach ($file in $launcher, $helpers[0]) {
    if ($file.VersionInfo.ProductName -cne 'Memolight' -or $file.VersionInfo.ProductVersion -cne $version) {
        throw "$($file.Name) reports '$($file.VersionInfo.ProductName)' '$($file.VersionInfo.ProductVersion)', expected Memolight $version."
    }
    if ($RequireSignPath -and (Assert-SignPathSignature $file.FullName) -ne $signer) {
        throw "Installer and $($file.Name) have different signing certificates."
    }
}
foreach ($relative in 'runtime/bin/server/jvm.dll', 'app/Memolight.cfg') {
    if (-not (Test-Path -LiteralPath (Join-Path $app $relative) -PathType Leaf)) {
        throw "Missing installed $relative."
    }
}

# Use the installed files so the portable package contains the very same signed programs.
$output = New-Item -ItemType Directory -Path $Destination
$msi = Copy-Item -LiteralPath $installer -Destination (Join-Path $output.FullName "$base.msi") -PassThru
$zip = Join-Path $output.FullName "$base-portable.zip"
[IO.Compression.ZipFile]::CreateFromDirectory($app, $zip, [IO.Compression.CompressionLevel]::Optimal, $true)
Get-FileHash -Algorithm SHA256 -LiteralPath $msi.FullName, $zip |
    ForEach-Object { '{0}  {1}' -f $_.Hash.ToLowerInvariant(), (Split-Path $_.Path -Leaf) } |
    Set-Content -LiteralPath (Join-Path $output.FullName 'SHA256SUMS.txt') -Encoding ascii
"version=$version" >> $env:GITHUB_OUTPUT
Write-Output "Verified Memolight $version (SignPath required: $RequireSignPath)."
