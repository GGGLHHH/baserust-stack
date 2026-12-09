import process from 'node:process'
import { fileURLToPath } from 'node:url'
import { defineConfig, devices } from '@playwright/test'

// 派生项目有自己的一套端口(总仓库的 .env.project):用例会复用端口上已有的服务,和底座用同一个端口就可能测到别的项目。
// 底座的 .env.project 里没有端口,用下面的缺省值;同名环境变量优先。
process.loadEnvFile(fileURLToPath(new URL('../.env.project', import.meta.url)))
// 端口避开日常开发用的 8137 / 7621:本机开着 `just dev` / `pnpm dev` 时也能跑。
const backendPort = Number(process.env.E2E_BACKEND_PORT ?? 18237)
const frontendPort = Number(process.env.E2E_FRONTEND_PORT ?? 17721)
const backendOrigin = `http://127.0.0.1:${backendPort}`
// 前端用 localhost 而不是 127.0.0.1:vite dev server 默认只绑 localhost 解析出来的那个地址(Windows 上是 ::1),写死 IPv4 会连不上。
const frontendOrigin = `http://localhost:${frontendPort}`
const isCi = Boolean(process.env.CI)
// E2E_BASE_URL:对着一个已经跑起来的整栈跑(比如 `docker compose up` 之后的 http://localhost),不自己起服务 ——
// 同一组用例顺带验证生产形态:nginx 网关、SSR 的生产构建、前后端同源。
const externalBaseUrl = process.env.E2E_BASE_URL

export default defineConfig({
  testDir: './tests',
  // 所有用例共用一个内存模式的后端(数据互相看得见),串行跑。
  fullyParallel: false,
  workers: 1,
  forbidOnly: isCi,
  retries: isCi ? 1 : 0,
  reporter: isCi ? [['github'], ['html', { open: 'never' }]] : 'list',
  use: {
    baseURL: externalBaseUrl ?? frontendOrigin,
    // 界面语言跟浏览器走:固定成英文,断言里的文案才稳定。
    locale: 'en-US',
    trace: 'retain-on-failure',
  },
  projects: [{ name: 'chromium', use: { ...devices['Desktop Chrome'] } }],
  // 本机:端口上已经有服务就直接复用(方便开着服务反复跑);CI 里一律自己起。给了 E2E_BASE_URL 就不起。
  webServer: externalBaseUrl !== undefined ? undefined : [
    {
      // 后端:内存模式,见 scripts/backend.mjs 的说明。冷启动要先编译整个后端,超时放宽。
      command: 'node scripts/backend.mjs',
      url: `${backendOrigin}/health`,
      env: { BIND_ADDR: `127.0.0.1:${backendPort}`, RUST_LOG: 'warn' },
      reuseExistingServer: !isCi,
      timeout: 20 * 60_000,
    },
    {
      // 前端:vite dev server,/api 由它代理到上面的后端(和日常开发同一条链路)。
      command: 'pnpm --dir ../basereact dev',
      url: `${frontendOrigin}/frontend/login`,
      env: { BACKEND_ORIGIN: backendOrigin, FRONTEND_DEV_PORT: String(frontendPort) },
      reuseExistingServer: !isCi,
      timeout: 3 * 60_000,
    },
  ],
})
