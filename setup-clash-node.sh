#!/usr/bin/env bash
# setup-clash-node.sh — Linux VPS 一键搭建 Clash 节点（纯 IP，无需域名）
# 支持: Debian/Ubuntu (apt) · Amazon Linux/RHEL/CentOS (dnf/yum)
# 用法: sudo bash setup-clash-node.sh [--proto ss|hy2|reality|all] [--ip 1.2.3.4]
#                                     [--port 8388] [--sni www.microsoft.com] [--sub-port 8000]
#       sudo bash setup-clash-node.sh --only-sub --sub-port 8000    只重建订阅，不动节点
# 输出三种可导入形式: ① 完整配置文本(content) ② 订阅 URL(http) ③ 单条分享链接(ss:// 等)

# 兼容 sh ./setup-clash-node.sh 的调用方式：非 bash 时自动改用 bash 重新执行
if [ -z "${BASH_VERSION:-}" ]; then
  if command -v bash >/dev/null 2>&1; then
    exec bash "$0" "$@"
  else
    echo "本脚本需要 bash，请先安装（apt install bash / dnf install bash）"
    exit 1
  fi
fi

set -euo pipefail

SB_DIR=/etc/sing-box
SB_BIN=/usr/local/bin/sing-box
CREDS="$SB_DIR/creds.env"
OUT_FILE=/root/clash-node.txt
SUB_DIR=/var/www/clash-sub

PROTO=""; IP=""; PORT=""; SNI="www.microsoft.com"; SUB_PORT=""; ONLY_SUB=0; PROTO_SET=0

C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YEL=$'\033[33m'; C_CYA=$'\033[36m'; C_BLD=$'\033[1m'; C_OFF=$'\033[0m'
info() { printf '%s[+]%s %s\n' "$C_CYA" "$C_OFF" "$*"; }
ok()   { printf '%s[✓]%s %s\n' "$C_GRN" "$C_OFF" "$*"; }
warn() { printf '%s[!]%s %s\n' "$C_YEL" "$C_OFF" "$*"; }
die()  { printf '%s[x]%s %s\n' "$C_RED" "$C_OFF" "$*"; exit 1; }

usage() { sed -n '2,7p' "$0" | sed 's/^#//; s/^ //'; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --proto)    PROTO="$2"; PROTO_SET=1; shift 2;;
    --ip)       IP="$2";       shift 2;;
    --port)     PORT="$2";     shift 2;;
    --sni)      SNI="$2";      shift 2;;
    --sub-port) SUB_PORT="$2"; shift 2;;
    --only-sub) ONLY_SUB=1;    shift 1;;
    -h|--help)  usage; exit 0;;
    *)          echo "未知参数: $1"; usage; exit 1;;
  esac
done

b64() { printf '%s' "$(printf '%s' "$1" | base64 | tr -d '\n' | tr '+/' '-_' | tr -d '=')"; }

# ---------- 0. 环境检查：识别包管理器 / 架构 / 系统 ----------
[[ $EUID -eq 0 ]] || die "请用 root 运行: sudo bash $0"

PKG=""     # apt | dnf | yum
if   command -v apt-get >/dev/null; then PKG=apt
elif command -v dnf     >/dev/null; then PKG=dnf
elif command -v yum     >/dev/null; then PKG=yum
else die "未识别的包管理器（需要 apt-get / dnf / yum）"; fi

pkg_install() {
  case "$PKG" in
    apt) DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$@" >/dev/null ;;
    dnf) dnf install -y -q "$@" >/dev/null ;;
    yum) yum install -y -q "$@" >/dev/null ;;
  esac
}
pkg_update() {
  case "$PKG" in
    apt) apt-get update -qq >/dev/null 2>&1 || true ;;
    dnf) dnf makecache -q  >/dev/null 2>&1 || true ;;
    yum) yum makecache -q  >/dev/null 2>&1 || true ;;
  esac
}

# 按"命令是否已存在"按需安装，避免 Amazon Linux 上 curl-minimal 与 curl 包冲突
ensure_cmd() {
  local cmd="$1" pkgname="${2:-$1}"
  command -v "$cmd" >/dev/null 2>&1 && return 0
  info "安装缺失命令: $cmd ($pkgname)"
  pkg_install "$pkgname" || {
    warn "$pkgname 安装失败，尝试带 --allowerasing 重试（会替换冲突包）"
    case "$PKG" in
      dnf) dnf install -y -q --allowerasing "$pkgname" >/dev/null ;;
      yum) yum install -y -q --setopt=obsoletes=1 "$pkgname" >/dev/null ;;
      *)   return 1 ;;
    esac
  }
}

arch_name() {
  case "$(uname -m)" in
    x86_64|amd64) echo amd64 ;;
    aarch64|arm64) echo arm64 ;;
    armv7*) echo armv7 ;;
    *) uname -m ;;
  esac
}

# 防火墙：AWS 主要靠安全组，本机防火墙有就用，没有就跳过（不阻断）
FW=""
if   command -v ufw >/dev/null; then FW=ufw
elif command -v firewall-cmd >/dev/null && systemctl is-active --quiet firewalld 2>/dev/null; then FW=firewalld
else FW=none; fi
open_port() {
  local spec="$1" comment="$2"
  case "$FW" in
    ufw) ufw allow "$spec" comment "$comment" >/dev/null 2>&1 || true ;;
    firewalld) firewall-cmd --permanent --add-port="$spec" >/dev/null 2>&1 || true ;;
    none) ;;
  esac
}
apply_fw() {
  case "$FW" in
    ufw) ufw --force enable >/dev/null 2>&1 || true; ufw reload >/dev/null 2>&1 || true ;;
    firewalld) firewall-cmd --reload >/dev/null 2>&1 || true ;;
    none) warn "未检测到本机防火墙；AWS 请在控制台安全组放行端口" ;;
  esac
}

printf '%s\n' "${C_BLD}== Linux VPS Clash 节点一键部署 ($PKG / $(arch_name)) ==${C_OFF}"

# ---------- 1. 依赖与公网 IP ----------
info "检查依赖 ($PKG)"
pkg_update
# curl / openssl / python3 都按需装：Amazon Linux 2023 预装 curl-minimal，
# 直接 dnf install curl 会与 curl-minimal 冲突，所以只在命令缺失时才装。
ensure_cmd curl   curl
ensure_cmd openssl openssl
ensure_cmd python3 python3
ensure_cmd tar    tar
ensure_cmd base64 coreutils
case "$PKG" in
  apt) command -v ufw >/dev/null 2>&1 || pkg_install ufw ;;
esac
# ca-certificates 对 https 校验必要：按文件判断，不按命令
if [[ ! -f /etc/ssl/certs/ca-bundle.crt && ! -f /etc/ssl/certs/ca-certificates.crt ]]; then
  pkg_install ca-certificates || true
fi

detect_ip() {
  local v=""
  # AWS IMDSv2 优先（拿到的才是绑定的 EIP，而不是内网 IP）
  local tok
  tok="$(curl -sX PUT --max-time 3 -H 'X-aws-ec2-metadata-token-ttl-seconds: 60' \
         http://169.254.169.254/latest/api/token 2>/dev/null || true)"
  if [[ -n "$tok" ]]; then
    v="$(curl -s --max-time 3 -H "X-aws-ec2-metadata-token: $tok" \
         http://169.254.169.254/latest/meta-data/public-ipv4 2>/dev/null || true)"
  fi
  [[ -z "$v" ]] && v="$(curl -s4 --max-time 8 https://api.ipify.org || true)"
  [[ -z "$v" ]] && v="$(curl -s4 --max-time 8 https://ifconfig.me || true)"
  [[ -z "$v" ]] && v="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") print $(i+1)}')"
  printf '%s' "$v"
}
if [[ -z "$IP" ]]; then
  info "探测公网 IP"; IP="$(detect_ip)"
  [[ -z "$IP" ]] && { read -r -p "自动探测失败，请手动输入公网 IP: " IP; }
fi
[[ "$IP" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "IP 无效: $IP"
ok "公网 IP: $IP"

# ---------- 2. 凭据：已有则复用，没有才生成 ----------
load_creds() {
  [[ -f "$CREDS" ]] || return 0
  # shellcheck disable=SC1090
  source "$CREDS"
}
save_creds() {
  cat > "$CREDS" <<EOF
# 自动生成，请勿外传
DEPLOY_PROTO='$PROTO'
SS_PORT='$SS_PORT'
HY_PORT='$HY_PORT'
RL_PORT='$RL_PORT'
SS_PWD='$SS_PWD'
HY_PWD='$HY_PWD'
HY_OBFS='$HY_OBFS'
UUID='$UUID'
SHORT_ID='$SHORT_ID'
REAL_PRIV='$REAL_PRIV'
REAL_PUB='$REAL_PUB'
SNI='$SNI'
EOF
  chmod 600 "$CREDS"
}

if [[ "$ONLY_SUB" == "1" ]]; then
  [[ -f "$CREDS" ]] || die "没有找到 $CREDS，请先正常部署一次"
  load_creds
  if [[ "$PROTO_SET" == "1" ]]; then
    warn "按显式 --proto=$PROTO 生成订阅（服务端节点未改动，仅订阅内容变化）"
  else
    PROTO="${DEPLOY_PROTO:-ss}"
  fi
  ok "已加载凭据，协议: $PROTO"
else
  if [[ -z "$PROTO" && -t 0 ]]; then
    cat <<'MENU'
选择协议:
  1) ss      Shadowsocks-2022   8388/tcp+udp   任意 Clash 可用，最稳
  2) hy2     Hysteria2          443/udp        需 Clash Meta / Verge，速度快
  3) reality VLESS-Reality      443/tcp        需 Clash Meta / Verge，伪装 HTTPS
  4) all     全部都要            ss + hy2 + reality
MENU
    read -r -p "输入 1/2/3/4 [默认1]: " choice
    case "${choice:-1}" in
      1) PROTO=ss;; 2) PROTO=hy2;; 3) PROTO=reality;; 4) PROTO=all;;
      *) PROTO=ss;;
    esac
  fi
  PROTO="${PROTO:-ss}"
  [[ "$PROTO" =~ ^(ss|hy2|reality|all)$ ]] || die "--proto 只能是 ss|hy2|reality|all"

  # ---------- 3. 安装 sing-box ----------
  install_singbox() {
    local ver arch
    ver="${SB_VERSION:-}"
    if [[ -z "$ver" ]]; then
      ver="$(curl -fsSL --max-time 10 https://api.github.com/repos/SagerNet/sing-box/releases/latest \
             | grep -m1 '"tag_name"' | cut -d'"' -f4 | sed 's/^v//' || true)"
    fi
    [[ -z "$ver" ]] && { warn "无法获取最新版本"; read -r -p "请输入 sing-box 版本(如 1.11.5): " ver; }
    arch="$(arch_name)"
    info "下载 sing-box v${ver} (${arch})"
    curl -fsSL -o /tmp/sb.tar.gz \
      "https://github.com/SagerNet/sing-box/releases/download/v${ver}/sing-box-${ver}-linux-${arch}.tar.gz" \
      || die "下载失败，可设置 SB_VERSION=x.y.z 后重试，或检查网络"
    tar -xzf /tmp/sb.tar.gz -C /tmp
    install -m 0755 "/tmp/sing-box-${ver}-linux-${arch}/sing-box" "$SB_BIN"
    rm -rf "/tmp/sing-box-${ver}-linux-${arch}" /tmp/sb.tar.gz
  }

  if command -v sing-box >/dev/null; then
    ok "sing-box 已安装: $(sing-box version | head -1)"
  else
    install_singbox
  fi
  sing-box version >/dev/null || die "sing-box 安装异常"

  id -u sing-box >/dev/null 2>&1 || useradd -r -s /sbin/nologin sing-box
  mkdir -p "$SB_DIR" /var/lib/sing-box

  cat > /etc/systemd/system/sing-box.service <<'EOF'
[Unit]
Description=sing-box service
After=network.target nss-lookup.target

[Service]
User=sing-box
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
ExecStart=/usr/local/bin/sing-box run -C /etc/sing-box
Restart=on-failure
RestartSec=5s
LimitNOFILE=infinity

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  ok "systemd 服务已写入"

  # ---------- 4. 生成凭据 ----------
  load_creds
  [[ -z "${SS_PWD:-}" ]]   && SS_PWD="$(openssl rand -base64 16)"
  [[ -z "${HY_PWD:-}" ]]   && HY_PWD="$(openssl rand -hex 16)"
  [[ -z "${HY_OBFS:-}" ]]  && HY_OBFS="$(openssl rand -hex 8)"
  [[ -z "${UUID:-}" ]]     && UUID="$(cat /proc/sys/kernel/random/uuid 2>/dev/null || python3 -c 'import uuid;print(uuid.uuid4())')"
  [[ -z "${SHORT_ID:-}" ]] && SHORT_ID="$(openssl rand -hex 8)"

  if [[ -z "${REAL_PUB:-}" || -z "${REAL_PRIV:-}" ]]; then
    info "生成 Reality 密钥对"
    kp="$(sing-box generate reality-keypair 2>/dev/null || true)"
    REAL_PRIV="$(printf '%s\n' "$kp" | awk -F': ' '/rivateKey/{print $2}' | tr -d '[:space:]')"
    REAL_PUB="$(printf '%s\n'  "$kp" | awk -F': ' '/ublicKey/{print $2}'  | tr -d '[:space:]')"
    [[ -z "$REAL_PUB" ]] && die "Reality 密钥解析失败，请手动执行: sing-box generate reality-keypair"
  fi

  if [[ "$PROTO" == "reality" || "$PROTO" == "all" ]]; then
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 "https://${SNI}" || true)"
    [[ "$code" == "000" ]] && warn "服务端访问 ${SNI} 不通，Reality 握手可能失败，建议换 SNI（--sni www.cloudflare.com）"
  fi

  if [[ "$PROTO" == "hy2" || "$PROTO" == "all" ]]; then
    info "生成自签证书 (IP: $IP)"
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
      -keyout "$SB_DIR/key.pem" -out "$SB_DIR/cert.pem" \
      -days 3650 -nodes -subj "/CN=$IP" -addext "subjectAltName=IP:$IP" >/dev/null 2>&1
    chown sing-box:sing-box "$SB_DIR/key.pem" "$SB_DIR/cert.pem"
    chmod 600 "$SB_DIR/key.pem"
  fi

  # 端口：ss 用 --port（默认8388），hy2/reality 用 443，all 时 reality 顺延 444
  if [[ "$PROTO" == "ss" ]]; then SS_PORT="${PORT:-8388}"; HY_PORT=443; RL_PORT=444
  else SS_PORT="${PORT:-8388}"; HY_PORT="${PORT:-443}"; RL_PORT=$(( ${PORT:-443} + 1 )); fi
  [[ "$PROTO" == "reality" ]] && RL_PORT="${PORT:-443}"
  save_creds

  # ---------- 5. 写配置 ----------
  build_config() {
    case "$PROTO" in
      ss)
        cat <<EOF
{
  "log": { "level": "info" },
  "inbounds": [{
    "type": "shadowsocks", "tag": "ss-in",
    "listen": "::", "listen_port": ${SS_PORT},
    "method": "2022-blake3-aes-128-gcm", "password": "${SS_PWD}"
  }],
  "outbounds": [{ "type": "direct", "tag": "direct" }]
}
EOF
        ;;
      hy2)
        cat <<EOF
{
  "log": { "level": "info" },
  "inbounds": [{
    "type": "hysteria2", "tag": "hy2-in",
    "listen": "::", "listen_port": ${HY_PORT},
    "users": [{ "password": "${HY_PWD}" }],
    "up_mbps": 200, "down_mbps": 200,
    "obfs": { "type": "salamander", "password": "${HY_OBFS}" },
    "tls": { "enabled": true,
      "certificate_path": "${SB_DIR}/cert.pem", "key_path": "${SB_DIR}/key.pem" }
  }],
  "outbounds": [{ "type": "direct", "tag": "direct" }]
}
EOF
        ;;
      reality)
        cat <<EOF
{
  "log": { "level": "info" },
  "inbounds": [{
    "type": "vless", "tag": "vless-in",
    "listen": "::", "listen_port": ${RL_PORT},
    "users": [{ "uuid": "${UUID}", "flow": "xtls-rprx-vision" }],
    "tls": {
      "enabled": true, "server_name": "${SNI}",
      "reality": {
        "enabled": true,
        "handshake": { "server": "${SNI}", "server_port": 443 },
        "private_key": "${REAL_PRIV}", "short_id": "${SHORT_ID}"
      }
    }
  }],
  "outbounds": [{ "type": "direct", "tag": "direct" }]
}
EOF
        ;;
      all)
        cat <<EOF
{
  "log": { "level": "info" },
  "inbounds": [
    {
      "type": "shadowsocks", "tag": "ss-in",
      "listen": "::", "listen_port": ${SS_PORT},
      "method": "2022-blake3-aes-128-gcm", "password": "${SS_PWD}"
    },
    {
      "type": "hysteria2", "tag": "hy2-in",
      "listen": "::", "listen_port": ${HY_PORT},
      "users": [{ "password": "${HY_PWD}" }],
      "up_mbps": 200, "down_mbps": 200,
      "obfs": { "type": "salamander", "password": "${HY_OBFS}" },
      "tls": { "enabled": true,
        "certificate_path": "${SB_DIR}/cert.pem", "key_path": "${SB_DIR}/key.pem" }
    },
    {
      "type": "vless", "tag": "vless-in",
      "listen": "::", "listen_port": ${RL_PORT},
      "users": [{ "uuid": "${UUID}", "flow": "xtls-rprx-vision" }],
      "tls": {
        "enabled": true, "server_name": "${SNI}",
        "reality": {
          "enabled": true,
          "handshake": { "server": "${SNI}", "server_port": 443 },
          "private_key": "${REAL_PRIV}", "short_id": "${SHORT_ID}"
        }
      }
    }
  ],
  "outbounds": [{ "type": "direct", "tag": "direct" }]
}
EOF
        ;;
    esac
  }

  build_config > "$SB_DIR/config.json"
  if ! sing-box check -C "$SB_DIR" 2>/dev/null; then
    warn "配置校验失败（可能是旧版 sing-box 字段差异），尝试兼容写法"
    sed -i 's/"up_mbps": 200, "down_mbps": 200/"up": "200 Mbps", "down": "200 Mbps"/' "$SB_DIR/config.json"
    sing-box check -C "$SB_DIR" || { cat "$SB_DIR/config.json"; die "配置校验失败"; }
  fi
  chown -R sing-box:sing-box "$SB_DIR"
  chmod 600 "$CREDS"
  ok "配置写入 $SB_DIR/config.json 并校验通过"

  # ---------- 6. 防火墙 ----------
  case "$PROTO" in
    ss)      open_port "${SS_PORT}/tcp" SS2022; open_port "${SS_PORT}/udp" SS2022-UDP ;;
    hy2)     open_port "${HY_PORT}/udp" Hysteria2 ;;
    reality) open_port "${RL_PORT}/tcp" Reality ;;
    all)     open_port "${SS_PORT}/tcp" SS2022; open_port "${SS_PORT}/udp" SS2022-UDP
             open_port "${HY_PORT}/udp" Hysteria2; open_port "${RL_PORT}/tcp" Reality ;;
  esac
  apply_fw
  ok "本机防火墙处理完成（FW=$FW）"

  # ---------- 7. 启动 ----------
  systemctl enable --now sing-box >/dev/null 2>&1
  sleep 2
  systemctl is-active --quiet sing-box || { journalctl -u sing-box -n 20 --no-pager; die "sing-box 启动失败"; }
  ok "sing-box 运行中"
fi

# ---------- 8. 生成节点、完整配置、链接 ----------
NAME_SS="VPS-SS"; NAME_HY="VPS-HY2"; NAME_RL="VPS-Reality"
URLS=""; YAML_PROXIES="proxies:
"; NAMES=()

add_node() { NAMES+=("$1"); }

if [[ "$PROTO" == "ss" || "$PROTO" == "all" ]]; then
  SS_URL="ss://$(b64 "2022-blake3-aes-128-gcm:${SS_PWD}@${IP}:${SS_PORT}")#${NAME_SS}"
  URLS+="$SS_URL"$'\n'
  YAML_PROXIES+="  - name: \"${NAME_SS}\"
    type: ss
    server: ${IP}
    port: ${SS_PORT}
    cipher: 2022-blake3-aes-128-gcm
    password: \"${SS_PWD}\"
    udp: true
"
  add_node "$NAME_SS"
fi

if [[ "$PROTO" == "hy2" || "$PROTO" == "all" ]]; then
  HY_URL="hysteria2://${HY_PWD}@${IP}:${HY_PORT}?obfs=salamander&obfs-password=${HY_OBFS}&insecure=1&sni=${IP}#${NAME_HY}"
  URLS+="$HY_URL"$'\n'
  YAML_PROXIES+="  - name: \"${NAME_HY}\"
    type: hysteria2
    server: ${IP}
    port: ${HY_PORT}
    password: \"${HY_PWD}\"
    obfs: salamander
    obfs-password: \"${HY_OBFS}\"
    skip-cert-verify: true
    udp: true
"
  add_node "$NAME_HY"
fi

if [[ "$PROTO" == "reality" || "$PROTO" == "all" ]]; then
  RL_URL="vless://${UUID}@${IP}:${RL_PORT}?encryption=none&security=reality&flow=xtls-rprx-vision&type=tcp&sni=${SNI}&fp=chrome&pbk=${REAL_PUB}&sid=${SHORT_ID}#${NAME_RL}"
  URLS+="$RL_URL"$'\n'
  YAML_PROXIES+="  - name: \"${NAME_RL}\"
    type: vless
    server: ${IP}
    port: ${RL_PORT}
    uuid: \"${UUID}\"
    network: tcp
    tls: true
    servername: ${SNI}
    flow: xtls-rprx-vision
    client-fingerprint: chrome
    reality-opts:
      public-key: \"${REAL_PUB}\"
      short-id: \"${SHORT_ID}\"
"
  add_node "$NAME_RL"
fi

GROUP_LIST="$(printf '"%s",' "${NAMES[@]}" | sed 's/,$//')"

YAML_TAIL="
proxy-groups:
  - name: \"PROXY\"
    type: select
    proxies: [${GROUP_LIST}]

rules:
  - MATCH,PROXY
"

# 完整可运行的 Clash 配置（content 类型直接用这个）
FULL_CFG="mixed-port: 7890
allow-lan: false
mode: rule
log-level: info
ipv6: true
external-controller: 127.0.0.1:9090
dns:
  enable: true
  enhanced-mode: fake-ip
  fake-ip-range: 198.18.0.1/16
  nameserver:
    - https://1.1.1.1/dns-query
    - https://8.8.8.8/dns-query

${YAML_PROXIES}${YAML_TAIL}"

# ---------- 9. 订阅服务（可选） ----------
SUB_URL=""; CLASH_URL=""
if [[ -n "$SUB_PORT" ]]; then
  mkdir -p "$SUB_DIR"
  TOKEN="$(openssl rand -hex 8)"
  rm -f "$SUB_DIR"/sub-*.yaml
  printf '%s' "$FULL_CFG" > "$SUB_DIR/sub-${TOKEN}.yaml"
  chmod 644 "$SUB_DIR/sub-${TOKEN}.yaml"

  PY="$(command -v python3)"
  cat > /etc/systemd/system/clash-sub.service <<EOF
[Unit]
Description=Clash subscription http server
After=network.target

[Service]
Type=simple
WorkingDirectory=${SUB_DIR}
ExecStart=${PY} -m http.server ${SUB_PORT} --bind 0.0.0.0
Restart=always

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable --now clash-sub.service >/dev/null 2>&1
  open_port "${SUB_PORT}/tcp" 'Clash-Sub'
  apply_fw
  sleep 1
  SUB_URL="http://${IP}:${SUB_PORT}/sub-${TOKEN}.yaml"
  CLASH_URL="clash://install-config?url=${SUB_URL}"
  ok "订阅服务已启动: $SUB_URL"

  # 本机自测：能拉到说明服务本身没问题，拉不到就是本机层的事
  local_code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 \
                "http://127.0.0.1:${SUB_PORT}/sub-${TOKEN}.yaml" || true)"
  if [[ "$local_code" == "200" ]]; then
    ok "本机自测 200，服务正常"
  else
    warn "本机自测返回 ${local_code:-超时}，检查: systemctl status clash-sub.service"
  fi
  warn "若浏览器仍打不开 ${SUB_URL}，去云控制台放行安全组入站 TCP ${SUB_PORT}（AWS 安全组独立于本机防火墙）"
fi

# ---------- 10. 输出 ----------
# 按实际协议算出安全组需要放行的端口清单（AWS 等云厂商必须手动放行）
SG_PORTS=""
case "$PROTO" in
  ss)      SG_PORTS="${SS_PORT}/tcp, ${SS_PORT}/udp" ;;
  hy2)     SG_PORTS="${HY_PORT}/udp" ;;
  reality) SG_PORTS="${RL_PORT}/tcp" ;;
  all)     SG_PORTS="${SS_PORT}/tcp, ${SS_PORT}/udp, ${HY_PORT}/udp, ${RL_PORT}/tcp" ;;
esac
[[ -n "$SUB_PORT" ]] && SG_PORTS="${SG_PORTS}, ${SUB_PORT}/tcp"

{
  echo "=== 生成时间: $(date '+%F %T') ==="
  echo "!! 云控制台安全组必须放行入站: ${SG_PORTS}"
  echo "   （本机防火墙已配，但 AWS/阿里云安全组是独立的一层，不放行节点端口就会超时）"
  echo "协议: $PROTO   服务器IP: $IP"
  echo
  echo "--- ① 完整配置（客户端选 content / 本地配置，整段粘贴）---"
  printf '%s\n' "$FULL_CFG"
  if [ -n "$SUB_URL" ]; then
    echo
    echo "--- ② 订阅 URL（客户端选 http(s) / remote，直接填这个）---"
    echo "$SUB_URL"
    echo "$CLASH_URL"
  fi
  echo
  echo "--- ③ 单条分享链接（支持 URI 导入的客户端）---"
  printf '%s' "$URLS"
} | tee "$OUT_FILE"

cat <<EOF

${C_BLD}================ 完成 ================${C_OFF}
${C_GRN}节点已上线${C_OFF}，三种导入方式任选：
  ① ${C_YEL}content${C_OFF}  客户端提示"仅支持 http(s)/content"时，用上面 ① 的整段 YAML 新建本地配置
  ② ${C_YEL}http(s)${C_OFF} 加 --sub-port 8000 重跑（或 --only-sub），得到订阅 URL 填进远程配置
  ③ ${C_YEL}URI${C_OFF}     ss:// hysteria2:// vless:// 单条链接，给支持 URI 导入的客户端
${C_YEL}安全组必放行${C_OFF}: ${C_RED}${SG_PORTS}${C_OFF}  （不放行 = 客户端全部超时，订阅能拉到也不代表节点通）
${C_YEL}提示${C_OFF}：hy2 / reality 需要 Clash Meta（Clash Verge Rev、mihomo）；老版 Clash 只能用 ss。
${C_YEL}信息已保存${C_OFF}: $OUT_FILE
${C_YEL}排查${C_OFF}: systemctl status sing-box · journalctl -u sing-box -f · ss -tulnp | grep -E '8388|443'
EOF
