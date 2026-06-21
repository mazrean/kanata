FROM alpine:3.21
# Bake in nft/iproute2/netcat-openbsd (G8).
# The gateway container is driven by kanata via Exec RPC:
#   nft      — applyNftRuleset (provided by the nftables package)
#   sysctl   — built into busybox
#   ip       — iproute2
#   nc -zu   — CoreDNS readiness check (netcat-openbsd; busybox nc lacks -u/-z support)
RUN apk add --no-cache nftables iproute2 netcat-openbsd
