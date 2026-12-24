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
    if (Get-Service -Name TermService -ErrorAction SilentlyContinue) { Restart-Service -Name TermService -Force }
    Log 'RDP configurado'
} catch { Log "ERRO RDP: $_" }

# ------------------------------------------------------------------ 3. clone privado
$boolPriv = $false
try {
    if (-not $Pat) { throw 'GH_PAT vazio' }
    $b64 = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes("x-access-token:$Pat"))
    if (Test-Path -LiteralPath $WorkRoot) { Remove-Item -Recurse -Force -LiteralPath $WorkRoot -ErrorAction SilentlyContinue }
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $WorkRoot) | Out-Null
    & git -c "http.https://github.com/.extraheader=AUTHORIZATION: basic $b64" clone --quiet "https://github.com/$Owner/$PrivRepo.git" $WorkRoot 2>&1 | Out-File (Join-Path $FlyRoot 'clone.log') -Encoding utf8
    if (-not (Test-Path (Join-Path $WorkRoot '.git'))) { throw 'clone nao criou .git' }
    & git -C $WorkRoot config 'http.https://github.com/.extraheader' "AUTHORIZATION: basic $b64"
    & git -C $WorkRoot config user.email 'autosync@local'
    & git -C $WorkRoot config user.name 'autosync'
    $boolPriv = $true
    Log "repo privado clonado em $WorkRoot"
    [void][System.IO.File]::WriteAllText((Join-Path $FlyRoot 'gh_pat.txt'), $Pat)
} catch { Log "ERRO clone privado: $_" }

# ------------------------------------------------------------------ 4. restaura workspace p/ stage
if ($boolPriv) {
    try {
        Invoke-Robocopy -Src (Join-Path $WorkRoot 'work\Default Project') -Dst (Join-Path $StageRoot 'Default Project')
        Invoke-Robocopy -Src (Join-Path $WorkRoot 'state\opencode\config') -Dst (Join-Path $StageRoot 'config\opencode')
        Invoke-Robocopy -Src (Join-Path $WorkRoot 'state\opencode\share') -Dst (Join-Path $StageRoot 'share\opencode')
        if (Test-Path (Join-Path $WorkRoot 'state\gitconfig')) { Copy-Item (Join-Path $WorkRoot 'state\gitconfig') (Join-Path $StageRoot 'gitconfig') -Force }
        Log 'stage restaurado'
    } catch { Log "ERRO stage: $_" }
}

# tentativa de baixar o snapshot mais novo do banco de sessoes (release state-db)
try {
    $gh = (Get-Command gh.exe -ErrorAction SilentlyContinue | Select-Object -First 1).Source
    if ($gh -and $Pat) {
        $env:GH_TOKEN = $Pat
        $dbDst = Join-Path $StageRoot 'share\opencode'
        New-Item -ItemType Directory -Force -Path $dbDst | Out-Null
        & $gh release download 'state-db' -R "$Owner/$PrivRepo" -p 'opencode.db' -D $dbDst --clobber 2>$null | Out-Null
        if (Test-Path (Join-Path $dbDst 'opencode.db')) { Log 'banco de sessoes baixado da release state-db' }
    }
} catch { Log "ERRO db snapshot: $_" }

# ------------------------------------------------------------------ 5. instaladores (release persist-assets)
try {
    $gh = (Get-Command gh.exe -ErrorAction SilentlyContinue | Select-Object -First 1).Source
    if ($gh -and $Pat) {
        $env:GH_TOKEN = $Pat
        $instDir = Join-Path $FlyRoot 'installers'
        New-Item -ItemType Directory -Force -Path $instDir | Out-Null
        & $gh release download 'persist-assets' -R "$Owner/$PrivRepo" -D $instDir --clobber 2>$null | Out-Null
        Log ("instaladores: " + ((Get-ChildItem $instDir -File -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name) -join ', '))
    }
} catch { Log "ERRO baixar instaladores: $_" }

# ------------------------------------------------------------------ 6. Tailscale (restaura identidade)
$tsIp = ''
if ($SelfTest) { Log 'SELFTEST: Tailscale pulado (nao mexe na identidade do no ativo)' } else {
try {
    if (-not (Test-Path $TsExe)) {
        $msi = Join-Path $env:TEMP 'tailscale.msi'
        Invoke-WebRequest -Uri $TsUrl -OutFile $msi -UseBasicParsing
        Start-Process msiexec.exe -ArgumentList '/i', "`"$msi`"", '/quiet', '/norestart' -Wait
        Remove-Item -Force $msi -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 5
    }
    Stop-Service -Name Tailscale -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 2

    $stagedState = Join-Path $WorkRoot 'state\tailscale\server-state.conf'
    if (Test-Path -LiteralPath $stagedState) {
        New-Item -ItemType Directory -Force -Path 'C:\ProgramData\Tailscale' | Out-Null
        Copy-Item -LiteralPath $stagedState -Destination $TsStateFile -Force
        if (Test-Path (Join-Path $WorkRoot 'state\tailscale\files')) {
            Invoke-Robocopy -Src (Join-Path $WorkRoot 'state\tailscale\files') -Dst 'C:\ProgramData\Tailscale\files'
        }
        Log 'identidade Tailscale restaurada'
    } else {
        Log 'sem state do Tailscale no repo; tentando authkey'
    }

    Start-Service -Name Tailscale -ErrorAction Stop
    Start-Sleep -Seconds 5

    # sobe com a identidade restaurada (sem authkey) e normaliza o hostname
    & $TsExe up 2>&1 | Out-File (Join-Path $FlyRoot 'tailscale-up.log') -Encoding utf8
    & $TsExe set --hostname=flycode-win 2>$null | Out-Null
    & $TsExe set --auto-update=false 2>$null | Out-Null

    for ($i = 0; $i -lt 18; $i++) {
        $ip = (& $TsExe ip -4 2>$null | Select-Object -First 1)
        if ($ip -and ($ip -match '^\d+\.\d+\.\d+\.\d+$')) { $tsIp = $ip.Trim(); break }
        Start-Sleep -Seconds 5
    }

    if (-not $tsIp -and $TsAuthKey) {
        Log 'state nao conectou; tentando authkey do secret'
        & $TsExe up "--authkey=$TsAuthKey" '--hostname=flycode-win' 2>&1 | Out-File (Join-Path $FlyRoot 'tailscale-up-authkey.log') -Encoding utf8
        for ($i = 0; $i -lt 12; $i++) {
            $ip = (& $TsExe ip -4 2>$null | Select-Object -First 1)
            if ($ip -and ($ip -match '^\d+\.\d+\.\d+\.\d+$')) { $tsIp = $ip.Trim(); break }
            Start-Sleep -Seconds 5
        }
    }
    Log "Tailscale IP: $tsIp"
} catch { Log "ERRO Tailscale: $_" }

if ($tsIp) { "TAILSCALE_IP=$tsIp" | Out-File $env:GITHUB_ENV -Append -Encoding utf8 }
"RDP_PASSWORD_STATE=set" | Out-File $env:GITHUB_ENV -Append -Encoding utf8
}

# ------------------------------------------------------------------ 7. setup_user + tarefa de logon
try {
    Copy-Item -LiteralPath (Join-Path $env:GITHUB_WORKSPACE 'persist\setup_user.ps1') -Destination (Join-Path $FlyRoot 'setup_user.ps1') -Force
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "C:\flycode\setup_user.ps1"'
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User "$env:COMPUTERNAME\$User"
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 30) -MultipleInstances IgnoreNew
    Register-ScheduledTask -TaskName 'FlycodeFirstLogon' -Action $action -Trigger $trigger -Settings $settings -User "$env:COMPUTERNAME\$User" -Password $RdpPassword -RunLevel Limited -Force | Out-Null
    Log 'tarefa FlycodeFirstLogon registrada'
} catch { Log "ERRO tarefa logon: $_" }

# ------------------------------------------------------------------ 8. current.txt no repo privado
if ($SelfTest) {
    $u = Get-LocalUser -Name $User -ErrorAction SilentlyContinue
    $stCount = (Get-ChildItem -LiteralPath $StageRoot -Recurse -File -ErrorAction SilentlyContinue | Measure-Object).Count
    $wkCount = if (Test-Path (Join-Path $StageRoot 'Default Project')) { (Get-ChildItem -LiteralPath (Join-Path $StageRoot 'Default Project') -Recurse -File -ErrorAction SilentlyContinue | Measure-Object).Count } else { 0 }
    $tk = Get-ScheduledTask -TaskName 'FlycodeFirstLogon' -ErrorAction SilentlyContinue
    $tsStateOk = Test-Path (Join-Path $WorkRoot 'state\tailscale\server-state.conf')
    Log "SELFTEST RESULT: user=$($u.Name) stageFiles=$stCount workFiles=$wkCount task=$($tk.TaskName) tailscaleStateInRepo=$tsStateOk rdpReg=$((Get-ItemProperty 'HKLM:\System\CurrentControlSet\Control\Terminal Server').fDenyTSConnections)"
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
        & git -C $WorkRoot add state/current.txt 2>$null | Out-Null
        & git -C $WorkRoot commit -m "state: current $now (run $RunId)" 2>$null | Out-Null
        for ($i = 1; $i -le 4; $i++) {
            & git -C $WorkRoot pull --rebase --autostash 2>$null | Out-Null
            & git -C $WorkRoot push origin HEAD:main 2>&1 | Out-Null
            if ($LASTEXITCODE -eq 0) { Log 'current.txt publicado'; break }
            Start-Sleep -Seconds 5
        }
    } catch { Log "ERRO current.txt: $_" }
}

Log 'bootstrap concluido'
