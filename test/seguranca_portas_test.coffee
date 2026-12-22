# Teste das rotas públicas do relay (:4001/:4002) — itens MIP-1, 2, 5, 6, 7.
#
#   node -r coffeescript/register test/seguranca_portas_test.coffee
#
# Sobe o web.coffee de verdade (porta aleatória) contra um Rails FALSO local
# (http em 127.0.0.1), com cwd num diretório temporário (public/ de teste).
# Não toca em rede externa nem no public/ do repo.

assert = require 'assert'
http   = require 'http'
fs     = require 'fs'
os     = require 'os'
path   = require 'path'

RAIZ = path.join(__dirname, '..')
TMP  = fs.mkdtempSync(path.join(os.tmpdir(), 'mip-seg-'))
process.chdir(TMP)
fs.mkdirSync(path.join(TMP, 'public'))

# ---------- Rails falso ----------
railsReqs = []
rails = http.createServer (req, res) ->
  u = new URL(req.url, 'http://x')
  body = ''
  req.on 'data', (c) -> body += c
  req.on 'end', ->
    railsReqs.push {path: u.pathname, query: Object.fromEntries(u.searchParams), raw: req.url, bodyLen: body.length}
    id = u.searchParams.get('id')
    switch u.pathname
      when '/publicidades/grade.json'
        if id == '45' or id == '88'
          res.writeHead 200, 'Content-Type': 'application/json'
          return res.end JSON.stringify(id: parseInt(id), cliente_id: 1, vinculos: [], restart_player_em: 'x')
        if id == '77'
          res.writeHead 500
          return res.end 'erro'
        res.writeHead 404
        res.end '{}'
      when '/publicidades/crash_report'
        res.writeHead 200, 'Content-Type': 'application/json'
        res.end '{"id":1}'
      else
        res.writeHead 200, 'Content-Type': 'application/json'
        res.end '{}'

esperar = (ms) -> new Promise (r) -> setTimeout(r, ms)
esperarAte = (fn, ms = 5000) ->
  ini = Date.now()
  until fn()
    throw new Error('timeout esperando condição') if Date.now() - ini > ms
    await esperar(20)
  return

falhas = 0
casos = []
caso = (nome, fn) -> casos.push {nome, fn}

main = ->
  await new Promise (r) -> rails.listen(0, '127.0.0.1', r)
  global.ENV = {HTTP_PORT: 0, API_SERVER_URL: "http://127.0.0.1:#{rails.address().port}"}
  require path.join(RAIZ, 'lib/sc_node_tools')
  global.logs = {create: (->), error: (->), info: (->), warning: (->)}
  global.Download = {exec: ->}
  require path.join(RAIZ, 'app/classes/commons')
  require(path.join(RAIZ, 'app/classes/grade'))()
  require(path.join(RAIZ, 'app/classes/feeds'))()
  server = require(path.join(RAIZ, 'app/servers/web'))()
  await new Promise (r) -> if server.listening then r() else server.on('listening', r)
  base = "http://127.0.0.1:#{server.address().port}"
  get = (p, headers = {}) -> fetch("#{base}#{p}", {headers})
  seg = require path.join(RAIZ, 'app/classes/seguranca')

  # ================= MIP-1 =================
  caso 'parseTvId: aceita inteiro e sufixo; recusa o resto', ->
    {parseTvId} = seg
    assert.strictEqual parseTvId('45'), 45
    assert.strictEqual parseTvId(45), 45
    assert.strictEqual parseTvId('45/'), 45
    assert.strictEqual parseTvId(' 45 '), 45
    for v in ['__proto__', '../x', '..', '', null, undefined, 'abc', '0', '-3', 'NaN', 'constructor', '12345678']
      assert.strictEqual parseTvId(v), null, "deveria recusar #{JSON.stringify(v)}"

  caso 'parseDeviceId: ANDROID_ID, UUID e fallback passam; injeção vira null', ->
    {parseDeviceId} = seg
    assert.strictEqual parseDeviceId('a1b2c3d4e5f60718'), 'a1b2c3d4e5f60718'
    assert.strictEqual parseDeviceId('3f2b8c1e-9a4d-4e6f-8b7a-0c1d2e3f4a5b'), '3f2b8c1e-9a4d-4e6f-8b7a-0c1d2e3f4a5b'
    assert.strictEqual parseDeviceId('fallback-1700000000000-123456789'), 'fallback-1700000000000-123456789'
    assert.strictEqual parseDeviceId('x&id=9'), null
    assert.strictEqual parseDeviceId('a'.repeat(65)), null
    assert.strictEqual parseDeviceId(undefined), null

  caso '/grade?tvId=__proto__ → 400 e Object.prototype intacto', ->
    r = await get('/grade?tvId=__proto__')
    assert.strictEqual r.status, 400
    await esperar(100)
    assert.strictEqual ({}).offline, undefined
    assert.strictEqual Object.getPrototypeOf(global.grade.data), null
    assert.strictEqual Object.getPrototypeOf(global.feeds.data), null

  caso '/grade?tvId=../x → 400 e nenhum diretório criado', ->
    nome = "mipx#{process.pid}"
    r = await get("/grade?tvId=..%2F..%2F#{nome}")
    assert.strictEqual r.status, 400
    r = await get("/grade?tvId=../#{nome}")
    assert.strictEqual r.status, 400
    await esperar(100)
    assert.ok !fs.existsSync(path.join(TMP, nome))
    assert.ok !fs.existsSync(path.join(path.dirname(TMP), nome))
    assert.deepStrictEqual fs.readdirSync(path.join(TMP, 'public')), []

  caso 'guards de classe: createFolders/apagarFolder/getDataOffline recusam tvId ruim', ->
    global.grade.createFolders('../fora')
    assert.ok !fs.existsSync(path.join(TMP, 'fora'))
    assert.strictEqual global.grade.getDataOffline('__proto__'), false
    global.feeds.getDataOffline('__proto__')
    global.grade.apagarFolder('..')
    assert.ok fs.existsSync(path.join(TMP, 'public'))
    assert.strictEqual ({}).offline, undefined

  caso '/grade?tvId=45/ serve a grade da TV 45 (tolerante a sufixo)', ->
    r = await get('/grade?tvId=45/&deviceId=a1b2c3d4')
    assert.strictEqual r.status, 400   # 1ª vez: sem cache, dispara o getList (igual antes)
    await esperarAte -> global.grade.data[45]?.id == 45
    r = await get('/grade?tvId=45/')
    assert.strictEqual r.status, 200
    assert.strictEqual (await r.json()).id, 45
    req = railsReqs.find (x) -> x.path == '/publicidades/grade.json' and x.query.id == '45'
    assert.deepStrictEqual req.query, {id: '45', deviceId: 'a1b2c3d4'}
    assert.ok 45 in global.grade.tvIds
    assert.ok fs.existsSync(path.join(TMP, 'public/45/videos'))

  caso 'deviceId injetado não chega ao Rails (grade e tv_existe); tvId vai normalizado', ->
    await get('/grade?tvId=46&deviceId=' + encodeURIComponent('x&id=999'))
    await esperarAte -> railsReqs.some (x) -> x.path == '/publicidades/grade.json' and x.query.id == '46'
    req = railsReqs.find (x) -> x.path == '/publicidades/grade.json' and x.query.id == '46'
    assert.deepStrictEqual req.query, {id: '46'}

    r = await get('/tv_existe?tvId=12x&deviceId=' + encodeURIComponent('d&id=1'))
    assert.strictEqual r.status, 200
    req = railsReqs.filter((x) -> x.path == '/publicidades/tv_existe.json').pop()
    assert.deepStrictEqual req.query, {id: '12'}
    r = await get('/tv_existe?tvId=12&deviceId=3f2b8c1e-9a4d-4e6f-8b7a-0c1d2e3f4a5b')
    req = railsReqs.filter((x) -> x.path == '/publicidades/tv_existe.json').pop()
    assert.deepStrictEqual req.query, {id: '12', deviceId: '3f2b8c1e-9a4d-4e6f-8b7a-0c1d2e3f4a5b'}
    r = await get('/tv_existe?tvId=__proto__')
    assert.strictEqual r.status, 400

  caso 'tvId inválido → 400 em /feeds, /check_tv, /download_new_content e /crash_report', ->
    antes = railsReqs.length
    for p in ['/feeds?tvId=__proto__', '/check_tv?tvId=abc&app_versao=1', '/download_new_content?tvId=..']
      r = await get(p)
      assert.strictEqual r.status, 400, p
    r = await fetch("#{base}/crash_report?tvId=__proto__", method: 'POST', body: 'x', headers: {'Content-Type': 'text/plain'})
    assert.strictEqual r.status, 400
    await esperar(100)
    assert.strictEqual railsReqs.length, antes
    assert.strictEqual ({}).offline, undefined

  # ================= MIP-2 =================
  caso '1000 tvIds inexistentes não aumentam @tvIds nem criam pasta', ->
    tamanho = global.grade.tvIds.length
    antes = railsReqs.filter((x) -> x.path == '/publicidades/grade.json').length
    global.grade.getList(n) for n in [100000..100999]
    await esperarAte (-> railsReqs.filter((x) -> x.path == '/publicidades/grade.json').length >= antes + 1000), 15000
    await esperar(100)
    assert.strictEqual global.grade.tvIds.length, tamanho
    assert.ok !fs.existsSync(path.join(TMP, 'public/100000'))

  caso 'TV com grade.json em disco e Rails em 500 continua em @tvIds', ->
    fs.mkdirSync(path.join(TMP, 'public/77'), recursive: true)
    fs.writeFileSync(path.join(TMP, 'public/77/grade.json'), JSON.stringify(id: 77, conteudo_superior: []))
    global.grade.getList(77)
    assert.ok 77 in global.grade.tvIds
    await esperarAte -> railsReqs.some (x) -> x.path == '/publicidades/grade.json' and x.query.id == '77'
    await esperar(50)
    assert.ok 77 in global.grade.tvIds
    assert.strictEqual global.grade.data[77].offline, true

  caso 'cooldown de 60 s: 2º /download_new_content da mesma TV não chama o Rails', ->
    r1 = await get('/download_new_content?tvId=88')
    r2 = await get('/download_new_content?tvId=88')
    assert.strictEqual r1.status, 200
    assert.strictEqual r2.status, 200
    await esperar(200)
    n = railsReqs.filter((x) -> x.path == '/publicidades/grade.json' and x.query.id == '88').length
    assert.strictEqual n, 1

  caso 'teto de 5000 TVs no poll', ->
    salvo = global.grade.tvIds
    global.grade.tvIds = [1..5000]
    assert.strictEqual global.grade.adicionarTvId(9000001), false
    assert.strictEqual global.grade.tvIds.length, 5000
    assert.strictEqual global.grade.adicionarTvId(10), true   # já presente
    global.grade.tvIds = salvo

  # ================= MIP-5 =================
  caso 'telemetria: 1 encaminhamento a cada 5 min por (tvId, deviceId); resposta igual', ->
    contar = (dev) -> railsReqs.filter((x) -> x.path == '/publicidades/check_tv.json' and x.query.app_versao? and x.query.deviceId == dev).length
    for i in [1..3]
      r = await get('/check_tv?tvId=45&app_versao=3.2.77&deviceId=devA')
      assert.strictEqual r.status, 200
      assert.ok 'latestVersionCode' of (await r.json())
    r = await get('/check_tv?tvId=45&app_versao=3.2.77&deviceId=devB')
    assert.strictEqual r.status, 200
    await esperar(200)
    assert.strictEqual contar('devA'), 1
    assert.strictEqual contar('devB'), 1

  caso 'limitador: janela expira, teto descarta a mais antiga', ->
    l = seg.criarLimitador(janelaMs: 300000, max: 1, teto: 3)
    assert.ok l.permitir('a', 0)
    assert.ok !l.permitir('a', 299999)
    assert.ok l.permitir('a', 300000)
    l.permitir(k, 300001) for k in ['b', 'c', 'd', 'e']
    assert.ok l.tamanho() <= 3

  # ================= MIP-6 =================
  caso 'crash_report: 10/h por tvId → 11º é 429; corpo de 150 KB passa', ->
    corpo = 'x'.repeat(150 * 1024)
    status = []
    for i in [1..11]
      r = await fetch("#{base}/crash_report?tvId=300&deviceId=devA&app_versao=1",
        method: 'POST', body: corpo, headers: {'Content-Type': 'text/plain', 'X-Forwarded-For': "1.2.3.#{i}, 10.0.0.1"})
      status.push r.status
    assert.deepStrictEqual status, [200,200,200,200,200,200,200,200,200,200,429]
    ult = railsReqs.filter((x) -> x.path == '/publicidades/crash_report').pop()
    assert.strictEqual ult.bodyLen, corpo.length
    assert.deepStrictEqual ult.query, {tvId: '300', app_versao: '1', deviceId: 'devA'}

  caso 'crash_report: 30/h por IP pela ÚLTIMA entrada do XFF (1ª forjada não burla)', ->
    status = []
    for i in [0...31]
      tv = 400 + Math.floor(i / 5)
      r = await fetch("#{base}/crash_report?tvId=#{tv}",
        method: 'POST', body: 'crash', headers: {'Content-Type': 'text/plain', 'X-Forwarded-For': "forjado-#{i}, 10.0.0.2"})
      status.push r.status
    assert.strictEqual status.filter((s) -> s == 200).length, 30
    assert.strictEqual status[30], 429
    assert.strictEqual seg.ipDoCliente(headers: {'x-forwarded-for': '6.6.6.6, 10.0.0.9'}), '10.0.0.9'
    assert.strictEqual seg.ipDoCliente(headers: {}, socket: {remoteAddress: '::1'}), '::1'

  # ================= gzip + ETag em /feeds e /grade =================
  # http cru: o fetch do Node manda `cache-control: no-cache` junto com
  # If-None-Match (regra do fetch spec), o que anula o 304 — browser não faz isso.
  getCru = (p, headers) -> new Promise (ok, ko) ->
    http.get "#{base}#{p}", {headers}, (r) ->
      partes = []
      r.on 'data', (c) -> partes.push c
      r.on 'end', -> ok {status: r.statusCode, headers: r.headers, body: Buffer.concat(partes)}
    .on 'error', ko

  caso '/feeds: gzip quando aceito, corpo idêntico, ETag + 304 sem corpo', ->
    zlib = require 'zlib'
    noticias = ({titulo: "Notícia #{i} " + 'x'.repeat(80), link: "https://ex.com/#{i}"} for i in [0...500])
    global.feeds.data[46] = {noticias}
    esperado = JSON.stringify(global.feeds.data[46])
    cru = (headers) -> getCru '/feeds?tvId=46', headers
    sem = await cru {}
    assert.strictEqual sem.status, 200
    assert.strictEqual sem.headers['content-encoding'], undefined
    assert.strictEqual sem.body.toString('utf8'), esperado
    assert.match sem.headers['content-type'], /^text\/html/
    com = await cru {'Accept-Encoding': 'gzip, deflate, br'}
    assert.strictEqual com.status, 200
    assert.strictEqual com.headers['content-encoding'], 'gzip'
    assert.ok com.body.length < sem.body.length / 2
    assert.strictEqual zlib.gunzipSync(com.body).toString('utf8'), esperado
    assert.match com.headers.vary, /Accept-Encoding/
    assert.strictEqual com.headers['cache-control'], 'no-cache'
    assert.strictEqual com.headers.etag, sem.headers.etag
    r304 = await cru {'Accept-Encoding': 'gzip', 'If-None-Match': com.headers.etag}
    assert.strictEqual r304.status, 304
    assert.strictEqual r304.body.length, 0
    global.feeds.data[46].noticias[0].titulo = 'mudou'
    nova = await cru {'If-None-Match': com.headers.etag}
    assert.strictEqual nova.status, 200
    assert.notStrictEqual nova.headers.etag, com.headers.etag
    delete global.feeds.data[46]

  caso '/grade: mesmo envio com ETag/304 (resposta pequena sai sem gzip)', ->
    global.grade.data[47] = {id: 47, vinculos: []}
    r = await getCru '/grade?tvId=47', {'Accept-Encoding': 'gzip'}
    assert.strictEqual r.status, 200
    assert.deepStrictEqual JSON.parse(r.body.toString('utf8')), {id: 47, vinculos: []}
    assert.strictEqual r.headers['content-encoding'], undefined
    r2 = await getCru '/grade?tvId=47', {'If-None-Match': r.headers.etag}
    assert.strictEqual r2.status, 304
    delete global.grade.data[47]

  # ================= MIP-7 =================
  caso 'removerMidiasAntigas sem shell: apaga só o que não está na lista, nome malicioso não executa', ->
    dir = path.join(TMP, 'public/45/videos')
    fs.mkdirSync(dir, recursive: true)
    malicioso = "x';touch PWNED;'.mp4"
    fs.writeFileSync(path.join(dir, f), '1') for f in ['a.mp4', 'b.mp4', malicioso]
    global.removerMidiasAntigas(45, 'videos', ['a.mp4', "' -o -name '*"])
    assert.deepStrictEqual fs.readdirSync(dir), ['a.mp4']
    assert.ok !fs.existsSync(path.join(TMP, 'PWNED'))
    global.removerMidiasAntigas('a;touch PWNED2;', 'videos', [])
    assert.ok !fs.existsSync(path.join(TMP, 'PWNED2'))

  caso 'apagarArquivosAntigosDaGrade só visita pastas numéricas', ->
    fs.mkdirSync(path.join(TMP, 'public', 'a;touch PWNED3;'), recursive: true)
    fs.mkdirSync(path.join(TMP, 'public', 'null'), recursive: true)
    vistos = []
    [fa, ga] = [global.feeds.apagarAntigos, global.grade.apagarAntigos]
    global.feeds.apagarAntigos = (t) -> vistos.push t
    global.grade.apagarAntigos = (t) ->
    global.apagarArquivosAntigosDaGrade()
    [global.feeds.apagarAntigos, global.grade.apagarAntigos] = [fa, ga]
    assert.ok vistos.length > 0
    assert.ok vistos.every((t) -> /^\d+$/.test(t)), JSON.stringify(vistos)

  caso 'web.coffee sem npmCtrl / npm_run', ->
    src = fs.readFileSync(path.join(RAIZ, 'app/servers/web.coffee'), 'utf8')
    assert.ok !/npmCtrl|npm_run|npm run/.test(src)
    src = fs.readFileSync(path.join(RAIZ, 'app/classes/commons.coffee'), 'utf8')
    assert.ok !/shell\.exec|find #\{/.test(src)

  for {nome, fn} in casos
    try
      await fn()
      console.log "ok   - #{nome}"
    catch e
      falhas++
      console.log "FAIL - #{nome}\n       #{e.stack}"

  console.log "\n#{casos.length - falhas}/#{casos.length} ok"
  server.close()
  rails.close()
  fs.rmSync(TMP, recursive: true, force: true)
  process.exit(if falhas then 1 else 0)

main().catch (e) ->
  console.error e
  process.exit(1)
