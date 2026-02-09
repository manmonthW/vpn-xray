#!/usr/bin/env bash
#
# VLESS + XTLS + Reality 一键部署脚本
# 支持: Ubuntu 20.04+ / Debian 11+
# 用法: bash setup-reality.sh
#
set -euo pipefail

# ============================================================
# 颜色与输出工具
# ============================================================
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

info()  { echo -e "${GREEN}[INFO]${NC} $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
error() { echo -e "${RED}[ERROR]${NC} $*"; }
step()  { echo -e "\n${CYAN}${BOLD}========== $* ==========${NC}"; }

# ============================================================
# 预检
# ============================================================
check_root() {
    if [[ $EUID -ne 0 ]]; then
        error "请使用 root 用户运行此脚本: sudo bash $0"
        exit 1
    fi
}

check_os() {
    if [[ ! -f /etc/os-release ]]; then
        error "无法识别操作系统"
        exit 1
    fi
    source /etc/os-release
    OS_ID="$ID"
    OS_VERSION="${VERSION_ID%%.*}"

    case "$OS_ID" in
        ubuntu)
            if (( OS_VERSION < 20 )); then
                error "需要 Ubuntu 20.04+，当前为 $VERSION_ID"
                exit 1
            fi
            ;;
        debian)
            if (( OS_VERSION < 11 )); then
                error "需要 Debian 11+，当前为 $VERSION_ID"
                exit 1
            fi
            ;;
        *)
            warn "未经测试的系统: $ID $VERSION_ID，继续尝试..."
            ;;
    esac
    info "系统: $PRETTY_NAME"
}

check_port_443() {
    if ss -tlnp | grep -q ':443\b'; then
        local proc
        proc=$(ss -tlnp | grep ':443\b' | grep -oP 'users:\(\("\K[^"]+' | head -1)
        if [[ "$proc" == "xray" ]]; then
            warn "Xray 已在监听 443 端口，将重新配置"
        else
            error "端口 443 已被 $proc 占用，请先停止该服务"
            exit 1
        fi
    fi
}

# ============================================================
# 系统优化
# ============================================================
enable_bbr() {
    step "1/7 开启 BBR 拥塞控制"

    local current
    current=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "unknown")
    if [[ "$current" == "bbr" ]]; then
        info "BBR 已启用，跳过"
        return
    fi

    cat > /etc/sysctl.d/99-bbr.conf <<'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
    sysctl -p /etc/sysctl.d/99-bbr.conf > /dev/null 2>&1
    info "BBR 已启用"
}

tune_network() {
    step "2/7 网络参数调优"

    cat > /etc/sysctl.d/99-network-tuning.conf <<'EOF'
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.ipv4.tcp_rmem = 4096 87380 16777216
net.ipv4.tcp_wmem = 4096 65536 16777216
net.ipv4.tcp_window_scaling = 1
net.core.somaxconn = 65535
net.core.netdev_max_backlog = 65535
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_keepalive_time = 600
net.ipv4.tcp_keepalive_intvl = 30
net.ipv4.tcp_keepalive_probes = 5
net.ipv4.ip_local_port_range = 1024 65535
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_fastopen = 3
EOF
    sysctl -p /etc/sysctl.d/99-network-tuning.conf > /dev/null 2>&1
    info "网络参数已调优"
}

# ============================================================
# 安装 Xray
# ============================================================
install_xray() {
    step "3/7 安装 Xray-core"

    if command -v xray &>/dev/null; then
        local ver
        ver=$(xray version 2>/dev/null | head -1 | awk '{print $2}')
        info "Xray 已安装，版本: $ver"
        read -rp "是否重新安装最新版? [y/N]: " reinstall
        if [[ ! "$reinstall" =~ ^[Yy]$ ]]; then
            return
        fi
    fi

    info "正在安装 Xray-core..."
    bash -c "$(curl -L https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ install 2>&1 | tail -5

    if ! command -v xray &>/dev/null; then
        error "Xray 安装失败"
        exit 1
    fi

    local ver
    ver=$(xray version 2>/dev/null | head -1 | awk '{print $2}')
    info "Xray $ver 安装成功"
}

# ============================================================
# 生成密钥
# ============================================================
generate_keys() {
    step "4/7 生成密钥"

    UUID=$(xray uuid)
    info "UUID: $UUID"

    local x25519_output
    x25519_output=$(xray x25519)

    # v26.x 输出: PrivateKey / Password(=公钥) / Hash32
    # 旧版输出:   Private key / Public key
    PRIVATE_KEY=$(echo "$x25519_output" | grep -iE '^Private' | awk '{print $NF}')
    # "Password" 行就是公钥(v26.x改名), 旧版则取 "Public" 行
    PUBLIC_KEY=$(echo "$x25519_output" | grep -iE '^(Password|Public)' | head -1 | awk '{print $NF}')

    if [[ -z "$PRIVATE_KEY" || -z "$PUBLIC_KEY" ]]; then
        error "密钥生成失败，xray x25519 输出:\n$x25519_output"
        exit 1
    fi

    SHORT_ID=$(openssl rand -hex 4)

    info "私钥(服务端): $PRIVATE_KEY"
    info "公钥(客户端): $PUBLIC_KEY"
    info "ShortId:      $SHORT_ID"
}

# ============================================================
# 选择并验证 dest 目标
# ============================================================
validate_dest() {
    local domain="$1"
    local ok=true

    # 检查 Cloudflare
    local headers
    headers=$(curl -sI --connect-timeout 10 --max-time 15 "https://$domain" 2>/dev/null || true)
    if echo "$headers" | grep -qi 'cloudflare\|cf-ray'; then
        warn "  $domain 在 Cloudflare 后面 — 不能用"
        ok=false
    fi

    # 检查 TLS 1.3 + HTTP/2
    local status
    status=$(curl -sI --connect-timeout 10 --max-time 15 --tlsv1.3 --http2 "https://$domain" 2>/dev/null | head -1 || true)
    if [[ -z "$status" ]]; then
        warn "  $domain 无响应或不支持 TLS 1.3"
        ok=false
    fi

    # 检查重定向
    local code
    code=$(curl -so /dev/null --connect-timeout 10 --max-time 15 -w "%{http_code}" "https://$domain" 2>/dev/null || echo "000")
    if [[ "$code" =~ ^3 ]]; then
        warn "  $domain 返回重定向($code) — 不理想"
        ok=false
    fi

    if $ok; then
        info "  $domain — TLS1.3 + H2 正常，无 Cloudflare，无重定向"
    fi

    $ok
}

select_dest() {
    step "5/7 选择伪装目标(dest)"

    local candidates=("www.microsoft.com" "www.mozilla.org" "www.samsung.com" "www.swift.org" "www.tesla.com" "addons.mozilla.org")
    local valid_dests=()

    echo ""
    info "正在验证候选 dest 站点..."
    echo ""

    for domain in "${candidates[@]}"; do
        if validate_dest "$domain"; then
            valid_dests+=("$domain")
        fi
    done

    echo ""
    if [[ ${#valid_dests[@]} -eq 0 ]]; then
        warn "所有预设 dest 均不可用，使用 www.microsoft.com 作为默认值"
        DEST="www.microsoft.com"
    else
        info "可用的 dest 站点:"
        for i in "${!valid_dests[@]}"; do
            echo -e "  ${GREEN}$((i+1)))${NC} ${valid_dests[$i]}"
        done
        echo -e "  ${GREEN}$((${#valid_dests[@]}+1)))${NC} 自定义输入"
        echo ""

        while true; do
            read -rp "选择 dest [默认 1]: " choice
            choice="${choice:-1}"
            if [[ "$choice" =~ ^[0-9]+$ ]]; then
                if (( choice >= 1 && choice <= ${#valid_dests[@]} )); then
                    DEST="${valid_dests[$((choice-1))]}"
                    break
                elif (( choice == ${#valid_dests[@]}+1 )); then
                    read -rp "输入自定义 dest 域名: " custom_dest
                    if validate_dest "$custom_dest"; then
                        DEST="$custom_dest"
                        break
                    else
                        warn "该域名验证未通过，确定要用吗? [y/N]"
                        read -r force
                        if [[ "$force" =~ ^[Yy]$ ]]; then
                            DEST="$custom_dest"
                            break
                        fi
                    fi
                fi
            fi
            warn "无效输入，请重新选择"
        done
    fi

    info "选定 dest: $DEST"
}

# ============================================================
# 写入 Xray 配置
# ============================================================
write_config() {
    step "6/7 写入 Xray 配置"

    local config_path="/usr/local/etc/xray/config.json"

    # 检测 Xray 版本决定 network 字段值
    # v24.9.16+ 使用 "raw"，旧版使用 "tcp"
    local xray_ver network_value="raw"
    xray_ver=$(xray version 2>/dev/null | head -1 | awk '{print $2}')
    # 提取主版本号 (例如 26.2.6 -> 26, 1.8.4 -> 1)
    local major="${xray_ver%%.*}"
    if [[ "$major" =~ ^[0-9]+$ ]] && (( major < 24 )); then
        network_value="tcp"
        info "检测到旧版 Xray($xray_ver)，使用 network: tcp"
    else
        info "Xray $xray_ver，使用 network: raw"
    fi

    cat > "$config_path" <<XRAYEOF
{
    "log": {
        "loglevel": "warning"
    },
    "dns": {
        "servers": [
            "1.1.1.1",
            "8.8.8.8"
        ]
    },
    "inbounds": [
        {
            "listen": "0.0.0.0",
            "port": 443,
            "protocol": "vless",
            "settings": {
                "clients": [
                    {
                        "id": "$UUID",
                        "email": "user1@xray",
                        "flow": "xtls-rprx-vision"
                    }
                ],
                "decryption": "none"
            },
            "streamSettings": {
                "network": "$network_value",
                "security": "reality",
                "realitySettings": {
                    "dest": "$DEST:443",
                    "serverNames": [
                        "$DEST"
                    ],
                    "privateKey": "$PRIVATE_KEY",
                    "shortIds": [
                        "",
                        "$SHORT_ID"
                    ]
                }
            },
            "sniffing": {
                "enabled": true,
                "destOverride": [
                    "http",
                    "tls",
                    "quic"
                ],
                "routeOnly": true
            }
        }
    ],
    "outbounds": [
        {
            "protocol": "freedom",
            "tag": "direct"
        },
        {
            "protocol": "blackhole",
            "tag": "block"
        }
    ],
    "routing": {
        "domainStrategy": "AsIs",
        "rules": [
            {
                "type": "field",
                "ip": [
                    "geoip:private"
                ],
                "outboundTag": "block"
            },
            {
                "type": "field",
                "protocol": [
                    "bittorrent"
                ],
                "outboundTag": "block"
            }
        ]
    }
}
XRAYEOF

    # 验证配置
    info "验证配置文件..."
    if ! xray run -test -c "$config_path" 2>&1 | grep -q "Configuration OK"; then
        error "配置文件验证失败:"
        xray run -test -c "$config_path" 2>&1
        exit 1
    fi
    info "配置验证通过"

    # 启动服务
    systemctl enable xray > /dev/null 2>&1
    systemctl restart xray
    sleep 2

    if systemctl is-active --quiet xray; then
        info "Xray 服务启动成功"
    else
        error "Xray 启动失败，日志:"
        journalctl -u xray --no-pager -n 20
        exit 1
    fi
}

# ============================================================
# 防火墙
# ============================================================
setup_firewall() {
    step "7/7 配置防火墙"

    if ! command -v ufw &>/dev/null; then
        info "安装 UFW..."
        apt-get install -y ufw > /dev/null 2>&1
    fi

    # 获取当前 SSH 端口，防止锁死自己
    local ssh_port
    ssh_port=$(ss -tlnp | grep -E 'sshd|systemd' | grep -oP ':\K[0-9]+' | sort -u | head -1)
    ssh_port="${ssh_port:-22}"

    ufw allow "$ssh_port/tcp" comment "SSH" > /dev/null 2>&1
    ufw allow 443/tcp comment "Xray Reality" > /dev/null 2>&1

    if ! ufw status | grep -q "Status: active"; then
        echo "y" | ufw enable > /dev/null 2>&1
    fi

    info "防火墙已启用: SSH($ssh_port) + Xray(443)"
}

# ============================================================
# AWS 检测与提醒
# ============================================================
check_aws_security_group() {
    # 尝试获取 IMDSv2 token 判断是否在 AWS 上
    local token
    token=$(curl -s -X PUT --connect-timeout 2 --max-time 3 \
        "http://169.254.169.254/latest/api/token" \
        -H "X-aws-ec2-metadata-token-ttl-seconds: 60" 2>/dev/null || true)

    if [[ -z "$token" ]]; then
        return  # 不在 AWS 上，跳过
    fi

    IS_AWS=true

    local instance_id sg_name sg_id
    instance_id=$(curl -s -H "X-aws-ec2-metadata-token: $token" \
        http://169.254.169.254/latest/meta-data/instance-id 2>/dev/null || true)
    sg_name=$(curl -s -H "X-aws-ec2-metadata-token: $token" \
        http://169.254.169.254/latest/meta-data/security-groups 2>/dev/null || true)
    local mac
    mac=$(curl -s -H "X-aws-ec2-metadata-token: $token" \
        http://169.254.169.254/latest/meta-data/mac 2>/dev/null || true)
    sg_id=$(curl -s -H "X-aws-ec2-metadata-token: $token" \
        "http://169.254.169.254/latest/meta-data/network/interfaces/macs/$mac/security-group-ids" 2>/dev/null || true)

    AWS_INSTANCE_ID="$instance_id"
    AWS_SG_NAME="$sg_name"
    AWS_SG_ID="$sg_id"
}

print_aws_warning() {
    if [[ "${IS_AWS:-false}" != "true" ]]; then
        return
    fi

    echo ""
    echo -e "${RED}${BOLD}!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!${NC}"
    echo -e "${RED}${BOLD}!!          AWS 安全组配置提醒（必读）              !!${NC}"
    echo -e "${RED}${BOLD}!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!${NC}"
    echo ""
    echo -e "  你的实例在 AWS EC2 上运行。"
    echo -e "  UFW 防火墙已配置好，但 ${RED}AWS 安全组是额外的一层防火墙${NC}。"
    echo -e "  如果安全组没有放行 443 端口，手机/电脑 ${RED}连不上${NC}。"
    echo ""
    echo -e "  ${BOLD}你的实例信息:${NC}"
    echo -e "    实例 ID:  ${CYAN}${AWS_INSTANCE_ID}${NC}"
    echo -e "    安全组名: ${CYAN}${AWS_SG_NAME}${NC}"
    echo -e "    安全组 ID: ${CYAN}${AWS_SG_ID}${NC}"
    echo ""
    echo -e "  ${BOLD}请去 AWS 控制台操作:${NC}"
    echo -e "    1. EC2 → 安全组 → 找到 ${YELLOW}${AWS_SG_NAME} (${AWS_SG_ID})${NC}"
    echo -e "    2. 编辑${BOLD}入站规则${NC} → 添加规则"
    echo -e "    3. 类型: ${GREEN}HTTPS${NC} | 端口: ${GREEN}443${NC} | 来源: ${GREEN}0.0.0.0/0${NC}"
    echo -e "    4. 保存规则"
    echo ""
    echo -e "  ${RED}注意: 一定要改上面显示的安全组，别改错了！${NC}"
    echo -e "${RED}${BOLD}!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!${NC}"
    echo ""
}

# ============================================================
# 获取服务器公网 IP
# ============================================================
get_public_ip() {
    SERVER_IP=$(curl -s --connect-timeout 5 https://ifconfig.me 2>/dev/null \
        || curl -s --connect-timeout 5 https://api.ipify.org 2>/dev/null \
        || curl -s --connect-timeout 5 https://icanhazip.com 2>/dev/null \
        || echo "YOUR_SERVER_IP")

    if [[ "$SERVER_IP" == "YOUR_SERVER_IP" ]]; then
        warn "无法自动获取公网 IP，请手动替换分享链接中的 YOUR_SERVER_IP"
    fi
}

# ============================================================
# 生成分享链接 & 输出结果
# ============================================================
print_result() {
    local share_link="vless://${UUID}@${SERVER_IP}:443?security=reality&sni=${DEST}&fp=chrome&pbk=${PUBLIC_KEY}&sid=${SHORT_ID}&type=tcp&flow=xtls-rprx-vision&encryption=none#Reality-${SERVER_IP}"

    # 保存到文件
    local info_file="/root/reality-info.txt"
    cat > "$info_file" <<INFOEOF
============================================================
  VLESS + XTLS + Reality 配置信息
  生成时间: $(date '+%Y-%m-%d %H:%M:%S')
============================================================

--- 分享链接 (复制到客户端即可导入) ---
${share_link}

--- 服务器信息 ---
服务器 IP:    ${SERVER_IP}
端口:         443
协议:         VLESS
加密:         none
Flow:         xtls-rprx-vision
伪装目标:     ${DEST}
Xray 版本:    $(xray version 2>/dev/null | head -1 | awk '{print $2}')

--- 密钥信息 (妥善保管，不要公开) ---
UUID:         ${UUID}
私钥(服务端):  ${PRIVATE_KEY}
公钥(客户端):  ${PUBLIC_KEY}
ShortId:      ${SHORT_ID}

--- 客户端手动配置参数 ---
协议:         VLESS
地址:         ${SERVER_IP}
端口:         443
UUID:         ${UUID}
Flow:         xtls-rprx-vision
加密:         none
传输:         tcp
安全:         reality
SNI:          ${DEST}
Fingerprint:  chrome
PublicKey:    ${PUBLIC_KEY}
ShortId:      ${SHORT_ID}

--- 客户端软件下载 ---
Android:  v2rayNG  (GitHub: 2dust/v2rayNG)
iOS:      Shadowrocket (App Store, 需非国区 Apple ID)
Windows:  v2rayN   (GitHub: 2dust/v2rayN)
macOS:    v2rayN   (GitHub: 2dust/v2rayN)

--- 配置方法 ---
1. 复制上面的"分享链接"
2. 在客户端 APP 中选择"从剪贴板导入"
3. 如果导入后 TLS 显示 none，需要手动配置:
   - 开启 TLS
   - XTLS 选 xtls-rprx-vision
   - 填入公钥和 ShortId
   - SNI 填 ${DEST}
   - Fingerprint 选 chrome

--- 服务器管理命令 ---
查看状态:     systemctl status xray
重启服务:     systemctl restart xray
查看日志:     journalctl -u xray -f
编辑配置:     nano /usr/local/etc/xray/config.json
验证配置:     xray run -test -c /usr/local/etc/xray/config.json
更新 Xray:    bash -c "\$(curl -L https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ install

============================================================
INFOEOF

    chmod 600 "$info_file"

    # 终端输出
    echo ""
    echo -e "${GREEN}${BOLD}============================================================${NC}"
    echo -e "${GREEN}${BOLD}        部署完成！${NC}"
    echo -e "${GREEN}${BOLD}============================================================${NC}"
    echo ""
    echo -e "${BOLD}分享链接 (复制即用):${NC}"
    echo ""
    echo -e "${CYAN}${share_link}${NC}"
    echo ""
    echo -e "${BOLD}连接参数:${NC}"
    echo -e "  服务器:      ${SERVER_IP}"
    echo -e "  端口:        443"
    echo -e "  UUID:        ${UUID}"
    echo -e "  公钥:        ${PUBLIC_KEY}"
    echo -e "  ShortId:     ${SHORT_ID}"
    echo -e "  SNI:         ${DEST}"
    echo -e "  Flow:        xtls-rprx-vision"
    echo -e "  Fingerprint: chrome"
    echo ""
    echo -e "${BOLD}客户端使用方法:${NC}"
    echo -e "  ${GREEN}Android${NC} — v2rayNG:     复制链接 → + → 从剪贴板导入"
    echo -e "  ${GREEN}iOS${NC}     — Shadowrocket: 复制链接 → 打开APP自动识别"
    echo -e "  ${GREEN}Windows${NC} — v2rayN:      复制链接 → Ctrl+V 导入"
    echo ""

    # AWS 提醒
    print_aws_warning

    echo -e "配置信息已保存到: ${YELLOW}/root/reality-info.txt${NC}"
    echo -e "${RED}请妥善保管，不要公开分享！${NC}"
    echo ""
}

# ============================================================
# 添加用户 (供后续使用)
# ============================================================
add_user() {
    local config_path="/usr/local/etc/xray/config.json"

    local new_uuid
    new_uuid=$(xray uuid)
    local new_short_id
    new_short_id=$(openssl rand -hex 4)
    local new_email="$1"

    # 用 python3 安全修改 JSON (避免 sed 出错)
    python3 <<PYEOF
import json

with open("$config_path", "r") as f:
    config = json.load(f)

new_client = {
    "id": "$new_uuid",
    "email": "$new_email",
    "flow": "xtls-rprx-vision"
}
config["inbounds"][0]["settings"]["clients"].append(new_client)

short_ids = config["inbounds"][0]["streamSettings"]["realitySettings"]["shortIds"]
if "$new_short_id" not in short_ids:
    short_ids.append("$new_short_id")

with open("$config_path", "w") as f:
    json.dump(config, f, indent=4, ensure_ascii=False)
PYEOF

    systemctl restart xray

    local dest
    dest=$(python3 -c "
import json
with open('$config_path') as f:
    c = json.load(f)
d = c['inbounds'][0]['streamSettings']['realitySettings']['dest']
print(d.replace(':443',''))
")

    local share_link="vless://${new_uuid}@${SERVER_IP}:443?security=reality&sni=${dest}&fp=chrome&pbk=${PUBLIC_KEY}&sid=${new_short_id}&type=tcp&flow=xtls-rprx-vision&encryption=none#Reality-${new_email}"

    echo ""
    info "用户 ${new_email} 已添加"
    echo ""
    echo -e "${BOLD}分享链接:${NC}"
    echo -e "${CYAN}${share_link}${NC}"
    echo ""
}

# ============================================================
# 查看当前配置信息
# ============================================================
show_info() {
    if [[ -f /root/reality-info.txt ]]; then
        cat /root/reality-info.txt
    else
        error "未找到配置信息文件，请先运行安装"
    fi
}

# ============================================================
# 卸载
# ============================================================
uninstall() {
    echo ""
    warn "即将卸载 Xray 并清除所有配置"
    read -rp "确定要卸载吗? [y/N]: " confirm
    if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
        info "已取消"
        return
    fi

    systemctl stop xray 2>/dev/null || true
    systemctl disable xray 2>/dev/null || true
    bash -c "$(curl -L https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ remove 2>&1 | tail -3

    rm -f /etc/sysctl.d/99-bbr.conf
    rm -f /etc/sysctl.d/99-network-tuning.conf
    rm -f /root/reality-info.txt

    info "卸载完成"
}

# ============================================================
# 主菜单
# ============================================================
show_menu() {
    echo ""
    echo -e "${CYAN}${BOLD}VLESS + XTLS + Reality 管理脚本${NC}"
    echo -e "────────────────────────────────"
    echo -e "  ${GREEN}1)${NC} 全新安装"
    echo -e "  ${GREEN}2)${NC} 查看配置信息"
    echo -e "  ${GREEN}3)${NC} 添加用户"
    echo -e "  ${GREEN}4)${NC} 卸载"
    echo -e "  ${GREEN}0)${NC} 退出"
    echo ""
}

# ============================================================
# 全新安装主流程
# ============================================================
full_install() {
    check_os
    check_port_443

    info "正在更新系统包索引..."
    apt-get update -qq > /dev/null 2>&1

    # 确保基础工具存在
    apt-get install -y -qq curl unzip openssl > /dev/null 2>&1

    enable_bbr
    tune_network
    install_xray
    generate_keys
    select_dest
    write_config
    setup_firewall
    get_public_ip
    check_aws_security_group
    print_result
}

# ============================================================
# 入口
# ============================================================
main() {
    check_root

    # 支持命令行参数直接调用
    case "${1:-}" in
        install)
            full_install
            exit 0
            ;;
        info)
            show_info
            exit 0
            ;;
        add-user)
            if [[ -z "${2:-}" ]]; then
                error "用法: $0 add-user <邮箱标识>"
                exit 1
            fi
            get_public_ip
            # 读取已保存的公钥
            if [[ -f /root/reality-info.txt ]]; then
                PUBLIC_KEY=$(grep '^公钥' /root/reality-info.txt | awk '{print $NF}')
            else
                error "未找到配置信息，请先运行安装"
                exit 1
            fi
            add_user "$2"
            exit 0
            ;;
        uninstall)
            uninstall
            exit 0
            ;;
        "")
            ;; # 显示菜单
        *)
            echo "用法: $0 [install|info|add-user <email>|uninstall]"
            exit 1
            ;;
    esac

    # 交互菜单
    while true; do
        show_menu
        read -rp "请选择 [0-4]: " opt
        case "$opt" in
            1) full_install ;;
            2) show_info ;;
            3)
                read -rp "输入用户标识(如邮箱): " email
                get_public_ip
                if [[ -f /root/reality-info.txt ]]; then
                    PUBLIC_KEY=$(grep '^公钥' /root/reality-info.txt | awk '{print $NF}')
                fi
                add_user "$email"
                ;;
            4) uninstall ;;
            0) exit 0 ;;
            *) warn "无效选择" ;;
        esac
    done
}

main "$@"
