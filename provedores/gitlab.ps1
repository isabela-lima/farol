# Provedor GitLab: o único lugar que conhece a API. Só leitura (token read_api em $env:GITLAB_TOKEN).
# Carregado dentro do motor, que define antes $C (configuração) e Log.
#
# Contrato: um provedor novo implementa as mesmas funções P-* e devolve os mesmos campos.
#   PR:        Id, Num, Proj, Titulo, Url, Sha, Comentarios, Merge, Branch, Criado, Autor { Login, Nome }
#   Pipeline:  Id, Status, Ref, Sha, Url, Criado
#   Status de pipeline: success, failed, running, pending, created, preparing, waiting_for_resource, scheduled (outros = neutro)
#   Merge:     mergeable, ci_must_pass, not_approved, conflict, need_rebase, discussions_not_resolved, draft_status, checking
#   Revisão:   unreviewed, reviewed, approved, requested_changes

$H = @{ 'PRIVATE-TOKEN' = $env:GITLAB_TOKEN }
$Site = $C.Base -replace '/api/v4$', ''
$Acoes = @{ assigned='MR atribuído'; review_requested='Review pedido'; mentioned='Menção'; directly_addressed='Mencionou você'
            approval_required='Aprovação necessária'; unmergeable='MR com conflito'; marked='To-Do'; review_submitted='Review enviado'
            ssh_key_expired='Chave SSH expirando'; merge_train_removed='Removido da merge train' }

function Api($path) { Invoke-RestMethod "$($C.Base)$path" -Headers $H -TimeoutSec 15 | ForEach-Object { $_ } | Where-Object { $null -ne $_ } }
function Ref-Url($ref) { [uri]::EscapeDataString($ref) }

# ---------- conversão para o modelo comum ----------
function Para-PR {
  process { [pscustomobject]@{ Id = $_.id; Num = $_.iid; Proj = $_.project_id; Titulo = $_.title; Url = $_.web_url; Sha = $_.sha
      Comentarios = $_.user_notes_count; Merge = $_.detailed_merge_status; Branch = $_.source_branch; Criado = $_.created_at
      Autor = [pscustomobject]@{ Login = $_.author.username; Nome = $_.author.name } } }
}
function Para-Pipeline {
  process { [pscustomobject]@{ Id = $_.id; Status = $_.status; Ref = $_.ref; Sha = $_.sha; Url = $_.web_url; Criado = $_.created_at } }
}

# ---------- usuário e projetos ----------
function P-Usuario { $u = Api '/user'; [pscustomobject]@{ Id = $u.id; Login = $u.username } }
function P-ProjetosAtivos($uid, $dias) {
  @(Api "/users/$uid/events?after=$((Get-Date).AddDays(-$dias).ToString('yyyy-MM-dd'))&per_page=100").project_id | Where-Object { $_ }
}
function P-Projeto($id) { $p = Api "/projects/$id"; [pscustomobject]@{ Nome = $p.path; Principal = $p.default_branch } }

# ---------- pendências (To-Dos) ----------
function P-Pendencias {
  Api '/todos?state=pending&per_page=50' | ForEach-Object {
    [pscustomobject]@{ Id = $_.id; Tipo = $_.action_name; Rotulo = ($Acoes[$_.action_name] ?? $_.action_name)
      Proj = $_.project.id; ProjNome = $_.project.path; Titulo = $_.target.title; Url = $_.target_url; Criado = $_.created_at }
  }
}
function P-UrlPendencias($proj) { if ($proj) { "$Site/dashboard/todos?project_id=$proj" } else { "$Site/dashboard/todos" } }

# ---------- PRs (merge requests) ----------
function P-PRsParaRevisar($login) { Api "/merge_requests?scope=all&reviewer_username=$login&state=opened&per_page=50" | Para-PR }
function P-PRsAtribuidos { Api '/merge_requests?scope=assigned_to_me&state=opened&per_page=30' | Para-PR }
function P-PRsMeus { Api '/merge_requests?scope=created_by_me&state=opened&per_page=50' | Para-PR }
function P-PRMesclado($proj, $num) { (Api "/projects/$proj/merge_requests/$num").state -eq 'merged' }
function P-MescladosDesde($desde) {
  Api "/merge_requests?scope=created_by_me&state=merged&updated_after=$desde&per_page=50" | ForEach-Object {
    [pscustomobject]@{ Proj = $_.project_id; Num = $_.iid; Titulo = $_.title; Url = $_.web_url; Destino = $_.target_branch; Shas = @($_.merge_commit_sha, $_.squash_commit_sha, $_.sha) | Where-Object { $_ } }
  }
}
function P-UltimoComentario($pr) {
  $n = @(Api "/projects/$($pr.Proj)/merge_requests/$($pr.Num)/notes?sort=desc&order_by=created_at&per_page=10") | Where-Object { -not $_.system } | Select-Object -First 1
  if ($n) { [pscustomobject]@{ Login = $n.author.username; Nome = $n.author.name; Texto = $n.body } }
}
function P-Revisoes($pr) {
  Api "/projects/$($pr.Proj)/merge_requests/$($pr.Num)/reviewers" | ForEach-Object { [pscustomobject]@{ Login = $_.user.username; Nome = $_.user.name; Estado = $_.state } }
}
function P-Aprovadores($pr) { (Api "/projects/$($pr.Proj)/merge_requests/$($pr.Num)/approvals").approved_by | ForEach-Object { $_.user.name } }
function P-ThreadsAbertas($pr) {
  @(Api "/projects/$($pr.Proj)/merge_requests/$($pr.Num)/discussions?per_page=100" | Where-Object { $_.notes -and $_.notes[0].resolvable -and -not $_.notes[0].resolved }).Count
}

# ---------- pipelines ----------
function P-PipelineDoPR($pr) { Api "/projects/$($pr.Proj)/merge_requests/$($pr.Num)/pipelines?per_page=1" | Para-Pipeline | Select-Object -First 1 }
function P-PipelinesMeus($proj, $login, $desde) {
  Api "/projects/$proj/pipelines?username=$login&updated_after=$desde&per_page=30" | Where-Object { $_.ref -notlike 'refs/merge-requests/*' } | Para-Pipeline
}
function P-PipelinesDaRef($proj, $ref, $quantos) { Api "/projects/$proj/pipelines?ref=$(Ref-Url $ref)&per_page=$quantos" | Para-Pipeline }
function P-PipelineDoCommit($proj, $sha, $ref) { Api "/projects/$proj/pipelines?sha=$sha&ref=$(Ref-Url $ref)&per_page=1" | Para-Pipeline | Select-Object -First 1 }
function P-UltimoSucesso($proj, $ref) { Api "/projects/$proj/pipelines?ref=$(Ref-Url $ref)&status=success&per_page=1" | Para-Pipeline | Select-Object -First 1 }
function P-DetalhePipeline($proj, $id) { $p = Api "/projects/$proj/pipelines/$id"; [pscustomobject]@{ Autor = $p.user.name; Duracao = $p.duration } }
function P-JobsFalhos($proj, $id) {
  Api "/projects/$proj/pipelines/$id/jobs?scope=failed&per_page=10" | Where-Object { -not $_.allow_failure } |
    ForEach-Object { [pscustomobject]@{ Nome = $_.name; Etapa = $_.stage; Url = $_.web_url } }
}
# em dúvida (erro que não seja 404), assume que a branch existe
function P-BranchExiste($proj, $ref) {
  try { Api "/projects/$proj/repository/branches/$(Ref-Url $ref)" | Out-Null; $true } catch { "$($_.Exception.Message)" -notmatch '404' }
}

# ---------- issues ----------
function P-Issues($escopo) {   # 'atribuidas' | 'criadas'
  $s = if ($escopo -eq 'atribuidas') { 'assigned_to_me' } else { 'created_by_me' }
  Api "/issues?scope=$s&state=opened&per_page=20" | ForEach-Object { [pscustomobject]@{ Proj = $_.project_id; Num = $_.iid; Titulo = $_.title } }
}
function P-UrlIssues($escopo, $login) {
  $campo = if ($escopo -eq 'atribuidas') { 'assignee_username' } else { 'author_username' }
  "$Site/dashboard/issues?$campo=$login&state=opened"
}
