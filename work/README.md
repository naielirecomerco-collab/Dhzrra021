# work/

Salve aqui os arquivos que você quer preservar entre sessões.
No runner, esta pasta fica em `D:\a\Dhzrra021\Dhzrra021\work\`.

O `persist/autosave.ps1` (iniciado pelo workflow) faz `git add -A`, commit e push
para `main` a cada 300 s. Na próxima sessão é só rodar o workflow de novo — o
`actions/checkout` traz tudo de volta.

> Atenção: este repositório é **público**. Não coloque senhas, tokens,
> `TAILSCALE_AUTH_KEY` nem dados pessoais aqui. Para estado privado, use o
> repositório privado `Rinzler021` ou torne este privado (consome minutos de
> Actions).
