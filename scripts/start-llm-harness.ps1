# start-llm-harness.ps1 - runs a REAL start-llm.ps1 with every side-effecting command shadowed by a
# recording stand-in, and prints (or writes) what the script DID as JSON (BlarAI Vikunja #1610).
#
# Starts no process, opens no socket, writes nothing outside a temp folder. The script under test is
# copied, unchanged, into a temp folder beside a no-op sync-harness.ps1 (the real one can commit in
# the primary checkout), together with start-llm-lib.ps1 when the source folder has one.
#
# Recorded: every Start-Process (FilePath, argument list, the PATH and MOE env the child would
# inherit), every Stop-Process by id (a -WhatIf stop is NOT a stop), the sentinel's life as an
# ordered event list (write/remove interleaved with guard requests and stops), the exit code or the
# terminating error.
#
# Used by test-start-llm.ps1. Run one case by hand:
#   pwsh -NoProfile -File scripts\start-llm-harness.ps1 -ScriptDir scripts -Model coder-30b -Scenario once-hang
param(
    [Parameter(Mandatory)][string]$ScriptDir,
    [Parameter(Mandatory)][string]$Model,
    [string]$Scenario = 'ok',          # chat-completions behaviour, see the switch in the HTTP stand-in
    [string]$HasB = 'yes',
    [string]$CacheOverride = '',
    [string]$InheritPath = 'C:\Windows;C:\Tools',
    [string]$ProxyPre = 'yes',         # yes = something already listens on 8099; no = the started proxy binds; never = it never binds
    [string]$Firewall = 'ok',          # ok | absent | disabled | allow | otherpath | inbound | error
    [string]$ServerDies = 'no',        # yes = the launched server has exited before it ever lists the model
    [double]$LoadSec = 0,              # virtual seconds after launch before the model is listed (-1 = never)
    [string]$SentinelAppears = 'no',   # yes = something else arms the sentinel during the first guard request
    [string]$ModelsStall = 'no',       # yes = while the model is not listed, each :8000 /v3/models GET stalls for its whole bound
    [string]$ProbeStall = 'no',        # yes = the proxy probe (:8099 /v3/models) stalls for its whole bound
    [string]$StopNeverExits = 'no',    # yes = the launched server ignores Stop-Process; WaitForExit uses its whole wait
    [double]$PreLaunchSec = 0,         # virtual seconds spent in sync-harness.ps1 (before the launch check)
    [string]$Out = ''
)
$ErrorActionPreference = 'Stop'
$work = Join-Path ([IO.Path]::GetTempPath()) ('startllm-harness-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $work | Out-Null
Copy-Item -LiteralPath (Join-Path $ScriptDir 'start-llm.ps1') -Destination $work
$libSrc = Join-Path $ScriptDir 'start-llm-lib.ps1'
if (Test-Path -LiteralPath $libSrc) {
    # The shipped Invoke-BoundedHttp has no test seam. In the COPY only, a line is appended that
    # dot-sources a test-only wrapper redefining Invoke-BoundedHttp (the later definition wins in the
    # script's scope), so every start-llm HTTP call is answered by the recorder below.
    Copy-Item -LiteralPath $libSrc -Destination $work
    $wrap = Join-Path $work 'harness-http.ps1'
    Set-Content -LiteralPath $wrap -Encoding utf8 -Value @'
function Invoke-BoundedHttp {
    param([Parameter(Mandatory)][string]$Url, [Parameter(Mandatory)][double]$TimeoutSec, [ValidateSet('GET','POST')][string]$Method = 'GET', [string]$Body)
    if ($TimeoutSec -le 0) { throw "no time left to send the request to $Url" }
    & $global:HarnessHttp $Url $Method $Body $TimeoutSec
}
'@
    Add-Content -LiteralPath (Join-Path $work 'start-llm-lib.ps1') -Value ("`n. '" + $wrap + "'   # harness only")
}
Set-Content -LiteralPath (Join-Path $work 'sync-harness.ps1') -Value "# harness: no-op apart from time`nStart-Sleep -Seconds $PreLaunchSec" -Encoding utf8
$target = Join-Path $work 'start-llm.ps1'

$global:H = [ordered]@{ oldStops = @(); waitMs = @(); probeTimeouts = @(); starts = @(); stops = @(); events = @(); guardTimeouts = @(); firewallQueries = @(); exit = $null; thrown = $null; sentinel = $false; elapsed = $null }
$global:HS = @{ ModelsStall = $ModelsStall; ProbeStall = $ProbeStall; StopNeverExits = $StopNeverExits; SentinelAppears = $SentinelAppears; Scenario = $Scenario; HasB = $HasB; ProxyPre = $ProxyPre; Firewall = $Firewall; ServerDies = $ServerDies; ChatN = 0; ProxyStarted = $false; Stopped = @{} }
# Virtual clock: Get-Date reads it, Start-Sleep and stalled requests advance it, so a 420 s budget
# runs in milliseconds. H.elapsed = virtual seconds from the harness start to the script's end.
$global:HS.T0 = [datetime]::Now; $global:HS.Now = $global:HS.T0; $global:HS.LoadSec = $LoadSec; $global:HS.Launched = $null
$global:HS.Served = switch ($Model) { 'coder-30b' { 'coder-30b' } 'qwen3-14b' { 'qwen3-14b' } 'vision' { 'qwen3-vl-8b' } }
$env:PATH = $InheritPath
if ($CacheOverride) { $env:BLARAI_OVMS_CACHE_DIR = $CacheOverride } else { Remove-Item env:BLARAI_OVMS_CACHE_DIR -ErrorAction SilentlyContinue }
Remove-Item env:MOE_USE_MICRO_GEMM_PREFILL -ErrorAction SilentlyContinue

function global:HEv([string]$e) { $global:H.events += $e }
function global:Test-Path { [CmdletBinding()] param([Parameter(Position = 0)]$Path, $LiteralPath, $PathType, [Parameter(ValueFromRemainingArguments)]$Rest)
    $p = [string]$(if ($Path) { $Path } else { $LiteralPath })
    if ($p -eq 'B:\') { return ($global:HS.HasB -eq 'yes') }
    if ($p -match 'server-should-run') { return $global:H.sentinel }
    if ($p -match 'agentic-blarai-vm-stopped|stopped-vms|\.log$') { return $false }
    return $true }
function global:New-Item { [CmdletBinding()] param([Parameter(ValueFromRemainingArguments)]$Rest) }
function global:Get-ChildItem { [CmdletBinding()] param([Parameter(Position = 0)]$Path, [switch]$Recurse, $Filter, [Parameter(ValueFromRemainingArguments)]$Rest)
    if ($Filter -eq 'openvino_model.xml') { return [pscustomobject]@{ DirectoryName = "$Path\ir" } }
    return $null }
function global:Move-Item { [CmdletBinding()] param([Parameter(ValueFromPipeline)]$In, [Parameter(ValueFromRemainingArguments)]$Rest) process {} }
function global:Remove-Item { [CmdletBinding()] param([Parameter(Position = 0)]$Path, $LiteralPath, [Parameter(ValueFromPipeline)]$In, [switch]$WhatIf, [Parameter(ValueFromRemainingArguments)]$Rest)
    process { $p = [string]$(if ($Path) { $Path } else { $LiteralPath }); if ($p -match 'server-should-run' -and -not $WhatIf) { $global:H.sentinel = $false; HEv 'sentinel-remove' } } }
function global:Set-Content { [CmdletBinding()] param([Parameter(Position = 0)]$Path, [Parameter(Position = 1)]$Value, [switch]$WhatIf, [Parameter(ValueFromRemainingArguments)]$Rest)
    if ([string]$Path -match 'server-should-run' -and -not $WhatIf) { $global:H.sentinel = $true; HEv "sentinel-write:$Value" } }
function global:Add-Content { [CmdletBinding()] param([Parameter(ValueFromRemainingArguments)]$Rest) }
function global:Get-Content { [CmdletBinding()] param([Parameter(ValueFromRemainingArguments)]$Rest) return $null }
function global:Get-Item { [CmdletBinding()] param([Parameter(ValueFromRemainingArguments)]$Rest) return [pscustomobject]@{ Length = 0 } }
# The previously loaded model: one ovms process (PID 1111) the swap is expected to stop -- but only
# after every precondition has passed. Stopping it is recorded in oldStops, apart from stops.
function global:Get-Process { [CmdletBinding()] param([Parameter(Position = 0)]$Name, $Id, [Parameter(ValueFromRemainingArguments)]$Rest)
    if ([string]$Name -eq 'ovms' -and -not $global:HS.OldStopped) { return [pscustomobject]@{ Id = 1111; Name = 'ovms'; OldModel = $true } }
    return $null }
function global:Start-Sleep { [CmdletBinding()] param([double]$Seconds, [double]$Milliseconds, [Parameter(ValueFromRemainingArguments)]$Rest)
    $global:HS.Now = $global:HS.Now.AddSeconds($Seconds + $Milliseconds / 1000.0) }
function global:Get-Date { [CmdletBinding()] param([string]$Format, [Parameter(ValueFromRemainingArguments)]$Rest)
    if ($Format) { return $global:HS.Now.ToString($Format) }; return $global:HS.Now }
function global:Stop-Process { [CmdletBinding()] param([Parameter(ValueFromPipeline)]$In, $Id, $Name, [switch]$Force, [switch]$WhatIf, [Parameter(ValueFromRemainingArguments)]$Rest)
    process {
        if ($WhatIf) { return }
        if ($In -and $In.OldModel) { $global:H.oldStops += $In.Id; $global:HS.OldStopped = $true; HEv "stop-old:$($In.Id)"; return }
        if ($Id) { $global:H.stops += $Id; $global:HS.Stopped[[int]$Id] = $true; HEv "stop:$Id" } } }
function global:Get-NetTCPConnection { [CmdletBinding()] param($LocalPort, $State, [Parameter(ValueFromRemainingArguments)]$Rest)
    if ($LocalPort -eq 8099 -and ($global:HS.ProxyPre -eq 'yes' -or ($global:HS.ProxyStarted -and $global:HS.ProxyPre -ne 'never'))) { return [pscustomobject]@{ OwningProcess = 777 } }
    return $null }
function global:Get-Command { [CmdletBinding()] param([Parameter(Position = 0)]$Name, [switch]$All, $CommandType, [Parameter(ValueFromRemainingArguments)]$Rest)
    if ($Name -in 'pythonw', 'python') {
        # Every PATH folder whose name says python offers an interpreter of that name.
        return @(($env:PATH -split ';') | Where-Object { $_ -match '(?i)python' } | ForEach-Object { [pscustomobject]@{ Source = (Join-Path $_ "$Name.exe") } })
    }
    $splat = @{ Name = $Name }; if ($All) { $splat.All = $true }; if ($CommandType) { $splat.CommandType = $CommandType }
    Microsoft.PowerShell.Core\Get-Command @splat -ErrorAction SilentlyContinue }
function global:Start-Process { [CmdletBinding()] param($FilePath, $ArgumentList, [switch]$PassThru, [Parameter(ValueFromRemainingArguments)]$Rest)
    $global:H.starts += [pscustomobject]@{ FilePath = [string]$FilePath; Args = @($ArgumentList); PATH = $env:PATH; MOE = $env:MOE_USE_MICRO_GEMM_PREFILL }
    if ([string]$FilePath -notmatch '(?i)ovms\.exe$') { $global:HS.ProxyStarted = $true; HEv "proxy-start:$FilePath"; return }
    HEv 'ovms-start'; $global:HS.Launched = $global:HS.Now
    $p = [pscustomobject]@{ Id = 4242; ExitCode = 0 }
    $p | Add-Member ScriptProperty HasExited { ([bool]$global:HS.Stopped[4242] -and $global:HS.StopNeverExits -ne 'yes') -or $global:HS.ServerDies -eq 'yes' }
    $p | Add-Member ScriptMethod WaitForExit { param($ms)
        $global:H.waitMs += $ms
        if ($global:HS.StopNeverExits -eq 'yes') { $global:HS.Now = $global:HS.Now.AddMilliseconds($ms); return $false }
        [bool]$global:HS.Stopped[4242] }
    if ($PassThru) { return $p } }

# Firewall stand-ins (start-llm's outbound-block check). -Firewall picks one shape:
#   ok | multi-ok (rule Private,Public on Private) | no-network (no active network, rule Any)
#   absent | disabled | allow | otherpath | inbound | error | domain-only (rule Domain on Private)
#   no-network-domain | remote-addr | remote-port | local-port | protocol | iftype
#   fw-off (Private profile disabled) | local-not-merged (AllowLocalFirewallRules False)
#   profile-error | scope-error
#   local-addr | local-user | remote-user | remote-machine | service | package
#   security-error | service-error (that filter's query fails, non-terminating like the real cmdlet)
#   security-two (two security filters, the second narrowed to one local user)
function global:Get-NetConnectionProfile { [CmdletBinding()] param([Parameter(ValueFromRemainingArguments)]$Rest)
    if ($global:HS.Firewall -in 'no-network', 'no-network-domain') { return @() }
    return [pscustomobject]@{ InterfaceAlias = 'Wi-Fi'; NetworkCategory = 'Private' } }
function global:Get-NetFirewallProfile { [CmdletBinding()] param($PolicyStore, $Name, [Parameter(ValueFromRemainingArguments)]$Rest)
    if ($global:HS.Firewall -eq 'profile-error') { throw 'Access is denied.' }
    foreach ($n in 'Domain', 'Private', 'Public') {
        [pscustomobject]@{ Name = $n
            Enabled = $(if ($global:HS.Firewall -eq 'fw-off' -and $n -eq 'Private') { 'False' } else { 'True' })
            AllowLocalFirewallRules = $(if ($global:HS.Firewall -eq 'local-not-merged' -and $n -eq 'Private') { 'False' } else { 'NotConfigured' }) }
    } }
function global:Get-NetFirewallApplicationFilter { [CmdletBinding()] param($Program, $PolicyStore, [Parameter(ValueFromRemainingArguments)]$Rest)
    $global:H.firewallQueries += [string]$Program
    switch ($global:HS.Firewall) {
        'error'     { throw 'Access is denied.' }
        'absent'    { return @() }
        'otherpath' { return [pscustomobject]@{ Program = 'C:\some\other\ovms.exe'; RuleMode = 'otherpath' } }
        'package'   { return [pscustomobject]@{ Program = [string]$Program; RuleMode = 'package'; Package = 'S-1-15-2-1111111111-2222222222-3333333333-4444444444-5555555555-6666666666-7777777777' } }
        default     { return [pscustomobject]@{ Program = [string]$Program; RuleMode = $global:HS.Firewall; Package = $null } }
    } }
function global:Get-NetFirewallRule { [CmdletBinding()] param([Parameter(ValueFromPipeline)]$AssociatedNetFirewallApplicationFilter, [Parameter(ValueFromRemainingArguments)]$Rest)
    process {
        $m = $AssociatedNetFirewallApplicationFilter.RuleMode
        [pscustomobject]@{ DisplayName = 'Block OVMS (harness)'; RuleMode = $m; PolicyStoreSourceType = 'Local'
            Enabled = $(if ($m -eq 'disabled') { 'False' } else { 'True' })
            Action = $(if ($m -eq 'allow') { 'Allow' } else { 'Block' })
            Direction = $(if ($m -eq 'inbound') { 'Inbound' } else { 'Outbound' })
            Profile = $(switch ($m) { 'domain-only' { 'Domain' } 'no-network-domain' { 'Domain' } 'multi-ok' { 'Private, Public' } default { 'Any' } }) }
    } }
function global:Get-NetFirewallAddressFilter { [CmdletBinding()] param([Parameter(ValueFromPipeline)]$AssociatedNetFirewallRule, [Parameter(ValueFromRemainingArguments)]$Rest)
    process { if ($AssociatedNetFirewallRule.RuleMode -eq 'scope-error') { throw 'Access is denied.' }
        [pscustomobject]@{ RemoteAddress = $(if ($AssociatedNetFirewallRule.RuleMode -eq 'remote-addr') { '10.0.0.0/8' } else { 'Any' }); LocalAddress = $(if ($AssociatedNetFirewallRule.RuleMode -eq 'local-addr') { '192.168.1.50' } else { 'Any' }) } } }
function global:Get-NetFirewallPortFilter { [CmdletBinding()] param([Parameter(ValueFromPipeline)]$AssociatedNetFirewallRule, [Parameter(ValueFromRemainingArguments)]$Rest)
    process { $m = $AssociatedNetFirewallRule.RuleMode
        [pscustomobject]@{ Protocol = $(if ($m -in 'protocol', 'remote-port', 'local-port') { 'TCP' } else { 'Any' })
            RemotePort = $(if ($m -eq 'remote-port') { '443' } else { 'Any' }); LocalPort = $(if ($m -eq 'local-port') { '5000' } else { 'Any' }) } } }
function global:Get-NetFirewallInterfaceTypeFilter { [CmdletBinding()] param([Parameter(ValueFromPipeline)]$AssociatedNetFirewallRule, [Parameter(ValueFromRemainingArguments)]$Rest)
    process { [pscustomobject]@{ InterfaceType = $(if ($AssociatedNetFirewallRule.RuleMode -eq 'iftype') { 'Wireless' } else { 'Any' }) } } }
function global:Get-NetFirewallSecurityFilter { [CmdletBinding()] param([Parameter(ValueFromPipeline)]$AssociatedNetFirewallRule, [Parameter(ValueFromRemainingArguments)]$Rest)
    process { $m = $AssociatedNetFirewallRule.RuleMode
        if ($m -eq 'security-error') { Write-Error -Message 'Access is denied.' -Category PermissionDenied; return }
        if ($m -eq 'security-two') { [pscustomobject]@{ LocalUser = 'Any'; RemoteUser = 'Any'; RemoteMachine = 'Any' }
            [pscustomobject]@{ LocalUser = 'O:LSD:(A;;CC;;;S-1-5-21-1-2-3-1001)'; RemoteUser = 'Any'; RemoteMachine = 'Any' }; return }
        [pscustomobject]@{ Authentication = 'NotRequired'; Encryption = 'NotRequired'; OverrideBlockRules = 'False'
            LocalUser = $(if ($m -eq 'local-user') { 'O:LSD:(A;;CC;;;S-1-5-21-1-2-3-1001)' } else { 'Any' })
            RemoteUser = $(if ($m -eq 'remote-user') { 'O:LSD:(A;;CC;;;S-1-5-21-1-2-3-1002)' } else { 'Any' })
            RemoteMachine = $(if ($m -eq 'remote-machine') { 'O:LSD:(A;;CC;;;S-1-5-21-1-2-3-1003)' } else { 'Any' }) } } }
function global:Get-NetFirewallServiceFilter { [CmdletBinding()] param([Parameter(ValueFromPipeline)]$AssociatedNetFirewallRule, [Parameter(ValueFromRemainingArguments)]$Rest)
    process { $m = $AssociatedNetFirewallRule.RuleMode
        if ($m -eq 'service-error') { Write-Error -Message 'Access is denied.' -Category PermissionDenied; return }
        [pscustomobject]@{ Service = $(if ($m -eq 'service') { 'wuauserv' } else { 'Any' }) } } }

# HTTP stand-in: the copied lib's Invoke-BoundedHttp is redefined to call this (see above); a script
# without the lib (the base revision) uses Invoke-WebRequest, shadowed below with the same answers.
$global:HarnessHttp = {
    param($Url, $Method, $Body, $TimeoutSec)
    if ($Url -match '/v3/models$') {
        if ($global:HS.ServerDies -eq 'yes') { throw 'No connection could be made because the target machine actively refused it.' }
        $loaded = $global:HS.LoadSec -ge 0 -and $global:HS.Launched -and ($global:HS.Now - $global:HS.Launched).TotalSeconds -ge $global:HS.LoadSec
        if ($Url -match ':8000/' -and -not $global:HS.Launched) { $loaded = $true }   # pre-launch query: the old model
        if ($Url -match ':8099/') {
            $global:H.probeTimeouts += $TimeoutSec
            if ($global:HS.ProbeStall -eq 'yes') { $global:HS.Now = $global:HS.Now.AddSeconds($TimeoutSec); throw "no complete answer from $Url within $TimeoutSec s (wall clock)" }
        }
        if (-not $loaded) {
            if ($global:HS.ModelsStall -eq 'yes') { $global:HS.Now = $global:HS.Now.AddSeconds($TimeoutSec); throw "no complete answer from $Url within $TimeoutSec s (wall clock)" }
            return '{"data":[]}' }
        return ('{"data":[{"id":"' + $global:HS.Served + '"}]}') }
    if ($Url -match '/v3/chat/completions$') {
        $global:HS.ChatN++; $n = $global:HS.ChatN; $global:H.guardTimeouts += $TimeoutSec; HEv "guard:$n"
        if ($n -eq 1 -and $global:HS.SentinelAppears -eq 'yes') { $global:H.sentinel = $true; HEv 'sentinel-write-by-other' }
        if ($global:HS.Stopped[4242]) { throw 'No connection could be made because the target machine actively refused it.' }
        $ok = '{"choices":[{"message":{"role":"assistant","content":"ready"},"finish_reason":"length"}]}'
        switch ($global:HS.Scenario) {
            'ok'                     { return $ok }
            'once-hang'              { if ($n -eq 1) { return $ok } else { $global:HS.Now = $global:HS.Now.AddSeconds($TimeoutSec); throw "no complete answer from $Url within $TimeoutSec s (wall clock)" } }
            'hang'                   { $global:HS.Now = $global:HS.Now.AddSeconds($TimeoutSec); throw "no complete answer from $Url within $TimeoutSec s (wall clock)" }
            'empty-body'             { return '' }
            'error-json'             { return '{"error":{"message":"Mediapipe execution failed","type":"server_error"}}' }
            'empty-second'           { if ($n -eq 1) { return $ok } else { return '{"choices":[{"message":{"role":"assistant","content":""},"finish_reason":"stop"}]}' } }
            'trunc-second'           { if ($n -eq 1) { return $ok } else { return '{"choices":[{"message":{"role":"assistant","content":"Re"},"finish_reason":"unknown"}],"usage":{"completion_tokens":1}}' } }
            'error-plus-choice'      { return '{"error":"x","choices":[{"message":{"content":" . "},"finish_reason":"stop"}]}' }
            'null-content-reasoning' { return '{"choices":[{"message":{"role":"assistant","content":null,"reasoning_content":"thinking"},"finish_reason":"length"}]}' }
            'dead'                   { throw 'No connection could be made because the target machine actively refused it.' }
        }
    }
    throw "harness: unexpected request $Method $Url"
}
function global:Invoke-WebRequest { [CmdletBinding()] param($Uri, $Method, $ContentType, $Body, $TimeoutSec, [switch]$UseBasicParsing, [Parameter(ValueFromRemainingArguments)]$Rest)
    return [pscustomobject]@{ Content = (& $global:HarnessHttp $Uri $Method $Body $TimeoutSec) } }

$global:H.output = ''
try { $global:H.output = (& $target -Model $Model -Force *>&1 | Out-String); $global:H.exit = $LASTEXITCODE } catch { $global:H.thrown = $_.Exception.Message }
$global:H.elapsed = [math]::Round(($global:HS.Now - $global:HS.T0).TotalSeconds, 2)
Microsoft.PowerShell.Management\Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
$res = [pscustomobject]$global:H
if ($Out) { [IO.File]::WriteAllText($Out, ($res | ConvertTo-Json -Depth 6)) } else { $res | ConvertTo-Json -Depth 6 }
