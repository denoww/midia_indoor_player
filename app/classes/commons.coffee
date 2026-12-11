fs = require 'fs'
pathMod = require 'path'
{parseTvId} = require './seguranca'


global.restartApp = ->
  scPrint.warning '-----------------------------------------'
  scPrint.warning 'Reiniciando app...'
  scPrint.warning '-----------------------------------------'
  restartFile = require('path').resolve(process.cwd(), 'restart.js')
  shell = require("child_process").exec
  shell "touch #{restartFile}"

global.pastaPublic = -> "#{process.cwd()}/public"
global.getTvFolder = (tvId) -> "#{tvId}"
global.getTvFolderPublic = (tvId) -> "#{pastaPublic()}/#{getTvFolder(tvId)}"

# Listas de conteúdo de uma grade (ou de um item de playlist): toda chave
# `conteudo_*` que é Array. Antes eram fixas (`conteudo_superior` e
# `conteudo_mensagem`); com a tela dividida (ERP ticket #2447) chegam também
# `conteudo_regiao_2..4`, e lista fixa esquecia essas no warmup e nos feeds.
global.posicoesConteudo = (obj) ->
  return [] unless obj && typeof obj is 'object'
  (key for own key, val of obj when /^conteudo_/.test(key) and Array.isArray(val))


# Só subpastas com nome de TV (`^\d+$`), o mesmo filtro do
# warmupCacheFromDisk: public/ acumulou pastas com nome arbitrário vindas de
# tvId não validado (ex.: `null/`, "63`"), e o nome da pasta chegava a um
# comando de shell na limpeza.
getDirectories = (path) ->
  fs.readdirSync(path).filter (file) ->
    /^\d+$/.test(file) && fs.statSync(path + '/' + file).isDirectory()

global.apagarArquivosAntigosDaGrade = ->
  tvIdsPastas = getDirectories(pastaPublic())
  for tvId in tvIdsPastas
    global.feeds.apagarAntigos(tvId)
    global.grade.apagarAntigos(tvId)

# Apaga de public/<tvId>/<pasta>/ (recursivo, só arquivo regular — mesma
# semântica do `find -type f ! ( -name ... ) -delete` de antes) tudo que não
# está em `arquivosAtuais`. Sem shell: antes o caminho e os nomes de arquivo
# iam concatenados num comando `find`, injetável.
global.removerMidiasAntigas = (tvId, pasta, arquivosAtuais) ->
  tvId = parseTvId(tvId)
  return unless tvId and /^[a-z_]+$/.test(String(pasta))
  caminho = "#{getTvFolderPublic(tvId)}/#{pasta}/"
  console.log "tv #{tvId} - Verificando #{caminho}"

  manter = new Set(arquivosAtuais || [])
  apagar = (dir) ->
    for nome in fs.readdirSync(dir)
      full = pathMod.join(dir, nome)
      st = fs.lstatSync(full)
      if st.isDirectory()
        apagar(full)
      else if st.isFile() and !manter.has(nome)
        fs.unlinkSync(full)
    return

  try
    return unless fs.existsSync(caminho)
    apagar(caminho)
  catch error
    return global.logs.error "#{pasta} -> deleteOldImages #{error}", tags: class: pasta
  global.logs.create "tv #{tvId} - #{pasta} -> Midias antigas APAGADAS!"
