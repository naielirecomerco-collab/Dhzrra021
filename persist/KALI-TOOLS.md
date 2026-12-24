# VS Code + Kali Linux (WSL) no Flycode

## Abrir
- Atalho na Area de Trabalho: `Kali Linux` (roda `wsl -d kali-linux`, usuario root).
- Atalho `Visual Studio Code`.
- Atalho `Salvar Kali` (ou `powershell -File C:\flycode\export-kali.ps1`) forca o snapshot
  do Kali na release `persist-kali` do repo privado.

## VS Code
- Instalado por usuario em `%LOCALAPPDATA%\Programs\Microsoft VS Code` (instalador
  completo no release `persist-assets`).
- Conjunto completo de extensoes (Python, Pylance, Debugpy, Python Envs, C/C++,
  PowerShell, Remote - WSL, Remote - SSH, Remote Explorer) empacotado em
  `persist-vscode/vscode-extensions.zip` (~734 MB descompactado) e extraido
  offline no primeiro logon para `%USERPROFILE%\.vscode\extensions`.
- Perfil (settings/keybindings/snippets/workspaceStorage) vai para o `userdata.zip`
  a cada ciclo de snapshot e e restaurado em `%APPDATA%\Code`.

## Kali Linux (rootfs persistido)
Ferramentas instaladas no rootfs:

- Recon: `nmap`, `masscan`, `dnsrecon`, `dnsutils`, `whois`, `whatweb`, `wafw00f`,
  `enum4linux`, `smbclient`, `ldap-utils`, `socat`, `netcat`.
- Web: `sqlmap`, `gobuster`, `ffuf`, `dirb`, `nikto`, `feroxbuster`, `burpsuite`.
- Senhas: `hydra`, `john`, `hashcat`, `medusa`.
- Wireless/rede: `aircrack-ng`, `wireshark`, `tshark`, `tcpdump`.
- Exploit/AD: `metasploit-framework` (`msfconsole`/`msfvenom`), `exploitdb`
  (`searchsploit`), `impacket-scripts`, `netexec` (`nxc`), `responder`.
- RE/debug: `radare2`, `gdb`, `binwalk`.

## Persistencia
- Snapshot completo do Kali: `kali-rootfs.tar.zst` na release `persist-kali`.
- No boot de cada runner novo o bootstrap baixa/descomprime e o `setup_user` importa
  no WSL como `kali-linux` (root, `/etc/wsl.conf` com hostname `kali`).
- Task `FlycodeSaveKali` roda como Skyro ~5h20 apos o inicio do job, atualizando o
  snapshot antes do handoff automatico.
