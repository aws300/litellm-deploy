# 客户端接入：让每个会话带上 LiteLLM 能识别的 session id

配合 [`../session-affinity.md`](../session-affinity.md) 阅读。亲和的前提是 LiteLLM 能从请求里取出一个**稳定的** session id（§3.1），取不到时请求只能靠 §5.4 的兜底。本文给出每个客户端可以直接复制的配置，以及验证方法。

占位符：

| 占位符 | 含义 |
|---|---|
| `<LITELLM_URL>` | GA 域名，带协议、不带路径，例如 `https://llm.example.com` |
| `<VIRTUAL_KEY>` | LiteLLM virtual key（`sk-...`）。每人一把，不要团队共用（原因见 §4.3） |
| `<MASTER_KEY>` | 仅 §4.3 签发 key 时使用 |

模型名取自 [`litellm-config.yaml`](litellm-config.yaml)：`claude-sonnet-5-5`、`claude-opus-5-5`、`gpt-6.1-sol`、`gpt-6-sol`，以及只给 WorkBuddy 用的 `wb-claude-sonnet-5-5`。

各客户端结论：

| 客户端 | LiteLLM 取到的 session id | 命中 §3.1 第几条 | 客户端要做什么 |
|---|---|---|---|
| Claude Code | `x-claude-code-session-id` | 3 | 只配 base URL 和 key |
| Codex | `session-id`（旧版的 `session_id` 会被网关拒绝，见 §2.2） | 4，要求 User-Agent 以 `codex` 开头 | 只配 provider；不能改 User-Agent |
| opencode | `x-opencode-session-id` / `X-Session-Id`，主会话两者相同 | 3（5 作为后备） | 只配 provider |
| WorkBuddy | 未确认发了任何 session 头 | 无 | 按 §4 的决策路径处理 |

---

## 1. Claude Code

### 1.1 配置

`~/.claude/settings.json`（用户级。**不要**写进项目里会提交的 `.claude/settings.json`）：

```json
{
  "env": {
    "ANTHROPIC_BASE_URL": "<LITELLM_URL>",
    "ANTHROPIC_AUTH_TOKEN": "<VIRTUAL_KEY>",
    "ANTHROPIC_DEFAULT_OPUS_MODEL": "claude-opus-5-5",
    "ANTHROPIC_DEFAULT_SONNET_MODEL": "claude-sonnet-5-5",
    "ANTHROPIC_DEFAULT_HAIKU_MODEL": "claude-sonnet-5-5",
    "CLAUDE_CODE_SUBAGENT_MODEL": "claude-sonnet-5-5",
    "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1"
  }
}
```

只想在当前终端生效时，用环境变量：

```bash
export ANTHROPIC_BASE_URL=<LITELLM_URL>
export ANTHROPIC_AUTH_TOKEN=<VIRTUAL_KEY>
export ANTHROPIC_DEFAULT_OPUS_MODEL=claude-opus-5-5
export ANTHROPIC_DEFAULT_SONNET_MODEL=claude-sonnet-5-5
export ANTHROPIC_DEFAULT_HAIKU_MODEL=claude-sonnet-5-5
export CLAUDE_CODE_SUBAGENT_MODEL=claude-sonnet-5-5
```

说明：

- `ANTHROPIC_BASE_URL` 不带 `/v1`。Claude Code 自己拼 `/v1/messages`。
- `ANTHROPIC_AUTH_TOKEN` 以 `Authorization: Bearer` 发送，LiteLLM 的 virtual key 正好从这里读。如果改用 `ANTHROPIC_API_KEY`，key 会放在 `x-api-key` 里，交互模式下还要先确认一次。
- `ANTHROPIC_DEFAULT_HAIKU_MODEL` 必须映射到一个存在的模型组。Claude Code 用 haiku 档位做标题、摘要等后台请求，而本配置没有 haiku 模型组；不映射的话，这些请求会因为模型名不存在而失败。
- `CLAUDE_CODE_SUBAGENT_MODEL` 可选。不设时 subagent 用各自声明的模型，或继承主会话的模型。

### 1.2 session id 怎么来

- Claude Code 每个请求都带 `x-claude-code-session-id`，值是会话 UUID。它匹配 §3.1 第 3 条（`^x-.+-session-id$`，值 `^[A-Za-z0-9_-]{8,}$`），无需任何配置。
- **subagent 和主会话共用 session id**。subagent 的请求另外带 `x-claude-code-agent-id`（嵌套时还有 `x-claude-code-parent-agent-id`），但这两个头不匹配 `-session-id` 后缀，不会顶替 session id。所以 subagent 和主会话在同一个模型组里落在**同一账号**。subagent 换了模型（例如主会话用 opus、subagent 用 sonnet）时，两个模型组各有一个 pin，可能落在不同账号，这不影响缓存。
- 兜底：`/v1/messages` 请求体的 `metadata.user_id`。LiteLLM 只认两种形态：字符串里含 `_session_<id>`，或 `user_id` 是一个带 `session_id` 字段的对象。Claude Code 官方文档说 `metadata.user_id` 是一个 **JSON 字符串**，这种形态下 LiteLLM 找不到 `_session_` 标记，兜底大概率不生效（**未实测**）。实际起作用的是请求头。
- 不要经过会删掉 `x-claude-code-*` 请求头的中间代理。如果用 `ANTHROPIC_CUSTOM_HEADERS` 加自定义头，不要加另一个 `x-*-session-id`：LiteLLM 取它遇到的第一个匹配头，结果取决于头的顺序。

---

## 2. Codex

### 2.1 配置

`~/.codex/config.toml`：

```toml
model = "gpt-6.1-sol"
model_provider = "litellm"

[model_providers.litellm]
name = "LiteLLM"
base_url = "<LITELLM_URL>/v1"
env_key = "LITELLM_API_KEY"
wire_api = "responses"
```

```bash
export LITELLM_API_KEY=<VIRTUAL_KEY>
codex            # 或 codex --model gpt-6-sol
```

说明：

- `base_url` 带 `/v1`。Codex 会请求 `<base_url>/responses`。
- `env_key` 写的是**环境变量名**，Codex 从这个变量读 key 并以 Bearer token 发送。不建议用 `experimental_bearer_token` 把 key 明文写进配置。
- `wire_api = "responses"` 是目前唯一支持的值。`litellm-config.yaml` 里 GPT 部署的 `model_info.mode` 也是 `responses`。

### 2.2 为什么 User-Agent 必须保持 `codex_*`

Codex 把会话 id 放在不带前缀的请求头里：当前版本是 `session-id` 和 `thread-id`，旧版本是 `session_id` 和 `conversation_id`。这几个名字太通用，别的客户端也可能发同名头但含义不同。所以 LiteLLM 只在 User-Agent 匹配 `^codex[-_ /]`（不区分大小写）时才读它们（§3.1 第 4 条）。

**必须用发 `session-id` / `thread-id` 的 Codex 版本。** 本栈的 Envoy Gateway 会拒绝名字里带下划线的请求头（线上实测：`session_id` 头在 HTTP/1.1 下返回 400，在 HTTP/2 下流被重置），所以发 `session_id` / `conversation_id` 的旧版 Codex 整个请求都会失败。网关侧放开（ClientTrafficPolicy `headers.withUnderscoresAction: Allow`）会影响网关上的所有路由，需要单独评审，检查命令见 [`../session-affinity.md`](../session-affinity.md) §5.4。

Codex 的 User-Agent 形如 `codex_cli_rs/<版本> (<OS>; <arch>) ...`，前缀来自 originator，默认是 `codex_cli_rs`，满足条件。因此：

- 不要设置 `CODEX_INTERNAL_ORIGINATOR_OVERRIDE` 为不以 `codex` 开头的值。
- 不要在 Codex 和 LiteLLM 之间加会改写 User-Agent 的代理（某些企业出口代理、API 网关会改）。

User-Agent 一旦被改，Codex 的每一轮都拿不到 session id，只能靠 `prompt_caching` 兜底，多账号下缓存会被打散。

### 2.3 store:false 加密推理与 `encrypted_content_affinity`

Codex 发 Responses 请求时固定带 `store: false` 和 `include: ["reasoning.encrypted_content"]`。上一轮返回的加密推理内容会原样放进下一轮的 `input`，而这段内容**只能在生成它的那个账号里解密**，换账号会报 `invalid_encrypted_content`。

LiteLLM 的 `encrypted_content_affinity` 在响应里给这些 item 打上生成它的 deployment id，下一轮据此路由回同一个账号（§3.3 第 1 步）。这是正确性约束，优先级高于 session pin。正常情况下两者指向同一个账号。`router_settings.optional_pre_call_checks` 里已经开启，客户端无需任何配置。

---

## 3. opencode

### 3.1 配置（opencode 2.x，`providers` 格式）

`~/.config/opencode/opencode.jsonc`（或项目根目录的 `opencode.jsonc`）：

```jsonc
{
  "$schema": "https://opencode.ai/config.json",
  "model": "litellm/claude-sonnet-5-5",
  "providers": {
    "litellm": {
      "name": "LiteLLM",
      "env": ["LITELLM_API_KEY"],
      "package": "@opencode/ai/providers/openai-compatible",
      "settings": {
        "baseURL": "<LITELLM_URL>/v1"
      },
      "models": {
        "claude-sonnet-5-5": { "name": "Claude Sonnet 5.5" },
        "claude-opus-5-5":   { "name": "Claude Opus 5.5" },
        "gpt-6.1-sol": {
          "name": "GPT-6.1 Sol",
          "package": "@opencode/ai/providers/openai-compatible/responses"
        },
        "gpt-6-sol": {
          "name": "GPT-6 Sol",
          "package": "@opencode/ai/providers/openai-compatible/responses"
        }
      }
    }
  }
}
```

```bash
export LITELLM_API_KEY=<VIRTUAL_KEY>
opencode
```

GPT 模型在 LiteLLM 里是 `mode: responses`，所以单独指定走 Responses 协议的 package。Claude 模型走 `/v1/chat/completions`，`cache_control_injection_points` 在 LiteLLM 侧注入缓存点，客户端不需要发 `cache_control`。

### 3.2 opencode 1.x（`provider` 格式）

1.x 用旧的 `provider` / `npm` / `options` 结构，2.x 读到这种结构也会自动迁移：

```json
{
  "$schema": "https://opencode.ai/config.json",
  "model": "litellm/claude-sonnet-5-5",
  "provider": {
    "litellm": {
      "name": "LiteLLM",
      "npm": "@ai-sdk/openai-compatible",
      "options": {
        "baseURL": "<LITELLM_URL>/v1",
        "apiKey": "{env:LITELLM_API_KEY}"
      },
      "models": {
        "claude-sonnet-5-5": { "name": "Claude Sonnet 5.5" },
        "claude-opus-5-5":   { "name": "Claude Opus 5.5" }
      }
    }
  }
}
```

1.x 下 GPT 模型是否需要改用 `@ai-sdk/openai`（Responses）才能正常工作，**未验证**。需要在 1.x 里用 GPT 时，先按 §5 实测一轮。

### 3.3 session id 怎么来

opencode 每轮都带以下请求头，主会话里它们的值都是 session id：

```
x-opencode-session-id: ses_...
x-session-affinity:    ses_...
X-Session-Id:          ses_...
```

`x-opencode-session-id` 本身匹配 §3.1 第 3 条（`x-<vendor>-session-id`），会先于第 5 条的 `X-Session-Id` 命中。主会话里两者的值相同，所以结果一样。

subagent（子会话）另外带 `x-opencode-parent-session-id` 和 `x-parent-session-id`（值为父会话 id），而 `X-Session-Id` 和 `x-session-affinity` 也改成父会话 id。opencode 的本意是让子会话复用父会话的缓存线路。但这时有三个头都匹配第 3 条：`x-opencode-session-id`（子会话 id）、`x-opencode-parent-session-id` 和 `x-parent-session-id`（父会话 id）。LiteLLM 取**第一个**匹配的头，所以子会话被归到父会话还是自己，取决于请求头到达的顺序（**未实测**）。无论哪种，同一子会话的每一轮都用同一个 id，子会话内部的亲和不受影响。

---

## 4. WorkBuddy

### 4.1 它是什么、能配什么（调研结果）

- WorkBuddy 是腾讯云推出的桌面 AI Agent，接入 QQ / 企业微信生态，可以操作本机，也支持切换多个模型（[腾讯云文档](https://www.tencentcloud.com/document/product/1333/85412)）。第三方文档说它出自腾讯云 CodeBuddy 团队（[LongCat 文档](https://longcat.chat/platform/docs/work-buddy)）。一个第三方 PR 的说明写道，桌面端内部跑的是 CodeBuddy Code 引擎，数据目录为 `~/.workbuddy`（[cc-switch PR #8757](https://github.com/farion1231/cc-switch/pull/8757)）。
- **支持自定义模型，但只支持 OpenAI Chat Completions 格式**（[腾讯云 Techpedia](https://www.tencentcloud.com/techpedia/144238)）。界面入口：左下角账号 → 设置 → 模型 → 自定义模型 → 添加模型。可填字段只有：Provider（选 Custom）、API endpoint（完整的 `.../v1/chat/completions`）、API Key、模型名称、高级工具（[腾讯云文档](https://www.tencentcloud.com/document/product/1333/85412)）。没有 Anthropic 协议选项。
- **没有找到自定义 HTTP 请求头的入口**。同一引擎的 CodeBuddy Code 文档列出的 `models.json` 字段是 `id / name / vendor / apiKey / url / maxInputTokens / maxOutputTokens / temperature / supportsToolCall / supportsImages / supportsReasoning / relatedModels`，其中没有 headers（[CodeBuddy Code 模型配置](https://www.tencentcloud.com/ind/document/product/1316/84426)）。cc-switch 的 PR 也明确说 WorkBuddy 的 `models.json` 没有请求头字段（[PR #8757](https://github.com/farion1231/cc-switch/pull/8757)）。
- **未确认它向自定义端点发什么 session 头**。WorkBuddy/CodeBuddy 访问腾讯自家网关时会带 `X-Conversation-ID` 等一组请求头（[9router issue #5005](https://github.com/decolua/9router/issues/5005)，第三方逆向）。即使它向自定义端点也发 `X-Conversation-ID`，这个名字不匹配 `^x-.+-session-id$`，LiteLLM 也不会识别。它是否发送、发的是什么，只能用 §4.2 的方法实测确认。

### 4.2 决策路径

**(a) 先确认它发了什么。** 把 WorkBuddy 配成下面 (c) 的普通版本，模型名用 `claude-sonnet-5-5`，在**一个**对话里连续问 3 轮，然后用该用户的 key 查 spend log：

```sql
-- 最近 15 分钟内，这把 key 的每个 session_id 有多少行
SELECT s.session_id, count(*) AS calls, count(DISTINCT s.model_id) AS accounts,
       min(s."startTime") AS first_call
FROM "LiteLLM_SpendLogs" s
JOIN "LiteLLM_VerificationToken" t ON t.token = s.api_key
WHERE t.key_alias = '<KEY_ALIAS>'
  AND s."startTime" > now() - interval '15 minutes'
GROUP BY s.session_id
ORDER BY first_call;
```

- 同一对话的几轮落在**同一个** `session_id` 上（`calls` ≥ 3）：说明它发了某个 LiteLLM 能识别的头，session 亲和已经生效，到此为止。
- 每轮的 `session_id` 都不同（每行 `calls = 1`）：说明 LiteLLM 没取到 session id。spend log 此时会填入每个请求自己的 trace id，每行都不一样。继续看 (b)。

**(b) 能加自定义请求头时**，加 `x-litellm-session-id: <对话 id>`（§3.1 第 2 条，优先级仅次于 `x-litellm-trace-id`）。值必须**每个对话一个、对话内不变**，写死成常量就等于按 key 亲和。按 §4.1 的调研，当前 WorkBuddy **没有**这个入口，此条暂不可用。新版本如果加了 headers 字段，或者它支持对话级变量，再回到这一条。

**(c) 做不到时（当前推荐）：用 `wb-claude-sonnet-5-5` 模型组，并给每个 WorkBuddy 用户单独发一把 virtual key。** 这个组同时开启了 `deployment_affinity` 和 `session_affinity`：同一把 key 的所有请求固定在一个账号上，不同用户的 key 仍按 weight 分摊到各账号。

界面填写：

| 字段 | 值 |
|---|---|
| Provider | Custom |
| API endpoint | `<LITELLM_URL>/v1/chat/completions` |
| API Key | `<VIRTUAL_KEY>`（该用户自己的） |
| 模型名称 | `wb-claude-sonnet-5-5` |

等价的 `models.json`。CodeBuddy Code 文档给的路径是 `~/.codebuddy/models.json`；第三方资料说 WorkBuddy 桌面端用的是 `~/.workbuddy/models.json`（**未验证**，优先用界面配置）：

```json
{
  "models": [
    {
      "id": "wb-claude-sonnet-5-5",
      "name": "Claude Sonnet 5.5 (LiteLLM)",
      "vendor": "OpenAI",
      "url": "<LITELLM_URL>/v1/chat/completions",
      "apiKey": "<VIRTUAL_KEY>",
      "maxInputTokens": 200000,
      "maxOutputTokens": 8192,
      "supportsToolCall": true,
      "supportsImages": true
    }
  ],
  "availableModels": ["wb-claude-sonnet-5-5"]
}
```

`vendor: "OpenAI"` 表示走 OpenAI 协议，不是指上游厂商。`maxInputTokens` 和 `maxOutputTokens` 是保守取值，请按实际模型上限调整。文件请保存为不带 BOM 的 UTF-8（[deepseek-ai/awesome-deepseek-agent](https://github.com/deepseek-ai/awesome-deepseek-agent/blob/main/docs/workbuddy.md)）。

按用户签发 key，只允许访问 `wb-` 组：

```bash
curl -sS <LITELLM_URL>/key/generate \
  -H "Authorization: Bearer <MASTER_KEY>" -H "Content-Type: application/json" \
  -d '{"key_alias": "workbuddy-<user>", "models": ["wb-claude-sonnet-5-5"]}'
```

代价：同一用户的多个对话都在一个账号上，不再分散。另外这种按 key 的 pin 没有 re-pin：该账号 cooldown 期间，这个用户每个请求都随机落到其他账号，账号恢复后又回到原账号（[`../session-affinity.md`](../session-affinity.md) §6）。**不要**多人共用一把 key，否则所有人都压到同一个账号，见 [`../session-affinity.md`](../session-affinity.md) §5.4 "为什么 `deployment_affinity` 不全局开"。

**(d) 什么都不做：** 只能依赖 `prompt_caching` 前缀亲和。它在请求成功后才**异步**记录前缀落在哪个账号，且只对达到缓存最小 token 数的 prompt 生效。本地实测 9 组对话里只有 6 组全程同账号（[`../session-affinity.md`](../session-affinity.md) §8），不能保证同账号，只算尽力而为。

---

## 5. 验证一个客户端

### 5.1 用 curl 模拟各客户端的请求头

每条命令用同一个 id 连发 3 次，然后在 §5.2 里按这个 id 查。四条都用 `claude-sonnet-5-5`，因为 session id 的提取和模型无关，固定模型才能只比较请求头的差异。

```bash
export LITELLM_URL=<LITELLM_URL> KEY=<VIRTUAL_KEY>
body='{"model":"claude-sonnet-5-5","max_tokens":16,"messages":[{"role":"user","content":"ping"}]}'

# Claude Code 风格（第 3 条）
SID=verify-cc-$(date +%s)
for i in 1 2 3; do
  curl -sS -o /dev/null -w '%{http_code}\n' "$LITELLM_URL/v1/chat/completions" \
    -H "Authorization: Bearer $KEY" -H "Content-Type: application/json" \
    -H "x-claude-code-session-id: $SID" -d "$body"
done; echo "$SID"

# Codex 风格（第 4 条）：User-Agent 必须以 codex 开头
SID=verify-codex-$(date +%s)
for i in 1 2 3; do
  curl -sS -o /dev/null -w '%{http_code}\n' "$LITELLM_URL/v1/chat/completions" \
    -H "Authorization: Bearer $KEY" -H "Content-Type: application/json" \
    -H "User-Agent: codex_cli_rs/0.0.0 (Linux; x86_64) curl" \
    -H "session-id: $SID" -d "$body"
done; echo "$SID"
# 反例：去掉 User-Agent 再跑一遍，spend log 里应该查不到这个 SID

# opencode 风格（第 5 条）
SID=verify-oc-$(date +%s)
for i in 1 2 3; do
  curl -sS -o /dev/null -w '%{http_code}\n' "$LITELLM_URL/v1/chat/completions" \
    -H "Authorization: Bearer $KEY" -H "Content-Type: application/json" \
    -H "X-Session-Id: $SID" -d "$body"
done; echo "$SID"

# 显式头，WorkBuddy (b) 或自研客户端（第 2 条）
SID=verify-explicit-$(date +%s)
for i in 1 2 3; do
  curl -sS -o /dev/null -w '%{http_code}\n' "$LITELLM_URL/v1/chat/completions" \
    -H "Authorization: Bearer $KEY" -H "Content-Type: application/json" \
    -H "x-litellm-session-id: $SID" -d "$body"
done; echo "$SID"
```

id 要满足 `^[A-Za-z0-9_-]{8,}$`，否则第 3 到 5 条会忽略它。上面的 `verify-*-<时间戳>` 满足这个要求。

### 5.2 在 spend log 里确认

spend log 是异步批量写入的，curl 跑完后等十几秒再查：

```sql
-- 每个 SID 期望：calls = 3，accounts = 1
SELECT session_id, count(*) AS calls, count(DISTINCT model_id) AS accounts,
       array_agg(DISTINCT model_id) AS deployments
FROM "LiteLLM_SpendLogs"
WHERE "startTime" > now() - interval '30 minutes'
  AND session_id LIKE 'verify-%'
GROUP BY session_id
ORDER BY session_id;
```

上线后用 [`../session-affinity.md`](../session-affinity.md) §7.1 的查询看全局情况：

```sql
-- 最近 24h 内跨了 >1 个账号的 session（期望只出现在故障时段）
SELECT session_id,
       count(DISTINCT model_id) AS accounts,
       count(*)                 AS calls,
       array_agg(DISTINCT model_id) AS deployments
FROM "LiteLLM_SpendLogs"
WHERE "startTime" > now() - interval '24 hours'
  AND session_id IS NOT NULL AND session_id <> ''
GROUP BY session_id
HAVING count(DISTINCT model_id) > 1
ORDER BY calls DESC
LIMIT 50;
```

注意：`session_id` 列非空**不代表**客户端带了 session id。LiteLLM 没取到 session id 时，会把这个请求自己的 trace id 写进这一列，每个请求各不相同。判断标准是**同一对话的多轮共用同一个 `session_id`**。用真实客户端验证时，用 §4.2 (a) 那条按 key 过滤的查询，跑一个多轮对话来看。

---

## 依据

LiteLLM v1.113.0 源码（`/tmp/llsrc/litellm`，commit `b9004d74`）：

| 结论 | 位置 |
|---|---|
| 提取顺序：trace-id → session-id → `x-*-session-id` → Codex → `x-session-id` | `litellm/proxy/litellm_pre_call_utils.py:1238-1265`（`get_chain_id_from_headers`） |
| `^x-.+-session-id$`、值 `^[A-Za-z0-9_-]{8,}$`、两个显式头不做值校验 | 同文件 `:260-261`、`:270`、`:1169-1191` |
| Codex 头名 `session-id/session_id/thread-id/conversation_id`，仅 Codex UA 生效 | 同文件 `:262-266`、`:1194-1220`；`litellm/litellm_core_utils/core_helpers.py:47,66` |
| `x-session-id` 排在 `x-<vendor>-session-id` 之后 | 同文件 `:1223-1235` |
| Anthropic `metadata.user_id`：`_session_<id>` 字符串或 `{session_id}` 对象 | 同文件 `:447`、`:1268-1290`、`:2303-2311` |
| `x-claude-code-agent-id` 只用于 complexity router 的子会话标识，不改 session_id | 同文件 `:370-406`、`:2283-2300` |
| 亲和读的是 `metadata.session_id`，generated 的不参与；调用方用 key hash 区分 | `litellm/router_utils/pre_call_checks/deployment_affinity_check.py:285-289`、`:310-347` |
| 加密推理内容按 deployment 回路由 | `litellm/router_utils/pre_call_checks/encrypted_content_affinity_check.py:1-35` |
| spend log `session_id` 取值顺序：`litellm_session_id` 优先，缺失时用 trace id | `litellm/litellm_core_utils/litellm_logging.py:8920-8942`；`litellm/proxy/spend_tracking/spend_tracking_utils.py:694-728`；默认 `request_correlation_in_logs=False`：`litellm/__init__.py:202` |
| `LiteLLM_SpendLogs` 字段（`api_key` 为 hash、`session_id`、`model_id`） | `litellm/proxy/schema.prisma:930-972` |
| opencode 1.19.6 实际请求头样本 | `tests/unit/integrations/lens/fixtures/opencode_gateway_request.json` |

客户端：

| 结论 | 来源 |
|---|---|
| Claude Code 请求头 `x-claude-code-session-id` / `-agent-id` / `-parent-agent-id`；`metadata.user_id` 是 JSON 字符串；`ANTHROPIC_CUSTOM_HEADERS` | https://code.claude.com/docs/en/llm-gateway-protocol.md |
| `ANTHROPIC_BASE_URL`、`ANTHROPIC_AUTH_TOKEN`（Bearer）、`ANTHROPIC_API_KEY`（x-api-key）、`~/.claude/settings.json` 的 `env`、`CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC` | https://code.claude.com/docs/en/llm-gateway-connect.md |
| `ANTHROPIC_DEFAULT_{OPUS,SONNET,HAIKU}_MODEL`、`CLAUDE_CODE_SUBAGENT_MODEL` | https://code.claude.com/docs/en/model-config.md |
| Codex `model`、`model_provider`、`model_providers.<id>.{name,base_url,env_key,wire_api,http_headers}` | https://learn.chatgpt.com/docs/config-file/config-reference |
| Codex 发 `session-id` / `thread-id` | openai/codex@`9eeec3ba` `codex-rs/codex-api/src/requests/headers.rs:27-36`、`codex-rs/core/src/client.rs:1757-1760` |
| Codex User-Agent `codex_cli_rs/...`、`CODEX_INTERNAL_ORIGINATOR_OVERRIDE` | 同上 `codex-rs/login/src/auth/default_client.rs:42-43`、`:152-178` |
| Codex `store: false` + `reasoning.encrypted_content` | 同上 `codex-rs/core/src/client.rs:1364`、`:1414` |
| opencode 2.x `providers` / `package` / `settings.baseURL` / `env`，package 列表 | https://opencode.ai/docs/providers/ |
| opencode 请求头与子会话取父 id | sst/opencode@`6fc82b57` `packages/core/src/session/model-request.ts:497-510`、`packages/core/src/session/affinity.ts:6-7` |
| opencode 1.x `provider` 格式自动迁移 | 同上 `packages/core/src/config/normalize.ts:609-636`、`packages/core/src/v1/config/migrate.ts:133-154` |
| WorkBuddy 产品定位与自定义模型界面字段 | https://www.tencentcloud.com/document/product/1333/85412 |
| WorkBuddy 自定义模型仅支持 OpenAI Chat Completions | https://www.tencentcloud.com/techpedia/144238 |
| CodeBuddy Code `models.json` 字段（无 headers） | https://www.tencentcloud.com/ind/document/product/1316/84426 |
| WorkBuddy 用 CodeBuddy Code 引擎、`~/.workbuddy/models.json`、无请求头字段（第三方） | https://github.com/farion1231/cc-switch/pull/8757 |
| CodeBuddy 官方网关要求的 `X-Conversation-*` 头（第三方逆向） | https://github.com/decolua/9router/issues/5005 |

**未验证**（上线前请用 §5 实测）：

1. Claude Code 的 `metadata.user_id` 兜底是否生效。按文档它是 JSON 字符串，LiteLLM 大概率解析不出。
2. opencode 子会话最终取子会话 id 还是父会话 id，取决于请求头顺序。
3. opencode 1.x 里 GPT 模型走 `@ai-sdk/openai-compatible`（chat completions）能否正常调用 `mode: responses` 的部署。
4. WorkBuddy 向自定义端点是否发送任何会话头，以及桌面端实际读取的 `models.json` 路径（`~/.workbuddy` 还是 `~/.codebuddy`）。
5. WorkBuddy 的模型名称字段是否接受带 `/` 的名字没有实测，所以按用户分 key 的组改名为不含 `/` 的 `wb-claude-sonnet-5-5`，避开这个问题。
6. 以上 curl 和 SQL 没有在线上环境跑过；本地只验证过源码行为（`../session-affinity.md` §8）。
