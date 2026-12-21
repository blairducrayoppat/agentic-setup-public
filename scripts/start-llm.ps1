# Start the local AI model server with ONE resident model (the swap mechanism).
# Novice-friendly: checks memory first; if there isn't enough, it shows what is
# using RAM and OFFERS to close things (always asks, closes gracefully so apps
# can prompt you to save). Nothing is ever closed without your y/n.
#
# Usage (or just double-click the .cmd launchers on the Desktop):
#   .\start-llm.ps1 -Model coder-30b     # deep coding  (admits at 19 GB free; measured ~20 GiB over idle)
#   .\start-llm.ps1 -Model qwen3-14b     # everyday     (needs ~13 GB free)
#   .\start-llm.ps1 -Model vision        # screenshots  (needs ~10 GB free)
#   -Force skips all prompts (for automation).
# Endpoint when READY:  http://127.0.0.1:8000/v3   (OpenAI-compatible)
# Server output is captured to agentic-setup\state\logs\ovms-<model>-<stamp>.*.log
param(
    [Parameter(Mandatory)][ValidateSet('coder-30b','qwen3-14b','vision')]
    [string]$Model,
    [switch]$Force,
    [switch]$GuidedGen
)
$ErrorActionPreference = 'Stop'
# The time budget counts from HERE (start-llm-lib.ps1, $StartLlmBudgetSec): BlarAI's 480 s clock
# starts when it spawns this process, so ours must too.
$ScriptStart = Get-Date

# ---- MODEL SERVER FOLDERS: the ONE place each server folder is named (BlarAI Vikunja #1610) ----
# coder-30b runs on OVMS 2026.5.1 with NO MoE offload and --cache_size 4: the only configuration
# measured to serve repeatedly on this machine (coderfix-report, 2026-12-11: 11/11 twice from cold,
# 40/40 endurance up to 37k-token prompts). Its compiled-kernel cache gets its own folder named
# after this one (B:/blarai/ovms-model-cache-2026.5.1), so the 2026.3.1 blobs stay untouched.
#
# ROLLBACK: there is NO working one-line rollback for the coder. Rolling it back means the coder is
# DOWN until the 2026.5.1 problem is fixed; the assistant (qwen3-14b, vision) is unaffected either way.
# Every rollback tried, and what the 2026-12-11 evidence says it gives (coderfix-report.md):
#   * git revert of #1610 -> C:\ovms, MoE offload 30, cache 4: the wedge itself -- answers request 1,
#     never answers request 2 (300 s, 0 bytes; codercheck, coderfix O3/O4). Not a coder.
#   * $CoderOvmsDir = 'C:\ovms', no offload, cache 4: both runs stopped under the low-memory rule
#     (1.05 GB Available in request 1, O1b; 1.49 GB in request 8 after 7 answers, O1c). Ran out of
#     memory in tests: not a coder on this machine.
#   * $CoderOvmsDir = 'C:\ovms' with cache_size 1 (Get-OvmsServeSettings): 11/11 twice (O2/O2r), but
#     empty answers past about 21,000 tokens -- the pool holds 21,845 against the 65,536 + 8,192
#     window the clients declare -- and it breaks the rule that cache_size and the window change
#     together in all four files. A degraded coder at best, and only with those files changed too.
$CoderOvmsDir   = 'C:\ovms-2026.5.1'
# qwen3-14b and vision: unchanged, still OVMS 2026.3.1.
$DefaultOvmsDir = 'C:\ovms'

. (Join-Path $PSScriptRoot 'start-llm-lib.ps1')
$deadline = $ScriptStart.AddSeconds($StartLlmBudgetSec)
function Get-SecondsLeft { [math]::Max(0.0, ($deadline - (Get-Date)).TotalSeconds) }
$Setup    = 'C:\Users\mrbla\agentic-setup'
$StateDir = Join-Path $Setup 'state'
$LogDir   = Join-Path $StateDir 'logs'
# NOTE (#747): a #740/W7 attempt to add OVMS `--cache_dir` (compiled-model cache) was REVERTED
# 2026-07-05 — on the continuous-batching LLM servable OVMS folds it into the plugin_config JSON as
# CACHE_DIR, and the Windows backslash path made that JSON invalid ("Plugin config is in wrong
# format"), so the 30B refused to load in the live-verify. The compile-cache optimisation is re-scoped
# to #747 (correct mechanism + forward-slash/escaped path, tested against a live OVMS start first).
$StoppedVms = Join-Path $StateDir 'stopped-vms.txt'
New-Item -ItemType Directory -Force $StateDir, $LogDir | Out-Null
# Server folder, KV pool size, offload and the answer guard for THIS model (start-llm-lib.ps1).
$Serve = Get-OvmsServeSettings -Model $Model -CoderOvmsDir $CoderOvmsDir -DefaultOvmsDir $DefaultOvmsDir
$Ovms  = Join-Path $Serve.OvmsDir 'ovms.exe'
if (-not (Test-Path $Ovms)) { throw "OVMS not found at $Ovms - run 02-install-ovms-and-models.ps1 first (it installs C:\ovms only; the coder's server folder is `$CoderOvmsDir at the top of this script)." }

# One-time migrations: legacy %TEMP% flag (Storage Sense purges %TEMP%) + stray root logs
$LegacyFlag = Join-Path $env:TEMP 'agentic-blarai-vm-stopped.flag'
if (Test-Path $LegacyFlag) {
    if (-not (Test-Path $StoppedVms) -or -not (Select-String -Path $StoppedVms -Pattern 'BlarAI-Orchestrator' -Quiet)) {
        Add-Content $StoppedVms 'BlarAI-Orchestrator'
    }
    Remove-Item $LegacyFlag -ErrorAction SilentlyContinue
}
Get-ChildItem "$Setup\ovms-*.log" -ErrorAction SilentlyContinue | Move-Item -Destination $LogDir -Force -ErrorAction SilentlyContinue
& "$PSScriptRoot\sync-harness.ps1"   # record any live-harness drift in git history

# Ask: Read-Host that degrades gracefully when no console input exists.
# Returns $null when input is impossible (automation), '' when user pressed Enter.
function Ask([string]$Prompt) {
    if ($Force) { return $null }
    try { return (Read-Host $Prompt) } catch { return $null }
}
function Get-AvailableGB {
    try { return [math]::Round((Get-Counter '\Memory\Available MBytes').CounterSamples[0].CookedValue / 1024, 1) }
    catch { return [math]::Round((Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory / 1MB, 1) }
}
function Find-OvDir([string[]]$candidates) {
    foreach ($c in $candidates) {
        if (Test-Path $c) {
            $xml = Get-ChildItem $c -Recurse -Filter 'openvino_model.xml' -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($xml) { return $xml.DirectoryName }
        }
    }
    return $null
}

# Parser values VALIDATED on OVMS 2026.2 (2026-06-10): 'qwen3' is NOT a valid
# tool_parser; Qwen3 (thinking) uses hermes3. qwen3coder is the dedicated
# parser for the Qwen3-Coder XML format. 'qwen3' IS valid as reasoning_parser.
switch ($Model) {
    'coder-30b' {
        $path  = Find-OvDir @('C:\models\coder-30b')
        $name  = 'coder-30b'
        $label = 'Qwen3-Coder-30B (deep coding)'
        # --enable_tool_guided_generation REQUIRES an explicit value; u8 KV halves cache RAM (64k ctx)
        $extra = @('--tool_parser','qwen3coder','--enable_tool_guided_generation','true','--kv_cache_precision','u8','--enable_prefix_caching','true')
        # OpenVINO 2026.2 known limitation: Qwen3-MoE (this 30B-A3B) in INT4 on the GPU can
        # lose accuracy on LONG prompts (the coding agent's repo-context case). The documented
        # workaround disables the micro-GEMM prefill transform (slight TTFT cost only). It is an
        # ENV var, not a CLI flag, so the inherited OVMS process below picks it up.
        # Added 2026-06-29 (BlarAI OpenVINO 2026.2 upgrade, §5 candidate A4). Measure the TTFT delta.
        $env:MOE_USE_MICRO_GEMM_PREFILL = '0'
        # KV pool 4 GB (87,381 tokens, which holds the 65,536+8,192 window declared in
        # opencode.json/model-profiles.json/openclaw.json5) and NO MoE expert offload; server
        # folder, pool size and offload come from Get-OvmsServeSettings (start-llm-lib.ps1).
        # Offload (OFFLOAD_RATIO 30, 2026-08-31, #1477/#1484) was removed under BlarAI #1610: on
        # 2026.3.1 it answered one request then hung, on 2026.5.1 it crashes with "out of GPU
        # resources" (coderfix-report 2026-12-11). Its purpose was MEMORY, not speed: it returned
        # ~4.2-4.4 GiB and kept free RAM at 3.6-4.0 GiB where no-offload fell to 0.72 GiB
        # (BlarAI docs/performance/coder_offload_ab_restored_ceiling_2026-09-01.json). Without it,
        # 2026-12-11 measured ~26 GB in use after load and ~29 GB during requests on a 31.3 GB box.
        # MEASURED NEED (2026-12-11, this configuration, BlarAI-worktrees _ov2026.5-run
        # coderfix-report.md E2 and coderbuild-report.md live run): loading and serving the coder
        # takes about 20 GiB over idle (19.6-20.1 GiB increment), 29 GB in use at the peak on this
        # 31.3 GB machine, lowest Available 1.9 GB. The floor stays 19 (LA directive #1313,
        # 2026-08-07, kept by the LA on 2026-12-11; BlarAI ADR-052 Part B, DEC-25; 21.5 was proposed
        # and declined): a start admitted between 19 and about 20 GiB free leaves the machine short,
        # the accepted risk. Kept in step with BlarAI's [fleet_dispatch].swap_min_free_gb
        # (services/assistant_orchestrator/config/default.toml): change one, change the other.
        $needGB = 19
    }
    'qwen3-14b' {
        $path  = Find-OvDir @('C:\models\qwen3-14b', 'C:\Users\mrbla\BlarAI\models\qwen3-14b')
        $name  = 'qwen3-14b'
        $label = 'Qwen3-14B (everyday)'
        $extra = @('--tool_parser','hermes3','--reasoning_parser','qwen3','--kv_cache_precision','u8','--enable_prefix_caching','true')
        # OPT-IN guardrail (default OFF): XGrammar-constrain tool calls to schema-valid
        # form like coder-30b does (closes the malformed-tool-call class on the fleet's
        # default model). UNPROVEN with this model's reasoning_parser (grammar + thinking
        # can interact badly upstream), so validate with test-guided-gen.ps1 BEFORE relying
        # on it overnight, then pass -GuidedGen. Back out = just drop the switch.
        if ($GuidedGen) { $extra += @('--enable_tool_guided_generation', 'true') }
        # Pool 2 GB, no offload, server $DefaultOvmsDir (Get-OvmsServeSettings): a dense model with
        # no experts to offload, and its window is not what #1477 measured. Do not carry the
        # coder's numbers across.
        $needGB = 13
    }
    'vision' {
        $path  = Find-OvDir @('C:\models\qwen3-vl-8b', 'C:\Users\mrbla\BlarAI\models\qwen3-vl-8b-instruct')
        $name  = 'qwen3-vl-8b'
        $label = 'Qwen3-VL-8B (screenshots)'
        $extra = @()
        # Pool 2 GB, no offload, server $DefaultOvmsDir (Get-OvmsServeSettings).
        $needGB = 10   # 6GB weights + KV cache headroom
    }
}
if (-not $path) { throw "Model files for '$Model' not found. Run 02-install-ovms-and-models.ps1 (or uncomment its optional downloads)." }

# Port pre-flight: something non-OVMS on 8000 would cause a misleading failure (or a false READY)
$listener = Get-NetTCPConnection -LocalPort 8000 -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1
if ($listener) {
    $owner = Get-Process -Id $listener.OwningProcess -ErrorAction SilentlyContinue
    if ($owner -and $owner.Name -ne 'ovms') {
        throw "Port 8000 is in use by '$($owner.Name)' (PID $($owner.Id)) which is NOT the model server. Close that program (or reboot) and try again."
    }
}

# The currently-loaded model's RAM comes back when we stop it - count the right amount per model.
$residentGB = @{ 'coder-30b' = 18; 'qwen3-14b' = 10; 'qwen3-vl-8b' = 6 }
$reclaimFromOvms = 0
if (Get-Process ovms -ErrorAction SilentlyContinue) {
    $cur = $null
    try {
        $rBody = Invoke-BoundedHttp -Url 'http://127.0.0.1:8000/v3/models' -TimeoutSec ([math]::Min(3, (Get-SecondsLeft)))
        $cur = (($rBody | ConvertFrom-Json).data | Select-Object -First 1).id
    } catch {}
    $reclaimFromOvms = if ($cur -and $residentGB.ContainsKey($cur)) { $residentGB[$cur] } else { 6 }
}

# ---------------- Memory assistant ----------------
if (-not $Force) {
    while ($true) {
        $avail = (Get-AvailableGB) + $reclaimFromOvms
        if ($avail -ge $needGB) { break }
        $shortfall = [math]::Round($needGB - $avail, 1)

        Write-Host ""
        Write-Host ("Loading {0} needs ~{1} GB available; you have ~{2} GB (about {3} GB short)." -f $label, $needGB, $avail, $shortfall) -ForegroundColor Yellow
        Write-Host "Here's what's using memory that you could close (SAVE YOUR WORK in them first):" -ForegroundColor Yellow

        $menu = @()
        $vm = Get-VM -Name 'BlarAI-Orchestrator' -ErrorAction SilentlyContinue
        if ($vm -and $vm.State -eq 'Running') {
            $menu += [pscustomobject]@{ Kind='vm'; Name='BlarAI assistant VM'; GB=2.0 }
        }
        $excluded = @('ovms','pwsh','powershell','WindowsTerminal','conhost','cmd','explorer','dwm',
                      'TextInputHost','ApplicationFrameHost','SystemSettings','TabTip','ShellExperienceHost')
        $apps = Get-Process |
            Where-Object { $_.Id -ne $PID } |
            Group-Object Name |
            ForEach-Object {
                [pscustomobject]@{
                    Kind = 'app'; Name = $_.Name
                    GB = [math]::Round((($_.Group | Measure-Object WorkingSet64 -Sum).Sum) / 1GB, 1)
                    HasWindow = ($_.Group | Where-Object { $_.MainWindowTitle }).Count -gt 0
                }
            } |
            Where-Object { $_.HasWindow -and $_.GB -ge 0.3 -and ($excluded -notcontains $_.Name) } |
            Sort-Object GB -Descending | Select-Object -First 7
        $menu += $apps

        if (-not $menu) {
            Write-Host "No obvious apps to close. Re-check after closing things yourself, or Continue anyway." -ForegroundColor Yellow
        }
        for ($i = 0; $i -lt $menu.Count; $i++) {
            Write-Host ("  [{0}] Close {1}   (frees ~{2} GB)" -f ($i+1), $menu[$i].Name, $menu[$i].GB)
        }
        Write-Host "  [R] Re-check memory    [C] Continue anyway (may freeze the machine)    [Q] Quit"
        $choice = Ask "Pick an option"

        if ($null -eq $choice) {
            Write-Host "No console input available - continuing without the assistant." -ForegroundColor Yellow
            break
        }
        elseif ($choice -match '^[Qq]$') {
            Write-Host "Nothing was loaded. Run this again when ready."
            exit 0
        }
        elseif ($choice -match '^[Cc]$') {
            Write-Host "Continuing despite low memory - if the machine crawls, close apps or reboot." -ForegroundColor Red
            break
        }
        elseif ($choice -match '^[Rr]$') {
            continue
        }
        elseif ($choice -match '^\d+$') {
            $idx = [int]$choice - 1
            if ($idx -lt 0 -or $idx -ge $menu.Count) { Write-Host "Not a valid number."; continue }
            $item = $menu[$idx]
            if ($item.Kind -eq 'vm') {
                $ok = Ask "Stop the BlarAI assistant VM? It can be restarted later; this script will offer to. (y/N)"
                if ($ok -eq 'y') {
                    Stop-VM -Name 'BlarAI-Orchestrator'
                    if (-not (Test-Path $StoppedVms) -or -not (Select-String -Path $StoppedVms -Pattern 'BlarAI-Orchestrator' -Quiet)) {
                        Add-Content $StoppedVms 'BlarAI-Orchestrator'
                    }
                    Write-Host "BlarAI VM stopped (the restart offer is remembered until you accept it)." -ForegroundColor Green
                }
            } else {
                $ok = Ask "Close $($item.Name)? Save any work in it FIRST. (y/N)"
                if ($ok -eq 'y') {
                    Get-Process -Name $item.Name -ErrorAction SilentlyContinue |
                        Where-Object { $_.MainWindowTitle } |
                        ForEach-Object { $null = $_.CloseMainWindow() }
                    Start-Sleep -Seconds 5
                    $left = Get-Process -Name $item.Name -ErrorAction SilentlyContinue
                    if ($left) {
                        $forceClose = Ask "$($item.Name) is still running (it may be asking you to save). Force-close it? Unsaved work WILL be lost. (y/N)"
                        if ($forceClose -eq 'y') { $left | Stop-Process -Force }
                    }
                }
            }
            continue
        }
        else {
            Write-Host "Not a valid option."
            continue
        }
    }
}

# Interactive runs: the memory assistant above waits on a person, not the machine, so the budget
# restarts here. Automated runs (-Force, every BlarAI and watchdog start) never restart it.
if (-not $Force) { $deadline = (Get-Date).AddSeconds($StartLlmBudgetSec) }
if ((Get-SecondsLeft) -lt $StartLlmMinLaunchSec) {
    Write-Host "FATAL: only $([int](Get-SecondsLeft)) s of start-llm's $StartLlmBudgetSec s budget remain before launch (needs $StartLlmMinLaunchSec). Nothing was stopped or started." -ForegroundColor Red
    exit 1
}

# Egress precondition (#1610, every model): the server about to be launched must be blocked from
# sending anything off this machine by its own outbound firewall rule. No rule, or rules that cannot
# be read: refuse BEFORE the running model is stopped, so a refused start changes nothing.
$fw = Test-OvmsOutboundBlocked -Exe $Ovms
if (-not $fw.Blocked) {
    Write-Host "FATAL: refusing to start $Ovms - $($fw.Detail)" -ForegroundColor Red
    exit 1
}
Write-Host "Firewall: $($fw.Detail)."

# ---------------- Stop old model, start the new one ----------------
Remove-Item "$StateDir\server-should-run.txt" -ErrorAction SilentlyContinue   # watchdog stands down during the swap
Get-Process ovms -ErrorAction SilentlyContinue | Stop-Process -Force
Start-Sleep -Seconds 2

# Flags VALIDATED against OVMS 2026.2 on this machine (2026-06-10):
#   --model_path <dir>    local OpenVINO IR model (--source_model is HF-pull mode ONLY)
#   --model_name          served name (= model id in opencode.json / openclaw.json)
#   --rest_bind_address 127.0.0.1  REQUIRED - OVMS defaults to 0.0.0.0 (all interfaces)!
#   --cache_size <GB>     KV-cache POOL size in GB (runtime attention cache) -- NOT the compile cache.
#                         Per model, from Get-OvmsServeSettings (start-llm-lib.ps1): coder-30b 4,
#                         qwen3-14b and vision 2. The coder's is PAIRED WITH THE CONTEXT WINDOW IN
#                         THREE OTHER FILES. Change one, change all four, and re-measure.
#
#                         THE POOL IS A TOKEN CEILING, not a speed knob. KV bytes/token at u8 for
#                         Qwen3-Coder-30B-A3B (48 layers, 4 KV heads, head_dim 128) = 2*48*4*128 =
#                         49,152, so:
#                             cache_size 1 -> 21,845 tokens
#                             cache_size 2 -> 43,690 tokens
#                             cache_size 3 -> 65,536 tokens
#                             cache_size 4 -> 87,381 tokens   <- coder-30b
#                         The declared window (opencode.json / model-profiles.json /
#                         openclaw.json5) is 65,536 + 8,192 = 73,728 -- 84% of the pool -- so the
#                         CLIENT compacts before the SERVER can evict. Never let the declared
#                         window exceed the pool: on 2026.3.1 an over-large request killed the
#                         process with an empty error log; on 2026.5.1 at cache_size 1 a full pool
#                         (about 19k tokens) returned truncated, then EMPTY, answers with HTTP 200
#                         (coderfix-report 2026-12-11, E1). Neither refuses the request.
#
#                         NO MoE OFFLOAD (BlarAI #1610). OFFLOAD_RATIO 30 was added 2026-08-31
#                         (#1477/#1484) for MEMORY: weights 15.19 GiB + a 4 GiB pool did not fit
#                         the 17.98 GiB shared-GPU budget measured then. That budget was a wrong
#                         registry value (SystemPartitionCommitLimitPercentage 57, restored to 87
#                         on 2026-09-01); at the restored 25.175 GiB ceiling no-offload peaks at
#                         19.7-19.8 GiB and fits (BlarAI docs/performance/
#                         coder_offload_ab_restored_ceiling_2026-09-01.json). What offload still
#                         bought was free SYSTEM RAM: 3.65-3.98 GiB lowest free with it, 0.72 GiB
#                         without, at a cost of 284-342 s first-turn TTFT against 44-46 s.
#                         It was removed because it no longer serves: 2026.3.1 with offload
#                         answers one request and then never again; 2026.5.1 with offload crashes
#                         with "out of GPU resources" (coderfix-report 2026-12-11). Measured
#                         without it on 2026.5.1: ~26 GB in use after load, ~29 GB during
#                         requests, lowest Available 2.16 GB in a 40-request endurance run on a
#                         31.3 GB box with a 9 GB baseline.
#
#                         THROUGHPUT IS NOT A REASON EITHER WAY. Between-pass variance for ONE
#                         config has measured ~40%; no speed claim between configs survives that.
#
#                         DO NOT QUOTE A SHORT PROBE AS CODER THROUGHPUT. Every historical figure
#                         (38.58 in June, "36-39", the "13x cliff") came from 128-256 token
#                         completions. Sustained realistic generation measures ~12 tok/s, and the
#                         June baseline this project anchored a whole investigation to was itself a
#                         256-token probe. Use scripts/measure_coder_sustained.py in the BlarAI
#                         repo: page-sized generations, continuous resource sampling, and DRIFT --
#                         drift is how an over-budget config reveals itself and a single sample
#                         cannot see it.
#
#                         WHY max_output_tokens STAYS AT 8192 rather than rising with the window:
#                         output is not what buys a longer session, context is. At ~12 tok/s an
#                         8,192-token reply already needs ~11 minutes of unbroken generation
#                         against a 600 s ACP idle breaker that cannot read a long file write as
#                         progress -- the exact shape that killed every candidate in the
#                         2026-08-31 00:39 dispatch. 16,384 would double that to ~23 minutes.
#   --cache_dir <dir>     COMPILED-MODEL on-disk cache (#747). OVMS folds this into the CB LLM node's
#                         plugin_config JSON as CACHE_DIR. The #740/W7 revert was a PATH-FORMAT bug, not
#                         a mechanism bug: a Windows BACKSLASH path (C:\Users\...) makes the folded JSON
#                         invalid (\U is not a valid JSON escape -> "Plugin config is in wrong format").
#                         A FORWARD-SLASH path folds into valid JSON (docs example: --cache_dir
#                         /models/.ov_cache). On GPU the cache is compiled kernels (.cl_cache), reused
#                         across restarts for the same OVMS version/device/model/shape -> ~30-90s saved
#                         per swap. Files are keyed per model, but NOT shared across OVMS versions:
#                         each server folder gets its own cache folder (below).
# #1484: the compiled-kernel cache lives on B:, NOT on C: beside the page file and the
# memory-mapped weights. C: measured 12.9 GB free of 951 GB (1%) with this cache holding
# 23.05 GiB of it; a cold compile could not complete and OVMS died silently, and the
# weights are mmap'd from that same starving volume. Overridable so a box without B:
# still works: BLARAI_OVMS_CACHE_DIR wins, else B: when present, else the state folder.
# #1610: the folder is VERSION-SPECIFIC, named after the server folder (Get-OvmsCompileCacheDir):
# C:\ovms -> B:/blarai/ovms-model-cache (the 2026.3.1 blobs qwen3-14b and vision use);
# C:\ovms-2026.5.1 -> B:/blarai/ovms-model-cache-2026.5.1. Two builds never share blobs.
$ModelCacheDir = Get-OvmsCompileCacheDir -OvmsDir $Serve.OvmsDir -OverrideDir $env:BLARAI_OVMS_CACHE_DIR `
                     -HasBDrive (Test-Path 'B:\') -StateDir $StateDir
New-Item -ItemType Directory -Force $ModelCacheDir | Out-Null

# --cache_dir and --plugin_config CANNOT BOTH BE PASSED. On the continuous-batching LLM
# servable OVMS folds cache_dir INTO plugin_config as CACHE_DIR (#747), so supplying both
# yields "Plugin config is in wrong format" and the server dies during load with an EMPTY
# stderr -- observed 2026-08-31, twice, and it looks exactly like a model failure. So the
# cache directory now travels INSIDE the JSON, and --cache_dir is gone.
#
# THE BACKSLASHES ARE LOAD-BEARING (New-OvmsPluginJson). Start-Process -ArgumentList does not
# escape embedded double quotes, so a plain JSON string arrives at OVMS as {CACHE_DIR:...} --
# not valid JSON, same fatal error. \" is what makes the child process receive a real quote.
# This was established by killing two measurement runs on it; do not "tidy" these away, and if
# you change that function, START THE SERVER and confirm it reaches AVAILABLE before committing.
$pluginJson = New-OvmsPluginJson -CacheDir $ModelCacheDir -OffloadRatio $Serve.OffloadRatio
$args2 = New-OvmsArgs -ModelPath $path -Name $name -CacheSizeGB $Serve.CacheSizeGB -PluginJson $pluginJson -Extra $extra

# Dated server logs (rotated, keep newest 20) - these ARE the diagnostics when something dies later
Get-ChildItem $LogDir -Filter 'ovms-*.log' -ErrorAction SilentlyContinue |
    Sort-Object LastWriteTime -Descending | Select-Object -Skip 20 |
    Remove-Item -ErrorAction SilentlyContinue
$stamp  = Get-Date -Format 'yyyyMMdd-HHmmss'
$OutLog = Join-Path $LogDir "ovms-$Model-$stamp.out.log"
$ErrLog = Join-Path $LogDir "ovms-$Model-$stamp.err.log"

Write-Host ""
Write-Host "Starting $label ... (~15s on a warm compile cache; up to ~5 min COLD — the first load after install or an OVMS upgrade compiles + writes the .cl_cache, #747)" -ForegroundColor Cyan
# -WindowStyle Hidden (2026-07-08, LA-requested; the #761/lesson-219 sweep's
# console-children rule): OVMS is a non-interactive console server with stdout+
# stderr fully file-redirected — its window carried nothing and was one
# accidental click from killing a live dispatch. Hidden ONLY because it is not
# a TUI: NEVER hide the BlarAI launcher (Textual crashes on a hidden console).
# #1497: the PYTHON-ENABLED OVMS build needs its own python DLLs on PATH, or ovms.exe dies at
# startup with STATUS_DLL_NOT_FOUND (0xC0000135) before writing a single log line -- an empty log
# and a dead server, which reads like anything at all.
#
# WHY THIS BUILD. The python_off package forces the MINJA chat-template engine (it is "the only
# option for builds without Python", per OVMS's own llm_calculator.proto), and OVMS 2026.3's
# release notes name Qwen3-Coder as one of exactly three templates MINJA CANNOT RENDER. Its docs
# are blunter still: "using tools is not supported in configuration without Python." So every
# coder run before 2026-09-01 rendered prior tool-call turns by dumping raw JSON into the prompt,
# which is the corruption qwen-proxy's xmlify_history was written to paper over. Measured on the
# swap: the SAME multi-turn conversation costs 439 prompt tokens under Minja and 380 under Jinja,
# and the startup warning "Minja cannot render this template's tool calls correctly" went 1 -> 0.
#
# Set on the PARENT so the child inherits it: a machine-wide PATH edit would be a shared-state
# change nobody asked for, and an env var set only in some other shell would not survive a reboot.
# The SELECTED server's python folder goes FIRST (Get-OvmsPythonPath), so a different server's
# python folder already on an inherited PATH cannot shadow its DLLs (#1610: two OVMS builds).
$ovmsPy = Get-OvmsPythonPath -OvmsDir $Serve.OvmsDir -CurrentPath $env:PATH `
              -PythonDirExists (Test-Path (Join-Path $Serve.OvmsDir 'python'))
$ovmsPythonDir = $ovmsPy.PythonDir
if ($ovmsPy.Present) {
    $env:PATH = $ovmsPy.Path
} else {
    Write-Host "NOTE: $ovmsPythonDir is absent - this looks like a python_off OVMS build. Tool calling is UNSUPPORTED on that build (OVMS docs) and multi-turn history will be corrupted; reinstall the python_on package. (#1497)" -ForegroundColor Yellow
}
$proc = Start-Process -FilePath $Ovms -ArgumentList $args2 -PassThru -WindowStyle Hidden `
        -RedirectStandardOutput $OutLog -RedirectStandardError $ErrLog

function Show-LogTail {
    $tailFile = if ((Test-Path $ErrLog) -and (Get-Item $ErrLog).Length -gt 0) { $ErrLog } else { $OutLog }
    Write-Host "--- last 15 lines of the server log ---" -ForegroundColor Yellow
    Get-Content $tailFile -Tail 15 -ErrorAction SilentlyContinue
    Write-Host "Full log: $tailFile" -ForegroundColor Yellow
}

# The load poll runs until start-llm's own deadline ($StartLlmBudgetSec from the script's first line,
# start-llm-lib.ps1). A COLD compile-cache load measured ~289 s on 2026.3.1 (#747: first compile +
# writing ~15 GB of .cl_cache) and ~117 s on 2026.5.1; a WARM load is ~12-45 s.
#
# Every failure after the launch ends in Stop-StartedServer: the sentinel goes (the watchdog must not
# restart what failed), the server THIS script launched is stopped by its PID and waited for (at most
# $StartLlmStopReserveSec), and the log tail is shown. A failed start never leaves a server running.
function Stop-StartedServer {
    Remove-Item "$StateDir\server-should-run.txt" -ErrorAction SilentlyContinue
    if ($proc -and -not $proc.HasExited) {
        Write-Host "Stopping the model server this start launched (PID $($proc.Id))." -ForegroundColor Red
        try {
            Stop-Process -Id $proc.Id -Force -ErrorAction Stop
            if (-not $proc.WaitForExit($StartLlmStopReserveSec * 1000)) { Write-Host "WARNING: model server PID $($proc.Id) did not exit within $StartLlmStopReserveSec s of being stopped." -ForegroundColor Red }
        } catch {
            if (-not $proc.HasExited) { Write-Host "WARNING: could not stop model server PID $($proc.Id): $($_.Exception.Message)" -ForegroundColor Red }
        }
    }
    Show-LogTail
}
do {
    Start-Sleep -Milliseconds ([int](1000 * [math]::Min(3, (Get-SecondsLeft))))
    try {
        $respBody = Invoke-BoundedHttp -Url 'http://127.0.0.1:8000/v3/models' -TimeoutSec ([math]::Min(3, (Get-SecondsLeft)))
        $ids = @((($respBody | ConvertFrom-Json).data) | ForEach-Object { $_.id })
        if ($ids -contains $name) {
            # READY is NOT announced here, and the watchdog sentinel is NOT armed here. The model is
            # listed, but the coding agent talks to the proxy below, and a listed model is not yet a
            # serving one (the answer guard below). The sentinel is written only after every check
            # has passed, just before READY: armed earlier, a server that dies during the checks
            # could be restarted by the watchdog while this script is still deciding (#1610).

            # --- Tool-call repair proxy (qwen-proxy) ---------------------------------
            # OpenCode points at http://127.0.0.1:8099 (see opencode.json); this proxy
            # forwards to OVMS and repairs Qwen3-Coder-30B's multi-turn tool-call format
            # (transparent passthrough for the other models). Started once; it is
            # stateless and survives model swaps, so we only start it if 8099 is free.
            #
            # THE INTERPRETER IS CHOSEN EXPLICITLY, NOT TAKEN FROM PATH. #1497 prepends
            # C:\ovms\python to PATH above so ovms.exe can find its DLLs. That directory
            # ships an EMBEDDED CPython carrying a python312._pth file, which puts it in
            # isolated mode -- and isolated mode does NOT place a script's own directory on
            # sys.path. `Get-Command pythonw` after that edit therefore returns an
            # interpreter that CANNOT import qwen-proxy's sibling qwen_toolcall_fix, and the
            # proxy dies at its import line in milliseconds. Measured 2026-09-01: the same
            # command returns C:\Python314\pythonw.exe before the prepend and
            # C:\ovms\python\pythonw.exe after it. The exclusion compares NORMALISED paths
            # with an explicit trailing separator; a bare prefix is wrong in both directions
            # (it rejects C:\ovms\python-tools, and misses a forward-slash PATH spelling).
            # It does not resolve junctions or subst drives (#1511) -- those are caught a
            # step later by the probe below rather than at selection.
            #
            # WHAT "VERIFIED" MEANS HERE IS THAT THE ENDPOINT ANSWERS, NOT THAT A PORT IS
            # OPEN AND NOT THAT A PID MATCHES. A port check proves only that something is
            # bound. A pid check is worse than it looks: the proxy may bind in a CHILD of the
            # process we launched (and the Store-Python App Execution Alias re-execs into a
            # different pid entirely), so comparing pids rejects a perfectly good proxy --
            # measured doing exactly that. And it would guard the wrong branch: the proxy
            # survives model swaps, so `already listening` is the NORMAL path on every swap
            # after the first, and a squatter found there was previously accepted outright.
            # Both paths therefore converge on ONE functional probe: ask the endpoint the
            # coding agent will use for the model it is about to use. Nothing that is not
            # this proxy in front of this model can answer that.
            #
            # A FATAL MUST `exit`, NOT `throw`. This block runs inside the READY poll's
            # try/catch. Under $ErrorActionPreference 'Stop' an unguarded failure becomes a
            # terminating error the poll swallows; the model is still loaded, so the poll
            # re-enters and prints READY every three seconds until the 480s deadline, then
            # reports a load timeout that never happened (measured: 37 false READY prints).
            $ProxyPort  = 8099
            $proxyFatal = $null
            $proxyUp    = $null
            try {
                $proxyUp = Get-NetTCPConnection -LocalPort $ProxyPort -State Listen -ErrorAction SilentlyContinue
                $proxyPreexisting = [bool]$proxyUp

                if (-not $proxyUp) {
                    $proxyPy   = Join-Path $Setup 'tools\qwen-proxy.py'
                    $ovmsPyDir = [IO.Path]::GetFullPath((Join-Path (Split-Path $Ovms -Parent) 'python')).TrimEnd([IO.Path]::DirectorySeparatorChar) +
                                 [IO.Path]::DirectorySeparatorChar

                    $py = $null
                    foreach ($proxyCand in @('pythonw', 'python')) {
                        foreach ($proxyFound in @(Get-Command $proxyCand -All -ErrorAction SilentlyContinue)) {
                            if (-not $proxyFound.Source) { continue }
                            $proxySrc = $proxyFound.Source
                            # A path GetFullPath cannot parse is not one we can compare. Keep the raw
                            # string: that fails the exclusion OPEN, and the probe below catches it.
                            try { $proxySrc = [IO.Path]::GetFullPath($proxySrc) } catch { }
                            # Excluded: the selected server's python\ AND every other OVMS install's
                            # (any folder named ovms* holding a python\ folder, e.g. C:\ovms\python while
                            # the coder runs from C:\ovms-2026.5.1): each is the same isolated embedded
                            # interpreter (#1610 review finding 6).
                            if (-not $proxySrc.StartsWith($ovmsPyDir, [StringComparison]::OrdinalIgnoreCase) -and
                                $proxySrc -notmatch '(?i)[\\/]ovms[^\\/]*[\\/]python[\\/]') {
                                $py = $proxySrc; break
                            }
                        }
                        if ($py) { break }
                    }

                    if (-not (Test-Path $proxyPy)) {
                        $proxyFatal = "the tool-call fixer is not on disk at $proxyPy."
                    } elseif (-not $py) {
                        $proxyFatal = "no Python outside the OVMS installs' python folders ($ovmsPyDir and any other ovms*\python\) is on PATH. The OVMS build's embedded interpreter runs in isolated mode (python312._pth) and cannot import the fixer's sibling module, so it is not a usable substitute."
                    } else {
                        $proxyStamp  = Get-Date -Format 'yyyyMMdd-HHmmss'
                        $proxyOutLog = Join-Path $LogDir "qwen-proxy-$proxyStamp.out.log"
                        $proxyErrLog = Join-Path $LogDir "qwen-proxy-$proxyStamp.err.log"
                        Start-Process -FilePath $py -ArgumentList $proxyPy `
                            -WorkingDirectory (Join-Path $Setup 'tools') -WindowStyle Hidden `
                            -RedirectStandardOutput $proxyOutLog -RedirectStandardError $proxyErrLog | Out-Null

                        # Poll rather than sleep-and-hope: binding a loopback port is near-instant on
                        # the healthy path, so this returns well inside a second when the proxy is fine.
                        $proxyDeadline = (Get-Date).AddSeconds(15)
                        # Capped by start-llm's own deadline when there is one (#1610).
                        if ($deadline -and $deadline -lt $proxyDeadline) { $proxyDeadline = $deadline }
                        do {
                            Start-Sleep -Milliseconds 250
                            $proxyUp = Get-NetTCPConnection -LocalPort $ProxyPort -State Listen -ErrorAction SilentlyContinue
                        } while (-not $proxyUp -and (Get-Date) -lt $proxyDeadline)

                        if (-not $proxyUp) {
                            $proxyWhy = @()
                            foreach ($proxyLog in @($proxyErrLog, $proxyOutLog)) {
                                if (Test-Path $proxyLog) {
                                    $proxyText = Get-Content -LiteralPath $proxyLog -Raw -ErrorAction SilentlyContinue
                                    if ($proxyText) { $proxyWhy += "--- $proxyLog ---"; $proxyWhy += $proxyText.TrimEnd() }
                                }
                            }
                            if (-not $proxyWhy) { $proxyWhy = @("(the proxy wrote nothing to $proxyErrLog)") }
                            $proxyFatal = ("the tool-call fixer did NOT come up on 127.0.0.1:$ProxyPort within 15s, started with $py. Its own output follows:" +
                                [Environment]::NewLine + ($proxyWhy -join [Environment]::NewLine))
                        }
                    }
                }

                # ONE probe for both paths: whatever is on that port -- pre-existing or just
                # started -- must serve the model the coding agent is about to ask for.
                if (-not $proxyFatal) {
                    $proxyServed = $null
                    # A HARD wall-clock bound on the whole answer (#1610, Invoke-BoundedHttp in
                    # start-llm-lib.ps1): a listener that sends headers and stalls cannot hold the
                    # start. Capped by start-llm's deadline when there is one.
                    $probeSec = 15.0
                    if ($deadline) { $probeLeft = ($deadline - (Get-Date)).TotalSeconds; if ($probeLeft -lt $probeSec) { $probeSec = [math]::Max(0.0, $probeLeft) } }
                    try {
                        $probeBody   = Invoke-BoundedHttp -Url "http://127.0.0.1:$ProxyPort/v3/models" -TimeoutSec $probeSec
                        $proxyServed = @(((($probeBody | ConvertFrom-Json).data) | ForEach-Object { $_.id }))
                    } catch {
                        $proxyFatal = "something is listening on 127.0.0.1:$ProxyPort but it did not answer a model query: $($_.Exception.Message)"
                    }
                    if (-not $proxyFatal) {
                        if ($proxyServed -contains $name) {
                            $proxyHow = if ($proxyPreexisting) { 'already running' } else { "started with $py" }
                            Write-Host "Tool-call fixer verified on http://127.0.0.1:$ProxyPort - it answered for $name ($proxyHow)." -ForegroundColor Green
                        } else {
                            $proxyFatal = "127.0.0.1:$ProxyPort answered, but it serves [$($proxyServed -join ', ')] rather than $name. That is not this model's fixer, so the coding agent would be talking to the wrong thing."
                        }
                    }
                }
            } catch {
                # Anything terminating in here -- a launch that cannot create the process, an
                # unreadable log, a malformed path -- IS the proxy failing to start. Recorded as
                # fatal so it exits below, rather than escaping into the READY poll to be retried.
                $proxyFatal = "the tool-call fixer could not be started: $($_.Exception.Message)"
            }

            if ($proxyFatal) {
                Write-Host ''
                Write-Host "FATAL: $proxyFatal" -ForegroundColor Red
                Write-Host "The coding agent's baseURL is http://127.0.0.1:$ProxyPort, so every model call would fail, every candidate would idle for its full breaker window and be killed having written nothing, and the model server would log 'All requests: 0'. Refusing to report READY. (#1495)" -ForegroundColor Red
                # Guarded on the variable too: this is the FATAL path, outside the try above, so a
                # throw here would escape into the READY poll and reinstate the retry loop.
                if ($StoppedVms -and (Test-Path $StoppedVms)) {
                    # exit skips the VM-restart offer further down; say so rather than leave a VM
                    # quietly stopped. The list persists, so the offer returns on the next good run.
                    Write-Host "NOTE: a VM stopped earlier by this tool is still down - its restart offer is further down the script and was not reached. It will be offered again on the next successful start." -ForegroundColor Yellow
                }
                # Stop the server this start launched (#1610): a failed start leaves nothing running.
                # Guarded on $proc: this block is also driven standalone by verify-coder-proxy-verified.
                if ($proc) { Stop-StartedServer }
                exit 1   # NOT throw - the enclosing READY poll catches terminating errors and retries
            }
            # -------------------------------------------------------------------------

            # --- Answer guard (BlarAI #1610) ---------------------------------------------------
            # A listed model is not a serving model: on 2026-12-11 the production coder answered
            # its first request and then never another, while /v3/models kept listing it. So
            # before READY, TWO tiny chat requests go through the endpoint the coding agent uses
            # (the proxy) and BOTH must answer with content inside the bounds in start-llm-lib.ps1
            # ($AnswerGuardFirstTimeoutSec / $AnswerGuardNextTimeoutSec, hard wall-clock limits),
            # each capped by this script's deadline. If not: Stop-StartedServer (server stopped by
            # PID, sentinel absent) and the start fails with exit 1.
            # Same rule as the proxy block: exit, never throw, inside the READY poll's try/catch.
            if ($Serve.AnswerGuard) {
                $guardUrl  = "http://127.0.0.1:$ProxyPort/v3/chat/completions"
                $guardCall = New-AnswerGuardInvoker -Url $guardUrl -Name $name
                Write-Host "Answer guard: two tiny requests through $guardUrl (bounds $AnswerGuardFirstTimeoutSec s, then $AnswerGuardNextTimeoutSec s)..." -ForegroundColor Cyan
                $guard = $null
                try {
                    $guard = Test-OvmsAnswersTwice -Invoke $guardCall -FirstTimeoutSec $AnswerGuardFirstTimeoutSec `
                                 -NextTimeoutSec $AnswerGuardNextTimeoutSec -Deadline $deadline
                } catch {
                    $guard = [pscustomobject]@{ Ready = $false; Answered = 0; Seconds = @(); Detail = "the guard itself failed: $($_.Exception.Message)" }
                }
                if ($guard.Ready) {
                    Write-Host ("Answer guard passed: 2 of 2 answered ({0} s)." -f ($guard.Seconds -join ' s, ')) -ForegroundColor Green
                } else {
                    Write-Host ''
                    Write-Host "FATAL: $name loaded but does not keep answering - $($guard.Detail) ($($guard.Answered) of 2 answered)." -ForegroundColor Red
                    Write-Host "Refusing to report READY: a server that answers once and then hangs would idle every coding candidate to its breaker. (#1610)" -ForegroundColor Red
                    Stop-StartedServer
                    exit 1   # NOT throw - the enclosing READY poll catches terminating errors and retries
                }
            }

            # Now it is true: the model answers and the endpoint the coding agent uses is live.
            # Only now is the watchdog armed for THIS model (#1610: never before the checks pass).
            Set-Content "$StateDir\server-should-run.txt" $Model
            Write-Host "READY: $name is now loaded. (Watchdog armed: auto-restart if it dies.)" -ForegroundColor Green
            Write-Host "Double-click 'Open Coding Chat' to start coding (it picks this model automatically)." -ForegroundColor Green

            # Offer to restart VMs this tool stopped earlier (names removed ONLY when restarted)
            if ($Model -ne 'coder-30b' -and (Test-Path $StoppedVms)) {
                $vmNames = @(Get-Content $StoppedVms | Where-Object { $_ })
                $remaining = @()
                foreach ($vmName in $vmNames) {
                    $vm = Get-VM -Name $vmName -ErrorAction SilentlyContinue
                    if ($vm -and $vm.State -ne 'Running') {
                        $back = Ask "Earlier I stopped the '$vmName' VM. Start it again now? (y/N)"
                        if ($back -eq 'y') { Start-VM -Name $vmName; Write-Host "$vmName starting." -ForegroundColor Green }
                        else { $remaining += $vmName }   # keep the offer for next time
                    }
                }
                if ($remaining.Count -gt 0) { Set-Content $StoppedVms $remaining } else { Remove-Item $StoppedVms -ErrorAction SilentlyContinue }
            }
            exit 0
        } elseif ($ids.Count -eq 0) {
            Write-Host "  server is up, model still loading..."
        } else {
            Write-Host "  a server answered but with the wrong model ($($ids -join ',')) - still waiting..." -ForegroundColor Yellow
        }
    } catch { Write-Host "  loading..." }
    if ($proc.HasExited) {
        Stop-StartedServer
        throw "The model server exited (code $($proc.ExitCode)). NOTE: your previous model was already stopped - double-click a model launcher to load one."
    }
} while ((Get-Date) -lt $deadline)
Stop-StartedServer
throw "The model server did not become ready within start-llm's $StartLlmBudgetSec s budget. NOTE: your previous model was already stopped - double-click a model launcher to retry."
