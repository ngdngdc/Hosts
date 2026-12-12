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
#       大陆记录由 ResolveChinaIPs.sh 解析（ECS 伪造大陆子网，境外 runner 也能拿到大陆
#       CDN 节点），国际记录由 ResolveIntlIPs.sh 解析（系统解析器）。与前面记录完全相同的
#       地址会跳过，因此「每个域名的第一条记录」永远是优先级最高的一条。任一记录查不到
#       就不写，不会在 hosts 里留下空记录。
#
# 用法： ./BuildHosts.sh [Domains.json] [Domains_Remote.json] [输出文件]
#
# 环境变量（可选）：
#   JOBS=8               国际记录并发数（1 = 串行）
#   SKIP_DUPLICATE=1     重复域名只保留首次出现位置（默认开启，设为 0 关闭）
#   CN_RESOLVE=1         是否解析大陆 CDN 记录（0 = 只生成国际记录）
#   CN_CONFIG=ChinaResolve.json   大陆解析配置（子网 / ECS 转发器 / 并发等）
#
# 执行流程（本地与 Actions 完全一致：没有临时目录、没有动态生成的脚本）：
#   1. 汇总分组清单   → .build/hosts/plan.tsv
#   2. 去重域名清单   → .build/hosts/domains.txt
#   3. 国际记录       → .build/hosts/intl.tsv   （调用 ResolveIntlIPs.sh）
#   4. 大陆记录       → .build/hosts/cn.tsv     （调用 ResolveChinaIPs.sh）
#   5. 合并输出       → 第三个参数指定的文件（默认 hosts_520_Clov）
#   .build/ 是固定路径且被 .gitignore 忽略，出问题时可以直接翻看中间产物。
#   两阶段顺序执行，任意时刻只有一层进程池在跑，峰值进程数 ≈ 该阶段并发数。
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
for bin in jq awk grep sed; do
  command -v "$bin" >/dev/null 2>&1 || missing+=("$bin")
done
if (( ${#missing[@]} > 0 )); then
  echo "错误: 缺少依赖: ${missing[*]}" >&2
  exit 1
fi

for script in ResolveIntlIPs.sh ResolveChinaIPs.sh; do
  if [[ ! -f "$SCRIPT_DIR/$script" ]]; then
    echo "错误: 找不到 $SCRIPT_DIR/$script" >&2
    exit 1
  fi
done

# ---------------------------------------------------------------- 工作目录
# 固定路径，不用 mktemp：本地与 Actions 走同一条路径，出错时中间产物就在手边。
BUILD_DIR="$SCRIPT_DIR/.build/hosts"
rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR"
PLAN="$BUILD_DIR/plan.tsv"
DOMAINS_FILE="$BUILD_DIR/domains.txt"
INTL_TSV="$BUILD_DIR/intl.tsv"
CN_TSV="$BUILD_DIR/cn.tsv"

# ---------------------------------------------------------------- 读入分组清单
# plan.tsv 每行： "#\t组名" 或 "D\t域名"，顺序即最终 hosts 的顺序。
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

# ---------------------------------------------------------------- 去重域名清单
# 过滤掉空域名与非域名格式的条目（JSON 里的 "" / null / 非法值），再去重。
awk -F'\t' '$1 == "D" && $2 != "" { print $2 }' "$PLAN" \
  | grep -E '^[A-Za-z0-9]([A-Za-z0-9_-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9_-]*[A-Za-z0-9])?)+$' \
  | awk '!seen[$0]++' > "$DOMAINS_FILE"
TOTAL_DOMAIN=$(grep -c . "$DOMAINS_FILE" || true)
echo "待解析唯一域名: $TOTAL_DOMAIN 个 (国际并发 $JOBS)" >&2

# ---------------------------------------------------------------- 国际记录
bash "$SCRIPT_DIR/ResolveIntlIPs.sh" "$DOMAINS_FILE" "$INTL_TSV" "$JOBS"

# ---------------------------------------------------------------- 大陆记录
if [[ "$CN_RESOLVE" == "1" ]]; then
  CN_RC=0
  bash "$SCRIPT_DIR/ResolveChinaIPs.sh" "$DOMAINS_FILE" "$CN_TSV" "$CN_CONFIG" || CN_RC=$?
  case "$CN_RC" in
    0) ;;
    3) echo "大陆解析已在配置中停用，本次只生成国际记录" >&2 ;;
    4) echo "警告: 缺少 dig，本次只生成国际记录" >&2 ;;
    *) echo "警告: 大陆解析异常退出（码 $CN_RC），本次只生成国际记录" >&2 ;;
  esac
else
  echo "大陆解析已按 CN_RESOLVE=0 关闭，本次只生成国际记录" >&2
fi

# ---------------------------------------------------------------- 载入解析结果
declare -A intl_v6_of=()
declare -A intl_v4_of=()
declare -A cn_v6_of=()
declare -A cn_v4_of=()

# 每行 domain<TAB>v6<TAB>v4<TAB>via；缺失值是 "-"
load_tsv() {
  local file="$1" kind="$2" domain v6 v4 _via
  [[ -s "$file" ]] || return 0
  while IFS=$'\t' read -r domain v6 v4 _via; do
    [[ -z "${domain:-}" ]] && continue
    if [[ "$kind" == "cn" ]]; then
      if [[ "$v6" != "-" ]]; then cn_v6_of["$domain"]="$v6"; fi
      if [[ "$v4" != "-" ]]; then cn_v4_of["$domain"]="$v4"; fi
    else
      if [[ "$v6" != "-" ]]; then intl_v6_of["$domain"]="$v6"; fi
      if [[ "$v4" != "-" ]]; then intl_v4_of["$domain"]="$v4"; fi
    fi
  done < "$file"
}

load_tsv "$INTL_TSV" intl
load_tsv "$CN_TSV" cn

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

  cn6="${cn_v6_of[$domain]:-}"
  cn4="${cn_v4_of[$domain]:-}"
  ipv6="${intl_v6_of[$domain]:-}"
  ipv4="${intl_v4_of[$domain]:-}"

  # 按优先级写入，地址完全相同则跳过（大陆与国际结果一致时不会写两遍）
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
echo "中间产物: $BUILD_DIR" >&2
