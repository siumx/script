#!/usr/bin/env bash
# GCP Debian 12：系統底層、sing-box 主線 Reality、後備 WS。
# 後備線只聽 127.0.0.1，不明文對外。TLS 由 Cloudflare Tunnel 在邊緣終止。
# 在 VPS 上執行：sudo bash vps-debian-base.sh
# 重跑會沿用已生成的 UUID、Reality 金鑰、short_id、WebSocket 路徑。
# 要換金鑰，先刪除 /root/sing-box-credentials.env 再執行。
set -euo pipefail
umask 077

CREDENTIALS=/root/sing-box-credentials.env
CLIENT_INFO=/root/sing-box-client.txt
DEFAULT_DEST=www.microsoft.com

normalize_host() {
  printf '%s' "$1" | tr -d '[:space:]' | sed -E 's#^https?://##; s#/.*$##; s#:[0-9]+$##'
}

valid_host() {
  [[ "$1" =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,}$ ]]
}

cred_get() {
  local key="$1"
  [[ -f "${CREDENTIALS}" ]] || return 0
  awk -F= -v k="${key}" '$1 == k { print substr($0, index($0, "=") + 1); exit }' "${CREDENTIALS}"
}

cred_upsert() {
  local key="$1" value="$2"
  touch "${CREDENTIALS}"
  chmod 600 "${CREDENTIALS}"
  if grep -q "^${key}=" "${CREDENTIALS}"; then
    sed -i "s|^${key}=.*|${key}=${value}|" "${CREDENTIALS}"
  else
    printf '%s=%s\n' "${key}" "${value}" >> "${CREDENTIALS}"
  fi
}

# ========== Step: 確認 root ==========
if [[ "${EUID}" -ne 0 ]]; then
  echo "請用 root 執行：sudo bash $0" >&2
  exit 1
fi

# ========== Step: 確認 Debian ==========
if [[ ! -r /etc/os-release ]] || ! grep -qi '^ID=debian$' /etc/os-release; then
  echo "這個腳本只適用 Debian。" >&2
  exit 1
fi

# ========== Step: 確認是互動終端 ==========
if [[ ! -t 0 ]]; then
  echo "需要在終端執行，因為要讀取目標站和後備域名。" >&2
  exit 1
fi

# ========== Step: 讀取 Reality 目標站 ==========
last_dest="$(cred_get REALITY_DEST)"
dest_prompt="${last_dest:-${DEFAULT_DEST}}"
while true; do
  read -r -p "Reality 目標站 [${dest_prompt}]: " dest_input
  REALITY_DEST="$(normalize_host "${dest_input:-${dest_prompt}}")"
  if valid_host "${REALITY_DEST}"; then
    break
  fi
  echo "主機名不合法。直接按 Enter 會使用 ${dest_prompt}。"
done
cred_upsert REALITY_DEST "${REALITY_DEST}"
echo "Reality 目標站：${REALITY_DEST}"

# ========== Step: 讀取後備域名 ==========
last_domain="$(cred_get BACKUP_DOMAIN)"
while true; do
  if [[ -n "${last_domain}" ]]; then
    read -r -p "後備域名 [${last_domain}]: " domain_input
    BACKUP_DOMAIN="$(normalize_host "${domain_input:-${last_domain}}")"
  else
    read -r -p "後備域名: " domain_input
    BACKUP_DOMAIN="$(normalize_host "${domain_input}")"
  fi
  if [[ -z "${BACKUP_DOMAIN}" ]]; then
    echo "後備域名不能為空。"
    continue
  fi
  if ! valid_host "${BACKUP_DOMAIN}"; then
    echo "主機名不合法。"
    continue
  fi
  if [[ "${BACKUP_DOMAIN}" == "${REALITY_DEST}" ]]; then
    echo "後備域名不能和 Reality 目標站相同。"
    continue
  fi
  break
done
cred_upsert BACKUP_DOMAIN "${BACKUP_DOMAIN}"
echo "後備域名：${BACKUP_DOMAIN}"
echo "這是 Cloudflare Public Hostname。VPS 上的後備線不使用憑證。"

# ========== Step: 更新系統套件 ==========
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get full-upgrade -y \
  -o Dpkg::Options::="--force-confdef" \
  -o Dpkg::Options::="--force-confold"
apt-get install -y curl openssl unattended-upgrades chrony

# ========== Step: 啟用自動安全更新 ==========
echo 'unattended-upgrades unattended-upgrades/enable_auto_updates boolean true' \
  | debconf-set-selections
dpkg-reconfigure -f noninteractive unattended-upgrades

# ========== Step: 設定 GCP 時間同步 ==========
install -d /etc/chrony/sources.d
cat > /etc/chrony/sources.d/gcp.sources <<'EOF'
server metadata.google.internal prefer iburst
EOF
systemctl enable --now chrony
systemctl restart chrony
chronyc waitsync 30 || true
timedatectl

# ========== Step: 啟用 BBR ==========
cat > /etc/sysctl.d/99-bbr.conf <<'EOF'
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
EOF
modprobe tcp_bbr 2>/dev/null || true
sysctl --system >/dev/null
cc="$(sysctl -n net.ipv4.tcp_congestion_control)"
qdisc="$(sysctl -n net.core.default_qdisc)"
echo "qdisc=${qdisc} congestion=${cc}"
if [[ "${cc}" != "bbr" ]]; then
  echo "BBR 沒有生效。" >&2
  exit 1
fi

# ========== Step: 建立 1GB swap ==========
if ! swapon --show=NAME --noheadings | grep -qx '/swapfile'; then
  if [[ ! -f /swapfile ]]; then
    fallocate -l 1G /swapfile
    chmod 600 /swapfile
    mkswap /swapfile
  fi
  swapon /swapfile
fi
grep -qxF '/swapfile none swap sw 0 0' /etc/fstab \
  || echo '/swapfile none swap sw 0 0' >> /etc/fstab
swapon --show

# ========== Step: 檢查 Reality 目標站支援 HTTP/2 ==========
# Debian 13 的 curl 沒有 %{ssl_version}。--tlsv1.3 能連通就代表這次是 TLS 1.3。
probe="$(curl -sS --tlsv1.3 --http2 --max-time 20 -o /dev/null \
  -w 'http=%{http_version}\n' "https://${REALITY_DEST}")" || {
  echo "連不到 https://${REALITY_DEST}" >&2
  exit 1
}
echo "${probe}"
echo "TLS1.3 OK"
if [[ "${probe}" != http=2 ]]; then
  echo "${REALITY_DEST} 沒有提供 HTTP/2。" >&2
  exit 1
fi

# ========== Step: 安裝 sing-box ==========
# 官方 install.sh 只做一次 dpkg，不會留下 apt 源。
# 計畫之後要用 apt upgrade 更新，所以這裡用官方 deb 源。
install -d -m 755 /etc/apt/keyrings
curl -fsSL https://sing-box.app/gpg.key -o /etc/apt/keyrings/sagernet.asc
chmod a+r /etc/apt/keyrings/sagernet.asc
cat > /etc/apt/sources.list.d/sagernet.sources <<'EOF'
Types: deb
URIs: https://deb.sagernet.org/
Suites: *
Components: *
Enabled: yes
Signed-By: /etc/apt/keyrings/sagernet.asc
EOF
apt-get update
apt-get install -y sing-box
sing-box version

# ========== Step: 生成 UUID ==========
UUID="$(cred_get UUID)"
if [[ -z "${UUID}" ]]; then
  UUID="$(sing-box generate uuid | tr -d '[:space:]')"
  cred_upsert UUID "${UUID}"
  echo "已生成 UUID。"
else
  echo "沿用已有 UUID。"
fi
if [[ ! "${UUID}" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]]; then
  echo "UUID 格式不對：${CREDENTIALS}" >&2
  exit 1
fi

# ========== Step: 生成 Reality 金鑰 ==========
PRIVATE_KEY="$(cred_get PRIVATE_KEY)"
PUBLIC_KEY="$(cred_get PUBLIC_KEY)"
if [[ -z "${PRIVATE_KEY}" && -z "${PUBLIC_KEY}" ]]; then
  keypair="$(sing-box generate reality-keypair)"
  PRIVATE_KEY="$(printf '%s\n' "${keypair}" | sed -n 's/^PrivateKey:[[:space:]]*//p' | tr -d '[:space:]')"
  PUBLIC_KEY="$(printf '%s\n' "${keypair}" | sed -n 's/^PublicKey:[[:space:]]*//p' | tr -d '[:space:]')"
  cred_upsert PRIVATE_KEY "${PRIVATE_KEY}"
  cred_upsert PUBLIC_KEY "${PUBLIC_KEY}"
  echo "已生成 Reality 金鑰。"
elif [[ -z "${PRIVATE_KEY}" || -z "${PUBLIC_KEY}" ]]; then
  echo "金鑰檔不完整：${CREDENTIALS}" >&2
  exit 1
else
  echo "沿用已有 Reality 金鑰。"
fi
if [[ ! "${PRIVATE_KEY}" =~ ^[A-Za-z0-9_-]+$ || ! "${PUBLIC_KEY}" =~ ^[A-Za-z0-9_-]+$ ]]; then
  echo "Reality 金鑰格式不對：${CREDENTIALS}" >&2
  exit 1
fi

# ========== Step: 生成 short_id ==========
SHORT_ID="$(cred_get SHORT_ID)"
if [[ -z "${SHORT_ID}" ]]; then
  SHORT_ID="$(openssl rand -hex 4)"
  cred_upsert SHORT_ID "${SHORT_ID}"
  echo "已生成 short_id。"
else
  echo "沿用已有 short_id。"
fi
if [[ ! "${SHORT_ID}" =~ ^[0-9a-fA-F]{8}$ ]]; then
  echo "short_id 格式不對：${CREDENTIALS}" >&2
  exit 1
fi

# ========== Step: 生成 WebSocket 路徑 ==========
WS_PATH="$(cred_get WS_PATH)"
if [[ -z "${WS_PATH}" ]]; then
  WS_PATH="/ws-$(openssl rand -hex 8)"
  cred_upsert WS_PATH "${WS_PATH}"
  echo "已生成 WebSocket 路徑。"
else
  echo "沿用已有 WebSocket 路徑。"
fi
if [[ ! "${WS_PATH}" =~ ^/ws-[0-9a-f]{16}$ ]]; then
  echo "WebSocket 路徑格式不對：${CREDENTIALS}" >&2
  exit 1
fi

# ========== Step: 寫入 sing-box 設定 ==========
install -d -m 750 /etc/sing-box
extra_json="$(find /etc/sing-box -maxdepth 1 -type f -name '*.json' ! -name 'config.json' -print)"
if [[ -n "${extra_json}" ]]; then
  echo "服務會載入 /etc/sing-box 內全部 json，請先移走：" >&2
  printf '%s\n' "${extra_json}" >&2
  exit 1
fi
cat > /etc/sing-box/config.json <<EOF
{
  "log": { "level": "info", "timestamp": true },
  "inbounds": [
    {
      "type": "vless",
      "tag": "in-reality",
      "listen": "::",
      "listen_port": 443,
      "users": [{ "uuid": "${UUID}", "flow": "xtls-rprx-vision" }],
      "tls": {
        "enabled": true,
        "server_name": "${REALITY_DEST}",
        "reality": {
          "enabled": true,
          "handshake": { "server": "${REALITY_DEST}", "server_port": 443 },
          "private_key": "${PRIVATE_KEY}",
          "short_id": ["${SHORT_ID}"]
        }
      }
    },
    {
      "type": "vless",
      "tag": "in-ws",
      "listen": "127.0.0.1",
      "listen_port": 8443,
      "users": [{ "uuid": "${UUID}" }],
      "transport": { "type": "ws", "path": "${WS_PATH}" }
    }
  ],
  "outbounds": [{ "type": "direct", "tag": "direct" }]
}
EOF
echo "已寫入 /etc/sing-box/config.json"

# ========== Step: 限制設定檔權限 ==========
# 官方服務以 sing-box 使用者執行，640 讓該使用者可讀，其他人不可讀。
chown root:sing-box /etc/sing-box /etc/sing-box/config.json
chmod 750 /etc/sing-box
chmod 640 /etc/sing-box/config.json

# ========== Step: 檢查 sing-box 設定 ==========
sing-box check -c /etc/sing-box/config.json

# ========== Step: 啟動 sing-box ==========
systemctl enable sing-box
systemctl restart sing-box
sleep 1
if ! systemctl is-active --quiet sing-box; then
  systemctl --no-pager --full status sing-box || true
  journalctl -u sing-box -n 40 --no-pager || true
  exit 1
fi
systemctl --no-pager --full status sing-box

# ========== Step: 輸出客戶端參數 ==========
VPS_IP="$(curl -fsS --max-time 5 -H "Metadata-Flavor: Google" \
  http://metadata.google.internal/computeMetadata/v1/instance/network-interfaces/0/access-configs/0/external-ip \
  || true)"
cat > "${CLIENT_INFO}" <<EOF
主線 A
  地址: ${VPS_IP:-（讀不到 GCP 外網 IP，請自行填）}
  埠: 443
  UUID: ${UUID}
  flow: xtls-rprx-vision
  SNI: ${REALITY_DEST}
  Reality 公鑰: ${PUBLIC_KEY}
  short_id: ${SHORT_ID}
  uTLS 指紋: random
  packet encoding: xudp

後備 B
  地址: ${BACKUP_DOMAIN}
  埠: 443
  UUID: ${UUID}
  TLS: 開（客戶端連 Cloudflare，VPS 這端沒有 TLS）
  SNI: ${BACKUP_DOMAIN}
  uTLS 指紋: random
  WebSocket 路徑: ${WS_PATH}
  cloudflared 來源: http://127.0.0.1:8443

私鑰不在這個檔。伺服器私鑰在：
  ${CREDENTIALS}
  /etc/sing-box/config.json
EOF
chmod 600 "${CLIENT_INFO}"
echo
cat "${CLIENT_INFO}"
echo
echo "客戶端參數已寫入 ${CLIENT_INFO}"
echo "SSH 設定沒有修改。目前為："
sshd -T 2>/dev/null | grep -Ei '^(passwordauthentication|kbdinteractiveauthentication|pubkeyauthentication|permitrootlogin) ' || true
if [[ -f /var/run/reboot-required ]]; then
  echo "有套件要求重新開機。確認 sing-box 狀態是 active 之後，再自行 reboot。"
  echo "===== /var/run/reboot-required ====="
  cat /var/run/reboot-required
  if [[ -f /var/run/reboot-required.pkgs ]]; then
    echo "===== 要求重新開機的套件 ====="
    cat /var/run/reboot-required.pkgs
  fi
else
  echo "設定完成。"
fi
