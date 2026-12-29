# Provedor GitHub: implementa o contrato descrito em gitlab.ps1. Só leitura.
# Token fine-grained em $env:GITHUB_TOKEN, com permissão de leitura em Metadata, Pull requests, Actions, Issues e Contents.
# Limites: não há notificações nem menções (a API delas exige token clássico, que permite escrita) e
# threads abertas não são contadas. "Projeto" é o nome "dono/repositório".

$H = @{ Accept = 'application/vnd.github+json'; 'X-GitHub-Api-Version' = '2022-11-28' }
if ($env:GITHUB_TOKEN) { $H.Authorization = "Bearer $env:GITHUB_TOKEN" }
$Site = 'https://github.com'

function Api($path) { Invoke-RestMethod "$($C.Base)$path" -Headers $H -UserAgent 'farol' -TimeoutSec 15 | ForEach-Object { $_ } | Where-Object { $null -ne $_ } }
function Ref-Url($ref) { [uri]::EscapeDataString($ref) }
function Buscar($consulta) { (Api "/search/issues?q=$([uri]::EscapeDataString($consulta))&per_page=30").items | Where-Object { $_ } }
function Repo-De($item) { $item.repository_url -replace '^.*/repos/', '' }

# ---------- conversão para o modelo comum ----------
$EstadoMerge = @{ clean = 'mergeable'; has_hooks = 'mergeable'; unstable = 'ci_must_pass'; blocked = 'not_approved'; dirty = 'conflict'; behind = 'need_rebase'; draft = 'draft_status'; unknown = 'checking' }
function Para-PR {
  process {
    $p = Api "/repos/$(Repo-De $_)/pulls/$($_.number)"   # a busca não traz commit, branch nem estado de merge
    [pscustomobject]@{ Id = $p.id; Num = $p.number; Proj = $p.base.repo.full_name; Titulo = $p.title; Url = $p.html_url; Sha = $p.head.sha
      Comentarios = $p.comments + $p.review_comments; Merge = $(if ($p.draft) { 'draft_status' } else { $EstadoMerge[[string]$p.mergeable_state] ?? 'checking' })
      Branch = $p.head.ref; Criado = $p.created_at; Autor = [pscustomobject]@{ Login = $p.user.login; Nome = $p.user.login } }
  }
}
function Status-Run($run) {
  if ($run.status -eq 'completed') {
    switch ($run.conclusion) { { $_ -in 'success', 'neutral', 'skipped' } { 'success' } { $_ -in 'failure', 'timed_out', 'startup_failure' } { 'failed' } 'action_required' { 'manual' } default { 'canceled' } }
  } else { switch ($run.status) { 'in_progress' { 'running' } 'waiting' { 'waiting_for_resource' } 'requested' { 'created' } default { 'pending' } } }
}
# um commit pode ter vários workflows: vira um pipeline só (falha pesa mais que rodando, que pesa mais que sucesso)
function Juntar-Runs($runs) {
  $peso = @{ failed = 0; running = 1; pending = 2; waiting_for_resource = 2; created = 2; success = 3; manual = 4; canceled = 5 }
  @($runs | Where-Object { $_ }) | Group-Object head_sha, head_branch | ForEach-Object {
    $r = $_.Group | Sort-Object { $peso[(Status-Run $_)] }, { - $_.id } | Select-Object -First 1
    [pscustomobject]@{ Id = $r.id; Status = (Status-Run $r); Ref = $r.head_branch; Sha = $r.head_sha; Url = $r.html_url; Criado = $r.run_started_at ?? $r.created_at }
  } | Sort-Object Id -Descending
}
function Runs($proj, $filtro) { (Api "/repos/$proj/actions/runs?$filtro").workflow_runs }

# ---------- usuário e projetos ----------
function P-Usuario { $u = Api '/user'; [pscustomobject]@{ Id = $u.id; Login = $u.login } }
function P-ProjetosAtivos($uid, $dias) {
  $desde = (Get-Date).ToUniversalTime().AddDays(-$dias)
  Api '/user/repos?sort=pushed&per_page=30' | Where-Object { $_.pushed_at -and ([datetime]$_.pushed_at).ToUniversalTime() -gt $desde } | ForEach-Object { $_.full_name }
}
function P-Projeto($id) { $p = Api "/repos/$id"; [pscustomobject]@{ Nome = $p.name; Principal = $p.default_branch } }

# ---------- pendências ----------
function P-Pendencias { }   # exigiria token clássico
function P-UrlPendencias($proj) { if ($proj) { "$Site/$proj/pulls" } else { "$Site/pulls" } }

# ---------- PRs ----------
function P-PRsParaRevisar($login) { Buscar "is:pr is:open review-requested:$login" | Para-PR }
function P-PRsAtribuidos { Buscar 'is:pr is:open assignee:@me' | Para-PR }
function P-PRsMeus { Buscar 'is:pr is:open author:@me' | Para-PR }
function P-PRMesclado($proj, $num) { [bool](Api "/repos/$proj/pulls/$num").merged }
function P-MescladosDesde($desde) {
  foreach ($i in @(Buscar "is:pr is:merged author:@me merged:>=$desde")) {
    $p = Api "/repos/$(Repo-De $i)/pulls/$($i.number)"
    [pscustomobject]@{ Proj = $p.base.repo.full_name; Destino = $p.base.ref; Shas = @($p.merge_commit_sha, $p.head.sha) | Where-Object { $_ } }
  }
}
function P-UltimoComentario($pr) {
  $c = @(Api "/repos/$($pr.Proj)/issues/$($pr.Num)/comments?per_page=100") + @(Api "/repos/$($pr.Proj)/pulls/$($pr.Num)/comments?per_page=100") |
    Where-Object { $_ } | Sort-Object { [datetime]$_.created_at } -Descending | Select-Object -First 1
  if ($c) { [pscustomobject]@{ Login = $c.user.login; Nome = $c.user.login; Texto = $c.body } }
}
# situação de cada pessoa: a última aprovação ou pedido de mudança vale mais que comentários posteriores
function P-Revisoes($pr) {
  $estado = [ordered]@{}
  foreach ($r in @(Api "/repos/$($pr.Proj)/pulls/$($pr.Num)/reviews?per_page=100")) {
    $u = [string]$r.user.login
    switch ($r.state) {
      'APPROVED' { $estado[$u] = 'approved' }
      'CHANGES_REQUESTED' { $estado[$u] = 'requested_changes' }
      'DISMISSED' { $estado[$u] = 'reviewed' }
      'COMMENTED' { if (-not $estado.Contains($u)) { $estado[$u] = 'reviewed' } }
    }
  }
  foreach ($u in @((Api "/repos/$($pr.Proj)/pulls/$($pr.Num)/requested_reviewers").users)) { if ($u) { $estado[[string]$u.login] = 'unreviewed' } }
  foreach ($u in $estado.Keys) { [pscustomobject]@{ Login = $u; Nome = $u; Estado = $estado[$u] } }
}
function P-Aprovadores($pr) { P-Revisoes $pr | Where-Object Estado -eq 'approved' | ForEach-Object Nome }
function P-ThreadsAbertas($pr) { 0 }   # só existe na API GraphQL

# ---------- pipelines (GitHub Actions) ----------
function P-PipelineDoPR($pr) { Juntar-Runs (Runs $pr.Proj "head_sha=$($pr.Sha)&per_page=30") | Select-Object -First 1 }
function P-PipelinesMeus($proj, $login, $desde) { Juntar-Runs (Runs $proj "actor=$login&created=$([uri]::EscapeDataString(">=$desde"))&per_page=50") }
function P-PipelinesDaRef($proj, $ref, $quantos) { Juntar-Runs (Runs $proj "branch=$(Ref-Url $ref)&per_page=40") | Select-Object -First $quantos }
function P-PipelineDoCommit($proj, $sha, $ref) { Juntar-Runs (Runs $proj "head_sha=$sha&branch=$(Ref-Url $ref)&per_page=30") | Select-Object -First 1 }
function P-UltimoSucesso($proj, $ref) { Juntar-Runs (Runs $proj "branch=$(Ref-Url $ref)&status=success&per_page=10") | Select-Object -First 1 }
function P-DetalhePipeline($proj, $id) {
  $r = Api "/repos/$proj/actions/runs/$id"
  $dur = if ($r.status -eq 'completed' -and $r.run_started_at) { [int](([datetime]$r.updated_at) - ([datetime]$r.run_started_at)).TotalSeconds }
  [pscustomobject]@{ Autor = $r.actor.login; Duracao = $dur }
}
function P-JobsFalhos($proj, $id) {
  (Api "/repos/$proj/actions/runs/$id/jobs?filter=latest&per_page=50").jobs | Where-Object { $_.conclusion -in 'failure', 'timed_out' } |
    ForEach-Object { [pscustomobject]@{ Nome = $_.name; Etapa = $_.workflow_name; Url = $_.html_url } }
}
# em dúvida (erro que não seja 404), assume que a branch existe
function P-BranchExiste($proj, $ref) {
  try { Api "/repos/$proj/branches/$(Ref-Url $ref)" | Out-Null; $true } catch { "$($_.Exception.Message)" -notmatch '404' }
}

# ---------- issues ----------
function P-Issues($escopo) {   # 'atribuidas' | 'criadas'
  $f = if ($escopo -eq 'atribuidas') { 'assignee:@me' } else { 'author:@me' }
  Buscar "is:issue is:open $f" | ForEach-Object { [pscustomobject]@{ Proj = (Repo-De $_); Num = $_.number; Titulo = $_.title } }
}
function P-UrlIssues($escopo, $login) { if ($escopo -eq 'atribuidas') { "$Site/issues/assigned" } else { "$Site/issues" } }
