FROM alpine:3.21
# nft/iproute2/netcat-openbsd を焼き込む (G8)。
# gw コンテナは kanata が Exec RPC で叩く:
#   nft      — applyNftRuleset (nftables パッケージに含まれる)
#   sysctl   — busybox 内蔵
#   ip       — iproute2
#   nc -zu   — CoreDNS readiness 確認 (netcat-openbsd; busybox nc は -u/-z 非対応)
RUN apk add --no-cache nftables iproute2 netcat-openbsd
