Set-StrictMode -Version 3.0

Import-Module (Join-Path $PSScriptRoot 'ProxyTunnel.psm1') -Scope Local -ErrorAction Stop
$script:RemoteRulesTemplate = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'remote_shell_rules.py') -Raw

function New-RemoteRulesResult {
    param(
        [Parameter(Mandatory)][string]$Status,
        [Parameter(Mandatory)][string]$Message
    )

    [pscustomobject]@{
        Status      = $Status
        Message     = $Message
        Scope       = 'Unknown'
        Codex       = $null
        Antigravity = $null
        RemotePort  = $null
        Changed     = $false
        RemoteFile  = $null
        Backup      = $null
    }
}

function Invoke-RemoteRules {
    param(
        [Parameter(Mandatory)][string]$HostAlias,
        [Parameter(Mandatory)][hashtable]$Request
    )

    $requestJson = $Request | ConvertTo-Json -Compress
    $requestBase64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($requestJson))
    $remoteScript = @(
        "python3 - '$requestBase64' <<'SSH_PROXY_MANAGER_PY'"
        $script:RemoteRulesTemplate.TrimEnd()
        'SSH_PROXY_MANAGER_PY'
        ''
    ) -join [char]10

    try {
        $response = Invoke-ManagerSsh -HostAlias $HostAlias -Script $remoteScript
        $prefix = 'SSH_PROXY_MANAGER_RESULT='
        $resultLines = @($response.StdOut -split '\r?\n' | Where-Object { $_.StartsWith($prefix) })
        if ($response.ExitCode -ne 0 -or $resultLines.Count -ne 1) {
            $details = ([string]$response.StdErr).Trim()
            if (-not $details) {
                $details = 'SSH did not return a configuration status. Check SSH connectivity and Python 3 on the target.'
            }
            return New-RemoteRulesResult -Status 'Error' -Message $details
        }
        return ($resultLines[0].Substring($prefix.Length) | ConvertFrom-Json -ErrorAction Stop)
    } catch {
        return New-RemoteRulesResult -Status 'Error' -Message $_.Exception.Message
    }
}

function Get-RemoteProxyServices {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$HostAlias,
        [ValidateRange(1024, 65535)][int]$RemotePort = 17890
    )

    Invoke-RemoteRules -HostAlias $HostAlias -Request @{
        action      = 'read'
        remote_port = $RemotePort
    }
}

function Set-RemoteProxyServices {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$HostAlias,
        [ValidateRange(1024, 65535)][int]$RemotePort = 17890,
        [Parameter(Mandatory)][bool]$Codex,
        [Parameter(Mandatory)][bool]$Antigravity
    )

    Invoke-RemoteRules -HostAlias $HostAlias -Request @{
        action      = 'write'
        remote_port = $RemotePort
        codex       = $Codex
        antigravity = $Antigravity
    }
}

Export-ModuleMember -Function Get-RemoteProxyServices, Set-RemoteProxyServices
