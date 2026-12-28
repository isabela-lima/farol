# Farol

[English](README.md) · **Português**

Avisos do GitLab no Windows, sem e-mail e sem webhook: toast + ícone na bandeja + painel.
Funciona só com um token pessoal de **leitura** (`read_api`); não precisa de permissão de Maintainer.

![Painel do Farol com pendências e pipelines](docs/painel.png)

A luz do farol mostra o estado:

![Ícones: em dia, rodando, falhou e sem conexão](docs/estados.png)

Sem nada pendente:

![Painel sem pendências](docs/sem-pendencias.png)

<sub>Imagens com dados fictícios.</sub>

## O que avisa
- Pipeline do seu MR / branch falhou, recuperou ou rodando (com barra de progresso e estimativa), incluindo o pipeline de **deploy** depois do merge do seu MR.
- MRs que pedem seu review, comentários, aprovações e **alterações pedidas** nos seus MRs (inclui threads abertas).
- To-Dos e issues atribuídas a você. Abas por projeto no painel, "Dispensar", busca, silenciar 1 h/3 h.

## Requisitos
- Windows 10/11 e PowerShell 7 (`winget install Microsoft.PowerShell`).
- Token do GitLab com escopo **read_api**: GitLab > Preferências > Tokens de acesso pessoal.

## Baixar
[Baixar o zip](https://github.com/isabela-lima/farol/archive/refs/heads/main.zip) (não precisa de conta).

## Instalar
1. Extraia a pasta onde ela possa ficar (ex.: `C:\Users\<você>\gitlab-notify`). Não apague depois.
2. No PowerShell 7, dentro da pasta:
   ```powershell
   pwsh -ExecutionPolicy Bypass -File .\instalar.ps1
   ```
   Ele instala o BurntToast, pergunta o endereço do GitLab, pede o token (digitação oculta, guardado só como variável de ambiente do seu usuário), valida e cria a tarefa que inicia com o Windows.
3. O ícone aparece na bandeja. Clique para abrir o painel; botão direito para o menu.

O instalador pergunta o endereço do seu GitLab e guarda em `config.json`.

## Instalar com um agente de IA
Peça ao seu agente (Claude Code, por exemplo): "Instale o Farol de https://github.com/isabela-lima/farol no meu Windows seguindo o AGENTS.md. Não peça meu token."

## Ajustes (opcional)
Crie `config.json` ao lado do script com só o que quiser mudar:
```json
{ "Intervalo": 90, "ProjetosIgnorar": [123], "Apelidos": { "456": "minha API" }, "SucessoSempre": true }
```
Reinicie: `Stop-ScheduledTask 'GitLab Notify'; Start-ScheduledTask 'GitLab Notify'`.

## Problemas
- Nada aparece: veja `gitlab-notify.log` (menu do ícone > Abrir log).
- Projetos são descobertos pela sua atividade dos últimos 7 dias; para forçar um, use `ProjetosExtras` no `config.json`.
- Teste de toasts: `pwsh -File .\gitlab-notify.ps1 -Teste`.

## Remover
`pwsh -File .\desinstalar.ps1`. Para apagar também o `GITLAB_TOKEN`, use `-RemoverToken` e revogue o token no GitLab.

## Licença
MIT. Veja [LICENSE](LICENSE).
