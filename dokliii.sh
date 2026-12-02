#!/usr/bin/env bash
set -Eeuo pipefail

APP="/opt/rendzz-video"
DATA="/var/lib/rendzz-video"
ENV="$APP/.env"
SERVICE="/etc/systemd/system/rendzz-video.service"
NGINX_AVAIL="/etc/nginx/sites-available"
NGINX_ENABLED="/etc/nginx/sites-enabled"
WEBROOT="/var/www/rendzz-video-acme"

if [[ "$EUID" -ne 0 ]]; then
  echo "Jalankan dengan sudo / sebagai root."
  exit 1
fi

# ============================================================
# PROMPT
# ============================================================
echo "========================================"
echo "     RENDZZ VIDEO V2 INSTALLER"
echo "========================================"
echo "Pterodactyl akan dibiarkan utuh."
echo

read -rp "Masukkan domain (contoh: video.domain.com): " DOMAIN
DOMAIN="${DOMAIN,,}"

if [[ ! "$DOMAIN" =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$ ]]; then
  echo "Format domain tidak valid."
  exit 1
fi

read -rp "Email untuk SSL Let's Encrypt: " EMAIL
if [[ ! "$EMAIL" =~ ^[^@]+@[^@]+\.[^@]+$ ]]; then
  echo "Email tidak valid."
  exit 1
fi

read -rsp "Password admin (min 12 karakter): " ADMIN_PASS
echo

if [[ ${#ADMIN_PASS} -lt 12 ]]; then
  echo "Password minimal 12 karakter."
  exit 1
fi

read -rp "Port aplikasi [3000]: " INPUT_PORT
PORT="${INPUT_PORT:-3000}"

if ! [[ "$PORT" =~ ^[0-9]+$ ]] || (( PORT < 1024 || PORT > 65535 )); then
  echo "Port tidak valid."
  exit 1
fi

SITE="rendzz-video-$DOMAIN"
CONF="$NGINX_AVAIL/$SITE"
LINK="$NGINX_ENABLED/$SITE"

# ============================================================
# [0] DNS CHECK
# ============================================================
echo
echo "[0/9] Memeriksa DNS $DOMAIN ..."

SERVER_IP=$(curl -fsS4 --max-time 10 https://api.ipify.org || true)
if [[ -z "$SERVER_IP" ]]; then
  echo "Gagal mendeteksi IP publik server. Cek koneksi."
  exit 1
fi

DOMAIN_IP=$(getent ahostsv4 "$DOMAIN" 2>/dev/null | awk 'NR==1{print $1}' || true)
if [[ -z "$DOMAIN_IP" ]]; then
  echo "Domain $DOMAIN belum punya A record."
  echo "Tambahkan dulu: A  $DOMAIN  ->  $SERVER_IP"
  exit 1
fi

if [[ "$DOMAIN_IP" != "$SERVER_IP" ]]; then
  echo "DNS belum mengarah ke server ini."
  echo "  $DOMAIN  ->  $DOMAIN_IP"
  echo "  server   ->  $SERVER_IP"
  echo "Tunggu propagasi (1-15 menit) lalu jalankan ulang."
  exit 1
fi

echo "DNS OK: $DOMAIN -> $SERVER_IP"

# ============================================================
# [1] CEK INSTALL / KONFIG (dengan cleanup sisa install gagal)
# ============================================================
echo
echo "[1/9] Memeriksa instalasi..."

FRESH=0
if [[ ! -d "$APP" || ! -f "$APP/server.js" ]]; then
  FRESH=1
  echo "Belum terinstall — mode INSTALL FRESH."
else
  echo "Sudah terinstall — mode UPDATE."
fi

# Cleanup konfigurasi nginx sisa install yang gagal (domain SAMA).
if [[ -e "$CONF" || -e "$LINK" ]]; then
  echo "Ditemukan konfigurasi nginx lama untuk domain ini:"
  echo "  $CONF"
  echo "  $LINK"
  echo "Kemungkinan sisa install yang gagal. Membersihkan..."
  rm -f "$CONF" "$LINK"
fi

# Cek domain dipakai site lain (selain milik kita).
if grep -RIlE "server_name[[:space:]]+[^;]*${DOMAIN//./\\.}([[:space:];]|$)" \
  "$NGINX_ENABLED" 2>/dev/null | grep -vF "$CONF"; then
  echo "Domain sudah digunakan konfigurasi Nginx lain:"
  grep -RIlE "server_name[[:space:]]+[^;]*${DOMAIN//./\\.}([[:space:];]|$)" \
    "$NGINX_ENABLED" 2>/dev/null | grep -vF "$CONF"
  echo "Batalkan: hapus/rename config tersebut dulu."
  exit 1
fi

mkdir -p "$DATA/videos"

# ============================================================
# [2] BACKUP
# ============================================================
BACKUP=""
if (( FRESH == 0 )); then
  echo "[2/9] Membuat backup aplikasi..."
  BACKUP="/root/rendzz-video-backup-$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$BACKUP"
  cp -a "$APP" "$BACKUP/"
  echo "Backup: $BACKUP"
else
  echo "[2/9] Skip backup (install baru)."
fi

# ============================================================
# [3] DEPENDENSI
# ============================================================
echo
echo "[3/9] Memasang kebutuhan..."

export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y nginx certbot curl openssl ca-certificates gnupg

NODE_MAJOR=0
if command -v node >/dev/null 2>&1; then
  NODE_MAJOR=$(node -v | sed 's/^v//' | cut -d. -f1)
fi

if (( NODE_MAJOR < 18 )); then
  echo "Memasang Node.js 20 LTS dari NodeSource..."
  curl -fsSL https://deb.nodesource.com/setup_20.x | bash -
  apt-get install -y nodejs
fi

mkdir -p "$APP/public"

if [[ ! -f "$APP/package.json" ]]; then
  cat > "$APP/package.json" <<'PKG'
{
  "name": "rendzz-video",
  "version": "2.0.0",
  "private": true,
  "main": "server.js"
}
PKG
fi

cd "$APP"
npm install --omit=dev express multer express-session bcryptjs helmet dotenv

# ============================================================
# [4] AUTH ADMIN
# ============================================================
echo
echo "[4/9] Mengatur autentikasi admin..."

HASH=$(ADMIN_PASS="$ADMIN_PASS" node -e '
const bcrypt=require("bcryptjs");
console.log(bcrypt.hashSync(process.env.ADMIN_PASS,12));
')
unset ADMIN_PASS

SECRET=$(openssl rand -hex 48)

cat > "$ENV" <<EOF
PORT=$PORT
ADMIN_HASH=$HASH
SESSION_SECRET=$SECRET
VIDEO_DIR=$DATA/videos
NODE_ENV=production
EOF

chmod 600 "$ENV"

# ============================================================
# [5] SERVER.JS
# ============================================================
echo
echo "[5/9] Menulis server.js..."

cat > "$APP/server.js" <<'EOF'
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

fs.mkdirSync(VIDEO_DIR,{recursive:true});

app.disable("x-powered-by");
app.set("trust proxy",1);

app.use(helmet({
  contentSecurityPolicy:false,
  crossOriginEmbedderPolicy:false
}));

app.use(express.json({limit:"1mb"}));

app.use(session({
  secret:process.env.SESSION_SECRET,
  resave:false,
  saveUninitialized:false,
  name:"rendzz.sid",
  cookie:{
    httpOnly:true,
    secure:true,
    sameSite:"strict",
    maxAge:8*60*60*1000
  }
}));

const auth=(req,res,next)=>{
  if(req.session.admin) return next();
  res.status(401).json({error:"Unauthorized"});
};

const attempts=new Map();

app.post("/api/login",async(req,res)=>{
  const ip=req.ip;
  const now=Date.now();
  const record=attempts.get(ip)||{count:0,time:now};

  if(now-record.time>15*60*1000){
    record.count=0;
    record.time=now;
  }

  if(record.count>=8){
    return res.status(429).json({
      error:"Terlalu banyak percobaan. Coba lagi nanti."
    });
  }

  const password=req.body?.password;

  if(typeof password!=="string" || password.length>200){
    return res.status(400).json({error:"Password tidak valid"});
  }

  const valid=bcrypt.compareSync(password,process.env.ADMIN_HASH);

  if(!valid){
    record.count++;
    attempts.set(ip,record);
    return res.status(401).json({error:"Password salah"});
  }

  attempts.delete(ip);

  req.session.regenerate(err=>{
    if(err) return res.status(500).json({error:"Session gagal"});
    req.session.admin=true;
    res.json({ok:true});
  });
});

app.post("/api/logout",auth,(req,res)=>{
  req.session.destroy(()=>res.json({ok:true}));
});

function getVideos(){
  return fs.readdirSync(VIDEO_DIR)
    .filter(f=>/\.(mp4|webm|mov|m4v)$/i.test(f))
    .map(f=>({
      id:f,
      name:f.replace(/^\d+-[a-f0-9]+/,"").replace(/[_-]/g," "),
      size:fs.statSync(path.join(VIDEO_DIR,f)).size
    })).reverse();
}

app.get("/api/videos",(req,res)=>{
  res.json(getVideos());
});

app.get("/media/:id",(req,res)=>{
  const id=req.params.id;

  if(!/^[a-zA-Z0-9._-]+$/.test(id))
    return res.sendStatus(400);

  const file=path.join(VIDEO_DIR,id);

  if(!fs.existsSync(file) || !fs.statSync(file).isFile())
    return res.sendStatus(404);

  res.setHeader("Content-Disposition","inline");
  res.setHeader("X-Content-Type-Options","nosniff");
  res.type(path.extname(file));
  res.sendFile(file);
});

const upload=multer({
  storage:multer.diskStorage({
    destination:VIDEO_DIR,
    filename:(req,file,cb)=>{
      const ext=path.extname(file.originalname).toLowerCase();
      cb(null,Date.now()+"-"+crypto.randomBytes(8).toString("hex")+ext);
    }
  }),
  limits:{fileSize:500*1024*1024},
  fileFilter:(req,file,cb)=>{
    const ext=path.extname(file.originalname).toLowerCase();
    const allowed=[".mp4",".webm",".mov",".m4v"];
    if(!allowed.includes(ext))
      return cb(new Error("Format video tidak didukung"));
    cb(null,true);
  }
});

app.post("/api/upload",auth,(req,res)=>{
  upload.single("video")(req,res,err=>{
    if(err){
      return res.status(400).json({
        error:err.code==="LIMIT_FILE_SIZE"
          ?"Maksimal 500 MB"
          :err.message
      });
    }
    if(!req.file)
      return res.status(400).json({error:"Video belum dipilih"});
    res.json({ok:true});
  });
});

app.delete("/api/videos/:id",auth,(req,res)=>{
  const id=req.params.id;

  if(!/^[a-zA-Z0-9._-]+$/.test(id))
    return res.sendStatus(400);

  const file=path.join(VIDEO_DIR,id);

  if(fs.existsSync(file)) fs.unlinkSync(file);
  res.json({ok:true});
});

app.get("/admin",(req,res)=>{
  res.sendFile(path.join(__dirname,"public/admin.html"));
});

app.use(express.static(path.join(__dirname,"public")));

app.listen(PORT,"127.0.0.1",()=>{
  console.log("RENDZZ VIDEO V2 running on "+PORT);
});
EOF

# ============================================================
# [6] ADMIN.HTML
# ============================================================
echo
echo "[6/9] Menulis admin.html..."

cat > "$APP/public/admin.html" <<'EOF'
<!DOCTYPE html>
<html lang="id">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Rendzz Video Admin</title>
<script src="https://unpkg.com/lucide@latest"></script>
<style>
*{box-sizing:border-box}
body{margin:0;background:#09090c;color:#eee;font-family:Arial}
.wrap{max-width:800px;margin:50px auto;padding:20px}
.panel{background:#15151c;border:1px solid #292932;border-radius:16px;padding:25px;margin-bottom:20px}
input{width:100%;padding:14px;background:#09090c;border:1px solid #333;color:white;border-radius:9px;margin:12px 0}
button{padding:12px 18px;background:#8657f5;color:white;border:0;border-radius:9px;cursor:pointer;font-weight:bold}
.hidden{display:none}
.item{padding:14px 0;border-bottom:1px solid #333;display:flex;gap:10px;justify-content:space-between;align-items:center}
.delete{background:#ba354c}
small{color:#888}
</style>
</head>
<body>
<div class="wrap">
<div id="login" class="panel">
<h2><i data-lucide="shield-check"></i> Admin Login</h2>
<form id="loginForm">
<input type="password" name="password" placeholder="Password admin" required autocomplete="current-password">
<button type="submit">Login <i data-lucide="log-in"></i></button>
</form>
<p id="error" style="color:#ff657c"></p>
</div>

<div id="dashboard" class="hidden">
<div class="panel">
<h2><i data-lucide="layout-dashboard"></i> Dashboard</h2>
<p><small>Rendzz Video Management</small></p>
<form id="uploadForm">
<input type="file" name="video" accept=".mp4,.webm,.mov,.m4v" required>
<small>MP4 / WEBM / MOV / M4V — Maksimal 500 MB</small>
<br><br>
<button type="submit"><i data-lucide="upload"></i> Upload Video</button>
</form>
<p id="status"></p>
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

const title=document.createElement("span");
title.textContent=v.name+" ("+(v.size/1048576).toFixed(1)+" MB)";

const btn=document.createElement("button");
btn.className="delete";
btn.textContent="Hapus";
btn.onclick=async()=>{
if(!confirm("Hapus video ini?"))return;
try{
await api("/api/videos/"+encodeURIComponent(v.id),{method:"DELETE"});
refresh();
}catch(e){alert(e.message);}
};

row.append(title,btn);
$("list").append(row);
});
}

function show(){
$("login").classList.add("hidden");
$("dashboard").classList.remove("hidden");
refresh();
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
}catch(err){$("error").textContent=err.message;}
};

$("uploadForm").onsubmit=async e=>{
e.preventDefault();
$("status").textContent="Mengupload video...";
try{
await api("/api/upload",{
method:"POST",
body:new FormData(e.target)
});
$("status").textContent="Upload berhasil!";
e.target.reset();
refresh();
}catch(err){$("status").textContent=err.message;}
};

async function logout(){
await api("/api/logout",{method:"POST"});
location.reload();
}

lucide.createIcons();
</script>
</body>
</html>
EOF

# ============================================================
# [7] NGINX HTTP + ACME
# ============================================================
echo
echo "[7/9] Menyiapkan HTTP + ACME challenge..."

mkdir -p "$WEBROOT/.well-known/acme-challenge"
mkdir -p "$NGINX_AVAIL" "$NGINX_ENABLED"

cat > "$CONF" <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name $DOMAIN;

    client_max_body_size 510m;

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
    }
}
EOF

ln -sf "$CONF" "$LINK"

nginx -t
systemctl enable --now nginx
systemctl reload nginx

echo "Meminta sertifikat SSL Let's Encrypt..."

if ! certbot certonly \
       --webroot -w "$WEBROOT" \
       -d "$DOMAIN" \
       --email "$EMAIL" \
       --agree-tos --non-interactive; then
  echo
  echo "GAGAL mendapatkan sertifikat SSL."
  echo "Server tetap melayani HTTP di http://$DOMAIN"
  exit 1
fi

# ============================================================
# [8] NGINX HTTPS FINAL — kompatibel nginx 1.24 & 1.25+
# ============================================================
echo
echo "[8/9] Mengaktifkan HTTPS penuh..."

# Deteksi versi nginx: `http2 on;` baru ada di 1.25.1+.
# nginx 1.24 (Ubuntu 24.04) harus pakai `listen 443 ssl http2;`.
NGINX_VER=$(nginx -v 2>&1 | sed -E 's#.*/([0-9]+\.[0-9]+\.[0-9]+).*#\1#')
NGINX_MAJ=$(echo "$NGINX_VER" | cut -d. -f1)
NGINX_MIN=$(echo "$NGINX_VER" | cut -d. -f2)

if (( NGINX_MAJ > 1 || (NGINX_MAJ == 1 && NGINX_MIN >= 25) )); then
  HTTP2_LISTEN=$'    listen 443 ssl;\n    listen [::]:443 ssl;\n    http2 on;'
  echo "nginx $NGINX_VER — pakai 'http2 on;'"
else
  HTTP2_LISTEN=$'    listen 443 ssl http2;\n    listen [::]:443 ssl http2;'
  echo "nginx $NGINX_VER — pakai 'listen ... http2'"
fi

cat > "$CONF" <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name $DOMAIN;

    client_max_body_size 510m;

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
    $HTTP2_LISTEN
    server_name $DOMAIN;

    ssl_certificate     /etc/letsencrypt/live/$DOMAIN/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/$DOMAIN/privkey.pem;

    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_ciphers 'ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384';
    ssl_prefer_server_ciphers off;
    ssl_session_cache shared:SSL:10m;
    ssl_session_timeout 1d;
    ssl_stapling on;
    ssl_stapling_verify on;

    add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;

    client_max_body_size 510m;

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
    }
}
EOF

# ============================================================
# [9] SYSTEMD + HOOK
# ============================================================
echo
echo "[9/9] Mengaktifkan service..."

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

# --- test nginx SEBELUM reload biar tidak crash seperti tadi ---
if ! nginx -t; then
  echo
  echo "ERROR: konfigurasi nginx tidak valid. Tidak reload nginx."
  echo "Cek: $CONF"
  exit 1
fi

systemctl daemon-reload
systemctl enable rendzz-video
systemctl restart rendzz-video
systemctl reload nginx

# ============================================================
# VERIFIKASI
# ============================================================
sleep 2
if ! systemctl is-active --quiet rendzz-video; then
  echo "WARNING: service rendzz-video tidak berjalan!"
  journalctl -u rendzz-video -n 30 --no-pager || true
  exit 1
fi

if curl -fsS --max-time 15 "https://$DOMAIN/api/videos" >/dev/null; then
  HTTPS_OK="YES"
else
  HTTPS_OK="NO (cek firewall/DNS)"
fi

echo
echo "========================================"
echo "       RENDZZ VIDEO V2 SUCCESS"
echo "========================================"
echo "Website    : https://$DOMAIN"
echo "Admin      : https://$DOMAIN/admin"
echo "Login      : PASSWORD ONLY"
echo "Upload     : MAX 500 MB"
echo "SSL        : Let's Encrypt (auto-renew)"
echo "HTTPS test : $HTTPS_OK"
echo "Service    : rendzz-video"
echo "Mode       : $([[ $FRESH == 1 ]] && echo INSTALL || echo UPDATE)"
echo "Backup     : ${BACKUP:-(none)}"
echo "========================================"
echo "HTTP otomatis redirect ke HTTPS."
echo "Pterodactyl configuration untouched."
