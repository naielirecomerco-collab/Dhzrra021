#requires -Version 5.1
<#
  setup_user.ps1 - roda como Skyro no primeiro logon (tarefa FlycodeFirstLogon).
  Materializa o perfil (workspace, config OpenCode, app, sessoes), configura gh,
  instala os instaladores em background e sobe os servicos do Flycode.
#>
$ErrorActionPreference = 'Continue'
$FlyRoot = 'C:\flycode'
$StageRoot = Join-Path $FlyRoot 'stage'
$LogFile = Join-Path $FlyRoot 'setup_user.log'
$ReadyFile = Join-Path $FlyRoot 'user_ready.txt'

function Log([string]$m) {
    $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m
    try { Add-Content -Path $LogFile -Value $line -Encoding UTF8 } catch {}
    Write-Output $line
}

function Invoke-Robocopy([string]$Src, [string]$Dst, [string[]]$ExcludeDirs = @()) {
    if (-not (Test-Path -LiteralPath $Src)) { Log "robocopy: sem origem $Src"; return }
    New-Item -ItemType Directory -Force -Path $Dst | Out-Null
    $a = @($Src, $Dst, '/E', '/NFL', '/NDL', '/NJH', '/NJS', '/NP', '/R:1', '/W:1', '/MT:8')
    if ($ExcludeDirs.Count) { $a += '/XD'; $a += $ExcludeDirs }
    & robocopy @a | Out-Null
}

Log "setup_user start (user=$env:USERNAME home=$env:USERPROFILE)"
$home2 = $env:USERPROFILE
if ($env:USERNAME -ne 'Skyro' -and $home2 -notmatch 'Skyro') {
    Log "usuario inesperado: $env:USERNAME - abortando"
    exit 0
}
Start-Sleep -Seconds 3

# 1. workspace
$workDst = Join-Path $home2 'Documents\Default Project'
Invoke-Robocopy -Src (Join-Path $StageRoot 'Default Project') -Dst $workDst -ExcludeDirs @('.gradle', '__pycache__')
Log 'workspace copiado'

# 2. configs e sessoes
if (Test-Path (Join-Path $StageRoot 'config\opencode')) {
    Invoke-Robocopy -Src (Join-Path $StageRoot 'config\opencode') -Dst (Join-Path $home2 '.config\opencode')
}
if (Test-Path (Join-Path $StageRoot 'share\opencode')) {
    Invoke-Robocopy -Src (Join-Path $StageRoot 'share\opencode') -Dst (Join-Path $home2 '.local\share\opencode')
}
if (Test-Path (Join-Path $StageRoot 'gitconfig')) {
    Copy-Item (Join-Path $StageRoot 'gitconfig') (Join-Path $home2 '.gitconfig') -Force -ErrorAction SilentlyContinue
}
Log 'configs restauradas'

# 3. instaladores -> Downloads + instalacao silenciosa
$dl = Join-Path $home2 'Downloads'
New-Item -ItemType Directory -Force -Path $dl | Out-Null
$instSrc = Join-Path $FlyRoot 'installers'
if (Test-Path $instSrc) {
    Invoke-Robocopy -Src $instSrc -Dst $dl
    $dlFiles = Get-ChildItem $instSrc -File -ErrorAction SilentlyContinue
    Log ("instaladores disponiveis: " + (($dlFiles | Select-Object -ExpandProperty Name) -join ', '))
    foreach ($f in $dlFiles) {
        $n = $f.Name.ToLower()
        if ($n -like '*opencode-desktop*') {
            $exe = Join-Path $env:LOCALAPPDATA 'Programs\ai.opencode.desktop\opencode-desktop.exe'
            if (-not (Test-Path $exe)) {
                Log "instalando OpenCode desktop (silent)"
                try { Start-Process -FilePath $f.FullName -ArgumentList '/S' -WindowStyle Hidden } catch { Log "ERR install opencode: $_" }
            }
        } elseif ($n -like '*opencode-infinite-rune*' -or $n -like '*rune-setup*') {
            $dir = Join-Path $env:LOCALAPPDATA 'Programs\OpenCode Infinite Rune'
            if (-not (Test-Path $dir)) {
                Log "instalando OpenCode Infinite Rune (silent)"
                try { Start-Process -FilePath $f.FullName -ArgumentList '/S' -WindowStyle Hidden } catch { Log "ERR install rune: $_" }
            }
        }
    }
}

# 4. gh auth para o Skyro (usa o PAT salvo pelo bootstrap)
try {
    $patFile = Join-Path $FlyRoot 'gh_pat.txt'
    $gh = 'C:\Program Files\GitHub CLI\gh.exe'
    if ((Test-Path $patFile) -and (Test-Path $gh)) {
        $tok = (Get-Content $patFile -Raw).Trim()
        if ($tok) {
            $tok | & $gh auth login --with-token 2>$null
            & $gh auth setup-git 2>$null
            Log 'gh autenticado'
        }
    }
} catch { Log "ERRO gh auth: $_" }

# 5. servicos Flycode (tasks do usuario + start agora)
try {
    $svc = Join-Path $workDst 'RuneMobile\pc\flycode_service.ps1'
    if (Test-Path $svc) {
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $svc *>> $LogFile
        Log 'flycode_service instalado/iniciado'
    } else {
        Log "flycode_service.ps1 nao encontrado em $svc"
    }
} catch { Log "ERRO flycode services: $_" }

# 6. keepalive (anti-idle) em background
try {
    $ka = Join-Path $workDst 'keepalive.py'
    if (Test-Path $ka) {
        $pyw = (Get-Command pythonw.exe -ErrorAction SilentlyContinue | Select-Object -First 1).Source
        if (-not $pyw) { $pyw = (Get-Command python.exe -ErrorAction Stop | Select-Object -First 1).Source }
        Start-Process -FilePath $pyw -ArgumentList "`"$ka`"" -WindowStyle Hidden -ErrorAction SilentlyContinue
        Log 'keepalive iniciado'
    }
} catch { Log "ERRO keepalive: $_" }

# 7. backup D:\Flycode
try {
    if (Test-Path 'D:\') {
        Invoke-Robocopy -Src $workDst -Dst 'D:\Flycode\RuneMobile' -ExcludeDirs @('.gradle', 'build', '__pycache__')
    }
} catch {}

Set-Content -Path $ReadyFile -Value ((Get-Date).ToString('o')) -Encoding UTF8
Log 'setup_user concluido'
