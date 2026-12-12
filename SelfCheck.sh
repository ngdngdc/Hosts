#!/usr/bin/env bash
#
# SelfCheck.sh
#
# 作用：校验 BuildHosts.sh / BuildConfig.sh 的产物是否自洽，供 CI 的 Self check 步骤调用。
#       把这些判断从 workflow 里挪出来，工作流只保留「跑哪个脚本」，逻辑改动不用碰 YAML。
#
# 校验项：
#   1. 依赖与输入文件齐备；
#   2. Domains_Remote.json / config_ngdngdc.json 是合法 JSON，且远程域名数 > 0；
#   3. hosts 每行都是「地址 域名」两字段（注释与空行除外），即没有残缺记录；
#   4. 同一域名的记录数不超过 4（大陆 v6/v4 + 国际 v6/v4）；
#   5. hosts 中没有完全重复的「地址 域名」行；
#   6. config 中由本流程写入的策略（同时有 host 与 dns_mode）：
#      dns_mode 必须与 host 的地址族一致，且 host 必须是 hosts 中该域名的首条记录。
#
# 用法： ./SelfCheck.sh [hosts文件] [config文件] [Domains.json] [Domains_Remote.json]
#        默认 hosts_520_Clov / config_ngdngdc.json / Domains.json / Domains_Remote.json
#
# 退出码：0 全部通过；1 存在不通过项。
#
set -uo pipefail

HOSTS_FILE="${1:-hosts_520_Clov}"
CONFIG_FILE="${2:-config_ngdngdc.json}"
LOCAL_DOMAINS_FILE="${3:-Domains.json}"
REMOTE_DOMAINS_FILE="${4:-Domains_Remote.json}"

fail=0
pass() { echo "✓ $*"; }
bad() { echo "✗ $*" >&2; fail=$((fail + 1)); }

# ---------------------------------------------------------------- 环境与输入
missing=()
for bin in jq awk grep; do
  command -v "$bin" >/dev/null 2>&1 || missing+=("$bin")
done
if (( ${#missing[@]} > 0 )); then
  echo "错误: 缺少依赖: ${missing[*]}" >&2
  exit 1
fi

for f in "$HOSTS_FILE" "$CONFIG_FILE" "$REMOTE_DOMAINS_FILE"; do
  if [[ ! -f "$f" ]]; then
    echo "错误: 找不到文件: $f" >&2
    exit 1
  fi
done
[[ -f "$LOCAL_DOMAINS_FILE" ]] || echo "警告: 找不到 $LOCAL_DOMAINS_FILE，跳过其统计" >&2

# ---------------------------------------------------------------- JSON 合法性
for f in "$REMOTE_DOMAINS_FILE" "$CONFIG_FILE"; do
  if jq empty < "$f" 2>/dev/null; then
    pass "$f 是合法 JSON"
  else
    bad "$f 不是合法 JSON"
  fi
done
if (( fail > 0 )); then
  echo "存在不通过项，终止后续校验" >&2
  exit 1
fi

REMOTE_COUNT=$(jq '[.[] | length] | add // 0' < "$REMOTE_DOMAINS_FILE")
if (( REMOTE_COUNT > 0 )); then
  pass "远程域名: $REMOTE_COUNT 个"
else
  bad "Domains_Remote.json 中没有任何域名（远程源可能全部失败）"
fi

# ---------------------------------------------------------------- hosts 结构
HOSTS_LINES=$(wc -l < "$HOSTS_FILE" | tr -d ' ')
RECORD_COUNT=$(awk 'NF == 2 && $1 !~ /^#/ { n++ } END { print n + 0 }' "$HOSTS_FILE")
echo "hosts: $HOSTS_FILE ($HOSTS_LINES 行, $RECORD_COUNT 条记录)"

# 每行必须正好两个字段：只有地址没有域名 / 只有域名没有地址都算残缺
malformed=$(awk 'NF != 2 && $0 !~ /^#/ && NF != 0 { n++ } END { print n + 0 }' "$HOSTS_FILE")
if (( malformed == 0 )); then
  pass "hosts 记录格式正常（无残缺行）"
else
  bad "hosts 存在 $malformed 行格式异常"
  awk 'NF != 2 && $0 !~ /^#/ && NF != 0 { print "  " $0 }' "$HOSTS_FILE" | head -5 >&2
fi

# 单域名记录数上限：大陆 v6/v4 + 国际 v6/v4
over=$(awk 'NF == 2 && $1 !~ /^#/ { c[$2]++ } END { for (d in c) if (c[d] > 4) n++; print n + 0 }' "$HOSTS_FILE")
if (( over == 0 )); then
  pass "每个域名的记录数不超过 4 条"
else
  bad "有 $over 个域名的记录数超过 4 条"
  awk 'NF == 2 && $1 !~ /^#/ { c[$2]++ } END { for (d in c) if (c[d] > 4) print "  " d " -> " c[d] }' "$HOSTS_FILE" | head -5 >&2
fi

# 完全重复的记录：BuildHosts 会去掉同一域名下的重复地址，出现即说明去重逻辑有问题
dup=$(awk 'NF == 2 && $1 !~ /^#/ { if (seen[$0]++) n++ } END { print n + 0 }' "$HOSTS_FILE")
if (( dup == 0 )); then
  pass "hosts 无完全重复的记录"
else
  bad "hosts 有 $dup 行完全重复"
fi

# ---------------------------------------------------------------- config 策略
POLICY_COUNT=$(jq '.domain_policies | length' < "$CONFIG_FILE")
echo "config: $CONFIG_FILE ($POLICY_COUNT 条 domain_policies)"

# 只校验本流程写入的条目：同时带 host 与 dns_mode。
# 上游基础配置自带的 host 没有 dns_mode（值可能是域名而非 IP），不在此列。
HOST_POLICIES=$(jq '[.domain_policies[] | select(has("host") and (.dns_mode != null))] | length' < "$CONFIG_FILE")
echo "其中带 host 的策略: $HOST_POLICIES 条"

# hosts 里有记录、config 却一条 host 都没有：说明 BuildConfig 没读到 hosts（顺序错了或文件是旧的）
if (( RECORD_COUNT > 0 && HOST_POLICIES == 0 )); then
  bad "hosts 有 $RECORD_COUNT 条记录，但 config 中没有任何带 host 的策略（BuildConfig 可能没读到 hosts）"
fi

mismatch=$(jq -r '
  [ .domain_policies | to_entries[]
    | select(.value.host and (.value.dns_mode != null))
    | select(if (.value.host | contains(":"))
             then .value.dns_mode != "prefer_ipv6"
             else .value.dns_mode != "prefer_ipv4"
             end)
  ] | length' < "$CONFIG_FILE")
if (( mismatch == 0 )); then
  pass "dns_mode 与 host 地址族一致"
else
  bad "有 $mismatch 条策略的 dns_mode 与 host 地址族不一致"
fi

# host 必须等于 hosts 中该域名的首条记录：首条即「大陆优先、IPv6 优先」的那条
declare -A first_ip=()
while read -r ip name _rest; do
  if [[ -z "${ip:-}" || -z "${name:-}" ]]; then continue; fi
  if [[ "$ip" == \#* ]]; then continue; fi
  if [[ -n "${first_ip[$name]+x}" ]]; then continue; fi
  first_ip["$name"]="$ip"
done < "$HOSTS_FILE"

host_bad=0
while IFS=$'\t' read -r domain host; do
  if [[ -z "${domain:-}" || -z "${host:-}" ]]; then continue; fi
  if [[ "${first_ip[$domain]:-}" != "$host" ]]; then
    if (( host_bad < 5 )); then
      echo "  $domain: config host=$host, hosts 首条=${first_ip[$domain]:-无}" >&2
    fi
    host_bad=$((host_bad + 1))
  fi
done < <(jq -r '.domain_policies | to_entries[]
               | select(.value.host and (.value.dns_mode != null))
               | "\(.key)\t\(.value.host)"' < "$CONFIG_FILE")

if (( host_bad == 0 )); then
  pass "config 的 host 与 hosts 首条记录一致"
else
  bad "有 $host_bad 条策略的 host 不是 hosts 中的首条记录"
fi

# ---------------------------------------------------------------- 汇总
echo "----------------------------------------"
if (( fail == 0 )); then
  echo "自检通过"
  exit 0
fi
echo "自检失败: $fail 项不通过" >&2
exit 1
