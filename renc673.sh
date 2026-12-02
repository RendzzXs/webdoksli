
#!/usr/bin/env bash
set -Eeuo pipefail

APP="/opt/rendzz-video"
DATA="/var/lib/rendzz-video"
ENV="$APP/.env"
SERVICE="/etc/systemd/system/rendzz-video.service"
NGINX_AVAIL="/etc/nginx/sites-available"
NGINX_ENABLED="/etc/nginx/sites-enabled"
WEBROOT="/var/www/rendzz-video-acme"
PORT=3000

trap 'echo; echo "INSTALLER ERROR pada baris $LINENO. Cek pesan error di atas."; exit 1' ERR

if [[ "$EUID" -ne 0 ]]; then
  echo "Jalankan sebagai root: sudo bash install-rendzz-video.sh"
  exit 1
fi

echo "=========================================="
echo "       RENDZZ VIDEO V3 AUTO INSTALLER"
echo "=========================================="
echo "Pterodactyl: tidak disentuh"
echo "Port       : $PORT"
echo

read -rp "Domain (contoh video.domain.com): " DOMAIN
DOMAIN="${DOMAIN,,}"

if [[ ! "$DOMAIN" =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$ ]]; then
  echo "Domain tidak valid."
  exit 1
fi

read -rp "Email SSL Let's Encrypt: " EMAIL

if [[ ! "$EMAIL" =~ ^[^@]+@[^@]+\.[^@]+$ ]]; then
  echo "Email tidak valid."
  exit 1
fi

read -rsp "Password admin baru (minimal 12 karakter): " ADMIN_PASS
echo

if (( ${#ADMIN_PASS} < 12 )); then
  echo "Password minimal 12 karakter."
  exit 1
fi

SITE="rendzz-video-$DOMAIN"
CONF="$NGINX_AVAIL/$SITE"
LINK="$NGINX_ENABLED/$SITE"

echo
echo "[1/10] Memeriksa DNS..."

SERVER_IP=$(curl -fsS4 --max-time 10 https://api.ipify.org)

DOMAIN_IP=$(getent ahostsv4 "$DOMAIN" | awk 'NR==1 {print $1}')

if [[ -z "$DOMAIN_IP" || "$DOMAIN_IP" != "$SERVER_IP" ]]; then
  echo "DNS belum mengarah ke server ini."
  echo "Domain : ${DOMAIN_IP:-TIDAK DITEMUKAN}"
  echo "Server : $SERVER_IP"
  echo "Atur A record domain ke IP server, lalu ulangi."
  exit 1
fi

echo "DNS OK: $DOMAIN -> $SERVER_IP"

echo
echo "[2/10] Memeriksa konflik..."

mkdir -p "$NGINX_AVAIL" "$NGINX_ENABLED"

if grep -RIlE "server_name[[:space:]]+[^;]*${DOMAIN//./\\.}([[:space:];]|$)" \
  "$NGINX_ENABLED" 2>/dev/null | grep -vFx "$LINK"; then
  echo "Domain digunakan konfigurasi Nginx lain."
  exit 1
fi

mkdir -p "$APP/public" "$DATA/videos" "$WEBROOT/.well-known/acme-challenge"

if [[ -f "$ENV" ]]; then
  echo "Konfigurasi lama ditemukan."
  BACKUP="/root/rendzz-video-backup-$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$BACKUP"
  cp -a "$ENV" "$BACKUP/"
  [[ ! -f "$APP/server.js" ]] || cp -a "$APP/server.js" "$BACKUP/"
  [[ ! -d "$APP/public" ]] || cp -a "$APP/public" "$BACKUP/"
  echo "Backup: $BACKUP"
else
  echo "Install baru."
fi

echo
echo "[3/10] Memasang dependensi..."

export DEBIAN_FRONTEND=noninteractive

apt-get update
apt-get install -y nginx curl openssl ca-certificates gnupg certbot

NODE_MAJOR=0
if command -v node >/dev/null 2>&1; then
  NODE_MAJOR=$(node -p 'Number(process.versions.node.split(".")[0])')
fi

if (( NODE_MAJOR < 18 )); then
  curl -fsSL https://deb.nodesource.com/setup_20.x | bash -
  apt-get install -y nodejs
fi

echo "Node: $(node -v)"

echo
echo "[4/10] Memeriksa port..."

systemctl stop rendzz-video 2>/dev/null || true

if ss -ltnp | grep -qE '[:.]3000[[:space:]]'; then
  echo "Port 3000 sedang digunakan proses lain."
  ss -ltnp | grep -E '[:.]3000[[:space:]]' || true
  echo "Tidak ada proses asing yang akan dihentikan."
  exit 1
fi

echo "Port 3000 tersedia."

echo
echo "[5/10] Mengatur package dan autentikasi..."

cat > "$APP/package.json" <<'PKG'
{
  "name": "rendzz-video",
  "version": "3.0.0",
  "private": true,
  "main": "server.js",
  "scripts": {
    "start": "node server.js"
  }
}
PKG

cd "$APP"
npm install --omit=dev express multer express-session bcryptjs helmet dotenv

HASH=$(ADMIN_PASS="$ADMIN_PASS" node -e '
const bcrypt=require("bcryptjs");
console.log(bcrypt.hashSync(process.env.ADMIN_PASS,12));
')
unset ADMIN_PASS

SECRET=""
if [[ -f "$ENV" ]]; then
  SECRET=$(sed -n 's/^SESSION_SECRET=//p' "$ENV" | head -n1)
fi

if [[ -z "$SECRET" ]]; then
  SECRET=$(openssl rand -hex 48)
fi

cat > "$ENV" <<EOF
PORT=$PORT
ADMIN_HASH=$HASH
SESSION_SECRET=$SECRET
VIDEO_DIR=$DATA/videos
NODE_ENV=production
EOF

chmod 600 "$ENV"

echo
echo "[6/10] Membuat server.js..."

cat > "$APP/server.js" <<'SERVER'
require("dotenv").config();

const express = require("express");
const session = require("express-session");
const bcrypt = require("bcryptjs");
const multer = require("multer");
const helmet = require("helmet");
const fs = require("fs");
const path = require("path");
const crypto = require("crypto");

const app = express();
const PORT = Number(process.env.PORT || 3000);
const VIDEO_DIR = process.env.VIDEO_DIR;

if (!VIDEO_DIR) throw new Error("VIDEO_DIR belum dikonfigurasi");

fs.mkdirSync(VIDEO_DIR, { recursive: true });

app.disable("x-powered-by");
app.set("trust proxy", 1);

app.use(helmet({
  contentSecurityPolicy: false,
  crossOriginEmbedderPolicy: false
}));

app.use(express.json({ limit: "1mb" }));

app.use(session({
  secret: process.env.SESSION_SECRET,
  resave: false,
  saveUninitialized: false,
  name: "rendzz.sid",
  cookie: {
    httpOnly: true,
    secure: true,
    sameSite: "strict",
    maxAge: 8 * 60 * 60 * 1000
  }
}));

const auth = (req, res, next) => {
  if (req.session.admin) return next();
  res.status(401).json({ error: "Unauthorized" });
};

const attempts = new Map();

app.post("/api/login", (req, res) => {
  const ip = req.ip;
  const now = Date.now();
  let record = attempts.get(ip) || { count: 0, time: now };

  if (now - record.time > 15 * 60 * 1000) {
    record = { count: 0, time: now };
  }

  if (record.count >= 8) {
    return res.status(429).json({
      error: "Terlalu banyak percobaan. Coba lagi nanti."
    });
  }

  const password = req.body?.password;

  if (typeof password !== "string" || password.length > 200) {
    return res.status(400).json({ error: "Password tidak valid" });
  }

  if (!bcrypt.compareSync(password, process.env.ADMIN_HASH)) {
    record.count++;
    attempts.set(ip, record);
    return res.status(401).json({ error: "Password salah" });
  }

  attempts.delete(ip);

  req.session.regenerate(err => {
    if (err) return res.status(500).json({ error: "Session gagal" });

    req.session.admin = true;
    res.json({ ok: true });
  });
});

app.get("/api/me", auth, (req, res) => {
  res.json({ ok: true });
});

app.post("/api/logout", auth, (req, res) => {
  req.session.destroy(() => {
    res.clearCookie("rendzz.sid");
    res.json({ ok: true });
  });
});

function getVideos() {
  return fs.readdirSync(VIDEO_DIR, { withFileTypes: true })
    .filter(entry => entry.isFile())
    .map(entry => {
      const file = entry.name;
      const full = path.join(VIDEO_DIR, file);

      return {
        id: file,
        name: file.replace(/^\d+-[a-f0-9]+/i, "")
          .replace(/[_-]/g, " "),
        size: fs.statSync(full).size
      };
    })
    .filter(v => /\.(mp4|webm|mov|m4v)$/i.test(v.id))
    .sort((a, b) => b.id.localeCompare(a.id));
}

app.get("/api/videos", (req, res) => {
  res.set("Cache-Control", "no-store");
  res.json(getVideos());
});

app.get("/media/:id", (req, res) => {
  const id = req.params.id;

  if (!/^[a-zA-Z0-9._-]+$/.test(id)) {
    return res.sendStatus(400);
  }

  const file = path.join(VIDEO_DIR, id);

  if (!fs.existsSync(file) || !fs.statSync(file).isFile()) {
    return res.sendStatus(404);
  }

  res.setHeader("Content-Disposition", "inline");
  res.setHeader("X-Content-Type-Options", "nosniff");
  res.type(path.extname(file));
  res.sendFile(file);
});

const upload = multer({
  storage: multer.diskStorage({
    destination: VIDEO_DIR,
    filename: (req, file, cb) => {
      const ext = path.extname(file.originalname).toLowerCase();
      cb(null, Date.now() + "-" + crypto.randomBytes(8).toString("hex") + ext);
    }
  }),
  limits: {
    fileSize: 500 * 1024 * 1024,
    files: 100
  },
  fileFilter: (req, file, cb) => {
    const ext = path.extname(file.originalname).toLowerCase();

    if (![".mp4", ".webm", ".mov", ".m4v"].includes(ext)) {
      return cb(new Error("Format video tidak didukung"));
    }

    cb(null, true);
  }
});

app.post("/api/upload", auth, (req, res) => {
  upload.array("videos", 100)(req, res, err => {
    if (err) {
      if (req.files) {
        req.files.forEach(file => {
          try { fs.unlinkSync(file.path); } catch {}
        });
      }

      return res.status(400).json({
        error: err.code === "LIMIT_FILE_SIZE"
          ? "Setiap video maksimal 500 MB"
          : err.code === "LIMIT_FILE_COUNT"
          ? "Maksimal 100 video sekali upload"
          : err.message
      });
    }

    if (!req.files || req.files.length === 0) {
      return res.status(400).json({ error: "Pilih minimal satu video" });
    }

    res.json({
      ok: true,
      uploaded: req.files.length,
      message: req.files.length + " video berhasil diupload"
    });
  });
});

app.delete("/api/videos/:id", auth, (req, res) => {
  const id = req.params.id;

  if (!/^[a-zA-Z0-9._-]+$/.test(id)) {
    return res.sendStatus(400);
  }

  const file = path.join(VIDEO_DIR, id);

  if (fs.existsSync(file) && fs.statSync(file).isFile()) {
    fs.unlinkSync(file);
  }

  res.json({ ok: true });
});

app.get("/admin", (req, res) => {
  res.sendFile(path.join(__dirname, "public/admin.html"));
});

app.use(express.static(path.join(__dirname, "public"), {
  index: "index.html",
  etag: true
}));

app.listen(PORT, "127.0.0.1", () => {
  console.log("RENDZZ VIDEO V3 running on port " + PORT);
});
SERVER

echo
echo "[7/10] Membuat homepage..."

cat > "$APP/public/index.html" <<'HOME'
<!DOCTYPE html>
<html lang="id">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="theme-color" content="#09090c">
<title>Rendzz Video</title>
<script src="https://unpkg.com/lucide@latest"></script>
<style>
*{box-sizing:border-box}
body{margin:0;background:#09090c;color:#f5f5f7;font-family:Arial,sans-serif}
header{height:70px;border-bottom:1px solid #24242d;display:flex;align-items:center;justify-content:space-between;padding:0 6%;position:sticky;top:0;background:#09090cee;backdrop-filter:blur(15px);z-index:10}
.logo{font-size:21px;font-weight:800;letter-spacing:-1px}
.logo span{color:#9870ff}
.admin{color:#aaa;text-decoration:none;font-size:13px;display:flex;align-items:center;gap:7px}
.container{max-width:1100px;margin:auto;padding:35px 20px}
.hero{margin:20px 0 35px}
.hero h1{font-size:32px;margin:0 0 10px}
.hero p{color:#92929f;font-size:14px}
.section-title{display:flex;align-items:center;justify-content:space-between;margin-bottom:20px}
.section-title h2{font-size:19px}
.count{color:#999;font-size:12px}
#videos{display:grid;grid-template-columns:repeat(auto-fill,minmax(260px,1fr));gap:20px}
.card{background:#15151c;border:1px solid #292932;border-radius:15px;overflow:hidden}
.card video{display:block;width:100%;aspect-ratio:16/9;background:#050507;object-fit:contain}
.info{padding:15px}
.info h3{font-size:14px;margin:0 0 8px;overflow-wrap:anywhere}
.info small{color:#888}
.empty{border:1px dashed #393943;background:#131319;padding:55px 20px;text-align:center;border-radius:16px;grid-column:1/-1}
.empty i{width:40px;height:40px;color:#9870ff}
.empty h3{font-size:17px}
.empty p{font-size:13px;color:#888}
footer{border-top:1px solid #24242d;text-align:center;padding:25px;color:#777;font-size:12px;margin-top:50px}
@media(max-width:600px){.hero h1{font-size:25px}.container{padding:25px 15px}#videos{grid-template-columns:1fr}}
</style>
</head>
<body>
<header>
 <div class="logo">RENDZZ<span> VIDEO</span></div>
 <a class="admin" href="/admin"><i data-lucide="shield-check"></i> Admin</a>
</header>
<main class="container">
 <section class="hero">
  <h1>Video Library</h1>
  <p>Koleksi video terbaru dari Rendzz.</p>
 </section>
 <div class="section-title">
  <h2><i data-lucide="clapperboard"></i> Semua Video</h2>
  <span class="count" id="count">Memuat...</span>
 </div>
 <div id="videos">
  <div class="empty"><i data-lucide="loader-circle"></i><h3>Memuat video...</h3></div>
 </div>
</main>
<footer>RENDZZ VIDEO © 2026</footer>
<script>
const videos=document.getElementById("videos");
const count=document.getElementById("count");

async function loadVideos(){
 try{
  const response=await fetch("/api/videos",{cache:"no-store"});
  if(!response.ok)throw Error("Gagal mengambil video");
  const data=await response.json();

  count.textContent=data.length+" Video";
  videos.innerHTML="";

  if(!data.length){
   videos.innerHTML=`
    <div class="empty">
     <i data-lucide="video-off"></i>
     <h3>Belum ada video dari admin nih!</h3>
     <p>Silakan kembali lagi nanti untuk melihat video terbaru.</p>
    </div>`;
   lucide.createIcons();
   return;
  }

  data.forEach(v=>{
   const card=document.createElement("article");
   card.className="card";

   const player=document.createElement("video");
   player.src="/media/"+encodeURIComponent(v.id);
   player.controls=true;
   player.preload="metadata";
   player.playsInline=true;
   player.controlsList="nodownload";
   player.addEventListener("contextmenu",e=>e.preventDefault());

   const info=document.createElement("div");
   info.className="info";

   const title=document.createElement("h3");
   title.textContent=v.name;

   const size=document.createElement("small");
   size.textContent=(v.size/1048576).toFixed(1)+" MB";

   info.append(title,size);
   card.append(player,info);
   videos.append(card);
  });

  lucide.createIcons();
 }catch(error){
  count.textContent="Error";
  videos.innerHTML=`
   <div class="empty">
    <i data-lucide="wifi-off"></i>
    <h3>Gagal memuat video</h3>
    <p>Silakan refresh halaman beberapa saat lagi.</p>
   </div>`;
  lucide.createIcons();
 }
}
loadVideos();
</script>
</body>
</html>
HOME

echo
echo "[8/10] Membuat dashboard admin..."

cat > "$APP/public/admin.html" <<'ADMIN'
<!DOCTYPE html>
<html lang="id">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="theme-color" content="#09090c">
<title>Rendzz Video Admin</title>
<script src="https://unpkg.com/lucide@latest"></script>
<style>
*{box-sizing:border-box}
body{margin:0;background:#09090c;color:#eee;font-family:Arial,sans-serif}
.wrap{max-width:850px;margin:35px auto;padding:20px}
.panel{background:#15151c;border:1px solid #292932;border-radius:16px;padding:22px;margin-bottom:20px}
h2{font-size:19px;display:flex;align-items:center;gap:9px}
input[type=password],input[type=file]{width:100%;padding:14px;background:#09090c;border:1px solid #333;color:white;border-radius:9px;margin:12px 0}
button{padding:12px 17px;background:#8657f5;color:white;border:0;border-radius:9px;cursor:pointer;font-weight:bold}
button:disabled{opacity:.5;cursor:not-allowed}
.hidden{display:none}
.item{padding:14px 0;border-bottom:1px solid #333;display:flex;gap:10px;justify-content:space-between;align-items:center}
.delete{background:#ba354c;flex-shrink:0}
small{color:#888;line-height:1.6}
.status{color:#bba5ff;font-size:13px}
#list{max-height:600px;overflow-y:auto}
.top{display:flex;justify-content:space-between;align-items:center}
.back{color:#aaa;text-decoration:none;font-size:13px}
</style>
</head>
<body>
<div class="wrap">
 <div class="top">
  <h2><i data-lucide="shield-check"></i> RENDZZ ADMIN</h2>
  <a class="back" href="/">Lihat Website</a>
 </div>

 <div id="login" class="panel">
  <h2><i data-lucide="lock"></i> Admin Login</h2>
  <form id="loginForm">
   <input type="password" name="password" placeholder="Password admin" required autocomplete="current-password">
   <button type="submit">Login <i data-lucide="log-in"></i></button>
  </form>
  <p id="error" class="status"></p>
 </div>

 <div id="dashboard" class="hidden">
  <div class="panel">
   <h2><i data-lucide="layout-dashboard"></i> Dashboard</h2>
   <small>Rendzz Video Management</small>
   <form id="uploadForm">
    <input type="file" name="videos" id="videoFiles" accept=".mp4,.webm,.mov,.m4v" multiple required>
    <small>Pilih 1 sampai 100 video sekaligus. Maksimal 500 MB per video. Total maksimal 5 GB per request.</small>
    <br><br>
    <button id="uploadButton" type="submit"><i data-lucide="upload"></i> Upload Video</button>
   </form>
   <p id="status" class="status"></p>
  </div>

  <div class="panel">
   <h2><i data-lucide="video"></i> Video Library</h2>
   <div id="list"></div>
  </div>
  <button onclick="logout()"><i data-lucide="log-out"></i> Logout</button>
 </div>
</div>

<script>
const $=id=>document.getElementById(id);

async function api(url,opt={}){
 const r=await fetch(url,opt);
 const d=await r.json().catch(()=>({}));
 if(!r.ok)throw Error(d.error||"Request gagal");
 return d;
}

async function refresh(){
 const data=await api("/api/videos");
 $("list").innerHTML="";

 if(!data.length){
  $("list").textContent="Belum ada video.";
  return;
 }

 data.forEach(v=>{
  const row=document.createElement("div");
  row.className="item";

  const details=document.createElement("div");
  details.style.minWidth="0";

  const title=document.createElement("div");
  title.textContent=v.name;
  title.style.overflowWrap="anywhere";

  const size=document.createElement("small");
  size.textContent=(v.size/1048576).toFixed(1)+" MB";

  details.append(title,size);

  const btn=document.createElement("button");
  btn.className="delete";
  btn.textContent="Hapus";

  btn.onclick=async()=>{
   if(!confirm("Hapus video ini?"))return;
   try{
    await api("/api/videos/"+encodeURIComponent(v.id),{method:"DELETE"});
    await refresh();
   }catch(e){alert(e.message);}
  };

  row.append(details,btn);
  $("list").append(row);
 });
}

function show(){
 $("login").classList.add("hidden");
 $("dashboard").classList.remove("hidden");
 refresh().catch(e=>$("status").textContent=e.message);
}

$("loginForm").onsubmit=async e=>{
 e.preventDefault();
 const password=new FormData(e.target).get("password");

 try{
  await api("/api/login",{
   method:"POST",
   headers:{"Content-Type":"application/json"},
   body:JSON.stringify({password})
  });
  show();
 }catch(err){
  $("error").textContent=err.message;
 }
};

$("uploadForm").onsubmit=async e=>{
 e.preventDefault();

 const files=$("videoFiles").files;
 if(!files.length){
  $("status").textContent="Pilih minimal satu video!";
  return;
 }

 let total=0;
 for(const file of files){
  if(file.size>500*1024*1024){
   $("status").textContent=file.name+" melebihi 500 MB!";
   return;
  }
  total+=file.size;
 }

 if(total>5*1024*1024*1024){
  $("status").textContent="Total upload maksimal 5 GB per request.";
  return;
 }

 const formData=new FormData();
 for(const file of files)formData.append("videos",file);

 const button=$("uploadButton");
 button.disabled=true;
 $("status").textContent="Mengupload "+files.length+" video...";

 try{
  const result=await api("/api/upload",{
   method:"POST",
   body:formData
  });

  $("status").textContent=result.message;
  e.target.reset();
  await refresh();
 }catch(err){
  $("status").textContent="Upload gagal: "+err.message;
 }finally{
  button.disabled=false;
 }
};

async function logout(){
 try{
  await api("/api/logout",{method:"POST"});
  location.reload();
 }catch(e){
  alert(e.message);
 }
}

async function checkSession(){
 try{
  await api("/api/me");
  show();
 }catch{
  $("login").classList.remove("hidden");
  $("dashboard").classList.add("hidden");
 }
}

lucide.createIcons();
checkSession();
</script>
</body>
</html>
ADMIN

echo
echo "[9/10] Menyiapkan Nginx dan SSL..."

cat > "$CONF" <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name $DOMAIN;

    client_max_body_size 5g;

    location ^~ /.well-known/acme-challenge/ {
        root $WEBROOT;
        default_type text/plain;
        try_files \$uri =404;
    }

    location / {
        proxy_pass http://127.0.0.1:$PORT;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
        proxy_request_buffering off;
        proxy_buffering off;
    }
}
EOF

ln -sfn "$CONF" "$LINK"

nginx -t
systemctl enable --now nginx
systemctl reload nginx

if ! certbot certonly \
  --webroot -w "$WEBROOT" \
  -d "$DOMAIN" \
  --email "$EMAIL" \
  --agree-tos --non-interactive; then
  echo "Gagal mendapatkan SSL. HTTP config tetap tersedia."
  exit 1
fi

cat > "$CONF" <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name $DOMAIN;

    client_max_body_size 5g;

    location ^~ /.well-known/acme-challenge/ {
        root $WEBROOT;
        default_type text/plain;
        try_files \$uri =404;
    }

    location / {
        return 301 https://\$host\$request_uri;
    }
}

server {
    listen 443 ssl;
    listen [::]:443 ssl;
    server_name $DOMAIN;

    ssl_certificate /etc/letsencrypt/live/$DOMAIN/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/$DOMAIN/privkey.pem;

    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_session_cache shared:SSL:10m;
    ssl_session_timeout 1d;

    add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;

    client_max_body_size 5g;

    location / {
        proxy_pass http://127.0.0.1:$PORT;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
        proxy_request_buffering off;
        proxy_buffering off;
    }
}
EOF

echo
echo "[10/10] Membuat systemd service..."

cat > "$SERVICE" <<EOF
[Unit]
Description=Rendzz Video Streaming
After=network.target

[Service]
Type=simple
WorkingDirectory=$APP
EnvironmentFile=$ENV
Environment=NODE_ENV=production
ExecStart=$(command -v node) $APP/server.js
Restart=always
RestartSec=5
NoNewPrivileges=true
ProtectSystem=full
ReadWritePaths=$DATA
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF

mkdir -p /etc/letsencrypt/renewal-hooks/deploy

cat > /etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh <<'HOOK'
#!/bin/sh
systemctl reload nginx
HOOK

chmod +x /etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh

systemctl enable --now certbot.timer 2>/dev/null || true

nginx -t
systemctl daemon-reload
systemctl enable rendzz-video
systemctl restart rendzz-video
systemctl reload nginx

echo
echo "Menunggu service..."
sleep 3

if ! systemctl is-active --quiet rendzz-video; then
  echo "Service gagal berjalan:"
  journalctl -u rendzz-video -n 40 --no-pager || true
  exit 1
fi

echo
echo "Memeriksa homepage..."
if curl -fsS --max-time 20 "https://$DOMAIN/" >/dev/null; then
  echo "Homepage: OK"
else
  echo "Homepage: ERROR"
fi

echo
echo "Memeriksa API..."
if curl -fsS --max-time 20 "https://$DOMAIN/api/videos"; then
  echo
else
  echo "API belum merespons."
fi

echo
echo "=========================================="
echo "       RENDZZ VIDEO V3 SUCCESS"
echo "=========================================="
echo "Website : https://$DOMAIN"
echo "Admin   : https://$DOMAIN/admin"
echo "Login   : Password only"
echo "Port    : $PORT"
echo "Upload  : 100 video / request"
echo "Limit   : 500 MB / video"
echo "Batch   : 5 GB / request"
echo "SSL     : Let's Encrypt"
echo "Service : rendzz-video"
echo "Data    : $DATA/videos"
echo "App     : $APP"
echo "=========================================="
echo "Pterodactyl tidak diubah."
echo "HTTP otomatis redirect ke HTTPS."
