#requires -Version 5.1
<#
  setup_user.ps1 - roda como Skyro no primeiro logon (tarefa FlycodeFirstLogon).
  Materializa o perfil (workspace, config OpenCode, apps, sessoes, perfis), configura gh,
  instala OpenCode/Rune/Discord silenciosamente e sobe os servicos do Flycode.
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

function Unprotect-PortableBytes($Wrapped, [string]$Pass) {
    $salt = [Convert]::FromBase64String([string]$Wrapped.salt)
    $iv = [Convert]::FromBase64String([string]$Wrapped.iv)
    $ct = [Convert]::FromBase64String([string]$Wrapped.ct)
    $mac = [Convert]::FromBase64String([string]$Wrapped.mac)
    $iter = 100000
    if ($Wrapped.iter) { $iter = [int]$Wrapped.iter }
    $kdf = New-Object System.Security.Cryptography.Rfc2898DeriveBytes([Text.Encoding]::UTF8.GetBytes($Pass), $salt, $iter)
    $km = $kdf.GetBytes(64)
    [byte[]]$aesKey = $km[0..31]
    [byte[]]$macKey = $km[32..63]
    $hmac = [System.Security.Cryptography.HMACSHA256]::Create()
    $hmac.Key = $macKey
    $calc = $hmac.ComputeHash([byte[]]($iv + $ct))
    $hmac.Dispose()
    if ([Convert]::ToBase64String($calc) -ne [Convert]::ToBase64String($mac)) { throw 'MAC invalido' }
    $aes = [System.Security.Cryptography.Aes]::Create()
    $aes.Mode = 'CBC'; $aes.Padding = 'PKCS7'; $aes.Key = $aesKey; $aes.IV = $iv
    $dec = $aes.CreateDecryptor()
    $pt = $dec.TransformFinalBlock($ct, 0, $ct.Length)
    $dec.Dispose(); $aes.Dispose()
    return ,$pt
}

# Se o DPAPI nativo nao decifrar o os_crypt do navegador (VM nova com SID diferente
# ou senha alterada), re-embrulha a chave portavel com o DPAPI do usuario atual.
function Repair-BrowserDpapiKeys([string]$StageUserData, [string]$HomeDir) {
    $keysFile = Join-Path $StageUserData 'DPAPI\browser_keys.json'
    if (-not (Test-Path -LiteralPath $keysFile)) { Log 'DPAPI portavel: browser_keys.json ausente'; return }
    $side = Join-Path $HomeDir 'AppData\Local\Flycode\browser_keys.json'
    try {
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $side) | Out-Null
        Copy-Item -LiteralPath $keysFile -Destination $side -Force
    } catch { }
    $pat = ''
    try { $pat = (Get-Content -LiteralPath (Join-Path $FlyRoot 'gh_pat.txt') -Raw).Trim() } catch { }
    if (-not $pat) { Log 'DPAPI portavel: PAT ausente; reparo pulado'; return }
    Add-Type -AssemblyName System.Security
    $doc = $null
    try { $doc = Get-Content -LiteralPath $keysFile -Raw | ConvertFrom-Json } catch { Log ("DPAPI portavel: json invalido: " + $_.Exception.Message); return }
    foreach ($item in @($doc.items)) {
        $id = [string]$item.id
        $lsPath = Join-Path $HomeDir ([string]$item.local_state_rel)
        if (-not (Test-Path -LiteralPath $lsPath)) { continue }
        $text = [IO.File]::ReadAllText($lsPath)
        $ls = $null
        try { $ls = $text | ConvertFrom-Json } catch { Log "DPAPI $id`: Local State invalido"; continue }
        $ek = [string]$ls.os_crypt.encrypted_key
        if (-not $ek) { Log "DPAPI $id`: sem os_crypt.encrypted_key"; continue }
        $nativeOk = $false
        try {
            $blob = [Convert]::FromBase64String($ek)
            if ($blob.Length -gt 5 -and [Text.Encoding]::ASCII.GetString($blob, 0, 5) -eq 'DPAPI') {
                [byte[]]$encKey = New-Object byte[] ($blob.Length - 5)
                [Array]::Copy($blob, 5, $encKey, 0, $encKey.Length)
                $chk = [System.Security.Cryptography.ProtectedData]::Unprotect($encKey, $null, [System.Security.Cryptography.DataProtectionScope]::CurrentUser)
                if ($chk -and $chk.Length -eq 32) { $nativeOk = $true }
            }
        } catch { $nativeOk = $false }
        if ($nativeOk) { Log "DPAPI nativo OK: $id"; continue }
        try {
            [byte[]]$raw = Unprotect-PortableBytes $item.wrapped $pat
            if (-not $raw -or $raw.Length -ne 32) { throw 'chave portavel invalida' }
            $newBlob = [System.Security.Cryptography.ProtectedData]::Protect($raw, $null, [System.Security.Cryptography.DataProtectionScope]::CurrentUser)
            $newEk = [Convert]::ToBase64String([byte[]]([Text.Encoding]::ASCII.GetBytes('DPAPI') + $newBlob))
            $newText = $text.Replace($ek, $newEk)
            if ($newText -eq $text) { throw 'encrypted_key nao encontrado no Local State' }
            [IO.File]::WriteAllText($lsPath, $newText, (New-Object Text.UTF8Encoding($false)))
            $chk2 = [System.Security.Cryptography.ProtectedData]::Unprotect($newBlob, $null, [System.Security.Cryptography.DataProtectionScope]::CurrentUser)
            if ([Convert]::ToBase64String($chk2) -ne [Convert]::ToBase64String($raw)) { throw 'roundtrip DPAPI falhou' }
            Log "DPAPI rewrap OK: $id"
        } catch { Log ("DPAPI rewrap ERRO $id`: " + $_.Exception.Message) }
    }
}

function Install-Wait([string]$File, [string]$Arguments, [string]$CheckPath, [int]$TimeoutSec = 240) {
    try {
        Log ("executando " + (Split-Path $File -Leaf) + " $Arguments")
        $p = Start-Process -FilePath $File -ArgumentList $Arguments -PassThru -WindowStyle Hidden
        $exited = $p.WaitForExit($TimeoutSec * 1000)
        if (-not $exited) {
            Log ("timeout $TimeoutSec s; encerrando " + (Split-Path $File -Leaf))
            try { $p.Kill() } catch {}
        } else {
            Log ("exit code " + $p.ExitCode + " " + (Split-Path $File -Leaf))
        }
    } catch { Log ("ERR install " + (Split-Path $File -Leaf) + ": " + $_.Exception.Message) }
    for ($i = 0; $i -lt 30; $i++) {
        if ($CheckPath -and (Test-Path -LiteralPath $CheckPath)) { Log ("ok: " + $CheckPath); return $true }
        Start-Sleep -Seconds 1
    }
    Log ("NAO encontrado apos instalar: " + $CheckPath)
    return $false
}

function Restore-RuneCli([string]$AppDir, [string]$RoamDir) {
    try {
        $cliExe = Join-Path $AppDir 'opencode-cli.exe'
        if (-not (Test-Path -LiteralPath $cliExe)) { return }
        $ver = ''
        $vf = Join-Path $AppDir 'opencode-cli.version'
        if (Test-Path -LiteralPath $vf) { $ver = (Get-Content -LiteralPath $vf -Raw).Trim() }
        $fp = ''
        $sc = Join-Path $RoamDir 'cli\stage-cache.json'
        if (Test-Path -LiteralPath $sc) {
            try { $fp = [string]((Get-Content -LiteralPath $sc -Raw) | ConvertFrom-Json).fingerprint } catch {}
        }
        if ($ver -and $fp) {
            $dstDir = Join-Path $RoamDir "cli\$ver-x64-$fp"
            New-Item -ItemType Directory -Force -Path $dstDir | Out-Null
            $dst = Join-Path $dstDir 'opencode-cli.exe'
            if (-not (Test-Path -LiteralPath $dst)) { Copy-Item -LiteralPath $cliExe -Destination $dst -Force }
            Log ("CLI restaurado: " + $dst)
        } else {
            Log ("Rune CLI: versao/fingerprint ausente (ver=$ver fp=$fp) em $RoamDir")
        }
    } catch { Log ("ERR restore cli: " + $_.Exception.Message) }
}

Log "setup_user start (user=$env:USERNAME home=$env:USERPROFILE)"
$home2 = $env:USERPROFILE
if ($env:USERNAME -ne 'Skyro' -and $home2 -notmatch 'Skyro') {
    Log "usuario inesperado: $env:USERNAME - abortando"
    exit 0
}
if (Test-Path -LiteralPath $ReadyFile) {
    Log 'user_ready.txt ja existe; setup ja foi executado nesta maquina'
    exit 0
}
Start-Sleep -Seconds 2

# 0. PATH do python (scripts do Flycode usam pythonw)
foreach ($pyDir in @('C:\hostedtoolcache\windows\Python\3.12.10\x64')) {
    if ((Test-Path -LiteralPath (Join-Path $pyDir 'pythonw.exe')) -and ($env:Path -notlike "*$pyDir*")) { $env:Path = "$pyDir;$env:Path" }
}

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
if (Test-Path -LiteralPath $instSrc) {
    Invoke-Robocopy -Src $instSrc -Dst $dl
    $dlFiles = Get-ChildItem -LiteralPath $instSrc -File -ErrorAction SilentlyContinue
    Log ("instaladores disponiveis: " + (($dlFiles | Select-Object -ExpandProperty Name) -join ', '))

    $ocExe = Join-Path $home2 'AppData\Local\Programs\ai.opencode.desktop\opencode-desktop.exe'
    $runeExe = Join-Path $home2 'AppData\Local\Programs\OpenCode Infinite Rune\opencode-desktop.exe'
    $discUpdater = Join-Path $home2 'AppData\Local\Discord\Update.exe'
    $vsCodeExe = Join-Path $home2 'AppData\Local\Programs\Microsoft VS Code\Code.exe'

    foreach ($f in $dlFiles) {
        $n = $f.Name.ToLower()
        if ($n -like '*opencode-desktop*' -and -not (Test-Path -LiteralPath $ocExe)) {
            Log 'instalando OpenCode desktop (silent)'
            [void](Install-Wait $f.FullName '--silent' $ocExe 240)
        } elseif (($n -like '*opencode-infinite-rune*' -or $n -like '*rune-setup*') -and -not (Test-Path -LiteralPath $runeExe)) {
            Log 'instalando OpenCode Infinite Rune (silent)'
            [void](Install-Wait $f.FullName '--silent' $runeExe 240)
        } elseif ($n -like 'discordsetup*' -and -not (Test-Path -LiteralPath $discUpdater)) {
            Log 'instalando Discord (squirrel)'
            [void](Install-Wait $f.FullName '-s' $discUpdater 90)
            Start-Sleep -Seconds 5
            Get-Process Discord,DiscordSetup -ErrorAction SilentlyContinue | Where-Object { $_.StartTime -gt (Get-Date).AddMinutes(-10) } | Stop-Process -Force -ErrorAction SilentlyContinue
        } elseif ($n -like '*vscode*setup*.exe' -and -not (Test-Path -LiteralPath $vsCodeExe)) {
            Log 'instalando Visual Studio Code (user, silent)'
            [void](Install-Wait $f.FullName '/VERYSILENT /NORESTART /MERGETASKS=!runcode' $vsCodeExe 180)
        }
    }
}

# 4. perfis de apps restaurados (Chrome, Edge, Discord, Rune, OpenCode desktop, atalhos)
$ud = Join-Path $StageRoot 'userdata'
if (Test-Path -LiteralPath $ud) {
    # DPAPI primeiro: as chaves precisam existir antes de Chrome/Edge/Discord/VS Code abrirem
    if (Test-Path (Join-Path $ud 'DPAPI\Protect')) {
        Invoke-Robocopy -Src (Join-Path $ud 'DPAPI\Protect') -Dst (Join-Path $home2 'AppData\Roaming\Microsoft\Protect')
        Log 'DPAPI Protect restaurado'
    }
    if (Test-Path (Join-Path $ud 'DPAPI\RoamingCredentials')) {
        Invoke-Robocopy -Src (Join-Path $ud 'DPAPI\RoamingCredentials') -Dst (Join-Path $home2 'AppData\Roaming\Microsoft\Credentials')
    }
    if (Test-Path (Join-Path $ud 'DPAPI\LocalCredentials')) {
        Invoke-Robocopy -Src (Join-Path $ud 'DPAPI\LocalCredentials') -Dst (Join-Path $home2 'AppData\Local\Microsoft\Credentials')
    }
    if (Test-Path (Join-Path $ud 'DPAPI\SystemCertificates')) {
        Invoke-Robocopy -Src (Join-Path $ud 'DPAPI\SystemCertificates') -Dst (Join-Path $home2 'AppData\Roaming\Microsoft\SystemCertificates')
    }
    if (Test-Path (Join-Path $ud 'Chrome\User Data')) {
        Invoke-Robocopy -Src (Join-Path $ud 'Chrome\User Data') -Dst (Join-Path $home2 'AppData\Local\Google\Chrome\User Data')
    }
    if (Test-Path (Join-Path $ud 'Edge\User Data')) {
        Invoke-Robocopy -Src (Join-Path $ud 'Edge\User Data') -Dst (Join-Path $home2 'AppData\Local\Microsoft\Edge\User Data')
    }
    if (Test-Path (Join-Path $ud 'Discord')) {
        Invoke-Robocopy -Src (Join-Path $ud 'Discord') -Dst (Join-Path $home2 'AppData\Roaming\discord')
    }
    if (Test-Path (Join-Path $ud 'Rune\rune-opencode')) {
        Invoke-Robocopy -Src (Join-Path $ud 'Rune\rune-opencode') -Dst (Join-Path $home2 'AppData\Roaming\rune-opencode')
    }
    if (Test-Path (Join-Path $ud 'Rune\rune-opencode.stable')) {
        Invoke-Robocopy -Src (Join-Path $ud 'Rune\rune-opencode.stable') -Dst (Join-Path $home2 'AppData\Roaming\rune-opencode.stable')
    }
    if (Test-Path (Join-Path $ud 'OpenCodeDesktop\browser-profile-c2fce166')) {
        Invoke-Robocopy -Src (Join-Path $ud 'OpenCodeDesktop\browser-profile-c2fce166') -Dst (Join-Path $home2 'AppData\Local\co.anomaly.opencode\browser-profile-c2fce166')
    }
    if (Test-Path (Join-Path $ud 'VSCode\Code')) {
        Invoke-Robocopy -Src (Join-Path $ud 'VSCode\Code') -Dst (Join-Path $home2 'AppData\Roaming\Code')
    }
    if (Test-Path (Join-Path $ud 'Desktop')) {
        Invoke-Robocopy -Src (Join-Path $ud 'Desktop') -Dst (Join-Path $home2 'Desktop')
    }
    Log 'perfis de apps restaurados'

    # Chrome/Edge sem App-Bound Encryption (cookies DPAPI portaveis entre VMs)
    try {
        foreach ($pol in @('HKCU:\Software\Policies\Google\Chrome', 'HKCU:\Software\Policies\Microsoft\Edge')) {
            New-Item -Path $pol -Force | Out-Null
            New-ItemProperty -Path $pol -Name 'ApplicationBoundEncryptionEnabled' -Value 0 -PropertyType DWord -Force | Out-Null
        }
        $sidNow = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        Log "politica navegadores aplicada; SID Skyro=$sidNow"
    } catch { Log "ERRO politica navegadores: $_" }
    try { Repair-BrowserDpapiKeys $ud $home2 } catch { Log "ERRO reparo DPAPI: $_" }
} else {
    Log 'sem stage\userdata (primeiro boot sem zip de perfis)'
}

# 4b. CLI do Rune/OpenCode desktop: copia do Program Files para o cache do Roaming
Restore-RuneCli (Join-Path $home2 'AppData\Local\Programs\OpenCode Infinite Rune') (Join-Path $home2 'AppData\Roaming\rune-opencode')
Restore-RuneCli (Join-Path $home2 'AppData\Local\Programs\ai.opencode.desktop') (Join-Path $home2 'AppData\Roaming\rune-opencode.stable')

# 4c. VS Code completo: extrai extensoes offline salvas + garante as principais
try {
    $extDir = Join-Path $home2 '.vscode\extensions'
    $extZip = Join-Path $FlyRoot 'vscode-dl\vscode-extensions.zip'
    $needInstall = $true
    if (Test-Path -LiteralPath $extZip) {
        try {
            Log 'extraindo VS Code completo (extensoes offline)...'
            New-Item -ItemType Directory -Force -Path $extDir | Out-Null
            Add-Type -AssemblyName System.IO.Compression.FileSystem
            [IO.Compression.ZipFile]::ExtractToDirectory($extZip, $extDir)
            $zipCnt = (Get-ChildItem -LiteralPath $extDir -Directory -ErrorAction SilentlyContinue).Count
            Log ("VS Code extensoes extraidas: $zipCnt pastas")
            if ($zipCnt -ge 5) { $needInstall = $false }
        } catch { Log "ERRO extrair extensoes VS Code: $_" }
    }
    $codeCmd = Join-Path $home2 'AppData\Local\Programs\Microsoft VS Code\bin\code.cmd'
    if (Test-Path -LiteralPath $codeCmd) {
        $exts = @('ms-python.python','ms-vscode.cpptools','ms-vscode.powershell','ms-vscode-remote.remote-wsl','ms-vscode-remote.remote-ssh')
        if ($needInstall) {
            foreach ($ext in $exts) {
                & $codeCmd --install-extension $ext --force *>> $LogFile
                Log ("VS Code extensao: $ext")
            }
        } else {
            $installed = @(Get-ChildItem -LiteralPath $extDir -Directory -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name)
            foreach ($ext in $exts) {
                $id = $ext.ToLower()
                if (-not ($installed | Where-Object { $_ -like "$id-*" })) {
                    & $codeCmd --install-extension $ext --force *>> $LogFile
                    Log ("VS Code extensao faltante instalada: $ext")
                }
            }
            Log 'VS Code completo restaurado do backup offline'
        }
    } else { Log 'VS Code code.cmd nao encontrado; extensoes puladas' }
} catch { Log "ERRO VS Code extensoes: $_" }

# 4d. Kali Linux no WSL (importa rootfs persistido)
try {
    $kaliName = 'kali-linux'
    $kaliBase = Join-Path $home2 'AppData\Local\wsl\kali-linux'
    $kaliImg = Join-Path $FlyRoot 'kali-dl\kali-rootfs.tar'
    $hasKali = $false
    foreach ($k in (Get-ChildItem 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss' -ErrorAction SilentlyContinue)) {
        $kp = Get-ItemProperty $k.PSPath -ErrorAction SilentlyContinue
        if ($kp -and $kp.DistributionName -eq $kaliName) { $hasKali = $true }
    }
    if (-not $hasKali -and (Test-Path -LiteralPath $kaliImg)) {
        Log 'importando Kali Linux no WSL...'
        New-Item -ItemType Directory -Force -Path $kaliBase | Out-Null
        & wsl.exe --import $kaliName $kaliBase $kaliImg --version 2 *> (Join-Path $FlyRoot 'kali-import.log')
        $importRc = $LASTEXITCODE
        Log ("kali import rc=" + $importRc)
        if ($importRc -eq 0) { Set-Content -LiteralPath (Join-Path $FlyRoot 'kali_ready.txt') -Value ((Get-Date).ToString('o')) -Encoding UTF8 }
    } elseif ($hasKali) {
        Log 'Kali Linux ja registrado no WSL'
        Set-Content -LiteralPath (Join-Path $FlyRoot 'kali_ready.txt') -Value ((Get-Date).ToString('o')) -Encoding UTF8
    } else {
        Log "imagem Kali ausente em $kaliImg"
    }
    if ($hasKali -or (Test-Path -LiteralPath $kaliImg)) { & wsl.exe --set-default $kaliName 2>$null | Out-Null }
} catch { Log "ERRO Kali WSL: $_" }

# 4e. atalhos na Area de Trabalho
try {
    $ws = New-Object -ComObject WScript.Shell
    $vsc = Join-Path $home2 'AppData\Local\Programs\Microsoft VS Code\Code.exe'
    if (Test-Path -LiteralPath $vsc) {
        $sc = $ws.CreateShortcut((Join-Path $home2 'Desktop\Visual Studio Code.lnk'))
        $sc.TargetPath = $vsc
        $sc.Save()
    }
    $sc2 = $ws.CreateShortcut((Join-Path $home2 'Desktop\Kali Linux.lnk'))
    $sc2.TargetPath = 'C:\Windows\System32\wsl.exe'
    $sc2.Arguments = '-d kali-linux'
    $sc2.WorkingDirectory = $home2
    $sc2.Save()
    $sc3 = $ws.CreateShortcut((Join-Path $home2 'Desktop\Salvar Kali.lnk'))
    $sc3.TargetPath = 'powershell.exe'
    $sc3.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "C:\flycode\export-kali.ps1"'
    $sc3.WindowStyle = 7
    $sc3.Save()
    Log 'atalhos criados'
} catch { Log "ERRO atalhos: $_" }

# 5. gh auth para o Skyro (usa o PAT salvo pelo bootstrap)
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

# 6. servicos Flycode (tasks do usuario + start agora)
try {
    $svc = Join-Path $workDst 'RuneMobile\pc\flycode_service.ps1'
    if (Test-Path $svc) {
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $svc *>> $LogFile
        Log 'flycode_service instalado/iniciado'
    } else {
        Log "flycode_service.ps1 nao encontrado em $svc"
    }
} catch { Log "ERRO flycode services: $_" }

# 7. keepalive (anti-idle) em background
try {
    $ka = Join-Path $workDst 'keepalive.py'
    if (Test-Path $ka) {
        $pyw = (Get-Command pythonw.exe -ErrorAction SilentlyContinue | Select-Object -First 1).Source
        if (-not $pyw) { $pyw = (Get-Command python.exe -ErrorAction Stop | Select-Object -First 1).Source }
        Start-Process -FilePath $pyw -ArgumentList "`"$ka`"" -WindowStyle Hidden -ErrorAction SilentlyContinue
        Log 'keepalive iniciado'
    }
} catch { Log "ERRO keepalive: $_" }

# 8. backup D:\Flycode
try {
    if (Test-Path 'D:\') {
        Invoke-Robocopy -Src $workDst -Dst 'D:\Flycode\RuneMobile' -ExcludeDirs @('.gradle', 'build', '__pycache__')
    }
} catch {}

Set-Content -Path $ReadyFile -Value ((Get-Date).ToString('o')) -Encoding UTF8
Log 'setup_user concluido'
