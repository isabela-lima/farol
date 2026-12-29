# Testa um provedor sem bandeja nem toasts: faz 2 ciclos e mostra o que o painel mostraria.
# Só precisa do PowerShell 7 (roda também no macOS e no Linux). O token fica apenas neste processo.
#   pwsh -File ./testar-provedor.ps1 -Servico github
#   pwsh -File ./testar-provedor.ps1 -Servico gitlab -Base https://gitlab.exemplo.com/api/v4
param([ValidateSet('github', 'gitlab')][string]$Servico = 'github', [string]$Base)
$ErrorActionPreference = 'Stop'
if (-not $Base) { if ($Servico -eq 'github') { $Base = 'https://api.github.com' } else { throw 'Informe -Base para o GitLab.' } }
$var = if ($Servico -eq 'github') { 'GITHUB_TOKEN' } else { 'GITLAB_TOKEN' }
if (-not [Environment]::GetEnvironmentVariable($var)) {
  [Environment]::SetEnvironmentVariable($var, (Read-Host "Cole o token ($var), não aparece na tela" -MaskInput))
}

$app = Join-Path $PSScriptRoot 'gitlab-notify.ps1'
$ast = [Management.Automation.Language.Parser]::ParseFile($app, [ref]$null, [ref]$null)
$def = $ast.Find({ param($n) $n -is [Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -eq '$Motor' }, $true)
$Motor = Invoke-Expression $def.Right.Extent.Text

$tmp = Join-Path ([IO.Path]::GetTempPath()) "farol-teste-$PID"; New-Item -ItemType Directory -Force $tmp | Out-Null
$Cfg = @{ Base = $Base; User = ''; Intervalo = 60; DiasHistorico = 30; JanelaHoras = 72; MinPreso = 45; EsperaReviewHoras = 24
  AvisarPrincipal = $true; SucessoSempre = $false; ProjetosExtras = @(); ProjetosIgnorar = @(); IgnorarTodos = @(); SemToast = @()
  ToastInicio = $false; ToastMergeado = $false; ToastDemorando = $false; Log = (Join-Path $tmp 'teste.log'); EstadoArq = (Join-Path $tmp 'estado.json')
  Once = $true; Provedor = (Join-Path $PSScriptRoot "provedores/$Servico.ps1") }
$Sh = [hashtable]::Synchronized(@{ Fila = [Collections.Concurrent.ConcurrentQueue[object]]::new(); Versao = 0; Todos = @(); Rev = @(); Meus = @(); Atual = @{}
  Agora = $false; Parar = $false; Erro = ''; Falhas = 0; Painel = @(); Mon = @{ Pipelines = $true; MRs = $true; Issues = $true; Todos = $true }; Carregando = $true; Ultima = $null; Projetos = @() })
try {
  & $Motor $Sh $Cfg
  "`n== resultado: erro='$($Sh.Erro)' | projetos=$(@($Sh.Projetos).Count) | revisar=$(@($Sh.Rev).Count) | meus=$(@($Sh.Meus).Count)"
  $Sh.Painel | Where-Object { $_ } | ForEach-Object { "  [$($_.Sec)/$($_.Ic)/$($_.PNome)] $($_.T) | $($_.Sub)" }
} finally { Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue }
exit ($Sh.Erro ? 1 : 0)
