# Instala o Farol: BurntToast (toasts), token do GitLab e tarefa agendada que inicia com o Windows.
# Rode no PowerShell 7:  pwsh -ExecutionPolicy Bypass -File .\instalar.ps1
$ErrorActionPreference = 'Stop'
if ($PSVersionTable.PSVersion.Major -lt 7) { Write-Host 'Precisa do PowerShell 7 (pwsh). Instale com: winget install Microsoft.PowerShell'; exit 1 }
$dir = $PSScriptRoot

# 1) BurntToast
if (-not (Get-Module -ListAvailable BurntToast)) {
  Write-Host 'Instalando o módulo BurntToast (usuário atual)...'
  Install-Module BurntToast -Scope CurrentUser -Force -AllowClobber
}

# 2) Token (variável de ambiente do usuário; nada é gravado em arquivo)
$arqCfg = Join-Path $dir 'config.json'
$conf = @{}; if (Test-Path $arqCfg) { $conf = Get-Content $arqCfg -Raw | ConvertFrom-Json -AsHashtable }
$gitlab = if ($env:GITLAB_URL) { $env:GITLAB_URL } elseif ($conf.Base) { $conf.Base -replace '/api/v4/?$', '' } else { Read-Host 'Endereço do seu GitLab (ex.: https://gitlab.suaempresa.com)' }
$gitlab = $gitlab.Trim().TrimEnd('/')
if ($gitlab -notmatch '^https://') { Write-Host 'Informe o endereço começando com https://'; exit 1 }
$conf.Base = "$gitlab/api/v4"; $conf | ConvertTo-Json | Set-Content $arqCfg -Encoding UTF8
$tokenNovo = -not [Environment]::GetEnvironmentVariable('GITLAB_TOKEN', 'User')
if ($tokenNovo) {
  Write-Host "`nCrie um token pessoal em: $gitlab/-/user_settings/personal_access_tokens"
  Write-Host 'Escopo necessário: read_api (somente leitura). Cole abaixo (a digitação fica oculta):'
  $sec = Read-Host 'Token' -AsSecureString
  $tok = [Runtime.InteropServices.Marshal]::PtrToStringBSTR([Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec))
  if (-not $tok) { Write-Host 'Token vazio. Abortado.'; exit 1 }
  [Environment]::SetEnvironmentVariable('GITLAB_TOKEN', $tok, 'User'); $env:GITLAB_TOKEN = $tok
}
$env:GITLAB_TOKEN = [Environment]::GetEnvironmentVariable('GITLAB_TOKEN', 'User')
try { $u = Invoke-RestMethod "$gitlab/api/v4/user" -Headers @{ 'PRIVATE-TOKEN' = $env:GITLAB_TOKEN } -TimeoutSec 20; Write-Host "Token ok. Usuário: $($u.username)" }
catch {
  Write-Host "Token inválido ou GitLab inacessível: $($_.Exception.Message)"
  # só descarta o token digitado agora e recusado pelo GitLab; falha de rede ou token que já existia não apaga nada
  if ($tokenNovo -and [int]$_.Exception.Response.StatusCode -eq 401) { [Environment]::SetEnvironmentVariable('GITLAB_TOKEN', $null, 'User') }
  exit 1
}

# arquivos vindos de zip baixado ficam marcados como "da internet" e seriam bloqueados
Get-ChildItem $dir -File | Where-Object Extension -in '.ps1', '.cmd' | Unblock-File

# 3) Tarefa agendada (inicia ao entrar no Windows)
$pwsh = (Get-Command pwsh).Source
# conhost --headless: sem janela que possa ser fechada; iniciar.cmd reabre o app se ele cair
$acao = New-ScheduledTaskAction -Execute "$env:SystemRoot\System32\conhost.exe" -Argument "--headless cmd.exe /c call `"$(Join-Path $dir 'iniciar.cmd')`" `"$pwsh`""
$gatilho = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
$cfg = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
Register-ScheduledTask -TaskName 'GitLab Notify' -Action $acao -Trigger $gatilho -Settings $cfg -Force | Out-Null
Start-ScheduledTask -TaskName 'GitLab Notify'
Write-Host "`nPronto. O farol aparece na bandeja (perto do relógio) em alguns segundos."
Write-Host 'Clique no ícone para abrir o painel; botão direito para o menu.'
