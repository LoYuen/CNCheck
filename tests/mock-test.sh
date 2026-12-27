#!/usr/bin/env bash
# 模拟场景测试：用假 curl 喂固定响应，跑完整脚本，不联网。
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin"

cat > "$T/bin/curl" <<'FAKE'
#!/usr/bin/env bash
[ "${1:-}" = "--help" ] && { echo "--doh-url"; exit 0; }
hdr=""; out=""; url=""; direct=0
while [ $# -gt 0 ]; do case "$1" in
  -D) hdr="$2"; shift 2 ;; -o) out="$2"; shift 2 ;;
  --doh-url) direct=1; shift 2 ;;
  --proxy|-A|-b|-H|--connect-timeout|--max-time) shift 2 ;;
  -*) shift ;; *) url="$1"; shift ;;
esac; done
body=""; code=200; loc=""
case "$url" in
  *cdn-cgi/trace*) body=$(printf 'ip=203.0.113.9\nloc=SG') ;;
  *youtube*)
    case "$FAKE_SCENARIO" in
      cn) body='"contentRegion":"CN"' ;;
      dnsunlock) [ "$direct" = 1 ] && body='"contentRegion":"CN"' || body='"contentRegion":"SG"' ;;
      *) body='"contentRegion":"SG"' ;;
    esac ;;
  *instagram*)
    case "$FAKE_SCENARIO" in
      cn|dnsunlock)
        [ "$direct" = 1 ] && body='["PolarisSiteData",[],{"country_code":"CN"}]' \
                          || body='["PolarisSiteData",[],{"country_code":"SG"}]' ;;
      inconsistent) body='["PolarisSiteData",[],{"country_code":"CN"}]' ;;
      *) body='["PolarisSiteData",[],{"country_code":"SG"}]' ;;
    esac ;;
  *meta.com/legal*) code=302; loc="https://www.meta.com/sg/legal/" ;;
esac
if [ -n "$hdr" ]; then
  { printf 'HTTP/2 %s\r\n' "$code"
    [ -n "$loc" ] && printf 'location: %s\r\n' "$loc"
  } > "$hdr"
fi
if [ -n "$out" ]; then
  [ "$out" != "/dev/null" ] && printf '%s' "$body" > "$out"
else
  printf '%s' "$body"
fi
exit 0
FAKE
chmod +x "$T/bin/curl"

PASS=0; FAIL=0
scenario() {
  local name="$1" want_exit="$2" want_text="$3" out rc
  out=$(FAKE_SCENARIO="$name" PATH="$T/bin:$PATH" bash check.sh -4 --lang zh 2>&1)
  rc=$?
  if [ "$rc" = "$want_exit" ] && printf '%s' "$out" | grep -q "$want_text"; then
    PASS=$((PASS + 1))
  else
    FAIL=$((FAIL + 1))
    printf 'FAIL %s: exit=%s want=%s, missing [%s]\n%s\n' "$name" "$rc" "$want_exit" "$want_text" "$out"
  fi
}

scenario clean        0 'Google 与 Meta 均未送中'
scenario cn           1 '至少一家送中'
scenario dnsunlock    1 '本地 DNS 可能有解锁'
scenario inconsistent 1 'Meta 两个探针地区不一致'

printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = "0" ]
