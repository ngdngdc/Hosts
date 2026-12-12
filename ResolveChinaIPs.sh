#!/usr/bin/env bash
#
# ResolveChinaIPs.sh
#
# 作用：把域名解析到「中国大陆 CDN 节点」，供 BuildHosts.sh 生成大陆优先的 hosts。
#
#   原理：CDN 的权威 DNS 按「查询来源」就近调度，而 GitHub Actions 的 runner 在境外，
#   直连权威只能拿到国际节点。EDNS Client Subnet（RFC 7871，简称 ECS）允许查询方声明
#   「客户端所在子网」，权威据此返回该子网的就近节点。于是把 ECS 伪造成大陆骨干网地址
#   （电信 / 联通 / 移动的接入网段），就能在境外拿到大陆 CDN 的 A / AAAA 记录。
#
#   两条取数路径（同一子网内权威优先，权威没结果再走转发）：
#     1. authoritative —— 先查域名所在 zone 的 NS（NS 与地理位置无关，不带 ECS），
#        再直连各 NS 的地址发起带 ECS 的 A / AAAA 查询。业务域名常被 CNAME 到 CDN 的
#        调度域名（如 xxx.danuoyi.tbcache.com），遇到 CNAME 会跟进目标域名重新找 NS，
#        最多 max_cname_hops 跳。
#     2. forwarder —— 向「支持 ECS 且愿意把 ECS 转发给权威」的递归 DNS 查询，由它们
#        完成完整递归。默认用境外解析器：Google 8.8.8.8 / 8.8.4.4、AdGuard
#        94.140.14.14 / 94.140.15.15（实测按子网返回不同大陆节点）。刻意不用境内
#        223.5.5.5 / 119.29.29.29 / 180.76.76.76：Actions 在北美，向境内 DNS 查询
#        容易超时或被污染。1.1.1.1、9.9.9.9、NextDNS、ControlD、HE 实测丢弃 ECS。
#
#   子网按 ecs_subnets 顺序尝试，首个出结果的子网即采用；全部子网都没结果视为
#   「查不到」，由 BuildHosts.sh 跳过（不在 hosts 中留空记录）。
#   注意区分「确认没有该族记录」和「查询失败」：前者立刻放弃该族（省掉无意义的
#   重复查询），后者换下一个子网重试，避免一次网络抖动就让域名丢掉大陆记录。
#
# 用法：
#   ./ResolveChinaIPs.sh [域名清单] [输出文件] [配置文件]
#     域名清单  默认 domains.txt，每行一个域名
#     输出文件  默认 cn_ips.tsv
#     配置文件  默认 ChinaResolve.json（也可用 CN_CONFIG 环境变量指定）
#
# 环境变量（可选）：
#   CN_CONFIG=ChinaResolve.json   配置文件（等价于第三个参数）
#   CN_JOBS_OVERRIDE=12           覆盖配置里的 concurrency
#
# 输出：TSV，每行 domain<TAB>v6<TAB>v4<TAB>via，缺失值写 "-"（空字段在 IFS=tab 的
#       bash read 里会被折叠，用 "-" 占位才能稳定解析）。via 记录来源便于排查：
#       auth = 权威直连，fwd = 支持 ECS 的境外递归 DNS。行顺序与输入顺序一致。
#
# 并发：域名切成 concurrency 个连续分片，一次拉起 concurrency 个常驻 worker，
#       每个 worker 顺序处理自己那片域名、同一时刻只跑一条 dig，只写自己的 <序号>.tsv，
#       最后由主流程按序号合并。因此进程数恒等于并发数（不随域名数量抖动），
#       并发也不会串行或互相覆盖。峰值进程数 ≈ concurrency + 各自的 dig 子进程。
#
# 进程开销（重要）：函数之间一律不用 $(...) 传值，dig 的输出直接重定向到临时文件、
#       再用 bash 内建 read 解析进数组。命令替换和管道每个都会 fork 一个子 shell，
#       一次查询多 3~5 个 bash 进程——在 Git Bash 这类 fork 昂贵的环境里会被放大成
#       「几十个 bash 同时跑」。改成「一次查询只起一个 dig」后，进程数只与并发度相关。
#
# 退出码：0 正常；2 配置/参数错误；3 配置中已停用（调用方应跳过）；4 缺少 dig。
#
set -uo pipefail

SELF="${BASH_SOURCE[0]}"

# ---------------------------------------------------------------- 单域名解析
# 以下函数在 worker 子进程里运行，依赖主流程 export 的 CN_* 环境变量。

# 返回槽：避免命令替换（子 shell）
DNS_TMP=""          # dig 输出落盘位置，worker 内按序号唯一
DNS_TYPE=()         # 解析出的记录类型
DNS_VAL=()          # 与 DNS_TYPE 一一对应的值
PICK_RESULT=""      # pick_ip / pick_cname 的结果
ZONE_NS_RESULT=""
NS_ADDRS_RESULT=""
AUTH_RESULT=""
FWD_RESULT=""
LOOKUP_RESULT=""
LOOKUP_VIA=""

# $1=server（空=系统解析器） $2=记录类型 $3=域名 $4=ECS 子网（空=不带） $5=是否递归(1/0)
# 结果写入 DNS_TYPE / DNS_VAL；返回 dig 的退出码（0 = 收到响应，9 = 无响应/超时），
# 调用方据此区分「确认没有记录」与「查询失败」
dns_lookup() {
  local server="$1" qtype="$2" name="$3" subnet="$4" recurse="$5"
  local -a args=(+time="$CN_TIMEOUT" +tries=1 +noall +answer)
  local rc name_f ttl cls typ val
  [[ -n "$server" ]] && args+=("@$server")
  [[ -n "$subnet" ]] && args+=("+subnet=$subnet")
  [[ "$recurse" == "0" ]] && args+=(+norecurse)
  DNS_TYPE=()
  DNS_VAL=()
  # 直接重定向到文件：用 $( ) 捕获会多 fork 一个子 shell
  dig "${args[@]}" -t "$qtype" "$name" > "$DNS_TMP" 2>/dev/null
  rc=$?
  # dig 的 answer 行格式：<name> <ttl> <class> <type> <value>，用内建 read 拆字段
  while read -r name_f ttl cls typ val; do
    [[ -n "${val:-}" ]] || continue
    # Windows 版 dig 输出 CRLF，\r 会粘在最后一个字段（IP）后面
    val="${val%$'\r'}"
    typ="${typ%$'\r'}"
    [[ "$typ" == "$qtype" || "$typ" == "CNAME" ]] || continue
    DNS_TYPE+=("$typ")
    DNS_VAL+=("$val")
  done < "$DNS_TMP"
  return $rc
}

# 合法且可用的 IPv4：排除环回 / 私有 / 链路本地 / 组播 / 保留段（劫持与污染常见 127.0.0.1）
is_usable_ip4() {
  local ip="$1"
  [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
  local a="${BASH_REMATCH[1]}" b="${BASH_REMATCH[2]}"
  (( a <= 255 && b <= 255 && ${BASH_REMATCH[3]} <= 255 && ${BASH_REMATCH[4]} <= 255 )) || return 1
  (( a == 0 || a == 10 || a == 127 || a >= 224 )) && return 1
  (( a == 169 && b == 254 )) && return 1
  (( a == 172 && b >= 16 && b <= 31 )) && return 1
  (( a == 192 && b == 168 )) && return 1
  (( a == 100 && b >= 64 && b <= 127 )) && return 1
  return 0
}

# 合法且可用的 IPv6：排除 ::、::1、ULA、链路本地、IPv4-mapped、6to4、Teredo（污染常见 2001::1）
is_usable_ip6() {
  local ip="${1,,}" head rest second
  [[ "$ip" == *:* ]] || return 1
  [[ "$ip" =~ ^[0-9a-f:.]+$ ]] || return 1
  [[ "$ip" == "::" || "$ip" == "::1" ]] && return 1
  [[ "$ip" == fe80:* || "$ip" == fec0:* ]] && return 1
  [[ "$ip" == fc* || "$ip" == fd* ]] && return 1
  [[ "$ip" == ::ffff:* ]] && return 1
  [[ "$ip" =~ ^(0:){5}ffff: ]] && return 1
  [[ "$ip" == 2002:* ]] && return 1
  # Teredo 2001:0000::/32（污染常见 2001::1）：首段 2001 且第二段为空或全 0
  head="${ip%%:*}"
  if [[ "$head" == "2001" ]]; then
    rest="${ip#*:}"
    second="${rest%%:*}"
    [[ -z "${second//0/}" ]] && return 1
  fi
  return 0
}

# $1=记录类型；从 DNS_TYPE/DNS_VAL 取首条可用地址写入 PICK_RESULT
pick_ip() {
  local qtype="$1" i val
  PICK_RESULT=""
  (( ${#DNS_TYPE[@]} > 0 )) || return 1
  for i in "${!DNS_TYPE[@]}"; do
    [[ "${DNS_TYPE[$i]}" == "$qtype" ]] || continue
    val="${DNS_VAL[$i]%.}"
    if [[ "$qtype" == "A" ]] && is_usable_ip4 "$val"; then
      PICK_RESULT="$val"
      return 0
    fi
    if [[ "$qtype" == "AAAA" ]] && is_usable_ip6 "$val"; then
      PICK_RESULT="$val"
      return 0
    fi
  done
  return 1
}

# 从 DNS_TYPE/DNS_VAL 取首个 CNAME 目标写入 PICK_RESULT
pick_cname() {
  local i val
  PICK_RESULT=""
  (( ${#DNS_TYPE[@]} > 0 )) || return 1
  for i in "${!DNS_TYPE[@]}"; do
    [[ "${DNS_TYPE[$i]}" == "CNAME" ]] || continue
    val="${DNS_VAL[$i]%.}"
    [[ -n "$val" ]] || continue
    PICK_RESULT="$val"
    return 0
  done
  return 1
}

# $1=域名；结果写入 ZONE_NS_RESULT（空格分隔），找不到返回 1
# 由具体域名逐级向上找：www.a.example.com → a.example.com → example.com
zone_ns() {
  local name="$1" i total old_ifs zone rc
  local -a labels
  local -A seen_ns=()
  local result="" count=0 val
  ZONE_NS_RESULT=""
  IFS='.' read -r -a labels <<< "$name"
  total=${#labels[@]}
  for (( i = 0; i < total - 1; i++ )); do
    old_ifs="$IFS"; IFS='.'; zone="${labels[*]:i}"; IFS="$old_ifs"
    if [[ -n "${NS_CACHE[$zone]+x}" ]]; then
      if [[ -n "${NS_CACHE[$zone]}" ]]; then
        ZONE_NS_RESULT="${NS_CACHE[$zone]}"
        return 0
      fi
      continue
    fi
    # 先问系统解析器：它只要给出响应（哪怕 NODATA）就以它为准，只有超时才换 bootstrap。
    # 这样每个 zone 层通常只花 1 次查询，而不是 system + 各 bootstrap 各查一遍。
    dns_lookup "" NS "$zone" "" 1
    rc=$?
    if (( rc != 0 )); then
      local server
      for server in "${BOOTSTRAP[@]}"; do
        dns_lookup "$server" NS "$zone" "" 1
        rc=$?
        (( rc == 0 )) && break
      done
    fi
    seen_ns=()
    result=""
    count=0
    if (( ${#DNS_TYPE[@]} > 0 )); then
      for i in "${!DNS_TYPE[@]}"; do
        [[ "${DNS_TYPE[$i]}" == "NS" ]] || continue
        val="${DNS_VAL[$i]%.}"
        [[ -n "$val" ]] || continue
        [[ -n "${seen_ns[$val]+x}" ]] && continue
        seen_ns["$val"]=1
        result+="$val "
        count=$((count + 1))
        (( count >= CN_MAX_NS )) && break
      done
    fi
    if [[ -n "$result" ]]; then
      result="${result% }"
      NS_CACHE["$zone"]="$result"
      ZONE_NS_RESULT="$result"
      return 0
    fi
    NS_CACHE["$zone"]=""
  done
  return 1
}

# $1=NS 域名；结果写入 NS_ADDRS_RESULT（最多 2 个，空格分隔）
# 只取 IPv4：GitHub Actions runner 没有 IPv6 出口，IPv6 NS 地址连不通
ns_addrs() {
  local nsname="$1" server rc i val result="" count=0
  NS_ADDRS_RESULT=""
  if [[ -n "${ADDR_CACHE[$nsname]+x}" ]]; then
    NS_ADDRS_RESULT="${ADDR_CACHE[$nsname]}"
    return 0
  fi
  dns_lookup "" A "$nsname" "" 1
  rc=$?
  if (( rc != 0 )); then
    for server in "${BOOTSTRAP[@]}"; do
      dns_lookup "$server" A "$nsname" "" 1
      rc=$?
      (( rc == 0 )) && break
    done
  fi
  if (( ${#DNS_TYPE[@]} > 0 )); then
    for i in "${!DNS_TYPE[@]}"; do
      [[ "${DNS_TYPE[$i]}" == "A" ]] || continue
      val="${DNS_VAL[$i]%.}"
      is_usable_ip4 "$val" || continue
      result+="$val "
      count=$((count + 1))
      (( count >= 2 )) && break
    done
  fi
  result="${result% }"
  ADDR_CACHE["$nsname"]="$result"
  NS_ADDRS_RESULT="$result"
  return 0
}

# ---------------------------------------------------------------- 两条取数路径

# $1=域名 $2=记录类型 $3=ECS 子网；直连权威 NS 取一条记录，遇 CNAME 跟进
# 返回：0 = 取到（地址在 AUTH_RESULT）；1 = 没取到
auth_lookup() {
  local domain="$1" qtype="$2" subnet="$3"
  local current="$domain" hop=0 ns cname rc server ip n
  AUTH_RESULT=""
  while (( hop < CN_MAX_CNAME )); do
    hop=$((hop + 1))
    zone_ns "$current" || return 1
    ns="$ZONE_NS_RESULT"
    [[ -z "$ns" ]] && return 1
    cname=""
    n=0
    for server in $ns; do
      n=$((n + 1))
      (( n > CN_MAX_NS )) && break
      ns_addrs "$server"
      # 每个 NS 只试首个地址：多个地址通常是同一集群，试多了只是把超时叠加
      ip="${NS_ADDRS_RESULT%% *}"
      [[ -z "$ip" ]] && continue
      # 权威查询不带 RD；ECS 由本脚本伪造，正是「伪造子网至权威」的关键
      dns_lookup "$ip" "$qtype" "$current" "$subnet" 0
      rc=$?
      (( rc == 0 )) || continue
      if pick_ip "$qtype"; then
        AUTH_RESULT="$PICK_RESULT"
        return 0
      fi
      if [[ -z "$cname" ]] && pick_cname; then
        cname="$PICK_RESULT"
      fi
    done
    [[ -z "$cname" ]] && return 1
    current="$cname"
  done
  return 1
}

# $1=域名 $2=记录类型 $3=ECS 子网；向支持 ECS 的递归 DNS 取一条记录
# 返回：0 = 取到（地址在 FWD_RESULT）；1 = 明确没有该记录；2 = 全部超时/失败，结论未知
fwd_lookup() {
  local domain="$1" qtype="$2" subnet="$3" server rc answered=0
  FWD_RESULT=""
  for server in "${FORWARDERS[@]}"; do
    dns_lookup "$server" "$qtype" "$domain" "$subnet" 1
    rc=$?
    (( rc == 0 )) && answered=1
    if pick_ip "$qtype"; then
      FWD_RESULT="$PICK_RESULT"
      return 0
    fi
  done
  (( answered == 1 )) && return 1
  return 2
}

# $1=域名 $2=记录类型 $3=ECS 子网
# 成功：地址写入 LOOKUP_RESULT、来源写入 LOOKUP_VIA，返回 0
# 失败：返回 1（确认无记录）/ 2（查询失败，可换子网重试）
lookup_family() {
  local domain="$1" qtype="$2" subnet="$3" rc
  LOOKUP_RESULT=""
  LOOKUP_VIA=""
  if [[ "$CN_USE_AUTH" == "1" ]]; then
    if auth_lookup "$domain" "$qtype" "$subnet"; then
      LOOKUP_RESULT="$AUTH_RESULT"
      LOOKUP_VIA="auth"
      return 0
    fi
  fi
  fwd_lookup "$domain" "$qtype" "$subnet"
  rc=$?
  if (( rc == 0 )); then
    LOOKUP_RESULT="$FWD_RESULT"
    LOOKUP_VIA="fwd"
    return 0
  fi
  return $rc
}

# $1=序号 $2=域名；结果写 <输出目录>/<序号>.tsv
resolve_one() {
  local idx="$1" domain="$2"
  local v6="" v4="" via="" subnet rc first=1 attempt=0 v
  local give_up_a=0 give_up_aaaa=0
  local -A seen_via=()
  DNS_TMP="$CN_OUTDIR/.dns.$idx"
  for subnet in "${SUBNETS[@]}"; do
    attempt=$((attempt + 1))
    (( attempt > CN_MAX_SUBNET_TRIES )) && break
    if [[ -z "$v6" && $give_up_aaaa -eq 0 ]]; then
      lookup_family "$domain" AAAA "$subnet"
      rc=$?
      if (( rc == 0 )); then
        v6="$LOOKUP_RESULT"
        via+=" $LOOKUP_VIA"
      elif (( rc == 1 && first )); then
        # 权威/转发器明确回答「没有该族记录」：换子网也是同样结果，直接放弃
        give_up_aaaa=1
      fi
    fi
    if [[ -z "$v4" && $give_up_a -eq 0 ]]; then
      lookup_family "$domain" A "$subnet"
      rc=$?
      if (( rc == 0 )); then
        v4="$LOOKUP_RESULT"
        via+=" $LOOKUP_VIA"
      elif (( rc == 1 && first )); then
        give_up_a=1
      fi
    fi
    first=0
    [[ -n "$v6" && -n "$v4" ]] && break
  done
  # 来源去重（纯内建，不用 awk/tr）
  local via_out=""
  for v in $via; do
    [[ -n "${seen_via[$v]+x}" ]] && continue
    seen_via["$v"]=1
    via_out+="$v+"
  done
  via="${via_out%+}"
  printf '%s\t%s\t%s\t%s\n' "$domain" "${v6:--}" "${v4:--}" "${via:--}" \
    > "$CN_OUTDIR/$idx.tsv"
  rm -f "$DNS_TMP"
}

# ---------------------------------------------------------------- worker 入口
# 主流程拉起本脚本，参数为 --worker <分片文件>；分片文件每行 "序号<TAB>域名"
#
# 一个 worker 常驻处理一整片域名，而不是一个域名起一个进程：
#   1. 进程数恒定 = 并发数，不再随域名数量抖动（每个域名起一次 bash 会持续产生
#      进程创建/销毁的尖峰，Git Bash 这类 fork 昂贵的环境下尤其明显）；
#   2. NS / NS 地址缓存可以跨域名复用——同一站点的一批域名通常共用 zone。
if [[ "${1:-}" == "--worker" ]]; then
  shift
  CN_CHUNK="${1:-}"
  IFS=' ' read -r -a SUBNETS <<< "${CN_SUBNETS:-}"
  IFS=' ' read -r -a BOOTSTRAP <<< "${CN_BOOTSTRAP:-}"
  IFS=' ' read -r -a FORWARDERS <<< "${CN_FORWARDERS:-}"
  declare -A NS_CACHE=()
  declare -A ADDR_CACHE=()
  while IFS=$'\t' read -r idx domain; do
    [[ -z "${domain:-}" ]] && continue
    resolve_one "$idx" "$domain"
  done < "$CN_CHUNK"
  exit 0
fi

# ---------------------------------------------------------------- 主流程
die() { echo "错误: $*" >&2; exit 2; }

DOMAINS_FILE="${1:-domains.txt}"
OUTPUT_FILE="${2:-cn_ips.tsv}"
CONFIG_FILE="${3:-${CN_CONFIG:-ChinaResolve.json}}"

_out_dir="$(dirname "$OUTPUT_FILE")"
[[ -d "$_out_dir" ]] || die "输出目录不存在: $_out_dir"
[[ -f "$DOMAINS_FILE" ]] || die "找不到域名清单: $DOMAINS_FILE"
[[ -f "$CONFIG_FILE" ]] || die "找不到配置文件: $CONFIG_FILE"

if [[ -z "${BASH_VERSINFO:-}" || "${BASH_VERSINFO:-0}" -lt 4 ]]; then
  die "需要 bash 4.0 及以上版本（当前: ${BASH_VERSION:-未知}），请用 bash 而非 sh 执行"
fi

missing=()
for bin in dig jq awk sed tr mktemp; do
  command -v "$bin" >/dev/null 2>&1 || missing+=("$bin")
done
if (( ${#missing[@]} > 0 )); then
  # dig 缺失单独给退出码 4，调用方据此跳过大陆解析而不中断整体构建
  for bin in "${missing[@]}"; do
    if [[ "$bin" == "dig" ]]; then
      echo "警告: 缺少 dig，跳过大陆 CDN 解析（Debian/Ubuntu 装 dnsutils，Alpine 装 bind-tools）" >&2
      exit 4
    fi
  done
  die "缺少依赖: ${missing[*]}"
fi

jq empty < "$CONFIG_FILE" 2>/dev/null || die "配置文件不是有效 JSON: $CONFIG_FILE"
if [[ "$(jq -r '.enabled // true' < "$CONFIG_FILE")" != "true" ]]; then
  echo "大陆解析已在 $CONFIG_FILE 中停用（enabled=false），跳过" >&2
  exit 3
fi

mapfile -t SUBNETS < <(jq -r '.ecs_subnets // [] | .[]' < "$CONFIG_FILE")
mapfile -t BOOTSTRAP < <(jq -r '.bootstrap_resolvers // [] | .[]' < "$CONFIG_FILE")
mapfile -t FORWARDERS < <(jq -r '.ecs_forwarders // [] | .[]' < "$CONFIG_FILE")
CN_USE_AUTH="$(jq -r 'if (.use_authoritative // true) then "1" else "0" end' < "$CONFIG_FILE")"
CN_TIMEOUT="$(jq -r '.query_timeout // 2' < "$CONFIG_FILE")"
CN_MAX_NS="$(jq -r '.max_ns_per_domain // 3' < "$CONFIG_FILE")"
CN_MAX_CNAME="$(jq -r '.max_cname_hops // 5' < "$CONFIG_FILE")"
CN_MAX_SUBNET_TRIES="$(jq -r '.max_subnet_tries // 2' < "$CONFIG_FILE")"
CN_JOBS="$(jq -r '.concurrency // 12' < "$CONFIG_FILE")"
CN_JOBS="${CN_JOBS_OVERRIDE:-$CN_JOBS}"

(( ${#SUBNETS[@]} > 0 )) || die "配置项 ecs_subnets 不能为空"
[[ "$CN_USE_AUTH" == "1" && ${#FORWARDERS[@]} -eq 0 ]] && die "ecs_forwarders 为空且 use_authoritative 关闭，无从查询"
[[ "$CN_TIMEOUT" =~ ^[1-9][0-9]*$ ]] || CN_TIMEOUT=2
[[ "$CN_MAX_NS" =~ ^[1-9][0-9]*$ ]] || CN_MAX_NS=3
[[ "$CN_MAX_CNAME" =~ ^[1-9][0-9]*$ ]] || CN_MAX_CNAME=5
[[ "$CN_MAX_SUBNET_TRIES" =~ ^[1-9][0-9]*$ ]] || CN_MAX_SUBNET_TRIES=2
[[ "$CN_JOBS" =~ ^[1-9][0-9]*$ ]] || CN_JOBS=12

# dig 版本过老时 +subnet 不被识别，ECS 会静默失效，这里提前告警
if ! dig -h 2>&1 | grep -q 'subnet'; then
  echo "警告: 当前 dig 不支持 +subnet（需 BIND 9.10+），ECS 可能不生效" >&2
fi

TOTAL=$(grep -c . "$DOMAINS_FILE" 2>/dev/null || true)
if [[ -z "$TOTAL" || "$TOTAL" -eq 0 ]]; then
  echo "警告: 域名清单为空: $DOMAINS_FILE" >&2
  : > "$OUTPUT_FILE"
  exit 0
fi

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
CN_OUTDIR="$TMP_DIR/res"
mkdir -p "$CN_OUTDIR"
CN_SUBNETS="${SUBNETS[*]}"
CN_BOOTSTRAP="${BOOTSTRAP[*]:-}"
CN_FORWARDERS="${FORWARDERS[*]:-}"
export CN_OUTDIR CN_SUBNETS CN_BOOTSTRAP CN_FORWARDERS CN_USE_AUTH CN_TIMEOUT CN_MAX_NS CN_MAX_CNAME CN_MAX_SUBNET_TRIES

echo "大陆解析: $TOTAL 个域名, 并发 $CN_JOBS, 超时 ${CN_TIMEOUT}s, 子网 ${CN_SUBNETS}" >&2
echo "  权威直连: $([[ "$CN_USE_AUTH" == "1" ]] && echo 开 || echo 关) | ECS 转发器: ${CN_FORWARDERS:-无}" >&2

# 域名级并发：把域名切成 CN_JOBS 个连续分片，一次拉起 CN_JOBS 个常驻 worker。
# 连续分片（而不是轮流分配）能让同一站点的域名落在同一个 worker 里，NS 缓存命中率更高。
# 每个 worker 只写自己的 <序号>.tsv，不存在写冲突。
chunk_idx=0
while IFS= read -r domain; do
  [[ -z "$domain" ]] && continue
  chunk_idx=$((chunk_idx + 1))
  chunk_w=$(( (chunk_idx - 1) * CN_JOBS / TOTAL ))
  (( chunk_w >= CN_JOBS )) && chunk_w=$((CN_JOBS - 1))
  printf '%d\t%s\n' "$chunk_idx" "$domain" >> "$CN_OUTDIR/chunk.$chunk_w"
done < "$DOMAINS_FILE"

pids=()
for (( w = 0; w < CN_JOBS; w++ )); do
  [[ -f "$CN_OUTDIR/chunk.$w" ]] || continue
  bash "$SELF" --worker "$CN_OUTDIR/chunk.$w" 2>/dev/null &
  pids+=($!)
done
for pid in "${pids[@]}"; do
  wait "$pid" 2>/dev/null || true
done

# 按序号合并，保证输出顺序与输入一致（并发完成顺序与输入顺序无关）；
# 个别 worker 异常没产出时补一行空记录，避免整份结果错位
tmp_out="$OUTPUT_FILE.tmp"
: > "$tmp_out"
idx=0
while IFS= read -r domain; do
  [[ -z "$domain" ]] && continue
  idx=$((idx + 1))
  if [[ -f "$CN_OUTDIR/$idx.tsv" ]]; then
    cat "$CN_OUTDIR/$idx.tsv" >> "$tmp_out"
  else
    printf '%s\t-\t-\t-\n' "$domain" >> "$tmp_out"
  fi
done < "$DOMAINS_FILE"
mv "$tmp_out" "$OUTPUT_FILE"

awk -F'\t' '
  { total++; if ($2 != "-") v6++; if ($3 != "-") v4++; if ($2 == "-" && $3 == "-") miss++; if ($4 != "-") src[$4]++ }
  END {
    printf "大陆解析完成: 域名 %d | 命中 IPv6 %d | 命中 IPv4 %d | 未命中 %d\n", total, v6, v4, miss
    for (k in src) printf "  来源 %s: %d\n", k, src[k]
  }
' "$OUTPUT_FILE" >&2
