#!/usr/bin/env python3
"""PVSCOM Karaokê - ponte do QR Code (roda na máquina da Oracle, atrás do Caddy).

Cada karaokê abre uma conexão de saída em /_ponte (código + senha próprios).
O celular entra por /k/<código>/ e a ponte repassa os pedidos e o controle (WebSocket) para aquele karaokê.
Não guarda nada além do código e do resumo (hash) da senha de cada karaokê.
"""
import asyncio, base64, hashlib, json, os, re, secrets, time
from aiohttp import web, WSMsgType

PORTA = int(os.environ.get("PONTE_PORTA", "8090"))
REGISTRO = os.environ.get("PONTE_REGISTRO", "/var/lib/pvscom-ponte/registro.json")
CODIGO = re.compile(r"^[a-z0-9]{6,12}$")

karaokes = {}      # código -> Karaoke conectado
registro = {}      # código -> hash da senha


def carregar():
    global registro
    try:
        with open(REGISTRO) as f:
            registro = json.load(f)
    except Exception:
        registro = {}


def salvar():
    os.makedirs(os.path.dirname(REGISTRO), exist_ok=True)
    tmp = REGISTRO + ".tmp"
    with open(tmp, "w") as f:
        json.dump(registro, f)
    os.replace(tmp, REGISTRO)


class Karaoke:
    def __init__(self, ws):
        self.ws = ws
        self.pedidos = {}   # sid -> Future (resposta HTTP)
        self.celulares = {} # sid -> WebSocket do celular
        self.trava = asyncio.Lock()

    async def enviar(self, msg):
        async with self.trava:
            await self.ws.send_str(json.dumps(msg))


PAGINA_DESLIGADO = """<!doctype html><html lang="pt-br"><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1"><meta http-equiv="refresh" content="5">
<title>PVSCOM Karaokê</title>
<body style="margin:0;background:#121418;color:#e6e8ec;font:18px system-ui,sans-serif;display:flex;min-height:100vh;align-items:center;justify-content:center;text-align:center;padding:20px">
<div><div style="font-size:56px">🎤</div><h2 style="margin:10px 0">O karaokê está desligado ou reiniciando</h2>
<p style="color:#8a919e">Esta página tenta de novo sozinha a cada 5 segundos.</p></div></body></html>"""


async def ponte(request):
    """Conexão do karaokê."""
    codigo = request.headers.get("X-Ponte-Id", "")
    senha = request.headers.get("X-Ponte-Token", "")
    if not CODIGO.match(codigo) or len(senha) < 20:
        return web.Response(status=400, text="pedido inválido")
    resumo = hashlib.sha256(senha.encode()).hexdigest()
    if codigo in registro and not secrets.compare_digest(registro[codigo], resumo):
        return web.Response(status=403, text="código já usado por outro karaokê")
    if codigo not in registro:
        registro[codigo] = resumo
        salvar()
        print(f"novo karaokê: {codigo}", flush=True)

    ws = web.WebSocketResponse(heartbeat=25, max_msg_size=32 * 1024 * 1024)
    await ws.prepare(request)
    antigo = karaokes.get(codigo)
    if antigo:
        await antigo.ws.close()
    k = Karaoke(ws)
    karaokes[codigo] = k
    print(f"conectado: {codigo}", flush=True)
    try:
        async for m in ws:
            if m.type != WSMsgType.TEXT:
                continue
            try:
                msg = json.loads(m.data)
            except Exception:
                continue
            t, sid = msg.get("t"), msg.get("s", "")
            if t == "res" and sid in k.pedidos:
                k.pedidos.pop(sid).set_result(msg)
            elif t == "msg" and sid in k.celulares:
                try:
                    await k.celulares[sid].send_str(msg.get("d", ""))
                except Exception:
                    pass
            elif t == "close" and sid in k.celulares:
                await k.celulares.pop(sid).close()
    finally:
        if karaokes.get(codigo) is k:
            del karaokes[codigo]
        for f in k.pedidos.values():
            if not f.done():
                f.cancel()
        for c in list(k.celulares.values()):
            await c.close()
        print(f"desconectado: {codigo}", flush=True)
    return ws


async def celular(request):
    """Página e controle do celular: /k/<código>/..."""
    codigo = request.match_info["codigo"].lower()
    resto = request.match_info.get("resto", "")
    if not CODIGO.match(codigo):
        raise web.HTTPNotFound()
    if request.path == f"/k/{request.match_info['codigo']}":
        raise web.HTTPMovedPermanently(f"/k/{codigo}/" + (("?" + request.query_string) if request.query_string else ""))
    k = karaokes.get(codigo)
    caminho = "/" + resto + (("?" + request.query_string) if request.query_string else "")

    if request.headers.get("Upgrade", "").lower() == "websocket":
        if not k:
            raise web.HTTPServiceUnavailable()
        ws = web.WebSocketResponse(heartbeat=25)
        await ws.prepare(request)
        sid = secrets.token_hex(8)
        k.celulares[sid] = ws
        await k.enviar({"t": "open", "s": sid, "p": caminho})
        try:
            async for m in ws:
                if m.type == WSMsgType.TEXT:
                    await k.enviar({"t": "msg", "s": sid, "d": m.data})
        except Exception:
            pass
        finally:
            if k.celulares.pop(sid, None) is not None:
                try:
                    await k.enviar({"t": "close", "s": sid})
                except Exception:
                    pass
        return ws

    if request.method != "GET":
        raise web.HTTPMethodNotAllowed(request.method, ["GET"])
    if not k:
        return web.Response(text=PAGINA_DESLIGADO, content_type="text/html", headers={"Cache-Control": "no-store"})
    sid = secrets.token_hex(8)
    fut = asyncio.get_running_loop().create_future()
    k.pedidos[sid] = fut
    try:
        await k.enviar({"t": "req", "s": sid, "m": "GET", "p": caminho})
        res = await asyncio.wait_for(fut, 25)
    except Exception:
        k.pedidos.pop(sid, None)
        return web.Response(text=PAGINA_DESLIGADO, content_type="text/html", headers={"Cache-Control": "no-store"})
    corpo = base64.b64decode(res.get("b", ""))
    tipo = res.get("ct", "application/octet-stream")
    cabecalhos = {"Cache-Control": "no-store" if tipo.startswith("text/html") else "max-age=86400"}
    return web.Response(status=int(res.get("c", 502)), body=corpo, headers={**cabecalhos, "Content-Type": tipo})


async def inicio(request):
    return web.Response(text=f"PVSCOM Karaokê - ponte ativa ({len(karaokes)} karaokê(s) conectado(s)).")


def main():
    carregar()
    app = web.Application()
    app.router.add_get("/_ponte", ponte)
    app.router.add_get("/", inicio)
    app.router.add_route("*", "/k/{codigo}", celular)
    app.router.add_route("*", "/k/{codigo}/{resto:.*}", celular)
    web.run_app(app, host="127.0.0.1", port=PORTA, print=lambda *_: print(f"ponte na porta {PORTA}", flush=True))


if __name__ == "__main__":
    main()
