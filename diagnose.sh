#!/usr/bin/env bash
# diagnose.sh — VPS 节点连通性自检（只检查，不改配置）
# 用法: sudo bash diagnose.sh
# 用途: 客户端能拉到订阅但上不了网时，按顺序定位是哪一层断了

# 兼容 sh diagnose.sh
if [ -z "${BASH_VERSION:-}" ]; then
  if command -v bash >/dev/null 2>&1; then exec bash "$0" "$@"; fi
  echo "需要 bash"; exit 1
fi
set -uo pipefail

SB_DIR=/etc/sing-box
CREDS="$SB_DIR/creds.env"
SUB_DIR=/var/www/clash-sub

C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YEL=$'\033[33m'; C_CYA=$'\033[36m'; C_OFF=$'\033[0m'
pass() { printf '  %s[OK]%s   %s\n' "$C_GRN" "$C_OFF" "$*"; }
fail() { printf '  %s[!!]%s   %s\n' "$C_RED" "$C_OFF" "$*"; }
hint() { printf '  %s[--]%s   %s\n' "$C_YEL" "$C_OFF" "$*"; }
sec()  { printf '\n%s%s%s\n' "$C_CYA" "$*" "$C_OFF"; }

IP="$(curl -s4 --max-time 6 https://api.ipify.org || true)"
[[ -f "$CREDS" ]] && source "$CREDS"

sec "1. sing-box 服务状态"
if systemctl is-active --quiet sing-box; then
  pass "sing-box 运行中 ($(systemctl show -p ActiveEnterTimestamp --value sing-box | xargs))"
else
  fail "sing-box 未运行 → systemctl restart sing-box && journalctl -u sing-box -n 30"
fi
systemctl is-enabled --quiet sing-box 2>/dev/null && pass "已设置开机自启" || fail "未设置开机自启 → systemctl enable sing-box"

sec "2. 实际监听的端口"
LISTEN="$(ss -tulnp 2>/dev/null | grep sing-box || true)"
if [[ -n "$LISTEN" ]]; then
  printf '%s\n' "$LISTEN" | sed 's/^/  /'
else
  fail "没有 sing-box 监听任何端口 → 检查 /etc/sing-box/config.json"
fi

sec "3. 本机防火墙"
if command -v ufw >/dev/null; then
  ufw status 2>/dev/null | head -1 | sed 's/^/  /'
  ufw status 2>/dev/null | grep -E '^[0-9]+\]' | sed 's/^/  /' || hint "UFW 未放行任何端口"
elif command -v firewall-cmd >/dev/null; then
  hint "firewalld: $(firewall-cmd --state 2>/dev/null || echo unknown)"
  firewall-cmd --list-ports 2>/dev/null | sed 's/^/  放行端口: /'
else
  hint "未检测到本机防火墙（AWS 靠安全组放行）"
fi

sec "4. 本机自连测试（服务端自己连自己）"
for p in "${SS_PORT:-8388}" "${HY_PORT:-443}" "${RL_PORT:-444}"; do
  if timeout 3 bash -c "cat < /dev/null > /dev/tcp/127.0.0.1/$p" 2>/dev/null; then
    pass "127.0.0.1:$p TCP 可连"
  else
    hint "127.0.0.1:$p TCP 无响应（UDP 协议如 hysteria2 属正常）"
  fi
done

sec "5. 订阅文件与服务"
SUB_FILE="$(ls "$SUB_DIR"/sub-*.yaml 2>/dev/null | head -1)"
if [[ -n "$SUB_FILE" ]]; then
  pass "订阅文件: $SUB_FILE"
  SUB_PORT_USED="$(systemctl cat clash-sub.service 2>/dev/null | grep -o 'http.server [0-9]*' | awk '{print $2}' | head -1)"
  if [[ -n "$SUB_PORT_USED" ]]; then
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://127.0.0.1:${SUB_PORT_USED}/$(basename "$SUB_FILE")" || true)"
    [[ "$code" == "200" ]] && pass "订阅本地访问 200: http://${IP}:${SUB_PORT_USED}/$(basename "$SUB_FILE")" \
                           || fail "订阅本地访问返回 $code"
    systemctl is-active --quiet clash-sub.service && pass "订阅服务运行中" || fail "订阅服务未运行 → systemctl restart clash-sub"
  fi
  grep -q 'proxies:' "$SUB_FILE" && pass "订阅内容含 proxies 段" || fail "订阅内容异常"
  grep -c 'type:' "$SUB_FILE" | xargs -I{} printf '  [--]   节点数量: {}\n'
else
  fail "没有订阅文件 → sudo bash setup-clash-node.sh --only-sub --sub-port 9099"
fi

sec "6. 服务端出网能力（决定你能不能打开 Google）"
for u in https://www.google.com https://www.cloudflare.com; do
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 "$u" || true)"
  [[ "$code" =~ ^(200|30[0-9])$ ]] && pass "$u → $code" || fail "$u → ${code:-超时}（VPS 自身出网有问题，与协议无关）"
done

sec "7. Reality SNI 可达性"
if [[ -f "$CREDS" ]]; then
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 "https://${SNI}" || true)"
  [[ "$code" == "000" ]] && fail "SNI ${SNI} 不可达 → 换 SNI 重跑（--sni www.cloudflare.com）" \
                         || pass "SNI ${SNI} → $code"
else
  hint "未找到 $CREDS"
fi

sec "8. 最近的错误日志"
journalctl -u sing-box -n 15 --no-pager 2>/dev/null | sed 's/^/  /'

cat <<EOF

$(printf '%s' "$C_YEL")================ 结论指引 ================$C_OFF
如果 1-6 全绿但客户端仍上不了网，问题在下面这几层（按命中率排序）:

  A. ${C_YEL}云厂商安全组${C_OFF}（最常见）
     ${IP} 属于云主机，安全组是独立于本机防火墙(ufw/firewalld)的第二层防火墙。
     去控制台确认入站放行: ${SS_PORT:-8388}/tcp+udp、${HY_PORT:-443}/udp、${RL_PORT:-444}/tcp（以及订阅端口）。
     AWS=Security Groups / 阿里云=安全组 / 腾讯云=防火墙。

  B. ${C_YEL}从你电脑直测端口${C_OFF}（能区分 A 和协议问题）
     nc -vz -w3 ${IP} ${SS_PORT:-8388}          # TCP 通不通
     nc -vzu -w3 ${IP} ${HY_PORT:-443}          # UDP（hysteria2）
     curl -s -o /dev/null -w '%{http_code}\\n' http://${IP}:9099/   # 对照，订阅端口肯定通

  C. ${C_YEL}客户端侧${C_OFF}
     - 开「系统代理」开关；fake-ip 模式建议同时开 TUN
     - 7890 端口若被本机另一个 Clash 占用，新配置会启动失败 → 换 mixed-port
     - 看 Connections / Logs 面板的具体报错，比猜快

  D. ${C_YEL}协议匹配${C_OFF}
     hy2 / reality 必须 Clash Meta(Clash Verge Rev / mihomo)，老版 Clash 只认 ss
EOF
