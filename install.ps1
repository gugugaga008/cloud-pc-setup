# Run from a signed-in, elevated Windows PowerShell desktop.
param(
    [Parameter(Mandatory)][string]$ControllerIP,
    [Parameter(Mandatory)][string]$Key,
    [string]$AssetSource,
    [string]$TailscaleName,
    [ValidateSet('Gitee','GitHub')][string]$CuaSource = 'Gitee'
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

function Assert-Inputs {
    $ip = [ipaddress]::Parse($ControllerIP)
    $b = $ip.GetAddressBytes()
    if ($ip.ToString() -ne $ControllerIP -or $b.Length -ne 4 -or $b[0] -ne 100 -or $b[1] -lt 64 -or $b[1] -gt 127) {
        throw 'Expected controller Tailscale IPv4 address.'
    }
    if ($Key -cnotmatch '^AAAAC3NzaC1lZDI1NTE5AAAAI[A-Za-z0-9+/]{43}\z') { throw 'Expected Ed25519 public key body.' }
}

function Copy-Asset($name, $hash) {
    $dest = Join-Path $work $name
    if ($AssetSource -match '^https://') {
        Invoke-WebRequest ($AssetSource.TrimEnd('/') + '/' + $name) -UseBasicParsing -OutFile $dest
    } else {
        Copy-Item -LiteralPath (Join-Path $AssetSource $name) -Destination $dest
    }
    if ((Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash -ne $hash) { throw "Checksum mismatch: $name" }
}

function Read-MachineName {
    param([string]$Current)
    if (!$Current) { $Current = $env:COMPUTERNAME }
    do {
        $answer = [string](Read-Host "Tailscale machine name (e.g. win-01; Enter keeps $Current)")
        $answer = $answer.Trim().ToLowerInvariant()
        if (!$answer -or $answer -cmatch $namePattern) { return $answer }
        Write-Warning 'Use 1-63 letters (a-z), digits or hyphens. Start and end with a letter or digit.'
    } while ($true)
}

function Connect-Tailnet {
    $ts = "$env:ProgramFiles\Tailscale\tailscale.exe"
    if (!(Test-Path $ts)) {
        $name = 'tailscale-setup-1.106.6-amd64.msi'
        $msi = Join-Path $work $name
        if ($AssetSource) {
            Copy-Asset $name '9b7bef47bc3b6eb717118fc591413321eb0737c59b801c5347ec71dd25cab38b'
        } else {
            Invoke-WebRequest "https://pkgs.tailscale.com/stable/$name" -UseBasicParsing -OutFile $msi
        }
        $sig = Get-AuthenticodeSignature $msi
        if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'Tailscale Inc') { throw 'Unexpected Tailscale signature.' }
        $proc = Start-Process msiexec.exe -ArgumentList ('/i "{0}" /qn /norestart' -f $msi) -Wait -PassThru
        if ($proc.ExitCode -eq 3010) { throw 'MSI needs reboot. Reboot when ready and rerun.' }
        if ($proc.ExitCode) { throw "Tailscale MSI failed: $($proc.ExitCode)" }
    } else { Write-Host '[SKIP] Tailscale already installed.' }
    $service = Get-Service Tailscale
    if ($service.Status -ne 'Running') { Start-Service Tailscale }
    $state = $null
    for ($i=0; $i -lt 20; $i++) {
        try { $raw = & $ts status --json 2>$null | Out-String }
        catch { $raw = $null }
        if ($raw) {
            $initial = $raw | ConvertFrom-Json
            $state = $initial.BackendState
            if ($state -notin 'Starting','NoState') { break }
        }
        Start-Sleep 1
    }
    $requested = $TailscaleName
    if ($promptForName -and $state -eq 'NeedsLogin') { $requested = Read-MachineName $initial.Self.HostName }
    if ($state -ne 'Running') {
        $upArgs = @('up','--json','--timeout=15m')
        if ($requested -and $state -eq 'NeedsLogin') { $upArgs += "--hostname=$requested" }
        Write-Host 'Copy the URL below to your MAIN computer. Sign in there; leave this terminal open.' -ForegroundColor Cyan
        # Stream each line immediately, before tailscale up finishes.
        & $ts @upArgs | ForEach-Object {
            if ($_ -match '"AuthURL"\s*:\s*"(https://[^"\s]+)"') {
                Write-Host $Matches[1] -ForegroundColor Yellow
            } elseif ($_ -match '"Error"|NeedsMachineAuth') { Write-Host $_ }
        }
        if ($LASTEXITCODE) { throw 'Login failed or expired. Rerun to resume.' }
    } else { Write-Host '[SKIP] Tailscale connected. Reusing current login.' }
    $status = & $ts status --json | Out-String | ConvertFrom-Json
    $v4 = $status.TailscaleIPs | Where-Object { $_ -like '100.*' } | Select-Object -First 1
    if (!$v4 -or $status.BackendState -ne 'Running') { throw 'Tailscale not ready.' }
    $peerIPs = $status.Peer.psobject.Properties | ForEach-Object { $_.Value.TailscaleIPs }
    if ($ControllerIP -notin $peerIPs) { throw 'Controller missing. Check the tailnet, device approval and access rules, then rerun.' }
    if ($requested -and $status.Self.HostName -ne $requested) {
        & $ts set "--hostname=$requested" | Out-Host
        if ($LASTEXITCODE) { throw 'Tailscale name update failed.' }
        for ($i=0; $i -lt 6; $i++) {
            Start-Sleep 1
            $status = & $ts status --json | Out-String | ConvertFrom-Json
            if ($status.Self.HostName -eq $requested) { break }
        }
    }
    $reported = $status.Self.HostName
    $machine = ($status.Self.DNSName -split '\.')[0]
    if (!$machine) { $machine = $reported }
    if ($requested -and $machine -ne $requested) {
        Write-Warning "Requested $requested; Tailscale currently reports $machine. Check Machines for name conflicts or overrides."
    }
    Write-Host "Tailscale machine: $machine"
    return [pscustomobject]@{ IP = $v4; Name = $machine }
}

function Get-GiteeBundle {
    $bundle = Join-Path $work 'cua.zip'
    $dir = Join-Path $work 'cua-assets'
    $url = 'https://gitee.com/WuKaiXiong8/cloud-pc-setup/releases/download/cua-v0.86.0-win64/cua-0.86.0-win64.zip'
    Write-Host '[Cua] Downloading Windows x64 bundle from Gitee (21.4 MiB)'
    Invoke-WebRequest -Uri $url -UseBasicParsing -OutFile $bundle -TimeoutSec 300
    if ((Get-FileHash -LiteralPath $bundle -Algorithm SHA256).Hash -ne '3970d4eadaa649452a645ae64f55bcecdf468a93f242e4462e40673ef0740380') {
        throw 'Gitee bundle checksum mismatch. Check network access to Gitee Releases.'
    }
    Expand-Archive -LiteralPath $bundle -DestinationPath $dir
    Write-Host '[OK] Gitee bundle verified.'
    return $dir
}

function Get-InstallerFile($name, $hash) {
    if ($AssetSource) { Copy-Asset $name $hash; return }
    $url = "https://api.github.com/repos/trycua/cua/contents/libs/cua-driver/scripts/$($name)?ref=cua-driver-rs-v0.86.0"
    $release = Invoke-RestMethod $url -UseBasicParsing
    $path = Join-Path $work $name
    [IO.File]::WriteAllBytes($path, [Convert]::FromBase64String($release.content))
    if ((Get-FileHash $path -Algorithm SHA256).Hash -ne $hash) { throw "Checksum mismatch: $name" }
}

function Use-LocalRelease {
    Copy-Asset 'cua-driver-rs-0.86.0-windows-x86_64-cli.zip' '876dbfddc046537d24d56af357d7ea08469d2744a547b7601e955c1c8593f71f'
    Copy-Asset 'cua-driver-rs-0.86.0-windows-x86_64-cli.zip.sigstore.json' '56eb35b2cbc98ff4f294312ddd26ef63e901ce797fd5bd384c0ba1bd3525c839'
    Copy-Asset 'SHA256SUMS' 'e6ef4c0ad315140b92954924b2f72a11e793383f3e3fc442ff988af3c39be129'
    # Adapt only the pinned installer's transport. Keep its own checksum and signature checks.
    $path = Join-Path $work 'install.ps1'
    $source = [IO.File]::ReadAllText($path)
    $source = $source.Replace('Write-Step "downloading $url"', 'Write-Step "Reading local archive $zipName"')
    $source = $source.Replace('Invoke-WebRequest -Uri $url -OutFile $zipPath -UseBasicParsing', 'Copy-Item -LiteralPath (Join-Path $PSScriptRoot $zipName) -Destination $zipPath')
    $source = $source.Replace('Invoke-WebRequest -Uri $url -OutFile $destPath -UseBasicParsing', 'Copy-Item -LiteralPath (Join-Path $PSScriptRoot $name) -Destination $destPath')
    $source = $source.Replace('if (-not $SkipHints) { try {', '$SkipHints = $true; if (-not $SkipHints) { try {')
    [IO.File]::WriteAllText($path, $source, [Text.Encoding]::UTF8)
}

function Install-Driver {
    $exe = "$env:LOCALAPPDATA\Programs\Cua\cua-driver\bin\cua-driver.exe"
    if (!(Test-Path $exe)) {
        if (!$AssetSource -and $CuaSource -eq 'Gitee') {
            $AssetSource = Get-GiteeBundle
        }
        Get-InstallerFile 'install.ps1' '6106cad28c60411b47514cdb9524824f2b2b39d3e369135ca5c6997655c99151'
        Get-InstallerFile '_install-common.psm1' '99f34a84ceab04d4b488b1db4d71536c7a7ac7e645ac2ec295b4fd85244085b6'
        if ($AssetSource) { Use-LocalRelease }
        $path = Join-Path $work 'install.ps1'
        & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $path -Release 0.86.0 -NoConnect -NoTest -NoAutoStart
        if ($LASTEXITCODE -or !(Test-Path $exe)) { throw 'Cua installation failed.' }
    } else { Write-Host '[SKIP] Cua Driver already installed.' }
    $sig = Get-AuthenticodeSignature $exe
    if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'Cua AI') { throw 'Unexpected Cua signature.' }
    & $exe --version
    if ($LASTEXITCODE) { throw 'Installed Cua Driver failed its version check.' }
    if (!(Get-ScheduledTask -TaskName 'cua-driver-serve' -ErrorAction SilentlyContinue)) {
        & $exe autostart enable
        if ($LASTEXITCODE) { throw 'Cua task registration failed.' }
    }
    $task = Get-ScheduledTask -TaskName 'cua-driver-serve'
    if ($task.State -eq 'Disabled') { throw 'Existing Cua task disabled.' }
    if ($task.State -ne 'Running') {
        & $exe autostart kick
        if ($LASTEXITCODE) { throw 'Cua start failed.' }
    } else { Write-Host '[SKIP] Cua Driver task running. Checking desktop access.' }
    for ($i=0; $i -lt 12; $i++) {
        if ($i -gt 0) { Start-Sleep 2 }
        try { $apps = & $exe call list_apps 2>$null }
        catch { continue }
        if (!$LASTEXITCODE -and ($apps -join '') -match '(?i)\bpid\b\D{0,10}\d+') {
            Write-Host '[OK] Driver sees desktop applications.'
            return
        }
    }
    & $exe status
    throw 'No desktop apps confirmed. Run cua-driver doctor in this session.'
}

function Write-SSHFile($path, $content) {
    if (Test-Path $path) {
        $existingText = [IO.File]::ReadAllText($path).Replace([string][char]13, '').Trim()
        if ($existingText -cne $content.Replace([string][char]13, '').Trim()) { throw "Preserving existing file: $path" }
        $acl = Get-Acl -LiteralPath $path
        $entries = $acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])
        $trusted = @('S-1-5-18','S-1-5-32-544')
        $full = @($entries | Where-Object {
            $_.AccessControlType -eq 'Allow' -and $_.FileSystemRights -eq 'FullControl'
        } | ForEach-Object { $_.IdentityReference.Value })
        if ($acl.AreAccessRulesProtected -and $entries.Count -eq 2 -and
            $trusted[0] -in $full -and $trusted[1] -in $full) {
            Write-Host "[SKIP] Content and permissions match: $path"
            return
        }
        if ($entries | Where-Object { !$_.IsInherited -and ($_.IdentityReference.Value -notin $trusted -or $_.AccessControlType -ne 'Allow') }) {
            throw "Preserving custom SSH permissions: $path"
        }
    } else {
        $stream = [IO.File]::Open($path,'CreateNew','Write','None')
        try {
            $data = [Text.Encoding]::ASCII.GetBytes($content + [char]10)
            $stream.Write($data,0,$data.Length)
        } finally { $stream.Dispose() }
    }
    & icacls.exe $path /inheritance:r /grant:r '*S-1-5-18:F' '*S-1-5-32-544:F' | Out-Null
    if ($LASTEXITCODE) { throw "Could not protect $path" }
}

function Set-SSHFirewall {
    $default = Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue
    if ($default -and $default.Enabled -eq 'True') {
        $default | Disable-NetFirewallRule | Out-Null
    }
    $rule = 'Cloud-PC-Tailscale-SSH'
    $current = Get-NetFirewallRule -Name $rule -ErrorAction SilentlyContinue
    $desired = @{
        Name = $rule; Enabled = 'True'; Direction = 'Inbound'; Action = 'Allow'
        Protocol = 'TCP'; LocalPort = 22; RemotePort = 'Any'; Profile = 'Any'
        RemoteAddress = $ControllerIP; LocalAddress = $cloudIP
    }
    if (!$current) {
        New-NetFirewallRule @desired -DisplayName $rule | Out-Null
        return
    }
    $addr = $current | Get-NetFirewallAddressFilter
    $port = $current | Get-NetFirewallPortFilter
    if ($current.Enabled -eq 'True' -and $current.Direction -eq 'Inbound' -and
        $current.Action -eq 'Allow' -and $current.Profile -eq 'Any' -and
        ($addr.RemoteAddress -join ',') -eq $ControllerIP -and ($addr.LocalAddress -join ',') -eq $cloudIP -and
        $port.Protocol -in 'TCP','6' -and ($port.LocalPort -join ',') -eq '22' -and ($port.RemotePort -join ',') -eq 'Any') {
        Write-Host '[SKIP] SSH firewall rule matches.'
        return
    }
    Set-NetFirewallRule @desired | Out-Null
}

function Set-CloudSSH {
    $folder = "$env:ProgramData\ssh"
    $config = Join-Path $folder 'sshd_config'
    $ssh = "$env:WINDIR\System32\OpenSSH"
    $user = $env:USERNAME.ToLowerInvariant()
    $settings = @"
# cloud-pc-setup v1
Port 22
AddressFamily inet
PubkeyAuthentication yes
PasswordAuthentication no
AuthenticationMethods publickey
AuthorizedKeysFile __PROGRAMDATA__/ssh/cloud-pc.keys
AllowUsers $user@$ControllerIP
Subsystem sftp sftp-server.exe
"@
    $svc = Get-Service sshd -ErrorAction SilentlyContinue
    if (!$svc) {
        $cap = Add-WindowsCapability -Online -Name 'OpenSSH.Server~~~~0.0.1.0'
        if ($cap.RestartNeeded) { throw 'OpenSSH needs reboot. Reboot when ready and rerun.' }
        $svc = Get-Service sshd
    } else { Write-Host '[SKIP] OpenSSH Server already installed.' }
    if (!(Test-Path "$ssh\sshd.exe")) { throw 'Windows OpenSSH Server missing.' }
    if (!(Test-Path $folder)) { New-Item $folder -ItemType Directory | Out-Null }
    Write-SSHFile $config $settings
    Write-SSHFile (Join-Path $folder 'cloud-pc.keys') ('from="{0}" ssh-ed25519 {1}' -f $ControllerIP,$Key)
    if (!(Test-Path "$folder\ssh_host_ed25519_key")) {
        & "$ssh\ssh-keygen.exe" -A | Out-Host
        if ($LASTEXITCODE) { throw 'Host key generation failed.' }
    } else { Write-Host '[SKIP] Reusing SSH host key.' }
    & "$ssh\sshd.exe" -t -f $config
    if ($LASTEXITCODE) { throw 'Invalid SSH configuration.' }
    Set-SSHFirewall
    if ($svc.StartType -ne 'Automatic') { Set-Service sshd -StartupType Automatic }
    if ($svc.Status -ne 'Running') { Start-Service sshd }
    else { Write-Host '[SKIP] SSH service running.' }
    if ((Get-Service sshd).Status -ne 'Running') { throw 'SSH server unavailable.' }
    $fp = & "$ssh\ssh-keygen.exe" -lf "$folder\ssh_host_ed25519_key.pub"
    if ($LASTEXITCODE) { throw 'Missing SSH host key.' }
    return ($fp -split '\s+')[1]
}

$promptForName = !$PSBoundParameters.ContainsKey('TailscaleName')
$namePattern = '^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\z'
$TailscaleName = ([string]$TailscaleName).Trim().ToLowerInvariant()
if ($TailscaleName -and $TailscaleName -cnotmatch $namePattern) { throw 'Invalid -TailscaleName. Example: win-01' }
Assert-Inputs
if ($env:OS -ne 'Windows_NT' -or $env:PROCESSOR_ARCHITECTURE -ne 'AMD64' -or [Environment]::OSVersion.Version.Major -lt 10) {
    throw 'Use Windows 10/11 x64 or Server with Desktop Experience and 64-bit PowerShell.'
}
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = [Security.Principal.WindowsPrincipal]::new($identity)
if (!$principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) -or (Get-Process -Id $PID).SessionId -eq 0) {
    throw 'Run PowerShell as administrator inside the signed-in cloud desktop.'
}
if ($env:USERNAME -notmatch '\A[a-zA-Z0-9_.-]+\z' -or $env:USERDOMAIN -ne $env:COMPUTERNAME) {
    throw 'Use a local Windows account with a simple username (letters, digits, . _ -).'
}
$existing = "$env:ProgramData\ssh\sshd_config"
if (Test-Path $existing) {
    if ((Get-Content $existing -TotalCount 1) -ne '# cloud-pc-setup v1') { throw 'Preserving existing SSH setup. Use a new machine or merge manually.' }
} elseif ((Get-Service sshd -ErrorAction SilentlyContinue).Status -eq 'Running') {
    throw 'Preserving unmanaged SSH service.'
}
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
$work = Join-Path $env:TEMP ([guid]::NewGuid().ToString())
New-Item $work -ItemType Directory | Out-Null
try {
    Write-Host '[1/3] Tailscale'
    $tailnet = Connect-Tailnet
    $cloudIP = $tailnet.IP
    Write-Host "[2/3] Cua Driver on $cloudIP"
    Install-Driver
    Write-Host "[3/3] SSH from $ControllerIP only"
    $fingerprint = Set-CloudSSH
    Write-Host '[OK] Local checks passed. Verify SSH and MCP from the main computer.' -ForegroundColor Green
    [ordered]@{
        hostname = $env:COMPUTERNAME
        tailscale_name = $tailnet.Name
        ip = $cloudIP
        username = $env:USERNAME
        ssh_port = 22
        ssh_ed25519 = $fingerprint
        cua_driver = 'desktop_visible'
        remote_test = 'pending'
    } | ConvertTo-Json
} finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
