# Remove a tarefa agendada e o token do usuário. Os arquivos da pasta ficam (apague a pasta se quiser).
Stop-ScheduledTask -TaskName 'GitLab Notify' -ErrorAction SilentlyContinue
Unregister-ScheduledTask -TaskName 'GitLab Notify' -Confirm:$false -ErrorAction SilentlyContinue
Get-Process pwsh -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -match 'gitlab-notify' } | Stop-Process -Force -ErrorAction SilentlyContinue
[Environment]::SetEnvironmentVariable('GITLAB_TOKEN', $null, 'User')
Write-Host 'Removido. Revogue também o token no GitLab (Preferências > Tokens de acesso).'
