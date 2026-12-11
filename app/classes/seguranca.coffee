# seguranca.coffee — validação de entrada e limitadores das rotas públicas
# do relay (:4001/:4002 respondem da internet, sem autenticação).
#
# Módulo puro: sem efeito colateral no `require` (pode ser carregado por
# teste sem subir servidor).
#
# Por que existe (dez/2026):
#   - `tvId` cru virava chave de objeto e nome de pasta: `?tvId=__proto__`
#     poluía Object.prototype; `?tvId=../x` criava diretório fora de public/.
#   - `tvId`/`deviceId` crus iam concatenados na URL do Rails (injeção de
#     parâmetro).
#   - rotas que viram GET/POST no Rails (RDS compartilhado) não tinham teto.

# Inteiro positivo de até 7 dígitos. Tolerante a sufixo, igual ao parseInt
# que /check_tv e /download_new_content já faziam ('45/' → 45, ' 45 ' → 45):
# TV Chrome em quiosque com atalho mal digitado continua funcionando. Nunca
# deixa passar '__proto__', '..', NaN, 0 ou negativo. 8+ dígitos é recusado
# (não trunca '12345678' para a TV 1234567).
parseTvId = (v) ->
  m = String(v ? '').trim().match(/^(\d{1,7})(?!\d)/)
  n = if m then parseInt(m[1], 10) else 0
  if n > 0 then n else null

# ANDROID_ID (hex), UUID do localStorage e o "fallback-<ts>-<n>" do player.
# Fora do padrão vira ausente (null) — o Rails cai no device legacy da TV.
DEVICE_ID_RE = /^[A-Za-z0-9_.:-]{1,64}$/
parseDeviceId = (v) ->
  return null unless v?
  s = String(v)
  if DEVICE_ID_RE.test(s) then s else null

# IP para rate limit. Atrás do ALB, a ÚLTIMA entrada do X-Forwarded-For é a
# que o próprio ALB acrescentou (o cliente só controla as primeiras).
# Sem XFF (acesso direto/local): remoteAddress do socket.
ipDoCliente = (req) ->
  xff = req?.headers?['x-forwarded-for']
  xff = xff.join(',') if Array.isArray(xff)
  if xff
    partes = String(xff).split(',').map((s) -> s.trim()).filter((s) -> s)
    return partes[partes.length - 1] if partes.length
  req?.socket?.remoteAddress or req?.connection?.remoteAddress or 'desconhecido'

# Limitador de janela fixa por chave, em Map com teto de entradas.
#   permitir(chave) → true se ainda cabe na janela (e conta), false se não.
# Ao bater no teto: limpa as vencidas; se ainda cheio, descarta a mais antiga
# (Map preserva ordem de inserção). Sem isso o Map crescia sem limite com
# chaves inventadas.
criarLimitador = ({janelaMs, max, teto, nome}) ->
  max ?= 1
  teto ?= 20000
  mapa = new Map()
  ultimoAvisoTeto = 0
  limpar = (agora) ->
    mapa.forEach (v, k) -> mapa.delete(k) if agora - v.inicio >= janelaMs
    return
  permitir: (chave, agora = Date.now()) ->
    chave = String(chave)
    reg = mapa.get(chave)
    if reg and agora - reg.inicio < janelaMs
      return false if reg.n >= max
      reg.n++
      return true
    mapa.delete(chave) if reg
    if mapa.size >= teto
      limpar(agora)
      if mapa.size >= teto
        mapa.delete(mapa.keys().next().value)
        if agora - ultimoAvisoTeto > 60000
          ultimoAvisoTeto = agora
          console.log "[seguranca] limitador #{nome or ''} no teto (#{teto} entradas)"
    mapa.set(chave, inicio: agora, n: 1)
    true
  tamanho: -> mapa.size
  limparTudo: -> mapa.clear()

module.exports = {parseTvId, parseDeviceId, ipDoCliente, criarLimitador, DEVICE_ID_RE}
