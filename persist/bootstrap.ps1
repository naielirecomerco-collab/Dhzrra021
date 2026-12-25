#requires -Version 5.1
<#
  bootstrap.ps1 - roda no inicio de cada job (runneradmin, Windows Server do runner).

  Restaura a maquina a partir do estado privado (Rinzler021):
    - usuario RDP Skyro (senha fixa vinda do secret RDP_PASSWORD)
    - RDP habilitado (registry + firewall)
    - Tailscale com a MESMA identidade (server-state.conf) -> mesmo IP 100.77.1.41
    - workspace, config do OpenCode, banco de sessoes, instaladores
    - tarefa de primeiro logon (setup_user.ps1) que materializa o perfil do Skyro
      e sobe os servicos do Flycode quando o usuario entra
    - grava state/current.txt no repo privado e a task de auto-continuacao
#>
$ErrorActionPreference = 'Stop'

$Owner       = 'naielirecomerco-collab'
$PublicRepo  = 'Dhzrra021'
$PrivRepo    = 'Rinzler021'
$User        = 'Skyro'
$WorkRoot    = 'C:\persist\Rinzler021'
$FlyRoot     = 'C:\flycode'
$StageRoot   = Join-Path $FlyRoot 'stage'
$LogFile     = Join-Path $FlyRoot 'bootstrap.log'
$TsStateFile = 'C:\ProgramData\Tailscale\server-state.conf'
$TsExe       = "$env:ProgramFiles\Tailscale\tailscale.exe"
$TsUrl       = 'https://pkgs.tailscale.com/stable/tailscale-setup-1.82.0-amd64.msi'
$SelfTest    = ($env:SELFTEST -eq '1')

New-Item -ItemType Directory -Force -Path $FlyRoot, $StageRoot | Out-Null

function Log([string]$m) {
    $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m
    Add-Content -Path $LogFile -Value $line -Encoding UTF8
    Write-Host $line
}

function Invoke-Robocopy([string]$Src, [string]$Dst, [string[]]$ExcludeDirs = @(), [string[]]$ExcludeFiles = @()) {
    if (-not (Test-Path -LiteralPath $Src)) { Log "robocopy: origem ausente $Src"; return }
    New-Item -ItemType Directory -Force -Path $Dst | Out-Null
    $a = @($Src, $Dst, '/E', '/NFL', '/NDL', '/NJH', '/NJS', '/NP', '/R:1', '/W:1', '/MT:8')
    if ($ExcludeDirs.Count) { $a += '/XD'; $a += $ExcludeDirs }
    if ($ExcludeFiles.Count) { $a += '/XF'; $a += $ExcludeFiles }
    & robocopy @a | Out-Null
}

# Roda um executavel externo sem deixar o stderr dele virar excecao (PS 5.1 + EAP Stop).
function Invoke-NativeQuiet([string]$FilePath, [string[]]$Arguments = @()) {
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $lines = & $FilePath @Arguments 2>&1 | ForEach-Object { $_.ToString() }
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prev
    }
    return [pscustomobject]@{ Code = $code; Lines = @($lines); Output = (@($lines) -join "`n") }
}

function Get-Ipv4([string]$Lines) {
    foreach ($line in ($Lines -split "`n")) {
        $t = $line.Trim()
        if ($t -match '^\d{1,3}(\.\d{1,3}){3}$') { return $t }
    }
    return ''
}

# O state do Tailscale no Windows guarda o perfil ativo por SID do usuario local
# (_current/<SID>) e o dono do perfil em _profiles[].LocalUserID. O SID muda a
# cada VM nova, entao reescrevemos esses ponteiros para o runneradmin atual antes
# de subir o servico; a identidade (machinekey + node key + NodeID) fica igual.
function Update-TailscaleState([string]$Path, [string]$NewSid) {
    $raw = [System.IO.File]::ReadAllText($Path)
    $j = $raw | ConvertFrom-Json
    $props = [ordered]@{}
    foreach ($p in $j.PSObject.Properties) { $props[$p.Name] = $p.Value }

    $profilesRaw = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String([string]$props['_profiles']))
    $profiles = $profilesRaw | ConvertFrom-Json
    $profileKey = $null
    foreach ($pp in $profiles.PSObject.Properties) {
        if (-not $profileKey) { $profileKey = [string]$pp.Value.Key }
        $pp.Value | Add-Member -NotePropertyName LocalUserID -NotePropertyValue $NewSid -Force
    }
    if (-not $profileKey) { throw 'perfil Tailscale nao encontrado em _profiles' }
    $profilesJson = $profiles | ConvertTo-Json -Depth 12 -Compress
    $props['_profiles'] = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($profilesJson))

    foreach ($k in @($props.Keys)) {
        if ($k -like '_current/*' -or $k -eq 'server-mode-start-key' -or $k -eq '_current-profile') { $props.Remove($k) }
    }
    $b64Key = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($profileKey))
    $props["_current/$NewSid"] = $b64Key
    $props['server-mode-start-key'] = $b64Key

    $out = $props | ConvertTo-Json -Depth 12
    [System.IO.File]::WriteAllText($Path, $out, (New-Object System.Text.UTF8Encoding($false)))
    return $profileKey
}

$Pat = $env:GH_PAT
$RdpPassword = $env:RDP_PASSWORD
$TsAuthKey = '' + $env:TS_AUTH_KEY
$RunId = $env:GITHUB_RUN_ID
$RepoOwner = $env:GITHUB_REPOSITORY_OWNER
if ($env:GITHUB_REPOSITORY) {
    $parts = $env:GITHUB_REPOSITORY.Split('/')
    if ($parts.Count -eq 2) { $Owner = $parts[0]; $PublicRepo = $parts[1] }
}

[void][System.IO.File]::WriteAllText((Join-Path $FlyRoot 'job_start_epoch.txt'), [string]([DateTimeOffset]::UtcNow.ToUnixTimeSeconds()))

# ------------------------------------------------------------------ 1. usuario RDP
try {
    $sec = ConvertTo-SecureString $RdpPassword -AsPlainText -Force
    if (Get-LocalUser -Name $User -ErrorAction SilentlyContinue) {
        Set-LocalUser -Name $User -Password $sec
        Enable-LocalUser -Name $User
    } else {
        New-LocalUser -Name $User -Password $sec -FullName 'Skyro' -AccountNeverExpires -PasswordNeverExpires -UserMayNotChangePassword | Out-Null
    }
    Add-LocalGroupMember -Group 'Administrators' -Member $User -ErrorAction SilentlyContinue
    Add-LocalGroupMember -Group 'Remote Desktop Users' -Member $User -ErrorAction SilentlyContinue
    Log "usuario $User pronto"
} catch { Log "ERRO usuario: $_" }

# ------------------------------------------------------------------ 2. RDP
try {
    $rdpPath = 'HKLM:\System\CurrentControlSet\Control\Terminal Server'
    $tcpPath = 'HKLM:\System\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp'
    Set-ItemProperty -Path $rdpPath -Name 'fDenyTSConnections' -Value 0 -Force
    Set-ItemProperty -Path $tcpPath -Name 'UserAuthentication' -Value 0 -Force
    Set-ItemProperty -Path $tcpPath -Name 'SecurityLayer' -Value 0 -Force
    netsh advfirewall firewall delete rule name="RDP-Tailscale" 2>$null | Out-Null
    netsh advfirewall firewall add rule name="RDP-Tailscale" dir=in action=allow protocol=TCP localport=3389 | Out-Null
    netsh advfirewall firewall delete rule name="Flycode-PC-8778" 2>$null | Out-Null
    netsh advfirewall firewall add rule name="Flycode-PC-8778" dir=in action=allow protocol=TCP localport=8778 | Out-Null
    if (Get-Service -Name TermService -ErrorAction SilentlyContinue) { Restart-Service -Name TermService -Force }
    $null = Invoke-NativeQuiet -FilePath 'powercfg' -Arguments @('/change', 'standby-timeout-ac', '0')
    $null = Invoke-NativeQuiet -FilePath 'powercfg' -Arguments @('/change', 'hibernate-timeout-ac', '0')
    $null = Invoke-NativeQuiet -FilePath 'powercfg' -Arguments @('/change', 'monitor-timeout-ac', '0')
    Log 'RDP configurado'
} catch { Log "ERRO RDP: $_" }

# Desativa App-Bound Encryption (Chrome/Edge) para os cookies/keys ficarem portaveis entre VMs
try {
    foreach ($pol in @('HKLM:\SOFTWARE\Policies\Google\Chrome', 'HKLM:\SOFTWARE\Policies\Microsoft\Edge')) {
        New-Item -Path $pol -Force | Out-Null
        New-ItemProperty -Path $pol -Name 'ApplicationBoundEncryptionEnabled' -Value 0 -PropertyType DWord -Force | Out-Null
    }
    Log 'politica navegadores (criptografia portavel) aplicada'
} catch { Log "ERRO politica navegadores: $_" }

# ------------------------------------------------------------------ 3. clone privado
$boolPriv = $false
try {
    if (-not $Pat) { throw 'GH_PAT vazio' }
    $b64 = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes("x-access-token:$Pat"))
    if (Test-Path -LiteralPath $WorkRoot) { Remove-Item -Recurse -Force -LiteralPath $WorkRoot -ErrorAction SilentlyContinue }
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $WorkRoot) | Out-Null
    $cl = Invoke-NativeQuiet -FilePath 'git' -Arguments @('-c', "http.https://github.com/.extraheader=AUTHORIZATION: basic $b64", 'clone', '--quiet', "https://github.com/$Owner/$PrivRepo.git", $WorkRoot)
    Set-Content -Path (Join-Path $FlyRoot 'clone.log') -Value $cl.Output -Encoding UTF8
    if (-not (Test-Path (Join-Path $WorkRoot '.git'))) { throw "clone nao criou .git rc=$($cl.Code)" }
    $null = Invoke-NativeQuiet -FilePath 'git' -Arguments @('-C', $WorkRoot, 'config', 'http.https://github.com/.extraheader', "AUTHORIZATION: basic $b64")
    $null = Invoke-NativeQuiet -FilePath 'git' -Arguments @('-C', $WorkRoot, 'config', 'user.email', 'autosync@local')
    $null = Invoke-NativeQuiet -FilePath 'git' -Arguments @('-C', $WorkRoot, 'config', 'user.name', 'autosync')
    $boolPriv = $true
    Log "repo privado clonado em $WorkRoot"
    [void][System.IO.File]::WriteAllText((Join-Path $FlyRoot 'gh_pat.txt'), $Pat)
} catch { Log "ERRO clone privado: $_" }

# ------------------------------------------------------------------ 3b. Tailscale (restaura identidade ANTES dos downloads pesados)
# Assim que o IP sobe o RDP ja esta acessivel; userdata/bancos/instaladores vem depois.
$tsIp = ''
if ($SelfTest) { Log 'SELFTEST: Tailscale pulado (nao mexe na identidade do no ativo)' } else {
try {
    if (-not (Test-Path -LiteralPath $TsExe)) {
        $msi = Join-Path $env:TEMP 'tailscale.msi'
        Invoke-WebRequest -Uri $TsUrl -OutFile $msi -UseBasicParsing
        Start-Process msiexec.exe -ArgumentList '/i', "`"$msi`"", '/quiet', '/norestart' -Wait
        Remove-Item -Force $msi -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 2
    }
    Stop-Service -Name Tailscale -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 2

    $stagedState = Join-Path $WorkRoot 'state\tailscale\server-state.conf'
    if (Test-Path -LiteralPath $stagedState) {
        New-Item -ItemType Directory -Force -Path 'C:\ProgramData\Tailscale' | Out-Null
        Copy-Item -LiteralPath $stagedState -Destination $TsStateFile -Force
        $curSid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        $profileKey = Update-TailscaleState -Path $TsStateFile -NewSid $curSid
        Log "state Tailscale reescrito para SID $curSid (perfil $profileKey)"
        if (Test-Path (Join-Path $WorkRoot 'state\tailscale\files')) {
            Invoke-Robocopy -Src (Join-Path $WorkRoot 'state\tailscale\files') -Dst 'C:\ProgramData\Tailscale\files'
        }
        Log 'identidade Tailscale restaurada'
    } else {
        Log 'sem state do Tailscale no repo; tentando authkey'
    }

    try { Start-Service -Name Tailscale -ErrorAction Stop } catch { Log "aviso Start-Service Tailscale: $_" }

    # Espera o daemon carregar o state restaurado e obter IP (stderr do CLI nao pode abortar)
    $deadline = (Get-Date).AddSeconds(45)
    while ((Get-Date) -lt $deadline) {
        $r = Invoke-NativeQuiet -FilePath $TsExe -Arguments @('ip', '-4')
        $tsIp = Get-Ipv4 $r.Output
        if ($tsIp) { break }
        Start-Sleep -Seconds 2
    }

    if (-not $tsIp) {
        Log 'Tailscale ainda sem IP; tentando tailscale up com a identidade restaurada'
        $up = Invoke-NativeQuiet -FilePath $TsExe -Arguments @('up', '--hostname=flycode-win')
        $deadline2 = (Get-Date).AddSeconds(60)
        while ((Get-Date) -lt $deadline2) {
            $r2 = Invoke-NativeQuiet -FilePath $TsExe -Arguments @('ip', '-4')
            $tsIp = Get-Ipv4 $r2.Output
            if ($tsIp) { break }
            Start-Sleep -Seconds 2
        }
        if (-not $tsIp) { Log ("tailscale up sem IP: " + (($up.Output -split "`n" | Select-Object -Last 3) -join ' | ')) }
    }

    if (-not $tsIp -and $TsAuthKey) {
        Log 'state nao conectou; tentando authkey do secret'
        $up2 = Invoke-NativeQuiet -FilePath $TsExe -Arguments @('up', "--authkey=$TsAuthKey", '--hostname=flycode-win')
        $deadline3 = (Get-Date).AddSeconds(60)
        while ((Get-Date) -lt $deadline3) {
            $r3 = Invoke-NativeQuiet -FilePath $TsExe -Arguments @('ip', '-4')
            $tsIp = Get-Ipv4 $r3.Output
            if ($tsIp) { break }
            Start-Sleep -Seconds 2
        }
        if (-not $tsIp) { Log ("tailscale authkey sem IP: " + (($up2.Output -split "`n" | Select-Object -Last 3) -join ' | ')) }
    }

    if ($tsIp) {
        $null = Invoke-NativeQuiet -FilePath $TsExe -Arguments @('set', '--hostname=flycode-win')
        $null = Invoke-NativeQuiet -FilePath $TsExe -Arguments @('set', '--auto-update=false')
    }
    Log "Tailscale IP: $tsIp"
} catch { Log "ERRO Tailscale: $_" }

if ($env:GITHUB_ENV) {
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $envLines = "RDP_PASSWORD_STATE=set`n"
    if ($tsIp) { $envLines = "TAILSCALE_IP=$tsIp`n" + $envLines }
    [System.IO.File]::AppendAllText($env:GITHUB_ENV, $envLines, $utf8NoBom)
}
}

# ------------------------------------------------------------------ 4. restaura workspace p/ stage
if ($boolPriv) {
    try {
        Invoke-Robocopy -Src (Join-Path $WorkRoot 'work\Default Project') -Dst (Join-Path $StageRoot 'Default Project')
        Invoke-Robocopy -Src (Join-Path $WorkRoot 'state\opencode\config') -Dst (Join-Path $StageRoot 'config\opencode')
        Invoke-Robocopy -Src (Join-Path $WorkRoot 'state\opencode\share') -Dst (Join-Path $StageRoot 'share\opencode')
        if (Test-Path (Join-Path $WorkRoot 'state\userdata')) {
            Invoke-Robocopy -Src (Join-Path $WorkRoot 'state\userdata') -Dst (Join-Path $StageRoot 'userdata')
            Log 'userdata restaurado p/ stage'
        }
        if (Test-Path (Join-Path $WorkRoot 'state\gitconfig')) { Copy-Item (Join-Path $WorkRoot 'state\gitconfig') (Join-Path $StageRoot 'gitconfig') -Force }
        Log 'stage restaurado'
    } catch { Log "ERRO stage: $_" }
}

# perfis de apps (Chrome, Discord, Rune, OpenCode, WARP) -> release persist-userdata
try {
    $gh = (Get-Command gh.exe -ErrorAction SilentlyContinue | Select-Object -First 1).Source
    if ($gh -and $Pat) {
        $env:GH_TOKEN = $Pat
        $zipDir = Join-Path $FlyRoot 'userdata_dl'
        if (Test-Path $zipDir) { Remove-Item -Recurse -Force -LiteralPath $zipDir -ErrorAction SilentlyContinue }
        New-Item -ItemType Directory -Force -Path $zipDir | Out-Null
        $null = Invoke-NativeQuiet -FilePath $gh -Arguments @('release', 'download', 'persist-userdata', '-R', "$Owner/$PrivRepo", '-p', 'userdata.zip', '-D', $zipDir, '--clobber')
        $zip = Join-Path $zipDir 'userdata.zip'
        if (Test-Path -LiteralPath $zip) {
            $ud = Join-Path $StageRoot 'userdata'
            if (Test-Path -LiteralPath $ud) { Remove-Item -Recurse -Force -LiteralPath $ud -ErrorAction SilentlyContinue }
            Expand-Archive -Path $zip -DestinationPath $ud -Force
            Log 'userdata (apps) restaurado p/ stage'
        } else { Log 'userdata.zip ausente na release persist-userdata' }
    }
} catch { Log "ERRO userdata: $_" }

# tentativa de baixar os snapshots mais novos dos bancos de sessoes (release state-db)
try {
    $gh = (Get-Command gh.exe -ErrorAction SilentlyContinue | Select-Object -First 1).Source
    if ($gh -and $Pat) {
        $env:GH_TOKEN = $Pat
        $dbDl = Join-Path $FlyRoot 'db_snapshot'
        if (Test-Path $dbDl) { Remove-Item -Recurse -Force -LiteralPath $dbDl -ErrorAction SilentlyContinue }
        New-Item -ItemType Directory -Force -Path $dbDl | Out-Null
        $null = Invoke-NativeQuiet -FilePath $gh -Arguments @('release', 'download', 'state-db', '-R', "$Owner/$PrivRepo", '-D', $dbDl, '--clobber')
        $dbDst = Join-Path $StageRoot 'share\opencode'
        New-Item -ItemType Directory -Force -Path $dbDst | Out-Null
        if (Test-Path -LiteralPath (Join-Path $dbDl 'opencode.db')) {
            Copy-Item -LiteralPath (Join-Path $dbDl 'opencode.db') -Destination (Join-Path $dbDst 'opencode.db') -Force
            Log 'banco OpenCode baixado da release state-db'
        }
        $runeMap = @{
            'rune-opencode.sqlite'        = 'rune-opencode'
            'rune-opencode.stable.sqlite' = 'rune-opencode.stable'
        }
        foreach ($asset in $runeMap.Keys) {
            $srcDb = Join-Path $dbDl $asset
            if (Test-Path -LiteralPath $srcDb) {
                $dstDir = Join-Path $StageRoot ('userdata\Rune\' + $runeMap[$asset])
                New-Item -ItemType Directory -Force -Path $dstDir | Out-Null
                Copy-Item -LiteralPath $srcDb -Destination (Join-Path $dstDir 'opencode.sqlite') -Force
                Log "banco Rune baixado: $asset"
            }
        }
    }
} catch { Log "ERRO db snapshot: $_" }

# ------------------------------------------------------------------ 5. instaladores (release persist-assets)
try {
    $gh = (Get-Command gh.exe -ErrorAction SilentlyContinue | Select-Object -First 1).Source
    if ($gh -and $Pat) {
        $env:GH_TOKEN = $Pat
        $instDir = Join-Path $FlyRoot 'installers'
        New-Item -ItemType Directory -Force -Path $instDir | Out-Null
        $null = Invoke-NativeQuiet -FilePath $gh -Arguments @('release', 'download', 'persist-assets', '-R', "$Owner/$PrivRepo", '-D', $instDir, '--clobber')
        Log ("instaladores: " + ((Get-ChildItem $instDir -File -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name) -join ', '))
    }
} catch { Log "ERRO baixar instaladores: $_" }

# ------------------------------------------------------------------ 5a. Kali Linux WSL rootfs (release persist-kali)
try {
    $gh = (Get-Command gh.exe -ErrorAction SilentlyContinue | Select-Object -First 1).Source
    if ($gh -and $Pat) {
        $env:GH_TOKEN = $Pat
        $kaliDl = Join-Path $FlyRoot 'kali-dl'
        New-Item -ItemType Directory -Force -Path $kaliDl | Out-Null
        $zst = Join-Path $kaliDl 'kali-rootfs.tar.zst'
        $tar = Join-Path $kaliDl 'kali-rootfs.tar'
        $null = Invoke-NativeQuiet -FilePath $gh -Arguments @('release', 'download', 'persist-kali', '-R', "$Owner/$PrivRepo", '-p', 'kali-rootfs.tar.zst', '-D', $kaliDl, '--clobber')
        if (Test-Path -LiteralPath $zst) {
            Log ('Kali rootfs baixado (zst): {0:N1} MB' -f ((Get-Item -LiteralPath $zst).Length / 1MB))
            if (-not (Test-Path -LiteralPath $tar)) {
                $zstd = 'C:\tools\zstd\zstd.exe'
                if (-not (Test-Path -LiteralPath $zstd)) { $zstd = Join-Path $FlyRoot 'installers\zstd.exe' }
                if (Test-Path -LiteralPath $zstd) {
                    $zres = Invoke-NativeQuiet -FilePath $zstd -Arguments @('-d', '-f', '--no-progress', $zst, '-o', $tar)
                    $zlog = (($zres.Output -split "`n") + @("rc=$($zres.Code)")) -join "`r`n"
                    Set-Content -Path (Join-Path $FlyRoot 'kali-zstd.log') -Value $zlog -Encoding UTF8
                    if ($zres.Code -eq 0 -and (Test-Path -LiteralPath $tar) -and ((Get-Item -LiteralPath $tar).Length -gt 100MB)) {
                        Log ('Kali rootfs descompactado: {0:N0} MB' -f ((Get-Item -LiteralPath $tar).Length / 1MB))
                        Remove-Item -LiteralPath $zst -Force -ErrorAction SilentlyContinue
                    } else {
                        Log ("falha ao descompactar Kali rootfs rc=" + $zres.Code)
                        Remove-Item -LiteralPath $tar -Force -ErrorAction SilentlyContinue
                    }
                } else { Log 'zstd.exe ausente para descompactar Kali' }
            }
        } else {
            Log 'kali-rootfs.tar.zst ausente na release persist-kali'
        }
    }
} catch { Log "ERRO baixar Kali: $_" }

# ------------------------------------------------------------------ 5a2. VS Code completo (extensoes offline, release persist-vscode)
try {
    $gh = (Get-Command gh.exe -ErrorAction SilentlyContinue | Select-Object -First 1).Source
    if ($gh -and $Pat) {
        $env:GH_TOKEN = $Pat
        $vscDl = Join-Path $FlyRoot 'vscode-dl'
        New-Item -ItemType Directory -Force -Path $vscDl | Out-Null
        $null = Invoke-NativeQuiet -FilePath $gh -Arguments @('release', 'download', 'persist-vscode', '-R', "$Owner/$PrivRepo", '-p', 'vscode-extensions.zip', '-D', $vscDl, '--clobber')
        $vscZip = Join-Path $vscDl 'vscode-extensions.zip'
        if (Test-Path -LiteralPath $vscZip) {
            Log ('VS Code extensoes baixadas: {0:N1} MB' -f ((Get-Item -LiteralPath $vscZip).Length / 1MB))
        } else { Log 'vscode-extensions.zip ausente na release persist-vscode' }
    }
} catch { Log "ERRO baixar VS Code extensoes: $_" }

# ------------------------------------------------------------------ 5b. WARP (MSI machine-wide + config restaurada)
try {
    $warpMsi = Get-ChildItem (Join-Path $FlyRoot 'installers') -Filter 'Cloudflare_WARP*.msi' -File -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($warpMsi) {
        if (-not (Get-Service -Name CloudflareWARP -ErrorAction SilentlyContinue)) {
            Start-Process msiexec.exe -ArgumentList '/i', "`"$($warpMsi.FullName)`"", '/quiet', '/norestart' -Wait
            Log 'Cloudflare WARP instalado'
        }
        if (Get-Service -Name CloudflareWARP -ErrorAction SilentlyContinue) { Stop-Service -Name CloudflareWARP -Force -ErrorAction SilentlyContinue; Start-Sleep -Seconds 2 }
        if (Test-Path (Join-Path $StageRoot 'userdata\Cloudflare')) {
            New-Item -ItemType Directory -Force -Path 'C:\ProgramData\Cloudflare' | Out-Null
            Invoke-Robocopy -Src (Join-Path $StageRoot 'userdata\Cloudflare') -Dst 'C:\ProgramData\Cloudflare'
            Log 'config Cloudflare WARP restaurada'
        }
        if (Get-Service -Name CloudflareWARP -ErrorAction SilentlyContinue) { Start-Service -Name CloudflareWARP -ErrorAction SilentlyContinue }
    } else { Log 'WARP MSI ausente no release persist-assets' }
} catch { Log "ERRO WARP: $_" }

# ------------------------------------------------------------------ 7. setup_user + tarefa de logon
try {
    Copy-Item -LiteralPath (Join-Path $env:GITHUB_WORKSPACE 'persist\setup_user.ps1') -Destination (Join-Path $FlyRoot 'setup_user.ps1') -Force
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "C:\flycode\setup_user.ps1"'
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User "$env:COMPUTERNAME\$User"
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 30) -MultipleInstances IgnoreNew
    Register-ScheduledTask -TaskName 'FlycodeFirstLogon' -Action $action -Trigger $trigger -Settings $settings -User "$env:COMPUTERNAME\$User" -Password $RdpPassword -RunLevel Limited -Force | Out-Null
    Log 'tarefa FlycodeFirstLogon registrada'
} catch { Log "ERRO tarefa logon: $_" }

# ------------------------------------------------------------------ 7b. export automatico do Kali antes do handoff (5h20)
try {
    Copy-Item -LiteralPath (Join-Path $env:GITHUB_WORKSPACE 'persist\export-kali.ps1') -Destination (Join-Path $FlyRoot 'export-kali.ps1') -Force
    if (-not $SelfTest) {
        $saveAt = (Get-Date).AddMinutes(320)
        $actK = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "C:\flycode\export-kali.ps1"'
        $trgK = New-ScheduledTaskTrigger -Once -At $saveAt
        $setK = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 20) -MultipleInstances IgnoreNew
        Register-ScheduledTask -TaskName 'FlycodeSaveKali' -Action $actK -Trigger $trgK -Settings $setK -User "$env:COMPUTERNAME\$User" -Password $RdpPassword -RunLevel Limited -Force | Out-Null
        Log ("tarefa FlycodeSaveKali registrada para " + $saveAt.ToString('HH:mm'))
    }
} catch { Log "ERRO tarefa save kali: $_" }

# ------------------------------------------------------------------ 8. current.txt no repo privado
if ($SelfTest) {
    $u = Get-LocalUser -Name $User -ErrorAction SilentlyContinue
    $stCount = (Get-ChildItem -LiteralPath $StageRoot -Recurse -File -ErrorAction SilentlyContinue | Measure-Object).Count
    $wkCount = if (Test-Path (Join-Path $StageRoot 'Default Project')) { (Get-ChildItem -LiteralPath (Join-Path $StageRoot 'Default Project') -Recurse -File -ErrorAction SilentlyContinue | Measure-Object).Count } else { 0 }
    $tk = Get-ScheduledTask -TaskName 'FlycodeFirstLogon' -ErrorAction SilentlyContinue
    $tsStateOk = Test-Path (Join-Path $WorkRoot 'state\tailscale\server-state.conf')
    $tsRewrite = 'skip'
    if ($tsStateOk) {
        try {
            $tmpState = Join-Path $FlyRoot 'ts-selftest.conf'
            Copy-Item (Join-Path $WorkRoot 'state\tailscale\server-state.conf') $tmpState -Force
            $curSid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
            $pk = Update-TailscaleState -Path $tmpState -NewSid $curSid
            $jj = Get-Content -LiteralPath $tmpState -Raw | ConvertFrom-Json
            $curDec = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String([string]$jj."_current/$curSid"))
            $startDec = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String([string]$jj.'server-mode-start-key'))
            $profDec = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String([string]$jj._profiles)) | ConvertFrom-Json
            $owner = [string](($profDec.PSObject.Properties | Select-Object -First 1).Value.LocalUserID)
            $tsRewrite = "profile=$pk current=$curDec start=$startDec owner=$owner sid=$curSid"
        } catch { $tsRewrite = "erro: $_" }
    }
    Log "SELFTEST RESULT: user=$($u.Name) stageFiles=$stCount workFiles=$wkCount task=$($tk.TaskName) tailscaleStateInRepo=$tsStateOk rdpReg=$((Get-ItemProperty 'HKLM:\System\CurrentControlSet\Control\Terminal Server').fDenyTSConnections)"
    Log "SELFTEST TSSTATE: $tsRewrite"
    exit 0
}
if ($boolPriv) {
    try {
        $now = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        $txt = @"
updated_utc: $now
run_id: $RunId
run_url: https://github.com/$Owner/$PublicRepo/actions/runs/$RunId
tailscale_ip: $tsIp
tailscale_hostname: flycode-win
rdp: ${tsIp}:3389
username: $User
password: $RdpPassword
"@
        Set-Content -LiteralPath (Join-Path $WorkRoot 'state\current.txt') -Value $txt -Encoding UTF8
        $null = Invoke-NativeQuiet -FilePath 'git' -Arguments @('-C', $WorkRoot, 'add', 'state/current.txt')
        $null = Invoke-NativeQuiet -FilePath 'git' -Arguments @('-C', $WorkRoot, 'commit', '-m', "state: current $now (run $RunId)")
        $pushed = $false
        for ($i = 1; $i -le 6; $i++) {
            $null = Invoke-NativeQuiet -FilePath 'git' -Arguments @('-C', $WorkRoot, 'pull', '--rebase', '--autostash')
            $pr = Invoke-NativeQuiet -FilePath 'git' -Arguments @('-C', $WorkRoot, 'push', 'origin', 'HEAD:main')
            if ($pr.Code -eq 0) { $pushed = $true; Log 'current.txt publicado'; break }
            $msg = (($pr.Output -split "`n" | Where-Object { $_ -match '\S' } | Select-Object -Last 3) -join ' | ')
            Log ("push current.txt falhou tentativa $i rc=$($pr.Code): $msg")
            Start-Sleep -Seconds 4
        }
        if (-not $pushed) { Log 'ERRO current.txt: push falhou apos tentativas' }
    } catch { Log "ERRO current.txt: $_" }
}

Log 'bootstrap concluido'
