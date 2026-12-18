# 1Panel 集成（面板设置 + 批量建站）设计

日期：2026-12-18　状态：用户已批准方案（对话里"按你推荐的来"）

## 意图

把 rust-tw 里已经验证过的 1Panel 集成搬进基座，以后从基座派生的项目直接就能用，不用每个项目各抄一遍。
功能归运维（ops），只给系统所有者。参考实现：`D:\code\rust-tw`（只读）。

## 目标 / 非目标 / 反目标

- 目标
  - 面板设置（全系统一份）：面板地址、API 密钥（只写不回显）、HTTPS 检测主机、ACME 账户邮箱（空 = Let's Encrypt 账户）、
    反代地址白名单；「测试连接」「读取面板证书 / 信任这张证书」。
  - 批量建站：一批 ≤ 100 个域名、同一时间只跑一批；先预览（删除重建的标红），提交时面板现状与预览不一致就拒绝；
    每个域名三步（申请只含该域名的证书 → 建反代网站绑证书开 HTTPS → 实际 TLS 握手确认证书）；后台执行、挺过重启。
  - 替换规则、证书去留、心跳 / 租约、安全设计全部照搬 rust-tw（见下文「照搬的规则」）。
- 非目标
  - 不做通用的 1Panel 管理（只做建站需要的那些接口）。
  - 不做 Python / unix socket 版本（rust-tw 的 `scripts/1panel-batch-site` 不搬）。
- 反目标（技术上能跑也算失败的情况）
  - 超管或更低的角色拿得到、授得出这个能力。
  - 密钥出现在任何接口响应、日志、错误信息里。
  - 一个域名失败影响到别的域名，或者新证书没签下来就动了旧网站。
  - 本机实测删掉 / 改动用户现有的网站，或动了 8868 / 8878 / 8879 的反代。

## 约束（来自基座）

- 六边形分层：领域 + 用例 + 端口 + 内存实现进核心 crate `baserust-core`（不许 web / 数据库 / HTTP 依赖）；
  1Panel 客户端、TLS、加密、PG 仓储、HTTP 进主 crate 的 `adapters/`。
- 权限是代码里的闭集 `Permission`；owner 独占的放 `OWNER_ONLY`。不按账号写死。
- 存储用已有的 `ops` schema（`OPS_DB_HOST`，idm / ops 不拆账号、不审 RLS）。新表是全局表，不带 `tenant_id`。
- 不设任何环境变量也要能启动（内存模式）。
- 分进程：`/api/v1/admin/platform/` 与 `/api/v1/admin/auth/` 前缀分到 idm；新接口用 `/api/v1/admin/ops/...`，只挂在 app 进程（`Mount::App` / `Both`）。
- 后台任务都经 `Supervisor` 起；长任务用后台用途的连接池。
- 写操作 PUT 全量替换，不用 PATCH；闭集取值用 Rust 枚举（`closed-enums`）。

## 方案对比

1. **照搬 rust-tw 的结构，按基座约定重新落位（选这个）**：domain + application 合成核心 crate 的 `features/ops`，
   infrastructure + interface 进主 crate 的 `features/ops/adapters`。逻辑、测试几乎原样搬，风险最低；代价是核心里文件多。
2. 重写成基座 widget 那样的 model / ports / service 三文件：更"像"基座，但 880 行的执行流程和 1000+ 行测试要重新组织，
   等于重写一遍已经在 v2.5.1 上验证过的行为，回归风险高。
3. 独立 crate（`crates/ops`）：隔离最好，但基座目前只有 core 一个子 crate，架构测试和文档都按「核心 + 主 crate」写的，改动面更大。

## 决定

- **模块名**：`ops`（核心 `crates/core/src/features/ops/`，主 crate `src/features/ops/`）。与权限资源名、schema 名一致。
- **权限**：新增 `Permission::OpsManage`（`ops:manage`，平台级），加进 `OWNER_ONLY`。超管 = owner − OWNER_ONLY，自然拿不到；
  授角色的接口本来就授不出 owner。
- **启用条件**：服务端配了 `OPS_SECRET_KEY`（32 字节 base64）才能存 / 用面板密钥、才起后台执行器。
  - 偏离对话里的说法（「不挂接口、不显示菜单」），改为：**接口始终挂载**，没配主密钥时读设置返回 `master_key_configured: false`，
    写密钥、预览、提交返回 409 `master_key_missing`；前端页面显示「未启用」与配置说明。
    理由：OpenAPI 契约（快照、前端生成的类型与准入策略）不能随环境变量变；菜单本来就只对系统所有者（一个人）可见。
- **存储**：PG 实现写 `ops` schema（迁移 `migrations/ops/0003_*`）；没配 `OPS_DB_HOST` 用内存实现，**批量任务挺不过重启**（启动 WARN 写明）。
- **接口**（app 进程、admin 组，全部要 `ops:manage`）：
  - `GET /admin/ops/panel-settings`、`PUT /admin/ops/panel-settings`
  - `POST /admin/ops/panel-settings/test`、`POST /admin/ops/panel-settings/certificate`
  - `POST /admin/ops/site-batches/preview`、`POST /admin/ops/site-batches`、`GET /admin/ops/site-batches`、`GET /admin/ops/site-batches/{id}`
- **执行器**：提交后经通道交给后台执行器（Supervisor 管）；启动时把心跳超时的 running 批次标「已中断」。

## 照搬的规则（rust-tw 原样）

- 1Panel v2：`<地址>/api/v2`，头 `1Panel-Timestamp` / `1Panel-Token = hex(HMAC-SHA256(key, "1panel:"+ts))` /
  `1Panel-Signature-Version: hmac-sha256`；客户端不跟随跳转、不走代理、设连接与请求超时。
- 证书状态 init → applying → ready / applyError，用更新时间区分新旧结果；建 / 删网站异步，轮询到出现 / 消失；
  建证书应答丢失时按列表找回，不重建。
- 替换规则：先新后旧；旧站只挂该域名 → 删除重建，还挂别的 → 摘出（主域名被摘时改名为剩下第一个）；目录名冲突加 -2、-3；
  合并证书整批结束后判断去留并写明原因；「沿用已有证书」只建站。
- 心跳 15 秒；执行方 45 秒没续上自停；60 秒没心跳标「已中断」，记下每个域名停在哪一步。
- 安全：密钥 AES-256-GCM（12 字节 nonce + 密文）存库、主密钥在环境变量、接口不回传；面板自签证书走「读取指纹 → 信任」，
  之后只认这一张，没有「不校验」；反代地址必须在白名单；操作记录存 user_id + 账号名、无外键；
  `UNIQUE (status) WHERE status = 'running'` 兜底「同一时间一批」。

## 前端（basereact）

- 后台「运维」下两页：面板设置、批量建站（输入 → 预览 → 提交 → 进度 / 历史）。菜单按 operation 准入（只有 `ops:manage` 的人看得到）。
- 文案走 i18n（en-US 基准 + zh-CN）。类型从 `src/generated` 来，不手写平行类型。

## 测试与验收

- 核心：rust-tw 的 domain / application 测试（含假面板、随机测试）搬过来。
- 适配器：1Panel 客户端（假 HTTP 服务）、证书校验、加密、PG 仓储内存↔PG 对拍。
- 黑盒 HTTP：每个接口在 `tests/http_ops.rs` 登记；非 owner（超管）403。
- 本机实测：复用 `cert-demo-1panel`（127.0.0.1:27086）+ Pebble，测试域名 `*.localhost`，只建 / 删测试域名的站和证书。
  需要在面板里给基座另建一把 API 密钥（不复用 rust-tw 的）。

## 留给实现者

- 文件拆分、具体命名按基座「一个文件一个主要条目」。
- 前端页面的具体排版参考 rust-tw 的组件，用 cadenza-ui。
