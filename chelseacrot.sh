
#!/usr/bin/env bash
set -Eeuo pipefail

APP="/opt/rendzz-video"
DATA="/var/lib/rendzz-video/videos"
ENV_FILE="$APP/.env"
SERVICE="rendzz-video"
STAMP="$(date +%Y%m%d-%H%M%S)"
BACKUP="/root/rendzz-video-update-$STAMP"
TMP="$(mktemp -d)"

cleanup(){ rm -rf "$TMP"; }
trap cleanup EXIT

echo "=========================================="
echo "       RENDZZ VIDEO - SMART UPDATE"
echo "=========================================="

if [[ "$EUID" -ne 0 ]]; then
  echo "[ERROR] Jalankan sebagai root."
  exit 1
fi

if [[ ! -f "$APP/server.js" || ! -f "$ENV_FILE" ]]; then
  echo "[ERROR] Instalasi Rendzz Video tidak ditemukan."
  echo "Lokasi yang diharapkan: $APP"
  exit 1
fi

if [[ ! -d "$APP/public" ]]; then
  echo "[ERROR] Folder public tidak ditemukan."
  exit 1
fi

if ! systemctl list-unit-files | grep -q "^${SERVICE}.service"; then
  echo "[ERROR] Service $SERVICE tidak ditemukan."
  exit 1
fi

mkdir -p "$BACKUP"
cp -a "$APP/server.js" "$BACKUP/server.js"
cp -a "$APP/public" "$BACKUP/public"
cp -a "$ENV_FILE" "$BACKUP/.env"
cp -a "$DATA" "$BACKUP/videos"

PORT="$(grep -E '^PORT=' "$ENV_FILE" | tail -n1 | cut -d= -f2-)"
PORT="${PORT:-3000}"

echo "[BACKUP] $BACKUP"
echo "[INFO] Aplikasi: $APP"
echo "[INFO] Media: $DATA"
echo "[INFO] Port: $PORT"

mkdir -p "$DATA"

# ==========================================
# BACKEND PATCH
# ==========================================

python3 - "$APP/server.js" <<'PY'
import sys,re

file=sys.argv[1]
s=open(file,encoding="utf-8").read()

def replace(pattern,replacement,label):
    global s
    new,n=re.subn(pattern,lambda m:replacement,s,count=1,flags=re.S)
    if n != 1:
        raise SystemExit("[ERROR] Patch gagal: "+label)
    s=new
    print("[PATCH]",label)

replace(
r'function getVideos\(\)\s*\{.*?\n\}\s*\n\s*app\.get\("/api/videos",\(req,res\)=>\{\s*res\.json\(getVideos\(\)\);\s*\}\);',
'''const META_FILE=path.join(VIDEO_DIR,"media-meta.json");

function readMeta(){
  try{return JSON.parse(fs.readFileSync(META_FILE,"utf8"))}
  catch{return {}}
}

function saveMeta(data){
  fs.writeFileSync(META_FILE,JSON.stringify(data,null,2));
}

function getVideos(){
  const meta=readMeta();
  return fs.readdirSync(VIDEO_DIR)
    .filter(f=>/\\\\.(mp4|webm|mov|m4v|jpg|jpeg|png|webp|gif|avif)$/i.test(f))
    .map(f=>{
      const stat=fs.statSync(path.join(VIDEO_DIR,f));
      const ext=path.extname(f).toLowerCase();
      const type=[".jpg",".jpeg",".png",".webp",".gif",".avif"].includes(ext)?"image":"video";
      const info=meta[f]||{};
      return {
        id:f,
        name:info.name||f,
        caption:info.caption||"",
        type:info.type||type,
        size:stat.size,
        createdAt:stat.mtimeMs
      };
    }).sort((a,b)=>b.createdAt-a.createdAt);
}

app.get("/api/videos",(req,res)=>{
  res.setHeader("Cache-Control","no-store");
  res.json(getVideos());
});''',
"daftar media dan metadata"
)

replace(
r'app\.get\("/media/:id",\(req,res\)=>\{.*?\n\}\);',
'''app.get("/media/:id",(req,res)=>{
  const id=req.params.id;
  if(!/^[a-zA-Z0-9._-]+$/.test(id))return res.sendStatus(400);

  const file=path.join(VIDEO_DIR,id);
  if(!fs.existsSync(file)||!fs.statSync(file).isFile())return res.sendStatus(404);

  res.setHeader("Content-Disposition","inline");
  res.setHeader("X-Content-Type-Options","nosniff");
  res.setHeader("Cache-Control","public, max-age=3600");
  res.type(path.extname(file));
  res.sendFile(file);
});''',
"media endpoint"
)

replace(
r'const upload=multer\(\{.*?\n\}\);',
'''const upload=multer({
  storage:multer.diskStorage({
    destination:VIDEO_DIR,
    filename:(req,file,cb)=>{
      const ext=path.extname(file.originalname).toLowerCase();
      cb(null,Date.now()+"-"+crypto.randomBytes(8).toString("hex")+ext);
    }
  }),
  limits:{
    fileSize:500*1024*1024,
    files:100,
    fields:10,
    fieldSize:10000
  },
  fileFilter:(req,file,cb)=>{
    const ext=path.extname(file.originalname).toLowerCase();
    const allowed=[
      ".mp4",".webm",".mov",".m4v",
      ".jpg",".jpeg",".png",".webp",".gif",".avif"
    ];
    if(!allowed.includes(ext))return cb(new Error("Format foto/video tidak didukung"));
    cb(null,true);
  }
});''',
"upload foto dan video"
)

replace(
r'app\.post\("/api/upload",auth,\(req,res\)=>\{.*?\n\}\);',
'''app.post("/api/upload",auth,(req,res)=>{
  upload.array("media",100)(req,res,err=>{
    if(err){
      return res.status(400).json({
        error:err.code==="LIMIT_FILE_SIZE"
          ?"Maksimal 500 MB per file"
          :err.message
      });
    }

    const files=req.files||[];
    if(!files.length)return res.status(400).json({error:"Pilih foto atau video terlebih dahulu"});

    const total=files.reduce((sum,f)=>sum+f.size,0);
    if(total>5*1024*1024*1024){
      files.forEach(f=>{try{fs.unlinkSync(f.path)}catch{}});
      return res.status(400).json({error:"Total upload maksimal 5 GB"});
    }

    const caption=String(req.body.caption||"").trim().slice(0,1000);
    const meta=readMeta();

    for(const f of files){
      const ext=path.extname(f.originalname).toLowerCase();
      const type=[".jpg",".jpeg",".png",".webp",".gif",".avif"].includes(ext)?"image":"video";
      meta[f.filename]={
        name:f.originalname,
        caption,
        type,
        uploadedAt:Date.now()
      };
    }

    saveMeta(meta);
    res.json({
      ok:true,
      message:files.length+" media berhasil diupload",
      count:files.length
    });
  });
});''',
"upload API"
)

replace(
r'app\.delete\("/api/videos/:id",auth,\(req,res\)=>\{.*?\n\}\);',
'''app.delete("/api/videos/:id",auth,(req,res)=>{
  const id=req.params.id;
  if(!/^[a-zA-Z0-9._-]+$/.test(id))return res.sendStatus(400);

  const file=path.join(VIDEO_DIR,id);
  if(fs.existsSync(file))fs.unlinkSync(file);

  const meta=readMeta();
  delete meta[id];
  saveMeta(meta);

  res.json({ok:true});
});''',
"delete media"
)

open(file,"w",encoding="utf-8").write(s)
PY

# ==========================================
# HOMEPAGE
# ==========================================

cat > "$APP/public/index.html" <<'HTML_INDEX'
<!DOCTYPE html>
<html lang="id">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<meta name="theme-color" content="#07070a">
<title>Rendzz Video</title>
<script src="https://unpkg.com/lucide@latest" defer></script>
<style>
:root{--bg:#07070a;--surface:#111117;--surface2:#171720;--border:#23232f;--text:#f4f4f7;--muted:#8e8e9e;--accent:#9870ff;--soft:#9870ff1c;--danger:#ff5c77}
*{box-sizing:border-box;-webkit-tap-highlight-color:transparent}
body{margin:0;background:var(--bg);color:var(--text);font-family:system-ui,-apple-system,Roboto,sans-serif;line-height:1.45;overflow-x:hidden}
.top-loader{position:fixed;top:0;left:0;width:100%;height:3px;background:var(--accent);transform:scaleX(0);transform-origin:left;z-index:99}
.top-loader.loading{animation:load 1.3s infinite}
@keyframes load{0%{transform:scaleX(.08)}50%{transform:scaleX(.7)}100%{transform:scaleX(.92)}}
header{height:62px;border-bottom:1px solid var(--border);display:flex;align-items:center;padding:0 16px;position:sticky;top:0;background:#07070af5;z-index:20}
.header-inner{width:100%;max-width:1100px;margin:auto;display:flex;align-items:center;justify-content:space-between}
.logo{display:flex;align-items:center;gap:9px;font-size:18px;font-weight:800;text-decoration:none;color:var(--text)}
.logo span{color:var(--accent)}
.logo-badge{width:32px;height:32px;border-radius:9px;background:var(--soft);display:grid;place-items:center;color:var(--accent)}
.admin{color:var(--text);background:var(--surface);border:1px solid var(--border);text-decoration:none;font-size:12px;padding:7px 12px;border-radius:99px}
.container{max-width:1100px;margin:auto;padding:22px 16px 40px}
.hero{background:linear-gradient(145deg,#12121a,#0c0c12);border:1px solid var(--border);border-radius:16px;padding:20px;margin-bottom:22px}
.hero-tag{color:var(--accent);background:var(--soft);padding:4px 10px;border-radius:99px;font-size:11px;font-weight:700}
.hero h1{font-size:24px;margin:12px 0 6px}
.hero p{color:var(--muted);font-size:13px;margin:0}
.search-wrap{position:relative;margin-bottom:20px}
.search-wrap svg{position:absolute;left:13px;top:14px;width:16px;color:var(--muted)}
.search-input{width:100%;height:44px;background:var(--surface);border:1px solid var(--border);border-radius:12px;padding:0 40px;color:var(--text);outline:none}
.search-input:focus{border-color:var(--accent)}
.section-title{display:flex;justify-content:space-between;align-items:center;margin-bottom:14px}
.section-title h2{font-size:16px;display:flex;align-items:center;gap:8px}
.count{background:var(--surface);border:1px solid var(--border);padding:4px 10px;border-radius:99px;color:var(--muted);font-size:12px}
#videos{display:grid;grid-template-columns:repeat(auto-fill,minmax(280px,1fr));gap:14px}
.card{background:var(--surface);border:1px solid var(--border);border-radius:14px;overflow:hidden;animation:fade .3s ease}
@keyframes fade{from{opacity:0;transform:translateY(8px)}to{opacity:1;transform:none}}
.card video,.card img{display:block;width:100%;aspect-ratio:16/9;background:#030305;object-fit:contain}
.info{padding:13px 14px}
.info h3{font-size:14px;margin:0 0 6px;overflow-wrap:anywhere}
.caption{font-size:13px;color:var(--muted);white-space:pre-wrap;overflow-wrap:anywhere}
.meta-row{display:flex;justify-content:space-between;margin-top:10px;color:var(--muted);font-size:11px}
.stream-tag{color:var(--accent);background:var(--soft);padding:2px 8px;border-radius:6px}
.empty{border:1px dashed #323242;background:var(--surface);padding:42px 18px;text-align:center;border-radius:16px;grid-column:1/-1}
.empty h3{font-size:16px;margin:0 0 6px}
.empty p{font-size:13px;color:var(--muted);margin:0}
.spinner{width:34px;height:34px;margin:0 auto 12px;border:3px solid #262634;border-top-color:var(--accent);border-radius:50%;animation:spin .75s linear infinite}
@keyframes spin{to{transform:rotate(360deg)}}
footer{border-top:1px solid var(--border);text-align:center;padding:20px;color:var(--muted);font-size:12px}
@media(max-width:600px){#videos{grid-template-columns:1fr}.hero h1{font-size:21px}}
</style>
</head>
<body>
<div class="top-loader" id="loader"></div>
<header><div class="header-inner">
<a class="logo" href="/"><span class="logo-badge"><i data-lucide="play"></i></span><div>RENDZZ<span> VIDEO</span></div></a>
<a class="admin" href="/admin"><i data-lucide="shield-check"></i> Admin</a>
</div></header>
<main class="container">
<section class="hero"><span class="hero-tag">✦ MEDIA STREAM</span><h1>Video Library</h1><p>Koleksi foto dan video terbaru dari Rendzz.</p></section>
<div class="search-wrap"><i data-lucide="search"></i><input id="search" class="search-input" type="search" placeholder="Cari judul atau caption..." autocomplete="off"></div>
<div class="section-title"><h2><i data-lucide="clapperboard"></i> Semua Media</h2><span class="count" id="count">Memuat...</span></div>
<div id="videos"><div class="empty"><div class="spinner"></div><h3>Memuat media...</h3><p>Menyiapkan library Rendzz.</p></div></div>
</main>
<footer>RENDZZ VIDEO © 2026</footer>
<script>
const $=id=>document.getElementById(id);
let all=[];
function icons(){if(window.lucide)lucide.createIcons()}
function render(items){
 $("videos").innerHTML="";
 if(!items.length){
  $("videos").innerHTML='<div class="empty"><h3>Media tidak ditemukan</h3><p>Belum ada media atau kata kunci tidak cocok.</p></div>';
  return;
 }
 const frag=document.createDocumentFragment();
 items.forEach(v=>{
  const card=document.createElement("article");card.className="card";
  let media;
  if(v.type==="image"){
   media=document.createElement("img");
   media.src="/media/"+encodeURIComponent(v.id);
   media.alt=v.name;
   media.loading="lazy";
  }else{
   media=document.createElement("video");
   media.src="/media/"+encodeURIComponent(v.id);
   media.controls=true;
   media.preload="metadata";
   media.playsInline=true;
   media.controlsList="nodownload";
   media.addEventListener("contextmenu",e=>e.preventDefault());
   media.addEventListener("play",()=>document.querySelectorAll("#videos video").forEach(other=>{if(other!==media&&!other.paused)other.pause()}));
  }
  const info=document.createElement("div");info.className="info";
  const title=document.createElement("h3");title.textContent=v.name;
  const caption=document.createElement("div");caption.className="caption";caption.textContent=v.caption||"";
  const meta=document.createElement("div");meta.className="meta-row";
  const size=document.createElement("span");size.textContent=(v.size/1048576).toFixed(1)+" MB";
  const type=document.createElement("span");type.className="stream-tag";type.textContent=v.type==="image"?"PHOTO":"STREAM";
  meta.append(size,type);info.append(title,caption,meta);card.append(media,info);frag.append(card);
 });
 $("videos").append(frag);icons();
}
async function load(){
 $("loader").classList.add("loading");
 try{
  const r=await fetch("/api/videos",{cache:"no-store"});
  if(!r.ok)throw Error("API error");
  all=await r.json();
  $("count").textContent=all.length+" Media";
  render(all);
 }catch(e){
  $("count").textContent="Error";
  $("videos").innerHTML='<div class="empty"><h3>Gagal memuat media</h3><p>Periksa koneksi lalu muat ulang halaman.</p><button onclick="load()">Muat ulang</button></div>';
 }finally{$("loader").classList.remove("loading")}
}
$("search").addEventListener("input",()=>{
 const q=$("search").value.trim().toLowerCase();
 const filtered=all.filter(v=>(v.name+" "+(v.caption||"")).toLowerCase().includes(q));
 $("count").textContent=filtered.length+" Media";render(filtered);
});
document.addEventListener("DOMContentLoaded",()=>{icons();load()});
</script>
</body>
</html>
HTML_INDEX

# ==========================================
# ADMIN HTML
# ==========================================

cat > "$APP/public/admin.html" <<'HTML_ADMIN'
<!DOCTYPE html>
<html lang="id">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<meta name="theme-color" content="#07070a">
<title>Rendzz Admin</title>
<script src="https://unpkg.com/lucide@latest" defer></script>
<style>
:root{--bg:#07070a;--surface:#111117;--surface2:#171720;--border:#23232f;--text:#f4f4f7;--muted:#8e8e9e;--accent:#9870ff;--soft:#9870ff1c;--danger:#ff5c77;--success:#34d399}
*{box-sizing:border-box;-webkit-tap-highlight-color:transparent}
body{margin:0;background:var(--bg);color:var(--text);font-family:system-ui,-apple-system,Roboto,sans-serif;line-height:1.45}
header{height:62px;border-bottom:1px solid var(--border);display:flex;align-items:center;padding:0 16px;background:#07070af5;position:sticky;top:0}
.header-inner{width:100%;max-width:850px;margin:auto;display:flex;justify-content:space-between;align-items:center}
.brand{font-weight:800}.brand span{color:var(--accent)}
.back{color:var(--text);text-decoration:none;background:var(--surface);border:1px solid var(--border);padding:7px 12px;border-radius:99px;font-size:12px}
.wrap{max-width:850px;margin:auto;padding:20px 16px 42px}
.panel{background:var(--surface);border:1px solid var(--border);border-radius:16px;padding:18px;margin-bottom:16px}
.hidden{display:none!important}
.login-box{max-width:420px;margin:26px auto}
h2{font-size:16px;margin:0 0 4px}
.sub{font-size:12px;color:var(--muted);margin:0 0 14px}
input,textarea{width:100%;padding:13px;background:var(--bg);border:1px solid var(--border);color:var(--text);border-radius:11px;font:inherit;outline:none}
input:focus,textarea:focus{border-color:var(--accent)}
textarea{min-height:90px;resize:vertical;margin:10px 0}
input[type=file]{padding:12px;margin:10px 0}
button{min-height:43px;padding:10px 16px;background:var(--accent);color:#07070a;border:0;border-radius:11px;cursor:pointer;font-weight:700}
button:disabled{opacity:.55}
.full{width:100%}
.stats{display:grid;grid-template-columns:1fr 1fr;gap:10px;margin-bottom:16px}
.stat{background:var(--surface);border:1px solid var(--border);border-radius:13px;padding:13px}
.stat small{display:block;color:var(--muted);font-size:11px}
.stat strong{font-size:16px}
.status{display:none;padding:10px;margin-top:12px;border-radius:10px;background:var(--soft);font-size:12px}
.status.show{display:block}
.status.error{background:#ff5c771a;color:#ff9cae}
.status.success{background:#34d3991a;color:#86efac}
.rules{display:flex;flex-wrap:wrap;gap:6px;margin:10px 0 14px}
.chip{font-size:11px;color:var(--muted);background:var(--surface2);border:1px solid var(--border);padding:5px 9px;border-radius:8px}
.progress{display:none;margin-top:12px}
.progress.show{display:block}
.track{height:7px;background:var(--surface2);border-radius:99px;overflow:hidden}
.fill{height:100%;width:0;background:var(--accent)}
.item{padding:12px 0;border-bottom:1px solid var(--border);display:flex;justify-content:space-between;gap:10px;align-items:center}
.item:last-child{border:0}
.item-main{min-width:0}
.item-title{font-size:13px;font-weight:700;overflow-wrap:anywhere}
.item-caption{font-size:12px;color:var(--muted);white-space:pre-wrap;overflow-wrap:anywhere}
.item-meta{font-size:11px;color:var(--muted);margin-top:4px}
.delete{background:#ff5c771a;color:var(--danger);border:1px solid #ff5c7744;flex-shrink:0}
.logout{width:100%;background:var(--surface);border:1px solid var(--border);color:var(--danger)}
@media(max-width:480px){.stats{grid-template-columns:1fr 1fr}}
</style>
</head>
<body>
<header><div class="header-inner"><div class="brand">RENDZZ <span>ADMIN</span></div><a class="back" href="/">Lihat Website</a></div></header>
<div class="wrap">
<div id="login" class="panel login-box">
<h2>Admin Login</h2><p class="sub">Masuk untuk mengelola media Rendzz.</p>
<form id="loginForm"><input type="password" name="password" placeholder="Password admin" required autocomplete="current-password"><br><br><button class="full" id="loginButton">Login</button></form>
<div id="error" class="status error"></div>
</div>
<div id="dashboard" class="hidden">
<div class="stats">
<div class="stat"><small>Total Media</small><strong id="statCount">0</strong></div>
<div class="stat"><small>Total Ukuran</small><strong id="statSize">0 MB</strong></div>
</div>
<div class="panel">
<h2>Upload Foto / Video</h2><p class="sub">Pilih beberapa file dan tambahkan caption.</p>
<form id="uploadForm">
<input type="file" id="mediaFiles" name="media" accept="image/jpeg,image/png,image/webp,image/gif,image/avif,video/mp4,video/webm,video/quicktime,.m4v" multiple required>
<textarea name="caption" id="caption" maxlength="1000" placeholder="Tulis caption untuk media yang dipilih..."></textarea>
<div class="rules">
<span class="chip">Foto: JPG PNG WEBP GIF AVIF</span>
<span class="chip">Video: MP4 WEBM MOV M4V</span>
<span class="chip">Maks 500 MB/file</span>
<span class="chip">Total maks 5 GB</span>
</div>
<button id="uploadButton" class="full">Upload Media</button>
<div class="progress" id="progress"><p id="progressText">Mengupload 0%</p><div class="track"><div class="fill" id="fill"></div></div></div>
</form>
<div id="status" class="status"></div>
</div>
<div class="panel">
<h2>Media Library</h2><p class="sub">Daftar foto dan video di website.</p>
<input type="search" id="filter" placeholder="Cari media...">
<div id="list"></div>
</div>
<button class="logout" type="button" onclick="logout()">Logout</button>
</div>
</div>
<script>
const $=id=>document.getElementById(id);
let cache=[];
async function api(url,opt={}){
 const r=await fetch(url,opt);
 const d=await r.json().catch(()=>({}));
 if(!r.ok)throw Error(d.error||"Request gagal");
 return d;
}
function status(msg,type=""){
 const el=$("status");el.className="status show "+type;el.textContent=msg;
}
function bytes(n){return n>=1073741824?(n/1073741824).toFixed(2)+" GB":(n/1048576).toFixed(1)+" MB"}
function render(items){
 $("list").innerHTML="";
 if(!items.length){$("list").textContent="Belum ada media.";return}
 items.forEach(v=>{
  const row=document.createElement("div");row.className="item";
  const main=document.createElement("div");main.className="item-main";
  const title=document.createElement("div");title.className="item-title";title.textContent=(v.type==="image"?"[FOTO] ":"[VIDEO] ")+v.name;
  const caption=document.createElement("div");caption.className="item-caption";caption.textContent=v.caption||"Tanpa caption";
  const meta=document.createElement("div");meta.className="item-meta";meta.textContent=bytes(v.size);
  main.append(title,caption,meta);
  const del=document.createElement("button");del.className="delete";del.textContent="Hapus";
  del.onclick=async()=>{
   if(!confirm("Hapus media ini?"))return;
   del.disabled=true;
   try{await api("/api/videos/"+encodeURIComponent(v.id),{method:"DELETE"});status("Media berhasil dihapus.","success");await refresh()}
   catch(e){del.disabled=false;status(e.message,"error")}
  };
  row.append(main,del);$("list").append(row);
 });
}
async function refresh(){
 const data=await api("/api/videos",{cache:"no-store"});cache=data;
 $("statCount").textContent=data.length+" Media";
 $("statSize").textContent=bytes(data.reduce((a,v)=>a+(Number(v.size)||0),0));
 const q=$("filter").value.trim().toLowerCase();
 render(data.filter(v=>(v.name+" "+(v.caption||"")).toLowerCase().includes(q)));
}
function show(){
 $("login").classList.add("hidden");$("dashboard").classList.remove("hidden");
 refresh().catch(e=>status(e.message,"error"));
}
$("loginForm").onsubmit=async e=>{
 e.preventDefault();const btn=$("loginButton");btn.disabled=true;btn.textContent="Memverifikasi...";
 try{
  await api("/api/login",{method:"POST",headers:{"Content-Type":"application/json"},body:JSON.stringify({password:new FormData(e.target).get("password")})});
  show();
 }catch(err){$("error").textContent=err.message;$("error").classList.add("show")}
 finally{btn.disabled=false;btn.textContent="Login"}
};
$("uploadForm").onsubmit=e=>{
 e.preventDefault();
 const files=$("mediaFiles").files;
 if(!files.length)return status("Pilih foto atau video.","error");
 if(files.length>100)return status("Maksimal 100 file.","error");
 let total=0;
 for(const f of files){
  if(f.size>500*1024*1024)return status(f.name+" melebihi 500 MB.","error");
  total+=f.size;
 }
 if(total>5*1024*1024*1024)return status("Total upload maksimal 5 GB.","error");
 const fd=new FormData();
 for(const f of files)fd.append("media",f);
 fd.append("caption",$("caption").value);
 const btn=$("uploadButton");
 btn.disabled=true;btn.textContent="Mengupload...";
 $("progress").classList.add("show");$("fill").style.width="0%";
 const xhr=new XMLHttpRequest();xhr.open("POST","/api/upload");
 xhr.upload.onprogress=ev=>{
  if(ev.lengthComputable){
   const p=Math.round(ev.loaded/ev.total*100);
   $("fill").style.width=p+"%";$("progressText").textContent="Mengupload "+p+"%";
  }
 };
 xhr.onload=async()=>{
  let d={};try{d=JSON.parse(xhr.responseText||"{}")}catch{}
  btn.disabled=false;btn.textContent="Upload Media";$("progress").classList.remove("show");
  if(xhr.status>=200&&xhr.status<300){
   status(d.message||"Upload berhasil.","success");e.target.reset();await refresh();
  }else status(d.error||"Upload gagal.","error");
 };
 xhr.onerror=()=>{
  btn.disabled=false;btn.textContent="Upload Media";$("progress").classList.remove("show");status("Koneksi upload terputus.","error");
 };
 xhr.send(fd);
};
$("filter").oninput=()=>{
 const q=$("filter").value.trim().toLowerCase();
 render(cache.filter(v=>(v.name+" "+(v.caption||"")).toLowerCase().includes(q)));
};
async function logout(){
 try{await api("/api/logout",{method:"POST"});location.reload()}
 catch(e){status(e.message,"error")}
}
async function check(){
 try{await api("/api/me");show()}
 catch{$("login").classList.remove("hidden")}
}
document.addEventListener("DOMContentLoaded",()=>{
 if(window.lucide)lucide.createIcons();
 check();
});
</script>
</body>
</html>
HTML_ADMIN

# ==========================================
# VALIDATION
# ==========================================

echo "[CHECK] Memeriksa JavaScript backend..."
node --check "$APP/server.js"

echo "[CHECK] Memeriksa HTML..."
test -s "$APP/public/index.html"
test -s "$APP/public/admin.html"

# Update batas upload Nginx untuk domain Rendzz Video saja.
NGINX_FILE=""
for f in /etc/nginx/sites-enabled/*; do
  [[ -f "$f" ]] || continue
  if grep -qF "proxy_pass http://127.0.0.1:$PORT;" "$f"; then
    NGINX_FILE="$(readlink -f "$f")"
    break
  fi
done

if [[ -n "$NGINX_FILE" ]]; then
  cp -a "$NGINX_FILE" "$BACKUP/nginx.conf"
  sed -i -E 's/client_max_body_size[[:space:]]+[^;]+;/client_max_body_size 5g;/g' "$NGINX_FILE"
  nginx -t
  systemctl reload nginx
  echo "[NGINX] Batas upload diperbarui menjadi 5 GB."
else
  echo "[WARNING] Konfigurasi Nginx Rendzz Video tidak ditemukan."
  echo "Periksa client_max_body_size secara manual."
fi

# ==========================================
# RESTART APP ONLY
# ==========================================

chown -R --reference="$APP" "$APP/public" 2>/dev/null || true
chmod 644 "$APP/public/index.html" "$APP/public/admin.html"

systemctl restart "$SERVICE"
sleep 2

if ! systemctl is-active --quiet "$SERVICE"; then
  echo "[ERROR] Service gagal berjalan. Memulihkan backup..."
  cp -a "$BACKUP/server.js" "$APP/server.js"
  cp -a "$BACKUP/public/." "$APP/public/"
  systemctl restart "$SERVICE"
  journalctl -u "$SERVICE" -n 40 --no-pager || true
  exit 1
fi

echo
echo "=========================================="
echo "       RENDZZ VIDEO UPDATE SUCCESS"
echo "=========================================="
echo "App       : $APP"
echo "Homepage  : /"
echo "Admin     : /admin"
echo "Media     : Foto + Video"
echo "Caption   : Aktif"
echo "Max/file  : 500 MB"
echo "Max total : 5 GB"
echo "Backup    : $BACKUP"
echo "Service   : $SERVICE"
echo "Pterodactyl: Tidak disentuh"
echo "=========================================="
