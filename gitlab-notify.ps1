# Farol: avisos do GitLab com toast, ícone na bandeja e painel. Token em $env:GITLAB_TOKEN (read_api).
# Cores: vermelho = pipeline falhando | amarelo = rodando | azul = review/To-Do pendente | verde = em dia | cinza = sem conexão
param([switch]$Once, [switch]$Teste)   # -Once: roda 2 ciclos sem interface e imprime o estado | -Teste: 3 toasts de exemplo
$ErrorActionPreference = 'Stop'

# ---------- Configuração ----------
$Cfg = @{
  Base = $(if ($env:GITLAB_URL) { $env:GITLAB_URL.TrimEnd('/') + '/api/v4' } else { '' }); User = ''
  Intervalo = 60; DiasHistorico = 7; JanelaHoras = 12; MinPreso = 45; EsperaReviewHoras = 24
  AvisarPrincipal = $true; SucessoSempre = $false
  Apelidos = @{}                                       # nome curto da aba por ID de projeto. Ex.: @{ '123' = 'minha API' }
  ProjetosExtras = @(); ProjetosIgnorar = @()          # IDs de projetos para incluir / ignorar
  IgnorarTodos = @('build_failed')                     # tipos de To-Do ignorados. Ex.: 'mentioned'
  SemToast = @('review_submitted')                     # To-Dos que aparecem no menu mas não geram toast
  ToastInicio = $false; ToastMergeado = $false; ToastDemorando = $false     # $true = volta a avisar MR mergeado/fechado e pipeline demorando
  Log = (Join-Path $PSScriptRoot 'gitlab-notify.log'); EstadoArq = (Join-Path $PSScriptRoot 'estado.json'); Once = [bool]$Once
}
$MaxToasts      = 3               # acima disso, vira 1 toast-resumo
$HorarioAvisos  = ''              # ex.: '08:00-19:00' (fora disso os avisos ficam retidos). Vazio = sempre
$SoDiasUteis    = $false          # $true = fora de seg-sex os avisos ficam retidos
# ----------------------------------
# Ajustes pessoais: crie config.json ao lado do script (só as chaves que quiser mudar). Ex.:
#   { "Intervalo": 90, "ProjetosIgnorar": [123], "Apelidos": { "1950": "minha UI" }, "SucessoSempre": true }
$ArqCfg = Join-Path $PSScriptRoot 'config.json'
if (Test-Path $ArqCfg) { try { (Get-Content $ArqCfg -Raw | ConvertFrom-Json -AsHashtable).GetEnumerator() | ForEach-Object { $Cfg[$_.Key] = $_.Value } } catch { Write-Host "config.json inválido: $($_.Exception.Message)" } }
if (-not $Cfg.Base) { Write-Host 'Endereço do GitLab não configurado. Rode instalar.ps1 (ou defina GITLAB_URL).'; exit 2 }
if (-not $env:GITLAB_TOKEN) { Write-Host 'Defina a variável de ambiente GITLAB_TOKEN (token pessoal do GitLab com escopo read_api). Rode instalar.ps1.'; exit 2 }
$Raiz = $Cfg.Base -replace '/api/v4$', ''

# ======================= MOTOR (roda em thread de fundo) =======================
$Motor = {
  param($Sh, $C)
  $ErrorActionPreference = 'Stop'
  $User = $C.User; $H = @{ 'PRIVATE-TOKEN' = $env:GITLAB_TOKEN }
  function Log($m) { try { $l = "$(Get-Date -f 's') $m"; if ($C.Once) { Write-Host $l }
      if ((Test-Path $C.Log) -and (Get-Item $C.Log).Length -gt 1MB) { Move-Item $C.Log "$($C.Log).old" -Force }; Add-Content $C.Log $l } catch {} }
  function Api($path) { Invoke-RestMethod "$($C.Base)$path" -Headers $H -TimeoutSec 15 | ForEach-Object { $_ } | Where-Object { $null -ne $_ } }
  function Aviso($t, $x, $u) { $Sh.Fila.Enqueue([pscustomobject]@{ T = $t; X = $x; U = $u }) }
  function Idade($h) { if ($h -lt 1) { '<1 h' } elseif ($h -lt 48) { "$([int]$h) h" } else { "$([int]($h / 24)) d" } }
  function Horas($iso) { ((Get-Date).ToUniversalTime() - ([datetime]$iso).ToUniversalTime()).TotalHours }

  $Acoes = @{ assigned='MR atribuído'; review_requested='Review pedido'; mentioned='Menção'; directly_addressed='Mencionou você'
              approval_required='Aprovação necessária'; unmergeable='MR com conflito'; marked='To-Do'; review_submitted='Review enviado'
              ssh_key_expired='Chave SSH expirando'; merge_train_removed='Removido da merge train' }
  $StatusMr = @{ mergeable='pronto p/ merge'; ci_must_pass='aguardando CI'; not_approved='falta aprovação'; conflict='conflito'
                 need_rebase='precisa rebase'; discussions_not_resolved='discussões abertas'; draft_status='draft'
                 checking='verificando'; unchecked='verificando'; blocked_status='bloqueado' }
  $Rodando = 'running', 'pending', 'created', 'preparing', 'waiting_for_resource', 'scheduled'
  $E = @{ Vistos=@{}; ShaRev=@{}; Notas=@{}; Ultimo=@{}; Nomes=@{}; Branch=@{}; MrSt=@{}; MrAbertos=@{}; Jobs=@{}; Br=@{}; RevSt=@{}; Aprov=@{}; NotasRev=@{}; Coberto=@{}; Autor=@{}; Dur=@{}; Hist=@{}; Info=@{}; Painel=$null; IssA=@(); IssC=@()
          Projetos=@(); MrProjs=@(); Uid=$null; n=0; Inicio=(Get-Date).AddMinutes(-5); Atual=@{} }
  if (Test-Path $C.EstadoArq) { try { $E.Ultimo = Get-Content $C.EstadoArq -Raw | ConvertFrom-Json -AsHashtable } catch {} }
  if (-not $E.Ultimo) { $E.Ultimo = @{} }

  function Descobrir {
    $ev = Api "/users/$($E.Uid)/events?after=$((Get-Date).AddDays(-$C.DiasHistorico).ToString('yyyy-MM-dd'))&per_page=100"
    $ids = @($ev.project_id | Where-Object { $_ }) + $C.ProjetosExtras + $E.MrProjs
    $E.Projetos = @($ids | Sort-Object -Unique | Where-Object { $C.ProjetosIgnorar -notcontains $_ })
    foreach ($id in $E.Projetos) {
      [void](Nome-Proj $id)
    }
    Log "projetos monitorados: $($E.Projetos.Count)"
  }
  # nomes dos jobs que falharam (em cache por pipeline)
  function Jobs-Falhos($pl, $proj) {
    if ($E.Jobs.ContainsKey($pl.id)) { return $E.Jobs[$pl.id] }
    $r = [pscustomobject]@{ Txt = ''; Url = $pl.web_url }; $ok = $true
    try {
      $js = @(Api "/projects/$proj/pipelines/$($pl.id)/jobs?scope=failed&per_page=10" | Where-Object { -not $_.allow_failure })
      if ($js.Count) {
        $r.Txt = (($js | Select-Object -First 3 | ForEach-Object { "$($_.name) ($($_.stage))" }) -join ', ') + $(if ($js.Count -gt 3) { " +$($js.Count - 3)" } else { '' })
        $r.Url = $js[0].web_url
      }
    } catch { $ok = $false; Log "jobs $($pl.id): $($_.Exception.Message)" }
    if ($ok) { $E.Jobs[$pl.id] = $r }; $r
  }
  # a branch ainda existe? (cache 10 min). Em dúvida, assume que existe.
  function Branch-Existe($proj, $ref) {
    $k = "$proj|$ref"; $cache = $E.Br[$k]
    if ($cache -and ((Get-Date) - $cache.T).TotalMinutes -lt 10) { return $cache.V }
    $v = $true
    try { Api "/projects/$proj/repository/branches/$([uri]::EscapeDataString($ref))" | Out-Null } catch { if ("$($_.Exception.Message)" -match '404') { $v = $false } }
    $E.Br[$k] = @{ T = (Get-Date); V = $v }; $v
  }
  # quem disparou o pipeline (cache)
  function Autor-Pipeline($pl, $proj) {
    if ($E.Autor.ContainsKey($pl.id)) { return $E.Autor[$pl.id] }
    $n = ''; try { $n = [string](Api "/projects/$proj/pipelines/$($pl.id)").user.name; $E.Autor[$pl.id] = $n } catch { Log "autor $($pl.id): $($_.Exception.Message)" }
    $n
  }
  # duração (s) do último pipeline que passou na mesma ref (cache 30 min)
  function Duracao-Tipica($proj, $ref) {
    $k = "$proj|$ref"; $cache = $E.Dur[$k]
    if ($cache -and ((Get-Date) - $cache.T).TotalMinutes -lt 30) { return $cache.V }
    $v = $null
    try {
      $ok = @(Api "/projects/$proj/pipelines?ref=$([uri]::EscapeDataString($ref))&status=success&per_page=1") | Select-Object -First 1
      if ($ok) { $v = (Api "/projects/$proj/pipelines/$($ok.id)").duration }
    } catch { Log "duração $k : $($_.Exception.Message)" }
    $E.Dur[$k] = @{ T = (Get-Date); V = $v }; $v
  }
  function Eta($pl, $proj) {
    $dur = Duracao-Tipica $proj $pl.ref; $dec = [int]((Horas $pl.created_at) * 60)
    if (-not $dur) { return "há $dec min" }
    $rest = $dur / 60 - $dec
    if ($rest -gt 0.5) { "há $dec min  ·  ~$([int][Math]::Ceiling($rest)) min restantes" } else { "há $dec min  ·  além do normal (típico $([int][Math]::Round($dur / 60)) min)" }
  }
  function Nome-Proj($id) {
    if (-not $E.Nomes.ContainsKey($id)) { try { $p = Api "/projects/$id"; $E.Nomes[$id] = $p.path; $E.Branch[$id] = $p.default_branch } catch { Log "projeto $id : $($_.Exception.Message)"; return "$id" } }
    $E.Nomes[$id]
  }
  function Add-Painel($sec, $ic, $t, $sub, $stat, $prog, $eta, $url, $key, $estado, $proj = $null) {
    $E.Painel.Add([pscustomobject]@{ Proj = $proj; PNome = $(if ($proj) { Nome-Proj $proj } else { '' }); Sec = $sec; Ic = $ic; T = [string]$t; Sub = [string]$sub; Stat = @($stat); Prog = $prog; Eta = [string]$eta; Url = $url; Key = $key; Estado = [string]$estado })
  }
  # últimos 5 pipelines da ref + sequência de falhas (quem quebrou primeiro). Cache por (id, status).
  function Historico($pl, $proj, $rk) {
    $cache = $E.Hist[$rk]
    if ($cache -and $cache.Id -eq $pl.id -and $cache.St -eq $pl.status) { return $cache }
    $r = [pscustomobject]@{ Id = $pl.id; St = $pl.status; Stat = @($pl.status); Q = $null; QN = 0 }
    try {
      $lst = @(Api "/projects/$proj/pipelines?ref=$([uri]::EscapeDataString($pl.ref))&per_page=8" | Sort-Object id -Descending)
      if ($lst.Count) {
        $s5 = @($lst | Select-Object -First 5 | ForEach-Object { $_.status }); [array]::Reverse($s5); $r.Stat = $s5
        if ($pl.status -eq 'failed') { foreach ($x in $lst) { if ($x.status -eq 'failed') { $r.Q = $x; $r.QN++ } else { break } } }
      }
      $E.Hist[$rk] = $r
    } catch { Log "histórico $rk : $($_.Exception.Message)" }
    $r
  }
  function Txt-Quebrou($pl, $proj, $rotulo, $hi) {
    if ($rotulo -eq 'Pipeline') { return "falhou há $(Idade (Horas $pl.created_at))" }
    if ($hi.Q -and $hi.QN -gt 1) { $q = Autor-Pipeline $hi.Q $proj; if ($q) { return "primeiro quebrado por $q há $(Idade (Horas $hi.Q.created_at))" } }
    $q = Autor-Pipeline $pl $proj; if ($q) { return "disparado por $q há $(Idade (Horas $pl.created_at))" }
    "falhou há $(Idade (Horas $pl.created_at))"
  }
  function Tratar-Pipeline($pl, $proj, $txt, $rk, $primeira, $rotulo) {
    $url = $pl.web_url; $menu = $txt; $jobs = ''; $qtxt = ''; $prog = $null; $eta = ''
    $hi = Historico $pl $proj $rk
    if ($pl.status -eq 'failed') {
      $j = Jobs-Falhos $pl $proj; $url = $j.Url; $jobs = $j.Txt; if ($jobs) { $menu = "$txt  —  $jobs" }
      $qtxt = Txt-Quebrou $pl $proj $rotulo $hi; if ($rotulo -ne 'Pipeline') { $menu += "  ·  $qtxt" }
    }
    if ($pl.status -in $Rodando) {
      $eta = Eta $pl $proj; $menu = "$txt  ·  $eta"
      $dur = Duracao-Tipica $proj $pl.ref; if ($dur) { $prog = [Math]::Min(0.97, (Horas $pl.created_at) * 3600 / $dur) }
    }
    $E.Atual[$rk] = [pscustomobject]@{ S = $pl.status; T = $menu; U = $url; N = $txt; Id = $pl.id; P = $proj }
    $E.Info[$rk] = [pscustomobject]@{ Stat = $hi.Stat; Q = $qtxt; Jobs = $jobs; Prog = $prog; Eta = $eta; Url = $url; Id = $pl.id; S = $pl.status }
    if ($pl.status -in $Rodando) {
      $ks = "st$($pl.id)"
      if (-not $E.Vistos.ContainsKey($ks)) { $E.Vistos[$ks] = 1; if (-not $primeira -and $C.ToastInicio) { Aviso "$rotulo iniciou" "$txt`n$eta" $pl.web_url } }
      $k = "stk$($pl.id)"
      if ((Horas $pl.created_at) * 60 -gt $C.MinPreso -and -not $E.Vistos.ContainsKey($k)) {
        $E.Vistos[$k] = 1; if (-not $primeira -and $C.ToastDemorando) { Aviso "$rotulo demorando" "$txt (> $($C.MinPreso) min)" $pl.web_url }
      }
      return
    }
    if ($pl.status -notin 'failed', 'success') { return }
    $k = "p$($pl.id)-$($pl.status)"; if ($E.Vistos.ContainsKey($k)) { return }; $E.Vistos[$k] = 1
    $ant = $E.Ultimo[$rk]; $E.Ultimo[$rk] = $pl.status
    if ($primeira -and -not ($pl.status -eq 'success' -and $ant -eq 'failed')) { return }
    if ($pl.status -eq 'failed') { Aviso "$rotulo FALHOU" ($txt + $(if ($jobs) { "`nfalhou: $jobs" } else { '' }) + $(if ($qtxt) { "`n$qtxt" } else { '' })) $url }
    elseif ($ant -eq 'failed') { Aviso "$rotulo recuperou" $txt $url }
    elseif ($C.SucessoSempre -or $rotulo -eq 'Deploy') { Aviso "$rotulo OK" $txt $url }
  }  function Cor-Pipeline($st) { switch ($true) { ($st -eq 'failed') { '#D93025' } ($st -eq 'success') { '#188038' } ($st -in $Rodando) { '#F29900' } default { '#8A8A8A' } } }

  function Ciclo($primeira) {
    if (-not $E.Uid) { $E.Uid = (Api '/user').id }
    $E.Atual = @{}; $E.Coberto = @{}; $E.Painel = [Collections.Generic.List[object]]::new()

    # 1) To-Dos (só avisa os criados depois do início)
    $tl = @(& { if ($Sh.Mon.Todos) { Api '/todos?state=pending&per_page=50' } } | Where-Object { $C.IgnorarTodos -notcontains $_.action_name })
    $Sh.Todos = @($tl | ForEach-Object { [pscustomobject]@{ T = "$($Acoes[$_.action_name] ?? $_.action_name) · $($_.project.path): $($_.target.title)"; U = $_.target_url; K = "todos$($_.project.id)" } })
    $raizT = $C.Base -replace '/api/v4$', ''
    foreach ($gp in @($tl | Group-Object { $_.project.id })) {
      $its = @($gp.Group); $pr = $its[0].project; $pj = if ($pr) { $pr.id } else { $null }
      Add-Painel 'acao' 'info' "To-Dos pendentes$(if ($pj) { ' · ' + (Nome-Proj $pj) }) ($($its.Count))" (($its | Select-Object -First 3 | ForEach-Object { $_.target.title }) -join "`n") @() $null '' $(if ($pj) { "$raizT/dashboard/todos?project_id=$pj" } else { "$raizT/dashboard/todos" }) "todos$pj" "$($its.Count)" $pj
    }
    foreach ($t in $tl) {
      $k = "t$($t.id)"; if ($E.Vistos.ContainsKey($k)) { continue }; $E.Vistos[$k] = 1
      if ($primeira -or [datetime]$t.created_at -lt $E.Inicio -or $C.SemToast -contains $t.action_name) { continue }
      Aviso ($Acoes[$t.action_name] ?? $t.action_name) "$($t.project.path): $($t.target.title)" $t.target_url
    }

    # 2) MRs onde sou revisora: commits novos, autor, pipeline, idade, espera
    $rv = @(& { if ($Sh.Mon.MRs) { Api "/merge_requests?scope=all&reviewer_username=$User&state=opened&per_page=50" } }); $lista = @()
    foreach ($m in $rv) {
      $prev = $E.ShaRev[$m.id]; $E.ShaRev[$m.id] = $m.sha
      if ($prev -and $prev -ne $m.sha -and -not $primeira) { Aviso 'MR atualizado' $m.title $m.web_url }
      $pn = $E.NotasRev[$m.id]; $E.NotasRev[$m.id] = $m.user_notes_count
      if ($null -ne $pn -and $m.user_notes_count -gt $pn -and -not $primeira) {
        try {
          $nt = @(Api "/projects/$($m.project_id)/merge_requests/$($m.iid)/notes?sort=desc&order_by=created_at&per_page=10") | Where-Object { -not $_.system } | Select-Object -First 1
          if ($nt -and $nt.author.username -ne $User) {
            $corpo = ($nt.body -replace '\s+', ' '); if ($corpo.Length -gt 110) { $corpo = $corpo.Substring(0, 107) + '...' }
            Aviso 'Comentário em MR que você revisa' "$($nt.author.name): $corpo`n$($m.title)" $m.web_url
          }
        } catch { Log "notas rev $($m.iid): $($_.Exception.Message)" }
      }
      $cor = '#8A8A8A'; $meu = 'unreviewed'; $plst = ''
      if ($Sh.Mon.Pipelines) { try { $pl = @(Api "/projects/$($m.project_id)/merge_requests/$($m.iid)/pipelines?per_page=1") | Select-Object -First 1; if ($pl) { $cor = Cor-Pipeline $pl.status; $plst = $pl.status } } catch { Log "pipeline rev $($m.iid): $($_.Exception.Message)" } }
      try { $r = @(Api "/projects/$($m.project_id)/merge_requests/$($m.iid)/reviewers") | Where-Object { $_.user.username -eq $User } | Select-Object -First 1; if ($r) { $meu = $r.state } } catch {}
      $hr = Horas $m.created_at
      if ($meu -eq 'unreviewed' -and $hr -gt $C.EsperaReviewHoras) {
        $k = "rw$($m.id)"
        if (-not $E.Vistos.ContainsKey($k)) { $E.Vistos[$k] = 1; if (-not $primeira) { Aviso 'Review aguardando você' "$($m.title)`n$($m.author.name) · há $(Idade $hr)" $m.web_url } }
      }
      $est = switch ($meu) { 'unreviewed' { 'aguardando você' } 'reviewed' { 'revisado' } 'approved' { 'aprovado por você' } 'requested_changes' { 'você pediu mudanças' } default { $meu } }
      $lista += [pscustomobject]@{ T = "$($m.title)  ·  $($m.author.name)  ·  $(Idade $hr)  ·  $est"; U = $m.web_url; C = $cor; K = "rv$($m.id)" }
      Add-Painel ($meu -eq 'unreviewed' ? 'acao' : 'obs') 'review' $m.title "$($m.author.name)  ·  $(Idade $hr)  ·  $est" $(if ($plst) { @($plst) } else { @() }) $null '' $m.web_url "rv$($m.id)" "$meu|$($m.sha)" $m.project_id
    }
    $Sh.Rev = $lista
    $rvIds = @{}; foreach ($m in $rv) { $rvIds[$m.id] = 1 }
    foreach ($m in @(& { if ($Sh.Mon.MRs) { Api '/merge_requests?scope=assigned_to_me&state=opened&per_page=30' } })) {
      if ($m.author.username -eq $User -or $rvIds.ContainsKey($m.id)) { continue }
      Add-Painel 'acao' 'review' $m.title "Atribuído a você  ·  $($m.author.name)  ·  $(Idade (Horas $m.created_at))" @() $null '' $m.web_url "as$($m.id)" "$($m.sha)" $m.project_id
    }

    # 3) Meus MRs
    $mm = @(& { if ($Sh.Mon.MRs) { Api '/merge_requests?scope=created_by_me&state=opened&per_page=50' } })
    $agora = @{}; foreach ($m in $mm) { $agora[$m.id] = 1 }
    foreach ($id in @($E.MrAbertos.Keys)) {
      if ($agora.ContainsKey($id)) { continue }
      $o = $E.MrAbertos[$id]; $E.MrAbertos.Remove($id); $E.MrSt.Remove($id); $E.Notas.Remove($id); $E.Aprov.Remove($id)
      if ($primeira) { continue }
      try { $dm = Api "/projects/$($o.pid)/merge_requests/$($o.iid)"; if ($C.ToastMergeado) { Aviso ($dm.state -eq 'merged' ? 'MR mergeado' : 'MR fechado') $o.title $o.url } }
      catch { Log "MR $($o.iid) sumiu: $($_.Exception.Message)" }
    }
    $meus = @()
    foreach ($m in $mm) {
      $E.MrAbertos[$m.id] = [pscustomobject]@{ pid = $m.project_id; iid = $m.iid; title = $m.title; url = $m.web_url }
      # comentário novo de outra pessoa (ignora os seus)
      $prev = $E.Notas[$m.id]; $E.Notas[$m.id] = $m.user_notes_count
      if ($null -ne $prev -and $m.user_notes_count -gt $prev -and -not $primeira) {
        try {
          $nt = @(Api "/projects/$($m.project_id)/merge_requests/$($m.iid)/notes?sort=desc&order_by=created_at&per_page=10") | Where-Object { -not $_.system } | Select-Object -First 1
          if ($nt -and $nt.author.username -ne $User) {
            $corpo = ($nt.body -replace '\s+', ' '); if ($corpo.Length -gt 110) { $corpo = $corpo.Substring(0, 107) + '...' }
            Aviso 'Comentário no seu MR' "$($nt.author.name): $corpo`n$($m.title)" $m.web_url
          }
        } catch { Log "notas $($m.iid): $($_.Exception.Message)" }
      }
      # status de merge
      $st = $m.detailed_merge_status; $ps = $E.MrSt[$m.id]; $E.MrSt[$m.id] = $st
      if ($ps -and $ps -ne $st -and -not $primeira) {
        if ($st -eq 'mergeable') { Aviso 'MR pronto para merge' $m.title $m.web_url }
        elseif ($st -in 'conflict', 'need_rebase') { Aviso ($st -eq 'conflict' ? 'MR com conflito' : 'MR precisa de rebase') $m.title $m.web_url }
      }
      # aprovações e pedidos de mudança
      $apr = ''; $pedem = @(); $thr = 0
      try {
        $ap = Api "/projects/$($m.project_id)/merge_requests/$($m.iid)/approvals"; $nomes = @($ap.approved_by | ForEach-Object { $_.user.name })
        $pa = $E.Aprov[$m.id]; $E.Aprov[$m.id] = $nomes.Count
        if ($nomes.Count) { $apr = "  ·  aprovado ($($nomes.Count))" }
        if ($null -ne $pa -and $nomes.Count -gt $pa -and -not $primeira) { Aviso 'MR aprovado' "$($nomes[-1]) aprovou`n$($m.title)" $m.web_url }
        foreach ($rw in @(Api "/projects/$($m.project_id)/merge_requests/$($m.iid)/reviewers")) {
          $k = "$($m.id)|$($rw.user.username)"; $pr = $E.RevSt[$k]; $E.RevSt[$k] = $rw.state
          if ($rw.state -eq 'requested_changes') { $pedem += $rw.user.name }
          if ($pr -and $pr -ne $rw.state -and -not $primeira) {
            if ($rw.state -eq 'requested_changes') { Aviso 'Pediram mudanças no seu MR' "$($rw.user.name)`n$($m.title)" $m.web_url }
            elseif ($rw.state -eq 'reviewed') { Aviso 'MR revisado' "$($rw.user.name) revisou`n$($m.title)" $m.web_url }
          }
        }
        if ($m.user_notes_count -gt 0) { $thr = @(Api "/projects/$($m.project_id)/merge_requests/$($m.iid)/discussions?per_page=100" | Where-Object { $_.notes -and $_.notes[0].resolvable -and -not $_.notes[0].resolved }).Count }
      } catch { Log "aprovações $($m.iid): $($_.Exception.Message)" }
      # pipeline do MR (último, de qualquer autor)
      $cor = '#8A8A8A'; $pl = $null
      if ($Sh.Mon.Pipelines) {
        try {
          $pl = @(Api "/projects/$($m.project_id)/merge_requests/$($m.iid)/pipelines?per_page=1") | Select-Object -First 1
          if ($pl) { Tratar-Pipeline $pl $m.project_id "MR !$($m.iid): $($m.title)" "mr|$($m.id)" $primeira 'Pipeline do MR'; $cor = Cor-Pipeline $pl.status; $E.Coberto["$($m.project_id)|$($m.source_branch)"] = $true }
        } catch { Log "pipeline do MR $($m.iid) falhou: $($_.Exception.Message)" }
      }
      # painel: um item por MR
      $info = if ($pl) { $E.Info["mr|$($m.id)"] } else { $null }; $pst = if ($pl) { [string]$pl.status } else { '' }
      $stat = if ($info) { $info.Stat } else { @() }; $rotMr = $StatusMr[$st] ?? $st; $est = "$st|$pst|$($pl.id)|$($m.user_notes_count)"
      $mud = $pedem.Count -gt 0 -or $thr -gt 0
      if ($mud) { $est = "$est|$($pedem -join ',')|$thr"; $jaAcao = $true }
      else { $jaAcao = ($pst -eq 'failed') -or ($st -in 'conflict', 'need_rebase', 'mergeable') }
      if ($mud) {
        $partes = @(); if ($pedem.Count) { $partes += "Alterações pedidas por $($pedem -join ', ')" }; if ($thr) { $partes += "$thr thread(s) aberta(s)" }; if ($pst -eq 'failed') { $partes += 'pipeline falhou' }
        Add-Painel 'acao' 'chg' $m.title ($partes -join '  ·  ') $stat $null '' $m.web_url "mr$($m.id)" $est $m.project_id
      }
      elseif ($pst -eq 'failed') { Add-Painel 'acao' 'fail' $m.title "Pipeline: $($info.Q)$(if ($info.Jobs) { '  ·  ' + $info.Jobs })" $stat $null '' $info.Url "mr$($m.id)" $est $m.project_id }
      elseif ($st -in 'conflict', 'need_rebase') { Add-Painel 'acao' 'fail' $m.title "Merge: $rotMr" $stat $null '' $m.web_url "mr$($m.id)" $est $m.project_id }
      elseif ($st -eq 'mergeable') { Add-Painel 'acao' 'ok' $m.title "Pronto para merge$apr" $stat $null '' $m.web_url "mr$($m.id)" $est $m.project_id }
      if ($pst -in $Rodando) { Add-Painel 'obs' 'run' $m.title "Pipeline rodando  ·  $($info.Eta)" $stat $info.Prog $info.Eta $m.web_url "mw$($m.id)" $est $m.project_id }
      elseif (-not $jaAcao) { Add-Painel 'obs' 'mr' $m.title "Meu MR  ·  $rotMr  ·  $($m.user_notes_count) coment.$apr" $stat $null '' $m.web_url "mw$($m.id)" $est $m.project_id }
      $rotMeu = if ($mud) { (@(if ($pedem.Count) { "alterações pedidas por $($pedem -join ', ')" }; if ($thr) { "$thr thread(s) aberta(s)" }) -join '  ·  ') } else { $StatusMr[$st] ?? $st }
      $meus += [pscustomobject]@{ T = "$($m.title)  ·  $rotMeu  ·  $($m.user_notes_count) coment.$apr"; U = $m.web_url; C = $cor }
    }
    $Sh.Meus = $meus; $E.MrProjs = @($mm | ForEach-Object { $_.project_id })

    # 4) Pipelines meus (branches) e da principal, por projeto
    if ($primeira -or $E.n % 30 -eq 0) { Descobrir }
    $desde = (Get-Date).ToUniversalTime().AddHours(-$C.JanelaHoras).ToString('yyyy-MM-ddTHH:mm:ssZ')
    $E.MeusShas = @{}; $E.Merges = @{}
    try {
      foreach ($mg in @(Api "/merge_requests?scope=created_by_me&state=merged&updated_after=$desde&per_page=50")) {
        foreach ($cs in @($mg.merge_commit_sha, $mg.squash_commit_sha, $mg.sha)) { if ($cs) { $E.MeusShas[[string]$cs] = 1 } }
        $ms = @($mg.merge_commit_sha, $mg.squash_commit_sha, $mg.sha) | Where-Object { $_ } | Select-Object -First 1
        if ($ms) { $E.Merges["$($mg.project_id)|$ms"] = [pscustomobject]@{ P = $mg.project_id; Ref = [string]$mg.target_branch; Sha = [string]$ms } }
      }
    } catch { Log "merges recentes: $($_.Exception.Message)" }
    foreach ($p in $(if ($Sh.Mon.Pipelines) { $E.Projetos } else { @() })) {
      try {
        $nm = Nome-Proj $p
        $pls = @(Api "/projects/$p/pipelines?username=$User&updated_after=$desde&per_page=30" | Where-Object { $_.ref -notlike 'refs/merge-requests/*' } | Sort-Object id)
        foreach ($pl in $pls) {
          if ($E.MeusShas[[string]$pl.sha]) { continue }   # deploy de merge meu: tratado abaixo
          if ($E.Coberto["$p|$($pl.ref)"]) { continue }   # já coberto pelo pipeline do MR
          if ($pl.status -eq 'failed' -and $pl.ref -ne $E.Branch[$p] -and -not (Branch-Existe $p $pl.ref)) { continue }   # branch já apagada
          Tratar-Pipeline $pl $p "$nm · $($pl.ref)" "$p|$($pl.ref)" $primeira 'Pipeline'
        }
        if ($C.AvisarPrincipal -and $E.Branch[$p]) {
          $pm = @(Api "/projects/$p/pipelines?ref=$([uri]::EscapeDataString($E.Branch[$p]))&per_page=1") | Select-Object -First 1
          if ($pm -and -not $E.MeusShas[[string]$pm.sha]) { Tratar-Pipeline $pm $p "$nm · $($E.Branch[$p]) (principal)" "main|$p" $primeira 'Pipeline da principal' }
        }
      } catch { Log "pipelines $p falhou: $($_.Exception.Message)" }
    }
    # deploy: o pipeline do commit de cada merge meu (mesmo que já exista pipeline mais novo na branch)
    foreach ($dp in @($(if ($Sh.Mon.Pipelines) { $E.Merges.Values } else { @() }))) {
      try {
        $pj = [int]$dp.P; $rf = $dp.Ref
        $pd = @(Api "/projects/$pj/pipelines?sha=$($dp.Sha)&ref=$([uri]::EscapeDataString($rf))&per_page=1") | Select-Object -First 1
        if (-not $pd) { continue }
        $rk = "dep|$pj|$rf|$($dp.Sha)"
        Tratar-Pipeline $pd $pj "$(Nome-Proj $pj) · $rf (deploy)" $rk $primeira 'Deploy'
        if ($pd.status -eq 'failed') {   # um pipeline mais novo que passou na branch resolve a pendência
          $ult = @(Api "/projects/$pj/pipelines?ref=$([uri]::EscapeDataString($rf))&per_page=1") | Select-Object -First 1
          if ($ult -and $ult.id -gt $pd.id -and $ult.status -eq 'success') { $E.Atual.Remove($rk); $E.Info.Remove($rk) }
        }
      } catch { Log "deploy $($dp.P) falhou: $($_.Exception.Message)" }
    }
    foreach ($kv in @($E.Atual.GetEnumerator())) {
      if ($kv.Key -like 'mr|*') { continue }
      $a = $kv.Value; $inf = $E.Info[$kv.Key]
      if ($a.S -eq 'failed') { Add-Painel 'acao' 'fail' $a.N "$($inf.Q)$(if ($inf.Jobs) { '  ·  ' + $inf.Jobs })" $inf.Stat $null '' $a.U "pp$($kv.Key)" "$($a.S)|$($a.Id)" $a.P }
      elseif ($a.S -in $Rodando) { Add-Painel 'obs' 'run' $a.N "rodando  ·  $($inf.Eta)" $inf.Stat $inf.Prog $inf.Eta $a.U "pp$($kv.Key)" "$($a.S)|$($a.Id)" $a.P }
    }
    # issues (atribuídas a mim / criadas por mim), a cada 3 ciclos
    if ($Sh.Mon.Issues) {
      if ($primeira -or $E.n % 3 -eq 0) {
        try { $E.IssA = @(Api '/issues?scope=assigned_to_me&state=opened&per_page=20'); $E.IssC = @(Api '/issues?scope=created_by_me&state=opened&per_page=20') } catch { Log "issues: $($_.Exception.Message)" }
      }
      $raiz = $C.Base -replace '/api/v4$', ''
      foreach ($gp in @($E.IssA | Group-Object project_id)) {
        $its = @($gp.Group); $pj = $its[0].project_id
        Add-Painel 'acao' 'info' "Issues atribuídas a você · $(Nome-Proj $pj) ($($its.Count))" (($its | Select-Object -First 3 | ForEach-Object { "#$($_.iid) $($_.title)" }) -join "`n") @() $null '' "$raiz/dashboard/issues?assignee_username=$User&state=opened" "issA$pj" "$($its.Count)" $pj
      }
      foreach ($gp in @($E.IssC | Group-Object project_id)) {
        $its = @($gp.Group); $pj = $its[0].project_id
        Add-Painel 'obs' 'info' "Issues que você criou · $(Nome-Proj $pj) ($($its.Count))" (($its | Select-Object -First 3 | ForEach-Object { "#$($_.iid) $($_.title)" }) -join "`n") @() $null '' "$raiz/dashboard/issues?author_username=$User&state=opened" "issC$pj" "$($its.Count)" $pj
      }
    }
    $Sh.Projetos = @($E.Projetos | ForEach-Object { [pscustomobject]@{ Id = $_; N = $E.Nomes[$_] } })
    $Sh.Painel = [object[]]@($E.Painel)
    $Sh.Atual = $E.Atual
    try { $E.Ultimo | ConvertTo-Json -Compress | Set-Content $C.EstadoArq -Encoding UTF8 } catch { Log "estado nao salvo: $($_.Exception.Message)" }
    $E.n++
  }

  $primeira = $true; $falhas = 0; $espera = 0; Log 'motor iniciado'
  while (-not $Sh.Parar) {
    if ($espera -le 0 -or $Sh.Agora) {
      $Sh.Agora = $false; $Sh.Carregando = $true
      try { if (-not $User) { $User = (Api '/user').username }; Ciclo $primeira; $primeira = $false; $falhas = 0; $Sh.Erro = '' }
      catch { $falhas++; $Sh.Erro = "$($_.Exception.Message)"; Log "erro ($falhas): $($_.Exception.Message)"; if ($C.Once) { $Sh.Versao++; break } }
      $Sh.Falhas = $falhas; if (-not $Sh.Erro) { $Sh.Ultima = Get-Date }; $Sh.Carregando = $false; $Sh.Versao = $Sh.Versao + 1
      if ($C.Once -and $E.n -ge 2) { break }
      $espera = if ($C.Once) { 2 } else { [int][Math]::Min($C.Intervalo * [Math]::Pow(2, [Math]::Min($falhas, 3)), 600) }
    }
    Start-Sleep 1; $espera--
  }
}

# ======================= Compartilhado + funções de UI =======================
Import-Module BurntToast
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
[Windows.Forms.Application]::SetUnhandledExceptionMode([Windows.Forms.UnhandledExceptionMode]::CatchException)
[Windows.Forms.Application]::add_ThreadException({ param($s, $e) Log "ui-exc: $($e.Exception.Message) :: $($e.Exception.InnerException.Message) :: $($e.Exception.ScriptStackTrace)$($e.Exception.InnerException.ScriptStackTrace)" })
$MonArq = Join-Path $PSScriptRoot 'monitorar.json'
$MonInicial = @{ Pipelines = $true; MRs = $true; Issues = $true; Todos = $true }
if (Test-Path $MonArq) { try { (Get-Content $MonArq -Raw | ConvertFrom-Json -AsHashtable).GetEnumerator() | ForEach-Object { $MonInicial[$_.Key] = [bool]$_.Value } } catch {} }
$Sh = [hashtable]::Synchronized(@{ Fila = [Collections.Concurrent.ConcurrentQueue[object]]::new(); Versao = 0; Todos = @(); Rev = @(); Meus = @()
                                  Atual = @{}; Agora = $false; Parar = $false; Erro = ''; Falhas = 0; Painel = @(); Mon = $MonInicial; Carregando = $true; Ultima = $null; Projetos = @() })
$Rodando = 'running', 'pending', 'created', 'preparing', 'waiting_for_resource', 'scheduled'

function Log($m) {
  $l = "$(Get-Date -f 's') $m"; try { Write-Host $l } catch {}
  try { if ((Test-Path $Cfg.Log) -and (Get-Item $Cfg.Log).Length -gt 1MB) { Move-Item $Cfg.Log "$($Cfg.Log).old" -Force }; Add-Content $Cfg.Log $l } catch {}
}
# ---- marca: farol (desenhado numa grade de 64)
function Farol($fundo, $luz, $tam = 32) {
  $bmp = [Drawing.Bitmap]::new($tam, $tam); $g = [Drawing.Graphics]::FromImage($bmp)
  $g.SmoothingMode = 'AntiAlias'; $g.Clear([Drawing.Color]::Transparent); $g.ScaleTransform($tam / 64, $tam / 64)
  $gp = [Drawing.Drawing2D.GraphicsPath]::new()
  $gp.AddArc(0, 0, 28, 28, 180, 90); $gp.AddArc(36, 0, 28, 28, 270, 90); $gp.AddArc(36, 36, 28, 28, 0, 90); $gp.AddArc(0, 36, 28, 28, 90, 90); $gp.CloseFigure()
  $g.FillPath([Drawing.SolidBrush]::new([Drawing.ColorTranslator]::FromHtml($fundo)), $gp)
  $branco = [Drawing.Brushes]::White; $lz = [Drawing.SolidBrush]::new([Drawing.ColorTranslator]::FromHtml($luz))
  $pt = { param($pares) [Drawing.PointF[]]@(for ($i = 0; $i -lt $pares.Count; $i += 2) { [Drawing.PointF]::new($pares[$i], $pares[$i + 1]) }) }
  $g.FillPolygon($branco, (& $pt @(25, 53, 28, 27, 36, 27, 39, 53)))     # torre
  $g.FillRectangle($branco, 18, 52, 28, 5)                               # base
  $g.FillRectangle($lz, 26, 15, 12, 11)                                  # lâmpada
  $g.FillPolygon($branco, (& $pt @(23, 15, 32, 7, 41, 15)))              # telhado
  $g.FillPolygon($lz, (& $pt @(22, 20, 6, 12, 6, 29)))                   # feixes
  $g.FillPolygon($lz, (& $pt @(42, 20, 58, 12, 58, 29)))
  $g.Dispose(); $bmp
}
function Logo($cor, $simbolo) {
  $dir = Join-Path $PSScriptRoot 'logos'; New-Item -ItemType Directory -Force $dir | Out-Null
  $arq = Join-Path $dir ("farol-{0}.png" -f $cor.TrimStart('#'))
  if (-not (Test-Path $arq)) { (Farol '#1F2A44' $cor 96).Save($arq, [Drawing.Imaging.ImageFormat]::Png) }
  $arq
}
function Tipo-Toast($t) {
  switch -Regex ($t) {
    'FALHOU|conflito|rebase|inacess|Pediram' { return @{ E='❌'; C='#D93025'; S='✖' } }
    'recuperou|OK$|mergeado|pronto|voltou|aprovado' { return @{ E='✅'; C='#188038'; S='✔' } }
    'demorando|aguardando|iniciou' { return @{ E='⏳'; C='#F29900'; S='⟳' } }
    'Coment|revisado' { return @{ E='💬'; C='#1A73E8'; S='i' } }
    'Review|atribu|atualizado|Menç|Mencion' { return @{ E='👀'; C='#1A73E8'; S='⇄' } }
    'silenciad' { return @{ E='🔕'; C='#8A8A8A'; S='i' } }
    default { return @{ E='🔔'; C='#1A73E8'; S='i' } }
  }
}
function Enviar-Toast($titulo, $texto, $url) {
  $tp = Tipo-Toast $titulo
  $img = New-BTImage -Source (Logo $tp.C $tp.S) -AppLogoOverride
  $linhas = @("$($tp.E)  $titulo") + @(([string]$texto) -split "`n" | Select-Object -First 3)
  $b = New-BTBinding -Children ($linhas | ForEach-Object { New-BTText -Text $_ }) -AppLogoOverride $img -Attribution 'Farol · GitLab'
  $p = @{ Visual = (New-BTVisual -BindingGeneric $b) }
  if ($url) {
    $p.Launch = $url; $p.ActivationType = 'Protocol'
    $p.Actions = New-BTAction -Buttons (New-BTButton -Content 'Abrir' -Arguments $url -ActivationType Protocol)
  }
  Submit-BTNotification -Content (New-BTContent @p)
}
function Despachar($lote) {
  $lote = @($lote); if ($lote.Count -eq 0) { return }
  if ($lote.Count -le $MaxToasts) { foreach ($a in $lote) { Enviar-Toast $a.T $a.X $a.U } }
  else { Enviar-Toast "Farol: $($lote.Count) novidades" (($lote | ForEach-Object { "$($_.T): $($_.X -replace "`n.*",'')" }) -join "`n") "$Raiz/dashboard/todos" }
}

if ($Teste) {
  Enviar-Toast 'Pipeline FALHOU' "minha-api · main`nfalhou: test-unit (test), build (build)" "$Raiz"
  Start-Sleep 1; Enviar-Toast 'MR aprovado' "Fulano aprovou`nfeat(exemplo): título do MR" "$Raiz"
  Start-Sleep 1; Enviar-Toast 'Comentário no seu MR' "Fulano: pode ajustar o nome do método?`nfeat(exemplo): título do MR" "$Raiz"
  exit 0
}
if ($Once) {
  & $Motor $Sh $Cfg
  $falhos = @($Sh.Atual.Values | Where-Object { $_.S -eq 'failed' })
  Log "teste: erro='$($Sh.Erro)' | falhas=$($falhos.Count) | revisar=$($Sh.Rev.Count) | todos=$($Sh.Todos.Count) | meus=$($Sh.Meus.Count)"
  $Sh.Painel | ForEach-Object { Log "  painel[$($_.Sec)/$($_.Ic)/$($_.PNome)] $($_.T) | $($_.Sub) | stat=$($_.Stat -join ",") prog=$($_.Prog)" }
  $falhos | ForEach-Object { Log "  falha: $($_.T)" }; $Sh.Meus | ForEach-Object { Log "  meu: $($_.T)" }; $Sh.Rev | ForEach-Object { Log "  rev: $($_.T)" }
  exit ($Sh.Erro ? 1 : 0)
}

$mutex = [Threading.Mutex]::new($false, 'Local\gitlab-notify')
# aberto pelo iniciar.cmd: guarda o conhost da tarefa, para encerrar junto quando a tarefa for parada
$Janela = $null
try { $pai = (Get-Process -Id $PID).Parent; if ($pai.Name -eq 'cmd' -and $pai.Parent.Name -eq 'conhost') { $Janela = $pai.Parent; [void]$Janela.Handle } } catch {}
if ($env:FAROL_TAREFA -and -not $Janela) { exit 0 }   # tarefa parada durante a espera do iniciar.cmd: não reabre
# espera a instância anterior terminar (reinício da tarefa); se ela caiu sem liberar, a trava já é nossa
try { $livre = $mutex.WaitOne(60000) } catch [Threading.AbandonedMutexException] { $livre = $true }
if (-not $livre) { Write-Host 'Já existe uma instância rodando.'; exit }

Add-Type -ReferencedAssemblies System.Windows.Forms, System.Drawing, System.Drawing.Common, System.Drawing.Primitives, System.ComponentModel.Primitives, System.Runtime, System.Collections -TypeDefinition @"
using System; using System.Drawing; using System.Runtime.InteropServices; using System.Windows.Forms;
public class GlCores : ProfessionalColorTable {
  public bool Dark = false;
  Color Bg { get { return Dark ? Color.FromArgb(32,32,32) : Color.FromArgb(252,252,252); } }
  Color Sel { get { return Dark ? Color.FromArgb(64,64,64) : Color.FromArgb(229,236,248); } }
  Color Bd { get { return Dark ? Color.FromArgb(72,72,72) : Color.FromArgb(214,214,214); } }
  public override Color ToolStripDropDownBackground { get { return Bg; } }
  public override Color ImageMarginGradientBegin { get { return Bg; } }
  public override Color ImageMarginGradientMiddle { get { return Bg; } }
  public override Color ImageMarginGradientEnd { get { return Bg; } }
  public override Color MenuItemSelected { get { return Sel; } }
  public override Color MenuItemSelectedGradientBegin { get { return Sel; } }
  public override Color MenuItemSelectedGradientEnd { get { return Sel; } }
  public override Color MenuItemBorder { get { return Sel; } }
  public override Color MenuBorder { get { return Bd; } }
  public override Color SeparatorDark { get { return Bd; } }
  public override Color SeparatorLight { get { return Bd; } }
}
public class GlRender : ToolStripProfessionalRenderer {
  GlCores cores;
  public GlRender(GlCores t) : base(t) { cores = t; RoundedEdges = false; }
  // item marcado: só o tique na cor do texto, sem o quadrado azul claro do padrão
  protected override void OnRenderItemCheck(ToolStripItemImageRenderEventArgs e) {
    Rectangle r = e.ImageRectangle;
    e.Graphics.SmoothingMode = System.Drawing.Drawing2D.SmoothingMode.AntiAlias;
    using (var p = new Pen(e.Item.ForeColor, 1.8f)) e.Graphics.DrawLines(p, new Point[] {
      new Point(r.X + 3, r.Y + r.Height / 2), new Point(r.X + r.Width / 2 - 1, r.Y + r.Height - 4), new Point(r.Right - 3, r.Y + 4) });
  }
  // o destaque padrão sai azul claro mesmo no tema escuro: desenha com a cor da tabela
  protected override void OnRenderMenuItemBackground(ToolStripItemRenderEventArgs e) {
    if (!e.Item.Selected || !e.Item.Enabled) { base.OnRenderMenuItemBackground(e); return; }
    using (var b = new SolidBrush(cores.MenuItemSelected)) e.Graphics.FillRectangle(b, 2, 0, e.Item.Width - 4, e.Item.Height);
  }
}
public class GlLinha : Panel { public GlLinha() { this.DoubleBuffered = true; this.ResizeRedraw = true; } }
public static class GlDwm {
  [DllImport("dwmapi.dll")] static extern int DwmSetWindowAttribute(IntPtr h, int a, ref int v, int s);
  [DllImport("user32.dll")] static extern bool ReleaseCapture();
  [DllImport("user32.dll")] static extern IntPtr SendMessage(IntPtr h, int m, IntPtr w, IntPtr l);
  public static void Arrastar(IntPtr h) { ReleaseCapture(); SendMessage(h, 0xA1, (IntPtr)2, IntPtr.Zero); }
  public static void Round(IntPtr h) { int v = 2; DwmSetWindowAttribute(h, 33, ref v, 4); }
  [StructLayout(LayoutKind.Sequential)] public struct GlMargens { public int a, b, c, d; }
  [DllImport("dwmapi.dll")] static extern int DwmExtendFrameIntoClientArea(IntPtr h, ref GlMargens m);
  public static void Estilo(IntPtr h, bool dark, int borda) {
    int v = 2; DwmSetWindowAttribute(h, 33, ref v, 4);
    int d = dark ? 1 : 0; DwmSetWindowAttribute(h, 20, ref d, 4);
    DwmSetWindowAttribute(h, 34, ref borda, 4);
    GlMargens m = new GlMargens(); m.a = 1; m.b = 1; m.c = 1; m.d = 1; DwmExtendFrameIntoClientArea(h, ref m);
  }
}
"@

$Icones = @{}; $Pontos = @{}
function Icone($cor) {
  if (-not $Icones.ContainsKey($cor)) { $Icones[$cor] = [Drawing.Icon]::FromHandle((Farol $cor '#FFFFFF' 32).GetHicon()) }
  $Icones[$cor]
}
function Ponto($cor) {
  if (-not $Pontos.ContainsKey($cor)) {
    $b = [Drawing.Bitmap]::new(16, 16); $g = [Drawing.Graphics]::FromImage($b); $g.SmoothingMode = 'AntiAlias'
    $g.FillEllipse([Drawing.SolidBrush]::new([Drawing.ColorTranslator]::FromHtml($cor)), 3, 3, 10, 10); $g.Dispose(); $Pontos[$cor] = $b
  }
  $Pontos[$cor]
}

# silêncio: manual (menu) ou fora do horário configurado
$Soneca = [datetime]::MinValue; $Pend = [Collections.Generic.List[object]]::new()
function Fora-Do-Horario {
  $agora = Get-Date
  if ($SoDiasUteis -and $agora.DayOfWeek -in 'Saturday', 'Sunday') { return $true }
  if ($HorarioAvisos -match '^(\d{1,2}:\d{2})-(\d{1,2}:\d{2})$') {
    $t = $agora.TimeOfDay; return -not ($t -ge [timespan]$Matches[1] -and $t -lt [timespan]$Matches[2])
  }
  $false
}
function Silenciado { (Get-Date) -lt $Soneca -or (Fora-Do-Horario) }

# item dispensado no painel (✕) também não conta no ícone nem no menu, até mudar de estado
function Visivel($k) { $i = @($Sh.Painel | Where-Object { $_ -and $_.Key -eq $k })[0]; -not $i -or $Dispensados[$k] -ne $i.Estado }
function Estado {
  $f = @($Sh.Atual.GetEnumerator() | Where-Object { $_.Value.S -eq 'failed' -and (Visivel $(if ($_.Key -like 'mr|*') { "mr$($_.Key.Substring(3))" } else { "pp$($_.Key)" })) } | ForEach-Object { $_.Value })
  $rev = @($Sh.Rev | Where-Object { $_ -and (Visivel $_.K) }); $tds = @($Sh.Todos | Where-Object { $_ -and (Visivel $_.K) })
  $r = @($Sh.Atual.Values | Where-Object { $_.S -in $Rodando })
  [pscustomobject]@{ Falhos = $f; Rodando = $r; Rev = $rev; Todos = $tds
    Resumo = "Farol: $($f.Count) falha(s) · $($r.Count) rodando · $($rev.Count) revisar · $($tds.Count) To-Dos" }
}
function Texto-Resumo {
  $e = Estado; $l = [Collections.Generic.List[string]]::new()
  $l.Add("GitLab — $(Get-Date -f 'dd/MM HH:mm')")
  if ($e.Falhos.Count) { $l.Add('Pipelines com falha:'); $e.Falhos | ForEach-Object { $l.Add("- $($_.T)") } }
  if (@($Sh.Meus).Count) { $l.Add('Meus MRs abertos:'); $Sh.Meus | ForEach-Object { $l.Add("- $($_.T)") } }
  if ($e.Rev.Count) { $l.Add('Para revisar:'); $e.Rev | ForEach-Object { $l.Add("- $($_.T)") } }
  if ($l.Count -eq 1) { $l.Add('Tudo em dia.') }
  $l -join "`n"
}

function Add-Secao($m, $titulo, $itens, $corPadrao, $fg, $cinza) {
  $itens = @($itens); if ($itens.Count -eq 0) { return }
  $h = [Windows.Forms.ToolStripLabel]::new("$($titulo.ToUpper())   $($itens.Count)")
  $h.Font = [Drawing.Font]::new('Segoe UI', 8, [Drawing.FontStyle]::Bold); $h.ForeColor = $cinza; $h.Padding = [Windows.Forms.Padding]::new(6, 8, 6, 2)
  [void]$m.Items.Add($h)
  foreach ($i in ($itens | Select-Object -First 8)) {
    $t = [string]$i.T; if ($t.Length -gt 90) { $t = $t.Substring(0, 87) + '...' }
    $e = [Windows.Forms.ToolStripMenuItem]::new($t)
    $e.Tag = $i.U; $e.ToolTipText = [string]$i.T; $e.ForeColor = $fg; $e.Padding = [Windows.Forms.Padding]::new(2, 5, 2, 5)
    $e.Image = Ponto ($i.C ?? $corPadrao); $e.add_Click({ param($s, $a) Start-Process $s.Tag })
    [void]$m.Items.Add($e)
  }
  if ($itens.Count -gt 8) { $mais = [Windows.Forms.ToolStripLabel]::new("+ $($itens.Count - 8) ...  (abra no GitLab)"); $mais.ForeColor = $cinza; $mais.Padding = [Windows.Forms.Padding]::new(24, 0, 6, 2); [void]$m.Items.Add($mais) }
}
function Add-Acao($m, $texto, $fg, $acao) {
  $e = [Windows.Forms.ToolStripMenuItem]::new($texto); $e.ForeColor = $fg; $e.Padding = [Windows.Forms.Padding]::new(2, 4, 2, 4); $e.add_Click($acao); [void]$m.Items.Add($e)
}
function Atualizar-Tray {
  $e = Estado; $semConexao = $Sh.Falhas -ge 2 -or ($Sh.Falhas -and -not $Sh.Ultima); $quieto = Silenciado
  $meuAgir = @($Sh.Painel | Where-Object { $_ -and $_.Sec -eq 'acao' -and $_.Ic -in 'ok', 'chg' -and $Dispensados[$_.Key] -ne $_.Estado })
  if ($semConexao)          { $cor = '#8A8A8A'; $tip = 'Farol: sem conexão' }
  elseif ($e.Falhos.Count)  { $cor = '#D93025'; $tip = $e.Resumo }
  elseif ($e.Rodando.Count) { $cor = '#F29900'; $tip = $e.Resumo }
  elseif ($e.Rev.Count -or $e.Todos.Count) { $cor = '#1A73E8'; $tip = $e.Resumo }
  elseif ($meuAgir.Count)   { $cor = '#1A73E8'; $tip = "Farol: $($meuAgir.Count) MR(s) seu(s) esperando você" }
  elseif (@($Sh.Meus).Count) { $cor = '#8E44AD'; $tip = "Farol: $(@($Sh.Meus).Count) MR(s) seu(s) aberto(s), aguardando" }
  else                      { $cor = '#188038'; $tip = $e.Resumo }
  if ($quieto) { $tip = "🔕 $tip" }
  $ni.Icon = Icone $cor
  $ni.Text = $tip.Substring(0, [Math]::Min(63, $tip.Length))

  $dark = (Get-ItemPropertyValue 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' 'AppsUseLightTheme' -ErrorAction SilentlyContinue) -eq 0
  $fg = if ($dark) { [Drawing.Color]::FromArgb(240, 240, 240) } else { [Drawing.Color]::FromArgb(32, 32, 32) }
  $cinza = if ($dark) { [Drawing.Color]::FromArgb(160, 160, 160) } else { [Drawing.Color]::FromArgb(110, 110, 110) }
  $tab = [GlCores]::new(); $tab.Dark = $dark
  $m = $ni.ContextMenuStrip
  $m.Renderer = [GlRender]::new($tab)
  $m.BackColor = if ($dark) { [Drawing.Color]::FromArgb(32, 32, 32) } else { [Drawing.Color]::FromArgb(252, 252, 252) }
  $m.Font = [Drawing.Font]::new('Segoe UI', 9.5); $m.ShowImageMargin = $true; $m.ShowItemToolTips = $true
  $m.MinimumSize = [Drawing.Size]::new(400, 0); $m.Padding = [Windows.Forms.Padding]::new(0, 4, 0, 4)
  $m.Items.Clear()

  $aviso = $null
  if ($semConexao) { $aviso = 'Sem conexão com o GitLab (VPN/rede?)' }
  elseif ($quieto -and (Get-Date) -lt $Soneca) { $aviso = "🔕 Avisos silenciados até $($Soneca.ToString('HH:mm'))" }
  elseif ($quieto) { $aviso = '🔕 Fora do horário: avisos retidos' }
  if ($aviso) { $of = [Windows.Forms.ToolStripLabel]::new($aviso); $of.ForeColor = $cinza; $of.Padding = [Windows.Forms.Padding]::new(6, 6, 6, 4); [void]$m.Items.Add($of) }
  $tem = $e.Falhos.Count + $e.Rodando.Count + $e.Rev.Count + $e.Todos.Count + @($Sh.Meus).Count
  if (-not $semConexao -and $tem -eq 0) { $ok = [Windows.Forms.ToolStripLabel]::new('✔  Tudo em dia'); $ok.ForeColor = $cinza; $ok.Padding = [Windows.Forms.Padding]::new(6, 8, 6, 8); [void]$m.Items.Add($ok) }
  Add-Secao $m 'Pipelines com falha' $e.Falhos '#D93025' $fg $cinza
  Add-Secao $m 'Pipelines rodando' $e.Rodando '#F29900' $fg $cinza
  Add-Secao $m 'Para revisar' $e.Rev '#1A73E8' $fg $cinza
  Add-Secao $m 'To-Dos' $e.Todos '#1A73E8' $fg $cinza
  Add-Secao $m 'Meus MRs abertos' $Sh.Meus '#8A8A8A' $fg $cinza
  [void]$m.Items.Add([Windows.Forms.ToolStripSeparator]::new())
  Add-Acao $m 'Abrir painel' $fg { Alternar-Painel }
  $mon = [Windows.Forms.ToolStripMenuItem]::new('Monitorar'); $mon.ForeColor = $fg; $mon.Padding = [Windows.Forms.Padding]::new(2, 4, 2, 4)
  foreach ($par in @(@('Pipelines', 'Pipelines'), @('MRs', 'Merge requests'), @('Issues', 'Issues'), @('Todos', 'To-Dos'))) {
    $sub = [Windows.Forms.ToolStripMenuItem]::new($par[1]); $sub.CheckOnClick = $true; $sub.Checked = [bool]$Sh.Mon[$par[0]]; $sub.Tag = $par[0]; $sub.ForeColor = $fg
    $sub.add_Click({ param($s, $a) $Sh.Mon[$s.Tag] = $s.Checked; try { $Sh.Mon | ConvertTo-Json -Compress | Set-Content $MonArq -Encoding UTF8 } catch {}; $Sh.Agora = $true })
    [void]$mon.DropDownItems.Add($sub)
  }
  [void]$m.Items.Add($mon)
  Add-Acao $m 'Atualizar agora' $fg { $Sh.Carregando = $true; $Sh.Agora = $true }
  Add-Acao $m 'Copiar resumo' $fg { Set-Clipboard (Texto-Resumo) }
  if ((Get-Date) -lt $Soneca) { Add-Acao $m 'Retomar avisos' $fg { $script:Soneca = [datetime]::MinValue; Atualizar-Tray } }
  else {
    Add-Acao $m 'Silenciar por 1 h' $fg { $script:Soneca = (Get-Date).AddHours(1); Atualizar-Tray }
    Add-Acao $m 'Silenciar por 3 h' $fg { $script:Soneca = (Get-Date).AddHours(3); Atualizar-Tray }
  }
  Add-Acao $m 'Abrir To-Dos no GitLab' $fg { Start-Process "$Raiz/dashboard/todos" }
  Add-Acao $m 'Abrir log' $fg { Start-Process notepad.exe $Cfg.Log }
  Add-Acao $m 'Sair' $fg { $Sh.Parar = $true; $ni.Visible = $false; [Windows.Forms.Application]::Exit() }
}

$ni = [Windows.Forms.NotifyIcon]::new()
$ni.ContextMenuStrip = [Windows.Forms.ContextMenuStrip]::new()
$ni.Icon = Icone '#8A8A8A'; $ni.Text = 'Farol: iniciando...'; $ni.Visible = $true
$ni.add_MouseClick({ param($s, $e)
  if ($e.Button -eq 'Left') { Alternar-Painel } })
$ni.ContextMenuStrip.add_Opened({ try { [GlDwm]::Round($ni.ContextMenuStrip.Handle) } catch {} })

# ======================= Painel (janela nativa, compacto) =======================
$Dispensados = @{}; $Tema = @{}; $ultimoHide = [datetime]::MinValue; $ultimoShow = [datetime]::MinValue
$AlturaMax = 560
$CorSt = @{ success='#2E9E5B'; failed='#D9534F'; running='#1A73E8'; pending='#1A73E8'; created='#1A73E8'; preparing='#1A73E8'; waiting_for_resource='#1A73E8'; scheduled='#1A73E8' }
$CorIc = @{ fail=@('#E8531F','✖'); ok=@('#2E9E5B','✔'); run=@('#1A73E8','▶'); mr=@('#4A90E2','⇄'); review=@('#8E44AD','⇄'); chg=@('#E0A100','✎'); info=@('#3B82F6','i') }
function Cor-Hex($h) { [Drawing.ColorTranslator]::FromHtml($h) }
function Rect-Redondo($g, $brush, $x, $y, $w, $h, $r) {
  $gp = [Drawing.Drawing2D.GraphicsPath]::new(); $d = $r * 2
  $gp.AddArc($x, $y, $d, $d, 180, 90); $gp.AddArc($x + $w - $d, $y, $d, $d, 270, 90); $gp.AddArc($x + $w - $d, $y + $h - $d, $d, $d, 0, 90); $gp.AddArc($x, $y + $h - $d, $d, $d, 90, 90)
  $gp.CloseFigure(); $g.FillPath($brush, $gp); $gp.Dispose()
}
$gMed = [Drawing.Graphics]::FromImage([Drawing.Bitmap]::new(1, 1)); $fSubMed = [Drawing.Font]::new('Segoe UI', 8.5)
function Larg-Sub($it, $w) { $nst = @($it.Stat | Where-Object { $_ }).Count; if ($null -ne $it.Prog) { $w - 44 - 140 } else { $w - 44 - (34 + 13 * $nst) } }
function Alt-Sub($ln, $tw) { [Math]::Min(45, [int][Math]::Ceiling($gMed.MeasureString($ln, $fSubMed, [int]$tw).Height)) }
function Altura-Linha($it, $w = 420) {
  $tw = Larg-Sub $it $w; $tot = 0
  foreach ($ln in (([string]$it.Sub) -split "`n" | Where-Object { $_ })) { $tot += (Alt-Sub $ln $tw) - 1 }
  [Math]::Max(46, 28 + $tot)
}
function Pintar-Linha($ctl, $e) {
  $it = $ctl.Tag; $g = $e.Graphics; $w = $ctl.Width; $h = $ctl.Height
  $g.SmoothingMode = 'AntiAlias'; $g.TextRenderingHint = 'ClearTypeGridFit'
  $ic = $CorIc[$it.Ic]; if (-not $ic) { $ic = $CorIc['info'] }
  Rect-Redondo $g ([Drawing.SolidBrush]::new((Cor-Hex $ic[0]))) 10 10 24 24 6
  $sf = [Drawing.StringFormat]::new(); $sf.Alignment = 'Center'; $sf.LineAlignment = 'Center'
  $g.DrawString($ic[1], [Drawing.Font]::new('Segoe UI Symbol', 12, [Drawing.FontStyle]::Bold, [Drawing.GraphicsUnit]::Pixel), [Drawing.Brushes]::White, [Drawing.RectangleF]::new(10, 11, 24, 24), $sf)
  $nst = @($it.Stat | Where-Object { $_ }).Count
  $tw = $w - 44 - (34 + 13 * $nst)
  $twSub = if ($null -ne $it.Prog) { $w - 44 - 140 } else { $tw }
  $sfT = [Drawing.StringFormat]::new(); $sfT.Trimming = 'EllipsisCharacter'; $sfT.FormatFlags = 'NoWrap'
  $sfS = [Drawing.StringFormat]::new(); $sfS.Trimming = 'EllipsisWord'
  $g.DrawString($it.T, [Drawing.Font]::new('Segoe UI', 9.5), [Drawing.SolidBrush]::new($Tema.Fg), [Drawing.RectangleF]::new(44, 6, $tw, 18), $sfT)
  $i = 0; $fSub = [Drawing.Font]::new('Segoe UI', 8.5); $bSub = [Drawing.SolidBrush]::new($Tema.Sub)
  $yy = 24
  foreach ($ln in (([string]$it.Sub) -split "`n" | Where-Object { $_ })) { $hh = Alt-Sub $ln $twSub; $g.DrawString($ln, $fSub, $bSub, [Drawing.RectangleF]::new(44, $yy, $twSub, $hh), $sfS); $yy += $hh - 1 }
  $st = @($it.Stat | Where-Object { $_ }); $x = $w - 30 - $st.Count * 13
  foreach ($s in $st) {
    $cor = $CorSt[[string]$s]; if (-not $cor) { $cor = '#8A8A8A' }
    Rect-Redondo $g ([Drawing.SolidBrush]::new((Cor-Hex $cor))) $x 9 10 10 2; $x += 13
  }
  if ($null -ne $it.Prog) {
    $bx = $w - 30 - 96
    Rect-Redondo $g ([Drawing.SolidBrush]::new($Tema.Line)) $bx 24 96 6 3
    Rect-Redondo $g ([Drawing.SolidBrush]::new((Cor-Hex '#2E9E5B'))) $bx 24 ([Math]::Max(6, [int](96 * $it.Prog))) 6 3
    $et = if ($it.Eta -match '~(\d+) min') { "~$($Matches[1]) min" } elseif ($it.Eta -match 'além') { 'além do normal' } else { '' }
    if ($et) { $sfR = [Drawing.StringFormat]::new(); $sfR.Alignment = 'Far'; $g.DrawString($et, [Drawing.Font]::new('Segoe UI', 7.5), $bSub, [Drawing.RectangleF]::new($bx - 10, 31, 106, 13), $sfR) }
  }
  $g.DrawLine([Drawing.Pen]::new($Tema.Line), 10, $h - 1, $w - 10, $h - 1)
}
$dica = [Windows.Forms.ToolTip]::new(); $LinhasAntigas = @()
function Nova-Linha($it, $larg) {
  $alt = Altura-Linha $it $larg
  $p = [GlLinha]::new(); $p.Width = $larg; $p.Height = $alt; $p.Margin = [Windows.Forms.Padding]::new(0); $p.Tag = $it; $p.BackColor = $Tema.Bg
  if ($it.Url) { $p.Cursor = 'Hand' }
  $p.add_Paint({ param($s, $e) Pintar-Linha $s $e })
  $p.add_MouseClick({ param($s, $e) if ($e.Button -eq 'Left' -and $s.Tag.Url) { Start-Process $s.Tag.Url } })
  $dica.SetToolTip($p, "$($it.T)`n$($it.Sub)")
  $p.add_MouseEnter({ param($s, $e) $s.BackColor = $Tema.Hover }); $p.add_MouseLeave({ param($s, $e) $s.BackColor = $Tema.Bg })
  if ($it.Sec -eq 'acao') {
    $b = [Windows.Forms.Button]::new(); $b.Text = '✕'; $b.FlatStyle = 'Flat'; $b.FlatAppearance.BorderSize = 0; $b.FlatAppearance.MouseOverBackColor = $Tema.Line
    $b.ForeColor = $Tema.Sub; $b.BackColor = $Tema.Bg; $b.Font = [Drawing.Font]::new('Segoe UI Symbol', 8); $b.Size = [Drawing.Size]::new(20, 20)
    $b.Location = [Drawing.Point]::new($larg - 26, 5); $b.Cursor = 'Hand'; $b.Tag = $it; $dica.SetToolTip($b, 'Dispensar até mudar')
    $b.add_Click({ param($s, $e) $script:Dispensados[$s.Tag.Key] = $s.Tag.Estado; Montar-Painel; Atualizar-Tray })
    $p.Controls.Add($b)
  }
  $p
}
function Posicionar {
  if ($script:posUsuario) {   # âncora = canto inferior direito: o painel cresce para cima
    $a = $script:posUsuario; $wa = [Windows.Forms.Screen]::FromPoint($a).WorkingArea
    $x = [Math]::Max($wa.Left, [Math]::Min($a.X - $form.Width, $wa.Right - $form.Width))
    $y = [Math]::Max($wa.Top, [Math]::Min($a.Y - $form.Height, $wa.Bottom - $form.Height))
    $form.Location = [Drawing.Point]::new($x, $y); return
  }
  $wa = [Windows.Forms.Screen]::PrimaryScreen.WorkingArea
  try { $form.Location = [Drawing.Point]::new($wa.Right - $form.Width - 8, $wa.Bottom - $form.Height - 8) } catch { Log "pos: $($_.Exception.Message)" }
}
function Montar-Painel {
  if (-not $form.Visible) { return }
  $dark = (Get-ItemPropertyValue 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' 'AppsUseLightTheme' -ErrorAction SilentlyContinue) -eq 0
  $script:Tema = if ($dark) { @{ Bg = (Cor-Hex '#2B3036'); Hover = (Cor-Hex '#333A41'); Head = (Cor-Hex '#3A4047'); Fg = (Cor-Hex '#F0F0F0'); Sub = (Cor-Hex '#AAB2BD'); Line = (Cor-Hex '#434A52') } }
                 else { @{ Bg = (Cor-Hex '#FFFFFF'); Hover = (Cor-Hex '#F3F6FA'); Head = (Cor-Hex '#EEF1F5'); Fg = (Cor-Hex '#1F2328'); Sub = (Cor-Hex '#656D76'); Line = (Cor-Hex '#D8DEE4') } }
  $form.BackColor = $Tema.Bg; $lista.BackColor = $Tema.Bg; $barra.BackColor = $Tema.Head; $rodape.BackColor = $Tema.Head; $rodape.ForeColor = $Tema.Sub; $abas.BackColor = $Tema.Head
  if ($AbaSel -ne 'todos' -and -not (@(Dados-Abas) | Where-Object { [string]$_.Id -eq $AbaSel })) { $script:AbaSel = 'todos' }
  $abas.Height = if (@(Dados-Abas).Count -gt 2) { 32 } else { 0 }
  $busca.BackColor = $Tema.Bg; $busca.ForeColor = $Tema.Fg; $btnAtualiza.ForeColor = $Tema.Fg; $btnAtualiza.BackColor = $Tema.Head; $btnAtualiza.FlatAppearance.BorderColor = $Tema.Line
  $q = $busca.Text.Trim()
  $caixaBusca.BackColor = $Tema.Head
  $caixaBusca.Height = if ($q -or (Itens-Visiveis).Count -gt 4) { 34 } else { 0 }   # busca só quando a lista é grande
  $rolAntes = -$lista.AutoScrollPosition.Y
  $ord = @{ fail = 0; chg = 0; ok = 1; review = 2; mr = 3; run = 4; info = 5 }
  $itens = @($Sh.Painel | Where-Object { $_ -and $Dispensados[$_.Key] -ne $_.Estado } | Where-Object { $AbaSel -eq 'todos' -or [string]$_.Proj -eq $AbaSel } | Where-Object { -not $q -or ("$($_.T) $($_.Sub)" -like "*$q*") } | Sort-Object { $ord[$_.Ic] })
  if ($AbaSel -eq 'todos' -and @(Dados-Abas).Count -gt 2) {   # vários projetos: cada linha diz o seu (se o título já não diz)
    $itens = @($itens | ForEach-Object {
      if ($_.PNome -and -not ([string]$_.T).Contains([string]$_.PNome)) { $c = $_.PSObject.Copy(); $c.Sub = "$($c.PNome)  ·  $($c.Sub)"; $c } else { $_ }
    })
  }
  # altura total estimada -> janela do tamanho do conteúdo (com limite e rolagem)
  $tot = 0; $secs = 0
  foreach ($sec in 'acao', 'obs') { $g = @($itens | Where-Object { $_.Sec -eq $sec }); if ($g.Count) { $secs++; $tot += 24; foreach ($it in $g) { $tot += (Altura-Linha $it) } } }
  if (-not $itens.Count) { $tot = 124 }
  $rolagem = ($tot + $barra.Height + $caixaBusca.Height + $abas.Height + $rodape.Height + 2) -gt $AlturaMax
  $form.Height = [int][Math]::Min($AlturaMax, [Math]::Max(90, $tot + $barra.Height + $caixaBusca.Height + $abas.Height + $rodape.Height + 2))
  $larg = $form.Width - 2 - $(if ($rolagem) { 17 } else { 0 })
  $lista.SuspendLayout()
  # libera os controles do redesenho anterior (os atuais ainda podem estar no meio de um clique)
  foreach ($cx in $script:LinhasAntigas) { $cx.Dispose() }
  $script:LinhasAntigas = @($lista.Controls); $dica.RemoveAll(); $dica.SetToolTip($btnAtualiza, 'Atualizar agora')
  $lista.Controls.Clear()
  foreach ($sec in 'acao', 'obs') {
    $grupo = @($itens | Where-Object { $_.Sec -eq $sec }); if (-not $grupo.Count) { continue }
    $hd = [Windows.Forms.Label]::new(); $hd.Text = "  $(if ($sec -eq 'acao') { 'AÇÃO' } else { 'OBSERVANDO' })   $($grupo.Count)"
    $hd.Width = $larg; $hd.Height = 24; $hd.Margin = [Windows.Forms.Padding]::new(0); $hd.TextAlign = 'MiddleLeft'
    $hd.Font = [Drawing.Font]::new('Segoe UI', 8, [Drawing.FontStyle]::Bold); $hd.ForeColor = $Tema.Sub; $hd.BackColor = $Tema.Head
    $lista.Controls.Add($hd)
    foreach ($it in $grupo) { $lista.Controls.Add((Nova-Linha $it $larg)) }
  }
  if (-not $itens.Count) { $lista.Controls.Add((Nova-Vazio $larg)) }
  $lista.ResumeLayout(); $lista.AutoScrollPosition = [Drawing.Point]::new(0, $rolAntes); $abas.Invalidate(); $barra.Invalidate(); Posicionar
}
# ---- cabeçalho, busca e estado vazio
function Itens-Visiveis { @($Sh.Painel | Where-Object { $_ -and $Dispensados[$_.Key] -ne $_.Estado }) }
function Situacao {
  $its = Itens-Visiveis
  $falhas = @($its | Where-Object { $_.Sec -eq 'acao' -and $_.Ic -eq 'fail' }).Count
  $acao = @($its | Where-Object { $_.Sec -eq 'acao' }).Count; $run = @($its | Where-Object { $_.Ic -eq 'run' }).Count
  if ($Sh.Versao -eq 0) { return @{ T = 'Carregando…'; C = '#8A8A8A' } }
  if ($Sh.Falhas -ge 1) { return @{ T = 'Sem conexão com o GitLab'; C = '#8A8A8A' } }
  $partes = @(); if ($acao) { $partes += "$acao para você" }; if ($run) { $partes += "$run rodando" }
  $cor = if ($falhas) { '#E5484D' } elseif ($run) { '#FFB020' } elseif ($acao) { '#4A90E2' } else { '#3DBE7B' }
  @{ T = $(if ($partes) { $partes -join '  ·  ' } else { 'Tudo em dia' }); C = $cor }
}
function Pintar-Cabecalho($ctl, $e) {
  $g = $e.Graphics; $g.SmoothingMode = 'AntiAlias'; $g.TextRenderingHint = 'ClearTypeGridFit'
  $s = Situacao; $img = Farol '#1F2A44' $s.C 64
  $g.InterpolationMode = 'HighQualityBicubic'; $g.DrawImage($img, 10, 9, 30, 30); $img.Dispose()
  $g.DrawString('Farol', [Drawing.Font]::new('Segoe UI Semibold', 10.5), [Drawing.SolidBrush]::new($Tema.Fg), 46, 5)
  $g.DrawString($s.T, [Drawing.Font]::new('Segoe UI', 8.25), [Drawing.SolidBrush]::new($Tema.Sub), 47, 25)
}
function Pintar-Vazio($ctl, $e) {
  $g = $e.Graphics; $g.SmoothingMode = 'AntiAlias'; $g.TextRenderingHint = 'ClearTypeGridFit'; $g.InterpolationMode = 'HighQualityBicubic'
  $s = Situacao; $w = $ctl.Width; $sf = [Drawing.StringFormat]::new(); $sf.Alignment = 'Center'
  $img = Farol '#1F2A44' $s.C 96; $g.DrawImage($img, [int](($w - 48) / 2), 16, 48, 48); $img.Dispose()
  $g.DrawString($ctl.Tag.T, [Drawing.Font]::new('Segoe UI Semibold', 10.5), [Drawing.SolidBrush]::new($Tema.Fg), [Drawing.RectangleF]::new(0, 72, $w, 22), $sf)
  $g.DrawString($ctl.Tag.D, [Drawing.Font]::new('Segoe UI', 8.5), [Drawing.SolidBrush]::new($Tema.Sub), [Drawing.RectangleF]::new(0, 95, $w, 18), $sf)
}
function Nova-Vazio($larg) {
  $n = @($Sh.Projetos | Where-Object { $_ }).Count
  $txt = if (-not $Sh.Ultima) { @{ T = 'Carregando…'; D = 'Buscando seus projetos no GitLab' } }
         elseif ($busca.Text.Trim()) { @{ T = 'Nada encontrado'; D = 'Tente outro termo' } }
         elseif (@($Sh.Painel | Where-Object { $_ }).Count) { @{ T = 'Tudo dispensado'; D = 'Volta a aparecer quando mudar' } }
         else { @{ T = 'Nada pendente'; D = "$n projeto(s) monitorado(s)" } }
  $v = [GlLinha]::new(); $v.Width = $larg; $v.Height = 124; $v.Margin = [Windows.Forms.Padding]::new(0); $v.BackColor = $Tema.Bg; $v.Tag = $txt
  $v.add_Paint({ param($s, $e) Pintar-Vazio $s $e }); $v
}
# ---- abas por projeto
$AbaSel = 'todos'; $AbaOff = 0; $AbaRects = @(); $AbaOverflow = $false
function Abrev-Nome($n) { $n = [string]$n; if ($n.Length -le 16) { $n } else { $n.Substring(0, 7) + '…' + $n.Substring($n.Length - 7) } }
function Dados-Abas {
  $mapa = @{}
  foreach ($i in @($Sh.Painel | Where-Object { $_ -and $_.Proj })) { if (-not $mapa.ContainsKey([string]$i.Proj)) { $mapa[[string]$i.Proj] = [string]$i.PNome } }
  $lst = @([pscustomobject]@{ Id = 'todos'; N = 'Todos' })
  $ordenados = @($mapa.Keys | ForEach-Object { [pscustomobject]@{ Id = $_; N = ($Cfg.Apelidos[$_] ?? $mapa[$_]) } } | Sort-Object N)
  $lst + $ordenados
}
function Contagem-Aba($id) {
  $its = @($Sh.Painel | Where-Object { $_ -and $_.Sec -eq 'acao' -and $Dispensados[$_.Key] -ne $_.Estado -and ($id -eq 'todos' -or [string]$_.Proj -eq $id) })
  [pscustomobject]@{ Falha = @($its | Where-Object { $_.Ic -eq 'fail' }).Count; Pend = $its.Count }
}
function Pintar-Abas($ctl, $e) {
  $g = $e.Graphics; $g.SmoothingMode = 'AntiAlias'; $g.TextRenderingHint = 'ClearTypeGridFit'
  $f = [Drawing.Font]::new('Segoe UI', 8.5); $fb = [Drawing.Font]::new('Segoe UI', 8.5, [Drawing.FontStyle]::Bold)
  $fn = [Drawing.Font]::new('Segoe UI', 7.5, [Drawing.FontStyle]::Bold)
  $x = 6 - $script:AbaOff; $rects = @()
  foreach ($a in @(Dados-Abas)) {
    $ct = Contagem-Aba ([string]$a.Id); $txt = Abrev-Nome $a.N
    $badge = if ($ct.Falha) { "$($ct.Falha)" } elseif ($ct.Pend) { "$($ct.Pend)" } else { '' }
    $w = [int]$g.MeasureString($txt, $f).Width + 14 + $(if ($badge) { 20 } else { 0 })
    $sel = ([string]$a.Id -eq $script:AbaSel)
    if ($sel) { Rect-Redondo $g ([Drawing.SolidBrush]::new($Tema.Bg)) $x 4 $w 25 6 }
    $g.DrawString($txt, $(if ($sel) { $fb } else { $f }), [Drawing.SolidBrush]::new($(if ($sel) { $Tema.Fg } else { $Tema.Sub })), ($x + 7), 8)
    if ($badge) {
      $bx = $x + $w - 19; $cor = if ($ct.Falha) { '#D9534F' } else { '#6B7480' }
      Rect-Redondo $g ([Drawing.SolidBrush]::new((Cor-Hex $cor))) $bx 9 14 14 7
      $sfc = [Drawing.StringFormat]::new(); $sfc.Alignment = 'Center'; $sfc.LineAlignment = 'Center'
      $g.DrawString($badge, $fn, [Drawing.Brushes]::White, [Drawing.RectangleF]::new($bx, 9, 14, 15), $sfc)
    }
    $rects += [pscustomobject]@{ Id = [string]$a.Id; X = $x; W = $w }; $x += $w + 4
  }
  $script:AbaRects = $rects; $total = $x + $script:AbaOff
  $script:AbaOverflow = $total -gt ($ctl.Width - 4)
  $max = if ($script:AbaOverflow) { [Math]::Max(0, $total - ($ctl.Width - 44)) } else { 0 }
  if ($script:AbaOff -gt $max) { $script:AbaOff = $max; $g.Clear($Tema.Head); Pintar-Abas $ctl $e; return }
  if ($script:AbaOverflow) {
    $max = [Math]::Max(0, $total - ($ctl.Width - 44)); if ($script:AbaOff -gt $max) { $script:AbaOff = $max }
    $g.FillRectangle([Drawing.SolidBrush]::new($Tema.Head), $ctl.Width - 40, 0, 40, $ctl.Height)
    $sfc = [Drawing.StringFormat]::new(); $sfc.Alignment = 'Center'; $sfc.LineAlignment = 'Center'; $bs = [Drawing.SolidBrush]::new($Tema.Sub); $fa = [Drawing.Font]::new('Segoe UI Symbol', 11, [Drawing.FontStyle]::Bold)
    $g.DrawString('‹', $fa, $bs, [Drawing.RectangleF]::new($ctl.Width - 40, 0, 20, $ctl.Height), $sfc); $g.DrawString('›', $fa, $bs, [Drawing.RectangleF]::new($ctl.Width - 20, 0, 20, $ctl.Height), $sfc)
  }
}
$abas = [GlLinha]::new(); $abas.Dock = 'Top'; $abas.Height = 32
$abas.add_Paint({ param($s, $e) Pintar-Abas $s $e })
$abas.add_MouseClick({ param($s, $e)
  if ($AbaOverflow -and $e.X -gt $s.Width - 40) { $dx = if ($e.X -lt $s.Width - 20) { -120 } else { 120 }; $script:AbaOff = [Math]::Max(0, $AbaOff + $dx); $s.Invalidate(); return }
  foreach ($r in $AbaRects) { if ($e.X -ge $r.X -and $e.X -le ($r.X + $r.W)) { $script:AbaSel = $r.Id; Montar-Painel; break } }
})
$form = [Windows.Forms.Form]::new(); $form.Text = 'GitLab'; $form.Size = [Drawing.Size]::new(420, 120); $form.StartPosition = 'Manual'
$form.ShowInTaskbar = $false; $form.FormBorderStyle = 'None'; $form.KeyPreview = $true; $form.TopMost = $true; $form.Font = [Drawing.Font]::new('Segoe UI', 9)
$barra = [GlLinha]::new(); $barra.Dock = 'Top'; $barra.Height = 48
$barra.add_Paint({ param($s, $e) Pintar-Cabecalho $s $e })
$caixaBusca = [Windows.Forms.Panel]::new(); $caixaBusca.Dock = 'Top'; $caixaBusca.Height = 0
$busca = [Windows.Forms.TextBox]::new(); $busca.Location = [Drawing.Point]::new(10, 6); $busca.Width = 398; $busca.PlaceholderText = 'Buscar...'; $busca.BorderStyle = 'FixedSingle'
$btnAtualiza = [Windows.Forms.Button]::new(); $btnAtualiza.Text = '⟳'; $btnAtualiza.FlatStyle = 'Flat'; $btnAtualiza.Location = [Drawing.Point]::new(378, 10); $btnAtualiza.Size = [Drawing.Size]::new(32, 28); $btnAtualiza.FlatAppearance.BorderSize = 0; $btnAtualiza.Cursor = 'Hand'
$dica.SetToolTip($btnAtualiza, 'Atualizar agora')
$barra.Controls.Add($btnAtualiza); $caixaBusca.Controls.Add($busca)
$lista = [Windows.Forms.FlowLayoutPanel]::new(); $lista.Dock = 'Fill'; $lista.FlowDirection = 'TopDown'; $lista.WrapContents = $false; $lista.AutoScroll = $true
$rodape = [Windows.Forms.Label]::new(); $rodape.Dock = 'Bottom'; $rodape.Height = 20; $rodape.TextAlign = 'MiddleRight'; $rodape.Font = [Drawing.Font]::new('Segoe UI', 7.5); $rodape.Padding = [Windows.Forms.Padding]::new(0, 0, 10, 0)
$form.Controls.Add($lista); $form.Controls.Add($rodape); $form.Controls.Add($abas); $form.Controls.Add($caixaBusca); $form.Controls.Add($barra)
$quadros = '◐', '◓', '◑', '◒'; $quadro = 0
function Atualizar-Rodape {
  if ($Sh.Carregando) { $script:quadro++; $btnAtualiza.Text = $quadros[$quadro % 4]; $rodape.Text = 'Atualizando…' }
  else {
    $btnAtualiza.Text = '⟳'; $hora = if ($Sh.Ultima) { $Sh.Ultima.ToString('HH:mm') } else { '--:--' }
    $rodape.Text = if ($Sh.Falhas -ge 1) { "Falha ao atualizar · dados de $hora" } else { "Atualizado às $hora" }
    $rodape.ForeColor = if ($Sh.Falhas -ge 1) { Cor-Hex '#E5484D' } else { $Tema.Sub }
  }
}
function Esconder-Painel { $script:ultimoHide = Get-Date; $form.Hide() }
function Alternar-Painel {
  if ($form.Visible) { Esconder-Painel; return }
  if (((Get-Date) - $ultimoHide).TotalMilliseconds -lt 400) { return }
  $script:ultimoShow = Get-Date; $form.Show()
  try { Montar-Painel } catch { Log "painel: $($_.Exception.Message) @ $($_.InvocationInfo.PositionMessage)" }
  try { $cl = $Tema.Line; $bd = [int]($cl.R + ($cl.G -shl 8) + ($cl.B -shl 16)); [GlDwm]::Estilo($form.Handle, ($Tema.Bg.GetBrightness() -lt 0.5), -2) } catch { Log "estilo: $($_.Exception.Message)" }
  $form.Activate()
}
$tBusca = [Windows.Forms.Timer]::new(); $tBusca.Interval = 250; $tBusca.add_Tick({ $tBusca.Stop(); Montar-Painel })
$busca.add_TextChanged({ $tBusca.Stop(); $tBusca.Start() })
$btnAtualiza.add_Click({ $Sh.Carregando = $true; $Sh.Agora = $true; Atualizar-Rodape })
$form.add_KeyDown({ param($s, $e) if ($e.KeyCode -eq 'Escape') { Esconder-Painel } })
function Arrastar-Painel {
  $antes = $form.Location; [GlDwm]::Arrastar($form.Handle)
  if ($form.Location -ne $antes) { $script:posUsuario = [Drawing.Point]::new($form.Right, $form.Bottom) }   # clique sem arrastar não fixa
}
$arrasta = { param($s, $e) if ($e.Button -eq 'Left') { Arrastar-Painel } }
foreach ($ctl in @($barra, $caixaBusca, $rodape, $lista)) { $ctl.add_MouseDown($arrasta) }
$abas.add_MouseDown({ param($s, $e)
  $sobre = $AbaOverflow -and $e.X -gt $s.Width - 40
  foreach ($r in $AbaRects) { if ($e.X -ge $r.X -and $e.X -le ($r.X + $r.W)) { $sobre = $true } }
  if (-not $sobre -and $e.Button -eq 'Left') { Arrastar-Painel }
})
$form.add_Deactivate({ if (((Get-Date) - $ultimoShow).TotalMilliseconds -gt 600) { Esconder-Painel } })
$form.add_FormClosing({ param($s, $e) if ($e.CloseReason -eq 'UserClosing') { $e.Cancel = $true; Esconder-Painel } })
# motor em thread de fundo
$Motor_ps = $null; $proxTentativa = Get-Date
function Start-Motor {
  $rs = [runspacefactory]::CreateRunspace(); $rs.ApartmentState = 'MTA'; $rs.Open()
  $p = [powershell]::Create(); $p.Runspace = $rs
  [void]$p.AddScript($Motor.ToString()).AddArgument($Sh).AddArgument($Cfg)
  [void]$p.BeginInvoke(); $script:Motor_ps = $p
}
$verUI = -1; $avisouOff = $false; $silAnterior = $null
$timer = [Windows.Forms.Timer]::new(); $timer.Interval = 1000
$timer.add_Tick({
  if ($Janela -and $Janela.HasExited) { Log 'tarefa parada; encerrando'; $Sh.Parar = $true; $ni.Visible = $false; [Windows.Forms.Application]::Exit(); return }
  try {
    # motor vivo?
    if ($Motor_ps.InvocationStateInfo.State -ne 'Running' -and (Get-Date) -gt $proxTentativa) {
      Log "motor parou ($($Motor_ps.InvocationStateInfo.Reason.Message)); reiniciando"; $script:proxTentativa = (Get-Date).AddMinutes(1); Start-Motor
    }
    # avisos da fila: entrega ou retém
    $it = $null; $lote = @(); while ($Sh.Fila.TryDequeue([ref]$it)) { $lote += $it }
    $quieto = Silenciado
    if ($lote.Count) { if ($quieto) { $Pend.AddRange($lote) } else { Despachar $lote } }
    if (-not $quieto -and $Pend.Count) {
      if ($Pend.Count -le $MaxToasts) { Despachar $Pend.ToArray() } else { Enviar-Toast "🔕 $($Pend.Count) avisos enquanto silenciado" (($Pend | ForEach-Object { "$($_.T): $($_.X -replace "`n.*",'')" }) -join "`n") "$Raiz/dashboard/todos" }
      $Pend.Clear()
    }
    # conexão
    if ($Sh.Falhas -ge 5 -and -not $avisouOff) { Enviar-Toast 'GitLab inacessível' 'Verifique VPN/rede/token. Tentando de novo.' $null; $script:avisouOff = $true }
    elseif ($Sh.Falhas -eq 0 -and $avisouOff) { Enviar-Toast 'GitLab voltou' 'Notificações retomadas.' $null; $script:avisouOff = $false }
    # redesenha quando há dado novo ou mudou o silêncio
    if ($Sh.Versao -ne $verUI -or $quieto -ne $silAnterior) { $script:verUI = $Sh.Versao; $script:silAnterior = $quieto; Atualizar-Tray; Montar-Painel }
    if ($form.Visible) { Atualizar-Rodape }
  } catch { Log "ui: $($_.Exception.Message)" }
})
Log 'iniciado'
Start-Motor
$timer.Start()
[Windows.Forms.Application]::Run()
$Sh.Parar = $true; $ni.Dispose()
