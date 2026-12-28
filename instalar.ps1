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
function Ler-Token {
  $sec = Read-Host 'Token' -AsSecureString
  [Runtime.InteropServices.Marshal]::PtrToStringBSTR([Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec))
}
function Testar-Token($t) { Invoke-RestMethod "$gitlab/api/v4/user" -Headers @{ 'PRIVATE-TOKEN' = $t } -TimeoutSec 20 }
function Salvar-Token($t) { if ($t -ne $salvo) { [Environment]::SetEnvironmentVariable('GITLAB_TOKEN', $t, 'User') }; $env:GITLAB_TOKEN = $t }
function Recusado($erro) { [int]$erro.Exception.Response.StatusCode -eq 401 }
$comoCriar = "Crie um token pessoal em: $gitlab/-/user_settings/personal_access_tokens`nEscopo necessário: read_api (somente leitura). Cole abaixo (a digitação fica oculta):"

$salvo = [Environment]::GetEnvironmentVariable('GITLAB_TOKEN', 'User')
$tok = $salvo
if (-not $tok) {
  Write-Host "`n$comoCriar"
  $tok = Ler-Token
  if (-not $tok) { Write-Host 'Token vazio. Abortado.'; exit 1 }
}
try {
  try { $u = Testar-Token $tok }
  catch {
    if (-not ($salvo -and (Recusado $_))) { throw }
    Write-Host "`nO token salvo foi recusado (vencido ou revogado). Para trocar, informe um novo; Enter vazio cancela e mantém o atual."
    Write-Host $comoCriar
    $tok = Ler-Token
    if (-not $tok) { Write-Host 'Cancelado.'; exit 1 }
    $u = Testar-Token $tok
  }
}
catch {
  Write-Host "Token inválido ou GitLab inacessível: $($_.Exception.Message)"
  # token novo recusado não é gravado; em falha de rede ele fica salvo para não precisar digitar de novo
  if (-not (Recusado $_)) { Salvar-Token $tok }
  exit 1
}
Salvar-Token $tok
Write-Host "Token ok. Usuário: $($u.username)"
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
