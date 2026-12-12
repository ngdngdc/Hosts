#!/usr/bin/env bash
#
# BuildHosts.sh
#
# 作用：读取 Domains.json 与 Domains_Remote.json 两个分组域名文件，生成 hosts_520_Clov。
#       Domains.json 的分组在前，Domains_Remote.json 的分组在后。
#
#       每个域名按「大陆优先、IPv6 优先」输出最多 4 条记录：
#           大陆 IPv6  <domain>
#           大陆 IPv4  <domain>
#           国际 IPv6  <domain>
#           国际 IPv4  <domain>
#       大陆记录由 ResolveChinaIPs.sh 通过 ECS 伪造大陆子网解析得到（境外 runner 也能
#       拿到大陆 CDN 节点），国际记录走系统解析器。与前面记录完全相同的地址会跳过，
#       因此「每个域名的第一条记录」永远是优先级最高的一条。任一记录查不到就不写，
#       不会在 hosts 里留下空记录。
#
# 用法： ./BuildHosts.sh [Domains.json] [Domains_Remote.json] [输出文件]
#
# 环境变量（可选）：
#   JOBS=8               国际记录并发解析进程数（1 = 串行）
#   SKIP_DUPLICATE=1     重复域名只保留首次出现位置（默认开启，设为 0 关闭）
#   CN_RESOLVE=1         是否解析大陆 CDN 记录（0 = 只生成国际记录）
#   CN_CONFIG=ChinaResolve.json   大陆解析配置（子网 / ECS 转发器 / 并发等）
#
# 并发说明：大陆记录、国际记录两阶段各自并发，但**顺序执行**（不重叠），因此任意时刻
#           只有一层进程池在跑，峰值进程数 ≈ 该阶段并发数 + 其 dig 子进程；两阶段都按
#           分组顺序输出，并发不会让结果乱序。
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOCAL_DOMAINS_FILE="${1:-Domains.json}"
REMOTE_DOMAINS_FILE="${2:-Domains_Remote.json}"
OUTPUT_FILE="${3:-hosts_520_Clov}"

# 输出目录预检：目录不存在时提前给出明确错误，避免重定向失败被静默吞掉
_out_dir="$(dirname "$OUTPUT_FILE")"
if [[ ! -d "$_out_dir" ]]; then
  echo "错误: 输出目录不存在: $_out_dir" >&2
  exit 1
fi
JOBS="${JOBS:-8}"
SKIP_DUPLICATE="${SKIP_DUPLICATE:-1}"
CN_RESOLVE="${CN_RESOLVE:-1}"
CN_CONFIG="${CN_CONFIG:-ChinaResolve.json}"

# JOBS 必须是正整数：非法值（含 abc 这类会让 set -u 报 unbound variable 的字符串）
# 一律回退为默认并发度，避免脚本在 CI 里因环境变量写错而崩掉。
if ! [[ "$JOBS" =~ ^[1-9][0-9]*$ ]]; then
  echo "警告: JOBS='$JOBS' 不是正整数，回退为 8" >&2
  JOBS=8
fi
if ! [[ "$SKIP_DUPLICATE" =~ ^[01]$ ]]; then
  echo "警告: SKIP_DUPLICATE='$SKIP_DUPLICATE' 只能是 0 或 1，回退为 1" >&2
  SKIP_DUPLICATE=1
fi
if ! [[ "$CN_RESOLVE" =~ ^[01]$ ]]; then
  echo "警告: CN_RESOLVE='$CN_RESOLVE' 只能是 0 或 1，回退为 1" >&2
  CN_RESOLVE=1
fi

# ---------------------------------------------------------------- 环境自检
if [[ -z "${BASH_VERSINFO:-}" || "${BASH_VERSINFO:-0}" -lt 4 ]]; then
  echo "错误: 需要 bash 4.0 及以上版本（当前: ${BASH_VERSION:-未知}），请用 bash 而非 sh 执行" >&2
  exit 1
fi

missing=()
for bin in jq awk grep sed mktemp; do
  command -v "$bin" >/dev/null 2>&1 || missing+=("$bin")
done
if (( ${#missing[@]} > 0 )); then
  echo "错误: 缺少依赖: ${missing[*]}" >&2
  exit 1
fi

# ---------------------------------------------------------------- DNS 解析器
# 优先使用 dig（与 GetIP.sh 一致）；若系统无 dig（如精简版 Linux 容器）则回退 python3。
if command -v dig >/dev/null 2>&1; then
  RESOLVER="dig"
elif command -v python3 >/dev/null 2>&1; then
  RESOLVER="python3"
  echo "警告: 系统无 dig，回退使用 python3 解析（建议安装 dnsutils）" >&2
else
  echo "错误: 缺少 DNS 解析工具，需要 dig 或 python3" >&2
  exit 1
fi
echo "DNS 解析器: $RESOLVER" >&2

# ---------------------------------------------------------------- 读入分组清单
# plan.tsv 每行： "#\t组名" 或 "D\t域名"，顺序即最终 hosts 的顺序。
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
PLAN="$TMP_DIR/plan.tsv"
: > "$PLAN"

append_plan() {
  local file="$1" label="$2" chunk
  if [[ ! -f "$file" ]]; then
    echo "警告: 找不到域名分组文件，已跳过: $file" >&2
    return 0
  fi
  # 所有 jq 读文件统一走 stdin 重定向：文件名由 shell 解析，避免 Git Bash + MSYS2
  # 环境下 jq 对 /tmp、盘符路径的解析差异。
  if ! jq empty < "$file" 2>/dev/null; then
    echo "警告: $file 不是有效 JSON，已跳过" >&2
    return 0
  fi
  # 顶层必须是对象；null / 数组等会让 to_entries 直接报错退出
  if [[ "$(jq -r 'type' < "$file" 2>/dev/null)" != "object" ]]; then
    echo "警告: $file 顶层不是 JSON 对象，已跳过" >&2
    return 0
  fi
  # 先取回内容再用 bash 内建追加：部分环境（Git Bash + MSYS2 jq）里
  # "jq ... >> file" 会从文件头覆盖写，直接追加会毁掉已收集的清单。
  chunk="$(jq -r 'to_entries[] | ("#\t" + .key), (.value[] | "D\t" + .)' < "$file")"
  if [[ -n "$chunk" ]]; then
    printf '%s\n' "$chunk" >> "$PLAN"
  fi
  echo "✓ 已载入 $label: $file ($(jq '[.[] | length] | add' < "$file") 个域名, $(jq 'length' < "$file") 个分组)" >&2
}

append_plan "$LOCAL_DOMAINS_FILE" "本地分组"
append_plan "$REMOTE_DOMAINS_FILE" "远程分组"

if [[ ! -s "$PLAN" ]]; then
  echo "错误: 未从任何域名分组文件中读到内容" >&2
  exit 1
fi

# ---------------------------------------------------------------- 并发解析
# 先对域名去重，避免同一域名重复发起解析。
# 结果文件以「序号」而非「域名」命名：域名最长可达 253 字符，加上后缀会突破
# ext4/overlayfs 的 255 字节文件名上限，导致长域名静默解析失败。
mkdir -p "$TMP_DIR/res"
# 过滤掉空域名与非域名格式的条目（JSON 里的 "" / null / 非法值），
# 再去重。空域名若进入队列会浪费一次解析，还会让统计数字偏离真实值。
awk -F'\t' '$1 == "D" && $2 != "" { print $2 }' "$PLAN" \
  | grep -E '^[A-Za-z0-9]([A-Za-z0-9_-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9_-]*[A-Za-z0-9])?)+$' \
  | awk '!seen[$0]++' > "$TMP_DIR/domains.txt"
TOTAL_DOMAIN=$(grep -c . "$TMP_DIR/domains.txt" || true)
echo "待解析唯一域名: $TOTAL_DOMAIN 个 (国际并发 $JOBS)" >&2

cat > "$TMP_DIR/resolve_one.sh" <<'EOS'
#!/usr/bin/env bash
# $1 = 分片文件（每行 "序号<TAB>域名"），$2 = 结果目录；产出 <序号>.v6 与 <序号>.v4
#
# 一个 worker 常驻处理一整片域名：进程数恒等于并发数，不会因为域名多就反复创建/销毁
# 进程。全程只用 bash 内建 + 两次 dig（dig 直接写文件），不用 dig | grep | head 这类
# 管道——每根管道都是一个 fork，域名一多进程数就爆。
set -uo pipefail
chunk="$1"
outdir="$2"
PICKED=""

# 地址有效性过滤：环回 / 私有 / 链路本地 / 组播 / 保留段一律丢弃。
# 劫持与污染会返回 127.0.0.1、::ffff:x.x.x.x 这类地址，写进 hosts 只会让域名彻底不可用。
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
  head="${ip%%:*}"
  if [[ "$head" == "2001" ]]; then
    rest="${ip#*:}"
    second="${rest%%:*}"
    [[ -z "${second//0/}" ]] && return 1
  fi
  return 0
}

# $1=文件 $2=4|6；首个可用地址写入 PICKED
pick_addr() {
  local file="$1" fam="$2" line
  PICKED=""
  [[ -f "$file" ]] || return 1
  while IFS= read -r line; do
    line="${line%$'\r'}"
    [[ -z "$line" ]] && continue
    if [[ "$fam" == "4" ]]; then
      is_usable_ip4 "$line" && { PICKED="$line"; return 0; }
    else
      is_usable_ip6 "$line" && { PICKED="$line"; return 0; }
    fi
  done < "$file"
  return 1
}

# 注意 dig 的记录类型用 -t 显式指定：写成 "dig AAAA name" 时，若域名本身
# 与类型关键字相似会被误判，-t 形式在 BIND 9.16/9.18/9.20 上均无歧义。
HAS_DIG=0
command -v dig >/dev/null 2>&1 && HAS_DIG=1

while IFS=$'\t' read -r idx domain; do
  [[ -z "${domain:-}" ]] && continue
  raw6="$outdir/$idx.raw6"
  raw4="$outdir/$idx.raw4"

  if (( HAS_DIG == 1 )); then
    dig +short +time=3 +tries=2 -t AAAA "$domain" > "$raw6" 2>/dev/null
    dig +short +time=3 +tries=2 -t A "$domain" > "$raw4" 2>/dev/null
  else
    python3 - "$domain" "$raw6" "$raw4" <<'PYEOF' 2>/dev/null || true
import socket, sys
domain, path6, path4 = sys.argv[1], sys.argv[2], sys.argv[3]
for family, path in ((socket.AF_INET6, path6), (socket.AF_INET, path4)):
    values = []
    try:
        for info in socket.getaddrinfo(domain, None, family):
            values.append(info[4][0])
    except Exception:
        pass
    with open(path, "w") as fh:
        fh.write("\n".join(values) + ("\n" if values else ""))
PYEOF
  fi

  v6=""
  v4=""
  pick_addr "$raw6" 6 && v6="$PICKED"
  pick_addr "$raw4" 4 && v4="$PICKED"
  rm -f "$raw6" "$raw4"

  if [[ -n "$v6" ]]; then printf '%s\n' "$v6" > "$outdir/$idx.v6"; else : > "$outdir/$idx.v6"; fi
  if [[ -n "$v4" ]]; then printf '%s\n' "$v4" > "$outdir/$idx.v4"; else : > "$outdir/$idx.v4"; fi
done < "$chunk"
EOS
chmod +x "$TMP_DIR/resolve_one.sh"

# 域名 -> 序号 映射，供生成阶段回查
declare -A idx_of=()
while IFS=$'\t' read -r idx domain; do
  if [[ -n "${idx:-}" && -n "${domain:-}" ]]; then
    idx_of["$domain"]="$idx"
  fi
done < <(awk '{ print NR "\t" $0 }' "$TMP_DIR/domains.txt")

# ---------------------------------------------------------------- 大陆 CDN 记录
# 顺序执行，不与国际解析并行：两个进程池同时跑会让峰值进程数翻倍（大陆 12 + 国际 8，
# 外加各自的 dig 子进程），在 4 核 runner 上并不能换来多少加速，反而更容易抖。
# 顺序执行时峰值进程数 ≈ 单个池的并发数。
CN_RESULT="$TMP_DIR/cn.tsv"
declare -A cn_v6_of=()
declare -A cn_v4_of=()
if [[ "$CN_RESOLVE" == "1" ]]; then
  if [[ -f "$SCRIPT_DIR/ResolveChinaIPs.sh" ]]; then
    CN_RC=0
    bash "$SCRIPT_DIR/ResolveChinaIPs.sh" "$TMP_DIR/domains.txt" "$CN_RESULT" "$CN_CONFIG" || CN_RC=$?
    case "$CN_RC" in
      0) ;;
      3) echo "大陆解析已在配置中停用，本次只生成国际记录" >&2 ;;
      4) echo "警告: 缺少 dig，本次只生成国际记录" >&2 ;;
      *) echo "警告: 大陆解析异常退出（码 $CN_RC），本次只生成国际记录" >&2 ;;
    esac
  else
    echo "警告: 找不到 $SCRIPT_DIR/ResolveChinaIPs.sh，本次只生成国际记录" >&2
  fi
else
  echo "大陆解析已按 CN_RESOLVE=0 关闭，本次只生成国际记录" >&2
fi
if [[ -s "$CN_RESULT" ]]; then
  while IFS=$'\t' read -r domain v6 v4 _via; do
    [[ -z "${domain:-}" ]] && continue
    if [[ "$v6" != "-" ]]; then cn_v6_of["$domain"]="$v6"; fi
    if [[ "$v4" != "-" ]]; then cn_v4_of["$domain"]="$v4"; fi
  done < "$CN_RESULT"
fi

# ---------------------------------------------------------------- 国际记录（并发）
# 与国际解析同样的策略：域名切成 JOBS 个连续分片，一次拉起 JOBS 个常驻 worker，
# 进程数恒定，不随域名数量抖动。
run_pool() {
  local jobs="$1" w
  local -a pids=()
  rm -f "$TMP_DIR"/intl_chunk.*
  local i=0 cw
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    i=$((i + 1))
    cw=$(( (i - 1) * jobs / TOTAL_DOMAIN ))
    (( cw >= jobs )) && cw=$((jobs - 1))
    printf '%d\t%s\n' "$i" "$line" >> "$TMP_DIR/intl_chunk.$cw"
  done < "$TMP_DIR/domains.txt"
  for (( w = 0; w < jobs; w++ )); do
    [[ -f "$TMP_DIR/intl_chunk.$w" ]] || continue
    bash "$TMP_DIR/resolve_one.sh" "$TMP_DIR/intl_chunk.$w" "$TMP_DIR/res" >/dev/null 2>&1 &
    pids+=($!)
  done
  for w in "${pids[@]}"; do
    wait "$w" 2>/dev/null || true
  done
}

run_pool "$JOBS"

# ---------------------------------------------------------------- 生成 hosts
{
  echo "# Auto-generated hosts file"
  echo "# Generated by BuildHosts.sh on $(date)"
  echo "# Source(local): $LOCAL_DOMAINS_FILE"
  echo "# Source(remote): $REMOTE_DOMAINS_FILE"
  echo "# 每个域名的记录按优先级排列：大陆 IPv6 → 大陆 IPv4 → 国际 IPv6 → 国际 IPv4"
  echo "# 大陆记录经 ECS 伪造大陆子网解析（境外 runner 亦可得大陆 CDN 节点），查不到则跳过"
  echo "# 完全重复的地址只保留优先级最高的一条，因此「首条记录」即最优选择"
  echo ""
} > "$OUTPUT_FILE"

declare -A seen_domain=()
stat_cn6=0
stat_cn4=0
stat_v6=0
stat_v4=0
stat_fail=0
stat_dup=0
stat_cn_domain=0
first_group=1

while IFS=$'\t' read -r kind value; do
  [[ -z "${kind:-}" ]] && continue
  if [[ "$kind" == "#" ]]; then
    if (( first_group == 0 )); then
      echo "" >> "$OUTPUT_FILE"
    fi
    first_group=0
    echo "# ===== $value =====" >> "$OUTPUT_FILE"
    echo "分组: $value" >&2
    continue
  fi

  domain="$value"
  # 空域名不能作关联数组下标（bash 会报 bad array subscript 并中断），直接跳过
  if [[ -z "$domain" ]]; then
    stat_dup=$((stat_dup + 1))
    echo "  · 跳过空域名条目" >&2
    continue
  fi
  if (( SKIP_DUPLICATE == 1 )) && [[ -n "${seen_domain[$domain]+x}" ]]; then
    stat_dup=$((stat_dup + 1))
    echo "  · 跳过重复域名: $domain" >&2
    continue
  fi
  seen_domain["$domain"]=1

  # 用 bash 内建读取，避免每条记录额外 fork 一次 cat
  idx="${idx_of[$domain]:-}"
  ipv6=""
  ipv4=""
  if [[ -n "$idx" && -f "$TMP_DIR/res/$idx.v6" ]]; then ipv6="$(<"$TMP_DIR/res/$idx.v6")"; fi
  if [[ -n "$idx" && -f "$TMP_DIR/res/$idx.v4" ]]; then ipv4="$(<"$TMP_DIR/res/$idx.v4")"; fi
  cn6="${cn_v6_of[$domain]:-}"
  cn4="${cn_v4_of[$domain]:-}"

  # 按优先级写入，地址完全相同则跳过（大陆与国际解析结果一致时不会写两遍）
  emitted=""
  cn_hit=0
  for pair in "cn6:$cn6" "cn4:$cn4" "v6:$ipv6" "v4:$ipv4"; do
    tag="${pair%%:*}"
    cand="${pair#*:}"
    [[ -z "$cand" ]] && continue
    case " $emitted " in
      *" $cand "*) continue ;;
    esac
    emitted+=" $cand"
    echo "$cand $domain" >> "$OUTPUT_FILE"
    case "$tag" in
      cn6) stat_cn6=$((stat_cn6 + 1)); cn_hit=1 ;;
      cn4) stat_cn4=$((stat_cn4 + 1)); cn_hit=1 ;;
      v6) stat_v6=$((stat_v6 + 1)) ;;
      v4) stat_v4=$((stat_v4 + 1)) ;;
    esac
  done
  if (( cn_hit == 1 )); then stat_cn_domain=$((stat_cn_domain + 1)); fi

  if [[ -z "$cn6" && -z "$cn4" && -z "$ipv6" && -z "$ipv4" ]]; then
    stat_fail=$((stat_fail + 1))
    echo "  警告: 解析失败 $domain (大陆与国际、IPv6 与 IPv4 均无结果)" >&2
  fi
done < "$PLAN"

echo "" >> "$OUTPUT_FILE"

echo "----------------------------------------" >&2
echo "生成完成: $OUTPUT_FILE" >&2
echo "域名: 唯一 $TOTAL_DOMAIN 个 | 大陆命中 $stat_cn_domain 个域名 (v6 $stat_cn6 / v4 $stat_cn4)" >&2
echo "记录: 国际 IPv6 $stat_v6 | 国际 IPv4 $stat_v4 | 完全无结果 $stat_fail | 重复跳过 $stat_dup" >&2
echo "行数: $(wc -l < "$OUTPUT_FILE" | tr -d ' ') | 大小: $(wc -c < "$OUTPUT_FILE" | tr -d ' ') bytes" >&2
