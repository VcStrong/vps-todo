#!/usr/bin/env bash
# watch-traffic.sh — 判断「客户端流量到底有没有到服务器」
# 用法: sudo bash watch-traffic.sh                # 监听节点端口 30 秒
#       sudo bash watch-traffic.sh 8388           # 只监听指定端口
#       CLIENT_IP=1.2.3.4 SEC=60 sudo bash watch-traffic.sh 443
# 判定: 抓到包 = 流量已到服务器(问题在 sing-box 或出网)；一个包都没有 = 卡在客户端或中途网络

if [ -z "${BASH_VERSION:-}" ]; then
  if command -v bash >/dev/null 2>&1; then exec bash "$0" "$@"; fi
  echo "需要 bash"; exit 1
fi
set -uo pipefail

SB_DIR=/etc/sing-box
CREDS="$SB_DIR/creds.env"
[[ -f "$CREDS" ]] && source "$CREDS"

SS_PORT="${SS_PORT:-8388}"; HY_PORT="${HY_PORT:-443}"; RL_PORT="${RL_PORT:-444}"
PORT="${1:-}"; CLIENT_IP="${CLIENT_IP:-}"; SEC="${SEC:-30}"

if [[ -n "$PORT" ]]; then
  PORTS="$PORT"
else
  PORTS="$SS_PORT $HY_PORT $RL_PORT"
fi

C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YEL=$'\033[33m'; C_CYA=$'\033[36m'; C_BLD=$'\033[1m'; C_OFF=$'\033[0m'

if ! command -v tcpdump >/dev/null; then
  printf '%s[+]%s 安装 tcpdump\n' "$C_CYA" "$C_OFF"
  if   command -v dnf >/dev/null; then dnf install -y -q tcpdump >/dev/null 2>&1 || true
  elif command -v yum >/dev/null; then yum install -y -q tcpdump >/dev/null 2>&1 || true
  elif command -v apt-get >/dev/null; then DEBIAN_FRONTEND=noninteractive apt-get install -y -qq tcpdump >/dev/null 2>&1 || true
  fi
fi
command -v tcpdump >/dev/null || { printf '%s[x]%s 安装 tcpdump 失败，改用: journalctl -u sing-box -f\n' "$C_RED" "$C_OFF"; exit 1; }

# 组装过滤表达式: port 8388 or port 443 or port 444
FILTER=""
for p in $PORTS; do FILTER="${FILTER:+$FILTER or }port $p"; done
[[ -n "$CLIENT_IP" ]] && FILTER="host $CLIENT_IP and ($FILTER)"

# 防火墙计数（前后对比能看出包是否被 UFW 拦下/放行）
cnt() { iptables -nvL 2>/dev/null | awk -v pat="dpt:$1" '$0 ~ pat {s+=$1} END {print s+0}'; }
BEFORE=""
for p in $PORTS; do BEFORE="$BEFORE ${p}:$(cnt "$p")"; done

printf '%s\n' "${C_YEL}======================================================${C_OFF}"
printf '%s监听 %s 秒%s   过滤条件: %s\n' "$C_BLD" "$SEC" "$C_OFF" "$FILTER"
printf '%s\n' "${C_YEL}现在请立刻在客户端刷新一个外网页面，然后等结果${C_OFF}"
printf '%s\n' "${C_YEL}======================================================${C_OFF}"

OUT="$(timeout "$SEC" tcpdump -ni any -Q in -tttt "$FILTER" 2>/dev/null || true)"
N="$(printf '%s\n' "$OUT" | grep -c 'IP ' || true)"

printf '\n%s抓包结果:%s\n' "$C_CYA" "$C_OFF"
if [[ "$N" -gt 0 ]]; then
  printf '  %s[OK]%s  收到 %s 个入站包，流量已到达服务器\n' "$C_GRN" "$C_OFF" "$N"
  printf '%s\n' "$OUT" | grep 'IP ' | tail -20 | sed 's/^/    /'
else
  printf '  %s[!!]%s  0 个入站包 —— 流量没到服务器\n' "$C_RED" "$C_OFF"
fi

printf '\n%s防火墙计数器增量:%s\n' "$C_CYA" "$C_OFF"
for item in $BEFORE; do
  p="${item%%:*}"; a="${item##*:}"; b="$(cnt "$p")"
  d=$(( b - a ))
  printf '  端口 %-6s 之前 %-8s 之后 %-8s 新增 %s\n' "$p" "$a" "$b" "$d"
done

cat <<EOF

${C_YEL}判读${C_OFF}
  抓到包            → 流量到了，问题在 sing-box 配置/凭据 或 服务器出网
  0 包但计数器有新增 → 包被 UFW 拦下了（看 ufw status / ufw logging on）
  0 包且计数器不动   → 客户端没发出去：系统代理未开 / 配置没运行 / 本地网络到 VPS 中途被断

${C_YEL}配套命令${C_OFF}
  journalctl -u sing-box -f                    # 应用侧日志（sing-box 是否收到并处理）
  journalctl -u sing-box -f --since '1 min ago' | grep -i 'inbound'
  curl -sI -m 8 https://www.google.com | head -1   # 服务器自身出网
  ufw logging on && tail -f /var/log/ufw.log    # 看被丢弃的包
EOF
