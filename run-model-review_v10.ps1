#!/usr/bin/env pwsh
#requires -Version 7.2
<#
  run-model-review.ps1 (v10)

  Fixes for Codex CLI version drift:
  - Detects supported flags via `codex exec --help` (e.g., --ask-for-approval, --output-last-message).
  - Uses a robust prompt delivery strategy:
      1) Try stdin mode with "-" (if accepted)
      2) If Codex rejects "-", retry by passing the prompt as the positional [PROMPT] argument.

  Also adds best-effort flag detection for Copilot CLI via `copilot --help`:
  - Only passes flags if they appear supported.

  Keeps:
  - ANSI/VT escape stripping
  - duration_ms / duration_s
  - Per-run timeout with kill
  - Multi-provider runs (Ollama, Codex, Copilot) and multi-model loops

  Usage:
    pwsh ./run-model-review_v10.ps1 -RepoPath ./MudBlazor -OutDir ./runs1
    pwsh ./run-model-review_v10.ps1 -RepoPath ./MudBlazor -OutDir ./runs1 -SkipOllama -SkipCopilot
#>

param(
  [Parameter(Mandatory = $true)]
  [string]$RepoPath,

  [string]$OutDir = "./model-runs",

  # Per-run timeout (seconds). If exceeded, process is killed and file is still written.
  [int]$PerRunTimeoutSec = 1800,

  # M1 16GB-friendly Ollama model list (7B/8B class)
  [string[]]$OllamaModels = @(
    "qwen2.5-coder:7b",
    "llama3.1:8b",
    "mistral:7b",
    "qwen2.5:7b"
  ),

  # Codex models (from your Codex "Select Model" menu)
  [string[]]$CodexModels = @(
    "gpt-5.2-codex",
    "gpt-5.3-codex",
    "gpt-5.1-codex-max",
    "gpt-5.2",
    "gpt-5.1-codex-mini"
  ),

  # Codex reasoning effort levels (Codex config key: model_reasoning_effort)
  [string[]]$CodexEfforts = @("medium"),

  # Copilot CLI models (exact names from copilot --help)
  [string[]]$CopilotModels = @(
    "claude-sonnet-4.5",
    "claude-opus-4.6",
    "claude-opus-4.5",
    "claude-haiku-4.5",
    "claude-sonnet-4",
    "gemini-3-pro-preview",
    "gpt-5.2-codex",
    "gpt-5.2",
    "gpt-5.1-codex-max",
    "gpt-5.1-codex",
    "gpt-5.1",
    "gpt-5",
    "gpt-5.1-codex-mini",
    "gpt-5-mini",
    "gpt-4.1"
  ),

  [switch]$SkipCodex,
  [switch]$SkipOllama,
  [switch]$SkipCopilot,

  [switch]$IncludeStructure,

  [int]$MaxStructureChars = 12000,
  [int]$MaxStructureLines = 800,

  [bool]$PreferGitList = $true
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$script:RunSummaries = @()

function Add-RunSummary {
  param(
    [string]$provider,
    [string]$model,
    [string]$filePath,
    [int]$exitCode,
    [int64]$durationMs,
    [bool]$timedOut,
    [bool]$killed,
    [string]$content
  )

  $lines = 0
  if ($null -ne $content -and $content.Length -gt 0) {
    $lines = ($content -split "`r?`n").Count
  }
  $success = ($exitCode -eq 0 -and -not $timedOut -and -not $killed)

  $script:RunSummaries += [pscustomobject]@{
    Provider    = $provider
    Model       = $model
    File        = $filePath
    ExitCode    = $exitCode
    DurationMs  = $durationMs
    DurationS   = [math]::Round($durationMs / 1000.0, 3)
    TimedOut    = $timedOut
    Killed      = $killed
    Lines       = $lines
    Chars       = if ($null -ne $content) { $content.Length } else { 0 }
    Success     = $success
  }
}

function Write-RunSummaryTable([string]$outDir) {
  if (-not $script:RunSummaries -or $script:RunSummaries.Count -eq 0) { return }

  $summaryPath = Join-Path $outDir "run-summary.md"
  $rows = $script:RunSummaries | Sort-Object Provider, Model

  $table = @()
  $table += "# Run Summary"
  $table += ""
  $table += "| Provider | Model | Success | Exit | Duration (s) | Timeout | Killed | Lines | Chars | File |"
  $table += "|---|---|---|---|---|---|---|---|---|---|"

  foreach ($r in $rows) {
    $fileName = [System.IO.Path]::GetFileName($r.File)
    $table += "| $($r.Provider) | $($r.Model) | $($r.Success) | $($r.ExitCode) | $($r.DurationS) | $($r.TimedOut) | $($r.Killed) | $($r.Lines) | $($r.Chars) | $fileName |"
  }

  Set-Content -LiteralPath $summaryPath -Value ($table -join "`n") -Encoding UTF8
  Write-Host "Saved: $summaryPath"
}

function Sanitize-FileName([string]$name) {
  $invalid = [System.IO.Path]::GetInvalidFileNameChars()
  foreach ($c in $invalid) { $name = $name.Replace($c, "_") }
  return ($name -replace "\s+", "_")
}

function Ensure-Dir([string]$path) {
  if (-not (Test-Path -LiteralPath $path)) {
    New-Item -ItemType Directory -Path $path | Out-Null
  }
}

function Resolve-ExePath([string]$path) {
  if ([string]::IsNullOrWhiteSpace($path)) { return $null }
  try {
    $item = Get-Item -LiteralPath $path -ErrorAction Stop
    if ($item.LinkType) {
      $target = $item.Target
      if ($target -and (Test-Path -LiteralPath $target)) { return $target }
    }
    if (Test-Path -LiteralPath $path) { return $path }
  } catch { }
  return $null
}

function Find-Executable([string]$name, [string[]]$candidates) {
  $cmd = Get-Command $name -ErrorAction SilentlyContinue
  if ($cmd) {
    $resolved = Resolve-ExePath $cmd.Source
    if ($resolved) { return $resolved }
  }
  foreach ($p in $candidates) {
    $resolved = Resolve-ExePath $p
    if ($resolved) { return $resolved }
  }
  $which = Get-Command which -ErrorAction SilentlyContinue
  if ($which) {
    $p = (& $which.Source $name 2>$null | Select-Object -First 1)
    $resolved = Resolve-ExePath $p
    if ($resolved) { return $resolved }
  }
  return $null
}

function Strip-Ansi([string]$s) {
  if ([string]::IsNullOrEmpty($s)) { return $s }
  $s = [regex]::Replace($s, "\x1B\[[0-9;?]*[ -/]*[@-~]", "")           # CSI
  $s = [regex]::Replace($s, "\x1B\][^\x07]*(\x07|\x1B\\)", "")        # OSC
  $s = [regex]::Replace($s, "\x1B[@-Z\\-_]", "")                      # single ESC
  return $s
}

function Invoke-External {
  param(
    [Parameter(Mandatory = $true)][string]$ExePath,
    [Parameter(Mandatory = $true)][string[]]$Args,
    [Parameter(Mandatory = $false)][string]$StdinText,
    [Parameter(Mandatory = $false)][string]$WorkingDirectory,
    [Parameter(Mandatory = $true)][int]$TimeoutSec
  )

  if (-not (Test-Path -LiteralPath $ExePath)) {
    throw "Executable not found: $ExePath"
  }

  $psi = [System.Diagnostics.ProcessStartInfo]::new()
  $psi.FileName = $ExePath
  foreach ($a in $Args) { [void]$psi.ArgumentList.Add($a) }

  $psi.RedirectStandardInput  = $true
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError  = $true
  $psi.UseShellExecute = $false
  $psi.CreateNoWindow  = $true
  if ($WorkingDirectory) { $psi.WorkingDirectory = $WorkingDirectory }

  $p = [System.Diagnostics.Process]::new()
  $p.StartInfo = $psi

  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  if (-not $p.Start()) { throw "Failed to start process: $ExePath" }

  if ($null -ne $StdinText -and $StdinText.Length -gt 0) { $p.StandardInput.Write($StdinText) }
  $p.StandardInput.Close()

  $timeoutMs = [Math]::Max(1, $TimeoutSec) * 1000
  $exited = $p.WaitForExit($timeoutMs)

  $killed = $false
  $timedOut = -not $exited
  if ($timedOut) {
    try { $p.Kill($true); $killed = $true } catch { }
    try { $p.WaitForExit(5000) | Out-Null } catch { }
  }

  $stdout = ""
  $stderr = ""
  try { $stdout = $p.StandardOutput.ReadToEnd() } catch { }
  try { $stderr = $p.StandardError.ReadToEnd() } catch { }

  $sw.Stop()

  return @{
    ExitCode   = if ($timedOut) { 124 } else { $p.ExitCode }
    StdOut     = $stdout
    StdErr     = $stderr
    DurationMs = [int64]$sw.ElapsedMilliseconds
    TimedOut   = $timedOut
    Killed     = $killed
    TimeoutSec = $TimeoutSec
  }
}

function Get-HelpText([string]$exe, [string[]]$helpArgs, [int]$timeoutSec = 20) {
  $res = Invoke-External -ExePath $exe -Args $helpArgs -StdinText "" -TimeoutSec $timeoutSec
  return (Strip-Ansi ($res.StdOut + "`n" + $res.StdErr))
}

function Supports-Flag([string]$helpText, [string]$flag) {
  if ([string]::IsNullOrWhiteSpace($helpText)) { return $false }
  return $helpText.Contains($flag)
}

function Get-GitInfo([string]$path) {
  $git = Get-Command git -ErrorAction SilentlyContinue
  if (-not $git) { return @{ isGit = $false } }

  $isRepo = $false
  try {
    $res = Invoke-External -ExePath $git.Source -Args @("-C", $path, "rev-parse", "--is-inside-work-tree") -StdinText "" -TimeoutSec 15
    $isRepo = ($res.ExitCode -eq 0)
  } catch { $isRepo = $false }

  if (-not $isRepo) { return @{ isGit = $false } }

  $branchRes = Invoke-External -ExePath $git.Source -Args @("-C", $path, "rev-parse", "--abbrev-ref", "HEAD") -StdinText "" -TimeoutSec 15
  $commitRes = Invoke-External -ExePath $git.Source -Args @("-C", $path, "rev-parse", "HEAD") -StdinText "" -TimeoutSec 15
  $statusRes = Invoke-External -ExePath $git.Source -Args @("-C", $path, "status", "--porcelain") -StdinText "" -TimeoutSec 15

  $branch = (($branchRes.StdOut + "").Trim())
  $commit = (($commitRes.StdOut + "").Trim())
  $status = (($statusRes.StdOut + "").TrimEnd())
  return @{
    isGit   = $true
    branch  = $branch
    commit  = $commit
    status  = $status
  }
}

function Limit-Text([string]$text, [int]$maxChars, [int]$maxLines) {
  if ([string]::IsNullOrWhiteSpace($text)) { return "" }

  $lines = $text -split "\r?\n"
  if ($lines.Count -gt $maxLines) {
    $lines = $lines[0..($maxLines-1)]
    $text = ($lines -join "`n") + "`n…(truncated by MaxStructureLines=$maxLines)"
  }

  if ($text.Length -gt $maxChars) {
    $text = $text.Substring(0, $maxChars) + "`n…(truncated by MaxStructureChars=$maxChars)"
  }
  return $text
}

function Get-RepoStructure([string]$repoPath, [bool]$preferGit) {
  $gitInfo = Get-GitInfo $repoPath
  $git = Get-Command git -ErrorAction SilentlyContinue

  if ($preferGit -and $gitInfo.isGit -and $git) {
    $files = & $git.Source -C $repoPath ls-files
    return ($files | ForEach-Object { $_.Trim() } | Where-Object { $_ }) -join "`n"
  }

  $bash = Get-Command bash -ErrorAction SilentlyContinue
  if (-not $bash) { return "" }

  $cmd = @"
cd "$repoPath"
find . -maxdepth 6 -type f \
  -not -path '*/.git/*' \
  -not -path '*/bin/*' \
  -not -path '*/obj/*' \
  -not -path '*/node_modules/*' \
  -not -path '*/.idea/*' \
  -not -path '*/.vscode/*' \
  | sed 's|^\./||'
"@
  $out = & $bash.Source -lc $cmd 2>$null
  return ($out | ForEach-Object { $_.Trim() } | Where-Object { $_ }) -join "`n"
}

function Build-ReviewPrompt([string]$repoPath, [bool]$includeStructure, [string]$structureText) {
  $structureBlock = ""
  if ($includeStructure -and -not [string]::IsNullOrWhiteSpace($structureText)) {
    $structureBlock = @"
## Repository structure (file list)
> Truncated list (may be incomplete). Use it only to decide what exists.

```text
$structureText
```

"@
  }

@"
You are a senior software engineer. Produce a **Markdown** repository review.

$structureBlock

## Output format (strict)
### 1. Summary
- One paragraph summary of what this repo likely is.

### 2. Architecture snapshot
- Components/modules (bullets)
- Data flow (bullets)
- Key boundaries / coupling risks (bullets)

### 3. Risks and issues (prioritized)
List the **Top 15** issues, each as:
- **[Severity: High/Med/Low]** Title — short rationale — where to look (file/path hints if possible)

### 4. Action plan
- **Top 10 improvements** (bullets, each with ROI: High/Med/Low)
- **3-stage refactor plan** (Stage 1/2/3 with checkpoints)

### 5. Questions / missing info
- List questions you would ask to avoid assumptions.

## Constraints
- Do NOT invent file contents.
- If you need evidence, reference likely file paths from the structure list (if provided) and state uncertainty.
- Be concise and actionable.

Repo path: $repoPath
"@
}

function Write-RunFile([string]$filePath, [hashtable]$meta, [string]$content) {
  $header = @("---")
  foreach ($k in ($meta.Keys | Sort-Object)) {
    $v = $meta[$k]
    if ($null -eq $v) { $v = "" }
    $v = ($v.ToString() -replace "`r?`n", " | ")
    $header += "${k}: $v"
  }
  $header += "---"
  $header += ""
  Set-Content -LiteralPath $filePath -Value (($header -join "`n") + $content) -Encoding UTF8
}

# -------- Ollama --------
function Ensure-OllamaModel([string]$ollamaExe, [string]$model) {
  $list = Invoke-External -ExePath $ollamaExe -Args @("list") -StdinText "" -TimeoutSec 60
  if ($list.ExitCode -ne 0) { throw "ollama list failed (exit=$($list.ExitCode)): $($list.StdErr)" }

  $pattern = "(?m)^\s*" + [regex]::Escape($model) + "\s"
  $hasModel = [regex]::IsMatch($list.StdOut, $pattern)
  if (-not $hasModel) {
    Write-Host "Pulling Ollama model: $model"
    $pull = Invoke-External -ExePath $ollamaExe -Args @("pull", $model) -StdinText "" -TimeoutSec 3600
    if ($pull.ExitCode -ne 0) { throw "ollama pull $model failed (exit=$($pull.ExitCode)): $($pull.StdErr)" }
  }
}

function Invoke-Ollama([string]$ollamaExe, [string]$model, [string]$outDir, [string]$prompt, [hashtable]$commonMeta, [int]$timeoutSec) {
  Ensure-OllamaModel -ollamaExe $ollamaExe -model $model

  $ts = (Get-Date).ToString("yyyyMMdd-HHmmss")
  $filePath = Join-Path $outDir ("ollama__{0}__{1}.md" -f (Sanitize-FileName $model), $ts)

  $ollamaArgs = @("run", $model)
  $cmdLine = "$ollamaExe " + ($ollamaArgs -join " ") + " (stdin)"

  $res = Invoke-External -ExePath $ollamaExe -Args $ollamaArgs -StdinText $prompt -TimeoutSec $timeoutSec
  $output = Strip-Ansi ($res.StdOut + $res.StdErr)
  if ($res.ExitCode -ne 0) { $output += "`n`n[exitcode=$($res.ExitCode)]" }

  $meta = @{
    provider     = "ollama"
    model        = $model
    command      = $cmdLine
    exitcode     = $res.ExitCode
    duration_ms  = $res.DurationMs
    duration_s   = [math]::Round($res.DurationMs / 1000.0, 3)
    timeout      = $res.TimedOut
    killed       = $res.Killed
    timeout_sec  = $res.TimeoutSec
  } + $commonMeta

  Write-RunFile -filePath $filePath -meta $meta -content $output
  Write-Host "Saved: $filePath"
  Add-RunSummary -provider "ollama" -model $model -filePath $filePath -exitCode $res.ExitCode -durationMs $res.DurationMs -timedOut $res.TimedOut -killed $res.Killed -content $output
}

# -------- Codex --------
function Invoke-Codex(
  [string]$codexExe,
  [string]$codexHelp,
  [string]$model,
  [string]$effort,
  [string]$repoPath,
  [string]$outDir,
  [string]$prompt,
  [hashtable]$commonMeta,
  [int]$timeoutSec
) {
  $ts = (Get-Date).ToString("yyyyMMdd-HHmmss")
  $safeModel  = Sanitize-FileName $model
  $safeEffort = Sanitize-FileName $effort
  $filePath = Join-Path $outDir "codex__${safeModel}__effort-${safeEffort}__${ts}.md"

  $supportsApprovals = Supports-Flag $codexHelp "--ask-for-approval"
  $supportsOutFile   = Supports-Flag $codexHelp "--output-last-message"

  $tmpOut = $null
  if ($supportsOutFile) {
    $tmpOut = Join-Path $outDir ".tmp_codex_${safeModel}_${safeEffort}_${ts}.txt"
  }

  $effortCfg = 'model_reasoning_effort="' + $effort + '"'

  $baseArgs = @("exec", "--cd", $repoPath, "--sandbox", "read-only", "--model", $model, "--config", $effortCfg)

  if ($supportsApprovals) { $baseArgs += @("--ask-for-approval", "never") }
  if ($supportsOutFile)   { $baseArgs += @("--output-last-message", $tmpOut) }

  # Attempt 1: stdin mode with "-" prompt
  $args1 = @($baseArgs + @("-"))
  $cmdLine1 = "$codexExe " + ($args1 -join " ") + " (stdin)"
  $res1 = Invoke-External -ExePath $codexExe -Args $args1 -StdinText $prompt -TimeoutSec $timeoutSec

  $needRetry = $false
  $stderr1 = ($res1.StdErr ?? "")
  if ($res1.ExitCode -ne 0 -and ($stderr1 -match "unexpected argument '[-]'" -or $stderr1 -match "Usage:\s*codex exec")) {
    $needRetry = $true
  }

  $res = $res1
  $cmdLine = $cmdLine1
  $mode = "stdin"

  if ($needRetry) {
    $args2 = @($baseArgs + @($prompt))
    $cmdLine2 = "$codexExe " + (($args2 | Select-Object -First 20) -join " ") + " ... (prompt as arg)"
    $res2 = Invoke-External -ExePath $codexExe -Args $args2 -StdinText "" -TimeoutSec $timeoutSec
    $res = $res2
    $cmdLine = $cmdLine2
    $mode = "arg"
  }

  $final = ""
  if ($supportsOutFile -and $tmpOut -and (Test-Path -LiteralPath $tmpOut)) {
    $final = Get-Content -LiteralPath $tmpOut -Raw -Encoding UTF8
    Remove-Item -LiteralPath $tmpOut -Force -ErrorAction SilentlyContinue
  } else {
    $final = ($res.StdOut + "`n" + $res.StdErr)
  }

  $final = Strip-Ansi $final

  $meta = @{
    provider     = "codex"
    model        = $model
    effort       = $effort
    command      = $cmdLine
    sandbox      = "read-only"
    exitcode     = $res.ExitCode
    duration_ms  = $res.DurationMs
    duration_s   = [math]::Round($res.DurationMs / 1000.0, 3)
    timeout      = $res.TimedOut
    killed       = $res.Killed
    timeout_sec  = $res.TimeoutSec
    codex_supports_ask_for_approval = $supportsApprovals
    codex_supports_output_last_message = $supportsOutFile
    codex_prompt_mode = $mode
  } + $commonMeta

  Write-RunFile -filePath $filePath -meta $meta -content $final
  Write-Host "Saved: $filePath"
  Add-RunSummary -provider "codex" -model $model -filePath $filePath -exitCode $res.ExitCode -durationMs $res.DurationMs -timedOut $res.TimedOut -killed $res.Killed -content $final
}

# -------- Copilot CLI --------
function Invoke-Copilot(
  [string]$copilotExe,
  [string]$copilotHelp,
  [string]$model,
  [string]$repoPath,
  [string]$outDir,
  [string]$prompt,
  [hashtable]$commonMeta,
  [int]$timeoutSec
) {
  $ts = (Get-Date).ToString("yyyyMMdd-HHmmss")
  $safeModel = Sanitize-FileName $model
  $filePath = Join-Path $outDir "copilot__${safeModel}__${ts}.md"

  $copilotArgs = @()
  $stdin = ""

  if (Supports-Flag $copilotHelp "--prompt") { $copilotArgs += @("--prompt", $prompt) }
  elseif (Supports-Flag $copilotHelp "-p")   { $copilotArgs += @("-p", $prompt) }
  else { $stdin = $prompt }

  if (Supports-Flag $copilotHelp "--model")  { $copilotArgs += @("--model", $model) }
  if (Supports-Flag $copilotHelp "--stream") { $copilotArgs += @("--stream", "off") }
  if (Supports-Flag $copilotHelp "--allow-all-paths") { $copilotArgs += @("--allow-all-paths") }
  if (Supports-Flag $copilotHelp "--deny-tool") { $copilotArgs += @("--deny-tool", "shell", "--deny-tool", "write") }

  $cmdLine = "$copilotExe " + (($copilotArgs | Select-Object -First 25) -join " ") + $(if ($copilotArgs.Count -gt 25) { " ..." } else { "" })

  $res = Invoke-External -ExePath $copilotExe -Args $copilotArgs -StdinText $stdin -WorkingDirectory $repoPath -TimeoutSec $timeoutSec
  $text = Strip-Ansi ($res.StdOut + "`n" + $res.StdErr)
  if ($res.ExitCode -ne 0) { $text += "`n`n[exitcode=$($res.ExitCode)]" }

  $meta = @{
    provider     = "copilot"
    model        = $model
    command      = $cmdLine
    exitcode     = $res.ExitCode
    duration_ms  = $res.DurationMs
    duration_s   = [math]::Round($res.DurationMs / 1000.0, 3)
    timeout      = $res.TimedOut
    killed       = $res.Killed
    timeout_sec  = $res.TimeoutSec
  } + $commonMeta

  Write-RunFile -filePath $filePath -meta $meta -content $text
  Write-Host "Saved: $filePath"
  Add-RunSummary -provider "copilot" -model $model -filePath $filePath -exitCode $res.ExitCode -durationMs $res.DurationMs -timedOut $res.TimedOut -killed $res.Killed -content $text
}

# ---- main ----
$RepoPath = (Resolve-Path $RepoPath).Path
Ensure-Dir $OutDir

$ollamaExe = Find-Executable -name "ollama" -candidates @(
  "/opt/homebrew/bin/ollama",
  "/usr/local/bin/ollama",
  "/Applications/Ollama.app/Contents/MacOS/ollama",
  "/Applications/Ollama.app/Contents/Resources/ollama"
)
if (-not $SkipOllama -and -not $ollamaExe) {
  throw "ollama executable not found. Try: which -a ollama ; ls -l /opt/homebrew/bin/ollama"
}

$codexExe = $null
$codexHelp = ""
if (-not $SkipCodex) {
  $codexExe = Find-Executable -name "codex" -candidates @(
    "/opt/homebrew/bin/codex",
    "/usr/local/bin/codex",
    "/opt/homebrew/Caskroom/codex/0.98.0/codex-aarch64-apple-darwin"
  )
  if (-not $codexExe) {
    Write-Warning "codex not found; skipping codex runs"
    $SkipCodex = $true
  } else {
    $codexHelp = Get-HelpText -exe $codexExe -helpArgs @("exec", "--help") -timeoutSec 20
  }
}

$copilotExe = $null
$copilotHelp = ""
if (-not $SkipCopilot) {
  $copilotExe = Find-Executable -name "copilot" -candidates @(
    "/opt/homebrew/bin/copilot",
    "/usr/local/bin/copilot",
    "/Users/$env:USER/Library/Application Support/Code/User/globalStorage/github.copilot-chat/copilotCli/copilot"
  )
  if (-not $copilotExe) {
    Write-Warning "copilot not found; skipping copilot runs"
    $SkipCopilot = $true
  } else {
    $copilotHelp = Get-HelpText -exe $copilotExe -helpArgs @("--help") -timeoutSec 20
  }
}

$gitInfo = Get-GitInfo $RepoPath

$structureText = ""
if ($IncludeStructure) {
  $structureText = Get-RepoStructure -repoPath $RepoPath -preferGit $PreferGitList
  $structureText = Limit-Text -text $structureText -maxChars $MaxStructureChars -maxLines $MaxStructureLines
}

$prompt = Build-ReviewPrompt -repoPath $RepoPath -includeStructure $IncludeStructure -structureText $structureText

$commonMeta = @{
  timestamp_local        = (Get-Date).ToString("o")
  repo_path              = $RepoPath
  include_structure      = [bool]$IncludeStructure
  max_structure_chars    = if ($IncludeStructure) { $MaxStructureChars } else { $null }
  max_structure_lines    = if ($IncludeStructure) { $MaxStructureLines } else { $null }
  structure_source       = if ($IncludeStructure) { if ($PreferGitList -and $gitInfo.isGit) { "git ls-files" } else { "find" } } else { $null }
  git_repo               = $gitInfo.isGit
  git_branch             = $gitInfo.branch
  git_commit             = $gitInfo.commit
  git_dirty              = if ($gitInfo.isGit) { [bool]($gitInfo.status) } else { $null }
  ollama_exe             = if ($ollamaExe) { $ollamaExe } else { $null }
  codex_exe              = if ($codexExe) { $codexExe } else { $null }
  copilot_exe            = if ($copilotExe) { $copilotExe } else { $null }
  per_run_timeout_sec    = $PerRunTimeoutSec
}

if (-not $SkipOllama) {
  foreach ($m in $OllamaModels) {
    Invoke-Ollama -ollamaExe $ollamaExe -model $m -outDir $OutDir -prompt $prompt -commonMeta $commonMeta -timeoutSec $PerRunTimeoutSec
  }
}

if (-not $SkipCodex) {
  foreach ($m in $CodexModels) {
    foreach ($e in $CodexEfforts) {
      Invoke-Codex -codexExe $codexExe -codexHelp $codexHelp -model $m -effort $e -repoPath $RepoPath -outDir $OutDir -prompt $prompt -commonMeta $commonMeta -timeoutSec $PerRunTimeoutSec
    }
  }
}

if (-not $SkipCopilot) {
  foreach ($m in $CopilotModels) {
    Invoke-Copilot -copilotExe $copilotExe -copilotHelp $copilotHelp -model $m -repoPath $RepoPath -outDir $OutDir -prompt $prompt -commonMeta $commonMeta -timeoutSec $PerRunTimeoutSec
  }
}

Write-RunSummaryTable -outDir $OutDir
