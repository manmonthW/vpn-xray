# VLESS + XTLS + Reality 一键部署脚本

在全新 VPS 上一键部署 VLESS + XTLS Vision + Reality 代理服务，无需域名，无需证书。

## 什么是 Reality？

Reality 是 [Xray-core](https://github.com/XTLS/Xray-core) 实现的新一代 TLS 伪装协议：

- **无需域名** — 不需要购买域名
- **无需证书** — 不需要申请 TLS 证书
- **完美伪装** — 服务器伪装成合法大站（如微软），审查者看到的 TLS 握手与真实访问完全一致
- **主动防御** — 未经授权的探测会被透明转发到伪装目标，无法识别为代理
- **高性能** — XTLS Vision 消除双重加密开销

## 系统要求

| 项目 | 要求 |
|------|------|
| 系统 | Ubuntu 20.04+ / Debian 11+ |
| 配置 | 1 vCPU / 512MB RAM / 10GB 磁盘 |
| 网络 | 443 端口可用 |
| 权限 | root |

## 快速开始

### 一键安装

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/manmonthW/vpn-xray/main/setup-reality.sh) install
```

或者克隆后运行：

```bash
git clone https://github.com/manmonthW/vpn-xray.git
cd vpn-xray
bash setup-reality.sh
```

### 管理命令

```bash
# 交互菜单
bash setup-reality.sh

# 直接安装
bash setup-reality.sh install

# 查看配置信息和分享链接
bash setup-reality.sh info

# 添加新用户
bash setup-reality.sh add-user user2@mail

# 卸载
bash setup-reality.sh uninstall
```

## 安装过程

脚本自动完成以下 7 个步骤：

```
1. 开启 BBR 拥塞控制（提升 2-24 倍吞吐量）
2. 网络参数调优（TCP 缓冲区、Fast Open 等）
3. 安装最新 Xray-core
4. 生成密钥（UUID + x25519 密钥对 + ShortId）
5. 选择并验证伪装目标（自动检测 Cloudflare/TLS1.3/重定向）
6. 写入配置并启动服务
7. 配置 UFW 防火墙
```

安装完成后自动输出分享链接，复制到手机/电脑客户端即可使用。

## 客户端配置

### 分享链接导入（推荐）

安装完成后会生成 `vless://` 分享链接，在客户端中选择"从剪贴板导入"即可。

### 客户端软件

| 平台 | 推荐客户端 | 获取方式 |
|------|-----------|---------|
| Android | [v2rayNG](https://github.com/2dust/v2rayNG/releases) | GitHub / Google Play |
| iOS | Shadowrocket | App Store（需非国区 Apple ID，$2.99） |
| Windows | [v2rayN](https://github.com/2dust/v2rayN/releases) | GitHub |
| macOS | [v2rayN](https://github.com/2dust/v2rayN/releases) | GitHub |
| Linux | Xray-core CLI / [NekoBox](https://github.com/MatsuriDayo/nekoray/releases) | GitHub |

### 手动配置参数

如果链接导入不完整，按以下参数手动填写：

| 参数 | 值 |
|------|-----|
| 协议 | VLESS |
| 地址 | 你的服务器 IP |
| 端口 | 443 |
| UUID | （安装时生成） |
| Flow | xtls-rprx-vision |
| 加密 | none |
| 传输 | tcp |
| TLS | reality |
| SNI | （安装时选择的伪装目标） |
| Fingerprint | chrome |
| PublicKey | （安装时生成） |
| ShortId | （安装时生成） |

### Shadowrocket (iOS) 特别说明

如果粘贴链接导入后 TLS 显示为 `none`，需要手动修改：

1. 点击节点进入编辑
2. 开启 **TLS**
3. **XTLS** 选 `xtls-rprx-vision`
4. 填入 **公钥**（PublicKey）和 **短 ID**（ShortId）
5. **SNI** 填伪装目标域名
6. **Fingerprint** 选 `chrome`

> 填了公钥就等于启用了 Reality，Shadowrocket 没有单独的 "reality" 开关。

## 常见问题

### 连接超时？

**排查顺序：**

1. **云服务商安全组**（最常见原因）
   - AWS：EC2 → 安全组 → 入站规则 → 添加 HTTPS/443/0.0.0.0/0
   - 阿里云/腾讯云：安全组 → 添加 443 端口放行规则
   - **注意**：一定要改实例实际绑定的那个安全组，别改错了

2. **系统防火墙**
   ```bash
   ufw status     # 检查 443 是否在列表中
   ufw allow 443/tcp
   ```

3. **Xray 服务**
   ```bash
   systemctl status xray        # 是否在运行
   ss -tlnp | grep 443          # 是否在监听
   journalctl -u xray -f        # 查看实时日志
   ```

4. **抓包验证**
   ```bash
   # 看看流量有没有到达服务器
   tcpdump -i any port 443 -c 10 -nn
   ```

### 连上了但速度慢？

```bash
# 确认 BBR 已启用
sysctl net.ipv4.tcp_congestion_control
# 应输出: net.ipv4.tcp_congestion_control = bbr
```

### 如何更新 Xray？

```bash
bash -c "$(curl -L https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ install
systemctl restart xray
```

## 避坑指南

| 坑 | 说明 |
|----|------|
| AWS 安全组改错 | 实例可能挂了多个安全组，改了没绑定的那个不生效。脚本会自动检测并提示正确的安全组 |
| dest 在 Cloudflare 后 | Cloudflare 使用私有证书，TLS 握手会失败。脚本自动检测并排除 |
| dest 有重定向 | 301/302 重定向会导致问题。脚本自动检测 |
| Xray 版本不兼容 | v24.9.16+ 的 `"network": "tcp"` 改为 `"raw"`。脚本自动适配 |
| flow 未设置 | 服务端和客户端都必须设 `xtls-rprx-vision`，否则没有 XTLS 加速 |
| 密钥对不匹配 | 私钥和公钥必须来自同一次 `xray x25519` 生成 |
| 端口不是 443 | Reality 设计为伪装 HTTPS，用非 443 端口会显得可疑 |
| 时间不同步 | 服务器确保 NTP 开启：`timedatectl set-ntp true` |

## 文件说明

```
setup-reality.sh              # 一键部署脚本
/usr/local/etc/xray/config.json  # Xray 服务端配置（安装后生成）
/root/reality-info.txt           # 密钥和分享链接（安装后生成，权限 600）
```

## 服务器管理

```bash
# 查看状态
systemctl status xray

# 启动/停止/重启
systemctl start xray
systemctl stop xray
systemctl restart xray

# 查看实时日志
journalctl -u xray -f

# 验证配置文件
xray run -test -c /usr/local/etc/xray/config.json

# 编辑配置
nano /usr/local/etc/xray/config.json
```

## 安全建议

- 分享链接包含密钥，**不要公开发布**
- 给不同的人使用时，用 `bash setup-reality.sh add-user` 创建独立账号
- SSH 建议改为密钥登录并更换默认端口
- 定期更新系统：`apt update && apt upgrade -y`

## 相关项目

- [Xray-core](https://github.com/XTLS/Xray-core) — 核心引擎
- [REALITY](https://github.com/XTLS/REALITY) — Reality 协议说明
- [v2rayN](https://github.com/2dust/v2rayN) — Windows/macOS 客户端
- [v2rayNG](https://github.com/2dust/v2rayNG) — Android 客户端

## License

MIT
