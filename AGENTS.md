# Instruções para agentes de IA

Farol: avisos do GitLab na bandeja do Windows (PowerShell 7 + WinForms + BurntToast).

## Arquivos
- `gitlab-notify.ps1`: o app (busca no GitLab em segundo plano, ícone na bandeja, painel e toasts).
- `provedores/gitlab.ps1`: o único lugar que conhece a API do GitLab; o app só chama as funções `P-*` (contrato no topo do arquivo).
- `iniciar.cmd`: usado pela tarefa agendada; abre o app sem janela e reabre em 1 min se ele cair (código 0 = `Sair`, 2 = falta configuração).
- `instalar.ps1`: instala o BurntToast, grava o endereço em `config.json`, pede o token e cria a tarefa agendada `GitLab Notify`.
- `desinstalar.ps1`: remove a tarefa; com `-RemoverToken`, também o token.

## Como instalar para a pessoa
1. Leia os três scripts e explique em poucas linhas o que eles mudam na máquina: módulo PowerShell, variável de ambiente do usuário, tarefa agendada no logon.
2. Confira os requisitos: Windows 10/11 e `pwsh` 7. Se faltar, sugira `winget install Microsoft.PowerShell`.
3. Deixe a pasta em um local fixo no perfil do usuário. A tarefa agendada aponta para ela.
4. Peça que a própria pessoa rode, em um terminal dela:
   `pwsh -ExecutionPolicy Bypass -File .\instalar.ps1`
   O script é interativo: pergunta o endereço do GitLab e o token.
5. Depois, confira `Get-ScheduledTask 'GitLab Notify'` e o final de `gitlab-notify.log`.

## Token
- Não peça, leia, exiba nem grave o token. Ele é digitado direto no `instalar.ps1`.
- O escopo é apenas `read_api`.
- Não imprima `$env:GITLAB_TOKEN` em comandos ou logs.

## Ao alterar o código
- Verifique a sintaxe: `[void][scriptblock]::Create((Get-Content .\gitlab-notify.ps1 -Raw))`.
- Teste sem interface: `pwsh -File .\gitlab-notify.ps1 -Once` (deve terminar com `erro=''`). Teste de toasts: `-Teste`.
- PowerShell não diferencia maiúsculas em nomes de variáveis: `$S` e `$s` são a mesma. Isso já quebrou o painel.
- Só leitura na API do GitLab: não adicione chamadas que escrevam.
- Não versione `config.json`, logs, tokens, endereços internos ou nomes de pessoas e projetos.
