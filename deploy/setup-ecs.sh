#!/bin/bash
# One-time ECS bootstrap for DeskDash (Ubuntu 22.04+).
# Usage: sudo bash deploy/setup-ecs.sh
set -euo pipefail

SRC_DIR="$(cd "$(dirname "$0")/.." && pwd)"
INSTALL_DIR="/opt/deskdash"
SERVICE_USER="deskdash"
HTPASSWD="/etc/nginx/.deskdash_htpasswd"

echo "==> 1/5 system packages"
apt-get update -qq
apt-get install -y -qq python3 nginx apache2-utils >/dev/null

echo "==> 2/5 service user"
if ! id -u "$SERVICE_USER" >/dev/null 2>&1; then
    useradd --system --home "$INSTALL_DIR" --shell /usr/sbin/nologin "$SERVICE_USER"
fi

echo "==> 3/5 install files to $INSTALL_DIR"
mkdir -p "$INSTALL_DIR/data"
cp -r "$SRC_DIR/mac-service" "$INSTALL_DIR/"
cp "$SRC_DIR/kindle-plugin/deskdash_config.example.json" "$INSTALL_DIR/"
# Seed todos so the service has a valid file on first start.
if [ ! -f "$INSTALL_DIR/data/todos.json" ]; then
    cat > "$INSTALL_DIR/data/todos.json" <<'JSON'
{"todos":[
 {"id":1,"text":"点这里在电脑上改成你的待办","done":false},
 {"id":2,"text":"待办 2","done":false},
 {"id":3,"text":"待办 3","done":false},
 {"id":4,"text":"待办 4","done":false},
 {"id":5,"text":"待办 5","done":false},
 {"id":6,"text":"待办 6","done":false}
],"updated_at":""}
JSON
fi
chown -R "$SERVICE_USER:$SERVICE_USER" "$INSTALL_DIR"

echo "==> 4/5 Basic Auth credentials"
if [ ! -f "$HTPASSWD" ]; then
    read -rp "Kindle/浏览器登录用户名: " AUTH_USER
    htpasswd -c "$HTPASSWD" "$AUTH_USER"
    chown root:www-data "$HTPASSWD"
    chmod 640 "$HTPASSWD"
else
    echo "htpasswd already exists, keeping it."
fi

echo "==> 5/5 systemd service"
install -m 644 "$SRC_DIR/deploy/deskdash.service" /etc/systemd/system/deskdash.service
systemctl daemon-reload
systemctl enable --now deskdash

echo
echo "Done. Service: systemctl status deskdash"
echo "Now paste deploy/nginx-deskdash.conf into your HTTPS server block,"
echo "then: nginx -t && systemctl reload nginx"
