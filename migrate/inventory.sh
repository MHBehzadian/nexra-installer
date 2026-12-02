#!/usr/bin/env bash
# Read-only inventory of a Marzban server before moving it to another server.
# It changes nothing. Passwords, tokens and keys are masked in the output.
#
#   bash <(curl -fsSL https://raw.githubusercontent.com/MHBehzadian/nexra-installer/refs/heads/claude/pensive-bohr-4azmwd/migrate/inventory.sh)
#
# The report is printed and saved to /root/inventory-<host>-<date>.txt

APP_DIR="${APP_DIR:-/opt/marzban}"
DATA_DIR="${DATA_DIR:-/var/lib/marzban}"
OUT="/root/inventory-$(hostname)-$(date +%Y%m%d-%H%M).txt"

sec() { printf '\n==================== %s ====================\n' "$*"; }
have() { command -v "$1" >/dev/null 2>&1; }
# Mask values of secret-looking keys and passwords inside URLs.
mask() {
  sed -E \
    -e 's/^([[:space:]-]*#?[[:space:]]*"?[A-Za-z0-9_.-]*(PASS|SECRET|TOKEN|KEY|PRIVATE|PASSWORD|PWD)[A-Za-z0-9_.-]*"?[[:space:]]*[=:][[:space:]]*).+/\1***/I' \
    -e 's#(://[^:/@[:space:]]+:)[^@[:space:]]+@#\1***@#g'
}

run() {
sec "SYSTEM"
date -u; hostname; uname -a
grep PRETTY_NAME /etc/os-release
uptime
free -h
df -hT -x tmpfs -x devtmpfs -x overlay
nproc
ip -4 -br addr
ip -6 -br addr | grep -v ' fe80' | head

sec "LISTENING PORTS"
ss -tulpnH 2>/dev/null | awk '{print $1, $5, $7}' | sort -u

sec "RUNNING SERVICES (non-stock)"
systemctl list-units --type=service --state=running --no-legend --plain 2>/dev/null | awk '{print $1}' \
  | grep -vE '^(systemd-|dbus|cron|rsyslog|ssh|getty|serial-getty|polkit|unattended|user@|networkd|snapd|multipathd|qemu-guest|udisks|ModemManager|chrony|irqbalance|packagekit|accounts-daemon|atd|containerd|fwupd|upower|thermald)'

sec "CUSTOM SYSTEMD UNITS"
for f in /etc/systemd/system/*.service /etc/systemd/system/*.timer; do
  [ -f "$f" ] || continue
  echo "--- $f ($(systemctl is-enabled "$(basename "$f")" 2>/dev/null)/$(systemctl is-active "$(basename "$f")" 2>/dev/null))"
  grep -E '^(ExecStart|WorkingDirectory|EnvironmentFile|OnCalendar)=' "$f" | mask
done

sec "DOCKER"
if have docker; then
  docker version --format 'server {{.Server.Version}}' 2>/dev/null
  docker compose version 2>/dev/null
  docker ps -a --format '{{.Names}} | {{.Image}} | {{.Status}} | {{.Ports}}'
  for c in $(docker ps -aq); do
    docker inspect -f '--- {{.Name}} restart={{.HostConfig.RestartPolicy.Name}} net={{.HostConfig.NetworkMode}} project={{index .Config.Labels "com.docker.compose.project"}} dir={{index .Config.Labels "com.docker.compose.project.working_dir"}}{{range .Mounts}}
    mount {{.Source}} -> {{.Destination}}{{end}}' "$c"
  done
  docker volume ls --format '{{.Name}}'
else
  echo "docker not installed"
fi

sec "MARZBAN FILES"
ls -la "$APP_DIR" 2>&1
ls -laR "$APP_DIR/custom" 2>/dev/null
echo "--- docker-compose.yml"; mask < "$APP_DIR/docker-compose.yml" 2>&1
echo "--- .env (active lines, secrets masked)"; grep -vE '^[[:space:]]*(#|$)' "$APP_DIR/.env" 2>/dev/null | mask
echo "--- $DATA_DIR"; du -sh "$DATA_DIR" 2>/dev/null; ls -la "$DATA_DIR" 2>&1
find "$DATA_DIR" -maxdepth 3 \( -path "$DATA_DIR/mysql" -prune \) -o -type f -printf '%10s %TY-%Tm-%Td %p\n' 2>/dev/null | head -80
ls -la /var/lib/mysql /var/lib/marzban/mysql 2>/dev/null | head -5

MC=$(docker ps --format '{{.Names}} {{.Image}}' 2>/dev/null | grep -i 'marzban' | grep -vi node | awk '{print $1}' | head -1)
echo "marzban container: ${MC:-NOT FOUND}"
if [ -n "$MC" ]; then
  sec "MARZBAN APP"
  docker inspect -f 'image={{.Config.Image}} id={{.Image}}' "$MC"
  docker exec "$MC" sh -c 'cat /code/app/__init__.py 2>/dev/null | grep -i version; git -C /code log -1 --format="commit %h %cd" 2>/dev/null'
  docker exec -i "$MC" python3 - <<'PY' 2>&1 | mask
import os
try:
    from sqlalchemy import func
    from app.db.base import SessionLocal
    from app.db import models as m
    s = SessionLocal()
    print("db dialect:", s.bind.dialect.name)
    print("users:", s.query(m.User).count())
    for st, n in s.query(m.User.status, func.count()).group_by(m.User.status).all():
        print("  status", getattr(st, "value", st), n)
    print("admins:", s.query(m.Admin).count())
    if hasattr(m, "Node"):
        print("nodes:")
        for n in s.query(m.Node).all():
            print("  ", n.id, n.name, n.address, n.port, n.api_port, getattr(n.status, "value", n.status), "coef=%s" % n.usage_coefficient)
    print("hosts (what users connect to):")
    for h in s.query(m.ProxyHost).all():
        print("  ", h.inbound_tag, "|", h.remark, "|", h.address, "|", h.port, "| sni=", h.sni, "| host=", h.host, "| security=", getattr(h.security, "value", h.security), "| disabled=", getattr(h, "is_disabled", None))
    print("tables:", sorted(s.bind.dialect.get_table_names(s.connection())))
except Exception as e:
    print("db query failed:", repr(e))
PY
fi

sec "XRAY CONFIG (no keys)"
XJ="$DATA_DIR/xray_config.json"
if [ -f "$XJ" ] && have python3; then
python3 - "$XJ" <<'PY'
import json, sys
c = json.load(open(sys.argv[1]))
for i in c.get("inbounds", []):
    ss = i.get("streamSettings", {}) or {}
    sec = ss.get("security", "none")
    line = [i.get("tag"), str(i.get("listen", "")), str(i.get("port")), i.get("protocol"), ss.get("network", "tcp"), sec]
    if sec == "reality":
        r = ss.get("realitySettings", {})
        line += ["dest=%s" % r.get("dest"), "sni=%s" % r.get("serverNames")]
    if sec == "tls":
        line += ["certs=%s" % [x.get("certificateFile") for x in ss.get("tlsSettings", {}).get("certificates", [])]]
    print(" | ".join(map(str, line)))
print("outbounds:", [(o.get("tag"), o.get("protocol")) for o in c.get("outbounds", [])])
print("routing rules:", len(c.get("routing", {}).get("rules", [])))
PY
else
  ls -la "$XJ" 2>&1
fi

sec "WEB SERVERS / PROXIES"
for d in nginx haproxy caddy; do have $d && echo "$d: $(systemctl is-active $d 2>/dev/null)"; done
grep -rhE '^\s*(server_name|listen|proxy_pass|root|ssl_certificate)\b' /etc/nginx/sites-enabled /etc/nginx/conf.d /etc/nginx/stream.d 2>/dev/null | sed 's/^\s*//' | sort | uniq -c
grep -vE '^\s*(#|$)' /etc/haproxy/haproxy.cfg 2>/dev/null | mask | head -80
grep -vE '^\s*(#|$)' /etc/caddy/Caddyfile 2>/dev/null | head -40

sec "CERTIFICATES"
ls -la /etc/letsencrypt/live 2>/dev/null
have certbot && certbot certificates 2>/dev/null | grep -E 'Certificate Name|Domains|Expiry'
ls -d /root/.acme.sh/*/ 2>/dev/null
find "$DATA_DIR" /root /etc/ssl/private /opt -maxdepth 3 \( -name '*.pem' -o -name '*.crt' -o -name '*.key' -o -name '*.cer' \) 2>/dev/null | grep -v '/.acme.sh/' | head -40

sec "CRON"
crontab -l 2>/dev/null | grep -vE '^\s*(#|$)' | mask
for f in /etc/cron.d/*; do [ -f "$f" ] && { echo "--- $f"; grep -vE '^\s*(#|$)' "$f" | mask; }; done

sec "DATABASES ON HOST"
have mysql && mysql -N -e "select table_schema, round(sum(data_length+index_length)/1048576,1) as MB from information_schema.tables group by table_schema" 2>&1 | head -20
have psql && echo "postgres present"

sec "OTHER SOFTWARE (to decide what moves)"
ls -la /opt /root 2>/dev/null
ls /var/www /var/www/html 2>/dev/null
ls -d /usr/local/x-ui /etc/x-ui 2>/dev/null && echo "3x-ui present: $(systemctl is-active x-ui 2>/dev/null)"
systemctl list-unit-files --no-legend 2>/dev/null | grep -iE 'backhaul|hector|x-ui|nexra|mirza|bot|agent|warp|tunnel|gost|haproxy|wg-quick'
find / -maxdepth 4 -iname '*hector*' -not -path '/proc/*' 2>/dev/null | head
find / -maxdepth 3 -iname '*backhaul*' -not -path '/proc/*' 2>/dev/null | head
have pm2 && pm2 ls 2>/dev/null
screen -ls 2>/dev/null; tmux ls 2>/dev/null

sec "NETWORK / FIREWALL / TUNING"
have ufw && ufw status verbose 2>/dev/null
echo "iptables rules: $(iptables -S 2>/dev/null | wc -l), nat: $(iptables -t nat -S 2>/dev/null | wc -l)"
iptables -t nat -S 2>/dev/null | grep -v '^-P' | grep -viE 'docker' | head -20
have nft && nft list tables 2>/dev/null
sysctl net.ipv4.ip_forward net.core.default_qdisc net.ipv4.tcp_congestion_control fs.file-max 2>/dev/null
grep -hvE '^\s*(#|$)' /etc/sysctl.conf /etc/sysctl.d/*.conf 2>/dev/null | sort -u | head -40
grep -vE '^\s*(#|$)' /etc/security/limits.conf 2>/dev/null | head
grep -vE '^\s*(#|$)|localhost|ip6-' /etc/hosts
cat /etc/resolv.conf | grep -v '^#'
}

run 2>&1 | tee "$OUT"
echo
echo ">>> Saved to $OUT  (nothing on the server was changed)"
