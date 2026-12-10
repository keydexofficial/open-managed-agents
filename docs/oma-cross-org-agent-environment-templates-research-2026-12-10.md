# 跨组织 Agent / Environment 模板调研

> 记录时间：2026-12-10
> 基线提交：`059a292d`（"ci"，2026-11-27）
> 性质：调研记录，不含代码改动
> 背景：平台超级管理员希望预先定义 Agent 与常见云环境，供各组织 workspace 复用。当前实现不支持，本文调研实现该能力所需的数据模型、模板语义、API、迁移与风险。

## 1. 背景与结论

**问题**：平台超管能否预定义跨组织复用的 Agent / Environment？

**结论**：

- 当前两者都是 workspace 级资源，跨组织不可见、不可复用。
- 平台超管现有管理面只有只读组织目录、System Skills、OAuth Provider。
- 技术上可实现，推荐路径是"**独立模板表 + 不可变版本 + 复制式实例化 + 溯源列**"，并在一期限制 custom skill、cross-workspace multiagent 和 environment 中的密钥类内容。

调研方式：并行调研 Agent 侧、Environment 侧和现有平台级共享范式；Environment 子任务正常完成，Agent 与平台范式子任务因重复检索死循环被终止，相关结论由主流程手工核查补齐。

## 2. 现状数据模型

### 2.1 Agent

| 事实 | 依据 |
| --- | --- |
| `agents` 只有 `workspace_uuid`，无 organization/platform/scope 字段 | `internal/db/migrations/00001_init.sql:119` |
| `external_id` 全局唯一 | `00001_init.sql:2583` |
| `agent_versions` 按 `(workspace_uuid, agent_external_id, version)` 版本化 | `00001_init.sql:2580` |
| 所有 DB 访问按 workspace 过滤 | `internal/db/agents.go:92`、`internal/db/agents_mapper.xml` |
| API 路由：`POST/GET /v1/agents`、`GET/POST /v1/agents/{id}`、`/versions`、`/archive` | `internal/agents/handler.go:118-129` |

Agent 配置的引用依赖：

| 字段 | 引用对象 | 跨租户可行性 |
| --- | --- | --- |
| `model` | 结构化 `{id,...}`，经 `CanonicalModelID(orgUUID, id)` 解析到 LangRouter 全局模型目录 | 安全：目录全局 |
| `skills` | `type=anthropic` → `builtin_skills`（全局）；`type=custom` → `skills`（workspace 级） | anthropic 可共享；custom 不可 |
| `mcp_servers` | 内联 `{name,type:"url",url}`，不引用 `mcp_servers` 表 | 可复制，但 URL 可能指向内网/私有服务 |
| `tools` | 内联 toolset、`mcp_toolset`（引用同名内联 mcp server）、custom tool | 安全 |
| `multiagent` | 引用 workspace 内 agent 的 `{id,version}` | 不可直接跨组织 |

依据：`internal/agents/handler.go:824-955`、`:578-680`、`internal/agentsnapshot/subagents.go`。

### 2.2 Session / Deployment 的快照语义

- Session 创建时按 `(principal.WorkspaceUUID, agentID/version)` 读取 agent，`agentsnapshot.Resolve` 将 multiagent 子 agent 展开为完整 JSON，写入 `sessions.agent_snapshot jsonb`（`internal/sessions/service_helpers.go:69-97`、`internal/db/session_mapper.xml:77-79`、`00001_init.sql:2113`）。
- Skill 在 session 创建时用 `RuntimeResolver.ValidateAgentSnapshot(workspaceUUID, snapshot)` 校验（`internal/sessions/service.go:99`），运行期按 workspace 解析 custom skill（`internal/skills/resolver.go`）。
- Deployment 运行期再次按 workspace 解析 agent/environment（`internal/deployments/handler.go:703`、`:755`）。

含义：已创建 session 不受模板后续变更影响；但模板若引用 custom skill 或跨 workspace agent，会在 session 创建校验处失败。

### 2.3 Environment

| 事实 | 依据 |
| --- | --- |
| 表有 `organization_uuid` + `workspace_uuid`，所有查询按 workspace 过滤 | `internal/db/environment_mapper.xml:67-165` |
| `external_id` 全局唯一 | `00001_init.sql:2843` |
| `scope`（organization/account）只是回显字段，无可见性逻辑 | `internal/environments/handler.go:678-700` |
| `config` = packages + networking + init_script + environment vars + resources | `internal/environments/handler.go:902-1052`、`template_spec.go` |
| prebuild 完全 per-environment：River job + `resolved_template/resolved_packages/build_job_id` | `internal/environments/prebuild.go:182-237` |
| 运行时读 `config` + `resolved_template` | `internal/environments/sandbox_provisioning.go:53-142`、`template_runtime.go:10-23` |
| 不存在环境模板/共享环境概念 | 全仓搜索无命中 |
| external_integration 不涉及 environments，仍是 OMA 自有表 | `00001_init.sql:3808-4078` 只覆盖 org/workspace/user/api_key 视图与 trigger |

跨租户风险点：`config.environment` 与 `init_script` 明文可能含密钥/内网地址；`networking.allow_mcp_servers` 引用 workspace 的 MCP server 名。

## 3. 现有平台级共享范式

| 范式 | 实现 | 可借鉴点 |
| --- | --- | --- |
| 独立系统表 | System Skills：`builtin_skills` + `builtin_skill_versions`，与 workspace `skills` 分离；平台后台 `/skills/*` 管理，工作区只读 | 隔离最清晰；版本不可变 |
| 同表可空租户列 | `platform_oauth_providers.workspace_uuid` 可空，`WHERE workspace_uuid IS NULL` 为平台级 | 可复用校验/查询代码 |
| 全局无租户缓存 | `mcp_tool_catalogs` 无 tenant 列，按 `(transport_type, endpoint_url)` 唯一 | 仅适合无敏感信息的元数据 |
| 平台后台骨架 | `internal/platformadmin/handler.go` 的 `authorize`（VerifiedLogin + allowlist + CSRF + 拒绝 API key）与 `WithPlatformAdminTx` | 新资源直接挂载 |
| 平台资源密钥隔离 | OAuth provider 凭证 envelope 使用 `platform` 命名空间（`internal/platformoauth/providers.go:38-48`） | 模板不应携带密钥 |

当前平台权限串：`platform:access`、`platform:organizations:read`、`platform:skills:manage`（`internal/platformadmin/service.go:39-47`）。

## 4. 模板语义选项

### A. 引用式（live reference）

Workspace 引用模板版本，模板更新影响后续实例。

- 优点：单一维护点、平台统一升级。
- 缺点：需要不可变版本 + `latest` 解析；模板归档影响 workspace 列表；实例化时仍需处理 custom skill、model、multiagent。
- 先例：System Skills 即"version 可为 latest 的引用式"。

### B. 复制式（copy-on-instantiate，推荐）

实例化时把模板版本内容复制为目标 workspace 的 agent/environment 行，记录 `source_template_uuid/source_template_version` 溯源，之后无联动。

- 优点：租户边界最简单，完全复用现有 workspace 资源路径；custom skill、multiagent、prebuild 都在目标 workspace 内重新解析。
- 缺点：模板升级不会自动下发，需要后续"从模板创建新版本/差异"能力。

### C. 混合

复制 + 溯源 + 显式升级。建议一期先做 B，后续再加升级通道。

## 5. Schema 方案对比

| 方案 | 做法 | 评价 |
| --- | --- | --- |
| A. 独立模板表（推荐） | `agent_templates` + `agent_template_versions`；`environment_templates` + `environment_template_versions` | 隔离清晰、版本不可变、可复用 System Skills 范式 |
| B. 现有表加可空租户列 | 仿 `platform_oauth_providers` | 需将 `agents.workspace_uuid NOT NULL` 改为可空，所有查询/约束/session/deployment 解析都要处理 NULL，风险大 |
| C. 隐藏"平台 workspace" | 平台超管在特殊 workspace 创建普通资源再复制 | 污染组织/权限/计费/worker 轮询，不推荐 |

推荐表形态（遵循项目规范：bigint identity、uuid、external_id、无外键、goose 新迁移）：

```sql
agent_templates(
  id, uuid, external_id, name, description, status,
  current_version, created_by_platform_admin_uuid, created_at, updated_at
)
agent_template_versions(
  id, uuid, external_id, template_uuid, version, name, description,
  system, model jsonb, mcp_servers jsonb, skills jsonb, tools jsonb,
  multiagent jsonb, state, created_at
)
environment_templates(
  id, uuid, external_id, name, description, status,
  current_version, created_by_platform_admin_uuid, created_at, updated_at
)
environment_template_versions(
  id, uuid, external_id, template_uuid, version, name, description,
  config jsonb, provider, state, created_at
)
```

溯源列（加到现有表，允许 NULL）：

- `agents.source_template_uuid` / `agents.source_template_version`
- `environments.source_template_uuid` / `environments.source_template_version`

注意：

- 新表 external_id 使用 `agenttmpl_` / `envtmpl_` 前缀，避免与全局唯一的 `agent_...` / `env_...` 冲突。
- 迁移必须新增 `internal/db/migrations/00169_...sql`（当前已有 `00167`、`00168`，不得修改 `00001_init.sql`）。
- 新表为 OMA 自有 schema，与 LangRouter 共享视图/trigger 无冲突；external_integration 下照常自动迁移。
- 迁移需遵守"不创建外键"规则，完整性由应用层保证。

## 6. 实例化需要处理的跨租户依赖

### Agent 模板 → workspace agent

1. **model**：用目标 org 重新 `CanonicalModelID`，模板只存逻辑模型 ID。
2. **skills**：一期只允许 `type=anthropic`（System Skill）；custom skill 需复制技能包并重写 ID，成本高，建议一期拒绝。
3. **mcp_servers / tools**：可内联复制；需校验 URL 合法并考虑禁止内网/私有 host（模板对所有租户可见）。
4. **multiagent**：模板不能引用 workspace agent。可选策略：
   - 限制为 inline agents / self 引用；
   - 子模板递归引用，实例化时按映射表创建子 agent；
   - 以已展开快照形式存储（需确认 coordinator 类型能否序列化为 inline）。
5. **命名/ID**：实例化生成新 `agent_...` external_id；名称按现有规则处理。
6. **归档**：模板归档后不可再实例化，已实例化资源不受影响。

### Environment 模板 → workspace environment

1. 复制 `config` 并按现有 `normalizeConfig*` + `validateTemplateSpecPolicy` 重新校验。
2. prebuild 不能跨环境复用：每个实例化后的 environment 仍单独入队 River job；如需秒级共享，需要按"规范化构建规格 hash"增加共享构建缓存，建议二期。
3. 限制或声明：`config.environment` 明文变量、`init_script` 密钥、`networking.allow_mcp_servers` 的 workspace 专有引用。
4. `scope` 字段保持现状，不承担模板语义。

## 7. API 与权限设计

### 平台后台（管理端）

```text
GET/POST   /api/platform-admin/agent-templates
GET/PATCH  /api/platform-admin/agent-templates/{id}
GET/POST   /api/platform-admin/agent-templates/{id}/versions
POST       /api/platform-admin/agent-templates/{id}/actions   (list/unlist/archive)

GET/POST   /api/platform-admin/environment-templates
GET/PATCH  /api/platform-admin/environment-templates/{id}
GET/POST   /api/platform-admin/environment-templates/{id}/versions
POST       /api/platform-admin/environment-templates/{id}/actions
```

- 挂到 `platformadmin.Handler.Routes`，自动获得拒绝 API key、VerifiedLogin、CSRF 和 allowlist 授权。
- 新增权限串 `platform:agent-templates:manage`、`platform:environment-templates:manage`，加入 `platformadmin.Permissions`。
- 写入使用 `WithPlatformAdminTx`；版本不可变，重复内容按 SHA-256 去重（可仿 System Skills）。

### Workspace（消费端）

两种可选：

- 新资源：`GET /v1/agent_templates` + `POST /v1/agent_templates/{id}/instantiate`；environment 同构。
- 扩展现有创建接口：`POST /v1/agents` 增加可选 `template: {id, version}`；更贴近现有 SDK 行为，但属于兼容合同外的扩展字段。

建议对 `/v1` 兼容性保守处理：模板列表/实例化放在独立资源或 Console 路径；`POST /v1/agents` 的模板字段作为可选扩展并补 SDK 兼容回归。实例化需要幂等键、组织/workspace 归属校验和 `WorkspaceAccess` 创建权限判断。

## 8. 迁移、测试与文档

- **迁移**：新增 `00169_agent_environment_templates.sql`；无外键；`external_id` 唯一；`(template_uuid, version)` 唯一；`status/listed` 索引；`source_template_*` 只加列不加约束。
- **测试**：
  - 单测：模板请求校验、版本不可变、实例化参数映射、禁止 custom skill / 私有 URL。
  - 集成（`integration` tag + 真实 PG）：平台管理员授权、跨租户不可见、实例化后 workspace 隔离、session/deployment 正常解析、共享库模式下迁移正常。
  - 前端：平台后台两套管理页 + 工作区"从模板创建"选择器；运行 `bun run build`、命名与复杂度门禁。
- **文档**：新增 `docs/design/be/agent-environment-templates.md`；更新 `docs/design/platform-super-admin.md` 的保留 API 与权限串；同步 `docs/design/external-identity-integration.md` 的平台资源清单。
- **审计**：当前无平台审计表，沿用 slog 结构化字段（`template_id`、`template_version`、`workspace_uuid`、`actor`）。

## 9. 风险与待决策点

1. **multiagent 是最大难点**：跨 workspace 引用不可用，必须先定 inline / 子模板递归 / 禁止策略。
2. **custom skill 跨租户**：一期建议禁止，避免技能包复制与对象存储迁移。
3. **模板内容即公开内容**：所有组织可见，必须禁止密钥/内网地址；environment 的 `environment`/`init_script` 尤其危险。
4. **prebuild 共享**：不做则每个 workspace 首次使用需等待构建；要做则需引入构建规格 hash 共享缓存，属于独立改造。
5. **`/v1` 兼容性**：模板实例化 API 放在 `/v1` 需补官方 SDK 兼容回归。
6. **全局唯一 external_id**：模板与实例化资源都必须用新前缀 + `ids.New` 生成，避免与现有 ID 冲突。
7. **名称冲突**：environment 有 `(workspace_uuid, name)` 唯一约束（仅未删除），实例化重名需要明确报错或自动后缀。

## 10. 参考依据

- Agent 表/版本/引用：`internal/db/migrations/00001_init.sql:119`、`:2580-2592`、`internal/db/agents.go:92`、`internal/agents/handler.go:578-955`、`internal/agentsnapshot/subagents.go`
- Session 快照：`internal/sessions/service_helpers.go:69-97`、`internal/sessions/service.go:99`、`internal/db/session_mapper.xml:77-79`
- Environment：`00001_init.sql:875-896`、`internal/db/environment_mapper.xml`、`internal/environments/handler.go`、`internal/environments/prebuild.go`、`internal/environments/sandbox_provisioning.go`
- 平台共享范式：`docs/design/be/system-skills-administration.md`、`internal/platformadmin/handler.go`、`internal/platformadmin/service.go:39-47`、`internal/platformoauth/providers.go`、`internal/db/platform_oauth_provider_mapper.xml`、`internal/db/mcp_tool_catalog_mapper.xml`
- 现有边界文档：`docs/design/platform-super-admin.md`、`docs/design/be/environment-package-provisioning.md`、`docs/design/external-identity-integration.md`
