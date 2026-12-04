#!/usr/bin/env bash
# GCP Debian 12：系統底層、sing-box 主線 Reality、後備 WS。
# 後備線只聽 127.0.0.1，不明文對外。TLS 由 Cloudflare Tunnel 在邊緣終止。
# 在 VPS 上執行：sudo bash vps-setup.sh
# 重跑會沿用已生成的 UUID、Reality 金鑰、short_id、WebSocket 路徑。
# 若 /root/sing-box-credentials.env 已存在，可選擇刪除它並重新生成全部憑證。
# 目標站、線路 1 名稱和線路 2 域名會留著。客戶端 txt、client-reality.json、client-ws.json 每次都會重寫。
set -euo pipefail
umask 077

CREDENTIALS="/root/sing-box-credentials.env"
CLIENT_INFO="/root/sing-box-client.txt"
CLIENT_VLESS="/root/client-reality.json"
CLIENT_WS="/root/client-ws.json"
DEFAULT_DEST=www.microsoft.com

normalize_host() {
  printf '%s' "$1" | tr -d '[:space:]' | sed -E 's#^https?://##; s#/.*$##; s#:[0-9]+$##'
}

valid_host() {
  [[ "$1" =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,}$ ]]
}

fetch_vps_ip() {
  curl -fsS --max-time 5 -H "Metadata-Flavor: Google" \
    http://metadata.google.internal/computeMetadata/v1/instance/network-interfaces/0/access-configs/0/external-ip \
    2>/dev/null | tr -d '[:space:]' || true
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
  echo "需要在終端執行，因為要讀取目標站和兩條線路的域名。" >&2
  exit 1
fi

# ========== Step: 已有憑證時可整份刪除 ==========
# 目標站和兩條線路的域名寫回，後面的提問才有原值。其餘憑證由後面的生成步驟重做。
if [[ -f "${CREDENTIALS}" ]]; then
  while true; do
    read -r -p "刪除 ${CREDENTIALS} 並重新生成 UUID、金鑰、short_id、WebSocket 路徑？[y/N] " rotate_input
    case "${rotate_input}" in
      y|Y)
        saved_dest="$(cred_get REALITY_DEST)"
        saved_server="$(cred_get REALITY_SERVER)"
        saved_domain="$(cred_get BACKUP_DOMAIN)"
        rm -f "${CREDENTIALS}"
        [[ -n "${saved_dest}" ]] && cred_upsert REALITY_DEST "${saved_dest}"
        [[ -n "${saved_server}" ]] && cred_upsert REALITY_SERVER "${saved_server}"
        [[ -n "${saved_domain}" ]] && cred_upsert BACKUP_DOMAIN "${saved_domain}"
        echo "已刪除憑證檔。將重新生成 UUID、Reality 金鑰、short_id、WebSocket 路徑。"
        break
        ;;
      n|N|"")
        echo "沿用已有憑證。"
        break
        ;;
      *)
        echo "請輸入 y 或 n。"
        ;;
    esac
  done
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

# ========== Step: 讀取線路 1 的客戶端位址 ==========
# 留空使用 VPS IP。已記住時直接按 Enter 沿用；輸入 clear 會重新取 IP。SNI 仍是上面的目標站。
VPS_IP=""
last_server="$(cred_get REALITY_SERVER)"
while true; do
  if [[ -n "${last_server}" ]]; then
    read -r -p "線路1 - reality: [${last_server}]（clear 重新取得 IP） " server_input
  else
    read -r -p "線路1 - reality:（留空使用 IP） " server_input
  fi
  server_input="$(normalize_host "${server_input}")"
  if [[ "${server_input}" == "clear" ]]; then
    if [[ -z "${last_server}" ]]; then
      echo "沒有已記住的線路1。"
      continue
    fi
    VPS_IP="$(fetch_vps_ip)"
    if [[ -z "${VPS_IP}" ]]; then
      echo "讀不到 GCP 外網 IP。"
      continue
    fi
    REALITY_SERVER="${VPS_IP}"
    break
  fi
  if [[ -z "${server_input}" && -n "${last_server}" ]]; then
    REALITY_SERVER="${last_server}"
    break
  fi
  if [[ -z "${server_input}" ]]; then
    VPS_IP="$(fetch_vps_ip)"
    if [[ -z "${VPS_IP}" ]]; then
      echo "讀不到 GCP 外網 IP。"
      continue
    fi
    REALITY_SERVER="${VPS_IP}"
    break
  fi
  REALITY_SERVER="${server_input}"
  if ! valid_host "${REALITY_SERVER}"; then
    if [[ -n "${last_server}" ]]; then
      echo "主機名不合法。直接按 Enter 沿用 ${last_server}，輸入 clear 重新取得 IP。"
    else
      echo "主機名不合法。直接按 Enter 會使用 VPS IP。"
    fi
    continue
  fi
  if [[ "${REALITY_SERVER}" == "${REALITY_DEST}" ]]; then
    echo "線路1 - reality 不能和 Reality 目標站相同。"
    continue
  fi
  break
done
cred_upsert REALITY_SERVER "${REALITY_SERVER}"
echo "線路1 - reality：${REALITY_SERVER}"

# ========== Step: 讀取線路 2 的域名 ==========
last_domain="$(cred_get BACKUP_DOMAIN)"
while true; do
  if [[ -n "${last_domain}" ]]; then
    read -r -p "線路2 - ws: [${last_domain}] " domain_input
    BACKUP_DOMAIN="$(normalize_host "${domain_input:-${last_domain}}")"
  else
    read -r -p "線路2 - ws: " domain_input
    BACKUP_DOMAIN="$(normalize_host "${domain_input}")"
  fi
  if [[ -z "${BACKUP_DOMAIN}" ]]; then
    echo "線路2 - ws 不能為空。"
    continue
  fi
  if ! valid_host "${BACKUP_DOMAIN}"; then
    echo "主機名不合法。"
    continue
  fi
  if [[ "${BACKUP_DOMAIN}" == "${REALITY_DEST}" ]]; then
    echo "線路2 - ws 不能和 Reality 目標站相同。"
    continue
  fi
  if [[ "${BACKUP_DOMAIN}" == "${REALITY_SERVER}" ]]; then
    echo "線路2 - ws 不能和線路1 - reality 相同。"
    continue
  fi
  break
done
cred_upsert BACKUP_DOMAIN "${BACKUP_DOMAIN}"
echo "線路2 - ws：${BACKUP_DOMAIN}"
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
if [[ -z "${VPS_IP}" ]]; then
  VPS_IP="$(fetch_vps_ip)"
fi
cat > "${CLIENT_INFO}" <<EOF
主線 A
  地址: ${REALITY_SERVER}
  灰雲 A 記錄指向: ${VPS_IP:-（讀不到 GCP 外網 IP，請自行填）}
  埠: 443
  UUID: ${UUID}
  flow: xtls-rprx-vision
  SNI: ${REALITY_DEST}
  Reality 公鑰: ${PUBLIC_KEY}
  short_id: ${SHORT_ID}
  uTLS 指紋: chrome
  packet encoding: xudp

後備 B
  地址: ${BACKUP_DOMAIN}
  埠: 443
  UUID: ${UUID}
  TLS: 開（客戶端連 Cloudflare，VPS 這端沒有 TLS）
  SNI: ${BACKUP_DOMAIN}
  uTLS 指紋: chrome
  packet encoding: xudp
  WebSocket 路徑: ${WS_PATH}
  cloudflared 來源: http://127.0.0.1:8443

#vim /etc/config/homeproxy 修改config區塊
config homeproxy 'config'
	option main_node 'urltest'
	option main_udp_node 'same'
	option dns_server '1.1.1.1'
	option routing_mode 'gfwlist'
	option proxy_mode 'redirect_tproxy'
	option ipv6_support '0'
	option log_level 'warn'
	list main_urltest_nodes 'pri'
	list main_urltest_nodes 'sec'

#vim /etc/config/homeproxy 新增node區塊
config node 'pri'
	option label 'pri'
	option type 'vless'
	option address '${REALITY_SERVER}'
	option port '443'
	option uuid '${UUID}'
	option vless_flow 'xtls-rprx-vision'
	option packet_encoding 'xudp'
	option tls '1'
	option tls_sni '${REALITY_DEST}'
	option tls_utls 'chrome'
	option tls_reality '1'
	option tls_reality_public_key '${PUBLIC_KEY}'
	option tls_reality_short_id '${SHORT_ID}'

config node 'sec'
	option label 'sec'
	option type 'vless'
	option address '${BACKUP_DOMAIN}'
	option port '443'
	option uuid '${UUID}'
	option transport 'ws'
	option ws_path '${WS_PATH}'
	option packet_encoding 'xudp'
	option tls '1'
	option tls_sni '${BACKUP_DOMAIN}'
	option tls_utls 'chrome'

私鑰不在這個檔。伺服器私鑰在：
  ${CREDENTIALS}
  /etc/sing-box/config.json
EOF
chmod 600 "${CLIENT_INFO}"
cat > "${CLIENT_VLESS}" <<EOF
{
  "log": { "level": "info", "timestamp": true },
  "inbounds": [
    { "type": "mixed", "listen": "0.0.0.0", "listen_port": 2080 }
  ],
  "outbounds": [
    {
      "type": "vless",
      "tag": "proxy",
      "server": "${REALITY_SERVER}",
      "server_port": 443,
      "uuid": "${UUID}",
      "flow": "xtls-rprx-vision",
      "packet_encoding": "xudp",
      "tls": {
        "enabled": true,
        "server_name": "${REALITY_DEST}",
        "utls": { "enabled": true, "fingerprint": "chrome" },
        "reality": {
          "enabled": true,
          "public_key": "${PUBLIC_KEY}",
          "short_id": "${SHORT_ID}"
        }
      }
    }
  ]
}
EOF
cat > "${CLIENT_WS}" <<EOF
{
  "log": { "level": "info", "timestamp": true },
  "inbounds": [
    { "type": "mixed", "listen": "0.0.0.0", "listen_port": 2080 }
  ],
  "outbounds": [
    {
      "type": "vless",
      "tag": "proxy",
      "server": "${BACKUP_DOMAIN}",
      "server_port": 443,
      "uuid": "${UUID}",
      "packet_encoding": "xudp",
      "tls": {
        "enabled": true,
        "server_name": "${BACKUP_DOMAIN}",
        "utls": { "enabled": true, "fingerprint": "chrome" }
      },
      "transport": {
        "type": "ws",
        "path": "${WS_PATH}"
      }
    }
  ]
}
EOF
chmod 600 "${CLIENT_VLESS}" "${CLIENT_WS}"
echo
cat "${CLIENT_INFO}"
echo
echo "客戶端參數已寫入 ${CLIENT_INFO}"
echo "主線測試已寫入 ${CLIENT_VLESS}"
echo "後備測試已寫入 ${CLIENT_WS}"
echo "兩份都聽 2080。複製回本機的 openwrt/ 後分開掛載，不要同時用同一個埠。"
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
