# 本地部署中的 sandbox 创建与销毁链路

> 记录于 2026-11-24，回答“oma-server 是否通过 e2b-local API 创建 sandbox、sandbox 是否由 e2b-local 在 OrbStack 中落地”这一问题。

## 结论概览

理解基本正确，但需要区分“谁决定”与“谁落地”：

- **oma-server 是控制面**：决定何时创建/销毁 sandbox，维护数据库状态、心跳、超时与重试。
- **e2b-local 是数据面执行器**：在 OrbStack 的 Docker 引擎上真正创建/移除 sandbox 容器。

## 1. oma-server 通过 e2b REST API 调用 e2b-local

- `internal/runtime/e2bruntime/runtime.go:144` 调用 `e2b.Create(ctx, template, opts)`，SDK 按 `e2b.api_url` 发送 `POST /sandboxes`。
- compose 环境中指向 `host.docker.internal:3099`（`docs/design/docker-compose-deployment.md:26`）。
- oma-server 自身不接触 Docker，也不持有 `docker.sock`，只保存 `provider_sandbox_id` 字符串。

## 2. e2b-local 与 sandbox 都运行在 OrbStack 中

- `deploy/docker-compose/dev-env.yaml:182-192`：e2b-local 使用 `network_mode: host` 并挂载 `/var/run/docker.sock`。
- e2b-local 通过 Docker Engine API 在**宿主机 Docker（OrbStack 的 Docker VM）**上创建 sandbox **兄弟容器**，而不是把 sandbox 嵌套在自己的容器内部（`deploy/docker-compose/e2b-local.yaml:27-43`）。
- `init-envd` 先把 `envd` 二进制落到宿主机路径，因为 Docker daemon 在宿主机侧执行 bind-mount，容器内路径不可见。
- host 网络是硬约束：e2b-local 需要直接访问 sandbox 动态发布的端口（如 `127.0.0.1:32768`），因此要求 Linux Docker Engine 或 OrbStack（`deploy/docker-compose/dev-env.yaml:10-11`）。

## 3. 创建与销毁的职责划分

sandbox 容器的创建、健康等待和删除由 e2b-local 执行；但销毁的**决策权在 oma-server**，不会只依赖 e2b-local 自行回收：

| 触发点 | 位置 |
| --- | --- |
| 会话/Work 结束，runner 直接调用 `provider.Kill` | `internal/environments/runner.go:633,650,663,676` |
| 空闲回收：`SandboxLifecycle` 按 `IdleTimeout` 扫描候选、事务性 claim 后调用 `provider.Kill`，失败经 River 重试 | `internal/environments/lifecycle.go:133-161` |
| sandbox 超时：e2b-local 侧配置 `OnTimeout: "pause"`，即**超时挂起而非删除**；最终删除仍由 oma-server 的 Kill 驱动 | `internal/runtime/e2bruntime/runtime.go:140-142` |

## 一句话总结

oma-server 是控制面（决定何时建/删、维护 DB 状态与重试），e2b-local 是数据面执行器（在 OrbStack Docker 上真正落成/移除容器）；`api_url`、`docker.sock` 和 host network 是两者之间的桥。
