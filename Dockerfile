FROM python:3.12-slim
RUN apt-get update && apt-get install -y --no-install-recommends ffmpeg fonts-dejavu-core && rm -rf /var/lib/apt/lists/*
RUN pip install --no-cache-dir edge-tts
WORKDIR /app
RUN cat > app.py <<'PYEOF'
import json, os, time, threading, subprocess, tempfile, urllib.request, urllib.parse
import xml.etree.ElementTree as ET
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from datetime import datetime, timezone

PORT = int(os.environ.get("PORT", "10000"))
HERE = os.path.dirname(os.path.abspath(__file__))
STATE = os.path.join(HERE, "state.json")
VID = os.path.join(HERE, "videos")
LOCK = threading.Lock(); BUSY = {"on": False}; SBUSY = {"on": False}
os.makedirs(VID, exist_ok=True)

EQUITIES = ["AAPL","MSFT","NVDA","AMZN","META","GOOGL","TSLA","AVGO","AMD","NFLX",
            "CRM","ORCL","ADBE","QCOM","INTC","MU","PLTR","SNOW","SHOP","COIN",
            "MSTR","UBER","ABNB","DIS","JPM","BAC","XOM","CVX","PFE","KO",
            "PEP","WMT","COST","SPY","QQQ","IWM","GLD","SLV","USO","TLT"]
UA = {"User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15"}
DEFAULTS = {"mode":"paper","risk":"equilibrado","paused":True,"auto_video":False,
            "ap_paper_key":"","ap_paper_secret":"","ap_live_key":"","ap_live_secret":"",
            "yt_client_id":"","yt_client_secret":"","yt_refresh":"","yt_privacy":"public",
            "llm_key":"","llm_model":"llama-3.3-70b","max_daily_loss":0.03}
PROFILE = {"conservador":0.5,"equilibrado":1.0,"agresivo":1.8}

AGENTS = [("vigia","Vigía","peina el mercado"),("analista","Analista","mide fuerza"),
          ("diablo","Abogado del diablo","busca el fallo"),("riesgo","Gestor de riesgo","calcula tamaño"),
          ("ejecutor","Ejecutor","manda órdenes"),("contable","Contable","cuadra la cuenta"),
          ("cazador","Cazador","rastrea lo viral"),("guionista","Guionista","arma el guion"),
          ("editor","Editor","monta el video"),("publicador","Publicador","sube a YouTube"),
          ("metricas","Métricas","lee visitas"),("coach","Coach","lo explica llano")]
ST = {a:{"s":"idle","m":"en espera","t":0} for a,_,_ in AGENTS}

def load():
    try:
        with open(STATE) as f:
            s = json.load(f)
            for k,v in DEFAULTS.items(): s["settings"].setdefault(k,v)
            s.setdefault("log",[]); s.setdefault("videos",[]); s.setdefault("trends",[])
            return s
    except Exception:
        return {"settings":dict(DEFAULTS),"log":[],"videos":[],"trends":[],"day":"","report":{}}

def save(s):
    try:
        with open(STATE,"w") as f: json.dump(s,f)
    except Exception: pass

def mark(a,st,m): ST[a]={"s":st,"m":m,"t":time.time()}

def logit(s,a,m):
    s["log"].insert(0,{"t":datetime.now().strftime("%H:%M:%S"),"a":a,"m":m})
    del s["log"][150:]; mark(a,"done",m)

def fetch(url,headers=None,data=None,method=None,timeout=25):
    r=urllib.request.Request(url,headers=headers or UA,data=data,method=method)
    with urllib.request.urlopen(r,timeout=timeout) as x:
        raw=x.read()
        try: return json.loads(raw.decode())
        except Exception: return raw

class Alpaca:
    def __init__(self,s):
        live=s["settings"]["mode"]=="live"
        self.base="https://api.alpaca.markets" if live else "https://paper-api.alpaca.markets"
        k=s["settings"]["ap_live_key" if live else "ap_paper_key"]
        sec=s["settings"]["ap_live_secret" if live else "ap_paper_secret"]
        self.h={"APCA-API-KEY-ID":k,"APCA-API-SECRET-KEY":sec,"Content-Type":"application/json"}
        self.ok=bool(k and sec)
    def get(self,p): return fetch(self.base+p,self.h)
    def post(self,p,b): return fetch(self.base+p,self.h,json.dumps(b).encode(),"POST")
    def delete(self,p): return fetch(self.base+p,self.h,method="DELETE")
    def clock(self):
        try: return self.get("/v2/clock")
        except Exception: return {"is_open":False}
    def account(self):
        try: return self.get("/v2/account")
        except Exception: return {}
    def positions(self):
        try: return self.get("/v2/positions")
        except Exception: return []
    def close_all(self):
        try: return self.delete("/v2/positions?cancel_orders=true")
        except Exception: return {}
    def order(self,sym,qty,side,typ="market",stop=None,limit=None):
        b={"symbol":sym,"qty":str(qty),"side":side,"type":typ,"time_in_force":"day" if typ=="market" else "gtc"}
        if stop: b["stop_price"]=round(stop,2)
        if limit: b["limit_price"]=round(limit,2)
        return self.post("/v2/orders",b)

def bars(sym):
    try:
        d=fetch(f"https://query1.finance.yahoo.com/v8/finance/chart/{urllib.parse.quote(sym)}?range=1y&interval=1d")
        q=d["chart"]["result"][0]["indicators"]["quote"][0]
        c=[x for x in q["close"] if x]; v=[x or 0 for x in q["volume"]]
        if len(c)<60: return None
        return {"c":c,"v":v,"p":c[-1]}
    except Exception: return None

def rsi(c,n=14):
    if len(c)<n+1: return 50.0
    g=[max(0,c[i]-c[i-1]) for i in range(1,len(c))]; l=[max(0,c[i-1]-c[i]) for i in range(1,len(c))]
    ag=sum(g[-n:])/n or 1e-9; al=sum(l[-n:])/n or 1e-9
    return 100-100/(1+ag/al)

def ema(c,n):
    k=2/(n+1); e=c[0]
    for x in c[1:]: e=x*k+e*(1-k)
    return e

def atr(c,n=14):
    tr=[abs(c[i]-c[i-1]) for i in range(1,len(c))]
    return sum(tr[-n:])/n if tr else c[-1]*0.02

def scan(s):
    out=[]
    for sym in EQUITIES:
        d=bars(sym)
        if not d: continue
        c=d["c"]; p=d["p"]; a=atr(c)
        if p<=0 or a/p<0.008: continue
        r=rsi(c); m=(p/c[-10]-1)*100; up=p>ema(c[-150:],50)
        vm=sum(d["v"][-30:])/30 or 1; sc=0.0
        if up: sc+=0.30
        if ema(c[-50:],20)>ema(c[-150:],50): sc+=0.15
        if 45<r<72: sc+=0.15
        if r>78: sc-=0.10
        if m>0: sc+=min(0.20,m/40)
        if d["v"][-1]/vm>1.2: sc+=0.10
        out.append({"symbol":sym,"price":p,"atr":a,"rsi":round(r,1),"mom":round(m,2),"conf":round(sc,2),"ok":sc>=0.45})
    out.sort(key=lambda x:x["conf"],reverse=True)
    return out

def desk(execute=True):
    if BUSY["on"]: return
    BUSY["on"]=True
    try:
        with LOCK:
            s=load(); st=s["settings"]; a=Alpaca(s)
            mark("vigia","work","peinando el mercado"); time.sleep(0.3)
            sigs=scan(s); valid=[x for x in sigs if x["ok"]]
            logit(s,"vigia",f"revisadas {len(sigs)} acciones, {len(valid)} con fuerza")
            mark("analista","work","midiendo"); time.sleep(0.2)
            for x in valid[:6]: logit(s,"analista",f"{x['symbol']} impulso {x['mom']}% RSI {x['rsi']} confianza {int(x['conf']*100)}%")
            mark("diablo","work","buscando el fallo"); time.sleep(0.2)
            keep=[]
            for x in valid[:6]:
                if x["rsi"]>76: logit(s,"diablo",f"{x['symbol']} descartada, RSI agotado")
                else: logit(s,"diablo",f"{x['symbol']} pasa"); keep.append(x)
            acc=a.account() if a.ok else {}
            try: eq=float(acc.get("equity",0))
            except Exception: eq=0
            pos=a.positions() if a.ok else []; clk=a.clock() if a.ok else {"is_open":False}
            mark("riesgo","work","calculando tamaño"); time.sleep(0.2)
            if not a.ok: logit(s,"riesgo","sin llaves de Alpaca, solo análisis")
            elif not clk.get("is_open"): logit(s,"riesgo","mercado cerrado, las órdenes esperan")
            elif st["paused"]: logit(s,"riesgo","bot detenido")
            elif len(pos)>=6: logit(s,"riesgo","tope de 6 posiciones")
            else:
                have={p["symbol"] for p in pos}
                for x in keep:
                    if len(pos)>=6: break
                    if x["symbol"] in have: continue
                    dist=x["atr"]*1.6
                    qty=round(min(eq*0.01*PROFILE.get(st["risk"],1)/dist, eq*0.22/x["price"]),4)
                    if qty*x["price"]<2: continue
                    mark("ejecutor","work","enviando orden"); time.sleep(0.2)
                    try:
                        a.order(x["symbol"],qty,"buy")
                        a.order(x["symbol"],qty,"sell","stop",stop=x["price"]-dist)
                        a.order(x["symbol"],qty,"sell","limit",limit=x["price"]+dist*2)
                        logit(s,"ejecutor",f"compra {x['symbol']} {qty} uds stop {x['price']-dist:.2f}")
                        pos.append({"symbol":x["symbol"]})
                    except Exception as e: logit(s,"ejecutor",f"{x['symbol']} rechazada: {str(e)[:50]}")
            mark("contable","work","cuadrando"); time.sleep(0.2)
            logit(s,"contable",f"patrimonio {eq:.2f} USD, {len(pos)} posiciones")
            s["report"]={"at":datetime.now(timezone.utc).isoformat(),"sigs":sigs[:20],"equity":round(eq,2)}
            save(s)
    finally: BUSY["on"]=False

def trends():
    out=[]
    try:
        d=fetch("https://api.coingecko.com/api/v3/search/trending",{"User-Agent":"kairos"})
        for c in d.get("coins",[])[:6]:
            it=c.get("item",{})
            out.append({"title":f"{it.get('name','?')} ({str(it.get('symbol','?')).upper()}) se dispara en búsquedas","sub":"cripto","ups":0,"com":0})
    except Exception: pass
    for url,sub in [("https://news.google.com/rss/search?q=bolsa+acciones+invertir&hl=es-419&gl=MX&ceid=MX:es-419","noticias"),
                    ("https://feeds.finance.yahoo.com/rss/2.0/headline?s=NVDA,TSLA,AAPL,BTC-USD&region=US&lang=en-US","yahoo")]:
        try:
            raw=fetch(url,{"User-Agent":"Mozilla/5.0"})
            for i,it in enumerate(ET.fromstring(raw).iter("item")):
                t=(it.findtext("title") or "").strip()
                if t: out.append({"title":t[:150],"sub":sub,"ups":0,"com":0})
                if i>7: break
        except Exception: pass
    return out[:12]

def llm(sys_p,usr,s):
    if not s["settings"].get("llm_key"): return None
    try:
        b=json.dumps({"model":s["settings"]["llm_model"],"temperature":0.6,
            "messages":[{"role":"system","content":sys_p},{"role":"user","content":usr}]}).encode()
        r=fetch("https://api.venice.ai/api/v1/chat/completions",
            {"Content-Type":"application/json","Authorization":"Bearer "+s["settings"]["llm_key"]},b,"POST",90)
        return r["choices"][0]["message"]["content"]
    except Exception: return None

FONT="/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf"
def wrap(t,n=20):
    line,out="",[]
    for w in t.split():
        if len(line)+len(w)+1<=n: line=(line+" "+w).strip()
        else: out.append(line); line=w
    if line: out.append(line)
    return out

def scene(i,title,body,d,dur):
    tf=os.path.join(d,f"t{i}.txt"); bf=os.path.join(d,f"b{i}.txt")
    open(tf,"w").write(title); open(bf,"w").write("\n".join(wrap(body)))
    out=os.path.join(d,f"s{i}.mp4")
    vf=(f"drawtext=fontfile={FONT}:textfile={tf}:fontcolor=0x3ddc97:fontsize=72:x=(w-text_w)/2:y=380,"
        f"drawtext=fontfile={FONT}:textfile={bf}:fontcolor=white:fontsize=54:line_spacing=24:x=(w-text_w)/2:y=600,"
        f"drawtext=fontfile={FONT}:text=KAIROS:fontcolor=0x2b4252:fontsize=40:x=(w-text_w)/2:y=1780")
    subprocess.run(["ffmpeg","-y","-f","lavfi","-i",f"color=c=0x050d14:s=1080x1920:d={dur}","-vf",vf,
        "-c:v","libx264","-pix_fmt","yuv420p","-r","30",out],capture_output=True)
    return out

def studio():
    if SBUSY["on"]: return
    SBUSY["on"]=True
    try:
        with LOCK:
            s=load()
            mark("cazador","work","rastreando fuentes"); time.sleep(0.3)
            tr=trends()
            if not tr:
                rep=(s.get("report") or {}).get("sigs") or []
                tr=[{"title":f"{x['symbol']} con impulso {x['mom']}% y RSI {x['rsi']}","sub":"mercado","ups":0,"com":0} for x in rep[:5]]
                logit(s,"cazador",f"fuentes externas caídas, uso {len(tr)} señales del mercado")
            else:
                logit(s,"cazador",f"{len(tr)} temas encontrados, el más fuerte: {tr[0]['title'][:55]}")
            if not tr:
                logit(s,"cazador","sin temas ni señales"); save(s); return
            s["trends"]=tr; save(s)
            top=tr[0]
            mark("guionista","work","escribiendo gancho"); time.sleep(0.3)
            g=llm("Guionista de Shorts virales de finanzas en español. Devuelve JSON {\"escenas\":[{\"t\":\"titulo corto\",\"b\":\"frase hablada\"}]} con 5 escenas: gancho brutal de 8 palabras, 3 datos, cierre con llamado a seguir. Sin jerga.",
                  json.dumps({"tema":top["title"],"fuente":top["sub"]}),s)
            esc=None
            if g:
                try: esc=json.loads(g[g.find("{"):g.rfind("}")+1])["escenas"]
                except Exception: esc=None
            if not esc:
                esc=[{"t":"ESTO ESTÁ PASANDO","b":top["title"]},
                     {"t":"DE DÓNDE SALE","b":f"Lo más comentado hoy en {top['sub']}."},
                     {"t":"QUÉ MIRAR","b":"Momentum, volumen y RSI. Sin volumen no hay nada."},
                     {"t":"EL RIESGO","b":"Estas subidas se desinflan rápido. Stop siempre puesto."},
                     {"t":"CIERRE","b":"Sígueme y mañana te doy el siguiente. No es consejo financiero."}]
            logit(s,"guionista",f"guion de {len(esc)} escenas listo")
            mark("editor","work","montando video"); time.sleep(0.3)
            voz=os.path.join(VID,"v.mp3")
            subprocess.run(["edge-tts","--voice","es-MX-JorgeNeural","--text"," ".join(e["b"] for e in esc),"--write-media",voz],capture_output=True)
            if not os.path.exists(voz): logit(s,"editor","fallo de voz"); save(s); return
            dur=6.0
            try:
                pr=subprocess.run(["ffprobe","-v","error","-show_entries","format=duration","-of","csv=p=0",voz],capture_output=True,text=True)
                dur=max(3.0,float(pr.stdout.strip())/len(esc))
            except Exception: pass
            d=tempfile.mkdtemp()
            parts=[scene(i,e["t"],e["b"],d,dur) for i,e in enumerate(esc)]
            lst=os.path.join(d,"l.txt"); open(lst,"w").write("\n".join(f"file '{p}'" for p in parts))
            sil=os.path.join(d,"s.mp4")
            subprocess.run(["ffmpeg","-y","-f","concat","-safe","0","-i",lst,"-c","copy",sil],capture_output=True)
            fin=os.path.join(VID,f"v_{datetime.now(timezone.utc).strftime('%Y%m%d_%H%M%S')}.mp4")
            subprocess.run(["ffmpeg","-y","-i",sil,"-i",voz,"-c:v","copy","-c:a","aac","-shortest",fin],capture_output=True)
            if not (os.path.exists(fin) and os.path.getsize(fin)>20000):
                logit(s,"editor",f"fallo al montar ({os.path.getsize(fin) if os.path.exists(fin) else 0} bytes)"); save(s); return
            item={"file":os.path.basename(fin),"title":esc[0]["b"][:90],"topic":top["title"],"id":"","views":0}
            s["videos"].insert(0,item); del s["videos"][15:]; save(s)
            logit(s,"editor",f"video listo, {os.path.getsize(fin)//1024} KB")
            if s["settings"].get("yt_refresh"):
                mark("publicador","work","subiendo"); time.sleep(0.2)
                vid=yt_upload(fin,item["title"],top["title"],s)
                if vid:
                    s=load(); s["videos"][0]["id"]=vid; save(s); logit(s,"publicador","publicado en YouTube")
                else: logit(s,"publicador","no se pudo subir, revisa la conexión de YouTube")
    except Exception as e:
        s=load(); logit(s,"editor","error: "+str(e)[:70]); save(s)
    finally: SBUSY["on"]=False

def yt_token(s):
    st=s["settings"]
    if not (st["yt_client_id"] and st["yt_client_secret"] and st["yt_refresh"]): return None
    b=urllib.parse.urlencode({"client_id":st["yt_client_id"],"client_secret":st["yt_client_secret"],
        "refresh_token":st["yt_refresh"],"grant_type":"refresh_token"}).encode()
    try: return fetch("https://oauth2.googleapis.com/token",{"Content-Type":"application/x-www-form-urlencoded"},b,"POST")["access_token"]
    except Exception: return None

def yt_upload(path,title,desc,s):
    tok=yt_token(s)
    if not tok: return None
    data=open(path,"rb").read()
    meta=json.dumps({"snippet":{"title":title[:95],"description":desc+"\n\nNo es consejo financiero. #shorts","categoryId":"25"},
        "status":{"privacyStatus":s["settings"]["yt_privacy"],"selfDeclaredMadeForKids":False}}).encode()
    try:
        rq=urllib.request.Request("https://www.googleapis.com/upload/youtube/v3/videos?uploadType=resumable&part=snippet,status",
            data=meta,method="POST",headers={"Authorization":"Bearer "+tok,"Content-Type":"application/json",
            "X-Upload-Content-Type":"video/mp4","X-Upload-Content-Length":str(len(data))})
        with urllib.request.urlopen(rq,timeout=60) as x: loc=x.headers["Location"]
        rq2=urllib.request.Request(loc,data=data,method="PUT",headers={"Content-Type":"video/mp4"})
        with urllib.request.urlopen(rq2,timeout=300) as x2: return json.loads(x2.read().decode()).get("id")
    except Exception: return None

def metrics():
    s=load(); ids=[v["id"] for v in s["videos"] if v.get("id")]
    if not ids: return
    tok=yt_token(s)
    if not tok: return
    mark("metricas","work","leyendo visitas")
    try:
        d=fetch("https://www.googleapis.com/youtube/v3/videos?part=statistics&id="+",".join(ids[:10]),
                {"Authorization":"Bearer "+tok})
        s=load()
        for it in d.get("items",[]):
            for v in s["videos"]:
                if v.get("id")==it["id"]: v["views"]=int(it["statistics"].get("viewCount",0))
        best=max((v.get("views",0) for v in s["videos"]),default=0)
        mark("metricas","done",f"mejor video con {best} visitas"); save(s)
    except Exception: pass

def cycle_guard():
    s=load()
    if s["settings"]["paused"]: return
    a=Alpaca(s)
    if not a.ok: return
    acc=a.account()
    try: eq=float(acc.get("equity",0))
    except Exception: return
    today=datetime.now(timezone.utc).strftime("%Y-%m-%d")
    with LOCK:
        s=load()
        if s.get("day")!=today: s["day"]=today; s["day_start"]=eq; save(s)
        if eq<s.get("day_start",eq)*(1-s["settings"]["max_daily_loss"]):
            a.close_all(); s["settings"]["paused"]=True
            logit(s,"riesgo","corte por pérdida diaria, bot detenido"); save(s)

def scheduler():
    last_s=""; last_m=""
    while True:
        try:
            cycle_guard(); desk(True)
            now=datetime.now(timezone.utc); hoy=now.strftime("%Y-%m-%d")
            s=load()
            if s["settings"].get("auto_video") and now.hour%4==0 and last_s!=hoy+str(now.hour):
                last_s=hoy+str(now.hour); threading.Thread(target=studio,daemon=True).start()
            if now.hour%6==0 and last_m!=hoy+str(now.hour):
                last_m=hoy+str(now.hour); threading.Thread(target=metrics,daemon=True).start()
        except Exception: pass
        time.sleep(180)

HTML = r"""<!doctype html><html lang="es"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<meta name="apple-mobile-web-app-capable" content="yes"><link rel="manifest" href="/manifest.json"><title>KAIROS</title><style>
*{box-sizing:border-box;margin:0;padding:0;-webkit-tap-highlight-color:transparent}
body{background:#050d14;color:#dfeaf4;font:15px/1.45 -apple-system,system-ui,sans-serif;padding-bottom:96px}
header{padding:14px 14px 10px;border-bottom:1px solid #12232f;position:sticky;top:0;background:#050d14;z-index:9}
h1{font-size:17px;letter-spacing:3px}h1 b{color:#3ddc97}
.hrow{display:flex;justify-content:space-between;align-items:center;margin-top:6px}
.state{font-size:11px;padding:4px 10px;border-radius:99px;font-weight:800}
.on{background:#0d3b28;color:#3ddc97}.off{background:#3b1414;color:#ff7b72}
main{padding:12px}
.card{background:#0a1620;border:1px solid #12232f;border-radius:12px;padding:12px;margin-bottom:9px}
.grid{display:grid;grid-template-columns:1fr 1fr;gap:6px}
.ag{background:#0a1620;border:1px solid #12232f;border-radius:10px;padding:8px 9px;font-size:11px}
.ag b{display:block;font-size:12px;color:#cfe2f2;margin-bottom:2px}
.ag span{color:#5f7b8e;font-size:10px;line-height:1.3;display:block}
.dot{display:inline-block;width:6px;height:6px;border-radius:99px;margin-right:4px;background:#2b4252}
.d-work{background:#3ddc97;box-shadow:0 0 6px #3ddc97}.d-done{background:#2f6f52}
.log{font:11px/1.6 ui-monospace,Menlo,monospace;background:#04101a;border:1px solid #12232f;border-radius:10px;padding:10px;height:170px;overflow:auto;color:#7fb79a}
.log i{color:#3ddc97;font-style:normal}
.big{font-size:26px;font-weight:800}
.row{display:flex;justify-content:space-between;gap:8px;align-items:center}
.pill{font-size:11px;padding:2px 8px;border-radius:99px;background:#0d3b28;color:#3ddc97;font-weight:700}
.pill.n{background:#3b1414;color:#ff7b72}
.bar{height:4px;background:#12232f;border-radius:9px;margin:7px 0;overflow:hidden}
.bar i{display:block;height:100%;background:#3ddc97}
.btn{background:#12232f;border:none;color:#cfe2f2;padding:11px;border-radius:10px;font-size:13px;font-weight:700;width:100%;margin-top:7px}
.btn.pri{background:#3ddc97;color:#04120c}.btn.red{background:#3b1414;color:#ff7b72}
nav{position:fixed;bottom:0;left:0;right:0;display:flex;background:#071320;border-top:1px solid #12232f;padding-bottom:env(safe-area-inset-bottom)}
nav button{flex:1;background:none;border:none;padding:9px 2px 11px;font-size:9px;color:#4e6b7e}
nav button.on{color:#3ddc97}nav b{display:block;font-size:16px;font-weight:400}
h2{font-size:11px;margin:12px 0 7px;color:#6d8ba0;letter-spacing:2px}
input,select{width:100%;background:#0a1620;border:1px solid #12232f;color:#dfeaf4;padding:11px;border-radius:9px;font-size:14px;margin-top:5px}
label{font-size:11px;color:#6d8ba0;display:block;margin-top:11px}
.sw{display:flex;justify-content:space-between;align-items:center;background:#0a1620;border:1px solid #12232f;border-radius:10px;padding:12px;margin-bottom:9px}
.sw span{font-size:13px}
.hide{display:none}.note{font-size:11px;color:#5f7b8e;margin-top:6px}
video{width:100%;border-radius:11px;background:#000}
</style></head><body>
<header><h1>KAI<b>ROS</b></h1>
<div class="hrow"><span class="state off" id="mode">—</span><span class="note" id="sub">cargando</span></div></header>
<main>
<section id="p-desk"><h2>EQUIPO</h2><div class="grid" id="team"></div>
<h2>REGISTRO</h2><div class="log" id="log"></div>
<button class="btn pri" onclick="act('run')">Forzar análisis</button>
<button class="btn" onclick="act('pause')" id="pb">Reanudar</button>
<button class="btn red" onclick="act('closeall')">Cerrar todo</button></section>
<section id="p-est" class="hide"><h2>ESTUDIO DE CONTENIDO</h2>
<div class="sw"><span>Publicación automática cada 4 h</span>
<input type="checkbox" id="auto" style="width:44px" onchange="toggleAuto()"></div>
<button class="btn pri" id="gb" onclick="gen()">Generar video ahora</button>
<h2>LO QUE ESTÁ ARDIENDO</h2><div id="trends"></div>
<h2>ÚLTIMO VIDEO</h2><div id="vid"></div></section>
<section id="p-cuenta" class="hide"><h2>CUENTA</h2><div id="cuenta"></div></section>
<section id="p-radar" class="hide"><h2>SEÑALES</h2><div id="radar"></div></section>
<section id="p-set" class="hide"><h2>AJUSTES</h2>
<label>Modo</label><select id="mode_s"><option value="paper">Simulación</option><option value="live">Dinero real</option></select>
<label>Riesgo</label><select id="risk"><option value="conservador">Conservador</option><option value="equilibrado">Equilibrado</option><option value="agresivo">Agresivo</option></select>
<label>Alpaca · llave papel</label><input id="pk" placeholder="PK...">
<label>Alpaca · secreto papel</label><input id="ps" type="password" placeholder="••••">
<label>Alpaca · llave real</label><input id="lk" placeholder="AK...">
<label>Alpaca · secreto real</label><input id="ls" type="password" placeholder="••••">
<label>YouTube Client ID</label><input id="yc">
<label>YouTube Client Secret</label><input id="ys" type="password">
<label>Privacidad</label><select id="yp"><option value="public">Público</option><option value="unlisted">Oculto</option><option value="private">Privado</option></select>
<button class="btn pri" onclick="saveS()">Guardar</button>
<button class="btn" onclick="location.href='/oauth/start'">Conectar YouTube</button></section>
</main>
<nav>
<button class="on" onclick="go('desk',this)"><b>◈</b>DESK</button>
<button onclick="go('est',this)"><b>✦</b>ESTUDIO</button>
<button onclick="go('cuenta',this)"><b>▤</b>CUENTA</button>
<button onclick="go('radar',this)"><b>◎</b>SEÑALES</button>
<button onclick="go('set',this)"><b>⚙</b>AJUSTES</button>
</nav>
<script>
function go(i,e){document.querySelectorAll('main section').forEach(s=>s.classList.add('hide'));
document.getElementById('p-'+i).classList.remove('hide');
document.querySelectorAll('nav button').forEach(b=>b.classList.remove('on'));e.classList.add('on');load()}
function esc(t){return (t||'').replace(/</g,'&lt;')}
let TEAM=[["vigia","Vigía","peina el mercado"],["analista","Analista","mide fuerza"],["diablo","Abogado del diablo","busca el fallo"],["riesgo","Gestor de riesgo","calcula tamaño"],["ejecutor","Ejecutor","manda órdenes"],["contable","Contable","cuadra la cuenta"],["cazador","Cazador","rastrea lo viral"],["guionista","Guionista","arma el guion"],["editor","Editor","monta el video"],["publicador","Publicador","sube a YouTube"],["metricas","Métricas","lee visitas"],["coach","Coach","lo explica llano"]];
async function load(){
 const d=await (await fetch('/api/desk')).json();
 document.getElementById('mode').textContent=d.mode==='live'?'DINERO REAL':'SIMULACIÓN';
 document.getElementById('mode').className='state '+(d.mode==='live'?'on':'off');
 document.getElementById('sub').textContent=d.msg;
 document.getElementById('pb').textContent=d.paused?'Reanudar':'Detener';
 document.getElementById('auto').checked=d.auto;
 document.getElementById('team').innerHTML=TEAM.map(([k,n,r])=>{const x=d.agents[k]||{s:'idle',m:r};
  return `<div class="ag"><b><span class="dot d-${x.s}"></span>${n}</b><span>${esc(x.m)}</span></div>`}).join('');
 document.getElementById('log').innerHTML=d.log.map(l=>`<div><i>${l.t}</i> ${esc(l.m)}</div>`).join('')||'<div>sin actividad</div>';
 document.getElementById('cuenta').innerHTML=`<div class="card"><div class="note">Patrimonio</div><div class="big">$${d.equity}</div>
 <div class="note">Hoy ${d.pnl>=0?'+':''}${d.pnl} · efectivo $${d.cash}</div></div>`+
 (d.pos.length?d.pos.map(p=>`<div class="card"><div class="row"><b>${esc(p.symbol)}</b>
 <span class="pill ${p.pl<0?'n':''}">${p.pl>=0?'+':''}${p.pl}</span></div>
 <div class="note">${p.qty} uds · entrada ${p.entry} · ahora ${p.cur}</div></div>`).join(''):'<div class="card">Sin posiciones.</div>');
 document.getElementById('radar').innerHTML=d.sig.map(x=>`<div class="card"><div class="row"><b>${esc(x.symbol)}</b>
 <span class="pill">${Math.round(x.conf*100)}%</span></div><div class="bar"><i style="width:${Math.round(x.conf*100)}%"></i></div>
 <div class="note">impulso ${x.mom}% · RSI ${x.rsi} · entrada ${x.price}</div></div>`).join('')||'<div class="card">Sin señales.</div>';
 document.getElementById('trends').innerHTML=d.trends.map(t=>`<div class="card"><b>${esc(t.title)}</b>
 <div class="note">${esc(t.sub)}</div></div>`).join('')||'<div class="card">Pulsa generar para rastrear.</div>';
 const v=d.videos[0];
 document.getElementById('vid').innerHTML=v?`<video controls src="/video/${v.file}"></video>
 <div class="note">${esc(v.title)} · ${v.views||0} visitas</div>`:'<div class="card">Aún sin video.</div>';
}
async function gen(){document.getElementById('gb').textContent='trabajando...';
 await fetch('/api/studio',{method:'POST'});setTimeout(()=>{document.getElementById('gb').textContent='Generar video ahora';load()},1500)}
async function act(a){await fetch('/api/'+a,{method:'POST'});setTimeout(load,800)}
async function toggleAuto(){await fetch('/api/settings',{method:'POST',headers:{'Content-Type':'application/json'},
 body:JSON.stringify({auto_video:document.getElementById('auto').checked})})}
async function saveS(){await fetch('/api/settings',{method:'POST',headers:{'Content-Type':'application/json'},
 body:JSON.stringify({mode:mode_s.value,risk:risk.value,ap_paper_key:pk.value,ap_paper_secret:ps.value,
 ap_live_key:lk.value,ap_live_secret:ls.value,yt_client_id:yc.value,yt_client_secret:ys.value,yt_privacy:yp.value})});
 alert('Guardado');load()}
(async()=>{const s=await (await fetch('/api/settings')).json();
 mode_s.value=s.mode;risk.value=s.risk;yp.value=s.yt_privacy;load();setInterval(load,8000)})();
</script></body></html>"""

class H(BaseHTTPRequestHandler):
    def log_message(self,*a): pass
    def js(self,o,c=200):
        b=json.dumps(o).encode(); self.send_response(c)
        self.send_header("Content-Type","application/json"); self.send_header("Content-Length",str(len(b)))
        self.end_headers(); self.wfile.write(b)
    def raw(self,b,ct):
        self.send_response(200); self.send_header("Content-Type",ct)
        self.send_header("Content-Length",str(len(b))); self.end_headers(); self.wfile.write(b)
    def do_GET(self):
        p=self.path.split("?")[0]
        if p in ("/","/index.html"): return self.raw(HTML.encode(),"text/html; charset=utf-8")
        if p=="/manifest.json": return self.js({"name":"KAIROS","short_name":"KAIROS","start_url":"/","display":"standalone","background_color":"#050d14","theme_color":"#050d14","icons":[]})
        if p.startswith("/video/"):
            f=os.path.join(VID,os.path.basename(p))
            return self.raw(open(f,"rb").read(),"video/mp4") if os.path.exists(f) else self.js({"e":1},404)
        if p=="/api/settings":
            st=load()["settings"]
            return self.js({"mode":st["mode"],"risk":st["risk"],"yt_privacy":st["yt_privacy"],"auto":st.get("auto_video",False)})
        if p=="/api/desk":
            s=load(); a=Alpaca(s); acc=a.account() if a.ok else {}
            pos=a.positions() if a.ok else []
            try: eq=float(acc.get("equity",0)); cash=float(acc.get("cash",0))
            except Exception: eq=cash=0
            pl=sum(float(x.get("unrealized_pl",0)) for x in pos)
            clk=a.clock() if a.ok else {"is_open":False}
            if not a.ok: msg="sin llaves de Alpaca"
            elif s["settings"]["paused"]: msg="detenido por ti"
            elif not clk.get("is_open"): msg="mercado cerrado · el equipo analiza igual"
            else: msg="operando en vivo"
            return self.js({"mode":s["settings"]["mode"],"paused":s["settings"]["paused"],"msg":msg,"auto":s["settings"].get("auto_video",False),
                "equity":round(eq,2),"cash":round(cash,2),"pnl":round(pl,2),"agents":ST,"log":s["log"][:40],
                "pos":[{"symbol":x["symbol"],"qty":x["qty"],"entry":x["avg_entry_price"],"cur":x["current_price"],
                        "pl":round(float(x["unrealized_pl"]),2)} for x in pos],
                "sig":(s.get("report") or {}).get("sigs",[])[:12],"trends":s.get("trends",[])[:8],"videos":s.get("videos",[])})
        if p=="/oauth/start":
            s=load(); st=s["settings"]
            if not st["yt_client_id"]: return self.raw(b"falta client id","text/plain")
            q=urllib.parse.urlencode({"client_id":st["yt_client_id"],"redirect_uri":f"https://{self.headers['Host']}/oauth/cb",
               "response_type":"code","scope":"https://www.googleapis.com/auth/youtube.upload https://www.googleapis.com/auth/youtube.readonly",
               "access_type":"offline","prompt":"consent","state":"k"})
            self.send_response(302); self.send_header("Location","https://accounts.google.com/o/oauth2/v2/auth?"+q); self.end_headers(); return
        if p.startswith("/oauth/cb"):
            code=urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query).get("code",[""])[0]
            s=load(); st=s["settings"]
            b=urllib.parse.urlencode({"code":code,"client_id":st["yt_client_id"],"client_secret":st["yt_client_secret"],
               "redirect_uri":f"https://{self.headers['Host']}/oauth/cb","grant_type":"authorization_code"}).encode()
            try:
                r=fetch("https://oauth2.googleapis.com/token",{"Content-Type":"application/x-www-form-urlencoded"},b,"POST")
                s["settings"]["yt_refresh"]=r["refresh_token"]; save(s)
                return self.raw(b"<h3>YouTube conectado</h3><a href='/'>Volver</a>","text/html")
            except Exception as e: return self.raw(f"<pre>{e}</pre>".encode(),"text/html")
        self.js({"e":1},404)
    def do_POST(self):
        n=int(self.headers.get("Content-Length") or 0)
        body=json.loads(self.rfile.read(n) or b"{}")
        s=load()
        if self.path=="/api/settings":
            for k,v in body.items():
                if k in s["settings"]:
                    if isinstance(v,bool) or v: s["settings"][k]=v
            save(s); return self.js({"ok":1})
        if self.path=="/api/pause":
            s["settings"]["paused"]=not s["settings"]["paused"]; save(s); return self.js({"ok":1})
        if self.path=="/api/closeall":
            Alpaca(s).close_all(); return self.js({"ok":1})
        if self.path=="/api/run":
            threading.Thread(target=desk,args=(True,),daemon=True).start(); return self.js({"ok":1})
        if self.path=="/api/studio":
            threading.Thread(target=studio,daemon=True).start(); return self.js({"ok":1})
        self.js({"e":1},404)

threading.Thread(target=scheduler,daemon=True).start()
print("KAIROS",PORT)
ThreadingHTTPServer(("0.0.0.0",PORT),H).serve_forever()
PYEOF
EXPOSE 10000
CMD ["python", "app.py"]
