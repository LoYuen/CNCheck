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

VERSION="1.0.1"
UA="Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"
BODY_CAP=393216          # 页面只读前 384KB，判定字段都在这个范围内
TIMEOUT=6
CONNECT_TIMEOUT=3
FAMILY=""                # 空=自动，4，6
PROXY=""
JSON=0
LOCAL_ONLY=0
TMPD=""
START_TS=""

usage() {
  cat <<'EOF'
cn-check.sh - Google / Meta 送中秒测

用法：
  bash check.sh              自动测 IPv4，有公网 IPv6 时一并测
  bash check.sh -4           只测 IPv4
  bash check.sh -6           只测 IPv6
  bash check.sh -x URL       经代理测（例：-x socks5h://127.0.0.1:1080）
  bash check.sh -N           只测本地 DNS 通道，不做 DoH 直连对照
  bash check.sh -j           输出 JSON
  bash check.sh --timeout 8  单个请求超时秒数（默认 6）
  bash check.sh -h           显示本帮助

退出码：0 两家都未送中；1 至少一家送中；2 有项目测不出且无人送中；64 参数错误。
EOF
}

now_ts() {
  if [ -n "${EPOCHREALTIME:-}" ]; then
    printf '%s' "$EPOCHREALTIME"
  else
    date +%s
  fi
}

# ---------- 判定字段提取（纯函数，可离线测） ----------

# YouTube Premium 页：contentRegion 为主，GL 兜底，google.cn 跳转判 CN
google_region_from_file() {
  local f="$1" v
  v=$(grep -o '"contentRegion":"[A-Z][A-Z]"' "$f" 2>/dev/null | head -1 | sed 's/.*:"//; s/"$//')
  if [ -z "$v" ]; then
    v=$(grep -o '"GL":"[A-Z][A-Z]"' "$f" 2>/dev/null | head -1 | sed 's/.*:"//; s/"$//')
  fi
  if [ -z "$v" ] && grep -q 'www\.google\.cn' "$f" 2>/dev/null; then
    v="CN"
  fi
  printf '%s' "$v"
}

# Instagram 首屏：只认 PolarisSiteData 里的 country_code
# 欧盟出口会被 302 到 consent.youtube.com，跳转参数 gl=XX 就是 Google 判定的地区
google_region_from_headers() {
  local f="$1" v
  v=$(grep -i '^location:.*consent\.youtube\.com' "$f" 2>/dev/null | tail -1 \
      | sed -n 's/.*[?&]gl=\([A-Za-z][A-Za-z]\).*/\1/p' | tr 'a-z' 'A-Z')
  printf '%s' "$v"
}

ig_region_from_file() {
  local f="$1" v
  v=$(grep -o 'PolarisSiteData.\{0,80\}"country_code":"[A-Za-z][A-Za-z]"' "$f" 2>/dev/null \
      | head -1 | sed 's/.*:"//; s/"$//' | tr 'a-z' 'A-Z')
  printf '%s' "$v"
}

# Meta 法律页 302：Location 形如 /cn/legal/、/sg/legal/、/en-gb/legal/
# 单段取该段，两段式语言-地区取地区段。200 无跳转 = 无信号（默认地区页）。
legal_region_from_headers() {
  local f="$1" loc seg v=""
  loc=$(grep -i '^location:' "$f" 2>/dev/null | tail -1 | tr -d '\r' \
        | sed 's/^[Ll][Oo][Cc][Aa][Tt][Ii][Oo][Nn]:[[:space:]]*//; s/[[:space:]]*$//')
  seg=$(printf '%s' "$loc" | sed -n 's#^https://www\.meta\.com/\([^/]*\)/.*#\1#p')
  if [ -z "$seg" ]; then
    seg=$(printf '%s' "$loc" | sed -n 's#^/\([^/]*\)/.*#\1#p')
  fi
  case "$seg" in
    [a-z][a-z]) v="$seg" ;;
    [a-z][a-z]-[a-z][a-z]) v="${seg#*-}" ;;
  esac
  printf '%s' "$v" | tr 'a-z' 'A-Z'
}

http_code_from_headers() {
  grep -i '^http/' "$1" 2>/dev/null | tail -1 | tr -d '\r' | awk '{print $2}'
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
    6)  printf 'DNS 解析失败' ;;
    7)  printf '连接失败' ;;
    28) printf '连接超时' ;;
    35|60) printf 'TLS 握手失败' ;;
    47) printf '重定向过多' ;;
    56) printf '连接被重置' ;;
    97) printf '代理错误' ;;
    *)  printf '请求失败 (curl %s)' "$1" ;;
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

# 跑一个探针，结果写 $TMPD/<fam>-<channel>-<kind>.result
run_probe() {
  local fam="$1" channel="$2" kind="$3"
  local base="$TMPD/$fam-$channel-$kind"
  local url region="" http="" err="" rc=0 doh
  url=$(probe_url "$kind" "$fam")

  if [ "$channel" = "direct" ]; then
    # 直连通道：主 DoH 失败再换备用 DoH，只在失败时多花时间
    while IFS= read -r doh; do
      fetch "$fam" "$channel" "$kind" "$url" "$base.body" "$base.hdr" "$doh"
      rc=$?
      region=$(extract_region "$kind" "$base.body" "$base.hdr")
      [ -n "$region" ] && break
      [ "$rc" = "0" ] && break
    done <<EOF
$(doh_endpoints "$fam")
EOF
  else
    fetch "$fam" "$channel" "$kind" "$url" "$base.body" "$base.hdr"
    rc=$?
    region=$(extract_region "$kind" "$base.body" "$base.hdr")
    # 判定字段不在前 384KB 内时整页重抓一次
    if [ -z "$region" ] && [ "$rc" = "0" ] && [ "$kind" != "legal" ] && [ "$kind" != "trace" ] \
       && [ "$(wc -c < "$base.body" | tr -d ' ')" = "$BODY_CAP" ]; then
      local save_cap=$BODY_CAP
      BODY_CAP=4194304
      fetch "$fam" "$channel" "$kind" "$url" "$base.body" "$base.hdr"
      rc=$?
      BODY_CAP=$save_cap
      region=$(extract_region "$kind" "$base.body" "$base.hdr")
    fi
  fi

  http=$(http_code_from_headers "$base.hdr")
  if [ -z "$region" ]; then
    if [ "$rc" != "0" ]; then
      err=$(curl_error_text "$rc")
    elif [ "$http" = "403" ]; then
      err="被拒绝 (403)"
    elif [ "$http" = "429" ]; then
      err="被限流 (429)"
    elif [ "$kind" = "legal" ] && [ "$http" = "200" ]; then
      err="无跳转信号"
    elif [ -n "$http" ] && [ "$http" != "200" ] && [ "$http" != "302" ]; then
      err="HTTP $http"
    else
      err="页面无判定字段"
    fi
  fi

  {
    printf 'region=%s\n' "$region"
    printf 'http=%s\n' "$http"
    printf 'error=%s\n' "$err"
    if [ "$kind" = "trace" ]; then
      printf 'ip=%s\n' "$(sed -n 's/^ip=//p' "$base.body" 2>/dev/null | head -1)"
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
    printf '%s %s' "$4" "${err:-失败}"
  fi
}

main() {
  while [ $# -gt 0 ]; do
    case "$1" in
      -4) FAMILY=4 ;;
      -6) FAMILY=6 ;;
      -x|--proxy)
        [ $# -ge 2 ] || { echo "错误：$1 需要带代理地址" >&2; exit 64; }
        PROXY="$2"; shift ;;
      --proxy=*) PROXY="${1#--proxy=}" ;;
      -N|--local-only) LOCAL_ONLY=1 ;;
      -j|--json) JSON=1 ;;
      --timeout)
        [ $# -ge 2 ] || { echo "错误：--timeout 需要带秒数" >&2; exit 64; }
        TIMEOUT="$2"; shift ;;
      --timeout=*) TIMEOUT="${1#--timeout=}" ;;
      -h|--help) usage; exit 0 ;;
      --version) echo "cn-check $VERSION"; exit 0 ;;
      *) echo "错误：未知参数 $1（-h 看用法）" >&2; exit 64 ;;
    esac
    shift
  done
  case "$TIMEOUT" in
    ''|*[!0-9]*) echo "错误：--timeout 必须是正整数秒" >&2; exit 64 ;;
  esac
  if ! command -v curl >/dev/null 2>&1; then
    echo "错误：需要 curl" >&2; exit 2
  fi

  local direct_mode="attempted"
  if [ -n "$PROXY" ]; then
    direct_mode="proxy"
  elif [ "$LOCAL_ONLY" = "1" ]; then
    direct_mode="localonly"
  elif ! curl_supports_doh; then
    direct_mode="unsupported"
  fi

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

  local elapsed
  elapsed=$(awk -v s="$START_TS" -v e="$(now_ts)" 'BEGIN {printf "%.1f", e - s}')

  local exit_code=0 any_cn=0 any_unknown=0
  local json_families=""

  if [ "$JSON" = "0" ]; then
    printf 'Google / Meta 送中秒测\n'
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

    [ "$g_state" = "cn" ] || [ "$m_state" = "cn" ] && any_cn=1
    [ "$g_state" = "unknown" ] || [ "$m_state" = "unknown" ] && any_unknown=1

    # 本地与直连不一致 = 本地 DNS 有解锁/改写
    local dns_note=""
    if [ "$direct_mode" = "attempted" ]; then
      if { [ -n "$g_direct" ] && [ -n "$g_local" ] && [ "$g_direct" != "$g_local" ]; } \
         || { [ -n "$m_ig_d" ] && [ -n "$m_ig_l" ] && [ "$m_ig_d" != "$m_ig_l" ]; }; then
        dns_note="本地与直连地区不一致，本地 DNS 可能有解锁/改写，以直连为准"
      fi
    fi

    if [ "$JSON" = "1" ]; then
      local fam_json
      fam_json=$(printf '"ipv%s":{"ip":"%s","cloudflare_loc":"%s","google":{"state":"%s","region":"%s","basis":"%s","direct_region":"%s","local_region":"%s"},"meta":{"state":"%s","region":"%s","basis":"%s","direct_ig_region":"%s","direct_legal_region":"%s","local_ig_region":"%s","local_legal_region":"%s"},"dns_note":"%s"}' \
        "$fam" "$(json_escape "$ip")" "$(json_escape "$cf_loc")" \
        "$g_state" "$g_region" "$g_basis" "$g_direct" "$g_local" \
        "$m_state" "$m_region" "$m_basis" "$m_ig_d" "$m_legal_d" "$m_ig_l" "$m_legal_l" \
        "$(json_escape "$dns_note")")
      if [ -n "$json_families" ]; then json_families="$json_families,"; fi
      json_families="$json_families$fam_json"
      continue
    fi

    printf '\nIPv%s 出口 %s%s\n' "$fam" "${ip:-未知}" \
      "$([ -n "$cf_loc" ] && printf ' %s(Cloudflare: %s)%s' "$C_DIM" "$cf_loc" "$C_OFF")"

    local g_line m_line
    case "$g_state" in
      cn)      g_line="${C_RED}✗ 送中 · CN${C_OFF}" ;;
      ok)      g_line="${C_GREEN}✓ 未送中 · $g_region${C_OFF}" ;;
      *)       g_line="${C_YELLOW}? 无法确认${C_OFF}" ;;
    esac
    case "$m_state" in
      cn)      m_line="${C_RED}✗ 送中 · CN${C_OFF}" ;;
      ok)      m_line="${C_GREEN}✓ 未送中 · $m_region${C_OFF}" ;;
      *)       m_line="${C_YELLOW}? 无法确认${C_OFF}" ;;
    esac

    local g_detail m_detail
    if [ "$direct_mode" = "attempted" ]; then
      g_detail="$(probe_detail "$fam" direct google 直连) / $(probe_detail "$fam" local google 本地)"
      m_detail="直连 $(probe_detail "$fam" direct ig IG) · $(probe_detail "$fam" direct legal 法律页) / 本地 $(probe_detail "$fam" local ig IG) · $(probe_detail "$fam" local legal 法律页)"
    elif [ "$direct_mode" = "proxy" ]; then
      g_detail="代理出口 $(probe_detail "$fam" local google YouTube)"
      m_detail="代理出口 $(probe_detail "$fam" local ig IG) · $(probe_detail "$fam" local legal 法律页)"
    else
      g_detail="本地 $(probe_detail "$fam" local google YouTube)"
      m_detail="本地 $(probe_detail "$fam" local ig IG) · $(probe_detail "$fam" local legal 法律页)"
    fi

    printf '  Google  %s  %s%s%s\n' "$g_line" "$C_DIM" "$g_detail" "$C_OFF"
    printf '  Meta    %s  %s%s%s\n' "$m_line" "$C_DIM" "$m_detail" "$C_OFF"
    if [ -n "$dns_note" ]; then
      printf '  %s提示：%s%s\n' "$C_YELLOW" "$dns_note" "$C_OFF"
    fi
    if [ "$g_state" = "unknown" ] && [ "$g_basis" = "local" ] && [ -n "$g_region" ]; then
      printf '  %s提示：Google 直连没测出，本地显示 %s 可能是 DNS 解锁掩盖，不能确认本机 IP 未送中%s\n' \
        "$C_YELLOW" "$g_region" "$C_OFF"
    fi
    if [ "$m_state" = "unknown" ] && [ "$m_basis" = "local" ] && [ -n "$m_region" ]; then
      printf '  %s提示：Meta 直连没测出，本地显示 %s 可能是 DNS 解锁掩盖，不能确认本机 IP 未送中%s\n' \
        "$C_YELLOW" "$m_region" "$C_OFF"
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
    if [ "$any_cn" = "1" ]; then
      printf '%s结论：至少一家送中%s（耗时 %ss）\n' "$C_RED" "$C_OFF" "$elapsed"
    elif [ "$any_unknown" = "1" ]; then
      printf '%s结论：有项目没测出来，换个时间再跑一次%s（耗时 %ss）\n' "$C_YELLOW" "$C_OFF" "$elapsed"
    else
      printf '%s结论：Google 与 Meta 均未送中%s（耗时 %ss）\n' "$C_GREEN" "$C_OFF" "$elapsed"
    fi
    if [ "$direct_mode" = "unsupported" ]; then
      printf '%scurl 不支持 --doh-url，这次只测了本地通道；装新版 curl 可做直连对照%s\n' "$C_DIM" "$C_OFF"
    fi
  fi

  exit "$exit_code"
}

# 被 source 时只加载函数（供测试），直接运行或管道执行时跑 main
if [ -z "${BASH_SOURCE[0]:-}" ] || [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
