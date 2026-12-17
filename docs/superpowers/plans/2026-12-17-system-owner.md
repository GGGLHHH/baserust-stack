# 系统所有者(owner)实施计划

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 在 superadmin 之上加唯一、不可动的平台角色 `owner`,由它独占任免超管;超管变成可多个。

**Architecture:** 全部沿用现有授权模型:`RoleName` / `Permission` 闭集加变体,`Policy::require_platform_role_authority` 从「有平台角色就要 platform:roles」改成按目标最高平台角色分级;原来保护 superadmin 的「唯一 / 不可授撤 / 不可自删」规则整体移给 owner。前端只同步类型、显示名和按钮显隐。

**Tech Stack:** Rust(axum、utoipa、sqlx)、React + TypeScript(TanStack)、vitest、Playwright。

**Spec:** `docs/superpowers/specs/2026-12-17-system-owner-design.md`

## Global Constraints

- 角色 wire 串 `owner`,显示名「系统所有者」/「System owner」;权限 wire 串 `platform:superadmins`,平台级。
- 默认权限:owner = 全部平台级;superadmin = 平台级 − `OWNER_ONLY`;platform_admin = 平台级 − `OWNER_ONLY` − `SUPERADMIN_ONLY`;admin / user 不变。
- 分级:目标持 owner 或 superadmin → 要 `platform:superadmins`;持其他平台角色(含闭集外名字,fail-closed)→ 要 `platform:roles`;否则不额外要求。
- 不改 `rust-idm`,不加数据库迁移。
- 不提交、不推送(用户规则:提交 / 推送要单独开口)。在 `baserust`、`basereact` 各建本地分支 `feat/system-owner`。
- 各仓库现有检查全部要过:baserust 按 CI —— `cargo fmt --all -- --check`、`cargo clippy --workspace --all-targets --all-features -- -D warnings`、`cargo test --workspace`,外加 `just test-pg`(要 PG 容器,办法见记忆「baserust-stack 本机验证办法」);basereact fmt:check / lint / tsc / test / build;整栈 `scripts/e2e-stack.sh`。

## Review Focus

1. 超管 A 对超管 B 改密码 / 改角色 / 删号 / 改用户名 → 403(没有这条,层级形同虚设)。
2. 任何接口授出 / 撤掉 owner、owner 注销自己、超管把 owner 移出组织 → 403。
3. 老库升级:只有一个超管、seed 未声明 owner → 正常启动,只 WARN;超管权限不变。
4. 老 seed 里超管用户名过时(库里的超管已改名)→ 不新建第二个超管。
5. 平台管理员看不到 superadmin / owner 的编辑按钮,超管看不到 owner 的编辑按钮,所有者全都能管(自己的角色区除外)。

---

### Task 1: 授权核心(角色、权限、分级闸)

**Files:**
- Modify: `baserust/crates/core/src/kernel/authorization/role_name.rs`、`permission.rs`、`policy.rs`、`mod.rs`
- Test: `baserust/crates/core/src/kernel/authorization/tests.rs`

**Interfaces:**
- Produces: `RoleName::Owner`;`Permission::PlatformSuperadmins`;`pub const OWNER_ONLY: [Permission; 1]`;
  `pub fn platform_authority_required(raw_role_names: &[String]) -> Option<Permission>`(role_name.rs,随 `holds_platform_role` 导出);
  `Policy::require_platform_role_authority` 签名不变,内部改用它。

- [ ] 写失败测试:`owner_defaults_are_all_platform_permissions`、`superadmin_lacks_owner_only`、`platform_admin_lacks_owner_and_superadmin_only`、
  `authority_required_is_tiered`(`["owner"]`/`["superadmin"]` → `Some(PlatformSuperadmins)`;`["platform_admin"]`/`["legacy_x"]` → `Some(PlatformRoles)`;`["admin"]`/`[]` → `None`)、
  `superadmin_cannot_act_on_superadmin`(Policy 用默认权限:superadmin 对目标 `["superadmin"]` → Forbidden,owner → Ok)。
- [ ] 运行 `cargo test -p <core crate> authorization`,确认失败。
- [ ] 实现:闭集加变体并补 `ALL`、`as_str`、`scope`、`display_name`、`default_permissions`、`resource`(`platform`)、`action`(`superadmins`)、`scope`(Platform)、`description`;`Permission::ALL` 长度 22。
- [ ] 运行测试通过;`cargo clippy` 无新告警。

### Task 2: 账号、资料、注销接口改保护 owner

**Files:**
- Modify: `baserust/src/features/users/adapters/http/routes.rs`、`src/features/auth/adapters/http/routes.rs`、`src/features/profile/adapters/http/routes.rs`、`src/infra/operation_permissions.rs`、`src/app/account_guard.rs`(注释)
- Test: 同文件内单测;`baserust/tests/http_users.rs`、`tests/http_auth.rs`、`tests/http_profile.rs`、`tests/profile_api.rs`、`tests/http_platform_admin.rs`;OpenAPI 快照

**Interfaces:**
- Consumes: Task 1 的 `RoleName::Owner`、`Permission::PlatformSuperadmins`。
- Produces: `fn assert_owner_untouched(current: &[String], new: &[String]) -> Result<(), AppError>`;`fn grantable_in_catalog(role: RoleName, can_grant_platform: bool, can_grant_superadmin: bool) -> bool`。

- [ ] 写失败测试:`owner_is_never_granted_or_revoked`(替换原 superadmin 版本);`catalog_hides_owner_and_tiers_superadmin`;
  HTTP:owner 任命 / 撤销超管 200,超管任命超管 403,超管重置另一超管密码 403,平台管理员对超管任何写 403,owner 注销自己 403,超管注销自己 204,超管 `PUT /profiles/{owner_id}` 403、owner 200。
- [ ] 运行确认失败。
- [ ] 实现:`assert_superadmin_untouched` → `assert_owner_untouched`;目录过滤 owner 永不、superadmin 要 `platform:superadmins`、其余平台角色要 `platform:roles`;注销自己的特判改看 owner;改用户名的注释改指 owner;app `PUT /profiles/{id}` 改要 `PlatformSuperadmins`,`operation_permissions.rs` 同步;各处「superadmin 独占 / 只有一个」的注释与 OpenAPI 描述改成新口径。
- [ ] 测试通过;`cargo insta review` 或等价方式更新 OpenAPI 快照并核对差异只含预期内容。

### Task 3: seed 与启动校验

**Files:**
- Modify: `baserust/src/app/seed.rs`、`src/app/app_state.rs`、`src/app/mock_data.rs`、`baserust/seed.toml`、`baserust/seed.prod.toml.example`、`scripts/prod/init.sh`
- Test: `baserust/src/app/seed_tests.rs`、`tests/seed_log_level.rs`

**Interfaces:**
- Produces: `pub async fn ensure_single_owner(users: &dyn UserRepo) -> anyhow::Result<()>`(替换 `ensure_single_superadmin`,`app_state.rs` 调用处同改);`UserSeed::declares_owner()`。

- [ ] 写失败测试:seed 声明 owner 给两个账号 → 报错含「owner 只能有一个」;库里已有别的 owner,seed 再授 → 报错;库里两个 owner → `ensure_single_owner` 拒绝;
  seed 声明两个 superadmin → 成功;owner 声明过时(库里唯一 owner 改了名)→ 跳过不新建;
  superadmin 声明的账号不存在且库里已有超管 → 跳过不新建、WARN;库里没超管时照常新建;一个账号同时声明 owner 与 superadmin → 成功;
  没有任何 owner → 启动成功并 WARN;mock 声明 owner → 报错,声明 superadmin → 成功。
- [ ] 运行确认失败。
- [ ] 实现:唯一性与 `ensure_sole_*` / `stale_*` / 0 个时的 ERROR 提示从 superadmin 移到 owner(`superadmin_holders` 泛化成按角色名取持有者);superadmin 新增「声明账号不存在且已有超管 → 跳过」;
  `seed.toml` 加 `owner` 账号(`pwd`,默认组织 admin,display_name「System Owner」)并改头注释;prod 模板与 `init.sh` 引导账号改为 owner。
- [ ] 测试通过。

### Task 4: 组织成员的 `manage_permission`

**Files:**
- Modify: `baserust/crates/core/src/features/tenants/model.rs`、`tenant_admin_service.rs`、`baserust/src/features/tenants/adapters/http/dto.rs`、`routes.rs`(注释)
- Test: `tenant_admin_service_tests.rs`、`tests/http_tenants.rs`

**Interfaces:**
- Consumes: Task 1 的 `platform_authority_required`。
- Produces: 成员读模型与 `MemberView` 新增 `manage_permission: Option<Permission>`(OpenAPI 里引用现有 `Perm` schema);`holds_platform_role` 保留不变。

- [ ] 写失败测试:成员列表里 owner / superadmin 成员 → `platform:superadmins`,平台管理员 → `platform:roles`,普通成员 → null;单个成员读取同样。
- [ ] 运行确认失败。
- [ ] 实现:把 `platform_role_holders` 的 `HashSet<Uuid>` 换成 `HashMap<Uuid, Vec<String>>`(按名列持有者时记下角色名),由此同时得出 `holds_platform_role` 与 `manage_permission`;仍是一次按名批量查,不逐个查。
- [ ] 测试通过;更新 OpenAPI 快照。

### Task 5: 前端

**Files:**
- Modify: `basereact/src/generated/api-types.d.ts`(重新生成)、`src/business/user/roles.ts`、`src/i18n/locales/{zh-CN,en-US}/common.json`、用到 `canManageMember` 的成员表格
- Test: `src/business/user/roles.test.ts`、`src/routes/admin/_shell/-members.test.tsx`

**Interfaces:**
- Consumes: Task 2/4 的 OpenAPI(`RoleName` 含 `owner`,`Perm` 含 `platform:superadmins`,`MemberView.manage_permission`)。
- Produces: `canManageAccount(target, permissions)` 按分级;`canManageMember(member: Pick<MemberView,'manage_permission'>, permissions)`;`rolesEditable` 看 owner。

- [ ] 写失败测试:`canManageAccount` —— 目标 `['owner']` 只认 `platform:superadmins`,`['superadmin']` 同,`['platform_admin']` 认 `platform:roles`,普通账号恒 true;`canManageMember` —— null 恒 true,否则看是否持有;`rolesEditable(['owner'])` false、`(['superadmin'])` true。
- [ ] 运行确认失败。
- [ ] 实现:按 baserust 的生成方式重新生成类型(`pnpm generate` 或项目里的等价命令);`ROLE_LABEL_KEYS` / `IS_PLATFORM_ROLE` 加 owner;分级表与后端同口径;i18n 加 `users.roles.owner`。
- [ ] fmt:check、lint、tsc、test、build 全过。

### Task 6: 文档与整体验证

**Files:**
- Modify: `scripts/prod/README.md`(新增「升级到系统所有者」,含先核对超管用户名、回滚前需把超管清到一个)、根 `README.md` 与 `baserust/README.md` 的角色说明、`docs/new-project.md` 若提及

- [ ] 全仓库搜「superadmin 独占」「只能有一个」「只有 superadmin」等措辞,逐处改成新口径(owner 独占任免超管)。
- [ ] baserust:CI 同款 fmt / clippy / `cargo test --workspace` / `just test-pg` 全过。
- [ ] basereact:全部检查通过。
- [ ] 整栈 `scripts/e2e-stack.sh` 通过;另用开发 seed 手动走一遍:owner 登录任命 `admin` 为超管、超管登录看不到 owner 的编辑按钮。
- [ ] 请一个独立审阅代理对两个分支做整体审查,修掉确认的问题。
