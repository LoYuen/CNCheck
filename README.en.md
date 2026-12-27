# CNCheck · Is this IP judged as mainland China by Google / Meta?

[中文说明](README.md)

One command, a few seconds, to check whether your exit IP is judged as
mainland China (CN) by Google and Meta.

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/LoYuen/CNCheck/main/check.sh) --lang en
```

Example output:

```
Google / Meta CN-region check v1.1.2

IPv4 exit 203.0.*.* (Cloudflare: SG)
  Google  ✓ not CN · SG  direct SG / local SG
  Meta    ✗ CN  direct IG CN · legal CN / local IG CN · legal CN

Verdict: at least one of Google / Meta judges this IP as CN (took 1.8s)
```

## Why two channels

With a DNS-unlock service on the machine, local resolution sends YouTube and
Instagram traffic to the unlock provider's exit, so you would measure their
region, not your own IP's.

So every platform is probed over two channels in parallel:

- **Local channel**: system DNS — what region you are judged as right now.
- **Direct channel**: resolves over DoH (Cloudflare / Google) and connects
  directly, bypassing local DNS — what region your own IP is judged as.

When they disagree, the direct result wins and the script says local DNS may
be rewritten. When the direct probe fails but local looks clean, the verdict
is "unknown", never a guessed "not CN".

## How it works

| Platform | Probe | Field |
| --- | --- | --- |
| Google | `youtube.com/premium` | `contentRegion` in the page (`GL` fallback; a `google.cn` redirect means CN) |
| Meta | `instagram.com` | `PolarisSiteData.country_code` in the first screen |
| Meta (cross-check) | `meta.com/legal/` | region code in the geo-redirect `Location` |

- Results come from Google's and Meta's own judgement of the exit IP, not a
  third-party GeoIP database.
- `Accept-Language` is pinned to `en-US`. With `zh`, `meta.com` redirects to
  `/cn/` by language preference, which is not an IP judgement.
- A legal page that returns 200 with no redirect counts as no signal; the
  region is never guessed.
- EU exits hit YouTube's consent wall (302 to `consent.youtube.com`). The
  script sends a `SOCS` consent cookie; if it is still redirected, the
  `gl=XX` parameter in the redirect is Google's judged region.
- YouTube fills in `US` by default when it cannot place an IP. When the page
  shows US but Cloudflare places the IP elsewhere (or Premium is unavailable),
  the script flags US as a suspected default instead of a detection.
- Pages are read up to 384KB (the fields sit well inside that), all probes run
  in parallel, and a failed probe is retried once. Dual-stack machines
  usually finish in 2–3 seconds.

The dual-channel idea follows the locate script in
[r1cebucket/utils](https://github.com/r1cebucket/utils); this is an
independent implementation.

## Usage

```bash
# IPv4, plus IPv6 when a public IPv6 exit exists
bash <(curl -fsSL https://raw.githubusercontent.com/LoYuen/CNCheck/main/check.sh) --lang en
# IPv4 only / IPv6 only
bash <(curl -fsSL https://raw.githubusercontent.com/LoYuen/CNCheck/main/check.sh) --lang en -4
bash <(curl -fsSL https://raw.githubusercontent.com/LoYuen/CNCheck/main/check.sh) --lang en -6
# Test a proxy exit
bash <(curl -fsSL https://raw.githubusercontent.com/LoYuen/CNCheck/main/check.sh) --lang en -x socks5h://127.0.0.1:1080
# Local DNS channel only
bash <(curl -fsSL https://raw.githubusercontent.com/LoYuen/CNCheck/main/check.sh) --lang en -N
# JSON output
bash <(curl -fsSL https://raw.githubusercontent.com/LoYuen/CNCheck/main/check.sh) -j
# Show the full exit IP (masked by default, safe to screenshot)
bash <(curl -fsSL https://raw.githubusercontent.com/LoYuen/CNCheck/main/check.sh) --lang en --full-ip
```

- Needs bash and curl; the direct channel needs curl with `--doh-url`.
  Without it the script falls back to the local channel and says so.
- Proxy environment variables are ignored by default, so you measure the
  machine's own exit. Use `-x` for a proxy exit; DNS is then resolved on the
  proxy side, so no direct comparison is possible and the verdict is about
  the proxy exit.
- Writes no files, installs nothing, stores no cookies; temp results are
  deleted on exit.

Exit codes: `0` neither is CN, `1` at least one is CN,
`2` something could not be determined and nothing is CN, `64` bad arguments.
Safe to drop into a monitoring script.

## Tests

```bash
bash tests/parse-test.sh   # offline parsing and verdict tests, no network
bash tests/mock-test.sh    # fake-curl scenario tests, no network
```
