# Remove a tarefa agendada. Os arquivos da pasta ficam (apague a pasta se quiser).
# -RemoverToken: apaga também a variável GITLAB_TOKEN do usuário (outras ferramentas podem usá-la).
param([switch]$RemoverToken)
Stop-ScheduledTask -TaskName 'GitLab Notify' -ErrorAction SilentlyContinue
Unregister-ScheduledTask -TaskName 'GitLab Notify' -Confirm:$false -ErrorAction SilentlyContinue
Get-Process cmd, pwsh -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -match ('gitlab-notify\.ps1|' + [regex]::Escape((Join-Path $PSScriptRoot 'iniciar.cmd'))) } | Stop-Process -Force -ErrorAction SilentlyContinue
if ($RemoverToken) { [Environment]::SetEnvironmentVariable('GITLAB_TOKEN', $null, 'User') }
Write-Host 'Removido.'
if ($RemoverToken) { Write-Host 'Revogue também o token no GitLab (Preferências > Tokens de acesso).' } else { Write-Host 'GITLAB_TOKEN mantido. Para apagar: .\desinstalar.ps1 -RemoverToken' }
