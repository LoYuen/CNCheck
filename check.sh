#!/usr/bin/env bash
# cn-check.sh - Google / Meta 送中秒测
#
# 判断当前出口 IP 有没有被 Google、Meta 判成中国大陆（CN）。
# 每个平台同时测两条通道，并行发出，几秒出结果：
#   本地通道：走系统 DNS。机器上装了 DNS 解锁时，看到的是解锁出口的地区。
#   直连通道：用 DoH 解析后直连，绕过本地 DNS，看到的是本机 IP 的真实判定。
# 两条不一致时以直连为准，并提示本地 DNS 可能有解锁/改写。
#
# 探针：
#   Google  https://www.youtube.com/premium 页面的 contentRegion
#   Meta    https://www.instagram.com/ 首屏 PolarisSiteData.country_code
#           https://www.meta.com/legal/ 地理重定向的地区码（交叉验证）
# 请求头固定 en-US：Accept-Language 带 zh 时 meta.com 会直接跳 /cn/，
# 那是语言偏好不是 IP 判定，必须排除。
#
# 依赖：bash、curl（直连通道需要 curl 支持 --doh-url，不支持时自动跳过）。
# 默认忽略环境变量里的代理；要测代理出口用 --proxy 指定。

set -uo pipefail

VERSION="1.1.2"
UA="Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"
BODY_CAP=393216          # 页面只读前 384KB，判定字段都在这个范围内
TIMEOUT=6
CONNECT_TIMEOUT=3
FAMILY=""                # 空=自动，4，6
PROXY=""
JSON=0
LOCAL_ONLY=0
FULL_IP=0
case "${LANG:-}" in en*) LANG_MODE="en" ;; *) LANG_MODE="zh" ;; esac
TMPD=""
START_TS=""

t() { if [ "$LANG_MODE" = "en" ]; then printf '%s' "$2"; else printf '%s' "$1"; fi; }

# zh-CN / zh_CN / en-US 这类写法都认，归一成 zh / en；认不出原样返回
normalize_lang() {
  case "$(printf '%s' "$1" | tr 'A-Z' 'a-z')" in
    zh*) printf 'zh' ;;
    en*) printf 'en' ;;
    *)   printf '%s' "$1" ;;
  esac
}

usage() {
  if [ "$LANG_MODE" = "en" ]; then
    cat <<'EOF'
cn-check.sh - Is this exit IP judged as mainland China (CN) by Google / Meta?

Usage:
  bash check.sh              IPv4, plus IPv6 when a public IPv6 exit exists
  bash check.sh -4           IPv4 only
  bash check.sh -6           IPv6 only
  bash check.sh -x URL       test a proxy exit (e.g. -x socks5h://127.0.0.1:1080)
  bash check.sh -N           local DNS channel only, no DoH direct comparison
  bash check.sh -j           JSON output
  bash check.sh --lang en    output language: zh or en (default: from $LANG)
  bash check.sh --full-ip    show the full exit IP (masked by default)
  bash check.sh --timeout 8  per-request timeout in seconds (default 6, max 60)
  bash check.sh --version    print version
  bash check.sh -h           this help

Exit codes: 0 neither is CN; 1 at least one is CN; 2 something could not be
determined and nothing is CN; 64 bad arguments.
EOF
  else
    cat <<'EOF'
cn-check.sh - Google / Meta 送中秒测

用法：
  bash check.sh              自动测 IPv4，有公网 IPv6 时一并测
  bash check.sh -4           只测 IPv4
  bash check.sh -6           只测 IPv6
  bash check.sh -x URL       经代理测（例：-x socks5h://127.0.0.1:1080）
  bash check.sh -N           只测本地 DNS 通道，不做 DoH 直连对照
  bash check.sh -j           输出 JSON
  bash check.sh --lang en    输出语言 zh / en（默认按 $LANG）
  bash check.sh --full-ip    显示完整出口 IP（默认打码后半段）
  bash check.sh --timeout 8  单个请求超时秒数（默认 6，最大 60）
  bash check.sh --version    显示版本号
  bash check.sh -h           显示本帮助

退出码：0 两家都未送中；1 至少一家送中；2 有项目测不出且无人送中；64 参数错误。
EOF
  fi
}

now_ts() {
  if [ -n "${EPOCHREALTIME:-}" ]; then
    printf '%s' "${EPOCHREALTIME/,/.}"
  else
    date +%s
  fi
}

# ---------- 判定字段提取（纯函数，可离线测） ----------

# YouTube Premium 页：contentRegion 为主，GL 兜底，google.cn 跳转判 CN
google_region_from_file() {
  local f="$1" v
  v=$(grep -a -o '"contentRegion":"[A-Z][A-Z]"' "$f" 2>/dev/null | head -1 | sed 's/.*:"//; s/"$//')
  if [ -z "$v" ]; then
    v=$(grep -a -o '"GL":"[A-Z][A-Z]"' "$f" 2>/dev/null | head -1 | sed 's/.*:"//; s/"$//')
  fi
  if [ -z "$v" ] && grep -a -q 'www\.google\.cn' "$f" 2>/dev/null; then
    v="CN"
  fi
  printf '%s' "$v"
}

# Instagram 首屏：只认 PolarisSiteData 里的 country_code
# 欧盟出口会被 302 到 consent.youtube.com，跳转参数 gl=XX 就是 Google 判定的地区
google_region_from_headers() {
  local f="$1" v
  v=$(grep -a -i '^location:.*consent\.youtube\.com' "$f" 2>/dev/null | tail -1 \
      | sed -n 's/.*[?&]gl=\([A-Za-z][A-Za-z]\).*/\1/p' | tr 'a-z' 'A-Z')
  printf '%s' "$v"
}

ig_region_from_file() {
  local f="$1" v
  v=$(grep -a -o 'PolarisSiteData.\{0,80\}"country_code":"[A-Za-z][A-Za-z]"' "$f" 2>/dev/null \
      | head -1 | sed 's/.*:"//; s/"$//' | tr 'a-z' 'A-Z')
  printf '%s' "$v"
}

# Meta 法律页 302：Location 形如 /cn/legal/、/sg/legal/、/en-gb/legal/
# 单段取该段，两段式语言-地区取地区段。200 无跳转 = 无信号（默认地区页）。
legal_region_from_headers() {
  local f="$1" loc seg v=""
  loc=$(grep -a -i '^location:' "$f" 2>/dev/null | tail -1 | tr -d '\r' \
        | sed 's/^[Ll][Oo][Cc][Aa][Tt][Ii][Oo][Nn]:[[:space:]]*//; s/[[:space:]]*$//')
  local loc_l
  loc_l=$(printf '%s' "$loc" | tr 'A-Z' 'a-z')
  seg=$(printf '%s' "$loc_l" | sed -n 's#^https://\(www\.\)\{0,1\}meta\.com/\([^/]*\)/.*#\2#p')
  if [ -z "$seg" ]; then
    seg=$(printf '%s' "$loc_l" | sed -n 's#^/\([^/]*\)/.*#\1#p')
  fi
  case "$seg" in
    [a-z][a-z]) v="$seg" ;;
    [a-z][a-z]-[a-z][a-z]) v="${seg#*-}" ;;
  esac
  printf '%s' "$v" | tr 'a-z' 'A-Z'
}

http_code_from_headers() {
  grep -a -i '^http/' "$1" 2>/dev/null | tail -1 | tr -d '\r' | awk '{print $2}'
}

# YouTube 认不出 IP 地区时 contentRegion 默认填 US，同时页面会说 Premium 不可用；
# US 有 Premium，所以「US + 不可用」里的 US 是默认值，不是判定。
google_premium_unavailable() {
  grep -a -qi 'Premium is not available in your country' "$1" 2>/dev/null && printf '1' || printf '0'
}

# region / Cloudflare 判定 / Premium 不可用标记 -> US 是否疑似页面默认值
google_default_suspected() {
  if [ "$1" = "US" ] && { [ "$3" = "1" ] || { [ -n "$2" ] && [ "$2" != "US" ]; }; }; then
    printf '1'
  else
    printf '0'
  fi
}

meta_probes_inconsistent() {
  if [ -n "$1" ] && [ -n "$2" ] && [ "$1" != "$2" ]; then printf '1'; else printf '0'; fi
}

# 默认只露前半段，贴截图不泄露完整出口 IP；--full-ip 显示完整
mask_ip() {
  case "$1" in
    *.*.*.*) printf '%s.*.*' "$(printf '%s' "$1" | cut -d. -f1-2)" ;;
    *:*)
      local head
      head=$(printf '%s' "$1" | cut -d: -f1-2)
      printf '%s::*' "$head" ;;
    *) printf '%s' "$1" ;;
  esac
}

# ---------- 结论聚合（纯函数） ----------
# 输出 state|region|basis，state = cn / ok / unknown
# basis = direct（直连定论）/ local（只有本地信号）/ proxy / none
# direct_mode = attempted / proxy / localonly / unsupported

assess_google() {
  local direct="$1" local_r="$2" mode="$3"
  if [ "$direct" = "CN" ]; then printf 'cn|CN|direct'; return; fi
  if [ -n "$direct" ]; then printf 'ok|%s|direct' "$direct"; return; fi
  if [ "$local_r" = "CN" ]; then printf 'cn|CN|local'; return; fi
  if [ -n "$local_r" ]; then
    case "$mode" in
      proxy)     printf 'ok|%s|proxy' "$local_r" ;;
      localonly|unsupported) printf 'ok|%s|local' "$local_r" ;;
      *)         printf 'unknown|%s|local' "$local_r" ;;
    esac
    return
  fi
  printf 'unknown||none'
}

assess_meta() {
  local ig_d="$1" legal_d="$2" ig_l="$3" legal_l="$4" mode="$5"
  local direct_any="" local_any=""
  [ -n "$ig_d" ] && direct_any="$ig_d"
  [ -z "$direct_any" ] && [ -n "$legal_d" ] && direct_any="$legal_d"
  [ -n "$ig_l" ] && local_any="$ig_l"
  [ -z "$local_any" ] && [ -n "$legal_l" ] && local_any="$legal_l"

  if [ "$ig_d" = "CN" ] || [ "$legal_d" = "CN" ]; then
    printf 'cn|CN|direct'; return
  fi
  if [ -n "$direct_any" ]; then printf 'ok|%s|direct' "$direct_any"; return; fi
  if [ "$ig_l" = "CN" ] || [ "$legal_l" = "CN" ]; then
    printf 'cn|CN|local'; return
  fi
  if [ -n "$local_any" ]; then
    case "$mode" in
      proxy)     printf 'ok|%s|proxy' "$local_any" ;;
      localonly|unsupported) printf 'ok|%s|local' "$local_any" ;;
      *)         printf 'unknown|%s|local' "$local_any" ;;
    esac
    return
  fi
  printf 'unknown||none'
}

valid_timeout() {
  case "$1" in ''|*[!0-9]*) return 1 ;; esac
  local v
  v=$(printf '%s' "$1" | sed 's/^0*//')
  [ -n "$v" ] && [ "${#v}" -le 2 ] && [ "$v" -le 60 ]
}

# ---------- 网络层 ----------

curl_supports_doh() {
  curl --help all 2>/dev/null | grep -q -- '--doh-url' && return 0
  curl --help 2>/dev/null | grep -q -- '--doh-url'
}

doh_endpoints() {
  if [ "$1" = "6" ]; then
    printf '%s\n' "https://[2606:4700:4700::1111]/dns-query" "https://[2001:4860:4860::8888]/dns-query"
  else
    printf '%s\n' "https://1.1.1.1/dns-query" "https://dns.google/resolve"
  fi
}

curl_error_text() {
  case "$1" in
    6)  t 'DNS 解析失败' 'DNS lookup failed' ;;
    7)  t '连接失败' 'connect failed' ;;
    28) t '连接超时' 'timed out' ;;
    35|60) t 'TLS 握手失败' 'TLS handshake failed' ;;
    47) t '重定向过多' 'too many redirects' ;;
    56) t '连接被重置' 'connection reset' ;;
    97) t '代理错误' 'proxy error' ;;
    *)  printf '%s (curl %s)' "$(t '请求失败' 'request failed')" "$1" ;;
  esac
}

# 单次抓取：fetch <family> <channel> <kind> <url> <body_file> <header_file>
# 返回 curl 退出码；读满 BODY_CAP 主动断开时 curl 报 23，视为正常
fetch() {
  local fam="$1" channel="$2" kind="$3" url="$4" body="$5" hdr="$6" doh="${7:-}"
  local args=(-s --compressed "-$fam" --connect-timeout "$CONNECT_TIMEOUT"
              --max-time "$TIMEOUT" -A "$UA" -D "$hdr")
  if [ -n "$PROXY" ]; then
    args+=(--proxy "$PROXY")
  else
    args+=(--noproxy '*')
  fi
  if [ "$channel" = "direct" ] && [ -n "$doh" ]; then
    args+=(--doh-url "$doh")
  fi
  case "$kind" in
    google)
      # SOCS 是欧盟同意墙的放行 Cookie，只带旧 CONSENT 会被 302 到 consent.youtube.com
      args+=(-H "Accept-Language: en"
             -b "SOCS=CAISHAgBEhJnd3NfMjAyNDAxMDEtMF9SQzEaAmVuIAEaBgiA_LyaBg; CONSENT=YES+cb.20220301-11-p0.en+FX+700; GPS=1")
      ;;
    ig|legal)
      args+=(-H "Accept-Language: en-US,en;q=0.9"
             -H "sec-fetch-dest: document"
             -H "sec-fetch-mode: navigate"
             -H "sec-fetch-site: none"
             -H "upgrade-insecure-requests: 1")
      ;;
  esac
  : > "$body"; : > "$hdr"
  if [ "$kind" = "legal" ]; then
    curl "${args[@]}" -o /dev/null "$url" 2>/dev/null
    return $?
  elif [ "$kind" = "trace" ]; then
    curl "${args[@]}" -o "$body" "$url" 2>/dev/null
    return $?
  else
    curl "${args[@]}" "$url" 2>/dev/null | head -c "$BODY_CAP" > "$body"
    local rc=${PIPESTATUS[0]}
    if [ "$rc" = "23" ] && [ "$(wc -c < "$body" | tr -d ' ')" = "$BODY_CAP" ]; then
      rc=0
    fi
    return "$rc"
  fi
}

probe_url() {
  case "$1" in
    google) printf 'https://www.youtube.com/premium' ;;
    ig)     printf 'https://www.instagram.com/' ;;
    legal)  printf 'https://www.meta.com/legal/' ;;
    trace)
      if [ "$2" = "6" ]; then
        printf 'https://[2606:4700:4700::1111]/cdn-cgi/trace'
      else
        printf 'https://1.1.1.1/cdn-cgi/trace'
      fi
      ;;
  esac
}

extract_region() {
  case "$1" in
    google)
      local v
      v=$(google_region_from_file "$2")
      [ -z "$v" ] && v=$(google_region_from_headers "$3")
      printf '%s' "$v"
      ;;
    ig)     ig_region_from_file "$2" ;;
    legal)  legal_region_from_headers "$3" ;;
    trace)  sed -n 's/^loc=//p' "$2" 2>/dev/null | head -1 ;;
  esac
}

# 单次尝试，结果放全局 P_REGION / P_RC / P_HTTP
probe_attempt() {
  local fam="$1" channel="$2" kind="$3" base="$4"
  local url doh
  url=$(probe_url "$kind" "$fam")
  P_REGION=""; P_RC=0; P_HTTP=""

  local doh_list=""
  if [ "$channel" = "direct" ]; then doh_list=$(doh_endpoints "$fam"); else doh_list=""; fi
  local first=1
  while IFS= read -r doh || [ "$first" = "1" ]; do
    first=0
    fetch "$fam" "$channel" "$kind" "$url" "$base.body" "$base.hdr" "$doh"
    P_RC=$?
    P_REGION=$(extract_region "$kind" "$base.body" "$base.hdr")
    # 判定字段不在前 384KB 内时整页重抓一次，两条通道都做
    if [ -z "$P_REGION" ] && [ "$P_RC" = "0" ] && [ "$kind" != "legal" ] && [ "$kind" != "trace" ] \
       && [ "$(wc -c < "$base.body" | tr -d ' ')" = "$BODY_CAP" ]; then
      local save_cap=$BODY_CAP
      BODY_CAP=4194304
      fetch "$fam" "$channel" "$kind" "$url" "$base.body" "$base.hdr" "$doh"
      P_RC=$?
      BODY_CAP=$save_cap
      P_REGION=$(extract_region "$kind" "$base.body" "$base.hdr")
    fi
    [ -n "$P_REGION" ] && break
    # 页面拿到了但没字段，换 DoH 也是同一页面，不再试；网络失败才换备用 DoH
    [ "$P_RC" = "0" ] && break
    [ "$channel" != "direct" ] && break
  done <<EOF
$doh_list
EOF
  P_HTTP=$(http_code_from_headers "$base.hdr")
}

# 跑一个探针，结果写 $TMPD/<fam>-<channel>-<kind>.result
# 测不出时自动重试一次（限流/偶发超时），法律页 200 无跳转是有效无信号，不重试
run_probe() {
  local fam="$1" channel="$2" kind="$3"
  local base="$TMPD/$fam-$channel-$kind"
  local region http err="" rc

  probe_attempt "$fam" "$channel" "$kind" "$base"
  region="$P_REGION"; rc="$P_RC"; http="$P_HTTP"
  if [ -z "$region" ] && ! { [ "$kind" = "legal" ] && [ "$http" = "200" ]; }; then
    sleep 1
    probe_attempt "$fam" "$channel" "$kind" "$base"
    if [ -n "$P_REGION" ] || [ "$rc" != "0" ]; then
      region="$P_REGION"; rc="$P_RC"; http="$P_HTTP"
    fi
  fi

  if [ -z "$region" ]; then
    if [ "$rc" != "0" ]; then
      err=$(curl_error_text "$rc")
    elif [ "$http" = "403" ]; then
      err="$(t '被拒绝' 'rejected') (403)"
    elif [ "$http" = "429" ]; then
      err="$(t '被限流' 'rate limited') (429)"
    elif [ "$kind" = "legal" ] && [ "$http" = "200" ]; then
      err=$(t '无跳转信号' 'no redirect signal')
    elif [ -n "$http" ] && [ "$http" != "200" ] && [ "$http" != "302" ]; then
      err="HTTP $http"
    else
      err=$(t '页面无判定字段' 'no region field in page')
    fi
  fi

  {
    printf 'region=%s
' "$region"
    printf 'http=%s
' "$http"
    printf 'error=%s
' "$err"
    if [ "$kind" = "google" ]; then
      printf 'premium_unavailable=%s
' "$(google_premium_unavailable "$base.body")"
    fi
    if [ "$kind" = "trace" ]; then
      printf 'ip=%s
' "$(sed -n 's/^ip=//p' "$base.body" 2>/dev/null | head -1)"
    fi
  } > "$base.result"
}

result_field() {
  local f="$TMPD/$1-$2-$3.result"
  [ -f "$f" ] || return 0
  sed -n "s/^$4=//p" "$f" | head -1
}

has_global_v6() {
  if [ -r /proc/net/if_inet6 ]; then
    awk '$4 == "00" && $1 !~ /^fe80/ && $1 != "00000000000000000000000000000001" {found=1} END {exit !found}' \
      /proc/net/if_inet6 2>/dev/null && return 0
  fi
  if command -v ip >/dev/null 2>&1; then
    ip -6 -o addr show scope global 2>/dev/null | grep -q 'inet6' && return 0
  fi
  return 1
}

# ---------- 展示 ----------

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  C_RED=$'\033[1;31m'; C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'; C_DIM=$'\033[2m'; C_OFF=$'\033[0m'
else
  C_RED=""; C_GREEN=""; C_YELLOW=""; C_DIM=""; C_OFF=""
fi

json_escape() {
  printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

# 拼探针明细：detail <fam> <channel> <kind> <label>
probe_detail() {
  local region err
  region=$(result_field "$1" "$2" "$3" region)
  err=$(result_field "$1" "$2" "$3" error)
  if [ -n "$region" ]; then
    printf '%s %s' "$4" "$region"
  else
    printf '%s %s' "$4" "${err:-$(t '失败' 'failed')}"
  fi
}

main() {
  # 先扫一遍 --lang，这样 -h 放在它前面也能按指定语言显示
  local _prev=""
  for _a in "$@"; do
    case "$_prev" in --lang) LANG_MODE=$(normalize_lang "$_a") ;; esac
    case "$_a" in --lang=*) LANG_MODE=$(normalize_lang "${_a#--lang=}") ;; esac
    _prev="$_a"
  done
  while [ $# -gt 0 ]; do
    case "$1" in
      -4) FAMILY=4 ;;
      -6) FAMILY=6 ;;
      -x|--proxy)
        [ $# -ge 2 ] || { echo "$(t "错误：$1 需要带代理地址" "error: $1 needs a proxy URL")" >&2; exit 64; }
        PROXY="$2"; shift
        [ -n "$PROXY" ] || { echo "$(t '错误：-x 需要带代理地址' 'error: -x needs a proxy URL')" >&2; exit 64; } ;;
      --proxy=*)
        PROXY="${1#--proxy=}"
        [ -n "$PROXY" ] || { echo "$(t '错误：--proxy 需要带代理地址' 'error: --proxy needs a proxy URL')" >&2; exit 64; } ;;
      -N|--local-only) LOCAL_ONLY=1 ;;
      --full-ip) FULL_IP=1 ;;
      --lang)
        [ $# -ge 2 ] || { echo "错误：--lang 需要 zh 或 en / --lang needs zh or en" >&2; exit 64; }
        LANG_MODE=$(normalize_lang "$2"); shift ;;
      --lang=*) LANG_MODE=$(normalize_lang "${1#--lang=}") ;;
      -j|--json) JSON=1 ;;
      --timeout)
        [ $# -ge 2 ] || { echo "$(t '错误：--timeout 需要带秒数' 'error: --timeout needs seconds')" >&2; exit 64; }
        TIMEOUT="$2"; shift ;;
      --timeout=*) TIMEOUT="${1#--timeout=}" ;;
      -h|--help) usage; exit 0 ;;
      --version) echo "cn-check $VERSION"; exit 0 ;;
      *) echo "$(t "错误：未知参数 $1（-h 看用法）" "error: unknown argument $1 (-h for usage)")" >&2; exit 64 ;;
    esac
    shift
  done
  case "$LANG_MODE" in
    zh|en) ;;
    *) echo "错误：--lang 只能是 zh 或 en / --lang must be zh or en" >&2; exit 64 ;;
  esac
  if ! valid_timeout "$TIMEOUT"; then
    echo "$(t '错误：--timeout 必须是 1–60 的整数秒' 'error: --timeout must be an integer from 1 to 60')" >&2; exit 64
  fi
  if ! command -v curl >/dev/null 2>&1; then
    echo "$(t '错误：需要 curl' 'error: curl is required')" >&2; exit 2
  fi

  local direct_mode="attempted"
  if [ -n "$PROXY" ]; then
    direct_mode="proxy"
  elif [ "$LOCAL_ONLY" = "1" ]; then
    direct_mode="localonly"
  elif ! curl_supports_doh; then
    direct_mode="unsupported"
  fi

  case "$PROXY" in
    socks5://*)
      echo "$(t '提示：socks5:// 的 DNS 在本地解析，测的可能不是代理出口的真实判定；建议用 socks5h://' 'note: with socks5:// DNS resolves locally, so this may not measure the proxy exit; prefer socks5h://')" >&2 ;;
  esac

  TMPD=$(mktemp -d "${TMPDIR:-/tmp}/cn-check.XXXXXX") || exit 2
  trap 'rm -rf "$TMPD"' EXIT
  START_TS=$(now_ts)

  # 决定测哪些协议族；自动模式先看本机有没有公网 IPv6，没有就等出口探测结果
  local families="" fam
  case "$FAMILY" in
    4) families="4" ;;
    6) families="6" ;;
    *)
      families="4"
      if has_global_v6; then families="4 6"; fi
      ;;
  esac

  local wave_families="$families"
  while :; do
    for fam in $wave_families; do
      run_probe "$fam" local trace &
      run_probe "$fam" local google &
      run_probe "$fam" local ig &
      run_probe "$fam" local legal &
      if [ "$direct_mode" = "attempted" ]; then
        run_probe "$fam" direct google &
        run_probe "$fam" direct ig &
        run_probe "$fam" direct legal &
      fi
    done
    wait
    # 自动模式且本机没检出公网 v6 地址时，用出口探测补判一次
    if [ -z "$FAMILY" ] && [ "$families" = "4" ]; then
      run_probe 6 local trace
      if [ -n "$(result_field 6 local trace ip)" ]; then
        families="4 6"
        wave_families="6"
        continue
      fi
    fi
    break
  done

  if [ -z "$FAMILY" ] && [ "$families" = "4 6" ] \
     && [ -z "$(result_field 4 local trace ip)" ] \
     && [ -n "$(result_field 6 local trace ip)" ]; then
    families="6"
  fi

  local elapsed
  elapsed=$(LC_ALL=C awk -v s="$START_TS" -v e="$(now_ts)" 'BEGIN {printf "%.1f", e - s}')

  local exit_code=0 any_cn=0 any_unknown=0
  local json_families=""

  if [ "$JSON" = "0" ]; then
    printf '%s v%s\n' "$(t 'Google / Meta 送中秒测' 'Google / Meta CN-region check')" "$VERSION"
  fi

  for fam in $families; do
    local ip cf_loc
    ip=$(result_field "$fam" local trace ip)
    cf_loc=$(result_field "$fam" local trace region)

    local g_direct g_local g_assess g_state g_region g_basis
    g_direct=$(result_field "$fam" direct google region)
    g_local=$(result_field "$fam" local google region)
    g_assess=$(assess_google "$g_direct" "$g_local" "$direct_mode")
    g_state=${g_assess%%|*}; g_basis=${g_assess##*|}
    g_region=$(printf '%s' "$g_assess" | cut -d'|' -f2)

    local m_ig_d m_legal_d m_ig_l m_legal_l m_assess m_state m_region m_basis
    m_ig_d=$(result_field "$fam" direct ig region)
    m_legal_d=$(result_field "$fam" direct legal region)
    m_ig_l=$(result_field "$fam" local ig region)
    m_legal_l=$(result_field "$fam" local legal region)
    m_assess=$(assess_meta "$m_ig_d" "$m_legal_d" "$m_ig_l" "$m_legal_l" "$direct_mode")
    m_state=${m_assess%%|*}; m_basis=${m_assess##*|}
    m_region=$(printf '%s' "$m_assess" | cut -d'|' -f2)

    local g_unavail g_default_suspected m_inconsistent
    if [ -n "$g_direct" ]; then
      g_unavail=$(result_field "$fam" direct google premium_unavailable)
    else
      g_unavail=$(result_field "$fam" local google premium_unavailable)
    fi
    g_default_suspected=$(google_default_suspected "$g_region" "$cf_loc" "${g_unavail:-0}")
    m_inconsistent=0
    [ "$(meta_probes_inconsistent "$m_ig_d" "$m_legal_d")" = "1" ] && m_inconsistent=1
    [ "$(meta_probes_inconsistent "$m_ig_l" "$m_legal_l")" = "1" ] && m_inconsistent=1

    [ "$g_state" = "cn" ] || [ "$m_state" = "cn" ] && any_cn=1
    [ "$g_state" = "unknown" ] || [ "$m_state" = "unknown" ] && any_unknown=1

    # 本地与直连不一致 = 本地 DNS 有解锁/改写
    local dns_note=""
    if [ "$direct_mode" = "attempted" ]; then
      if { [ -n "$g_direct" ] && [ -n "$g_local" ] && [ "$g_direct" != "$g_local" ]; } \
         || { [ -n "$m_ig_d" ] && [ -n "$m_ig_l" ] && [ "$m_ig_d" != "$m_ig_l" ]; }; then
        dns_note=$(t '本地与直连地区不一致，本地 DNS 可能有解锁/改写，以直连为准' 'local and direct regions differ; local DNS may be rewritten (DNS unlock), direct result wins')
      fi
    fi

    if [ "$JSON" = "1" ]; then
      local fam_json
      local ip_out="$ip"
      [ "$FULL_IP" = "0" ] && [ -n "$ip" ] && ip_out=$(mask_ip "$ip")
      fam_json=$(printf '"ipv%s":{"ip":"%s","ip_masked":%s,"cloudflare_loc":"%s","google":{"state":"%s","region":"%s","basis":"%s","direct_region":"%s","local_region":"%s","default_region_suspected":%s,"direct_error":"%s","local_error":"%s"},"meta":{"state":"%s","region":"%s","basis":"%s","direct_ig_region":"%s","direct_legal_region":"%s","local_ig_region":"%s","local_legal_region":"%s","probes_inconsistent":%s},"dns_note":"%s"}' \
        "$fam" "$(json_escape "$ip_out")" "$([ "$FULL_IP" = "0" ] && printf 'true' || printf 'false')" "$(json_escape "$cf_loc")" \
        "$g_state" "$g_region" "$g_basis" "$g_direct" "$g_local" \
        "$([ "$g_default_suspected" = "1" ] && printf 'true' || printf 'false')" \
        "$(json_escape "$(result_field "$fam" direct google error)")" \
        "$(json_escape "$(result_field "$fam" local google error)")" \
        "$m_state" "$m_region" "$m_basis" "$m_ig_d" "$m_legal_d" "$m_ig_l" "$m_legal_l" \
        "$([ "$m_inconsistent" = "1" ] && printf 'true' || printf 'false')" \
        "$(json_escape "$dns_note")")
      if [ -n "$json_families" ]; then json_families="$json_families,"; fi
      json_families="$json_families$fam_json"
      continue
    fi

    local ip_disp="${ip:-$(t '未知' 'unknown')}"
    [ "$FULL_IP" = "0" ] && [ -n "$ip" ] && ip_disp=$(mask_ip "$ip")
    printf '\nIPv%s %s %s%s\n' "$fam" "$(t '出口' 'exit')" "$ip_disp" \
      "$([ -n "$cf_loc" ] && printf ' %s(Cloudflare: %s)%s' "$C_DIM" "$cf_loc" "$C_OFF")"

    local g_line m_line
    case "$g_state" in
      cn)      g_line="${C_RED}✗ $(t '送中 · CN' 'CN')${C_OFF}" ;;
      ok)      g_line="${C_GREEN}✓ $(t '未送中' 'not CN') · $g_region${C_OFF}" ;;
      *)       g_line="${C_YELLOW}? $(t '无法确认' 'unknown')${C_OFF}" ;;
    esac
    case "$m_state" in
      cn)      m_line="${C_RED}✗ $(t '送中 · CN' 'CN')${C_OFF}" ;;
      ok)      m_line="${C_GREEN}✓ $(t '未送中' 'not CN') · $m_region${C_OFF}" ;;
      *)       m_line="${C_YELLOW}? $(t '无法确认' 'unknown')${C_OFF}" ;;
    esac

    local g_detail m_detail
    if [ "$direct_mode" = "attempted" ]; then
      g_detail="$(probe_detail "$fam" direct google "$(t '直连' 'direct')") / $(probe_detail "$fam" local google "$(t '本地' 'local')")"
      m_detail="$(t '直连' 'direct') $(probe_detail "$fam" direct ig IG) · $(probe_detail "$fam" direct legal "$(t '法律页' 'legal')") / $(t '本地' 'local') $(probe_detail "$fam" local ig IG) · $(probe_detail "$fam" local legal "$(t '法律页' 'legal')")"
    elif [ "$direct_mode" = "proxy" ]; then
      g_detail="$(t '代理出口' 'proxy exit') $(probe_detail "$fam" local google YouTube)"
      m_detail="$(t '代理出口' 'proxy exit') $(probe_detail "$fam" local ig IG) · $(probe_detail "$fam" local legal "$(t '法律页' 'legal')")"
    else
      g_detail="$(t '本地' 'local') $(probe_detail "$fam" local google YouTube)"
      m_detail="$(t '本地' 'local') $(probe_detail "$fam" local ig IG) · $(probe_detail "$fam" local legal "$(t '法律页' 'legal')")"
    fi

    printf '  Google  %s  %s%s%s\n' "$g_line" "$C_DIM" "$g_detail" "$C_OFF"
    printf '  Meta    %s  %s%s%s\n' "$m_line" "$C_DIM" "$m_detail" "$C_OFF"
    if [ -n "$dns_note" ]; then
      printf '  %s%s%s%s\n' "$C_YELLOW" "$(t '提示：' 'note: ')" "$dns_note" "$C_OFF"
    fi
    if [ "$g_state" = "unknown" ] && [ "$g_basis" = "local" ] && [ -n "$g_region" ]; then
      printf '  %s%s%s%s\n' "$C_YELLOW" "$(t '提示：' 'note: ')" \
        "$(printf "$(t 'Google 直连没测出，本地显示 %s 可能是 DNS 解锁掩盖，不能确认本机 IP 未送中' 'Google direct probe failed; local %s may be a DNS-unlock exit, so this IP is not confirmed clean')" "$g_region")" "$C_OFF"
    fi
    if [ "$m_state" = "unknown" ] && [ "$m_basis" = "local" ] && [ -n "$m_region" ]; then
      printf '  %s%s%s%s\n' "$C_YELLOW" "$(t '提示：' 'note: ')" \
        "$(printf "$(t 'Meta 直连没测出，本地显示 %s 可能是 DNS 解锁掩盖，不能确认本机 IP 未送中' 'Meta direct probe failed; local %s may be a DNS-unlock exit, so this IP is not confirmed clean')" "$m_region")" "$C_OFF"
    fi
    if [ "$g_state" = "ok" ] && [ "$g_default_suspected" = "1" ]; then
      local g_us_note
      if [ "${g_unavail:-0}" = "1" ]; then
        g_us_note=$(t 'YouTube 显示 US 但同时说 Premium 不可用，US 是页面默认地区不是判定；没显示 CN，所以未送中' 'YouTube shows US yet says Premium is unavailable, so US is the page default, not a detection. It is not CN.')
      else
        g_us_note=$(printf "$(t 'YouTube 显示 US 与 Cloudflare 判定 %s 不一致，US 可能是页面默认地区；没显示 CN，所以未送中，但别把 US 当判定地区' 'YouTube shows US but Cloudflare places this IP in %s; US may be the page default. It is not CN, but do not treat US as the detected region')" "$cf_loc")
      fi
      printf '  %s%s%s%s\n' "$C_YELLOW" "$(t '提示：' 'note: ')" "$g_us_note" "$C_OFF"
    fi
    if [ "$m_inconsistent" = "1" ]; then
      printf '  %s%s%s%s\n' "$C_YELLOW" "$(t '提示：' 'note: ')" \
        "$(t 'Meta 两个探针地区不一致（见明细），结论按任一判 CN 即送中' 'the two Meta probes disagree on region (see detail); verdict treats any CN as CN')" "$C_OFF"
    fi
  done

  if [ "$any_cn" = "1" ]; then
    exit_code=1
  elif [ "$any_unknown" = "1" ]; then
    exit_code=2
  fi

  if [ "$JSON" = "1" ]; then
    printf '{"version":"%s","elapsed_seconds":%s,"direct_mode":"%s",%s}\n' \
      "$VERSION" "$elapsed" "$direct_mode" "$json_families"
  else
    printf '\n'
    local elapsed_suffix
    elapsed_suffix=$(printf "$(t '（耗时 %ss）' ' (took %ss)')" "$elapsed")
    if [ "$any_cn" = "1" ]; then
      printf '%s%s%s%s\n' "$C_RED" "$(t '结论：至少一家送中' 'Verdict: at least one of Google / Meta judges this IP as CN')" "$C_OFF" "$elapsed_suffix"
    elif [ "$any_unknown" = "1" ]; then
      printf '%s%s%s%s\n' "$C_YELLOW" "$(t '结论：有项目没测出来，换个时间再跑一次' 'Verdict: something could not be determined, try again later')" "$C_OFF" "$elapsed_suffix"
    else
      printf '%s%s%s%s\n' "$C_GREEN" "$(t '结论：Google 与 Meta 均未送中' 'Verdict: neither Google nor Meta judges this IP as CN')" "$C_OFF" "$elapsed_suffix"
    fi
    if [ "$direct_mode" = "unsupported" ]; then
      printf '%s%s%s\n' "$C_DIM" "$(t 'curl 不支持 --doh-url，这次只测了本地通道；装新版 curl 可做直连对照' 'curl lacks --doh-url, so only the local channel ran; a newer curl enables the direct comparison')" "$C_OFF"
    fi
  fi

  exit "$exit_code"
}

# 被 source 时只加载函数（供测试），直接运行或管道执行时跑 main
if [ -z "${BASH_SOURCE[0]:-}" ] || [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
