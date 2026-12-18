# 1Panel 批量建站:支持 Cloudflare CDN

日期:2026-12-18 · 状态:已认可方案(用户「推进」),细节为实现方拍板(见文末)

## 为什么

批量建站(后台「运维 → 批量建站」)现在假设域名直接解析到跑 OpenResty 的服务器。域名在 Cloudflare 开了代理(橙色云朵)时:

- **证书可能签不下来**:现在用 HTTP 验证(`one_panel_client.rs` 写死 `provider: "http"`),Let's Encrypt 的验证请求要经过 CF;
  开了 Always Use HTTPS、5 秒盾、Bot Fight、WAF 时可能被跳转或拦截。
- **实测测不到 CF 那一段**:HTTPS 实测直连「HTTPS 检测主机」握手(`tls_https_probe.rs`),CF → 源站配错(SSL 模式不对,访客看到 525/526)发现不了。
- **访客 IP 全错**:多了 CF 一层,后端按 `TRUSTED_PROXY_HOPS` 取到的是 CF 节点 IP,限流把一批人当一个人、登录日志记的全是 CF 的地址。

rust-tw 当时决定不开 CDN(`docs/ops-runbook-1panel.md` 决策记录),没有可照搬的实现。先支持 Cloudflare,别的 CDN 以后。

## 目标 / 不做

- 目标:勾了「走 Cloudflare CDN」的一批域名,证书稳定签得下来、源站实测照旧、经 CF 再测一次、访客 IP 取得对。
- 不做:在 Cloudflare 上建 / 改 DNS 记录、开关代理、改 SSL 模式或其它 CF 设置(域名由人在 CF 上加好)。
- 不做:Cloudflare 以外的 CDN;CF 的 Origin CA 证书(要额外权限,且换了 CDN 就不能直连)。
- 反目标:不能让没勾 CDN 的批次行为有任何变化;Token 不能出现在任何响应、日志里。

## 已核实的 1Panel v2.5.1 接口(读 `1Panel-dev/1Panel@v2.5.1` 源码)

| 用途 | 接口 | 要点 |
|---|---|---|
| DNS 账户 | `POST /websites/dns`(建)、`/websites/dns/search`、`/websites/dns/update` | `{name, type: "CloudFlare", authorization: {"apiKey": <API Token>}}`;lego 用它当 API Token(`email` 可空) |
| DNS 验证签证书 | `POST /websites/ssl` | `provider: "dnsAccount"`、`dnsAccountId`;证书记录返回 `provider`、`dnsAccountId` |
| 真实 IP | `POST /websites/realip/config` | `{websiteID, open: true, ipFrom: 一行一个 IP/CIDR, ipHeader: "CF-Connecting-IP"}`(内置可选项),写进网站 server 段的 `set_real_ip_from` / `real_ip_header` / `real_ip_recursive on` |

## 怎么做

### 面板设置

- 新增「Cloudflare API Token」:和面板 API 密钥一样用 `OPS_SECRET_KEY` 加密存库(`panel_settings.encrypted_cloudflare_token`),只能写入、永不回显,留空 = 沿用。
  设置页显示状态(未填 / 已保存 / 解不开)。提示所需权限:Zone → Zone → Read、Zone → DNS → Edit。
- 「测试连接」:填了 Token 时顺带向 CF 校验(`GET /client/v4/user/tokens/verify`,状态 active),结果一起返回;不通过报清楚原因。

### 批量建站

- 表单新增开关「这批域名走 Cloudflare CDN」(没存 Token 时禁用并说明)。批次记录这个选择(`site_batch.cdn`:`none` / `cloudflare`)。
- 勾了 CDN 时:
  1. **证书改 DNS 验证**:提交时(不是预览时,预览只读)在 1Panel 里确保有一个名为 `batch-sites-cloudflare` 的 CloudFlare DNS 账户,
     授权更新成当前 Token(找不到就建);签证书用 `provider: "dnsAccount"`。
     「重试没签下来的旧记录」的规则从「同一 ACME 账户」收紧为「同一 ACME 账户且同一验证方式(含 DNS 账户)」,预览与执行一致。
  2. **真实 IP**:新网站建好、确认绑定了证书后,开启真实 IP:来源 = CF 官方 IP 段,请求头 `CF-Connecting-IP`。
     IP 段每批开始时从 `https://api.cloudflare.com/client/v4/ips` 取(权威、免鉴权),取不到就不开跑(预览即报错)。
     开启失败 → 这个域名失败,说明「网站已建好,但没能开启真实 IP」,重跑会补上。
  3. **源站实测**:照旧(直连 HTTPS 检测主机,只认这次的证书)。
  4. **经 CDN 实测**:再以普通浏览器的方式访问 `https://<域名>/`(公共 DNS、系统信任的证书、不跟随跳转、10 秒),
     要求响应带 `cf-ray` 头(确实经过 CF)且状态不是 520–530。结果记成新的一栏「CDN」:通过 / 未通过(附原因)。
     **未通过不算这个域名失败**:域名还没在 CF 开代理、DNS 还没生效时也会这样;说明里提示去查代理和 SSL 模式(应为 Full (strict))。
- 没勾 CDN 的批次:流程、请求体、预览指纹与现在完全一致。

### 预览

- 指纹加入 `cdn` 与(勾了时)DNS 账户编号、IP 段摘要;证书去向的计算用同一套「验证方式」规则。
- 预览结果回显这批走不走 CDN。

### 存储(ops 库迁移 0004)

- `panel_settings.encrypted_cloudflare_token bytea`
- `site_batch.cdn text not null default 'none' check (cdn in ('none','cloudflare'))`
- `site_batch_item.cdn text`(`active` / `unverified`,没走 CDN 为空)

### 接口(都在 `/api/v1/admin/ops`,系统所有者独占,和现在一样)

- 设置:请求加 `cloudflare_token`(可空,空 = 沿用),响应加 `cloudflare_token_state`(同 `api_key_state` 的闭集)。
- 测试连接响应加 `cloudflare`:`not_configured` / `verified`(校验失败直接 409 带原因)。
- 预览 / 提交请求加 `cdn`(闭集 `none` / `cloudflare`,必填);批次详情、历史行、预览结果带 `cdn`;每个域名的结果带 `cdn`(可空)。

### 前端

- 设置表单加 Token 输入(与 API 密钥同款「已保存,留空沿用」)。
- 批量建站表单加开关;预览说明「DNS 验证签证书、开启真实 IP、经 CDN 再测一次」;结果表加「CDN」列。中英文案。

### 文档

`baserust/docs/ops-1panel.md` 加「域名走 Cloudflare CDN」一节:Token 怎么建、CF 侧要做的(加域名、开代理、SSL 模式 Full (strict))、批次里会发生什么。

## 方案取舍

| 方案 | 说明 | 取舍 |
|---|---|---|
| **A. 只做兼容(选定)** | 域名由人在 CF 上配好;工具负责签得下证书、测得出问题、IP 取得对 | 改动集中在建站流程;CF 账户只要 DNS 编辑权限 |
| B. 接管 CF | 工具顺便建 DNS 记录、开代理、设 SSL 模式 | 要更大的 Token 权限,批次失败时要回滚 CF 状态,范围翻倍 |
| 证书:CF Origin CA | 由 CF 签 15 年源站证书,上传到 1Panel | 不依赖 Let's Encrypt,但需要额外权限,且源站证书只有 CF 认,不能直连 |

## 测试

- 核心:假面板 / 假 CF 覆盖——走 CDN 时用 DNS 验证、重试只认同验证方式、真实 IP 开在新网站上、开启失败即失败、经 CDN 未通过不算失败、没走 CDN 的批次请求与现在一致。
- 1Panel 客户端:模拟服务器核对新增请求体(DNS 账户、dnsAccount 证书、真实 IP)。
- Cloudflare 客户端:模拟服务器核对 Token 校验、IP 段解析、经 CDN 检测的判定。
- HTTP 黑盒:Token 只写不读、状态闭集、`cdn` 必填与回显;OpenAPI 快照、前端生成类型。
- 局限:本机没有真实的 Cloudflare 域名,DNS 验证签证书、经 CDN 实测无法端到端跑;上线前要在一个真实域名上走一遍(文档里写明)。

## 实现方拍板的细节(请核对)

1. 1Panel 里的 DNS 账户名固定为 `batch-sites-cloudflare`,每次提交都把授权更新成当前 Token。
2. CF IP 段运行时取官方接口,不内置列表。
3. 真实 IP 开启失败算这个域名失败;经 CDN 实测未通过只记警告、不算失败。
4. 经 CDN 实测的判定:有 `cf-ray` 且状态不在 520–530。
5. Token 没有单独的「清除」操作(和面板 API 密钥一致,可覆盖)。
