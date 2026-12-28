# Farol

**English** · [Português](README.pt-BR.md)

GitLab notifications on Windows, with no email and no webhooks: toasts, a tray icon and a panel.
It only needs a **read-only** personal token (`read_api`), and no Maintainer permission.

*Farol* is Portuguese for lighthouse. The app's interface is currently in Portuguese only.

![Farol panel with pending items and pipelines](docs/painel.png)

The lighthouse light shows the state:

![Icons: all good, running, failed and offline](docs/estados.png)

With nothing pending:

![Panel with nothing pending](docs/sem-pendencias.png)

<sub>Screenshots use fictitious data.</sub>

## What it notifies
- Your MR or branch pipeline failed, recovered or is running (with progress bar and estimate), including the **deploy** pipeline after your MR is merged.
- MRs waiting for your review, comments, approvals and **requested changes** on your MRs (including open threads).
- To-Dos and issues assigned to you. Per-project tabs in the panel, dismiss, search, snooze for 1 h or 3 h.

## Requirements
- Windows 10/11 and PowerShell 7 (`winget install Microsoft.PowerShell`).
- A GitLab token with the **read_api** scope: GitLab > Preferences > Access tokens.

## Download
[Download the zip](https://github.com/isabela-lima/farol/archive/refs/heads/main.zip) (no account needed).

## Install
1. Extract the folder somewhere permanent (e.g. `C:\Users\<you>\farol`). Do not delete it afterwards.
2. In PowerShell 7, inside the folder:
   ```powershell
   pwsh -ExecutionPolicy Bypass -File .\instalar.ps1
   ```
   It installs BurntToast, asks for your GitLab address (saved to `config.json`) and token (hidden input, stored only as a user environment variable), validates it and creates a scheduled task that starts with Windows.
3. The icon shows up in the tray. Click it to open the panel; right-click for the menu.

## Install with an AI agent
Ask your agent (Claude Code, for example): "Install Farol from https://github.com/isabela-lima/farol on my Windows machine following AGENTS.md. Do not ask for my token."

## Settings (optional)
Create `config.json` next to the script with only what you want to change:
```json
{ "Intervalo": 90, "ProjetosIgnorar": [123], "Apelidos": { "456": "my API" }, "SucessoSempre": true }
```
`Intervalo` is the refresh interval in seconds, `ProjetosIgnorar` lists project IDs to skip, `Apelidos` sets short tab names and `SucessoSempre` notifies every successful pipeline.

Restart with `Stop-ScheduledTask 'GitLab Notify'; Start-ScheduledTask 'GitLab Notify'`.

## Troubleshooting
- Nothing shows up: check `gitlab-notify.log` (icon menu > Abrir log).
- Projects are discovered from your activity in the last 7 days; to force one, use `ProjetosExtras` in `config.json`.
- Test the toasts: `pwsh -File .\gitlab-notify.ps1 -Teste`.

## Uninstall
`pwsh -File .\desinstalar.ps1`. To also remove `GITLAB_TOKEN`, add `-RemoverToken` and revoke the token in GitLab.

## Contributing
See [CONTRIBUTING.md](CONTRIBUTING.md).

## License
MIT. See [LICENSE](LICENSE).
