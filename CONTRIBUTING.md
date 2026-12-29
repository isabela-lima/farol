# Contributing

Issues and pull requests are welcome, in English or Portuguese.

## Setup
You need Windows 10/11, PowerShell 7, the BurntToast module and a GitLab personal token with the `read_api` scope.
Set `GITLAB_URL` and `GITLAB_TOKEN` in your environment to run the app from the source folder.

## Providers
Everything that knows the GitLab API lives in `provedores/gitlab.ps1`. The app only calls its `P-*` functions.
A new service implements the same functions and returns the same fields; the contract is at the top of that file.

GitHub (`provedores/github.ps1`) is experimental. It is read-only and needs a fine-grained token with read access to Metadata, Pull requests, Actions, Issues and Contents. There are no notifications or mentions, and unresolved threads are not counted.
To try a provider without the tray (PowerShell 7 on any OS): `pwsh -File ./testar-provedor.ps1 -Servico github`.
To use it in the app, set `"Servico": "github"` in `config.json` and define `GITHUB_TOKEN`.

## Before opening a pull request
- Keep it small: one fix or feature per pull request.
- Run `pwsh -File .\gitlab-notify.ps1 -Once`. It must end with `erro=''`.
- For notification changes, run `pwsh -File .\gitlab-notify.ps1 -Teste`.
- Say what you tested and what you did not.
- CI checks syntax and PSScriptAnalyzer errors.

## Rules
- The app only reads from the GitLab API. Do not add calls that write.
- Never commit tokens, `config.json`, logs, internal addresses or names of people and projects.
- PowerShell variable names are case-insensitive: `$S` and `$s` are the same variable.
- Commit messages follow [Conventional Commits](https://www.conventionalcommits.org/).
