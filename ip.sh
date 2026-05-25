#!/bin/bash
# 定义颜色代码
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
BLUE='\033[0;34m'
PURPLE='\033[0;35m'
CYAN='\033[0;36m'
RESET='\033[0m'

# 离线压缩包路径
LOCAL_CADDY_TAR="/root/caddy_2.11.3_linux_amd64.tar.gz"

# 检查是否以 root 权限运行
check_root() {
    if [[ $EUID -ne 0 ]]; then
        echo -e "${RED}错误：请以 root 权限运行此脚本（使用 sudo）${RESET}"
        exit 1
    fi
}

# 检查离线安装包是否存在
check_local_package() {
    if [[ ! -f "${LOCAL_CADDY_TAR}" ]]; then
        echo -e "${RED}错误：未找到离线包 ${LOCAL_CADDY_TAR}${RESET}"
        echo -e "${YELLOW}请将压缩包上传至/root目录，命名为caddy_2.11.3_linux_amd64.tar.gz${RESET}"
        exit 1
    fi
}

# 检查 NaïveProxy 安装状态
check_naiveproxy_status() {
    if command -v caddy &> /dev/null; then
        return 0
    else
        return 1
    fi
}

# 检查 NaïveProxy 运行状态
check_naiveproxy_running() {
    if systemctl status caddy 2>/dev/null | grep -q "Active: active (running)"; then
        return 0
    else
        return 1
    fi
}

# 检查 80 和 443 端口
check_ports() {
    echo "检测80|443是否被占用"
    sleep 1
    ports_info=$(ss -ltnp 2>/dev/null | awk '$4 ~ /:(80|443)$/')
    if [[ -z "$ports_info" ]]; then
        echo "检测80|443没有被占用"
        sleep 1
    else
        echo "$ports_info"
        read -rp "是否结束占用端口的进程？按 Y 确认，其他键退出 [Y/n]: " yn
        yn=${yn:-Y}
        if [[ "$yn" =~ ^[Yy]$ ]]; then
            pids=$(echo "$ports_info" | grep -oP 'pid=\K[0-9]+' | sort -u)
            if [[ -n "$pids" ]]; then
                echo "$pids" | xargs -r kill -9
                echo "已结束80|443占用进程"
                sleep 1
            fi
        else
            echo "操作已取消"
            exit 1
        fi
    fi
}

# 生成一个未被占用的端口
generate_free_port() {
    local port
    while true; do
        port=$(shuf -i 1024-65535 -n 1)
        if ! ss -tuln 2>/dev/null | grep -q ":$port"; then
            echo "$port"
            break
        fi
    done
}

# 离线解压安装Caddy
offline_install_caddy() {
    echo "开始离线解压Caddy程序"
    mkdir -p /tmp/caddy_offline
    tar -zxf "${LOCAL_CADDY_TAR}" -C /tmp/caddy_offline
    cp -f /tmp/caddy_offline/caddy /usr/bin/
    chmod +x /usr/bin/caddy
    rm -rf /tmp/caddy_offline
    echo "Caddy离线部署完成"
}

# 安装 NaïveProxy
install_naiveproxy() {
    echo "开始离线安装 NaïveProxy"
    check_root
    check_local_package
    check_ports

    read -p "请输入本地解析域名: " domain_name
    if [[ -z "${domain_name}" ]]; then
        echo "域名不能为空。请重新运行脚本并输入有效的域名。"
        return 1
    fi

    random_http_port=$(generate_free_port)
    random_proxy_port=$(generate_free_port)

    admin_user=$(tr -dc A-Za-z < /dev/urandom | head -c 6)
    admin_pass=$(tr -dc A-Za-z < /dev/urandom | head -c 6)
    admin_mail=$(tr -dc A-Za-z < /dev/urandom | head -c 6)

    # 离线安装二进制程序
    offline_install_caddy

    echo "正在创建并配置 Caddyfile"
    mkdir -p /etc/caddy
    cat <<EOF > /etc/caddy/Caddyfile
{
    http_port ${random_http_port}
}
:${random_proxy_port}, ${domain_name}:${random_proxy_port}
tls ${admin_mail}@gmail.com
route {
    forward_proxy {
        basic_auth ${admin_user} ${admin_pass}
        hide_ip
        hide_via
        probe_resistance
    }
    reverse_proxy https://demo.cloudreve.org {
        header_up Host {upstream_hostport}
    }
}
EOF

    caddy fmt --overwrite /etc/caddy/Caddyfile
    caddy validate --config /etc/caddy/Caddyfile

    if ! getent group caddy > /dev/null; then
        groupadd --system caddy
    fi
    if ! id "caddy" > /dev/null 2>&1; then
        useradd --system --gid caddy --create-home --home-dir /var/lib/caddy --shell /usr/sbin/nologin caddy
    fi

    cat <<EOF > /etc/systemd/system/caddy.service
[Unit]
Description=Caddy
Documentation=https://caddyserver.com/docs/
After=network.target network-online.target
Requires=network-online.target

[Service]
User=caddy
Group=caddy
ExecStart=/usr/bin/caddy run --environ --config /etc/caddy/Caddyfile
ExecReload=/usr/bin/caddy reload --config /etc/caddy/Caddyfile
TimeoutStopSec=5s
LimitNOFILE=1048576
LimitNPROC=512
PrivateTmp=true
ProtectSystem=full
AmbientCapabilities=CAP_NET_BIND_SERVICE

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    systemctl enable caddy
    if ! systemctl start caddy; then
        echo -e "${RED}Caddy 服务启动失败${RESET}"
        return 1
    fi

    if check_naiveproxy_running; then
        echo -e "${GREEN}NaïveProxy 离线安装成功并正在运行${RESET}"
    else
        echo -e "${RED}Caddy 未正确启动${RESET}"
        return 1
    fi

    HOST_IP=$(hostname -I | awk '{print $1}')
    IP_COUNTRY="Local"

    cat << EOF > /etc/caddy/config.txt
naive+https://${admin_user}:${admin_pass}@${domain_name}:${random_proxy_port}#${IP_COUNTRY}
{
    "listen": "socks://127.0.0.1:1080",
    "proxy": "https://${admin_user}:${admin_pass}@${domain_name}:${random_proxy_port}"
}
EOF

    echo ""
    echo -e "${GREEN}=== 节点配置信息 ===${RESET}"
    echo "naive+https://${admin_user}:${admin_pass}@${domain_name}:${random_proxy_port}#${IP_COUNTRY}"
    cat <<EOF
{
    "listen": "socks://127.0.0.1:1080",
    "proxy": "https://${admin_user}:${admin_pass}@${domain_name}:${random_proxy_port}"
}
EOF
}

# 启动 NaïveProxy
start_naiveproxy() {
    echo "正在启动 NaïveProxy"
    if systemctl start caddy; then
        echo -e "${GREEN}NaïveProxy 启动成功${RESET}"
    else
        echo -e "${RED}NaïveProxy 启动失败${RESET}"
    fi
}

# 停止 NaïveProxy
stop_naiveproxy() {
    echo "正在停止 NaïveProxy"
    if systemctl stop caddy; then
        echo -e "${GREEN}NaïveProxy 停止成功${RESET}"
    else
        echo -e "${RED}NaïveProxy 停止失败${RESET}"
    fi
}

# 离线更新内核（复用本地压缩包重新覆盖安装）
update_naiveproxy() {
    echo "离线重新部署Caddy内核"
    check_root
    check_local_package
    systemctl stop caddy
    offline_install_caddy
    systemctl start caddy
    echo -e "${GREEN}离线更新完成${RESET}"
}

# 查看 NaïveProxy 配置
view_naiveproxy() {
    [[ -f /etc/caddy/config.txt ]] && cat /etc/caddy/config.txt || echo "暂无配置文件"
}

# 卸载 NaïveProxy
uninstall_naiveproxy() {
    echo "正在卸载 NaïveProxy"
    systemctl stop caddy 2>/dev/null
    systemctl disable caddy 2>/dev/null
    rm -f /usr/bin/caddy
    rm -rf /etc/caddy
    rm -f /etc/systemd/system/caddy.service
    systemctl daemon-reload
    echo -e "${GREEN}NaïveProxy 卸载成功${RESET}"
}

# 显示菜单
show_menu() {
    clear
    check_naiveproxy_status
    naiveproxy_status=$?
    check_naiveproxy_running
    naiveproxy_running=$?

    echo -e "${GREEN}=== NaïveProxy 离线管理工具 ===${RESET}"
    echo -e "当前状态: $( [ ${naiveproxy_status} -eq 0 ] && echo "${GREEN}已安装${RESET}" || echo "${RED}未安装${RESET}" )"
    echo -e "运行状态: $( [ ${naiveproxy_running} -eq 0 ] && echo "${GREEN}已运行${RESET}" || echo "${RED}未运行${RESET}" )"
    echo ""
    echo "1. 离线安装 NaïveProxy 服务"
    echo "2. 启动 NaïveProxy 服务"
    echo "3. 停止 NaïveProxy 服务"
    echo "4. 卸载 NaïveProxy 服务"
    echo "5. 离线重新更新内核"
    echo "6. 查看 NaïveProxy 配置"
    echo "7. 重启 NaïveProxy 服务"
    echo "0. 退出"
    echo -e "${GREEN}===========================${RESET}"
    read -p "请输入选项编号: " choice
    echo ""
}

# 捕获 Ctrl+C 信号
trap 'echo -e "${RED}已取消操作${RESET}"; exit' INT

# 主循环
while true; do
    show_menu
    case "${choice}" in
        1) install_naiveproxy ;;
        2) start_naiveproxy ;;
        3) stop_naiveproxy ;;
        4) uninstall_naiveproxy ;;
        5) update_naiveproxy ;;
        6) view_naiveproxy ;;
        7) systemctl restart caddy ;;
        0)
            echo -e "${GREEN}已退出离线管理程序${RESET}"
            exit 0
            ;;
        *)
            echo -e "${RED}无效的选项${RESET}"
            ;;
    esac
    read -p "按 enter 键继续..."
done
