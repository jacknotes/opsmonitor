#!/bin/bash
#
# network_mac_monitor.sh —— 全网 MAC/IP 台账采集脚本（Pushgateway 模式）
# 推送格式与运行方式参考 grafana/softraid/raid_monitor.sh
#
# 采集内容（指标值恒为 1，信息全在标签上）：
#   network_mac_entry{device,vlan,mac,ifindex,ifdescr}
#       交换机 MAC 地址表：Q-BRIDGE-MIB dot1qTpFdbTable（一次 walk 拿全部 VLAN，
#       fdbId 经 dot1qVlanFdbId 映射回 VLAN ID）
#       回退：交换机不支持 Q-BRIDGE 跨 VLAN 时，按 FALLBACK_VLANS 逐 VLAN 走
#             老桥表 BRIDGE-MIB dot1dTpFdbTable（community@vlanId，华为老型号常见）
#   network_ip_mac_entry{device,ip,mac,ifindex}
#       三层网关/防火墙 ARP 表：IP-MIB ipNetToMediaPhysAddress，得到 IP<->MAC
#   network_ip_port_entry{device,ip,mac,ifdescr,ifindex,vlan}
#       「IP -> 接入物理端口」直出：交换机本机内联 ARP(IP<->MAC) + FDB(MAC->桥端口)
#       + dot1dBasePortIfIndex(桥端口->ifIndex) + ifDescr(ifIndex->端口名)。
#       必须在脚本端算而不能靠 PromQL：dot1qTpFdbPort 的桥端口号在【值】里、而
#       dot1dBasePortIfIndex 的桥端口在【标签】里，PromQL 无法把值转成标签；且同一
#       MAC 会被多台交换机级联学到、一个 MAC 也可能对应多个 IP，属多对多关系，
#       PromQL 向量匹配直接不支持（many-to-one 报错）。
#
# 用法：
#   ./network_mac_monitor.sh              正常采集并推送
#   ./network_mac_monitor.sh --selftest   不碰设备、不推送，用内置样例数据验证 Q-BRIDGE 主路径解析
#   ./network_mac_monitor.sh --selftest-mib 同上，并强制走 BRIDGE-MIB 回退路径验证
# （自测模式无需安装 snmpwalk；WSL 下文件在 /mnt/f/project/opsmonitor/grafana/macaddress/）
#
# 部署：任意一台能同时访问设备管理地址与 Pushgateway 的机器（建议 Prometheus 本机）
#       crontab -e
#       */10 * * * * /opt/scripts/network_mac_monitor.sh >> /var/log/network_mac_monitor.log 2>&1
#       （MAC 表是变化快照，10 分钟一轮足够；不要改成 60s——高基数快照会拖累 VM）
#
# 权限：文件内含 SNMP community，请 chmod 600 本文件
#
# 依赖：snmpwalk（net-snmp 工具包）、curl

set -u

# ---------- 配置 ----------
PUSHGATEWAY_URL="http://192.168.13.236:9091"
PUSHGATEWAY_URL02="http://192.168.13.237:9091"
JOB_NAME="network_mac_monitor"
METRICS_FILE="/tmp/network_mac_metrics.prom"

SNMP_COMMUNITY="G4axLE69"
SNMP_TIMEOUT=3
SNMP_RETRIES=1

# 交换机管理地址（空格分隔）。走 Q-BRIDGE-MIB MAC 地址表
# 172.168.2.31~36：VLAN 20 的六台三层交换机（均实现 Vlan-interface20），
# 用于把「IP→MAC」进一步定位到「接入交换机 + 物理端口」。
SWITCHES="192.168.13.201 172.168.2.31 172.168.2.32 172.168.2.33 172.168.2.34 172.168.2.35 172.168.2.36"

# 三层网关/防火墙管理地址（空格分隔）。走 ipNetToMedia ARP 表，得到 IP<->MAC
# 建议：每个网段的默认网关都列上（核心交换机三层口 / 防火墙 / LVS 上的内网口）
GATEWAYS="192.168.13.1"

# BRIDGE-MIB 回退 VLAN 列表：Q-BRIDGE 单次全表走不通时启用（华为老型号常见），
# 填 VLAN ID 列表（如 "1 10 20"），按 community@vlanId 走老桥表；留空则跳过
FALLBACK_VLANS=""
[ "${1:-}" = "--selftest-mib" ] && FALLBACK_VLANS="10"

# ---------- 工具 ----------
HOST=$(ip -4 -o addr show scope global 2>/dev/null | awk 'NR==1{split($4,a,"/");print a[1]}')
[ -n "${HOST:-}" ] || HOST=$(hostname -I 2>/dev/null | awk '{print $1}')
[ -n "${HOST:-}" ] || HOST=$(hostname)

# -On 强制数值 OID 输出，是下面 awk 解析的前提；--selftest* 模式下 snmpwalk 被内置样例替换，无需安装
case "${1:-}" in
    --selftest|--selftest-mib) : ;;
    *) if ! command -v snmpwalk >/dev/null 2>&1; then
           echo "[ERROR] snmpwalk not found, please install net-snmp (e.g. apt-get install snmp)" >&2
           exit 1
       fi ;;
esac

# -On 强制数值 OID 输出，是下面 awk 解析的前提
snmpwalk_safe() { # $1=community $2=target $3=oid
    snmpwalk -v2c -c "$1" -On -t "$SNMP_TIMEOUT" -r "$SNMP_RETRIES" "$2" "$3" 2>/dev/null
}

# 自测模式：用内置样例数据替换 snmpwalk（样例 OID 同时带/不带前导点，验证两种形态）
# --selftest-mib：同时验证 BRIDGE-MIB 回退路径（community@vlan 老桥表解析）
SELFTEST_MIB=0
[ "${1:-}" = "--selftest-mib" ] && SELFTEST_MIB=1
if [ "${1:-}" = "--selftest" ] || [ "${1:-}" = "--selftest-mib" ]; then
    snmpwalk_safe() { # $1=community $2=target $3=oid
        case "$3" in
            1.3.6.1.2.1.17.1.4.1.2)     printf '%s\n' ".1.3.6.1.2.1.17.1.4.1.2.5 = INTEGER: 12" ".1.3.6.1.2.1.17.1.4.1.2.9 = INTEGER: 13";;
            1.3.6.1.2.1.2.2.1.2)        printf '%s\n' '.1.3.6.1.2.1.2.2.1.2.12 = STRING: GigabitEthernet0/0/12' '.1.3.6.1.2.1.2.2.1.2.13 = STRING: GigabitEthernet0/0/13';;
            1.3.6.1.2.1.17.7.1.2.2.1.2) [ "$SELFTEST_MIB" = "1" ] && return 0; printf '%s\n' ".1.3.6.1.2.1.17.7.1.2.2.1.2.1024.0.11.34.85.103.187 = INTEGER: 5" "1.3.6.1.2.1.17.7.1.2.2.1.2.1024.16.32.48.64.80.96 = INTEGER: 9";;
            1.3.6.1.2.1.17.7.1.4.1.1.5) printf '%s\n' "1.3.6.1.2.1.17.7.1.4.1.1.5.10 = Gauge32: 1024";;
            1.3.6.1.2.1.17.4.3.1.3)     printf '%s\n' ".1.3.6.1.2.1.17.4.3.1.3.0.11.34.85.103.187 = INTEGER: 3" ".1.3.6.1.2.1.17.4.3.1.3.0.192.168.1.254.1 = INTEGER: 5" ".1.3.6.1.2.1.17.4.3.1.3.16.32.48.64.80.96 = INTEGER: 3";;
            1.3.6.1.2.1.17.4.3.1.2)     printf '%s\n' ".1.3.6.1.2.1.17.4.3.1.2.0.11.34.85.103.187 = INTEGER: 5" ".1.3.6.1.2.1.17.4.3.1.2.0.192.168.1.254.1 = INTEGER: 5" ".1.3.6.1.2.1.17.4.3.1.2.16.32.48.64.80.96 = INTEGER: 9";;
            1.3.6.1.2.1.4.22.1.2)       printf '%s\n' '.1.3.6.1.2.1.4.22.1.2.2.192.168.10.25 = Hex-STRING: 00 0B 22 55 67 BB' '.1.3.6.1.2.1.4.22.1.2.2.192.168.10.1 = Hex-STRING: 00 11 22 33 44 55';;
            *) return 0;;
        esac
    }
fi

TMPDIR_BASE=$(mktemp -d /tmp/macmon.XXXXXX) || exit 1
trap 'rm -rf "$TMPDIR_BASE"' EXIT

# ---------- 交换机 MAC 地址表 ----------
emit_switch() {
    local dev="$1"
    local pif="$TMPDIR_BASE/$dev.pif"
    local desc="$TMPDIR_BASE/$dev.desc"
    local port="$TMPDIR_BASE/$dev.port"
    local vlan="$TMPDIR_BASE/$dev.vlan"
    local arp="$TMPDIR_BASE/$dev.arp"

    # 公共：bridge port -> ifIndex、ifIndex -> 端口名
    snmpwalk_safe "$SNMP_COMMUNITY" "$dev" "1.3.6.1.2.1.17.1.4.1.2" > "$pif"   # dot1dBasePortIfIndex
    snmpwalk_safe "$SNMP_COMMUNITY" "$dev" "1.3.6.1.2.1.2.2.1.2"   > "$desc"  # ifDescr

    # 主路径：Q-BRIDGE-MIB dot1qTpFdbPort（索引 = fdbId + MAC 六段）
    snmpwalk_safe "$SNMP_COMMUNITY" "$dev" "1.3.6.1.2.1.17.7.1.2.2.1.2" > "$port"
    if [ -s "$port" ]; then
        # dot1qVlanFdbId：索引 = vlanId，值 = fdbId（fdbId -> vlan 映射）
        snmpwalk_safe "$SNMP_COMMUNITY" "$dev" "1.3.6.1.2.1.17.7.1.4.1.1.5" > "$vlan"
        # 本机 ARP（IP <-> MAC）：与上面的 FDB 在本机内联，直接得出「IP -> 接入物理端口」。
        # 必须在脚本端算：dot1qTpFdbPort 的桥端口号在【值】里、dot1dBasePortIfIndex 的桥端口
        # 在【标签】里，PromQL 不能把值转成标签；且同一 MAC 会被多台交换机级联学到、
        # 一个 MAC 也可能对应多个 IP，属多对多关系，PromQL 向量匹配不支持（many-to-one 报错）。
        snmpwalk_safe "$SNMP_COMMUNITY" "$dev" "1.3.6.1.2.1.4.22.1.2" > "$arp"   # ipNetToMediaPhysAddress
        awk -v dev="$dev" -v fvlan="$vlan" -v fport="$port" -v fpif="$pif" -v fdesc="$desc" -v farp="$arp" '
            function numval(v){ sub(/^[A-Za-z][A-Za-z0-9-]*:[ \t]*/, "", v); gsub(/[ \t\r"]/, "", v); return v }
            function strval(v){ sub(/^[A-Za-z][A-Za-z0-9-]*:[ \t]*/, "", v); gsub(/\r/, "", v); gsub(/^"/, "", v); gsub(/"$/, "", v); gsub(/\\/, "\\\\", v); gsub(/"/, "\\\"", v); return v }
            function oidval(   pos){ pos = index($0, " = "); if (pos == 0) return 0; oid = substr($0, 1, pos - 1); val = substr($0, pos + 3); sub(/^\./, "", oid); return 1 }
            function normmac(v,  out,i){
                v = strval(v)
                # 兼容三种常见 MAC 文本形态：空格分隔（Hex-STRING 默认）、冒号、短横线
                if (v !~ /^[0-9A-Fa-f]{2}([ :\-][0-9A-Fa-f]{2}){5}$/) return ""
                gsub(/[ :\-]/, "", v)
                out = ""
                for (i = 0; i < 6; i++) { if (i > 0) out = out ":"; out = out toupper(substr(v, i * 2 + 1, 2)) }
                return out
            }
            BEGIN { dev = strval(dev) }
            FILENAME == fvlan {
                P = "1.3.6.1.2.1.17.7.1.4.1.1.5."
                if (!oidval()) next
                if (index(oid, P) == 1) { fdbv[numval(val)] = substr(oid, length(P) + 1) }
                next
            }
            FILENAME == fport {
                P = "1.3.6.1.2.1.17.7.1.2.2.1.2."
                if (!oidval()) next
                if (index(oid, P) != 1) next
                rest = substr(oid, length(P) + 1); n = split(rest, a, ".")
                if (n != 7) next
                mac = sprintf("%02X:%02X:%02X:%02X:%02X:%02X", a[2], a[3], a[4], a[5], a[6], a[7])
                port[a[1] SUBSEP mac] = numval(val)
                next
            }
            FILENAME == fpif {
                P = "1.3.6.1.2.1.17.1.4.1.2."
                if (!oidval()) next
                if (index(oid, P) == 1) { pif[substr(oid, length(P) + 1)] = numval(val) }
                next
            }
            FILENAME == fdesc {
                P = "1.3.6.1.2.1.2.2.1.2."
                if (!oidval()) next
                if (index(oid, P) == 1) { dscr[substr(oid, length(P) + 1)] = strval(val) }
                next
            }
            FILENAME == farp {
                # ipNetToMediaPhysAddress 索引 = ifIndex + 4 字节 IP，值是 MAC
                P = "1.3.6.1.2.1.4.22.1.2."
                if (!oidval()) next
                if (index(oid, P) != 1) next
                rest = substr(oid, length(P) + 1); n = split(rest, a, ".")
                if (n < 5) next
                ip = a[2] "." a[3] "." a[4] "." a[5]
                m = normmac(val); if (m == "") next
                aip[m] = (m in aip) ? (aip[m] "," ip) : ip
                next
            }
            END {
                for (k in port) {
                    split(k, kk, SUBSEP)
                    fdbid = kk[1]; mac = kk[2]
                    # dot1qVlanFdbId 在部分华为设备（如 172.168.2.36）上不实现，
                    # 此时回退用 fdbId 本身当 VLAN——华为/华三的 fdbId 通常就等于 VLAN ID
                    vl = (fdbid in fdbv) ? fdbv[fdbid] : fdbid
                    p = port[k]
                    if (!(p in pif)) continue
                    ifx = pif[p]
                    d = (ifx in dscr) ? dscr[ifx] : ""
                    printf "network_mac_entry{device=\"%s\",vlan=\"%s\",mac=\"%s\",ifindex=\"%s\",ifdescr=\"%s\"} 1\n", dev, vl, mac, ifx, d
                    # 同一 MAC 在本机 ARP 里出现过 -> 再产出一条 IP->端口 映射
                    if (mac in aip) {
                        n2 = split(aip[mac], ips, ",")
                        for (i2 = 1; i2 <= n2; i2++)
                            printf "network_ip_port_entry{device=\"%s\",ip=\"%s\",mac=\"%s\",ifdescr=\"%s\",ifindex=\"%s\",vlan=\"%s\"} 1\n", dev, ips[i2], mac, d, ifx, vl
                    }
                }
            }
        ' "$vlan" "$port" "$pif" "$desc" "$arp" >> "$METRICS_FILE"
        return 0
    fi

    # 回退：BRIDGE-MIB 按 VLAN（community@vlanId），dot1dTpFdb* 索引 = MAC 六段
    local vlanid st bport
    for vlanid in $FALLBACK_VLANS; do
        st="$TMPDIR_BASE/$dev.$vlanid.st"
        bport="$TMPDIR_BASE/$dev.$vlanid.bport"
        # dot1dTpFdbStatus：3=learned 4=management 5=self，只收 3/4（排除设备自身 MAC）
        snmpwalk_safe "$SNMP_COMMUNITY@$vlanid" "$dev" "1.3.6.1.2.1.17.4.3.1.3" > "$st"
        snmpwalk_safe "$SNMP_COMMUNITY@$vlanid" "$dev" "1.3.6.1.2.1.17.4.3.1.2" > "$bport"
        [ -s "$bport" ] || continue
        awk -v dev="$dev" -v vlanid="$vlanid" -v fst="$st" -v fbport="$bport" -v fpif="$pif" -v fdesc="$desc" '
            function numval(v){ sub(/^[A-Za-z][A-Za-z0-9-]*:[ \t]*/, "", v); gsub(/[ \t\r"]/, "", v); return v }
            function strval(v){ sub(/^[A-Za-z][A-Za-z0-9-]*:[ \t]*/, "", v); gsub(/\r/, "", v); gsub(/^"/, "", v); gsub(/"$/, "", v); gsub(/\\/, "\\\\", v); gsub(/"/, "\\\"", v); return v }
            function oidval(   pos){ pos = index($0, " = "); if (pos == 0) return 0; oid = substr($0, 1, pos - 1); val = substr($0, pos + 3); sub(/^\./, "", oid); return 1 }
            BEGIN { dev = strval(dev) }
            FILENAME == fst {
                P = "1.3.6.1.2.1.17.4.3.1.3."
                if (!oidval()) next
                if (index(oid, P) != 1) next
                rest = substr(oid, length(P) + 1); n = split(rest, a, ".")
                if (n != 6) next
                st[sprintf("%02X:%02X:%02X:%02X:%02X:%02X", a[1], a[2], a[3], a[4], a[5], a[6])] = numval(val)
                next
            }
            FILENAME == fpif {
                P = "1.3.6.1.2.1.17.1.4.1.2."
                if (!oidval()) next
                if (index(oid, P) == 1) { pif[substr(oid, length(P) + 1)] = numval(val) }
                next
            }
            FILENAME == fdesc {
                P = "1.3.6.1.2.1.2.2.1.2."
                if (!oidval()) next
                if (index(oid, P) == 1) { dscr[substr(oid, length(P) + 1)] = strval(val) }
                next
            }
            FILENAME == fbport {
                P = "1.3.6.1.2.1.17.4.3.1.2."
                if (!oidval()) next
                if (index(oid, P) != 1) next
                rest = substr(oid, length(P) + 1); n = split(rest, a, ".")
                if (n != 6) next
                mac = sprintf("%02X:%02X:%02X:%02X:%02X:%02X", a[1], a[2], a[3], a[4], a[5], a[6])
                if ((mac in st) && (st[mac] == 3 || st[mac] == 4)) {
                    p = numval(val)
                    if (!(p in pif)) next
                    ifx = pif[p]
                    d = (ifx in dscr) ? dscr[ifx] : ""
                    printf "network_mac_entry{device=\"%s\",vlan=\"%s\",mac=\"%s\",ifindex=\"%s\",ifdescr=\"%s\"} 1\n", dev, vlanid, mac, ifx, d
                }
            }
        ' "$st" "$pif" "$desc" "$bport" >> "$METRICS_FILE"
    done
}

# ---------- 网关/防火墙 ARP 表（IP <-> MAC） ----------
emit_arp() {
    local dev="$1"
    local arp="$TMPDIR_BASE/$dev.arp"

    snmpwalk_safe "$SNMP_COMMUNITY" "$dev" "1.3.6.1.2.1.4.22.1.2" > "$arp"  # ipNetToMediaPhysAddress
    [ -s "$arp" ] || return 0

    awk -v dev="$dev" -v farp="$arp" '
        function normmac(v,  out,i,n,arr){
            sub(/^[A-Za-z][A-Za-z0-9-]*:[ \t]*/, "", v)
            gsub(/[ \t\r"]/, "", v)
            if (v !~ /^[0-9A-Fa-f:]+$/ || v == "") return ""
            if (index(v, ":") > 0) {
                n = split(v, arr, ":")
                if (n != 6) return ""
                out = sprintf("%02X:%02X:%02X:%02X:%02X:%02X", ("0x" arr[1]) + 0, ("0x" arr[2]) + 0, ("0x" arr[3]) + 0, ("0x" arr[4]) + 0, ("0x" arr[5]) + 0, ("0x" arr[6]) + 0)
                return out
            }
            n = length(v) / 2
            if (n < 6) return ""
            out = ""
            for (i = 0; i < n; i++) {
                if (i > 0) out = out ":"
                out = out toupper(substr(v, i * 2 + 1, 2))
            }
            return out
        }
        function strdev(v){ sub(/^[A-Za-z][A-Za-z0-9-]*:[ \t]*/, "", v); gsub(/[ \t\r"]/, "", v); gsub(/\\/, "\\\\", v); gsub(/"/, "\\\"", v); return v }
        BEGIN { dev = strdev(dev) }
        FILENAME != farp { next }
        {
            A = "1.3.6.1.2.1.4.22.1.2."
            pos = index($0, " = "); if (pos == 0) next
            oid = substr($0, 1, pos - 1); val = substr($0, pos + 3)
            sub(/^\./, "", oid)
            if (index(oid, A) != 1) next
            rest = substr(oid, length(A) + 1); n = split(rest, a, ".")
            if (n < 5) next
            ip = a[2] "." a[3] "." a[4] "." a[5]
            mac = normmac(val); if (mac == "") next
            printf "network_ip_mac_entry{device=\"%s\",ip=\"%s\",mac=\"%s\",ifindex=\"%s\"} 1\n", dev, ip, mac, a[1]
        }
    ' "$arp" >> "$METRICS_FILE"
}

# ---------- 主流程 ----------
{
    echo "# HELP network_mac_entry switch forwarding database entry (constant 1, info in labels)"
    echo "# TYPE network_mac_entry gauge"
    echo "# HELP network_ip_mac_entry ip to mac mapping from device arp table (constant 1)"
    echo "# TYPE network_ip_mac_entry gauge"
    echo "# HELP network_ip_port_entry ip to access physical port mapping (constant 1, info in labels)"
    echo "# TYPE network_ip_port_entry gauge"
} > "$METRICS_FILE"

for dev in $SWITCHES; do emit_switch "$dev"; done
for dev in $GATEWAYS; do emit_arp "$dev"; done

case "${1:-}" in
    --selftest|--selftest-mib)
        echo "----- selftest metrics -----"
        cat "$METRICS_FILE"
        exit 0
        ;;
esac

# 推送到 Pushgateway（与 raid_monitor 相同的双机模式）
curl -s --data-binary "@$METRICS_FILE" "$PUSHGATEWAY_URL/metrics/job/$JOB_NAME/instance/${HOST}"
curl -s --data-binary "@$METRICS_FILE" "$PUSHGATEWAY_URL02/metrics/job/$JOB_NAME/instance/${HOST}"
