
#!/usr/bin/env bash
set -Eeuo pipefail

APP_DIR="${1:-/var/www/rendzz-video}"
PUBLIC_DIR="$APP_DIR/public"
BACKUP_DIR="$APP_DIR/html-backup-$(date +%Y%m%d-%H%M%S)"

echo "======================================"
echo "       RENDZZ VIDEO HTML INSTALL"
echo "======================================"

if [[ ! -d "$PUBLIC_DIR" ]]; then
  echo "[ERROR] Folder tidak ditemukan: $PUBLIC_DIR"
  echo "Jalankan: sudo bash install-html.sh /path/website"
  exit 1
fi

mkdir -p "$BACKUP_DIR"

for file in index.html admin.html; do
  if [[ -f "$PUBLIC_DIR/$file" ]]; then
    cp -p "$PUBLIC_DIR/$file" "$BACKUP_DIR/$file"
    echo "[BACKUP] $file"
  fi
done

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

cat > "$TMP_DIR/index.html" <<'HTML_INDEX'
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
.top-loader.loading{animation:loading 1.3s infinite}
@keyframes loading{0%{transform:scaleX(.08)}50%{transform:scaleX(.7)}100%{transform:scaleX(.92)}}
header{height:62px;border-bottom:1px solid var(--border);display:flex;align-items:center;padding:0 16px;position:sticky;top:0;background:#07070af5;z-index:20}
.header-inner{width:100%;max-width:1100px;margin:auto;display:flex;justify-content:space-between;align-items:center}
.logo{display:flex;align-items:center;gap:9px;font-size:18px;font-weight:800;color:var(--text);text-decoration:none}
.logo-badge{width:32px;height:32px;border-radius:9px;background:var(--soft);border:1px solid #9870ff55;display:grid;place-items:center;color:var(--accent)}
.logo span{color:var(--accent)}
.admin{color:var(--text);background:var(--surface);border:1px solid var(--border);text-decoration:none;font-size:12px;padding:7px 12px;border-radius:99px;display:flex;align-items:center;gap:6px}
.admin svg,.logo svg{width:17px;height:17px;color:var(--accent)}
.container{max-width:1100px;margin:auto;padding:22px 16px 40px}
.hero{background:linear-gradient(145deg,#12121a,#0c0c12);border:1px solid var(--border);border-radius:16px;padding:20px 18px;margin-bottom:22px}
.hero-tag{display:inline-flex;gap:6px;color:var(--accent);background:var(--soft);padding:4px 10px;border-radius:99px;font-size:11px;font-weight:700;margin-bottom:10px}
.hero h1{font-size:24px;margin:0 0 6px}
.hero p{color:var(--muted);font-size:13px;margin:0}
.search-wrap{position:relative;margin-bottom:20px}
.search-wrap svg{position:absolute;left:13px;top:14px;width:16px;color:var(--muted)}
.search-input{width:100%;height:44px;background:var(--surface);border:1px solid var(--border);border-radius:12px;padding:0 40px;color:var(--text);outline:none}
.search-input:focus{border-color:var(--accent)}
.clear-btn{position:absolute;right:8px;top:8px;width:28px;height:28px;display:none;place-items:center;background:none;border:0;color:var(--muted)}
.clear-btn.show{display:grid}
.section-title{display:flex;justify-content:space-between;align-items:center;margin-bottom:14px}
.section-title h2{font-size:16px;display:flex;align-items:center;gap:8px}
.section-title svg,.count svg{width:17px;color:var(--accent)}
.count{display:flex;align-items:center;gap:5px;background:var(--surface);border:1px solid var(--border);padding:4px 10px;border-radius:99px;color:var(--muted);font-size:12px}
#videos{display:grid;grid-template-columns:repeat(auto-fill,minmax(280px,1fr));gap:14px}
.card{background:var(--surface);border:1px solid var(--border);border-radius:14px;overflow:hidden;animation:fade .3s ease}
@keyframes fade{from{opacity:0;transform:translateY(8px)}to{opacity:1;transform:none}}
.card video{display:block;width:100%;aspect-ratio:16/9;background:#030305;object-fit:contain}
.info{padding:13px 14px}
.info-title{display:flex;gap:8px;margin-bottom:8px}
.info-title svg{width:16px;color:var(--accent);flex-shrink:0}
.info h3{font-size:14px;margin:0;overflow-wrap:anywhere}
.meta-row{display:flex;justify-content:space-between;gap:8px}
.meta-badge{font-size:12px;color:var(--muted)}
.stream-tag{font-size:11px;color:var(--accent);background:var(--soft);padding:2px 8px;border-radius:6px}
.empty{border:1px dashed #323242;background:var(--surface);padding:42px 18px;text-align:center;border-radius:16px;grid-column:1/-1}
.empty-icon{width:48px;height:48px;margin:0 auto 12px;border-radius:14px;background:var(--soft);display:grid;place-items:center;color:var(--accent)}
.empty h3{font-size:16px;margin:0 0 6px}
.empty p{font-size:13px;color:var(--muted);margin:0}
.spinner{width:34px;height:34px;margin:0 auto 12px;border:3px solid #262634;border-top-color:var(--accent);border-radius:50%;animation:spin .75s linear infinite}
@keyframes spin{to{transform:rotate(360deg)}}
.retry-btn{margin-top:16px;background:var(--accent);border:0;border-radius:10px;padding:9px 16px;font-weight:700}
footer{border-top:1px solid var(--border);text-align:center;padding:20px;color:var(--muted);font-size:12px}
@media(max-width:600px){#videos{grid-template-columns:1fr}.hero h1{font-size:21px}}
</style>
</head>
<body>
<div class="top-loader" id="topLoader"></div>
<header><div class="header-inner">
<a class="logo" href="/"><span class="logo-badge"><i data-lucide="play"></i></span><div>RENDZZ<span> VIDEO</span></div></a>
<a class="admin" href="/admin"><i data-lucide="shield-check"></i> Admin</a>
</div></header>
<main class="container">
<section class="hero"><div class="hero-tag"><i data-lucide="sparkles"></i> Media Stream</div><h1>Video Library</h1><p>Koleksi video terbaru dari Rendzz.</p></section>
<div class="search-wrap"><i data-lucide="search"></i><input type="search" id="searchInput" class="search-input" placeholder="Cari judul video..." autocomplete="off"><button id="clearSearch" class="clear-btn" type="button"><i data-lucide="x"></i></button></div>
<div class="section-title"><h2><i data-lucide="clapperboard"></i> Semua Video</h2><span class="count"><i data-lucide="film"></i><span id="countText">Memuat...</span></span></div>
<div id="videos"><div class="empty"><div class="spinner"></div><h3>Memuat video...</h3><p>Menyiapkan daftar media untuk perangkat Anda.</p></div></div>
</main>
<footer><i data-lucide="shield"></i> RENDZZ VIDEO © 2026</footer>
<script>
const videos=document.getElementById("videos"),countText=document.getElementById("countText"),loader=document.getElementById("topLoader"),search=document.getElementById("searchInput"),clear=document.getElementById("clearSearch");
let allVideos=[];
function icons(){if(window.lucide)lucide.createIcons()}
function render(list){
 videos.innerHTML="";
 if(!list.length){
  const searching=search.value.trim();
  videos.innerHTML=`<div class="empty"><div class="empty-icon"><i data-lucide="${searching?"search-x":"video-off"}"></i></div><h3>${searching?"Video tidak ditemukan":"Belum ada video dari admin nih!"}</h3><p>${searching?"Coba kata kunci lain untuk mencari video.":"Silakan kembali lagi nanti untuk melihat video terbaru."}</p></div>`;
  icons();return;
 }
 const fragment=document.createDocumentFragment();
 list.forEach((v,i)=>{
  const card=document.createElement("article");card.className="card";card.style.animationDelay=Math.min(i*40,240)+"ms";
  const player=document.createElement("video");player.src="/media/"+encodeURIComponent(v.id);player.controls=true;player.preload="metadata";player.playsInline=true;player.controlsList="nodownload";player.addEventListener("contextmenu",e=>e.preventDefault());
  player.addEventListener("play",()=>document.querySelectorAll("#videos video").forEach(other=>{if(other!==player&&!other.paused)other.pause()}));
  const info=document.createElement("div");info.className="info";
  const titleWrap=document.createElement("div");titleWrap.className="info-title";
  const ico=document.createElement("i");ico.setAttribute("data-lucide","file-video");
  const title=document.createElement("h3");title.textContent=v.name;titleWrap.append(ico,title);
  const meta=document.createElement("div");meta.className="meta-row";
  const size=document.createElement("span");size.className="meta-badge";size.textContent=(v.size/1048576).toFixed(1)+" MB";
  const tag=document.createElement("span");tag.className="stream-tag";tag.textContent="▶ Stream";
  meta.append(size,tag);info.append(titleWrap,meta);card.append(player,info);fragment.append(card);
 });
 videos.append(fragment);icons();
}
async function loadVideos(){
 loader.classList.add("loading");countText.textContent="Memuat...";
 videos.innerHTML='<div class="empty"><div class="spinner"></div><h3>Memuat video...</h3><p>Menyiapkan daftar media untuk perangkat Anda.</p></div>';
 try{
  const r=await fetch("/api/videos",{cache:"no-store"});if(!r.ok)throw Error("Gagal mengambil video");
  allVideos=await r.json();if(!Array.isArray(allVideos))throw Error("Format data video tidak valid");
  countText.textContent=allVideos.length+" Video";render(allVideos);
 }catch(e){
  countText.textContent="Error";videos.innerHTML='<div class="empty"><div class="empty-icon"><i data-lucide="wifi-off"></i></div><h3>Gagal memuat video</h3><p>Periksa koneksi internet Anda lalu coba lagi.</p><button class="retry-btn" onclick="loadVideos()">Muat Ulang</button></div>';icons();
 }finally{loader.classList.remove("loading");loader.classList.add("done")}
}
search.addEventListener("input",()=>{const q=search.value.trim().toLowerCase();clear.classList.toggle("show",!!q);const filtered=allVideos.filter(v=>v.name.toLowerCase().includes(q));countText.textContent=filtered.length+" Video";render(filtered)});
clear.onclick=()=>{search.value="";clear.classList.remove("show");countText.textContent=allVideos.length+" Video";render(allVideos);search.focus()};
document.addEventListener("DOMContentLoaded",()=>{icons();loadVideos()});
</script>
</body>
</html>
HTML_INDEX

cat > "$TMP_DIR/admin.html" <<'HTML_ADMIN'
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
.top-loader{position:fixed;top:0;left:0;width:100%;height:3px;background:var(--accent);transform:scaleX(0);transform-origin:left;z-index:99}
.top-loader.loading{animation:loading 1.3s infinite}
@keyframes loading{0%{transform:scaleX(.08)}50%{transform:scaleX(.7)}100%{transform:scaleX(.92)}}
header{height:62px;border-bottom:1px solid var(--border);display:flex;align-items:center;padding:0 16px;position:sticky;top:0;background:#07070af5;z-index:20}
.header-inner{width:100%;max-width:850px;margin:auto;display:flex;justify-content:space-between;align-items:center}
.brand{display:flex;align-items:center;gap:9px;font-weight:800}
.brand-badge{width:32px;height:32px;border-radius:9px;background:var(--soft);display:grid;place-items:center;color:var(--accent)}
.brand span{color:var(--accent)}
.back{color:var(--text);background:var(--surface);border:1px solid var(--border);text-decoration:none;font-size:12px;padding:7px 12px;border-radius:99px}
.wrap{max-width:850px;margin:auto;padding:20px 16px 42px}
.panel{background:var(--surface);border:1px solid var(--border);border-radius:16px;padding:18px;margin-bottom:16px}
.hidden{display:none!important}
.login-box{max-width:420px;margin:26px auto}
.panel-head{display:flex;justify-content:space-between;align-items:center;gap:10px;margin-bottom:14px}
.panel-title{display:flex;align-items:center;gap:9px}
.panel-icon{width:34px;height:34px;border-radius:10px;background:var(--soft);display:grid;place-items:center;color:var(--accent)}
.panel-title h2{font-size:16px;margin:0}
.panel-title p{font-size:12px;color:var(--muted);margin:2px 0 0}
.input-group{position:relative;margin:14px 0}
input[type=password],input[type=text],input[type=search]{width:100%;height:46px;padding:0 42px 0 38px;background:var(--bg);border:1px solid var(--border);color:var(--text);border-radius:11px;font-size:14px;outline:none}
input:focus{border-color:var(--accent)}
.input-icon{position:absolute;left:13px;top:15px;width:16px;color:var(--muted)}
.toggle-pass{position:absolute;right:8px;top:7px;width:32px;height:32px;background:none;border:0;color:var(--muted)}
.file-drop{display:flex;flex-direction:column;align-items:center;text-align:center;gap:6px;padding:22px 14px;background:var(--bg);border:1.5px dashed #323244;border-radius:13px;margin-bottom:12px;cursor:pointer}
.file-drop.has-files{border-color:var(--accent);background:#9870ff0d}
.file-drop strong{font-size:13px}
.file-drop span{font-size:12px;color:var(--muted)}
input[type=file]{position:absolute;width:1px;height:1px;opacity:0;pointer-events:none}
.rules-row{display:flex;flex-wrap:wrap;gap:6px;margin-bottom:14px}
.rule-chip{font-size:11px;color:var(--muted);background:var(--surface2);border:1px solid var(--border);padding:4px 9px;border-radius:8px}
button{min-height:44px;padding:10px 16px;background:var(--accent);color:#07070a;border:0;border-radius:11px;cursor:pointer;font-size:13px;font-weight:700;display:inline-flex;align-items:center;justify-content:center;gap:7px}
button:disabled{opacity:.55;cursor:not-allowed}
.btn-full{width:100%}
.btn-icon{min-height:36px;width:36px;padding:0;background:var(--surface2);color:var(--text);border:1px solid var(--border)}
.delete{min-height:38px;padding:8px 12px;background:#ff5c771a;border:1px solid #ff5c7744;color:var(--danger);font-size:12px;flex-shrink:0}
.logout-btn{width:100%;background:var(--surface);color:var(--danger);border:1px solid var(--border)}
.status-box{display:none;align-items:center;gap:8px;margin-top:12px;padding:10px 12px;border-radius:10px;font-size:12px;background:var(--soft);color:#d6c6ff}
.status-box.show{display:flex}
.status-box.error{background:#ff5c771a;color:#ff9cae}
.status-box.success{background:#34d3991a;color:#86efac}
.stats-grid{display:grid;grid-template-columns:1fr 1fr;gap:10px;margin-bottom:16px}
.stat-card{background:var(--surface);border:1px solid var(--border);border-radius:13px;padding:12px 14px}
.stat-card small{display:block;font-size:11px;color:var(--muted)}
.stat-card strong{font-size:15px}
.upload-progress{display:none;margin-top:14px;background:var(--bg);border:1px solid var(--border);border-radius:11px;padding:11px 12px}
.upload-progress.active{display:block}
.progress-meta{display:flex;justify-content:space-between;font-size:12px;margin-bottom:7px}
.progress-track{height:7px;background:var(--surface2);border-radius:99px;overflow:hidden}
.progress-fill{height:100%;width:0;background:linear-gradient(90deg,#7c4dff,#b392ff);transition:width .18s}
.list-search{margin-bottom:12px}
.list-search input{height:40px;padding-left:36px}
#list{max-height:560px;overflow-y:auto}
.item{padding:12px 0;border-bottom:1px solid var(--border);display:flex;gap:10px;justify-content:space-between;align-items:center}
.item-main{display:flex;gap:10px;min-width:0}
.item-thumb{width:36px;height:36px;border-radius:9px;background:var(--surface2);display:grid;place-items:center;color:var(--accent);flex-shrink:0}
.item-title{font-size:13px;font-weight:600;overflow-wrap:anywhere}
.item-meta{font-size:11px;color:var(--muted);margin-top:3px}
.empty-state{text-align:center;padding:30px 12px;color:var(--muted);font-size:13px}
.skeleton-row{height:56px;border-radius:10px;background:var(--surface2);margin-bottom:8px;animation:pulse 1.1s infinite}
@keyframes pulse{50%{opacity:.45}}
.spin{animation:spin .75s linear infinite}
@keyframes spin{to{transform:rotate(360deg)}}
@media(max-width:480px){.stats-grid{grid-template-columns:1fr 1fr}}
</style>
</head>
<body>
<div class="top-loader" id="topLoader"></div>
<header><div class="header-inner"><div class="brand"><span class="brand-badge"><i data-lucide="shield-check"></i></span><div>RENDZZ<span> ADMIN</span></div></div><a class="back" href="/">Lihat Website</a></div></header>
<div class="wrap">
<div id="login" class="panel login-box">
<div class="panel-head"><div class="panel-title"><div class="panel-icon"><i data-lucide="lock"></i></div><div><h2>Admin Login</h2><p>Masuk untuk mengelola library video</p></div></div></div>
<form id="loginForm"><div class="input-group"><i data-lucide="key-round" class="input-icon"></i><input type="password" id="passwordInput" name="password" placeholder="Password admin" required autocomplete="current-password"><button type="button" id="togglePass" class="toggle-pass"><i data-lucide="eye"></i></button></div><button type="submit" id="loginButton" class="btn-full">Login</button></form>
<div id="error" class="status-box error"><span id="errorText"></span></div>
</div>
<div id="dashboard" class="hidden">
<div class="stats-grid"><div class="stat-card"><small>Total Video</small><strong id="statCount">0</strong></div><div class="stat-card"><small>Total Ukuran</small><strong id="statSize">0 MB</strong></div></div>
<div class="panel"><div class="panel-head"><div class="panel-title"><div class="panel-icon"><i data-lucide="cloud-upload"></i></div><div><h2>Upload Video</h2><p>Rendzz Video Management</p></div></div></div>
<form id="uploadForm">
<label for="videoFiles" class="file-drop" id="fileDropLabel"><strong id="fileDropTitle">Tap untuk memilih video</strong><span id="fileDropSub">Format: MP4, WebM, MOV, M4V</span></label>
<input type="file" name="videos" id="videoFiles" accept=".mp4,.webm,.mov,.m4v" multiple required>
<div class="rules-row"><span class="rule-chip">1–100 video</span><span class="rule-chip">Maks 500 MB/file</span><span class="rule-chip">Total maks 5 GB</span></div>
<button id="uploadButton" type="submit" class="btn-full">Upload Video</button>
<div class="upload-progress" id="uploadProgress"><div class="progress-meta"><span id="progressLabel">Mengupload...</span><strong id="progressPercent">0%</strong></div><div class="progress-track"><div class="progress-fill" id="progressFill"></div></div></div>
</form><div id="status" class="status-box"><span id="statusText"></span></div>
</div>
<div class="panel"><div class="panel-head"><div class="panel-title"><div class="panel-icon"><i data-lucide="clapperboard"></i></div><div><h2>Video Library</h2><p>Kelola video yang tampil di website</p></div></div><button type="button" class="btn-icon" id="refreshBtn">↻</button></div>
<div class="input-group list-search"><i data-lucide="search" class="input-icon"></i><input type="search" id="adminSearch" placeholder="Filter judul video..."></div><div id="list"></div></div>
<button type="button" class="logout-btn" onclick="logout()">Logout</button>
</div>
</div>
<script>
const $=id=>document.getElementById(id);let videoCache=[];
function icons(){if(window.lucide)lucide.createIcons()}
function loading(v){$("topLoader").classList.toggle("loading",v)}
function status(msg,type="info"){$("status").className="status-box show "+type;$("statusText").textContent=msg}
function bytes(n){return n>=1073741824?(n/1073741824).toFixed(2)+" GB":(n/1048576).toFixed(1)+" MB"}
async function api(url,opt={}){const r=await fetch(url,opt);const d=await r.json().catch(()=>({}));if(!r.ok)throw Error(d.error||"Request gagal");return d}
function render(items){
 const list=$("list");list.innerHTML="";
 if(!items.length){list.innerHTML='<div class="empty-state">Belum ada video atau video tidak ditemukan.</div>';return}
 items.forEach(v=>{
  const row=document.createElement("div");row.className="item";
  const main=document.createElement("div");main.className="item-main";
  const thumb=document.createElement("div");thumb.className="item-thumb";thumb.textContent="▶";
  const details=document.createElement("div");details.style.minWidth="0";
  const title=document.createElement("div");title.className="item-title";title.textContent=v.name;
  const size=document.createElement("div");size.className="item-meta";size.textContent=bytes(v.size);
  details.append(title,size);main.append(thumb,details);
  const btn=document.createElement("button");btn.className="delete";btn.textContent="Hapus";
  btn.onclick=async()=>{if(!confirm('Hapus video "'+v.name+'"?'))return;btn.disabled=true;try{await api("/api/videos/"+encodeURIComponent(v.id),{method:"DELETE"});status("Video berhasil dihapus.","success");await refresh()}catch(e){btn.disabled=false;status(e.message,"error")}};
  row.append(main,btn);list.append(row);
 });
}
async function refresh(){
 loading(true);$("list").innerHTML='<div class="skeleton-row"></div><div class="skeleton-row"></div><div class="skeleton-row"></div>';
 try{
  const data=await api("/api/videos",{cache:"no-store"});videoCache=data;
  const total=data.reduce((a,v)=>a+(Number(v.size)||0),0);
  $("statCount").textContent=data.length+" Video";$("statSize").textContent=bytes(total);
  const q=$("adminSearch").value.trim().toLowerCase();render(q?data.filter(v=>v.name.toLowerCase().includes(q)):data);
 }finally{loading(false)}
}
function show(){$("login").classList.add("hidden");$("dashboard").classList.remove("hidden");refresh().catch(e=>status(e.message,"error"))}
$("togglePass").onclick=()=>{$("passwordInput").type=$("passwordInput").type==="password"?"text":"password";icons()};
$("loginForm").onsubmit=async e=>{
 e.preventDefault();const btn=$("loginButton");$("error").classList.remove("show");btn.disabled=true;btn.textContent="Memverifikasi...";
 try{await api("/api/login",{method:"POST",headers:{"Content-Type":"application/json"},body:JSON.stringify({password:new FormData(e.target).get("password")})});show()}
 catch(err){$("errorText").textContent=err.message;$("error").classList.add("show")}
 finally{btn.disabled=false;btn.textContent="Login"}
};
$("videoFiles").onchange=()=>{
 const files=$("videoFiles").files;const drop=$("fileDropLabel");
 if(!files.length){drop.classList.remove("has-files");$("fileDropTitle").textContent="Tap untuk memilih video";$("fileDropSub").textContent="Format: MP4, WebM, MOV, M4V";return}
 let total=0;for(const f of files)total+=f.size;
 drop.classList.add("has-files");$("fileDropTitle").textContent=files.length+" video dipilih ("+bytes(total)+")";$("fileDropSub").textContent=files.length===1?files[0].name:"Tap lagi untuk mengganti pilihan file";
};
$("uploadForm").onsubmit=e=>{
 e.preventDefault();const files=$("videoFiles").files;
 if(!files.length)return status("Pilih minimal satu video!","error");
 if(files.length>100)return status("Maksimal 100 video!","error");
 let total=0;for(const f of files){if(f.size>500*1024*1024)return status(f.name+" melebihi 500 MB!","error");total+=f.size}
 if(total>5*1024*1024*1024)return status("Total upload maksimal 5 GB.","error");
 const fd=new FormData();for(const f of files)fd.append("videos",f);
 const btn=$("uploadButton"),wrap=$("uploadProgress"),fill=$("progressFill");
 btn.disabled=true;btn.textContent="Mengupload...";wrap.classList.add("active");fill.style.width="0%";$("progressPercent").textContent="0%";status("Sedang mengirim video ke server...");
 const xhr=new XMLHttpRequest();xhr.open("POST","/api/upload");
 xhr.upload.onprogress=ev=>{if(ev.lengthComputable){const p=Math.round(ev.loaded/ev.total*100);fill.style.width=p+"%";$("progressPercent").textContent=p+"%";$("progressLabel").textContent=p===100?"Memproses di server...":"Mengupload..."}};
 xhr.onload=async()=>{let d={};try{d=JSON.parse(xhr.responseText||"{}")}catch{}btn.disabled=false;btn.textContent="Upload Video";wrap.classList.remove("active");
 if(xhr.status>=200&&xhr.status<300){status(d.message||"Upload berhasil!","success");e.target.reset();$("videoFiles").dispatchEvent(new Event("change"));await refresh()}else status("Upload gagal: "+(d.error||"Server error"),"error")};
 xhr.onerror=()=>{btn.disabled=false;btn.textContent="Upload Video";wrap.classList.remove("active");status("Upload gagal: koneksi terputus.","error")};
 xhr.send(fd);
};
$("adminSearch").oninput=()=>{const q=$("adminSearch").value.trim().toLowerCase();render(videoCache.filter(v=>v.name.toLowerCase().includes(q)))};
$("refreshBtn").onclick=()=>refresh().catch(e=>status(e.message,"error"));
async function logout(){try{await api("/api/logout",{method:"POST"});location.reload()}catch(e){status(e.message,"error")}}
async function checkSession(){loading(true);try{await api("/api/me");show()}catch{$("login").classList.remove("hidden");$("dashboard").classList.add("hidden");loading(false)}}
document.addEventListener("DOMContentLoaded",()=>{icons();checkSession()});
</script>
</body>
</html>
HTML_ADMIN

for file in index.html admin.html; do
  test -s "$TMP_DIR/$file" || {
    echo "[ERROR] File $file kosong. Membatalkan."
    exit 1
  }
done

install -m 644 "$TMP_DIR/index.html" "$PUBLIC_DIR/index.html"
install -m 644 "$TMP_DIR/admin.html" "$PUBLIC_DIR/admin.html"

echo
echo "[SUCCESS] HTML berhasil diperbarui!"
echo "[BACKUP] $BACKUP_DIR"
echo "[UPDATED] $PUBLIC_DIR/index.html"
echo "[UPDATED] $PUBLIC_DIR/admin.html"
echo
echo "Tidak ada backend atau konfigurasi yang diubah."
