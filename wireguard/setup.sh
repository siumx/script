#!/usr/bin/env bash
# WireGuard Server 安裝及 Client 配置生成。
# 適用於 Ubuntu。VPN IPv4 網段固定使用 /24。VPN IPv6 固定 fd66:66:66::/64。
# 沒有 /etc/wireguard/wg0.conf 時新安裝；已有則沿用 Port、網段與 Server 金鑰，只新增 Peer。
# 詢問與確認都在修改系統之前。直接按 Enter 會取消。
# 在 VPS 上執行：sudo bash setup.sh
set -euo pipefail
umask 077

WG_CONFIG=/etc/wireguard/wg0.conf
DNSMASQ_CONFIG=/etc/dnsmasq.d/wireguard.conf

set_vpn_network() {
  local network_address="${1%/24}"
  local first second third fourth

  if [[ "${1}" == "${network_address}" ]]; then
    echo "VPN IPv4 網段必須使用 /24" >&2
    return 1
  fi

  IFS=. read -r first second third fourth <<< "${network_address}"

  for octet in "${first}" "${second}" "${third}" "${fourth}"; do
    if ! [[ "${octet}" =~ ^[0-9]+$ ]] || [[ "$((10#${octet}))" -gt 255 ]]; then
      echo "VPN IPv4 網段格式錯誤" >&2
      return 1
    fi
  done

  first=$((10#${first}))
  second=$((10#${second}))
  third=$((10#${third}))
  fourth=$((10#${fourth}))

  if [[ "${fourth}" -ne 0 ]]; then
    echo "請輸入 /24 網段位址，例如 10.66.66.0/24" >&2
    return 1
  fi

  VPN_NETWORK="${first}.${second}.${third}.0/24"
  VPN_PREFIX="${first}.${second}.${third}."
  SERVER_IP="${VPN_PREFIX}1"
}

# ========== Step: 確認 root ==========
if [[ "${EUID}" -ne 0 ]]; then
  echo "請用 root 執行：sudo bash $0" >&2
  exit 1
fi

# ========== Step: 確認輸出目錄 ==========
OUTPUT_USER="${SUDO_USER:-root}"
OUTPUT_HOME="$(getent passwd "${OUTPUT_USER}" | cut -d: -f6)"
if [[ -z "${OUTPUT_HOME}" ]]; then
  echo "找不到 ${OUTPUT_USER} 的家目錄" >&2
  exit 1
fi

CLIENT_DIR="${OUTPUT_HOME}/wireguard-client"

exec 9>/run/lock/wireguard-client.lock
if ! flock -n 9; then
  echo "另一份 WireGuard 腳本正在執行" >&2
  exit 1
fi

if [[ -L "${WG_CONFIG}" || -L "${CLIENT_DIR}" ]]; then
  echo "配置及輸出目錄不可使用符號連結" >&2
  exit 1
fi

# ========== Step: 確認是互動終端 ==========
if [[ ! -t 0 ]]; then
  echo "需要在終端執行，因為要讀取 WireGuard 設定。" >&2
  exit 1
fi

# ========== Step: 偵測既有 wg0 ==========
if [[ -f "${WG_CONFIG}" ]]; then
  MODE=add-peer
  SERVER_IP="$(sed -nE 's/^Address[[:space:]]*=[[:space:]]*([0-9.]+)\/24,[[:space:]]*fd66:66:66::1\/64[[:space:]]*$/\1/p' "${WG_CONFIG}")"
  WG_PORT="$(sed -nE 's/^ListenPort[[:space:]]*=[[:space:]]*([0-9]+)[[:space:]]*$/\1/p' "${WG_CONFIG}")"
  SERVER_PRIVATE_KEY="$(sed -nE 's/^PrivateKey[[:space:]]*=[[:space:]]*([^[:space:]]+)[[:space:]]*$/\1/p' "${WG_CONFIG}")"

  if [[ -z "${SERVER_IP}" || -z "${WG_PORT}" || -z "${SERVER_PRIVATE_KEY}" ]]; then
    echo "無法讀取既有 wg0 的 Address、ListenPort 或 PrivateKey" >&2
    exit 1
  fi

  configured_server_ip="${SERVER_IP}"
  set_vpn_network "${SERVER_IP%.*}.0/24" || exit 1
  if [[ "${configured_server_ip}" != "${SERVER_IP}" ]]; then
    echo "既有 wg0 的 Server IPv4 必須是 /24 網段的 .1" >&2
    exit 1
  fi

  echo "偵測到 wg0.conf，進入新增 Peer。"
  echo "沿用既有 UDP Port、VPN IPv4 網段與 Server 金鑰。"
else
  MODE=install
  echo "未偵測到 wg0.conf，將新安裝。"
fi

# ========== Step: 讀取 Server 設定 ==========
if [[ "${MODE}" == "install" ]]; then
  while true; do
    read -r -p "UDP Port [51820]: " port_input
    WG_PORT="${port_input:-51820}"
    if [[ ! "${WG_PORT}" =~ ^[0-9]{1,5}$ ]]; then
      echo "UDP Port 必須是 1–65535"
      continue
    fi
    WG_PORT=$((10#${WG_PORT}))
    if [[ "${WG_PORT}" -lt 1 || "${WG_PORT}" -gt 65535 ]]; then
      echo "UDP Port 必須是 1–65535"
      continue
    fi
    break
  done

  DEFAULT_INTERFACE="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i=1; i<=NF; i++) if ($i=="dev") {print $(i+1); exit}}' || true)"
  while true; do
    if [[ -n "${DEFAULT_INTERFACE}" ]]; then
      read -r -p "公網出口介面 [${DEFAULT_INTERFACE}]: " iface_input
      WAN_INTERFACE="${iface_input:-${DEFAULT_INTERFACE}}"
    else
      read -r -p "公網出口介面: " iface_input
      WAN_INTERFACE="${iface_input}"
    fi
    if [[ "${WAN_INTERFACE}" =~ ^[a-zA-Z0-9_.:-]+$ ]] && ip link show dev "${WAN_INTERFACE}" >/dev/null 2>&1; then
      break
    fi
    echo "找不到網路介面 ${WAN_INTERFACE}"
  done

  while true; do
    read -r -p "VPN IPv4 網段 [10.66.66.0/24]: " network_input
    if ! set_vpn_network "${network_input:-10.66.66.0/24}"; then
      continue
    fi
    if ip -4 route show | grep -Fq "${VPN_PREFIX}0/24"; then
      echo "${VPN_NETWORK} 已存在於路由表"
      continue
    fi
    break
  done
fi

# ========== Step: 讀取 Endpoint ==========
DETECTED_ENDPOINT=""
if command -v curl >/dev/null 2>&1; then
  DETECTED_ENDPOINT="$(curl -4fsS --connect-timeout 3 --max-time 8 https://api.ipify.org || true)"
fi
if ! [[ "${DETECTED_ENDPOINT}" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
  DETECTED_ENDPOINT=""
fi

while true; do
  if [[ -n "${DETECTED_ENDPOINT}" ]]; then
    read -r -p "Server 公網 IP／網域 [${DETECTED_ENDPOINT}]: " endpoint_input
    ENDPOINT="${endpoint_input:-${DETECTED_ENDPOINT}}"
  else
    read -r -p "Server 公網 IP／網域: " endpoint_input
    ENDPOINT="${endpoint_input}"
  fi
  if [[ "${ENDPOINT}" =~ ^[a-zA-Z0-9]([a-zA-Z0-9.-]*[a-zA-Z0-9])?$ ]]; then
    break
  fi
  echo "請輸入 IPv4 或網域，不包含協定及 Port"
done

# ========== Step: 讀取 Client 名稱 ==========
while true; do
  read -r -p "Client 名稱（空格分隔，例如 mac iphone ipad）: " CLIENT_NAMES_INPUT
  read -r -a CLIENT_NAMES <<< "${CLIENT_NAMES_INPUT}"

  if [[ "${#CLIENT_NAMES[@]}" -eq 0 ]]; then
    echo "至少輸入一個 Client 名稱"
    continue
  fi

  unset used_names
  declare -A used_names
  names_ok=1
  for client_name in "${CLIENT_NAMES[@]}"; do
    if ! [[ "${client_name}" =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]{0,14}$ ]]; then
      echo "${client_name} 不是有效名稱；只可使用英數字、底線及連字號"
      names_ok=0
      break
    fi

    lowercase_name="${client_name,,}"
    if [[ -n "${used_names[${lowercase_name}]+yes}" ]]; then
      echo "Client 名稱重複：${client_name}"
      names_ok=0
      break
    fi
    used_names[${lowercase_name}]=1

    if [[ -e "${CLIENT_DIR}/${client_name}.conf" || -L "${CLIENT_DIR}/${client_name}.conf" ]]; then
      echo "${client_name}.conf 已存在"
      names_ok=0
      break
    fi

    if [[ -f "${WG_CONFIG}" ]] && grep -Eiq "^#[[:space:]]*${client_name}[[:space:]]*$" "${WG_CONFIG}"; then
      echo "wg0.conf 已有 Client：${client_name}"
      names_ok=0
      break
    fi
  done

  if [[ "${names_ok}" -ne 1 ]]; then
    continue
  fi

  CLIENT_IPS=()
  for host_number in {2..254}; do
    client_ip="${VPN_PREFIX}${host_number}"
    if [[ -f "${WG_CONFIG}" ]] && grep -Fq "${client_ip}/32" "${WG_CONFIG}"; then
      continue
    fi
    CLIENT_IPS+=("${client_ip}")
    if [[ "${#CLIENT_IPS[@]}" -eq "${#CLIENT_NAMES[@]}" ]]; then
      break
    fi
  done

  if [[ "${#CLIENT_IPS[@]}" -ne "${#CLIENT_NAMES[@]}" ]]; then
    echo "${VPN_NETWORK} 沒有足夠的 Client IP"
    continue
  fi
  break
done

# ========== Step: 確認執行 ==========
echo
if [[ "${MODE}" == "install" ]]; then
  echo "模式：新安裝"
else
  echo "模式：新增 Peer"
fi
echo "UDP Port：${WG_PORT}"
if [[ "${MODE}" == "install" ]]; then
  echo "公網出口介面：${WAN_INTERFACE}"
fi
echo "VPN IPv4 網段：${VPN_NETWORK}"
echo "Server IP：${SERVER_IP}"
echo "Endpoint：${ENDPOINT}"
echo "Client："
for index in "${!CLIENT_NAMES[@]}"; do
  echo "  ${CLIENT_NAMES[${index}]}  ${CLIENT_IPS[${index}]}"
done
echo
read -r -p "確認執行？ [y/N]: " confirm
if [[ ! "${confirm}" =~ ^[Yy]$ ]]; then
  echo "已取消。"
  exit 0
fi

# ========== Step: 安裝 WireGuard 與 dnsmasq ==========
if [[ "${MODE}" == "install" ]]; then
  apt-get update
  apt-get install -y wireguard dnsmasq
fi

# ========== Step: 建立 wg0 ==========
if [[ "${MODE}" == "install" ]]; then
  install -d -m 700 /etc/wireguard
  SERVER_PRIVATE_KEY="$(wg genkey)"

  cat > "${WG_CONFIG}" <<EOF
[Interface]
Address = ${SERVER_IP}/24, fd66:66:66::1/64
ListenPort = ${WG_PORT}
PrivateKey = ${SERVER_PRIVATE_KEY}
PostUp = iptables -A FORWARD -i %i -j ACCEPT; iptables -A FORWARD -o %i -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT; iptables -t nat -A POSTROUTING -s ${VPN_NETWORK} -o ${WAN_INTERFACE} -j MASQUERADE; ip6tables -I FORWARD 1 -i %i -j REJECT
PostDown = iptables -D FORWARD -i %i -j ACCEPT; iptables -D FORWARD -o %i -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT; iptables -t nat -D POSTROUTING -s ${VPN_NETWORK} -o ${WAN_INTERFACE} -j MASQUERADE; ip6tables -D FORWARD -i %i -j REJECT
EOF

  chmod 600 "${WG_CONFIG}"
fi

# ========== Step: 設定 IPv4 Forwarding ==========
if [[ "${MODE}" == "install" ]]; then
  echo "net.ipv4.ip_forward=1" > /etc/sysctl.d/99-wireguard.conf
  sysctl --system
fi

# ========== Step: 設定 dnsmasq ==========
if [[ "${MODE}" == "install" ]]; then
  cat > "${DNSMASQ_CONFIG}" <<EOF
interface=wg0
listen-address=${SERVER_IP}
bind-dynamic
filter-AAAA
server=1.1.1.1
EOF

  dnsmasq --test
fi

# ========== Step: 啟用 WireGuard 與 dnsmasq ==========
if [[ "${MODE}" == "install" ]]; then
  systemctl enable --now wg-quick@wg0
  systemctl enable dnsmasq
  systemctl restart dnsmasq
fi

# ========== Step: 開放 UDP Port ==========
if [[ "${MODE}" == "install" ]] && command -v ufw >/dev/null 2>&1 && ufw status | grep -q '^Status: active'; then
  ufw allow "${WG_PORT}/udp"
fi

# ========== Step: 備份 wg0.conf ==========
backup_file="$(mktemp /etc/wireguard/wg0.conf.backup.XXXXXX)"
cp -p "${WG_CONFIG}" "${backup_file}"
sed -i '/^SaveConfig[[:space:]]*=/d' "${WG_CONFIG}"
echo "Server 配置已備份至 ${backup_file}"

# ========== Step: 生成 Client 配置 ==========
SERVER_PUBLIC_KEY="$(printf '%s\n' "${SERVER_PRIVATE_KEY}" | wg pubkey)"
install -d -m 700 -o "${OUTPUT_USER}" "${CLIENT_DIR}"

for index in "${!CLIENT_NAMES[@]}"; do
  client_name="${CLIENT_NAMES[${index}]}"
  client_ip="${CLIENT_IPS[${index}]}"
  host_number="${client_ip##*.}"
  client_private_key="$(wg genkey)"
  client_public_key="$(printf '%s\n' "${client_private_key}" | wg pubkey)"

  echo "建立 ${client_name} (${client_ip})"

  cat >> "${WG_CONFIG}" <<EOF

[Peer]
# ${client_name}
PublicKey = ${client_public_key}
AllowedIPs = ${client_ip}/32, fd66:66:66::${host_number}/128
EOF

  cat > "${CLIENT_DIR}/${client_name}.conf" <<EOF
# ${client_name}
[Interface]
PrivateKey = ${client_private_key}
Address = ${client_ip}/32, fd66:66:66::${host_number}/128
DNS = ${SERVER_IP}
MTU = 1280

[Peer]
PublicKey = ${SERVER_PUBLIC_KEY}
Endpoint = ${ENDPOINT}:${WG_PORT}
AllowedIPs = 0.0.0.0/0, ::/0
PersistentKeepalive = 25
EOF

  chmod 600 "${CLIENT_DIR}/${client_name}.conf"
  chown "${OUTPUT_USER}" "${CLIENT_DIR}/${client_name}.conf"
done

chmod 600 "${WG_CONFIG}"

# ========== Step: 重啟服務 ==========
systemctl enable dnsmasq
systemctl restart dnsmasq
systemctl enable wg-quick@wg0
systemctl restart wg-quick@wg0

# ========== Step: 輸出結果 ==========
echo
echo "WireGuard 配置完成。"
echo
echo "Client 配置檔案："
for client_name in "${CLIENT_NAMES[@]}"; do
  echo "  ${CLIENT_DIR}/${client_name}.conf"
done
echo
echo "下一步："
echo "1. 在各 Client 下載屬於自己的 .conf 檔案。"
echo "2. 開啟 Client 端的 WireGuard 軟件。"
echo "3. 選擇「Import tunnel(s) from file」，匯入對應的 .conf 檔案。"
echo "4. 每台 Client 必須使用各自的配置，不要共用同一個 .conf。"
echo
echo "請確認雲端 Security Group 已允許 UDP ${WG_PORT}"
