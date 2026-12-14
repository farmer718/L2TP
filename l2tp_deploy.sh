#!/bin/bash
#
# L2TP 落地机部署（含 xray 接管层）—— 破坏性重装，跑完即用
#
#   sudo ./l2tp_deploy.sh             交互：问一次 VPN_ID，回车沿用当前网段
#   sudo ./l2tp_deploy.sh 12          直接指定 VPN_ID
#   sudo UDP_MODE=tproxy ./l2tp_deploy.sh  切回 UDP TPROXY 模式（默认 kernel）
#   sudo DRY_RUN=1 ./l2tp_deploy.sh   只打印计划，不动手
#
# 三条例规：
#   1. 先删后装。这台机器上旧的 L2TP / xray 配置全部删掉（iptables 规则、unit、
#      配置、脚本），再从零装一遍。不存在"增量升级"这条路，也就不存在新旧混杂。
#   2. 重启后继续生效。iptables 落 rules.v4；ip rule 由 xray-redir 启动时补；
#      networkd 设成不再清理外来策略规则。
#   3. 不留备份。跑之前什么样不回滚，要换就重跑。
#
# 唯一不删的是 /etc/ppp/chap-secrets：里面是账号密码，不是拓扑状态，
# 删了就得知道原账号才恢复得回来。有账号就原样保留，一个都没有才写默认账号。
set -Eeuo pipefail

# ---------------------------------------------------------------- 常量

L2TP_PORT=17001
MTU=1420
TAG=l2tp-deploy

VPN_ID_FILE=/etc/l2tp-deploy.conf
XL_CONF=/etc/xl2tpd/xl2tpd.conf
PPP_CONF=/etc/ppp/options.xl2tpd
CHAP_SECRETS=/etc/ppp/chap-secrets
UNIT=/etc/systemd/system/xl2tpd.service
NR_CONF=/etc/needrestart/conf.d/zz-xl2tpd-no-restart.conf
SYSCTL_CONF=/etc/sysctl.d/zz-l2tp.conf
CONNTRACK_MOD_CONF=/etc/modules-load.d/conntrack.conf
L2TP_MOD_CONF=/etc/modules-load.d/l2tp.conf
JOURNALD_CONF=/etc/systemd/journald.conf.d/99-l2tp-limit.conf

# xray 接管层
XRAY_DIR=/opt/xray-redir
XRAY_VER=26.3.27
XRAY_UNIT=/etc/systemd/system/xray-redir.service
REDIR_SH=/usr/local/sbin/l2tp-redir-firewall.sh
NETD_CONF=/etc/systemd/networkd.conf.d/99-l2tp-redir.conf
TCP_PORT=12345
UDP_PORT=12346

DRY_RUN=${DRY_RUN:-0}
UDP_MODE=${UDP_MODE:-kernel}
FAIL=0

# ---------------------------------------------------------------- 输出

ok()   { printf '  \033[32m✔\033[0m %s\n' "$*"; }
warn() { printf '  \033[33m!\033[0m %s\n' "$*"; }
bad()  { printf '  \033[31m✘\033[0m %s\n' "$*"; FAIL=1; }
step() { printf '\n\033[1m==> %s\033[0m\n' "$*"; }
die()  { printf '\n\033[31m✘ %s\033[0m\n' "$*" >&2; exit 1; }

# 任何"意外的"失败都报出行号再退。-E（errtrace）让它也能进函数体，
# 不然函数内的失败照样一声不吭。
trap 'st=$?; printf "\n\033[31m✘ 第 %s 行失败（退出码 %s）—— 上面最后一条输出就是现场\033[0m\n" "$LINENO" "$st" >&2' ERR

# ---------------------------------------------------------------- 小工具

conf_get() { [[ -r $VPN_ID_FILE ]] && sed -n "s/^$1=//p" "$VPN_ID_FILE" | tail -n1 || true; }

conf_set() {
    [[ -f $VPN_ID_FILE ]] || { : > "$VPN_ID_FILE"; chmod 600 "$VPN_ID_FILE"; }
    if grep -q "^$1=" "$VPN_ID_FILE"; then
        sed -i "s|^$1=.*|$1=$2|" "$VPN_ID_FILE"
    else
        printf '%s=%s\n' "$1" "$2" >> "$VPN_ID_FILE"
    fi
}

# 只增不删：同一组规则已存在就跳过，不存在才追加。重复执行幂等，不同参数往上叠加。
add_rule() {
    local t=$1 c=$2; shift 2
    if iptables -t "$t" -C "$c" "$@" 2>/dev/null; then
        printf '    · 已存在，跳过：%s %s\n' "$c" "$*"
    else
        iptables -t "$t" -A "$c" "$@"
        printf '    \033[32m+\033[0m 已添加：%s %s\n' "$c" "$*"
    fi
}

# `cmd | grep -q` 在 set -o pipefail 下是个陷阱：grep -q 命中第一处就退出，
# cmd 再往管道里写就吃到 SIGPIPE（141），pipefail 把整条管道判成失败。
# 结果是东西明明在，判断却为假 —— 自检报 ✘、ERR trap 报"第 N 行失败"，
# 而退出码 141 看着像天书（2026-10-26 落地机实测：ip rule 在，报"缺 fwmark"）。
# 所以先把输出整个读进变量，再在变量里 grep。
has_out() {   # has_out [-E|-F] <模式> <命令...>
    local opt="" pat out
    case "${1:-}" in -E|-F) opt=$1; shift ;; esac
    pat=$1; shift
    out="$("$@" 2>/dev/null || true)"
    grep $opt -q -- "$pat" <<< "$out"
}

# 本脚本加的 MASQUERADE 都带 comment 标签。重装时按标签扫一遍全删，不看网段。
# 为什么不能只按网段删：旧网段的记录可能早就没了 —— 2026-10-26 的 210.68.95.228，
# /etc/l2tp-deploy.conf 和 xl2tpd.conf 都已经改写成 20，18 天前留下的 10.10.19.0/24
# 变成一条无记录的孤儿规则，按网段永远够不着它。标签是唯一稳定的线索，
# 而且带了标签就一定是本脚本加的，删它不会误伤。
sweep_tagged_masq() {   # 输出：删掉的条数
    local n=0 line spec
    while :; do
        line="$(iptables -t nat -S POSTROUTING 2>/dev/null \
                | grep -F -- "-m comment --comment $TAG" \
                | grep -F -- "-j MASQUERADE" | head -n1 || true)"
        [[ -n $line ]] || break
        spec="${line#-A POSTROUTING }"
        # 不 eval：值里出现引号说明形状超出预期，宁可停下也不乱拆词
        case "$spec" in *[\"\']*) break ;; esac
        iptables -t nat -D POSTROUTING $spec 2>/dev/null || break
        n=$((n + 1))
        (( n >= 64 )) && break      # 删了还在，说明 iptables 行为不对，别转圈
    done
    printf '%s' "$n"
}

# ---------------------------------------------------------------- 前置检查

[[ $EUID -eq 0 ]] || die "请用 root 执行：sudo $0"
case "$UDP_MODE" in
    kernel|tproxy) ;;
    *) die "UDP_MODE 只能是 kernel 或 tproxy，收到：$UDP_MODE" ;;
esac

# ---------------------------------------------------------------- 收集 VPN_ID

# 擦除用的旧网段：只认磁盘上已有的痕迹，跟这次要装的新网段无关。
# 换网段时（`./l2tp_deploy.sh 12`，机器上还是 11）必须删旧的，
# 拿新值去删等于什么都没删。
#
# 这份名单只用来删【老脚本留下的、没打标签的】MASQUERADE —— 本脚本自己打的
# 带 comment 标签，由 sweep_tagged_masq 按标签直接扫掉，不需要网段。
#
# 两个来源都要看，不能二选一：/etc/l2tp-deploy.conf 记的是「上次跑到哪一步」，
# /etc/xl2tpd/xl2tpd.conf 记的是「实际在用的网段」，两者可能对不上 ——
# 2026-10-26 的 210.68.95.228 就是这样：conf 里写着 20，机器实际跑在 19。
# 取并集：多删一条不存在的规则是空操作，漏删一条就会一直留着。
PREV_IDS=""
_prev="$(conf_get VPN_ID)"
if [[ $_prev =~ ^[0-9]+$ ]]; then
    PREV_IDS="$_prev"
fi
if [[ -r $XL_CONF ]]; then
    _prev="$(sed -n \
        's/^[[:space:]]*local ip[[:space:]]*=[[:space:]]*10\.10\.\([0-9]\+\)\..*/\1/p' \
        "$XL_CONF" | head -n1 || true)"
    if [[ $_prev =~ ^[0-9]+$ && " $PREV_IDS " != *" $_prev "* ]]; then
        PREV_IDS="$PREV_IDS $_prev"
    fi
fi
OLD_NETS=""
for _id in $PREV_IDS; do
    OLD_NETS="$OLD_NETS 10.10.${_id}.0/24"
done
OLD_NETS="${OLD_NETS# }"

# 默认值来源优先级：命令行参数 > /etc/l2tp-deploy.conf > 现存 xl2tpd.conf 自动识别
# 交互运行时一定停下来问一次（换网段会换掉线上客户端的 IP，不能替人猜）。
VPN_ID="${1:-}"
ARG_ID="$VPN_ID"
SRC=""
if [[ -n $VPN_ID ]]; then
    SRC="命令行参数"
else
    VPN_ID="$(conf_get VPN_ID)"
    [[ -n $VPN_ID ]] && SRC="$VPN_ID_FILE"
fi

if [[ -z $VPN_ID && -r $XL_CONF ]]; then
    # 末尾的 || true 不是多余的：sed | head 在 pipefail 下有 SIGPIPE 竞态。
    _n="$(sed -n \
        's/^[[:space:]]*local ip[[:space:]]*=[[:space:]]*10\.10\.\([0-9]\+\)\..*/\1/p' \
        "$XL_CONF" | head -n1 || true)"
    if [[ $_n =~ ^[0-9]+$ ]]; then
        VPN_ID="$_n"
        SRC="现存 xl2tpd.conf（自动识别）"
    fi
fi

if [[ -z $ARG_ID && -t 0 ]]; then
    echo
    if [[ -n $VPN_ID ]]; then
        printf ' 当前 VPN_ID : %s   →   网段 10.10.%s.0/24\n' "$VPN_ID" "$VPN_ID"
        printf ' 来源        : %s\n' "$SRC"
        printf ' 直接回车保持不变，输入数字则换网段（旧网段会被一起删掉）\n'
    fi
    while :; do
        read -rp " VPN_ID (1-200): " _ans || die "读不到输入（终端被关了？）"
        if [[ -z $_ans ]]; then
            [[ -n $VPN_ID ]] && break
            echo " 这台机器上没认出 VPN_ID，必须输一个"
            continue
        fi
        [[ $_ans =~ ^[0-9]+$ ]] || { echo " 必须是数字，重新输入"; continue; }
        _ans=$((10#$_ans))
        (( _ans >= 1 && _ans <= 200 )) || { echo " 必须在 1-200 之间，重新输入"; continue; }
        VPN_ID=$_ans
        break
    done
    echo
fi

[[ -n $VPN_ID ]] || die "非交互运行且没认出 VPN_ID —— 请传参：$0 <VPN_ID>"
[[ $VPN_ID =~ ^[0-9]+$ ]] || die "VPN_ID 必须是数字，收到：$VPN_ID"
VPN_ID=$((10#$VPN_ID))
(( VPN_ID >= 1 && VPN_ID <= 200 )) || die "VPN_ID 必须在 1-200 之间，收到：$VPN_ID"

VPN_NET="10.10.${VPN_ID}"
LOCAL_IP="${VPN_NET}.1"
IP_RANGE="${VPN_NET}.10-${VPN_NET}.50"
VPN_CIDR="${VPN_NET}.0/24"

# 不做「本机网段」例外。落地机可能只有一个上游交换机分配的私网地址，
# 那时推出来的网段要么是空的、要么是跟这里无关的私网段，加它只是多一层不确定。
# 发给本机自己的流量由 addrtype LOCAL 挡住，够用了。

echo
echo "=========================================="
echo " VPN 网段   : ${VPN_CIDR}"
echo " VPN_ID来源 : ${SRC}"
echo " 服务端 IP  : ${LOCAL_IP}"
echo " 客户端池   : ${IP_RANGE}"
echo " L2TP 端口  : ${L2TP_PORT}  (UDP)"
echo " MTU / MRU  : ${MTU}"
if [[ $UDP_MODE == tproxy ]]; then
    echo " xray 入口  : TCP ${TCP_PORT} (REDIRECT) / UDP ${UDP_PORT} (TPROXY)"
    echo " UDP 模式   : tproxy（xray UDP ${UDP_PORT} 接管）"
else
    echo " xray 入口  : TCP ${TCP_PORT} (REDIRECT)"
    echo " UDP 模式   : kernel（内核直出 + TTL=64，零用户态拷贝）"
fi
for _old in $OLD_NETS; do
    if [[ $_old != "$VPN_CIDR" ]]; then
        echo " ⚠ 旧网段   : ${_old}  →  本次改成 ${VPN_CIDR}（旧规则先删掉）"
    fi
done
echo "=========================================="
echo " 会先删掉这台机器上所有旧的 L2TP / xray 配置，再重装。"
echo " 在线隧道会断，服务会被重启；不留备份。"
echo "=========================================="

# ---------------------------------------------------------------- 0. 端口占用

# 已经装着别的 xray / sing-box 不影响 —— 本脚本的内核在 /opt/xray-redir，
# unit 叫 xray-redir，跟系统的 xray.service / sing-box.service 各过各的。
# 唯一会正面撞上的是端口：撞了 xray-redir 起不来，而 Restart=always +
# StartLimitIntervalSec=0 会让它每 2 秒重启一次、永远刷日志，自检也只会报 ✘。
# 所以放在擦除之前查，撞了就什么都不动直接退。
step "检查端口占用"

CHECK_PORTS=("$L2TP_PORT" "$TCP_PORT")
[[ $UDP_MODE == tproxy ]] && CHECK_PORTS+=("$UDP_PORT")

for p in "${CHECK_PORTS[@]}"; do
    owner="$(ss -lntup 2>/dev/null | grep -E "[:.]${p}[[:space:]]" | head -n1 || true)"
    if [[ -z $owner ]]; then
        continue
    fi
    # ss -p 只给进程名（"xray"），不给路径 —— 光看这一行分不清是 /opt/xray-redir/xray
    # 还是别处装的 xray。拿 pid 去 /proc 读 exe 才是确定的。
    pid="$(printf '%s\n' "$owner" | sed -n 's/.*pid=\([0-9]\{1,\}\).*/\1/p' | head -n1 || true)"
    exe=""
    if [[ -n $pid && -r /proc/$pid/exe ]]; then
        exe="$(readlink -f "/proc/$pid/exe" 2>/dev/null || true)"
    fi
    case "$exe" in
        "$XRAY_DIR/xray"|*/xl2tpd)
            # 重跑时这两个是自己上一轮留下的，第 1 步会先停掉
            ok "端口 ${p} 是本脚本自己的 ${exe##*/} 占着，稍后会被重启"
            ;;
        *)
            die "端口 ${p} 已被占用，先处理掉再跑：
       ${owner}
     这不是本脚本铺的东西 —— 常见是机器上已有的 xray / sing-box 透明代理。
     要么换端口（脚本顶部 TCP_PORT/UDP_PORT），要么先停掉那个服务。"
            ;;
    esac
done
ok "${CHECK_PORTS[*]} 检查完毕"

if [[ $DRY_RUN == 1 ]]; then
    echo
    echo "DRY_RUN=1 —— 只显示计划，未做任何改动。"
    exit 0
fi

# ---------------------------------------------------------------- 1. 擦除

step "擦除旧配置（先删后装）"

systemctl disable --now xray-redir >/dev/null 2>&1 || true
systemctl disable --now xl2tpd   >/dev/null 2>&1 || true

# 旧防火墙脚本还在就用它自己的 remove 精确删规则（它按 --check 逐条对，不用解析输出）
if [[ -x $REDIR_SH ]]; then
    "$REDIR_SH" remove >/dev/null 2>&1 || true
    ok "已用旧脚本撤掉 REDIRECT/TPROXY/ip rule"
fi
command -v nft >/dev/null 2>&1 && nft delete table ip l2tp_ttl 2>/dev/null || true

# NAT：分两路删。
# 带标签的（本脚本）按标签全删 —— 网段换了、记录丢了都不要紧，标签在就能删掉。
n="$(sweep_tagged_masq)"
(( n > 0 )) && ok "已删掉带 ${TAG} 标签的 ${n} 条 MASQUERADE"

# 不带的（老脚本）只能按网段删，所以还得靠 OLD_NETS 这份记录。
if [[ -n $OLD_NETS ]]; then
    n=0
    for _net in $OLD_NETS; do
        while iptables -t nat -D POSTROUTING -s "$_net" -j MASQUERADE 2>/dev/null; do
            n=$((n + 1))
        done
    done
    (( n > 0 )) && ok "已删掉旧网段的 ${n} 条无标签 MASQUERADE（${OLD_NETS}）"
fi

rm -f "$XRAY_UNIT" "$REDIR_SH" "$UNIT" "$XL_CONF" "$PPP_CONF" "$NR_CONF" "$SYSCTL_CONF"
rm -f /etc/systemd/system/xray-redir.service.d/limit.conf
rm -f /etc/needrestart/conf.d/99-xl2tpd-no-restart.conf
# xray 内核留着不删。删了就得每次重跑都重新下 36MB，网络一抖这台机器当场变下线。
# 版本对不上时第 7 步会重下。
rm -f "$XRAY_DIR/config.json"
systemctl daemon-reload
ok "已删掉旧 unit / 配置 / 旧防火墙脚本（xray 内核保留）"
warn "chap-secrets 没动（要保留账号）；有重复账号的话自己看一眼 $CHAP_SECRETS"

# 自己的规则已经撤干净了，这时候还剩 fwmark 1 lookup 100 就是别人的。
# sing-box 的 tun 默认就用 fwmark 1 + table 100，撞上会出事：本脚本会往同一个表里
# 补一条 local default dev lo，把它原来的 tun 默认路由顶掉。
# 只报不拦 —— 擦除已经做完了，拦下来也回不去。
if [[ $UDP_MODE == tproxy ]] && has_out 'fwmark 0x1 lookup 100' ip rule show; then
    warn "ip rule 里还有 fwmark 1 lookup 100 —— 不是本脚本的（本脚本的刚被删掉）"
    warn "可能来自别的透明代理（sing-box tun 默认就是 fwmark 1 + table 100）"
    warn "table 100 现在的内容，脚本会往里加 local default dev lo："
    ip route show table 100 2>/dev/null | sed 's/^/        /' || true
fi

# ---------------------------------------------------------------- 2. 依赖

step "安装依赖"

export DEBIAN_FRONTEND=noninteractive
# needrestart 装完包会弹多选框并预勾好要重启的服务，非交互模式下还会"不问、静默重启"。
# 这个变量是 apt-pinvoke 里的硬开关，DEBIAN_FRONTEND 挡不住它。
export NEEDRESTART_SUSPEND=1

if command -v fuser >/dev/null 2>&1; then
    for i in $(seq 1 60); do
        fuser /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock \
              /var/cache/apt/archives/lock >/dev/null 2>&1 || break
        [[ $i == 1 ]] && warn "dpkg 被占用（unattended-upgrades?），等它放锁…"
        sleep 5
    done
fi

apt-get update -qq || die "apt-get update 失败（网络或软件源问题？）"
apt-get install -y -qq \
    -o Dpkg::Options::=--force-confdef \
    -o Dpkg::Options::=--force-confold \
    xl2tpd ppp iptables-persistent curl unzip nftables || die "apt-get install 失败"

# 仅使用 nft CLI 挂载独立的 table ip l2tp_ttl；必须禁用 nftables.service，
# 否则重启时空的 /etc/nftables.conf 会 flush ruleset 清空 iptables-nft 规则。
systemctl disable --now nftables.service >/dev/null 2>&1 || true

[[ -x /usr/sbin/xl2tpd ]] || die "装完了却找不到 /usr/sbin/xl2tpd"
ok "xl2tpd / ppp / iptables-persistent / curl / unzip / nftables CLI 就位"

mkdir -p /etc/modules-load.d
printf 'nf_conntrack\n' > "$CONNTRACK_MOD_CONF"
modprobe nf_conntrack 2>/dev/null || true

if ! modprobe l2tp_ppp 2>/dev/null; then
    KREL="$(uname -r)"
    if apt-cache show "linux-modules-extra-${KREL}" >/dev/null 2>&1; then
        apt-get install -y -qq \
            -o Dpkg::Options::=--force-confdef \
            -o Dpkg::Options::=--force-confold \
            "linux-modules-extra-${KREL}" || warn "linux-modules-extra-${KREL} 安装失败，xl2tpd 将退回用户态"
        modprobe l2tp_ppp 2>/dev/null || true
    fi
fi
if has_out -E '^l2tp_ppp[[:space:]]' lsmod; then
    printf 'l2tp_ppp\n' > "$L2TP_MOD_CONF"
    ok "l2tp_ppp 内核模块已加载并持久化（xl2tpd 走内核数据面）"
else
    warn "未检测到 l2tp_ppp 模块，xl2tpd 将退回用户态转发"
fi

# ---------------------------------------------------------------- 3. 内核参数

step "内核参数与日志限容"

MEM_KB="$(awk '/^MemTotal:/ {print $2; exit}' /proc/meminfo 2>/dev/null || echo 0)"
if [[ $MEM_KB =~ ^[0-9]+$ ]] && (( MEM_KB >= 3000000 )); then
    UDP_BUF_MAX=16777216
    UDP_BUF_DEF=2097152
    NETDEV_BACKLOG=8192
    CONNTRACK_MAX=524288
elif [[ $MEM_KB =~ ^[0-9]+$ ]] && (( MEM_KB >= 1500000 )); then
    UDP_BUF_MAX=16777216
    UDP_BUF_DEF=2097152
    NETDEV_BACKLOG=8192
    CONNTRACK_MAX=262144
else
    UDP_BUF_MAX=8388608
    UDP_BUF_DEF=1048576
    NETDEV_BACKLOG=4096
    CONNTRACK_MAX=262144
fi

cat > "$SYSCTL_CONF" <<EOF
# 由 l2tp_deploy.sh 管理，请勿手工编辑
net.ipv4.ip_forward = 1
net.ipv4.conf.all.rp_filter = 2
net.ipv4.conf.default.rp_filter = 2
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.ipv4.tcp_slow_start_after_idle = 0
net.core.rmem_max = ${UDP_BUF_MAX}
net.core.wmem_max = ${UDP_BUF_MAX}
net.core.rmem_default = ${UDP_BUF_DEF}
net.core.wmem_default = ${UDP_BUF_DEF}
net.core.netdev_max_backlog = ${NETDEV_BACKLOG}
net.netfilter.nf_conntrack_max = ${CONNTRACK_MAX}
net.netfilter.nf_conntrack_udp_timeout = 60
net.netfilter.nf_conntrack_udp_timeout_stream = 180
net.ipv4.ip_local_port_range = 10240 65535
EOF

# 镜像里别的 sysctl 文件可能有错，会让 --system 返回非零；算数的是下面的实际值。
sysctl --system >/dev/null 2>&1 \
    || warn "sysctl --system 报了错（多半来自镜像里其他 sysctl 文件），按实际值判定"

if [[ "$(sysctl -n net.ipv4.ip_forward)" == 1 ]]; then
    ok "ip_forward = 1"
else
    bad "ip_forward 没生效"
    printf '      ↳ 是这些文件在抢（/etc/sysctl.conf 最后应用，优先级最高）：\n'
    grep -rl '^[[:space:]]*net\.ipv4\.ip_forward' /etc/sysctl.conf /etc/sysctl.d 2>/dev/null \
        | sed 's/^/        /' || true
fi

if [[ "$(sysctl -n net.ipv4.tcp_congestion_control)" == bbr ]]; then
    ok "BBR 生效（落地→对端那段走 BBR，跨洋丢包时比客户端自己扛更快）"
else
    warn "BBR 没生效（内核 <4.9 或模块缺失？不影响 L2TP，但没加速）"
fi

CUR_RMEM="$(sysctl -n net.core.rmem_max 2>/dev/null || echo 0)"
CUR_WMEM="$(sysctl -n net.core.wmem_max 2>/dev/null || echo 0)"
if [[ $CUR_RMEM =~ ^[0-9]+$ && $CUR_WMEM =~ ^[0-9]+$ ]] \
   && (( CUR_RMEM >= UDP_BUF_MAX && CUR_WMEM >= UDP_BUF_MAX )); then
    ok "UDP 缓冲生效（rmem/wmem max=$((UDP_BUF_MAX/1048576))MB, default=$((UDP_BUF_DEF/1048576))MB, backlog=${NETDEV_BACKLOG}）"
else
    warn "UDP 缓冲未达预期（当前 rmem_max=${CUR_RMEM} wmem_max=${CUR_WMEM}，预期 >=${UDP_BUF_MAX}）"
    grep -rl '^[[:space:]]*net\.core\.[rw]mem_' /etc/sysctl.conf /etc/sysctl.d 2>/dev/null \
        | sed 's/^/        /' || true
fi

CUR_CTMAX="$(sysctl -n net.netfilter.nf_conntrack_max 2>/dev/null || echo 0)"
if [[ $CUR_CTMAX =~ ^[0-9]+$ ]] && (( CUR_CTMAX >= CONNTRACK_MAX )); then
    ok "conntrack 上限生效（nf_conntrack_max=${CUR_CTMAX}，UDP 超时 60/180s）"
else
    warn "conntrack 上限未达预期（当前 ${CUR_CTMAX}，预期 >=${CONNTRACK_MAX}；请确认 nf_conntrack 模块已加载）"
fi

mkdir -p /etc/systemd/journald.conf.d
cat > "$JOURNALD_CONF" <<'EOF'
[Journal]
SystemMaxUse=100M
MaxRetentionSec=7day
EOF
systemctl restart systemd-journald >/dev/null 2>&1 || true
journalctl --vacuum-size=100M >/dev/null 2>&1 || true
ok "journald 日志上限已设为 100M / 7天"

# ---------------------------------------------------------------- 4. L2TP 配置

step "写 xl2tpd / ppp 配置"

mkdir -p /etc/xl2tpd

cat > "$XL_CONF" <<EOF
[global]
port = ${L2TP_PORT}

[lns default]
ip range = ${IP_RANGE}
local ip = ${LOCAL_IP}
require authentication = yes
name = l2tpd
pppoptfile = /etc/ppp/options.xl2tpd
EOF

# mtu/mru 一定要给：L2TP 封装后不限制容易 PMTU 黑洞（能拨上、小包通、大包卡死）
cat > "$PPP_CONF" <<EOF
require-chap
noccp
auth
nodefaultroute

mtu ${MTU}
mru ${MTU}

lcp-echo-interval 10
lcp-echo-failure 6
EOF
chmod 600 "$PPP_CONF"
conf_set VPN_ID "$VPN_ID"
ok "xl2tpd.conf（port=${L2TP_PORT}）+ options.xl2tpd（mtu/mru ${MTU}），已记录 VPN_ID=${VPN_ID} 到 $VPN_ID_FILE"

# chap-secrets 按【有效账号数】判：有账号就一个字不动。
# （坑的形状：ppp 包装完就自带一份只有注释的 chap-secrets，80 字节、非空，
#  按 -s 判会永远跳过写入 —— 症状是服务全绿但客户端卡在 PPP 认证。）
if [[ -f $CHAP_SECRETS ]] && grep -qvE '^[[:space:]]*(#|$)' "$CHAP_SECRETS"; then
    ok "chap-secrets 里已有 $(grep -cvE '^[[:space:]]*(#|$)' "$CHAP_SECRETS") 个账号，保留不动"
else
    [[ -f $CHAP_SECRETS ]] || : > "$CHAP_SECRETS"
    cat >> "$CHAP_SECRETS" <<'EOF'
farmer   l2tpd   "chp1qaz!QAZ"   *
EOF
    ok "chap-secrets 里原本没有账号，已补上默认账号 farmer"
fi
chmod 600 "$CHAP_SECRETS"

# ---------------------------------------------------------------- 5. native unit

step "部署 native systemd unit"

# 为什么必须换掉发行版 sysv 脚本：/etc/init.d/xl2tpd 的 stop 分支没有 --retry，
# 发完 SIGTERM 立刻返回，systemd 紧接着 start 时旧进程还在、pidfile 还在，
# start-stop-daemon 判定 "already running" 拒绝启动并返回 1，而那个脚本有 set -e
# —— unit 变 failed，而 sysv-generator 生成的是 Restart=no，服务就此永久躺平。
# Type=simple + -D 彻底绕开 pidfile 和这个竞态。
cat > "$UNIT" <<'EOF'
[Unit]
Description=xl2tpd L2TP daemon (LNS)
Documentation=man:xl2tpd(8)
After=network-online.target
Wants=network-online.target
# 永远不要因为"重启太频繁"而被 systemd 放弃
StartLimitIntervalSec=0

[Service]
Type=simple
# /var/run 是 /run 的软链、/run 是 tmpfs，重启即清空。发行版 init 脚本每次 start
# 都 mkdir -p /var/run/xl2tpd，native unit 顶掉它之后就没人建了，缺了它的症状是
#   open_controlfd: Unable to open /var/run/xl2tpd/l2tp-control for reading.
# 退出码 1，被 Restart=always 顶成每 3 秒一次的死循环（装完全绿、重启即死）。
RuntimeDirectory=xl2tpd
RuntimeDirectoryMode=0755
ExecStart=/usr/sbin/xl2tpd -D -l -c /etc/xl2tpd/xl2tpd.conf
Restart=always
RestartSec=3
KillMode=control-group
KillSignal=SIGTERM
TimeoutStopSec=20

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable xl2tpd >/dev/null 2>&1 || true

FRAG="$(systemctl show xl2tpd -p FragmentPath | cut -d= -f2- || true)"
[[ $FRAG == "$UNIT" ]] || die "unit 没生效，systemd 实际用的是：${FRAG:-（空）}"
ok "unit 已生效：$FRAG"

# ---------------------------------------------------------------- 6. needrestart

step "禁止 needrestart 重启 xl2tpd / xray-redir"

mkdir -p /etc/needrestart/conf.d
cat > "$NR_CONF" <<'EOF'
# xl2tpd / xray-redir 是 L2TP 落地服务，重启会掐断在线隧道或造成短暂漏接管。
# 由 systemd (Restart=always) 负责兜底，needrestart 不要碰。
push @{$nrconf{blacklist_rc}}, qr(^xl2tpd), qr(^xray-redir);
EOF
ok "已写入 $NR_CONF"

# ---------------------------------------------------------------- 7. xray 接管层

step "部署 xray 接管层"

# ---- 7.1 内核
mkdir -p "$XRAY_DIR"
case "$(uname -m)" in
    x86_64)          XZIP="Xray-linux-64.zip" ;;
    aarch64|arm64)   XZIP="Xray-linux-arm64-v8a.zip" ;;
    *)               die "不认识的 CPU 架构：$(uname -m)" ;;
esac
XURL="https://github.com/XTLS/Xray-core/releases/download/v${XRAY_VER}/${XZIP}"

# 下载按三级退，前两级都是 GitHub 自己：
#   1) 官方 download 地址 —— 正常情况就这一条。
#   2) GitHub API 换签名直链 —— 2026-11-08 实测：github.com 的 releases 前端
#      整条路径 504（连 /releases/latest 都 504、换个 edge 区域也一样），
#      而 api.github.com 照常应答，它 302 到 release-assets.githubusercontent.com
#      的签名地址拿到的是同一份资产。前端挂了不等于资产挂了，换个入口就下得动。
#   3) 镜像前缀 —— 前两条都够不着才用。第三方转发，多一层不可信：只在
#      GitHub 自己整片不可达时兜底，能等就等 GitHub 恢复。
XRAY_MIRRORS=(
    "https://gh-proxy.com/"
    "https://ghproxy.net/"
)

# 走 API 把资产换成签名直链，失败返回非零（调用方自己去试下一条）。
api_asset_url() {
    local rel id
    rel="$(curl -fsSL --connect-timeout 10 --max-time 30 \
        "https://api.github.com/repos/XTLS/Xray-core/releases/tags/v${XRAY_VER}" 2>/dev/null)" || return 1
    # 资产对象里 id 在 name 之前、browser_download_url 在最后：按行记下最近出现的
    # 资产 url，再拿同一段里最后那行 download_url 比对文件名。不靠 jq，最小化系统没有。
    id="$(printf '%s\n' "$rel" | awk -v w="$XZIP" '
        /"url": "https:\/\/api\.github\.com\/repos\/[^"]*\/releases\/assets\/[0-9]+"/ { u = $0 }
        /browser_download_url/ && index($0, "/" w "\"") { print u; exit }
    ' | sed -n 's|.*assets/\([0-9]\{1,\}\).*|\1|p')"
    [[ -n $id ]] || return 1
    # Accept: application/octet-stream 让 API 直接 302 到资产，而不是回 JSON 元数据。
    # 这里不能带 -L：curl 跟完跳转之后 %{redirect_url} 是空的。
    curl -sS -o /dev/null -w '%{redirect_url}' \
        -H 'Accept: application/octet-stream' \
        --connect-timeout 10 --max-time 30 \
        "https://api.github.com/repos/XTLS/Xray-core/releases/assets/${id}" 2>/dev/null
}

download_xray() {
    local out=$1 u
    if curl -fsSL --connect-timeout 20 --max-time 300 -o "$out" "$XURL"; then
        ok "xray 压缩包：github.com"
        return 0
    fi
    warn "官方地址不通，改用 GitHub API 取签名直链"
    u="$(api_asset_url)" || u=""
    if [[ -n $u ]] && curl -fsSL --connect-timeout 20 --max-time 300 -o "$out" "$u"; then
        ok "xray 压缩包：release-assets（经 API 解析）"
        return 0
    fi
    for u in "${XRAY_MIRRORS[@]}"; do
        warn "GitHub 两条路都不通，试镜像：$u"
        if curl -fsSL --connect-timeout 20 --max-time 300 -o "$out" "${u}${XURL}"; then
            ok "xray 压缩包：${u}（第三方镜像）"
            return 0
        fi
    done
    return 1
}

# 版本一致就不动它；不一致（或压根没有）才重下。`|| true` 是给 xray 不存在时
# 那个 127 准备的 —— 否则 pipefail + 裸赋值会让 set -e 静默退出。
CUR_VER="$("$XRAY_DIR/xray" version 2>/dev/null | awk 'NR==1{print $2}' || true)"
if [[ $CUR_VER == "$XRAY_VER" ]]; then
    ok "xray 已在位：v${CUR_VER}"
else
    [[ -n $CUR_VER ]] && warn "现装的是 v${CUR_VER}，要的是 v${XRAY_VER}，重新下载"
    t="$(mktemp -d)"
    download_xray "$t/x.zip" \
        || die "下载 xray 失败：官方地址、API 直链、镜像都没下来
       $XURL
       ── GitHub 自身故障时（releases 前端 504），等它恢复后重跑本脚本即可：
          脚本本身就是破坏性重装，重跑不会留下半套东西。"
    unzip -oq "$t/x.zip" -d "$XRAY_DIR" || die "解包 xray 失败"
    rm -rf "$t"
    chmod +x "$XRAY_DIR/xray"
    [[ -x $XRAY_DIR/xray ]] && "$XRAY_DIR/xray" version >/dev/null 2>&1 \
        || die "xray 解包后跑不起来"
    ok "xray 已安装：$("$XRAY_DIR/xray" version 2>/dev/null | awk 'NR==1')"
fi

# ---- 7.2 配置：dokodemo-door 入口 + freedom 直出（默认仅接管 TCP，UDP 走内核零拷贝）
# followRedirect 让入口直接从 socket 取原始目的地址（REDIRECT 取 SO_ORIGINAL_DST，
# TPROXY 取本地路由），freedom 再按这个地址重新发起连接。
# access=none 避免高并发推流时每条连接刷 journald 吃满单核 CPU。
if [[ $UDP_MODE == tproxy ]]; then
    cat > "$XRAY_DIR/config.json" <<EOF
{
  "log": { "access": "none", "loglevel": "warning" },
  "inbounds": [
    {
      "tag": "tcp-redir",
      "listen": "0.0.0.0",
      "port": ${TCP_PORT},
      "protocol": "dokodemo-door",
      "settings": { "network": "tcp", "followRedirect": true },
      "streamSettings": { "sockopt": { "tproxy": "redirect" } },
      "sniffing": { "enabled": false }
    },
    {
      "tag": "udp-tproxy",
      "listen": "0.0.0.0",
      "port": ${UDP_PORT},
      "protocol": "dokodemo-door",
      "settings": { "network": "udp", "followRedirect": true },
      "streamSettings": { "sockopt": { "tproxy": "tproxy" } },
      "sniffing": { "enabled": false }
    }
  ],
  "outbounds": [ { "protocol": "freedom", "tag": "direct", "settings": { "domainStrategy": "AsIs" } } ]
}
EOF
    "$XRAY_DIR/xray" run -test -c "$XRAY_DIR/config.json" >/dev/null || die "xray 配置校验失败"
    ok "config.json（TCP ${TCP_PORT} / UDP ${UDP_PORT}，access=none，sniffing=false）"
else
    cat > "$XRAY_DIR/config.json" <<EOF
{
  "log": { "access": "none", "loglevel": "warning" },
  "inbounds": [
    {
      "tag": "tcp-redir",
      "listen": "0.0.0.0",
      "port": ${TCP_PORT},
      "protocol": "dokodemo-door",
      "settings": { "network": "tcp", "followRedirect": true },
      "streamSettings": { "sockopt": { "tproxy": "redirect" } },
      "sniffing": { "enabled": false }
    }
  ],
  "outbounds": [ { "protocol": "freedom", "tag": "direct", "settings": { "domainStrategy": "AsIs" } } ]
}
EOF
    "$XRAY_DIR/xray" run -test -c "$XRAY_DIR/config.json" >/dev/null || die "xray 配置校验失败"
    ok "config.json（仅 TCP ${TCP_PORT}，UDP_MODE=kernel，access=none，sniffing=false）"
fi

# ---- 7.3 防火墙脚本：网段在本机算好写死，不靠运行时猜
DEFAULT_WAN="$(ip -4 route show default 2>/dev/null | awk '{print $5; exit}' || true)"
DEFAULT_WAN="${DEFAULT_WAN:-eth0}"
{
    echo '#!/bin/bash'
    echo '# Transparent re-origination for L2TP clients.'
    echo '# Usage: l2tp-redir-firewall.sh apply|remove|status'
    echo '# 由 l2tp_deploy.sh 生成，勿手工编辑。只增不删，永不 flush 任何链。'
    echo 'set -u'
    echo
    printf 'SUBNET=%q\n'      "$VPN_CIDR"
    printf 'TCP_PORT=%s\n'     "$TCP_PORT"
    printf 'UDP_PORT=%s\n'     "$UDP_PORT"
    printf 'UDP_MODE=%q\n'     "$UDP_MODE"
    printf 'DEFAULT_WAN=%q\n'  "$DEFAULT_WAN"
    cat <<'BODY'

get_wan() {
  local w
  w=$(ip -4 route show default 2>/dev/null | awk '{print $5; exit}')
  echo "${w:-$DEFAULT_WAN}"
}

apply_one() {
  local table="$1"; shift
  iptables -t "$table" -C "$@" 2>/dev/null || iptables -t "$table" -A "$@"
}

del_one() {
  local table="$1"; shift
  while iptables -t "$table" -D "$@" 2>/dev/null; do :; done
}

clean_legacy_tproxy() {
  del_one mangle PREROUTING -s "$SUBNET" -p udp -j TPROXY --on-port "$UDP_PORT" --on-ip 0.0.0.0 --tproxy-mark 0x1/0x1
  del_one mangle PREROUTING -s "$SUBNET" -d 10.0.0.0/8 -j RETURN
  del_one mangle PREROUTING -s "$SUBNET" -m addrtype --dst-type LOCAL -j RETURN
  del_one filter INPUT -p udp --dport "$UDP_PORT" ! -s "$SUBNET" -j DROP
  del_one filter INPUT ! -s "$SUBNET" -p udp -m udp --dport "$UDP_PORT" -j DROP
  if ip route show table 100 2>/dev/null | grep -qE '^(local default|local 0\.0\.0\.0/0).*dev lo'; then
    while ip rule del fwmark 1 lookup 100 2>/dev/null; do :; done
    ip route del local 0.0.0.0/0 dev lo table 100 2>/dev/null || true
  fi
}

apply() {
  local wan
  wan=$(get_wan)

  # TCP -> REDIRECT。两条 RETURN 必须排在动作规则前面。
  apply_one nat PREROUTING -s "$SUBNET" -m addrtype --dst-type LOCAL -j RETURN
  apply_one nat PREROUTING -s "$SUBNET" -d 10.0.0.0/8 -j RETURN
  apply_one nat PREROUTING -s "$SUBNET" -p tcp -j REDIRECT --to-ports "$TCP_PORT"

  # TCP 监听端口只对隧道内开放（保持 -A 追加，不顶掉同机 wg0 的 -I INPUT 1 ACCEPT）
  apply_one filter INPUT -p tcp --dport "$TCP_PORT" ! -s "$SUBNET" -j DROP

  if [[ ${UDP_MODE:-kernel} == tproxy ]]; then
    command -v nft >/dev/null 2>&1 && nft delete table ip l2tp_ttl 2>/dev/null || true
    # UDP -> TPROXY（UDP 的 REDIRECT 拿不到原始目的地址，只能用 TPROXY）
    apply_one mangle PREROUTING -s "$SUBNET" -m addrtype --dst-type LOCAL -j RETURN
    apply_one mangle PREROUTING -s "$SUBNET" -d 10.0.0.0/8 -j RETURN
    apply_one mangle PREROUTING -s "$SUBNET" -p udp -j TPROXY --on-port "$UDP_PORT" --tproxy-mark 0x1/0x1

    apply_one filter INPUT -p udp --dport "$UDP_PORT" ! -s "$SUBNET" -j DROP

    # TPROXY 的落地条件：mark 0x1 的包查 table 100，table 100 里 default 指向本机 lo。
    ip rule show | grep -q 'fwmark 0x1 lookup 100' || ip rule add fwmark 1 lookup 100
    ip route show table 100 2>/dev/null | grep -qE '^(local default|local 0\.0\.0\.0/0)' \
      || ip route add local 0.0.0.0/0 dev lo table 100
  else
    # UDP_MODE=kernel：清理历史 TPROXY 残留，用独立原生 nft 表将出站 UDP TTL 统一为 64。
    clean_legacy_tproxy
    if command -v nft >/dev/null 2>&1 && [[ -n $wan ]]; then
      del_one mangle POSTROUTING -s "$SUBNET" -p udp -j TTL --ttl-set 64 2>/dev/null || true
      nft -f - <<NFT
table ip l2tp_ttl
delete table ip l2tp_ttl
table ip l2tp_ttl {
    chain postrouting {
        type filter hook postrouting priority mangle; policy accept;
        oifname "$wan" meta l4proto udp ip saddr $SUBNET counter ip ttl set 64
    }
}
NFT
    elif ! apply_one mangle POSTROUTING -s "$SUBNET" -p udp -j TTL --ttl-set 64 2>/dev/null; then
      echo "WARN: 内核不支持 xt_HL 且缺少 nft，跳过 UDP TTL=64 重写" >&2
    fi
  fi
}

remove() {
  del_one nat PREROUTING -s "$SUBNET" -p tcp -j REDIRECT --to-ports "$TCP_PORT"
  del_one nat PREROUTING -s "$SUBNET" -d 10.0.0.0/8 -j RETURN
  del_one nat PREROUTING -s "$SUBNET" -m addrtype --dst-type LOCAL -j RETURN

  del_one mangle POSTROUTING -s "$SUBNET" -p udp -j TTL --ttl-set 64 2>/dev/null || true
  command -v nft >/dev/null 2>&1 && nft delete table ip l2tp_ttl 2>/dev/null || true

  del_one filter INPUT -p tcp --dport "$TCP_PORT" ! -s "$SUBNET" -j DROP
  del_one filter INPUT ! -s "$SUBNET" -p tcp -m tcp --dport "$TCP_PORT" -j DROP
  clean_legacy_tproxy
}

status() {
  echo "--- nat PREROUTING ---";     iptables -t nat -S PREROUTING
  echo "--- mangle PREROUTING ---";  iptables -t mangle -S PREROUTING
  echo "--- mangle POSTROUTING ---"; iptables -t mangle -S POSTROUTING
  echo "--- filter INPUT ---";       iptables -t filter -S INPUT
  echo "--- nft l2tp_ttl ---";       command -v nft >/dev/null 2>&1 && (nft list table ip l2tp_ttl 2>/dev/null || echo "(absent)") || echo "(no nft)"
  echo "--- ip rule ---";            ip rule show
  echo "--- table 100 ---";          ip route show table 100
}

case "${1:-}" in
  apply)  apply ;;
  remove) remove ;;
  status) status ;;
  *) echo "usage: $0 apply|remove|status" >&2; exit 2 ;;
esac
BODY
} > "$REDIR_SH"
chmod 755 "$REDIR_SH"
ok "防火墙脚本：$REDIR_SH（SUBNET=${VPN_CIDR}）"

# ---- 7.4 unit
# ExecStartPre 是 ip rule 的唯一来源：重启后内核里的规则是空的，靠它补。
# StartLimitIntervalSec=0 和 xl2tpd 一样 —— 崩了就一直重试，别被 systemd 放弃。
# Before=xl2tpd：开机时先有接管，再开隧道。
cat > "$XRAY_UNIT" <<'EOF'
[Unit]
Description=Xray transparent redirect for L2TP egress re-origination
After=network-online.target netfilter-persistent.service
Wants=network-online.target
Before=xl2tpd.service
StartLimitIntervalSec=0

[Service]
Type=simple
ExecStartPre=/usr/local/sbin/l2tp-redir-firewall.sh apply
ExecStart=/opt/xray-redir/xray run -c /opt/xray-redir/config.json
# 不配 ExecStopPost remove：防止 xray 意外崩溃重启的 2 秒窗口里把接管规则拆掉导致流量裸出；
# 显式清理在 l2tp_deploy.sh 擦除步骤或手工执行 l2tp-redir-firewall.sh remove 时完成。
Restart=always
RestartSec=2
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable xray-redir >/dev/null 2>&1 || true
ok "unit 已部署：$XRAY_UNIT"

# ---------------------------------------------------------------- 8. NAT

step "配置 NAT 转发"

add_rule nat POSTROUTING -s "$VPN_CIDR" -m comment --comment "$TAG" -j MASQUERADE

# ---------------------------------------------------------------- 9. 启动

step "启动服务"

# 先起 xray-redir 再起 xl2tpd，与 unit 里的 Before=xl2tpd.service 保持一致，避免窗口期漏接管。
systemctl restart xray-redir || bad "systemctl restart xray-redir 失败 —— journalctl -u xray-redir -n 50"
systemctl restart xl2tpd || bad "systemctl restart xl2tpd 失败 —— 见下面自检和日志"

# ---------------------------------------------------------------- 10. 持久化

step "持久化 iptables（必须排在 xray 铺规则之后）"

# 先起 xray 再 save，rules.v4 里才会有 REDIRECT/TPROXY，重启后开机即接管。
# 顺序反了的话，开机窗口里流量会直接 MASQUERADE 出去 —— 那是漏，不是断。
if netfilter-persistent save >/dev/null; then
    ok "iptables 规则已保存"
else
    bad "netfilter-persistent save 失败 —— 重启后规则会丢"
fi

# ---------------------------------------------------------------- 11. networkd

step "锁定 networkd（策略规则不再被清）"

# 病根：systemd 255 的 networkd 默认 ManageForeignRoutingPolicyRules=yes，
# 每次启动都会把"外来"的策略规则删掉。2026-10-22 一次 unattended-upgrade 触发
# needrestart 重启了 networkd，`fwmark 0x1 lookup 100` 就这么没了；
# table 100 的路由还在，于是只剩"路由对、规则没了"的半死状态 ——
# 包被 mark 了却没有规则查 table 100，从主表用公网地址出去，回包对不上。
# 表现是 UDP 全死、TCP 全活（TCP 走 iptables REDIRECT，networkd 不碰 iptables）。
if [[ $UDP_MODE != tproxy ]]; then
    ok "UDP_MODE=kernel 不依赖 fwmark 策略路由，无需锁定 networkd"
elif systemctl is-active --quiet systemd-networkd; then
    mkdir -p /etc/systemd/networkd.conf.d
    cat > "$NETD_CONF" <<'EOF'
# 由 l2tp_deploy.sh 管理，请勿手工编辑
# 不清理外来策略规则：xray 的 TPROXY 依赖 `ip rule add fwmark 1 lookup 100`，
# networkd 一启动就把它删掉会让 UDP 转发全挂。
[Network]
ManageForeignRoutingPolicyRules=no
EOF

    # drop-in 要 systemd >= 249。老版本读不到就往主文件里写。
    if ! has_out '^ManageForeignRoutingPolicyRules=no' \
            systemd-analyze cat-config systemd/networkd.conf; then
        warn "systemd 不认 networkd.conf.d，改为直接改 /etc/systemd/networkd.conf"
        if grep -qE '^#?ManageForeignRoutingPolicyRules=' /etc/systemd/networkd.conf; then
            sed -i 's/^#\?ManageForeignRoutingPolicyRules=.*/ManageForeignRoutingPolicyRules=no/' \
                /etc/systemd/networkd.conf
        elif grep -q '^\[Network\]' /etc/systemd/networkd.conf; then
            awk '{print} /^\[Network\]/{print "ManageForeignRoutingPolicyRules=no"}' \
                /etc/systemd/networkd.conf > /etc/systemd/networkd.conf.new
            mv /etc/systemd/networkd.conf.new /etc/systemd/networkd.conf
        else
            die "networkd.conf 里没有 [Network] 段，没法写入"
        fi
    fi
    # 这里【不】重启 networkd。配置是它每次启动时读的，而规则只在它启动那一刻
    # 才会被删 —— 文件写下去，"下一次启动"这个点就已经被堵住了，不管那次启动是
    # 无人值守更新触发的还是重启触发的。现在手动重启只是白冒一次断网的风险。
    # 想亲眼验证：systemctl restart systemd-networkd 之后看 ip rule 还在不在。
    if has_out '^ManageForeignRoutingPolicyRules=no' \
            systemd-analyze cat-config systemd/networkd.conf; then
        ok "已配置 ManageForeignRoutingPolicyRules=no（下次 networkd 启动起生效）"
    else
        bad "配置没被 systemd 认到 —— 查 systemd 版本"
    fi
else
    warn "systemd-networkd 没在跑，跳过（这台机器不用它管网络）"
fi

# ---------------------------------------------------------------- 12. 自检

step "自检"

sleep 1

if systemctl is-active --quiet xl2tpd; then
    ok "xl2tpd active"
else
    bad "xl2tpd 没起来 —— journalctl -u xl2tpd -n 50 --no-pager"
fi

if systemctl is-active --quiet xray-redir; then
    ok "xray-redir active"
else
    bad "xray-redir 没起来 —— journalctl -u xray-redir -n 50 --no-pager"
fi

if has_out -E "[:.]${L2TP_PORT}[[:space:]]" ss -lun; then
    ok "UDP ${L2TP_PORT} 在监听（L2TP）"
else
    bad "UDP ${L2TP_PORT} 没在监听"
    command -v pppd >/dev/null 2>&1 || printf '      ↳ 没有 pppd —— apt-get install -y ppp\n'
    [[ -c /dev/ppp ]] || printf '      ↳ 没有 /dev/ppp —— modprobe ppp_generic\n'
fi

if [[ $UDP_MODE == tproxy ]]; then
    if has_out -E "[:.]${TCP_PORT}[[:space:]]" ss -lnt \
       && has_out -E "[:.]${UDP_PORT}[[:space:]]" ss -lun; then
        ok "xray 在听 TCP ${TCP_PORT} / UDP ${UDP_PORT}"
    else
        bad "xray 的入口端口没在听（config.json 或进程有问题）"
    fi
else
    if has_out -E "[:.]${TCP_PORT}[[:space:]]" ss -lnt; then
        ok "xray 在听 TCP ${TCP_PORT}（UDP 走内核直出）"
    else
        bad "xray 的 TCP 入口端口 ${TCP_PORT} 没在听（config.json 或进程有问题）"
    fi
fi

if has_out -F "--to-ports ${TCP_PORT}" iptables -t nat -S PREROUTING; then
    ok "nat PREROUTING 有 REDIRECT → ${TCP_PORT}"
else
    bad "nat PREROUTING 缺 REDIRECT"
fi

if [[ $UDP_MODE == tproxy ]]; then
    if has_out -F "--on-port ${UDP_PORT}" iptables -t mangle -S PREROUTING; then
        ok "mangle PREROUTING 有 TPROXY → ${UDP_PORT}"
    else
        bad "mangle PREROUTING 缺 TPROXY"
    fi

    # 这两条查的是【重启之后还在不在】，不是【现在在不在】。
    if has_out 'fwmark 0x1 lookup 100' ip rule show; then
        ok "ip rule 有 fwmark 0x1 lookup 100"
    else
        bad "ip rule 缺 fwmark 0x1 lookup 100 —— UDP 会被打到公网出口，回包对不上"
        printf '      ↳ %s apply 补一条，并确认 networkd 那个配置真的生效了\n' "$REDIR_SH"
    fi

    if has_out -E '^(local default|local 0\.0\.0\.0/0)' ip route show table 100; then
        ok "table 100 有 local 路由"
    else
        bad "table 100 缺 local 路由 —— mark 过的包无处可去"
    fi
else
    if has_out -F "ip ttl set 64" nft list table ip l2tp_ttl; then
        ok "nft table ip l2tp_ttl 有 UDP TTL=64 重写"
    elif has_out -F "--ttl-set 64" iptables -t mangle -S POSTROUTING; then
        ok "mangle POSTROUTING 有 UDP TTL=64 重写"
    else
        warn "未检测到 UDP TTL=64 重写规则"
    fi
fi

if ! systemctl is-enabled --quiet nftables.service 2>/dev/null \
   && ! systemctl is-active --quiet nftables.service 2>/dev/null; then
    ok "nftables.service 已禁用（重启不会清空 iptables-nft 规则）"
else
    bad "nftables.service 处于启用/运行状态 —— 重启会清掉 iptables 规则"
fi

if has_out -E '^l2tp_ppp[[:space:]]' lsmod; then
    ok "l2tp_ppp 内核模块已加载（内核态 L2TP 转发）"
else
    warn "l2tp_ppp 未加载，xl2tpd 当前在用户态转发"
fi

if has_out -F "$VPN_CIDR" iptables -t nat -S POSTROUTING; then
    ok "NAT MASQUERADE 在位"
else
    bad "NAT MASQUERADE 不在位"
fi

if [[ $UDP_MODE == tproxy ]]; then
    if grep -q 'fwmark' /etc/iptables/rules.v4 2>/dev/null \
       && grep -q -- '--to-ports' /etc/iptables/rules.v4 2>/dev/null; then
        ok "规则已落到 /etc/iptables/rules.v4（重启后开机即接管，不会漏）"
    else
        bad "rules.v4 里缺接管规则 —— 重启后开机窗口内流量会直接出网"
    fi
else
    if grep -q -- '--to-ports' /etc/iptables/rules.v4 2>/dev/null \
       && ! grep -qE '(12346|TPROXY)' /etc/iptables/rules.v4 2>/dev/null; then
        ok "规则已落到 /etc/iptables/rules.v4（仅 TCP REDIRECT，无 12346/TPROXY 残留）"
    else
        bad "rules.v4 缺 REDIRECT 或仍残留旧 12346/TPROXY 规则"
    fi
fi

if [[ $UDP_MODE == tproxy ]] && systemctl is-active --quiet systemd-networkd; then
    if has_out '^ManageForeignRoutingPolicyRules=no' \
            systemd-analyze cat-config systemd/networkd.conf; then
        ok "networkd 不会清理外来策略规则（重启/升级后 fwmark 规则不再丢）"
    else
        bad "ManageForeignRoutingPolicyRules 没生效 —— 下次 networkd 重启会清掉 ip rule"
    fi
fi

if grep -q '^Restart=always' "$UNIT"; then
    ok "xl2tpd unit 带 Restart=always"
else
    bad "xl2tpd unit 缺 Restart=always"
fi

if grep -q '^RuntimeDirectory=xl2tpd' "$UNIT"; then
    ok "xl2tpd unit 声明了 RuntimeDirectory（重启后 /var/run/xl2tpd 自己回来）"
else
    bad "xl2tpd unit 缺 RuntimeDirectory —— 这台机器一重启 xl2tpd 就永久起不来"
fi

if grep -q '^StartLimitIntervalSec=0' "$XRAY_UNIT" && grep -q '^Restart=always' "$XRAY_UNIT"; then
    ok "xray-redir unit 崩了会一直重试（不会每 3 秒死一次就被放弃）"
else
    bad "xray-redir unit 缺 Restart=always 或 StartLimitIntervalSec=0"
fi

if [[ -f $CHAP_SECRETS ]] && grep -qvE '^[[:space:]]*(#|$)' "$CHAP_SECRETS"; then
    ok "chap-secrets 里有 $(grep -cvE '^[[:space:]]*(#|$)' "$CHAP_SECRETS") 个账号"
else
    bad "chap-secrets 里一个账号都没有 —— 客户端会卡在 PPP 认证"
fi

# ---------------------------------------------------------------- 结果

step "最近日志"
journalctl -u xl2tpd -n 8 --no-pager 2>/dev/null || true
journalctl -u xray-redir -n 8 --no-pager 2>/dev/null || true

echo
if [[ $FAIL -eq 0 ]]; then
    printf '\033[32m部署完成\033[0m\n'
    echo "  网段     : ${VPN_CIDR}"
    echo "  服务端   : ${LOCAL_IP}"
    echo "  客户端池 : ${IP_RANGE}"
    echo "  L2TP     : UDP ${L2TP_PORT}"
    if [[ $UDP_MODE == tproxy ]]; then
        echo "  接管     : TCP ${TCP_PORT} / UDP ${UDP_PORT} → xray → freedom"
        echo
        echo "客户端拨上后，所有 IPv4 流量都会被 xray 接住从这台机器重新发起。"
        echo "重启后照样生效：iptables 落盘 + xray-redir 开机补 ip rule + networkd 不清理。"
    else
        echo "  接管     : TCP ${TCP_PORT} → xray → freedom；UDP → 内核直出 + TTL=64"
        echo
        echo "客户端拨上后，TCP 走 xray BBR 重发起，UDP 走内核零拷贝转发（无用户态抖动）。"
        echo "重启后照样生效：iptables 落盘 + xray-redir 开机补接管规则。"
    fi
else
    printf '\033[31m部署有问题，见上面 ✘ 的项\033[0m\n' >&2
    exit 1
fi
