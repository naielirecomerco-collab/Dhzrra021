#requires -Version 5.1
<#
  export-kali.ps1 - exporta o Kali Linux do WSL (rootfs completo com as ferramentas
  instaladas) e publica na release persist-kali do repo privado Rinzler021.
  Roda como Skyro (task FlycodeSaveKali agendada perto do handoff).
#>
$ErrorActionPreference = 'Continue'
$Root = 'C:\flycode'
$LogFile = Join-Path $Root 'export-kali.log'
$Owner = 'naielirecomerco-collab'
$PrivRepo = 'Rinzler021'
$KaliName = 'kali-linux'

function Log([string]$m) {
    $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m
    try { Add-Content -Path $LogFile -Value $line -Encoding UTF8 } catch {}
    Write-Output $line
}

if (-not (Test-Path -LiteralPath $Root)) { New-Item -ItemType Directory -Force -Path $Root | Out-Null }

$mutex = New-Object System.Threading.Mutex($false, 'Global\FlycodeKaliExport')
$has = $false
try {
    $has = $mutex.WaitOne(5000)
    if (-not $has) { Log 'outra exportacao do Kali em andamento'; exit 0 }

    $patFile = Join-Path $Root 'gh_pat.txt'
    if (-not (Test-Path -LiteralPath $patFile)) { Log 'gh_pat.txt ausente'; exit 1 }
    $tok = (Get-Content -LiteralPath $patFile -Raw).Trim()
    if (-not $tok) { Log 'token vazio'; exit 1 }
    $env:GH_TOKEN = $tok
    $gh = 'C:\Program Files\GitHub CLI\gh.exe'
    if (-not (Test-Path -LiteralPath $gh)) { Log 'gh.exe ausente'; exit 1 }

    $hasKali = $false
    foreach ($k in (Get-ChildItem 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss' -ErrorAction SilentlyContinue)) {
        $kp = Get-ItemProperty $k.PSPath -ErrorAction SilentlyContinue
        if ($kp -and $kp.DistributionName -eq $KaliName) { $hasKali = $true }
    }
    if (-not $hasKali) { Log 'Kali Linux nao registrado neste usuario'; exit 0 }

    $outDir = Join-Path $Root 'kali-export'
    New-Item -ItemType Directory -Force -Path $outDir | Out-Null
    $tar = Join-Path $outDir 'kali.tar'
    $zst = Join-Path $outDir 'kali-rootfs.tar.zst'
    Remove-Item -LiteralPath $tar, $zst -Force -ErrorAction SilentlyContinue

    Log 'exportando WSL kali-linux (pode levar 1-2 min)...'
    & wsl.exe --export $KaliName $tar *> (Join-Path $Root 'kali-export-wsl.log')
    if (-not (Test-Path -LiteralPath $tar) -or ((Get-Item -LiteralPath $tar -ErrorAction SilentlyContinue).Length -lt 1024)) {
        Log 'export com distro ativa falhou; terminando Kali e tentando novamente'
        & wsl.exe --terminate $KaliName 2>$null | Out-Null
        Start-Sleep -Seconds 2
        & wsl.exe --export $KaliName $tar *> (Join-Path $Root 'kali-export-wsl.log')
    }
    if (-not (Test-Path -LiteralPath $tar)) { Log 'wsl --export falhou'; exit 1 }
    $tarMb = (Get-Item -LiteralPath $tar).Length / 1MB
    Log ('tar exportado: {0:N0} MB' -f $tarMb)

    Log 'comprimindo (zstd -8 multi-thread)...'
    $zstd = 'C:\tools\zstd\zstd.exe'
    if (-not (Test-Path -LiteralPath $zstd)) { $zstd = 'C:\flycode\installers\zstd.exe' }
    if (-not (Test-Path -LiteralPath $zstd)) { Log 'zstd.exe ausente'; exit 1 }
    & $zstd -T0 -8 -f $tar -o $zst 2>&1 | Out-File (Join-Path $Root 'kali-zstd-export.log') -Encoding utf8
    if (-not (Test-Path -LiteralPath $zst) -or (Get-Item -LiteralPath $zst).Length -lt 1024) { Log 'zstd falhou'; exit 1 }
    $zstMb = (Get-Item -LiteralPath $zst).Length / 1MB
    Log ('zstd pronto: {0:N1} MB' -f $zstMb)
    Remove-Item -LiteralPath $tar -Force -ErrorAction SilentlyContinue

    if ($zstMb -gt 1900) { Log ("AVISO: imagem {0:N1} MB acima do limite de 2GB do release" -f $zstMb) }

    & $gh release view 'persist-kali' -R "$Owner/$PrivRepo" 2>$null | Out-Null
    if ($LASTEXITCODE -ne 0) {
        & $gh release create 'persist-kali' -R "$Owner/$PrivRepo" -t 'persist-kali' -n 'Kali Linux WSL rootfs com ferramentas' 2>$null | Out-Null
        Start-Sleep -Seconds 2
    }
    Log 'enviando para a release persist-kali...'
    & $gh release upload 'persist-kali' $zst -R "$Owner/$PrivRepo" --clobber 2>$null | Out-Null
    if ($LASTEXITCODE -eq 0) {
        Log ('upload ok: kali-rootfs.tar.zst ({0:N1} MB)' -f $zstMb)
        Remove-Item -LiteralPath $zst -Force -ErrorAction SilentlyContinue
    } else {
        Log ('upload falhou rc=' + $LASTEXITCODE)
    }
} catch {
    Log ('ERRO export kali: ' + $_.Exception.Message)
} finally {
    if ($has) { try { $mutex.ReleaseMutex() } catch {} }
}
