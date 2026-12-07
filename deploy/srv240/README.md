# Paperclip 部署：srv240

这份文档记录 srv240 上那套 Paperclip 服务的部署方法和日常运维命令。
所有工作 agent 都在局域网内的其它主机上运行，服务端只做调度。

| 项目 | 值 |
|---|---|
| 主机 | `srv240` = `192.168.1.240`（Ubuntu 24.04，x86_64，32 核 / 755 GB 内存） |
| 登录 | `ssh srv240`（用户 `inhand`，可 sudo） |
| 访问地址 | http://192.168.1.240:3100 （仅局域网） |
| 部署目录 | `/srv/paperclip/` |
| 部署模式 | `authenticated` + `private`，Docker Compose |
| 镜像 | `paperclip-local:<提交前 10 位>`，从本仓库源码在 srv240 上本地构建 |
| 首次部署 | 2026-12-07，提交 `cd12dda9ba957c63898cc30af87259dce677e726` |

## 1. 目录结构

```
/srv/paperclip/
├── compose.yaml        # = 本目录的 compose.yaml
├── .env                # 密钥和设置，chmod 600，只存在服务器上，绝不提交
├── backup.sh           # = 本目录的 backup.sh
├── src/                # 构建用源码（某个提交的 git archive）
├── data/paperclip/     # PAPERCLIP_HOME：配置、存储、worktree、密钥库 master.key
├── data/postgres/      # PostgreSQL 17 数据
├── backups/            # backup.sh 的输出（保留最近 14 份）
└── build.log           # 最近一次镜像构建日志
```

## 2. 隔离设计

这台服务器上还会部署其它服务，所以 Paperclip 做了这些隔离：

- **独立 compose 项目**：`name: paperclip`，容器名 `paperclip-db` 和 `paperclip-server`。
- **独立网络，固定网段**，避开 Docker 默认的 172.17/172.18 网段：
  - `paperclip_backend`：`172.31.240.0/28`，`internal: true`。只有 db 和 server 两个容器，没有外网出口。
  - `paperclip_frontend`：`172.31.240.16/28`。只有 server 一个容器，用来访问外网（npm、git、模型 API）和通过 SSH 连执行机。
- **只发布一个端口**：`192.168.1.240:3100`，只绑定局域网地址，不是 `0.0.0.0`。数据库不对外发布端口。
- **资源上限**：
  - server：8 核、16 GB 内存、最多 2048 个进程
  - db：4 核、8 GB 内存、最多 512 个进程，并开启 `no-new-privileges`
- **日志轮转**：json-file 驱动，单个文件 50 MB，最多 5 个。
- **重启策略**：两个容器都是 `restart: unless-stopped`。

## 3. 首次部署步骤

以下命令在**开发机**上、本仓库根目录执行，除非注明在 srv240 上执行。

### 3.1 准备目录（srv240）

```bash
ssh srv240 'sudo mkdir -p /srv/paperclip/{src,data/paperclip,data/postgres,backups} \
  && sudo chown -R inhand:inhand /srv/paperclip && chmod 750 /srv/paperclip'
```

### 3.2 上传源码

```bash
git archive --format=tar HEAD | ssh srv240 'tar -x -C /srv/paperclip/src'
# 必须执行：srv240 的 umask 是 002，解压出来的文件是组可写的，
# Runner 构建会因 "Antigravity closure contains unsafe file permissions" 失败
ssh srv240 'chmod -R go-w /srv/paperclip/src'
```

### 3.3 上传 compose 和备份脚本

```bash
scp deploy/srv240/compose.yaml deploy/srv240/backup.sh srv240:/srv/paperclip/
ssh srv240 'chmod 750 /srv/paperclip/backup.sh'
```

### 3.4 生成 `.env`（srv240，只做一次）

```bash
ssh srv240 'cd /srv/paperclip && umask 077 && cat > .env <<EOF
PAPERCLIP_BUILD_COMMIT=$(git rev-parse HEAD)
PAPERCLIP_IMAGE_TAG=$(git rev-parse --short=10 HEAD)
PAPERCLIP_PUBLIC_URL=http://192.168.1.240:3100
PAPERCLIP_ALLOWED_HOSTNAMES=192.168.1.240,srv240
POSTGRES_PASSWORD=\$(openssl rand -hex 24)
BETTER_AUTH_SECRET=\$(openssl rand -hex 32)
PAPERCLIP_TOOL_ACTION_SIGNING_SECRET=\$(openssl rand -hex 32)
PAPERCLIP_AGENT_JWT_SECRET=\$(openssl rand -hex 32)
ANTHROPIC_API_KEY=
OPENAI_API_KEY=
EOF
docker compose config --quiet && echo CONFIG_OK'
```

> 注意 `$(git rev-parse …)` 在开发机上展开，`\$(openssl …)` 在 srv240 上展开。

几点说明：
- `PAPERCLIP_BUILD_COMMIT` 必须是**完整的** 40 位提交号。提供了它，镜像才会包含远程 Runner 的 provider pack，在 SSH 执行机上运行需要它。
- 各个密钥互相独立，生成后**不要轮换**：
  - 轮换 `BETTER_AUTH_SECRET` 会让所有已登录的会话失效；
  - 轮换签名密钥会让还没处理的审批失效；
  - 轮换 Agent JWT 密钥会让已签发给 agent 的令牌失效。

### 3.5 构建镜像（srv240）

```bash
ssh srv240 'cd /srv/paperclip && nohup setsid docker compose build --progress=plain server \
  > build.log 2>&1 < /dev/null & disown'
# 查看进度 / 结果
ssh srv240 'tail -3 /srv/paperclip/build.log; docker images paperclip-local'
```

- 在 srv240 上，有缓存时构建只要几分钟；第一次构建要更久，因为要编译 Rust 写的 Runner。
- 日志里 `cpu-features` / `ssh2` 的 `gyp ERR! not found: make` 是可选原生模块编译失败，会自动退回纯 JS 实现，可以忽略。
- 判断构建失败，要看 `^#NN ERROR` 或 `failed to solve` 这两种行。不要直接 grep `ERROR`，因为 Dockerfile 的命令文本里本身就带有这个词。

### 3.6 启动和检查

```bash
ssh srv240 'cd /srv/paperclip && docker compose up -d && docker compose ps'
curl -s http://192.168.1.240:3100/api/health      # 期望 "status":"ok"
```

### 3.7 认领管理员（立即做）

新实例的 `/api/health` 返回的是 `"bootstrapStatus":"bootstrap_pending"`。
在浏览器打开 http://192.168.1.240:3100，注册账号后，在设置页选 **Claim this instance**。
**局域网里第一个认领的人会成为管理员**，所以部署完要马上完成这一步。

## 4. 常用命令（在 srv240 上执行，先 `cd /srv/paperclip`）

| 用途 | 命令 |
|---|---|
| 状态 | `docker compose ps` |
| 健康检查 | `curl -s http://192.168.1.240:3100/api/health` |
| 实时日志 | `docker compose logs -f server`（数据库：`docker compose logs -f db`） |
| 启动时的配置横幅 | `docker logs paperclip-server 2>&1 \| grep -av '^{' \| grep -aE "Mode\|Deploy\|Bind\|Auth\|Agent JWT\|Migrations"` |
| 重启服务端 | `docker compose restart server` |
| 修改 `.env` 后生效 | `docker compose up -d`（`restart` 不会重新读取环境变量） |
| 停止 / 启动全部 | `docker compose down` / `docker compose up -d`（`down` 不会删除 `data/`） |
| 资源占用 | `docker stats paperclip-server paperclip-db` |
| 进入容器 | `docker exec -it paperclip-server bash` |
| 运行 CLI | `docker exec -it -w /app paperclip-server pnpm paperclipai --help`（首次运行会下载 pnpm） |
| 进入数据库 | `docker exec -it paperclip-db psql -U paperclip -d paperclip` |
| 手动备份 | `./backup.sh` |
| 磁盘占用 | `du -sh data/* backups; docker system df` |

## 5. 备份与恢复

有两层备份：

1. **Paperclip 自带**：每 60 分钟备份一次数据库，保留 7 天，存放在 `data/paperclip/instances/default/data/backups/`。
2. **`backup.sh`**：生成 `pg_dump -Fc` 文件，加上整个 `data/paperclip`（含密钥库 `master.key`）和 `.env`，写到 `backups/<时间戳>/`，保留最近 14 份。

`master.key` 和 `.env` 丢失后无法恢复，加密存储的密钥也就全都解不开了。建议定期把 `backups/` 同步到另一台机器。

恢复（假设备份目录为 `backups/<TS>`）：

```bash
cd /srv/paperclip
docker compose stop server
# 数据库
docker exec -i paperclip-db pg_restore -U paperclip -d paperclip --clean --if-exists < backups/<TS>/paperclip.pgdump
# PAPERCLIP_HOME
mv data/paperclip data/paperclip.old && tar -C data -xzf backups/<TS>/paperclip-home.tgz
docker compose up -d server
```

## 6. 升级到 fork 的新提交

在开发机上切到要部署的提交，然后执行：

```bash
COMMIT=$(git rev-parse HEAD); TAG=$(git rev-parse --short=10 HEAD)
ssh srv240 'cd /srv/paperclip && ./backup.sh && rm -rf src.new && mkdir src.new'
git archive --format=tar HEAD | ssh srv240 'tar -x -C /srv/paperclip/src.new && chmod -R go-w /srv/paperclip/src.new'
ssh srv240 "cd /srv/paperclip && rm -rf src.old && mv src src.old && mv src.new src \
  && sed -i -e 's/^PAPERCLIP_BUILD_COMMIT=.*/PAPERCLIP_BUILD_COMMIT=$COMMIT/' \
            -e 's/^PAPERCLIP_IMAGE_TAG=.*/PAPERCLIP_IMAGE_TAG=$TAG/' .env \
  && nohup setsid docker compose build --progress=plain server > build.log 2>&1 < /dev/null & disown"
# 构建成功（docker images paperclip-local 里能看到新 tag）后：
ssh srv240 'cd /srv/paperclip && docker compose up -d server && docker compose ps'
```

数据库迁移在服务端启动时自动执行，结果看启动横幅里的 `Migrations` 一行。

**回滚**：把 `.env` 里的 `PAPERCLIP_IMAGE_TAG` 改回旧的 tag，然后执行 `docker compose up -d server`。旧镜像还在本地，不需要重新构建。
注意：如果新版本已经执行过数据库迁移，回滚前要先用升级前 `backup.sh` 生成的备份恢复数据库（见第 5 节）。

清理旧镜像：`docker images paperclip-local`，然后 `docker rmi paperclip-local:<旧tag>`。

## 7. 已知事项

- 目前是纯 HTTP，登录凭据在局域网里以明文传输。如果需要 HTTPS，可以在前面加一个反向代理，再把 `PAPERCLIP_PUBLIC_URL` 改成 https 地址。
- 镜像内置的 Claude Code / Codex 等 CLI 版本，以构建时为准（Dockerfile 里装的是 `@latest`）。想更新这些 CLI，要重新构建镜像。
- 执行机（SSH 目标）的要求：sshd、git、Node.js、要用的 agent CLI 及其凭据，以及项目工具链。如果想在 Linux 执行机上自动用原生 Runner，glibc 需要 ≥ 2.39。
