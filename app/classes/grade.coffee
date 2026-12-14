fs      = require 'fs'
path    = require 'path'
shell   = require 'shelljs'
request = require '../../lib/sc_request'
{parseTvId, parseDeviceId, criarLimitador} = require './seguranca'

baseUrl = "#{ENV.API_SERVER_URL}/publicidades"

# Teto de TVs no poll de 10 s (startCheckTvTimer). Cada id é um GET no Rails
# a cada 10 s; sem teto, varrer /download_new_content?tvId=1..N prendia N ids
# no timer até o restart (amplificação contra o RDS compartilhado).
MAX_TV_IDS = 5000
# Cooldown do getList disparado por cliente (/grade sem cache e
# /download_new_content): no máximo 1 a cada 60 s por TV.
GET_LIST_COOLDOWN_MS = 60 * 1000
# Grade rebaixada do Rails a cada 30 min mesmo sem `restart_player_em` novo.
# O ERP muda dado da grade sem mexer nesse campo (ex.: lote p05, 02/10/2026,
# trocou as URLs do S3 pelo CloudFront): o relay ficava com a grade de junho
# apontando pro S3 privado (403) e a imagem saía preta na TV (TV 69, 13/12).
# 1 GET por TV a cada 30 min; os arquivos já baixados não baixam de novo.
GRADE_REFRESH_MS = 30 * 60 * 1000

module.exports = ->
  ctrl =
    tvIds: []
    # Sem protótipo: a chave vem da rota (já validada por parseTvId); defesa
    # extra contra `__proto__` virar Object.prototype.
    data: Object.create(null)
    # tvId -> Date.now() do último 200 do Rails no getList.
    _gradeEm: Object.create(null)
    _cooldownGetList: criarLimitador(janelaMs: GET_LIST_COOLDOWN_MS, max: 1, teto: 20000, nome: 'getList')
    # folderKeys: ['images', 'videos', 'audios', 'feeds']
    folderKeys: ['images', 'videos', 'feeds']
    apagarFolder: (tvId) ->
      tvId = parseTvId(tvId)
      return unless tvId
      tvFolder = "#{getTvFolderPublic(tvId)}"
      if fs.existsSync(tvFolder)
        fs.rmSync(tvFolder, { recursive: true, force: true })

    createFolders: (tvId) ->
      tvId = parseTvId(tvId)
      return unless tvId
      folders = []
      tvFolder = "#{getTvFolderPublic(tvId)}"
      folders.push tvFolder
      for it in @folderKeys
        folders.push "#{tvFolder}/#{it}/"

      for folder in folders
        if !fs.existsSync(folder)
          fs.mkdirSync(folder, { recursive: true })
      return
    checkTv: (tvId) ->
      # Server-side timer (web.coffee não chama daqui — é o setInterval
      # 10s lá embaixo). Per-tv, sem deviceId — o relay agrega devices
      # sob o mesmo tvId no cache local e não rastreia individualmente.
      # Pra rastreio per-device, o caminho é o JS do player bater 3s no
      # /check_tv com deviceId, que o web.coffee propaga upstream quando
      # tem app_versao (Corpflix Android) ou loga no console (todos).
      url = "#{baseUrl}/check_tv.json?id=#{tvId}"
      # Silenciado por default — ver `verboseLog` em web.coffee. Roda a
      # cada 10s × 30 TVs = 3 linhas/s. 95% do volume do MIDIAINDOOR-out.log.
      console.log "cloud #{url}" if process.env.DEBUG_VERBOSE_LOG == '1'
      request url, (error, response, body)=>
        if error || response?.statusCode != 200
          return
        resp = JSON.parse(body)
        return if @_restartGrade(resp)
        @_refreshGradeVencida(tvId)
    _refreshGradeVencida: (tvId) ->
      return unless Date.now() - (@_gradeEm[tvId] || 0) > GRADE_REFRESH_MS
      # Marca antes do request: com o Rails fora, tenta de novo só daqui a
      # 30 min (e não a cada tick de 10 s).
      @_gradeEm[tvId] = Date.now()
      @getList(tvId)
    # Põe a TV no poll de 10 s. Só TV confirmada (200 do Rails com grade) ou
    # já conhecida (grade.json em disco). Teto MAX_TV_IDS.
    adicionarTvId: (tvId) ->
      tvId = parseTvId(tvId)
      return false unless tvId
      return true if tvId in @tvIds
      if @tvIds.length >= MAX_TV_IDS
        global.logs.create "Grade -> teto de #{MAX_TV_IDS} TVs no checkTv atingido; tv #{tvId} fora do poll"
        return false
      @tvIds.push(tvId)
      true

    # getList pedido por cliente (rota pública): 1 a cada 60 s por TV.
    # Retorna false quando caiu no cooldown (não chamou o Rails).
    getListComCooldown: (tvId, opt={}) ->
      tvId = parseTvId(tvId)
      return false unless tvId
      return false unless @_cooldownGetList.permitir(tvId)
      @getList(tvId, opt)
      true

    getList: (tvId, opt={}) ->
      tvId = parseTvId(tvId)
      return unless tvId
      deviceId = parseDeviceId(opt.deviceId)

      # Pasta só para TV que já existe aqui (ou depois do 200 do Rails, lá
      # embaixo): tvId inexistente não cria mais 4 diretórios por request.
      pastaExistia = fs.existsSync(getTvFolderPublic(tvId))
      if opt.refazerArquivos
        @apagarFolder(tvId)
      @createFolders(tvId) if pastaExistia

      # Fase 1 do roadmap "Tv has many devices" (corpflix/ROADMAP.md):
      # propaga deviceId upstream pro Rails quando o caller passou em
      # opt. Permite o Rails ver qual device pediu a grade (ex: das 20
      # devices da tv_id=64, qual delas reiniciou agora). Backward
      # compat: sem opt.deviceId, URL fica idêntica ao que era antes.
      url = "#{baseUrl}/grade.json?id=#{encodeURIComponent(tvId)}"
      url += "&deviceId=#{encodeURIComponent(deviceId)}" if deviceId
      global.logs.create "URL: #{url}"

      # TV com grade.json em disco já é conhecida: entra no poll mesmo com o
      # ERP fora (senão pararia de receber restart_player até o restart).
      conhecida = @getDataOffline(tvId)
      @adicionarTvId(tvId) if conhecida
      @data[tvId].offline = true

      request url, (error, response, body)=>
        if error || response?.statusCode != 200
          erro = 'Request Failed.'
          erro += " Status Code: #{response.statusCode}." if response?.statusCode
          erro += " #{error}" if error
          global.logs.create "Grade -> getList -> #{erro}"
          global.feeds.getList(tvId)
          return

        @data[tvId].offline = false
        jsonData = JSON.parse(body)
        @_gradeEm[tvId] = Date.now()

        if Object.empty(jsonData || {})
          return global.logs.create 'Grade -> Erro: Não existe Dados da Grade!'

        @createFolders(tvId)
        @adicionarTvId(tvId)

        atualizarPlayer = global.versao_player? &&
          global.versao_player != jsonData.versao_player

        scPrint.success "============================"
        scPrint.success "cliente_id: #{jsonData.cliente_id}"
        scPrint.success "tv_id: #{tvId}"
        scPrint.success "============================"

        console.log "entrou em @handlelist(jsonData)"
        @handlelist(jsonData)
        console.log "entrou em saveLogo"
        @saveLogo(tvId, jsonData.logo_url)
        console.log "entrou em saveDataJson"
        @saveDataJson(tvId)

        # global.versionsControl.exec(atualizarPlayer)
        console.log "entrou em getList"
        global.feeds.getList(tvId)
    _restartGrade: (opt) ->
      # opt.restart_player = true
      # console.log 'xxxxxxxxxxxxxxxxxxxxxxxxxxx'
      # console.log opt.restart_player
      tvId = opt.id
      return unless tvId
      dataTv = @data[tvId] || {}
      if opt.restart_player_em != dataTv.restart_player_em
        # # scPrint.warning tvId
        # global.restart_tv_ids ||= []
        # global.restart_tv_ids.push parseInt(tvId)
        scPrint.warning "Baixando nova grade de TV ##{tvId}:"
        @getList(tvId, refazerArquivos: true)
        return true
      false

    handlelist: (jsonData)->
      tvId = jsonData.id

      tvPath = getTvFolder(tvId)
      tvPath = tvPath.split('\\').join('/') if process.platform == 'win32'

      global.versao_player = jsonData.versao_player

      @data[tvId] =
        id:        tvId
        cor:       jsonData.cor
        path:      tvPath
        layout:    jsonData.layout
        orientacao: jsonData.orientacao
        # Tela dividida em 2..4 regiões (ERP ticket #2447). Vazio/false em
        # layout legado — o front cai no CSS fixo de sempre. Cada região
        # traz `posicao` + geometria em % (x, y, w, h) da área de conteúdo.
        layout_regioes: jsonData.layout_regioes || []
        layout_barra:   jsonData.layout_barra ? true
        cidade:    jsonData.cidade
        offline:   false
        resolucao: jsonData.resolucao
        informacoes: jsonData.informacoes
        # versao_player: jsonData.versao_player
        # current_version: global.versionsControl?.currentVersion
        restart_player_em: jsonData.restart_player_em
        # `audio_enabled` (Boolean): vem do ERP por TV. Default false em todo
        # stack (ERP → relay → player → bridge Android) — overwhelmingly
        # mute é o que prédio/academia/clínica querem; áudio é opt-in
        # explícito do admin. `?? false` cobre payloads antigos que ainda
        # não trazem o campo.
        audio_enabled: jsonData.audio_enabled ? false

        # Schedule de tela ligada/desligada — vem do ERP por TV pra
        # proteger painel contra burn-in fora do horário comercial.
        #
        # Defaults industry-standard pra digital signage residencial
        # (lobby de prédio / academia / clínica): janela 06:00-23:00,
        # 7 dias, schedule LIGADO. 7h de descanso noturno (23h-6h)
        # cobre o período de tráfego mínimo na maioria dos prédios e
        # protege o painel sem impactar visibilidade.
        #
        # Sites 24/7 (portaria 24h, hospital, etc.) explicitam
        # `screen_schedule_enabled=false` na grade do ERP — opt-out
        # explícito > opt-in implícito (TVs sem config sensata por
        # default seriam o caminho que mais queima painel).
        #
        # Quando ativo, JS roda tick a cada 60s checando dia/hora
        # local; fora da janela, pinta overlay preto fullscreen +
        # chama setScreenActive(false) no bridge (Android para
        # ExoPlayer e esconde WebView). Voltar pra dentro da janela
        # remove overlay e dispara playVideoFramed do próximo item.
        screen_schedule_enabled: jsonData.screen_schedule_enabled ? true
        screen_active_days:      jsonData.screen_active_days ? '1,2,3,4,5,6,7'
        screen_active_start:     jsonData.screen_active_start ? '06:00'
        screen_active_end:       jsonData.screen_active_end ? '23:00'

      @data[tvId].finance = jsonData.finance if jsonData.finance
      @data[tvId].weather = jsonData.weather if jsonData.weather

      for vinculo in (jsonData.vinculos || []).sortByField('ordem')
        continue unless vinculo.ativado

        item =
          id:         vinculo.id
          ordem:      vinculo.ordem
          titulo:     vinculo.titulo
          ativado:    vinculo.ativado
          horarios:   vinculo.horarios
          segundos:   vinculo.segundos
          tipo_midia: vinculo.tipo_midia

        console.log "tvId #{tvId} estou em handlelist #{vinculo.tipo_midia}"

        switch vinculo.tipo_midia
          when 'musica', 'midia' then @handleMidia(tvId, vinculo, item)
          when 'informativo'     then @handleInformativo(tvId, vinculo, item)
          when 'playlist'        then @handlePlaylist(tvId, vinculo, item)
          when 'mensagem'        then @handleMensagem(tvId, vinculo, item)
          when 'clima'           then @handleClima(tvId, vinculo, item)
          when 'feed'            then @handleFeed(tvId, vinculo, item)
      return
    handleMidia: (tvId, vinculo, item, lista=null)->
      console.log "estou em handleMidia vinculo: #{vinculo}"
      return unless vinculo.midia

      item.url      = vinculo.midia.original
      item.size     = vinculo.midia.size
      item.midia_id = vinculo.midia.id
      item.extensao = vinculo.midia.extension
      item.is_audio = vinculo.midia.is_audio
      item.is_image = vinculo.midia.is_image
      item.is_video = vinculo.midia.is_video

      pasta = "videos" if item.is_video
      pasta = "audios" if item.is_audio
      pasta = "images" if item.is_image
      item.pasta = pasta




      item.content_type = vinculo.midia.content_type
      # Cache-bust: ERP envia `versao_cache` (= anexo_updated_at.to_i). Inclui
      # no filename pra que web.coffee possa servir com Cache-Control: immutable
      # e o browser da TV não re-baixe ao reiniciar. Re-upload no admin muda
      # versao_cache → filename muda → URL muda → cache miss natural.
      # Sem versao_cache (ERP antigo): cai no nome legado `<id>.<ext>`.
      sufixoVersao = if vinculo.midia.versao_cache then "-v#{vinculo.midia.versao_cache}" else ''
      nome_arquivo = "#{vinculo.midia.id}#{sufixoVersao}.#{vinculo.midia.extension}"
      nome_arquivo = @ajustImageNameToWebp item if item.is_image

      item.nome_arquivo = nome_arquivo

      if nome_arquivo
        filePath = getTvFolder(tvId)
        filePath = "#{filePath}/#{pasta}" if pasta
        filePath = "#{filePath}/#{nome_arquivo}"
        item.filePath = filePath
        console.log "tvId #{tvId} fazendo Download de:"
        console.log item
        Download.exec(item)
      # item.saveOn = filePath

      lista ||= @data[tvId]
      lista[vinculo.posicao] ||= []
      item.filePath ||= item.url

      # item.arquivoUrl = item.url || item.filePath
      item.arquivoUrl = item.filePath

      @baixarReduzido(tvId, vinculo, item)

      lista[vinculo.posicao].push item


      return
    # Versão 540p do vídeo (ERP ticket #2447, `midia.reduzido`): a tela dividida
    # só toca 2 vídeos juntos na PROSB com um no decodificador de software, que
    # só aguenta 540p. Arquivo próprio (`<id>-r<versao>.mp4`) — nunca substitui
    # o original, que segue tocando em tela cheia/layout antigo.
    baixarReduzido: (tvId, vinculo, item) ->
      return unless item.is_video and vinculo.midia.reduzido and vinculo.midia.versao_reduzido
      nome = "#{vinculo.midia.id}-r#{vinculo.midia.versao_reduzido}.mp4"
      item.urlReduzido = vinculo.midia.reduzido
      item.filePathReduzido = "#{getTvFolder(tvId)}/videos/#{nome}"
      item.arquivoUrlReduzido = item.filePathReduzido
      # Sem `size`: o tamanho do payload é o do ORIGINAL (o alreadyExists
      # compararia errado e baixaria de novo em todo refresh).
      Download.exec
        url: item.urlReduzido, filePath: item.filePathReduzido
        is_video: true, nome_arquivo: nome
      return
    handleInformativo: (tvId, vinculo, item, lista=null)->
      return unless vinculo.mensagem

      item.mensagem = vinculo.mensagem
      lista ||= @data[tvId]
      lista[vinculo.posicao] ||= []
      lista[vinculo.posicao].push item
      return
    handlePlaylist: (tvId, vinculo, item)->
      playlist = vinculo.playlist
      return if playlist?.ativado == false

      playlist.vinculos ||= []
      return if playlist.vinculos.empty()

      for vinc in playlist.vinculos.sortByField('ordem')
        continue unless vinc.ativado

        subItem =
          id:         vinc.id
          ordem:      vinc.ordem
          titulo:     vinc.titulo
          ativado:    vinc.ativado
          horarios:   vinc.horarios
          segundos:   vinc.segundos
          tipo_midia: vinc.tipo_midia

        switch vinc.tipo_midia
          when 'midia' then @handleMidia(tvId, vinc, subItem, item)
          when 'clima' then @handleClima(tvId, vinc, subItem, item)
          when 'feed'  then @handleFeed(tvId, vinc, subItem, item)
          when 'informativo' then @handleInformativo(tvId, vinc, subItem, item)
          when 'mensagem'  then @handleMensagem(tvId, vinc, subItem)

      @data[tvId][vinculo.posicao] ||= []
      @data[tvId][vinculo.posicao].push item
      return
    handleMensagem: (tvId, vinculo, item)->
      return unless vinculo.mensagem
      item.mensagem = vinculo.mensagem.texto

      @data[tvId][vinculo.posicao] ||= []
      @data[tvId][vinculo.posicao].push item
      @data[tvId][vinculo.posicao] = @data[tvId][vinculo.posicao].unique()
      return
    handleClima: (tvId, vinculo, item, lista=null)->
      return unless vinculo.clima
      lista ||= @data[tvId]

      item.uf      = vinculo.clima.uf
      item.nome    = vinculo.clima.nome
      item.country = vinculo.clima.country
      lista[vinculo.posicao] ||= []
      lista[vinculo.posicao].push item
      return
    handleFeed: (tvId, vinculo, item, lista=null)->
      return unless vinculo.feed
      lista ||= @data[tvId]

      item.url       = vinculo.feed.url
      item.fonte     = vinculo.feed.fonte
      item.categoria = vinculo.feed.categoria
      lista[vinculo.posicao] ||= []
      lista[vinculo.posicao].push item
      return
    ajustImageNameToWebp: (imageObj)->
      return null unless imageObj.nome_arquivo

      extension = imageObj.nome_arquivo.match(/\.jpg|\.jpeg|\.png|\.gif|\.webp/i)?[0] || ''
      imageNome = imageObj.nome_arquivo.split('/').pop().replace(extension, '').removeSpecialCharacters()
      # "#{imageNome}#{extension}"
      "#{imageNome}.webp"
    saveLogo: (tvId, downloadUrl)->
      logoObj = {}
      console.log "saveLogo tvId: #{tvId} url: #{downloadUrl}"
      return unless downloadUrl
      nome_arquivo = @ajustImageNameToWebp(nome_arquivo: 'logo')
      filePath = "#{getTvFolder(tvId)}/#{nome_arquivo}"
      logoObj.filePath = filePath
      logoObj.url = downloadUrl

      # logoObj.arquivoUrl = downloadUrl || filePath
      logoObj.arquivoUrl = filePath


      @data[tvId].logo = logoObj

      params =
        tvId: tvId
        url: downloadUrl
        filePath: filePath
        is_logo: true
        nome_arquivo: nome_arquivo

      console.log "saveLogo Download: #{params}"
      Download.exec(params)
    saveDataJson: (tvId) ->
      dados = JSON.stringify @data[tvId], null, 2

      folder = getTvFolderPublic(tvId)
      if !fs.existsSync(folder)
        fs.mkdirSync(folder, { recursive: true })


      try
        fs.writeFile "#{folder}/grade.json", dados, (error)->
          return global.logs.error "Grade -> saveDataJson -> #{error}", tags: class: 'grade' if error
          global.logs.create 'Grade -> grade.json salvo com sucesso!'
      catch e
        global.logs.error "Grade -> saveDataJson -> #{e}", tags: class: 'grade'
      return
    # Retorna true se achou grade.json não vazio em disco (TV conhecida).
    getDataOffline: (tvId) ->
      tvId = parseTvId(tvId)
      return false unless tvId
      @data[tvId] ||= {}
      folder = getTvFolderPublic(tvId)

      console.log  "tv #{tvId} - pegando grade offline"
      achou = false
      try
        @data[tvId] = JSON.parse(fs.readFileSync("#{folder}/grade.json", 'utf8') || '{}')
        achou = !Object.empty(@data[tvId] || {})
      catch e
        global.logs.error "Grade -> getDataOffline -> #{e}", tags: class: 'grade'
      achou
    apagarAntigos: (tvId) ->
      pastas = {}

      pastasDeConteudoSuperior = ['images', 'videos']

      ###############################################
      # utilizando @folderKeys estava apagando os feeds
      # analisarPastas = @folderKeys
      analisarPastas = pastasDeConteudoSuperior
      ###############################################

      for pasta in analisarPastas
        pastas[pasta] = []

      @getDataOffline(tvId)
      @data ||= {}
      data = @data[tvId] || {}
      for posicao in posicoesConteudo(data)
       for it in (data[posicao] || [])
        for it2 in (it.conteudo_superior || [])
          pasta = it2.pasta
          nomeArquivo = it2.nome_arquivo
          if pasta && nomeArquivo
            # pastas[pasta] ||= []
            pastas[pasta].push nomeArquivo

      for pasta, arquivos of pastas
        # console.log pasta
        # console.log arquivos
        removerMidiasAntigas(tvId, pasta, arquivos)


    startCheckTvTimer: ->
      setInterval =>
        if process.env.DEBUG_VERBOSE_LOG == '1'
          console.log("=========================================================")
          console.log("Checar se grade mudou: chamar ctrl.checkTv de  #{@tvIds}")
          console.log("=========================================================")
        for tvId in @tvIds
          ctrl.checkTv(tvId)
      , 10000

    # Sanity check de boot: percorre todas as `public/<tvId>/grade.json` em
    # disco e re-enfileira via `Download.exec` qualquer item cujo arquivo
    # local esteja faltando. Idempotente — `Download.exec` faz `fs.stat`
    # interno e só baixa se ausente ou com tamanho divergente.
    #
    # Motivação: a EC2 relay vinha sendo rebootada em ciclos (perdendo a
    # fila in-memory do downloader) E o fluxo normal de re-download depende
    # de uma TV bater `/grade?tvId=X` PRIMEIRO ou alguém chamar
    # `/download_new_content`. Se a fila travasse com `ctrl.loading=true`
    # ou se a primeira chamada de `getList` falhasse silenciosamente upstream,
    # a TV ficava tela-preta indefinidamente até intervenção manual.
    # Incidente 2026-05-11: TV 63 ficou tela-preta pós-reboot 12:00 UTC com
    # `/63/videos/` literalmente vazia apesar de `grade.json` + `feeds/`
    # estarem atualizados; só restart manual do PM2 recuperou.
    #
    # Filtra `tvId` por `^\d+$` — `public/` acumulou subdirs com nomes
    # corrompidos (`null/`, `63\`/`, `123456789/`, etc) de requests com
    # tvId mal-formado; iterá-los só polui log.
    #
    # Roda fire-and-forget. Não bloqueia boot, não espera S3.
    warmupCacheFromDisk: ->
      try
        publicDir = pastaPublic()
        return unless fs.existsSync(publicDir)

        tvDirs = fs.readdirSync(publicDir).filter (name) ->
          /^\d+$/.test(name) &&
            fs.statSync(path.join(publicDir, name)).isDirectory()

        scPrint.warning "============================================"
        scPrint.warning "warmupCacheFromDisk: #{tvDirs.length} TVs em disco"
        scPrint.warning "============================================"

        enfileirados = 0
        for tvId in tvDirs
          gradePath = path.join(publicDir, tvId, 'grade.json')
          continue unless fs.existsSync(gradePath)

          # Popula @tvIds pra `startCheckTvTimer` já fazer `checkTv` dessas
          # TVs sem precisar esperar a primeira request bater. Sem isso, o
          # relay fica "burro" pós-reboot até cada TV se manifestar — janela
          # em que mudanças no ERP (restart_player_em) podem passar
          # despercebidas.
          tvIdInt = parseInt(tvId)
          @adicionarTvId(tvIdInt)

          try
            gradeData = JSON.parse(fs.readFileSync(gradePath, 'utf8') || '{}')
          catch e
            global.logs?.error "warmupCacheFromDisk: grade.json inválido tv #{tvId} -> #{e}",
              tags: class: 'grade'
            continue

          @data[tvIdInt] ||= gradeData
          # Hidrata cache de feeds (RSS) do disco no boot. Sem isso o
          # cache em memória fica vazio pós-restart e o cliente recebe
          # `/feeds = {}`, disparando feedsObj.verificarNoticias() que
          # nukea todos os feeds do grade. Cura preventiva: feeds.json
          # do disco volta antes da primeira request do parque chegar.
          global.feeds?.getDataOffline?(tvIdInt)
          enfileirados += @_enfileirarFaltantes(tvId, gradeData)

        scPrint.warning "warmupCacheFromDisk: #{enfileirados} arquivos faltantes enfileirados"
      catch e
        global.logs?.error "warmupCacheFromDisk: #{e}", tags: class: 'grade'
      return

    # Percorre recursivamente `conteudo_superior` e `conteudo_mensagem` da
    # grade — playlists podem aninhar items dentro de items via `handlePlaylist`,
    # então é DFS. Pra cada item com `filePath`, verifica se existe em disco
    # com tamanho ok; se não, chama `Download.exec(item)`. Retorna número
    # de items enfileirados (pra log).
    _enfileirarFaltantes: (tvId, gradeData) ->
      enfileirados = 0
      visit = (item) =>
        return unless item && typeof item is 'object'
        # `filePath` = URL é imagem servida direto da CDN, não arquivo local.
        if item.filePath && item.url && !/^https?:\/\//i.test(item.filePath)
          fullPath = "#{pastaPublic()}/#{item.filePath}"
          precisa = true
          try
            if fs.existsSync(fullPath)
              stats = fs.statSync(fullPath)
              if item.size
                margem = 2
                precisa = !(stats.size <= (item.size + margem) &&
                            stats.size >= (item.size - margem))
              else
                precisa = stats.size <= 1024
          catch e
            precisa = true
          if precisa
            global.Download?.exec(item)
            enfileirados++
        if item.filePathReduzido && item.urlReduzido &&
            !fs.existsSync("#{pastaPublic()}/#{item.filePathReduzido}")
          global.Download?.exec
            url: item.urlReduzido, filePath: item.filePathReduzido
            is_video: true, nome_arquivo: item.filePathReduzido.split('/').pop()
          enfileirados++
        # DFS — playlists empurram sub-items dentro do próprio item via
        # `lista[posicao]` em handleMidia (ver grade.coffee:241).
        for key in posicoesConteudo(item)
          visit(sub) for sub in item[key]
        return

      for key in posicoesConteudo(gradeData)
        if Array.isArray(gradeData?[key])
          visit(it) for it in gradeData[key]

      # Logo também: o `saveLogo` só roda quando a grade é buscada de novo no
      # ERP (mudou `restart_player_em`). Se o download dele se perdeu (fila
      # zerada num restart), a TV ficava com o logo quebrado pra sempre.
      logo = gradeData?.logo
      if logo?.filePath && logo?.url && !fs.existsSync("#{pastaPublic()}/#{logo.filePath}")
        global.Download?.exec
          tvId: tvId, url: logo.url, filePath: logo.filePath
          is_logo: true, nome_arquivo: logo.filePath.split('/').pop()
        enfileirados++
      enfileirados
  global.grade = ctrl
