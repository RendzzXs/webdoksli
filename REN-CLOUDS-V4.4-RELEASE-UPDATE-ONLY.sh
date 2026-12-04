
#!/usr/bin/env bash
set -Eeuo pipefail

APP="rendclouds-store"
DIR="/opt/$APP"
DATA="/var/lib/$APP"
SERVICE="/etc/systemd/system/$APP.service"
NGINX="/etc/nginx/sites-available/$APP"

if [[ $EUID -ne 0 ]]; then
  echo "Jalankan dengan sudo bash install-rendclouds.sh"
  exit 1
fi

echo "========================================="
echo "       REN CLOUDS V4.4 RELEASE"
echo "       Automatic Pterodactyl Store"
echo "========================================="

EXISTING_INSTALL=0
if [[ -f "$DATA/store.db" && -f "$DIR/secret.key" ]]; then
  EXISTING_INSTALL=1
  echo "Instalasi REN CLOUDS terdeteksi. Mode UPDATE aman diaktifkan."
  if [[ ! -f "$NGINX" ]]; then
    echo "Konfigurasi Nginx lama tidak ditemukan: $NGINX"
    exit 1
  fi
  DOMAIN="$(awk '/server_name[[:space:]]/ {gsub(/;/,"",$2); print $2; exit}' "$NGINX")"
  DOMAIN="${DOMAIN,,}"
  if [[ ! "$DOMAIN" =~ ^[a-z0-9.-]+\.[a-z]{2,}$ ]]; then
    echo "Gagal mendeteksi domain dari konfigurasi Nginx."
    exit 1
  fi
  EMAIL=""
  echo "Domain terdeteksi: $DOMAIN"
  echo "Mode UPDATE: domain dan SSL lama dipertahankan; tidak meminta input ulang."
else
  read -rp "Domain website (contoh: store.domain.com): " DOMAIN
  read -rp "Email SSL: " EMAIL
  DOMAIN="${DOMAIN,,}"
  if [[ ! "$DOMAIN" =~ ^[a-z0-9.-]+\.[a-z]{2,}$ ]]; then
    echo "Domain tidak valid."
    exit 1
  fi
  if [[ -e "$NGINX" ]]; then
    echo "File Nginx sudah ada tetapi database aplikasi tidak ditemukan."
    echo "Installer dihentikan agar konfigurasi situs lain tidak tertimpa."
    exit 1
  fi
  read -rp "Username admin awal: " ADMIN_USER
fi

if [[ "$EXISTING_INSTALL" -eq 1 ]]; then
  if [[ -f "$NGINX" ]] && ! grep -Eq "server_name[[:space:]]+$DOMAIN([[:space:];]|$)" "$NGINX"; then
    echo "Domain berbeda dari konfigurasi instalasi lama."
    echo "Domain terpasang: $(awk '/server_name[[:space:]]/ {print $2; exit}' "$NGINX" | tr -d ';')"
    echo "Domain diminta   : $DOMAIN"
    echo "Installer dihentikan agar situs lama tidak salah konfigurasi."
    exit 1
  fi
  ADMIN_PASS=""
  SECRET="$(cat "$DIR/secret.key")"
else
  ADMIN_PASS="$(openssl rand -hex 16)"
  SECRET="$(openssl rand -hex 48)"
fi

export DEBIAN_FRONTEND=noninteractive

if [[ "$EXISTING_INSTALL" -eq 1 ]]; then
  echo "[BACKUP] Menghentikan service sementara dan mencadangkan database..."
  systemctl stop "$APP" 2>/dev/null || true
  BACKUP="$DATA/store.db.backup.$(date +%Y%m%d-%H%M%S)"
  cp -a "$DATA/store.db" "$BACKUP"
  echo "Database backup: $BACKUP"
fi

echo "[1/7] Installing dependencies..."
apt-get update
apt-get install -y python3 python3-venv python3-pip nginx \
  certbot python3-certbot-nginx openssl curl

echo "[2/7] Preparing directories..."
mkdir -p "$DIR/templates" "$DATA" "$DATA/uploads"
python3 -m venv "$DIR/venv"

"$DIR/venv/bin/pip" install --upgrade pip
"$DIR/venv/bin/pip" install Flask requests gunicorn cryptography

echo "[3/7] Creating application..."

cat > "$DIR/app.py" <<'PY'
import os, json, re, sqlite3, secrets, time, string, mimetypes
from functools import wraps
from urllib.parse import urlparse, urlencode
from flask import Flask, request, session, jsonify, render_template, send_from_directory
from werkzeug.security import generate_password_hash, check_password_hash
from werkzeug.utils import secure_filename
import requests
from cryptography.fernet import Fernet
import hashlib
from datetime import datetime
from zoneinfo import ZoneInfo

BASE = "/var/lib/rendclouds-store"
DB = BASE + "/store.db"
UPLOADS = BASE + "/uploads"
SECRET = open("/opt/rendclouds-store/secret.key").read().strip()
CREDENTIAL_CIPHER = Fernet(__import__("base64").urlsafe_b64encode(hashlib.sha256(SECRET.encode()).digest()))
os.makedirs(UPLOADS, exist_ok=True)

app = Flask(__name__)
app.secret_key = SECRET
app.config.update(
    SESSION_COOKIE_HTTPONLY=True,
    SESSION_COOKIE_SAMESITE="Lax",
    SESSION_COOKIE_SECURE=True,
    MAX_CONTENT_LENGTH=20 * 1024 * 1024,
    PERMANENT_SESSION_LIFETIME=60 * 60 * 24 * 7
)

DEFAULT_PACKAGES = {
    "1gb": {"name":"RAM 1 GB","memory":1024,"disk":2048,"cpu":50,"price":"Custom"},
    "2gb": {"name":"RAM 2 GB","memory":2048,"disk":4096,"cpu":100,"price":"Custom"},
    "3gb": {"name":"RAM 3 GB","memory":3072,"disk":6144,"cpu":150,"price":"Custom"},
    "4gb": {"name":"RAM 4 GB","memory":4096,"disk":8192,"cpu":200,"price":"Custom"},
    "5gb": {"name":"RAM 5 GB","memory":5120,"disk":10240,"cpu":250,"price":"Custom"},
    "6gb": {"name":"RAM 6 GB","memory":6144,"disk":12288,"cpu":300,"price":"Custom"},
    "8gb": {"name":"RAM 8 GB","memory":8192,"disk":16384,"cpu":400,"price":"Custom"},
    "10gb": {"name":"RAM 10 GB","memory":10240,"disk":20480,"cpu":500,"price":"Custom"},
    "unlimited": {"name":"Unlimited","memory":0,"disk":0,"cpu":0,"price":"Custom"}
}


def db():
    c = sqlite3.connect(DB, timeout=20)
    c.row_factory = sqlite3.Row
    c.execute("PRAGMA foreign_keys=ON")
    return c


def columns(c, table):
    return {r[1] for r in c.execute(f"PRAGMA table_info({table})").fetchall()}


def init_db():
    os.makedirs(BASE, exist_ok=True)
    c = db()
    c.executescript("""
    CREATE TABLE IF NOT EXISTS users(
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      username TEXT UNIQUE NOT NULL,
      email TEXT UNIQUE NOT NULL,
      password TEXT NOT NULL,
      role TEXT DEFAULT 'user',
      ptero_id INTEGER,
      created INTEGER
    );
    CREATE TABLE IF NOT EXISTS settings(key TEXT PRIMARY KEY,value TEXT NOT NULL);
    CREATE TABLE IF NOT EXISTS servers(
      id INTEGER PRIMARY KEY AUTOINCREMENT,user_id INTEGER NOT NULL,ptero_id INTEGER,
      identifier TEXT,name TEXT,address TEXT,package TEXT,created INTEGER
    );
    CREATE TABLE IF NOT EXISTS broadcasts(
      id INTEGER PRIMARY KEY AUTOINCREMENT,title TEXT NOT NULL,message TEXT NOT NULL,
      created_by INTEGER NOT NULL,created INTEGER NOT NULL
    );
    CREATE TABLE IF NOT EXISTS broadcast_reads(
      id INTEGER PRIMARY KEY AUTOINCREMENT,broadcast_id INTEGER NOT NULL,user_id INTEGER NOT NULL,
      read_at INTEGER NOT NULL,UNIQUE(broadcast_id,user_id)
    );
    CREATE TABLE IF NOT EXISTS payments(
      id INTEGER PRIMARY KEY AUTOINCREMENT,user_id INTEGER NOT NULL,plan TEXT NOT NULL,
      amount INTEGER NOT NULL,proof_path TEXT NOT NULL,status TEXT NOT NULL DEFAULT 'pending',
      admin_note TEXT DEFAULT '',created INTEGER NOT NULL,reviewed INTEGER
    );
    CREATE TABLE IF NOT EXISTS chat_messages(
      id INTEGER PRIMARY KEY AUTOINCREMENT,user_id INTEGER NOT NULL,message TEXT NOT NULL,created INTEGER NOT NULL
    );
    CREATE TABLE IF NOT EXISTS ptero_admin_accounts(
      id INTEGER PRIMARY KEY AUTOINCREMENT,user_id INTEGER NOT NULL,ptero_user_id INTEGER NOT NULL,
      username TEXT NOT NULL,external_id TEXT NOT NULL,created INTEGER NOT NULL,
      password_enc TEXT DEFAULT ''
    );
    CREATE TABLE IF NOT EXISTS redeem_codes(
      id INTEGER PRIMARY KEY AUTOINCREMENT,code TEXT UNIQUE NOT NULL,max_uses INTEGER NOT NULL DEFAULT 100,
      uses INTEGER NOT NULL DEFAULT 0,active INTEGER NOT NULL DEFAULT 1,created_by INTEGER,created INTEGER NOT NULL
    );
    CREATE TABLE IF NOT EXISTS redeem_claims(
      id INTEGER PRIMARY KEY AUTOINCREMENT,code_id INTEGER NOT NULL,user_id INTEGER NOT NULL,created INTEGER NOT NULL,
      UNIQUE(code_id,user_id),FOREIGN KEY(code_id) REFERENCES redeem_codes(id)
    );
    CREATE TABLE IF NOT EXISTS shop_items(
      id INTEGER PRIMARY KEY AUTOINCREMENT,name TEXT NOT NULL,description TEXT DEFAULT '',price INTEGER NOT NULL,
      theme_key TEXT NOT NULL,active INTEGER DEFAULT 1,created INTEGER NOT NULL
    );
    CREATE TABLE IF NOT EXISTS shop_purchases(
      id INTEGER PRIMARY KEY AUTOINCREMENT,user_id INTEGER NOT NULL,item_id INTEGER NOT NULL,price INTEGER NOT NULL,created INTEGER NOT NULL
    );
    CREATE TABLE IF NOT EXISTS wallet_transactions(
      id INTEGER PRIMARY KEY AUTOINCREMENT,user_id INTEGER NOT NULL,kind TEXT NOT NULL,amount INTEGER NOT NULL,
      fee INTEGER NOT NULL DEFAULT 0,status TEXT NOT NULL,description TEXT DEFAULT '',reference TEXT DEFAULT '',created INTEGER NOT NULL
    );
    CREATE TABLE IF NOT EXISTS profile_likes(
      id INTEGER PRIMARY KEY AUTOINCREMENT,from_user INTEGER NOT NULL,to_user INTEGER NOT NULL,created INTEGER NOT NULL,
      UNIQUE(from_user,to_user),CHECK(from_user != to_user)
    );
    CREATE TABLE IF NOT EXISTS profile_like_credits(
      id INTEGER PRIMARY KEY AUTOINCREMENT,user_id INTEGER NOT NULL,amount INTEGER NOT NULL,
      source TEXT NOT NULL DEFAULT 'shop',created INTEGER NOT NULL
    );
    CREATE TABLE IF NOT EXISTS ewallet_orders(
      id INTEGER PRIMARY KEY AUTOINCREMENT,user_id INTEGER NOT NULL,provider TEXT NOT NULL,customer_number TEXT NOT NULL,
      denomination INTEGER NOT NULL,fee INTEGER NOT NULL,total INTEGER NOT NULL,status TEXT NOT NULL DEFAULT 'pending',
      provider_ref TEXT DEFAULT '',admin_note TEXT DEFAULT '',created INTEGER NOT NULL,updated INTEGER NOT NULL
    );
    CREATE TABLE IF NOT EXISTS telegram_links(
      user_id INTEGER PRIMARY KEY,telegram_id TEXT NOT NULL,username TEXT DEFAULT '',linked_at INTEGER NOT NULL
    );
    CREATE TABLE IF NOT EXISTS telegram_link_codes(
      code_hash TEXT PRIMARY KEY,user_id INTEGER NOT NULL,telegram_id TEXT NOT NULL,expires INTEGER NOT NULL,created INTEGER NOT NULL
    );
    CREATE TABLE IF NOT EXISTS telegram_challenges(
      id TEXT PRIMARY KEY,user_id INTEGER NOT NULL,purpose TEXT NOT NULL,code_hash TEXT NOT NULL,
      device_hash TEXT DEFAULT '',expires INTEGER NOT NULL,attempts INTEGER DEFAULT 0,created INTEGER NOT NULL
    );
    CREATE TABLE IF NOT EXISTS trusted_devices(
      id INTEGER PRIMARY KEY AUTOINCREMENT,user_id INTEGER NOT NULL,device_hash TEXT NOT NULL,
      label TEXT DEFAULT '',created INTEGER NOT NULL,last_seen INTEGER NOT NULL,UNIQUE(user_id,device_hash)
    );
    """)
    admin_cols = columns(c, "ptero_admin_accounts")
    if "password_enc" not in admin_cols:
        c.execute("ALTER TABLE ptero_admin_accounts ADD COLUMN password_enc TEXT DEFAULT ''")
    user_cols = columns(c, "users")
    migrations = {"suspended": "INTEGER DEFAULT 0",
      "web_role": "TEXT DEFAULT 'user'", "badge": "TEXT DEFAULT 'free'",
      "support_level": "TEXT DEFAULT 'free'", "avatar_path": "TEXT DEFAULT ''",
      "bio": "TEXT DEFAULT ''", "theme": "TEXT DEFAULT 'dark'",
      "device_password": "TEXT DEFAULT ''", "ptero_role": "TEXT DEFAULT 'none'",
      "telegram_id": "TEXT DEFAULT ''", "ptero_admin_id": "INTEGER",
      "ptero_username": "TEXT DEFAULT ''", "ptero_password_enc": "TEXT DEFAULT ''",
      "vip_expires": "INTEGER DEFAULT 0", "balance": "INTEGER DEFAULT 0",
      "chat_bubble": "TEXT DEFAULT 'plain'"
    }
    for name, definition in migrations.items():
        if name not in user_cols:
            c.execute(f"ALTER TABLE users ADD COLUMN {name} {definition}")

    defaults = {
      "panel_url":"", "plta":"", "pltc":"", "location_id":"1", "nest_id":"5",
      "egg_id":"15", "node_id":"", "datacenter":"", "docker_image":"ghcr.io/parkervcp/yolks:nodejs_22",
      "startup":"if [[ -d .git ]] && [[ {{AUTO_UPDATE}} == 1 ]]; then git pull; fi; if [[ ! -z ${NODE_PACKAGES} ]]; then /usr/local/bin/npm install ${NODE_PACKAGES}; fi; if [[ -f /home/container/package.json ]]; then /usr/local/bin/npm install; fi; /usr/local/bin/node /home/container/{{MAIN_FILE}}",
      "environment":json.dumps({"MAIN_FILE":"index.js","NODE_PACKAGES":"","AUTO_UPDATE":"0"}),
      "packages":json.dumps(DEFAULT_PACKAGES), "registration":"1", "site_name":"REN CLOUDS",
      "qris_image_url":"", "vip_price":"1000", "chat_enabled":"1", "global_theme_default":"dark", "telegram_bot_token_enc":"", "telegram_bot_username":"", "telegram_webhook_secret":""
    }
    for k, v in defaults.items():
        c.execute("INSERT OR IGNORE INTO settings(key,value) VALUES(?,?)", (k, str(v)))
    # V4.2 requested introductory VIP pricing: migrate the previous default Rp 2,000 to Rp 1,000.
    c.execute("UPDATE settings SET value='1000' WHERE key='vip_price' AND value='2000'")

    theme_products = [
      ("Neon Theme", "Tema gelap dengan aksen neon cyan dan ungu.", 1000, "neon"),
      ("Light Theme", "Tema terang yang bersih dan minimalis.", 1000, "light"),
      ("Retro Theme", "Tema retro hangat dengan aksen amber.", 1500, "retro")
    ]
    for product in theme_products:
        if not c.execute("SELECT id FROM shop_items WHERE theme_key=? LIMIT 1", (product[3],)).fetchone():
            c.execute("INSERT INTO shop_items(name,description,price,theme_key,active,created) VALUES(?,?,?,?,1,?)", (*product, int(time.time())))
    # Seeded catalog is an order catalog only; fulfilment stays pending until Admin/provider confirms it.
    c.execute("INSERT OR IGNORE INTO settings(key,value) VALUES('ewallet_catalog_seeded','1')")
    c.execute("UPDATE users SET vip_expires=? WHERE badge='vip' AND COALESCE(vip_expires,0)=0", (int(time.time())+30*86400,))

    # Migrate the old Panel Store admin into the REN CLOUDS Owner role.
    c.execute("UPDATE users SET web_role='owner',badge='owner_verified',support_level='owner' WHERE role='admin' AND (web_role IS NULL OR web_role='user')")
    c.execute("UPDATE users SET web_role='user' WHERE web_role IS NULL OR web_role=''")
    c.execute("UPDATE users SET badge='free' WHERE badge IS NULL OR badge=''")
    c.execute("UPDATE users SET support_level='free' WHERE support_level IS NULL OR support_level=''")
    c.execute("UPDATE users SET ptero_role='none' WHERE ptero_role IS NULL OR ptero_role=''")

    # First install bootstrap: the first admin becomes the verified Owner.
    if not c.execute("SELECT id FROM users WHERE web_role='owner'").fetchone():
        try:
            b = json.load(open("/opt/rendclouds-store/bootstrap.json"))
            c.execute("""INSERT INTO users(username,email,password,role,created,web_role,badge,support_level)
              VALUES(?,?,?,?,?,?,?,?)""",
              (b["username"], b["email"], generate_password_hash(b["password"]), "admin",
               int(time.time()), "owner", "owner_verified", "owner"))
        except Exception as e:
            print("Bootstrap owner:", e)
    c.commit()
    c.close()


def setting(key):
    c = db()
    r = c.execute("SELECT value FROM settings WHERE key=?", (key,)).fetchone()
    c.close()
    return r["value"] if r else ""


def set_setting(key, value):
    c = db()
    c.execute("INSERT OR REPLACE INTO settings(key,value) VALUES(?,?)", (key, str(value)))
    c.commit(); c.close()


def response(data=None, error=None, status=200):
    return jsonify({"ok": error is None, "data": data, "error": error}), status


@app.before_request
def csrf_setup():
    if "csrf" not in session:
        session["csrf"] = secrets.token_hex(24)


@app.before_request
def csrf_check():
    if request.path == "/telegram/webhook": return None
    if request.method in ("POST", "PUT", "PATCH", "DELETE"):
        if request.headers.get("X-CSRF-Token") != session.get("csrf"):
            return response(error="Token keamanan tidak valid. Refresh halaman.", status=403)


def login_required(fn):
    @wraps(fn)
    def wrapper(*a, **kw):
        if not session.get("uid"):
            return response(error="Silakan login terlebih dahulu.", status=401)
        u=current_user()
        if not u or (u.get("suspended") and u.get("web_role") not in ("owner","admin_web")):
            session.clear()
            return response(error="Akun kamu sedang ditangguhkan Admin.", status=403)
        return fn(*a, **kw)
    return wrapper


def admin_required(fn):
    @wraps(fn)
    @login_required
    def wrapper(*a, **kw):
        u = current_user()
        if not u or u["web_role"] not in ("owner", "admin_web"):
            return response(error="Khusus Owner/Admin REN CLOUDS.", status=403)
        return fn(*a, **kw)
    return wrapper


def current_user():
    if not session.get("uid"):
        return None
    c = db()
    u = c.execute("""SELECT id,username,email,role,web_role,badge,support_level,
      avatar_path,bio,theme,ptero_role,ptero_admin_id,suspended,vip_expires,balance,chat_bubble FROM users WHERE id=?""",
      (session["uid"],)).fetchone()
    c.close()
    if not u:
        return None
    d = dict(u)
    if d.get("badge")=="vip" and d.get("vip_expires") and int(d["vip_expires"]) <= int(time.time()):
        c=db(); c.execute("UPDATE users SET badge='free',support_level='free',vip_expires=0 WHERE id=?",(d["id"],)); c.commit(); c.close()
        d["badge"]="free"; d["support_level"]="free"; d["vip_expires"]=0
    d["avatar_url"] = "/uploads/" + d.pop("avatar_path") if d.get("avatar_path") else ""
    d["avatar"] = d["avatar_url"]
    d["role"] = d.get("web_role") or "user"
    d["is_admin"] = d.get("web_role") in ("owner", "admin_web") or d.get("role") == "admin"
    return d


def ptero_request(method, path, payload=None, params=None):
    base = setting("panel_url").strip().rstrip("/")
    key = setting("plta").strip()
    parsed = urlparse(base)
    if parsed.scheme != "https" or not parsed.netloc:
        raise Exception("Panel URL Pterodactyl wajib HTTPS dan valid.")
    if not key.startswith("ptla_"):
        raise Exception("Application API key (ptla_) belum diset Owner/Admin.")
    url = base + "/api/application/" + path.lstrip("/")
    if params:
        url += "?" + urlencode(params)
    r = requests.request(method, url, headers={
      "Authorization":"Bearer " + key,
      "Accept":"Application/vnd.pterodactyl.v1+json",
      "Content-Type":"application/json"
    }, json=payload, timeout=25)
    if not r.ok:
        try:
            errors = r.json().get("errors", [])
            msg = "; ".join(x.get("detail", "API error") for x in errors) or r.text[:300]
        except Exception:
            msg = r.text[:300]
        raise Exception("Pterodactyl API: " + msg)
    if r.status_code == 204 or not r.content:
        return {}
    return r.json()


def findUserByUsername(username):
    result = ptero_request("GET", "users", params={"filter[username]": username, "per_page": 100})
    for item in result.get("data", []):
        attrs = item.get("attributes", {})
        if str(attrs.get("username", "")).lower() == username.lower():
            return attrs
    return None


def randomPassword(length=14):
    alphabet = string.ascii_letters + string.digits
    return "".join(secrets.choice(alphabet) for _ in range(length))


def buildUniqueExternalId(prefix, username):
    safe = re.sub(r"[^a-zA-Z0-9_-]", "", str(prefix))[:24] or "renclouds"
    user = re.sub(r"[^a-zA-Z0-9_-]", "", str(username))[:24] or "admin"
    return f"{safe}-{user}-{secrets.token_hex(5)}"


def ensureAdminPanelUser(username, telegramId):
    existingByUsername = findUserByUsername(username)
    if existingByUsername:
        err = Exception("USERNAME_ALREADY_EXISTS")
        err.code = "USERNAME_ALREADY_EXISTS"
        raise err
    password = randomPassword(14)
    payload = {
      "email": f"{username}@rencldya.local",
      "username": username,
      "first_name": username,
      "last_name": "Admin",
      "language": "en",
      "password": password,
      "root_admin": True,
      "external_id": buildUniqueExternalId(f"admin{telegramId}", username)
    }
    created = ptero_request("POST", "users", payload)
    attrs = created.get("attributes", {})
    if not attrs.get("id"):
        raise Exception("Pterodactyl tidak mengembalikan ID user.")
    return {"id": attrs["id"], "username": username, "password": password,
            "external_id": payload["external_id"]}


@app.get("/")
def index():
    return render_template("index.html", csrf=session["csrf"])


@app.get("/uploads/<path:filename>")
def uploads(filename):
    return send_from_directory(UPLOADS, filename, as_attachment=False)


@app.get("/api/me")
def me():
    u = current_user()
    return response({"logged": bool(u), "user": u, "csrf": session["csrf"]})


@app.post("/api/register")
def register():
    if setting("registration") != "1":
        return response(error="Registrasi sedang ditutup.", status=403)
    d = request.get_json(silent=True) or {}
    username = str(d.get("username", "")).strip().lower()
    email = str(d.get("email", "")).strip().lower()
    password = str(d.get("password", ""))
    if not re.fullmatch(r"[a-z0-9_]{3,32}", username):
        return response(error="Username 3–32 karakter: huruf kecil, angka, underscore.", status=400)
    if email and not re.fullmatch(r"[^@\s]+@[^@\s]+\.[^@\s]+", email):
        return response(error="Format email tidak valid.", status=400)
    if len(password) < 3 or len(password) > 128:
        return response(error="Password minimal 3 karakter dan maksimal 128 karakter.", status=400)
    if not email:
        email = f"{username}@member.renclouds.local"
    c = db()
    try:
        cur = c.execute("""INSERT INTO users(username,email,password,role,created,web_role,badge,support_level,theme)
          VALUES(?,?,?,?,?,?,?,?,?)""",
          (username, email, generate_password_hash(password), "user", int(time.time()), "user", "free", "free", "dark"))
        uid = cur.lastrowid
        c.commit()
    except sqlite3.IntegrityError:
        c.close()
        return response(error="Username atau email sudah digunakan.", status=409)
    c.close()
    session.clear(); session["uid"] = uid; session["csrf"] = secrets.token_hex(24); session.permanent = True
    return response({"user": current_user(), "csrf": session["csrf"]})


def telegram_token():
    enc=setting("telegram_bot_token_enc")
    if not enc: return ""
    try: return CREDENTIAL_CIPHER.decrypt(enc.encode()).decode()
    except Exception: return ""


def telegram_send(chat_id, message):
    token=telegram_token()
    if not token: raise RuntimeError("Bot Telegram belum dikonfigurasi Admin.")
    r=requests.post(f"https://api.telegram.org/bot{token}/sendMessage",json={"chat_id":str(chat_id),"text":message,"parse_mode":"HTML","disable_web_page_preview":True},timeout=12)
    data=r.json()
    if not r.ok or not data.get("ok"): raise RuntimeError("Telegram gagal mengirim pesan. Pastikan user sudah menekan Start pada bot.")
    return True


def make_code(): return f"{secrets.randbelow(900000)+100000}"
def code_hash(code): return hashlib.sha256(str(code).encode()).hexdigest()
def device_hash(device_id): return hashlib.sha256(str(device_id or "").encode()).hexdigest()


@app.post("/api/admin/telegram/config")
@admin_required
def telegram_admin_config():
    d=request.get_json(silent=True) or {}
    token=str(d.get("bot_token","")).strip()
    username=str(d.get("bot_username","")).strip().lstrip("@").replace("https://t.me/","")
    if token:
        if not re.fullmatch(r"[0-9]{5,15}:[A-Za-z0-9_-]{20,}",token): return response(error="Format Bot Token tidak valid.",status=400)
        try:
            info=requests.get(f"https://api.telegram.org/bot{token}/getMe",timeout=10).json()
            if not info.get("ok"): return response(error="Bot Token ditolak Telegram.",status=400)
            username=info["result"].get("username",username)
        except Exception: return response(error="Tidak dapat memverifikasi Bot Token Telegram.",status=502)
        secret=secrets.token_urlsafe(32)
        webhook=requests.post(f"https://api.telegram.org/bot{token}/setWebhook",json={"url":"https://"+request.host+"/telegram/webhook","secret_token":secret,"allowed_updates":["message"]},timeout=12).json()
        if not webhook.get("ok"): return response(error="Gagal memasang webhook Telegram: "+str(webhook.get("description","unknown")),status=502)
        set_setting("telegram_bot_token_enc",CREDENTIAL_CIPHER.encrypt(token.encode()).decode())
        set_setting("telegram_webhook_secret",secret)
    if username: set_setting("telegram_bot_username",username)
    return response({"configured":bool(telegram_token()),"bot_username":setting("telegram_bot_username")})


@app.get("/api/admin/telegram/status")
@admin_required
def telegram_admin_status():
    return response({"configured":bool(telegram_token()),"bot_username":setting("telegram_bot_username")})


@app.get("/api/telegram/status")
@login_required
def telegram_status():
    c=db(); row=c.execute("SELECT telegram_id,username,linked_at FROM telegram_links WHERE user_id=?",(session["uid"],)).fetchone(); c.close()
    return response({"connected":bool(row),"telegram_id":row["telegram_id"] if row else "","username":row["username"] if row else ""})


@app.post("/api/telegram/link/create")
@login_required
def telegram_link_create():
    if not telegram_token() or not setting("telegram_bot_username"):
        return response(error="Bot Telegram belum disiapkan Admin.",status=503)
    d=request.get_json(silent=True) or {}; target=str(d.get("telegram_id","")).strip()
    if not re.fullmatch(r"[0-9]{5,20}",target): return response(error="Masukkan Telegram ID numerik yang benar.",status=400)
    c=db(); existing=c.execute("SELECT telegram_id FROM telegram_links WHERE user_id=?",(session["uid"],)).fetchone(); c.close()
    if existing: return response(error="Telegram sudah terhubung. Hubungi Owner/Admin jika perlu mengganti akun Telegram.",status=409)
    code=secrets.token_urlsafe(24); h=code_hash(code); now=int(time.time())
    c=db(); c.execute("DELETE FROM telegram_link_codes WHERE expires<?",(now,)); c.execute("INSERT INTO telegram_link_codes(code_hash,user_id,telegram_id,expires,created) VALUES(?,?,?,?,?)",(h,session["uid"],target,now+600,now)); c.commit(); c.close()
    return response({"url":f"https://t.me/{setting('telegram_bot_username')}?start=link_{code}","expires_in":600})


@app.post("/telegram/webhook")
def telegram_webhook():
    if not secrets.compare_digest(request.headers.get("X-Telegram-Bot-Api-Secret-Token",""),setting("telegram_webhook_secret")):
        return response(error="Forbidden",status=403)
    update=request.get_json(silent=True) or {}; msg=update.get("message") or {}; textmsg=str(msg.get("text", "")); sender=msg.get("from") or {}; chat=msg.get("chat") or {}
    if textmsg.startswith("/start link_") and sender.get("id") and chat.get("id"):
        code=textmsg.split("link_",1)[1].strip().split()[0][:100]; h=code_hash(code); c=db()
        row=c.execute("SELECT * FROM telegram_link_codes WHERE code_hash=? AND expires>?",(h,int(time.time()))).fetchone()
        if row and str(sender.get("id"))==row["telegram_id"]:
            c.execute("INSERT OR REPLACE INTO telegram_links(user_id,telegram_id,username,linked_at) VALUES(?,?,?,?)",(row["user_id"],str(sender["id"]),str(sender.get("username", "")),int(time.time())))
            c.execute("UPDATE users SET telegram_id=? WHERE id=?",(str(sender["id"]),row["user_id"]))
            c.execute("DELETE FROM telegram_link_codes WHERE code_hash=?",(h,)); user=c.execute("SELECT username,balance,badge,web_role FROM users WHERE id=?",(row["user_id"],)).fetchone(); c.commit(); c.close()
            try: telegram_send(chat["id"],f"Halo <b>{user['username']}</b>! Selamat datang di REN CLOUDS.\n\nProfile kamu:\nNama: {user['username']}\nBalance: Rp {int(user['balance']):,}\nStatus: {user['web_role'].upper() if user['web_role']=='owner' else user['badge'].upper()}\n\nTelegram berhasil terhubung. Account Protection aktif.")
            except Exception: pass
        else:
            c.close()
            try: telegram_send(chat["id"],"Kode penghubung tidak valid/kedaluwarsa atau Telegram ID tidak cocok. Buat kode baru dari Profile web.")
            except Exception: pass
    return response({"received":True})


@app.post("/api/login/verify")
def login_verify():
    d=request.get_json(silent=True) or {}; cid=str(d.get("challenge_id", "")); code=str(d.get("code", "")); c=db()
    row=c.execute("SELECT * FROM telegram_challenges WHERE id=? AND purpose='login' AND expires>?",(cid,int(time.time()))).fetchone()
    if not row: c.close(); return response(error="Kode tidak valid atau sudah kedaluwarsa.",status=400)
    if row["attempts"]>=5: c.execute("DELETE FROM telegram_challenges WHERE id=?",(cid,)); c.commit(); c.close(); return response(error="Batas percobaan tercapai. Login ulang.",status=429)
    if not secrets.compare_digest(row["code_hash"],code_hash(code)):
        c.execute("UPDATE telegram_challenges SET attempts=attempts+1 WHERE id=?",(cid,)); c.commit(); c.close(); return response(error="Kode konfirmasi salah.",status=400)
    uid=row["user_id"]; dh=row["device_hash"]; c.execute("INSERT OR REPLACE INTO trusted_devices(user_id,device_hash,label,created,last_seen) VALUES(?,?,?,?,?)",(uid,dh,"Browser terverifikasi",int(time.time()),int(time.time())))
    c.execute("DELETE FROM telegram_challenges WHERE id=?",(cid,)); c.commit(); c.close()
    session.clear(); session["uid"]=uid; session["csrf"]=secrets.token_hex(24); session.permanent=True
    return response({"user":current_user(),"csrf":session["csrf"]})


@app.post("/api/password/recovery/request")
def password_recovery_request():
    c=None
    try:
        d=request.get_json(silent=True) or {}; ident=str(d.get("username"," ")).strip().lower()
        if not ident: return response(error="Masukkan username atau email.",status=400)
        c=db(); u=c.execute("SELECT id,username FROM users WHERE lower(username)=? OR lower(email)=?",(ident,ident)).fetchone()
        if not u: c.close(); return response({"sent":False,"message":"Jika akun dan Telegram terhubung, kode pemulihan akan dikirim."})
        link=c.execute("SELECT telegram_id FROM telegram_links WHERE user_id=?",(u["id"],)).fetchone()
        if not link: c.close(); return response(error="Akun belum menghubungkan Telegram. Hubungi Admin untuk pemulihan manual.",status=400)
        if not setting("telegram_bot_token_enc"):
            c.close(); return response(error="Telegram Bot belum dikonfigurasi Admin. Silakan hubungi Admin.",status=503)
        now=int(time.time())
        recent=c.execute("SELECT created FROM telegram_challenges WHERE user_id=? AND purpose='recovery' AND created>? ORDER BY created DESC LIMIT 1",(u["id"],now-60)).fetchone()
        if recent: c.close(); return response(error="Tunggu 60 detik sebelum meminta kode pemulihan baru.",status=429)
        code=make_code(); cid=secrets.token_urlsafe(18)
        c.execute("DELETE FROM telegram_challenges WHERE user_id=? AND purpose='recovery'",(u["id"],))
        c.execute("INSERT INTO telegram_challenges(id,user_id,purpose,code_hash,expires,created) VALUES(?,?,?,?,?,?)",(cid,u["id"],"recovery",code_hash(code),now+600,now)); c.commit()
        telegram_id=link["telegram_id"]; c.close(); c=None
        telegram_send(telegram_id,f"REN CLOUDS password recovery\nKode: <code>{code}</code>\nBerlaku 10 menit. Jangan bagikan kode ini kepada siapa pun.")
        return response({"sent":True,"message":"Kode pemulihan dikirim ke Telegram terhubung."})
    except Exception:
        if c:
            try: c.rollback(); c.close()
            except Exception: pass
        app.logger.exception("Password recovery request failed")
        return response(error="Layanan pemulihan sedang bermasalah. Coba lagi nanti atau hubungi Admin.",status=503)

@app.post("/api/password/recovery/verify")
def password_recovery_verify():
    d=request.get_json(silent=True) or {}; ident=str(d.get("username","")).strip().lower(); code=str(d.get("code", "")); password=str(d.get("new_password", ""))
    if len(password)<10 or len(password)>128: return response(error="Password baru minimal 10 karakter.",status=400)
    c=db(); u=c.execute("SELECT id FROM users WHERE lower(username)=? OR lower(email)=?",(ident,ident)).fetchone()
    if not u: c.close(); return response(error="Permintaan pemulihan tidak valid.",status=400)
    row=c.execute("SELECT * FROM telegram_challenges WHERE user_id=? AND purpose='recovery' AND expires>? ORDER BY created DESC LIMIT 1",(u["id"],int(time.time()))).fetchone()
    if not row or row["attempts"]>=5: c.close(); return response(error="Kode pemulihan tidak valid atau kedaluwarsa.",status=400)
    if not secrets.compare_digest(row["code_hash"],code_hash(code)):
        c.execute("UPDATE telegram_challenges SET attempts=attempts+1 WHERE id=?",(row["id"],)); c.commit(); c.close(); return response(error="Kode pemulihan salah.",status=400)
    c.execute("UPDATE users SET password=? WHERE id=?",(generate_password_hash(password),u["id"]))
    c.execute("DELETE FROM telegram_challenges WHERE user_id=?",(u["id"],)); c.execute("DELETE FROM trusted_devices WHERE user_id=?",(u["id"],)); c.commit(); c.close()
    return response({"message":"Password berhasil diperbarui. Login kembali dari perangkat kamu."})


@app.post("/api/login")
def login():
    d = request.get_json(silent=True) or {}
    login_value = str(d.get("username", d.get("login", ""))).strip().lower()
    password = str(d.get("password", ""))
    c = db()
    u = c.execute("SELECT * FROM users WHERE lower(username)=? OR lower(email)=?", (login_value, login_value)).fetchone()
    c.close()
    if not u or not check_password_hash(u["password"], password):
        return response(error="Username/email atau password salah.", status=401)
    if u["suspended"] and u["web_role"] not in ("owner","admin_web"):
        return response(error="Akun kamu sedang ditangguhkan Admin.", status=403)
    # Owner bypasses new-device OTP; all other accounts require Telegram confirmation on a new browser.
    device_id=str(d.get("device_id", "")).strip()
    if len(device_id)<16 or len(device_id)>128: return response(error="Identitas perangkat tidak valid. Refresh halaman.",status=400)
    dh=device_hash(device_id)
    c=db(); trusted=c.execute("SELECT id FROM trusted_devices WHERE user_id=? AND device_hash=?",(u["id"],dh)).fetchone()
    link=c.execute("SELECT telegram_id FROM telegram_links WHERE user_id=?",(u["id"],)).fetchone()
    c.close()
    if u["web_role"]!="owner" and not trusted and link:
        now=int(time.time()); c=db()
        recent=c.execute("SELECT created FROM telegram_challenges WHERE user_id=? AND purpose='login' AND created>? ORDER BY created DESC LIMIT 1",(u["id"],now-60)).fetchone()
        if recent: c.close(); return response(error="Tunggu 60 detik sebelum meminta kode login baru.",status=429)
        code=make_code(); cid=secrets.token_urlsafe(18)
        c.execute("INSERT INTO telegram_challenges(id,user_id,purpose,code_hash,device_hash,expires,created) VALUES(?,?,?,?,?,?,?)",(cid,u["id"],"login",code_hash(code),dh,now+600,now)); c.commit(); c.close()
        try: telegram_send(link["telegram_id"],f"REN CLOUDS login confirmation\nKode: <code>{code}</code>\nKode berlaku 10 menit. Jika bukan kamu, abaikan pesan ini dan segera amankan akun.")
        except Exception: return response(error="Tidak dapat mengirim kode. Pastikan bot sudah di-Start dari Telegram.",status=502)
        return response({"pending":True,"challenge_id":cid,"message":"Kode konfirmasi dikirim ke Telegram kamu."})
    c=db()
    if u["web_role"]=="owner" or not link:
        # First login remains possible for existing accounts; connect Telegram in Profile to enable future OTP checks.
        c.execute("INSERT OR IGNORE INTO trusted_devices(user_id,device_hash,label,created,last_seen) VALUES(?,?,?,?,?)",(u["id"],dh,"Initial browser",int(time.time()),int(time.time())))
    else:
        c.execute("UPDATE trusted_devices SET last_seen=? WHERE user_id=? AND device_hash=?",(int(time.time()),u["id"],dh))
    c.commit(); c.close()
    session.clear(); session["uid"] = u["id"]; session["csrf"] = secrets.token_hex(24); session.permanent = True
    return response({"user": current_user(), "csrf": session["csrf"]})


@app.post("/api/logout")
@login_required
def logout():
    session.clear()
    session["csrf"] = secrets.token_hex(24)
    return response({"message":"Logout berhasil.", "csrf":session["csrf"]})


@app.get("/api/public-info")
def public_info():
    c=db()
    stats={"users":c.execute("SELECT COUNT(*) FROM users WHERE web_role!='owner'").fetchone()[0],
           "servers":c.execute("SELECT COUNT(*) FROM servers").fetchone()[0],
           "vip":c.execute("SELECT COUNT(*) FROM users WHERE badge='vip'").fetchone()[0]}
    c.close()
    return response({"site_name":setting("site_name") or "REN CLOUDS",
      "qris_image_url":setting("qris_image_url"), "vip_price":int(setting("vip_price") or 1000),
      "chat_enabled":setting("chat_enabled") or "1", "global_theme_default":setting("global_theme_default") or "dark",
      "maintenance":setting("maintenance") or "0", "maintenance_message":setting("maintenance_message") or "Sedang ada pemeliharaan layanan.",
      "stats":stats})


@app.get("/api/packages")
def packages():
    try: return response(json.loads(setting("packages")))
    except Exception: return response(error="Konfigurasi paket tidak valid.", status=500)


def get_free_allocations(node_id):
    free=[]
    for page in range(1, 51):
        result=ptero_request("GET", f"nodes/{int(node_id)}/allocations", params={"per_page":100,"page":page})
        items=result.get("data", [])
        for item in items:
            a=item.get("attributes", {})
            if "assigned" in a:
                is_free=(a.get("assigned") is False)
            elif "server_id" in a:
                is_free=(a.get("server_id") is None)
            elif "assigned_to" in a:
                is_free=(a.get("assigned_to") is None)
            else:
                is_free=False
            if is_free and a.get("id") and a.get("ip") and a.get("port"):
                free.append({"id":int(a["id"]),"ip":str(a["ip"]),"port":int(a["port"]),"alias":str(a.get("ip_alias") or "")})
        if len(items)<100: break
    return free


@app.get("/api/allocations")
@login_required
def allocations():
    node_id=setting("node_id").strip()
    if not node_id: return response(error="Node ID belum diatur Owner/Admin.",status=400)
    try:
        free=get_free_allocations(node_id)
        return response({"allocations":free,"count":len(free)})
    except Exception as e:
        return response(error=str(e),status=400)


@app.get("/api/servers")
@login_required
def servers():
    c = db()
    rows = c.execute("SELECT * FROM servers WHERE user_id=? ORDER BY id DESC", (session["uid"],)).fetchall()
    u = c.execute("SELECT ptero_username,ptero_password_enc FROM users WHERE id=?", (session["uid"],)).fetchone()
    admin=c.execute("SELECT ptero_user_id,username,external_id,password_enc FROM ptero_admin_accounts WHERE user_id=? ORDER BY id DESC LIMIT 1",(session["uid"],)).fetchone()
    c.close()
    admin_data=None
    if admin:
        try: admin_pass=CREDENTIAL_CIPHER.decrypt(admin["password_enc"].encode()).decode() if admin["password_enc"] else ""
        except Exception: admin_pass=""
        admin_data={"ptero_user_id":admin["ptero_user_id"],"username":admin["username"],"external_id":admin["external_id"],"password":admin_pass}
    password = ""
    if u and u["ptero_password_enc"]:
        try: password = CREDENTIAL_CIPHER.decrypt(u["ptero_password_enc"].encode()).decode()
        except Exception: password = ""
    return response({"servers":[dict(x) for x in rows],"panel":setting("panel_url"),
      "username":(u["ptero_username"] if u else ""),"password":password,"admin":admin_data})


@app.post("/api/create")
@login_required
def create_server():
    d = request.get_json(silent=True) or {}
    package_id = str(d.get("package", ""))
    requested_username = str(d.get("username", "")).strip().lower()
    if not re.fullmatch(r"[a-z0-9_]{3,24}", requested_username):
        return response(error="Username panel harus 3–24 karakter: huruf kecil, angka, underscore.", status=400)
    try:
        packs = json.loads(setting("packages")); p = packs.get(package_id)
        if not p: raise Exception("Paket tidak ditemukan.")
        cfg = {k:setting(k).strip() for k in ("location_id", "node_id", "egg_id")}
        if not all(cfg.values()): raise Exception("Owner/Admin perlu mengatur Location, Node, dan Egg.")
        c = db(); u = c.execute("SELECT * FROM users WHERE id=?", (session["uid"],)).fetchone(); c.close()
        c=db()
        is_vip=(u["badge"]=="vip" and u["support_level"]=="vip")
        if not is_vip:
            day_start=int(datetime.now(ZoneInfo("Asia/Jakarta")).replace(hour=0,minute=0,second=0,microsecond=0).timestamp())
            today_count=c.execute("SELECT COUNT(*) FROM servers WHERE user_id=? AND created>=?",(u["id"],day_start)).fetchone()[0]
            if today_count>=1:
                c.close()
                raise Exception("Batas member Free adalah 1 server per hari. Upgrade VIP untuk membuat server tanpa batas.")
        c.close()
        # Choose a random free allocation before creating or changing the panel account.
        available=get_free_allocations(cfg["node_id"])
        if not available:
            raise Exception("Tidak ada allocation kosong pada Node terpilih. Tambahkan allocation dari Admin Pterodactyl > Nodes > Allocations.")
        allocation=secrets.choice(available)
        ptero_id = u["ptero_id"]
        panel_username = u["ptero_username"] or requested_username
        panel_password = ""
        if not ptero_id:
            # Ensure the chosen username is available before creating the panel account.
            existing = findUserByUsername(requested_username)
            if existing: raise Exception("Username panel sudah digunakan. Pilih username lain.")
            panel_password = secrets.token_urlsafe(15)
            created_user = ptero_request("POST", "users", {
              "email":u["email"], "username":requested_username,
              "first_name":u["username"][:24], "last_name":"REN CLOUDS",
              "language":"en", "password":panel_password
            })
            ptero_id = created_user["attributes"]["id"]
            panel_username = requested_username
            encrypted = CREDENTIAL_CIPHER.encrypt(panel_password.encode()).decode()
            c = db(); c.execute("UPDATE users SET ptero_id=?,ptero_username=?,ptero_password_enc=? WHERE id=?",
              (ptero_id,panel_username,encrypted,u["id"])); c.commit(); c.close()
        elif u["ptero_password_enc"]:
            panel_password = CREDENTIAL_CIPHER.decrypt(u["ptero_password_enc"].encode()).decode()
            panel_username = u["ptero_username"] or requested_username
        else:
            # Existing V3.7 panel accounts did not retain credentials; rotate password securely once.
            current_panel_user=ptero_request("GET", f"users/{int(ptero_id)}").get("attributes", {})
            if not current_panel_user.get("id"):
                raise Exception("Akun panel lama tidak ditemukan. Hubungi Admin untuk menghubungkan ulang akun Pterodactyl.")
            existing=findUserByUsername(requested_username)
            if existing and int(existing.get("id",0))!=int(ptero_id):
                raise Exception("Username panel sudah digunakan. Pilih username lain.")
            panel_password=secrets.token_urlsafe(15)
            ptero_request("PATCH", f"users/{int(ptero_id)}", {"username":requested_username,"password":panel_password})
            panel_username=requested_username
            encrypted=CREDENTIAL_CIPHER.encrypt(panel_password.encode()).decode()
            c=db(); c.execute("UPDATE users SET ptero_username=?,ptero_password_enc=? WHERE id=?",(panel_username,encrypted,u["id"])); c.commit(); c.close()
        env = json.loads(setting("environment"))
        if not isinstance(env, dict): raise Exception("Environment harus berupa JSON object.")
        name = "REN-" + u["username"] + "-" + secrets.token_hex(2).upper()
        payload = {"name":name,"user":int(ptero_id),"egg":int(cfg["egg_id"]),
          "docker_image":setting("docker_image"),"startup":setting("startup"),"environment":env,
          "limits":{"memory":int(p["memory"]),"swap":0,"disk":int(p["disk"]),"io":500,"cpu":int(p["cpu"])},
          "feature_limits":{"databases":0,"allocations":0,"backups":0},"allocation":{"default":int(allocation["id"])}}
        created = ptero_request("POST", "servers", payload); server = created["attributes"]
        node = ptero_request("GET", f"nodes/{int(cfg['node_id'])}")["attributes"]
        host = node.get("fqdn") or allocation.get("ip") or "Check Panel"
        address = str(host) + ":" + str(allocation.get("port", ""))
        c = db(); c.execute("INSERT INTO servers(user_id,ptero_id,identifier,name,address,package,created) VALUES(?,?,?,?,?,?,?)",
          (u["id"],server["id"],server["identifier"],name,address,p["name"],int(time.time()))); c.commit(); c.close()
        return response({"name":name,"identifier":server["identifier"],"address":address,
          "panel":setting("panel_url").rstrip("/"),"panel_username":panel_username,"panel_password":panel_password})
    except Exception as e:
        return response(error=str(e), status=400)


@app.post("/api/profile/theme")
@login_required
def profile_theme():
    d=request.get_json(silent=True) or {}; theme=str(d.get("theme", "auto"))
    if theme not in ("auto","dark","light","neon","retro"): return response(error="Tema tidak valid.",status=400)
    c=db(); c.execute("UPDATE users SET theme=? WHERE id=?",(theme,session["uid"])); c.commit(); c.close()
    return response({"theme":theme})


@app.post("/api/profile/bio")
@login_required
def profile_bio():
    bio=str((request.get_json(silent=True) or {}).get("bio", "")).strip()
    if len(bio)>500: return response(error="Bio maksimal 500 karakter.",status=400)
    c=db(); c.execute("UPDATE users SET bio=? WHERE id=?",(bio,session["uid"])); c.commit(); c.close()
    return response({"bio":bio})


@app.post("/api/profile/avatar")
@login_required
def profile_avatar():
    f=request.files.get("avatar")
    if not f or not f.filename: return response(error="Pilih file avatar.",status=400)
    ext=os.path.splitext(secure_filename(f.filename))[1].lower()
    if ext not in (".png",".jpg",".jpeg",".webp",".gif"): return response(error="Format avatar harus PNG/JPG/WEBP/GIF.",status=400)
    data=f.read()
    if len(data)>5*1024*1024: return response(error="Avatar maksimal 5MB.",status=413)
    if not data.startswith((b"\x89PNG",b"\xff\xd8\xff",b"GIF8",b"RIFF")):
        return response(error="File bukan gambar yang valid.",status=400)
    name=f"avatar-{session['uid']}-{secrets.token_hex(8)}{ext}"
    with open(os.path.join(UPLOADS,name),"wb") as out: out.write(data)
    c=db(); c.execute("UPDATE users SET avatar_path=? WHERE id=?",(name,session["uid"])); c.commit(); c.close()
    return response({"avatar_url":"/uploads/"+name})


@app.post("/api/profile/device-password")
@login_required
def device_password():
    password=str((request.get_json(silent=True) or {}).get("password", ""))
    if len(password)<8 or len(password)>128: return response(error="Password perangkat minimal 8 karakter.",status=400)
    c=db(); c.execute("UPDATE users SET device_password=? WHERE id=?",(generate_password_hash(password),session["uid"])); c.commit(); c.close()
    return response({"device_type":"browser ini"})


@app.get("/api/payment/mine")
@login_required
def payment_mine():
    c=db(); rows=c.execute("SELECT * FROM payments WHERE user_id=? ORDER BY id DESC",(session["uid"],)).fetchall(); c.close()
    return response({"requests":[{"id":r["id"],"plan":r["plan"],"amount":r["amount"],"status":r["status"],"created_at":time.strftime("%Y-%m-%d %H:%M",time.localtime(r["created"])),"admin_note":r["admin_note"]} for r in rows]})


@app.post("/api/payment/upload")
@login_required
def payment_upload():
    u=current_user()
    if u["badge"]=="vip": return response(error="Akun kamu sudah VIP.",status=409)
    f=request.files.get("proof")
    if not f or not f.filename: return response(error="Pilih bukti pembayaran.",status=400)
    ext=os.path.splitext(secure_filename(f.filename))[1].lower()
    if ext not in (".png",".jpg",".jpeg",".webp",".pdf"): return response(error="Bukti harus PNG/JPG/WEBP/PDF.",status=400)
    data=f.read()
    if len(data)>10*1024*1024: return response(error="Bukti maksimal 10MB.",status=413)
    if ext==".pdf" and not data.startswith(b"%PDF"): return response(error="File PDF tidak valid.",status=400)
    if ext!=".pdf" and not data.startswith((b"\x89PNG",b"\xff\xd8\xff",b"RIFF")): return response(error="File gambar tidak valid.",status=400)
    name=f"payment-{session['uid']}-{secrets.token_hex(10)}{ext}"
    with open(os.path.join(UPLOADS,name),"wb") as out: out.write(data)
    c=db(); pending=c.execute("SELECT id FROM payments WHERE user_id=? AND status='pending'",(session["uid"],)).fetchone()
    if pending: c.close(); os.remove(os.path.join(UPLOADS,name)); return response(error="Masih ada pembayaran yang menunggu verifikasi.",status=409)
    price=int(setting("vip_price") or 1000)
    cur=c.execute("INSERT INTO payments(user_id,plan,amount,proof_path,status,created) VALUES(?,?,?,?,?,?)",(session["uid"],"VIP",price,name,"pending",int(time.time())))
    c.commit(); pid=cur.lastrowid; c.close()
    return response({"id":pid,"status":"pending","amount":price})


@app.post("/api/redeem")
@login_required
def redeem_vip():
    u=current_user()
    if u["badge"]=="vip": return response(error="Akun kamu sudah VIP.",status=409)
    code=str((request.get_json(silent=True) or {}).get("code","")).strip().upper()
    if not re.fullmatch(r"[A-Z0-9-]{5,40}",code): return response(error="Kode redeem tidak valid.",status=400)
    c=db(); c.execute("BEGIN IMMEDIATE"); row=c.execute("SELECT * FROM redeem_codes WHERE code=?",(code,)).fetchone()
    if not row or not row["active"]: c.close(); return response(error="Kode tidak ditemukan atau sudah nonaktif.",status=404)
    if row["uses"]>=row["max_uses"]: c.close(); return response(error="Kuota redeem code sudah habis.",status=409)
    try:
        c.execute("INSERT INTO redeem_claims(code_id,user_id,created) VALUES(?,?,?)",(row["id"],u["id"],int(time.time())))
    except sqlite3.IntegrityError:
        c.close(); return response(error="Kode ini sudah pernah kamu gunakan.",status=409)
    c.execute("UPDATE redeem_codes SET uses=uses+1 WHERE id=?",(row["id"],))
    c.execute("UPDATE users SET badge='vip',support_level='vip',vip_expires=? WHERE id=?",(int(time.time())+30*86400,u["id"]))
    c.commit(); c.close(); return response({"redeemed":True,"badge":"vip","message":"VIP berhasil diaktifkan."})


@app.get("/api/admin/redeem-codes")
@admin_required
def admin_redeem_codes():
    c=db(); rows=c.execute("SELECT * FROM redeem_codes ORDER BY id DESC").fetchall(); c.close()
    return response({"codes":[{"id":r["id"],"code":r["code"],"people":r["uses"],"max_uses":r["max_uses"],"status":"Aktif" if r["active"] and r["uses"]<r["max_uses"] else "Nonaktif / Habis"} for r in rows]})


@app.post("/api/admin/redeem-codes")
@admin_required
def admin_create_redeem_code():
    d=request.get_json(silent=True) or {}; code=str(d.get("code","")).strip().upper()
    try: max_uses=int(d.get("max_uses",100))
    except: max_uses=0
    if not re.fullmatch(r"[A-Z0-9-]{5,40}",code): return response(error="Kode 5–40 karakter, huruf/angka/tanda hubung.",status=400)
    if max_uses<1 or max_uses>100: return response(error="Maksimal 100 pengguna per kode.",status=400)
    c=db()
    try: c.execute("INSERT INTO redeem_codes(code,max_uses,created_by,created) VALUES(?,?,?,?)",(code,max_uses,session["uid"],int(time.time())))
    except sqlite3.IntegrityError: c.close(); return response(error="Kode sudah ada.",status=409)
    c.commit(); c.close(); return response({"created":True,"code":code,"max_uses":max_uses})


@app.post("/api/admin/redeem-codes/<int:code_id>/toggle")
@admin_required
def admin_toggle_redeem_code(code_id):
    c=db(); r=c.execute("SELECT active FROM redeem_codes WHERE id=?",(code_id,)).fetchone()
    if not r: c.close(); return response(error="Kode tidak ditemukan.",status=404)
    c.execute("UPDATE redeem_codes SET active=? WHERE id=?",(0 if r["active"] else 1,code_id)); c.commit(); c.close()
    return response({"updated":True})


@app.get("/api/admin/overview")
@admin_required
def admin_overview():
    c=db(); now=int(time.time()); day=now-86400; month=now-30*86400
    result={"users":c.execute("SELECT COUNT(*) FROM users WHERE web_role!='owner'").fetchone()[0],"servers":c.execute("SELECT COUNT(*) FROM servers").fetchone()[0],"vip":c.execute("SELECT COUNT(*) FROM users WHERE badge='vip' AND (vip_expires=0 OR vip_expires>?)",(now,)).fetchone()[0],"free":c.execute("SELECT COUNT(*) FROM users WHERE badge!='vip' AND web_role!='owner'").fetchone()[0],"admins":c.execute("SELECT COUNT(*) FROM users WHERE web_role='admin_web'").fetchone()[0],"suspended_users":c.execute("SELECT COUNT(*) FROM users WHERE suspended=1").fetchone()[0],"pending":c.execute("SELECT COUNT(*) FROM payments WHERE status='pending'").fetchone()[0],"approved_payments":c.execute("SELECT COUNT(*) FROM payments WHERE status='approved'").fetchone()[0],"rejected_payments":c.execute("SELECT COUNT(*) FROM payments WHERE status='rejected'").fetchone()[0],"revenue":c.execute("SELECT COALESCE(SUM(amount),0) FROM payments WHERE status='approved'").fetchone()[0],"revenue_30d":c.execute("SELECT COALESCE(SUM(amount),0) FROM payments WHERE status='approved' AND reviewed>=?",(month,)).fetchone()[0],"new_users_24h":c.execute("SELECT COUNT(*) FROM users WHERE created>=?",(day,)).fetchone()[0],"new_servers_24h":c.execute("SELECT COUNT(*) FROM servers WHERE created>=?",(day,)).fetchone()[0],"redeem_claims":c.execute("SELECT COUNT(*) FROM redeem_claims").fetchone()[0],"shop_sales":c.execute("SELECT COUNT(*) FROM shop_purchases").fetchone()[0],"shop_revenue":c.execute("SELECT COALESCE(SUM(price),0) FROM shop_purchases").fetchone()[0]}; c.close()
    return response(result)


@app.post("/api/admin/users/<int:user_id>/suspend")
@admin_required
def admin_suspend_user(user_id):
    if user_id==session["uid"]: return response(error="Tidak bisa menangguhkan akun sendiri.",status=400)
    c=db(); target=c.execute("SELECT web_role FROM users WHERE id=?",(user_id,)).fetchone()
    if not target: c.close(); return response(error="User tidak ditemukan.",status=404)
    if target["web_role"]=="owner": c.close(); return response(error="Akun Owner tidak dapat ditangguhkan.",status=403)
    cur=c.execute("SELECT suspended FROM users WHERE id=?",(user_id,)).fetchone()[0]
    c.execute("UPDATE users SET suspended=? WHERE id=?",(0 if cur else 1,user_id)); c.commit(); c.close()
    return response({"suspended":not bool(cur)})


@app.post("/api/admin/servers/<int:server_id>/action")
@admin_required
def admin_server_action(server_id):
    action=str((request.get_json(silent=True) or {}).get("action",""))
    if action not in ("suspend","unsuspend","delete"): return response(error="Aksi tidak valid.",status=400)
    c=db(); row=c.execute("SELECT ptero_id FROM servers WHERE id=?",(server_id,)).fetchone()
    if not row: c.close(); return response(error="Server tidak ditemukan.",status=404)
    try:
        if action=="delete": ptero_request("DELETE",f"servers/{int(row['ptero_id'])}"); c.execute("DELETE FROM servers WHERE id=?",(server_id,))
        else: ptero_request("POST",f"servers/{int(row['ptero_id'])}/{action}")
        c.commit(); c.close(); return response({"action":action})
    except Exception as e: c.close(); return response(error=str(e),status=400)


@app.post("/api/profile/like/<int:user_id>")
@login_required
def profile_like(user_id):
    if user_id == session["uid"]: return response(error="Kamu tidak bisa menyukai profil sendiri.",status=400)
    c=db(); exists=c.execute("SELECT id FROM users WHERE id=?",(user_id,)).fetchone()
    if not exists: c.close(); return response(error="Profil tidak ditemukan.",status=404)
    prior=c.execute("SELECT id FROM profile_likes WHERE from_user=? AND to_user=?",(session["uid"],user_id)).fetchone()
    liked=bool(prior)
    if not prior:
        c.execute("INSERT INTO profile_likes(from_user,to_user,created) VALUES(?,?,?)",(session["uid"],user_id,int(time.time())))
        liked=True
    organic=c.execute("SELECT COUNT(*) FROM profile_likes WHERE to_user=?",(user_id,)).fetchone()[0]
    credits=c.execute("SELECT COALESCE(SUM(amount),0) FROM profile_like_credits WHERE user_id=?",(user_id,)).fetchone()[0]
    count=int(organic)+int(credits)
    c.commit(); c.close(); return response({"liked":liked,"likes":count,"already_liked":bool(prior)})


@app.get("/api/profile/public/<int:user_id>")
@login_required
def public_profile(user_id):
    c=db(); u=c.execute("SELECT id,username,bio,badge,web_role,created FROM users WHERE id=?",(user_id,)).fetchone()
    if not u: c.close(); return response(error="Profil tidak ditemukan.",status=404)
    likes=c.execute("SELECT COUNT(*) FROM profile_likes WHERE to_user=?",(user_id,)).fetchone()[0]
    credits=c.execute("SELECT COALESCE(SUM(amount),0) FROM profile_like_credits WHERE user_id=?",(user_id,)).fetchone()[0]
    mine=bool(c.execute("SELECT id FROM profile_likes WHERE from_user=? AND to_user=?",(session["uid"],user_id)).fetchone())
    c.close(); return response({"profile":dict(u),"likes":int(likes)+int(credits),"liked":mine})


@app.get("/api/chat")
@login_required
def chat_get():
    if setting("chat_enabled")!="1": return response(error="Global Chat sedang dinonaktifkan Admin.",status=403)
    c=db(); rows=c.execute("SELECT m.id,m.message,m.created,u.id AS user_id,u.username,u.badge,u.web_role,u.chat_bubble,u.avatar_path,(SELECT COUNT(*) FROM profile_likes pl WHERE pl.to_user=u.id)+(SELECT COALESCE(SUM(pc.amount),0) FROM profile_like_credits pc WHERE pc.user_id=u.id) AS likes,(SELECT COUNT(*) FROM profile_likes mine WHERE mine.from_user=? AND mine.to_user=u.id) AS liked_by_me FROM chat_messages m JOIN users u ON u.id=m.user_id ORDER BY m.id DESC LIMIT 100",(session["uid"],)).fetchall(); c.close()
    messages=[{"id":r["id"],"message":r["message"],"created_at":time.strftime("%H:%M",time.localtime(r["created"])),"username":r["username"],"user_id":r["user_id"],"likes":r["likes"],"badge":r["badge"],"web_role":r["web_role"],"chat_bubble":r["chat_bubble"],"avatar_url":"/uploads/"+r["avatar_path"] if r["avatar_path"] else "","liked_by_me":bool(r["liked_by_me"])} for r in reversed(rows)]
    return response({"messages":messages})


@app.post("/api/chat")
@login_required
def chat_send():
    if setting("chat_enabled")!="1": return response(error="Global Chat sedang dinonaktifkan Admin.",status=403)
    message=str((request.get_json(silent=True) or {}).get("message", "")).strip()
    if not message or len(message)>500: return response(error="Pesan wajib diisi, maksimal 500 karakter.",status=400)
    c=db(); c.execute("INSERT INTO chat_messages(user_id,message,created) VALUES(?,?,?)",(session["uid"],message,int(time.time()))); c.commit(); c.close()
    return response({"sent":True})


@app.get("/api/broadcasts")
@login_required
def get_broadcasts():
    c=db(); rows=c.execute("""SELECT b.id,b.title,b.message,b.created,br.read_at FROM broadcasts b
      LEFT JOIN broadcast_reads br ON br.broadcast_id=b.id AND br.user_id=? ORDER BY b.id DESC LIMIT 100""",(session["uid"],)).fetchall(); c.close()
    return response({"broadcasts":[{"id":r["id"],"title":r["title"],"message":r["message"],"created_at":time.strftime("%Y-%m-%d %H:%M",time.localtime(r["created"])),"is_read":bool(r["read_at"]),"read_at":r["read_at"]} for r in rows]})


@app.post("/api/broadcasts/<int:broadcast_id>/read")
@login_required
def mark_broadcast_read(broadcast_id):
    c=db(); exists=c.execute("SELECT id FROM broadcasts WHERE id=?",(broadcast_id,)).fetchone()
    if not exists: c.close(); return response(error="Pesan tidak ditemukan.",status=404)
    c.execute("INSERT INTO broadcast_reads(broadcast_id,user_id,read_at) VALUES(?,?,?) ON CONFLICT(broadcast_id,user_id) DO UPDATE SET read_at=excluded.read_at",(broadcast_id,session["uid"],int(time.time())))
    c.commit(); c.close(); return response({"message":"Pesan ditandai sudah dibaca."})


@app.post("/api/admin/broadcast")
@admin_required
def create_broadcast():
    d=request.get_json(silent=True) or {}; title=str(d.get("title","")).strip(); message=str(d.get("message","")).strip()
    if not title or len(title)>120: return response(error="Judul wajib diisi (maksimal 120 karakter).",status=400)
    if not message or len(message)>5000: return response(error="Isi pesan wajib diisi (maksimal 5000 karakter).",status=400)
    c=db(); cur=c.execute("INSERT INTO broadcasts(title,message,created_by,created) VALUES(?,?,?,?)",(title,message,session["uid"],int(time.time()))); bid=cur.lastrowid; c.commit(); c.close()
    return response({"id":bid,"message":"Broadcast berhasil dikirim."})


@app.get("/api/admin/broadcasts")
@admin_required
def admin_broadcast_history():
    c=db(); rows=c.execute("""SELECT b.id,b.title,b.message,b.created,u.username admin_name,
      (SELECT COUNT(*) FROM users WHERE web_role!='owner') user_count,
      (SELECT COUNT(*) FROM broadcast_reads WHERE broadcast_id=b.id) read_count
      FROM broadcasts b LEFT JOIN users u ON u.id=b.created_by ORDER BY b.id DESC LIMIT 50""").fetchall(); c.close()
    return response({"broadcasts":[{"id":r["id"],"title":r["title"],"message":r["message"],"created_at":time.strftime("%Y-%m-%d %H:%M",time.localtime(r["created"])),"admin":r["admin_name"],"read_count":r["read_count"],"user_count":r["user_count"]} for r in rows]})


@app.delete("/api/admin/broadcasts/<int:broadcast_id>")
@admin_required
def delete_broadcast(broadcast_id):
    c=db(); cur=c.execute("DELETE FROM broadcasts WHERE id=?",(broadcast_id,)); c.execute("DELETE FROM broadcast_reads WHERE broadcast_id=?",(broadcast_id,)); c.commit(); c.close()
    if not cur.rowcount: return response(error="Broadcast tidak ditemukan.",status=404)
    return response({"deleted":True})

@app.get("/api/shop/items")
@login_required
def shop_items():
    c=db(); rows=c.execute("SELECT id,name,description,price,theme_key FROM shop_items WHERE active=1 ORDER BY id").fetchall(); c.close()
    u=current_user(); return response({"items":[dict(r) for r in rows],"balance":int(u.get("balance",0)) if "balance" in u else 0})

@app.post("/api/shop/purchase/<int:item_id>")
@login_required
def shop_purchase(item_id):
    c=db(); c.execute("BEGIN IMMEDIATE"); item=c.execute("SELECT * FROM shop_items WHERE id=? AND active=1",(item_id,)).fetchone(); u=c.execute("SELECT balance FROM users WHERE id=?",(session["uid"],)).fetchone()
    if not item or not u: c.rollback(); c.close(); return response(error="Produk tidak tersedia.",status=404)
    if int(u["balance"] or 0)<int(item["price"]): c.rollback(); c.close(); return response(error="Saldo virtual tidak mencukupi.",status=409)
    c.execute("UPDATE users SET balance=balance-? WHERE id=?",(item["price"],session["uid"]))
    c.execute("INSERT INTO shop_purchases(user_id,item_id,price,created) VALUES(?,?,?,?)",(session["uid"],item_id,item["price"],int(time.time())))
    c.execute("INSERT INTO wallet_transactions(user_id,kind,amount,fee,status,description,reference,created) VALUES(?,?,?,?,?,?,?,?)",(session["uid"],"feature",int(item["price"]),0,"completed",f"Pembelian {item['name']}",f"SHOP-{item_id}-{int(time.time())}",int(time.time())))
    c.execute("UPDATE users SET theme=? WHERE id=?",(item["theme_key"],session["uid"]))
    c.commit(); c.close(); return response({"purchased":True,"theme":item["theme_key"]})

@app.post("/api/admin/credits")
@admin_required
def admin_credit_add():
    d=request.get_json(silent=True) or {}; amount=d.get("amount"); target=d.get("user_id")
    try: amount=int(re.sub(r"[^0-9]","",str(amount)))
    except: amount=0
    if amount<1 or amount>100000000: return response(error="Nominal saldo tidak valid.",status=400)
    c=db()
    now=int(time.time())
    if str(target).lower()=="all":
        recipients=c.execute("SELECT id FROM users WHERE web_role!='owner'").fetchall()
        c.execute("UPDATE users SET balance=COALESCE(balance,0)+? WHERE web_role!='owner'",(amount,)); count=len(recipients)
        for recipient in recipients:
            c.execute("INSERT INTO wallet_transactions(user_id,kind,amount,fee,status,description,reference,created) VALUES(?,?,?,?,?,?,?,?)",(recipient["id"],"topup",amount,0,"completed","Admin credit balance",f"ADM-{now}-{recipient['id']}",now))
    else:
        try: uid=int(target)
        except: c.close(); return response(error="User ID tidak valid.",status=400)
        cur=c.execute("UPDATE users SET balance=COALESCE(balance,0)+? WHERE id=?",(amount,uid)); count=cur.rowcount
        if count: c.execute("INSERT INTO wallet_transactions(user_id,kind,amount,fee,status,description,reference,created) VALUES(?,?,?,?,?,?,?,?)",(uid,"topup",amount,0,"completed","Admin credit balance",f"ADM-{now}-{uid}",now))
    c.commit(); c.close()
    if not count: return response(error="User tidak ditemukan.",status=404)
    return response({"credited":count,"amount_per_user":amount})

@app.post("/api/admin/credits/deduct")
@admin_required
def admin_credit_deduct():
    d=request.get_json(silent=True) or {}
    try:
        uid=int(re.sub(r"[^0-9]", "", str(d.get("user_id", ""))))
        amount=int(re.sub(r"[^0-9]", "", str(d.get("amount", ""))))
    except Exception:
        return response(error="User ID dan nominal harus berupa angka.",status=400)
    if uid<1 or amount<1 or amount>100000000:
        return response(error="User ID atau nominal pengurangan tidak valid.",status=400)
    now=int(time.time()); c=db(); c.execute("BEGIN IMMEDIATE")
    target=c.execute("SELECT id,username,balance FROM users WHERE id=?",(uid,)).fetchone()
    if not target:
        c.rollback(); c.close(); return response(error="User tidak ditemukan.",status=404)
    balance=int(target["balance"] or 0)
    if amount>balance:
        c.rollback(); c.close(); return response(error=f"Saldo tidak cukup untuk dikurangi. Saldo saat ini Rp{balance:,}.",status=409)
    c.execute("UPDATE users SET balance=balance-? WHERE id=?",(amount,uid))
    c.execute("INSERT INTO wallet_transactions(user_id,kind,amount,fee,status,description,reference,created) VALUES(?,?,?,?,?,?,?,?)",
      (uid,"adjustment",-amount,0,"completed",f"Pengurangan saldo oleh Admin ID {session['uid']}",f"DEBIT-{now}-{uid}",now))
    c.commit(); c.close()
    return response({"user_id":uid,"username":target["username"],"deducted":amount,"balance":balance-amount})


@app.get("/api/admin/shop/items")
@admin_required
def admin_shop_items():
    c=db(); rows=c.execute("SELECT * FROM shop_items ORDER BY id").fetchall(); c.close(); return response({"items":[dict(r) for r in rows]})

@app.post("/api/admin/shop/items")
@admin_required
def admin_shop_add_item():
    d=request.get_json(silent=True) or {}; name=str(d.get("name","")).strip()[:80]; desc=str(d.get("description","")).strip()[:300]; theme=str(d.get("theme_key","")).strip()[:30]
    try: price=int(d.get("price",1000))
    except: price=0
    if not name or not re.fullmatch(r"[a-zA-Z0-9_-]{2,30}",theme) or price<1: return response(error="Data produk tidak valid.",status=400)
    c=db(); cur=c.execute("INSERT INTO shop_items(name,description,price,theme_key,active,created) VALUES(?,?,?,?,1,?)",(name,desc,price,theme,int(time.time()))); c.commit(); iid=cur.lastrowid; c.close(); return response({"id":iid})

@app.get("/api/admin/management")
@admin_required
def admin_management():
    c=db(); rows=c.execute("SELECT id,username,email,created,web_role,badge,support_level,suspended FROM users WHERE web_role IN ('owner','admin_web') OR role='admin' ORDER BY CASE web_role WHEN 'owner' THEN 0 ELSE 1 END,id ASC").fetchall(); c.close()
    return response({"admins":[{**dict(r),"verified":True,"verified_label":"Verified Admin"} for r in rows]})

@app.post("/api/shop/chat-bubble/gold")
@login_required
def shop_buy_gold_bubble():
    price=2300; now=int(time.time()); uid=session["uid"]; c=db(); c.execute("BEGIN IMMEDIATE")
    u=c.execute("SELECT balance,chat_bubble FROM users WHERE id=?",(uid,)).fetchone()
    if not u:
        c.rollback(); c.close(); return response(error="Akun tidak ditemukan.",status=404)
    if u["chat_bubble"]=="gold":
        c.rollback(); c.close(); return response(error="Bubble Chat Emas sudah aktif di akun kamu.",status=409)
    balance=int(u["balance"] or 0)
    if balance<price:
        c.rollback(); c.close(); return response(error=f"Saldo tidak cukup. Dibutuhkan Rp{price:,}.",status=409)
    c.execute("UPDATE users SET balance=balance-?,chat_bubble='gold' WHERE id=?",(price,uid))
    c.execute("INSERT INTO wallet_transactions(user_id,kind,amount,fee,status,description,reference,created) VALUES(?,?,?,?,?,?,?,?)",
      (uid,"feature",price,0,"completed","Pembelian Bubble Chat Emas Promax",f"GOLDBUBBLE-{uid}-{now}",now))
    c.commit(); c.close()
    return response({"purchased":True,"bubble":"gold","price":price,"message":"Bubble berhasil dibeli. Bubble Chat Emas Promax aktif!"})


@app.post("/api/shop/likes")
@login_required
def shop_buy_likes():
    d=request.get_json(silent=True) or {}
    try:
        target=int(re.sub(r"[^0-9]","",str(d.get("user_id",""))))
        amount=int(re.sub(r"[^0-9]","",str(d.get("amount",1))))
    except Exception: return response(error="ID dan jumlah like harus berupa angka.",status=400)
    if target==session["uid"]: return response(error="Tidak bisa membeli like untuk profil sendiri.",status=400)
    if amount<1 or amount>10000: return response(error="Jumlah like minimal 1 dan maksimal 10.000.",status=400)
    total=amount*100; now=int(time.time()); c=db(); c.execute("BEGIN IMMEDIATE")
    if not c.execute("SELECT id FROM users WHERE id=?",(target,)).fetchone(): c.rollback(); c.close(); return response(error="ID profil tidak ditemukan.",status=404)
    u=c.execute("SELECT balance FROM users WHERE id=?",(session["uid"],)).fetchone()
    if not u or int(u["balance"] or 0)<total: c.rollback(); c.close(); return response(error=f"Saldo tidak cukup. Dibutuhkan Rp{total:,}.",status=409)
    c.execute("UPDATE users SET balance=balance-? WHERE id=?",(total,session["uid"]))
    c.execute("INSERT INTO profile_like_credits(user_id,amount,source,created) VALUES(?,?,?,?)",(target,amount,f"shop:{session['uid']}",now))
    c.execute("INSERT INTO wallet_transactions(user_id,kind,amount,fee,status,description,reference,created) VALUES(?,?,?,?,?,?,?,?)",(session["uid"],"feature",total,0,"completed",f"Order {amount} profile likes untuk ID {target}",f"LIKE-{target}-{now}",now))
    c.commit(); c.close(); return response({"added":amount,"user_id":target,"total":total})

@app.post("/api/admin/profile/likes")
@admin_required
def admin_add_profile_likes():
    d=request.get_json(silent=True) or {}
    try:
        target=int(re.sub(r"[^0-9]","",str(d.get("user_id",""))))
        amount=int(re.sub(r"[^0-9]","",str(d.get("amount",0))))
    except Exception: return response(error="ID dan jumlah like harus berupa angka.",status=400)
    if amount<1 or amount>1000000: return response(error="Jumlah boost harus 1 sampai 1.000.000.",status=400)
    c=db()
    if not c.execute("SELECT id FROM users WHERE id=?",(target,)).fetchone(): c.close(); return response(error="User ID tidak ditemukan.",status=404)
    c.execute("INSERT INTO profile_like_credits(user_id,amount,source,created) VALUES(?,?,?,?)",(target,amount,f"admin:{session['uid']}",int(time.time())))
    total=c.execute("SELECT (SELECT COUNT(*) FROM profile_likes WHERE to_user=?)+(SELECT COALESCE(SUM(amount),0) FROM profile_like_credits WHERE user_id=?)",(target,target)).fetchone()[0]
    c.commit(); c.close(); return response({"user_id":target,"added":amount,"likes":int(total)})

@app.get("/api/ewallet/catalog")
@login_required
def ewallet_catalog():
    products=[{"id":"dana","name":"DANA","denominations":[1000,2000,5000,10000,20000,50000,100000]},
              {"id":"ovo","name":"OVO","denominations":[1000,2000,5000,10000,20000,50000,100000]},
              {"id":"gopay","name":"GoPay","denominations":[1000,2000,5000,10000,20000,50000,100000]},
              {"id":"shopeepay","name":"ShopeePay","denominations":[1000,2000,5000,10000,20000,50000,100000]}]
    c=db(); done=c.execute("SELECT COUNT(*) FROM ewallet_orders WHERE user_id=? AND status!='rejected'",(session["uid"],)).fetchone()[0]; c.close()
    quota=int(setting("ewallet_free_quota") or 4); fee=int(setting("ewallet_fee") or 150)
    return response({"products":products,"orders_used":done,"free_remaining":max(0,quota-done),"fee":fee,"mode":"manual"})

@app.post("/api/ewallet/order")
@login_required
def ewallet_order():
    d=request.get_json(silent=True) or {}; provider=str(d.get("provider","")).lower(); number=re.sub(r"[^0-9+]","",str(d.get("customer_number","")))
    try: denomination=int(re.sub(r"[^0-9]","",str(d.get("denomination",0))))
    except: denomination=0
    allowed={"dana":"DANA","ovo":"OVO","gopay":"GoPay","shopeepay":"ShopeePay"}
    if provider not in allowed or not re.fullmatch(r"(?:\+?62|0)8[0-9]{7,12}",number) or not (1000 <= denomination <= 10000000):
        return response(error="Provider/nomor tidak valid. Nominal minimum Rp1.000 dan maksimum Rp10.000.000.",status=400)
    uid=session["uid"]; quota=int(setting("ewallet_free_quota") or 4); fee_amount=int(setting("ewallet_fee") or 150); now=int(time.time())
    c=db(); c.execute("BEGIN IMMEDIATE"); used=c.execute("SELECT COUNT(*) FROM ewallet_orders WHERE user_id=? AND status!='rejected'",(uid,)).fetchone()[0]; fee=0 if used<quota else fee_amount; total=denomination+fee
    u=c.execute("SELECT balance FROM users WHERE id=?",(uid,)).fetchone()
    if not u or int(u["balance"] or 0)<total:
        c.rollback(); c.close(); return response(error=f"Saldo tidak cukup. Total dibutuhkan Rp {total:,}.",status=409)
    c.execute("UPDATE users SET balance=balance-? WHERE id=?",(total,uid))
    cur=c.execute("INSERT INTO ewallet_orders(user_id,provider,customer_number,denomination,fee,total,status,created,updated) VALUES(?,?,?,?,?,?,'pending',?,?)",(uid,allowed[provider],number,denomination,fee,total,now,now)); oid=cur.lastrowid
    c.execute("INSERT INTO wallet_transactions(user_id,kind,amount,fee,status,description,reference,created) VALUES(?,?,?,?,?,?,?,?)",(uid,"ewallet",denomination,fee,"pending",f"Top up {allowed[provider]} {number}",f"EW-{oid}",now))
    c.commit(); c.close(); return response({"order_id":oid,"status":"pending","amount":denomination,"fee":fee,"total":total,"message":"Pesanan tercatat dan menunggu pemrosesan Admin/provider."})

@app.get("/api/transactions/mine")
@login_required
def transactions_mine():
    c=db(); rows=c.execute("SELECT * FROM wallet_transactions WHERE user_id=? ORDER BY id DESC LIMIT 100",(session["uid"],)).fetchall(); c.close()
    return response({"transactions":[dict(r) for r in rows]})

@app.get("/api/admin/ewallet/orders")
@admin_required
def admin_ewallet_orders():
    c=db(); rows=c.execute("SELECT o.*,u.username FROM ewallet_orders o JOIN users u ON u.id=o.user_id ORDER BY o.id DESC LIMIT 200").fetchall(); c.close()
    return response({"orders":[dict(r) for r in rows]})

@app.post("/api/admin/ewallet/orders/<int:order_id>")
@admin_required
def admin_ewallet_review(order_id):
    d=request.get_json(silent=True) or {}; status=str(d.get("status","")); note=str(d.get("note",""))[:300]
    if status not in ("completed","rejected"): return response(error="Status tidak valid.",status=400)
    c=db(); c.execute("BEGIN IMMEDIATE"); o=c.execute("SELECT * FROM ewallet_orders WHERE id=?",(order_id,)).fetchone()
    if not o: c.rollback(); c.close(); return response(error="Pesanan tidak ditemukan.",status=404)
    if o["status"]!="pending": c.rollback(); c.close(); return response(error="Pesanan sudah diproses.",status=409)
    now=int(time.time()); c.execute("UPDATE ewallet_orders SET status=?,admin_note=?,updated=? WHERE id=?",(status,note,now,order_id))
    c.execute("UPDATE wallet_transactions SET status=? WHERE user_id=? AND reference=?",(status,o["user_id"],f"EW-{order_id}"))
    if status=="rejected":
        c.execute("UPDATE users SET balance=COALESCE(balance,0)+? WHERE id=?",(o["total"],o["user_id"]))
        c.execute("INSERT INTO wallet_transactions(user_id,kind,amount,fee,status,description,reference,created) VALUES(?,?,?,?,?,?,?,?)",(o["user_id"],"refund",o["total"],0,"completed",f"Refund pesanan e-wallet #{order_id}",f"RF-{order_id}",now))
    c.commit(); c.close(); return response({"updated":True,"status":status})

@app.get("/api/admin/config")
@admin_required
def admin_config():
    return response({"config":{"site_name":setting("site_name"),"qris_image_url":setting("qris_image_url"),"vip_price":setting("vip_price"),"chat_enabled":setting("chat_enabled"),"global_theme_default":setting("global_theme_default"),"panel_url":setting("panel_url"),"location_id":setting("location_id"),"nest_id":setting("nest_id"),"egg_id":setting("egg_id"),"node_id":setting("node_id"),"datacenter":setting("datacenter"),"ptero_configured":bool(setting("plta")),"maintenance":setting("maintenance") or "0","maintenance_message":setting("maintenance_message") or ""}})


@app.post("/api/admin/config")
@admin_required
def save_admin_config():
    d=request.get_json(silent=True) or {}
    site=str(d.get("site_name",setting("site_name"))).strip()[:80]
    qris=str(d.get("qris_image_url",setting("qris_image_url"))).strip()
    if qris and (urlparse(qris).scheme!="https" or not urlparse(qris).netloc): return response(error="QRIS URL wajib HTTPS.",status=400)
    try: price=int(d.get("vip_price",setting("vip_price")))
    except: return response(error="Harga VIP tidak valid.",status=400)
    if price<1 or price>100000000: return response(error="Harga VIP di luar batas.",status=400)
    chat=str(d.get("chat_enabled",setting("chat_enabled")))
    theme=str(d.get("global_theme_default",setting("global_theme_default")))
    maintenance=str(d.get("maintenance",setting("maintenance") or "0"))
    maintenance_message=str(d.get("maintenance_message",setting("maintenance_message"))).strip()[:500]
    if chat not in ("0","1") or theme not in ("dark","light","neon","retro","auto") or maintenance not in ("0","1"): return response(error="Pengaturan tidak valid.",status=400)
    for k,v in (("site_name",site),("qris_image_url",qris),("vip_price",price),("chat_enabled",chat),("global_theme_default",theme),("maintenance",maintenance),("maintenance_message",maintenance_message)): set_setting(k,v)
    return response({"saved":True})


@app.post("/api/admin/ptero-credentials")
@admin_required
def save_ptero_credentials():
    d=request.get_json(silent=True) or {}; key=str(d.get("api_key", "")).strip()
    panel=str(d.get("panel_url",setting("panel_url"))).strip().rstrip("/")
    if panel and (urlparse(panel).scheme!="https" or not urlparse(panel).netloc): return response(error="Panel URL harus HTTPS.",status=400)
    if key and not key.startswith("ptla_"): return response(error="Gunakan Application API key Pterodactyl (ptla_...).",status=400)
    for k in ("location_id","nest_id","egg_id","node_id","datacenter"):
        if k in d: set_setting(k,str(d[k]).strip())
    if panel: set_setting("panel_url",panel)
    if key: set_setting("plta",key)
    return response({"saved":True,"ptero_configured":bool(setting("plta"))})


@app.get("/api/admin/payments")
@admin_required
def admin_payments():
    c=db(); rows=c.execute("SELECT p.*,u.username FROM payments p JOIN users u ON u.id=p.user_id ORDER BY p.id DESC LIMIT 200").fetchall(); c.close()
    return response({"requests":[{"id":r["id"],"username":r["username"],"plan":r["plan"],"amount":r["amount"],"status":r["status"],"created_at":time.strftime("%Y-%m-%d %H:%M",time.localtime(r["created"])),"proof_url":"/uploads/"+r["proof_path"]} for r in rows]})


@app.post("/api/admin/payments/<int:payment_id>/review")
@admin_required
def review_payment(payment_id):
    action=str((request.get_json(silent=True) or {}).get("action", ""))
    if action not in ("approve","reject"): return response(error="Aksi tidak valid.",status=400)
    c=db(); p=c.execute("SELECT * FROM payments WHERE id=?",(payment_id,)).fetchone()
    if not p: c.close(); return response(error="Pembayaran tidak ditemukan.",status=404)
    if p["status"]!="pending": c.close(); return response(error="Pembayaran sudah diproses.",status=409)
    status="approved" if action=="approve" else "rejected"
    c.execute("UPDATE payments SET status=?,reviewed=? WHERE id=?",(status,int(time.time()),payment_id))
    if action=="approve": c.execute("UPDATE users SET badge='vip',support_level='vip',vip_expires=? WHERE id=?",(int(time.time())+30*86400,p["user_id"]))
    c.commit(); c.close(); return response({"status":status})


@app.get("/api/admin/users")
@admin_required
def admin_users():
    c=db(); rows=c.execute("SELECT id,username,email,created,web_role,badge,support_level,ptero_role,ptero_admin_id,suspended FROM users ORDER BY id ASC").fetchall(); c.close()
    return response({"users":[dict(r) for r in rows]})


@app.post("/api/admin/users/<int:user_id>/role")
@admin_required
def admin_user_role(user_id):
    d=request.get_json(silent=True) or {}; web=str(d.get("web_role","user")); ptero=str(d.get("ptero_role","none")); badge=str(d.get("badge",""))
    if web not in ("user","admin_web","owner") or ptero not in ("none","admin_ptero","root_ptero") or badge not in ("","free","vip"): return response(error="Role tidak valid.",status=400)
    c=db(); target=c.execute("SELECT * FROM users WHERE id=?",(user_id,)).fetchone()
    if not target: c.close(); return response(error="User tidak ditemukan.",status=404)
    actor=current_user()
    if target["web_role"]=="owner" and actor["web_role"]!="owner": c.close(); return response(error="Hanya Owner yang dapat mengubah role Owner.",status=403)
    if web=="owner" and actor["web_role"]!="owner": c.close(); return response(error="Hanya Owner yang dapat menetapkan Owner.",status=403)
    if ptero=="root_ptero" and (target["badge"]!="vip" or not target["ptero_admin_id"]): c.close(); return response(error="Root Pterodactyl hanya untuk VIP yang sudah memiliki akun Root Admin.",status=403)
    if badge:
        expiry=(int(time.time())+30*86400) if badge=="vip" else 0
        c.execute("UPDATE users SET web_role=?,role=?,ptero_role=?,badge=?,support_level=?,vip_expires=? WHERE id=?",(web,"admin" if web in ("owner","admin_web") else "user",ptero,badge,"vip" if badge=="vip" else "free",expiry,user_id))
    else:
        c.execute("UPDATE users SET web_role=?,role=?,ptero_role=? WHERE id=?",(web,"admin" if web in ("owner","admin_web") else "user",ptero,user_id))
    c.commit(); c.close()
    return response({"saved":True})


@app.post("/api/ptero/root-admin")
@login_required
def create_vip_root_admin():
    u=current_user()
    if u["badge"]!="vip" or u["support_level"]!="vip": return response(error="Fitur Root Admin Pterodactyl khusus member VIP yang sudah diverifikasi.",status=403)
    d=request.get_json(silent=True) or {}; username=str(d.get("username", "")).strip().lower()
    if not re.fullmatch(r"[a-z0-9_]{3,24}",username): return response(error="Username Pterodactyl 3–24 karakter (huruf kecil, angka, underscore).",status=400)
    c=db(); already=c.execute("SELECT id FROM ptero_admin_accounts WHERE user_id=?",(u["id"],)).fetchone(); c.close()
    if already: return response(error="Akun Root Admin Pterodactyl untuk member ini sudah pernah dibuat.",status=409)
    telegram_id=str(d.get("telegram_id") or u["id"]).strip()[:64]
    try:
        created=ensureAdminPanelUser(username,telegram_id)
        c=db(); c.execute("INSERT INTO ptero_admin_accounts(user_id,ptero_user_id,username,external_id,created,password_enc) VALUES(?,?,?,?,?,?)",(u["id"],created["id"],created["username"],created["external_id"],int(time.time()),CREDENTIAL_CIPHER.encrypt(created["password"].encode()).decode()))
        c.execute("UPDATE users SET ptero_admin_id=?,ptero_role='root_ptero' WHERE id=?",(created["id"],u["id"])); c.commit(); c.close()
        return response({"message":"Root Admin Pterodactyl berhasil dibuat.","username":created["username"],"password":created["password"],"ptero_user_id":created["id"],"external_id":created["external_id"]})
    except Exception as e:
        code=getattr(e,"code","")
        if code=="USERNAME_ALREADY_EXISTS": return response(error="USERNAME_ALREADY_EXISTS",status=409)
        return response(error=str(e),status=400)


@app.get("/api/admin/all-servers")
@admin_required
def admin_all_servers():
    c=db(); rows=c.execute("SELECT s.*,u.username FROM servers s JOIN users u ON u.id=s.user_id ORDER BY s.id DESC LIMIT 500").fetchall(); c.close()
    return response({"servers":[dict(r) for r in rows]})


@app.post("/api/admin/servers/delete-all")
@admin_required
def admin_delete_all_servers():
    d=request.get_json(silent=True) or {}
    if str(d.get("confirm","")) != "DELETE ALL": return response(error="Konfirmasi wajib diketik persis: DELETE ALL",status=400)
    c=db(); rows=c.execute("SELECT id,ptero_id FROM servers ORDER BY id").fetchall(); deleted=[]; failed=[]
    for row in rows:
        try:
            ptero_request("DELETE",f"servers/{int(row['ptero_id'])}")
            c.execute("DELETE FROM servers WHERE id=?",(row["id"],))
            deleted.append(row["id"])
        except Exception as exc:
            failed.append({"id":row["id"],"error":str(exc)[:180]})
    c.commit(); c.close()
    return response({"deleted":len(deleted),"failed":failed,"remaining":len(failed)})


@app.get("/api/admin/stats")
@admin_required
def stats():
    c=db(); result={"users":c.execute("SELECT COUNT(*) FROM users WHERE web_role!='owner'").fetchone()[0],"servers":c.execute("SELECT COUNT(*) FROM servers").fetchone()[0],"vip":c.execute("SELECT COUNT(*) FROM users WHERE badge='vip'").fetchone()[0]}; c.close()
    return response(result)


@app.get("/api/admin/settings")
@admin_required
def admin_settings():
    keys=["panel_url","location_id","nest_id","egg_id","node_id","datacenter","docker_image","startup","environment","packages","registration"]
    return response({k:setting(k) for k in keys})


@app.post("/api/admin/settings")
@admin_required
def save_settings():
    d=request.get_json(silent=True) or {}; allowed=["panel_url","location_id","nest_id","egg_id","node_id","datacenter","docker_image","startup","environment","packages","registration"]
    try:
        if "packages" in d:
            parsed=json.loads(d["packages"])
            if not isinstance(parsed,dict) or not parsed: raise Exception("Packages harus berupa JSON object.")
            for key,p in parsed.items():
                if not re.fullmatch(r"[a-zA-Z0-9_-]{1,32}",key): raise Exception("ID paket tidak valid.")
                for field in ("memory","disk","cpu"):
                    n=int(p[field])
                    if n<0 or n>1048576: raise Exception("Limit paket tidak valid.")
        if "environment" in d and not isinstance(json.loads(d["environment"]),dict): raise Exception("Environment harus berupa JSON object.")
        if d.get("panel_url"):
            parsed=urlparse(d["panel_url"])
            if parsed.scheme!="https" or not parsed.netloc: raise Exception("Panel URL harus HTTPS.")
        for k,v in d.items():
            if k in allowed: set_setting(k,str(v))
        return response({"message":"Settings tersimpan."})
    except Exception as e: return response(error=str(e),status=400)


init_db()

PY

echo "[4/7] Creating frontend..."

cat > "$DIR/templates/index.html" <<'HTML'
<!doctype html>
<html lang="id" data-theme="dark">
<head>
<meta charset="utf-8">
<meta name="csrf-token" content="{{ csrf }}">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="theme-color" content="#0b1020">
<title>REN CLOUDS V4.2</title>
<link rel="preconnect" href="https://fonts.googleapis.com">
<link rel="preconnect" href="https://fonts.gstatic.com" crossorigin>
<link href="https://fonts.googleapis.com/css2?family=Inter:wght@400;500;600;700;800;900&display=swap" rel="stylesheet">
<style>
:root{--bg:#080d1b;--bg2:#101a32;--card:#121e39;--line:#26375f;--txt:#edf2ff;--muted:#91a2c9;--pri:#6685ff;--pri2:#965dff;--ok:#22c55e;--bad:#ef4444;--gold:#f7c948;--shadow:0 22px 65px #0005}
[data-theme=light]{--bg:#f3f6ff;--bg2:#fff;--card:#fff;--line:#dce4f5;--txt:#111a35;--muted:#627194;--shadow:0 18px 50px #24345a18}
[data-theme=neon]{--bg:#050811;--bg2:#0a1124;--card:#0c1730;--line:#00d9c0;--txt:#dffffb;--muted:#83d9d0;--pri:#00d9c0;--pri2:#bd4dff}
[data-theme=retro]{--bg:#1a1208;--bg2:#2a1e10;--card:#302416;--line:#795b32;--txt:#ffedc7;--muted:#c9a875;--pri:#ff9b3d;--pri2:#ffd166}
*{box-sizing:border-box}html,body{margin:0;min-height:100%;font-family:Inter,system-ui,sans-serif;background:radial-gradient(ellipse at 15% 0%,color-mix(in srgb,var(--pri) 17%,transparent),transparent 38%),linear-gradient(180deg,var(--bg),var(--bg2));color:var(--txt)}button,input,textarea,select{font:inherit}button{cursor:pointer}a{color:var(--pri)}
.topbar{height:70px;display:flex;align-items:center;gap:13px;padding:0 20px;border-bottom:1px solid var(--line);position:sticky;top:0;z-index:30;background:color-mix(in srgb,var(--bg) 86%,transparent);backdrop-filter:blur(18px)}
.hamb{width:42px;height:42px;border:1px solid var(--line);border-radius:13px;background:var(--card);color:var(--txt);font-size:19px}
.brand{font-weight:900;letter-spacing:.8px;font-size:19px;background:linear-gradient(100deg,var(--pri),var(--pri2));background-clip:text;-webkit-background-clip:text;color:transparent}.brand small{color:var(--muted);background:none;-webkit-text-fill-color:var(--muted);font-size:10px}
.spacer{flex:1}.flex{display:flex;align-items:center;gap:10px;flex-wrap:wrap}.top-actions{display:flex;align-items:center;gap:9px}
.btn{display:inline-flex;align-items:center;justify-content:center;gap:8px;padding:11px 15px;border:1px solid var(--line);border-radius:12px;background:var(--card);color:var(--txt);font-weight:750;transition:.2s}
.btn:hover{transform:translateY(-1px);border-color:var(--pri)}.btn.primary{background:linear-gradient(110deg,var(--pri),var(--pri2));border:0;color:#fff;box-shadow:0 8px 25px color-mix(in srgb,var(--pri) 25%,transparent)}.btn.danger{background:var(--bad);border:0;color:white}.btn.small{padding:8px 11px;font-size:12px}.btn.ghost{background:transparent}
.avatar{width:37px;height:37px;border-radius:50%;object-fit:cover;border:2px solid var(--line);background:var(--bg2)}
.badge{font-size:10px;padding:4px 8px;border-radius:99px;font-weight:850;letter-spacing:.5px;text-transform:uppercase;white-space:nowrap}.badge.free{background:#64748b30;color:#cbd5e1}.badge.vip{background:linear-gradient(90deg,#f7c948,#ffe9a8);color:#392800}.badge.owner_verified{background:#22c55e;color:#052e14}
.mail-btn{position:relative;width:42px;height:42px;border-radius:13px;border:1px solid var(--line);background:var(--card);color:var(--txt);font-size:18px}.mail-dot{position:absolute;right:-3px;top:-4px;background:#ef4444;color:white;border:2px solid var(--bg);border-radius:99px;min-width:18px;height:18px;font-size:10px;font-weight:800;display:grid;place-items:center;padding:0 4px}
.drawer{position:fixed;inset:0;display:none;z-index:60}.drawer.open{display:block}.mask{position:absolute;inset:0;background:#0009;backdrop-filter:blur(3px)}.panel{position:absolute;left:0;top:0;bottom:0;width:min(87vw,350px);padding:18px;background:var(--card);border-right:1px solid var(--line);display:flex;flex-direction:column;gap:7px;overflow:auto;animation:slide .22s ease}@keyframes slide{from{transform:translateX(-100%)}to{transform:none}}
.menu-item{display:flex;align-items:center;gap:12px;padding:12px 13px;border-radius:12px;color:var(--txt);text-decoration:none;font-size:13px;font-weight:650;cursor:pointer;border:1px solid transparent}.menu-item:hover{background:#ffffff0b;border-color:var(--line)}.admin-bottom-group{margin-top:auto;padding-top:12px;border-top:1px solid var(--line)}.menu-indicator{color:#ef4444;font-size:22px;line-height:8px;margin-left:auto}.menu-item.locked{opacity:.48;filter:grayscale(1);cursor:not-allowed}.chat-avatar{width:34px;height:34px;border-radius:50%;object-fit:cover;border:1px solid var(--line);vertical-align:middle;margin-right:7px}.like-pop{animation:likePop .28s ease}@keyframes likePop{50%{transform:scale(1.16)}}.menu-title{font-size:10px;letter-spacing:1.5px;color:var(--muted);margin:13px 7px 3px;text-transform:uppercase}.menu-sep{height:1px;background:var(--line);margin:6px 0}
main{max-width:1120px;margin:0 auto;padding:25px 18px 80px}.hide{display:none!important}.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(260px,1fr));gap:16px}.card{background:linear-gradient(145deg,color-mix(in srgb,var(--card) 97%,white 3%),var(--card));border:1px solid var(--line);border-radius:19px;padding:19px;box-shadow:var(--shadow)}.card h3{margin:0 0 8px;font-size:17px}.muted{color:var(--muted)}.smalltext{font-size:12px}.hero{position:relative;overflow:hidden;padding:clamp(25px,5vw,52px);border:1px solid var(--line);border-radius:25px;background:radial-gradient(circle at 85% 20%,color-mix(in srgb,var(--pri2) 35%,transparent),transparent 32%),linear-gradient(125deg,var(--card),var(--bg2));box-shadow:var(--shadow)}.hero:after{content:"";position:absolute;width:230px;height:230px;border:1px solid #ffffff12;border-radius:50%;right:-75px;bottom:-140px;box-shadow:0 0 0 25px #ffffff08,0 0 0 50px #ffffff05}.hero h1{font-size:clamp(30px,6vw,54px);line-height:1.05;margin:0 0 14px;letter-spacing:-2px}.gradient{background:linear-gradient(90deg,var(--pri),var(--pri2));background-clip:text;-webkit-background-clip:text;color:transparent}.hero p{max-width:620px;line-height:1.7;color:var(--muted)}.eyebrow{font-size:10px;letter-spacing:2px;font-weight:850;color:var(--pri);text-transform:uppercase;margin-bottom:14px}
.auth-wrap{min-height:calc(100vh - 70px);display:grid;grid-template-columns:1.05fr .95fr;gap:22px;align-items:center;max-width:1000px;margin:auto;padding:35px 10px}.auth-info{padding:25px}.auth-info h1{font-size:clamp(34px,5vw,54px);line-height:1.04;letter-spacing:-2px;margin:12px 0}.auth-info p{color:var(--muted);line-height:1.8;max-width:470px}.auth-card{padding:clamp(22px,4vw,34px);border-radius:24px;background:color-mix(in srgb,var(--card) 92%,transparent);border:1px solid var(--line);box-shadow:0 25px 80px #0006}.auth-card h2{margin:0 0 7px;font-size:25px}.auth-switch{display:flex;background:var(--bg2);padding:4px;border:1px solid var(--line);border-radius:13px;margin:20px 0}.auth-switch button{flex:1;border:0;background:transparent;color:var(--muted);padding:10px;border-radius:9px;font-weight:800}.auth-switch button.active{background:linear-gradient(100deg,var(--pri),var(--pri2));color:#fff}.field{margin:13px 0}.field label{display:block;color:var(--muted);font-size:11px;font-weight:750;margin-bottom:6px}.field input,.field textarea,.field select,input,textarea,select{width:100%;padding:12px 13px;border-radius:12px;border:1px solid var(--line);background:var(--bg2);color:var(--txt);outline:none}.field input:focus,input:focus,textarea:focus,select:focus{border-color:var(--pri);box-shadow:0 0 0 3px color-mix(in srgb,var(--pri) 15%,transparent)}.auth-submit{width:100%;margin-top:9px;padding:13px}.auth-foot{text-align:center;font-size:11px;color:var(--muted);margin-top:17px}.auth-points{display:grid;grid-template-columns:1fr 1fr;gap:10px;margin-top:28px}.point{border:1px solid var(--line);border-radius:13px;padding:13px;background:#ffffff06;font-size:12px}.point b{display:block;margin-bottom:5px}
.stats{display:grid;grid-template-columns:repeat(2,1fr);gap:12px;margin-top:18px}.stat{padding:15px;border:1px solid var(--line);border-radius:15px;background:#ffffff06}.stat strong{display:block;font-size:24px;margin:5px 0}.stat span{font-size:10px;color:var(--muted);letter-spacing:1px;font-weight:800}
.row{display:flex;gap:10px;flex-wrap:wrap;align-items:center}.chat-page{position:fixed!important;inset:72px 0 0!important;z-index:25!important;width:100vw;max-width:none!important;margin:0!important;padding:10px!important;background:var(--bg);overflow:hidden}.chat-shell{height:100%;max-width:1120px;margin:0 auto;display:flex;flex-direction:column;background:var(--card);border:1px solid var(--line);border-radius:16px;overflow:hidden}.chat-head{display:flex;align-items:center;justify-content:space-between;padding:12px 16px;border-bottom:1px solid var(--line)}.chat-head h3{margin:0 0 3px}.chat-live{font-size:10px;font-weight:900;letter-spacing:1px;color:#22c55e}.chat{display:flex;flex-direction:column;flex:1;min-height:0;overflow:hidden}.msgs{flex:1;min-height:0;overflow:auto;padding:14px;display:flex;flex-direction:column;gap:10px;background:var(--bg2)}.msg{max-width:88%;padding:10px 13px;border-radius:14px;background:var(--card);border:1px solid var(--line);font-size:13px;overflow-wrap:anywhere}.msg.gold-bubble{background:linear-gradient(135deg,#6d4b08,#c99420 48%,#ffe9a1 100%);border:1px solid #f7d978;color:#271900;box-shadow:0 5px 22px #d9a52e30}.msg.gold-bubble .who{color:#4b3300}.msg.gold-bubble .who .muted{color:#513900}.msg .who{font-size:10px;color:var(--muted);margin-bottom:5px;display:flex;gap:6px;align-items:center;flex-wrap:wrap}.send{display:flex;gap:8px;padding:10px;border-top:1px solid var(--line);background:var(--card);padding-bottom:max(10px,env(safe-area-inset-bottom))}.send input{margin:0}.gold-shop{border:1px solid #d9a52e;background:linear-gradient(135deg,#2b210d,#171827 60%,#4b3512)}.gold-preview{margin:12px 0;padding:14px;border-radius:14px;background:linear-gradient(110deg,#6d4b08,#e9bd4d,#fff0ae);color:#352300;font-weight:900;box-shadow:0 6px 20px #d9a52e25}.toast{position:fixed;bottom:20px;right:20px;z-index:100;padding:13px 17px;border-radius:13px;background:var(--card);border:1px solid var(--line);box-shadow:var(--shadow);opacity:0;transform:translateY(15px);transition:.2s;pointer-events:none;max-width:calc(100vw - 40px)}.toast.show{opacity:1;transform:none}.toast.ok{border-color:var(--ok)}.toast.bad{border-color:var(--bad)}
.tabs{display:flex;gap:7px;flex-wrap:wrap;margin:14px 0}.tab{padding:9px 13px;border-radius:10px;border:1px solid var(--line);background:var(--card);color:var(--txt);font-weight:750}.tab.active{background:linear-gradient(90deg,var(--pri),var(--pri2));color:white;border:0}.swatch{width:35px;height:35px;border-radius:10px;border:2px solid var(--line);cursor:pointer}.swatch.active{outline:3px solid var(--pri);outline-offset:2px}.qr{max-width:260px;width:100%;border-radius:14px;border:1px solid var(--line)}.avatar-lg{width:90px;height:90px}.notice{border:1px solid color-mix(in srgb,var(--pri) 50%,var(--line));background:color-mix(in srgb,var(--pri) 9%,transparent);padding:13px;border-radius:13px;color:var(--muted);font-size:12px;line-height:1.6}.mail-list{display:flex;flex-direction:column;gap:10px}.mail-item{padding:15px;border:1px solid var(--line);border-radius:14px;background:var(--bg2)}.mail-item.unread{border-color:var(--pri);background:color-mix(in srgb,var(--pri) 8%,var(--bg2))}.mail-item p{white-space:pre-wrap;line-height:1.6;margin:9px 0}.faq details{padding:15px 0;border-bottom:1px solid var(--line)}.faq summary{cursor:pointer;font-weight:750}.faq details p{color:var(--muted);font-size:13px;line-height:1.7}.section-title{margin:28px 0 12px}.footer{text-align:center;color:var(--muted);font-size:11px;padding:30px}.server-columns{display:grid;grid-template-columns:1fr 1fr;gap:18px;margin-top:18px;align-items:stretch}.server-column h3{margin:3px 2px 14px}.server-column>.server-scroll>.card{padding:18px;border-radius:16px}.server-column{box-shadow:inset 0 1px 0 #ffffff08}.server-column{min-width:0;border:1px solid var(--line);border-radius:15px;padding:13px;background:var(--bg2)}.server-scroll{height:430px;max-height:55vh;overflow-y:auto;overscroll-behavior:contain;display:flex;flex-direction:column;gap:12px;padding:2px 5px 4px 2px;scrollbar-width:thin;scrollbar-color:var(--pri) transparent}.server-scroll .card{margin:0}.public-stats{grid-template-columns:repeat(4,1fr)}
.account-meta-grid{display:grid;grid-template-columns:1fr 1fr;gap:14px;margin-top:15px;padding-top:14px;border-top:1px solid var(--line)}.account-meta-grid b{display:block;margin-top:5px;font-size:15px}.package-summary{padding:11px 13px;border:1px solid var(--line);border-radius:12px;background:color-mix(in srgb,var(--pri) 7%,var(--card));font-size:12px;color:var(--muted)}.live-dot{display:inline-block;width:7px;height:7px;border-radius:50%;background:#22c55e;box-shadow:0 0 12px #22c55e;margin-right:7px}.hero-tags{display:flex;gap:8px;flex-wrap:wrap;margin:18px 0 22px}.hero-tags span{font-size:10px;font-weight:750;color:var(--muted);padding:7px 10px;border:1px solid var(--line);border-radius:99px;background:#ffffff07}.feature-banner{display:flex;align-items:center;justify-content:space-between;gap:15px;padding:22px;margin:26px 0 28px;border:1px solid var(--line);border-radius:18px;background:linear-gradient(115deg,color-mix(in srgb,var(--pri) 13%,var(--card)),var(--card))}.feature-banner h2{margin:0 0 7px}.feature-banner p{margin:0;max-width:580px}.coming-pill{white-space:nowrap;border:1px solid color-mix(in srgb,var(--gold) 55%,var(--line));color:var(--gold);background:#f7c94812;border-radius:99px;padding:8px 12px;font-size:10px;font-weight:900;letter-spacing:.7px}.shop-product{transition:transform .18s,border-color .18s}.shop-product:hover{transform:translateY(-3px);border-color:var(--pri);box-shadow:0 14px 36px #0003}.admin-verified{display:inline-flex;align-items:center;gap:4px;padding:4px 8px;border-radius:99px;background:#2563eb;color:white;font-size:10px;font-weight:900;letter-spacing:.4px}.mail-item,.shop-product,.stat{transition:transform .2s ease,box-shadow .2s ease,border-color .2s ease}.mail-item:hover{transform:translateY(-1px);box-shadow:0 10px 26px #0002}
@media(max-width:760px){.server-columns{grid-template-columns:1fr;gap:14px}.server-scroll{height:300px;max-height:38vh}.auth-wrap{grid-template-columns:1fr;gap:8px;padding:18px 4px}.auth-info{padding:12px 8px 0}.auth-info h1{font-size:36px}.auth-info p{font-size:13px}.auth-points{display:none}.topbar{padding:0 12px}.brand{font-size:16px}.topbar .badge,.top-username{display:none}main{padding:17px 12px 70px}.grid{grid-template-columns:1fr}.server-columns{grid-template-columns:1fr}.server-scroll{height:310px;max-height:42vh}.public-stats{grid-template-columns:repeat(2,1fr)}.hero{padding:25px 20px}.top-actions{gap:6px}}
.card,.hero,.mail-item{animation:riseIn .42s ease both}@keyframes riseIn{from{opacity:0;transform:translateY(8px)}to{opacity:1;transform:translateY(0)}}.btn{transition:transform .18s ease,filter .18s ease}.btn:active{transform:scale(.97)}.admin-credential{box-shadow:0 12px 35px #d9a52e20}
.maintenance-full{position:fixed;inset:0;z-index:99999;background:linear-gradient(180deg,rgba(3,7,18,.78),rgba(3,7,18,.94)),url(https://files.catbox.moe/hv9641.jpg) center/cover no-repeat;display:flex;align-items:center;justify-content:center;padding:24px;text-align:center;color:#fff}.maintenance-card{max-width:520px;position:relative}.maintenance-card h1{font-size:clamp(32px,7vw,58px);margin:18px 0}.maintenance-card p{color:#b8c5df;line-height:1.7}.maintenance-loader{width:180px;height:4px;background:#26334f;border-radius:20px;margin:26px auto;overflow:hidden}.maintenance-loader:after{content:"";display:block;width:45%;height:100%;background:linear-gradient(90deg,#18d6cb,#9b7bff);animation:loadslide 1.4s ease-in-out infinite}@keyframes loadslide{from{transform:translateX(-110%)}to{transform:translateX(250%)}}.maintenance-orbit{width:74px;height:74px;border:1px solid #4f6caa;border-radius:50%;margin:auto;box-shadow:0 0 35px #5d70ff55;animation:orbit 4s linear infinite}@keyframes orbit{to{transform:rotate(360deg)}}.shop-product{padding:16px;border:1px solid var(--line);border-radius:16px;background:var(--card)}
@media(max-width:700px){.chat-page{inset:66px 0 0!important;padding:0!important}.chat-shell{border-radius:0;border-left:0;border-right:0}.msg{max-width:96%}.chat-head{padding:10px 13px}.send{padding:8px;padding-bottom:max(8px,env(safe-area-inset-bottom))}}
</style>
</head>
<body>
<header class="topbar">
 <button class="hamb" id="hambBtn" aria-label="Buka menu">☰</button>
 <div class="brand">REN CLOUDS <small>V4.4</small></div><div class="spacer"></div>
 <div id="topRight" class="top-actions"></div>
</header>
<div class="drawer" id="drawer"><div class="mask" data-close></div><nav class="panel">
 <div class="flex" style="justify-content:space-between"><b>Navigation</b><button class="btn small" data-close>Tutup</button></div><div class="menu-sep"></div>
 <div class="menu-title">Workspace</div>
 <a class="menu-item" data-nav="dashboard">▦ Dashboard</a><a class="menu-item" data-nav="profile">◉ Profil & Avatar</a><a class="menu-item" data-nav="setting">⚙ Pengaturan</a><a class="menu-item" data-nav="device">▣ Password Perangkat</a>
 <div class="menu-title">Membership</div><a class="menu-item" data-nav="vip">◇ Upgrade VIP — <span id="vipMenuPrice">Rp 1.000</span></a><a class="menu-item" data-nav="mypayments">▤ Riwayat Pembayaran</a><a class="menu-item hide" data-nav="pteroRoot" id="vipRootMenu">♜ Admin Pterodactyl</a><a class="menu-item" data-nav="servers">▣ My Server</a><a class="menu-item" data-nav="createServer">＋ Create Server</a><a class="menu-item" data-nav="shop">◈ Shop & Themes</a><a class="menu-item" data-nav="ewallet">▤ E-Wallet Top Up</a><a class="menu-item" data-nav="transactions">◷ Riwayat Transaksi</a>
 <div class="menu-title">Community</div><a class="menu-item" data-nav="chat">◎ Global Chat</a><a class="menu-item" href="https://t.me/renclzaz" target="_blank" rel="noopener">↗ Bantuan Telegram</a>
 <div class="menu-sep" id="adminSep" style="display:none"></div><div class="menu-title" id="adminTitle" style="display:none">Admin Console</div>
 <div class="admin-bottom-group"><div class="menu-title">Admin Console</div><a class="menu-item hide" data-nav="adminManagement" data-role="admin">▣ Admin Management</a><a class="menu-item hide" data-nav="adminShop" data-role="admin">◈ Shop & Saldo</a><a class="menu-item hide" data-nav="adminEwallet" data-role="admin">▤ Pesanan E-Wallet <span class="menu-indicator">•</span></a><a class="menu-item hide" data-nav="adminConfig" data-role="admin">⚙ General & QRIS Config <span class="menu-indicator">•</span></a><a class="menu-item hide" data-nav="adminPayments" data-role="admin">▤ Approval Pembayaran <span class="menu-indicator">•</span></a><a class="menu-item hide" data-nav="adminBroadcast" data-role="admin">✉ Broadcast Mail</a><a class="menu-item hide" data-nav="adminMaintenance" data-role="admin">⚠ Maintenance Mode</a></div>
 <div class="menu-sep"></div><a class="menu-item" id="logoutBtn">↪ Logout</a><div class="muted smalltext" style="margin-top:auto">© REN CLOUDS</div>
</nav></div>
<main id="app">
<section data-view="login" class="hide">
 <div class="auth-wrap">
  <div class="auth-info"><div class="eyebrow">CLOUD PLATFORM • MEMBER AREA</div><h1>Build your<br><span class="gradient">digital space.</span></h1><p>Selamat datang di REN CLOUDS. Masuk ke workspace untuk mengakses tools, komunitas, membership, dan pengaturan akun dalam satu tempat.</p>
   <div class="auth-points"><div class="point"><b>Secure workspace</b><span class="muted">Akses akun pribadi</span></div><div class="point"><b>Member community</b><span class="muted">Terhubung dengan komunitas</span></div><div class="point"><b>VIP membership</b><span class="muted">Benefit khusus member</span></div><div class="point"><b>Responsive UI</b><span class="muted">Nyaman di HP & desktop</span></div></div>
  </div>
  <div class="auth-card"><div class="eyebrow">WELCOME BACK</div><h2>Login ke akun</h2><p class="muted smalltext">Masukkan username atau email dan password kamu.</p>
   <div class="auth-switch"><button class="active" data-auth="login">Login</button><button data-auth="register">Register</button></div>
   <div class="field"><label>USERNAME / EMAIL</label><input id="li_user" placeholder="Masukkan username atau email" autocomplete="username"></div>
   <div class="field"><label>PASSWORD</label><input id="li_pass" type="password" placeholder="Masukkan password" autocomplete="current-password"></div>
   <button class="btn primary auth-submit" id="li_btn">Masuk ke Dashboard →</button>
   <div class="auth-foot"><a href="#" id="forgotPassword">Lupa password?</a></div>
   <div class="auth-foot">Belum punya akun? <a href="#" data-auth="register">Buat akun baru</a></div>
  </div>
 </div>
</section>
<section data-view="register" class="hide">
 <div class="auth-wrap">
  <div class="auth-info"><div class="eyebrow">JOIN THE COMMUNITY</div><h1>Start your<br><span class="gradient">journey here.</span></h1><p>Buat akun REN CLOUDS untuk mulai menggunakan area member. Akun baru mendapatkan status FREE dan dapat mengajukan upgrade VIP.</p><div class="notice">Gunakan username yang mudah diingat. Simpan password dengan aman dan jangan bagikan kepada siapa pun.</div></div>
  <div class="auth-card"><div class="eyebrow">CREATE ACCOUNT</div><h2>Buat akun baru</h2><p class="muted smalltext">Lengkapi informasi berikut untuk mendaftar.</p>
   <div class="auth-switch"><button data-auth="login">Login</button><button class="active" data-auth="register">Register</button></div>
   <div class="field"><label>USERNAME</label><input id="rg_user" placeholder="Username (3–32 karakter)" autocomplete="username"></div>
   <div class="field"><label>EMAIL <span class="muted">(OPSIONAL)</span></label><input id="rg_email" type="email" placeholder="nama@email.com" autocomplete="email"></div>
   <div class="field"><label>PASSWORD</label><input id="rg_pass" type="password" placeholder="Minimal 3 karakter" autocomplete="new-password"></div>
   <button class="btn primary auth-submit" id="rg_btn">Daftar Sekarang →</button><div class="auth-foot">Sudah punya akun? <a href="#" data-auth="login">Login di sini</a></div>
  </div>
 </div>
</section>
<section data-view="landing">
 <div class="hero"><div class="eyebrow"><span class="live-dot"></span> REN CLOUDS • CLOUD MEMBER PLATFORM</div><h1>Build your<br><span class="gradient">own cloud space.</span></h1><p>Satu workspace modern untuk mengelola akun, server Pterodactyl, membership, komunitas, dan layanan digital REN CLOUDS.</p><div class="hero-tags"><span>Secure workspace</span><span>Server management</span><span>Member rewards</span></div><div class="row"><button class="btn primary" data-auth="register">Buat Akun Gratis</button><button class="btn" data-auth="login">Login Member</button></div><div class="stats public-stats"><div class="stat"><span>MEMBERS</span><strong id="publicUsers">—</strong></div><div class="stat"><span>SERVERS</span><strong id="publicServers">—</strong></div><div class="stat"><span>VIP MEMBERS</span><strong id="publicVip">—</strong></div><div class="stat"><span>PLATFORM</span><strong>ONLINE</strong></div></div></div>
 <div class="feature-banner section-title"><div><div class="eyebrow">COMING SOON</div><h2>REN CLOUDS PPOB</h2><p class="muted smalltext">Top up dan pembayaran digital dalam satu tempat. Fitur PPOB sedang dipersiapkan.</p></div><span class="coming-pill">SEGERA DATANG</span></div><div class="eyebrow section-title">EXPLORE PLATFORM</div><div class="grid section-title"><div class="card"><h3>01 · Create account</h3><p class="muted smalltext">Register for a free REN CLOUDS account and open your member dashboard.</p></div><div class="card"><h3>02 · Choose service</h3><p class="muted smalltext">Choose a server package or explore membership features.</p></div><div class="card"><h3>03 · Upgrade when ready</h3><p class="muted smalltext">Pay via QRIS and upload proof. VIP is activated after admin verification.</p></div></div><div class="grid section-title"><div class="card"><h3>Member Workspace</h3><p class="muted smalltext">Kelola profil, notifikasi, tema, dan komunitas dari satu dashboard.</p></div><div class="card"><h3>VIP Membership</h3><p class="muted smalltext">Akses fitur khusus setelah pembayaran diverifikasi Admin.</p></div><div class="card"><h3>Pterodactyl Tools</h3><p class="muted smalltext">Kelola layanan server dan fitur Root Admin VIP sesuai kelayakan akun.</p></div></div>
 <div class="card faq section-title"><h3>FAQ</h3><details open><summary>Bagaimana cara bergabung?</summary><p>Pilih Buat Akun Gratis, daftarkan username dan password, lalu login.</p></details><details><summary>Bagaimana cara mendapatkan VIP?</summary><p>Pilih Upgrade VIP setelah login, ikuti instruksi QRIS, lalu unggah bukti pembayaran.</p></details><details><summary>Apakah Root Admin tersedia untuk semua member?</summary><p>Tidak. Fitur Root Admin Pterodactyl hanya tersedia bagi member VIP terverifikasi dan mengikuti aturan platform.</p></details><details><summary>Di mana melihat pengumuman?</summary><p>Pengumuman resmi tersedia di dashboard dan menu Inbox.</p></details></div>
</section>
<section data-view="dashboard" class="hide">
 <div id="maintenanceBanner" class="notice" style="display:none;margin-bottom:14px"><b>MAINTENANCE NOTICE</b><div id="maintenanceText"></div></div>
 <div class="hero"><div class="eyebrow">MEMBER WORKSPACE</div><h1>Welcome back,<br><span class="gradient" id="welcomeName">Member</span></h1><p>Semua kebutuhan akun dan komunitas REN CLOUDS tersedia dari dashboard ini.</p><div class="row"><button class="btn primary" data-nav="profile">Kelola Profil</button><button class="btn" data-nav="vip">Lihat VIP Membership</button></div></div>
 <div class="grid" style="margin-top:16px">
  <div class="card"><h3>Account Overview</h3><div class="flex" style="margin-top:14px"><img id="dashAvatar" class="avatar avatar-lg" alt=""><div><b id="dashName">User</b><div id="dashBadge" style="margin-top:6px"></div><div class="muted smalltext" id="dashRole" style="margin-top:7px"></div></div></div><hr style="border:0;border-top:1px solid var(--line);margin:16px 0"><div class="account-meta-grid"><div><div class="muted smalltext">Support Level</div><b id="dashSupport">FREE</b></div><div><div class="muted smalltext">Balance</div><b id="dashBalance">Rp 0</b></div></div></div>
  <div class="card"><h3>VIP Membership</h3><p class="muted smalltext">Upgrade membership melalui QRIS. Badge VIP aktif setelah pembayaran diverifikasi admin.</p><h2 class="gradient" id="vipPriceDashboard">Rp 1.000</h2><button class="btn primary" data-nav="vip">Upgrade Membership</button></div>
  <div class="card"><h3>Global Community</h3><p class="muted smalltext">Bergabung dalam percakapan bersama pengguna REN CLOUDS.</p><button class="btn" data-nav="chat">Buka Global Chat</button></div>
 </div>
 <div class="card" style="margin-top:16px"><div class="flex" style="justify-content:space-between"><div><h3 style="margin:0">Mail & Announcements</h3><p class="muted smalltext">Pengumuman resmi dari Admin akan muncul di sini.</p></div><button class="btn small primary" data-nav="inbox">Buka Mail <span id="dashMailCount"></span></button></div><div id="dashLatestMail" class="muted smalltext" style="margin-top:12px">Belum ada pengumuman baru.</div></div>
</section>
<section data-view="inbox" class="hide"><div class="card"><div class="flex" style="justify-content:space-between"><div><h3>Inbox / Mail</h3><p class="muted smalltext">Pesan dan broadcast resmi dari Admin REN CLOUDS.</p></div><button class="btn small" id="mailRefresh">Refresh</button></div><div id="mailList" class="mail-list" style="margin-top:15px">Memuat pesan...</div></div></section>
<section data-view="profile" class="hide"><div class="card"><h3>Profil & Avatar</h3><div class="notice" id="profilePublicStats" style="margin:10px 0">🪪 ID: memuat · ♥ 0 likes</div><div class="flex"><img id="profAvatar" class="avatar avatar-lg" alt=""><div style="flex:1;min-width:200px"><input type="file" id="avatarFile" accept="image/*"><div class="muted smalltext">Maks 20MB • PNG/JPG/WEBP/GIF</div><button class="btn primary small" id="avatarUp" style="margin-top:8px">Upload Avatar</button></div></div><hr style="border:0;border-top:1px solid var(--line);margin:18px 0"><label class="muted smalltext">Bio</label><textarea id="profBio" rows="3" placeholder="Tentang kamu..."></textarea><button class="btn small" id="bioSave">Simpan Bio</button><hr style="border:0;border-top:1px solid var(--line);margin:18px 0"><div class="eyebrow">ACCOUNT SECURITY</div><h3>Connect to Telegram</h3><p class="muted smalltext">Hubungkan Telegram untuk konfirmasi login dari perangkat baru dan pemulihan password.</p><label class="muted smalltext">Telegram ID numerik</label><input id="telegramIdInput" inputmode="numeric" placeholder="Contoh: 123455689"><button class="btn primary" id="telegramConnect" style="margin-top:9px">Connect to Telegram</button><div id="telegramLinkStatus" class="notice" style="margin-top:12px">Memeriksa status Telegram...</div><div class="notice" style="margin-top:10px">Jangan bagikan kode verifikasi kepada siapa pun. REN CLOUDS Admin tidak akan meminta kode login kamu.</div></div></section>
<section data-view="setting" class="hide"><div class="card"><h3>Settings → General</h3><p class="muted smalltext">Atur bahasa dan tema tampilan website.</p><label class="muted smalltext">Language / Bahasa</label><select id="languageSelect" style="max-width:260px"><option value="id">Bahasa Indonesia</option><option value="en">English</option></select><div class="flex" style="gap:13px;margin:17px 0"><div class="swatch" data-theme="auto" style="background:linear-gradient(90deg,#fff,#000)"></div><div class="swatch" data-theme="dark" style="background:#0b1020"></div><div class="swatch" data-theme="light" style="background:#f5f7ff"></div><div class="swatch" data-theme="neon" style="background:#00ffe1"></div><div class="swatch" data-theme="retro" style="background:#ff9b3d"></div></div><div class="muted smalltext" id="themeNow"></div></div></section>
<section data-view="device" class="hide"><div class="card"><h3>Password Perangkat</h3><p class="muted smalltext">Atur password khusus untuk perangkat ini.</p><input id="devPass" type="password" placeholder="Password perangkat (min 8)"><button class="btn primary" id="devSave">Simpan Password</button><div class="muted smalltext" id="devType" style="margin-top:8px"></div></div></section>
<section data-view="vip" class="hide"><div class="grid"><div class="card"><h3>Upgrade VIP — <span id="vipPriceLabel">Rp 1.000</span></h3><p class="muted smalltext">Scan QRIS lalu upload bukti transfer. Admin akan memeriksa pembayaran.</p><img id="qrisImg" class="qr" style="margin-top:10px;display:none" alt="QRIS"><div id="qrisEmpty" class="muted smalltext">QRIS belum diset admin.</div></div><div class="card"><h3>Upload Bukti Transfer</h3><input type="file" id="proofFile" accept="image/*,application/pdf"><div class="muted smalltext">Maks 10MB</div><button class="btn primary" id="proofUp" style="margin-top:10px">Kirim Bukti</button><div class="notice" style="margin-top:15px">VIP Membership benefits: verified VIP badge, access to VIP-exclusive features, and Pterodactyl Root Admin creation eligibility. Root Admin creation is enabled only after payment is verified and approved by Admin.</div></div><div class="card"><h3>Redeem Code</h3><p class="muted smalltext">Punya kode VIP dari Admin? Masukkan kode untuk mengaktifkan membership.</p><input id="redeemInput" maxlength="40" placeholder="REN-VIP-XXXX"><button class="btn primary" id="redeemBtn">Activate VIP</button></div></div></section>
<section data-view="mypayments" class="hide"><div class="card"><h3>Riwayat Pembayaran</h3><div id="payList" class="muted">Belum ada.</div></div></section>
<section data-view="servers" class="hide"><div class="card"><div class="eyebrow">PTERODACTYL WORKSPACE</div><h2 style="margin:5px 0">My Server</h2><p class="muted smalltext">Kelola server dan lihat detail panel kamu di sini.</p><button class="btn primary" data-nav="createServer">＋ Create Server</button><div id="serverList" class="server-scroll mail-list" style="margin-top:16px">Memuat server...</div><div class="card" style="margin-top:16px"><h3>Panel Login Details</h3><div id="panelLoginDetails" class="notice">Belum ada akun panel.</div></div></div></section>
<section data-view="createServer" class="hide"><div class="card" style="max-width:680px;margin:auto"><div class="eyebrow">NEW SERVER</div><h2>Create your server</h2><p class="muted smalltext">Pilih username untuk akun Pterodactyl kamu. Akun panel dibuat otomatis saat server pertama berhasil dibuat.</p><label class="muted smalltext" for="packageSelect">Pilih paket server</label><select id="packageSelect" style="margin:8px 0 10px"><option value="">Memuat paket...</option></select><div id="selectedPackage" class="package-summary" style="margin:8px 0 14px">Pilih paket untuk melihat spesifikasi.</div><div class="notice" style="margin:12px 0">Allocation IP dan port dipilih otomatis secara acak dari seluruh allocation kosong.</div><label class="muted smalltext">Panel username</label><input id="serverUsername" maxlength="24" placeholder="contoh: rendzz_user" autocomplete="username"><p class="muted smalltext">3–24 karakter, huruf kecil, angka, dan underscore.</p><div class="flex"><button class="btn" data-nav="servers">Cancel</button><button class="btn primary" id="serverCreateConfirm">Create Server</button></div><div id="createServerResult" class="notice" style="display:none;margin-top:14px;overflow-wrap:anywhere"></div></div></section>
<section data-view="pteroRoot" class="hide"><div class="card"><div class="eyebrow">VIP EXCLUSIVE</div><h3>Root Admin Pterodactyl</h3><p class="muted smalltext">Fitur ini hanya aktif untuk akun VIP yang sudah diverifikasi Admin. Akun yang dibuat memiliki akses Root Admin penuh ke panel Pterodactyl. Gunakan hanya pada panel milik sendiri dan simpan password dengan aman.</p><label class="muted smalltext">Username</label><div class="row"><input id="rootAdminUsername" maxlength="24" placeholder="contoh: renzzadmin" style="flex:1;min-width:180px"><button class="btn primary" id="rootAdminCreate">Create</button></div><pre id="rootAdminResult" class="notice" style="white-space:pre-wrap;overflow-wrap:anywhere;display:none;margin-top:14px"></pre></div></section>
<section data-view="chat" class="hide chat-page"><div class="chat-shell"><div class="chat-head"><div><h3>Global Public Chat</h3><span class="muted smalltext">Percakapan komunitas REN CLOUDS</span></div><span class="chat-live">LIVE CHAT</span></div><div class="chat"><div class="msgs" id="chatMsgs"></div><div class="send"><input id="chatInput" maxlength="500" placeholder="Tulis pesan (maks 500 karakter)"><button class="btn primary" id="chatSend">Kirim</button></div></div></div></section>
<section data-view="admin" class="hide"><div class="card"><h3>Admin Management</h3><p class="muted smalltext">Admin website REN CLOUDS terpisah dari admin/root Pterodactyl.</p><div id="adminOverview" class="stats" style="margin:12px 0">Loading admin overview...</div><div class="grid"><button class="btn" data-nav="adminConfig">General & QRIS</button><button class="btn" data-nav="adminPayments">Approval Pembayaran <span id="adminPayAlert" style="display:none;background:#ef4444;color:white;border-radius:99px;padding:2px 7px">!</span></button><button class="btn" data-nav="adminUsers">Users & Role</button><button class="btn primary" data-nav="adminBroadcast">Broadcast Mail</button><button class="btn" data-nav="adminRedeem">Redeem Codes</button><button class="btn" data-nav="adminMaintenance">Maintenance</button><button class="btn" data-nav="adminServers">Server Control</button></div></div></section>
<section data-view="adminRedeem" class="hide"><div class="card"><h3>Redeem Code Manager</h3><p class="muted smalltext">Setiap kode dapat digunakan maksimal 100 orang. Status penggunaan ditampilkan di bawah.</p><label class="muted smalltext">Kode Redeem</label><input id="redeemCodeNew" maxlength="40" placeholder="REN-VIP-2026"><label class="muted smalltext">Batas pengguna (maks 100)</label><input id="redeemMaxNew" type="number" min="1" max="100" value="100"><button class="btn primary" id="redeemCreate">Create Redeem Code</button><div id="redeemAdminList" style="margin-top:16px">Memuat...</div></div></section>
<section data-view="adminManagement" class="hide"><div class="card"><div class="eyebrow">ADMIN DIRECTORY</div><h2>Admin Management</h2><p class="muted smalltext">Daftar seluruh akun Owner dan Web Admin. Badge Verified diberikan otomatis berdasarkan role admin.</p><div id="adminDirectory" class="mail-list">Memuat data admin...</div><details style="margin-top:18px"><summary style="cursor:pointer;font-weight:800">Member & Role Management</summary><div id="admUsers" class="mail-list" style="margin-top:12px">Memuat member...</div></details><details style="margin-top:18px"><summary style="cursor:pointer;font-weight:800">Server Management</summary><p class="muted smalltext">Kelola seluruh server yang tercatat pada REN CLOUDS dan Pterodactyl.</p><button class="btn danger small" id="deleteAllServers" style="margin:8px 0">Delete All Server</button><div id="adminServerList" class="mail-list" style="margin-top:10px">Memuat server...</div></details></div></section>
<section data-view="adminServers" class="hide"><div class="card"><h3>Server Management</h3><button class="btn danger small" id="deleteAllServers">Delete All Server</button><div id="adminServerList">Memuat server...</div></div></section>
<section data-view="adminConfig" class="hide"><div class="card"><h3>General & QRIS Config</h3><label class="muted smalltext">Site name</label><input id="cfgSite"><label class="muted smalltext">QRIS Image URL (HTTPS)</label><input id="cfgQris" placeholder="https://.../qris.png"><label class="muted smalltext">VIP Price (Rp)</label><input id="cfgVip" type="number" value="1000"><label class="muted smalltext">Chat enabled (1/0)</label><input id="cfgChat" value="1"><label class="muted smalltext">Default Theme</label><select id="cfgTheme"><option>dark</option><option>light</option><option>neon</option><option>retro</option><option>auto</option></select><button class="btn primary" id="cfgSave" style="margin-top:10px">Simpan Config</button><hr style="border:0;border-top:1px solid var(--line);margin:18px 0"><h3>Admin Profile Boost</h3><p class="muted smalltext">Boost profil user atau profil Admin sendiri. Maksimal 1.000.000 boost per sekali proses.</p><div class="row"><input id="adminLikeUserId" inputmode="numeric" placeholder="User ID"><input id="adminLikeAmount" inputmode="numeric" value="1" placeholder="Jumlah boost"><button class="btn primary" id="adminLikeAdd">Boost Profil</button></div><div class="muted smalltext">Shop Like: Rp100 untuk setiap 1 like.</div><hr style="border:0;border-top:1px solid var(--line);margin:20px 0"><h3>Pterodactyl API Configuration</h3><p class="muted smalltext">Gunakan Application API key (ptla_...). Key hanya disimpan di server dan tidak ditampilkan kembali.</p><label class="muted smalltext">Panel URL (HTTPS)</label><input id="cfgPanelUrl" placeholder="https://panel.domain.com"><label class="muted smalltext">Application API Key (ptla_...)</label><input id="cfgPtero" type="password" placeholder="ptla_..."><div class="grid" style="margin-top:10px"><div><label class="muted smalltext">Location ID</label><input id="cfgLoc" value="1"></div><div><label class="muted smalltext">Nest ID</label><input id="cfgNest" value="5"></div><div><label class="muted smalltext">Egg ID</label><input id="cfgEgg" value="15"></div><div><label class="muted smalltext">Node ID</label><input id="cfgNode" placeholder="ID Node"></div><div><label class="muted smalltext">Datacenter</label><input id="cfgDc" placeholder="Opsional"></div></div><button class="btn" id="cfgPteroSave" style="margin-top:12px">Simpan Pterodactyl Config</button><hr style="border:0;border-top:1px solid var(--line);margin:20px 0"><div class="eyebrow">PRIVATE ADMIN INTEGRATION</div><h3>Telegram Bot Configuration</h3><p class="muted smalltext">Hanya Owner/Admin yang dapat mengatur bot. Token dienkripsi di server dan tidak pernah dikirim kembali ke browser.</p><label class="muted smalltext">Bot Token dari BotFather</label><input id="tgBotToken" type="password" autocomplete="off" placeholder="Masukkan token bot (tidak ditampilkan kembali)"><label class="muted smalltext">Bot Username (tanpa @, opsional)</label><input id="tgBotUsername" placeholder="RenCloudsBot"><button class="btn primary" id="tgConfigSave" style="margin-top:12px">Simpan & Hubungkan Webhook</button><div id="tgAdminStatus" class="notice" style="margin-top:10px">Status bot: memeriksa...</div></div></section>
<section data-view="adminMaintenance" class="hide"><div class="card"><div class="eyebrow">USER DASHBOARD NOTICE</div><h3>Maintenance Mode</h3><p class="muted smalltext">Pengumuman ini hanya tampil di dashboard member. Dashboard Owner/Admin tetap dapat digunakan.</p><label class="muted smalltext">Status</label><select id="maintenanceEnabled"><option value="0">Nonaktif</option><option value="1">Aktif</option></select><label class="muted smalltext">Pesan maintenance</label><textarea id="maintenanceMessage" rows="4" maxlength="500" placeholder="Contoh: Kami sedang melakukan pemeliharaan sistem."></textarea><button class="btn primary" id="maintenanceSave">Simpan Maintenance</button></div></section>
<section data-view="adminPayments" class="hide"><div class="card"><h3>Approval Pembayaran</h3><div id="admPayList" class="muted">Memuat...</div></div></section>
<section data-view="adminUsers" class="hide"><div class="card"><h3>Users & Role</h3><div id="admUsers" class="muted">Memuat...</div></div></section>
<section data-view="adminBroadcast" class="hide"><div class="card"><div class="eyebrow">ADMIN COMMUNICATION</div><h3>Broadcast Mail</h3><p class="muted smalltext">Kirim pengumuman ke inbox seluruh user. Pastikan isi pesan sudah benar sebelum dikirim.</p><label class="muted smalltext">Judul pesan</label><input id="bcTitle" maxlength="120" placeholder="Contoh: Maintenance REN CLOUDS"><label class="muted smalltext">Isi broadcast</label><textarea id="bcMessage" rows="6" maxlength="5000" placeholder="Tulis pengumuman untuk semua user..."></textarea><div class="flex" style="justify-content:space-between"><span class="muted smalltext">Maksimum 5.000 karakter</span><button class="btn primary" id="broadcastSend">Kirim Broadcast</button></div><div class="notice" style="margin-top:15px">Pesan tersimpan di database dan masuk ke inbox seluruh akun member.</div><hr style="border:0;border-top:1px solid var(--line);margin:20px 0"><h3>Riwayat Broadcast</h3><div id="broadcastHistory" class="muted smalltext">Memuat riwayat...</div></div></section>
<section data-view="ewallet" class="hide"><div class="grid"><div class="card"><div class="eyebrow">DIGITAL WALLET</div><h2>E-Wallet Top Up</h2><p class="muted smalltext">Minimum Rp1.000. Empat pesanan pertama tanpa biaya layanan; setelah kuota habis biaya Rp150 per pesanan.</p><div id="ewalletQuota" class="notice">Memuat kuota...</div><label class="muted smalltext">Pilih e-wallet</label><select id="ewProvider"><option value="dana">DANA</option><option value="ovo">OVO</option><option value="gopay">GoPay</option><option value="shopeepay">ShopeePay</option></select><label class="muted smalltext">Nomor tujuan</label><input id="ewNumber" inputmode="tel" placeholder="08xxxxxxxxxx"><label class="muted smalltext">Nominal top up</label><input id="ewDenom" inputmode="numeric" value="1.000" placeholder="Minimal 1.000" autocomplete="off"><p class="muted smalltext">Bisa ketik 1.000 atau 1000. Nominal minimum Rp1.000, maksimum Rp10.000.000.</p><div id="ewTotal" class="notice" style="margin:12px 0">Total: Rp1.000</div><button class="btn primary" id="ewSubmit">Buat Pesanan</button><p class="muted smalltext">Pesanan masuk antrean Admin hingga provider PPOB otomatis dikonfigurasi. Jangan menganggap saldo e-wallet bertambah sebelum status selesai.</p></div><div class="card"><h3>Order & Transaction Status</h3><div id="ewRecent" class="mail-list">Belum ada pesanan.</div></div></div></section>
<section data-view="transactions" class="hide"><div class="card"><div class="eyebrow">ACCOUNT LEDGER</div><h2>Riwayat Transaksi</h2><div id="transactionList" class="mail-list">Memuat riwayat...</div></div></section>
<section data-view="shop" class="hide"><div class="card"><div class="eyebrow">MEMBER STORE</div><h2>Theme Shop</h2><p>Saldo virtual: <b id="shopBalance">Rp 0</b></p><div class="notice" style="margin:12px 0">Dark Theme adalah tema default gratis. Tema Neon, Light, dan Retro tersedia di shop.</div><div id="shopItems" class="grid">Memuat produk...</div><hr style="border:0;border-top:1px solid var(--line);margin:20px 0"><div class="shop-product gold-shop"><div class="eyebrow">CHAT EXCLUSIVE</div><h3>Bubble Chat Emas Promax</h3><p class="muted smalltext">Tampilan bubble emas mewah untuk pesan kamu di Public Chat. Aktif permanen setelah dibeli.</p><div class="gold-preview">REN CLOUDS · Gold Promax</div><b>Rp 2.300</b><div id="goldBubbleStatus" class="muted smalltext">Memeriksa status...</div><button class="btn primary" id="goldBubbleBuy">Beli Bubble Emas</button></div><hr style="border:0;border-top:1px solid var(--line);margin:20px 0"><div class="card"><div class="eyebrow">PROFILE BOOST</div><h3>Order Like Profil</h3><p class="muted smalltext">Rp100 per like. Pilih ID profil dan jumlah like yang ingin dibeli.</p><div class="row"><input id="likeTargetId" inputmode="numeric" placeholder="ID profil tujuan"><input id="likeOrderQty" inputmode="numeric" value="1" placeholder="Jumlah boost"></div><div id="likeOrderTotal" class="notice">Total: Rp100</div><button class="btn primary" id="likeOrderBuy">Beli Like</button></div></div></section>
<section data-view="adminShop" class="hide"><div class="card"><div class="eyebrow">ADMIN PRO</div><h2>Shop & Virtual Balance</h2><p>Nominal yang diberikan berlaku per akun. Pilih ID user atau ketik all.</p><div class="row"><input id="creditTarget" placeholder="User ID / all"><input id="creditAmount" inputmode="numeric" placeholder="Nominal per user (1.000 / 1000)"><button class="btn primary" id="creditSend">Add Balance</button></div><hr><h3>Kurangi Saldo User</h3><p class="muted smalltext">Masukkan User ID dan nominal. Pengurangan tidak dapat membuat saldo minus dan tercatat di riwayat transaksi.</p><div class="row"><input id="debitTarget" inputmode="numeric" placeholder="User ID"><input id="debitAmount" inputmode="numeric" placeholder="Nominal pengurangan"><button class="btn danger" id="debitSend">Kurangi Saldo</button></div><hr><h3>Tambah produk theme</h3><input id="shopName" placeholder="Nama theme"><input id="shopDesc" placeholder="Deskripsi"><input id="shopTheme" placeholder="theme key: midnight"><input id="shopPrice" inputmode="numeric" value="1.000"><button class="btn primary" id="shopAdd">Tambah Produk</button><div class="notice" style="margin-top:12px">Produk Likes tersedia otomatis di Shop member: Rp100 / 1 like.</div></div></section>
<section data-view="adminEwallet" class="hide"><div class="card"><div class="eyebrow">PAYMENT OPERATIONS</div><h2>Pesanan E-Wallet</h2><p class="muted smalltext">Antrean transaksi e-wallet terpisah dari Shop dan pengaturan saldo.</p><div id="adminEwalletOrders" class="mail-list">Memuat pesanan...</div></div></section>
<div id="maintenanceFull" class="maintenance-full" style="display:none"><div class="maintenance-card"><div class="maintenance-orbit"></div><div class="eyebrow">REN CLOUDS • SYSTEM MAINTENANCE</div><h1>We’ll be right back</h1><p id="maintenanceFullText">Layanan sedang dalam pemeliharaan. Silakan tunggu.</p><div class="maintenance-loader"></div><small>Halaman akan terbuka kembali setelah maintenance selesai.</small></div></div>
<section data-view="faq" class="hide"><div class="card faq"><h3>Frequently Asked Questions</h3><details open><summary>Bagaimana cara membuat akun?</summary><p>Pilih Register pada halaman login, isi username dan password, lalu masuk menggunakan akun tersebut.</p></details><details><summary>Bagaimana cara mendapatkan VIP?</summary><p>Buka menu Upgrade VIP, ikuti instruksi pembayaran, lalu unggah bukti transfer untuk ditinjau Admin.</p></details><details><summary>Kapan badge VIP aktif?</summary><p>Badge VIP aktif setelah pembayaran diverifikasi dan disetujui Admin.</p></details><details><summary>Bagaimana menghubungi Admin?</summary><p>Gunakan menu Bantuan Telegram atau fitur Mail untuk membaca pengumuman resmi.</p></details></div></section>
</main>
<div class="toast" id="toast"></div>
<script>
const $=(s,r=document)=>r.querySelector(s), $$=(s,r=document)=>[...r.querySelectorAll(s)];
const THEMES=["auto","dark","light","neon","retro"];let ME=null,PUB=null,SELECTED_PACKAGE=null;const DEFAULT_AVATAR="data:image/svg+xml;charset=UTF-8,"+encodeURIComponent('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 120 120"><defs><linearGradient id="g"><stop stop-color="#17d7c2"/><stop offset="1" stop-color="#8b5cf6"/></linearGradient></defs><rect width="120" height="120" rx="60" fill="#111a32"/><circle cx="60" cy="43" r="22" fill="url(#g)"/><path d="M18 112c3-25 20-38 42-38s39 13 42 38" fill="url(#g)"/></svg>');
function toast(msg,kind="ok"){const t=$("#toast");t.textContent=msg;t.className="toast show "+kind;clearTimeout(toast.timer);toast.timer=setTimeout(()=>t.classList.remove("show"),2600)}
function csrfHeaders(){return {"X-CSRF-Token":document.querySelector("meta[name=csrf-token]")?.content||""}}
async function api(path,opt={}){const headers={...(opt.body instanceof FormData?{}:{"Content-Type":"application/json"}),...csrfHeaders(),...(opt.headers||{})};const r=await fetch(path,{credentials:"same-origin",...opt,headers});let j={};try{j=await r.json()}catch{}if(!r.ok)throw Error(j.error||("HTTP "+r.status));if(j.data&&j.ok!==undefined){if(j.data.csrf)document.querySelector("meta[name=csrf-token]").content=j.data.csrf;return j.data}return j}
function getDeviceId(){let id=localStorage.getItem("renclouds-device-id");if(!id){id=(crypto.randomUUID?crypto.randomUUID():"dev-"+Date.now()+"-"+Math.random().toString(36).slice(2))+"-"+Math.random().toString(36).slice(2);localStorage.setItem("renclouds-device-id",id)}return id}
async function loginFlow(){const result=await api("/api/login",{method:"POST",body:JSON.stringify({username:$("#li_user").value.trim(),password:$("#li_pass").value,device_id:getDeviceId(),screen_width:innerWidth})});if(result.pending){const code=prompt("Kode konfirmasi sudah dikirim ke Telegram. Masukkan kode 6 digit:");if(!code)throw Error("Konfirmasi login dibatalkan.");await api("/api/login/verify",{method:"POST",body:JSON.stringify({challenge_id:result.challenge_id,code:code.trim()})})}}
async function loadTelegramProfile(){if(!ME)return;try{const j=await api("/api/telegram/status");$("#telegramLinkStatus").textContent=j.connected?"Telegram terhubung: ID "+j.telegram_id:"Telegram belum terhubung.";if(j.connected)$("#telegramIdInput").value=j.telegram_id}catch(e){$("#telegramLinkStatus").textContent=e.message}}
async function saveTelegramConfig(){try{const j=await api("/api/admin/telegram/config",{method:"POST",body:JSON.stringify({bot_token:$("#tgBotToken").value.trim(),bot_username:$("#tgBotUsername").value.trim()})});$("#tgBotToken").value="";$("#tgAdminStatus").textContent=j.configured?"Bot aktif: @"+j.bot_username:"Bot belum dikonfigurasi";toast("Telegram webhook berhasil dikonfigurasi")}catch(e){toast(e.message,"bad")}}
async function loadTelegramAdmin(){try{const j=await api("/api/admin/telegram/status");$("#tgAdminStatus").textContent=j.configured?"Bot aktif: @"+j.bot_username:"Bot belum dikonfigurasi";$("#tgBotUsername").value=j.bot_username||""}catch(e){}}
async function connectTelegram(){try{const id=$("#telegramIdInput").value.trim();const j=await api("/api/telegram/link/create",{method:"POST",body:JSON.stringify({telegram_id:id})});location.href=j.url}catch(e){toast(e.message,"bad")}}
async function recoverPassword(){const username=prompt("Masukkan username atau email akun:");if(!username)return;try{const a=await api("/api/password/recovery/request",{method:"POST",body:JSON.stringify({username})});alert(a.message||"Periksa Telegram kamu.");if(!a.sent)return;const code=prompt("Masukkan kode dari Telegram:");if(!code)return;const np=prompt("Masukkan password baru (minimal 10 karakter):");if(!np)return;const b=await api("/api/password/recovery/verify",{method:"POST",body:JSON.stringify({username,code:code.trim(),new_password:np})});alert(b.message||"Password diperbarui.")}catch(e){alert(e.message)}}
function esc(v=""){return String(v).replace(/[&<>"']/g,c=>({"&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;"}[c]))}
function applyTheme(t){if(t==="auto"){const d=matchMedia("(prefers-color-scheme: dark)").matches;document.documentElement.dataset.theme=d?"dark":"light"}else document.documentElement.dataset.theme=THEMES.includes(t)?t:"dark";$$(".swatch").forEach(s=>s.classList.toggle("active",s.dataset.theme===t));if($("#themeNow"))$("#themeNow").textContent="Tema aktif: "+t}
function compactCount(value){const n=Number(value)||0;if(n>=1e9)return (n/1e9).toFixed(n>=1e10?1:2).replace(/\.?0+$/ ,"")+"B";if(n>=1e6)return (n/1e6).toFixed(n>=1e7?1:2).replace(/\.?0+$/ ,"")+"M";if(n>=1e3)return (n/1e3).toFixed(n>=1e4?1:2).replace(/\.?0+$/ ,"")+"K";return String(n)}
function formatBalance(value){const n=Math.max(0,Number(value)||0);if(n>=1e9)return "Rp "+(n/1e9).toFixed(n>=1e10?1:2).replace(/\.?0+$/ ,"")+"B";if(n>=1e6)return "Rp "+(n/1e6).toFixed(n>=1e7?1:2).replace(/\.?0+$/ ,"")+"M";if(n>=1e4)return "Rp "+(n/1e3).toFixed(n>=1e5?1:2).replace(/\.?0+$/ ,"")+"K";return "Rp "+Math.floor(n).toLocaleString("id-ID")}
function badgeHtml(b,admin=false){if(admin)return'<span class="admin-verified">✓ VERIFIED</span>';if(b==="owner_verified")return'<span class="badge owner_verified">Owner ✓</span>';if(b==="vip")return'<span class="badge vip">VIP</span>';return'<span class="badge free">FREE</span>'}
function isAdmin(){return !!ME&&["admin_web","owner"].includes(ME.web_role)}
function show(view){if(!ME&&!["login","register","landing"].includes(view))view="login";if(ME&&["login","register","landing"].includes(view))view="dashboard";$$("main > section[data-view]").forEach(s=>s.classList.toggle("hide",s.dataset.view!==view));$("#drawer").classList.remove("open");if(view==="chat")loadChat();if(view==="vip"){if(ME?.badge==="vip"){toast("Membership VIP kamu sudah aktif");view="dashboard";$$("main > section[data-view]").forEach(s=>s.classList.toggle("hide",s.dataset.view!==view))}else loadQris();}if(view==="servers")loadServers();if(view==="shop")loadShop();if(view==="createServer"){loadCreatePackages();renderSelectedPackage();}if(view==="mypayments")loadMyPayments();if(view==="adminConfig"){loadCfg();loadTelegramAdmin();}if(view==="adminPayments"){loadAdmPayments();loadAdminOverview();}if(view==="adminUsers")loadAdmUsers();if(view==="adminManagement"){loadAdminDirectory();loadAdminServers();}if(view==="ewallet"){loadEwallet();}if(view==="transactions")loadTransactions();if(view==="adminRedeem")loadRedeemAdmin();if(view==="adminServers")loadAdminServers();if(view==="admin")loadAdminOverview();if(view==="adminShop"){}if(view==="adminEwallet")loadAdminEwalletOrders();if(view==="profile"){loadProfile();loadTelegramProfile();}if(view==="dashboard")loadDash();if(view==="inbox")loadInbox();if(view==="adminBroadcast")loadBroadcastHistory();if(view==="adminMaintenance")loadMaintenance();if(view==="landing")loadPublicStats();if(view==="pteroRoot"&&(!ME||ME.badge!=="vip")){toast("Root Admin khusus member VIP","bad");view="dashboard";$$("main > section[data-view]").forEach(s=>s.classList.toggle("hide",s.dataset.view!==view))}if(view==="adminManagement"||view==="admin"||view==="adminConfig"||view==="adminPayments"||view==="adminUsers"||view==="adminBroadcast"||view==="adminMaintenance"||view==="adminRedeem"||view==="adminServers"||view==="adminShop"||view==="adminEwallet"){if(!isAdmin()){toast("Akses admin ditolak","bad");view="dashboard";$$("main > section[data-view]").forEach(s=>s.classList.toggle("hide",s.dataset.view!==view))}}window.scrollTo({top:0,behavior:"smooth"})}
function renderTop(){const el=$("#topRight");if(ME){el.innerHTML=`<button class="mail-btn" data-nav="inbox" aria-label="Mail">✉<span id="mailUnread" class="mail-dot hide">0</span></button>${badgeHtml(ME.badge,ME.is_admin)}<span class="top-username" style="font-size:12px;font-weight:750">${esc(ME.username)}</span><img class="avatar" src="${esc(ME.avatar_url||DEFAULT_AVATAR)}" alt="Avatar">`;loadUnreadCount().catch(()=>{})}else el.innerHTML='<button class="btn small primary" data-nav="login">Login</button>'}
function renderDrawerRole(){const a=isAdmin();$("#vipRootMenu").classList.toggle("hide",!ME);$("#vipRootMenu").classList.toggle("locked",!!ME&&ME.badge!=="vip");$("#adminSep").style.display=a?"":"none";$("#adminTitle").style.display=a?"":"none";$$('[data-role="admin"]').forEach(x=>x.classList.toggle("hide",!a));$("#logoutBtn").style.display=ME?"":"none"}
async function refreshMe(){try{ME=(await api("/api/me")).user||null}catch{ME=null}renderTop();renderDrawerRole();const vip=ME?.badge==="vip";const vipMenu=document.querySelector('[data-nav="vip"]');if(vipMenu)vipMenu.classList.toggle("hide",vip)}
async function loadPublicStats(){try{const x=await api("/api/public-info");const st=x.stats||{};[["#publicUsers",st.users],["#publicServers",st.servers],["#publicVip",st.vip]].forEach(([id,v])=>{if($(id))$(id).textContent=Number(v||0).toLocaleString("id-ID")})}catch(e){}}
async function loadMaintenance(){try{const c=(await api("/api/admin/config")).config;$("#maintenanceEnabled").value=c.maintenance||"0";$("#maintenanceMessage").value=c.maintenance_message||""}catch(e){toast(e.message,"bad")}}
async function saveMaintenance(){try{const c=(await api("/api/admin/config")).config;await api("/api/admin/config",{method:"POST",body:JSON.stringify({site_name:c.site_name||"REN CLOUDS",qris_image_url:c.qris_image_url||"",vip_price:c.vip_price||1000,chat_enabled:c.chat_enabled||"1",global_theme_default:c.global_theme_default||"dark",maintenance:$("#maintenanceEnabled").value,maintenance_message:$("#maintenanceMessage").value})});toast("Maintenance berhasil diperbarui")}catch(e){toast(e.message,"bad")}}
async function loadDash(){if(!ME)return;try{const pub=await api("/api/public-info"),banner=$("#maintenanceBanner");if(pub.maintenance==="1"){banner.style.display="block";$("#maintenanceText").textContent=pub.maintenance_message||"Sedang ada pemeliharaan layanan.";if(!isAdmin()){$("#maintenanceFullText").textContent=pub.maintenance_message||"Sedang ada pemeliharaan layanan.";$("#maintenanceFull").style.display="flex"}}else{$("#maintenanceFull").style.display="none";banner.style.display="none"}}catch(e){}$("#welcomeName").textContent=ME.username;$("#dashName").textContent=ME.username;$("#dashBadge").innerHTML=badgeHtml(ME.badge,ME.is_admin);$("#dashRole").textContent="Web role: "+(ME.web_role||"user")+" • Ptero role: "+(ME.ptero_role||"none");$("#dashSupport").textContent=(ME.support_level||"free").toUpperCase();$("#dashBalance").textContent=formatBalance(ME.balance);$("#dashAvatar").src=ME.avatar_url||DEFAULT_AVATAR;const vipCard=$("#vipPriceDashboard")?.closest(".card");if(vipCard)vipCard.style.display=ME.badge==="vip"?"none":"";try{const j=await api("/api/broadcasts");const arr=j.broadcasts||j.messages||[];const unread=arr.filter(x=>!x.read_at&&!x.is_read).length;$("#dashMailCount").textContent=unread?`(${unread})`:"";$("#dashLatestMail").textContent=arr.length?`${arr[0].title||"Pengumuman"} — ${arr[0].created_at||""}`:"Belum ada pengumuman baru."}catch{$("#dashLatestMail").textContent="Mail belum tersedia di backend."}}
async function loadProfile(){if(!ME)return;$("#profAvatar").src=ME.avatar_url||DEFAULT_AVATAR;$("#profBio").value=ME.bio||"";try{const x=await api(`/api/profile/public/${ME.id}`);$("#profilePublicStats").textContent=`🪪 ID: ${x.profile.id} · ♥ ${compactCount(x.likes||0)} likes`}catch{}loadTelegramProfile()}
async function loadQris(){try{PUB=await api("/api/public-info");const price="Rp "+Number(PUB.vip_price||1000).toLocaleString("id-ID");["#vipPriceLabel","#vipPriceDashboard","#vipMenuPrice"].forEach(id=>{if($(id))$(id).textContent=price});if(PUB.qris_image_url){$("#qrisImg").src=PUB.qris_image_url;$("#qrisImg").style.display="block";$("#qrisEmpty").style.display="none"}else{$("#qrisImg").style.display="none";$("#qrisEmpty").style.display="block"}}catch(e){toast(e.message,"bad")}}
async function loadMyPayments(){try{const j=await api("/api/payment/mine");const a=j.requests||[];$("#payList").innerHTML=a.length?a.map(r=>`<div class="mail-item"><b>#${esc(r.id)}</b> • ${esc(r.plan)} • Rp ${esc(r.amount)} • ${esc(r.status)}<div class="muted smalltext">${esc(r.created_at)} ${r.admin_note?" • "+esc(r.admin_note):""}</div></div>`).join(""):"Belum ada."}catch(e){$("#payList").textContent=e.message}}
async function loadChat(){try{const j=await api("/api/chat");const isGold=m=>["owner","admin_web"].includes(m.web_role)||m.chat_bubble==="gold";$("#chatMsgs").innerHTML=(j.messages||[]).map(m=>`<div class="msg ${isGold(m)?"gold-bubble":""}"><div class="who"><img class="chat-avatar" src="${esc(m.avatar_url||DEFAULT_AVATAR)}" alt="Avatar" onerror="this.src='${DEFAULT_AVATAR}'">${badgeHtml(m.badge)} <b>${esc(m.username)}</b> ${isGold(m)?'<strong>✦ GOLD</strong>':""} <span>🪪 ID ${esc(m.user_id)} · ♥ ${compactCount(m.likes||0)}</span>${Number(m.user_id)!==Number(ME?.id)?`<button class="btn small ${m.liked_by_me?'primary':''}" data-like-user="${esc(m.user_id)}">${m.liked_by_me?'Liked ✓':'Like'}</button>`:""} <span>${esc(m.created_at)}</span></div><div class="msg-text">${esc(m.message)}</div></div>`).join("");$("#chatMsgs").scrollTop=$("#chatMsgs").scrollHeight}catch(e){toast("Chat: "+e.message,"bad")}}
async function loadCfg(){try{const c=(await api("/api/admin/config")).config;$("#cfgSite").value=c.site_name||"";$("#cfgQris").value=c.qris_image_url||"";$("#cfgVip").value=c.vip_price||1000;$("#cfgChat").value=c.chat_enabled??"1";$("#cfgTheme").value=c.global_theme_default||"dark";$("#cfgPanelUrl").value=c.panel_url||"";$("#cfgLoc").value=c.location_id||"1";$("#cfgNest").value=c.nest_id||"5";$("#cfgEgg").value=c.egg_id||"15";$("#cfgNode").value=c.node_id||"";$("#cfgDc").value=c.datacenter||""}catch(e){toast(e.message,"bad")}}
async function loadAdmPayments(){try{const a=(await api("/api/admin/payments")).requests||[];$("#admPayList").innerHTML=a.length?a.map(r=>`<div class="mail-item"><b>#${esc(r.id)}</b> • ${esc(r.username)} • Rp ${esc(r.amount)} • ${esc(r.status)}<div class="muted smalltext">${esc(r.created_at)} • <a href="${esc(r.proof_url)}" target="_blank" rel="noopener">Lihat Bukti</a></div>${r.status==="pending"?`<div class="row" style="margin-top:9px"><button class="btn primary small" data-pay="${esc(r.id)}" data-act="approve">Approve</button><button class="btn danger small" data-pay="${esc(r.id)}" data-act="reject">Reject</button></div>`:""}</div>`).join(""):"Tidak ada pembayaran."}catch(e){$("#admPayList").textContent=e.message}}
async function loadAdminOverview(){try{const d=await api("/api/admin/overview");$("#adminOverview").innerHTML=`<div class="stat"><span>USERS</span><strong>${d.users}</strong></div><div class="stat"><span>SERVERS</span><strong>${d.servers}</strong></div><div class="stat"><span>VIP ACTIVE</span><strong>${d.vip}</strong></div><div class="stat"><span>FREE USERS</span><strong>${d.free}</strong></div><div class="stat"><span>WEB ADMINS</span><strong>${d.admins}</strong></div><div class="stat"><span>SUSPENDED</span><strong>${d.suspended_users}</strong></div><div class="stat"><span>PENDING</span><strong>${d.pending}</strong></div><div class="stat"><span>APPROVED / REJECTED</span><strong>${d.approved_payments} / ${d.rejected_payments}</strong></div><div class="stat"><span>REVENUE ALL TIME</span><strong>Rp ${Number(d.revenue||0).toLocaleString("id-ID")}</strong></div><div class="stat"><span>REVENUE 30 DAYS</span><strong>Rp ${Number(d.revenue_30d||0).toLocaleString("id-ID")}</strong></div><div class="stat"><span>NEW USERS 24H</span><strong>${d.new_users_24h}</strong></div><div class="stat"><span>NEW SERVERS 24H</span><strong>${d.new_servers_24h}</strong></div><div class="stat"><span>REDEEM CLAIMS</span><strong>${d.redeem_claims}</strong></div><div class="stat"><span>SHOP SALES</span><strong>${d.shop_sales} · Rp ${Number(d.shop_revenue||0).toLocaleString("id-ID")}</strong></div>`;const a=$("#adminPayAlert");if(a)a.style.display=d.pending?"inline-block":"none"}catch(e){$("#adminOverview").textContent=e.message}}
async function loadRedeemAdmin(){try{const d=await api("/api/admin/redeem-codes");$("#redeemAdminList").innerHTML=`<div class="mail-item"><b>[ CODE ]　[ ORANG ]　[ STATUS ]</b></div>`+(d.codes||[]).map(x=>`<div class="mail-item"><b>${esc(x.code)}</b><p>${x.people}/${x.max_uses} orang • ${esc(x.status)}</p><button class="btn small" data-redeem-toggle="${x.id}">Aktif/Nonaktif</button></div>`).join("")||"Belum ada kode redeem."}catch(e){$("#redeemAdminList").textContent=e.message}}
async function loadAdminServers(){try{const d=await api("/api/admin/all-servers");$("#adminServerList").innerHTML=(d.servers||[]).map(x=>`<div class="mail-item"><b>${esc(x.name)} · ${esc(x.username)}</b><p>${esc(x.address)} · Ptero ID ${esc(x.ptero_id)}</p><button class="btn small" data-server-action="suspend" data-id="${x.id}">Suspend</button> <button class="btn small" data-server-action="unsuspend" data-id="${x.id}">Unsuspend</button> <button class="btn small danger" data-server-action="delete" data-id="${x.id}">Delete</button></div>`).join("")||"Belum ada server."}catch(e){$("#adminServerList").textContent=e.message}}
async function loadAdmUsers(){try{const a=(await api("/api/admin/users")).users||[];$("#admUsers").innerHTML=a.map(u=>`<div class="mail-item"><b>${esc(u.username)}</b> ${badgeHtml(u.badge)}<div class="muted smalltext">ID: ${esc(u.id)} • ${esc(u.email)} • Registered: ${new Date((u.created||0)*1000).toLocaleDateString()}<br>web: ${esc(u.web_role)} • ptero: ${esc(u.ptero_role)} • support: ${esc(u.support_level)} • VIP: ${esc(u.badge)}</div><div class="row" style="margin-top:9px"><select data-uid="${esc(u.id)}" data-role="web_role">${["user","admin_web","owner"].map(v=>`<option ${v===u.web_role?"selected":""}>${v}</option>`).join("")}</select><select data-uid="${esc(u.id)}" data-role="ptero_role">${["none","admin_ptero","root_ptero"].map(v=>`<option ${v===u.ptero_role?"selected":""}>${v}</option>`).join("")}</select><select data-uid="${esc(u.id)}" data-role="badge"><option value="free" ${u.badge!=="vip"?"selected":""}>FREE</option><option value="vip" ${u.badge==="vip"?"selected":""}>VIP 30 Hari</option></select><button class="btn small primary" data-saverole="${esc(u.id)}">Simpan Role</button><button class="btn small" data-user-suspend="${esc(u.id)}">${u.suspended?"Unsuspend":"Suspend"}</button></div></div>`).join("")||"Belum ada user."}catch(e){$("#admUsers").textContent=e.message}}
async function loadInbox(){const box=$("#mailList");box.textContent="Memuat pesan...";try{const j=await api("/api/broadcasts");const a=j.broadcasts||j.messages||[];box.innerHTML=a.length?a.map(m=>`<article class="mail-item ${m.read_at||m.is_read?"":"unread"}"><div class="flex" style="justify-content:space-between"><b>${esc(m.title||"Pengumuman Admin")}</b><span class="muted smalltext">${esc(m.created_at||"")}</span></div><p>${esc(m.message||m.body||"")}</p><div class="flex"><span class="muted smalltext">${m.read_at||m.is_read?"Sudah dibaca":"Belum dibaca"}</span>${!(m.read_at||m.is_read)?`<button class="btn small" data-readmail="${esc(m.id)}">Tandai dibaca</button>`:""}</div></article>`).join(""):"Belum ada pesan dari Admin."}catch(e){box.innerHTML=`<div class="notice">Inbox belum terhubung ke backend. ${esc(e.message)}</div>`}}
async function loadUnreadCount(){try{const j=await api("/api/broadcasts");const a=j.broadcasts||j.messages||[];const n=a.filter(x=>!x.read_at&&!x.is_read).length;const dot=$("#mailUnread");if(dot){dot.textContent=n>9?"9+":n;dot.classList.toggle("hide",!n)}}catch{}}
async function loadBroadcastHistory(){try{const j=await api("/api/admin/broadcasts");const a=j.broadcasts||[];$("#broadcastHistory").innerHTML=a.length?a.map(x=>`<div class="mail-item"><b>${esc(x.title)}</b><p>${esc(x.message||"")}</p><span class="muted smalltext">${esc(x.created_at||"")}</span><button class="btn small" data-broadcast-delete="${x.id}">Hapus</button></div>`).join(""):"Belum ada riwayat atau endpoint belum tersedia."}catch(e){$("#broadcastHistory").textContent="Riwayat broadcast belum tersedia dari backend."}}
async function loadServers(){try{const data=await api("/api/servers"),servers=data.servers||[];$("#serverList").innerHTML=servers.length?servers.map(x=>`<div class="mail-item"><b>${esc(x.name)}</b><p>${esc(x.package)} • ${esc(x.address)}</p><span class="muted smalltext">Pterodactyl ID: ${esc(x.ptero_id)}</span><div style="margin-top:9px"><a class="btn small primary" href="${esc((data.panel||"").replace(/\/$/,""))}/server/${esc(x.identifier)}" target="_blank" rel="noopener">Open Server</a></div></div>`).join(""):"Belum ada server.";const box=$("#panelLoginDetails");box.innerHTML=data.username?`<div><b>Member Panel</b><p>Username: ${esc(data.username)}</p><p>Password: <span id="panelPassValue">${esc(data.password||"Tidak tersedia")}</span></p><div class="flex"><a class="btn primary small" href="${esc(data.panel||"#")}" target="_blank" rel="noopener">Login Panel</a>${data.password?'<button class="btn small" id="copyPanelPass">Copy Password</button>':''}</div></div>`:"Akun panel akan dibuat saat kamu membuat server pertama.";if(data.admin){box.innerHTML+=`<div class="admin-credential" style="margin-top:14px;padding:16px;border:1px solid #d9a52e;border-radius:16px;background:linear-gradient(135deg,#4b3512,#19182a);color:#ffe6a0"><b>♛ PTERODACTYL ADMIN DATA</b><p>Username: ${esc(data.admin.username)}</p><p>Password: <span id="adminPassValue">${esc(data.admin.password||"Tidak tersedia")}</span></p><p class="smalltext">Pterodactyl User ID: ${esc(data.admin.ptero_user_id)} • ${esc(data.admin.external_id)}</p><div class="flex"><a class="btn small" href="${esc(data.panel||"#")}" target="_blank" rel="noopener">Login Admin</a>${data.admin.password?'<button class="btn small" id="copyAdminPass">Copy Password</button>':''}</div></div>`}}catch(e){$("#serverList").textContent=e.message}}
async function loadCreatePackages(){const select=$("#packageSelect");if(!select)return;select.innerHTML='<option value="">Memuat paket...</option>';try{const p=await api("/api/packages");window.REN_PACKAGES=p&&typeof p==="object"?p:{};const entries=Object.entries(window.REN_PACKAGES);select.innerHTML='<option value="">-- Pilih paket server --</option>'+entries.map(([k,v])=>`<option value="${esc(k)}">${esc(v.name||k)} · RAM ${esc(v.memory)} MB · Disk ${esc(v.disk)} MB</option>`).join("");if(SELECTED_PACKAGE&&window.REN_PACKAGES[SELECTED_PACKAGE])select.value=SELECTED_PACKAGE;else SELECTED_PACKAGE=null;renderSelectedPackage();if(!entries.length)select.innerHTML='<option value="">Paket belum tersedia</option>'}catch(e){select.innerHTML='<option value="">Gagal memuat paket</option>';$("#selectedPackage").textContent=e.message;SELECTED_PACKAGE=null}}
function renderSelectedPackage(){const select=$("#packageSelect");if(select&&select.value!==SELECTED_PACKAGE)SELECTED_PACKAGE=select.value||null;const p=(window.REN_PACKAGES||{})[SELECTED_PACKAGE];$("#selectedPackage").textContent=p?`${p.name||SELECTED_PACKAGE} · RAM ${p.memory} MB · Disk ${p.disk} MB · CPU ${p.cpu}%`:"Pilih paket untuk melihat spesifikasi.";$("#serverUsername").value=ME?.username||"";$("#createServerResult").style.display="none"}
function createServerFromStore(pkg){SELECTED_PACKAGE=pkg;const select=$("#packageSelect");if(select)select.value=pkg;show("createServer");renderSelectedPackage()}
async function submitCreateServer(){const select=$("#packageSelect");SELECTED_PACKAGE=select?.value||SELECTED_PACKAGE;const username=$("#serverUsername").value.trim().toLowerCase(),out=$("#createServerResult");if(!SELECTED_PACKAGE||!(window.REN_PACKAGES||{})[SELECTED_PACKAGE])return toast("Pilih paket server terlebih dahulu","bad");if(!/^[a-z0-9_]{3,24}$/.test(username))return toast("Username 3–24 karakter: huruf kecil, angka, underscore.","bad");out.style.display="block";out.textContent="Creating server...";const btn=$("#serverCreateConfirm");btn.disabled=true;try{const r=await api("/api/create",{method:"POST",body:JSON.stringify({package:SELECTED_PACKAGE,username})});out.textContent=`SERVER CREATED\nName: ${r.name}\nAddress: ${r.address}\nPanel: ${r.panel}\nUsername: ${r.panel_username}\nPassword: ${r.panel_password||"Already linked"}\n\nSave your password securely.`;toast("Server berhasil dibuat");await loadServers()}catch(e){out.textContent="FAILED: "+e.message;toast("Gagal membuat server: "+e.message,"bad")}finally{btn.disabled=false}}
async function copyPanelPassword(){const v=$("#panelPassValue")?.textContent||"";if(!v||v.startsWith("Tidak tersimpan"))return toast("Password tidak tersedia","bad");try{await navigator.clipboard.writeText(v);toast("Password berhasil disalin")}catch{toast("Clipboard tidak tersedia di browser ini","bad")}}
async function createRootAdmin(){const username=$("#rootAdminUsername").value.trim(),telegram_id="";if(!username)return toast("Username wajib diisi","bad");if(!confirm("Buat akun Root Admin dengan akses penuh pada Pterodactyl?"))return;const out=$("#rootAdminResult");out.style.display="block";out.textContent="Memproses permintaan...";try{const r=await api("/api/ptero/root-admin",{method:"POST",body:JSON.stringify({username,telegram_id})});out.textContent="BERHASIL DIBUAT\nUsername: "+r.username+"\nPassword: "+r.password+"\nPterodactyl User ID: "+r.ptero_user_id+"\nExternal ID: "+r.external_id+"\n\nSimpan password sekarang. Password hanya ditampilkan sekali.";$("#rootAdminUsername").value="";toast("Root Admin berhasil dibuat");await refreshMe()}catch(e){out.textContent="GAGAL: "+e.message;toast(e.message,"bad")}}
function applyLanguage(lang){document.documentElement.lang=lang;try{localStorage.setItem("renclouds-language",lang)}catch{}const idToEn={"Buat Akun Gratis":"Create Free Account","Login Member":"Member Login","Kelola Profil":"Manage Profile","Lihat VIP Membership":"View VIP Membership","Upgrade Membership":"Upgrade Membership","Buka Global Chat":"Open Global Chat","Buka Mail":"Open Mail","Profil & Avatar":"Profile & Avatar","Pengaturan":"Settings","Password Perangkat":"Device Password","Riwayat Pembayaran":"Payment History","Pterodactyl Servers":"My Server","Bantuan Telegram":"Telegram Support","Tutup":"Close","Buat server kamu":"Create your server","Pilih username untuk akun Pterodactyl kamu. Akun panel dibuat otomatis saat server pertama berhasil dibuat.":"Choose a username for your Pterodactyl account. Your panel account is created automatically when your first server is created.","Pilih tema tampilan.":"Choose your display theme.","Atur bahasa dan tema tampilan website.":"Set the website language and appearance.","Belum ada server.":"No servers yet.","Memuat paket...":"Loading packages...","Memuat server...":"Loading servers...","Belum ada akun panel.":"No panel account yet.","Kirim Bukti":"Submit Payment Proof","Scan QRIS lalu upload bukti transfer. Admin akan memeriksa pembayaran.":"Scan the QRIS code and upload your payment proof. Admin will review it.","Badge VIP aktif setelah pembayaran disetujui.":"Your VIP badge will be activated after payment approval.","Frequently Asked Questions":"Frequently Asked Questions","Bagaimana cara bergabung?":"How do I join?","Bagaimana cara mendapatkan VIP?":"How do I get VIP?","Kapan badge VIP aktif?":"When is the VIP badge activated?","Bagaimana menghubungi Admin?":"How can I contact Admin?","Simpan Bio":"Save Bio","Upload Avatar":"Upload Avatar","Simpan Password":"Save Password","Simpan Config":"Save Settings","Simpan Maintenance":"Save Maintenance","Approval Pembayaran":"Payment Approvals","Users & Role":"Users & Roles","Broadcast Mail":"Broadcast Mail","Maintenance Mode":"Maintenance Mode","General & QRIS Config":"General & QRIS Settings","Create Server":"Create Server","Server Create":"Create Server","Cancel":"Cancel","Paket belum dipilih.":"No package selected.","Username wajib diisi":"Username is required"};const enToId=Object.fromEntries(Object.entries(idToEn).map(([a,b])=>[b,a]));const dict=lang==="en"?idToEn:enToId;const walker=document.createTreeWalker(document.body,NodeFilter.SHOW_TEXT);let node;while((node=walker.nextNode())){const raw=node.nodeValue,trim=raw.trim();if(dict[trim])node.nodeValue=raw.replace(trim,dict[trim])}}
async function loadShop(){try{const j=await api("/api/shop/items");$("#shopBalance").textContent="Rp "+Number(j.balance||0).toLocaleString("id-ID");$("#shopItems").innerHTML=(j.items||[]).map(x=>`<div class="shop-product"><h3>${esc(x.name)}</h3><p class="muted smalltext">${esc(x.description)}</p><b>Rp ${Number(x.price).toLocaleString("id-ID")}</b><button class="btn primary" data-shop-buy="${x.id}">Buy Theme</button></div>`).join("")||"Belum ada produk.";const own=ME?.chat_bubble==="gold";$("#goldBubbleStatus").textContent=own?"Bubble Emas Promax sudah aktif permanen di akun kamu.":"Belum dimiliki · Aktif permanen setelah pembelian";$("#goldBubbleBuy").textContent=own?"Sudah Dimiliki":"Beli Bubble Emas · Rp2.300";$("#goldBubbleBuy").disabled=own;updateLikeOrderTotal()}catch(e){$("#shopItems").textContent=e.message}}
function updateLikeOrderTotal(){const raw=parseRupiahInput($("#likeOrderQty")?.value||"1");const q=Math.max(1,Math.min(10000,Number(raw)||1));if($("#likeOrderTotal"))$("#likeOrderTotal").textContent=`Total: Rp ${(q*100).toLocaleString("id-ID")}`;}
async function loadAdminDirectory(){const box=$("#adminDirectory");try{const a=(await api("/api/admin/management")).admins||[];box.innerHTML=a.map(x=>`<div class="mail-item"><div class="flex" style="justify-content:space-between"><b>${esc(x.username)}</b><span class="admin-verified">✓ VERIFIED ADMIN</span></div><div class="muted smalltext">ID ${esc(x.id)} · ${esc(x.email)} · ${esc(x.web_role)} · ${new Date((x.created||0)*1000).toLocaleDateString()}</div></div>`).join("")||"Belum ada akun Admin.";await loadAdmUsers()}catch(e){box.textContent=e.message}}
async function loadEwallet(){try{const j=await api("/api/ewallet/catalog");window.EWALLET=j;$("#ewalletQuota").textContent=`Kuota gratis tersisa: ${j.free_remaining}x · Biaya setelah kuota: Rp${Number(j.fee).toLocaleString("id-ID")}`;updateEwalletTotal();const r=await api("/api/transactions/mine");$("#ewRecent").innerHTML=(r.transactions||[]).filter(x=>x.kind==="ewallet"||x.kind==="refund").slice(0,8).map(x=>`<div class="mail-item"><b>${esc(x.description)}</b><div class="muted smalltext">${esc(x.reference)} · ${esc(x.status)} · Rp${Number(x.amount+x.fee).toLocaleString("id-ID")}</div></div>`).join("")||"Belum ada pesanan."}catch(e){$("#ewalletQuota").textContent=e.message}}
function parseRupiahInput(v){return Number(String(v||"").replace(/[^0-9]/g,""))||0}
function formatRupiahInput(v){const n=parseRupiahInput(v);return n?n.toLocaleString("id-ID"):""}
function updateEwalletTotal(){const d=parseRupiahInput($("#ewDenom")?.value||1000),free=Number(window.EWALLET?.free_remaining||0),fee=free>0?0:Number(window.EWALLET?.fee||150);$("#ewTotal").textContent=`Nominal Rp${d.toLocaleString("id-ID")} + Fee Rp${fee.toLocaleString("id-ID")} = Total Rp${(d+fee).toLocaleString("id-ID")}`}
async function loadTransactions(){try{const j=await api("/api/transactions/mine");$("#transactionList").innerHTML=(j.transactions||[]).map(x=>`<div class="mail-item"><div class="flex" style="justify-content:space-between"><b>${esc(x.description||x.kind)}</b><b>Rp${Number(x.amount+x.fee).toLocaleString("id-ID")}</b></div><div class="muted smalltext">${esc(x.reference)} · ${esc(x.status)} · ${new Date(x.created*1000).toLocaleString("id-ID")}</div></div>`).join("")||"Belum ada transaksi."}catch(e){$("#transactionList").textContent=e.message}}
async function loadAdminEwalletOrders(){try{const j=await api("/api/admin/ewallet/orders");$("#adminEwalletOrders").innerHTML=(j.orders||[]).map(o=>`<div class="mail-item"><b>#${o.id} ${esc(o.provider)} · ${esc(o.customer_number)}</b><div class="muted smalltext">${esc(o.username)} · Rp${Number(o.denomination).toLocaleString("id-ID")} + fee Rp${Number(o.fee).toLocaleString("id-ID")} · ${esc(o.status)}</div>${o.status==="pending"?`<div class="row" style="margin-top:8px"><button class="btn small primary" data-ew-review="completed" data-ew-id="${o.id}">Tandai Selesai</button><button class="btn small" data-ew-review="rejected" data-ew-id="${o.id}">Tolak & Refund</button></div>`:""}</div>`).join("")||"Belum ada pesanan."}catch(e){$("#adminEwalletOrders").textContent=e.message}}
function switchAuth(v){show(v);$$("[data-auth]").forEach(b=>b.classList.toggle("active",b.dataset.auth===v))}
document.addEventListener("click",async e=>{const t=e.target.closest("[data-nav],[data-close],#hambBtn,#logoutBtn,#li_btn,#forgotPassword,#telegramConnect,#tgConfigSave,#rg_btn,#avatarUp,#bioSave,#devSave,#proofUp,#chatSend,#cfgSave,#cfgPteroSave,[data-saverole],[data-pay],.swatch,[data-auth],#broadcastSend,#mailRefresh,[data-readmail],#rootAdminCreate,#maintenanceSave,#serverCreateConfirm,#creditSend,#debitSend,#goldBubbleBuy,#shopAdd,#adminLikeAdd,#likeOrderBuy,#likeOrderQty,#copyPanelPass,#copyAdminPass,#ewSubmit,[data-ew-review],[data-create-package],#redeemBtn,#redeemCreate,[data-redeem-toggle],[data-user-suspend],[data-server-action],[data-broadcast-delete]");if(!t)return;
if(t.id==="hambBtn"){$("#drawer").classList.add("open");return}if(t.hasAttribute("data-close")){$("#drawer").classList.remove("open");return}
if(t.hasAttribute("data-auth")){e.preventDefault();switchAuth(t.dataset.auth);return}
if(t.hasAttribute("data-nav")){show(t.dataset.nav);return}
if(t.id==="logoutBtn"){await api("/api/logout",{method:"POST"}).catch(()=>{});ME=null;renderTop();renderDrawerRole();show("login");return}
if(t.id==="li_btn"){try{await loginFlow();await refreshMe();toast("Login berhasil");show("dashboard")}catch(err){toast("Login gagal: "+err.message,"bad")}return}if(t.id==="forgotPassword"){e.preventDefault();recoverPassword();return}if(t.id==="telegramConnect"){connectTelegram();return}if(t.id==="tgConfigSave"){saveTelegramConfig();return}
if(t.id==="rg_btn"){try{const r=await api("/api/register",{method:"POST",body:JSON.stringify({username:$("#rg_user").value.trim(),email:$("#rg_email").value.trim(),password:$("#rg_pass").value})});ME=r.user;renderTop();renderDrawerRole();toast("Akun berhasil dibuat");show("dashboard")}catch(err){toast("Gagal daftar: "+err.message,"bad")}return}
if(t.id==="languageSelect"){applyLanguage(t.value);return}if(t.classList.contains("swatch")){const th=t.dataset.theme;applyTheme(th);if(ME)api("/api/profile/theme",{method:"POST",body:JSON.stringify({theme:th})}).catch(()=>{});return}
if(t.id==="avatarUp"){const f=$("#avatarFile").files[0];if(!f||f.size>20*1024*1024){toast("Pilih gambar maksimal 20MB","bad");return}const fd=new FormData();fd.append("avatar",f);try{const r=await fetch("/api/profile/avatar",{method:"POST",body:fd,credentials:"same-origin",headers:csrfHeaders()});if(!r.ok)throw Error("HTTP "+r.status);toast("Avatar berhasil diupload");await refreshMe();loadProfile()}catch(err){toast("Upload gagal: "+err.message,"bad")}return}
if(t.id==="bioSave"){try{await api("/api/profile/bio",{method:"POST",body:JSON.stringify({bio:$("#profBio").value})});toast("Bio berhasil disimpan");await refreshMe()}catch(err){toast(err.message,"bad")}return}
if(t.id==="devSave"){try{const j=await api("/api/profile/device-password",{method:"POST",body:JSON.stringify({password:$("#devPass").value,screen_width:innerWidth})});$("#devType").textContent="Perangkat: "+(j.device_type||"tersimpan");toast("Password perangkat disimpan")}catch(err){toast(err.message,"bad")}return}
if(t.id==="proofUp"){const f=$("#proofFile").files[0];if(!f||f.size>10*1024*1024){toast("Pilih bukti maksimal 10MB","bad");return}const fd=new FormData();fd.append("proof",f);try{const r=await fetch("/api/payment/upload",{method:"POST",body:fd,credentials:"same-origin",headers:csrfHeaders()});if(!r.ok){let j={};try{j=await r.json()}catch{}throw Error(j.error||"Upload gagal")}toast("Bukti terkirim, menunggu verifikasi");loadMyPayments()}catch(err){toast(err.message,"bad")}return}
if(t.id==="chatSend"){const message=$("#chatInput").value.trim();if(!message)return;try{await api("/api/chat",{method:"POST",body:JSON.stringify({message})});$("#chatInput").value="";loadChat()}catch(err){toast(err.message,"bad")}return}
if(t.id==="cfgSave"){try{await api("/api/admin/config",{method:"POST",body:JSON.stringify({site_name:$("#cfgSite").value,qris_image_url:$("#cfgQris").value,vip_price:$("#cfgVip").value,chat_enabled:$("#cfgChat").value,global_theme_default:$("#cfgTheme").value})});toast("Config disimpan")}catch(err){toast(err.message,"bad")}return}
if(t.id==="cfgPteroSave"){try{await api("/api/admin/ptero-credentials",{method:"POST",body:JSON.stringify({api_key:$("#cfgPtero").value.trim(),panel_url:$("#cfgPanelUrl").value.trim(),location_id:$("#cfgLoc").value.trim(),nest_id:$("#cfgNest").value.trim(),egg_id:$("#cfgEgg").value.trim(),node_id:$("#cfgNode").value.trim(),datacenter:$("#cfgDc").value.trim()})});$("#cfgPtero").value="";toast("Pterodactyl config disimpan")}catch(err){toast(err.message,"bad")}return}
if(t.hasAttribute("data-pay")){try{await api(`/api/admin/payments/${encodeURIComponent(t.dataset.pay)}/review`,{method:"POST",body:JSON.stringify({action:t.dataset.act})});toast("Pembayaran "+t.dataset.act);loadAdmPayments()}catch(err){toast(err.message,"bad")}return}
if(t.hasAttribute("data-saverole")){const id=t.dataset.saverole;try{await api(`/api/admin/users/${encodeURIComponent(id)}/role`,{method:"POST",body:JSON.stringify({web_role:$(`select[data-uid="${CSS.escape(id)}"][data-role="web_role"]`).value,ptero_role:$(`select[data-uid="${CSS.escape(id)}"][data-role="ptero_role"]`).value,badge:$(`select[data-uid="${CSS.escape(id)}"][data-role="badge"]`).value})});toast("Role disimpan");loadAdmUsers()}catch(err){toast(err.message,"bad")}return}
if(t.hasAttribute("data-broadcast-delete")){if(!confirm("Hapus broadcast ini dari inbox seluruh user?"))return;try{await api(`/api/admin/broadcasts/${t.dataset.broadcastDelete}`,{method:"DELETE"});toast("Broadcast dihapus");loadBroadcastHistory()}catch(err){toast(err.message,"bad")}return}if(t.id==="broadcastSend"){if(!isAdmin())return toast("Akses ditolak","bad");const title=$("#bcTitle").value.trim(),message=$("#bcMessage").value.trim();if(!title||!message)return toast("Judul dan isi wajib diisi","bad");if(!confirm("Kirim broadcast ini ke seluruh user?"))return;try{await api("/api/admin/broadcast",{method:"POST",body:JSON.stringify({title,message})});$("#bcTitle").value="";$("#bcMessage").value="";toast("Broadcast berhasil dikirim");loadBroadcastHistory()}catch(err){toast("Broadcast gagal: "+err.message+" — pastikan endpoint backend tersedia","bad")}return}
if(t.id==="ewSubmit"){try{const j=await api("/api/ewallet/order",{method:"POST",body:JSON.stringify({provider:$("#ewProvider").value,customer_number:$("#ewNumber").value,denomination:parseRupiahInput($("#ewDenom").value)})});toast(`Pesanan #${j.order_id} tercatat · Total Rp${Number(j.total).toLocaleString("id-ID")}`);await refreshMe();loadEwallet();loadTransactions()}catch(err){toast(err.message,"bad")}return}if(t.hasAttribute("data-ew-review")){try{await api(`/api/admin/ewallet/orders/${t.dataset.ewId}`,{method:"POST",body:JSON.stringify({status:t.dataset.ewReview})});toast("Status pesanan diperbarui");loadAdminEwalletOrders()}catch(err){toast(err.message,"bad")}return}if(t.id==="rootAdminCreate"){createRootAdmin();return}if(t.id==="redeemBtn"){try{await api("/api/redeem",{method:"POST",body:JSON.stringify({code:$("#redeemInput").value})});toast("VIP berhasil diaktifkan");$("#redeemInput").value="";await refreshMe();loadDash()}catch(e){toast(e.message,"bad")}return}if(t.id==="redeemCreate"){try{await api("/api/admin/redeem-codes",{method:"POST",body:JSON.stringify({code:$("#redeemCodeNew").value,max_uses:$("#redeemMaxNew").value})});$("#redeemCodeNew").value="";toast("Redeem code dibuat");loadRedeemAdmin()}catch(e){toast(e.message,"bad")}return}if(t.hasAttribute("data-redeem-toggle")){try{await api(`/api/admin/redeem-codes/${t.dataset.redeemToggle}/toggle`,{method:"POST",body:JSON.stringify({})});loadRedeemAdmin()}catch(e){toast(e.message,"bad")}return}if(t.hasAttribute("data-user-suspend")){try{await api(`/api/admin/users/${t.dataset.userSuspend}/suspend`,{method:"POST",body:JSON.stringify({})});loadAdmUsers()}catch(e){toast(e.message,"bad")}return}if(t.hasAttribute("data-server-action")){const action=t.dataset.serverAction;if(action==="delete"&&!confirm("Hapus server ini secara permanen dari Pterodactyl?"))return;try{await api(`/api/admin/servers/${t.dataset.id}/action`,{method:"POST",body:JSON.stringify({action})});toast("Server: "+action);loadAdminServers()}catch(e){toast(e.message,"bad")}return}if(t.hasAttribute("data-like-user")){try{const x=await api(`/api/profile/like/${t.dataset.likeUser}`,{method:"POST",body:JSON.stringify({})});if(!x.already_liked&&"vibrate" in navigator)navigator.vibrate(35);t.classList.add("like-pop");t.textContent="Liked ✓";t.classList.add("primary");toast(x.already_liked?"Kamu sudah Like profil ini":"Like +1 berhasil");loadChat()}catch(err){toast(err.message,"bad")}return}if(t.id==="deleteAllServers"){const phrase=prompt("PERINGATAN: Semua server di Pterodactyl akan dihapus permanen. Ketik DELETE ALL untuk lanjut:");if(phrase!=="DELETE ALL")return toast("Dibatalkan");try{const x=await api("/api/admin/servers/delete-all",{method:"POST",body:JSON.stringify({confirm:phrase})});toast(`Berhasil hapus ${x.deleted} server · gagal ${x.failed.length}`);loadAdminServers()}catch(err){toast(err.message,"bad")}return}if(t.id==="serverCreateConfirm"){submitCreateServer();return}if(t.id==="copyPanelPass"){copyPanelPassword();return}if(t.id==="copyAdminPass"){try{await navigator.clipboard.writeText($("#adminPassValue")?.textContent||"");toast("Admin password disalin")}catch{toast("Clipboard tidak tersedia","bad")}return}if(t.id==="adminLikeAdd"){try{const j=await api("/api/admin/profile/likes",{method:"POST",body:JSON.stringify({user_id:parseRupiahInput($("#adminLikeUserId").value),amount:parseRupiahInput($("#adminLikeAmount").value)})});toast(`Berhasil menambahkan ${Number(j.added).toLocaleString("id-ID")} like ke ID ${j.user_id}`);$("#adminLikeAmount").value="1"}catch(err){toast(err.message,"bad")}return}if(t.id==="likeOrderBuy"){try{const j=await api("/api/shop/likes",{method:"POST",body:JSON.stringify({user_id:parseRupiahInput($("#likeTargetId").value),amount:parseRupiahInput($("#likeOrderQty").value)})});toast(`Pesanan like berhasil · +${j.added} like · Rp${Number(j.total).toLocaleString("id-ID")}`);await refreshMe();loadShop()}catch(err){toast(err.message,"bad")}return}if(t.id==="creditSend"){try{const j=await api("/api/admin/credits",{method:"POST",body:JSON.stringify({user_id:$("#creditTarget").value.trim(),amount:parseRupiahInput($("#creditAmount").value)})});toast("Saldo ditambahkan ke "+j.credited+" akun");}catch(err){toast(err.message,"bad")}return}if(t.id==="debitSend"){const uid=parseRupiahInput($("#debitTarget").value),amount=parseRupiahInput($("#debitAmount").value);if(!uid||!amount)return toast("User ID dan nominal wajib diisi","bad");if(!confirm(`Kurangi saldo User ID ${uid} sebesar Rp${amount.toLocaleString("id-ID")}?`))return;try{const j=await api("/api/admin/credits/deduct",{method:"POST",body:JSON.stringify({user_id:uid,amount})});toast(`Saldo ${j.username} berhasil dikurangi · Sisa Rp${Number(j.balance).toLocaleString("id-ID")}`);$("#debitAmount").value="";loadAdmUsers()}catch(err){toast(err.message,"bad")}return}if(t.id==="goldBubbleBuy"){if(!confirm("Beli Bubble Chat Emas Promax seharga Rp2.300?"))return;try{const j=await api("/api/shop/chat-bubble/gold",{method:"POST",body:JSON.stringify({})});toast(j.message||"Bubble berhasil dibeli");await refreshMe();loadShop();if(!$('section[data-view="chat"]').classList.contains("hide"))loadChat()}catch(err){toast(err.message,"bad")}return}if(t.id==="shopAdd"){try{await api("/api/admin/shop/items",{method:"POST",body:JSON.stringify({name:$("#shopName").value,description:$("#shopDesc").value,theme_key:$("#shopTheme").value,price:parseRupiahInput($("#shopPrice").value)})});toast("Produk shop ditambahkan")}catch(err){toast(err.message,"bad")}return}if(t.hasAttribute("data-shop-buy")){try{await api(`/api/shop/purchase/${t.dataset.shopBuy}`,{method:"POST",body:JSON.stringify({})});toast("Theme berhasil dibeli");loadShop();await refreshMe();if($("section[data-view=dashboard]")&&!$("section[data-view=dashboard]").classList.contains("hide"))loadDash()}catch(err){toast(err.message,"bad")}return}if(t.id==="maintenanceSave"){saveMaintenance();return}
if(t.hasAttribute("data-create-package")){createServerFromStore(t.dataset.createPackage);return}
if(t.id==="mailRefresh"){loadInbox();loadUnreadCount();return}
if(t.hasAttribute("data-readmail")){try{await api(`/api/broadcasts/${encodeURIComponent(t.dataset.readmail)}/read`,{method:"POST",body:JSON.stringify({})});loadInbox();loadUnreadCount()}catch(err){toast("Gagal menandai: "+err.message,"bad")}return}
});
document.addEventListener("input",e=>{if(["ewDenom","creditAmount","shopPrice","likeOrderQty","likeTargetId","adminLikeUserId","adminLikeAmount"].includes(e.target.id)){const pos=e.target.selectionStart;e.target.value=formatRupiahInput(e.target.value);try{e.target.setSelectionRange(e.target.value.length,e.target.value.length)}catch{}if(e.target.id==="ewDenom")updateEwalletTotal();if(e.target.id==="likeOrderQty")updateLikeOrderTotal()}});
document.addEventListener("change",e=>{if(e.target.id==="ewDenom")updateEwalletTotal();if(e.target.id==="likeOrderQty")updateLikeOrderTotal();if(e.target.id==="languageSelect")applyLanguage(e.target.value);if(e.target.id==="packageSelect"){SELECTED_PACKAGE=e.target.value||null;renderSelectedPackage()}});
document.addEventListener("input",e=>{if(e.target&&e.target.id==="likeOrderQty")updateLikeOrderTotal()});
document.addEventListener("keydown",e=>{if(e.key==="Enter"&&e.target.id==="li_pass")$("#li_btn").click();if(e.key==="Enter"&&e.target.id==="chatInput")$("#chatSend").click()});
(async()=>{try{const savedLang=localStorage.getItem("renclouds-language")||"id";if($("#languageSelect"))$("#languageSelect").value=savedLang;applyLanguage(savedLang)}catch{}try{PUB=await api("/api/public-info");applyTheme(PUB.global_theme_default||"dark");if(PUB.site_name)document.title=PUB.site_name+" V4.4 RELEASE"}catch{applyTheme("dark")}await refreshMe();if(ME){applyTheme(ME.theme||"auto");show("dashboard")}else show("landing");setInterval(()=>{if(ME&&!$("section[data-view=chat]").classList.contains("hide"))loadChat()},5000);setInterval(()=>{if(ME)loadUnreadCount()},30000);setInterval(async()=>{if(ME&&!isAdmin()){try{const x=await api("/api/public-info");$("#maintenanceFull").style.display=x.maintenance==="1"?"flex":"none";$("#maintenanceFullText").textContent=x.maintenance_message||"Sedang maintenance"}catch{}}},20000)})();
</script>
</body>
</html>
HTML

echo "[5/7] Setting up credentials and service..."

if [[ "$EXISTING_INSTALL" -eq 0 ]]; then
  printf '%s\n' "$SECRET" > "$DIR/secret.key"
  ADMIN_USER="$ADMIN_USER" ADMIN_EMAIL="$EMAIL" ADMIN_PASSWORD="$ADMIN_PASS" python3 - <<'PYBOOT'
import json, os
with open("/opt/rendclouds-store/bootstrap.json", "w") as f:
    json.dump({"username":os.environ["ADMIN_USER"],"email":os.environ["ADMIN_EMAIL"],"password":os.environ["ADMIN_PASSWORD"]}, f)
PYBOOT
  chmod 600 "$DIR/bootstrap.json"
else
  echo "Database, akun Admin, dan secret.key lama dipertahankan."
fi
chmod 600 "$DIR/secret.key"

chown -R www-data:www-data "$DIR" "$DATA"
chmod 750 "$DIR" "$DATA"

cat > "$SERVICE" <<EOF
[Unit]
Description=RENDCLOUDS Panel Store
After=network.target nginx.service

[Service]
Type=simple
User=www-data
Group=www-data
WorkingDirectory=$DIR
ExecStart=$DIR/venv/bin/gunicorn --workers 2 --bind 127.0.0.1:8765 --timeout 120 app:app
Restart=always
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ReadWritePaths=$DATA $DIR

[Install]
WantedBy=multi-user.target
EOF

echo "[6/7] Configuring isolated Nginx site..."

if [[ "$EXISTING_INSTALL" -eq 0 ]]; then
cat > "$NGINX" <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name $DOMAIN;

    client_max_body_size 5m;

    location / {
        proxy_pass http://127.0.0.1:8765;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_read_timeout 120;
    }

    location ~ /\. {
        deny all;
    }
}
EOF
  ln -sfn "$NGINX" "/etc/nginx/sites-enabled/$APP"
else
  echo "Mempertahankan konfigurasi Nginx + sertifikat SSL yang sudah ada."
fi
nginx -t
systemctl daemon-reload
systemctl enable --now "$APP"
systemctl reload nginx

echo "[7/7] HTTPS configuration..."
if [[ "$EXISTING_INSTALL" -eq 1 ]]; then
  echo "SSL lama dipertahankan; Certbot tidak dijalankan ulang."
else
  echo "Pastikan DNS A record $DOMAIN mengarah ke IP VPS."
  if certbot --nginx --non-interactive --agree-tos \
      --redirect -m "$EMAIL" -d "$DOMAIN"; then
    echo "HTTPS enabled."
  else
    echo "SSL belum berhasil. Cek DNS dan jalankan: certbot --nginx -d $DOMAIN"
  fi
fi

# Remove bootstrap password file after first startup has initialized the DB.
for i in {1..15}; do
  if systemctl is-active --quiet "$APP"; then
    sleep 2
    break
  fi
  sleep 1
done

if ! systemctl is-active --quiet "$APP"; then
  echo "Service gagal aktif. Cek: journalctl -u $APP -n 80"
  exit 1
fi

rm -f "$DIR/bootstrap.json"

echo
echo "========================================="
if [[ "$EXISTING_INSTALL" -eq 1 ]]; then
  echo "       REN CLOUDS V4.4 RELEASE UPDATED!"
else
  echo "       REN CLOUDS V4.4 RELEASE INSTALLED!"
fi
echo "========================================="
echo "Website    : https://$DOMAIN"
if [[ "$EXISTING_INSTALL" -eq 0 ]]; then
  echo "Admin      : $ADMIN_USER"
  echo "Email      : ${ADMIN_USER}@owner.renclouds.local"
  echo "Password   : $ADMIN_PASS"
  echo "IMPORTANT: Simpan password admin sekarang!"
else
  echo "Akun Owner/Admin tersimpan:"
  "$DIR/venv/bin/python" - "$DATA/store.db" <<'PYADMIN'
import sqlite3, sys
path = sys.argv[1]
try:
    con = sqlite3.connect(path)
    rows = con.execute("SELECT username,email,COALESCE(web_role,role,'user'),COALESCE(badge,'free') FROM users WHERE web_role IN ('owner','admin_web') OR role='admin' ORDER BY id ASC").fetchall()
    con.close()
    if rows:
        for username, email, role, badge in rows:
            print(f"  Username : {username}")
            print(f"  Email    : {email}")
            print(f"  Role     : {role}")
            print(f"  Badge    : {badge}")
            print("  ------------------------------")
    else:
        print("  Tidak ditemukan akun Owner/Admin di database.")
except Exception as exc:
    print(f"  Gagal membaca akun admin: {exc}")
PYADMIN
  echo "Password   : tetap memakai password lama (tidak dapat ditampilkan)"
fi
echo "VIP        : Rp 1.000 (QRIS diatur dari Admin)"
echo "V4.4       : Admin saldo debit · Profile Boost 1M · Gold Promax Chat"
echo "Root Admin : Khusus member VIP terverifikasi"
echo "Ptero      : Location 1 / Nest 5 / Egg 15 (Node diatur Admin)"
echo "Service    : systemctl status $APP"
echo "Logs       : journalctl -u $APP -f"
echo "========================================="
