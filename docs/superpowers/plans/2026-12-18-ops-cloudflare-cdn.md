# 1Panel 批量建站支持 Cloudflare CDN 实施计划

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 勾了「走 Cloudflare CDN」的建站批次用 DNS 验证签证书、给新网站开 CF 真实 IP、源站实测后再经 CF 实测;没勾的批次行为不变。

**Architecture:** 核心(`baserust-core` 的 `features/ops`)加 CDN 相关的值类型、`HostingPanel` 的新方法和新端口 `Cloudflare`;
执行器按 `BatchPlan.cdn` 分支;适配器(`OnePanelClient` 新接口、新的 `CloudflareClient`)接到 1Panel v2.5.1 和 CF API;HTTP DTO、ops 库迁移 0004、basereact 页面跟上。

**Tech Stack:** Rust(axum / utoipa / sqlx / reqwest / tokio-rustls),React + TanStack Query,Vitest。

**Spec:** `docs/superpowers/specs/2026-12-18-ops-cloudflare-cdn-design.md`

## Global Constraints

- 没勾 CDN 的批次:1Panel 请求体、预览指纹、结果与现在逐字节一致。
- Cloudflare API Token 只写不读:不进任何响应、日志、`Debug` 输出(同 `PanelApiKey`)。
- 1Panel DNS 账户名固定 `batch-sites-cloudflare`,类型 `CloudFlare`,授权 `{"apiKey": <token>}`。
- 真实 IP:`ipHeader = "CF-Connecting-IP"`,来源 = `GET https://api.cloudflare.com/client/v4/ips` 的 `ipv4_cidrs` + `ipv6_cidrs`,一行一个。
- 经 CDN 实测:`https://<域名>/`,不跟随跳转,10 秒超时;通过 = 有 `cf-ray` 头且状态不在 520–530。未通过只记 `unverified` + 说明,不算失败。
- 真实 IP 开启失败 → 这个域名失败,说明以「网站已建好,但没能开启真实 IP」开头。
- 闭集线上值:`cdn` = `none` / `cloudflare`;域名 `cdn` = `active` / `unverified`;测试连接 `cloudflare` = `not_configured` / `verified`。
- 遵守 baserust AGENTS.md(Google Rust 风格、`just check && just test && just lint`)、basereact AGENTS.md(`pnpm fmt:check && pnpm lint && pnpm tsc && pnpm test`)。

## Review Focus

1. 老批次 / 老结果行(库里 `cdn` 列为默认值或空)读出来不报错 → 迁移默认值 + 仓储容忍 null(Task 3 conformance 测试)。
2. 面板里已有同名 DNS 账户(之前建过、Token 已换)→ 更新授权而不是再建一个(Task 4 服务测试)。
3. 之前用 HTTP 验证没签下来的旧证书记录,这批走 CDN → 不重试旧记录,新申请 DNS 验证的(Task 2 执行器测试 + Task 4 预览测试)。
4. CF IP 段接口不可达 → 预览就报 409,不开跑(Task 4 服务测试)。
5. 只存了面板密钥、没存 Token 却勾了 CDN → 409「还没有填 Cloudflare API Token」(Task 4 服务测试 + Task 6 黑盒测试)。

---

### Task 1: 核心值类型与端口

**Files:**
- Create: `crates/core/src/features/ops/{cdn.rs,cdn_outcome.rs,certificate_challenge.rs,cloudflare.rs,cloudflare_token.rs,dns_account.rs,real_ip.rs}`
- Modify: `crates/core/src/features/ops/{mod.rs,certificate.rs,hosting_panel.rs,ops_error.rs}`、`crates/core/tests/ops_support/fake_panel.rs`(假面板实现新方法)
- Test: 各新类型文件内 `#[cfg(test)]`

**Interfaces / Produces:**
- `pub enum Cdn { None, Cloudflare }`:`as_str()`、`FromStr`(`"none"` / `"cloudflare"`,其余 `UnknownText`)。
- `pub enum CdnOutcome { Active, Unverified }`:`as_str()`、`FromStr`(`"active"` / `"unverified"`)。
- `pub enum CertificateChallenge { Http, Dns { dns_account_id: i64 }, Other }`。`Certificate` 新字段 `pub challenge: CertificateChallenge`。
- `pub struct CloudflareToken(String)`:`new`、`expose()`、`Debug` 输出 `CloudflareToken(<redacted>)`。
- `pub struct DnsAccount { pub id: i64, pub name: String, pub kind: String }`;`pub const CLOUDFLARE_DNS_ACCOUNT: &str = "batch-sites-cloudflare";`
- `pub struct RealIp { pub trusted_sources: Vec<String>, pub header: String }`;`RealIp::cloudflare(ranges: Vec<String>) -> Self`(header = `CF-Connecting-IP`)。
- `HostingPanel` 改 / 加:
  - `request_certificate(&self, domain: &DomainName, acme_account_id: i64, challenge: CertificateChallenge) -> Result<i64, PanelError>`
  - `dns_accounts(&self) -> Result<Vec<DnsAccount>, PanelError>`
  - `create_cloudflare_dns_account(&self, name: &str, token: &CloudflareToken) -> Result<(), PanelError>`
  - `update_cloudflare_dns_account(&self, id: i64, name: &str, token: &CloudflareToken) -> Result<(), PanelError>`
  - `enable_real_ip(&self, site_id: i64, real_ip: &RealIp) -> Result<(), PanelError>`
- 端口 `Cloudflare`(`#[async_trait]`,`Send + Sync`):`verify_token(&self, &CloudflareToken) -> Result<(), CdnError>`、`ip_ranges(&self) -> Result<Vec<String>, CdnError>`、`check_edge(&self, &DomainName) -> Result<(), ProbeError>`。`CdnError(pub String)`(thiserror,`{0}`)。
- `OpsError` 加 `CloudflareNotConfigured`(→ 409「还没有填 Cloudflare API Token,请先到「面板设置」填写」)、`Cloudflare(String)`(→ 409「Cloudflare:{原因}」)。

- [ ] 测试:`Cdn` / `CdnOutcome` 往返、未知值报错;`CloudflareToken` 的 `Debug` 不含明文;`RealIp::cloudflare` 的 header。
- [ ] 实现;假面板记录新请求(建 / 改 DNS 账户、开真实 IP、申请证书时的 challenge),可配置失败。
- [ ] `cargo test -p baserust-core` 通过后提交。

### Task 2: 执行器按 CDN 分支

**Files:** Modify `crates/core/src/features/ops/{batch_plan.rs,domain_outcome.rs,site_batch_runner.rs}`;Test `crates/core/tests/ops_site_batch_runner_tests.rs`

**Interfaces:**
- `pub enum CdnPlan { None, Cloudflare { dns_account_id: i64, real_ip: RealIp } }`,`BatchPlan.cdn: CdnPlan`;`CdnPlan::challenge(&self) -> CertificateChallenge`(None → Http)。
- `DomainOutcome.cdn: Option<CdnOutcome>`(`waiting` 时为 None)。
- `SiteBatchRunner::new(panel, probe, cloudflare: Arc<dyn Cloudflare>, pacer, limits)`。

- [ ] 测试(假面板 + 假 CF):
  - `cdn_none_requests_http_certificates_and_touches_nothing_else`:challenge = Http,不调 `enable_real_ip` / `check_edge`,`cdn` 为 None。
  - `cloudflare_requests_dns_certificates_with_the_account`:challenge = `Dns { dns_account_id }`。
  - `cloudflare_does_not_retry_an_http_record`:有同 ACME 账户、HTTP 验证的 Broken 记录时新申请,不 reapply。
  - `cloudflare_enables_real_ip_on_the_new_site`:参数 = 新网站 id + 计划里的 `RealIp`。
  - `real_ip_failure_fails_the_domain`:状态 Failed,说明以「网站已建好,但没能开启真实 IP」开头。
  - `edge_failure_is_only_a_warning`:Succeeded,`cdn = Unverified`,说明含 CF 返回的原因;通过时 `cdn = Active`。
- [ ] 实现:重试条件加「`certificate.challenge == plan.cdn.challenge()`」;真实 IP 在确认 HTTPS 绑定之后、源站实测之前;经 CDN 实测在源站实测通过之后。
- [ ] `cargo test -p baserust-core` 通过后提交。

### Task 3: 设置存 Token、测试连接校验、存储

**Files:** Modify `crates/core/src/features/ops/{panel_settings.rs,panel_settings_use_case.rs,panel_settings_service.rs,panel_access.rs,site_batch.rs,in_memory_*}`、`src/features/ops/adapters/{pg_panel_settings_repo.rs,pg_site_batch_repo.rs}`;Create `migrations/ops/0004_cloudflare.{up,down}.sql`;Test `crates/core/tests/ops_panel_settings_service_tests.rs`(已有则追加)、`tests/ops_repo_conformance.rs`

**Interfaces:**
- `PanelSettings.encrypted_cloudflare_token: Option<Vec<u8>>`;`UpdatePanelSettingsInput.cloudflare_token: Option<CloudflareToken>`;`PanelSettingsOutput.cloudflare_token_state: ApiKeyState`。
- `PanelAccess::new(repository, cipher, factory, cloudflare: Arc<dyn Cloudflare>)`;`pub(crate) fn cloudflare(&self) -> &dyn Cloudflare`;`pub(crate) fn cloudflare_token(&self, settings: &PanelSettings) -> Result<CloudflareToken, OpsError>`(无 → `CloudflareNotConfigured`)。
- `test_connection(&self) -> Result<ConnectionReport, OpsError>`;`pub struct ConnectionReport { pub environment: PanelEnvironment, pub cloudflare: CloudflareCheck }`;`pub enum CloudflareCheck { NotConfigured, Verified }`。
- `SiteBatch.cdn: Cdn`、`SiteBatchSummary.cdn: Cdn`。
- 迁移:spec「存储」三列,原样。

- [ ] 测试:Token 加密存、留空沿用、状态三态;测试连接没 Token → NotConfigured,有且 CF 认 → Verified,CF 拒 → `OpsError::Cloudflare`;conformance:批次与结果的 `cdn` 往返、老行(默认值 / null)可读。
- [ ] 实现;`just test-pg` 跑 conformance(自起 PG 容器,见本机验证办法)。
- [ ] 提交。

### Task 4: 批次服务与预览

**Files:** Modify `crates/core/src/features/ops/{site_batch_use_case.rs,site_batch_service.rs,batch_preview.rs}`;Test `crates/core/tests/ops_site_batch_service_tests.rs`

**Interfaces:** `PreviewSiteBatchInput.cdn: Cdn`;`PreviewOutput.cdn: Cdn`;`certificate_change` 收 `challenge: CertificateChallenge`(Retry 要求 ACME 账户与验证方式都一致)。

- [ ] 测试:
  - 勾 CDN 没 Token → `CloudflareNotConfigured`;IP 段取不到 → `OpsError::Cloudflare`。
  - 预览只读:不建 / 改 DNS 账户;指纹含 cdn,没勾 CDN 时指纹与改动前一致(用固定输入比对固定值)。
  - 提交:没有同名 DNS 账户 → 建;有 → 用当前 Token 更新;计划里的 `dns_account_id` 是那个账户。
  - 预览里 HTTP 验证的 Broken 记录在走 CDN 时显示 Request 而不是 Retry。
- [ ] 实现;提交时确保 DNS 账户在指纹校验之后、建批次之前。
- [ ] `cargo test -p baserust-core` 通过后提交。

### Task 5: 适配器

**Files:** Modify `src/features/ops/adapters/{one_panel_client.rs,one_panel_response.rs,mod.rs}`、`src/app/ops.rs`;Create `src/features/ops/adapters/cloudflare_client.rs`;Test `tests/ops_one_panel_client.rs`、Create `tests/ops_cloudflare_client.rs`(登记进分组根)

**Interfaces:** `CloudflareClient::new(api_base: String) -> Self`、`CloudflareClient::default()` 用 `https://api.cloudflare.com/client/v4`;`fn judge_edge(status: u16, has_cf_ray: bool) -> Result<(), String>`(模块内,单测)。

- [ ] 测试(模拟服务器):`dnsAccount` 证书请求体(除 `provider` / `dnsAccountId` 外与 HTTP 版逐项一致)、HTTP 版请求体不变;DNS 账户列表 / 建 / 改请求体;真实 IP 请求体(`ipFrom` 换行拼接、`ipHeader`);证书记录解析出 challenge;CF:Token 校验(active / 其它 / 401)、IP 段解析、`judge_edge` 判定表。
- [ ] 实现;`app/ops.rs` 装配 `CloudflareClient::default()`。
- [ ] 提交。

### Task 6: HTTP 接口

**Files:** Modify `src/features/ops/adapters/http/{dto.rs,routes.rs}`、`tests/snapshots/api__openapi_snapshot__openapi.snap`;Test `tests/http_ops.rs`

- [ ] 测试:Token 存后响应只有 `cloudflare_token_state = "set"`,响应体不含 Token 原文;`cdn` 缺失 → 422;勾 CDN 没 Token → 409;测试连接返回 `cloudflare`。
- [ ] 实现 DTO(闭集用 `closed_enum_to_schema!`);`just openapi-snapshot-accept`;`just check && just test && just lint`。
- [ ] 提交。

### Task 7: 前端

**Files:** `basereact/src/generated/*`(`pnpm generate`,对着自起的后端)、`src/api/ops.ts`、`src/business/ops/{panel-settings-form.tsx,site-batch-form.tsx,site-batch-preview.tsx,site-batch-result.tsx,site-batch.ts}`、`src/i18n/locales/{en-US,zh-CN}/common.json`;Test `panel-settings-form.test.tsx`、`site-batch.test.ts`

- [ ] 测试:设置表单提交 Token 字段(留空不发 / 发 null)、显示状态;批量表单没 Token 时开关禁用并说明;请求带 `cdn`;结果表 CDN 列。
- [ ] 实现;`pnpm fmt:check && pnpm lint && pnpm tsc && pnpm test`。
- [ ] 提交。

### Task 8: 文档、收尾

- [ ] `baserust/docs/ops-1panel.md` 加「域名走 Cloudflare CDN」一节(Token 权限、CF 侧要做的、批次里发生什么、未端到端验证的说明)。
- [ ] stack:e2e 冒烟照跑;bump 子模块;spec 与本计划随 stack PR 提交。
