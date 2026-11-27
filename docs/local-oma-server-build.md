# 本地编译 OMA Server、配置与端口冲突处理

- 日期：2026-11-24
- 适用场景：在当前 checkout 中本地启动 OMA API、PostgreSQL、Redis、NATS、MinIO 和 e2b-local
- 相关文件：`docker-compose.yml`、`deploy/docker-compose/Dockerfile.oma-local`、`deploy/docker-compose/oma-server.orbstack.yaml`、`deploy/docker-compose/oma-server.orbstack.override.yml`、`deploy/docker-compose/Caddyfile.orbstack`

## 0. OrbStack 快速路径

在仓库根目录依次执行：

```bash
# 1. 生成 Go 代码并编译 Linux 二进制
./scripts/generate-go.sh
arch="$(docker version --format '{{.Server.Arch}}')"
GOPROXY=https://goproxy.cn,direct GOSUMDB=off CGO_ENABLED=0 \
  GOOS=linux GOARCH="$arch" go build -o /tmp/oma-server ./cmd/oma-server

# 2. 构建本地镜像
docker build --platform "linux/$arch" -t oma-server:local \
  -f deploy/docker-compose/Dockerfile.oma-local /tmp

# 2b. 构建当前源码的 OMA Web
(cd web && bun install --frozen-lockfile && bun run build)

# 3. 生成本地配置（不要覆盖已有的 local 配置）
if [ ! -e deploy/docker-compose/oma-server.local.yaml ]; then
  install -m 600 deploy/docker-compose/oma-server.orbstack.yaml \
    deploy/docker-compose/oma-server.local.yaml
fi
just init-compose-config

# 4. 启动 API、基础设施、sandbox 和 Web
docker compose \
  -f docker-compose.yml \
  -f deploy/docker-compose/oma-server.orbstack.override.yml \
  up -d postgres redis nats nats-2 nats-3 minio oma-server \
        init-envd e2b-local caddy
```

验证：

```bash
curl --fail http://127.0.0.1:38080/readyz
curl -I http://127.0.0.1:28080/
```

后续章节解释每一步、端口冲突和配置细节。

## 1. 为什么需要本地编译

官方镜像：

```text
ghcr.io/superduck-ai/open-managed-agents:latest
```

不一定与当前 checkout 的配置格式一致。实际排查中曾遇到一个 2026-07-08 构建的镜像，不读取当前挂载的 `CONFIG_FILE`，始终连接默认的 `localhost:5432`，导致容器内 OMA server 无法连接 compose 的 `postgres`。

如果当前源码包含新的配置字段或迁移逻辑，应使用当前 checkout 自行构建 `oma-server:local`。

## 2. 前置条件

- Go 版本符合 `go.mod`
- Docker Compose v2（当前验证版本 v5.5.0）
- `just`、`openssl` 和 `bun`
- `web/` 构建使用 Bun；当前验证版本 `1.4.5`
- 需要 `scripts/generate-go.sh` 生成 Yourbatis Mapper 等文件
- macOS 上如果要完整运行 e2b sandbox，应使用 OrbStack 或 Linux Docker Engine；Docker Desktop 的 host 网络与 cgroup 限制会在 sandbox 阶段阻塞

## 3. 生成 Go 代码

在 OMA 仓库根目录执行：

```bash
./scripts/generate-go.sh
```

如果跳过这一步，`go build` 可能出现类似错误：

```text
undefined: NewAdminAPIKeyMapper
undefined: NewAdminExternalKeyMapper
```

## 4. 编译 Linux 版 oma-server

Docker 镜像运行在 Linux 中，不能直接使用 macOS 原生产物。根据 Docker Server 架构编译：

```bash
arch="$(docker version --format '{{.Server.Arch}}')"
case "$arch" in
  arm64|amd64) ;;
  *) echo "unsupported Docker architecture: $arch" >&2; exit 1 ;;
esac

GOPROXY=https://goproxy.cn,direct \
GOSUMDB=off \
CGO_ENABLED=0 \
GOOS=linux \
GOARCH="$arch" \
go build -o /tmp/oma-server ./cmd/oma-server
```

产物：

```text
/tmp/oma-server
```

## 5. 构建本地镜像 `oma-server:local`

Dockerfile 已保存在项目中：

```text
deploy/docker-compose/Dockerfile.oma-local
```

构建时仍以 `/tmp` 为上下文，因为 `oma-server` 二进制由第 4 节生成到 `/tmp/oma-server`：

```bash
arch="$(docker version --format '{{.Server.Arch}}')"
docker build \
  --platform "linux/$arch" \
  -t oma-server:local \
  -f deploy/docker-compose/Dockerfile.oma-local \
  /tmp
```

构建完成后确认：

```bash
docker image inspect oma-server:local --format '{{.Architecture}}/{{.Os}}'
```

该镜像只包含 OMA API 服务，不包含 OMA 控制台前端。

### 5.1 构建当前源码的 OMA Web

官方镜像中的 Web 可能落后于当前 API。推荐从当前 `web/` 构建：

```bash
cd web
bun install --frozen-lockfile
bun run build
```

产物位于：

```text
web/dist
```

当前 compose override 已将 `web/dist` 只读挂载到 Caddy 的 `/usr/share/caddy/html`。如果跳过这一步，Caddy 容器会因为宿主机路径不存在而无法提供正确页面。

## 6. 生成本地配置

OrbStack 推荐直接使用仓库内的 host-network 模板；完整命令见第 0 节第 3 步。它会：

1. 仅在 `oma-server.local.yaml` 不存在时，从 `oma-server.orbstack.yaml` 复制模板
2. 执行 `just init-compose-config`，补齐本地配置和证书

`just init-compose-config` 发现 `oma-server.local.yaml` 已存在时不会覆盖，只会补齐：

```text
config/secrets/upstream-proxy-ca-key.pem
```

如果不是 OrbStack 模式，也可以直接执行：

```bash
just init-compose-config
```

然后按第 6.1、6.2 节或第 10.1 节修改 `oma-server.local.yaml`。

`oma-server.local.yaml` 已被 `.gitignore` 忽略，不要提交到仓库。Compose 会把该文件只读挂载到：

```text
/etc/open-managed-agents/config.yaml
```

并通过环境变量 `CONFIG_FILE` 指定。

模板里的 `vault.master_key.local.kek` 是占位值；本地开发可以直接启动，但不要把该占位值用于真实 vault。替换方法见 6.3。

### 6.1 compose 内部地址（bridge 模式）

如果采用第 10 节的 OrbStack host-network 方案，跳过本节，直接使用 10.1 的宿主地址。

使用 compose 自带服务且 OMA server 也在 bridge 网络时，配置中的内部地址应使用服务名：

```yaml
database:
  url: postgresql://claude:123456@postgres:5432/claude_api?sslmode=disable

redis:
  url: redis://redis:6379

nats:
  url: nats://nats:4222,nats://nats-2:4222,nats://nats-3:4222

storage:
  type: s3
  s3:
    endpoint: http://minio:9000
```

不要把 `database.url` 改成 `localhost`，容器内的 `localhost` 不是宿主机的数据库。

### 6.2 e2b-local 配置

如果采用第 10 节的 OrbStack host-network 方案，使用 `127.0.0.1:3099`，见 10.1。以下 `host.docker.internal:3099` 仅适用于 OMA server 在 bridge 网络的配置。

使用 e2b-local 时至少需要：

```yaml
e2b:
  api_url: http://host.docker.internal:3099
  sandbox_url: http://host.docker.internal:3099
  api_key: "e2b_0000000000000000000000000000000000000000"
  template: ghcr.io/superduck-ai/managed-agent-sandbox:latest
```

说明：

- `e2b.api_key` 不能为空。
- e2b-local 也要求 key 符合 `e2b_` 加 40 位十六进制的格式；本地测试可用全 0 占位。
- 使用真实 E2B 时换成真实 API key。
- Docker Desktop 上 `host.docker.internal` 指向的 host-gateway 不一定是 e2b-local 的 host 网络地址。验证时可尝试 `172.17.0.1:3099` 或 `192.168.65.3:3099`，但 **Docker Desktop 仍可能在 sandbox envd 阶段失败**。

### 6.3 Vault 主密钥

`vault.master_key.local.kek` 的模板值不能用于真实 vault。

生成一个 base64 32-byte key：

```bash
openssl rand -base64 32
```

将其填入 `oma-server.local.yaml` 的 `vault` 配置，或使用仓库提供的生成命令（如果当前 checkout 包含该脚本）：

```bash
just generate-vault-kek config/secrets/vault-kek
```

一旦保存了真实 vault，KEK 必须保持稳定；更换后旧 vault 将无法解密。

## 7. 端口冲突处理

默认 `docker-compose.yml` 会发布：

```text
127.0.0.1:5432  OMA PostgreSQL
127.0.0.1:6379  OMA Redis
```

如果本机已有：

- Multica PostgreSQL 占用 `5432`
- 本地 `redis-server` 占用 `6379`

OMA compose 启动会失败。

### 7.1 本项目采用的端口方案

本项目当前使用 OrbStack host-network 方案，override 已保存在：

```text
deploy/docker-compose/oma-server.orbstack.override.yml
```

该文件：

- 将 Postgres/Redis 映射到宿主端口 `55433` / `56379`，避开本机已有的 `5432` / `6379`
- 让 OMA server 使用 host 网络，以便访问 e2b sandbox 的 `127.0.0.1:<envd-port>`
- 让 Caddy 使用 `host.docker.internal:38080` 反向代理到 OMA API

启动前确认这些宿主端口没有被其他服务占用：

| 端口 | 用途 |
|---|---|
| `38080` | OMA API |
| `28080` | OMA Web |
| `3099` | e2b-local |
| `55433` | OMA Postgres |
| `56379` | OMA Redis |
| `9000` | MinIO |
| `4222`、`4223`、`4224` | NATS 三节点 |

```bash
lsof -nP \
  -iTCP:38080 -iTCP:28080 -iTCP:3099 \
  -iTCP:55433 -iTCP:56379 -iTCP:9000 \
  -iTCP:4222 -iTCP:4223 -iTCP:4224 \
  -sTCP:LISTEN
```

完整启动命令见第 10 节，不再需要临时 `/tmp` override。

## 8. 启动服务

先启动基础设施和 OMA API：

```bash
docker compose \
  -f docker-compose.yml \
  -f deploy/docker-compose/oma-server.orbstack.override.yml \
  up -d postgres redis nats nats-2 nats-3 minio oma-server
```

需要 e2b-local 时：

```bash
docker compose \
  -f docker-compose.yml \
  -f deploy/docker-compose/oma-server.orbstack.override.yml \
  up -d init-envd e2b-local
```

需要 OMA Web 时：

```bash
docker compose \
  -f docker-compose.yml \
  -f deploy/docker-compose/oma-server.orbstack.override.yml \
  up -d caddy
```

`caddy` 的依赖会启动 `init-web`，但当前 override 实际使用的是第 5.1 节构建出的 `web/dist`。

检查状态：

```bash
docker compose \
  -f docker-compose.yml \
  -f deploy/docker-compose/oma-server.orbstack.override.yml \
  ps
```

## 9. 验证

API readiness：

```bash
curl --fail http://127.0.0.1:38080/readyz
```

期望：

```json
{
  "status": "ready",
  "checks": {
    "database": "ok",
    "tunnel_nats": "ok",
    "tunnel_redis": "ok"
  }
}
```

模型目录：

```bash
curl http://127.0.0.1:38080/v1/models \
  -H 'X-Api-Key: sk-ant-local-default'
```

如果返回：

```text
503 This workspace has no LLM provider configured
```

需要通过 OMA 控制台的 **LLM models** 页面或 console API 添加 provider。

## 10. OrbStack host-network 模式（e2b-local 可用）

OrbStack 支持 host 网络，但 **OMA server 在 bridge 网络中仍然不能直接使用 e2b-local 返回的 `127.0.0.1:<envd-port>`**。sandbox 创建成功后，OMA 会报：

```text
start sandbox command: Post "http://127.0.0.1:<port>/process.Process/Start": connection refused
```

可靠做法是让 OMA server 也使用 host 网络，并把基础设施改为宿主端口访问。

### 10.1 修改本地配置

仓库已提供完整的 host-network 模板；初始化命令见第 6 节。已经初始化过的话不需要重复执行。

如果手工修改 `oma-server.local.yaml`，至少需要以下字段：

```yaml
server:
  addr: :38080

database:
  url: postgresql://claude:123456@127.0.0.1:55433/claude_api?sslmode=disable

redis:
  url: redis://127.0.0.1:56379

nats:
  url: nats://127.0.0.1:4222,nats://127.0.0.1:4223,nats://127.0.0.1:4224

storage:
  type: s3
  s3:
    endpoint: http://127.0.0.1:9000

e2b:
  api_url: http://127.0.0.1:3099
  sandbox_url: http://127.0.0.1:3099
  api_key: "e2b_0000000000000000000000000000000000000000"
  template: ghcr.io/superduck-ai/managed-agent-sandbox:latest
```

### 10.2 Compose override

```yaml
services:
  postgres:
    image: pgvector/pgvector:pg17
    ports: !override
      - "127.0.0.1:55433:5432"
  redis:
    ports: !override
      - "127.0.0.1:56379:6379"
  oma-server:
    image: oma-server:local
    network_mode: host
    ports: !reset []
    healthcheck:
      test: ["CMD", "curl", "-f", "http://localhost:38080/readyz"]
  caddy:
    image: docker.io/library/caddy:alpine
    extra_hosts:
      - "host.docker.internal:host-gateway"
    volumes:
      - ./deploy/docker-compose/Caddyfile.orbstack:/etc/caddy/Caddyfile:ro
      - ./web/dist:/usr/share/caddy/html:ro
```

`caddy` 的 Caddyfile 内容见 10.5。

e2b-local 保持 compose 默认的 host 网络配置即可。OMA server 使用 host 网络后：

- `127.0.0.1:3099` 可直接访问 e2b-local
- e2b-local 返回的 envd `127.0.0.1:<port>` 也可直接访问
- OMA API 监听宿主机 `38080`
- e2b sandbox 通过 `host.docker.internal:38080` 回调 OMA

启动：

```bash
docker compose \
  -f docker-compose.yml \
  -f deploy/docker-compose/oma-server.orbstack.override.yml \
  up -d postgres redis nats nats-2 nats-3 minio oma-server init-envd e2b-local
```

### 10.3 镜像迁移

OrbStack 和 Docker Desktop 的镜像不共享。可以从 Docker Desktop 导出再导入 OrbStack：

```bash
docker --context desktop-linux save \
  ghcr.io/superduck-ai/managed-agent-sandbox:latest \
  ghcr.io/superduck-ai/e2b-local:latest \
  pgvector/pgvector:pg17 \
  redis:8 \
  nats:2.14.6-alpine \
  pgsty/minio:latest \
  oma-server:local \
| docker --context orbstack load
```

### 10.4 模型 provider 注意事项

本地验证时：

- `api_backend: messages` 的 provider 才能被 OMA agent 的 `claude-cli` 直接使用。
- `api_backend: chat_completions` 只适用于 Brain 模式；在普通 environment runner 下会被拒绝。
- `claude-cli` 会在 `messages` 数组中发送 `role: "system"`；上游必须支持该语义，否则会出现：

```text
/v1/messages 400
session stop_reason: retries_exhausted
```

2026-11-24 已验证 `langrouter.ai` 已支持 `messages[].role="system"`，`router/deepseek-flash` 和 `router/mimo-v2.6-flash` 可以直接使用，不再需要兼容代理。OMA 会话正常返回：

```text
agent.message: Hello! Great to meet you — how can I help today?
session.thread_status_idle: end_turn
session.status_idle: end_turn
```

### 10.5 启动 OMA Web

OMA Web 由 Caddy 提供，静态资源来自第 5.1 节构建的 `web/dist`，默认地址：

```text
http://127.0.0.1:28080
```

`init-web` 只用于从官方镜像提取旧版 Web，当前 override 已通过 bind mount 使用 `web/dist`，不依赖它。

由于 `oma-server` 已改为 host 网络，Caddy 需要额外解析 `host.docker.internal`，并把上游改为宿主机的 `38080`。准备 `deploy/docker-compose/Caddyfile.orbstack`：

```caddyfile
:80 {
	root * /usr/share/caddy/html
	encode gzip

	@backend {
		path /api* /v1* /auth* /oauth* /web-api*
	}
	handle @backend {
		reverse_proxy host.docker.internal:38080 {
			flush_interval -1
		}
	}

	handle {
		try_files {path} /index.html
		file_server
	}
}
```

对应的 `caddy` override 已包含在 10.2 中。

`oma-server:local` 不含前端静态资源，所以必须先执行第 5.1 节的 `web/dist` 构建。不要直接使用官方镜像的旧 Web：当前验证时官方 `latest` 的 Web 没有 `/settings/llm` 路由，访问该地址会回退到 Organization 页面。

启动：

```bash
docker compose \
  -f docker-compose.yml \
  -f deploy/docker-compose/oma-server.orbstack.override.yml \
  up -d caddy
```

验证：

```bash
curl -I http://127.0.0.1:28080/
curl http://127.0.0.1:28080/v1/models \
  -H 'X-Api-Key: sk-ant-local-default'
```

## 11. Docker Desktop 与 e2b sandbox 限制

e2b-local 容器本身可以启动，OMA server 也能访问 `172.17.0.1:3099`，但 Docker Desktop 上创建 sandbox 时可能失败：

```text
failed to create cgroup2 manager:
mkdir /sys/fs/cgroup/ptys: read-only file system
envd did not become healthy ... within 30s
```

这不是 OMA API 或 compose 配置错误。OMA 文档要求：

- Linux Docker Engine 20.10+
- 或 macOS + OrbStack

Docker Desktop for macOS 不保证 `network_mode: host` 下的 sandbox envd 可用。要完成 Phase 5 的真实 sandbox 执行，需要切换到 OrbStack 或 Linux Docker Engine。

## 12. 常见问题

### oma-server 反复重启并连接 `localhost:5432`

原因通常是使用了过旧的官方镜像，镜像不读取当前 `CONFIG_FILE`。按本文第 3-5 节从当前源码构建 `oma-server:local`。

### 容器显示 `database: ok`，但执行任务时报 e2b 错误

检查：

```bash
docker logs --tail=100 open-managed-agents-oma-server-1
docker logs --tail=100 open-managed-agents-e2b-local-1
```

常见原因：

- `e2b.api_key` 为空或格式不合法
- e2b-local 不在 host 网络
- Docker Desktop 的 cgroup 限制
- sandbox 镜像未拉取

### 如何停止

```bash
docker compose \
  -f docker-compose.yml \
  -f deploy/docker-compose/oma-server.orbstack.override.yml \
  down
```

保留数据卷。只有明确要清空 OMA 数据时才使用：

```bash
docker compose \
  -f docker-compose.yml \
  -f deploy/docker-compose/oma-server.orbstack.override.yml \
  down -v
```
