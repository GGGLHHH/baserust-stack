import type { Page } from '@playwright/test'
import { expect, test } from '@playwright/test'

// 整栈冒烟:浏览器 → 前端(SSR + 路由守卫)→ /api 代理 → 后端(鉴权、会话 cookie、统一错误契约)。
// 只钉「这几个仓库拼在一起还能用」的主干,细节各仓库自己的测试覆盖。
// 账号是 baserust/seed.toml 里的开发账号(内存模式启动时自动建好)。

const ADMIN = { identifier: 'admin', password: 'pwd' }
const USER = { identifier: 'user', password: 'pwd' }
const ME = '/api/v1/frontend/auth/me'
const ADMIN_ME = '/api/v1/admin/auth/me'

// 提交按钮在页面脚本接管(水合)之前是禁用的,click 会自动等到它可点 —— 不用自己判断水合完没完。
async function submitLogin(page: Page, credentials: { identifier: string, password: string }) {
  await page.locator('input[name="identifier"]').fill(credentials.identifier)
  await page.locator('input[name="password"]').fill(credentials.password)
  await page.getByRole('button', { name: 'Login', exact: true }).click()
}

test('接口经前端代理可达,未登录是统一错误契约的 401', async ({ request }) => {
  const response = await request.get(ME)
  expect(response.status()).toBe(401)
  expect(await response.json()).toMatchObject({ code: 'unauthorized' })
})

test('后台:未登录访问被带到登录页', async ({ page }) => {
  await page.goto('/admin/home')
  await expect(page).toHaveURL(/\/admin\/login$/)
  await expect(page.getByText('Login to your account', { exact: true })).toBeVisible()
})

test('后台:密码错误留在登录页,不发会话', async ({ page }) => {
  await page.goto('/admin/login')
  await submitLogin(page, { ...ADMIN, password: 'wrong-password' })
  // 错误提示出现后仍在登录页,接口仍是未登录。
  await expect(page.locator('[data-sonner-toast]')).toBeVisible()
  await expect(page).toHaveURL(/\/admin\/login$/)
  expect((await page.request.get(ME)).status()).toBe(401)
})

test('后台:登录后进首页,能打开 widgets 页,浏览器带上了会话 cookie', async ({ page }) => {
  await page.goto('/admin/login')
  await submitLogin(page, ADMIN)
  await expect(page).toHaveURL(/\/admin\/home$/)

  // httponly cookie 已经在浏览器里:同一个上下文直接调后台接口就是已登录。
  const me = await page.request.get(ADMIN_ME)
  expect(me.status()).toBe(200)
  expect(await me.json()).toMatchObject({ username: 'admin' })
  // 后台会话是后台的:公开站那一边仍是未登录。
  expect((await page.request.get(ME)).status()).toBe(401)

  await page.goto('/admin/widgets')
  await expect(page).toHaveURL(/\/admin\/widgets/)
  // 列表是登录后才取得到的数据(租户级 widgets:read):表格出来 = 路由守卫、鉴权、代理、仓储整条链路都通。
  await expect(page.getByLabel('Widgets table')).toBeVisible()
  await expect(page.getByRole('columnheader', { name: 'Created by' })).toBeVisible()
})

test('公开站:登录后进首页,账号密码不进地址栏', async ({ page }) => {
  // 这个登录页是服务端渲染的:表单在脚本接管之前就在页面上。回归点 —— 那时点提交曾经是原生 GET,
  // 地址栏变成 /frontend/login?identifier=…&password=…。
  const visited: string[] = []
  page.on('framenavigated', frame => visited.push(frame.url()))

  await page.goto('/frontend/login')
  await submitLogin(page, ADMIN)
  await expect(page).toHaveURL(/\/frontend\/home$/)
  expect(visited.filter(url => url.includes('password='))).toEqual([])
})

test('同一个浏览器里后台、公开站各登各的账号,互不顶掉', async ({ page }) => {
  await page.goto('/admin/login')
  await submitLogin(page, ADMIN)
  await expect(page).toHaveURL(/\/admin\/home$/)

  await page.goto('/frontend/login')
  await submitLogin(page, USER)
  await expect(page).toHaveURL(/\/frontend\/home$/)

  expect(await (await page.request.get(ME)).json()).toMatchObject({ username: 'user' })
  expect(await (await page.request.get(ADMIN_ME)).json()).toMatchObject({ username: 'admin' })
  // 后台页面照常可用(没被公开站的登录顶回登录页),它调的前台接口(我的权限、租户……)用的也是后台会话。
  await page.goto('/admin/widgets')
  await expect(page).toHaveURL(/\/admin\/widgets/)
  await expect(page.getByLabel('Widgets table')).toBeVisible()
})

test('后台:超管能改别人的资料,刷新后还在', async ({ page }) => {
  // 账号在 idm 进程、资料在 app 进程:只有分进程部署(just e2e-stack / 线上)才会走「app 问 idm 要账号的平台角色」。
  // 回归点 —— 这几个接口曾经挂在 /admin/auth 下,分进程时被转给 idm 而 404,编辑页显示成「还没填资料」。
  await page.goto('/admin/login')
  await submitLogin(page, { identifier: 'superadmin', password: 'pwd' })
  await expect(page).toHaveURL(/\/admin\/home$/)

  const users = await page.request.get('/api/v1/admin/auth/users?username=user')
  const body = (await users.json()) as { items: { id: string, username: string }[] }
  const target = body.items.find(item => item.username === USER.identifier)
  const name = `Smoke ${Date.now()}`
  await page.goto(`/admin/users/${target?.id}/edit`)
  await page.getByLabel('Display name').fill(name)
  await page.locator('form', { has: page.getByLabel('Display name') }).getByRole('button', { name: 'Save' }).click()
  await expect(page.locator('[data-sonner-toast][data-type="success"]')).toBeVisible()
  await page.reload()
  await expect(page.getByLabel('Display name')).toHaveValue(name)
})
