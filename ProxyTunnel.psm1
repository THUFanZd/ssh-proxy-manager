Set-StrictMode -Version Latest

$script:sshPath = Join-Path $env:SystemRoot 'System32\OpenSSH\ssh.exe'
$script:stateDirectory = Join-Path $PSScriptRoot '.state'
$script:sshOptions = @(
    '-o', 'BatchMode=yes',
    '-o', 'ConnectTimeout=7',
    '-o', 'ConnectionAttempts=1',
    '-o', 'StrictHostKeyChecking=yes',
    '-o', 'UpdateHostKeys=no',
    '-o', 'ControlMaster=no',
    '-o', 'ControlPath=none',
    '-o', 'ControlPersist=no',
    '-o', 'ForwardAgent=no',
    '-o', 'ForwardX11=no',
    '-o', 'Tunnel=no',
    '-o', 'PermitLocalCommand=no',
    '-o', 'RemoteCommand=none'
)

function Assert-HostAlias {
    param([string]$HostAlias)

    if ($HostAlias -notmatch '^[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,127}$') {
        throw '请输入 SSH 配置中的服务器别名。'
    }
}

function New-SshProcess {
    param([string[]]$Arguments, [switch]$Capture, [string]$LogPath)

    if (-not (Test-Path -LiteralPath $script:sshPath -PathType Leaf)) {
        throw '找不到 Windows OpenSSH 客户端。'
    }

    $start = New-Object System.Diagnostics.ProcessStartInfo
    $start.FileName = $script:sshPath
    $start.Arguments = ($Arguments | ForEach-Object {
        if ($_ -match '\s|"|^$') {
            '"' + ($_ -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"'
        } else {
            $_
        }
    }) -join ' '
    if ($LogPath) {
        # Redirect stderr directly so OpenSSH's buffered -E log is not needed for readiness.
        return Start-Process -FilePath $start.FileName -ArgumentList $start.Arguments `
            -RedirectStandardError $LogPath -WindowStyle Hidden -PassThru -ErrorAction Stop
    }
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $Capture.IsPresent
    $start.RedirectStandardError = $Capture.IsPresent
    [System.Diagnostics.Process]::Start($start)
}

function Invoke-CapturedSsh {
    param([string[]]$Arguments, [int]$TimeoutSeconds)

    $process = New-SshProcess -Arguments $Arguments -Capture
    try {
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        $finished = $process.WaitForExit($TimeoutSeconds * 1000)
        if (-not $finished) {
            try { $process.Kill() } catch [System.InvalidOperationException] { }
            return [pscustomobject]@{
                ExitCode = 124
                StdOut = ''
                StdErr = "SSH 命令超过 $TimeoutSeconds 秒。"
            }
        }

        if (-not [System.Threading.Tasks.Task]::WaitAll(@($stdout, $stderr), 2000)) {
            return [pscustomobject]@{
                ExitCode = 124
                StdOut = ''
                StdErr = 'SSH 已退出，但输出流尚未关闭。'
            }
        }

        [pscustomobject]@{
            ExitCode = $process.ExitCode
            StdOut = $stdout.Result
            StdErr = $stderr.Result
        }
    } finally {
        $process.Dispose()
    }
}

function Invoke-ManagerSsh {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$HostAlias,
        [Parameter(Mandatory)][string]$Script,
        [ValidateRange(1, 180)][int]$TimeoutSeconds = 25
    )

    Assert-HostAlias $HostAlias
    $normalized = $Script.Replace("`r`n", "`n")
    $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($normalized))
    $arguments = $script:sshOptions + @('-o', 'ClearAllForwardings=yes', '-T', $HostAlias,
        "printf %s $encoded | base64 -d | bash")
    Invoke-CapturedSsh -Arguments $arguments -TimeoutSeconds $TimeoutSeconds
}

function Get-EffectiveSshConfig {
    param([string]$HostAlias)

    Assert-HostAlias $HostAlias
    $result = Invoke-CapturedSsh -Arguments ($script:sshOptions + @('-G', $HostAlias)) -TimeoutSeconds 10
    if ($result.ExitCode -ne 0) {
        throw "无法读取 $HostAlias 的有效 SSH 配置。$($result.StdErr.Trim())"
    }

    $effective = @{}
    foreach ($line in $result.StdOut -split '\r?\n') {
        if ($line -match '^(hostname|remoteforward|localforward|dynamicforward)\s+(.+)$') {
            $effective[$Matches[1]] = $Matches[2]
        }
    }
    if (-not $effective.ContainsKey('hostname')) {
        throw "SSH 未返回 $HostAlias 的目标主机。"
    }
    $effective
}

function Get-TunnelStatePath {
    param([string]$HostAlias, [int]$RemotePort)

    Join-Path $script:stateDirectory ('{0}-{1}.json' -f $HostAlias.ToLowerInvariant(), $RemotePort)
}

function Read-TunnelState {
    param([string]$HostAlias, [int]$RemotePort, [int]$LocalPort)

    $path = Get-TunnelStatePath $HostAlias $RemotePort
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        return
    }

    try {
        $record = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($record.HostAlias -ne $HostAlias -or $record.RemotePort -ne $RemotePort -or
            $record.LocalPort -ne $LocalPort -or $record.LogName -notmatch '^[a-zA-Z0-9_.-]+\.ssh\.log$') {
            return
        }
        $record
    } catch {
        return
    }
}

function Get-OwnedTunnel {
    param([string]$HostAlias, [int]$RemotePort, [int]$LocalPort)

    $record = Read-TunnelState $HostAlias $RemotePort $LocalPort
    if ($null -eq $record) { return }
    $process = $null
    try {
        $process = [System.Diagnostics.Process]::GetProcessById([int]$record.ProcessId)
        # Open the OS handle before verifying identity so a recycled PID cannot replace it.
        [void]$process.Handle
        if (-not $process.HasExited -and $process.MainModule.FileName -ieq $script:sshPath -and
            [string]$process.StartTime.ToUniversalTime().Ticks -eq [string]$record.StartTicks) {
            $ownedProcess = $process
            $process = $null
            return [pscustomobject]@{
                Process = $ownedProcess
                LogPath = Join-Path $script:stateDirectory $record.LogName
                RelayId = Get-TunnelRelayId $record
            }
        }
    } catch {
        # A stale or unreadable record is never sufficient proof of ownership.
        return
    } finally {
        if ($null -ne $process) { $process.Dispose() }
    }
}

function Get-TunnelMonitorState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$HostAlias,
        [ValidateRange(1024, 65535)][int]$RemotePort = 17890,
        [ValidateRange(1, 65535)][int]$LocalPort = 7890
    )

    Assert-HostAlias $HostAlias
    $state = [pscustomobject]@{ Alive = $false; Owned = $false; Identity = ''; Relayed = $false }
    $forward = Get-OwnedTunnel $HostAlias $RemotePort $LocalPort
    if ($null -eq $forward) { return $state }

    $process = $forward.Process
    try {
        $identity = '{0}:{1}' -f $process.Id, $process.StartTime.ToUniversalTime().Ticks
        if (-not $process.HasExited) {
            $state.Alive = $true
            $state.Owned = $true
            $state.Relayed = [bool]$forward.RelayId
            $state.Identity = $identity
        }
        $state
    } catch [System.InvalidOperationException] {
        return $state
    } finally {
        $process.Dispose()
    }
}

function Save-TunnelState {
    param([string]$HostAlias, [int]$RemotePort, [int]$LocalPort,
        [System.Diagnostics.Process]$Process, [string]$LogName, [string]$RelayId, [int]$BackendPort)

    [void][System.IO.Directory]::CreateDirectory($script:stateDirectory)
    $record = [ordered]@{
        HostAlias = $HostAlias
        RemotePort = $RemotePort
        LocalPort = $LocalPort
        ProcessId = $Process.Id
        StartTicks = [string]$Process.StartTime.ToUniversalTime().Ticks
        LogName = $LogName
        RelayId = $RelayId
        BackendPort = $BackendPort
    }
    $path = Get-TunnelStatePath $HostAlias $RemotePort
    $temporary = "$path.$([guid]::NewGuid().ToString('N')).tmp"
    [System.IO.File]::WriteAllText($temporary, ($record | ConvertTo-Json -Compress))
    if ([System.IO.File]::Exists($path)) {
        [System.IO.File]::Replace($temporary, $path, [System.Management.Automation.Language.NullString]::Value)
    } else {
        [System.IO.File]::Move($temporary, $path)
    }
}

function Get-TunnelRelayId {
    param($Record)

    if ($null -ne $Record -and $null -ne $Record.PSObject.Properties['RelayId'] -and
        $Record.RelayId -cmatch '^[a-f0-9]{32}$') { $Record.RelayId }
}

function Read-SshTunnelLog {
    param([string]$LogPath)

    try {
        $stream = [System.IO.File]::Open($LogPath, [System.IO.FileMode]::Open,
            [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            $reader = [System.IO.StreamReader]::new($stream)
            try { return $reader.ReadToEnd() } finally { $reader.Dispose() }
        } finally {
            $stream.Dispose()
        }
    } catch [System.IO.IOException] {
        return ''
    }
}

function Test-SshForwardConfirmation {
    param([string]$LogPath, [int]$RemotePort, [int]$LocalPort)

    (Read-SshTunnelLog $LogPath).Contains(
        "remote forward success for: listen 127.0.0.1:$RemotePort, connect 127.0.0.1:$LocalPort")
}

function Invoke-RelayControl {
    param([string]$HostAlias, [int]$RemotePort, [string]$RelayId, [string]$Action,
        [int]$BackendPort, [string]$Identity)

    $source = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'remote_relay.py') -Raw -Encoding UTF8
    $request = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes((@{
        port = $RemotePort; owner = $RelayId; action = $Action; backend = $BackendPort; identity = $Identity
    } | ConvertTo-Json -Compress)))
    $script = @("python3 - '$request' <<'SSH_PROXY_RELAY_PY'", $source.TrimEnd(), 'SSH_PROXY_RELAY_PY', '') -join [char]10
    $response = Invoke-ManagerSsh -HostAlias $HostAlias -Script $script
    if ($response.ExitCode -ne 0) {
        return [pscustomobject]@{ status = 'Unreachable'; message = $response.StdErr.Trim() }
    }
    $prefix = 'SSH_PROXY_RELAY='
    $line = $response.StdOut -split '\r?\n' | Where-Object { $_.StartsWith($prefix) } | Select-Object -Last 1
    if (-not $line) {
        return [pscustomobject]@{ status = 'Error'; message = '远端转发程序未返回状态。' }
    }
    $line.Substring($prefix.Length) | ConvertFrom-Json -ErrorAction Stop
}

function Get-RemoteListener {
    param([string]$HostAlias, [int]$RemotePort)

    $probe = @'
command -v ss >/dev/null 2>&1 || { printf 'ss is unavailable\n' >&2; exit 22; }
rows=$(ss -Hltn 'sport = :__PORT__') || exit 22
if [ -n "$rows" ]; then
    printf '%s\n' "$rows" | awk '{print "SSH_PROXY_MANAGER_LISTENER " $4}'
fi
'@.Replace('__PORT__', [string]$RemotePort)
    $result = Invoke-ManagerSsh -HostAlias $HostAlias -Script $probe
    $result.StdOut = (($result.StdOut -split '\r?\n') | ForEach-Object {
        if ($_ -match '^SSH_PROXY_MANAGER_LISTENER (.+)$') { $Matches[1] }
    }) -join "`n"
    $result
}

function New-TunnelResult {
    param(
        [string]$Status, [string]$Message, [bool]$Owned = $false,
        [string]$Listener = '', $CodexOk = $null, $AgyOk = $null, [bool]$Started = $false
    )

    [pscustomobject]@{
        Status = $Status
        Message = $Message
        Owned = $Owned
        Listener = $Listener
        CodexOk = $CodexOk
        AgyOk = $AgyOk
        Started = $Started
    }
}

function Get-TunnelStatus {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$HostAlias,
        [ValidateRange(1024, 65535)][int]$RemotePort = 17890,
        [ValidateRange(1, 65535)][int]$LocalPort = 7890
    )

    $forward = $null
    try {
        Assert-HostAlias $HostAlias
        $forward = Get-OwnedTunnel $HostAlias $RemotePort $LocalPort
        $owned = $null -ne $forward
        $record = Read-TunnelState $HostAlias $RemotePort $LocalPort
        $relayId = Get-TunnelRelayId $record
        if ($relayId) {
            $relay = Invoke-RelayControl $HostAlias $RemotePort $relayId 'status'
            switch ($relay.status) {
                'Active' {
                    if ($owned -and $relay.backend -eq $record.BackendPort) {
                        return New-TunnelResult -Status Running -Owned $true -Listener "127.0.0.1:$RemotePort" `
                            -Message "远程 $RemotePort 经 SSH 临时端口 $($relay.backend) 转发到本机 $LocalPort。"
                    }
                    return New-TunnelResult -Status RelayWaiting -Owned $owned -Message '远端转发入口仍在，等待本机重建 SSH 隧道。'
                }
                'Waiting' {
                    return New-TunnelResult -Status RelayWaiting -Owned $owned -Message '远端转发入口正在等待可用的 SSH 隧道。'
                }
                'Occupied' {
                    return New-TunnelResult -Status Occupied -Owned $owned -Message "远程端口 $RemotePort 由另一个转发程序管理。"
                }
                { $_ -in @('Unreachable', 'Error') } {
                    return New-TunnelResult -Status $relay.status -Owned $owned -Message "无法核实远端转发入口。$($relay.message)"
                }
            }
        }
        $response = Get-RemoteListener $HostAlias $RemotePort
        if ($response.ExitCode -ne 0) {
            return New-TunnelResult -Status Unreachable -Owned $owned -Message "无法核实远程监听。$($response.StdErr.Trim())"
        }

        $listener = $response.StdOut.Trim()
        if ($owned -and -not $relayId -and $listener -eq "127.0.0.1:$RemotePort" -and
            (Test-SshForwardConfirmation $forward.LogPath $RemotePort $LocalPort)) {
            return New-TunnelResult -Status Running -Owned $true -Listener $listener -Message "远程 $listener 正在监听。"
        }
        if ($listener) {
            return New-TunnelResult -Status Occupied -Owned $owned -Listener $listener -Message "远程端口 $RemotePort 已被占用。"
        }
        if ($owned) {
            return New-TunnelResult -Status Unhealthy -Owned $true -Message 'SSH 进程仍在运行，远程监听未建立。'
        }
        New-TunnelResult -Status Ready -Message "远程端口 $RemotePort 可用。"
    } catch {
        New-TunnelResult -Status Error -Message $_.Exception.Message
    } finally {
        if ($null -ne $forward) { $forward.Process.Dispose() }
    }
}

function Invoke-TunnelLock {
    param([string]$HostAlias, [int]$RemotePort, [scriptblock]$Action)

    $mutex = $null
    $locked = $false
    try {
        Assert-HostAlias $HostAlias
        $name = 'Local\SshProxyManager-{0}-{1}' -f $HostAlias.ToLowerInvariant(), $RemotePort
        $mutex = [System.Threading.Mutex]::new($false, $name)
        try { $locked = $mutex.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $locked = $true }
        if (-not $locked) {
            return New-TunnelResult -Status Busy -Message '已有一项隧道操作正在处理。'
        }
        & $Action
    } catch {
        New-TunnelResult -Status Error -Message $_.Exception.Message
    } finally {
        if ($locked) { $mutex.ReleaseMutex() }
        if ($null -ne $mutex) { $mutex.Dispose() }
    }
}

function Assert-LocalProxyListening {
    param([int]$LocalPort)

    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $connection = $client.ConnectAsync([Net.IPAddress]::Loopback, $LocalPort)
        if (-not $connection.Wait(1500) -or -not $client.Connected) {
            throw '连接失败。'
        }
    } catch {
        throw "无法连接本机 HTTP 代理 127.0.0.1:$LocalPort。"
    } finally {
        $client.Dispose()
    }
}

function Stop-OwnedSsh {
    param($Forward)

    $process = $Forward.Process
    try {
        try { $process.Kill() } catch [System.InvalidOperationException] { }
        if (-not $process.WaitForExit(4000)) { throw 'SSH 进程尚未退出。' }
    } finally {
        $process.Dispose()
    }
}

function Start-Tunnel {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$HostAlias,
        [ValidateRange(1024, 65535)][int]$RemotePort = 17890,
        [ValidateRange(1, 65535)][int]$LocalPort = 7890
    )

    Invoke-TunnelLock $HostAlias $RemotePort {
        $before = Get-TunnelStatus -HostAlias $HostAlias -RemotePort $RemotePort -LocalPort $LocalPort
        if ($before.Status -notin @('Ready', 'RelayWaiting')) {
            return $before
        }

        $effective = Get-EffectiveSshConfig $HostAlias
        foreach ($setting in @('remoteforward', 'localforward', 'dynamicforward')) {
            if ($effective.ContainsKey($setting)) {
                throw "$HostAlias 的 SSH 配置已有端口转发。请使用独立的隧道别名。"
            }
        }
        Assert-LocalProxyListening $LocalPort
        if ($before.Status -eq 'RelayWaiting' -and $before.Owned) {
            $oldForward = Get-OwnedTunnel $HostAlias $RemotePort $LocalPort
            if ($null -ne $oldForward) { Stop-OwnedSsh $oldForward }
        }
        $relayId = Get-TunnelRelayId (Read-TunnelState $HostAlias $RemotePort $LocalPort)
        if (-not $relayId) { $relayId = [guid]::NewGuid().ToString('N') }
        [void][System.IO.Directory]::CreateDirectory($script:stateDirectory)
        $logName = '{0}-{1}-{2}.ssh.log' -f $HostAlias.ToLowerInvariant(), $RemotePort, [guid]::NewGuid().ToString('N')
        $logPath = Join-Path $script:stateDirectory $logName
        $forward = "127.0.0.1:0:127.0.0.1:$LocalPort"
        $arguments = $script:sshOptions + @('-v', '-nNT', '-o', 'ExitOnForwardFailure=yes',
            '-o', 'ServerAliveInterval=5', '-o', 'ServerAliveCountMax=3', '-R', $forward, $HostAlias)
        $process = New-SshProcess -Arguments $arguments -LogPath $logPath
        $committed = $false
        try {
            $timer = [System.Diagnostics.Stopwatch]::StartNew()
            $backendPort = 0
            $allocationPattern = 'Allocated port (\d+) for remote forward to 127\.0\.0\.1:{0}(?:\s|$)' -f $LocalPort
            while (-not $process.HasExited -and $timer.Elapsed.TotalSeconds -lt 18) {
                if ((Read-SshTunnelLog $logPath) -match $allocationPattern) {
                    $backendPort = [int]$Matches[1]
                    break
                }
                Start-Sleep -Milliseconds 200
            }
            if ($backendPort -lt 1024 -or $backendPort -gt 65535 -or $backendPort -eq $RemotePort -or $process.HasExited) {
                throw "SSH 未分配可用的远端临时端口。日志位于 $logPath。"
            }
            $probe = Invoke-RelayControl $HostAlias $RemotePort $relayId 'probe' -BackendPort $backendPort
            if ($probe.status -ne 'Probed') { throw "无法验证 SSH 临时端口。$($probe.message)" }
            $timer.Restart()
            $confirmation = "connected to 127.0.0.1 port $LocalPort"
            while (-not $process.HasExited -and -not (Read-SshTunnelLog $logPath).Contains($confirmation) -and
                $timer.Elapsed.TotalSeconds -lt 4) {
                Start-Sleep -Milliseconds 100
            }
            if ($process.HasExited -or -not (Read-SshTunnelLog $logPath).Contains($confirmation)) {
                throw "SSH 临时端口未能转发到本机代理。日志位于 $logPath。"
            }
            Save-TunnelState $HostAlias $RemotePort $LocalPort $process $logName $relayId $backendPort
            $activated = Invoke-RelayControl $HostAlias $RemotePort $relayId 'activate' `
                -BackendPort $backendPort -Identity $probe.identity
            if ($activated.status -ne 'Active' -or $process.HasExited) {
                $detail = if ($activated.PSObject.Properties['message']) { $activated.message } else { $activated.status }
                throw "远端转发入口未能启用。$detail"
            }
            $committed = $true
            New-TunnelResult -Status Running -Owned $true -Started $true -Listener "127.0.0.1:$RemotePort" `
                -Message "隧道已启动。远程 $RemotePort 经临时端口 $backendPort 转发到本机 $LocalPort。"
        } finally {
            if (-not $committed -and -not $process.HasExited) {
                try { $process.Kill() } catch [System.InvalidOperationException] { }
            }
            $process.Dispose()
        }
    }
}

function Stop-Tunnel {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$HostAlias,
        [ValidateRange(1024, 65535)][int]$RemotePort = 17890,
        [ValidateRange(1, 65535)][int]$LocalPort = 7890
    )

    Invoke-TunnelLock $HostAlias $RemotePort {
        $forward = Get-OwnedTunnel $HostAlias $RemotePort $LocalPort
        if ($null -ne $forward) { Stop-OwnedSsh $forward }
        $relayId = Get-TunnelRelayId (Read-TunnelState $HostAlias $RemotePort $LocalPort)
        $relayStopped = $false
        if ($relayId) {
            $relay = Invoke-RelayControl $HostAlias $RemotePort $relayId 'stop'
            if ($relay.status -notin @('Stopped', 'Missing', 'Occupied')) {
                return New-TunnelResult -Status $relay.status -Message "未能停止远端转发入口。$($relay.message)"
            }
            $relayStopped = $relay.status -eq 'Stopped'
        }
        $after = Get-TunnelStatus -HostAlias $HostAlias -RemotePort $RemotePort -LocalPort $LocalPort
        if ($after.Status -eq 'Ready' -and ($null -ne $forward -or $relayStopped)) {
            return New-TunnelResult -Status Stopped -Message "隧道已停止，远程端口 $RemotePort 已释放。"
        }
        if ($null -ne $forward -or $relayStopped) { $after.Message = '本工具的隧道已停止。' + $after.Message }
        $after
    }
}

function Test-Tunnel {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$HostAlias,
        [ValidateRange(1024, 65535)][int]$RemotePort = 17890,
        [ValidateRange(1, 65535)][int]$LocalPort = 7890
    )

    $state = Get-TunnelStatus -HostAlias $HostAlias -RemotePort $RemotePort -LocalPort $LocalPort
    if ($state.Status -ne 'Running') { return $state }

    $probe = @'
set -u
command -v curl >/dev/null 2>&1 || { printf 'curl is unavailable\n' >&2; exit 22; }
probe() {
    code=$(curl -q --noproxy '' --proxy http://127.0.0.1:__PORT__ --connect-timeout 5 --max-time 10 -sS -o /dev/null -w '%{http_code}' "$2")
    rc=$?
    printf '%s %s %s\n' "$1" "$rc" "$code"
}
probe chatgpt https://chatgpt.com/cdn-cgi/trace &
probe openai https://api.openai.com/v1/models &
probe google-oauth https://oauth2.googleapis.com/token &
probe google-model https://daily-cloudcode-pa.googleapis.com/ &
wait
'@.Replace('__PORT__', [string]$RemotePort)
    try {
        $response = Invoke-ManagerSsh -HostAlias $HostAlias -Script $probe
        if ($response.ExitCode -ne 0) {
            return New-TunnelResult -Status Unreachable -Owned $state.Owned `
                -Listener $state.Listener -Message "远程 HTTPS 检测失败。$($response.StdErr.Trim())"
        }

        $codexOk = ($response.StdOut -match '(?m)^chatgpt 0 200\r?$') -and
            ($response.StdOut -match '(?m)^openai 0 (?:200|401)\r?$')
        $agyOk = ($response.StdOut -match '(?m)^google-oauth 0 (?:200|400|404|405)\r?$') -and
            ($response.StdOut -match '(?m)^google-model 0 (?:200|400|404|405)\r?$')
        $status = if ($codexOk -and $agyOk) { 'Healthy' } elseif ($codexOk -or $agyOk) { 'Degraded' } else { 'Unhealthy' }
        $codexSummary = if ($codexOk) { '可达' } else { '未获得预期响应' }
        $agySummary = if ($agyOk) { '可达' } else { '未获得预期响应' }
        New-TunnelResult -Status $status -Owned $state.Owned -Listener $state.Listener `
            -CodexOk $codexOk -AgyOk $agyOk -Message "Codex HTTPS $codexSummary，Antigravity HTTPS $agySummary。"
    } catch {
        New-TunnelResult -Status Error -Owned $state.Owned -Listener $state.Listener -Message $_.Exception.Message
    }
}

Export-ModuleMember -Function Get-TunnelStatus, Start-Tunnel, Stop-Tunnel, Test-Tunnel, Get-TunnelMonitorState,
    Invoke-ManagerSsh
