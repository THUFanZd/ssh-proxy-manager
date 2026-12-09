Set-StrictMode -Version Latest

function New-TunnelReconnectState {
    [pscustomobject]@{
        Requested = $false
        RetryAt   = $null
        Notified  = $false
    }
}

function Set-TunnelReconnectRequested {
    param([Parameter(Mandatory)]$State, [Parameter(Mandatory)][bool]$Requested)

    $State.Requested = $Requested
    $State.RetryAt = $null
    $State.Notified = $false
}

function Set-TunnelReconnectSuccess {
    param([Parameter(Mandatory)]$State)

    $State.RetryAt = $null
    $State.Notified = $false
}

function Set-TunnelReconnectFailure {
    param(
        [Parameter(Mandatory)]$State,
        [Parameter(Mandatory)][datetime]$Now,
        [Parameter(Mandatory)][bool]$IsRetry
    )

    if (-not $State.Requested) { return $false }

    $State.RetryAt = $Now.AddSeconds(10)
    if (-not $IsRetry -or $State.Notified) { return $false }

    $State.Notified = $true
    return $true
}

function Get-TunnelReconnectAction {
    param(
        [Parameter(Mandatory)]$State,
        [Parameter(Mandatory)][datetime]$Now,
        [Parameter(Mandatory)][bool]$ProcessAlive,
        [Parameter(Mandatory)][bool]$NetworkChanged
    )

    if (-not $State.Requested) { return 'None' }

    if ($null -ne $State.RetryAt) {
        if ($Now -ge $State.RetryAt) { return 'Retry' }
        return 'None'
    }

    if (-not $ProcessAlive) {
        $State.RetryAt = $Now.AddSeconds(10)
        return 'None'
    }

    if ($NetworkChanged) { return 'Verify' }
    return 'None'
}

Export-ModuleMember -Function New-TunnelReconnectState, Set-TunnelReconnectRequested,
    Set-TunnelReconnectSuccess, Set-TunnelReconnectFailure, Get-TunnelReconnectAction
