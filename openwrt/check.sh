#!/usr/bin/env bash
# Reality 目標站檢查。可一次傳多個主機名。
# ./check.sh www.ntu.edu.tw www.nthu.edu.tw
# ponytail: CDN 只認 cloudflare、cloudfront、akamai 的回應標頭。沒送這些標頭的共享節點會被當成合格。
LC_ALL=C

TLS_MAX=0.08

lower() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

normalize_host() {
  local h="$1"
  h="${h#http://}"
  h="${h#https://}"
  h="${h%%/*}"
  h="${h%%:*}"
  printf '%s' "$h"
}

http_ok() {
  [[ "$1" == "2" || "$1" == "2.0" ]]
}

http_label() {
  case "$1" in
    1.0) printf 'HTTP/1.0' ;;
    1.1) printf 'HTTP/1.1' ;;
    2|2.0) printf 'HTTP/2' ;;
    3|3.0) printf 'HTTP/3' ;;
    *) printf 'fail' ;;
  esac
}

tls_ok() {
  awk -v t="$1" -v max="$2" 'BEGIN { exit !((t+0) > 0 && (t+0) < (max+0)) }'
}

redirect_host() {
  local url="$1" host
  [[ -n "$url" ]] || return 0
  host="${url#*://}"
  host="${host%%/*}"
  host="${host%%\?*}"
  host="${host%%:*}"
  printf '%s' "$host"
}

detect_cdn() {
  local line low
  while IFS= read -r line; do
    line="${line%$'\r'}"
    low="$(lower "$line")"
    case "$low" in
      cf-ray:*|server:*cloudflare*) printf 'cloudflare'; return ;;
      x-amz-cf-pop:*|via:*cloudfront*|x-cache:*cloudfront*) printf 'cloudfront'; return ;;
      server:*akamai*|x-akamai*) printf 'akamai'; return ;;
    esac
  done <<<"$1"
}

paint() {
  local ok="$1" text="$2"
  if [[ "$ok" -eq 1 ]]; then
    printf '\033[32m%s\033[0m\n' "$text"
  else
    printf '\033[31m%s\033[0m\n' "$text"
  fi
}

self_check() {
  local fail=0
  http_ok 2 || fail=1
  http_ok 1.1 && fail=1
  http_ok 0 && fail=1
  [[ "$(http_label 1.1)" == "HTTP/1.1" ]] || fail=1
  [[ "$(http_label 2)" == "HTTP/2" ]] || fail=1
  [[ "$(http_label 3)" == "HTTP/3" ]] || fail=1
  [[ "$(http_label 0)" == "fail" ]] || fail=1
  tls_ok 0.012 "$TLS_MAX" || fail=1
  tls_ok 0.079 "$TLS_MAX" || fail=1
  tls_ok 0.080 "$TLS_MAX" && fail=1
  tls_ok 0 "$TLS_MAX" && fail=1
  [[ "$(redirect_host 'https://www.ntu.edu.tw/a')" == "www.ntu.edu.tw" ]] || fail=1
  [[ "$(redirect_host 'https://WWW.NTU.edu.tw:443/x')" == "WWW.NTU.edu.tw" ]] || fail=1
  [[ -z "$(redirect_host '')" ]] || fail=1
  [[ "$(detect_cdn $'HTTP/2 200\r\ncf-ray: abc\r\n')" == "cloudflare" ]] || fail=1
  [[ "$(detect_cdn $'via: 1.1 x.cloudfront.net\r\n')" == "cloudfront" ]] || fail=1
  [[ "$(detect_cdn $'server: AkamaiGHost\r\n')" == "akamai" ]] || fail=1
  [[ -z "$(detect_cdn $'HTTP/1.1 200 OK\r\nserver: nginx\r\n')" ]] || fail=1
  if [[ "$fail" -ne 0 ]]; then
    echo "self-check failed" >&2
    exit 1
  fi
  echo "self-check ok"
}

check_host() {
  local host="$1"
  local raw meta http redir_url redir headers cdn third tls_out tls_fmt
  local http_pass=0 third_pass=1 tls_pass=0

  # 不強制 TLS 1.3。握手失敗時 curl 的 http_version 是 0，看不出對方其實是 HTTP/1.1。
  raw="$(curl -sS --http2 -D - -o /dev/null \
    -w $'\n__META__ %{http_version} %{redirect_url}\n' \
    --connect-timeout 5 --max-time 10 \
    "https://${host}/" 2>/dev/null || true)"
  meta="$(printf '%s\n' "$raw" | sed -n 's/^__META__ //p' | tail -n 1)"
  headers="$(printf '%s\n' "$raw" | sed '/^__META__ /d')"
  read -r http redir_url <<<"${meta:-0}"
  [[ -n "${http}" ]] || http=0
  http_ok "$http" && http_pass=1

  if [[ "$http_pass" -ne 1 ]]; then
    paint 0 "=== ${host} ==="
    paint 0 "http=$(http_label "$http") | req: =HTTP/2"
    return 1
  fi

  third="cdn=-"
  redir="$(redirect_host "$redir_url")"
  if [[ -n "$redir" && "$(lower "$redir")" != "$(lower "$host")" ]]; then
    third_pass=0
    third="cdn=- redirect=${redir}"
  fi
  cdn="$(detect_cdn "$headers")"
  if [[ -n "$cdn" ]]; then
    third_pass=0
    if [[ "$third" == "cdn=- redirect=${redir}" ]]; then
      third="cdn=${cdn} redirect=${redir}"
    else
      third="cdn=${cdn}"
    fi
  fi

  if [[ "$third_pass" -ne 1 ]]; then
    paint 0 "=== ${host} ==="
    paint 1 "http=$(http_label "$http") | req: =HTTP/2"
    paint 0 "${third} | req: !=shared"
    return 1
  fi

  tls_out="$(curl -sS -o /dev/null --tlsv1.3 --http2 --curves X25519 \
    -w '%{time_appconnect}' \
    --connect-timeout 5 --max-time 10 \
    "https://${host}/" 2>/dev/null || true)"
  tls_fmt="$(awk -v t="${tls_out:-0}" 'BEGIN { printf "%.3f", t+0 }')"
  tls_ok "$tls_fmt" "$TLS_MAX" && tls_pass=1

  paint 1 "=== ${host} ==="
  paint 1 "http=$(http_label "$http") | req: =HTTP/2"
  paint 1 "${third} | req: !=shared"
  paint "$tls_pass" "tls=${tls_fmt} | req: <${TLS_MAX}"
  return 0
}

if [[ "${1:-}" == "--self-check" ]]; then
  self_check
  exit 0
fi

if [[ "$#" -lt 1 ]]; then
  echo "用法: check.sh 主機名 [主機名...]" >&2
  exit 2
fi

failed=0
for raw in "$@"; do
  host="$(normalize_host "$raw")"
  if [[ -z "$host" ]]; then
    echo "主機名是空的: ${raw}" >&2
    exit 2
  fi
  check_host "$host" || failed=1
  printf '\n'
done
exit "$failed"
