# test-start-llm.ps1 - tests for the pure parts of start-llm.ps1 (start-llm-lib.ps1) and for how
# start-llm.ps1 wires them (BlarAI Vikunja #1610). Starts no model server and touches no real port:
# the one HTTP case runs against a throwaway local Python server on a free loopback port.
#
# Usage:  pwsh -NoProfile -File scripts\test-start-llm.ps1
# Exit 0 = every case passed, 1 = a case failed, 2 = the suite could not run.

# -ScriptDir: the folder holding the start-llm.ps1 + start-llm-lib.ps1 under test (default: this
# one). Lets a mutation run test a modified copy with this suite, the harness and git unchanged.
param([string]$ScriptDir = $PSScriptRoot)
$ErrorActionPreference = 'Stop'
$lib    = Join-Path $ScriptDir 'start-llm-lib.ps1'
$script = Join-Path $ScriptDir 'start-llm.ps1'
foreach ($f in @($lib, $script)) { if (-not (Test-Path -LiteralPath $f)) { Write-Host "FATAL: $f not found" -ForegroundColor Red; exit 2 } }
. $lib

$failures = [System.Collections.Generic.List[string]]::new()
$passed = 0
function Check([bool]$Condition, [string]$Name) {
    if ($Condition) { $script:passed++; Write-Host "  ok   $Name" } else { $script:failures.Add($Name); Write-Host "  FAIL $Name" -ForegroundColor Red }
}
function Section([string]$t) { Write-Host ''; Write-Host "== $t" -ForegroundColor Cyan }

# Build the launch exactly as start-llm.ps1 does, from its settings.
function Get-Launch([string]$Model, [string]$CoderDir, [string]$DefaultDir, [string]$Override = '', [bool]$HasB = $true, [string]$StateDir = 'C:\setup\state', [string]$Path = 'C:\Windows;C:\Tools') {
    $s = Get-OvmsServeSettings -Model $Model -CoderOvmsDir $CoderDir -DefaultOvmsDir $DefaultDir
    $cache = Get-OvmsCompileCacheDir -OvmsDir $s.OvmsDir -OverrideDir $Override -HasBDrive $HasB -StateDir $StateDir
    $json = New-OvmsPluginJson -CacheDir $cache -OffloadRatio $s.OffloadRatio
    $a = New-OvmsArgs -ModelPath "C:\models\$Model" -Name $Model -CacheSizeGB $s.CacheSizeGB -PluginJson $json -Extra @('--x','y')
    $py = Get-OvmsPythonPath -OvmsDir $s.OvmsDir -CurrentPath $Path -PythonDirExists $true
    [pscustomobject]@{ Settings = $s; Exe = (Join-Path $s.OvmsDir 'ovms.exe'); Cache = $cache; Json = $json; Args = $a; Py = $py }
}
# Run the REAL start-llm.ps1 under scripts\start-llm-harness.ps1 (side effects shadowed and
# recorded) and return what it did. -ScriptDir lets a test run another revision or a mutant copy.
$harness = Join-Path $PSScriptRoot 'start-llm-harness.ps1'
function Invoke-StartLlm([string]$Model, [hashtable]$Opt = @{}, [string]$Dir = $ScriptDir) {
    $out = Join-Path ([IO.Path]::GetTempPath()) ('startllm-run-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.json')
    $a = @('-NoProfile', '-File', $harness, '-ScriptDir', $Dir, '-Model', $Model, '-Out', $out)
    foreach ($k in $Opt.Keys) { $a += "-$k"; $a += [string]$Opt[$k] }
    & pwsh @a | Out-Null
    if (-not (Test-Path -LiteralPath $out)) { return [pscustomobject]@{ exit = 'harness-failed'; starts = @(); stops = @(); events = @(); thrown = 'no harness output' } }
    $r = Get-Content -LiteralPath $out -Raw | ConvertFrom-Json; Remove-Item -LiteralPath $out -ErrorAction SilentlyContinue
    return $r
}
function OvmsStarts($r) { @($r.starts | Where-Object { $_.FilePath -match '(?i)ovms\.exe$' }) }
function ArgAfter([string[]]$A, [string]$Flag) { $i = [array]::IndexOf($A, $Flag); if ($i -ge 0 -and $i + 1 -lt $A.Count) { $A[$i + 1] } else { $null } }

# ---------------------------------------------------------------------------------------------
Section 'The shipped settings in start-llm.ps1'
$tokens = $null; $errs = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($script, [ref]$tokens, [ref]$errs)
Check (-not $errs) 'start-llm.ps1 parses'
$assign = @{}
foreach ($n in $ast.FindAll({ param($x) $x -is [System.Management.Automation.Language.AssignmentStatementAst] }, $true)) {
    $lhs = $n.Left.Extent.Text
    if ($lhs -in '$CoderOvmsDir', '$DefaultOvmsDir') {
        if ($assign.ContainsKey($lhs)) { $assign[$lhs] = '<assigned more than once>' } else { $assign[$lhs] = ($n.Right.Extent.Text.Trim("'")) }
    }
}
Check ($assign['$CoderOvmsDir'] -eq 'C:\ovms-2026.5.1') "the coder's server folder is ONE setting, C:\ovms-2026.5.1 (got '$($assign['$CoderOvmsDir'])')"
Check ($assign['$DefaultOvmsDir'] -eq 'C:\ovms') "the other models' server folder is ONE setting, C:\ovms (got '$($assign['$DefaultOvmsDir'])')"
# The coder's memory floor (#1610 F10): 19, the LA's decided value (kept 2026-12-11, BlarAI ADR-052
# Part B), kept in step with BlarAI's [fleet_dispatch].swap_min_free_gb. Read from the coder-30b
# switch branch's assignment.
$coderBranch = $ast.FindAll({ param($x) $x -is [System.Management.Automation.Language.SwitchStatementAst] }, $true) |
    ForEach-Object { $_.Clauses } | Where-Object { $_.Item1.Extent.Text -eq "'coder-30b'" } | Select-Object -First 1
$needAssign = if ($coderBranch) { @($coderBranch.Item2.FindAll({ param($x) $x -is [System.Management.Automation.Language.AssignmentStatementAst] -and $x.Left.Extent.Text -eq '$needGB' }, $true)) } else { @() }
Check ($needAssign.Count -eq 1 -and $needAssign[0].Right.Extent.Text.Trim() -eq '19') "coder-30b memory floor `$needGB is 19 (got '$($needAssign.Right.Extent.Text)')"
# The battery night's two figures follow that floor (run-battery-night.ps1): fast-path gate = floor + 0.5,
# and the probe, which makes a REAL coder load, at no less than the floor.
$tb = $null; $eb = $null
$nightFile = if (Test-Path -LiteralPath (Join-Path $ScriptDir 'run-battery-night.ps1')) { Join-Path $ScriptDir 'run-battery-night.ps1' } else { Join-Path $PSScriptRoot 'run-battery-night.ps1' }
$night = [System.Management.Automation.Language.Parser]::ParseFile($nightFile, [ref]$tb, [ref]$eb)
$nv = @{}
foreach ($x in $night.FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -in '$LEAN_GATE_GIB', '$PROBE_FLOOR_GIB' }, $true)) { $nv[$x.Left.Extent.Text] = @($nv[$x.Left.Extent.Text]) + $x.Right.Extent.Text.Trim() }
$floor = if ($needAssign.Count -eq 1) { [double]$needAssign[0].Right.Extent.Text } else { [double]::NaN }
$lean = @($nv['$LEAN_GATE_GIB'] | Where-Object { $_ }); $probeF = @($nv['$PROBE_FLOOR_GIB'] | Where-Object { $_ })
Check ($lean.Count -eq 1 -and [double]$lean[0] -eq $floor + 0.5) "run-battery-night `$LEAN_GATE_GIB = floor + 0.5 ($($lean -join ',') vs $floor)"
Check ($probeF.Count -eq 1 -and [double]$probeF[0] -ge $floor) "run-battery-night `$PROBE_FLOOR_GIB >= the floor: the probe makes a real load ($($probeF -join ',') vs $floor)"

# Review r2 finding D: no test seam in what ships. Neither shipped file reads or writes a global
# variable (a global the production code consults is a side door any runspace could set).
foreach ($f in @($script, $lib)) {
    $t2 = $null; $e2 = $null
    $a2 = [System.Management.Automation.Language.Parser]::ParseFile($f, [ref]$t2, [ref]$e2)
    $globals = @($a2.FindAll({ param($x) $x -is [System.Management.Automation.Language.VariableExpressionAst] -and $x.VariablePath.IsGlobal }, $true) | ForEach-Object { $_.Extent.Text } | Sort-Object -Unique)
    Check ($globals.Count -eq 0) "$(Split-Path $f -Leaf) uses no global variable (found: $($globals -join ', '))"
}

# ---------------------------------------------------------------------------------------------
Section 'coder-30b: the measured-to-work launch'
$c = Get-Launch 'coder-30b' 'C:\ovms-2026.5.1' 'C:\ovms'
Check ($c.Exe -eq 'C:\ovms-2026.5.1\ovms.exe') "server is the selected folder's ovms.exe ($($c.Exe))"
Check (-not ($c.Json -match 'OFFLOAD_RATIO')) "plugin_config carries no OFFLOAD_RATIO ($($c.Json))"
Check (-not ($c.Json -match 'WEIGHTS_PATH')) 'plugin_config carries no WEIGHTS_PATH'
Check ($c.Json -eq '{\"CACHE_DIR\":\"B:/blarai/ovms-model-cache-2026.5.1\"}') "plugin_config is CACHE_DIR only, version-specific folder, escaped quotes ($($c.Json))"
Check ($c.Cache -eq 'B:/blarai/ovms-model-cache-2026.5.1') "compile cache is the version-specific folder ($($c.Cache))"
Check ((ArgAfter $c.Args '--cache_size') -eq '4') "--cache_size 4 (got $(ArgAfter $c.Args '--cache_size'))"
Check (($c.Py.Path -split ';')[0] -eq 'C:\ovms-2026.5.1\python') "PATH starts with the selected server's python folder ($(($c.Py.Path -split ';')[0]))"
Check ($c.Settings.AnswerGuard) 'the two-request answer guard runs for coder-30b'
Check ((ArgAfter $c.Args '--rest_bind_address') -eq '127.0.0.1') 'still bound to loopback only'
Check (($c.Args -join ' ') -match '--x y$') 'model-specific extra flags still come last'

Section 'C:\ovms as the coder folder (one of the rollback options, NOT a working coder) still selects the old exe and cache folder'
$r = Get-Launch 'coder-30b' 'C:\ovms' 'C:\ovms'
Check ($r.Exe -eq 'C:\ovms\ovms.exe' -and $r.Cache -eq 'B:/blarai/ovms-model-cache') "C:\ovms -> C:\ovms\ovms.exe + B:/blarai/ovms-model-cache ($($r.Exe), $($r.Cache))"
Check (($r.Py.Path -split ';')[0] -eq 'C:\ovms\python') 'and its own python folder first on PATH'
$note = $ast.Extent.Text
Check ($note -match 'NO working one-line rollback' -and $note -match 'coder is\s*(#\s*)?DOWN until' -and $note -match 'assistant \(qwen3-14b, vision\) is unaffected') 'the script states plainly that there is no working one-line rollback and what rolling back means'

# ---------------------------------------------------------------------------------------------
Section 'qwen3-14b and vision: byte-identical to the launch before #1610, EXECUTED (#1610 F9)'
# Base = start-llm.ps1 at 580aca9 (main before #1610), checked out of git into a temp folder and run
# through the same harness as this revision. Compared per input shape: the ovms.exe launched, its
# exact argument list, the PATH and MOE env it inherits, the exit. proxyStart also compares the
# interpreter the proxy is started with.
$baseDir = Join-Path ([IO.Path]::GetTempPath()) ('startllm-base-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $baseDir | Out-Null
# Raw bytes from git (no console decoding: the script holds non-ASCII text, and a lossy round trip
# through the console encoding changes what parses).
$psi = [Diagnostics.ProcessStartInfo]::new('git')
foreach ($x in '-C', $PSScriptRoot, 'show', '580aca9:scripts/start-llm.ps1') { $psi.ArgumentList.Add($x) }
$psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
$gp = [Diagnostics.Process]::Start($psi)
$ms = [IO.MemoryStream]::new(); $gp.StandardOutput.BaseStream.CopyTo($ms); $null = $gp.StandardError.ReadToEnd(); $gp.WaitForExit()
$baseBytes = $ms.ToArray()
if ($gp.ExitCode -ne 0 -or $baseBytes.Length -lt 1000) {
    $failures.Add('could not read 580aca9:scripts/start-llm.ps1 from git: the executed base comparison did not run'); Write-Host '  FAIL base revision unreadable' -ForegroundColor Red
} else {
    [IO.File]::WriteAllBytes((Join-Path $baseDir 'start-llm.ps1'), $baseBytes)
    $shapes = [ordered]@{
        default      = @{}
        noB          = @{ HasB = 'no' }
        override     = @{ CacheOverride = 'D:\cache\ov\' }
        pathHasPy    = @{ InheritPath = 'C:\Windows;C:\ovms\python;C:\Tools' }
        pathTrailing = @{ InheritPath = 'C:\Windows;;C:\Tools;' }
        proxyStart   = @{ ProxyPre = 'no'; InheritPath = 'C:\Windows;C:\Python314' }
        pyShadow     = @{ InheritPath = 'C:\Windows;C:\ovms\python;C:\ovms-2026.5.1\python;C:\Python314' }
    }
    foreach ($m in 'qwen3-14b', 'vision') {
        foreach ($k in $shapes.Keys) {
            $rb = Invoke-StartLlm $m $shapes[$k] $baseDir
            $rh = Invoke-StartLlm $m $shapes[$k]
            $ob = OvmsStarts $rb; $oh = OvmsStarts $rh
            $same = ($ob.Count -eq 1 -and $oh.Count -eq 1 -and $ob[0].FilePath -ceq $oh[0].FilePath -and
                     (@($ob[0].Args) -join "`n") -ceq (@($oh[0].Args) -join "`n") -and
                     [string]$ob[0].PATH -ceq [string]$oh[0].PATH -and [string]$ob[0].MOE -ceq [string]$oh[0].MOE -and
                     $rb.exit -eq 0 -and $rh.exit -eq 0)
            if ($k -eq 'proxyStart') {
                $pb = @($rb.starts | Where-Object { $_.FilePath -notmatch '(?i)ovms\.exe$' } | ForEach-Object FilePath) -join ','
                $ph = @($rh.starts | Where-Object { $_.FilePath -notmatch '(?i)ovms\.exe$' } | ForEach-Object FilePath) -join ','
                $same = $same -and $pb -and ($pb -ceq $ph)
            }
            $detail = if ($oh.Count) { "$($oh[0].FilePath) $(ArgAfter @($oh[0].Args) '--plugin_config') PATH=$($oh[0].PATH)" } else { "no launch (exit $($rh.exit) $($rh.thrown))" }
            Check $same "$m [$k] identical to 580aca9 executed: $detail"
        }
        $rh = Invoke-StartLlm $m @{}
        Check (-not ($rh.events -match '^guard:')) "$m start sends no answer-guard request (unchanged start)"
    }
}
Remove-Item -LiteralPath $baseDir -Recurse -Force -ErrorAction SilentlyContinue

# ---------------------------------------------------------------------------------------------
Section 'Compile-cache folder naming'
Check ((Get-OvmsCompileCacheDir -OvmsDir 'C:\ovms\' -HasBDrive $true -StateDir 'S') -eq 'B:/blarai/ovms-model-cache') 'trailing separator on C:\ovms\ still means the legacy folder'
Check ((Get-OvmsCompileCacheDir -OvmsDir 'C:\ovms-2026.5.1' -OverrideDir 'D:\cache\ov\' -HasBDrive $true -StateDir 'S') -eq 'D:/cache/ov-2026.5.1') 'BLARAI_OVMS_CACHE_DIR still wins, forward-slashed, and gets the version suffix'
Check ((Get-OvmsCompileCacheDir -OvmsDir 'C:\ovms-2026.5.1' -HasBDrive $false -StateDir 'C:\setup\state') -eq 'C:/setup/state/ovms-model-cache-2026.5.1') 'no B: -> state folder, with the version suffix'
Check ((Get-OvmsCompileCacheDir -OvmsDir 'C:\ovms' -OverrideDir 'D:\cache\ov\' -HasBDrive $true -StateDir 'S') -ceq 'D:/cache/ov/') 'C:\ovms with an override ending in \ -> the override as given, trailing / kept (as before #1610)'
Check ((Get-OvmsCompileCacheDir -OvmsDir 'D:\servers\ovms_nightly' -HasBDrive $true -StateDir 'S') -eq 'B:/blarai/ovms-model-cache-ovms_nightly') 'any other server folder name still gets its own folder'

Section 'Plugin JSON keeps the escaped-quote form, offload only when asked'
Check ((New-OvmsPluginJson -CacheDir 'X:/c' -OffloadRatio '30') -eq '{\"CACHE_DIR\":\"X:/c\",\"OFFLOAD_RATIO\":\"30\"}') 'a ratio still renders exactly as the pre-#1610 form'
Check ((New-OvmsPluginJson -CacheDir 'X:/c' -OffloadRatio $null) -eq '{\"CACHE_DIR\":\"X:/c\"}') 'no ratio -> no key'

Section 'PATH for the server child'
$p1 = Get-OvmsPythonPath -OvmsDir 'C:\ovms-2026.5.1' -CurrentPath 'C:\ovms\python;C:\A;C:\ovms-2026.5.1\python;;C:\B' -PythonDirExists $true
Check ($p1.Path -ceq 'C:\ovms-2026.5.1\python;C:\ovms\python;C:\A;;C:\B') "behind another server's python: moved to the front, once, empty entry kept ($($p1.Path))"
$p3 = Get-OvmsPythonPath -OvmsDir 'C:\ovms' -CurrentPath 'C:\Windows;;C:\Tools;' -PythonDirExists $true
Check ($p3.Path -ceq 'C:\ovms\python;C:\Windows;;C:\Tools;') "not on PATH: prepended, the rest byte-for-byte ($($p3.Path))"
$p4 = Get-OvmsPythonPath -OvmsDir 'C:\ovms' -CurrentPath 'C:\Windows;C:\ovms\python;C:\ovms-2026.5.1\python' -PythonDirExists $true
Check ($p4.Path -ceq 'C:\Windows;C:\ovms\python;C:\ovms-2026.5.1\python') "on PATH and not shadowed: unchanged ($($p4.Path))"
$p2 = Get-OvmsPythonPath -OvmsDir 'C:\ovms-2026.5.1' -CurrentPath 'C:\A' -PythonDirExists $false
Check ((-not $p2.Present) -and $p2.Path -eq 'C:\A') 'absent python folder: PATH unchanged and reported absent'

# ---------------------------------------------------------------------------------------------
Section 'Answer guard decision (fake HTTP)'
$ok   = '{"choices":[{"message":{"role":"assistant","content":"ready"},"finish_reason":"stop"}]}'
$tool = '{"choices":[{"message":{"role":"assistant","content":"","tool_calls":[{"function":{"name":"f","arguments":"{}"}}]},"finish_reason":"tool_calls"}]}'
$empty = '{"choices":[{"message":{"role":"assistant","content":""},"finish_reason":"stop"}]}'

$script:seen = @()
$g = Test-OvmsAnswersTwice -Invoke { param($t) $script:seen += $t; $ok }
Check ($g.Ready -and $g.Answered -eq 2) 'answers twice -> ready'
Check (($script:seen -join ',') -eq "$AnswerGuardFirstTimeoutSec,$AnswerGuardNextTimeoutSec") "bounds passed to the calls are $AnswerGuardFirstTimeoutSec then $AnswerGuardNextTimeoutSec (got $($script:seen -join ','))"

$script:n = 0
$g = Test-OvmsAnswersTwice -Invoke { param($t) $script:n++; if ($script:n -eq 1) { $ok } else { throw "The request was canceled due to the configured HttpClient.Timeout of $t seconds elapsing." } }
Check ((-not $g.Ready) -and $g.Answered -eq 1 -and $g.Detail -match 'request 2 of 2 got no answer') "answers once then times out -> FAILURE ($($g.Detail))"

$script:n = 0
$g = Test-OvmsAnswersTwice -Invoke { param($t) $script:n++; if ($script:n -eq 1) { $ok } else { $empty } }
Check ((-not $g.Ready) -and $g.Answered -eq 1) 'second answer EMPTY with HTTP 200 -> failure (the cache_size 1 pattern)'

$g = Test-OvmsAnswersTwice -Invoke { param($t) throw 'connection refused' }
Check ((-not $g.Ready) -and $g.Answered -eq 0) 'first request fails -> failure, 0 answered'

$g = Test-OvmsAnswersTwice -Invoke { param($t) $tool }
Check ($g.Ready) 'a tool call counts as an answer'

$trunc = '{"choices":[{"message":{"role":"assistant","content":"Re"},"finish_reason":"unknown"}],"usage":{"completion_tokens":1}}'
$errPlus = '{"error":"x","choices":[{"message":{"content":" . "},"finish_reason":"stop"}]}'
$noFinish = '{"choices":[{"message":{"role":"assistant","content":"ready"}}]}'
$script:n = 0
$g = Test-OvmsAnswersTwice -Invoke { param($t) $script:n++; if ($script:n -eq 1) { $ok } else { $trunc } }
Check ((-not $g.Ready) -and $g.Answered -eq 1) 'F7: second answer TRUNCATED (finish_reason unknown, content "Re") -> failure'
$g = Test-OvmsAnswersTwice -Invoke { param($t) $errPlus }
Check ((-not $g.Ready) -and $g.Answered -eq 0) 'F7: a top-level error member with a choice -> failure'
Check (-not (Test-ChatAnswerBody $noFinish)) 'F7: no finish_reason at all -> not a complete answer'
Check (Test-ChatAnswerBody '{"choices":[{"message":{"content":"x"},"finish_reason":"length"}]}') 'F7: finish_reason length (max_tokens reached) is a complete answer'
$g = Test-OvmsAnswersTwice -Invoke { param($t) 'not json' }
Check (-not $g.Ready) 'a non-JSON body is not an answer'

$fixedNow = [datetime]'2026-12-11T12:00:00'
$script:seen = @()
$g = Test-OvmsAnswersTwice -Invoke { param($t) $script:seen += $t; $ok } -Deadline $fixedNow.AddSeconds(50) -Now { $fixedNow }
Check (($script:seen -join ',') -eq '50,30') "bounds are capped by the load deadline (got $($script:seen -join ','))"

$script:called = $false
$g = Test-OvmsAnswersTwice -Invoke { param($t) $script:called = $true; $ok } -Deadline $fixedNow.AddSeconds(-1) -Now { $fixedNow }
Check ((-not $g.Ready) -and (-not $script:called)) 'deadline already passed -> failure without sending'

$threw = $false
try { $null = Test-OvmsAnswersTwice -Invoke { param($t) throw [System.InvalidOperationException]::new('boom') } } catch { $threw = $true }
Check (-not $threw) 'the guard never throws (it runs inside the READY poll try/catch)'

# ---------------------------------------------------------------------------------------------
Section 'Answer guard over REAL HTTP: the bound is wall-clock whatever the server sends (#1610 F1)'
# Local Python server. Request 1 always answers in full; request 2 behaves per mode. Every stall
# mode must END at the guard's second bound (4 s here), not when the server gives up (90-400 s).
$py = (Get-Command python -ErrorAction SilentlyContinue | Where-Object { $_.Source -notmatch '(?i)[\\/]ovms[^\\/]*[\\/]python[\\/]' } | Select-Object -First 1).Source
if (-not $py) {
    $failures.Add('python not found on PATH: the real-HTTP cases could not run'); Write-Host '  FAIL python not found' -ForegroundColor Red
} else {
    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('startllm-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Path $tmp | Out-Null
    $srv = Join-Path $tmp 'fake_server.py'
    @'
import sys, time, json, http.server, socketserver
MODE = sys.argv[2]
count = 0
OK = json.dumps({"choices": [{"message": {"role": "assistant", "content": "ready"}, "finish_reason": "stop"}]}).encode()
class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def head(self, n):
        self.send_response(200); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(n)); self.end_headers(); self.wfile.flush()
    def do_POST(self):
        global count
        n = int(self.headers.get("Content-Length", 0)); self.rfile.read(n)
        count += 1
        if count == 1 or MODE == "ok":
            self.head(len(OK)); self.wfile.write(OK); return
        if MODE == "no-bytes":
            time.sleep(90); return
        if MODE == "headers-then-stall":
            self.head(len(OK)); time.sleep(90); return
        if MODE == "partial-body-stall":
            self.head(len(OK)); self.wfile.write(OK[:10]); self.wfile.flush(); time.sleep(90); return
        if MODE == "slow-drip":
            body = OK + b" " * 200
            self.head(len(body))
            for i in range(len(body)):
                self.wfile.write(body[i:i+1]); self.wfile.flush(); time.sleep(2)
            return
    do_GET = do_POST
class S(socketserver.ThreadingMixIn, http.server.HTTPServer): daemon_threads = True
S(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
'@ | Set-Content -LiteralPath $srv -Encoding utf8
    # Every real-HTTP call runs in a CHILD pwsh under this suite's own hard bound (review r2 N12): a
    # regression to an unbounded read cannot hang the suite; the child is killed at the bound, the
    # case FAILS, and the fake server is stopped in finally.
    $childBoundSec = 25
    function Invoke-BoundedChild([string]$Code) {
        $cf = Join-Path $tmp ('child-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.ps1')
        $of = "$cf.json"
        Set-Content -LiteralPath $cf -Encoding utf8 -Value (". '$lib'`n`$ErrorActionPreference = 'Stop'`n" + $Code + "`n[IO.File]::WriteAllText('$of', (`$res | ConvertTo-Json -Depth 4))")
        $cp = Start-Process pwsh -ArgumentList '-NoProfile', '-File', $cf -PassThru -WindowStyle Hidden
        if (-not $cp.WaitForExit($childBoundSec * 1000)) {
            Stop-Process -Id $cp.Id -Force -ErrorAction SilentlyContinue
            return [pscustomobject]@{ TimedOut = $true }
        }
        if (-not (Test-Path -LiteralPath $of)) { return [pscustomobject]@{ TimedOut = $false; Failed = $true } }
        return (Get-Content -LiteralPath $of -Raw | ConvertFrom-Json)
    }
    foreach ($mode in 'no-bytes', 'headers-then-stall', 'partial-body-stall', 'slow-drip', 'ok') {
        $l = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0); $l.Start(); $port = $l.LocalEndpoint.Port; $l.Stop()
        $p = Start-Process -FilePath $py -ArgumentList '-I', $srv, $port, $mode -PassThru -WindowStyle Hidden
        try {
            $up = $false
            for ($i = 0; $i -lt 40 -and -not $up; $i++) {
                Start-Sleep -Milliseconds 250
                try { $c2 = [System.Net.Sockets.TcpClient]::new('127.0.0.1', $port); $c2.Close(); $up = $true } catch { }
            }
            if (-not $up) { $failures.Add("fake server ($mode) did not come up"); Write-Host "  FAIL fake server ($mode) did not come up" -ForegroundColor Red; continue }
            $g = Invoke-BoundedChild @"
`$inv = New-AnswerGuardInvoker -Url 'http://127.0.0.1:$port/v3/chat/completions' -Name 'coder-30b'
`$sw = [System.Diagnostics.Stopwatch]::StartNew()
`$g = Test-OvmsAnswersTwice -Invoke `$inv -FirstTimeoutSec 10 -NextTimeoutSec 4
`$res = [pscustomobject]@{ Ready = `$g.Ready; Answered = `$g.Answered; Seconds = @(`$g.Seconds); Detail = `$g.Detail; Wall = [math]::Round(`$sw.Elapsed.TotalSeconds, 1) }
"@
            if ($g.TimedOut -or $g.Failed) {
                Check $false "real HTTP, ${mode}: the guard did not finish within the suite's own $childBoundSec s bound (child killed$(if ($g.Failed) { '; or it crashed' }))"
                continue
            }
            $wall = $g.Wall
            if ($mode -eq 'ok') {
                Check ($g.Ready -and $g.Answered -eq 2) "real HTTP, answers twice -> ready ($($g.Seconds -join ' s, ') s)"
            } else {
                Check ((-not $g.Ready) -and $g.Answered -eq 1) "real HTTP, $mode on request 2 -> FAILURE ($($g.Detail))"
                $second = if (@($g.Seconds).Count -ge 2) { [double]$g.Seconds[1] } else { 999 }
                Check ($second -ge 3.5 -and $second -le 6) "$mode ends at the 4 s bound (request 2 took $second s; whole guard $wall s)"
            }
        } finally {
            Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
        }
    }
    # The bound also holds for a single bounded request, the shape the proxy probe and load poll use.
    $l = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0); $l.Start(); $port = $l.LocalEndpoint.Port; $l.Stop()
    $p = Start-Process -FilePath $py -ArgumentList '-I', $srv, $port, 'headers-then-stall' -PassThru -WindowStyle Hidden
    try {
        for ($i = 0; $i -lt 40; $i++) { Start-Sleep -Milliseconds 250; try { $c2 = [System.Net.Sockets.TcpClient]::new('127.0.0.1', $port); $c2.Close(); break } catch { } }
        $b = Invoke-BoundedChild @"
`$null = Invoke-BoundedHttp -Url 'http://127.0.0.1:$port/x' -Method POST -Body '{}' -TimeoutSec 5
`$sw = [System.Diagnostics.Stopwatch]::StartNew(); `$err = `$null
try { `$null = Invoke-BoundedHttp -Url 'http://127.0.0.1:$port/x' -Method GET -TimeoutSec 2 } catch { `$err = `$_.Exception.Message }
`$res = [pscustomobject]@{ Err = `$err; Sec = [math]::Round(`$sw.Elapsed.TotalSeconds, 1) }
"@
        Check ((-not $b.TimedOut) -and $b.Err -and $b.Sec -lt 4) "Invoke-BoundedHttp GET (probe/poll shape): headers then stall throws at 2 s ($($b.Sec) s: $($b.Err))"
    } finally { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue }
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

# ---------------------------------------------------------------------------------------------
Section 'Egress precondition: no launch without an enabled outbound Block rule for that exact exe (#1610 F5)'
foreach ($m in 'coder-30b', 'qwen3-14b', 'vision') {
    $r = Invoke-StartLlm $m @{ Firewall = 'ok' }
    Check ($r.exit -eq 0 -and (OvmsStarts $r).Count -eq 1) "${m}: rule present, enabled, outbound Block, same path -> starts (exit $($r.exit))"
    $exe = if ($m -eq 'coder-30b') { 'C:\ovms-2026.5.1\ovms.exe' } else { 'C:\ovms\ovms.exe' }
    Check ((@($r.firewallQueries) -contains $exe)) "${m}: the rule queried is the one for the exe launched ($exe)"
}
foreach ($fw in 'multi-ok', 'no-network') {
    $r = Invoke-StartLlm 'coder-30b' @{ Firewall = $fw }
    Check ($r.exit -eq 0 -and (OvmsStarts $r).Count -eq 1) "firewall $fw (rule covers every active profile, no scope) -> starts (exit $($r.exit))"
}
# Review round 2 finding A: a Block rule that does not block ALL egress of that exe NOW is refused.
foreach ($fw in 'absent', 'disabled', 'allow', 'otherpath', 'inbound', 'error',
                'domain-only', 'no-network-domain', 'remote-addr', 'remote-port', 'local-port', 'protocol', 'iftype',
                'fw-off', 'local-not-merged', 'profile-error', 'scope-error',
                'local-addr', 'local-user', 'remote-user', 'remote-machine', 'service', 'package', 'security-error', 'service-error', 'security-two') {
    $why = @{ absent = 'names exactly .*exactly as start-llm spells it'; disabled = 'not an enabled outbound Block'; allow = 'not an enabled outbound Block'
              otherpath = 'names exactly'; inbound = 'not an enabled outbound Block'; error = 'rules for .* could not be read'
              'domain-only' = 'but not active Private'; 'no-network-domain' = 'no active network: Any required'; 'remote-addr' = 'remote address 10\.0\.0\.0/8'
              'remote-port' = 'remote port 443'; 'local-port' = 'local port 5000'; protocol = 'protocol TCP'; iftype = 'interface type Wireless'
              'fw-off' = 'firewall is OFF for the Private'; 'local-not-merged' = 'does not apply local rules'; 'profile-error' = 'firewall profiles could not be read'
              'scope-error' = 'scope of firewall rule .* could not be read'
              'local-addr' = 'local address 192\.168\.1\.50'; 'local-user' = "LocalUser 'O:LSD"; 'remote-user' = "RemoteUser 'O:LSD"
              'remote-machine' = "RemoteMachine 'O:LSD"; service = 'service wuauserv'; package = 'package S-1-15-2-'
              'security-error' = 'scope of firewall rule .* could not be read'; 'service-error' = 'scope of firewall rule .* could not be read'
              'security-two' = 'security filter count 2' }[$fw]
    $r = Invoke-StartLlm 'coder-30b' @{ Firewall = $fw }
    Check ([string]$r.output -match "FATAL: refusing to start" -and [string]$r.output -match $why) "firewall $fw -> refused for the named reason /$why/"
    Check ($r.exit -eq 1 -and (OvmsStarts $r).Count -eq 0 -and @($r.stops).Count -eq 0 -and @($r.oldStops).Count -eq 0 -and -not ($r.events -contains 'sentinel-remove')) `
        "firewall $fw -> refused: exit $($r.exit), no server launched, the running model left alone"
}
$r = Invoke-StartLlm 'qwen3-14b' @{ Firewall = 'absent' }
Check ($r.exit -eq 1 -and (OvmsStarts $r).Count -eq 0) "qwen3-14b, firewall absent -> refused too (every model)"

# ---------------------------------------------------------------------------------------------
Section 'Proxy interpreter: never any OVMS install''s embedded python (#1610 F6)'
# The reviewer's PATH shape: both servers' python folders ahead of a real interpreter.
$r = Invoke-StartLlm 'coder-30b' @{ ProxyPre = 'no'; InheritPath = 'C:\Windows;C:\ovms\python;C:\ovms-2026.5.1\python;C:\Python314' }
$proxy = @($r.starts | Where-Object { $_.FilePath -notmatch '(?i)ovms\.exe$' })
Check ($proxy.Count -eq 1 -and $proxy[0].FilePath -eq 'C:\Python314\pythonw.exe') "coder, PATH has C:\ovms\python and C:\ovms-2026.5.1\python first -> proxy runs C:\Python314\pythonw.exe (got $($proxy.FilePath -join ','))"
$r = Invoke-StartLlm 'qwen3-14b' @{ ProxyPre = 'no'; InheritPath = 'C:\Windows;C:\ovms-2026.5.1\python;C:\Python314' }
$proxy = @($r.starts | Where-Object { $_.FilePath -notmatch '(?i)ovms\.exe$' })
Check ($proxy.Count -eq 1 -and $proxy[0].FilePath -eq 'C:\Python314\pythonw.exe') "qwen3-14b, the OTHER server's python on PATH -> skipped too (got $($proxy.FilePath -join ','))"
$r = Invoke-StartLlm 'coder-30b' @{ ProxyPre = 'no'; InheritPath = 'C:\Windows;C:\ovms\python;C:\ovms-2026.5.1\python' }
Check ($r.exit -eq 1 -and @($r.starts).Count -eq 1 -and (@($r.stops) -contains 4242) -and -not $r.events.Contains('sentinel-write:coder-30b')) `
    "only OVMS pythons on PATH -> no proxy, start fails: exit $($r.exit), server stopped, sentinel never armed"
$r = Invoke-StartLlm 'coder-30b' @{ ProxyPre = 'no'; InheritPath = 'C:\Windows;C:\ovms\python-tools;C:\Python314' }
$proxy = @($r.starts | Where-Object { $_.FilePath -notmatch '(?i)ovms\.exe$' })
Check ($proxy.Count -eq 1 -and $proxy[0].FilePath -eq 'C:\ovms\python-tools\pythonw.exe') "a folder merely NAMED python-something under ovms is not excluded (got $($proxy.FilePath -join ','))"

# ---------------------------------------------------------------------------------------------
Section 'coder-30b start, EXECUTED: what start-llm.ps1 actually launches and does (#1610 F3)'
# These run the real start-llm.ps1 (scripts\start-llm-harness.ps1); they assert behaviour, so a
# change that keeps the text and breaks the behaviour fails here.
$r = Invoke-StartLlm 'coder-30b' @{ Scenario = 'ok' }
$o = OvmsStarts $r
$allArgs = if ($o.Count) { @($o[0].Args) -join ' ' } else { '' }
Check ($r.exit -eq 0 -and $o.Count -eq 1) "answers twice -> exit 0, one server launched (exit $($r.exit) $($r.thrown))"
Check ((@($r.oldStops) -contains 1111) -and [array]::IndexOf(@($r.events), 'stop-old:1111') -lt [array]::IndexOf(@($r.events), 'ovms-start')) 'the previous model is stopped before the launch (and only once every precondition passed)'
Check ($o.Count -eq 1 -and $o[0].FilePath -eq 'C:\ovms-2026.5.1\ovms.exe') "the server launched is C:\ovms-2026.5.1\ovms.exe ($($o.FilePath))"
Check ($o.Count -eq 1 -and $allArgs -notmatch 'OFFLOAD') "the EXECUTED argument list carries no OFFLOAD_RATIO, however it might be built ($(ArgAfter @($o.Args) '--plugin_config'))"
Check ($o.Count -eq 1 -and (ArgAfter @($o[0].Args) '--plugin_config') -ceq '{\"CACHE_DIR\":\"B:/blarai/ovms-model-cache-2026.5.1\"}') 'plugin_config executed = CACHE_DIR only, version-specific folder, escaped quotes'
Check ($o.Count -eq 1 -and (ArgAfter @($o[0].Args) '--cache_size') -eq '4') "--cache_size 4 executed ($(ArgAfter @($o.Args) '--cache_size'))"
Check ($o.Count -eq 1 -and ([string]$o[0].PATH -split ';')[0] -eq 'C:\ovms-2026.5.1\python') 'the child inherits PATH with its own python folder first'
Check ($o.Count -eq 1 -and $o[0].MOE -eq '0') "the child inherits MOE_USE_MICRO_GEMM_PREFILL=0 ($($o.MOE))"
$ev = @($r.events)
$lastGuard = [array]::LastIndexOf($ev, 'guard:2'); $write = [array]::IndexOf($ev, 'sentinel-write:coder-30b')
Check ((@($ev -match '^guard:')).Count -eq 2) 'two answer-guard requests were sent'
Check ($write -gt $lastGuard -and $lastGuard -ge 0 -and (@($ev -match '^sentinel-write')).Count -eq 1) "the watchdog sentinel is written once, AFTER the second guard answer ($($ev -join ' > '))"
Check ($r.sentinel -eq $true -and @($r.stops).Count -eq 0) 'on success the sentinel stays and nothing is stopped'
foreach ($sc in 'once-hang', 'empty-body', 'error-json', 'empty-second', 'trunc-second', 'error-plus-choice', 'null-content-reasoning', 'dead') {
    $r = Invoke-StartLlm 'coder-30b' @{ Scenario = $sc }
    $ev = @($r.events)
    Check ($r.exit -eq 1 -and (@($r.stops) -contains 4242) -and $r.sentinel -eq $false -and -not ($ev -match '^sentinel-write')) `
        "guard $sc -> exit 1, server PID 4242 stopped, sentinel never written and absent (exit $($r.exit); $($ev -join ' > '))"
}
# Whoever armed it: a failed start leaves no sentinel behind for a server it stopped.
$r = Invoke-StartLlm 'coder-30b' @{ Scenario = 'once-hang'; SentinelAppears = 'yes' }
Check ($r.exit -eq 1 -and (@($r.stops) -contains 4242) -and $r.sentinel -eq $false) "sentinel armed by something else mid-guard -> the failed start still removes it ($(@($r.events) -join ' > '))"
$r = Invoke-StartLlm 'coder-30b' @{ ServerDies = 'yes' }
Check ($r.thrown -and $r.exit -ne 0 -and $r.sentinel -eq $false -and -not (@($r.events) -match '^sentinel-write')) "server dies during load -> start fails, sentinel absent ($($r.thrown))"
# Budget (#1610 F8), on the harness's virtual clock: start-llm's own limit is $StartLlmBudgetSec s from
# its first line; the stop that follows may take at most $StartLlmStopReserveSec s; BlarAI's outer kill is 480 s.
$r = Invoke-StartLlm 'coder-30b' @{ LoadSec = -1 }
Check ($r.thrown -match 'budget' -and (@($r.stops) -contains 4242) -and $r.sentinel -eq $false -and $r.elapsed -le $StartLlmBudgetSec + 1) `
    "model never listed -> start-llm stops the server itself at its budget (ended at $($r.elapsed) s virtual; stopped $(@($r.stops) -join ','); $($r.thrown))"
Check ($null -ne $r.elapsed -and $r.elapsed + $StartLlmStopReserveSec -lt 480) "worst case: that end ($($r.elapsed) s) + the $StartLlmStopReserveSec s stop reserve is inside BlarAI's 480 s"
$r = Invoke-StartLlm 'coder-30b' @{ LoadSec = 400; Scenario = 'hang' }
$gt = @($r.guardTimeouts)
Check ($r.exit -eq 1 -and $gt.Count -ge 1 -and [double]$gt[0] -le 21 -and $r.elapsed -le $StartLlmBudgetSec + 1 -and (@($r.stops) -contains 4242)) `
    "listed at 400 s, then the guard request hangs -> its bound is cut to what is left ($($gt -join ', ') s), the server stopped by $($r.elapsed) s"
# Review r2 finding B: each remaining budget line, exercised on the virtual clock.
# N11: while loading, every /v3/models GET stalls for its whole bound -> the last one must be cut to what is left.
$r = Invoke-StartLlm 'coder-30b' @{ LoadSec = -1; ModelsStall = 'yes' }
Check ($r.thrown -match 'budget' -and $r.elapsed -le $StartLlmBudgetSec + 0.01 -and (@($r.stops) -contains 4242)) "load-poll GETs that stall are cut to the budget: ended at $($r.elapsed) s (limit $StartLlmBudgetSec)"
# N8: listed at 410 s, then the proxy probe stalls -> its 15 s bound is cut to the ~8 s left.
$r = Invoke-StartLlm 'coder-30b' @{ LoadSec = 410; ProbeStall = 'yes' }
$pt = @($r.probeTimeouts)
Check ($r.exit -eq 1 -and $pt.Count -ge 1 -and [double]$pt[0] -lt 15 -and $r.elapsed -le $StartLlmBudgetSec + 0.01 -and (@($r.stops) -contains 4242)) "proxy probe stalling near the deadline is cut to what is left ($($pt -join ', ') s), stopped by $($r.elapsed) s"
# Review r3 finding B-r3-1 (mutant B2): listed at 410 s, the proxy is started but never binds 8099 -> its own
# 15 s wait (to ~425 s) must be cut to start-llm's deadline, then the server is stopped.
$r = Invoke-StartLlm 'coder-30b' @{ LoadSec = 410; ProxyPre = 'never'; InheritPath = 'C:\Windows;C:\Python314' }
Check ($r.exit -eq 1 -and @($r.events) -match '^proxy-start:' -and $null -ne $r.elapsed -and $r.elapsed -le $StartLlmBudgetSec + 0.3 -and (@($r.stops) -contains 4242) -and $r.sentinel -eq $false) `
    "proxy that never listens near the deadline: its 15 s wait is cut to the budget (ended at $($r.elapsed) s, limit $StartLlmBudgetSec), server stopped"
# N9: the server ignores the stop -> the script waits at most the stop reserve, then exits.
$r = Invoke-StartLlm 'coder-30b' @{ LoadSec = -1; StopNeverExits = 'yes' }
$wm = @($r.waitMs)
Check ($wm.Count -ge 1 -and $null -ne $r.elapsed -and (@($r.stops) -contains 4242) -and ($wm | Measure-Object -Maximum).Maximum -le $StartLlmStopReserveSec * 1000 -and $r.elapsed -le $StartLlmBudgetSec + $StartLlmStopReserveSec + 0.01) `
    "a server that will not stop costs at most the $StartLlmStopReserveSec s reserve (waits $($wm -join ',') ms; ended at $($r.elapsed) s, BlarAI kills at 480)"
# N10: pre-launch steps used the budget -> refuse to launch with under $StartLlmMinLaunchSec s left; just enough -> launch.
$r = Invoke-StartLlm 'coder-30b' @{ PreLaunchSec = 380 }
Check ($r.exit -eq 1 -and (OvmsStarts $r).Count -eq 0 -and @($r.stops).Count -eq 0 -and @($r.oldStops).Count -eq 0 -and [string]$r.output -match 'budget remain before launch') "380 s spent before launch -> refused, nothing stopped or launched (exit $($r.exit))"
$r = Invoke-StartLlm 'coder-30b' @{ PreLaunchSec = 350 }
Check ($r.exit -eq 0 -and (OvmsStarts $r).Count -eq 1) "350 s spent before launch (70 s left) -> still launches (exit $($r.exit))"
$r = Invoke-StartLlm 'coder-30b' @{ LoadSec = 380 }
Check ($r.exit -eq 0 -and $r.sentinel -eq $true) "listed at 380 s and answering -> still READY inside the budget (ended $($r.elapsed) s)"

$r = Invoke-StartLlm 'qwen3-14b' @{ Scenario = 'dead' }
Check ($r.exit -eq 0 -and -not (@($r.events) -match '^guard:') -and $r.sentinel -eq $true) 'qwen3-14b: no guard request, READY, sentinel written (its start is unchanged)'

Write-Host ''
if ($failures.Count -eq 0) { Write-Host "RESULT: $passed passed, 0 failed" -ForegroundColor Green; exit 0 }
Write-Host "RESULT: $passed passed, $($failures.Count) failed" -ForegroundColor Red
$failures | ForEach-Object { Write-Host "  - $_" -ForegroundColor Red }
exit 1
