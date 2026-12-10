[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

foreach ($name in 'ProxyManager.ps1', 'ProxyTunnel.psm1', 'RemoteRules.psm1', 'ReconnectPolicy.psm1') {
    $tokens = $null
    $errors = $null
    $path = Join-Path $PSScriptRoot $name
    [void][System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
    if ($errors.Count) {
        throw ('{0}: {1}' -f $name, ($errors.Message -join '; '))
    }
}

Import-Module (Join-Path $PSScriptRoot 'ProxyTunnel.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'RemoteRules.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'ReconnectPolicy.psm1') -Force

$fixtureAlias = 'test-server-' + [guid]::NewGuid().ToString('N')
$tunnelModule = Get-Module ProxyTunnel
& $tunnelModule {
    function script:New-SshProcess { throw 'Offline tests must not start SSH.' }
    function script:Get-RemoteListener {
        [pscustomobject]@{ ExitCode = 0; StdOut = '127.0.0.1:17890'; StdErr = '' }
    }
}

foreach ($action in 'Get-TunnelStatus', 'Start-Tunnel', 'Stop-Tunnel', 'Test-Tunnel') {
    $occupied = & $action -HostAlias $fixtureAlias
    if ($occupied.Status -ne 'Occupied' -or $occupied.Owned -or $occupied.Started) {
        throw "$action did not preserve an unowned listener. Status: $($occupied.Status)"
    }
    if ((& $action -HostAlias '-oProxyCommand=invalid').Status -ne 'Error') {
        throw "$action accepted an invalid SSH alias."
    }
}

$monitor = Get-TunnelMonitorState -HostAlias $fixtureAlias
if ($monitor.Alive -or $monitor.Owned -or $monitor.Identity) {
    throw 'Monitoring adopted an unowned listener.'
}

& $tunnelModule {
    $script:fixtureRelayStopped = $false
    function script:Get-OwnedTunnel { return }
    function script:Read-TunnelState {
        [pscustomobject]@{ RelayId = '0123456789abcdef0123456789abcdef'; BackendPort = 40123 }
    }
    function script:Invoke-RelayControl {
        param($hostAlias, $remotePort, $relayId, $action)
        if ($action -eq 'stop') {
            $script:fixtureRelayStopped = $true
            return @{ status = 'Stopped' }
        }
        if ($action -ne 'status') { throw "Unexpected offline relay operation: $action" }
        if ($script:fixtureRelayStopped) { return @{ status = 'Missing' } }
        @{ status = 'Active'; backend = 40123 }
    }
    function script:Get-RemoteListener {
        [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
    }
}

if ((Get-TunnelStatus -HostAlias $fixtureAlias).Status -ne 'RelayWaiting') {
    throw 'A surviving relay must remain eligible for reconnection after its SSH process is lost.'
}
if ((Stop-Tunnel -HostAlias $fixtureAlias).Status -ne 'Stopped') {
    throw 'Manual stop failed to release an owned relay with no live SSH process.'
}

$now = [datetime]::UtcNow
$watch = New-TunnelReconnectState
$check = @{ State = $watch; Now = $now; ProcessAlive = $false; NetworkChanged = $false }
if ((Get-TunnelReconnectAction @check) -ne 'None' -or $null -ne $watch.RetryAt) {
    throw 'An unrequested tunnel was queued for reconnect.'
}

Set-TunnelReconnectRequested -State $watch -Requested $true
if ((Get-TunnelReconnectAction @check) -ne 'None' -or $watch.RetryAt -ne $now.AddSeconds(10)) {
    throw 'A lost tunnel did not wait 10 seconds before retrying.'
}
$check.Now = $now.AddSeconds(9)
if ((Get-TunnelReconnectAction @check) -ne 'None') { throw 'Reconnect was attempted too early.' }
$check.Now = $now.AddSeconds(10)
if ((Get-TunnelReconnectAction @check) -ne 'Retry') { throw 'Reconnect was not attempted after 10 seconds.' }
if (-not (Set-TunnelReconnectFailure -State $watch -Now $check.Now -IsRetry $true)) {
    throw 'The first failed reconnect must notify the user.'
}
$check.Now = $now.AddSeconds(20)
if ((Get-TunnelReconnectAction @check) -ne 'Retry' -or
    (Set-TunnelReconnectFailure -State $watch -Now $check.Now -IsRetry $true)) {
    throw 'A continued outage must retry without duplicate notifications.'
}

Set-TunnelReconnectSuccess -State $watch
$check.ProcessAlive = $true
$check.NetworkChanged = $true
if ((Get-TunnelReconnectAction @check) -ne 'Verify') { throw 'A network change did not trigger verification.' }
Set-TunnelReconnectRequested -State $watch -Requested $false
if ((Get-TunnelReconnectAction @check) -ne 'None') { throw 'Manual Stop did not cancel monitoring.' }

$windowsPowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
& $windowsPowerShell -NoProfile -STA -ExecutionPolicy RemoteSigned -File (Join-Path $PSScriptRoot 'ProxyManager.ps1') -SelfTest
if ($LASTEXITCODE -ne 0) {
    throw "The desktop UI self-test failed ($LASTEXITCODE)."
}

'PowerShell syntax, tunnel ownership, reconnect policy and UI checks passed.'
