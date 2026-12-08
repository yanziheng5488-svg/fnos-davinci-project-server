#!/bin/bash
# 局域网 IP 检测（容器内使用，镜像中没有 ip 命令，直接解析 /proc）
#
# 原理：在 /proc/net/route 中找到默认路由所在的网卡，
# 再找出该网卡所属网段内的本机 IPv4 地址。
# 函数：detect_lan_ip —— 成功时输出 IP，失败时无输出

hex2int() {
    # /proc/net/route 中的地址是小端十六进制，需要反转字节顺序
    local h="$1"
    echo $(( 16#${h:6:2}${h:4:2}${h:2:2}${h:0:2} ))
}

ip2int() {
    local IFS=.
    set -- $1
    echo $(( ($1 << 24) + ($2 << 16) + ($3 << 8) + $4 ))
}

detect_lan_ip() {
    local default_iface="" line iface dest mask
    default_iface=$(awk '$2 == "00000000" && $3 != "00000000" {print $1; exit}' /proc/net/route 2>/dev/null)
    [ -n "${default_iface}" ] || default_iface=$(awk '$2 == "00000000" {print $1; exit}' /proc/net/route 2>/dev/null)
    [ -n "${default_iface}" ] || return 1

    local ip
    for ip in $(hostname -I 2>/dev/null); do
        case "${ip}" in
            *.*) ;;          # 仅处理 IPv4
            *) continue ;;
        esac
        local ip_int
        ip_int=$(ip2int "${ip}")
        while read -r line; do
            iface=$(echo "${line}" | awk '{print $1}')
            dest=$(echo "${line}" | awk '{print $2}')
            mask=$(echo "${line}" | awk '{print $8}')
            [ "${iface}" = "${default_iface}" ] || continue
            [ "${dest}" = "00000000" ] && continue
            [ "${mask}" = "00000000" ] && continue
            if [ $(( ip_int & $(hex2int "${mask}") )) -eq $(( $(hex2int "${dest}") & $(hex2int "${mask}") )) ]; then
                echo "${ip}"
                return 0
            fi
        done < /proc/net/route
    done
    return 1
}
