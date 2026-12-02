#!/usr/bin/env bash
# Second read-only check before moving Marzban. Changes nothing.
#   On the old server:  bash check2.sh old
#   On the new server:  bash check2.sh new <node-ip> [<node-ip> ...]
# Report is printed and saved to /root/check2-<mode>-<host>.txt

MODE="${1:-old}"; shift || true
OUT="/root/check2-$MODE-$(hostname).txt"
sec() { printf '\n==================== %s ====================\n' "$*"; }
have() { command -v "$1" >/dev/null 2>&1; }
mask() {
  sed -E \
    -e 's/^([[:space:]-]*#?[[:space:]]*"?[A-Za-z0-9_.-]*(PASS|SECRET|TOKEN|KEY|PRIVATE|PASSWORD|PWD|SAVED_)[A-Za-z0-9_.-]*"?[[:space:]]*[=:][[:space:]]*).+/\1***/I' \
    -e 's/^(Environment=[A-Za-z0-9_]*(PASS|SECRET|TOKEN|KEY)[A-Za-z0-9_]*=).+/\1***/I' \
    -e 's#(://[^:/@[:space:]]+:)[^@[:space:]]+@#\1***@#g' \
    -e 's#([0-9]{8,10}:)[A-Za-z0-9_-]{30,}#\1***#g'
}

old() {
sec "WHO LISTENS ON 443 / 3000 / 7000 / 8787"
for p in 443 3000 7000 8787; do
  pid=$(ss -Htlpn "sport = :$p" | grep -o 'pid=[0-9]*' | head -1 | cut -d= -f2)
  [ -n "$pid" ] && echo "$p -> pid $pid cwd=$(readlink /proc/$pid/cwd) cmd=$(tr '\0' ' ' </proc/$pid/cmdline | cut -c1-200) cgroup=$(grep -o 'docker-[0-9a-f]\{12\}\|system.slice/[^/]*' /proc/$pid/cgroup | head -1)"
done

sec "LOCAL MARZBAN-NODE CONTAINERS"
ls -la /opt/marzban-node
mask < /opt/marzban-node/docker-compose.yml 2>/dev/null
grep -vE '^\s*(#|$)' /opt/marzban-node/.env 2>/dev/null | mask
for c in $(docker ps --format '{{.Names}}' | grep marzban-node); do
  echo "--- $c"; docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$c" | grep -vE '^(PATH|PYTHON|GPG|LANG)' | mask
  docker logs --tail 5 "$c" 2>&1 | cut -c1-200
done

sec "BACKPACK"
ls -la /etc/backpack /root/BackPack 2>/dev/null
for f in /etc/backpack/*.toml; do echo "--- $f"; grep -vE '^\s*(#|$)' "$f" | mask; done

sec "WHERE XRAY CONNECTIONS COME FROM (right now)"
python3 - <<'PY'
import json, subprocess, collections
c = json.load(open("/var/lib/marzban/xray_config.json"))
ports = {}
for i in c.get("inbounds", []):
    for part in str(i.get("port", "")).split(","):
        part = part.strip()
        if "-" in part:
            a, b = part.split("-"); rng = range(int(a), int(b) + 1)
        elif part.isdigit():
            rng = [int(part)]
        else:
            continue
        for p in rng: ports[p] = i.get("tag")
out = subprocess.run(["ss", "-Htn", "state", "established"], capture_output=True, text=True).stdout
cnt = collections.Counter()
for line in out.splitlines():
    f = line.split()
    if len(f) < 4: continue
    local, peer = f[2], f[3]
    lp = int(local.rsplit(":", 1)[1])
    if lp == 8000:
        cnt[("8000 marzban api/sub", "local" if peer.startswith(("127.", "[::1]", "62.238.")) else "external")] += 1
    if lp in ports:
        src = "local(127/self)" if peer.startswith(("127.", "[::ffff:127.", "62.238.102.201", "[::ffff:62.238.102.201")) else "external"
        cnt[(f"{lp} {ports[lp]}", src)] += 1
for (k, s), n in sorted(cnt.items()):
    print(f"{n:6d}  {s:16s} {k}")
print("xray ports:", ",".join(map(str, sorted(ports))))
PY

sec "IPTABLES (full)"
iptables -S; echo; iptables -t nat -S

sec "MYSQL"
docker exec marzban-mysql-1 sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mysql -uroot -t -e "
SELECT @@version, @@server_id, @@gtid_mode, @@binlog_format, @@log_bin, @@binlog_expire_logs_seconds, @@lower_case_table_names;
SELECT version_num FROM marzban.alembic_version;
SELECT table_name, round((data_length+index_length)/1048576,1) AS MB, table_rows FROM information_schema.tables WHERE table_schema=\"marzban\" ORDER BY MB DESC;
SHOW COLUMNS FROM marzban.admins;
SELECT user, host, plugin FROM mysql.user;"' 2>&1
du -ch /var/lib/marzban/mysql/mysql-bin.* 2>/dev/null | tail -1
du -sh /var/lib/marzban/mysql/marzban 2>/dev/null
docker inspect -f '{{.Config.Image}} {{.Image}} started={{.State.StartedAt}}' marzban-mysql-1 marzban-marzban-1

sec "MARZBAN CLI / MISC FILES"
ls -la /usr/local/bin/marzban /usr/local/bin/marzban-node 2>&1
grep -m3 -iE 'version|repo' /usr/local/bin/marzban 2>/dev/null
grep -vE '^\s*(#|$)' /etc/default/tunnelmanager 2>/dev/null | mask
ls -la /var/lib/tunnelmanager /opt/tunnelmanager 2>/dev/null
grep -rlis marzban /opt/tunnelmanager --include=*.py 2>/dev/null | grep -v venv | head
grep -E '^Environment' /etc/systemd/system/nexra-agent.service | mask
for f in /root/patch_no_unlimited.py /root/patch_welcome_message.py /root/check_certs.py; do echo "--- $f"; head -25 "$f" | mask; done
diff <(grep -vE '^\s*(#|$)' /opt/marzban/.env) <(grep -vE '^\s*(#|$)' /opt/marzban/.env.bak-2026-11-30) | mask

sec "ACME.SH"
for d in /root/.acme.sh/*_ecc /root/.acme.sh/*/; do
  f="$d/$(basename "$d").conf"; [ -f "$f" ] || continue
  echo "--- $(basename "$d")"
  grep -E "^Le_(Domain|Alt|Webroot|Keylength|RealFullChainPath|RealKeyPath|NextRenewTimeStr)=" "$f"
  r=$(grep '^Le_ReloadCmd=' "$f" | sed -E "s/^Le_ReloadCmd='?__ACME_BASE64__START_(.*)__ACME_BASE64__END_'?$/\1/")
  [ -n "$r" ] && echo "Le_ReloadCmd(decoded)=$(echo "$r" | base64 -d 2>/dev/null)"
done
grep -E '^(SAVED_|ACCOUNT_EMAIL|DEFAULT_ACME)' /root/.acme.sh/account.conf 2>/dev/null | mask

sec "DNS: where each domain points"
for d in drdash.nexradns.site sub.nexradns.site dash.nexradns.site mastermanager.nexradns.site nexradns.site \
         tun1.filimo.top sub.filimo.top info.persiasepidtarabar.ir ip.persiasepidtarabar.ir nexragroup.communitymarket.site \
         sub2.myket.pro WeAre.NexraDns.site panel.nexradns.site; do
  printf '%-36s %s\n' "$d" "$(getent ahostsv4 "$d" | awk '{print $1}' | sort -u | tr '\n' ' ')"
done
}

new() {
sec "NEW SERVER"
hostname; uname -m; grep PRETTY_NAME /etc/os-release; nproc; free -h; df -hT -x tmpfs -x devtmpfs -x overlay
ip -4 -br addr; timedatectl 2>/dev/null | grep -E 'synchronized|Time zone'
sec "LISTENING"
ss -tulpnH | awk '{print $1, $5, $7}' | sort -u | head -60
sec "SOFTWARE"
have docker && { docker version --format 'docker {{.Server.Version}}'; docker ps -a --format '{{.Names}} | {{.Image}} | {{.Status}}'; } || echo "docker: not installed"
ls -la /opt /var/lib/marzban 2>&1 | head -30
systemctl list-units --type=service --state=running --no-legend --plain | awk '{print $1}' | head -40
have ufw && ufw status | head -5
echo "iptables rules: $(iptables -S 2>/dev/null | wc -l)"
sec "CAN THIS SERVER REACH THE NODES (62050 / 62051)?"
for ip in "$@"; do
  for p in 62050 62051; do
    if timeout 4 bash -c "echo > /dev/tcp/$ip/$p" 2>/dev/null; then r=open; else r=CLOSED; fi
    echo "$ip:$p $r"
  done
done
sec "INTERNET"
for u in https://registry-1.docker.io/v2/ https://github.com https://api.telegram.org; do
  printf '%-40s %s\n' "$u" "$(curl -s -o /dev/null -m 8 -w '%{http_code}' "$u")"
done
}

case "$MODE" in
  old) old ;;
  new) new "$@" ;;
  *) echo "usage: $0 old | new <node-ip>..."; exit 1 ;;
esac 2>&1 | tee "$OUT"
echo; echo ">>> Saved to $OUT  (nothing was changed)"
