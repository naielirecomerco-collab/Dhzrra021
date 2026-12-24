#requires -Version 5.1
<#
  autosave.ps1 - periodic git commit + push so work survives a session cutoff.

  Examples:
    pwsh -File autosave.ps1 -RemoteUrl "https://github.com/<user>/<repo>.git"
    pwsh -File autosave.ps1 -Once
    pwsh -File autosave.ps1 -RemoteUrl "git@github.com:<user>/<repo>.git" -IntervalSeconds 180
#>
param(
    [string]$RepoDir = (Split-Path -Parent $PSScriptRoot),
    [string]$RemoteUrl = '',
    [string]$Branch = 'main',
    [int]$IntervalSeconds = 300,
    [string]$LogDir = (Join-Path $PSScriptRoot 'logs'),
    [switch]$Once
)

$ErrorActionPreference = 'Stop'

if (-not (Test-Path $LogDir)) { New-Item -ItemType Directory -Path $LogDir -Force | Out-Null }
$LogFile = Join-Path $LogDir 'autosave.log'

function Write-Log {
    param([string]$Message)
    $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Add-Content -Path $LogFile -Value $line -Encoding UTF8
    Write-Output $line
}

function Invoke-Git {
    param([Parameter(ValueFromRemainingArguments = $true)][string[]]$GitArgs)
    $out = & git @GitArgs 2>&1
    $code = $LASTEXITCODE
    return [pscustomobject]@{ Code = $code; Output = ($out -join "`n") }
}

if (-not (Get-Command git -ErrorAction SilentlyContinue)) { throw 'git not found in PATH' }
if (-not (Test-Path $RepoDir)) { throw "RepoDir not found: $RepoDir" }
Set-Location -Path $RepoDir

# 1. Repo must exist
if (-not (Test-Path (Join-Path $RepoDir '.git'))) {
    $r = Invoke-Git init -b $Branch
    if ($r.Code -ne 0) { [void](Invoke-Git init) }
    Write-Log "initialized git repo in $RepoDir"
}

# 2. Local identity only (never touches global git config)
if (-not (Invoke-Git config --local user.email).Output.Trim()) {
    [void](Invoke-Git config --local user.email 'autosave@local')
    [void](Invoke-Git config --local user.name 'autosave')
}

# 3. Remote
if ($RemoteUrl -and ((Invoke-Git remote get-url origin).Code -ne 0)) {
    $a = Invoke-Git remote add origin $RemoteUrl
    if ($a.Code -eq 0) { Write-Log "remote origin set to $RemoteUrl" }
    else { Write-Log ("failed to add remote: " + $a.Output) }
}

# 4. .gitignore (only if absent)
$ignorePath = Join-Path $RepoDir '.gitignore'
if (-not (Test-Path $ignorePath)) {
    @('.gradle/', 'build/', '**/build/', 'persist/logs/', '*.log') |
        Set-Content -Path $ignorePath -Encoding UTF8
    Write-Log 'created default .gitignore'
}

function Invoke-Save {
    $a = Invoke-Git add -A
    if ($a.Code -ne 0) { Write-Log ("add failed: " + $a.Output); return }

    $d = Invoke-Git diff --cached --quiet
    if ($d.Code -eq 0) { return }   # nothing changed

    $ts = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $c = Invoke-Git commit -m "autosave $ts"
    if ($c.Code -ne 0) { Write-Log ("commit failed: " + $c.Output); return }
    Write-Log "committed: autosave $ts"

    $rem = Invoke-Git remote get-url origin
    if ($rem.Code -eq 0) {
        $cur = (Invoke-Git rev-parse --abbrev-ref HEAD).Output.Trim()
        if (-not $cur) { $cur = $Branch }
        $p = Invoke-Git push -u origin "${cur}:${Branch}"
        if ($p.Code -eq 0) { Write-Log "pushed $cur -> origin/$Branch" }
        else { Write-Log ("push failed (local commit kept): " + ($p.Output -replace "`n", ' | ')) }
    }
    else {
        Write-Log 'no remote configured; commit kept locally only'
    }
}

Write-Log "autosave start (repo=$RepoDir, interval=${IntervalSeconds}s, once=$($Once.IsPresent))"

if ($Once) {
    Invoke-Save
    Write-Log 'autosave done'
    exit 0
}

while ($true) {
    try { Invoke-Save } catch { Write-Log ("error: " + $_.Exception.Message) }
    Start-Sleep -Seconds $IntervalSeconds
}
