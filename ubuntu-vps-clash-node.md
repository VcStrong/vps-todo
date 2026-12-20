# Linux VPS 搭建 Clash 节点（纯 IP，不用域名）

> 支持 **Debian/Ubuntu (apt)** 和 **Amazon Linux / RHEL / CentOS (dnf/yum)**，脚本自动识别包管理器与架构。
> AWS EC2 注意：脚本会自动从 IMDS 读公网 IP；端口放行主要靠**安全组**（本机 ufw/firewalld 有就用，没有就跳过）。

## 一键方式（推荐）

```bash
sudo bash setup-clash-node.sh                 # 交互式选协议，跑完直接打印导入 URL
sudo bash setup-clash-node.sh --proto ss      # 或指定：ss | hy2 | reality | all
sudo bash setup-clash-node.sh --proto all --ip 1.2.3.4 --sub-port 8000
```

> `sh setup-clash-node.sh` 同样可以，脚本检测到非 bash 会自动 `exec bash` 重跑（Ubuntu 的 `/bin/sh` 是 dash，避免 `[[: not found` 报错）。

## 怎么判断流量有没有到服务器

分三层看，从底层往上排，任何一层给出结论就不用再看上面：

**L3/L4 抓包（最硬证据）**
```bash
sudo bash vps-todo/watch-traffic.sh                       # 监听节点端口 30 秒
CLIENT_IP=你的公网IP SEC=60 sudo bash vps-todo/watch-traffic.sh 8388
```
脚本会自动装 tcpdump，抓入站包并对比 iptables 计数器，最后给出判读。手写等价命令：
```bash
sudo tcpdump -ni any -Q in 'port 8388 or port 443 or port 444'
```

**防火墙层**
```bash
sudo ufw logging on && sudo tail -f /var/log/ufw.log      # 看有没有被 DROP
sudo iptables -nvL | grep dpt:8388                        # 计数器是否在涨
```

**应用层**
```bash
sudo journalctl -u sing-box -f                            # 有 inbound connection 说明 sing-box 收到了
```

| 结果 | 结论 |
|---|---|
| 抓到包 | 流量到了，问题在 sing-box 配置/凭据 或 服务器出网 |
| 0 包但 iptables 计数在涨 | 被 UFW 拦下 |
| 0 包且计数不动 | 客户端没发出去：系统代理未开 / 配置没运行 / 中途网络被断 |

> 注意 `nc -vzu` 对 UDP 的判断不可靠（UDP 无握手，基本都会显示 succeeded），hysteria2 是否真通只能靠抓包或客户端实测。

## 端口能连通、订阅能拉到，但上不了网

先区分「流量根本没到服务器」还是「到了但协议跑不通」。VPS 上开实时日志，同时客户端访问目标站点：

```bash
sudo journalctl -u sing-box -f
```
- 无任何新日志 → 流量没出客户端，问题在客户端侧
- 有连接但报错 → 协议/凭据问题，看具体报错

客户端侧用 curl 直打本地代理端口，绕开浏览器与系统代理的不确定性：

```bash
curl -x http://127.0.0.1:7890 -sI -m 10 https://www.google.com
curl -x socks5://127.0.0.1:7890 -sI -m 10 https://www.google.com   # 换协议再试
```
返回 `HTTP/2 200` 说明节点是好的，问题在浏览器或系统代理开关；超时/`503` 才是节点或配置的问题。

| 检查项 | 处理方式 |
|---|---|
| 当前配置是否真的在运行 | Clash Verge 配置页左侧要有绿点，首页 **System Proxy 开关** 必须打开 |
| `mixed-port: 7890` 被占用 | 本机若已跑另一个 Clash，新配置会启动失败 → 改 `7897` 再导入 |
| 客户端版本不支持协议 | 部署 `all` 时配置里同时有 hysteria2 / vless，老版 Clash 会因不认识的 type **整份配置加载失败** → 换 Clash Verge Rev / mihomo，或重跑 `--proto ss` |
| VPS 自身出网 | `curl -sI -m 8 https://www.google.com`，不通与协议无关 |

## 客户端提示「仅支持 http(s) 和 content 类型」怎么办

Clash 客户端把「配置 profile」分成两类：远程订阅（http/https URL）和本地配置（content / YAML 文本）。
单条 `ss://`、`hysteria2://`、`vless://` **不是配置，是节点**，直接粘进配置框会被拒——这就是报错的来源。

三选一解决，脚本都已支持：

**① content 类型（最省事，不用额外开端口）**
复制脚本输出里「① 完整配置」的整段 YAML → 客户端新建本地配置 → 粘贴保存。
脚本输出的是**完整可运行配置**，已自动补好 `mixed-port`、`dns`(fake-ip)、`proxy-groups`、`rules`，不是只有 proxies 片段。

**② http(s) 类型（订阅链接）**
```bash
sudo bash setup-clash-node.sh --only-sub --sub-port 8000     # 只重建订阅，不动节点
sudo bash setup-clash-node.sh --proto all --sub-port 8000    # 首次部署时一起开
```
脚本会在 `/var/www/clash-sub/` 生成 `sub-<随机token>.yaml`，用 systemd 起一个 http 服务（重启机器也在），
最后输出 `http://IP:8000/sub-<token>.yaml`，填进客户端的「远程配置 / Remote」即可，另外会给一条 `clash://install-config?url=...` 一键导入链接。

**③ URI 类型**
`ss://` 等单条链接留给支持「从 URI 导入 / 导入节点」的客户端（如部分 Android 端的「导入节点」入口）。

> 凭据持久化在 `/etc/sing-box/creds.env`（600），重跑部署或重建订阅都会复用同一套密码/UUID/密钥，
> 不会让已经导入过的客户端失效。订阅目录只放订阅文件，不含 `config.json`，避免泄露私钥。

脚本自动完成：装依赖 → 探测公网 IP → 装 sing-box → 生成凭据/证书 → 写配置 → systemd 启动 → 放行端口 → **输出分享链接 + Clash YAML + 订阅 URL**，结果另存到 `/root/clash-node.txt`。
下面内容是脚本每一步的原理与手动版命令，出问题按这里排查。

---

> 手动适用场景：服务端直接用公网 IP，客户端 Clash 里 `server` 填 IP，不需要域名、不需要 Nginx、不需要 Certbot。
> 前提：已按 `ubuntu-vps-setup.md` 完成 ①—⑧（系统、用户、SSH、UFW、Fail2ban）。**第 ⑨ 步 Nginx+证书可以整段跳过。**
> 用途限定：自建加密通道用于自有设备远程接入与传输加密，请遵守所在地法律法规。

无域名只有三条路，按推荐度排序：

| 方案 | 端口 | 客户端要求 | 特点 |
|---|---|---|---|
| A. Shadowsocks-2022 | 8388 | 任意 Clash | 零依赖、无证书、最稳、最省事 |
| B. Hysteria2（自签证书） | 443/udp | Clash **Meta / Verge** | 速度快、抗丢包，需 `skip-cert-verify` |
| C. VLESS-Reality | 443/tcp | Clash **Meta / Verge** | 借用他人 SNI，最像正常 HTTPS，无需自己的域名 |

> 原版 Clash（Clash for Windows / ClashX 老版本）只支持 ss / vmess / trojan；hysteria2 和 reality 必须 Clash.Meta（Clash Verge Rev、mihomo、Clash Meta for Android）。

---

## 0. 变量与端口放行

```bash
export VPS_IP=$(curl -s4 ifconfig.me)     # 确认本机公网 IP
echo "VPS_IP=$VPS_IP"
ufw allow 8388/tcp  comment 'SS2022'
ufw allow 8388/udp  comment 'SS2022-UDP'
ufw allow 443/tcp   comment 'Reality'
ufw allow 443/udp   comment 'Hysteria2'
ufw reload && ufw status numbered
```

---

## 1. 安装 sing-box（一个二进制搞定全部协议）

```bash
ver=$(curl -fsSL https://api.github.com/repos/SagerNet/sing-box/releases/latest \
      | grep -m1 '"tag_name"' | cut -d '"' -f4 | sed 's/^v//')
arch=$(dpkg --print-architecture)          # amd64 / arm64
curl -fsSL -o /tmp/sb.tar.gz \
  "https://github.com/SagerNet/sing-box/releases/download/v${ver}/sing-box-${ver}-linux-${arch}.tar.gz"
tar -xzf /tmp/sb.tar.gz -C /tmp
install -m 0755 /tmp/sing-box-${ver}-linux-${arch}/sing-box /usr/local/bin/sing-box
sing-box version

useradd -r -s /usr/sbin/nologin sing-box 2>/dev/null
mkdir -p /etc/sing-box /var/lib/sing-box
```

systemd 服务：

```bash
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
```

---

## 2. 生成凭据（三种各取所需）

```bash
# 方案 A：SS2022 密钥（128-gcm 需要 16 字节 → base64 共 24 字符）
openssl rand -base64 16

# 方案 B：Hysteria2 密码
openssl rand -hex 16

# 方案 C：UUID + Reality 密钥对
cat /proc/sys/kernel/random/uuid
sing-box generate reality-keypair      # 输出 PrivateKey / PublicKey
```

---

## 3. 方案 A：Shadowsocks-2022（推荐先跑通这个）

```bash
SS_PWD=$(openssl rand -base64 16) && echo "密码: $SS_PWD"

cat > /etc/sing-box/config.json <<EOF
{
  "log": { "level": "info" },
  "inbounds": [
    {
      "type": "shadowsocks",
      "tag": "ss-in",
      "listen": "::",
      "listen_port": 8388,
      "method": "2022-blake3-aes-128-gcm",
      "password": "$SS_PWD"
    }
  ],
  "outbounds": [ { "type": "direct", "tag": "direct" } ]
}
EOF

sing-box check -C /etc/sing-box && systemctl enable --now sing-box
systemctl status sing-box --no-pager
```

Clash 节点（**直接粘进 `proxies:`**）：

```yaml
  - name: "VPS-SS"
    type: ss
    server: 1.2.3.4
    port: 8388
    cipher: 2022-blake3-aes-128-gcm
    password: "这里换成上面生成的"
    udp: true
```

---

## 4. 方案 B：Hysteria2（自签证书 + IP）

```bash
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
  -keyout /etc/sing-box/key.pem -out /etc/sing-box/cert.pem \
  -days 3650 -nodes -subj "/CN=$VPS_IP" -addext "subjectAltName=IP:$VPS_IP"
chown sing-box:sing-box /etc/sing-box/*.pem && chmod 600 /etc/sing-box/key.pem

HY_PWD=$(openssl rand -hex 16) && echo "密码: $HY_PWD"

cat > /etc/sing-box/config.json <<EOF
{
  "log": { "level": "info" },
  "inbounds": [
    {
      "type": "hysteria2",
      "tag": "hy2-in",
      "listen": "::",
      "listen_port": 443,
      "users": [ { "password": "$HY_PWD" } ],
      "up_mbps": 200,
      "down_mbps": 200,
      "obfs": { "type": "salamander", "password": "$HY_PWD" },
      "tls": {
        "enabled": true,
        "certificate_path": "/etc/sing-box/cert.pem",
        "key_path": "/etc/sing-box/key.pem"
      }
    }
  ],
  "outbounds": [ { "type": "direct", "tag": "direct" } ]
}
EOF

sing-box check -C /etc/sing-box && systemctl enable --now sing-box
```

Clash 节点：

```yaml
  - name: "VPS-HY2"
    type: hysteria2
    server: 1.2.3.4
    port: 443
    password: "上面生成的"
    obfs: salamander
    obfs-password: "同上"
    ports: 443
    skip-cert-verify: true      # 自签证书必须开，否则握手失败
    udp: true
```

> 老版本 sing-box 用 `up` / `down` 字段，`sing-box check` 报错时改回即可。

---

## 5. 方案 C：VLESS-Reality（借用他人 SNI，无需自己的域名）

原理：客户端连你的 IP:443，TLS 的 SNI 伪装成某个公开的正常网站；服务端把不认识的连接转发给那个网站。**你不需要持有这个域名。**

```bash
UUID=$(cat /proc/sys/kernel/random/uuid)
sing-box generate reality-keypair        # 记下 PrivateKey / PublicKey
```

```bash
cat > /etc/sing-box/config.json <<'EOF'
{
  "log": { "level": "info" },
  "inbounds": [
    {
      "type": "vless",
      "tag": "vless-in",
      "listen": "::",
      "listen_port": 443,
      "users": [ { "uuid": "把UUID填这里", "flow": "xtls-rprx-vision" } ],
      "tls": {
        "enabled": true,
        "server_name": "www.microsoft.com",
        "reality": {
          "enabled": true,
          "handshake": { "server": "www.microsoft.com", "server_port": 443 },
          "private_key": "把PrivateKey填这里",
          "short_id": "0123456789abcdef"
        }
      }
    }
  ],
  "outbounds": [ { "type": "direct", "tag": "direct" } ]
}
EOF

sing-box check -C /etc/sing-box && systemctl enable --now sing-box
```

> 关键校验：服务端必须能访问 `www.microsoft.com:443`，否则握手会失败——
> `curl -sI https://www.microsoft.com -o /dev/null -w '%{http_code}\n'`
> 不通就换一个可用的 SNI（如 `www.cloudflare.com`、`www.bing.com`），服务端和客户端两处必须一致。

Clash 节点：

```yaml
  - name: "VPS-Reality"
    type: vless
    server: 1.2.3.4
    port: 443
    uuid: "服务端那个UUID"
    network: tcp
    tls: true
    servername: www.microsoft.com
    flow: xtls-rprx-vision
    client-fingerprint: chrome
    reality-opts:
      public-key: "服务端生成的PublicKey"
      short-id: "0123456789abcdef"
```

---

## 6. 完整 Clash 配置片段（可直接粘贴）

```yaml
proxies:
  - name: "VPS-SS"
    type: ss
    server: 1.2.3.4
    port: 8388
    cipher: 2022-blake3-aes-128-gcm
    password: "xxxx"
    udp: true

  - name: "VPS-HY2"
    type: hysteria2
    server: 1.2.3.4
    port: 443
    password: "xxxx"
    obfs: salamander
    obfs-password: "xxxx"
    skip-cert-verify: true

  - name: "VPS-Reality"
    type: vless
    server: 1.2.3.4
    port: 443
    uuid: "xxxx"
    network: tcp
    tls: true
    servername: www.microsoft.com
    flow: xtls-rprx-vision
    client-fingerprint: chrome
    reality-opts:
      public-key: "xxxx"
      short-id: "0123456789abcdef"

proxy-groups:
  - name: "PROXY"
    type: select
    proxies: ["VPS-HY2", "VPS-Reality", "VPS-SS"]

rules:
  - MATCH,PROXY
```

> 只做分流的话把 `MATCH,PROXY` 换成自己的规则集；节点不通时先切到 `DIRECT` 确认不是本地网络问题。

---

## 7. 排查

```bash
# 服务与端口
systemctl status sing-box --no-pager
journalctl -u sing-box -f
ss -tulnp | grep -E '8388|443'

# 配置语法（改完必跑）
sing-box check -C /etc/sing-box

# 服务端到外网是否通（影响 outbound direct 与 Reality 握手）
curl -sI https://www.microsoft.com -o /dev/null -w '%{http_code}\n'

# 客户端连不上时按顺序查：端口被墙/没放行 → ufw status；协议不支持 → 换 Clash Meta；
# 证书报错 → skip-cert-verify；Reality 不通 → SNI 服务端是否可达 + 两端 servername 一致
```

| 症状 | 常见原因 |
|---|---|
| Clash 报 "cipher not supported" | 客户端太老，换 Clash Meta / Verge |
| HY2 一直 handshake 失败 | 没开 `skip-cert-verify`，或 UDP 443 未放行 |
| Reality 延时超时 | SNI 站点服务端不可达，或两端 servername 不一致 |
| 能连上但打不开网页 | VPS 出站被限，或 DNS 未走代理（`fake-ip` 模式检查一下） |
