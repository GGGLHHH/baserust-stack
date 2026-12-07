// 端到端测试用的后端启动器:先在 baserust/ 里编译,再在 e2e/ 里把它跑起来。
//
// 分两步、分两个目录是有意的:
// - 编译要在 baserust/ 里:rust-toolchain.toml 按当前目录生效,换个目录编就会用错工具链、把 target/ 整个重编一遍;
// - 运行要在 e2e/ 里:后端启动时读当前目录(及上级)的 .env,baserust/.env 是给本机开发用的,指着 pg / nats / minio ——
//   那些服务没起的话后端直接启动失败。这里没有 .env → 内存模式,零外部依赖,seed 自带 admin / pwd。
// 端口等参数走环境变量(BIND_ADDR 等),由 playwright.config.ts 传进来。
import { spawn, spawnSync } from 'node:child_process'
import path from 'node:path'
import process from 'node:process'
import { fileURLToPath } from 'node:url'

const e2eDirectory = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..')
const backendDirectory = path.resolve(e2eDirectory, '..', 'baserust')

const build = spawnSync('cargo', ['build', '--locked', '--bin', 'baserust'], {
  cwd: backendDirectory,
  stdio: 'inherit',
})
if (build.status !== 0) {
  process.exit(build.status ?? 1)
}

const targetDirectory = process.env.CARGO_TARGET_DIR ?? path.join(backendDirectory, 'target')
const executable = path.join(targetDirectory, 'debug', process.platform === 'win32' ? 'baserust.exe' : 'baserust')
const server = spawn(executable, [], { cwd: e2eDirectory, stdio: 'inherit' })

for (const signal of ['SIGINT', 'SIGTERM']) {
  process.on(signal, () => server.kill(signal))
}
server.on('exit', code => process.exit(code ?? 0))
