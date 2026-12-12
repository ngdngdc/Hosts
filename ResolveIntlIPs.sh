#!/usr/bin/env bash
#
# ResolveIntlIPs.sh
#
# 作用：用系统解析器把域名解析成「国际记录」，供 BuildHosts.sh 生成 hosts 的后半部分。
#
#   与 ResolveChinaIPs.sh 输出同样的 TSV 格式（domain<TAB>v6<TAB>v4<TAB>via），
#   两者都由 BuildHosts.sh 直接调用、读取，没有中间脚本、没有隐藏的解析逻辑。
#
# 用法：
#   ./ResolveIntlIPs.sh [域名清单] [输出文件] [并发数]
#     域名清单  默认 domains.txt，每行一个域名
#     输出文件  默认 intl_ips.tsv
#     并发数    默认 8（1 = 串行）
#
# 输出：TSV，每行 domain<TAB>v6<TAB>v4<TAB>via，缺失值写 "-"；via 固定为 system，
#       表示来自系统解析器。行顺序与输入顺序一致。
#
# 并发：域名切成「并发数」个连续分片，一次拉起同样多的常驻 worker；每个 worker
#       顺序处理自己那片、同一时刻只跑一条 dig，进程数恒等于并发数。
#
# 中间文件：全部放在脚本同级的 .build/intl/ 下（固定路径，本地与 Actions 完全一致，
#       出问题可直接翻看），不使用 mktemp 临时目录。
#
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ---------------------------------------------------------------- worker 入口
# $1 = 分片文件（每行 "序号<TAB>域名"）；结果写 <工作目录>/res/<序号>.tsv
if [[ "${1:-}" == "--worker" ]]; then
  shift
  chunk="$1"
  resdir="$2"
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

  while IFS=$'\t' read -r idx domain; do
    [[ -z "${domain:-}" ]] && continue
    raw6="$resdir/$idx.raw6"
    raw4="$resdir/$idx.raw4"
    # 注意 dig 的记录类型用 -t 显式指定：写成 "dig AAAA name" 时，若域名本身
    # 与类型关键字相似会被误判，-t 形式在 BIND 9.16/9.18/9.20 上均无歧义。
    dig +short +time=3 +tries=2 -t AAAA "$domain" > "$raw6" 2>/dev/null
    dig +short +time=3 +tries=2 -t A "$domain" > "$raw4" 2>/dev/null

    v6=""
    v4=""
    pick_addr "$raw6" 6 && v6="$PICKED"
    pick_addr "$raw4" 4 && v4="$PICKED"
    rm -f "$raw6" "$raw4"
    printf '%s\t%s\t%s\t%s\n' "$domain" "${v6:--}" "${v4:--}" "system" > "$resdir/$idx.tsv"
  done < "$chunk"
  exit 0
fi

# ---------------------------------------------------------------- 主流程
die() { echo "错误: $*" >&2; exit 2; }

DOMAINS_FILE="${1:-domains.txt}"
OUTPUT_FILE="${2:-intl_ips.tsv}"
JOBS="${3:-8}"

[[ -f "$DOMAINS_FILE" ]] || die "找不到域名清单: $DOMAINS_FILE"
[[ "$JOBS" =~ ^[1-9][0-9]*$ ]] || JOBS=8

missing=()
for bin in dig awk; do
  command -v "$bin" >/dev/null 2>&1 || missing+=("$bin")
done
if (( ${#missing[@]} > 0 )); then
  die "缺少依赖: ${missing[*]}（Debian/Ubuntu 装 dnsutils，Alpine 装 bind-tools）"
fi

TOTAL=$(grep -c . "$DOMAINS_FILE" 2>/dev/null || true)
if [[ -z "$TOTAL" || "$TOTAL" -eq 0 ]]; then
  echo "警告: 域名清单为空: $DOMAINS_FILE" >&2
  : > "$OUTPUT_FILE"
  exit 0
fi

# 固定工作目录（不用 mktemp）：路径可预测，出问题能直接翻看中间文件
WORK_DIR="$SCRIPT_DIR/.build/intl"
rm -rf "$WORK_DIR"
mkdir -p "$WORK_DIR/res"

echo "国际解析: $TOTAL 个域名, 并发 $JOBS" >&2

# 域名切成 JOBS 个连续分片；每个分片一个常驻 worker
chunk_idx=0
while IFS= read -r domain; do
  [[ -z "$domain" ]] && continue
  chunk_idx=$((chunk_idx + 1))
  chunk_w=$(( (chunk_idx - 1) * JOBS / TOTAL ))
  (( chunk_w >= JOBS )) && chunk_w=$((JOBS - 1))
  printf '%d\t%s\n' "$chunk_idx" "$domain" >> "$WORK_DIR/chunk.$chunk_w"
done < "$DOMAINS_FILE"

pids=()
for (( w = 0; w < JOBS; w++ )); do
  [[ -f "$WORK_DIR/chunk.$w" ]] || continue
  bash "$SCRIPT_DIR/ResolveIntlIPs.sh" --worker "$WORK_DIR/chunk.$w" "$WORK_DIR/res" 2>/dev/null &
  pids+=($!)
done
for pid in "${pids[@]}"; do
  wait "$pid" 2>/dev/null || true
done

# 按序号合并，保证输出顺序与输入一致（并发完成顺序与输入顺序无关）
tmp_out="$OUTPUT_FILE.tmp"
: > "$tmp_out"
idx=0
while IFS= read -r domain; do
  [[ -z "$domain" ]] && continue
  idx=$((idx + 1))
  if [[ -f "$WORK_DIR/res/$idx.tsv" ]]; then
    cat "$WORK_DIR/res/$idx.tsv" >> "$tmp_out"
  else
    printf '%s\t-\t-\t-\n' "$domain" >> "$tmp_out"
  fi
done < "$DOMAINS_FILE"
mv "$tmp_out" "$OUTPUT_FILE"

awk -F'\t' '
  { total++; if ($2 != "-") v6++; if ($3 != "-") v4++; if ($2 == "-" && $3 == "-") miss++ }
  END { printf "国际解析完成: 域名 %d | 命中 IPv6 %d | 命中 IPv4 %d | 未命中 %d\n", total, v6, v4, miss }
' "$OUTPUT_FILE" >&2
