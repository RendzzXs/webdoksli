set -e

MASTER=1135
PIDFILE=/run/nginx.pid

test -r "/proc/$MASTER/cmdline" || {
  echo "Master Nginx tidak ditemukan. Berhenti."
  exit 1
}

CURRENT=$(ps -p "$MASTER" -o args=)
echo "Master: $CURRENT"

test -n "$CURRENT" || exit 1

if [ -e "$PIDFILE" ]; then
  echo "PID file sudah ada. Tidak diubah."
  exit 1
fi

printf '%s\n' "$MASTER" > "$PIDFILE"
chown root:root "$PIDFILE"
chmod 644 "$PIDFILE"

echo "PID file dibuat:"
cat "$PIDFILE"

nginx -t
