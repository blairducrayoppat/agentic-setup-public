# start-llm-lib.ps1 - the pure parts of start-llm.ps1, dot-sourced by it and by test-start-llm.ps1.
#
# Nothing here starts, stops or reads a process, a port or the disk, so every function can be driven
# by a test with fixed inputs. start-llm.ps1 owns the settings (the server folder for each model at
# the top of that script) and all side effects; these functions only turn settings into the exact
# command line, folder names and verdicts the script then acts on.

# ---------------------------------------------------------------------------------------------
# Readiness guard bounds (BlarAI Vikunja #1610).
#
# A server that answers one request and then hangs must never be reported READY. After the model
# loads and the tool-call proxy is verified, start-llm sends TWO tiny chat requests through the
# proxy; both must answer with content inside these bounds or the start fails.
#
# Derived from the measured figures in the 2026-12-11 serving reports (BlarAI-worktrees
# _ov2026.5-run/codercheck-report.md and coderfix-report.md):
#   first request after load: up to 39.66 s (production start, warm compile cache, codercheck T1b);
#   later small requests: 1.78-8.58 s on the 2026.5.1 server (coderfix N1, N1r, E2).
# Bounds are about 3x those figures. The wedge they catch never answers at all (300 s observed,
# 0 bytes), so the margin costs nothing on the failure path except the wait itself.
# Each bound is a WALL-CLOCK limit the script enforces itself (Invoke-BoundedHttp): it covers
# connect, headers and the whole body, so a server that sends headers and then stalls, or drips
# bytes, still ends at the bound. Each request is further capped by the script's own deadline.
$AnswerGuardFirstTimeoutSec = 120
$AnswerGuardNextTimeoutSec  = 30
$AnswerGuardMaxTokens       = 8

# ---------------------------------------------------------------------------------------------
# start-llm's time budget (BlarAI Vikunja #1610).
#
# There are TWO clocks. BlarAI's swap driver runs `start-llm.ps1 -Force` under its own 480 s
# subprocess timeout (BlarAI shared/fleet/swap_ops.py START_LLM_TIMEOUT_S), which starts when it
# spawns pwsh and kills ONLY pwsh -- a server start-llm launched would survive that kill. So
# start-llm must end every failed start itself, with the server stopped, before 480 s:
#   * $StartLlmBudgetSec counts from the FIRST LINE of start-llm.ps1 (interactive runs restart it
#     after the memory assistant, whose wait is a human's). Every step after it -- stopping the old
#     model, launching, the load poll, the proxy start and probe, the answer guard -- is capped by
#     this one deadline.
#   * $StartLlmStopReserveSec is the most the failure path may then spend stopping the server
#     (Stop-Process + WaitForExit) after the deadline.
# Worst case: 420 + 20 (stop) + about 2 s of step granularity and log tail = about 442 s after the
# script's first line, plus pwsh startup before it (under 2 s here) -- about 36 s inside BlarAI's 480.
# Load time measured: cold 2026.5.1 about 117 s, cold 2026.3.1 about 289 s (#747); warm about 12-45 s.
# agentic-setup keeps no timeout registry of its own (see fleet-lib.ps1).
$StartLlmBudgetSec      = 420
$StartLlmStopReserveSec = 20
$StartLlmMinLaunchSec   = 60    # refuse to launch a server with less than this left of the budget

function Get-OvmsServeSettings {
    <#
    Per-model serving settings that decide the OVMS command line: which server folder, KV pool
    size (--cache_size, GB), MoE expert offload ratio ($null = none), and whether the two-request
    answer guard runs. The folders themselves come from start-llm.ps1's settings at the top of
    the script, passed in here, so each folder is named in one place (there is no working
    one-line rollback of the coder: see the ROLLBACK note there).
    #>
    param(
        [Parameter(Mandatory)][ValidateSet('coder-30b','qwen3-14b','vision')][string]$Model,
        [Parameter(Mandatory)][string]$CoderOvmsDir,
        [Parameter(Mandatory)][string]$DefaultOvmsDir
    )
    switch ($Model) {
        'coder-30b' {
            # No OFFLOAD_RATIO: with it, 2026.3.1 answers one request and then never again, and
            # 2026.5.1 crashes on the first request with "out of GPU resources" (coderfix-report,
            # 2026-12-11). Without it, 2026.5.1 at cache_size 4 served 11/11 twice from cold and
            # 40/40 in an endurance run up to 37k-token prompts. cache_size 1 must not be used on
            # 2026.5.1: at about 19k tokens of context it returns truncated, then EMPTY, answers
            # with HTTP 200 (same report, E1).
            return [pscustomobject]@{ OvmsDir = $CoderOvmsDir; CacheSizeGB = '4'; OffloadRatio = $null; AnswerGuard = $true }
        }
        'qwen3-14b' { return [pscustomobject]@{ OvmsDir = $DefaultOvmsDir; CacheSizeGB = '2'; OffloadRatio = $null; AnswerGuard = $false } }
        'vision'    { return [pscustomobject]@{ OvmsDir = $DefaultOvmsDir; CacheSizeGB = '2'; OffloadRatio = $null; AnswerGuard = $false } }
    }
}

function Get-OvmsCompileCacheDir {
    <#
    The compiled-kernel cache folder (forward slashes: it travels inside plugin_config JSON).
    Base folder, in order: BLARAI_OVMS_CACHE_DIR if set, else B:/blarai/ovms-model-cache when B:
    exists (#1484), else <state>/ovms-model-cache. Then a VERSION SUFFIX taken from the server
    folder's name, so two OVMS builds never share compiled blobs:
        server folder ...\ovms             -> base unchanged (the 2026.3.1 folder, still used by qwen3-14b and vision)
        server folder ...\ovms-2026.5.1    -> base + '-2026.5.1'
        server folder ...\<other name>     -> base + '-<other name>'
    #>
    param(
        [Parameter(Mandatory)][string]$OvmsDir,
        [string]$OverrideDir,
        [bool]$HasBDrive,
        [Parameter(Mandatory)][string]$StateDir
    )
    $base = if ($OverrideDir) { $OverrideDir }
            elseif ($HasBDrive) { 'B:/blarai/ovms-model-cache' }
            else { Join-Path $StateDir 'ovms-model-cache' }
    $base = $base -replace '\\','/'
    $leaf = Split-Path ($OvmsDir.TrimEnd('\','/')) -Leaf
    $suffix = if ($leaf -ieq 'ovms') { '' }
              elseif ($leaf -like 'ovms-*') { $leaf.Substring(4) }
              else { '-' + $leaf }
    # No suffix: the base exactly as given, trailing slash and all (byte-identical to the launch
    # before #1610). A suffix is appended to the folder NAME, so only then is a trailing / dropped.
    if (-not $suffix) { return $base }
    return $base.TrimEnd('/') + $suffix
}

function New-OvmsPluginJson {
    <#
    The --plugin_config value. THE BACKSLASHES ARE LOAD-BEARING: Start-Process -ArgumentList does
    not escape embedded double quotes, so \" is what makes the child receive a real quote (see the
    comment at the call site in start-llm.ps1). Offload is added only when a ratio is given.
    #>
    param([Parameter(Mandatory)][string]$CacheDir, [string]$OffloadRatio)
    $json = '{\"CACHE_DIR\":\"' + $CacheDir + '\"'
    if ($OffloadRatio) { $json += ',\"OFFLOAD_RATIO\":\"' + $OffloadRatio + '\"' }
    return $json + '}'
}

function New-OvmsArgs {
    <# The OVMS argument list, in the order start-llm has always passed it. #>
    param(
        [Parameter(Mandatory)][string]$ModelPath,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$CacheSizeGB,
        [Parameter(Mandatory)][string]$PluginJson,
        [string[]]$Extra = @()
    )
    return @('--rest_port','8000','--rest_bind_address','127.0.0.1','--model_path',$ModelPath,'--model_name',$Name,
             '--task','text_generation','--target_device','GPU','--cache_size',$CacheSizeGB,
             '--plugin_config',$PluginJson) + $Extra
}

function Get-OvmsPythonPath {
    <#
    PATH for the OVMS child: the selected server's own python folder must come before any OTHER
    OVMS install's python folder (#1497: the python_on build dies with STATUS_DLL_NOT_FOUND
    without its own DLLs). Same rule as before #1610 wherever that already holds:
      * folder not on PATH          -> prepended ("<dir>;<PATH>"), nothing else touched;
      * folder on PATH, and no other ovms*\python entry ahead of it -> PATH unchanged.
    Only when another OVMS install's python folder precedes it is that one entry moved to the
    front; every other entry, empty ones included, keeps its place and spelling.
    Returns PythonDir, Present (whether the folder exists) and Path (unchanged when absent).
    #>
    param([Parameter(Mandatory)][string]$OvmsDir, [string]$CurrentPath, [bool]$PythonDirExists)
    $pyDir = Join-Path $OvmsDir 'python'
    if (-not $PythonDirExists) { return [pscustomobject]@{ PythonDir = $pyDir; Present = $false; Path = $CurrentPath } }
    $parts = @($CurrentPath -split ';')
    if ($parts -notcontains $pyDir) { return [pscustomobject]@{ PythonDir = $pyDir; Present = $true; Path = "$pyDir;$CurrentPath" } }
    $at = [array]::FindIndex([string[]]$parts, [Predicate[string]] { param($e) $e -ieq $pyDir })
    $shadowed = $false
    for ($i = 0; $i -lt $at; $i++) { if ($parts[$i] -match '(?i)(^|[\\/])ovms[^\\/]*[\\/]python[\\/]?$') { $shadowed = $true; break } }
    if (-not $shadowed) { return [pscustomobject]@{ PythonDir = $pyDir; Present = $true; Path = $CurrentPath } }
    $rest = for ($i = 0; $i -lt $parts.Count; $i++) { if ($i -ne $at) { $parts[$i] } }
    return [pscustomobject]@{ PythonDir = $pyDir; Present = $true; Path = (@($pyDir) + @($rest)) -join ';' }
}

function Test-ChatAnswerBody {
    <#
    True only for a COMPLETE OpenAI chat-completions answer: no top-level `error` member,
    finish_reason one of stop / length / tool_calls, and non-blank content or a tool call.
    finish_reason "unknown" with a cut-off answer is how a full KV pool first shows (coderfix E1).
    #>
    param([string]$Body)
    if (-not $Body) { return $false }
    try { $j = $Body | ConvertFrom-Json -ErrorAction Stop } catch { return $false }
    if ($j.PSObject.Properties.Name -contains 'error') { return $false }
    $choice = @($j.choices) | Select-Object -First 1
    if (-not $choice -or ([string]$choice.finish_reason) -notin @('stop', 'length', 'tool_calls')) { return $false }
    if (-not $choice -or -not $choice.message) { return $false }
    if ($choice.message.content -and ([string]$choice.message.content).Trim()) { return $true }
    if ($choice.message.tool_calls -and @($choice.message.tool_calls).Count -gt 0) { return $true }
    return $false
}

function Test-OvmsAnswersTwice {
    <#
    The readiness guard's decision. -Invoke is called as & $Invoke <timeoutSec> and must return the
    response body (string) or throw; a throw, an empty or answerless body counts as no answer.
    Each request's bound is min(its bound, seconds left before -Deadline); with none left the
    request is not sent and the guard fails. NEVER throws: start-llm calls it inside the READY
    poll's try/catch, where a throw would be swallowed and the load retried.
    Returns Ready, Answered (0-2), Seconds (per request) and Detail (why it failed, or '').
    #>
    param(
        [Parameter(Mandatory)][scriptblock]$Invoke,
        [int]$FirstTimeoutSec = $AnswerGuardFirstTimeoutSec,
        [int]$NextTimeoutSec  = $AnswerGuardNextTimeoutSec,
        [datetime]$Deadline   = [datetime]::MaxValue,
        [scriptblock]$Now     = { Get-Date }
    )
    $answered = 0
    $secs = @()
    foreach ($i in 1, 2) {
        $bound = if ($i -eq 1) { $FirstTimeoutSec } else { $NextTimeoutSec }
        try {
            $left = [int][math]::Floor(($Deadline - (& $Now)).TotalSeconds)
            if ($left -lt $bound) { $bound = $left }
        } catch { }
        if ($bound -le 0) {
            return [pscustomobject]@{ Ready = $false; Answered = $answered; Seconds = $secs
                Detail = "request $i was not sent: start-llm's load deadline had passed" }
        }
        $t0 = & $Now
        $body = $null; $err = $null
        try { $body = & $Invoke $bound } catch { $err = $_.Exception.Message }
        $el = [math]::Round(((& $Now) - $t0).TotalSeconds, 2)
        $secs += $el
        if ($err) {
            return [pscustomobject]@{ Ready = $false; Answered = $answered; Seconds = $secs
                Detail = "request $i of 2 got no answer within $bound s ($el s elapsed): $err" }
        }
        if (-not (Test-ChatAnswerBody ([string]$body))) {
            return [pscustomobject]@{ Ready = $false; Answered = $answered; Seconds = $secs
                Detail = "request $i of 2 answered after $el s but not with a complete answer (needs no error member, finish_reason stop/length/tool_calls, and content or a tool call)" }
        }
        $answered++
    }
    return [pscustomobject]@{ Ready = $true; Answered = $answered; Seconds = $secs; Detail = '' }
}

function New-AnswerGuardBody {
    <# The guard's tiny request: temperature 0, a handful of tokens, no tools. #>
    param([Parameter(Mandatory)][string]$Name, [int]$MaxTokens = $AnswerGuardMaxTokens)
    return (@{
        model       = $Name
        messages    = @(@{ role = 'user'; content = 'Reply with the single word: ready' })
        max_tokens  = $MaxTokens
        temperature = 0
        stream      = $false
    } | ConvertTo-Json -Depth 5 -Compress)
}

function Invoke-BoundedHttp {
    <#
    One HTTP request under a HARD wall-clock limit of -TimeoutSec, enforced here rather than by
    the HTTP stack: the request is started as a task that completes only when the WHOLE body has
    been read (HttpCompletionOption.ResponseContentRead), and the caller waits on that task for at
    most -TimeoutSec. On expiry the client is disposed (which aborts the connection) and this
    throws. So no bytes, headers-then-stall, a partial body then a stall, and a slow drip all end
    at the bound. Invoke-WebRequest's -TimeoutSec does not do this: in pwsh 7.7 it bounds the
    connection, not the body read. Returns the body; a non-2xx status throws.
    #>
    param(
        [Parameter(Mandatory)][string]$Url,
        [Parameter(Mandatory)][double]$TimeoutSec,
        [ValidateSet('GET','POST')][string]$Method = 'GET',
        [string]$Body
    )
    if ($TimeoutSec -le 0) { throw "no time left to send the request to $Url" }
    $client = [System.Net.Http.HttpClient]::new()
    $client.Timeout = [System.Threading.Timeout]::InfiniteTimeSpan   # the bound is the Wait below
    $cts = [System.Threading.CancellationTokenSource]::new()
    try {
        $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::new($Method), $Url)
        if ($Method -eq 'POST') { $req.Content = [System.Net.Http.StringContent]::new([string]$Body, [Text.Encoding]::UTF8, 'application/json') }
        $task = $client.SendAsync($req, [System.Net.Http.HttpCompletionOption]::ResponseContentRead, $cts.Token)
        $done = $false
        try { $done = $task.Wait([TimeSpan]::FromSeconds($TimeoutSec)) }
        catch { throw "request to $Url failed: $($_.Exception.GetBaseException().Message)" }
        if (-not $done) { $cts.Cancel(); throw "no complete answer from $Url within $TimeoutSec s (wall clock)" }
        $resp = $task.Result
        $text = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()   # already buffered in full
        if (-not $resp.IsSuccessStatusCode) { throw "HTTP $([int]$resp.StatusCode) from $Url" }
        return $text
    } finally {
        $cts.Dispose(); $client.Dispose()
    }
}

function New-AnswerGuardInvoker {
    <#
    The real HTTP call the guard makes, as a scriptblock for Test-OvmsAnswersTwice: POST the tiny
    request to -Url under Invoke-BoundedHttp's hard wall-clock limit and return the body. A non-2xx
    status, a refused connection or running out of time throws, which the guard counts as no answer.
    #>
    param([Parameter(Mandatory)][string]$Url, [Parameter(Mandatory)][string]$Name, [int]$MaxTokens = $AnswerGuardMaxTokens)
    $body = New-AnswerGuardBody -Name $Name -MaxTokens $MaxTokens
    $http = ${function:Invoke-BoundedHttp}   # captured: a closure cannot see script-scope functions
    return {
        param($TimeoutSec)
        & $http -Url $Url -Method POST -Body $body -TimeoutSec $TimeoutSec
    }.GetNewClosure()
}

function Test-OvmsOutboundBlocked {
    <#
    Fail-closed egress precondition for launching -Exe (BlarAI Vikunja #1610, review findings 5 and A).
    Returns [pscustomobject]@{ Blocked; Detail }. Blocked is $true only when ONE firewall rule blocks
    ALL outbound traffic of -Exe on this machine NOW:
      * the rule names exactly -Exe (as this script spells it: the query is spelling-exact) and is
        Enabled, Action Block, Direction Outbound;
      * its profile covers every currently active network profile (Get-NetConnectionProfile);
        with no active network profile, only Profile Any is accepted;
      * no scope narrows it: remote and local address, protocol, remote and local port, interface
        type, local user, remote user, remote machine and service all Any, and no app package
        (a Package SID limits the rule to one packaged app);
      * the firewall itself is enabled for each active profile, and when the rule lives in the
        local store, local rules are merged for those profiles (AllowLocalFirewallRules not False)
        -- read from the effective policy (ActiveStore), so a GPO that disables either is seen.
    Anything else, including any query that fails or returns something unexpected, is
    Blocked = $false with a message naming what failed. The rules are created by
    scripts/elevated-hardening.ps1 (one per server folder). Every query here is readable without
    elevation. Never throws.
    #>
    param([Parameter(Mandatory)][string]$Exe)
    $fix = "Run scripts\elevated-hardening.ps1 as administrator (it creates one outbound Block rule per server folder, Profile Any, no address or port scope), then start again."
    $no = { param($why) [pscustomobject]@{ Blocked = $false; Detail = "$why. $fix" } }
    try { $want = [IO.Path]::GetFullPath($Exe) } catch { $want = $Exe }

    # Which network profiles are active now, and is the firewall on (and merging local rules) for each?
    try {
        $active = @(Get-NetConnectionProfile -ErrorAction Stop | ForEach-Object {
            switch ([string]$_.NetworkCategory) { 'DomainAuthenticated' { 'Domain' } 'Private' { 'Private' } 'Public' { 'Public' } default { throw "unexpected network category '$_'" } }
        } | Sort-Object -Unique)
    } catch {
        if ($_.CategoryInfo.Category -ne 'ObjectNotFound') { return (& $no "the active network profiles could not be read ($($_.Exception.Message))") }
        $active = @()   # no connected network
    }
    try { $fwProfiles = @(Get-NetFirewallProfile -PolicyStore ActiveStore -ErrorAction Stop) }
    catch { return (& $no "the firewall profiles could not be read ($($_.Exception.Message))") }
    $checkProfiles = if ($active.Count) { $active } else { @('Domain', 'Private', 'Public') }

    try {
        $filters = @(Get-NetFirewallApplicationFilter -Program $Exe -ErrorAction Stop)
    } catch {
        if ($_.CategoryInfo.Category -ne 'ObjectNotFound') { return (& $no "the firewall rules for $Exe could not be read ($($_.Exception.Message))") }
        $filters = @()   # the query worked and found no rule for this program
    }
    $seen = @()
    foreach ($f in $filters) {
        $prog = [Environment]::ExpandEnvironmentVariables([string]$f.Program)
        try { $prog = [IO.Path]::GetFullPath($prog) } catch { }
        if (-not [string]::Equals($prog, $want, [StringComparison]::OrdinalIgnoreCase)) { continue }
        try { $rules = @($f | Get-NetFirewallRule -ErrorAction Stop) } catch {
            return (& $no "the firewall rule for $Exe could not be read ($($_.Exception.Message))")
        }
        foreach ($r in $rules) {
            $name = "'$($r.DisplayName)'"
            if (-not ([string]$r.Enabled -eq 'True' -and [string]$r.Action -eq 'Block' -and [string]$r.Direction -eq 'Outbound')) {
                $seen += "$name is not an enabled outbound Block rule (enabled=$($r.Enabled) action=$($r.Action) direction=$($r.Direction))"; continue
            }
            $rp = @(([string]$r.Profile) -split ',\s*' | Where-Object { $_ })
            if ($rp -notcontains 'Any') {
                $active0 = if ($active.Count) { $active } else { @('(no active network: Any required)') }
                $missing = @($active0 | Where-Object { $rp -notcontains $_ })
                if ($missing.Count) { $seen += "$name covers profile(s) $($rp -join ',') but not active $($missing -join ',')"; continue }
            }
            try {
                $af = @($r | Get-NetFirewallAddressFilter -ErrorAction Stop)
                $pf = @($r | Get-NetFirewallPortFilter -ErrorAction Stop)
                $if = @($r | Get-NetFirewallInterfaceTypeFilter -ErrorAction Stop)
                $sf = @($r | Get-NetFirewallSecurityFilter -ErrorAction Stop)
                $vf = @($r | Get-NetFirewallServiceFilter -ErrorAction Stop)
            } catch { return (& $no "the scope of firewall rule $name could not be read ($($_.Exception.Message))") }
            $scope = @()
            if ($af.Count -ne 1 -or (@($af[0].RemoteAddress) -join ',') -ne 'Any') { $scope += "remote address $(@($af.RemoteAddress) -join ',')" }
            if ($af.Count -eq 1 -and (@($af[0].LocalAddress) -join ',') -ne 'Any') { $scope += "local address $(@($af[0].LocalAddress) -join ',')" }
            if ($pf.Count -ne 1 -or [string]$pf[0].Protocol -ne 'Any') { $scope += "protocol $(@($pf.Protocol) -join ',')" }
            if ($pf.Count -eq 1 -and (@($pf[0].RemotePort) -join ',') -ne 'Any') { $scope += "remote port $(@($pf[0].RemotePort) -join ',')" }
            if ($pf.Count -eq 1 -and (@($pf[0].LocalPort) -join ',') -ne 'Any') { $scope += "local port $(@($pf[0].LocalPort) -join ',')" }
            if ($if.Count -ne 1 -or [string]$if[0].InterfaceType -ne 'Any') { $scope += "interface type $(@($if.InterfaceType) -join ',')" }
            if ($sf.Count -ne 1) { $scope += "security filter count $($sf.Count)" }
            else {
                foreach ($k in 'LocalUser', 'RemoteUser', 'RemoteMachine') {
                    if ([string]$sf[0].$k -ne 'Any') { $scope += "$k '$($sf[0].$k)'" }
                }
            }
            if ($vf.Count -ne 1 -or [string]$vf[0].Service -ne 'Any') { $scope += "service $(@($vf.Service) -join ',')" }
            if (-not [string]::IsNullOrEmpty([string]$f.Package)) { $scope += "package $($f.Package)" }
            if ($scope.Count) { $seen += "$name is narrowed to $($scope -join '; ') (all must be Any)"; continue }
            $off = @()
            foreach ($pn in $checkProfiles) {
                $fp = @($fwProfiles | Where-Object { [string]$_.Name -eq $pn })
                if ($fp.Count -ne 1) { $off += "$pn profile not found in the effective policy"; continue }
                if ([string]$fp[0].Enabled -ne 'True') { $off += "the firewall is OFF for the $pn profile" }
                if ([string]$r.PolicyStoreSourceType -eq 'Local' -and [string]$fp[0].AllowLocalFirewallRules -eq 'False') { $off += "the $pn profile does not apply local rules (AllowLocalFirewallRules False, usually Group Policy)" }
            }
            if ($off.Count) { return (& $no "$name exists but cannot block now: $($off -join '; ')") }
            return [pscustomobject]@{ Blocked = $true; Detail = "outbound blocked by $name (profiles $($rp -join ','), active $(if ($active.Count) { $active -join ',' } else { 'none' }), no scope)" }
        }
    }
    if ($seen.Count) { return (& $no "no firewall rule blocks all outbound traffic of $Exe ($($seen -join '; '))") }
    return (& $no "no firewall rule names exactly $Exe -- the rule must name the exe exactly as start-llm spells it (`$CoderOvmsDir / `$DefaultOvmsDir + \ovms.exe)")
}
