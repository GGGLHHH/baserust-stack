# 系统所有者(owner)角色设计

日期:2026-12-17 · 状态:用户已认可(「可以,推进把」);实施中用户追加:运维(`ops:read`)从超管收回交给所有者

## 意图

在现有平台角色 `superadmin`(超级管理员)之上,加一个权力最大的「系统所有者」。
今天超管是系统里唯一、不可动的那个人;以后这层身份交给所有者,超管变成**可以有多个、由所有者任免**的角色。

## 目标

- 新增平台角色 `owner`(显示名「系统所有者」/ en「System owner」),全系统**最多一个**,只在 seed 里声明,任何接口都授不出、撤不掉、删不掉。
- 所有者独占两项权限:任免超管并管理持超管角色的账号(新权限 `platform:superadmins`),以及运维 / 系统监控(`ops:read`,从超管收回,用户追加)。
- 超管可以有多个,由所有者在后台「账号」页任命 / 撤销;超管保留登录日志、任命平台管理员、管理平台管理员账号,系统监控交给所有者。
- 所有者的账号只有它本人能改。

## 非目标

- 不做角色的动态增删,也不做「在后台改角色的权限」(那是另一件事,见上一轮讨论)。
- 不改租户角色(`admin` / `user`)和租户级权限。
- 不改 `rust-idm`:它只在注释和测试里提到 superadmin,角色是消费方(baserust)的闭集,idm 不需要发版。
- 所有判定只认权限点,不按角色名放行(标准 RBAC);看角色名的地方只针对**被操作的对象**(所有者不可授撤、防接管分级、seed 唯一性)。

## 反目标(做成这样就算失败)

- 超管之间能互相改密码、降权、删号(等于没有层级)。
- 任何接口能造出第二个所有者,或把唯一的所有者降掉 / 删掉 / 改掉用户名锁在门外。
- 已有部署升级后起不来,或现有超管丢了权限。

## 方案比较

| 方案 | 做法 | 取舍 |
|---|---|---|
| A. 只改显示名 | 把 superadmin 显示成「系统所有者」 | 几乎零改动,但没有新层级,超管仍只能有一个 |
| **B. 新增 owner 角色(选定)** | 闭集加 `Owner`,唯一性 / 不可动从 superadmin 移给 owner;新增 owner 独占权限任免超管 | 真正多一层;改动中等(约二三十个文件),全部沿用现有「平台角色 + 独占权限 + 防接管闸」的套路 |
| C. 在 superadmin 上加「所有者」标记 | 不加角色,给某个超管账号打标 | 绕开了角色 / 权限体系,判定散落各处,和现有设计风格冲突 |

用户选 B。

## 设计

### 角色与权限(`crates/core/src/kernel/authorization/`)

- `RoleName::Owner`,wire 串 `owner`,作用域 Platform,显示名「系统所有者」;`ALL` 补上。
- 新权限 `Permission::PlatformSuperadmins`,wire 串 `platform:superadmins`,平台级,说明「任免超级管理员,管理持超管角色的账号(系统所有者独占)」。
- 新常量 `OWNER_ONLY = [PlatformSuperadmins, OpsRead]`,`SUPERADMIN_ONLY` 变为 `[AuditRead, PlatformRoles]`。默认权限:
  - owner = 全部平台级权限;
  - superadmin = 全部平台级权限 − `OWNER_ONLY`;
  - platform_admin = 全部平台级权限 − `OWNER_ONLY` − `SUPERADMIN_ONLY`;
- 迁移 `app/0009_owner_takes_ops`:删掉已有部署里 superadmin → `ops:read` 的映射(seed 只补不删);down 加回。
  - admin / user 不变。
- owner 和 superadmin 一样,租户级权限要靠在组织里兼任 `admin`(seed 声明)。

### 防接管闸改成分级(`Policy::require_platform_role_authority` 及其调用处)

按目标账号**现有**的(以及要授出的)平台角色里**最高**的那个决定操作者要什么权限:

| 目标持有 | 操作者须持 |
|---|---|
| owner 或 superadmin | `platform:superadmins`(只有所有者;所有者唯一,所以动所有者账号 = 只有它本人) |
| platform_admin,或闭集外的平台角色名(fail-closed) | `platform:roles` |
| 无平台角色 | 不额外要求 |

这一道闸已经被账号管理(建号、改信息、后台改资料、重置密码、删号、改角色)和组织成员(改角色、移出)共用,改它一处即全部生效。前端 `canManageAccount` 按目标的 `roles` 同步成同一张表。

两处不经过这道闸,单独处理:

- **app 进程的 `PUT /profiles/{id}`**(按 id 改别人资料):这个接口查不到目标的角色,现在一律要 `platform:roles`。改成一律要 `platform:superadmins`,即只有所有者能经它改别人资料。前端不用这个接口(后台改资料走 `PUT /admin/auth/users/{id}/profile`,那条经分级闸),所以超管实际不损失能力。OpenAPI 说明(`operation_permissions.rs`)与快照同步。
- **组织成员列表 `MemberView`**:现在只有 `holds_platform_role: bool`,前端分不出级别。**保留**这个字段(兼容派生项目),**新增** `manage_permission: Option<Permission>`:后端用和分级闸同一个函数算出「管这个成员额外需要的权限」(不需要额外权限时为 null);前端 `canManageMember` 改成「为 null,或调用者持有它」,不再自己维护分级表。批量查询沿用 `platform_role_holders` 的做法(先挑角色名,再按名列持有者),不逐个查。

### 不可动的身份从 superadmin 移给 owner

现在专门保护 superadmin 的规则,全部改成保护 owner:

- `assert_superadmin_untouched` → `assert_owner_untouched`:建号带 owner、给人加上或去掉 owner → 403。
- 角色目录(`GET /roles`):owner 永不出现;superadmin 只对持 `platform:superadmins` 的调用者出现;platform_admin 仍只对持 `platform:roles` 的出现。
- 注销自己(auth routes):owner 不能注销自己(原来是 superadmin)。superadmin 以后可以像平台管理员一样注销自己。
- 改用户名锁门的保护(users routes 约 237 行):对象改成 owner。
- 前端 `rolesEditable`:owner 的角色区不出现(原来是 superadmin)。

### seed 与启动校验(`src/app/seed.rs`、`app_state.rs`、`mock_data.rs`)

- 唯一性从 superadmin 移给 owner:seed 声明 owner 给多于一个账号 → 报错;库里已有别的账号持 owner 时 seed 不再授出;
  启动不变量 `ensure_single_superadmin` → `ensure_single_owner`(库里持 owner 的存活账号 > 1 → 拒绝启动)。
- superadmin 不再有数量限制,seed 可以声明给多个账号;但 seed **只在全新部署时**(库里既没有所有者也没有超管)授超管:之后已有账号不补授、库里不存在的超管账号也不新建(两轮审阅发现:否则所有者撤掉 / 删掉的超管会在重启时被 seed 加回来或用旧密码重建)。库里不存在的账号即使同时声明了 owner + superadmin 也整条跳过(防按旧用户名新建所有者账号);另建所有者账号写只有 owner 的一条。mock 不许声明 owner / superadmin。
- **没有所有者也能启动**:库里和 seed 里都没有 owner 时只打一条 WARN(说明此时没人能任免超管),不拒绝启动 —— 已有部署不改 seed 也能升级。
- 一个账号可以同时持 owner 和 superadmin(owner ⊇ superadmin,无害)。这让升级时可以直接把现在的超管账号在 seed 里加上 owner。
- 「过时声明」防护(`stale_superadmin_declaration`):对 owner 保持现在的语义(库里已有唯一的 owner、却不是声明的账号 → 警告并跳过)。
  对 superadmin 改成:**声明的账号在库里不存在、而库里有这份 seed 没声明的超管** → 警告并跳过,不新建这个账号(实施时细化:否则首次部署声明多个超管只能建出第一个)。
  理由:老部署的 `seed.prod.toml` 可能还写着超管改名前的用户名,没有这条,升级后第一次启动会凭空新建一个超管。
  代价:新超管主要由所有者在后台任命;seed 只负责首次部署时建出来。
- mock 演示账号:禁止声明 owner(原来禁止 superadmin),superadmin 放开。
- 权限表:`role_permissions` 仍按 `ON CONFLICT DO NOTHING` 引导,新角色 owner 会补上默认行;superadmin 的 `ops:read` 由迁移 0009 删掉。

### 默认数据

- 开发 `seed.toml`:新增账号 `owner` / `pwd`,`platform_roles = ["owner"]`,默认组织兼任 `admin`,display_name「System Owner」;原 `superadmin` 账号保留为超管。
- `seed.prod.toml.example` 与 `scripts/prod/init.sh`:新部署的引导账号改成 owner(用户名 `owner`),由它在后台任命超管;模板注释里写明超管可在 seed 声明多个或后台任命。

### 前端(`basereact`)

- 重新生成 `src/generated/api-types.d.ts`(`RoleName` 多出 `owner`,`Perm` 多出 `platform:superadmins`)。
- `business/user/roles.ts`:`ROLE_LABEL_KEYS` / `IS_PLATFORM_ROLE` 加 owner;`canManageAccount` / `canManageMember` 按上面的分级表;`rolesEditable` 改看 owner。
- i18n:`users.roles.owner` 中文「系统所有者」、英文「System owner」。
- 账号列表的角色筛选自动包含 owner(来自 `PLATFORM_ROLE_NAMES`)。

### 文档

- `scripts/prod/README.md`:新增「升级到系统所有者」一节 —— **先核对** `seed.prod.toml` 里超管条目的用户名和库里的真名一致(超管可能改过名),再给一个账号加 `platform_roles` 里的 `owner`(可以就是现在的超管账号),重启;不加也能起,但没人能任免超管。回滚说明:降回旧版前,旧版要求超管唯一,多个超管会让旧版拒绝启动,需先清理。
- `seed.toml` / 模板头注释、README 的角色说明、OpenAPI 描述里「superadmin 独占 / 只有一个」的措辞同步更新,OpenAPI 快照随之更新。

## 留给实现者决定

- 测试的具体组织方式(沿用现有 `tests.rs`、`seed_tests.rs`、users routes 单测、HTTP 集成测试、前端 `roles.test.ts` 的位置和风格)。
- 各处中文措辞的细节。
- 是否顺手把 `ensure_single_owner` 的提示信息里的 SQL 指引写进 README(建议写)。

## 我替用户做的判断(请重点看)

1. 超管之间**不能**互相管账号(改密码 / 降权 / 删号都要所有者)。
2. 没有所有者时**照常启动**,只警告。
3. 一个账号可以同时是所有者和超管。
4. 开发 seed 新增独立的 `owner` 账号;生产模板的引导账号从 superadmin 改成 owner。
5. 超管以后可以注销自己。超管经后台「账号」页也动不了**自己**的账号(和动别的超管同一道闸),资料 / 密码 / 用户名走个人页 `/me`。
6. 按 id 改别人资料的 app 接口只给所有者;超管走后台接口(经分级闸)。
7. 库里已有超管时,seed 不再为不存在的账号新建超管(防升级时多出一个)。
8. 组织成员接口新增 `manage_permission` 字段,旧的布尔字段保留。
9. seed 只在全新部署时授超管,所有者撤掉 / 删掉的超管不会被重启加回来(平台管理员仍是「只补不删」,未改)。
10. 迁移 0009 的回退脚本一并删掉 owner 的权限映射和 `platform:superadmins`,回滚后旧版里不会出现看不见的「第二个超管」。
