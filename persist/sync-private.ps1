#requires -Version 5.1
<#
  sync-private.ps1 - espelha o trabalho real (C:\Users\Skyro\Documents\Default Project),
  o estado do Tailscale, config do OpenCode e o banco de sessoes para o repositorio
  PRIVADO Rinzler021. Roda em loop no runner (runneradmin) e tambem pode ser chamado
  com -Once.
#>
param(
    [int]$IntervalSeconds = 300,
    [switch]$Once,
    [string]$RepoDir = 'C:\persist\Rinzler021',
    [string]$UserWorkDir = 'C:\Users\Skyro\Documents\Default Project',
    [string]$StageWorkDir = 'C:\flycode\stage\Default Project',
    [string]$LogFile = 'C:\flycode\sync.log',
    [string]$DbIntervalSeconds = 600
)

$ErrorActionPreference = 'Continue'
$Owner = 'naielirecomerco-collab'
$PrivRepo = 'Rinzler021'

function Log([string]$m) {
    $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m
    try { Add-Content -Path $LogFile -Value $line -Encoding UTF8 } catch {}
    Write-Output $line
}

function Invoke-Robocopy([string]$Src, [string]$Dst, [string[]]$ExcludeDirs = @(), [string[]]$ExcludeFiles = @(), [switch]$Mirror) {
    if (-not (Test-Path -LiteralPath $Src)) { return }
    New-Item -ItemType Directory -Force -Path $Dst | Out-Null
    $args = @($Src, $Dst, '/E', '/NFL', '/NDL', '/NJH', '/NJS', '/NP', '/R:1', '/W:1', '/MT:8')
    if ($Mirror) { $args += '/MIR' }
    if ($ExcludeDirs.Count) { $args += '/XD'; $args += $ExcludeDirs }
    if ($ExcludeFiles.Count) { $args += '/XF'; $args += $ExcludeFiles }
    & robocopy @args | Out-Null
    # robocopy: 0-7 = sucesso
}

function Get-Pat {
    if ($env:GH_PAT) { return $env:GH_PAT }
    $f = 'C:\flycode\gh_pat.txt'
    if (Test-Path $f) { return (Get-Content $f -Raw).Trim() }
    return ''
}

function Set-GitAuth([string]$Repo) {
    $pat = Get-Pat
    if (-not $pat) { return }
    $b64 = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes("x-access-token:$pat"))
    & git -C $Repo config 'http.https://github.com/.extraheader' "AUTHORIZATION: basic $b64" 2>$null | Out-Null
    & git -C $Repo config user.email 'autosync@local' 2>$null | Out-Null
    & git -C $Repo config user.name 'autosync' 2>$null | Out-Null
}

function Copy-SqliteBackup([string]$SrcDb, [string]$DstDb) {
    if (-not (Test-Path -LiteralPath $SrcDb)) { return $false }
    $py = (Get-Command python.exe -ErrorAction SilentlyContinue | Select-Object -First 1).Source
    if (-not $py) { return $false }
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $DstDb) | Out-Null
    $code = "import sqlite3,sys; s=sqlite3.connect(sys.argv[1]); d=sqlite3.connect(sys.argv[2]); s.backup(d); d.close(); s.close()"
    & $py -c $code $SrcDb $DstDb 2>$null
    return (Test-Path -LiteralPath $DstDb)
}

function Publish-DbSnapshot([string]$Unused = '') {
    $pat = Get-Pat
    if (-not $pat) { return }
    $gh = (Get-Command gh.exe -ErrorAction SilentlyContinue | Select-Object -First 1).Source
    if (-not $gh) { return }
    $env:GH_TOKEN = $pat
    $dbDir = 'C:\flycode\db_stage'
    New-Item -ItemType Directory -Force -Path $dbDir | Out-Null
    $tmpDb = Join-Path $dbDir 'opencode.db'
    Remove-Item -Force $tmpDb -ErrorAction SilentlyContinue
    if (-not (Copy-SqliteBackup 'C:\Users\Skyro\.local\share\opencode\opencode.db' $tmpDb)) { return }
    & $gh release view 'state-db' -R "$Owner/$PrivRepo" 2>$null | Out-Null
    if ($LASTEXITCODE -ne 0) {
        & $gh release create 'state-db' -R "$Owner/$PrivRepo" -t 'state-db' -n 'Rolling session DB snapshot' 2>$null | Out-Null
        Start-Sleep -Seconds 2
    }
    & $gh release upload 'state-db' $tmpDb -R "$Owner/$PrivRepo" --clobber 2>$null | Out-Null
    if ($LASTEXITCODE -eq 0) { Log 'db snapshot uploaded (state-db/opencode.db)' }
    Remove-Item -Force $tmpDb -ErrorAction SilentlyContinue
}

function Sync-Once([switch]$DoDb) {
    if (-not (Test-Path (Join-Path $RepoDir '.git'))) {
        Log "repo privado ausente: $RepoDir"
        return
    }

    $src = if (Test-Path -LiteralPath $UserWorkDir) { $UserWorkDir } else { $StageWorkDir }
    if (Test-Path -LiteralPath $src) {
        # extracted_rune (com ou sem espaco no nome) tem ~500MB de binarios reextraiveis: fora do git
        $exDirs = @('.gradle', 'build', '__pycache__', '.idea', '.git', 'extracted_rune', '*extracted_rune*')
        $exFiles = @('*.pyc', '*.tmp')
        Invoke-Robocopy -Src $src -Dst (Join-Path $RepoDir 'work\Default Project') -ExcludeDirs $exDirs -ExcludeFiles $exFiles -Mirror
    }

    # Tailscale node state (identidade + chaves -> mesmo IP no proximo boot)
    $tsState = 'C:\ProgramData\Tailscale\server-state.conf'
    try {
        if (Test-Path -LiteralPath $tsState) {
            New-Item -ItemType Directory -Force -Path (Join-Path $RepoDir 'state\tailscale') | Out-Null
            Copy-Item -LiteralPath $tsState -Destination (Join-Path $RepoDir 'state\tailscale\server-state.conf') -Force -ErrorAction SilentlyContinue
        }
        if (Test-Path -LiteralPath 'C:\ProgramData\Tailscale\files') {
            Invoke-Robocopy -Src 'C:\ProgramData\Tailscale\files' -Dst (Join-Path $RepoDir 'state\tailscale\files') -Mirror
        }
    } catch { }

    # OpenCode config
    try {
        if (Test-Path -LiteralPath 'C:\Users\Skyro\.config\opencode') {
            Invoke-Robocopy -Src 'C:\Users\Skyro\.config\opencode' -Dst (Join-Path $RepoDir 'state\opencode\config') -Mirror
        }
    } catch { }
    # OpenCode share (texto/agentes). O banco vai para release (state-db), nao para o git.
    foreach ($f in @('agents-md.json')) {
        $p = Join-Path 'C:\Users\Skyro\.local\share\opencode' $f
        if (Test-Path -LiteralPath $p) {
            New-Item -ItemType Directory -Force -Path (Join-Path $RepoDir 'state\opencode\share') | Out-Null
            Copy-Item -LiteralPath $p -Destination (Join-Path $RepoDir "state\opencode\share\$f") -Force -ErrorAction SilentlyContinue
        }
    }
    if (Test-Path -LiteralPath 'C:\Users\Skyro\.local\share\opencode\agents-md') {
        Invoke-Robocopy -Src 'C:\Users\Skyro\.local\share\opencode\agents-md' -Dst (Join-Path $RepoDir 'state\opencode\share\agents-md') -Mirror
    }

    # git add/commit
    & git -C $RepoDir add -A 2>$null | Out-Null
    & git -C $RepoDir diff --cached --quiet 2>$null
    if ($LASTEXITCODE -ne 0) {
        $ts = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        & git -C $RepoDir commit -m "autosync $ts" 2>$null | Out-Null
        if ($LASTEXITCODE -eq 0) {
            Log 'commit autosync ok'
            for ($i = 1; $i -le 4; $i++) {
                & git -C $RepoDir pull --rebase --autostash 2>$null | Out-Null
                & git -C $RepoDir push origin HEAD:main 2>&1 | Out-Null
                if ($LASTEXITCODE -eq 0) { Log 'push ok'; break }
                Log ("push falhou (tentativa $i)")
                Start-Sleep -Seconds 5
            }
        }
    }

    if ($DoDb) { Publish-DbSnapshot 'state-db' }
}

if (-not (Test-Path 'C:\flycode')) { New-Item -ItemType Directory -Force -Path 'C:\flycode' | Out-Null }
Set-GitAuth $RepoDir
Log "sync-private start (repo=$RepoDir, interval=${IntervalSeconds}s, once=$($Once.IsPresent))"

if ($Once) {
    Sync-Once -DoDb
    Log 'sync-private done'
    exit 0
}

$lastDb = [DateTime]::MinValue
while ($true) {
    try {
        $doDb = ((Get-Date) - $lastDb).TotalSeconds -ge $DbIntervalSeconds
        Sync-Once -DoDb:$doDb
        if ($doDb) { $lastDb = Get-Date }
    } catch {
        Log ("erro sync: " + $_.Exception.Message)
    }
    Start-Sleep -Seconds $IntervalSeconds
}
