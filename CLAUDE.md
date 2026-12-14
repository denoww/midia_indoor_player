# midia_indoor_player

App Node.js/CoffeeScript que exibe vídeos/imagens em TVs (sinalização indoor). Lê grade do ERP `seucondominio`, baixa mídia de S3 pra disco local, serve via Express na porta `:4001`, Chrome Kiosk na TV abre `http://localhost:4001?tvId=<id>`.

## Arquitetura — dual-mode

O **mesmo código** roda em dois lugares:

1. **TV (local-mode)** — Pi/PC com Chrome Kiosk. PM2 roda `server.coffee` em `localhost:4001`. `.env` tem `TV_ID=<n>` definido. Player se identifica como aquela TV específica. ⚠️ **A perna Raspberry Pi/Orange Pi deste modo está DESCONTINUADA (19/09/2026)** — sem manutenção real desde 2023, sem evidência de device vivo em produção. O parque atual é o app Android `corpflix` (repo `denoww/corpflix`); a frota Windows via Chrome kiosk continua viva (~30 TVs) mas se autopatcheia sozinha via Google, sem ação necessária aqui. Contexto: `ROADMAP_dependencias_criticas.md` item #26 (repo `seucondominio`).
2. **Cloud relay (multi-TV)** — EC2 `i-0c566e7d2cab061a0` (us-east-1d). PM2 roda o mesmo `server.coffee`, **sem `TV_ID` no `.env`**, expondo via ALB `seucondominio-web` (https:4002 + http:4001 → :4001). Atende as ~30 TVs que rodam só Chrome (sem player local) apontando pra esse host. Cache em `/var/lib/midia_indoor_player/public/<tv_id>/{videos,images,feeds}/` (~4GB).

Spike de egress 17-20h vem majoritariamente do cloud relay — TVs reiniciam, perdem cache do browser, re-baixam tudo da nuvem. Ver seção "Cache invalidation" abaixo.

## Deploy

**Não há CI/CD funcional** — os workflows `11_prod_build_image.yml` e `12_prod_restart_server.yml` estão **100% comentados**. Só `13_prod_ligar_load_balance.yml` é ativo, e ele apenas reanexa a EC2 ao ALB (não toca em código). Push em `master` não deploya nada.

### Cloud relay (i-0c566e7d2cab061a0)

**Caminho padrão (qualquer máquina, sem SSM próprio):**

| Workflow | O que faz |
|---|---|
| `gh workflow run 14_prod_restart_pm2.yml --repo denoww/midia_indoor_player --ref master` | `git pull` + `npm install` + **restart** do PM2 (zera a fila de download em memória) |
| `gh workflow run 15_prod_diagnostico_relay.yml --repo denoww/midia_indoor_player --ref master` | **só leitura**: carga, contagem de watchdog/erros de download, últimas linhas do log, arquivos da TV 72. Log: `gh api repos/denoww/midia_indoor_player/actions/jobs/<job>/logs` (o `gh run view --log` volta vazio) |
| `gh workflow run 16_prod_baixar_apk.yml --repo denoww/midia_indoor_player --ref master -f url=<presigned> -f nome=corpflix-X.Y.Z.apk -f sha256=<sha>` | põe um APK do Corpflix em `public/apks/<canal>/` a partir de URL presigned do S3 (prefixo `paperclip-mediaconvert-out/corpflix-deploy/`), conferindo o sha. Usado na release 3.2.76 — passo a passo em `corpflix/CLAUDE.md` |

Alternativa, se a sua credencial tiver SSM na instância (a de dev é negada), deploy manual via **SSM**:

```bash
CMD=$(aws ssm send-command \
  --instance-ids i-0c566e7d2cab061a0 \
  --document-name "AWS-RunShellScript" \
  --parameters 'commands=["cd /var/lib/midia_indoor_player && sudo -u ubuntu git pull && sudo -u ubuntu /home/ubuntu/.npm-global/bin/pm2 restart MIDIAINDOOR"]' \
  --query 'Command.CommandId' --output text)
sleep 8 && aws ssm get-command-invocation --instance-id i-0c566e7d2cab061a0 --command-id $CMD \
  --query '{Status:Status,Out:StandardOutputContent,Err:StandardErrorContent}' --output json
```

PM2 está no path do user `ubuntu` (`/home/ubuntu/.npm-global/bin/pm2`), não no PATH do root.

Alternativa (SSH se tiver a key `portaria_staging_ssh_pem_key`): `ssh ubuntu@52.55.231.172 "cd /var/lib/midia_indoor_player && git pull && pm2 restart MIDIAINDOOR"`.

### TVs com player local

Não há mecanismo automático. `tasks/update_daily.sh` e `tasks/update_repository.sh` estão comentados. Cada TV continua congelada na versão que estava quando rodou `tasks/install.sh`. Mudanças backwards-compatible (campos novos no payload do ERP, novos formatos de filename) **não quebram** TVs antigas — só não se beneficiam.

> Quando precisar atualizar TV local, SSH na TV → `cd /var/lib/midia_indoor_player; git pull; pm2 restart MIDIAINDOOR`. Sem automação.

## Egress / banda

Instância é multi-tenant (`scCameras,midia_indoor_player,socket-server-seucondominio,quickchart,erp_staging`) — `NetworkOut` do CloudWatch agrega todos. Baseline ~80 GB/dia, picos 200-800 GB/dia em dias de mass-restart de TVs. Custo us-east-1: $0.09/GB egress.

```bash
# Volume diário dos últimos 7 dias
aws cloudwatch get-metric-statistics --namespace AWS/EC2 --metric-name NetworkOut \
  --dimensions Name=InstanceId,Value=i-0c566e7d2cab061a0 \
  --start-time $(date -u -d '7 days ago' +%Y-%m-%dT%H:%M:%S) \
  --end-time $(date -u +%Y-%m-%dT%H:%M:%S) \
  --period 86400 --statistics Sum --query 'sort_by(Datapoints,&Timestamp)[*].[Timestamp,Sum]' --output text
```

## Cache invalidation — versionamento por filename

Vídeos baixados do S3 ficam em `public/<tvId>/videos/<midia_id>-v<anexo_updated_at>.<ext>`. O sufixo `-v<unix_ts>` vem do ERP (`Publicidade::Midia::Arquivo#to_frontend_obj` retorna `versao_cache: anexo_updated_at.to_i`).

Quando o admin re-uploada um arquivo, `anexo_updated_at` muda → próxima `grade.json` chega com filename novo → cloud server baixa a versão nova do S3, browser da TV vê URL nova e busca fresh. Arquivo antigo fica órfão no disco até cleanup manual.

`web.coffee` aplica `Cache-Control: max-age=31536000, immutable` apenas em arquivos cujo nome match `^.+-v\d+\.(mp4|webm|webp|jpg|jpeg|png|gif)$`. Arquivos sem versão (TVs antigas / payloads antigos do ERP) caem no `revalidateCache` (max-age=0) — backwards-compat preservado.

## Comandos úteis

| O que | Como |
|---|---|
| Logs PM2 do cloud | `aws ssm send-command ... --parameters 'commands=["tail -200 /home/ubuntu/.pm2/logs/MIDIAINDOOR-out.log"]'` |
| Tamanho do cache | `du -sh /var/lib/midia_indoor_player/public/` |
| Listar TVs ativas no relay | `ls /var/lib/midia_indoor_player/public/` (cada subdir = TV_ID) |
| Restart só | `sudo -u ubuntu /home/ubuntu/.npm-global/bin/pm2 restart MIDIAINDOOR` |

## Medições pendentes

### Verificar impacto do commit `abde089` no pico 17-20h

Deploy do `abde089` (cache imutável + filename versionado) no relay: **2026-04-26 ~13:01 local** (PM2 reiniciou). ERP `seucondominio` foi pareado com campo `versao_cache` no payload de `Publicidade::Midia::Arquivo#to_frontend_obj`.

**Baseline pré-deploy** (mediana de 12 dias normais, 12-22/abr, excluindo anomalias 23-24/abr):

| Janela | Mediana | P90 | Pior dia normal recente |
|---|---|---|---|
| 17-20h (total) | ~10–12 GB | ~56 GB | 25/abr: 65 GB |
| Dia inteiro | ~73 GB | ~99 GB | 22/abr: 90 GB |

**Como medir o "depois"** (rodar a partir de 2026-04-27, com a janela 17-20h de 26/abr fechada):

```bash
aws cloudwatch get-metric-statistics --namespace AWS/EC2 --metric-name NetworkOut \
  --dimensions Name=InstanceId,Value=i-0c566e7d2cab061a0 \
  --start-time $(date -u -d '14 days ago' +%Y-%m-%dT%H:%M:%S) \
  --end-time $(date -u +%Y-%m-%dT%H:%M:%S) \
  --period 3600 --statistics Sum \
  --query 'sort_by(Datapoints,&Timestamp)[*].[Timestamp,Sum]' --output text
```

Comparar **17-20h em local time (Brasil UTC-3)** dos dias pós-deploy (26/abr em diante) contra o baseline acima. Sucesso = mediana 17-20h cair pra ~5 GB ou menos. Sem mudança = `<video>` 200MB não está cacheando (ver caveat de Range requests + per-entry size cap do Chromium em `start_player.js:20` que não passa `--disk-cache-size`).

**Caveat dia 26/abr:** janela 11-12h teve 7-9 GB (4-5× P90 normal) **antes** do PM2 restart. Pode ser deploy do ERP propagando filenames novos via grade.json e relay re-baixando do S3 com código antigo, ou tráfego não-relacionado. Não confundir com efeito do commit.

## Tela dividida em 2..4 regiões (ERP ticket #2447, set/2026)

Layouts `grade-*` do ERP dividem a tela em regiões (ex.: Condomínio × Anúncios). O catálogo mora no ERP
(`Publicidade::Layouts`, repo `seucondominio`), e o payload traz `layout_regioes` (`[{posicao, x, y, w, h}]`,
em % da área de conteúdo) e `layout_barra`. **Layout novo de grade não pede deploy aqui**: a geometria vem
no payload e o player posiciona cada região de forma genérica.

- **Posições:** `conteudo_superior` (região 1), `conteudo_regiao_2..4`, `conteudo_mensagem` (barra). O relay
  (`grade.coffee`/`feeds.coffee`) enxerga todas via `posicoesConteudo(obj)` (`commons.coffee`) — ⛔ não volte a
  escrever lista fixa de posição: a lista fixa esquecia as regiões no warmup e nos feeds.
- **Front:** `criarTimeline(cfg)` (`player.coffee`) é a antiga `timelineConteudoSuperior`, agora fábrica. No
  legado continua existindo UMA instância com o nome de sempre; na grade, `timelinesRegioes[posicao]`. As setas
  e `corpflixNext/Prev` usam `timelinePrincipal()`.
- **Vídeo é recurso disputado — e na PROSB é UM por vez** (`videoSlots`). ☠️ Medido em 26/09/2026 na .197:
  2 decodificadores de hardware ao mesmo tempo (nativo + `<video>` HTML5, ou 2 nativos) travam o driver
  de vídeo da box — toda troca de vídeo seguinte dá `1003` até **reboot**; 1 HW + 1 software é estável mas
  o software roda 1080p a ~12 fps. Por isso `capacidade()` é **1** com o APK de campo (sem multi-slot) e
  o Corpflix 3.2.76+ anuncia `maxVideoSlots() = 1`. As partes **alternam**: quem fica sem vaga entra na
  fila `querendo` e tem a vez quando a vaga solta (sem isso a parte que só tem vídeo monopolizava); parte
  mista pula pro próximo item que não seja vídeo. Browser/kiosk sem bridge não tem teto.
  ⛔ Não suba o teto sem medir na PROSB **recargas** (troca de layout, edição da grade) — o regime estável
  com 2 vídeos passa; é a recarga que trava. Caminho pra 2 vídeos: vídeo no tamanho da parte (Onda 2 do
  `ROADMAP_layouts_regioes.md` no ERP) + medir o decodificador de software.
- **Antes de recarregar a página, `restartBrowser` solta todos os vídeos** (`liberarVideos`, PR #17).
- Parar vídeo numa região só para o slot DELA (parar o player único derrubaria o da vizinha).
- **Legado intocado:** o bloco `.content-player` antigo só ganhou `v-if="!regioesPlayer.length"`, e toda regra
  CSS nova casa só com `.layout-grade`. Validado em 25/09 com a TV voltando de grade pra `layout-2`.
- **Texto do feed escala pela largura da região** (`--esc = w/100`, inline): o CSS do feed é todo em `vw`.

## Armadilhas

- ☠️ **A fila de download é UMA só pra todas as TVs — todo caminho de saída do download tem que chamar o callback.** Se um caminho esquece, a fila para até o watchdog (`LOADING_WATCHDOG_MS`, 2 min) e o próximo item espera. Em 26/09/2026 o workflow 15 contou **529 watchdogs**: resposta não-200 chegava sem `error` e o `createLogError` saía sem callback; somado ao `encodeURI` dobrado (URL do ERP já vem codificada → 404) e ao warmup de boot enfileirando imagem cuja `filePath` é a própria URL, **vídeo novo de qualquer TV levava horas pra existir no relay** (sintoma: `https://midiaindoor.seucondominio.com.br:4002/<tv>/videos/<arquivo>` em 404 com a CDN em 200). Corrigido na PR #12. Imagem de grade sem `nome_arquivo` é servida direto da CDN (`filePath = url`) — não é arquivo local, `Download.exec` ignora. O logo da TV também é reposto pelo warmup de boot (PR #14); antes, logo perdido num restart só voltava quando `restart_player_em` mudasse.
- ☠️ **`onNativeVideoError` do APK antigo não diz de qual região é** — o player credita a quem tem o slot nativo NAQUELE instante. Na PROSB (26/09/2026, TV 72 `grade-2-v-barra`) isso virou ping-pong: uma região avançava, parava o próprio vídeo, o erro seguinte caía na outra… troca de item a cada ~2 s por 10+ min, sobrevivendo a force-stop do app (o `C2BqBuffer` do sistema também parado); **só o reboot da box limpou**. O erro era `1003 "Unexpected runtime error"` — assinatura do `ExoTimeoutException` do media3 (troca de superfície que passa de 2 s), não arquivo ruim. Defesa no player (PR #15): erro até `ERRO_POS_STOP_MS` (300 ms) depois de um stop nosso é ignorado, e `avancarPorErro` limita a 1 avanço por erro a cada 3 s por região. Medido depois do reboot: 10 min + 7 min com restart do relay no meio + 30 min, **0 erros**, 2 vídeos simultâneos (nativo + HTML5). Se reaparecer em campo, o conserto de raiz é o APK mandar o `slot` no callback (Onda 3 do ROADMAP de regiões no ERP).
- ☠️ **O ERP muda a grade sem mudar `restart_player_em`** (lote p05, 02/10/2026: URLs do S3 → CloudFront `d8odo0nidtkh4`). O relay só rebaixava a grade quando esse campo mudava, e 13 das 40 TVs ficaram com a grade de junho apontando pro S3 privado (403): imagem preta, vídeo tocando (TV 69, 13/12). Desde a PR deste conserto o relay rebaixa a grade de toda TV no poll a cada 30 min (`GRADE_REFRESH_MS`), sem apagar arquivos. ⛔ Não "conserte" o `ajustImageNameToWebp` devolvendo null em `handleMidia`: com nome, o relay baixaria a imagem e o `convertBufferToWebp` corta com `fit: cover` 1648×927 — a arte em pé sairia cortada (caso do Júlio, TV 74).
- **Log PM2 cresce sem rotação** — `MIDIAINDOOR-out.log` tem 6+GB e enche disco. Implementar `pm2 install pm2-logrotate` ou cron de truncate.
- **`restart.js` é arquivo vazio (0 bytes)** — não confiar nele.
- **Workflows 11/12 comentados** — push em master NÃO redeploy. Tem que SSM manual. Se for ativar CI, lembre que o `13` (load balance) é o único acionado pelo `10`.
- **PM2 prod não recompila CoffeeScript** — o script `compile_coffee` (`coffee -wc app/assets/**`) só roda em `npm start` (dev, com watcher). Em prod, PM2 só executa `server.coffee` via interpreter. Toda edit em `.coffee` exige recompilar local + commitar **ambos** `.coffee` e `.js`. Sem isso, `git pull` no SSM traz só os fontes e o `.js` servido pra WebView fica em build velho — sintoma típico: ETag/last-modified do `/javascripts/player.js` não muda apesar do deploy ter sucesso.
- **`@func = ...` em CoffeeScript vira `this.func` (escopo IIFE), não local var** — chamadas bare (`func(arg)`) de dentro de outras funções no mesmo arquivo resolvem como undefined silencioso (non-strict) ou ReferenceError (strict). Pra ficar acessível bare igual a `restartPlayerSeNecessario` & cia, declare **sem `@`**: `func = (arg) ->`. Validado em smoke-test 2026-05-02 — `@checkAppUpdate` definido com `@` nunca rodava apesar do JS compilado ter o código.
