# Run from a signed-in, elevated Windows PowerShell desktop.
param(
    [Parameter(Mandatory)][string]$ControllerIP,
    [Parameter(Mandatory)][string]$Key,
    [string]$AssetSource,
    [string]$TailscaleName,
    [ValidateSet('Gitee','GitHub')][string]$CuaSource = 'Gitee',
    [ValidateSet('Auto','Windows','Preview')][string]$SSHSource = 'Auto'
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'Continue'

function Invoke-WithProgress($label, $command, [hashtable]$parameters) {
    Write-Host "[START] $label"
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $worker = [powershell]::Create()
    try {
        $null = $worker.AddCommand($command).AddParameters($parameters).AddParameter('ErrorAction','Stop')
        $operation = $worker.BeginInvoke()
        $nextMessage = 10
        while (!$operation.AsyncWaitHandle.WaitOne(1000)) {
            $elapsed = [int][math]::Floor($timer.Elapsed.TotalSeconds)
            $records = $worker.Streams.Progress.ReadAll()
            if ($records.Count) { $latest = $records[-1] }
            $percent = -1
            $status = "Waiting for result, ${elapsed}s"
            if ($latest -and $latest.RecordType -eq 'Processing') {
                $percent = $latest.PercentComplete
                if ($percent -ge 0) { $status = "$percent% - ${elapsed}s" }
            }
            Write-Progress -Id 73 -Activity $label -Status $status -PercentComplete $percent
            if ($elapsed -ge $nextMessage) {
                Write-Host "[WAIT] $label - $status"
                $nextMessage += 10
            }
        }
        try { $worker.EndInvoke($operation) }
        catch { throw $_.Exception.GetBaseException() }
        if ($worker.Streams.Error.Count) { throw $worker.Streams.Error[0] }
        Write-Host "[DONE] $label ($([int]$timer.Elapsed.TotalSeconds)s)"
    } finally {
        Write-Progress -Id 73 -Activity $label -Completed
        $worker.Dispose()
    }
}

function Assert-Inputs {
    $ip = [ipaddress]::Parse($ControllerIP)
    $b = $ip.GetAddressBytes()
    if ($ip.ToString() -ne $ControllerIP -or $b.Length -ne 4 -or $b[0] -ne 100 -or $b[1] -lt 64 -or $b[1] -gt 127) {
        throw 'Expected controller Tailscale IPv4 address.'
    }
    if ($Key -cnotmatch '^AAAAC3NzaC1lZDI1NTE5AAAAI[A-Za-z0-9+/]{43}\z') { throw 'Expected Ed25519 public key body.' }
}

function Save-VerifiedAsset([string[]]$Urls, $hash, $dest) {
    $cache = Join-Path $env:LOCALAPPDATA 'CloudPCSetup\Cache'
    $null = New-Item -ItemType Directory -Path $cache -Force
    $cached = Join-Path $cache $hash
    if (Test-Path -LiteralPath $cached) {
        if ((Get-FileHash -LiteralPath $cached -Algorithm SHA256).Hash -eq $hash) {
            Copy-Item -LiteralPath $cached -Destination $dest
            Write-Host "[CACHE] $(Split-Path $dest -Leaf)"
            return
        }
        Write-Warning 'Discarding damaged cache entry.'
        Remove-Item -LiteralPath $cached -Force
    }
    $lastError = ''
    foreach ($url in $Urls) {
        $server = ([uri]$url).Host
        for ($attempt=1; $attempt -le 3; $attempt++) {
            try {
                Write-Host "[GET] $server ($attempt/3)"
                Invoke-WebRequest -Uri $url -UseBasicParsing -OutFile $dest -TimeoutSec 180 -ErrorAction Stop
            } catch {
                $lastError = $_.Exception.Message
                Write-Warning "Download failed on $server. $lastError"
                if ($_.Exception.Response.StatusCode -in 401,403,404,410) { break }
                if ($attempt -lt 3) { Start-Sleep -Seconds (2 * $attempt) }
                continue
            }
            if ((Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash -ne $hash) {
                throw "Checksum mismatch on $server. Aborting before execution."
            }
            try { Copy-Item -LiteralPath $dest -Destination $cached -ErrorAction Stop }
            catch { Write-Warning 'Cache unavailable; using verified working copy.' }
            return
        }
    }
    throw [System.Net.WebException]::new("Download sources unavailable. Check connectivity or use -AssetSource. $lastError")
}

function Copy-Asset($name, $hash) {
    $dest = Join-Path $work $name
    if ($AssetSource -match '^https://') {
        Save-VerifiedAsset ($AssetSource.TrimEnd('/') + '/' + $name) $hash $dest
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
            Save-VerifiedAsset "https://pkgs.tailscale.com/stable/$name" '9b7bef47bc3b6eb717118fc591413321eb0737c59b801c5347ec71dd25cab38b' $msi
        }
        $sig = Get-AuthenticodeSignature $msi
        if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'Tailscale Inc') { throw 'Unexpected Tailscale signature.' }
        $proc = Invoke-WithProgress 'Tailscale MSI' Start-Process @{
            FilePath='msiexec.exe'; ArgumentList=('/i "{0}" /qn /norestart' -f $msi); Wait=$true; PassThru=$true
        }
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
    Save-VerifiedAsset $url '3970d4eadaa649452a645ae64f55bcecdf468a93f242e4462e40673ef0740380' $bundle
    Expand-Archive -LiteralPath $bundle -DestinationPath $dir
    Write-Host '[OK] Gitee bundle verified.'
    return $dir
}

function Get-InstallerFile($name, $hash) {
    if ($AssetSource) { Copy-Asset $name $hash; return }
    $path = Join-Path $work $name
    $url = "https://raw.githubusercontent.com/trycua/cua/cua-driver-rs-v0.86.0/libs/cua-driver/scripts/$name"
    try { Save-VerifiedAsset $url $hash $path }
    catch [System.Net.WebException] {
        $api = "https://api.github.com/repos/trycua/cua/contents/libs/cua-driver/scripts/$($name)?ref=cua-driver-rs-v0.86.0"
        $release = Invoke-RestMethod $api -UseBasicParsing -TimeoutSec 45
        [IO.File]::WriteAllBytes($path, [Convert]::FromBase64String($release.content))
    }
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
            try { $AssetSource = Get-GiteeBundle }
            catch [System.Net.WebException] { Write-Warning 'Gitee unavailable. Trying upstream GitHub.' }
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

function Install-SSHDriverCLI {
    # Windows OpenSSH can omit the user PATH. Only expose a protected copy to other accounts.
    $source = "$env:LOCALAPPDATA\Programs\Cua\cua-driver\bin\cua-driver.exe"
    $bin = "$env:ProgramFiles\CloudPCSetup\bin"
    $target = Join-Path $bin 'cua-driver.exe'
    foreach ($folder in @("$env:ProgramFiles\CloudPCSetup", $bin)) {
        if (!(Test-Path -LiteralPath $folder)) { New-Item -ItemType Directory -Path $folder | Out-Null }
        if ((Get-Item -LiteralPath $folder).Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw "Unexpected directory link: $folder"
        }
        $acl = Get-Acl -LiteralPath $folder
        foreach ($rule in $acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])) {
            if ($rule.AccessControlType -ne 'Allow' -or ($rule.PropagationFlags -band [Security.AccessControl.PropagationFlags]::InheritOnly)) { continue }
            if (($rule.FileSystemRights -band 0x000D0156) -and $rule.IdentityReference.Value -notin @(
                'S-1-5-18','S-1-5-32-544','S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464')) {
                throw "Unsafe write access to $folder"
            }
        }
    }
    $hash = (Get-FileHash -LiteralPath $source).Hash
    if (!(Test-Path -LiteralPath $target) -or (Get-FileHash -LiteralPath $target).Hash -ne $hash) {
        $temp = Join-Path $bin ("cua-" + [guid]::NewGuid() + '.exe')
        try {
            [IO.File]::Copy($source, $temp)
            $sig = Get-AuthenticodeSignature -LiteralPath $temp
            if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'Cua AI' -or (Get-FileHash -LiteralPath $temp).Hash -ne $hash) {
                throw 'SSH CLI signature or hash mismatch.'
            }
            if (Test-Path -LiteralPath $target) {
                [IO.File]::Replace($temp, $target, "$temp.bak")
                Remove-Item -LiteralPath "$temp.bak"
            }
            else { [IO.File]::Move($temp, $target) }
        } finally { Remove-Item -LiteralPath $temp -ErrorAction SilentlyContinue }
    } else { Write-Host '[SKIP] SSH CLI matches desktop driver.' }
    $key = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('SYSTEM\CurrentControlSet\Control\Session Manager\Environment', $true)
    try {
        $raw = $key.GetValue('Path', $null, 'DoNotExpandEnvironmentNames')
        if (!$raw) { throw 'Machine PATH is unavailable.' }
        $entries = [Environment]::ExpandEnvironmentVariables($raw).Split(';') | ForEach-Object { $_.Trim().Trim('"').TrimEnd('\') }
        if ($bin -notin $entries) {
            $updated = $raw.TrimEnd(';') + ';' + $bin
            if ($updated.Length -ge 32767) { throw 'Machine PATH is too long.' }
            $key.SetValue('Path', $updated, $key.GetValueKind('Path'))
            Write-Host '[SSH] Added protected Cua CLI directory to machine PATH.'
        } else { Write-Host '[SKIP] SSH CLI directory already on machine PATH.' }
    } finally { $key.Dispose() }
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
    $preview = Get-NetFirewallRule -DisplayName 'OpenSSH SSH Server Preview (sshd)' -ErrorAction SilentlyContinue
    foreach ($entry in $preview) {
        if ($entry.Enabled -eq 'True') { $entry | Disable-NetFirewallRule | Out-Null }
    }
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

function Confirm-SSHPreview([switch]$AllowRetry) {
    Write-Host 'Microsoft Win32-OpenSSH 10.4 Preview is not production-ready.' -ForegroundColor Yellow
    $choices = 'Y = install Preview, N = stop'
    if ($AllowRetry) { $choices += ', R = retry Windows Update' }
    while ($true) {
        $reply = Read-Host $choices
        if ($null -eq $reply) { throw 'No input. Specify -SSHSource Windows or -SSHSource Preview.' }
        switch ($reply.Trim()) {
            { $_ -in 'y','yes' } { return 'Preview' }
            { $_ -in 'n','no' } { throw 'Preview declined. Rerun with -SSHSource Windows to retry Windows Update.' }
            'r' { if ($AllowRetry) { return 'Windows' } }
        }
        Write-Host 'Please enter a listed letter, then press Enter.'
    }
}

function Select-SSHInstaller {
    Write-Host '[SSH] Checking sshd and port 22...'
    if (Get-Service sshd -ErrorAction SilentlyContinue) {
        Write-Host '[SKIP] OpenSSH Server already installed.'
        return 'Existing'
    }
    if (Get-NetTCPConnection -LocalPort 22 -State Listen -ErrorAction SilentlyContinue) {
        throw 'Port 22 already has a listener. Review the existing service before installing OpenSSH.'
    }
    $feature = 'OpenSSH.Server~~~~0.0.1.0'
    $marker = Join-Path $env:LOCALAPPDATA 'CloudPCSetup/ssh-download-failed'
    $lastFailure = Get-Item -LiteralPath $marker -ErrorAction SilentlyContinue
    $recent = $lastFailure -and $lastFailure.LastWriteTimeUtc -gt [datetime]::UtcNow.AddHours(-24)
    if ($SSHSource -eq 'Preview' -or ($SSHSource -eq 'Auto' -and $recent)) {
        $current = Invoke-WithProgress 'Checking OpenSSH component' Get-WindowsCapability @{Online=$true; Name=$feature}
        if ($current.State -ne 'NotPresent') { throw "OpenSSH state: $($current.State). Check pending Windows servicing before retrying." }
        if ($SSHSource -eq 'Preview') { return 'Preview' }
        Write-Warning 'Windows Update could not download OpenSSH within the last 24 hours.'
        if ((Confirm-SSHPreview -AllowRetry) -eq 'Preview') { return 'Preview' }
    }
    try {
        $cap = Invoke-WithProgress 'Installing OpenSSH via Windows Update' Add-WindowsCapability @{Online=$true; Name=$feature}
    } catch {
        $detail = $_.Exception.Message + ' ' + $_.Exception.HResult.ToString('X8')
        if ($SSHSource -eq 'Windows' -or $detail -notmatch '(?i)80240438|802440(1c|2c|22)|800f0954|800f081f|800f0906|80072(ee2|ee7|efd|efe)') { throw }
        if (Get-Service sshd -ErrorAction SilentlyContinue) { return 'Existing' }
        Write-Warning "Windows optional feature download failed: $detail"
        $current = Invoke-WithProgress 'Checking OpenSSH component' Get-WindowsCapability @{Online=$true; Name=$feature}
        if ($current.State -ne 'NotPresent') { throw "OpenSSH state: $($current.State). Check pending Windows servicing before retrying." }
        try {
            $null = [IO.Directory]::CreateDirectory((Split-Path $marker))
            [IO.File]::WriteAllText($marker, 'Windows Update')
        } catch { Write-Warning 'Could not save download failure for the next run.' }
        return Confirm-SSHPreview
    }
    Remove-Item -LiteralPath $marker -ErrorAction SilentlyContinue
    if ($cap.RestartNeeded) { throw 'OpenSSH needs reboot. Reboot when ready and rerun.' }
    return 'Windows'
}

function Install-SSHPreview {
    $name = 'OpenSSH-Win64-v10.4.0.0.msi'
    $hash = '788d8643464a01eb63640a2fd746f9ed23d106b5a901a35f88dc8cd40e446ac9'
    $msi = Join-Path $work $name
    if ($AssetSource) { Copy-Asset $name $hash }
    else {
        $urls = @(
            "https://gitee.com/WuKaiXiong8/cloud-pc-setup/releases/download/openssh-v10.4.0.0-preview/$name",
            "https://github.com/PowerShell/Win32-OpenSSH/releases/download/10.4.0.0p1-Preview/$name"
        )
        Save-VerifiedAsset $urls $hash $msi
    }
    $sig = Get-AuthenticodeSignature -LiteralPath $msi
    if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'Microsoft Corporation') {
        throw 'Invalid Microsoft OpenSSH installer signature.'
    }
    Write-Host '[SSH] Installing Microsoft Win32-OpenSSH Preview (server only).'
    $options = '/i "{0}" ADDLOCAL=Server /qn /norestart' -f $msi
    $proc = Invoke-WithProgress 'OpenSSH MSI' Start-Process @{
        FilePath='msiexec.exe'; ArgumentList=$options; Wait=$true; PassThru=$true
    }
    if ($proc.ExitCode -eq 3010) { throw 'OpenSSH needs reboot. Reboot when ready and rerun.' }
    if ($proc.ExitCode) { throw "OpenSSH MSI failed: $($proc.ExitCode). Check Event Viewer > Application > MsiInstaller." }
}

function Get-SSHDirectory {
    $service = Get-CimInstance Win32_Service -Filter "Name='sshd'" -ErrorAction Stop
    $binary = [Environment]::ExpandEnvironmentVariables($service.PathName).Trim().Trim('"')
    foreach ($dir in @("$env:WINDIR\System32\OpenSSH", "$env:ProgramFiles\OpenSSH")) {
        if ($binary -eq "$dir\sshd.exe" -and (Test-Path "$dir\sshd.exe") -and (Test-Path "$dir\ssh-keygen.exe")) {
            return $dir
        }
    }
    throw 'Unrecognized or incomplete sshd installation. Check sc.exe qc sshd and the OpenSSH installation directory.'
}

function Set-CloudSSH {
    $folder = "$env:ProgramData\ssh"
    $config = Join-Path $folder 'sshd_config'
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
    $installer = Select-SSHInstaller
    Write-Host '[SSH] Checking configuration and authorized key...'
    if ($installer -eq 'Existing') { $null = Get-SSHDirectory }
    # The MSI starts sshd during installation. Restrict authentication first.
    if (!(Test-Path $folder)) { New-Item $folder -ItemType Directory | Out-Null }
    Write-SSHFile $config $settings
    Write-SSHFile (Join-Path $folder 'cloud-pc.keys') ('from="{0}" ssh-ed25519 {1}' -f $ControllerIP,$Key)
    if ($installer -eq 'Preview') {
        try { Install-SSHPreview }
        finally {
            if (Get-Service sshd -ErrorAction SilentlyContinue) { Set-SSHFirewall }
        }
    }
    $ssh = Get-SSHDirectory
    $svc = Get-Service sshd
    if (!(Test-Path "$folder\ssh_host_ed25519_key")) {
        & "$ssh\ssh-keygen.exe" -A | Out-Host
        if ($LASTEXITCODE) { throw 'Host key generation failed.' }
    } else { Write-Host '[SKIP] Reusing SSH host key.' }
    & "$ssh\sshd.exe" -t -f $config
    if ($LASTEXITCODE) { throw 'Invalid SSH configuration.' }
    if ($installer -ne 'Preview') { Set-SSHFirewall }
    if ($svc.StartType -ne 'Automatic') { Set-Service sshd -StartupType Automatic }
    if ($svc.Status -ne 'Running') { Start-Service sshd }
    else { Write-Host '[SKIP] SSH service running.' }
    if ((Get-Service sshd).Status -ne 'Running') { throw 'SSH server unavailable.' }
    Write-Host '[SSH] Checking sshd listener on port 22...'
    for ($i=0; $i -lt 10; $i++) {
        $daemon = Get-CimInstance Win32_Service -Filter "Name='sshd'"
        $listener = Get-NetTCPConnection -LocalPort 22 -State Listen -ErrorAction SilentlyContinue |
            Where-Object { $_.OwningProcess -eq $daemon.ProcessId -and $_.LocalAddress -in '0.0.0.0',$cloudIP }
        if ($listener) { break }
        Start-Sleep 1
    }
    if (!$listener) { throw 'sshd is not listening on the Tailscale IPv4 interface. Check OpenSSH/Operational in Event Viewer.' }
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
    $stage = 'Tailscale'
    Write-Host '[1/3] Tailscale'
    $tailnet = Connect-Tailnet
    $cloudIP = $tailnet.IP
    $stage = 'Cua Driver'
    Write-Host "[2/3] Cua Driver on $cloudIP"
    Install-Driver
    $stage = 'SSH'
    Write-Host "[3/3] SSH from $ControllerIP only"
    Install-SSHDriverCLI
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
} catch {
    Write-Host "[FAILED] $stage. Rerun the same command after resolving the reported issue. Completed components will be checked and reused." -ForegroundColor Red
    throw
} finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
