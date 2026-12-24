#requires -Version 5.1
<#
  sync-private.ps1 - espelha o trabalho real (C:\Users\Skyro\Documents\Default Project),
  o estado do Tailscale, config do OpenCode e de tempos em tempos os bancos de sessoes
  e os dados de apps (Chrome, Discord, Rune, OpenCode, WARP) para o repositorio
  PRIVADO Rinzler021 / releases dele. Roda em loop no runner (runneradmin) e tambem
  pode ser chamado com -Once.
#>
param(
    [int]$IntervalSeconds = 120,
    [switch]$Once,
    [switch]$NoDb,
    [switch]$ForcePublish,
    [string]$RepoDir = 'C:\persist\Rinzler021',
    [string]$UserWorkDir = 'C:\Users\Skyro\Documents\Default Project',
    [string]$StageWorkDir = 'C:\flycode\stage\Default Project',
    [string]$LogFile = 'C:\flycode\sync.log',
    [int]$DbIntervalSeconds = 240
)

$ErrorActionPreference = 'Continue'
$Owner = 'naielirecomerco-collab'
$PrivRepo = 'Rinzler021'
$Skyro = 'C:\Users\Skyro'

function Log([string]$m) {
    $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m
    try { Add-Content -Path $LogFile -Value $line -Encoding UTF8 } catch {}
    Write-Output $line
}

function Invoke-Robocopy([string]$Src, [string]$Dst, [string[]]$ExcludeDirs = @(), [string[]]$ExcludeFiles = @(), [switch]$Mirror, [int]$Retries = 1, [switch]$Backup) {
    if (-not (Test-Path -LiteralPath $Src)) { return 16 }
    New-Item -ItemType Directory -Force -Path $Dst | Out-Null
    $rcArgs = @($Src, $Dst, '/E', '/NFL', '/NDL', '/NJH', '/NJS', '/NP', "/R:$Retries", "/W:$Retries", '/MT:8')
    if ($Mirror) { $rcArgs += '/MIR' }
    if ($Backup) { $rcArgs += '/B' }
    if ($ExcludeDirs.Count) { $rcArgs += '/XD'; $rcArgs += $ExcludeDirs }
    if ($ExcludeFiles.Count) { $rcArgs += '/XF'; $rcArgs += $ExcludeFiles }
    & robocopy @rcArgs | Out-Null
    # robocopy: 0-7 = sucesso
    return $LASTEXITCODE
}

# Copia perfis de apps usando /B (le arquivos abertos, ex.: Cookies do Chrome).
# Se /B nao for permitido, cai para copia normal (salva o que estiver destravado).
function Copy-UserTree([string]$Src, [string]$Dst, [string[]]$ExcludeDirs = @(), [string[]]$ExcludeFiles = @()) {
    if (-not (Test-Path -LiteralPath $Src)) { return }
    $rc = Invoke-Robocopy -Src $Src -Dst $Dst -ExcludeDirs $ExcludeDirs -ExcludeFiles $ExcludeFiles -Mirror -Retries 0 -Backup
    if ($rc -ge 8) {
        $rc2 = Invoke-Robocopy -Src $Src -Dst $Dst -ExcludeDirs $ExcludeDirs -ExcludeFiles $ExcludeFiles -Mirror -Retries 0
        Log ("copia /B rc=$rc em $Src; fallback normal rc=$rc2")
    }
}

function Get-Pat {
    if ($env:GH_PAT) { return $env:GH_PAT }
    $f = 'C:\flycode\gh_pat.txt'
    if (Test-Path $f) { return (Get-Content $f -Raw).Trim() }
    return ''
}

function Get-Gh {
    $c = Get-Command gh.exe -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($c) { return $c.Source }
    $p = 'C:\Program Files\GitHub CLI\gh.exe'
    if (Test-Path $p) { return $p }
    return $null
}

function Get-Python {
    $c = Get-Command python.exe -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($c) { return $c.Source }
    $p = 'C:\hostedtoolcache\windows\Python\3.12.10\x64\python.exe'
    if (Test-Path $p) { return $p }
    return $null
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
    $py = Get-Python
    if (-not $py) { return $false }
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $DstDb) | Out-Null
    Remove-Item -LiteralPath $DstDb -Force -ErrorAction SilentlyContinue
    $code = "import sqlite3,sys; s=sqlite3.connect(sys.argv[1]); d=sqlite3.connect(sys.argv[2]); s.backup(d); d.execute('pragma journal_mode=delete'); d.close(); s.close()"
    & $py -c $code $SrcDb $DstDb 2>$null
    return (Test-Path -LiteralPath $DstDb) -and ((Get-Item -LiteralPath $DstDb).Length -gt 0)
}

# Copia main+wal+shm de um SQLite vivo para um dir temporario e gera um backup
# compacto/consistente (o app pode estar rodando e segurando lock).
function Backup-LiveSqlite([string]$SrcDir, [string]$DstDb, [string]$DbName = 'opencode.sqlite') {
    $py = Get-Python
    if (-not $py) { return $false }
    $src = Join-Path $SrcDir $DbName
    if (-not (Test-Path -LiteralPath $src)) { return $false }
    $stg = Join-Path 'C:\flycode\db_stage' ('live_' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $stg | Out-Null
    try {
        foreach ($suf in @('', '-wal', '-shm')) {
            $s = "$src$suf"
            if (Test-Path -LiteralPath $s) { Copy-Item -LiteralPath $s -Destination (Join-Path $stg ($DbName + $suf)) -Force -ErrorAction SilentlyContinue }
        }
        if (-not (Test-Path -LiteralPath (Join-Path $stg $DbName))) { return $false }
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $DstDb) | Out-Null
        Remove-Item -LiteralPath $DstDb -Force -ErrorAction SilentlyContinue
        $code = "import sqlite3,sys; s=sqlite3.connect(sys.argv[1]); d=sqlite3.connect(sys.argv[2]); s.backup(d); d.execute('pragma journal_mode=delete'); d.close(); s.close()"
        & $py -c $code (Join-Path $stg $DbName) $DstDb 2>$null
        return (Test-Path -LiteralPath $DstDb) -and ((Get-Item -LiteralPath $DstDb).Length -gt 0)
    } catch {
        return $false
    } finally {
        Remove-Item -LiteralPath $stg -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Ensure-Release([string]$gh, [string]$Tag, [string]$Title, [string]$Notes) {
    & $gh release view $Tag -R "$Owner/$PrivRepo" 2>$null | Out-Null
    if ($LASTEXITCODE -ne 0) {
        & $gh release create $Tag -R "$Owner/$PrivRepo" -t $Title -n $Notes 2>$null | Out-Null
        Start-Sleep -Seconds 2
    }
}

function Publish-DbSnapshot {
    $pat = Get-Pat
    if (-not $pat) { return }
    $gh = Get-Gh
    if (-not $gh) { return }
    $env:GH_TOKEN = $pat
    $dbDir = 'C:\flycode\db_stage'
    New-Item -ItemType Directory -Force -Path $dbDir | Out-Null
    Ensure-Release $gh 'state-db' 'state-db' 'Rolling session DB snapshots'

    $files = @()
    # OpenCode CLI/desktop principal
    $dstOc = Join-Path $dbDir 'opencode.db'
    $liveOc = Join-Path $Skyro '.local\share\opencode\opencode.db'
    if (Test-Path -LiteralPath $liveOc) {
        $stgOc = Join-Path $dbDir 'oc_live'
        Remove-Item -LiteralPath $stgOc -Recurse -Force -ErrorAction SilentlyContinue
        New-Item -ItemType Directory -Force -Path $stgOc | Out-Null
        foreach ($suf in @('', '-wal', '-shm')) {
            $s = "$liveOc$suf"
            if (Test-Path -LiteralPath $s) { Copy-Item -LiteralPath $s -Destination (Join-Path $stgOc ('opencode.db' + $suf)) -Force -ErrorAction SilentlyContinue }
        }
        if (Copy-SqliteBackup (Join-Path $stgOc 'opencode.db') $dstOc) { $files += $dstOc }
        Remove-Item -LiteralPath $stgOc -Recurse -Force -ErrorAction SilentlyContinue
    }
    # Rune OpenCode (instavel / dev e stable)
    $dstRune = Join-Path $dbDir 'rune-opencode.sqlite'
    if (Backup-LiveSqlite (Join-Path $Skyro 'AppData\Roaming\rune-opencode') $dstRune 'opencode.sqlite') { $files += $dstRune }
    $dstStable = Join-Path $dbDir 'rune-opencode.stable.sqlite'
    if (Backup-LiveSqlite (Join-Path $Skyro 'AppData\Roaming\rune-opencode.stable') $dstStable 'opencode.sqlite') { $files += $dstStable }

    if ($files.Count -gt 0) {
        & $gh release upload 'state-db' @files -R "$Owner/$PrivRepo" --clobber 2>$null | Out-Null
        if ($LASTEXITCODE -eq 0) { Log ("db snapshot uploaded: " + (($files | ForEach-Object { Split-Path $_ -Leaf }) -join ', ')) }
        else { Log 'db snapshot upload falhou' }
    } else {
        Log 'nenhum db snapshot gerado'
    }
}

function Publish-UserDataZip {
    $pat = Get-Pat
    if (-not $pat) { return }
    $gh = Get-Gh
    if (-not $gh) { return }
    $env:GH_TOKEN = $pat
    $stage = 'C:\flycode\userdata_stage'
    Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Force -Path $stage | Out-Null

    # Chrome (perfil essencial, sem caches; /B le Cookies/Local Storage abertos)
    $chromeEx = @('Cache','Code Cache','Service Worker','GPUCache','DawnGraphiteCache','DawnWebGPUCache','Shared Dictionary','Crashpad','ShaderCache','GrShaderCache','optimization_guide_model_store','component_crx_cache','extensions_crx_cache','WasmTtsEngine','Safe Browsing','CertificateRevocation','OnDeviceHeadSuggestModel','segmentation_platform','ActorSafetyLists','hyphen-data','ZxcvbnData','OptimizationHints','Subresource Filter','PKIMetadata','Crowd Deny','SafetyTips','OptimizationGuideModelsManifest','VariationsSeedV2','RecoveryImproved','Variations','GPUPersistentCache','WidevineCdm','MEIPreload')
    Copy-UserTree -Src (Join-Path $Skyro 'AppData\Local\Google\Chrome\User Data') -Dst (Join-Path $stage 'Chrome\User Data') -ExcludeDirs $chromeEx -ExcludeFiles @('lockfile','Singleton*','*.tmp')
    Copy-UserTree -Src (Join-Path $Skyro 'AppData\Local\Microsoft\Edge\User Data') -Dst (Join-Path $stage 'Edge\User Data') -ExcludeDirs $chromeEx -ExcludeFiles @('lockfile','Singleton*','*.tmp')

    # Discord roaming (login/preferencias, sem caches)
    $discEx = @('Cache','Code Cache','GPUCache','ShaderCache','GrShaderCache','DawnGraphiteCache','DawnWebGPUCache','Dictionaries','Crashpad','logs','sentry','blob_storage','GPUPersistentCache','CacheStorage')
    Copy-UserTree -Src (Join-Path $Skyro 'AppData\Roaming\discord') -Dst (Join-Path $stage 'Discord') -ExcludeDirs $discEx -ExcludeFiles @('lockfile')

    # DPAPI do usuario Skyro (chaves que descriptografam cookies/senhas do Chrome, Edge, Discord, VS Code)
    Copy-UserTree -Src (Join-Path $Skyro 'AppData\Roaming\Microsoft\Protect') -Dst (Join-Path $stage 'DPAPI\Protect') -ExcludeFiles @('*.tmp')
    Copy-UserTree -Src (Join-Path $Skyro 'AppData\Roaming\Microsoft\Credentials') -Dst (Join-Path $stage 'DPAPI\RoamingCredentials')
    Copy-UserTree -Src (Join-Path $Skyro 'AppData\Local\Microsoft\Credentials') -Dst (Join-Path $stage 'DPAPI\LocalCredentials')
    Copy-UserTree -Src (Join-Path $Skyro 'AppData\Roaming\Microsoft\SystemCertificates') -Dst (Join-Path $stage 'DPAPI\SystemCertificates')

    # Rune/OpenCode: JSONs pequenos e stage-cache do CLI (o binario do CLI e recopiado do Program Files no boot)
    foreach ($name in @('rune-opencode','rune-opencode.stable')) {
        $src = Join-Path $Skyro "AppData\Roaming\$name"
        $dst = Join-Path $stage "Rune\$name"
        New-Item -ItemType Directory -Force -Path $dst | Out-Null
        foreach ($f in @('infinite-tokens.json','infinite.json','infinite-history.json','last-exit.bin','renderer-boot','opencode.sqlite-boot')) {
            $p = Join-Path $src $f
            if (Test-Path -LiteralPath $p) { Copy-Item -LiteralPath $p -Destination (Join-Path $dst $f) -Force -ErrorAction SilentlyContinue }
        }
        if (Test-Path -LiteralPath (Join-Path $src 'infinite')) {
            Copy-UserTree -Src (Join-Path $src 'infinite') -Dst (Join-Path $dst 'infinite')
        }
        $sc = Join-Path $src 'cli\stage-cache.json'
        if (Test-Path -LiteralPath $sc) {
            New-Item -ItemType Directory -Force -Path (Join-Path $dst 'cli') | Out-Null
            Copy-Item -LiteralPath $sc -Destination (Join-Path $dst 'cli\stage-cache.json') -Force -ErrorAction SilentlyContinue
        }
        $hist = Join-Path $src 'browser\history.sqlite'
        if (Test-Path -LiteralPath $hist) {
            New-Item -ItemType Directory -Force -Path (Join-Path $dst 'browser') | Out-Null
            Copy-Item -LiteralPath $hist -Destination (Join-Path $dst 'browser\history.sqlite') -Force -ErrorAction SilentlyContinue
        }
    }

    # OpenCode desktop browser profile
    $ocEx = @('Cache','Code Cache','GPUCache','DawnGraphiteCache','DawnWebGPUCache','Crashpad','ShaderCache','GrShaderCache','CacheStorage')
    Copy-UserTree -Src (Join-Path $Skyro 'AppData\Local\co.anomaly.opencode\browser-profile-c2fce166') -Dst (Join-Path $stage 'OpenCodeDesktop\browser-profile-c2fce166') -ExcludeDirs $ocEx -ExcludeFiles @('lockfile')

    # VS Code: settings/keybindings/snippets (sem caches)
    $vscEx = @('Cache','CachedData','CachedExtensionVSIXs','CachedProfilesData','Code Cache','GPUCache','DawnGraphiteCache','DawnWebGPUCache','Service Worker','Crashpad','logs')
    Copy-UserTree -Src (Join-Path $Skyro 'AppData\Roaming\Code') -Dst (Join-Path $stage 'VSCode\Code') -ExcludeDirs $vscEx

    # Cloudflare WARP config/registro
    $cfDst = Join-Path $stage 'Cloudflare'
    New-Item -ItemType Directory -Force -Path $cfDst | Out-Null
    foreach ($f in @('conf.json','settings.json','consumer-settings.json','final-overrides-settings.json','warp.db')) {
        $p = Join-Path 'C:\ProgramData\Cloudflare' $f
        if (Test-Path -LiteralPath $p) { Copy-Item -LiteralPath $p -Destination (Join-Path $cfDst $f) -Force -ErrorAction SilentlyContinue }
    }

    # Atalhos da Area de Trabalho
    Invoke-Robocopy -Src (Join-Path $Skyro 'Desktop') -Dst (Join-Path $stage 'Desktop') -Retries 0 | Out-Null

    $dbDir = 'C:\flycode\db_stage'
    New-Item -ItemType Directory -Force -Path $dbDir | Out-Null
    $zip = Join-Path $dbDir 'userdata.zip'
    Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
    try {
        Compress-Archive -Path (Join-Path $stage '*') -DestinationPath $zip -CompressionLevel Optimal -Force
    } catch {
        Log ("userdata zip erro: " + $_.Exception.Message)
        return
    }
    if (-not (Test-Path -LiteralPath $zip)) { return }
    Ensure-Release $gh 'persist-userdata' 'persist-userdata' 'Perfis de apps (Chrome, Discord, Rune, OpenCode, WARP)'
    & $gh release upload 'persist-userdata' $zip -R "$Owner/$PrivRepo" --clobber 2>$null | Out-Null
    if ($LASTEXITCODE -eq 0) { Log ("userdata.zip uploaded ({0:N1} MB)" -f ((Get-Item $zip).Length / 1MB)) }
    else { Log 'userdata.zip upload falhou' }
    Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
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
        $null = Invoke-Robocopy -Src $src -Dst (Join-Path $RepoDir 'work\Default Project') -ExcludeDirs $exDirs -ExcludeFiles $exFiles -Mirror
    }

    # Tailscale node state (identidade + chaves -> mesmo IP no proximo boot)
    $tsState = 'C:\ProgramData\Tailscale\server-state.conf'
    try {
        if (Test-Path -LiteralPath $tsState -ErrorAction SilentlyContinue) {
            New-Item -ItemType Directory -Force -Path (Join-Path $RepoDir 'state\tailscale') | Out-Null
            Copy-Item -LiteralPath $tsState -Destination (Join-Path $RepoDir 'state\tailscale\server-state.conf') -Force -ErrorAction SilentlyContinue
        }
        if (Test-Path -LiteralPath 'C:\ProgramData\Tailscale\files' -ErrorAction SilentlyContinue) {
            $null = Invoke-Robocopy -Src 'C:\ProgramData\Tailscale\files' -Dst (Join-Path $RepoDir 'state\tailscale\files') -Mirror
        }
    } catch { }

    # OpenCode config
    try {
        if (Test-Path -LiteralPath 'C:\Users\Skyro\.config\opencode') {
            $null = Invoke-Robocopy -Src 'C:\Users\Skyro\.config\opencode' -Dst (Join-Path $RepoDir 'state\opencode\config') -Mirror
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
        $null = Invoke-Robocopy -Src 'C:\Users\Skyro\.local\share\opencode\agents-md' -Dst (Join-Path $RepoDir 'state\opencode\share\agents-md') -Mirror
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
    } else {
        Log 'git sem mudancas'
    }

    if ($DoDb) {
        # antes do primeiro logon do Skyro o perfil ainda nao existe: nao sobrescrever backups
        if ($ForcePublish -or (Test-Path -LiteralPath 'C:\flycode\user_ready.txt')) {
            Publish-DbSnapshot
            Publish-UserDataZip
        } else {
            Log 'snapshots aguardando primeiro logon do Skyro (user_ready.txt)'
        }
    }
}

if (-not (Test-Path 'C:\flycode')) { New-Item -ItemType Directory -Force -Path 'C:\flycode' | Out-Null }

$mutex = New-Object System.Threading.Mutex($false, 'Global\FlycodeSync')
$hasMutex = $false
try { $hasMutex = $mutex.WaitOne(15000) }
catch [System.Threading.AbandonedMutexException] { $hasMutex = $true }
catch { $hasMutex = $false }
if (-not $hasMutex) { Log 'outro sync em andamento; saindo'; return }

try {
    Set-GitAuth $RepoDir
    Log "sync-private start (repo=$RepoDir, interval=${IntervalSeconds}s, once=$($Once.IsPresent), noDb=$($NoDb.IsPresent))"

    if ($Once) {
        Sync-Once -DoDb:(-not $NoDb)
        Log 'sync-private done'
        return
    }

    $lastDb = [DateTime]::MinValue
    while ($true) {
        try {
            $ready = $ForcePublish -or (Test-Path -LiteralPath 'C:\flycode\user_ready.txt')
            $doDb = (-not $NoDb) -and $ready -and (((Get-Date) - $lastDb).TotalSeconds -ge $DbIntervalSeconds)
            Sync-Once -DoDb:$doDb
            if ($doDb) { $lastDb = Get-Date }
        } catch {
            Log ("erro sync: " + $_.Exception.Message)
        }
        Start-Sleep -Seconds $IntervalSeconds
    }
} finally {
    if ($hasMutex) { try { $mutex.ReleaseMutex() } catch {} }
}
