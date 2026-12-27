# Run in an isolated PowerShell process. No real installs, network calls or service changes.
$ErrorActionPreference = 'Stop'
$source = Get-Content (Join-Path $PSScriptRoot '../install.ps1') -Raw
$null = [scriptblock]::Create($source)
$functions = ($source -split '(?m)^Assert-Inputs\r?$')[0]
. ([scriptblock]::Create($functions)) -ControllerIP 100.64.0.2 -Key 'fixture'

function Expect-Error([scriptblock]$action, $pattern) {
    try { & $action } catch {
        if ($_.Exception.Message -match $pattern) { return }
        throw
    }
    throw "Expected failure: $pattern"
}

$trace = Invoke-WithProgress 'heartbeat test' Start-Sleep @{Milliseconds=10500} 6>&1
if (!(($trace -join ' ') -match 'WAIT. heartbeat test')) { throw 'Missing heartbeat' }
Expect-Error { Invoke-WithProgress 'error test' Write-Error @{Message='0x80240438'} } '80240438'
function Invoke-WithProgress($label, $command, $parameters) { & $command @parameters }
function Get-Service { if ($installed) { @{Status='Running'} } }
function Get-NetTCPConnection { if ($occupied) { @{OwningProcess=321} } }
function Get-WindowsCapability { @{ State=$featureState } }
function Add-WindowsCapability {
    $script:installs++
    if ($failure) { throw $failure }
    @{ RestartNeeded=$restart }
}
function Read-Host {
    $script:questions++
    if ($questions -gt 4) { throw 'Unexpected prompt' }
    if ($questions -eq 1) { return '' }
    return $answer
}
function Start-Sleep { }
function Invoke-WebRequest($Uri, $OutFile, [switch]$UseBasicParsing, $TimeoutSec, $ErrorAction) {
    $script:attempts++
    if ($Uri -like 'https://down.invalid/*') { throw 'network unavailable' }
    [IO.File]::WriteAllText($OutFile, 'fixture')
}
function Start-Process { throw 'Unexpected MSI execution' }
function Get-AuthenticodeSignature { @{Status='Invalid'} }

$work = (New-Item -ItemType Directory -Path (Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid()))).FullName
$originalLocal = $env:LOCALAPPDATA
try {
    $env:LOCALAPPDATA = $work
    $failure = '0x80240438'
    $featureState = 'NotPresent'
    $answer = 'y'
    $installed = $true
    if ((Select-SSHInstaller) -ne 'Existing') { throw 'Did not reuse SSH' }
    $installed = $false
    $occupied = $true
    Expect-Error { Select-SSHInstaller } 'Port 22'
    $occupied = $false
    if ((Select-SSHInstaller) -ne 'Preview') { throw 'Missing fallback' }
    $answer = 'n'
    Expect-Error { Select-SSHInstaller } 'declined'
    if ($installs -ne 1) { throw 'Repeated a failed Windows download' }
    $featureState = 'InstallPending'
    Expect-Error { Select-SSHInstaller } 'pending'
    $SSHSource = 'Windows'
    Expect-Error { Select-SSHInstaller } '80240438'
    $SSHSource = 'Preview'
    Expect-Error { Select-SSHInstaller } 'pending'
    $featureState = 'NotPresent'
    if ((Select-SSHInstaller) -ne 'Preview') { throw 'Explicit source ignored' }
    $SSHSource = 'Auto'
    $answer = 'r'
    $failure = '0x80070005'
    Expect-Error { Select-SSHInstaller } '80070005'
    $SSHSource = 'Windows'
    $failure = $null
    $restart = $true
    Expect-Error { Select-SSHInstaller } 'reboot'
    $restart = $false
    if ((Select-SSHInstaller) -ne 'Windows' -or $questions -ne 4) { throw 'Wrong capability handling' }
    if (Test-Path (Join-Path $work 'CloudPCSetup/ssh-download-failed')) { throw 'Stale failure' }

    $dest = Join-Path $work 'asset'
    [IO.File]::WriteAllText($dest, 'fixture')
    $hash = (Get-FileHash $dest).Hash
    $urls = @('https://down.invalid/a','https://up.invalid/a')
    Save-VerifiedAsset $urls $hash $dest
    if ($attempts -ne 4) { throw 'Retry count or failover incorrect' }
    Save-VerifiedAsset $urls $hash $dest
    if ($attempts -ne 4) { throw 'Cache miss' }
    [IO.File]::WriteAllText((Join-Path $work "CloudPCSetup/Cache/$hash"), 'corrupted')
    Save-VerifiedAsset $urls[1] $hash $dest
    if ($attempts -ne 5) { throw 'Corrupt cache reused' }
    Expect-Error { Save-VerifiedAsset $urls[1] 'incorrect' $dest } 'Checksum mismatch'
    Expect-Error { Save-VerifiedAsset $urls[0] 'missing' $dest } 'sources unavailable'
    function Save-VerifiedAsset { }
    Expect-Error { Install-SSHPreview } 'signature'
} finally {
    $env:LOCALAPPDATA = $originalLocal
    Remove-Item -LiteralPath $work -Recurse -Force
}
'PASS: SSH recovery, safe stops, download failover, cache and signature rejection'
