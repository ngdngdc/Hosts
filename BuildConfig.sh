#!/usr/bin/env bash
#
# BuildConfig.sh
#
# 作用：参考 MergeConfig.sh，读取 Domains.json 与 Domains_Remote.json 中的全部域名，
#       为每个域名生成策略后追加到基础配置的 domain_policies，输出 config_ngdngdc.json。
#       Domains.json 的域名在前，Domains_Remote.json 的域名在后。
#
#       策略形如：
#         "example.com": {"mode": "tls-rf", "dns_mode": "prefer_ipv6", "host": "240e:97c::1"}
#       host 取 hosts_520_Clov 中该域名的「第一条记录」。BuildHosts.sh 已把记录按
#         大陆 IPv6 → 大陆 IPv4 → 国际 IPv6 → 国际 IPv4
#       排好序并去掉重复地址，所以首条记录天然满足「优先大陆 CDN、其次 IPv6」。
#       dns_mode 与 host 的地址族保持一致（IPv6 → prefer_ipv6，IPv4 → prefer_ipv4）。
#       域名在 hosts 中查不到记录时（解析失败）只写 mode 与 dns_mode，不写 host，
#       避免把不可用的地址钉死。
#
#       ⚠ 因此本脚本必须在 BuildHosts.sh 之后执行，否则读到的是上一轮的 hosts。
#
# 用法： ./BuildConfig.sh [Domains.json] [Domains_Remote.json] [基础配置] [输出文件] [hosts文件]
#
# 环境变量（可选）：
#   OVERRIDE_EXISTING=1  覆盖基础配置中已有的同名域名策略（默认保留上游精调规则）
#   HOSTS_FILE=hosts_520_Clov   指定 hosts 文件（等价于第五个参数）
#
set -euo pipefail

LOCAL_DOMAINS_FILE="${1:-Domains.json}"
REMOTE_DOMAINS_FILE="${2:-Domains_Remote.json}"
CONFIG_FILE="${3:-config_default.json}"
OUTPUT_FILE="${4:-config_ngdngdc.json}"
HOSTS_FILE="${5:-${HOSTS_FILE:-hosts_520_Clov}}"

# 输出目录预检：目录不存在时提前给出明确错误，避免重定向失败被静默吞掉
_out_dir="$(dirname "$OUTPUT_FILE")"
if [[ ! -d "$_out_dir" ]]; then
  echo "错误: 输出目录不存在: $_out_dir" >&2
  exit 1
fi
OVERRIDE_EXISTING="${OVERRIDE_EXISTING:-0}"

CONFIG_URL="${CONFIG_URL:-https://raw.githubusercontent.com/SniShaper/lumine-for-android/refs/heads/main/android/app/src/main/assets/config_default.json}"

# ---------------------------------------------------------------- 环境自检
if [[ -z "${BASH_VERSINFO:-}" || "${BASH_VERSINFO:-0}" -lt 4 ]]; then
  echo "错误: 需要 bash 4.0 及以上版本（当前: ${BASH_VERSION:-未知}），请用 bash 而非 sh 执行" >&2
  exit 1
fi

missing=()
for bin in jq awk sed mktemp; do
  command -v "$bin" >/dev/null 2>&1 || missing+=("$bin")
done
if (( ${#missing[@]} > 0 )); then
  echo "错误: 缺少依赖: ${missing[*]}" >&2
  exit 1
fi

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

# ---------------------------------------------------------------- 准备基础配置
BASE_CONFIG="$TMP_DIR/config_base.json"
if [[ -f "$CONFIG_FILE" ]]; then
  cp "$CONFIG_FILE" "$BASE_CONFIG"
  echo "✓ 使用本地基础配置: $CONFIG_FILE" >&2
else
  echo "本地基础配置不存在，尝试下载: $CONFIG_URL" >&2
  if ! command -v curl >/dev/null 2>&1; then
    echo "错误: 缺少依赖 curl，且本地无 $CONFIG_FILE（无法下载基础配置）" >&2
    exit 1
  fi
  # curl 通用选项：--retry-all-errors 需 curl 7.71+，老版本上自动降级为普通重试
  CURL_OPTS=(-fsSL --retry 3 --retry-delay 2 --max-time 30)
  if curl --help all 2>/dev/null | grep -q 'retry-all-errors'; then
    CURL_OPTS+=(--retry-all-errors)
  fi
  # 先尝试 GH_PROXY 镜像（若设置），失败自动回退直连
  urls=()
  if [[ -n "${GH_PROXY:-}" ]]; then
    urls+=("${GH_PROXY%/}/${CONFIG_URL}")
  fi
  urls+=("$CONFIG_URL")
  downloaded=0
  for u in "${urls[@]}"; do
    if curl "${CURL_OPTS[@]}" "$u" -o "$BASE_CONFIG" && [[ -s "$BASE_CONFIG" ]]; then
      echo "✓ 已下载基础配置: $u" >&2
      downloaded=1
      break
    fi
  done
  if (( downloaded == 0 )); then
    echo "错误: 基础配置下载失败: $CONFIG_URL" >&2
    exit 1
  fi
fi

if ! jq empty "$BASE_CONFIG" 2>/dev/null; then
  echo "错误: 基础配置不是有效 JSON: $CONFIG_FILE" >&2
  exit 1
fi
if [[ "$(jq 'has("domain_policies")' "$BASE_CONFIG")" != "true" ]]; then
  echo "错误: 基础配置中缺少 domain_policies 字段" >&2
  exit 1
fi

# ---------------------------------------------------------------- 读取 hosts 首条记录
# hosts 每行形如 "<地址> <域名>"；同一域名的首条记录就是优先级最高的一条。
# 只用首条，不再自己判断「大陆 / 国际」：排序规则集中在 BuildHosts.sh 一处，
# 这里不重复实现，避免两处规则不一致。
declare -A host_of=()
if [[ -f "$HOSTS_FILE" ]]; then
  while read -r ip name _rest; do
    [[ -z "${ip:-}" || -z "${name:-}" ]] && continue
    [[ "$ip" == \#* ]] && continue
    [[ -n "${host_of[$name]+x}" ]] && continue
    host_of["$name"]="$ip"
  done < "$HOSTS_FILE"
  echo "✓ 已读取 hosts: $HOSTS_FILE (${#host_of[@]} 个域名有地址)" >&2
else
  echo "警告: 找不到 hosts 文件 $HOSTS_FILE，本次不写 host 字段（请先运行 BuildHosts.sh）" >&2
fi

# ---------------------------------------------------------------- 收集域名
# 从分组文件按文件顺序 → 分组顺序 → 数组顺序展开，并去重保留首次出现位置。
collect_domains() {
  local file="$1" label="$2"
  if [[ ! -f "$file" ]]; then
    echo "警告: 找不到域名分组文件，已跳过: $file" >&2
    return 0
  fi
  if ! jq empty < "$file" 2>/dev/null; then
    echo "警告: $file 不是有效 JSON，已跳过" >&2
    return 0
  fi
  # 顶层必须是对象；null / 数组等会让 to_entries 直接报错退出
  if [[ "$(jq -r 'type' < "$file" 2>/dev/null)" != "object" ]]; then
    echo "警告: $file 顶层不是 JSON 对象，已跳过" >&2
    return 0
  fi
  jq -r 'to_entries[] | .value[]' < "$file"
  echo "✓ 已载入 $label: $file" >&2
}

DOMAINS="$(
  {
    collect_domains "$LOCAL_DOMAINS_FILE" "本地分组"
    collect_domains "$REMOTE_DOMAINS_FILE" "远程分组"
  } | grep -E '^[A-Za-z0-9]([A-Za-z0-9_-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9_-]*[A-Za-z0-9])?)+$' \
    | awk '!seen[$0]++' || true
)"

if [[ -z "$DOMAINS" ]]; then
  echo "警告: 未提取到任何域名，原样输出基础配置" >&2
  cp "$BASE_CONFIG" "$OUTPUT_FILE"
  exit 0
fi

DOMAIN_COUNT=$(printf '%s\n' "$DOMAINS" | grep -c . || true)
echo "共提取到 $DOMAIN_COUNT 个唯一域名" >&2

# ---------------------------------------------------------------- 合并策略
# 每个域名一行 "域名\t地址"，没有地址的写空（IFS=tab 会把连续 tab 折叠，故用占位符 "-"）
ENTRY_TSV="$TMP_DIR/entries.tsv"
: > "$ENTRY_TSV"
host_hit=0
host_v6=0
host_v4=0
while IFS= read -r domain; do
  [[ -z "$domain" ]] && continue
  ip="${host_of[$domain]:-}"
  if [[ -z "$ip" ]]; then
    printf '%s\t-\n' "$domain" >> "$ENTRY_TSV"
    continue
  fi
  printf '%s\t%s\n' "$domain" "$ip" >> "$ENTRY_TSV"
  host_hit=$((host_hit + 1))
  if [[ "$ip" == *:* ]]; then
    host_v6=$((host_v6 + 1))
  else
    host_v4=$((host_v4 + 1))
  fi
done <<< "$DOMAINS"

NEW_ENTRIES=$(jq -Rn '
  [inputs
   | split("\t") as $p
   | $p[0] as $d
   | ($p[1] // "-") as $h
   | { key: $d,
       value: (if $h == "-" or $h == ""
               then { mode: "tls-rf", dns_mode: "prefer_ipv6" }
               else { mode: "tls-rf",
                      dns_mode: (if ($h | contains(":")) then "prefer_ipv6" else "prefer_ipv4" end),
                      host: $h }
               end) }]
' < "$ENTRY_TSV")

# 走临时文件 + --slurpfile 而不是 --argjson：域名上千条时策略 JSON 会有几十 KB，
# 作为命令行参数会撞上 Windows 的 32767 字符上限（被截断后 jq 报 invalid JSON）。
# --slurpfile 读的是文件，不受命令行长度限制。
printf '%s\n' "$NEW_ENTRIES" > "$TMP_DIR/entries.json"

OLD_COUNT=$(jq '.domain_policies | length' "$BASE_CONFIG")

jq --slurpfile new "$TMP_DIR/entries.json" --arg override "$OVERRIDE_EXISTING" '
  .domain_policies = (
    reduce ($new[0][]) as $e (.domain_policies;
      if ($override == "1" or (has($e.key) | not))
      then .[$e.key] = $e.value
      else .
      end
    )
  )
' "$BASE_CONFIG" > "$OUTPUT_FILE"

if ! jq empty "$OUTPUT_FILE" 2>/dev/null; then
  echo "错误: 生成的配置文件不是有效 JSON" >&2
  exit 1
fi

NEW_COUNT=$(jq '.domain_policies | length' "$OUTPUT_FILE")
ADDED=$((NEW_COUNT - OLD_COUNT))
SKIPPED=$((DOMAIN_COUNT - ADDED))

# ---------------------------------------------------------------- 陈旧性检查
# host 全部取自 hosts 文件，所以内容本身不会自相矛盾；真正要防的是「在
# BuildHosts.sh 之前跑本脚本」——那会用上一轮的 hosts 生成配置。
# 远程域名文件是本流程里最先被写出的，若 hosts 比它还旧，多半就是顺序错了。
if [[ -f "$HOSTS_FILE" && -f "$REMOTE_DOMAINS_FILE" && "$HOSTS_FILE" -ot "$REMOTE_DOMAINS_FILE" ]]; then
  echo "警告: $HOSTS_FILE 比 $REMOTE_DOMAINS_FILE 还旧，可能没有先运行 BuildHosts.sh（host 取自上一轮结果）" >&2
fi

echo "----------------------------------------" >&2
echo "合并完成: $OUTPUT_FILE" >&2
echo "domain_policies: $OLD_COUNT → $NEW_COUNT (新增 $ADDED, 保留已有策略 $SKIPPED)" >&2
echo "host 字段: $host_hit 个域名 (IPv6 $host_v6 / IPv4 $host_v4), 其余仅 mode+dns_mode" >&2
if (( host_hit == 0 )); then
  echo "警告: 没有任何域名取到 host，请确认 $HOSTS_FILE 已由 BuildHosts.sh 生成" >&2
fi
