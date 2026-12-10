# 平台超管能否预定义跨组织复用的 Agent 与 Environment

> 记录时间：2026-12-10
> 基线提交：`059a292d`（"ci"，2026-11-27）
> 问题：平台超级管理员能否预先定义一些智能体和常见云环境，让各组织的 workspace 复用？还是受权限限制，只能使用本组织内定义的资源？
> 结论：**当前实现不支持跨组织预定义复用。Agent 和 Environment 都是 workspace 级资源；平台超管只能管理 System Skills、OAuth Provider 这类平台级资源。**

## 1. Agent 是 workspace 级

- `agents` 表只有 `workspace_uuid`，没有 `organization_uuid`、platform/system/scope 字段（`internal/db/migrations/00001_init.sql:119`）；`agent_versions` 同样只挂 `workspace_uuid`（`:86`）。
- 所有读写按 workspace 过滤：`GetAgent(ctx, workspaceUUID, externalID)`（`internal/db/agents.go:92`），mapper 全部使用 `WHERE workspace_uuid = ...`（`internal/db/agents_mapper.xml`）。
- 会话与部署引用 agent 时也按 workspace 校验：
  - `internal/sessions/service_helpers.go:69`
  - `internal/deployments/handler.go:703`、`:881`
- 前端 `createAgentTemplates` 只是创建弹窗的 UI 预设（`web/src/features/managed-agents/agentConfig.ts`），复制后仍生成当前 workspace 的 agent，不是服务端全局定义。

## 2. Environment 也是 workspace 级

- `environments` 有 `organization_uuid` + `workspace_uuid`（`00001_init.sql:875`），但所有查询、更新、删除都带 `workspace_uuid = ...`（`internal/db/environment_mapper.xml:67-150`）。
- 会话与部署引用 environment 同样按 workspace 校验：
  - `internal/sessions/service.go:83`
  - `internal/deployments/handler.go:338`
  - `internal/environments/handler.go:286`
- `scope` 字段（`organization`/`account`）只是 API 响应中的兼容字段（`internal/environments/handler.go:679-696`），**不参与可见性过滤**，不会放宽 workspace 边界。
- 环境 prebuild（`internal/environments/prebuild_handler.go`）是单个环境的构建缓存，不是跨组织模板。

## 3. 平台超管当前可以管理什么

2026-12-10 收缩后（`docs/design/platform-super-admin.md:0`），`/api/platform-admin` 只保留：

| 方法/路径 | 用途 |
| --- | --- |
| `GET /bootstrap` | 后台 bootstrap |
| `GET /organizations` | 只读组织目录 |
| `GET /organizations/{uuid}` | 只读组织详情 |
| `GET /oauth-providers`、`POST/PATCH/DELETE /oauth-providers*` | OAuth Provider 管理 |
| `/skills/*` | System Skills 管理 |

见 `internal/platformadmin/handler.go:56-61`。**没有 agent、environment 的管理路由。**

平台超管可以凭 `X-Organization-UUID` "进入组织"，以请求级组织 Admin 身份读写目标组织的 Console 资源（见 `docs/design/platform-super-admin.md:300`），但创建出的 agent/environment 仍属于目标组织的 workspace，**不能给其他组织复用**。组织、成员、API Key 的写入已交由 LangRouter dashboard。

## 4. 目前真正跨组织共享的预定义成果

| 资源 | 说明 |
| --- | --- |
| System Skills | `builtin_skills` 表 + `/api/platform-admin/skills/*`，全组织只读可用；仓库 `skills/` 预置包随程序嵌入 |
| OAuth Providers | 平台级管理，组织可用 |
| MCP Tool Catalogs | `mcp_tool_catalogs` 无 tenant 列，是全局工具目录缓存（`00001_init.sql:1523`） |
| LLM 模型目录 | 由 LangRouter gateway `GET /v1/models` 提供 |

## 5. 如果要做跨组织模板

这不是权限配置能解决的，需要数据模型 + API 改造：

1. 新增平台级模板表（如 `agent_templates` / `environment_templates`），或给现有表增加平台归属与 `scope` 语义。
2. 定义"模板 → workspace 实例化/复制"的语义（引用共享 vs 复制快照）。
3. 平台后台增加管理路由，并处理模板引用的模型、技能、MCP、环境包等跨租户依赖。
4. `agents` 目前连 `organization_uuid` 都没有，跨组织共享/可见性查询需要补租户字段与索引。

## 6. 权限模型示意

```mermaid
flowchart TD
    PA[平台超管] -->|管理| SK[System Skills]
    PA -->|管理| OA[OAuth Providers]
    PA -->|只读| ORG[组织目录]
    PA -->|进入组织, 请求级 Admin| TGT[目标组织 workspace]
    TGT --> A1[创建 Agent / Environment]
    A1 -->|仅本 workspace 可见| TGT
    U1[组织 A 用户] -->|只能| W1[组织 A 的 workspace]
    W1 -->|仅本 workspace| A2[Agent / Environment]
    U2[组织 B 用户] -->|只能| W2[组织 B 的 workspace]
    W2 -.-x|不可见| A2
```

一句话：**每个组织的 workspace 只能使用本 workspace 定义的 agent 和环境；跨组织共享目前只有 System Skills、OAuth Provider、MCP 工具目录和 LLM 模型目录。**
