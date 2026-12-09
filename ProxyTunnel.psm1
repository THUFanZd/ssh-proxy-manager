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

function Get-OwnedTunnel {
    param([string]$HostAlias, [int]$RemotePort, [int]$LocalPort)

    $path = Get-TunnelStatePath $HostAlias $RemotePort
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        return
    }

    $process = $null
    try {
        $record = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($record.HostAlias -ne $HostAlias -or $record.RemotePort -ne $RemotePort -or
            $record.LocalPort -ne $LocalPort -or $record.LogName -notmatch '^[a-zA-Z0-9_.-]+\.ssh\.log$') {
            return
        }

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
    $state = [pscustomobject]@{ Alive = $false; Owned = $false; Identity = '' }
    $forward = Get-OwnedTunnel $HostAlias $RemotePort $LocalPort
    if ($null -eq $forward) { return $state }

    $process = $forward.Process
    try {
        $identity = '{0}:{1}' -f $process.Id, $process.StartTime.ToUniversalTime().Ticks
        if (-not $process.HasExited) {
            $state.Alive = $true
            $state.Owned = $true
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
        [System.Diagnostics.Process]$Process, [string]$LogName)

    [void][System.IO.Directory]::CreateDirectory($script:stateDirectory)
    $record = [ordered]@{
        HostAlias = $HostAlias
        RemotePort = $RemotePort
        LocalPort = $LocalPort
        ProcessId = $Process.Id
        StartTicks = [string]$Process.StartTime.ToUniversalTime().Ticks
        LogName = $LogName
    }
    $path = Get-TunnelStatePath $HostAlias $RemotePort
    [System.IO.File]::WriteAllText($path, ($record | ConvertTo-Json -Compress))
}

function Test-SshForwardConfirmation {
    param([string]$LogPath, [int]$RemotePort, [int]$LocalPort)

    $confirmation = "remote forward success for: listen 127.0.0.1:$RemotePort, connect 127.0.0.1:$LocalPort"
    try {
        $stream = [System.IO.File]::Open($LogPath, [System.IO.FileMode]::Open,
            [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            $reader = [System.IO.StreamReader]::new($stream)
            try { return $reader.ReadToEnd().Contains($confirmation) } finally { $reader.Dispose() }
        } finally {
            $stream.Dispose()
        }
    } catch [System.IO.IOException] {
        return $false
    }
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
        $response = Get-RemoteListener $HostAlias $RemotePort
        if ($response.ExitCode -ne 0) {
            return New-TunnelResult -Status Unreachable -Owned $owned -Message "无法核实远程监听。$($response.StdErr.Trim())"
        }

        $listener = $response.StdOut.Trim()
        if ($owned -and $listener -eq "127.0.0.1:$RemotePort" -and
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

function Start-Tunnel {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$HostAlias,
        [ValidateRange(1024, 65535)][int]$RemotePort = 17890,
        [ValidateRange(1, 65535)][int]$LocalPort = 7890
    )

    Invoke-TunnelLock $HostAlias $RemotePort {
        $before = Get-TunnelStatus -HostAlias $HostAlias -RemotePort $RemotePort -LocalPort $LocalPort
        if ($before.Status -ne 'Ready') {
            return $before
        }

        $effective = Get-EffectiveSshConfig $HostAlias
        foreach ($setting in @('remoteforward', 'localforward', 'dynamicforward')) {
            if ($effective.ContainsKey($setting)) {
                throw "$HostAlias 的 SSH 配置已有端口转发。请使用独立的隧道别名。"
            }
        }
        Assert-LocalProxyListening $LocalPort
        [void][System.IO.Directory]::CreateDirectory($script:stateDirectory)
        $logName = '{0}-{1}-{2}.ssh.log' -f $HostAlias.ToLowerInvariant(), $RemotePort, [guid]::NewGuid().ToString('N')
        $logPath = Join-Path $script:stateDirectory $logName
        $forward = '127.0.0.1:{0}:127.0.0.1:{1}' -f $RemotePort, $LocalPort
        $arguments = $script:sshOptions + @('-v', '-nNT', '-o', 'ExitOnForwardFailure=yes',
            '-o', 'ServerAliveInterval=5', '-o', 'ServerAliveCountMax=3', '-R', $forward, $HostAlias)
        $process = New-SshProcess -Arguments $arguments -LogPath $logPath
        $committed = $false
        try {
            Save-TunnelState $HostAlias $RemotePort $LocalPort $process $logName
            $timer = [System.Diagnostics.Stopwatch]::StartNew()
            while (-not ($confirmed = Test-SshForwardConfirmation $logPath $RemotePort $LocalPort) -and
                -not $process.HasExited -and $timer.Elapsed.TotalSeconds -lt 18) {
                Start-Sleep -Milliseconds 200
            }
            if (-not $confirmed -or $process.HasExited) {
                throw "SSH 未确认这条转发。日志位于 $logPath。"
            }

            $response = Get-RemoteListener -HostAlias $HostAlias -RemotePort $RemotePort
            if ($process.HasExited -or $response.ExitCode -ne 0 -or $response.StdOut.Trim() -ne "127.0.0.1:$RemotePort") {
                throw "未能确认新的回环隧道。SSH 日志位于 $logPath。"
            }
            $committed = $true
            New-TunnelResult -Status Running -Owned $true -Started $true -Listener "127.0.0.1:$RemotePort" -Message "隧道已启动。远程 $RemotePort 转发到本机 $LocalPort。"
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
        if ($null -eq $forward) {
            return Get-TunnelStatus -HostAlias $HostAlias -RemotePort $RemotePort -LocalPort $LocalPort
        }
        $process = $forward.Process

        try {
            try { $process.Kill() } catch [System.InvalidOperationException] { }
            if (-not $process.WaitForExit(4000)) {
                throw 'SSH 进程尚未退出。'
            }
        } finally {
            $process.Dispose()
        }
        $after = Get-TunnelStatus -HostAlias $HostAlias -RemotePort $RemotePort -LocalPort $LocalPort
        if ($after.Status -eq 'Ready') {
            return New-TunnelResult -Status Stopped -Message "隧道已停止，远程端口 $RemotePort 已释放。"
        }
        $after.Message = '本工具的隧道进程已停止。' + $after.Message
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
