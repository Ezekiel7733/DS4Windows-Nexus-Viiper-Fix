[CmdletBinding()]
param(
  [string]$Version = '1.0.2',
  [string]$ProductVersion,
  [string]$OutputDirectory,
  [string]$CertificateThumbprint = $env:NEXUS_SIGN_CERT_THUMBPRINT,
  [switch]$DeveloperUnsigned
)
$ErrorActionPreference = 'Stop'
if (-not $ProductVersion) {
  if($Version -notmatch '^(\d+)\.(\d+)\.(\d+)(?:-(?:preview|beta)\.(\d+))?$'){throw 'Invalid Nexus version.'}
  $build=[int]$Matches[3]*100 + $(if($Matches[4]){[int]$Matches[4]}else{99})
  if($build -gt 65535 -or ($Matches[4] -and [int]$Matches[4] -notin 1..98)){throw 'Version cannot be represented safely as an MSI upgrade order.'}
  $ProductVersion="$($Matches[1]).$($Matches[2]).$build"
}

if (-not $IsWindows -and $PSVersionTable.PSEdition -eq 'Core') { throw 'Build and validate the MSI on Windows.' }
$root = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../..'))
if (-not $OutputDirectory) { $OutputDirectory = Join-Path $root 'nexus-release' }
$output = [IO.Path]::GetFullPath($OutputDirectory)
$publish = Join-Path $output 'windows-x64'
New-Item -ItemType Directory -Force -Path $publish | Out-Null
$keyFile = Join-Path $output 'publisher-public.pem'
if (-not $DeveloperUnsigned) {
  $expected = ($env:NEXUS_SIGN_EXPECTED_THUMBPRINT -replace '\s','').ToUpperInvariant()
  $thumb = ($CertificateThumbprint -replace '\s','').ToUpperInvariant()
  if ($thumb -notmatch '^[A-F0-9]{40}$' -or $expected -ne $thumb) { throw 'Configure NEXUS_SIGN_CERT_THUMBPRINT and the matching approved NEXUS_SIGN_EXPECTED_THUMBPRINT. Public signing cannot be skipped.' }
  $certificate = Get-Item "Cert:\CurrentUser\My\$thumb"
  if (-not $certificate.HasPrivateKey) { throw 'Signing certificate has no private key.' }
  if ($certificate.NotAfter -le (Get-Date)) { throw 'Signing certificate has expired.' }
  $public = [Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPublicKey($certificate)
  if ($public.KeySize -lt 2048) { throw 'A minimum 2048-bit RSA signing identity is required.' }
  [IO.File]::WriteAllText($keyFile, $public.ExportSubjectPublicKeyInfoPem())
  $signtool = (Get-Command signtool.exe -ErrorAction Stop).Source
}
else { [IO.File]::WriteAllText($keyFile, '') }
function Run-Dotnet([string[]]$Arguments) { & dotnet @Arguments; if ($LASTEXITCODE -ne 0) { throw 'dotnet command failed.' } }
Run-Dotnet -Arguments @('publish', (Join-Path $root 'DS4Windows/DS4WinWPF.csproj'), '-c', 'Release', '-p:Platform=x64', '-r', 'win-x64', '--self-contained', 'true', "-p:NexusUpdatePublicKeyFile=$keyFile", '-o', $publish)
Run-Dotnet -Arguments @('publish', (Join-Path $root 'utils/Nexus.UpdateWorker/Nexus.UpdateWorker.csproj'), '-c', 'Release', '-r', 'win-x64', '--self-contained', 'true', "-p:NexusUpdatePublicKeyFile=$keyFile", '-o', (Join-Path $publish 'update'))
& (Join-Path $root 'Copy-NexusRuntimeNotices.ps1') -PublishRoot $publish
function Sign-Owned([string]$Path) {
  & $signtool sign /sha1 $thumb /s My /fd SHA256 /tr 'http://timestamp.digicert.com' /td SHA256 $Path
  if ($LASTEXITCODE -ne 0) { throw "Signing failed: $Path" }
  $signature = Get-AuthenticodeSignature -LiteralPath $Path
  if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Thumbprint -ne $thumb) { throw "Signer verification failed: $Path" }
}
if (-not $DeveloperUnsigned) {
  foreach ($file in @('DS4Windows.exe','DS4Windows.dll','update/Nexus.UpdateWorker.exe','update/Nexus.UpdateWorker.dll')) { Sign-Owned (Join-Path $publish $file) }
}
foreach ($notice in @('COPYING','LICENSE.txt','NOTICE.txt','NEXUS-NOTICE.md','CONTROLLER-SUPPORT.NEXUS.md','README.NEXUS.md','FEATURES.NEXUS.md','RELEASE.NEXUS.md','VISUAL-REVIEW.NEXUS.md','ONBOARDING.NEXUS.md','UI-INVENTORY.csv','VALIDATION.NEXUS.md')) {
  $path=Join-Path $root $notice; if(Test-Path -LiteralPath $path){Copy-Item -LiteralPath $path -Destination $publish -Force}
}
$releaseFile = Join-Path $publish 'DS4Windows.release'
if (-not (Test-Path $releaseFile)) {
    Set-Content -Path $releaseFile -Value "Nexus $Version"
}
if ((Get-Content -Raw $releaseFile).Trim() -ne "Nexus $Version") {
    throw 'Source/build identity does not match the requested release version.'
}
$managed = Get-ChildItem -LiteralPath $publish -Recurse -File | Where-Object {$_.Name -ne '.ds4windows-managed-files.txt'} | ForEach-Object {[IO.Path]::GetRelativePath($publish,$_.FullName).Replace('\','/')}
[IO.File]::WriteAllLines((Join-Path $publish '.ds4windows-managed-files.txt'),[string[]]$managed)

# Generate deterministic WiX components and package manifest.
# Settings in AppData\DS4WindowsNexus are never installer components.

$fragment = Join-Path $output 'NexusFiles.wxs'
$manifest = Join-Path $publish 'Nexus.manifest.json'
$generator = Join-Path $root 'utils/generate-installer-files.py'

$python = Get-Command python.exe -ErrorAction SilentlyContinue
if (-not $python) {
    $python = Get-Command python -ErrorAction Stop
}

& $python.Source $generator `
    $publish `
    $fragment `
    $manifest `
    --version $Version

if ($LASTEXITCODE -ne 0) {
    throw 'Nexus WiX and manifest generation failed.'
}

if (-not (Test-Path $fragment)) {
    throw 'NexusFiles.wxs was not generated.'
}

Write-Host "Generated WiX fragment: $fragment"
Write-Host "Generated manifest: $manifest"

# Reject invalid automatically-generated component GUIDs.
if (Select-String -Path $fragment -Pattern 'Guid="\*"') {
    throw 'Invalid automatic WiX component GUID found.'
}
$msiFolder=Join-Path $output 'installer'
Run-Dotnet -Arguments @('build', (Join-Path $PSScriptRoot 'Nexus.Package.wixproj'), '-c', 'Release', "-p:ProductVersion=$ProductVersion", "-p:PublishRoot=$publish", "-p:NexusFilesFragment=$fragment", '-o', $msiFolder)
$msi = Get-ChildItem -LiteralPath $msiFolder -Filter '*.msi' | Select-Object -First 1
if (-not $msi) { throw 'The MSI was not produced.' }
if (-not $DeveloperUnsigned) {
  Sign-Owned $msi.FullName
  & (Join-Path $publish 'update/Nexus.UpdateWorker.exe') pack $publish (Join-Path $output "Nexus-$Version-update.zip") $Version $thumb
  if ($LASTEXITCODE -ne 0) { throw 'Signed update creation failed.' }
}
else { Rename-Item -LiteralPath $msi.FullName -NewName ($msi.BaseName+'-UNSIGNED.msi') }
# Capture the matching source file list before creating staging to avoid recursion.
$sourceFiles = @(Get-ChildItem -LiteralPath $root -Recurse -File | Where-Object { -not $_.FullName.StartsWith($output,[StringComparison]::OrdinalIgnoreCase) -and $_.FullName -notmatch '[\\/](bin|obj|\.git|\.vs)[\\/]' -and $_.Name -notmatch '_wpftmp|\.(pfx|p12)$' })
$sourceStage=Join-Path $output 'source';New-Item -ItemType Directory -Force -Path $sourceStage | Out-Null
foreach($file in $sourceFiles){$destination=Join-Path $sourceStage ([IO.Path]::GetRelativePath($root,$file.FullName));New-Item -ItemType Directory -Force -Path ([IO.Path]::GetDirectoryName($destination)) | Out-Null;Copy-Item -LiteralPath $file.FullName -Destination $destination -Force}
Compress-Archive -Path $sourceStage -DestinationPath (Join-Path $output "Nexus-$Version-source.zip") -Force
Get-ChildItem -LiteralPath $output -Recurse -File | Where-Object { $_.Extension -in '.zip','.msi' } | ForEach-Object { "$((Get-FileHash -Algorithm SHA256 $_.FullName).Hash)  $($_.Name)" } | Set-Content (Join-Path $output 'SHA256SUMS.txt')
Write-Host 'Nexus release artifacts prepared. Run the install/uninstall acceptance script on a clean Windows test machine.'
