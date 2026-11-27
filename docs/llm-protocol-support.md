# e2b-local 与 OMA 模型代理的协议支持梳理

> 状态：2026-11-27 起 OMA 模型目录与调用统一走 LangRouter gateway；`dev-init` 不再读取 `model-providers.yaml`，也不创建 OMA `llm_providers`。下文中 provider 文件仅保留给显式 verify-be 真实模型场景，日常开发请在 `external_integration.gateway_base_url` 配置 LangRouter gateway。


记录时间：2026-11-24

## 结论

e2b-local 本身不涉及 LLM 协议；真正提供模型代理的是 oma-server，它同时支持
Anthropic `/v1/messages` 和 OpenAI `/v1/chat/completions`，但两者不互相转换，
可用性取决于 Provider 的 `api_backend` 和调用方身份。

## e2b-local 的定位

- e2b-local 是 E2B 沙箱网关（Docker runtime），负责创建沙箱容器并通过 envd 管理沙箱。
- 它不实现、不拦截任何 LLM 协议；沙箱内跑什么模型客户端由 Sandbox template 决定。
- 配置见 `deploy/docker-compose/e2b-local.yaml`，compose 定义见 `docker-compose.yml` 的
  `e2b-local` 服务（host 网络，监听 3099）。

## oma-server 的两个模型入口

路由注册：`internal/api/server.go`

```text
POST /v1/messages         -> messages.Handler.Create         (Anthropic 协议)
POST /v1/chat/completions -> messages.Handler.ChatCompletions (OpenAI 协议)
```

| 维度 | `/v1/messages` | `/v1/chat/completions` |
| --- | --- | --- |
| 实现 | `internal/messages/handler.go` `Create` | `internal/messages/chat.go` `ChatCompletions` |
| 调用方 | 普通 API key、platform session、沙箱内 Claude Code | 仅 Brain（code session transport=`claim`） |
| Provider 要求 | `api_backend: messages`（空值默认 messages） | `api_backend: chat_completions` |
| 请求约束 | 无附加约束 | 必须 `stream=true` 且 `n=1` |
| 上游鉴权 | `X-Api-Key` + `Anthropic-Version` | `Authorization: Bearer` |
| 附加处理 | 解析并展开 managed file 引用 | 无 |

## 关键行为

1. **不做协议翻译。** 请求体原样转发到 Provider 的 `{base_url}/v1/messages` 或
   `{base_url}/v1/chat/completions`，只把顶层 `model` 替换为 Provider 内的上游模型 ID。
2. **Provider 只服务一种协议。** `Upstream.RequireBackend` 在转发前校验
   `api_backend`，不匹配直接返回 400 `backend_mismatch`（`internal/llmproviders/backends.go`）。
   - 配成 `messages` 的 Provider 无法通过 `/v1/chat/completions` 调用。
   - 配成 `chat_completions` 的 Provider 无法通过 `/v1/messages` 调用。
3. **Chat Completions 仅限 Brain。** `ChatCompletions` 要求 Principal 带
   `CodeSessionExternalID` 且该 code session 的 worker transport 为 `claim`，
   否则返回 403 `Chat Completions is only available to brain model credentials`
   （`internal/messages/chat.go`、`internal/messages/errors.go`）。
4. **沙箱内 Claude Code 只走 `/v1/messages`。** 见
   `docs/design/be/ccrv2/upstream-proxy-and-model-runtime.md` 中模型代理章节。

## 实践含义

- 本地环境使用 Anthropic backend 时，整条链路（沙箱内 Claude、普通 SDK）只有
  `/v1/messages` 可用，这是预期行为。
- 要接入 OpenAI 兼容网关，需要在组织 LLM Provider 中单独配置
  `api_backend: chat_completions` 与对应 `base_url`，并且只能由 Brain 模式调用。
- 同一模型若希望两种协议都可用，需要配置两个 Provider（或在不同 Provider 下各配置一份）。

## 相关模板与文档

- Provider 配置模板：`config/model-providers.example.yaml`
- Provider 表单与 backend 语义：`docs/design/fe/llm-models-page.md`
- 凭证边界与运行时：`docs/design/be/ccrv2/upstream-proxy-and-model-runtime.md`
