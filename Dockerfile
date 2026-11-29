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
    p=subprocess.run(["ffmpeg","-y","-f","lavfi","-i",f"color=c=0x050d14:s=1080x1920:d={dur}","-vf",vf,
        "-c:v","libx264","-pix_fmt","yuv420p","-r","30",out],capture_output=True,text=True)
    err=(p.stderr or "")[-160:]
    ok=os.path.exists(out) and os.path.getsize(out)>3000
    return out, ok, err

def tts(text,path):
    subprocess.run(["edge-tts","--voice","es-MX-JorgeNeural","--text",text,"--write-media",path],capture_output=True,timeout=120)
    if os.path.exists(path) and os.path.getsize(path)>2000: return "edge"
    try:
        chunks=[text[i:i+165] for i in range(0,len(text),165)][:12]
        d=tempfile.mkdtemp(); files=[]
        for i,c in enumerate(chunks):
            u="https://translate.google.com/translate_tts?ie=UTF-8&client=tw-ob&tl=es&q="+urllib.parse.quote(c)
            open(os.path.join(d,f"{i}.mp3"),"wb").write(fetch(u,{"User-Agent":"Mozilla/5.0"}))
            files.append(os.path.join(d,f"{i}.mp3"))
        lst=os.path.join(d,"a.txt"); open(lst,"w").write("\n".join(f"file '{f}'" for f in files))
        subprocess.run(["ffmpeg","-y","-f","concat","-safe","0","-i",lst,"-c:a","libmp3lame",path],capture_output=True)
        if os.path.exists(path) and os.path.getsize(path)>2000: return "google"
    except Exception: pass
    return None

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
                logit(s,"cazador",f"fuentes externas caídas, uso {len(tr)} señales")
            else: logit(s,"cazador",f"{len(tr)} temas encontrados, top: {tr[0]['title'][:55]}")
            if not tr: logit(s,"cazador","sin temas ni señales"); save(s); return
            s["trends"]=tr; save(s); top=tr[0]
            mark("guionista","work","escribiendo"); time.sleep(0.3)
            g=llm("Guionista de Shorts virales de finanzas en español. Devuelve JSON {\"escenas\":[{\"t\":\"titulo\",\"b\":\"frase\"}]} con 5 escenas: gancho de 8 palabras, 3 datos, cierre. Sin jerga.",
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
                     {"t":"CIERRE","b":"Sígueme y mañana te
