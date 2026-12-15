# 前端 lint / 格式化换成 Oxlint + Oxfmt:设计与计划

日期:2026-12-15。范围:先 basereact,全绿后再做 cadenza。状态:已完成并合并(basereact #14、cadenza #30)。派生项目(cardlock)暂不同步,等用户决定。

## 为什么

和 Rust 那边(clippy + rustfmt)对齐:规则尽量严、一律报错、格式由工具定,不靠人记。实测(basereact,临时副本):

- 现状 ESLint 约 15 s + `tsc` 约 5 s;typescript-eslint strict 档 71 条里有 36 条没开;没有行宽约束。
- Oxlint 带类型检查和 JS 插件约 4 s,同一批 strict 规则在 TS 文件上的结果和 ESLint 基本一致。
- typescript-eslint 正式支持只到 TypeScript 6.0;Oxlint 的类型后端基于 TypeScript 7。

## 考虑过的做法

| 做法 | 取舍 |
|---|---|
| **A. Oxlint + Oxfmt(选定)** | 快、严;Oxfmt 未到 1.0、Oxlint 的 JS 插件是 alpha,所以版本写死 |
| B. ESLint strict + Oxfmt | 最成熟;更慢,TypeScript 7 要等 |
| C. Oxlint + 少量 ESLint | 覆盖最全;两套配置 |

## 定下的约束

- `oxlint`、`oxfmt`、`oxlint-tsgolint` 用精确版本,不写 `^`。类型后端用 tsgolint(稳定版),不用还在 rc 的 tsrs。
- 格式:行宽 100(和 rustfmt 的 max_width 一致)、无分号、单引号(含 JSX)、箭头函数单参数不加括号、排序 import 和 Tailwind 类名。
- lint:correctness / suspicious / perf / pedantic 全开为 error,加 typescript-eslint strict + stylistic(类型感知)。关掉的每一条都写原因。不用 warn。
- 压规则只能用行内 `oxlint-disable-next-line 规则 -- 原因`,用不上的禁用注释要报错。
- tsconfig 打开 `noUncheckedIndexedAccess`、`exactOptionalPropertyTypes`、`noPropertyAccessFromIndexSignature`、`noImplicitOverride`、`noImplicitReturns`。
- 不动:`src/generated`、`src/routeTree.gen.ts`、`src/components/ui`(sha256 钉住)。
- 整改不改变行为;行为真有问题的单独列出来。自动修复之后必须过 `tsc` 和测试(实测 `prefer-set-has` 的自动修复改坏过类型)。

## 不做

- 不换 TypeScript 7,不引入 Biome,不改业务功能。
- 已知会丢:`react/no-leaked-conditional-rendering`(要类型信息,Oxlint 的 JS 插件拿不到)。

## 步骤

每步的验收都是:`pnpm lint && pnpm fmt:check && pnpm tsc && pnpm test` 全绿(第 1 步除 lint)。

- [x] 1. basereact:装工具、写 `oxfmt.config.ts`,全仓格式化一次(提交时单独成一个提交)
- [x] 2. basereact:写 `oxlint.config.ts`;往代码里逐条放违规,确认 Tailwind、React、类型感知、禁用注释这几类都真的会报
- [x] 3. basereact:整改存量
- [x] 4. basereact:打开 tsconfig 严格项并整改
- [x] 5. basereact:去掉 ESLint,更新 scripts、CI、`.vscode`、README、AGENTS.md / CLAUDE.md;`pnpm build` 和 stack 的 e2e
- [x] 6. cadenza:同样的五步,另外核对发布产物(publint、体积预算、typecheck)
- [x] 7. 派生项目(cardlock)的同步说明:先用同一份配置格式化,再合底座

## 做完以后:和计划不一样的地方

- **cadenza 的 tsconfig 少开两项**。`exactOptionalPropertyTypes`:钉住哈希的 shadcn 源码在它下面有 3 处编译错误,
  又不能改;而且要动约 80 个已发布的 props 类型。`noPropertyAccessFromIndexSignature`:它要求写 `process.env['NODE_ENV']`,
  而点号写法才是各家打包器都会静态替换的。docs 站有自己的 tsconfig,没跟着改。
- **cadenza 比 basereact 多关几条 lint**,原因都写在它的 `oxlint.config.ts` 里。主要是 `no-unsafe-type-assertion`
  (泛型组件在接缝处收窄类型,约 100 处)和几条会改变已发布 DOM 的无障碍规则。
- **cadenza 保留了 Tailwind 长类名换行**,要配 `strictness: 'loose'`:默认的严格模式在行宽边界上会和 oxfmt 互相改来改去。
- **派生项目不能「先格式化再合」**:实测冲突更多。正确顺序写在 `docs/new-project.md`。
- `scripts/resolve-stack.mjs` 改成了 TypeScript,命令 `pnpm resolve-stack` 不变。

- **VS Code 里也是零报错**(2026-12-15 用真实的扩展和个人设置,把两个仓库的文件逐个打开验证过)。为此加的东西:
  - `packages/ui/src/tsconfig.json`(cadenza):只给编辑器用,不检查两个不能改的 shadcn 文件。
  - 项目的 `.vscode/settings.json` 盖过几项个人设置:保存时只做安全修复(`oxc.fixKind`)、边写边检查(`oxc.lint.run`)、
    `source.fixAll` 打开。个人设置里写了 `never` / `onSave` 时,按保存不会修 lint。
  - 多根工作区里,schema 域名信任和 Tailwind 排除目录只认 `baserust-stack.code-workspace`。

- **cadenza 的提交前钩子改成跑 `scripts/fix-staged.mjs`**:nano-staged 会并行跑同一组里的命令(两个工具同时改一个文件),
  还把文件名全拼进一条命令,Windows 上几百个文件就超长。脚本先 lint 再格式化,分批跑。

- **2026-12-16 把共用的规则抽成了 npm 包 `@gedatou/cadenza-oxc`**(cadenza #38,源码 `packages/oxc`,和 cadenza 同一个版本号)。
  入口:`oxlint`(所有前端)、`oxlint-app`(再加 TanStack、`@/` 导入、主题颜色)、`oxfmt`、`tsconfig`。ESLint 插件由包自带。
  - 只搬家:抽之前和之后生效的规则逐条对过,cadenza 615 条没有差别,basereact 621 条里只有一条的提示语从中文变成英文。
  - 包不构建,源文件直接发布:格式检查和提交前钩子在构建之前就要读配置。
  - `ignorePatterns` 留在各项目里:Oxlint 不从 `extends` 继承它。`oxlint`、`oxlint-tsgolint`、`oxfmt` 是确切版本的 peer,要一起升。

实测发现、没有顺手改的:登录页「忘记密码」是 `href='#'` 的占位链接,点了没有反应。

## 容易出事的地方

- 调整 import 顺序会改变有副作用的模块的加载顺序(样式、测试 setup)。
- Tailwind 类名重排不能改变 `cn()` 合并的结果。
- `exactOptionalPropertyTypes` 会影响 cadenza 对外的 props 类型:使用方传 `undefined` 不能变成编译错误。
- `vi.mock` 的提升和 import 排序的相互作用。
- 派生项目下一次同步底座时的冲突。
