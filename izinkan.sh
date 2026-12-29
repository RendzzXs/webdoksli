#!/usr/bin/env bash
# ============================================================
#  RenClouds Payment Gateway — Auto Installer
#  Domain  : payment.duckdns.top
#  Port    : 2000 (internal, tidak ganggu Pterodactyl)
#  HTTPS   : Caddy auto Let's Encrypt
#  Panel   : TIDAK disentuh (isolated di /opt/renclouds)
# ============================================================
set -euo pipefail

DOMAIN="${DOMAIN:-payment.duckdns.top}"
APP_DIR="/opt/renclouds"
APP_USER="renclouds"
PORT="${PORT:-2000}"
DUCKDNS_TOKEN="${DUCKDNS_TOKEN:-}"   # opsional: isi token duckdns buat auto-update IP
ADMIN_USER="${ADMIN_USER:-admin}"
ADMIN_PASS="${ADMIN_PASS:-admin123}"
JWT_SECRET="${JWT_SECRET:-$(openssl rand -hex 32)}"

C_OK="\e[32m"; C_ERR="\e[31m"; C_INFO="\e[36m"; C_WARN="\e[33m"; C_RST="\e[0m"
log()  { echo -e "${C_INFO}[INFO]${C_RST} $*"; }
ok()   { echo -e "${C_OK}[ OK ]${C_RST} $*"; }
warn() { echo -e "${C_WARN}[WARN]${C_RST} $*"; }
err()  { echo -e "${C_ERR}[FAIL]${C_RST} $*"; exit 1; }

[ "$(id -u)" -eq 0 ] || err "Jalankan sebagai root: sudo bash install.sh"

log "Mulai instalasi RenClouds Gateway di ${DOMAIN}"

# ------------------------------------------------------------
# 1. INSTALL NODE.JS 20 (tidak ganggu node panel)
# ------------------------------------------------------------
if ! command -v node >/dev/null 2>&1 || [ "$(node -v | cut -d. -f1 | tr -d v)" -lt 18 ]; then
  log "Install Node.js 20..."
  curl -fsSL https://deb.nodesource.com/setup_20.x | bash -
  apt-get install -y nodejs
fi
ok "Node $(node -v) / npm $(npm -v)"

# ------------------------------------------------------------
# 2. BUAT USER & FOLDER TERISOLASI
# ------------------------------------------------------------
id "$APP_USER" &>/dev/null || useradd --system --create-home --shell /usr/sbin/nologin "$APP_USER"
mkdir -p "$APP_DIR/public"
ok "Folder $APP_DIR siap"

# ------------------------------------------------------------
# 3. TULIS package.json
# ------------------------------------------------------------
cat > "$APP_DIR/package.json" <<'EOF'
{
  "name": "renclouds-gateway",
  "version": "1.0.0",
  "main": "server.js",
  "scripts": { "start": "node server.js" },
  "dependencies": {
    "express": "^4.19.2",
    "bcryptjs": "^2.4.3",
    "jsonwebtoken": "^9.0.2",
    "qrcode": "^1.5.4"
  },
  "engines": { "node": ">=18" }
}
EOF
ok "package.json dibuat"

# ------------------------------------------------------------
# 4. TULIS server.js
# ------------------------------------------------------------
cat > "$APP_DIR/server.js" <<'SERVEREOF'
// server.js — RenClouds Payment Gateway
const fs = require("fs");
const path = require("path");
const os = require("os");
const crypto = require("crypto");
const express = require("express");
const bcrypt = require("bcryptjs");
const jwt = require("jsonwebtoken");
const QRCode = require("qrcode");

const PORT = Number(process.env.PORT) || 2000;
const HOST = process.env.HOST || "127.0.0.1";
const JWT_SECRET = process.env.JWT_SECRET || "renclouds-secret";
const ADMIN_USER = process.env.ADMIN_USER || "admin";
const ADMIN_PASS = process.env.ADMIN_PASS || "admin123";
const BASE_URL = process.env.BASE_URL || `https://${process.env.DOMAIN || "payment.duckdns.top"}`;
const QRIS_STATIC = process.env.QRIS_STATIC ||
  "00020101021126610016ID.CO.SHOPEE.WWW01189360091800245918810208245918810303UMI51440014ID.CO.QRIS.WWW0215ID10266765193290303UMI5204581653033605802ID5911Toko Ponsel6008SEMARANG61055057862070703A0163049AB8";

const DATA_FILE = path.join(__dirname, "data.json");
let db = { users: [], deposits: [], withdrawals: [], logs: [] };
if (fs.existsSync(DATA_FILE)) { try { db = JSON.parse(fs.readFileSync(DATA_FILE, "utf8")); } catch {} }
function saveDB() { fs.writeFileSync(DATA_FILE, JSON.stringify(db, null, 2)); }
if (!fs.existsSync(DATA_FILE)) saveDB();

// ---- QRIS ----
function parseTLV(p) { const o=[];let i=0;while(i<p.length){const t=p.substr(i,2),ls=p.substr(i+2,2);if(!/^\d{2}$/.test(ls))break;const l=parseInt(ls,10);o.push({tag:t,len:l,value:p.substr(i+4,l)});i+=4+l;}return o; }
function tlv(t,v){return `${t}${v.length.toString().padStart(2,"0")}${v}`;}
function crc16(s){let c=0xffff;for(let i=0;i<s.length;i++){c^=s.charCodeAt(i)<<8;for(let j=0;j<8;j++)c=(c&0x8000)?((c<<1)^0x1021)&0xffff:(c<<1)&0xffff;}return c.toString(16).toUpperCase().padStart(4,"0");}
function buildDynamicQRIS(staticPayload, amount, bill){
  let list = parseTLV(staticPayload).filter(t=>t.tag!=="63");
  let h01=false,h54=false,h62=false;
  list = list.map(t=>{ if(t.tag==="01"){h01=true;return{...t,value:"12"};} if(t.tag==="54"){h54=true;return{...t,value:String(amount)};} if(t.tag==="62")h62=true; return t;});
  if(!h01)list.push({tag:"01",value:"12"});
  if(!h54)list.push({tag:"54",value:String(amount)});
  if(!h62)list.push({tag:"62",value:tlv("01",bill||`INV${Date.now().toString().slice(-8)}`)});
  list.sort((a,b)=>parseInt(a.tag,10)-parseInt(b.tag,10));
  let payload=list.map(t=>tlv(t.tag,t.value)).join("");payload+="6304";payload+=crc16(payload);return payload;
}

// ---- FEE ----
function getMonthKey(){const d=new Date();return `${d.getFullYear()}-${String(d.getMonth()+1).padStart(2,"0")}`;}
function ensureMonthlyReset(u){const mk=getMonthKey();if(u.feeMonth!==mk){u.feeMonth=mk;u.feePaidCount=0;}return u;}
function calculateFee(u,amount){ensureMonthlyReset(u);if((u.feePaidCount||0)<5){u.feePaidCount=(u.feePaidCount||0)+1;return{fee:0,isFree:true,freeLeft:5-u.feePaidCount,net:amount};}return{fee:400,isFree:false,freeLeft:0,net:Math.max(0,amount-400)};}

// ---- AUTH ----
function auth(req,res,next){const h=req.headers.authorization||"";const t=h.startsWith("Bearer ")?h.slice(7):null;if(!t)return res.status(401).json({success:false,message:"No token"});try{req.user=jwt.verify(t,JWT_SECRET);next();}catch{return res.status(401).json({success:false,message:"Invalid token"});}}
function authAdmin(req,res,next){auth(req,res,()=>{if(req.user.role!=="admin")return res.status(403).json({success:false,message:"Admin only"});next();});}

const app = express();
app.use(express.json({limit:"2mb"}));
const PUBLIC_DIR = path.join(__dirname, "public");
app.use(express.static(PUBLIC_DIR));

app.get("/api/health",(req,res)=>res.json({success:true,message:"RenClouds running",port:PORT,publicUrl:BASE_URL,time:new Date().toISOString()}));

// ---- AUTH API ----
app.post("/api/auth/register", async (req,res)=>{
  const {username,email,password}=req.body||{};
  if(!username||!password)return res.json({success:false,message:"Username & password wajib"});
  if(db.users.find(u=>u.username===username))return res.json({success:false,message:"Username sudah dipakai"});
  const hash=await bcrypt.hash(password,10);
  const user={id:crypto.randomBytes(6).toString("hex"),username,email:email||"",password:hash,role:"user",balance:0,banned:false,
    apiKey:"rc_"+crypto.randomBytes(16).toString("hex"),feeMonth:getMonthKey(),feePaidCount:0,totalTx:0,createdAt:Date.now()};
  db.users.push(user);saveDB();
  res.json({success:true,message:"Register sukses"});
});

app.post("/api/auth/login", async (req,res)=>{
  const {username,password}=req.body||{};
  if(username===ADMIN_USER&&password===ADMIN_PASS){
    const token=jwt.sign({username,role:"admin"},JWT_SECRET,{expiresIn:"7d"});
    return res.json({success:true,token,user:{username,role:"admin"}});
  }
  const u=db.users.find(x=>x.username===username);
  if(!u)return res.json({success:false,message:"User tidak ditemukan"});
  if(u.banned)return res.json({success:false,message:"Akun dibanned"});
  const ok=await bcrypt.compare(password,u.password);
  if(!ok)return res.json({success:false,message:"Password salah"});
  const token=jwt.sign({username,role:"user"},JWT_SECRET,{expiresIn:"7d"});
  res.json({success:true,token,user:{username,role:"user"}});
});

// ---- USER API ----
app.get("/api/user/me",auth,(req,res)=>{
  const u=db.users.find(x=>x.username===req.user.username);
  if(!u)return res.json({success:false,message:"User not found"});
  ensureMonthlyReset(u);
  const freeLeft=Math.max(0,5-(u.feePaidCount||0));
  res.json({success:true,user:{username:u.username,balance:u.balance,apiKey:u.apiKey,totalTx:u.totalTx,freeLeft,role:u.role}});
});

app.post("/api/deposit",auth,(req,res)=>{
  const {amount}=req.body||{};
  if(!amount||isNaN(amount)||amount<100)return res.json({success:false,message:"Nominal minimal Rp 100"});
  const u=db.users.find(x=>x.username===req.user.username);
  if(!u)return res.json({success:false,message:"User not found"});
  const bill=`INV${Date.now().toString().slice(-8)}`;
  const payload=buildDynamicQRIS(QRIS_STATIC,Number(amount),bill);
  const qrisId=crypto.randomBytes(4).toString("hex");
  db.deposits.push({id:qrisId,username:u.username,amount:Number(amount),bill,payload,paid:false,createdAt:Date.now()});
  saveDB();
  res.json({success:true,data:{qrisId,bill,payload,amount:Number(amount),qrUrl:`${BASE_URL}/qr/${qrisId}`}});
});

app.get("/qr/:id", async (req,res)=>{
  const d=db.deposits.find(x=>x.id===req.params.id);
  if(!d)return res.status(404).send("QR not found");
  try{const buf=await QRCode.toBuffer(d.payload,{width:400,margin:2});res.type("png").send(buf);}catch(e){res.status(500).send(e.message);}
});

app.get("/api/user/deposits",auth,(req,res)=>{
  const data=db.deposits.filter(d=>d.username===req.user.username).sort((a,b)=>b.createdAt-a.createdAt);
  res.json({success:true,data});
});
app.get("/api/user/withdrawals",auth,(req,res)=>{
  const data=db.withdrawals.filter(w=>w.username===req.user.username).sort((a,b)=>b.createdAt-a.createdAt);
  res.json({success:true,data});
});
app.post("/api/user/reset-apikey",auth,(req,res)=>{
  const u=db.users.find(x=>x.username===req.user.username);
  u.apiKey="rc_"+crypto.randomBytes(16).toString("hex");saveDB();
  res.json({success:true,apiKey:u.apiKey});
});
app.post("/api/withdraw",auth,(req,res)=>{
  const {amount,account}=req.body||{};
  const u=db.users.find(x=>x.username===req.user.username);
  if(!u)return res.json({success:false,message:"User not found"});
  if(u.banned)return res.json({success:false,message:"Akun dibanned"});
  if(!amount||amount<1000)return res.json({success:false,message:"Minimal Rp 1.000"});
  if(u.balance<amount)return res.json({success:false,message:"Saldo tidak cukup"});
  u.balance-=Number(amount);
  const wd={id:crypto.randomBytes(4).toString("hex"),username:u.username,amount:Number(amount),account,status:"pending",createdAt:Date.now()};
  db.withdrawals.push(wd);saveDB();
  res.json({success:true,message:"Permintaan terkirim",data:wd});
});

// ---- ADMIN API ----
app.get("/api/admin/users",authAdmin,(req,res)=>{
  res.json({success:true,data:db.users.map(u=>({username:u.username,balance:u.balance,banned:u.banned}))});
});
app.get("/api/admin/deposits",authAdmin,(req,res)=>res.json({success:true,data:db.deposits.slice().reverse()}));
app.get("/api/admin/withdrawals",authAdmin,(req,res)=>res.json({success:true,data:db.withdrawals.slice().reverse()}));
app.post("/api/admin/add-balance",authAdmin,(req,res)=>{
  const {username,amount}=req.body||{};
  const u=db.users.find(x=>x.username===username);
  if(!u)return res.json({success:false,message:"User not found"});
  u.balance+=Number(amount);saveDB();
  res.json({success:true,balance:u.balance});
});
app.post("/api/admin/toggle-ban",authAdmin,(req,res)=>{
  const {username}=req.body||{};
  const u=db.users.find(x=>x.username===username);
  if(!u)return res.json({success:false,message:"User not found"});
  u.banned=!u.banned;saveDB();
  res.json({success:true,banned:u.banned});
});
app.post("/api/admin/withdraw-action",authAdmin,(req,res)=>{
  const {id,action}=req.body||{};
  const wd=db.withdrawals.find(w=>w.id===id);
  if(!wd)return res.json({success:false,message:"WD not found"});
  if(wd.status!=="pending")return res.json({success:false,message:"Sudah diproses"});
  if(action==="approve"){wd.status="approved";}
  else{wd.status="rejected";const u=db.users.find(x=>x.username===wd.username);if(u)u.balance+=wd.amount;}
  saveDB();
  res.json({success:true,status:wd.status});
});

// ---- PUBLIC API ----
app.post("/api/public/create-qris",(req,res)=>{
  const key=req.headers["x-api-key"];
  const u=db.users.find(x=>x.apiKey===key);
  if(!u)return res.status(401).json({success:false,message:"Invalid API key"});
  if(u.banned)return res.status(403).json({success:false,message:"Banned"});
  const {amount}=req.body||{};
  if(!amount||amount<100)return res.json({success:false,message:"Minimal Rp 100"});
  const bill=`INV${Date.now().toString().slice(-8)}`;
  const payload=buildDynamicQRIS(QRIS_STATIC,Number(amount),bill);
  const qrisId=crypto.randomBytes(4).toString("hex");
  db.deposits.push({id:qrisId,username:u.username,amount:Number(amount),bill,payload,paid:false,createdAt:Date.now()});
  saveDB();
  res.json({success:true,data:{qrisId,bill,payload,amount:Number(amount),qrUrl:`${BASE_URL}/qr/${qrisId}`}});
});

// ---- MARK PAID (webhook/admin, opsional) ----
app.post("/api/mark-paid",(req,res)=>{
  const {qris_id,transaction_id}=req.body||{};
  if(!qris_id||!transaction_id)return res.json({success:false,message:"qris_id & transaction_id wajib"});
  const d=db.deposits.find(x=>x.id===qris_id);
  if(!d)return res.status(404).json({success:false,message:"QR not found"});
  if(d.paid)return res.json({success:false,message:"Sudah dibayar"});
  const u=db.users.find(x=>x.username===d.username);
  if(!u)return res.status(404).json({success:false,message:"User not found"});
  const feeInfo=calculateFee(u,d.amount);
  u.balance+=feeInfo.net;u.totalTx+=1;d.paid=true;d.transactionId=transaction_id;d.fee=feeInfo.fee;d.net=feeInfo.net;d.paidAt=Date.now();
  saveDB();
  res.json({success:true,message:"Deposit lunas",fee:feeInfo.fee,net:feeInfo.net,balance:u.balance});
});

app.listen(PORT, HOST, ()=>{
  console.log(`🚀 RenClouds Gateway on ${HOST}:${PORT} → ${BASE_URL}`);
  console.log(`👑 Admin: ${ADMIN_USER} / ${ADMIN_PASS}`);
});
SERVEREOF
ok "server.js dibuat"

# ------------------------------------------------------------
# 5. TULIS SEMUA HTML (public/*)
# ------------------------------------------------------------
cat > "$APP_DIR/public/index.html" <<'HTMLEOF'
<!DOCTYPE html><html lang="id"><head><meta charset="UTF-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>RenClouds — Payment Gateway</title>
<style>
*{box-sizing:border-box;font-family:-apple-system,system-ui,sans-serif;margin:0;padding:0}
body{background:#0b1120;color:#e2e8f0;line-height:1.6}a{color:#38bdf8;text-decoration:none}
.nav{display:flex;justify-content:space-between;align-items:center;padding:16px 24px;background:#111827;border-bottom:1px solid #1f2937}
.logo{display:flex;align-items:center;gap:8px;font-weight:700;font-size:18px}
.hero{text-align:center;padding:80px 24px;background:radial-gradient(circle at top,#1e3a8a,#0b1120 70%)}
.hero h1{font-size:40px;margin-bottom:12px}.hero p{color:#94a3b8;max-width:600px;margin:0 auto 24px}
.btn{display:inline-block;padding:12px 24px;background:#2563eb;color:#fff;border-radius:10px;font-weight:600;margin:4px}
.btn:hover{background:#1d4ed8}.btn.outline{background:transparent;border:1px solid #38bdf8;color:#38bdf8}
.features{display:grid;grid-template-columns:repeat(auto-fit,minmax(220px,1fr));gap:16px;padding:48px 24px;max-width:1000px;margin:auto}
.card{background:#111827;border:1px solid #1f2937;border-radius:14px;padding:20px}
.card h3{margin-bottom:8px;color:#38bdf8}
.faq{padding:48px 24px;max-width:800px;margin:auto}.faq h2{text-align:center;margin-bottom:24px}
details{background:#111827;border:1px solid #1f2937;border-radius:10px;padding:14px;margin-bottom:10px}
summary{cursor:pointer;font-weight:600}
.warn{background:#7f1d1d;border:1px solid #b91c1c;border-radius:10px;padding:14px;margin:16px 0;color:#fca5a5}
footer{text-align:center;padding:24px;color:#64748b;font-size:13px;border-top:1px solid #1f2937}
</style></head><body>
<div class="nav"><div class="logo">☁️ RenClouds</div><div><a href="/login" class="btn">Login</a><a href="/register" class="btn outline">Register</a></div></div>
<section class="hero">
  <h1>Payment Gateway Otomatis</h1>
  <p>Terima pembayaran QRIS otomatis, kelola saldo, tarik dana, dan integrasi API — semua dalam satu dashboard.</p>
  <a href="/register" class="btn">Mulai Gratis — 5x Bebas Biaya</a>
  <a href="/login" class="btn outline">Masuk</a>
</section>
<section class="features">
  <div class="card"><h3>⚡ QRIS Dinamis</h3><p>Generate QRIS otomatis dari nominal deposit.</p></div>
  <div class="card"><h3>🔑 API Key</h3><p>Integrasi ke bot/website lo dengan REST API.</p></div>
  <div class="card"><h3>💸 Tarik Saldo</h3><p>Withdraw saldo kapan saja ke rekening/e-wallet.</p></div>
  <div class="card"><h3>📊 Dashboard</h3><p>Riwayat transaksi lengkap + statistik real-time.</p></div>
</section>
<section class="faq">
  <h2>❓ FAQ</h2>
  <div class="warn">🚫 <b>Anti Judol!</b> RenClouds <b>DILARANG KERAS</b> digunakan untuk judi online, slot, togel, atau aktivitas ilegal. Akun akan diblokir permanen tanpa pengembalian saldo.</div>
  <details><summary>Berapa biaya transaksi?</summary><p>User baru gratis 5x transaksi pertama. Setelah itu fee Rp 400 per transaksi. Kuota gratis reset setiap tanggal 1.</p></details>
  <details><summary>Apakah ada biaya bulanan?</summary><p>Tidak. Hanya fee per transaksi setelah kuota gratis habis.</p></details>
  <details><summary>Bagaimana cara tarik saldo?</summary><p>Masuk dashboard → menu Tarik Saldo → isi nominal & rekening. Diproses admin maksimal 1x24 jam.</p></details>
  <details><summary>Apakah data saya aman?</summary><p>Password di-hash dengan bcrypt, token JWT, dan API key bisa di-reset kapan saja dari dashboard.</p></details>
  <details><summary>Apakah bisa dipakai untuk judi online?</summary><p><b>Tidak.</b> RenClouds menolak keras aktivitas judol. Pelanggaran = banned permanen.</p></details>
</section>
<footer>© 2026 RenClouds Payment Gateway · payment.duckdns.top</footer>
</body></html>
HTMLEOF

cat > "$APP_DIR/public/login.html" <<'HTMLEOF'
<!DOCTYPE html><html lang="id"><head><meta charset="UTF-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Login — RenClouds</title>
<style>
*{box-sizing:border-box;font-family:-apple-system,system-ui,sans-serif;margin:0;padding:0}
body{background:#0b1120;color:#e2e8f0;min-height:100vh;display:flex;align-items:center;justify-content:center;padding:24px}
.card{background:#111827;border:1px solid #1f2937;border-radius:16px;padding:28px;width:100%;max-width:380px}
h1{font-size:22px;margin-bottom:6px}p.sub{color:#94a3b8;font-size:13px;margin-bottom:20px}
label{display:block;font-size:12px;color:#94a3b8;margin-bottom:4px}
input{width:100%;padding:10px 12px;border-radius:8px;border:1px solid #334155;background:#0b1120;color:#e2e8f0;margin-bottom:12px}
button{width:100%;padding:11px;border:none;border-radius:8px;background:#2563eb;color:#fff;font-weight:600;cursor:pointer}
button:hover{background:#1d4ed8}
.msg{padding:10px;border-radius:8px;font-size:13px;margin-bottom:12px;display:none}
.msg.err{background:#7f1d1d;color:#fca5a5;display:block}
.msg.ok{background:#064e3b;color:#6ee7b7;display:block}
a{color:#38bdf8}
</style></head><body>
<div class="card">
  <h1>☁️ Login RenClouds</h1>
  <p class="sub">Masuk ke dashboard payment gateway</p>
  <div id="msg" class="msg"></div>
  <label>Username</label><input id="username" autocomplete="username">
  <label>Password</label><input id="password" type="password" autocomplete="current-password">
  <button onclick="login()">Masuk</button>
  <p style="margin-top:14px;font-size:13px;text-align:center">Belum punya akun? <a href="/register">Register</a></p>
</div>
<script>
async function login(){
  const u=document.getElementById("username").value.trim();
  const p=document.getElementById("password").value;
  const m=document.getElementById("msg");
  if(!u||!p){m.className="msg err";m.textContent="Isi username & password";return;}
  try{
    const res=await fetch("/api/auth/login",{method:"POST",headers:{"Content-Type":"application/json"},body:JSON.stringify({username:u,password:p})});
    const d=await res.json();
    if(!d.success){m.className="msg err";m.textContent=d.message;return;}
    localStorage.setItem("token",d.token);
    localStorage.setItem("user",JSON.stringify(d.user));
    m.className="msg ok";m.textContent="Login sukses! Redirect...";
    setTimeout(()=>location.href=d.user.role==="admin"?"/admin":"/dashboard",800);
  }catch(e){m.className="msg err";m.textContent=e.message;}
}
</script></body></html>
HTMLEOF

cat > "$APP_DIR/public/register.html" <<'HTMLEOF'
<!DOCTYPE html><html lang="id"><head><meta charset="UTF-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Register — RenClouds</title>
<style>
*{box-sizing:border-box;font-family:-apple-system,system-ui,sans-serif;margin:0;padding:0}
body{background:#0b1120;color:#e2e8f0;min-height:100vh;display:flex;align-items:center;justify-content:center;padding:24px}
.card{background:#111827;border:1px solid #1f2937;border-radius:16px;padding:28px;width:100%;max-width:400px}
h1{font-size:22px;margin-bottom:6px}p.sub{color:#94a3b8;font-size:13px;margin-bottom:20px}
label{display:block;font-size:12px;color:#94a3b8;margin-bottom:4px}
input{width:100%;padding:10px 12px;border-radius:8px;border:1px solid #334155;background:#0b1120;color:#e2e8f0;margin-bottom:12px}
button{width:100%;padding:11px;border:none;border-radius:8px;background:#2563eb;color:#fff;font-weight:600;cursor:pointer}
button:hover{background:#1d4ed8}
.msg{padding:10px;border-radius:8px;font-size:13px;margin-bottom:12px;display:none}
.msg.err{background:#7f1d1d;color:#fca5a5;display:block}
.msg.ok{background:#064e3b;color:#6ee7b7;display:block}
a{color:#38bdf8}
</style></head><body>
<div class="card">
  <h1>☁️ Daftar RenClouds</h1>
  <p class="sub">Gratis 5x transaksi pertama — tanpa biaya!</p>
  <div id="msg" class="msg"></div>
  <label>Username</label><input id="username">
  <label>Email (opsional)</label><input id="email">
  <label>Password</label><input id="password" type="password">
  <label>Konfirmasi Password</label><input id="password2" type="password">
  <button onclick="reg()">Daftar Sekarang</button>
  <p style="margin-top:14px;font-size:13px;text-align:center">Sudah punya akun? <a href="/login">Login</a></p>
</div>
<script>
async function reg(){
  const u=document.getElementById("username").value.trim();
  const e=document.getElementById("email").value.trim();
  const p=document.getElementById("password").value;
  const p2=document.getElementById("password2").value;
  const m=document.getElementById("msg");
  if(!u||!p){m.className="msg err";m.textContent="Username & password wajib";return;}
  if(p.length<6){m.className="msg err";m.textContent="Password minimal 6 karakter";return;}
  if(p!==p2){m.className="msg err";m.textContent="Password tidak sama";return;}
  try{
    const res=await fetch("/api/auth/register",{method:"POST",headers:{"Content-Type":"application/json"},body:JSON.stringify({username:u,email:e,password:p})});
    const d=await res.json();
    if(!d.success){m.className="msg err";m.textContent=d.message;return;}
    m.className="msg ok";m.textContent="Daftar sukses! Redirect ke login...";
    setTimeout(()=>location.href="/login",900);
  }catch(err){m.className="msg err";m.textContent=err.message;}
}
</script></body></html>
HTMLEOF

cat > "$APP_DIR/public/dashboard.html" <<'HTMLEOF'
<!DOCTYPE html><html lang="id"><head><meta charset="UTF-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Dashboard — RenClouds</title>
<style>
*{box-sizing:border-box;font-family:-apple-system,system-ui,sans-serif;margin:0;padding:0}
body{background:#0b1120;color:#e2e8f0}
.nav{display:flex;justify-content:space-between;padding:14px 20px;background:#111827;border-bottom:1px solid #1f2937;align-items:center}
.logo{font-weight:700}.nav button{padding:8px 14px;border-radius:8px;border:1px solid #334155;background:transparent;color:#e2e8f0;cursor:pointer}
.wrap{max-width:900px;margin:0 auto;padding:24px}
.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(200px,1fr));gap:14px;margin-bottom:20px}
.stat{background:#111827;border:1px solid #1f2937;border-radius:12px;padding:16px}
.stat h3{font-size:12px;color:#94a3b8;margin-bottom:6px}.stat p{font-size:22px;font-weight:700}
.card{background:#111827;border:1px solid #1f2937;border-radius:12px;padding:18px;margin-bottom:16px}
.card h2{font-size:15px;margin-bottom:12px;color:#38bdf8}
label{display:block;font-size:12px;color:#94a3b8;margin-bottom:4px}
input,select{width:100%;padding:10px;border-radius:8px;border:1px solid #334155;background:#0b1120;color:#e2e8f0;margin-bottom:10px}
button{padding:10px 16px;border-radius:8px;border:none;background:#2563eb;color:#fff;font-weight:600;cursor:pointer}
button:hover{background:#1d4ed8}button.gray{background:#475569}button.green{background:#059669}
table{width:100%;border-collapse:collapse;font-size:13px}
th,td{padding:8px;border-bottom:1px solid #1f2937;text-align:left}th{color:#94a3b8}
pre{background:#0b1120;border:1px solid #334155;border-radius:8px;padding:10px;font-size:12px;overflow-x:auto;white-space:pre-wrap;word-break:break-all}
.msg{padding:10px;border-radius:8px;font-size:13px;margin-bottom:10px}
.msg.err{background:#7f1d1d;color:#fca5a5}.msg.ok{background:#064e3b;color:#6ee7b7}
</style></head><body>
<div class="nav"><div class="logo">☁️ RenClouds</div><div><span id="uname" style="margin-right:10px"></span><button onclick="logout()">Logout</button></div></div>
<div class="wrap">
  <div id="msg"></div>
  <div class="grid">
    <div class="stat"><h3>💰 Saldo</h3><p id="saldo">-</p></div>
    <div class="stat"><h3>🎁 Kuota Gratis Bulan Ini</h3><p id="free">-</p></div>
    <div class="stat"><h3>📊 Transaksi</h3><p id="totalTx">-</p></div>
  </div>
  <div class="card">
    <h2>➕ Deposit / Generate QRIS</h2>
    <label>Nominal (Rp)</label><input id="amount" type="number" placeholder="15000" min="100">
    <button onclick="createDeposit()">Generate QRIS</button>
    <div id="qrResult" style="margin-top:14px"></div>
  </div>
  <div class="card">
    <h2>🔑 API Key</h2><pre id="apiKey">-</pre>
    <button class="gray" onclick="resetApiKey()">Reset API Key</button>
  </div>
  <div class="card">
    <h2>💸 Tarik Saldo</h2>
    <label>Nominal (Rp)</label><input id="wdAmount" type="number" min="1000">
    <label>Rekening / E-Wallet</label><input id="wdAccount" placeholder="BCA 1234567890 / DANA 0812...">
    <button class="green" onclick="withdraw()">Tarik Saldo</button>
  </div>
  <div class="card">
    <h2>📜 Riwayat Deposit</h2>
    <table id="depTable"><thead><tr><th>ID</th><th>Nominal</th><th>Status</th><th>Waktu</th></tr></thead><tbody></tbody></table>
  </div>
  <div class="card">
    <h2>📜 Riwayat Tarik Saldo</h2>
    <table id="wdTable"><thead><tr><th>ID</th><th>Nominal</th><th>Status</th><th>Waktu</th></tr></thead><tbody></tbody></table>
  </div>
</div>
<script>
const token=localStorage.getItem("token");
if(!token)location.href="/login";
const user=JSON.parse(localStorage.getItem("user")||"{}");
document.getElementById("uname").textContent="👤 "+user.username;
async function api(url,opt={}){opt.headers=Object.assign({"Content-Type":"application/json","Authorization":"Bearer "+token},opt.headers||{});const r=await fetch(url,opt);return r.json();}
function msg(t,type="ok"){document.getElementById("msg").innerHTML='<div class="msg '+type+'">'+t+'</div>';}
async function load(){
  const d=await api("/api/user/me");
  if(!d.success){logout();return;}
  document.getElementById("saldo").textContent="Rp "+(d.user.balance||0).toLocaleString("id-ID");
  document.getElementById("free").textContent=(d.user.freeLeft??5)+"x tersisa";
  document.getElementById("totalTx").textContent=d.user.totalTx||0;
  document.getElementById("apiKey").textContent=d.user.apiKey||"-";
  const dep=await api("/api/user/deposits");
  document.querySelector("#depTable tbody").innerHTML=(dep.data||[]).map(x=>'<tr><td>'+x.id+'</td><td>Rp '+x.amount.toLocaleString("id-ID")+'</td><td>'+(x.paid?"✅ LUNAS":"⏳ MENUNGGU")+'</td><td>'+new Date(x.createdAt).toLocaleString("id-ID")+'</td></tr>').join("")||'<tr><td colspan="4">Belum ada</td></tr>';
  const wd=await api("/api/user/withdrawals");
  document.querySelector("#wdTable tbody").innerHTML=(wd.data||[]).map(x=>'<tr><td>'+x.id+'</td><td>Rp '+x.amount.toLocaleString("id-ID")+'</td><td>'+x.status+'</td><td>'+new Date(x.createdAt).toLocaleString("id-ID")+'</td></tr>').join("")||'<tr><td colspan="4">Belum ada</td></tr>';
}
async function createDeposit(){
  const amount=Number(document.getElementById("amount").value);
  if(!amount||amount<100){msg("Nominal minimal Rp 100","err");return;}
  const d=await api("/api/deposit",{method:"POST",body:JSON.stringify({amount})});
  if(!d.success){msg(d.message,"err");return;}
  document.getElementById("qrResult").innerHTML='<div style="text-align:center"><img src="/qr/'+d.data.qrisId+'" style="max-width:260px;background:#fff;padding:10px;border-radius:10px"><pre>'+d.data.payload+'</pre><p style="font-size:12px;color:#94a3b8">ID: '+d.data.qrisId+' · Bill: '+d.data.bill+'</p></div>';
  msg("QRIS dibuat! Nominal Rp "+amount.toLocaleString("id-ID"),"ok");
  load();
}
async function withdraw(){
  const amount=Number(document.getElementById("wdAmount").value);
  const account=document.getElementById("wdAccount").value.trim();
  if(!amount||amount<1000){msg("Minimal tarik Rp 1.000","err");return;}
  if(!account){msg("Isi rekening/e-wallet","err");return;}
  const d=await api("/api/withdraw",{method:"POST",body:JSON.stringify({amount,account})});
  if(!d.success){msg(d.message,"err");return;}
  msg("Permintaan tarik saldo dikirim, menunggu admin","ok");
  load();
}
async function resetApiKey(){
  const d=await api("/api/user/reset-apikey",{method:"POST"});
  if(d.success){msg("API Key direset","ok");load();}
}
function logout(){localStorage.clear();location.href="/login";}
load();
</script></body></html>
HTMLEOF

cat > "$APP_DIR/public/admin.html" <<'HTMLEOF'
<!DOCTYPE html><html lang="id"><head><meta charset="UTF-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Admin — RenClouds</title>
<style>
*{box-sizing:border-box;font-family:-apple-system,system-ui,sans-serif;margin:0;padding:0}
body{background:#0b1120;color:#e2e8f0}
.nav{display:flex;justify-content:space-between;padding:14px 20px;background:#111827;border-bottom:1px solid #1f2937;align-items:center}
.wrap{max-width:1000px;margin:0 auto;padding:24px}
.card{background:#111827;border:1px solid #1f2937;border-radius:12px;padding:18px;margin-bottom:16px}
.card h2{font-size:15px;margin-bottom:12px;color:#38bdf8}
table{width:100%;border-collapse:collapse;font-size:13px}
th,td{padding:8px;border-bottom:1px solid #1f2937;text-align:left}th{color:#94a3b8}
button{padding:6px 10px;border-radius:6px;border:none;background:#2563eb;color:#fff;cursor:pointer;font-size:12px}
button.green{background:#059669}button.red{background:#b91c1c}button.gray{background:#475569}
.msg{padding:10px;border-radius:8px;font-size:13px;margin-bottom:10px}
.msg.err{background:#7f1d1d;color:#fca5a5}.msg.ok{background:#064e3b;color:#6ee7b7}
</style></head><body>
<div class="nav"><div>🛡️ RenClouds Admin</div><div><button onclick="logout()">Logout</button></div></div>
<div class="wrap">
  <div id="msg"></div>
  <div class="card"><h2>👥 Manajemen User</h2><table id="userTable"><thead><tr><th>Username</th><th>Saldo</th><th>Status</th><th>Aksi</th></tr></thead><tbody></tbody></table></div>
  <div class="card"><h2>💸 Permintaan Tarik Saldo</h2><table id="wdTable"><thead><tr><th>User</th><th>Nominal</th><th>Rekening</th><th>Status</th><th>Aksi</th></tr></thead><tbody></tbody></table></div>
  <div class="card"><h2>📜 Semua Deposit</h2><table id="depTable"><thead><tr><th>User</th><th>Nominal</th><th>Status</th><th>Waktu</th></tr></thead><tbody></tbody></table></div>
</div>
<script>
const token=localStorage.getItem("token");
const user=JSON.parse(localStorage.getItem("user")||"{}");
if(!token||user.role!=="admin")location.href="/login";
async function api(url,opt={}){opt.headers=Object.assign({"Content-Type":"application/json","Authorization":"Bearer "+token},opt.headers||{});const r=await fetch(url,opt);return r.json();}
function msg(t,type="ok"){document.getElementById("msg").innerHTML='<div class="msg '+type+'">'+t+'</div>';}
async function load(){
  const u=await api("/api/admin/users");
  document.querySelector("#userTable tbody").innerHTML=(u.data||[]).map(x=>'<tr><td>'+x.username+'</td><td>Rp '+(x.balance||0).toLocaleString("id-ID")+'</td><td>'+(x.banned?"🚫 BANNED":"✅ AKTIF")+'</td><td><button class="green" onclick="addBalance(\''+x.username+'\')">+Saldo</button> <button class="'+(x.banned?'gray':'red')+'" onclick="toggleBan(\''+x.username+'\')">'+(x.banned?'Unban':'Ban')+'</button></td></tr>').join("");
  const w=await api("/api/admin/withdrawals");
  document.querySelector("#wdTable tbody").innerHTML=(w.data||[]).map(x=>'<tr><td>'+x.username+'</td><td>Rp '+x.amount.toLocaleString("id-ID")+'</td><td>'+x.account+'</td><td>'+x.status+'</td><td>'+(x.status==="pending"?'<button class="green" onclick="approveWd(\''+x.id+'\')">Approve</button> <button class="red" onclick="rejectWd(\''+x.id+'\')">Reject</button>':'-')+'</td></tr>').join("");
  const d=await api("/api/admin/deposits");
  document.querySelector("#depTable tbody").innerHTML=(d.data||[]).map(x=>'<tr><td>'+x.username+'</td><td>Rp '+x.amount.toLocaleString("id-ID")+'</td><td>'+(x.paid?"✅":"⏳")+'</td><td>'+new Date(x.createdAt).toLocaleString("id-ID")+'</td></tr>').join("");
}
async function addBalance(username){
  const amount=prompt("Tambah saldo berapa? (Rp)");if(!amount)return;
  const d=await api("/api/admin/add-balance",{method:"POST",body:JSON.stringify({username,amount:Number(amount)})});
  msg(d.success?"Saldo ditambah":"Gagal: "+d.message,d.success?"ok":"err");load();
}
async function toggleBan(username){const d=await api("/api/admin/toggle-ban",{method:"POST",body:JSON.stringify({username})});msg(d.success?"Status diubah":"Gagal",d.success?"ok":"err");load();}
async function approveWd(id){const d=await api("/api/admin/withdraw-action",{method:"POST",body:JSON.stringify({id,action:"approve"})});msg(d.success?"Approved":"Gagal: "+d.message,d.success?"ok":"err");load();}
async function rejectWd(id){const d=await api("/api/admin/withdraw-action",{method:"POST",body:JSON.stringify({id,action:"reject"})});msg(d.success?"Rejected":"Gagal: "+d.message,d.success?"ok":"err");load();}
function logout(){localStorage.clear();location.href="/login";}
load();
</script></body></html>
HTMLEOF
ok "Semua HTML dibuat di $APP_DIR/public/"

# ------------------------------------------------------------
# 6. BUAT .env & INSTALL DEPENDENCIES
# ------------------------------------------------------------
cat > "$APP_DIR/.env" <<EOF
PORT=${PORT}
HOST=127.0.0.1
DOMAIN=${DOMAIN}
BASE_URL=https://${DOMAIN}
JWT_SECRET=${JWT_SECRET}
ADMIN_USER=${ADMIN_USER}
ADMIN_PASS=${ADMIN_PASS}
EOF
chmod 600 "$APP_DIR/.env"
ok ".env dibuat"

cd "$APP_DIR"
log "Install dependencies..."
npm install --omit=dev --silent
ok "Dependencies terpasang"

chown -R "$APP_USER:$APP_USER" "$APP_DIR"

# ------------------------------------------------------------
# 7. SYSTEMD SERVICE (auto-restart, isolated)
# ------------------------------------------------------------
log "Bikin systemd service..."
cat > /etc/systemd/system/renclouds.service <<EOF
[Unit]
Description=RenClouds Payment Gateway
After=network.target

[Service]
Type=simple
User=${APP_USER}
WorkingDirectory=${APP_DIR}
EnvironmentFile=${APP_DIR}/.env
ExecStart=/usr/bin/node ${APP_DIR}/server.js
Restart=always
RestartSec=3
StandardOutput=append:${APP_DIR}/logs.txt
StandardError=append:${APP_DIR}/logs.txt

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable renclouds
systemctl restart renclouds
sleep 2
systemctl is-active --quiet renclouds && ok "Service renclouds RUNNING" || { err "Service gagal start"; journalctl -u renclouds -n 30; }

# ------------------------------------------------------------
# 8. OPTIONAL: DUCKDNS AUTO-UPDATE IP
# ------------------------------------------------------------
if [ -n "$DUCKDNS_TOKEN" ]; then
  log "Setup DuckDNS auto-update..."
  mkdir -p /opt/duckdns
  cat > /opt/duckdns/update.sh <<EOF
#!/usr/bin/env bash
curl -s "https://www.duckdns.org/update?domains=${DOMAIN%.duckdns.top}&token=${DUCKDNS_TOKEN}&ip=" > /opt/duckdns/last.log
EOF
  chmod +x /opt/duckdns/update.sh
  (crontab -l 2>/dev/null | grep -v duckdns; echo "*/5 * * * * /opt/duckdns/update.sh") | crontab -
  /opt/duckdns/update.sh
  ok "DuckDNS auto-update tiap 5 menit"
else
  warn "DUCKDNS_TOKEN kosong — set DNS manual: ${DOMAIN} → IP VPS"
fi

# ------------------------------------------------------------
# 9. CADDY (AUTO HTTPS) — cek bentrok port 80/443
# ------------------------------------------------------------
log "Cek bentrok port 80/443 (Pterodactyl/Nginx)..."
PORT80_OCCUPIED=$(ss -tlnp 2>/dev/null | grep -E ':80\s' | grep -v caddy || true)
PORT443_OCCUPIED=$(ss -tlnp 2>/dev/null | grep -E ':443\s' | grep -v caddy || true)

if [ -n "$PORT80_OCCUPIED$PORT443_OCCUPIED" ]; then
  warn "Port 80/443 sudah dipakai proses lain (kemungkinan Nginx Pterodactyl)."
  warn "Caddy TIDAK dipasang otomatis biar panel aman."
  cat <<EOF

┌──────────────────────────────────────────────────────────────
│  HTTPS MANUAL (karena port 80/443 terpakai):
│
│  Opsi A — Nginx reverse proxy (lewat panel nginx yang ada):
│     server {
│       listen 443 ssl http2;
│       server_name ${DOMAIN};
│       location / { proxy_pass http://127.0.0.1:${PORT}; }
│     }
│     sudo certbot --nginx -d ${DOMAIN}
│
│  Opsi B — Cloudflare Tunnel (nggak buka port):
│     cloudflared tunnel --url http://127.0.0.1:${PORT}
│
│  Opsi C — Matikan nginx dulu, lalu:
│     sudo apt install -y caddy
│     echo '${DOMAIN} {
│       reverse_proxy 127.0.0.1:${PORT}
│     }' | sudo tee /etc/caddy/Caddyfile
│     sudo systemctl restart caddy
└──────────────────────────────────────────────────────────────
EOF
else
  log "Port 80/443 kosong → pasang Caddy (auto HTTPS Let's Encrypt)..."
  apt-get install -y debian-keyring debian-archive-keyring apt-transport-https curl gnupg
  curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' | gpg --dearmor -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
  curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' | tee /etc/apt/sources.list.d/caddy-stable.list
  apt-get update
  apt-get install -y caddy

  cat > /etc/caddy/Caddyfile <<EOF
${DOMAIN} {
    reverse_proxy 127.0.0.1:${PORT}
    encode gzip
    header {
        X-Content-Type-Options nosniff
        X-Frame-Options DENY
        Referrer-Policy strict-origin-when-cross-origin
    }
}
EOF
  systemctl enable caddy
  systemctl restart caddy
  sleep 3
  systemctl is-active --quiet caddy && ok "Caddy RUNNING → HTTPS aktif untuk ${DOMAIN}" || warn "Caddy gagal start — cek: journalctl -u caddy"
fi

# ------------------------------------------------------------
# 10. SUMMARY
# ------------------------------------------------------------
echo ""
echo -e "${C_OK}═══════════════════════════════════════════════════════════${C_RST}"
echo -e "${C_OK}  ✅  RenClouds Payment Gateway INSTALLED${C_RST}"
echo -e "${C_OK}═══════════════════════════════════════════════════════════${C_RST}"
echo ""
echo "  🌐  URL      : https://${DOMAIN}"
echo "  🏠  Local    : http://127.0.0.1:${PORT}"
echo "  👑  Admin    : ${ADMIN_USER} / ${ADMIN_PASS}"
echo "  📁  Folder   : ${APP_DIR}"
echo "  📝  Log      : ${APP_DIR}/logs.txt  (journalctl -u renclouds -f)"
echo "  💾  Database : ${APP_DIR}/data.json"
echo ""
echo "  📋  Halaman:"
echo "      /           → Landing + FAQ"
echo "      /register   → Daftar user"
echo "      /login      → Login"
echo "      /dashboard  → Dashboard user"
echo "      /admin      → Dashboard admin"
echo ""
echo "  🩺  Health   : https://${DOMAIN}/api/health"
echo ""
echo "  🛠️  Perintah manajemen:"
echo "      systemctl status renclouds"
echo "      systemctl restart renclouds"
echo "      journalctl -u renclouds -f"
echo ""
echo "  ⚠️  Pastikan DNS ${DOMAIN} → IP VPS lo (${DUCKDNS_TOKEN:-manual})"
echo ""
