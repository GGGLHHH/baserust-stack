# 一键部署、备份恢复与数据迁移

前端 + 后端 + nginx 打成**离线部署包**:本机构建镜像,服务器上传一个目录、执行一条 `bash`,
不用 GitHub、不用 Docker Hub(第三方镜像也一起导出)。生产是**单机 docker compose**。

## 三步

| # | 在哪 | 命令 | 做什么 |
|---|---|---|---|
| 1 | 本机,只做一次 | `./scripts/prod/init.sh --name <项目名> --port <端口>` | 生成 `.env.prod`(全部随机密码)、JWT 密钥对、系统所有者 + 默认超管两个账号(密码只打印这一次) |
| 2 | 本机,每次发版 | `./scripts/prod/build.sh`(首次部署用 `--all`) | 构建镜像、导出有变化的镜像、生成部署包,要上传的东西都在 `prod/update/` |
| 3 | 服务器 | 把 `prod/update/` 整个传到一个**新的空目录**,进去用 root 执行 `bash <项目名>-deploy_<时间>.run` | 载入镜像 → 升级时先备份数据库 → 装配置到 `/opt/<项目名>/prod` → 补齐数据库 role → 启动、等健康检查、经网关请求一遍 → 装每日备份 |

`just prod-init ...` / `just prod-build ...` 是同样的命令。首次部署和升级都是第 3 步这一条。
部署完按提示删掉上传的目录:部署包里有明文 `.env` 和 JWT 私钥(`.run` 会先把自己改成只有 root 能读,解包也是)。

| 在服务器的 `/opt/<项目名>/prod` 里 | |
|---|---|
| `bash rollback.sh` | 退回上一版,见[回滚](#回滚) |
| `bash backup.sh` | 手动备份一次(每天自动跑一次),见[备份与恢复](#备份与恢复) |
| `bash restore.sh <备份目录>` | 从备份恢复 |

### init.sh

```bash
./scripts/prod/init.sh                                   # 项目名 baserust,nginx 端口 8080
./scripts/prod/init.sh --name shop --port 8081 --domain admin.example.com
```

- 生成的 `.env.prod`、`prod-secrets/`(JWT 密钥、系统所有者和默认超管账号)都在 `.gitignore` 里。**备份它们**:服务器上的数据备份不含这些,
  包里的密码和密钥都从这里来,丢了只能 `--force` 全部换一遍(数据不受影响,所有人要重新登录)。
- **`--bind`**:nginx 端口绑在服务器的哪个地址,缺省 `127.0.0.1`(1Panel 就在同一台服务器上的装法),见下面「HTTPS 和端口」。
- 模板是 `baserust/.env.prod`,每个 `CHANGE-ME` 换成随机值;MinIO 的 root 账号和 app 用的 S3 凭据自动设成同一对。
  格式有要求的密钥在模板里写成占位(写法同下面「项目钩子」),同样生成随机值。
- 要改配置就改 `.env.prod`,重新打包部署。**不要在服务器上直接改 `.env`**:每次部署都会被包里的覆盖。
- 同一台服务器部署多个项目:项目名、端口各不相同即可(compose 项目名、目录、容器名、自家镜像名都按项目名区分)。
- 已经有 `.env.prod` 时会拒绝覆盖;`--force` 重新生成全部密码和密钥(已部署的服务器要重新部署)。
- **底座升级加了新配置项**(如多租户拆出的 `*_DB_OWNER_*` / `*_DB_SYSTEM_*` 数据库账号):`--add-missing`
  只把模板里有、`.env.prod` 里没有的键追加进去(`CHANGE-ME` 换成随机值),已有的密码一个不动;然后重新打包部署。
  会改变现有部署行为的两项(`NGINX_BIND`、`RATE_LIMIT_ENABLED`)按「和原来一样」补上,并提示你看一眼要不要改。
  缺 `NGINX_PORT` 的补成 `80`(原来实际用的端口),不是现在的缺省 8080。
- **换密钥**:`--rotate jwt`(JWT 密钥对,所有人要重新登录)、`--rotate db`(全部数据库账号,含超级用户)、
  `--rotate minio`(对象存储账号)。只换这一类,重新打包部署就生效,已有的数据和文件不受影响。

### build.sh

| 命令 | 构建 | 导出到 `prod/images/` |
|---|---|---|
| `./scripts/prod/build.sh` | 全部(没改动的命中缓存,很快) | 只导出版本号或镜像 ID 和上次导出时不同的 |
| `./scripts/prod/build.sh app web` | 只构建 / 拉取指定的 | 指定的,不管有没有变化 |
| `./scripts/prod/build.sh --all` | 全部 | 全部(新服务器首次部署用) |

服务名:自家镜像 `app`(app + idm 共用)、`migrate`、`web`;第三方 `postgres` `nginx` `minio`(建桶的 minio-init 也用它,自带 mc)`nats` `redis`;
再加上[项目钩子](#项目钩子派生项目自己的服务镜像密钥)里的。

- **默认走国内源**:基础镜像缺了从 DaoCloud / 1ms 镜像站拉下来再打上原名(gcr.io 的 distroless 走 DaoCloud),
  构建里的 apt / cargo / npm 分别走阿里云、rsproxy.cn、npmmirror。不想走:`BUILD_MIRROR=official ./scripts/prod/build.sh`。
- **不连 GitHub**:baserust 依赖的 `rust-idm` / `rust-content` 直接用本仓库的子模块源码(`git archive` 出当前提交)。
  打包前会核对子模块提交号和 `baserust/Cargo.lock` 一致,不一致就停下 —— 先 `git submodule update` 对齐。
- 部署包里有 `VERSION`:总仓库和各子模块的提交号,每个镜像的名字和 ID;带着没提交的改动打包会标出来(这种包没法从仓库复现)。
- **镜像版本**:自家镜像的 tag 是镜像 ID 的前 12 位,写死在包里的 compose 中;第三方镜像(postgres / nginx / minio / nats / redis)的版本写死在
  `baserust/docker-compose.prod.yml`,升级就改那里(开发用的 `docker-compose.yml` 一起改,`just check` 会查两份一致)。
  minio 升级会改盘上格式、退不回去,postgres 换大版本要导出再导入:升之前先备份。
- 自动模式比的是「上次导出的」,不是「服务器上的」:打了包就要把那次的 `update/` 部署上去。跳过了某次部署,服务器会在动手之前
  报「本机缺镜像」并列出缺哪个:用 `build.sh <服务名>` 补导出,拿不准就 `--all`。
- **前端的 sourcemap** 归档在 `prod/sourcemaps/<前端版本>/`,只留在本机,不进部署包、不上服务器。后台「系统监控 → 日志」里前端错误的
  `release` 就是目录名,还原压缩过的调用栈:在 `basereact/` 里 `pnpm --silent resolve-stack ../prod/sourcemaps/<release> < stack.txt`。
- `prod/images/` 保留全部镜像,是下次比较的基准,别删。

## 项目钩子:派生项目自己的服务、镜像、密钥

从底座派生的项目要多跑几个服务(转码、队列消费者、Redis……)时,**不改底座的部署脚本**,在总仓库的 `deploy/prod/` 下放这几个文件
(底座里都没有,各自可有可无;没有时部署的行为和原来完全一样):

| 文件 | 谁读 | 做什么 |
|---|---|---|
| `compose.project.yml` | build.sh 放进部署包,服务器上的全部脚本 | compose 叠加层,叠在 `docker-compose.prod.yml` + `compose.web.yml` 之上:加服务,也可以改底座的服务(加环境变量、依赖)。随版本走 |
| `project-images` | build.sh | 项目自己构建的镜像:和 app / web 一样构建、打 tag、导出,只导出有变化的 |
| `project-data` | build.sh 放进部署包,backup / restore / migrate-export | 项目服务把数据存在 `data/` 下时,一行一个目录:「目录 不用备份的路径...」(如 `search logs cache`)。备份、恢复、换服务器都带上它,恢复前的那份留在 `data/<目录>.before-restore`。随版本走 |
| `project.env.template` | init.sh(build.sh 核对) | 项目自己的配置项和密钥:生成 `.env.prod` 时接在底座的后面,值可以写随机值占位 |

这几个文件只在项目里有,同步底座时不会冲突。

**部署后清 CDN**:公开页面放在 Cloudflare 缓存里的项目,在 `compose.project.yml` 里给 app 设 `CDN_PURGE_TAG`(响应的 `Cache-Tag`),
`.env.prod` 里配 `CLOUDFLARE_ZONE_ID` 和 `CLOUDFLARE_API_TOKEN`(缓存清除权限)。部署、回滚、恢复备份时,经网关验过之后按这个标签清一次;
没配就跳过,清不掉只提醒。

### 例子:转码服务 + 媒体主密钥

`deploy/prod/project-images`(Dockerfile 是后端仓库里新加的 `baserust/Dockerfile.transcoder`):

```
# 服务名     Dockerfile(从总仓库根目录算)     构建上下文   [Dockerfile 的 target]
transcoder   baserust/Dockerfile.transcoder   baserust
```

`deploy/prod/compose.project.yml`:

```yaml
services:
  transcoder:
    image: ${COMPOSE_PROJECT_NAME:-baserust}-transcoder:${TRANSCODER_IMAGE_TAG:-latest}
    pull_policy: never
    restart: unless-stopped
    mem_limit: ${TRANSCODER_MEM_LIMIT:-1g}
    environment:
      MEDIA_KEY_SECRET: ${MEDIA_KEY_SECRET:?缺 MEDIA_KEY_SECRET,本机 init.sh --add-missing}
      TRANSCODER_WORKERS: ${TRANSCODER_WORKERS:-2}
    depends_on:
      minio: { condition: service_healthy }
    logging:
      driver: json-file
      options: { max-size: "20m", max-file: "5" }
```

`deploy/prod/project.env.template`:

```
# 媒体主密钥:32 字节,写成 64 个十六进制字符
MEDIA_KEY_SECRET={{random_hex:64}}
TRANSCODER_WORKERS=2
```

然后照常:`init.sh --add-missing`(已经有 `.env.prod` 的)或 `init.sh`(第一次)→ `build.sh` → 服务器上执行 `.run`。

### compose.project.yml

- **自家镜像**写成 `${COMPOSE_PROJECT_NAME:-baserust}-<服务名>:${<服务名>_IMAGE_TAG:-latest}`(服务名大写、横线换下划线,如
  `media-worker` → `MEDIA_WORKER_IMAGE_TAG`),加 `pull_policy: never`。打包时占位换成这一版的 tag(镜像 ID 前 12 位),
  和 app / web 一样:每一版的包指着自己那一版镜像,回滚就是换回上一版的配置。
- **第三方镜像**(redis 之类)写死**固定版本**:不写 tag 或写 `latest` 打包时会停下。build.sh 和底座的第三方镜像一样拉下来、一起导出,
  服务器不用连 Docker Hub。它的服务名(给 `build.sh <服务名>` 用)取镜像名的最后一段(`redis:7.4.1-alpine` → `redis`);
  和底座用的是同一个镜像就不再单独算。
- **连接数多的服务要抬文件描述符上限**:Docker 29 起容器里缺省只有 1024,一条连接占一个。Rust 写的服务照底座的 app 加一行
  `ulimits: { nofile: 65536 }`;Node、Go 写的和 redis 启动时会自己抬高,不用写。
- **配置**:compose 用同目录的 `.env` 做插值,`${MEDIA_KEY_SECRET}` 直接能用;写成 `${…:?说明}` 漏配时起不来、报得清楚。
  只在 `environment` 里点名要的几项,别 `env_file: .env`:整份 `.env` 里有全部数据库密码(最小权限,见 `docker-compose.prod.yml` 的文件头)。
- **随版本走**:部署包里有它,就存进那一版的 `releases/<包名>/`。退回没有它的版本时部署目录里的会删掉,项目服务被
  `--remove-orphans` 撤掉;再回到新版本又起来。
- 部署、回滚、恢复、备份、迁移导入导出里的 compose 命令都会带上 `-f compose.project.yml`,部署完打印的命令也带上。
  **手敲 compose 命令时要自己加**(本文其他地方的示例命令都没写它)。
- 恢复(`restore.sh`)和迁移导出(`migrate-export.sh`)会把它**新加的**服务和 app / idm 一起停掉(它们可能也在写库、写文件),之后一起起来。
- 清理旧版本时,以 `<项目名>-` 开头的项目镜像和底座的自家镜像一样按版本清;第三方镜像不删。
- **底座管不到、要项目自己负责的**:
  - 项目服务自己存的数据:能放进库和 MinIO 的就放进去;要自己的目录就放在 `data/` 下,写进 `project-data`。自己的数据卷不在备份、恢复、迁移里。
    备份时服务不停,直接复制文件:它得经得起断电(写到一半的文件下次启动能自己处理)。
  - 健康检查:`up --wait` 等有 healthcheck 的变健康,没有的只等到 running;经网关的检查只走底座的三个地址。给项目服务写上 healthcheck。
  - 单文件挂载的配置文件:内容变了 compose 看不出来、不会重建容器(底座的 nginx.conf、密钥是部署脚本特地处理的)。
    项目服务的配置走环境变量,或者打进镜像。
  - 要用新的数据库账号 / schema:建库脚本在后端仓库(`baserust/scripts/initdb`),照那里的写法加。

### project-images

- 每行 `服务名 Dockerfile 构建上下文 [target]`,空白分隔,`#` 起是注释。路径从总仓库根目录算,不能有空格。
- 服务名:小写字母、数字、横线,字母开头,不能和底座的服务重名(`app migrate web postgres nginx minio nats redis`)。镜像名是 `<项目名>-<服务名>`。
- `compose.project.yml` 里必须用到它的 tag 占位,否则打包前就停下(名字写错时最常见)。
- 构建方式和自家镜像一样:linux/amd64、`--provenance=false`(内容没变 ID 就不变,才能「没变化就不导出」);国内源模式下传
  `APT_MIRROR` / `CARGO_MIRROR` / `NPM_REGISTRY` 三个 build arg(Dockerfile 里声明了才用得上,没声明的 docker 只提示一句);
  构建上下文是 `baserust` 的,和后端一样拿到 `idm-src` / `content-src` 两个构建上下文(子模块的源码,不连 GitHub)。
  Dockerfile 的 `FROM` 本机没有时按国内源拉。
- `build.sh` 默认只导出和上次相比有变化的,`build.sh transcoder` 只构建、导出它,`--all` 全部。部署包的 `VERSION` 里也列出它。

### project.env.template

- 每行 `键=值`,或 `#` 注释、空行。值原样写进 `.env.prod`,写法和 `.env` 一样。
- 值里的随机值占位(同一行可以有几个,每个各生成一次;N 是 1–1024):

  | 占位 | 生成 | 适合 |
  |---|---|---|
  | `{{random:N}}` | N 个字母和数字(`A-Z a-z 0-9`) | 密码 |
  | `{{random_hex:N}}` | N 个十六进制字符 | 「32 字节密钥,十六进制」写 `{{random_hex:64}}` |
  | `{{random_base64:N}}` | N 字节随机数据的 base64(标准字母表,带 `=` 补位) | 「32 字节密钥,base64」写 `{{random_base64:32}}` |
  | `{{server_ip}}` | 不是随机值:原样留在 `.env.prod` 里,部署时在服务器上换成它出网网卡的 IPv4 地址(云主机是内网地址) | 要绑一个对外的地址、又不能绑 `0.0.0.0` 的服务。换服务器不用改 |

  别的 `{{…}}` 都算写错。要两个配置项用同一个随机值(如密码和含密码的连接串),只生成一个,另一个在 compose 里拼:
  `REDIS_URL: redis://:${REDIS_PASSWORD}@redis:6379/0`。
- 值写成 `CHANGE-ME`:原样留着让人手填(第三方平台的 key 之类),init.sh 会提示;填好之前 build.sh 不打包。
- 键不能和底座的配置项重名(`baserust/.env.prod` 里有的,以及 `COMPOSE_PROJECT_NAME`、`DEPLOY_DIR`),也不能写两遍:
  都在生成之前报错,`.env.prod` 不动。要改底座配置项的值,直接改 `.env.prod`。
- 第一次 `init.sh`:接在底座的配置后面(注释、空行原样带上);`--force` 连它们一起重新生成。
- 模板里加了新的键:`init.sh --add-missing` 只补 `.env.prod` 里没有的,已有的值一个不动(和底座加了新配置项是同一条命令)。
  漏了这一步,`build.sh` 会停下提示。
- 要换项目的某个密钥:`--rotate` 只认底座的 jwt / db / minio。从 `.env.prod` 删掉那一行再 `--add-missing`,或直接手改。
  注意 `--rotate db` 会换掉所有以 `_DB_PASSWORD` / `_DB_OWNER_PASSWORD` / `_DB_SYSTEM_PASSWORD` 结尾的项,项目自己的同样格式的也在内。

测试:`scripts/tests/project-hooks.test.sh`(lib.sh、build.sh,Git Bash 也能跑)、`init.test.sh` 的项目钩子一节、
`deploy-lifecycle.test.sh` 的第 7、8 步(真起容器:部署、回滚到没有它的版本、导出导入)。`just check` 在有 `compose.project.yml` 时连它一起解析。

## 部署做了什么(deploy.sh,由 .run 自动调用)

1. 检查:root 用户(私钥要改属主给容器用户)、docker、compose ≥ 2.20、包是否完整、`.env` 里有没有没改的 `CHANGE-ME`、
   有没有多租户新加的 owner / system 账号密码(老的 `.env.prod` 没有 → 本机 `init.sh --add-missing` 补)。
2. 载入 `images/` 里有的镜像(没有的沿用服务器上已有的),核对这一版要用的镜像都在;缺了就停在这里,现有服务不动。
3. 升级时**先备份一次数据库**(服务照常在跑;`DEPLOY_SKIP_BACKUP=1` 跳过)。备份失败就停下,什么都没改。
   这一版有新迁移(migrate 镜像和现在的不一样)就接着**在这份备份上试跑一遍**:另起一个临时数据库,恢复备份、跑完迁移就删。
   没通过就停下,正在跑的旧版、它的数据库和配置都没动过。通过了会打印用了多久:正式跑的时候,网站大约就停这么久。
   试跑不停站,要占大约两倍数据库大小的磁盘;
   `DEPLOY_SKIP_REHEARSAL=1` 跳过(没做备份也就不试跑)。
   从多租户之前的版本升级(idm 里有账号表、还没有成员关系表)会在这之前先停 app / idm,并在 `DEPLOY_DIR` 留标记
   `.pending-rebuild-search`(第 7 步用)。
4. 把 compose(有[项目钩子](#项目钩子派生项目自己的服务镜像密钥)时连同 `compose.project.yml`)、`.env`、nginx 配置、密钥、超管账号文件、建库脚本存进 `DEPLOY_DIR/releases/<包名>/`,再装到 `DEPLOY_DIR`
   (默认 `/opt/<项目名>/prod`,只有 root 能进)。私钥和超管账号文件只给容器用户(uid 10001)读。
5. 起 pg,执行建库脚本补齐各 schema 的 role:initdb 只在空卷首次启动时跑,后来新加的 schema 靠这一步补上;
   密码(含超级用户)按 `.env` 重设,`.env` 是密码的唯一来源。接着(**迁移之前**)做多租户的账号拆分
   (`10-tenancy-roles.sh`):app / content / search 各拆成 owner(迁移、拥有表)/ 运行时(只有 DML)/
   system(BYPASSRLS,后台任务);老库里的表从运行时账号转给 owner、给运行时 / system 账号授 DML,数据不动,可重复执行。
   已经归 owner 的表不再重授(项目迁移里收紧的权限不会被还原,新表的授权靠 default privileges)。
6. 有没执行过的迁移:先停 app / idm(和项目自己的服务),单独把迁移跑完,**跑多久等多久**,每分钟报一次进度、在等谁的锁。然后 `up -d --wait` 起全部服务,全部健康才往下走
   (最多等 `DEPLOY_WAIT_SECONDS` 秒,缺省 300,不含迁移);失败会打印状态、日志和怎么退回上一版。
   从停 app / idm 到新版起来,**整个网站不能访问**:约等于迁移用的时间再加十几秒。没有新迁移时只停重启的那几秒到十几秒。
   迁移失败时**网站停着**,会说执行了几条、还差几条:修好迁移重新部署,从没执行的那条接着跑;或者按提示 `rollback.sh` 退回上一版。
   (试跑能提前发现大部分失败,那时网站还没停。)跑到一半 SSH 断了,迁移会自己跑完,但 app / idm 停着:再执行一次部署包,它会先等那次迁移结束。
   nginx 配置、JWT 密钥、超管账号文件变了就重建用到它的容器 —— 单文件挂载的内容改了,compose 自己看不出来。
7. 有第 3 步的标记(多租户升级那次,或上次回填没成功)就回填 search 读模型:用 compose 里的一次性服务
   `rebuild-search` 跑一次 `rebuild_search`(同一镜像、幂等;它单独拿 idm / app / search 三个库的账号 —— 常驻的 app
   容器里没有 idm、search 的密码,借不了它的环境),成功才删标记;失败则部署报错、标记留着,下次部署自动再跑。
   不看「读模型是不是空的」—— 服务一起来投影器就会写行,那个判据靠不住。`DEPLOY_REBUILD_SEARCH=1` 强制跑
   (投影漂移、手动改过库时用)。
8. 经 nginx 真的请求一遍 `/health`(app)、`/`(前端)、`/api/v1/frontend/auth/me`(idm,期望 401):不通就算部署失败。
9. 装定时任务:每日备份、每分钟收集一次服务器状况(见[监控数据](#监控数据)),并记下这次发版;旧版本只留最近 3 版(`DEPLOY_KEEP_RELEASES`),多出来的连同它们的自家镜像一起删。
   第三方镜像不删(同机别的项目可能在用),升过版本后想腾空间就自己 `docker image rm`。

数据全在 `DEPLOY_DIR/data/`(postgres / minio / nats / redis),部署只换镜像和配置,不动数据。

## 回滚

```bash
cd /opt/<项目名>/prod
bash rollback.sh --list          # 还留着哪些版本
bash rollback.sh                 # 退回上一版(镜像和配置都在服务器上,通常一分钟以内)
```

**只回程序,不动数据。** `.env` 和密钥也回到那一版:升级之后换过的密码会退回旧值。要再回到新版本:`bash rollback.sh <版本名>`。

新版本带了改表结构的迁移时,旧程序认不得新的库,脚本会先检查并停下,现有服务不受影响。两条路,它会打印出能用的那条的具体命令:

1. **迁移能无损回退**(加了列、加了表):停 app / idm,用现在这版的 migrate 把多出来的几条 `revert` 掉,再 `rollback.sh`。
   回退前看一眼 `baserust/migrations/<schema>/` 里对应的 `.down.sql`:升级后写进新列、新表的数据会丢。
   **多出来的编号比那一版自己的小时不能这么退**(项目的迁移从 1000 编起,底座后来又加了 00xx 的):`revert` 每次退编号最大的一条,
   会先把项目自己的表连数据一起删掉。脚本认得出来,这时只给第 2 条。
2. **不能**(迁移改写过数据):`bash rollback.sh <版本名> --restore <备份目录>`,程序和库一起退回升级前自动备份的那一份
   (`bash restore.sh --list` 里名字带 `before-deploy` 的),升级后产生的数据会丢。

从还没有这些脚本的老版本第一次升级上来也能退:部署时会把当时的配置和镜像存成一版。

## 备份与恢复

**自动的**:每天 03:30(服务器本地时间)在线备份一次,不停服务;每次升级前再单独备份一次库。在本机 `.env.prod` 里改,重新打包部署生效:

| 变量 | 缺省 | |
|---|---|---|
| `BACKUP_DIR` | `/opt/<项目名>-backup` | 备份放哪(绝对路径)。**换到另一块盘上**:和数据同盘,盘坏了一起没 |
| `BACKUP_KEEP` | `7` | 留最近几份。日常备份、升级前的备份分开算 |
| `BACKUP_TIME` | `03:30` | 每天几点;`off` = 不装定时任务(已经装了的会卸掉) |

- 每份一个目录:`db.dump`(整库,zstd 压缩;以前 gzip 的备份照样能恢复)、`counts.txt`(同一时刻各表的行数)、`minio/`(全部文件)、校验和、当时的 `VERSION`。
  往别处拷要拷整个目录:少了校验和 `SHA256SUMS`,恢复时查不出 `db.dump` 有没有坏(gzip 的导出自己带校验,zstd 的不带)。
  没变的文件和上一份备份是同一份(硬链接),留 7 份不会占 7 倍空间;每份都能单独恢复、单独删。
- 定时任务是 systemd timer:`systemctl list-timers | grep backup` 看下次什么时候跑,`journalctl -u <项目名>-backup` 看结果,
  `systemctl --failed` 看有没有失败。关机错过的那次,开机后补跑。没有 systemd 的机器用 `/etc/cron.d`。
- 失败时退出码非零、不留半成品、不动已有的备份;只有成功了才清理多出来的旧备份。
- 成没成、为什么没成,后台「系统监控 → 后台任务」里看得到;失败、超过一天没有成功的,总览会提示。
- **不含 `.env` 和密钥**:它们的来源是打包那台机器上的 `.env.prod` 和 `prod-secrets/`,在那边另外备份。

**再放一份到别的机器**(服务器整个没了,备份盘也在上面)。在另一台机器上定时拉,用服务器上的只读账号或密钥;`-H` 保留硬链接:

```bash
rsync -aH --delete root@<服务器>:/opt/<项目名>-backup/ /data/backup/<项目名>/
```

要防误删和勒索,别让服务器自己有权限删那台机器上的备份(所以是拉,不是推),拉的那边再自己留几份快照。

### 恢复

```bash
cd /opt/<项目名>/prod
bash restore.sh --list
bash restore.sh /opt/<项目名>-backup/<时间>              # 库 + 文件;--db-only / --files-only 只恢复一半
```

1. 校验备份,恢复到一个临时库、逐表核对行数、补上优化器统计(不补的话刚换上去时查询会很慢),文件复制到临时目录。
   这时网站还在正常跑,任何一步不对都停下,现有数据没动。
2. 停 app / idm / web / nginx,换上恢复出来的库和文件,清空 JetStream 和 Redis,再启动并经网关检查。停机时间主要是重启的时间。
3. 恢复前的库改名成 `<库名>_before_restore`、文件留在 `data/minio.before-restore`。确认没问题后照最后打印的命令删。

备份比现在的程序旧:启动时自动跑迁移补上。备份比程序新(先回滚了程序):先部署备份里 `VERSION` 写的那一版。

**不经过 `restore.sh`、自己只导数据**(`pg_restore --data-only`,比如换库、只挪一个 schema):计数和汇总会变成两倍 —— 导入原表时触发器数了
一遍,汇总表自己的行又导进来一遍,多半不报错,列表总数和页数从此都是错的。导的时候加 `--disable-triggers`(要超级用户);已经导了就用超级用户
或各 schema 的 owner 账号重算一遍(挡住写入到算完为止,读不受影响):

```sql
select app.track_visible_rows('app.widgets');      -- 项目自己登记过的表也各来一次
select search.recount_account_tallies(), search.recount_auth_events();
select ops.recount_day_rollups(), ops.recount_log_hours();
```

恢复库时几路一起跑:CPU 核数的一半,最多 4 路,不到 4 核就是单线程。几路一起跑时另起一个一次性容器去读备份目录。`RESTORE_JOBS=<几路>` 自己定,
`RESTORE_JOBS=1` 是单线程、不另起容器。

**整台服务器没了**:新服务器上用本机的部署包部署(`build.sh --all`),再把备份目录传上去 `restore.sh`。

### 三份数据的时间点

库、文件、JetStream 不是同一瞬间备份的,后果是确定的:

- **库 ↔ 文件**:先导库、后复制文件,所以库里引用的文件都在备份里。备份期间新上传的文件会多出来(库里没有记录,不显示,没有害处);
  恰好在这期间删掉的文件,恢复后那条记录还在、文件打不开。
- **JetStream 不备份**:里面的事件都来自发件箱表(outbox),发件箱的行发布之后还留 7 天,和流的保留时长一样。恢复(和换服务器导入)时把
  JetStream 清空,让发件箱把最近 7 天的事件按原顺序重发一遍:「已发布、下游还没消费」的不会丢;底座的投影器按编号去重,重复收到没有副作用。
  不能留着旧的 JetStream 不管:里面有备份时刻之后的事件,会被写进读模型,编号还会和恢复后新产生的事件撞上。
  **项目自己加的消费者也必须能重复收**(发邮件、扣费这类要自己按事件编号去重)—— JetStream 本来就只保证至少一次。
- **Redis 不备份**:底座只在里面放丢了能重来的东西(缓存、限流计数、短信验证码)。恢复时清空,程序自己重新取;
  不能留着旧的:里面缓存的是另一个时间点的数据。**项目要是在里面放还没写进数据库的数据**(如攒着批量落库的计数),恢复会丢掉这部分。

### 恢复演练

没恢复过的备份不算备份。每季度、以及大版本升级之前做一次,不碰线上:

1. 找一台有 docker 的 Linux 机器(也可以就在这台服务器上,空间够就行)。在本机复制一份配置给演练用:
   `cp .env.prod /tmp/drill.env`,把里面的 `COMPOSE_PROJECT_NAME` 改成 `<项目名>-drill`、`DEPLOY_DIR` 改成 `/opt/<项目名>-drill/prod`、
   `NGINX_PORT` 换一个没用的端口、加一行 `BACKUP_TIME=off`(**四个都要改**,否则会动到线上的容器和定时任务)。
2. `ENV_PROD=/tmp/drill.env PROD_OUT=/tmp/drill-out ./scripts/prod/build.sh --all`,把 `/tmp/drill-out/update/` 传过去照常部署。
3. `cd /opt/<项目名>-drill/prod && bash restore.sh <最近一份备份>`。
4. `ssh -L 8080:127.0.0.1:<演练端口> <机器>`,浏览器打开 `http://localhost:8080/admin`:能用线上账号登录、列表里有数据、能打开一个文件,才算过。
   记下从第 3 步到能登录用了多久 —— 这就是真出事时的恢复时间。
5. 收掉:`docker compose -p <项目名>-drill -f docker-compose.prod.yml -f compose.web.yml down`,再删 `/opt/<项目名>-drill` 和本机的 `/tmp/drill*`。

## 监控数据

后台「系统监控」的「服务器」「备份」和曲线上的发版标记,数据来自部署目录的 `data/host-report/`,应用的容器只读地挂着它:

| 文件 | 谁写 | |
|---|---|---|
| `host.json` | `host-report.sh`,每分钟 | CPU、内存、磁盘(被什么占了每小时统计一次)、网络、本项目的各容器 |
| `backups.jsonl` | `backup.sh` | 每次备份一行:成没成、多久、多大、失败的原因 |
| `releases.jsonl` | `deploy.sh`、`rollback.sh` | 每次发版、退回一行 |

- 不让应用连 docker:能连 docker 就等于有整台服务器的 root。所以由主机上的脚本写文件,应用只读。
- 定时任务:`systemctl list-timers | grep host-report`;出错看 `journalctl -u <项目名>-host-report`(平时不出声)。没有 systemd 的机器用 `/etc/cron.d`。
- 超过 5 分钟没有新数据,总览会提示「收不到服务器的数据」。
- 项目不要了、手动清理服务器时,连同 `/etc/systemd/system/<项目名>-{backup,host-report}.{service,timer}` 一起删。

## 特定版本的升级说明

### 升级到带服务器监控的版本(2027-01)

- **这一次会重建数据库容器**(多了启动参数 `shared_preload_libraries=pg_stat_statements`,「最花时间的 SQL」用),停站比平时多几秒。数据不动。
- `.env.prod` 里用 `PG_EXTRA_ARGS` 自己设过 `shared_preload_libraries` 的,把 `pg_stat_statements` 加进去,否则后面的会盖掉前面的。
- ops 账号会多一个只读权限 `pg_read_all_stats`(看得到别的账号的会话和语句统计,读不到它们的表),部署时自动授予。
- 磁盘「约几天后写满」要攒两天数据才有,「近 7 天」的涨幅要攒七天。

### 升级到带 Redis 的版本

1. **本机先补配置**:`./scripts/prod/init.sh --add-missing`,补上 `REDIS_PASSWORD`。漏了 `build.sh` 会停下提示。
2. 照常打包部署。部署包多一个 `redis` 镜像;`build.sh` 的自动模式会导出它(没导出过的都会导出)。
3. 内存:Redis 的数据最多占 `REDIS_MAXMEMORY`(缺省 256 MB),容器上限 `REDIS_MEM_LIMIT`(缺省 512 MB)。小机器在 `.env.prod` 里调小。
4. 部署那一刻还没用掉的短信验证码会失效,用户重新获取一次就行。

Redis 挂了不会整站不可用:缓存退回查库、限流退回本机计数,只有手机号登录报 503;恢复后自动连上,不用重启。
`/readyz` 和后台「系统监控」里能看到它的状态。手动看:`docker compose … exec redis redis-cli info memory`(密码已配在容器里)。
回滚到没有 Redis 的版本:容器会被清掉,`data/redis` 留着,不用管。

### 从多租户之前的版本升级

老库升级照常是「本机重新打包 → 服务器执行部署包」,但第一次要多做 / 知道几件事:

0. **先备份**:迁移会改表结构、开 RLS、改属主,没有自动回退。数据库由 deploy.sh 自动备份(先停 app / idm 再备份,升级期间没有写入),
   文件不会被这次升级改动。磁盘空间要够再放一份数据库。

1. **本机先补配置**:`./scripts/prod/init.sh --add-missing` —— 把 owner / system 六个数据库账号密码
   (`{APP,CONTENT,SEARCH}_DB_{OWNER,SYSTEM}_PASSWORD` 等)补进 `.env.prod`,已有的密码不动。不补的话 deploy.sh 第 1 步就停下。
   然后 `./scripts/prod/build.sh` 重新打包(镜像、建库脚本都变了)。
2. **账号拆分在迁移之前**(deploy.sh 第 4 步自动做):老库里的表归运行时账号,`10-tenancy-roles.sh` 把它们转给
   `<schema>_owner`,再给运行时 / system 账号授 DML(只在这一次;以后由 default privileges 给新表授权)。
   顺序反了(先迁移):迁移用 owner 账号连库,这时它还不存在 / 不拥有老表,迁移失败。
   本机开发库同理:先 `just db-ensure-roles`,再 `just migrate`。
3. **迁移**把旧数据归进默认组织(`default`,id `00000000-0000-0000-0000-000000000001`):全部存活账号成为它的成员、
   原有角色复制成它的成员角色,超管在里面兼任管理员;widget、content 的旧行回填 `tenant_id` = 默认组织
   (content 旧行不论原来存的 `tenant_id` 是什么 —— 旧接口原样收客户端传的值 —— 一律归默认组织)。
   老账号登录后直接进默认组织,看到原来的数据。
4. **search 回填**:deploy.sh 第 4 步认出这是多租户升级、留下标记,第 7 步据此自动跑 `rebuild_search`(成员索引在迁移后
   是空的;服务起来后投影器写进去的几行不影响判断)。回填前的几秒里后台「成员」列表不全。回填失败部署会报错,
   修好后重新部署即可(标记还在,会再跑)。
5. **旧头像修复**:app 进程**每次启动**都会把「资料里引用着、但还在默认组织里」的头像 content 转成个人内容
   (幂等,已转过的跳过;`seed` 命令也会做)。它用 content 的 system 账号(`content_system`,BYPASSRLS)**改** content 各表,
   需要的 UPDATE 权限由 `10-tenancy-roles.sh` 授(system 账号对 schema 里全部表有 DML);自己改过授权的库要确认还在,
   否则 app 启动失败。
6. 升级前登录的会话:迁移 0004 把**仍有效**(未吊销)的旧 refresh 会话归进默认组织(账号是它的 active 成员时),
   刷新后直接进默认组织,不用重新登录。旧 access token(没有租户 claim)在过期前(≤ access token 有效期)仍能验,
   读出来是平台上下文:这段时间里组织内的页面会显示「选择组织」(选默认组织即可),等 token 刷新后自动恢复。
   已吊销 / 已软删账号的会话不回填。
7. **升级时服务会停一会儿**:deploy.sh 认出是多租户升级后,在拆账号、迁移**之前**先停 app / idm,直到新版本起来
   (迁移 + 启动,通常几十秒到几分钟,看数据量)。否则迁移(开 RLS、改属主)执行时旧版本还在服务:读出来是空的、
   写入被拒,还会注册出**没有组织成员关系**的账号(旧版本不建成员关系,迁移已经跑过、回填也补不上)。
   这期间 nginx 对接口返回 502。按第 0 步备份时已经停了服务的,这里没有额外影响。
8. **已知影响**(升级之后会看到,不用处理):
   - content 迁移 0003 回填 `tenant_id` 时触发了 `updated_at` 触发器:**升级前的内容行 `updated_at` 都变成了升级时刻**,
     原来的修改时间丢了(创建时间 `created_at` 不受影响)。按修改时间排序 / 显示的地方,旧内容会挤在升级那一刻。
     这条迁移已经执行过,不再改。
   - 平台管理员(或 superadmin)**停用某个组织**会吊销**所有成员**在这个组织里的会话,包括 superadmin 自己的。
     superadmin 被踢出后从平台上下文重新进入即可(平台权限不依赖组织);普通成员要等组织恢复。

**回滚**(退回多租户之前的版本):新版本的迁移改了表结构、开了 FORCE RLS、把表转给了 owner 账号,旧版本的 migrate 镜像看到库里有
它不认识的迁移版本就报错退出(`VersionMissing`),旧代码也读写不了开了 RLS 的表。所以只能程序和库一起退:

```bash
cd /opt/<项目名>/prod
bash restore.sh --list                                        # 找升级前那份(名字带 before-deploy)
bash rollback.sh <升级前的版本名> --restore <那份备份的目录>     # 升级后产生的数据会丢
```

多出来的 `*_owner` / `*_system` 数据库账号旧版本用不到,留着无害。

**成员角色变更何时生效**(平时也适用):角色在 access token 的 claim 里,app 进程只验 token、不查 idm 库。
后台改了某成员的租户角色 / 平台角色,对方**下一次刷新 token** 才拿到新角色 —— 最长一个 access token 有效期
(`IDM_ACCESS_TTL_SECS`:生产 `.env.prod` 设为 180 秒;不设时代码默认 900 秒)。停用 / 移出成员同理:会吊销他在该组织的会话(下次刷新失败),
但已签发的 access token 在有效期内仍可用。需要更短的窗口就调小 `IDM_ACCESS_TTL_SECS`。


### 升级到「superadmin 独占 + 平台管理员」(2026-11-26)

角色变成 4 级:superadmin(**只能有一个**)/ platform_admin 平台管理员 / 组织 admin / user;系统监控、登录日志、
任命平台管理员是 superadmin 独占。权限映射不用迁移:启动时自动给 superadmin 补上新权限、建好 platform_admin。

**清理多余的 superadmin**:以前 superadmin 能在后台把 superadmin 授给别人,现在任何接口都撤不掉它。
idm(或单体)进程启动时检查,库里持 superadmin 的存活账号多于一个就**拒绝启动**,日志里列出这些用户名。
**保留的必须是 `prod-secrets/seed.prod.toml` 里声明的那个 superadmin**(`platform_roles = ["superadmin"]` 那条的
`username`):idm 每次启动都按它 seed。留了别人,seed 会认为声明已过时、每次启动报警告并跳过;声明的账号还持有
superadmin 而别人也持有,就又是「多于一个」,拒绝启动。
**要换人**:先在本机把 `seed.prod.toml` 里这条的 `username`(和 `password`)改成要保留的人
(账号已存在时 `password` 要填它**当前**的密码:seed 要给它补授还没有的角色 / 成员关系时会拿这个密码核对,
对不上就跳过补授、日志里警告,不会拒绝启动),重新打包;下面 SQL 里的 `<保留的用户名>` 填同一个名字,
清理之后再部署这个新包。

在服务器上:

```bash
cd /opt/<项目名>/prod
docker compose -p <项目名> -f docker-compose.prod.yml -f compose.web.yml exec -T pg sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB"'
```

```sql
-- 1. 看谁持有 superadmin
SELECT u.username, ur.granted_by, ur.granted_at
FROM idm.user_roles ur
JOIN idm.roles r ON r.id = ur.role_id AND r.name = 'superadmin' AND r.deleted_at IS NULL
JOIN idm.users u ON u.id = ur.user_id AND u.deleted_at IS NULL;

-- 2. 只保留一个:把 <保留的用户名> 换成 seed.prod.toml 里声明的那个,删掉其余账号的 superadmin 授予(账号本身不动)
DELETE FROM idm.user_roles ur
USING idm.roles r, idm.users u
WHERE ur.role_id = r.id AND r.name = 'superadmin'
  AND ur.user_id = u.id AND u.username <> '<保留的用户名>';
```

然后重新部署 / 启动。直接改库不发事件,后台「账号」列表的角色列会停在旧值:跑一次 `rebuild_search`
(`docker compose -p <项目名> -f docker-compose.prod.yml -f compose.web.yml run --rm --no-deps -T rebuild-search`)。被去掉 superadmin 的人要继续当平台管理员,由 superadmin 在后台「账号」页任命。

**只适用于从「已经是多租户、但还没有平台管理员」的版本升级上来的部署**:退回那个版本时,旧版本读到不认识的权限串会
**拒绝启动**(role_permissions 里有 ops:read 等),回滚前在同一个 psql 里删掉新权限的映射和 platform_admin 的行。
从多租户之前的版本升级上来的,不适用 —— 按上面「从多租户之前的版本升级」里的**回滚**恢复备份。

```sql
DELETE FROM app.role_permissions
WHERE permission IN ('ops:read', 'audit:read', 'platform:roles') OR role_name = 'platform_admin';
DELETE FROM app.permissions WHERE key IN ('ops:read', 'audit:read', 'platform:roles');
```

(被任命为平台管理员的账号在旧版本里没有任何权限;idm 里的 platform_admin 角色行留着不影响旧版本。)

### 升级到「系统所有者」(2026-12-17)

平台角色在 superadmin 上面加了一层 **owner(系统所有者,最多一个)**:系统监控(`ops:read`)从超管收回,归所有者独占;
任免超管(`platform:superadmins`)也只有所有者能做。超管从此可以有多个、由所有者在后台「账号」页任免,其余能力(登录日志、
任命平台管理员)不变;超管之间不能互相改密码 / 降权 / 删号。迁移 `app/0009` 删掉 superadmin → `ops:read` 的映射,
owner 的默认权限启动时自动补上。

**seed 和超管**:超管只在**全新部署**(库里既没有所有者也没有超管)时由 seed 建出;之后 seed 一律不再授超管 ——
已有账号不补授,声明的超管账号在库里不存在(改过名、被删、已注销)也不新建,只在日志里警告。所以所有者撤掉、删掉的超管,
重启后不会被 seed 加回来;新超管请用所有者账号在后台任命。

**不改 seed 也能起来**:没有所有者只在日志里警告一次,超管照常可用,只是看不到系统监控、也没人能任免超管。要设所有者:

1. 先核对 `prod-secrets/seed.prod.toml` 里超管那条的 `username` 和库里的真名一致(超管可能在个人页改过用户名):
   `SELECT u.username FROM idm.user_roles ur JOIN idm.roles r ON r.id = ur.role_id AND r.name = 'superadmin' JOIN idm.users u ON u.id = ur.user_id AND u.deleted_at IS NULL;`
   (psql 的进法见上一节)。对不上就把 seed 里这条的 `username` 改成库里的名字,`password` 填它**当前**的密码
   (seed 给已存在的账号补授 owner 时会拿这个密码核对,对不上就跳过并警告)。不改的话,这条声明会被跳过。
2. 给这个账号加上所有者:`platform_roles = ["superadmin", "owner"]`(一个账号可以同时是两者);或者另写一条新账号,
   `platform_roles = ["owner"]`(新账号只写 owner:带着 superadmin 的条目如果账号在库里不存在,会被当成过时声明整条跳过)。只能有一个所有者:seed 声明给多个账号、或库里已有别的所有者,启动即报错。
3. 重新打包部署。之后要加超管,用所有者账号在后台「账号」页任命,不用再改 seed。

**回滚到上一版**:先停 app / idm,用这一版的 migrate 镜像 `revert app` 掉 0009,再 `rollback.sh`。回退脚本会把 `ops:read`
还给超管,并删掉旧版不认识的 `platform:superadmins`(否则旧版启动即报「role_permissions 含未知权限串」)和 owner 的全部权限映射
(旧版按角色名原样载入映射,不删的话所有者账号在旧版里照样有全部平台权限,成了旧版看不见的第二个超管)。
idm 里的 owner 授予留着:没有映射就没有权限;要连后台列表里的角色标签一起清掉:
`DELETE FROM idm.user_roles ur USING idm.roles r WHERE ur.role_id = r.id AND r.name = 'owner';`,再跑一次 `rebuild_search`(见上一节)。
旧版要求超管**只有一个**:回滚前若任命过多个,先按上一节的 SQL 只留一个。

### 默认超管、系统所有者不可见(2026-12-18)

**系统所有者(owner)对任何人都不可见**:后台的账号列表、组织成员列表、搜索、各种「选账号」、登录日志(列表、统计、实时流)里
都没有它,按 id 访问它的接口一律 404,owner 这个角色也不出现在任何角色选项里 —— 对所有者本人也一样。所有者照常登录,
用自己的个人页改资料、改密码,只拿来任免超管、看系统监控。**日常管理用超管**。

`init.sh` 因此在所有者之外再生成一个**默认超管**(`superadmin`,同样是随机密码、只打印一次,写在 `prod-secrets/seed.prod.toml` 里,
在默认组织兼任管理员)。全新部署时 seed 把两个账号一起建好。

**已经部署过的项目**(seed 里只有所有者):

1. 本机 `./scripts/prod/init.sh --add-missing`:`seed.prod.toml` 里没有超管就从模板补上一条,打印用户名和随机密码(只显示这一次)。
2. seed 只在**全新部署**时建超管(见上一节),已有的库不会因此新建账号:用所有者登录后台「账号」页,**按这个用户名和密码**
   新建一个账号、角色选超级管理员。
3. 下次部署 / 重启时 seed 核对到密码一致,会按声明把它加进默认组织当管理员(成员关系只补不删);等不及就在「组织」页手动加。

服务器上手动操作 compose(有项目钩子时在 `compose.web.yml` 后面加 `-f compose.project.yml`,部署完打印的命令里有):

```bash
cd /opt/<项目名>/prod
docker compose -p <项目名> -f docker-compose.prod.yml -f compose.web.yml ps
docker compose -p <项目名> -f docker-compose.prod.yml -f compose.web.yml logs -f app
```

## HTTPS 和端口

nginx 只服 HTTP,缺省监听 `127.0.0.1:8080`(80 / 443 留给外层代理)。HTTPS 和域名由前面的 1Panel / LB 负责:把域名反代到 `http://127.0.0.1:<端口>`,
网站配置里加 `client_max_body_size 50m;`(浏览器直传文件到 `/content/` 的上限;经 API 上传的,本项目的 nginx 放到 12 MB、后端单个文件收到 10 MB)。
**反代要走上游组,别直接写地址**,见下面[「外层到网关用长连接」](#外层到网关用长连接)。
后端 cookie 带 `Secure`,**必须经 HTTPS 访问才能登录**。
HSTS 也在 1Panel 那一层开(确认整站都走 HTTPS 之后);其余安全响应头(防嵌入、nosniff、CSP 等)nginx 已经加了。

**端口绑在哪个地址**(`.env.prod` 的 `NGINX_BIND`)和**信任几层代理**(`TRUSTED_PROXY_HOPS`)要一起定:

| 部署方式 | `NGINX_BIND` | `TRUSTED_PROXY_HOPS` |
|---|---|---|
| 1Panel / 反代和本项目在同一台服务器(`init.sh` 的缺省) | `127.0.0.1` | `2` |
| 外层代理 / LB 在另一台机器 | 这台服务器的内网地址 | `2`(前面还有 CDN 就再加 1) |
| 前面没有代理,nginx 直接对外(要用 80 就把 `NGINX_PORT` 改成 `80`) | `0.0.0.0`(要同时收 IPv6 就留空) | `1` |

- **别靠主机防火墙挡这个端口**:ufw、firewalld(1Panel 的防火墙页管的就是它们)管不到 docker 发布的端口,只有云安全组和绑定地址有用。
- 信任的层数配大了(或者端口能被绕过代理直连):客户端能伪造来源 IP,限流和审计 IP 都由对方说了算。
  配小了:取到的是代理的地址,**所有人共用一个限流键**,高峰期成片 429。
- 外层代理自己跑在 docker 的桥接网络里时,连不到宿主机的 127.0.0.1:让它用 host 网络(1Panel 的 OpenResty 就是),或者绑 docker 网桥的地址。
- **老的部署**(`.env.prod` 里没有 `NGINX_BIND`)升级后行为不变,仍绑所有网卡;端口和代理层数的组合有风险时部署会提示。
  照上表加一行 `NGINX_BIND`,重新打包部署即可。

**限流**:`.env.prod` 缺省打开,每个来源 IP 每秒 50 次、突发 200 次 —— 给得宽,因为一个单位可能共用一个出口 IP。
出现成片的 429 先核对上面的代理层数,再考虑调大 `RATE_LIMIT_PER_SEC` / `RATE_LIMIT_BURST`。

部署前想先验证:`ssh -L <本机端口>:127.0.0.1:<端口> <服务器>`,然后本机浏览器打开 `http://localhost:<本机端口>/health`。

### 外层到网关用长连接

外层直接反代到 `http://127.0.0.1:<端口>`(1Panel 的「反向代理」缺省就是)时,每个请求都新建一条到网关的连接,用过的端口要等 60 秒才能再用。
访问一密端口就用光,外层成片回 502。写成 `upstream` 组才会复用连接。实测(Docker 29 + 1Panel 的 OpenResty,64 并发取一个小文件):
直接反代起初每秒 2700 次,十来秒后掉到几百次、大部分是 502;走上游组每秒 1–2 万次,没有错误。

- **1Panel**:在网站的「负载均衡」里建一个(名字如 `shop_gateway`,节点填 `127.0.0.1:<端口>`),再把「反向代理」的后端地址改成
  `http://shop_gateway`。OpenResty / nginx 1.29.7 起写成组就会复用;更老的,在负载均衡的配置文件里加一行 `keepalive 64;`。
  「反向代理」里还有两个缓存开关:
  - 「浏览器缓存」选**不修改**。打开它会改写静态资源的 `Cache-Control`,本来能在浏览器里存一年的文件,过一会儿就要重新取;
  - 「服务器缓存」**不能开**。它忽略接口的 `Cache-Control` 和 `Set-Cookie`,缓存的键里也没有登录态,会把一个人的数据发给另一个人。
- **手写的 nginx**:照 [`deploy/prod/outer-nginx.conf.example`](../../deploy/prod/outer-nginx.conf.example)。
- 每台服务器手工改一次,不用重新部署;代理层数没变,`TRUSTED_PROXY_HOPS` 不用动。
- 暂时改不了外层的,先在服务器上设 `net.ipv4.tcp_tw_reuse=1`(sysctl):端口不会再用光,稳在每秒 3000 次左右。

## 外部监控

让外部的监控服务每分钟探 `https://<域名>/ready`:app、idm 和它们连的数据库、NATS 都通回 200,否则 503。
不要探 `/health`:它只说明 app 进程活着,数据库挂了照样 200。

## 资源

每个常驻容器有内存上限(`APP_MEM_LIMIT` 等,缺省值见 `baserust/docker-compose.prod.yml`,项目可以在 `compose.project.yml` 里收紧;合计给数据库和系统留出余量),某个服务内存失控时被杀的是它自己,不是数据库;
pg 缺省不设上限。超过 1 秒的 SQL 记在 pg 的日志里(`PG_LOG_MIN_DURATION`),别的参数用 `PG_EXTRA_ARGS`。

网关的上限(`NGINX_MEM_LIMIT`,缺省 320 MB)里,静态资源的缓存(内存盘)最多占 64 MB,另外每个 CPU 核约占 4 MB:超过 64 核的机器把它调大。
前端静态资源(没压缩的)加起来超过 10 MB 的项目(底座 2.6 MB)还要调大内存盘,否则有人短时间内把全部文件取一遍就能塞满它,那几秒里别人取没存过的文件
会断在一半:在 `compose.project.yml` 里给 `nginx` 写 `tmpfs: ["/var/cache/nginx/assets:size=128m"]`,`NGINX_MEM_LIMIT` 也多给 64 MB(`384m`)。

**数据库的内存参数**缺省就是 postgres 自己的缺省值,部署脚本不会替你改。数据量上来、机器内存富余时,照下表写进 `.env.prod`,重新打包部署:

| 服务器内存 | `PG_SHARED_BUFFERS` | `PG_EFFECTIVE_CACHE_SIZE` | `PG_MIGRATE_MEM` |
|---|---|---|---|
| 不设时的值 | `128MB` | `4GB` | 跟数据库走(64 MB) |
| 4 GB 及以下 | 不设 | 不设 | 不设 |
| 8 GB | `1GB` | 不设 | `256MB` |
| 16 GB | `3GB` | `8GB` | `512MB` |
| 32 GB | `6GB` | `16GB` | `512MB` |
| 64 GB 及以上 | `8GB` | `32GB` | `512MB` |

- **表里是一台服务器只跑一个项目的值**,几个项目就平分。给 pg 容器设了内存上限的(`PG_MEM_LIMIT`,或 `compose.project.yml` 里的 `mem_limit`),
  按上限查表,不按整机:共享缓冲区是慢慢占满的,设得比上限还大,起来时一切正常,占到上限数据库就被内核杀掉。
- **不急着设**。主要的好处是少写盘:实测同样的写入量,共享缓冲区从 128 MB 调到 2.4 GB,数据页写盘从 1443 MB 降到 576 MB;读查询在数据都进了
  系统缓存时看不出差别。`PG_MIGRATE_MEM` 让迁移里建索引快一些(实测 9.3 → 7.0 秒)。
- **前两项改了要重建一次数据库容器**:下次部署时自动做,正好在查库的接口会报错一两秒。`PG_MIGRATE_MEM` 只管迁移自己的连接,不用重建。
- **和 `/dev/shm` 无关**:调大共享缓冲区不用跟着调 `PG_SHM_SIZE`。那个只给并行查询用,日志里出现 `could not resize shared memory segment` 才调大。
- **系统不许超额分配内存的**(`sysctl vm.overcommit_memory` 是 `2`):共享缓冲区启动时就要一次申请到,申请不到数据库起不来,日志里是
  `could not map anonymous shared memory`。设之前看 `grep Commit /proc/meminfo`,`CommitLimit` 减 `Committed_AS` 要比要设的值大出一截。
  已经起不来了(`rollback.sh` 也要先连上数据库,这时用不了):在服务器的部署目录里删掉 `.env` 的这一行,执行
  `docker compose -p <项目名> -f docker-compose.prod.yml -f compose.web.yml up -d --wait pg`(有项目钩子时再加 `-f compose.project.yml`),
  数据库就回来了,数据不受影响;再改本机的 `.env.prod`,重新打包部署。

## 数据迁移(旧服务器 → 新服务器)

前提:新服务器已经用部署包部署好(项目名相同)。脚本在本机 `prod/` 下(`migrate-export.sh` / `migrate-import.sh`)。

1. **旧服务器**:`bash migrate-export.sh`(有多个项目时加目录参数,如 `bash migrate-export.sh /opt/shop/prod`)
   - 停掉 app / idm / web / nginx 并**保持停止**,网站从这时起不可用。
   - 导出整库(含各表精确行数)和 MinIO 文件,写到 `/opt/<项目名>-migrate/<项目名>-data.tar`。
   - 回滚:进项目目录 `docker compose -p <项目名> -f docker-compose.prod.yml -f compose.web.yml up -d`。
     (这是撤销这次导出;回滚**程序版本**见上面「回滚」。)
2. 把 `<项目名>-data.tar` 传到新服务器的 `/opt/<项目名>-migrate/`(或和导入脚本放同一目录),**文件名不能改**。
3. **新服务器**:`bash migrate-import.sh`
   - 解开数据包,交给部署目录里的 `restore.sh`(步骤见上面「恢复」):逐表核对行数不过就停下,现有数据不动。可以重复执行。
   - 空间:导出要数据量 2 倍、导入要 3 倍的空闲空间。
4. 验证后切 DNS。JWT 密钥和旧服务器不同的话,所有人需要重新登录一次。

NATS 不用迁移:导入时清空新服务器的 JetStream,由发件箱把最近 7 天的事件重发一遍(见上面「三份数据的时间点」)。Redis 也不迁移,导入时清空。

## 测试

`just test-scripts` 跑全部脚本测试(CI 每次提交都跑)。其中 `scripts/tests/deploy-lifecycle.test.sh` 在真容器上走一遍
「老部署升级 → 带迁移的升级 → 回滚 → 备份 → 破坏 → 恢复 → 换服务器」,自家镜像用几行的桩代替;它要 root 和 Linux 文件系统。
Windows / macOS 上在容器里跑:准备一个带 docker CLI、compose 插件、GNU coreutils 的 Debian 镜像,挂上 docker.sock 和一个两边路径相同的目录:

```bash
docker run --rm -v /var/run/docker.sock:/var/run/docker.sock -v /opt/lifecycle:/opt/lifecycle -v "$PWD:/w" -w /w \
  -e LIFECYCLE_DIR=/opt/lifecycle <镜像> bash scripts/tests/deploy-lifecycle.test.sh
```
