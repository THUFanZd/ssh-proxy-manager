[CmdletBinding()]
param([switch]$SelfTest)

$ErrorActionPreference = 'Stop'
$profilesPath = Join-Path $PSScriptRoot 'profiles.json'
$aliasPattern = '^[a-zA-Z0-9][a-zA-Z0-9._-]{0,127}$'

if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
    throw '请从桌面快捷方式或 Launch.vbs 启动，或使用 Windows PowerShell 的 -STA 参数。'
}

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase

$reader = [Xml.XmlReader]::Create((Join-Path $PSScriptRoot 'ProxyManager.xaml'))
try {
    $window = [Windows.Markup.XamlReader]::Load($reader)
} finally {
    $reader.Close()
}

if ([Environment]::OSVersion.Version.Build -ge 22000 -and -not [Windows.SystemParameters]::HighContrast) {
    if (-not ('SshProxyCaption' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class SshProxyCaption
{
    private const int ImmersiveDarkMode = 20;
    private const int CaptionColor = 35;
    private const int TextColor = 36;

    [DllImport("dwmapi.dll")]
    private static extern int DwmSetWindowAttribute(IntPtr window, int attribute, ref int value, int size);

    public static void Apply(IntPtr window, int background, int foreground)
    {
        int enabled = 1;
        DwmSetWindowAttribute(window, ImmersiveDarkMode, ref enabled, sizeof(int));
        DwmSetWindowAttribute(window, CaptionColor, ref background, sizeof(int));
        DwmSetWindowAttribute(window, TextColor, ref foreground, sizeof(int));
    }
}
'@
    }
    $window.Add_SourceInitialized({
        param($sender, $eventArgs)
        $caption = $sender.FindResource('Header').Color
        $text = $sender.Foreground.Color
        $handle = [Windows.Interop.WindowInteropHelper]::new($sender).Handle
        # DWM colors use COLORREF (0x00BBGGRR).
        [SshProxyCaption]::Apply($handle,
            ([int]$caption.R -bor ([int]$caption.G -shl 8) -bor ([int]$caption.B -shl 16)),
            ([int]$text.R -bor ([int]$text.G -shl 8) -bor ([int]$text.B -shl 16)))
    })
}

$controlNames = @(
    'ServerList', 'EmptyServerList', 'NewAlias', 'NewRemotePort', 'NewLocalPort', 'AddServer', 'ProfileError',
    'FirstRunGuide', 'SelectedProfilePanel', 'SelectedHost', 'RemoteEndpoint', 'LocalEndpoint',
    'TunnelStatus', 'MonitorStatus', 'StartTunnelButton',
    'StopTunnelButton', 'RefreshTunnelButton', 'TestTunnelButton', 'ServiceStatus', 'ServiceScope',
    'CodexEnabled', 'AntigravityEnabled', 'ReadServicesButton', 'SaveServicesButton',
    'OperationTitle', 'WorkingIndicator', 'OperationDetails'
)
$ui = @{}
foreach ($name in $controlNames) {
    $ui[$name] = $window.FindName($name)
    if ($null -eq $ui[$name]) { throw "Missing WPF control: $name" }
}

function New-Profile {
    param([string]$HostAlias, [string]$RemotePort, [string]$LocalPort)

    $HostAlias = $HostAlias.Trim()
    if ($HostAlias -notmatch $aliasPattern) {
        throw 'SSH 别名应使用英文字母、数字、点、连字符或下划线，并以字母或数字开头。'
    }
    $remote = 0
    $local = 0
    if (-not [int]::TryParse($RemotePort, [ref]$remote) -or $remote -lt 1024 -or $remote -gt 65535) {
        throw '远端端口应在 1024–65535 之间。'
    }
    if (-not [int]::TryParse($LocalPort, [ref]$local) -or $local -lt 1 -or $local -gt 65535) {
        throw '本机端口应在 1–65535 之间。'
    }
    [pscustomobject]@{ HostAlias = $HostAlias; RemotePort = $remote; LocalPort = $local }
}

function Read-SavedProfiles {
    param([string]$Path)

    if (-not [IO.File]::Exists($Path)) { return }
    $document = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($Path))
    if ($null -eq $document -or $null -eq $document.PSObject.Properties['Profiles']) {
        throw 'profiles.json 缺少 Profiles 列表。'
    }
    $seen = @{}
    foreach ($entry in @($document.Profiles)) {
        $profile = New-Profile -HostAlias $entry.HostAlias -RemotePort $entry.RemotePort -LocalPort $entry.LocalPort
        if ($seen.ContainsKey($profile.HostAlias)) { throw "profiles.json 中的服务器重复：$($profile.HostAlias)" }
        $seen[$profile.HostAlias] = $true
        $profile
    }
}

function Write-SavedProfiles {
    param([string]$Path, [object[]]$Profiles)

    $document = @{ Profiles = @($Profiles | Select-Object HostAlias, RemotePort, LocalPort) }
    $temp = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    $encoder = New-Object System.Text.UTF8Encoding($false)
    [IO.File]::WriteAllText($temp, (ConvertTo-Json -InputObject $document -Depth 3), $encoder)
    if ([IO.File]::Exists($Path)) {
        [IO.File]::Replace($temp, $Path, [System.Management.Automation.Language.NullString]::Value)
    } else {
        [IO.File]::Move($temp, $Path)
    }
}

if ($SelfTest) {
    $candidate = New-Profile -HostAlias ' test-host_02 ' -RemotePort '17890' -LocalPort '7890'
    if ($candidate.HostAlias -ne 'test-host_02' -or $candidate.RemotePort -ne 17890 -or $candidate.LocalPort -ne 7890) {
        throw 'Profile validation returned unexpected data.'
    }
    foreach ($entry in @('-oGatewayPorts=yes', 'name with spaces')) {
        $rejected = $false
        try { $null = New-Profile -HostAlias $entry -RemotePort '17890' -LocalPort '7890' } catch { $rejected = $true }
        if (-not $rejected) { throw 'Invalid SSH alias was accepted.' }
    }
}

$session = @{
    Profiles = @()
    ProfileStoreWritable = $true
    ResultByHost = @{}
    Job = $null
    Worker = $null
    Action = $null
    ActiveProfile = $null
    NetworkVersion = 0
    Tray = $null
    ExitPending = $false
    Exiting = $false
}

$uiMutex = $null
$reopenSignal = $null
if (-not $SelfTest) {
    $sha256 = [Security.Cryptography.SHA256]::Create()
    try {
        $profileBytes = [Text.Encoding]::UTF8.GetBytes($profilesPath.ToLowerInvariant())
        $profileHash = [BitConverter]::ToString($sha256.ComputeHash($profileBytes)).Replace('-', '')
    } finally {
        $sha256.Dispose()
    }
    $uiMutex = New-Object Threading.Mutex($false, "Local\SshProxyManagerUi.$profileHash")
    $reopenSignal = New-Object Threading.EventWaitHandle($false, 'AutoReset', "Local\SshProxyManagerOpen.$profileHash")
    try {
        $ownsMutex = $uiMutex.WaitOne(0)
    } catch [Threading.AbandonedMutexException] {
        $ownsMutex = $true
    }
    if (-not $ownsMutex) {
        [void]$reopenSignal.Set()
        $reopenSignal.Dispose()
        $uiMutex.Dispose()
        return
    }
    Import-Module (Join-Path $PSScriptRoot 'ReconnectPolicy.psm1')
    Import-Module (Join-Path $PSScriptRoot 'ProxyTunnel.psm1')
    try {
        $session.Profiles = @(Read-SavedProfiles -Path $profilesPath)
    } catch {
        $session.ProfileStoreWritable = $false
        $ui.ProfileError.Text = $_.Exception.Message
    }
}

$actionNames = @{
    Start = '启动隧道'
    Stop = '停止隧道'
    Status = '查询隧道状态'
    Test = '检测 OpenAI / Google'
    ReadServices = '读取远端配置'
    SaveServices = '应用远端配置'
    Verify = '检测隧道连接'
    Retry = '自动重连'
}

$workerScript = {
    param($Root, $Action, $HostAlias, $RemotePort, $LocalPort, $Codex, $Antigravity)

    $ErrorActionPreference = 'Stop'
    if ($Action -in @('ReadServices', 'SaveServices')) {
        Import-Module (Join-Path $Root 'RemoteRules.psm1')
        if ($Action -eq 'ReadServices') {
            Get-RemoteProxyServices -HostAlias $HostAlias -RemotePort $RemotePort
        } else {
            Set-RemoteProxyServices -HostAlias $HostAlias -RemotePort $RemotePort -Codex $Codex -Antigravity $Antigravity
        }
        return
    }
    Import-Module (Join-Path $Root 'ProxyTunnel.psm1')
    $arguments = @{ HostAlias = $HostAlias; RemotePort = $RemotePort; LocalPort = $LocalPort }
    switch ($Action) {
        'Start' { Start-Tunnel @arguments }
        'Retry' {
            $status = Start-Tunnel @arguments
            if ($status.Status -eq 'Unhealthy' -and $status.Owned) {
                $stopped = Stop-Tunnel @arguments
                if ($stopped.Status -eq 'Stopped') { $status = Start-Tunnel @arguments }
            }
            $status
        }
        'Verify' {
            $status = Get-TunnelStatus @arguments
            if ($status.Status -eq 'Unhealthy' -and $status.Owned) {
                $stopped = Stop-Tunnel @arguments
                if ($stopped.Status -eq 'Stopped') {
                    $status.Message = '远端监听已丢失，已停止本工具的旧 SSH 进程，等待重连。'
                }
            }
            $status
        }
        'Stop' { Stop-Tunnel @arguments }
        'Status' { Get-TunnelStatus @arguments }
        'Test' { Test-Tunnel @arguments }
        default { throw "Unexpected UI action: $Action" }
    }
}

function Get-SelectedProfile {
    $index = $ui.ServerList.SelectedIndex
    if ($index -ge 0 -and $index -lt $session.Profiles.Count) { return $session.Profiles[$index] }
}

function Get-ProfileResults {
    param($Profile)

    if (-not $session.ResultByHost.ContainsKey($Profile.HostAlias)) {
        $session.ResultByHost[$Profile.HostAlias] = @{
            Tunnel = '尚未查询。'
            Monitor = '自动重连尚未启用。'
            Services = '读取远端配置后，可选择需要在启动时使用反代的服务。'
            Scope = 'Unknown'
            ServiceRead = $false
            Reconnect = $(if (-not $SelfTest) { New-TunnelReconnectState })
            NetworkVersion = -1
            LastIdentity = $null
            HasServiceState = $false
            Codex = $false
            Antigravity = $false
            CodexDraft = $false
            AntigravityDraft = $false
            ActionTitle = '最近操作'
            ActionDetails = '就绪。'
        }
    }
    $session.ResultByHost[$Profile.HostAlias]
}

function Get-ServiceScopeText {
    param($Results)

    if (-not $Results.HasServiceState) {
        if ($Results.ServiceRead) { return '作用范围：未确认' }
        return ''
    }
    $scope = switch ($Results.Scope) {
        'SelectedServices' { '作用范围：仅选中的服务' }
        'Unconfigured' { '作用范围：尚未配置' }
        default { '作用范围：未识别' }
    }
    $codex = if ($Results.Codex) { '启用' } else { '关闭' }
    $agy = if ($Results.Antigravity) { '启用' } else { '关闭' }
    "$scope · Codex $codex · Antigravity $agy"
}

function Update-Controls {
    $profile = Get-SelectedProfile
    $idle = $null -eq $session.Worker -and -not $session.ExitPending
    $ui.ServerList.IsEnabled = $idle
    $ui.AddServer.IsEnabled = $idle -and $session.ProfileStoreWritable
    $ui.NewAlias.IsEnabled = $ui.AddServer.IsEnabled
    $ui.NewRemotePort.IsEnabled = $ui.AddServer.IsEnabled
    $ui.NewLocalPort.IsEnabled = $ui.AddServer.IsEnabled
    $ui.WorkingIndicator.IsIndeterminate = -not $idle
    $ui.WorkingIndicator.Visibility = if ($idle) { 'Collapsed' } else { 'Visible' }
    $hasSelection = $null -ne $profile
    $available = $idle -and $hasSelection
    $ui.EmptyServerList.Visibility = if ($session.Profiles.Count -eq 0) { 'Visible' } else { 'Collapsed' }
    $ui.FirstRunGuide.Visibility = if ($hasSelection) { 'Collapsed' } else { 'Visible' }
    $ui.SelectedProfilePanel.Visibility = if ($hasSelection) { 'Visible' } else { 'Collapsed' }
    $ui.StartTunnelButton.IsEnabled = $available
    $ui.StopTunnelButton.IsEnabled = $available
    $ui.RefreshTunnelButton.IsEnabled = $available
    $ui.TestTunnelButton.IsEnabled = $available
    $ui.ReadServicesButton.IsEnabled = $available
    $results = if ($hasSelection) { Get-ProfileResults $profile }
    $ui.SaveServicesButton.IsEnabled = $available -and $results.HasServiceState
    $ui.CodexEnabled.IsEnabled = $ui.SaveServicesButton.IsEnabled
    $ui.AntigravityEnabled.IsEnabled = $ui.SaveServicesButton.IsEnabled
    if (-not $hasSelection) { return }
    $ui.SelectedHost.Text = $profile.HostAlias
    $ui.RemoteEndpoint.Text = "127.0.0.1:$($profile.RemotePort)"
    $ui.LocalEndpoint.Text = "127.0.0.1:$($profile.LocalPort)"
    $ui.TunnelStatus.Text = $results.Tunnel
    $ui.MonitorStatus.Text = $results.Monitor
    $ui.ServiceStatus.Text = $results.Services
    $ui.ServiceScope.Text = Get-ServiceScopeText $results
    $ui.ServiceScope.Visibility = if ($ui.ServiceScope.Text) { 'Visible' } else { 'Collapsed' }
    $ui.CodexEnabled.IsChecked = $results.CodexDraft
    $ui.AntigravityEnabled.IsChecked = $results.AntigravityDraft
    $ui.OperationTitle.Text = $results.ActionTitle
    $ui.OperationDetails.Text = $results.ActionDetails
}

function Add-ProfileItem {
    param($Profile)

    $null = $ui.ServerList.Items.Add($Profile)
}

function Start-UiAction {
    param([string]$Action, $Profile = (Get-SelectedProfile))

    if ($null -ne $session.Worker -or $session.ExitPending) { return }
    if ($null -eq $profile) { return }
    $results = Get-ProfileResults $profile
    if ($Action -eq 'SaveServices' -and -not $results.HasServiceState) { return }
    if ($Action -in @('Start', 'Stop')) {
        Set-TunnelReconnectRequested -State $results.Reconnect -Requested ($Action -eq 'Start')
        $results.Monitor = if ($Action -eq 'Start') { '已启用自动重连，正在启动。' } else { '自动重连已关闭。' }
        $results.NetworkVersion = $session.NetworkVersion
        $results.LastIdentity = $null
    }
    $runner = [PowerShell]::Create()
    try {
        $null = $runner.AddScript($workerScript.ToString()).AddArgument($PSScriptRoot).AddArgument($Action).
            AddArgument($profile.HostAlias).AddArgument($profile.RemotePort).AddArgument($profile.LocalPort).
            AddArgument($results.CodexDraft).AddArgument($results.AntigravityDraft)
        $session.Job = $runner.BeginInvoke()
        $session.Worker = $runner
        $session.Action = $Action
        $session.ActiveProfile = $profile
        $results.ActionTitle = $actionNames[$Action]
        $results.ActionDetails = '正在执行…'
        Update-Controls
    } catch {
        $runner.Dispose()
        $session.Worker = $null
        $session.Job = $null
        $results.ActionDetails = $_.Exception.Message
        Update-ReconnectResult -Profile $profile -Action $Action -Result $null -Message $results.ActionDetails
        Update-Controls
    }
}

$timer = New-Object Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromMilliseconds(130)
$timer.Add_Tick({
    if ($null -eq $session.Job -or -not $session.Job.IsCompleted) { return }
    $action = $session.Action
    $results = Get-ProfileResults $session.ActiveProfile
    try {
        $output = @($session.Worker.EndInvoke($session.Job))
        if ($session.Worker.Streams.Error.Count -gt 0) { throw $session.Worker.Streams.Error[0] }
        $result = $output | Where-Object { $null -ne $_ -and $_.PSObject.Properties['Message'] } | Select-Object -Last 1
        if ($null -eq $result) { throw '操作没有返回状态。' }
        $message = [string]$result.Message
        if ($message.Trim().Length -eq 0) { $message = [string]$result.Status }
        if ($action -in @('ReadServices', 'SaveServices') -and $result.Status -eq 'Configured' -and
            $null -ne $result.RemotePort -and $result.RemotePort -ne $session.ActiveProfile.RemotePort) {
            $message += " 远端规则使用端口 $($result.RemotePort)，当前条目使用 $($session.ActiveProfile.RemotePort)。"
        }
        $results.ActionDetails = $message
        if ($action -in @('ReadServices', 'SaveServices')) {
            $results.Services = $message
            $results.Scope = [string]$result.Scope
            $results.ServiceRead = $true
            $results.HasServiceState = $result.Status -in @('Configured', 'NotConfigured') -and
                $results.Scope -in @('SelectedServices', 'Unconfigured') -and
                $result.Codex -is [bool] -and $result.Antigravity -is [bool]
            if ($results.HasServiceState) {
                $results.Codex = $result.Codex
                $results.Antigravity = $result.Antigravity
                $results.CodexDraft = $result.Codex
                $results.AntigravityDraft = $result.Antigravity
            }
        } else {
            $results.Tunnel = $message
            Update-ReconnectResult -Profile $session.ActiveProfile -Action $action -Result $result -Message $message
        }
    } catch {
        $results.ActionDetails = $_.Exception.Message
        if ($action -in @('ReadServices', 'SaveServices')) {
            $results.HasServiceState = $false
            $results.ServiceRead = $true
            $results.Services = $results.ActionDetails
        }
        Update-ReconnectResult -Profile $session.ActiveProfile -Action $action -Result $null -Message $results.ActionDetails
    } finally {
        $session.Worker.Dispose()
        $session.Worker = $null
        $session.Job = $null
        $session.ActiveProfile = $null
        if ($session.ExitPending) { Exit-ManagerWindow } else { Update-Controls }
    }
})

function Update-ReconnectResult {
    param($Profile, [string]$Action, $Result, [string]$Message)

    if ($Action -notin @('Start', 'Verify', 'Retry')) { return }
    $results = Get-ProfileResults $Profile
    $state = $results.Reconnect
    if (-not $state.Requested) { return }
    $now = [datetime]::UtcNow
    if ($null -ne $Result -and $Result.Status -eq 'Running') {
        Set-TunnelReconnectSuccess -State $state
        $results.Monitor = '已启用自动重连。'
    } else {
        $notify = Set-TunnelReconnectFailure -State $state -Now $now -IsRetry ($Action -eq 'Retry')
        $results.Monitor = '隧道连接异常，10 秒后重试。'
        if ($notify -and $null -ne $session.Tray -and -not $session.ExitPending) {
            if ($Message.Length -gt 170) { $Message = $Message.Substring(0, 167) + '…' }
            $session.Tray.ShowBalloonTip(5500, 'SSH 反代重连失败', "$($Profile.HostAlias)：$Message", 'Warning')
        }
    }
}

$ui.ServerList.Add_SelectionChanged({ Update-Controls })
$ui.StartTunnelButton.Add_Click({ Start-UiAction 'Start' })
$ui.StopTunnelButton.Add_Click({ Start-UiAction 'Stop' })
$ui.RefreshTunnelButton.Add_Click({ Start-UiAction 'Status' })
$ui.TestTunnelButton.Add_Click({ Start-UiAction 'Test' })
$ui.ReadServicesButton.Add_Click({ Start-UiAction 'ReadServices' })
$ui.SaveServicesButton.Add_Click({ Start-UiAction 'SaveServices' })
$ui.CodexEnabled.Add_Click({ (Get-ProfileResults (Get-SelectedProfile)).CodexDraft = [bool]$ui.CodexEnabled.IsChecked })
$ui.AntigravityEnabled.Add_Click({ (Get-ProfileResults (Get-SelectedProfile)).AntigravityDraft = [bool]$ui.AntigravityEnabled.IsChecked })
$ui.AddServer.Add_Click({
    try {
        $profile = New-Profile -HostAlias $ui.NewAlias.Text -RemotePort $ui.NewRemotePort.Text -LocalPort $ui.NewLocalPort.Text
        if ($profile.HostAlias -in $session.Profiles.HostAlias) {
            throw "服务器 $($profile.HostAlias) 已在列表中。"
        }
        $saved = @($session.Profiles) + $profile
        Write-SavedProfiles -Path $profilesPath -Profiles $saved
        $session.Profiles = $saved
        Add-ProfileItem $profile
        $ui.ServerList.SelectedIndex = $session.Profiles.Count - 1
        $ui.ServerList.ScrollIntoView($profile)
        $ui.NewAlias.Clear()
        $ui.ProfileError.Text = ''
    } catch {
        $ui.ProfileError.Text = $_.Exception.Message
    }
})
$window.Add_Closing({
    param($sender, $eventArgs)
    if (-not $session.Exiting) {
        $eventArgs.Cancel = $true
        $window.Hide()
    }
})

foreach ($profile in $session.Profiles) { Add-ProfileItem $profile }
if ($session.Profiles.Count -gt 0) { $ui.ServerList.SelectedIndex = 0 }
Update-Controls

if ($SelfTest) {
    if ($session.Profiles.Count -ne 0 -or $ui.ServerList.Items.Count -ne 0 -or
        $ui.FirstRunGuide.Visibility -ne 'Visible' -or $ui.EmptyServerList.Visibility -ne 'Visible' -or
        $ui.SelectedProfilePanel.Visibility -ne 'Collapsed' -or -not $ui.AddServer.IsEnabled) {
        throw 'A fresh window must show the empty state and allow adding a server.'
    }
    foreach ($name in 'StartTunnelButton', 'StopTunnelButton', 'RefreshTunnelButton', 'TestTunnelButton',
        'ReadServicesButton', 'SaveServicesButton', 'CodexEnabled', 'AntigravityEnabled') {
        if ($ui[$name].IsEnabled) { throw "Unexpected active action without a server: $name" }
    }
    $session.Profiles = @($candidate)
    Add-ProfileItem $candidate
    $ui.ServerList.SelectedIndex = 0
    if ($ui.FirstRunGuide.Visibility -ne 'Collapsed' -or $ui.EmptyServerList.Visibility -ne 'Collapsed' -or
        $ui.SelectedProfilePanel.Visibility -ne 'Visible' -or -not $ui.StartTunnelButton.IsEnabled -or
        -not $ui.ReadServicesButton.IsEnabled -or $ui.SaveServicesButton.IsEnabled -or
        $ui.SelectedHost.Text -ne $candidate.HostAlias) {
        throw 'A selected profile must expose tunnel actions and await a service read before applying.'
    }
    if ($ui.RemoteEndpoint.Text -ne '127.0.0.1:17890' -or $ui.LocalEndpoint.Text -ne '127.0.0.1:7890') {
        throw 'The displayed route must show the remote listener and local proxy in order.'
    }
    $sample = @{ HasServiceState = $true; Scope = 'SelectedServices'; Codex = $true; Antigravity = $false }
    if ((Get-ServiceScopeText $sample) -notlike '*Codex 启用 · Antigravity 关闭*') { throw 'Per-service scope is not explicit.' }

    $lifecycle = @{ Closed = $false }
    $window.Add_Closed({ $lifecycle.Closed = $true })
    $window.WindowStartupLocation = 'Manual'
    $window.Left = -20000
    $window.Top = -20000
    $window.ShowInTaskbar = $false
    $window.ShowActivated = $false
    $window.Show()
    $window.Close()
    if ($window.IsVisible -or $lifecycle.Closed -or $session.Exiting) { throw 'Closing should hide the live window.' }
    $window.Show()
    $session.Exiting = $true
    $window.Close()
    if (-not $lifecycle.Closed) { throw 'Real exit must close the window.' }
    Write-Output 'WPF XAML, profile validation, empty state, selected-profile controls, proxy scope, and tray lifecycle passed.'
    return
}

$networkEvent = "SshProxyManager.NetworkChange.$PID"
$monitorTimer = New-Object Windows.Threading.DispatcherTimer
$monitorTimer.Interval = [TimeSpan]::FromSeconds(1)

function Show-ManagerWindow {
    if ($session.ExitPending -or $session.Exiting) { return }
    if (-not $window.IsVisible) { $window.Show() }
    if ($window.WindowState -eq 'Minimized') { $window.WindowState = 'Normal' }
    [void]$window.Activate()
}

function Invoke-MonitorTick {
    if ($reopenSignal.WaitOne(0)) { Show-ManagerWindow }
    $changes = @(Get-Event | Where-Object SourceIdentifier -eq $networkEvent)
    if ($changes.Count -gt 0) {
        $session.NetworkVersion++
        foreach ($change in $changes) { Remove-Event -EventIdentifier $change.EventIdentifier }
    }
    if ($null -ne $session.Worker -or $session.ExitPending -or $session.Exiting) { return }
    $now = [datetime]::UtcNow
    foreach ($profile in $session.Profiles) {
        $results = $session.ResultByHost[$profile.HostAlias]
        if ($null -eq $results -or -not $results.Reconnect.Requested) { continue }
        try {
            $process = Get-TunnelMonitorState -HostAlias $profile.HostAlias -RemotePort $profile.RemotePort -LocalPort $profile.LocalPort
            $networkChanged = $results.NetworkVersion -ne $session.NetworkVersion
            $identityChanged = $null -ne $results.LastIdentity -and $results.LastIdentity -ne $process.Identity
            $wasWaiting = $null -ne $results.Reconnect.RetryAt
            $reconnectArguments = @{
                State = $results.Reconnect
                Now = $now
                ProcessAlive = $process.Alive
                NetworkChanged = $networkChanged -or $identityChanged
            }
            $action = Get-TunnelReconnectAction @reconnectArguments
            $results.LastIdentity = $process.Identity
            if (-not $wasWaiting -and $null -ne $results.Reconnect.RetryAt) {
                $results.Monitor = '隧道已断开，10 秒后重试。'
                Update-Controls
            }
            if ($action -in @('Verify', 'Retry')) {
                $results.NetworkVersion = $session.NetworkVersion
                Start-UiAction -Action $action -Profile $profile
                break
            }
        } catch {
            $results.Monitor = '本机隧道状态读取失败。'
            $results.ActionDetails = $_.Exception.Message
            Update-Controls
        }
    }
}

function Exit-ManagerWindow {
    if ($null -ne $session.Worker) {
        $session.ExitPending = $true
        $ui.OperationDetails.Text = '当前操作完成后将退出。'
        return
    }
    $session.Exiting = $true
    $window.Close()
    $window.Dispatcher.BeginInvokeShutdown([Windows.Threading.DispatcherPriority]::Normal)
}

try {
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    foreach ($profile in $session.Profiles) {
        $monitor = Get-TunnelMonitorState -HostAlias $profile.HostAlias -RemotePort $profile.RemotePort -LocalPort $profile.LocalPort
        if ($monitor.Relayed -and $monitor.Alive) {
            $results = Get-ProfileResults $profile
            Set-TunnelReconnectRequested -State $results.Reconnect -Requested $true
            $results.LastIdentity = $monitor.Identity
            $results.Monitor = '已恢复此隧道的自动重连监控。'
        }
    }
    Update-Controls
    $session.Tray = New-Object Windows.Forms.NotifyIcon
    $trayMenu = New-Object Windows.Forms.ContextMenuStrip
    $openItem = $trayMenu.Items.Add('打开')
    $exitItem = $trayMenu.Items.Add('退出')
    $openItem.Add_Click({ Show-ManagerWindow })
    $exitItem.Add_Click({ Exit-ManagerWindow })
    $session.Tray.Icon = [Drawing.SystemIcons]::Application
    $session.Tray.Text = 'SSH 反代管理'
    $session.Tray.ContextMenuStrip = $trayMenu
    $session.Tray.Add_DoubleClick({ Show-ManagerWindow })
    $session.Tray.Visible = $true
    Register-ObjectEvent -InputObject ([Net.NetworkInformation.NetworkChange]) -EventName NetworkAddressChanged -SourceIdentifier $networkEvent | Out-Null
    $monitorTimer.Add_Tick({ Invoke-MonitorTick })
    $timer.Start()
    $monitorTimer.Start()
    $window.Show()
    [Windows.Threading.Dispatcher]::Run()
} finally {
    $monitorTimer.Stop()
    $timer.Stop()
    Unregister-Event -SourceIdentifier $networkEvent -ErrorAction SilentlyContinue
    foreach ($change in @(Get-Event | Where-Object SourceIdentifier -eq $networkEvent)) {
        Remove-Event -EventIdentifier $change.EventIdentifier
    }
    if ($null -ne $session.Tray) {
        $session.Tray.Visible = $false
        $session.Tray.Dispose()
    }
    if ($null -ne $trayMenu) { $trayMenu.Dispose() }
    $reopenSignal.Dispose()
    $uiMutex.ReleaseMutex()
    $uiMutex.Dispose()
}
