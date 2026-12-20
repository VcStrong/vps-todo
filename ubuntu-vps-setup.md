# Ubuntu VPS 初始化搭建命令清单

> 适用：Ubuntu 22.04 / 24.04 LTS 全新机器，root 首次登录
> 约定：`deploy` = 新建的普通用户名，`<IP>` = 服务器公网 IP，`example.com` = 你的域名
> 全部命令按 ① → ⑩ 顺序执行，每一段可单独复制。

---

## ① 系统更新与基础工具

```bash
apt update && apt -y full-upgrade
apt -y install curl wget git vim unzip zip htop tmux tree \
                ca-certificates gnupg lsb-release net-tools \
                ufw fail2ban unattended-upgrades
timedatectl set-timezone Asia/Shanghai
timedatectl set-ntp on
hostnamectl set-hostname vps-01
```

内核更新后重启一次：

```bash
[ -f /var/run/reboot-required ] && reboot
```

> 国内机器可选换源（阿里云）：
> `sed -i 's|http://archive.ubuntu.com|https://mirrors.aliyun.com|g; s|http://security.ubuntu.com|https://mirrors.aliyun.com|g' /etc/apt/sources.list && apt update`
> 24.04 的源在 `/etc/apt/sources.list.d/ubuntu.sources`，把 `http://archive.ubuntu.com/ubuntu/` 换成 `https://mirrors.aliyun.com/ubuntu/`。

---

## ② 新建 sudo 用户（不要长期用 root）

```bash
adduser deploy                 # 交互式设置密码和信息
usermod -aG sudo deploy
# 免密 sudo（可选，方便自动化）
echo 'deploy ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/deploy
chmod 440 /etc/sudoers.d/deploy
```

---

## ③ 配置 SSH 密钥登录（在**本地电脑**执行，不是服务器上）

```bash
ssh-keygen -t ed25519 -C "you@example.com"      # 一路回车
ssh-copy-id deploy@<IP>                        # 或用下面这条手动推送
# cat ~/.ssh/id_ed25519.pub | ssh deploy@<IP> 'mkdir -p ~/.ssh && cat >> ~/.ssh/authorized_keys'
```

**务必另开一个终端验证密钥能登录成功，再继续下一步**，否则可能把自己锁在门外。

---

## ④ 加固 SSH（禁止 root 登录 + 禁用密码）

```bash
cat > /etc/ssh/sshd_config.d/99-hardening.conf <<'EOF'
Port 22
PermitRootLogin no
PasswordAuthentication no
PubkeyAuthentication yes
PermitEmptyPasswords no
ChallengeResponseAuthentication no
KbdInteractiveAuthentication no
UsePAM yes
X11Forwarding no
AllowUsers deploy
ClientAliveInterval 300
ClientAliveCountMax 2
MaxAuthTries 3
LoginGraceTime 30
EOF

chmod 600 /etc/ssh/sshd_config.d/99-hardening.conf
sshd -t && systemctl restart ssh      # sshd -t 校验语法，失败不会重启
```

> 改端口（可选，挡掉大量扫描）：把上面 `Port 22` 改成 `Port 2222`，先 `ufw allow 2222/tcp`，再 `systemctl restart ssh`，最后才 `ufw delete allow 22/tcp`。

---

## ⑤ 防火墙 UFW（先放通 SSH 再启用）

```bash
ufw default deny incoming
ufw default allow outgoing
ufw allow 22/tcp    comment 'SSH'
ufw allow 80/tcp    comment 'HTTP'
ufw allow 443/tcp   comment 'HTTPS'
ufw --force enable
ufw status verbose
```

常用维护：

```bash
ufw allow from 1.2.3.4 to any port 5432   # 只放行指定 IP 访问某端口
ufw delete allow 80/tcp
ufw reload
```

---

## ⑥ Fail2ban 防爆破

```bash
cat > /etc/fail2ban/jail.local <<'EOF'
[DEFAULT]
bantime  = 3600
findtime = 600
maxretry = 5
backend  = systemd

[sshd]
enabled = true
port    = 22
filter  = sshd
logpath = /var/log/auth.log
EOF

systemctl enable --now fail2ban
fail2ban-client status sshd
fail2ban-client set sshd unbanip 1.2.3.4      # 误封时解封
```

---

## ⑦ Swap 交换分区（内存 ≤ 2G 建议开）

```bash
fallocate -l 2G /swapfile
chmod 600 /swapfile
mkswap /swapfile && swapon /swapfile
echo '/swapfile none swap sw 0 0' >> /etc/fstab
echo 'vm.swappiness=10' > /etc/sysctl.d/99-swap.conf
sysctl -p /etc/sysctl.d/99-swap.conf
free -h && swapon --show
```

---

## ⑧ 自动安全更新

```bash
echo 'unattended-upgrades unattended-upgrades/enable_auto_updates boolean true' | debconf-set-selections
dpkg-reconfigure -f noninteractive unattended-upgrades
systemctl enable --now unattended-upgrades
```

---

## ⑨ Nginx + 免费 HTTPS 证书

```bash
apt -y install nginx
systemctl enable --now nginx

cat > /etc/nginx/sites-available/example.com <<'EOF'
server {
    listen 80;
    server_name example.com www.example.com;
    root /var/www/example.com;
    index index.html;

    location / {
        try_files $uri $uri/ =404;
    }

    # 反向代理到本机应用（按需启用）
    # location / {
    #     proxy_pass http://127.0.0.1:3000;
    #     proxy_set_header Host $host;
    #     proxy_set_header X-Real-IP $remote_addr;
    #     proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    #     proxy_set_header X-Forwarded-Proto $scheme;
    # }
}
EOF

mkdir -p /var/www/example.com && echo 'hello' > /var/www/example.com/index.html
ln -s /etc/nginx/sites-available/example.com /etc/nginx/sites-enabled/
rm -f /etc/nginx/sites-enabled/default
nginx -t && systemctl reload nginx
```

签发证书（**先把域名 A 记录解析到本机 IP**）：

```bash
apt -y install certbot python3-certbot-nginx
certbot --nginx -d example.com -d www.example.com -m you@example.com --agree-tos -n
certbot renew --dry-run                  # 验证自动续期
systemctl status certbot.timer           # 续期由 timer 自动跑
```

---

## ⑩ Docker（可选，推荐用官方源）

```bash
install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
chmod a+r /etc/apt/keyrings/docker.asc
echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] \
https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo "$VERSION_CODENAME") stable" \
  > /etc/apt/sources.list.d/docker.list

apt update
apt -y install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
systemctl enable --now docker
usermod -aG docker deploy                # 重新登录后生效
docker run --rm hello-world
```

> 国内拉不到官方源时，把 `docker.list` 里的地址换成 `https://mirrors.aliyun.com/docker-ce/linux/ubuntu`，并配置镜像加速器 `/etc/docker/daemon.json`（`registry-mirrors`）。

---

## 附 A：内核/网络小加固（可选）

```bash
cat > /etc/sysctl.d/99-hardening.conf <<'EOF'
net.ipv4.conf.all.rp_filter = 1
net.ipv4.conf.default.rp_filter = 1
net.ipv4.tcp_syncookies = 1
net.ipv4.icmp_echo_ignore_broadcasts = 1
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.all.accept_source_route = 0
net.ipv4.conf.all.log_martians = 1
kernel.dmesg_restrict = 1
EOF
sysctl --system
```

## 附 B：常用目录与排查命令

```bash
# 目录约定
mkdir -p /data/{app,backup,logs,ssl} && chown -R deploy:deploy /data

# 排查常用
ss -tulnp                 # 看监听端口
journalctl -u nginx -f    # 跟服务日志
journalctl -u ssh -f
last -a                   # 登录历史
tail -f /var/log/nginx/access.log
df -h && du -sh /var/* | sort -h
```

## 附 C：备份

```bash
# 简单定时打包（crontab -e）
0 3 * * * tar czf /data/backup/web-$(date +\%F).tar.gz /var/www /etc/nginx && \
          find /data/backup -name '*.tar.gz' -mtime +7 -delete
```

## 附 D：上线自检清单

```bash
echo "--- 自检 ---"
whoami && hostname && uptime
ufw status | head -5
fail2ban-client status sshd | grep -i 'currently banned'
ss -tulnp | grep -E ':22|:80|:443'
systemctl is-active nginx docker 2>/dev/null
certbot certificates 2>/dev/null | grep -E 'Domains|Expiry'
```

| 项目 | 状态 |
|---|---|
| 密钥登录可用、root 与密码登录已禁 | ✅ |
| UFW 已启用，仅放行 22/80/443 | ✅ |
| Fail2ban 运行中 | ✅ |
| 时区 Asia/Shanghai、NTP 同步 | ✅ |
| HTTPS 证书已签发且自动续期可跑 | ✅ |
| 快照/备份策略已配置 | ✅ |
