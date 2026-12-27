# CNCheck · Google / Meta 送中秒测

[English](README.en.md)

一行命令，几秒判断当前出口 IP 有没有被 Google、Meta 判成中国大陆（CN，俗称「送中」）。

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/LoYuen/CNCheck/main/check.sh)
```

输出示例：

```
Google / Meta 送中秒测 v1.1.2

IPv4 出口 203.0.*.* (Cloudflare: SG)
  Google  ✓ 未送中 · SG  直连 SG / 本地 SG
  Meta    ✗ 送中 · CN  直连 IG CN · 法律页 CN / 本地 IG CN · 法律页 CN

结论：至少一家送中（耗时 1.8s）
```

## 为什么测两条通道

机器上装了 DNS 解锁时，本地解析会把 YouTube、Instagram 的流量送到解锁出口，
测出来的是解锁商的地区，本机 IP 送中了也看不出来。

所以每个平台同时测两条通道，并行发出：

- **本地通道**：走系统 DNS，看当前实际访问时被判成哪里。
- **直连通道**：用 DoH（Cloudflare / Google）解析后直连，绕过本地 DNS，
  看本机 IP 本身被判成哪里。

两条不一致时以直连为准，并提示本地 DNS 可能有解锁/改写。
直连测不出来、本地又显示正常时，结论是「无法确认」，不硬报未送中。

## 判定原理

| 平台 | 探针 | 判定字段 |
| --- | --- | --- |
| Google | `youtube.com/premium` | 页面里的 `contentRegion`（`GL` 兜底，跳 `google.cn` 判 CN） |
| Meta | `instagram.com` | 首屏 `PolarisSiteData.country_code` |
| Meta（交叉验证） | `meta.com/legal/` | 地理重定向 `Location` 里的地区码 |

- 结果来自 Google / Meta 自己对出口 IP 的判定，不查第三方 GeoIP 库。
- 请求头固定 `Accept-Language: en-US`。带 `zh` 时 `meta.com` 会按语言偏好
  直接跳 `/cn/`，那不是 IP 判定，必须排除。
- 法律页返回 200 无跳转时视为无信号（默认地区页），不猜地区。
- 欧盟出口访问 YouTube 会被同意墙 302 到 `consent.youtube.com`，
  脚本带 `SOCS` 同意 Cookie 放行；仍被跳转时，读跳转参数 `gl=XX`
  作为 Google 的判定地区。
- YouTube 认不出 IP 地区时页面默认填 US。显示 US 但 Cloudflare 判定在
  别处（或页面说 Premium 不可用）时，脚本会提示 US 可能是默认值，
  不要当判定地区；没显示 CN 仍是未送中。
- Meta 两个探针地区不一致时输出会明说，结论按任一判 CN 即送中。
- 页面只读前 384KB（判定字段都在这个范围内），全部探针并行，
  测不出的探针自动重试一次，双栈机器一般 2–3 秒出结果。

双通道对照的思路参考了 [r1cebucket/utils](https://github.com/r1cebucket/utils)
的 locate 脚本，本脚本为独立实现。

## 用法

```bash
# 自动测 IPv4，有公网 IPv6 时一并测
bash <(curl -fsSL https://raw.githubusercontent.com/LoYuen/CNCheck/main/check.sh)
# 只测 IPv4
bash <(curl -fsSL https://raw.githubusercontent.com/LoYuen/CNCheck/main/check.sh) -4
# 只测 IPv6
bash <(curl -fsSL https://raw.githubusercontent.com/LoYuen/CNCheck/main/check.sh) -6
# 测代理出口
bash <(curl -fsSL https://raw.githubusercontent.com/LoYuen/CNCheck/main/check.sh) -x socks5h://127.0.0.1:1080
# 只测本地 DNS 通道
bash <(curl -fsSL https://raw.githubusercontent.com/LoYuen/CNCheck/main/check.sh) -N
# JSON 输出
bash <(curl -fsSL https://raw.githubusercontent.com/LoYuen/CNCheck/main/check.sh) -j
# 英文输出（默认按 $LANG 自动选）
bash <(curl -fsSL https://raw.githubusercontent.com/LoYuen/CNCheck/main/check.sh) --lang en
# 显示完整出口 IP（默认打码后半段，贴截图不泄露）
bash <(curl -fsSL https://raw.githubusercontent.com/LoYuen/CNCheck/main/check.sh) --full-ip
# 单个请求超时秒数（默认 6）
bash <(curl -fsSL https://raw.githubusercontent.com/LoYuen/CNCheck/main/check.sh) --timeout 8
```

- 依赖 bash 和 curl；直连通道需要 curl 支持 `--doh-url`，
  不支持时自动退化为只测本地通道并在输出里说明。
- 默认忽略环境变量里的代理，测的就是本机出口；测代理出口用 `-x` 指定。
  经代理时 DNS 由代理侧解析，无法做直连对照，结论针对代理出口。
- 不写文件、不装包、不存 Cookie，临时结果在退出时删除。

退出码：`0` 两家都未送中，`1` 至少一家送中，
`2` 有项目测不出来且无人送中，`64` 参数错误。可以直接放进监控脚本里用。

## 测试

```bash
bash tests/parse-test.sh   # 离线解析与结论聚合测试，不联网
bash tests/mock-test.sh    # 假 curl 模拟场景测试，不联网
```
