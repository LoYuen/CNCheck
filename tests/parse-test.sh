#!/usr/bin/env bash
# 离线解析与结论聚合测试，不联网。
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
# shellcheck disable=SC1091
source ./check.sh

PASS=0; FAIL=0
check() {
  local name="$1" want="$2" got="$3"
  if [ "$want" = "$got" ]; then
    PASS=$((PASS + 1))
  else
    FAIL=$((FAIL + 1))
    printf 'FAIL %s: want=[%s] got=[%s]\n' "$name" "$want" "$got"
  fi
}

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

# Google 提取
printf '<html>"GL":"SG" ... "contentRegion":"SG" "contentRegion":"SG"</html>' > "$T/yt1"
check "google contentRegion" "SG" "$(google_region_from_file "$T/yt1")"
printf '<html>"GL":"CN"</html>' > "$T/yt2"
check "google GL fallback" "CN" "$(google_region_from_file "$T/yt2")"
printf '<html>redirect www.google.cn/maps</html>' > "$T/yt3"
check "google.cn marker" "CN" "$(google_region_from_file "$T/yt3")"
printf '<html>no fields</html>' > "$T/yt4"
check "google empty" "" "$(google_region_from_file "$T/yt4")"
# contentRegion 优先于 google.cn 字样
printf '<html>"contentRegion":"US" www.google.cn</html>' > "$T/yt5"
check "google region wins" "US" "$(google_region_from_file "$T/yt5")"

# Google 欧盟同意墙跳转 gl 参数
printf 'HTTP/2 302\r\nlocation: https://consent.youtube.com/m?continue=https%%3A%%2F%%2Fwww.youtube.com%%2Fpremium%%3Fcbrd%%3D1&gl=AT&m=0&pc=yt&hl=en\r\n' > "$T/gh1"
check "google consent gl" "AT" "$(google_region_from_headers "$T/gh1")"
printf 'HTTP/2 302\r\nlocation: https://www.youtube.com/premium?gl=CN\r\n' > "$T/gh2"
check "google non-consent location ignored" "" "$(google_region_from_headers "$T/gh2")"
printf 'HTTP/2 200\r\n' > "$T/gh3"
check "google no redirect" "" "$(google_region_from_headers "$T/gh3")"

# Instagram 提取
printf '["PolarisSiteData",[],{"country_code":"CN","device_id":"x"},7365]' > "$T/ig1"
check "ig CN" "CN" "$(ig_region_from_file "$T/ig1")"
printf '["PolarisSiteData",[],{"country_code":null}]' > "$T/ig2"
check "ig null" "" "$(ig_region_from_file "$T/ig2")"
printf '{"country_code":"US"} no polaris here' > "$T/ig3"
check "ig needs Polaris" "" "$(ig_region_from_file "$T/ig3")"

# Meta 法律页重定向
printf 'HTTP/2 302\r\nlocation: https://www.meta.com/cn/legal/\r\n\r\n' > "$T/h1"
check "legal cn" "CN" "$(legal_region_from_headers "$T/h1")"
printf 'HTTP/2 302\r\nLocation: https://www.meta.com/sg/legal/\r\n' > "$T/h2"
check "legal sg" "SG" "$(legal_region_from_headers "$T/h2")"
printf 'HTTP/2 302\r\nLocation: https://www.meta.com/en-gb/legal/\r\n' > "$T/h3"
check "legal en-gb" "GB" "$(legal_region_from_headers "$T/h3")"
printf 'HTTP/2 302\r\nLocation: https://www.meta.com/zh-cn/legal/\r\n' > "$T/h4"
check "legal zh-cn" "CN" "$(legal_region_from_headers "$T/h4")"
printf 'HTTP/2 200\r\ncontent-type: text/html\r\n' > "$T/h5"
check "legal 200 no signal" "" "$(legal_region_from_headers "$T/h5")"
printf 'HTTP/1.1 200 Connection Established\r\n\r\nHTTP/2 302\r\nLocation: https://www.meta.com/jp/legal/\r\n' > "$T/h6"
check "legal after proxy CONNECT" "JP" "$(legal_region_from_headers "$T/h6")"
check "http code after CONNECT" "302" "$(http_code_from_headers "$T/h6")"

# Google 聚合
check "g direct CN" "cn|CN|direct" "$(assess_google CN US attempted)"
check "g direct ok, local masked" "ok|US|direct" "$(assess_google US CN attempted)"
check "g direct fail, local CN" "cn|CN|local" "$(assess_google '' CN attempted)"
check "g direct fail, local ok = unknown" "unknown|US|local" "$(assess_google '' US attempted)"
check "g proxy ok" "ok|US|proxy" "$(assess_google '' US proxy)"
check "g localonly ok" "ok|SG|local" "$(assess_google '' SG localonly)"
check "g all fail" "unknown||none" "$(assess_google '' '' attempted)"

# Meta 聚合
check "m ig direct CN" "cn|CN|direct" "$(assess_meta CN SG US US attempted)"
check "m legal direct CN" "cn|CN|direct" "$(assess_meta US CN US US attempted)"
check "m direct ok" "ok|SG|direct" "$(assess_meta SG SG CN CN attempted)"
check "m legal only direct" "ok|JP|direct" "$(assess_meta '' JP '' '' attempted)"
check "m direct fail, local CN" "cn|CN|local" "$(assess_meta '' '' CN '' attempted)"
check "m direct fail, local ok = unknown" "unknown|US|local" "$(assess_meta '' '' US US attempted)"
check "m proxy CN" "cn|CN|local" "$(assess_meta '' '' CN US proxy)"
check "m all fail" "unknown||none" "$(assess_meta '' '' '' '' attempted)"

# 1.1.0：IP 打码 / US 默认值疑似 / Meta 探针不一致
check "mask v4" "203.0.*.*" "$(mask_ip 203.0.113.10)"
check "mask v6" "2400:8d60::*" "$(mask_ip 2400:8d60:3::13dc:2b4a)"
check "mask v6 full" "2a05:8907::*" "$(mask_ip 2a05:8907:20:0:0:0:0:116)"
printf '<html>Premium is not available in your country "contentRegion":"US"</html>' > "$T/yt6"
check "premium unavailable" "1" "$(google_premium_unavailable "$T/yt6")"
check "premium available" "0" "$(google_premium_unavailable "$T/yt1")"
check "us default by unavailable" "1" "$(google_default_suspected US US 1)"
check "us default by cf mismatch" "1" "$(google_default_suspected US AT 0)"
check "us real" "0" "$(google_default_suspected US US 0)"
check "us cf unknown" "0" "$(google_default_suspected US '' 0)"
check "non-us not suspect" "0" "$(google_default_suspected SG US 1)"
check "meta inconsistent" "1" "$(meta_probes_inconsistent CN SG)"
check "meta consistent" "0" "$(meta_probes_inconsistent SG SG)"
check "meta one missing" "0" "$(meta_probes_inconsistent CN '')"

# 1.1.1：timeout 校验（0 = curl 不超时，必须拒绝）
check "timeout 0 rejected" "1" "$(valid_timeout 0; echo $?)"
check "timeout 00 rejected" "1" "$(valid_timeout 00; echo $?)"
check "timeout 6 ok" "0" "$(valid_timeout 6; echo $?)"
check "timeout abc rejected" "1" "$(valid_timeout abc; echo $?)"
check "timeout empty rejected" "1" "$(valid_timeout ''; echo $?)"

# 1.1.2：二进制页面提取 / 法律页无 www / lang 容错 / timeout 上限
printf 'a\0b "contentRegion":"CN" c' > "$T/ytbin"
check "google binary page" "CN" "$(google_region_from_file "$T/ytbin")"
printf 'HTTP/2 302\r\nlocation: https://meta.com/cn/legal/\r\n' > "$T/h7"
check "legal no www" "CN" "$(legal_region_from_headers "$T/h7")"
printf 'HTTP/2 302\r\nlocation: https://WWW.META.COM/SG/legal/\r\n' > "$T/h8"
check "legal uppercase host" "SG" "$(legal_region_from_headers "$T/h8")"
check "lang zh-CN" "zh" "$(normalize_lang zh-CN)"
check "lang en_US" "en" "$(normalize_lang en_US)"
check "lang fr kept" "fr" "$(normalize_lang fr)"
check "timeout 60 ok" "0" "$(valid_timeout 60; echo $?)"
check "timeout 61 rejected" "1" "$(valid_timeout 61; echo $?)"
check "timeout huge rejected" "1" "$(valid_timeout 99999999999999999999; echo $?)"

printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = "0" ]
