
```bash
curl -fLO https://raw.githubusercontent.com/siumx/script/main/openwrt/vps-setup.sh
sudo bash vps-setup.sh
```


# 腳本跑完後會生成client-reality.json & client-ws.json
# 起背景客戶端做測試（修改-v ./openwrt/client-reality.json來套用路線1/2）
docker run -d --name sb-client --platform linux/arm64 \
  -p 127.0.0.1:2080:2080 \
  -v ./openwrt/client-reality.json:/etc/sing-box/config.json:ro \
  ghcr.io/sagernet/sing-box:v1.14.6 \
  -D /var/lib/sing-box -c /etc/sing-box/config.json run
# 測試 把http_proxy帶到容器內，使其用容器作為proxy上網
docker exec -e http_proxy=http://127.0.0.1:2080 sb-client \
  wget -qO- http://checkip.amazonaws.com


# 單次測試（不起背景容器）
docker run --rm --platform linux/arm64 \
  -v ./openwrt/client-reality.json:/etc/sing-box/config.json:ro \
  --entrypoint /bin/sh \
  ghcr.io/sagernet/sing-box:v1.14.6 \
  -c 'sing-box -D /var/lib/sing-box -c /etc/sing-box/config.json run >/tmp/sb.log 2>&1 & sleep 0.5; http_proxy=http://127.0.0.1:2080 wget -qO- http://checkip.amazonaws.com'



