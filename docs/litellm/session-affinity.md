# 多 Bedrock 账号下的 LiteLLM Session 亲和性：让同一个会话始终命中同一个账号的 Prompt Cache

> **适用版本：** LiteLLM **v1.113.0**（镜像 `ghcr.io/berriai/litellm:v1.113.0`）。下文所有行为都来自 v1.113.0 源码（路由核心是 Rust 实现的 `litellm/rust/crates/router-core`），并在本地用 3 个模拟账号 + Redis + 4 workers 实测（§8）。
>
> **场景：** 后端有 ≥3 个 AWS 账号的 Bedrock，模型为 Claude 5.x（InvokeModel）和 GPT 6.x / 5.x（`bedrock-mantle`）。客户端以 Claude Code、Codex、opencode、WorkBuddy 为主。

**相关文件（`session-affinity/`）：**

| 文件 | 作用 |
|---|---|
| [`litellm-config.yaml`](./session-affinity/litellm-config.yaml) | 多账号 deployment 和 `router_settings` 的参考配置，每一项的理由写在行内注释里 |
| [`gen-multi-account.py`](./session-affinity/gen-multi-account.py) | 从 [`values.yaml`](../../values.yaml) 的单账号 `model_list` 生成"每个模型 × 每个账号"的完全展开配置（无 YAML 锚点，可直接用于 CFN 的 JSON），`router_settings` 取自 `litellm-config.yaml` |
| [`values-multi-account.example.yaml`](./session-affinity/values-multi-account.example.yaml) | `gen-multi-account.py --wb-group claude-sonnet-5-5` 的输出样例 |
| [`clients.md`](./session-affinity/clients.md) | Claude Code、Codex、opencode、WorkBuddy 的接入配置与验证 |
| [`iam.md`](./session-affinity/iam.md) | 跨账号角色的部署、Secret 填写和逐账号验证步骤 |
| [`bedrock-account-role.yaml`](./session-affinity/bedrock-account-role.yaml) | 每个 Bedrock 账号部署一次的角色模板 |
| [`litellm-pod-assume-policy.json`](./session-affinity/litellm-pod-assume-policy.json) | 挂到 LiteLLM pod 角色上的 AssumeRole 策略 |
| [`affinity-test.sh`](./session-affinity/affinity-test.sh) | 本地验证 `router_settings`，不需要 AWS。升级镜像或改动 `router_settings` 后都要跑一遍（覆盖范围见 §8） |
| [`scale-test.sh`](./session-affinity/scale-test.sh) | 本地验证无状态扩缩容：多个实例共享 Redis，缩容、扩容后 session 不换账号；`./scale-test.sh 1` / `./scale-test.sh 4` 分别验证两种 worker 模式（§5.5） |

---

## 0. 结论

| 目标 | 做法 |
|---|---|
| LiteLLM 扩缩容无状态 | 部署形态固定为**多 pod + HPA**，**必须配置 Redis**（`router_settings.redis_*`）。pin、cooldown 和失败计数全部在 Redis 里，pod 不持有任何路由状态，可以随时增减、滚动重启。每个 pod 跑 `--num_workers 1` 或 `--num_workers 4` 两种模式之一（§5.5） |
| 同一 session 的每一轮都打到同一个账号 | `router_settings.optional_pre_call_checks` 打开 `session_affinity`。pin 存 Redis，所有 pod、所有 worker 共享同一份 |
| 账号**进入 cooldown** 才切换 | 只有 cooldown（或删除 deployment）会让 pin 迁走。`allowed_fails_policy` 决定什么时候进 cooldown：每个 deployment **一个计数器，所有错误类型共用**，存在 Redis 里，统计所有 pod、所有 session 的失败；窗口从第一次失败开始、长度为 `cooldown_time`，成功不清零；计数**超过**当前错误类型的上限才 cooldown（429 上限 5 → 第 6 次；5xx 上限 3 → 第 4 次；401/404 上限 0 → 第 1 次）。上限要按账号的实际 RPM 设定，见 §5.2 |
| 切走后不再来回跳 | `session_affinity_repin_on_failover: true`：pin 迁到接管的账号，原账号恢复后也不切回去。例外：Codex 的加密 reasoning 会把会话拉回原账号（§6） |
| GPT 的加密 reasoning 不跨账号 | `encrypted_content_affinity`：Codex 使用 `store:false` 时，加密 reasoning 只能在生成它的账号里解密。原账号不可用时，LiteLLM 会剥掉这些 reasoning 再转发，请求不失败，但这部分推理上下文丢失 |
| 新会话按账号配额分摊 | `simple-shuffle` + 每个 deployment 的 `weight`，只影响**新** session 的首次落点 |
| 重试用尽前尽量换账号 | `enable_weighted_failover: true`。注意：429 / 5xx / 超时后的重试**可能再次选中刚失败的账号**（§3.3）；这一项在重试用尽后再按组重选一次，排除本请求所有失败过的 deployment |
| 四类客户端都能识别 session | Claude Code、Codex、opencode 由 LiteLLM 内置识别，零配置。WorkBuddy 无法加请求头，用 `wb-` 组 + 每人一把 key（§5.4） |

已知**不会**自动处理、需要运维兜底的情况：

- **403 和 AssumeRole 失败永远不触发 cooldown**（信任策略坏了、ExternalId 不对、IAM/SCP 拒绝了模型）。钉在该账号上的 session 永远不迁走，每一轮都先在这个账号上失败，再随机落到其他账号，缓存几乎每轮重建。必须上线前逐账号预检（§4.1）、上线后告警，发现后删除该账号的 deployment。
- **级联 cooldown**：一个账号 cooldown 后，它的 session 全部压到其余账号上，可能把其余账号也打进 cooldown；全部 cooldown 时整个模型组报错，最长持续 `cooldown_time`（§6）。

不要用的选项：

- **全局 `deployment_affinity`**：它按 key 钉账号，会让一个 key 下的所有 session 挤到同一个账号上。
- **routing group 的 priority 策略 / deployment 的 `order`**：priority 组会直接跳过亲和逻辑；`order` 会把候选限制在最小 order 的 deployment 上，order fallback 时亲和也会被跳过（§5.2）。
- **跨模型 fallback**：换了模型，缓存本来就不通用。

---

## 1. 为什么必须做亲和

Bedrock 的 prompt cache **按账号隔离**。同一段前缀在账号 A 写入缓存，到账号 B 读不到，只能重新写一次：

- **Claude 5.x**：缓存靠 `cache_control` 断点。默认 TTL 5 分钟，支持 1 小时。缓存读按约 0.1× 输入价计费，缓存写约 1.25×（1h 约 2×）。以本仓库 `values.yaml` 里 `claude-opus-5-5` 的价格为例：输入 4e-06，cache read 2e-07，cache write 5e-06。一个 200K token 上下文的 Claude Code 会话，如果每轮都换账号，每轮都要按"写缓存"价付费，而读缓存价只是写缓存价的 1/25（输入价的 1/20）。
- **GPT 6.x（bedrock-mantle）**：OpenAI 式自动前缀缓存，`cache_read_input_token_cost` 约为输入价的 1/10~1/20。Codex 会带 `prompt_cache_key`，LiteLLM 原样透传。
- **GPT 加密 reasoning**：Codex 默认 `store:false` + `include: ["reasoning.encrypted_content"]`。不开 `encrypted_content_affinity` 时，下一轮把加密的 reasoning item 发到另一个账号，上游会直接报 `invalid_encrypted_content`，请求失败。开了以后 LiteLLM 会把请求送回生成它的账号；那个账号不可用时剥掉这些 item 再转发。

所以多账号场景必须保证：**同一个 session 在它的账号健康时绝不换账号**。

---

## 2. 架构

```mermaid
flowchart LR
  subgraph Clients
    CC[Claude Code<br/>X-Claude-Code-Session-Id]
    CX[Codex<br/>session-id + UA codex_*]
    OC[opencode<br/>x-opencode-session-id]
    WB[WorkBuddy<br/>wb- 组 + 每人一把 key]
  end
  GA[Global Accelerator / CloudFront] --> EG[Envoy Gateway<br/>任意 pod，无需 HTTP 粘性]
  CC & CX & OC & WB --> GA
  EG --> P1[LiteLLM pod 1<br/>4 workers] & P2[LiteLLM pod N]
  P1 & P2 <--> R[(Valkey / Redis<br/>deployment_affinity:v1:session:*)]
  P1 & P2 -->|sts:AssumeRole| A[账号 A<br/>Bedrock]
  P1 & P2 -->|sts:AssumeRole| B[账号 B<br/>Bedrock]
  P1 & P2 -->|sts:AssumeRole| C[账号 C<br/>Bedrock]
```

- **一个账号对应一个 deployment**。同一个 `model_name`（如 `claude-sonnet-5-5`）下挂 N 个 deployment，每个 deployment 用自己账号的角色。
- **账号是在 LiteLLM 内部选的，不是在 pod 层选的**。pin 存在 Redis，请求落到任何 pod、任何 worker，读到的都是同一个 pin，所以 Envoy 或 GA 层**不需要**一致性哈希或 cookie 粘性。
- **凭证**：不使用 AK/SK。pod 自己的角色（栈输出 `PodRoleArn`，经 EKS Pod Identity 或 IRSA 绑定）调用各账号角色的 `sts:AssumeRole`（见 §4）。LiteLLM 会缓存临时凭证，到期前自动刷新。

---

## 3. LiteLLM 的亲和机制（v1.113.0 源码）

### 3.1 session id 从哪里来

proxy 对每个请求按下面的优先级提取 session id（`litellm/proxy/litellm_pre_call_utils.py` 中的 `get_chain_id_from_headers` 和后续逻辑），写入 `metadata.session_id`：

| 顺序 | 来源 | 典型客户端 |
|---|---|---|
| 1 | `x-litellm-trace-id` | 显式指定 |
| 2 | `x-litellm-session-id` | 显式指定（推荐给自研或其他客户端） |
| 3 | 任意 `x-<vendor>-session-id`，值满足 `^[A-Za-z0-9_-]{8,}$`；多个都匹配时取第一个 | **Claude Code**：`X-Claude-Code-Session-Id`；**opencode**：`x-opencode-session-id` |
| 4 | `session-id` / `session_id` / `thread-id` / `conversation_id`，**仅当 User-Agent 匹配 `^codex[-_ /]`**（带下划线的两种在本栈会被 Envoy 拒绝，§5.4） | **Codex** |
| 5 | `x-session-id` | opencode 同时发的 `X-Session-Id`（规则 3 没命中时的后备） |
| 6 | Anthropic 请求体 `metadata.user_id` 中的 `_session_<id>` | Claude Code 走 `/v1/messages` 时的兜底 |
| 7 | 请求体 `litellm_session_id` / `metadata.session_id` | SDK 调用方 |
| 8 | Bedrock 透传路由的 `requestMetadata.sessionId` | Bedrock SDK |
| 9 | W3C `baggage: session.id=...` | 带 OTel 的客户端 |

LiteLLM 自己**生成**的 session id（`general_settings.missing_session_id: generate`）会被标成 generated，不参与亲和。没有 session id 的请求走 §5.4 的兜底。

### 3.2 pin 是什么、怎么续期

- **Redis key**：`deployment_affinity:v1:session:<model_group>:<调用方 key 的 sha256>:<session_id>`，值为 `{"model_id": "<deployment id>"}`。
- **作用域**：模型组 + 调用方 + session。两个不同的 virtual key 即使带相同的 session id，也互不影响，客户端无法伪造 session id 去抢别人的 pin。OIDC/JWT 调用方没有 key hash，用 `user_id:<id>` 代替。
- **写入**：选中 deployment 后、真正调用上游**之前**就写入（`async_pre_call_deployment_hook`），采用先写者胜（Redis 上原子 claim）。同一 session 的并发首请求只会有一个账号胜出。
- **续期**：每次命中都会刷新 TTL（滑动过期，TTL = `deployment_affinity_ttl_seconds`）。只要会话还活跃，pin 就不会过期。
- **同一会话里换模型**（如 sonnet → opus）：两个模型组各有各的 pin，可能落到不同账号。这不影响缓存，因为缓存本来就按模型区分。
- **key 没有环境前缀**：pin 的 key 只含模型组、调用方和 session；cooldown 计数器的 key 是 `deployment:<model_info.id>:...`。`model_info.id` 是手写的固定值（§5.1），所以两个环境（比如 staging 和 prod）如果共用一个 Redis，会共享 pin 和 cooldown 状态。本栈每个环境有自己的 ElastiCache，不受影响；共用 Redis 时请给 id 加环境前缀。

### 3.3 一次请求怎么选账号

```
healthy = 模型组内的 deployment − cooldown 中的
          − 本请求已失败、且失败状态不可重试的（400/401/403/404）
  1. encrypted_content_affinity：input 里有 LiteLLM 编码过的加密 item → 只剩生成它的那个账号
                                   （取 input 里第一个带标记的 item）
  2. responses_api_deployment_check：previous_response_id → 生成它的那个账号
  3. session_affinity：有 pin、pin 指向的账号在 healthy 里、且本请求没在它上面失败过 → 只剩它
  4. prompt_caching：（仅当前面没收窄时）按 prompt 前缀找上次服务的账号
  5. routing_strategy（simple-shuffle + weight）：从剩下的里选
```

**重试不一定换账号。** 请求在账号 A 上失败后，路由核心只对"重试也不会好"的状态（400/401/403/404）把 A 从本请求的候选里硬排除（`router-core/src/call.rs:1205-1210`、`select.rs:784-795`）。429、5xx、超时属于可重试状态，A 只要没进 cooldown 就还在候选里：第 3 步不再把请求钉到 A，但第 5 步的 simple-shuffle 仍可能再选中 A（等权重 3 个账号时每次重试约 1/3）。所以一个持续被限流的账号，钉在它上面的 session 有约 1/9 的概率三次尝试全落在 A 上、把 429 返回给客户端；每次重试命中 A 还会让 A 的失败计数加一。`enable_weighted_failover: true` 是兜底：重试用尽后，按组再选一次，排除本请求所有失败过的 deployment。

pin 指向的账号不在 healthy 里（cooldown 中，或本请求刚在它上面失败过）时，这一轮落到其他账号。之后的走向由 `session_affinity_repin_on_failover` 决定，见 §6。

---

## 4. 账号与 IAM

部署、Secret 填写和验证的完整步骤见 [`iam.md`](./session-affinity/iam.md)，下面只讲要点。

每个 Bedrock 账号用 [`bedrock-account-role.yaml`](./session-affinity/bedrock-account-role.yaml) 建一个角色 `litellm-bedrock`。

**信任策略**：允许 LiteLLM 所在账号的 pod 角色来 assume，并要求 ExternalId：

```json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": {"AWS": "arn:aws:iam::<LITELLM_ACCOUNT>:role/<PodRole>"},
    "Action": ["sts:AssumeRole", "sts:TagSession"],
    "Condition": {"StringEquals": {"sts:ExternalId": "<EXTERNAL_ID>"}}
  }]
}
```

`sts:TagSession` 的作用：EKS Pod Identity 的会话自带 session tags，信任策略里没有这项时，AssumeRole 可能被拒。

**权限策略**：与栈 `PodRole` 的内联策略 `CNFPodReadOnly` 相同，即模板里的两条语句（`Resource: "*"`）：

- `BedrockFullAccess`：`bedrock:InvokeModel`、`bedrock:InvokeModelWithResponseStream`、`bedrock:ListFoundationModels`、`bedrock:GetFoundationModel`、`bedrock:ListInferenceProfiles`、`bedrock:GetInferenceProfile`
- `BedrockMantleInference`：`bedrock-mantle:CreateInference`、`bedrock-mantle:GetInference`、`bedrock-mantle:CancelInference`、`bedrock-mantle:DeleteInference`、`bedrock-mantle:ListModels`、`bedrock-mantle:GetModel`

每个账号都要在 Bedrock 控制台开通对应模型。漏开的账号会返回 404（Anthropic 未提交 use case）或 403 `AccessDeniedException`（模型未授权、被 IAM/SCP 拒绝）。404 会让这个账号立即 cooldown、session 迁走；**403 不会**，后果见 §4.1。

LiteLLM 所在账号的 pod 角色需要额外挂 [`litellm-pod-assume-policy.json`](./session-affinity/litellm-pod-assume-policy.json)：对 N 个账号角色 ARN 的 `sts:AssumeRole` / `sts:TagSession`。

角色 ARN 和 ExternalId 放进 `litellm-env` Secret（chart 通过 `environmentSecrets` 注入），**不要写进配置文件**。`litellm-env` 里已有 `GENERIC_CLIENT_SECRET`、`REDIS_PASSWORD` 等键，**不要**用 `kubectl create secret ... | kubectl apply`，它会整体覆盖 Secret、丢掉没写的键。用 [`iam.md`](./session-affinity/iam.md) §3 的 `kubectl patch` 只追加 `BEDROCK_ROLE_ARN_<X>` 和 `BEDROCK_EXTERNAL_ID`，然后 rollout restart。

每个 deployment 的 `aws_session_name`（如 `litellm-acct-a`）会出现在对应账号的 CloudTrail 里，便于按账号排查。费用自然按账号分开计费。

### 4.1 上线前预检（必做）

v1.113.0 里，下面两类账号侧故障**不会**触发 cooldown（`router-core/src/health.rs:86-96` 只对 429/401/402/404/408 和 5xx 做 cooldown，连接类错误一律不做），`allowed_fails_policy` 里也没有能覆盖它们的字段：

| 故障 | LiteLLM 看到的错误 | 结果 |
|---|---|---|
| AssumeRole 失败：信任策略不匹配、ExternalId 不对、pod 角色缺 AssumeRole 权限、角色被删重建 | botocore `AccessDenied` 没有 HTTP 状态 → `APIConnectionError` | 不 cooldown；而且这是可重试错误，重试时还可能再选中这个账号 |
| 模型被拒：模型未授权、IAM/SCP 拒绝 `bedrock:InvokeModel` / `bedrock-mantle:CreateInference` | `AccessDeniedException` → 403 `PermissionDeniedError` | 不 cooldown，重试时会排除这个账号 |

pin 只在账号 cooldown 或被删除时才迁走，所以钉在这种账号上的 session **永远不会迁走**：每一轮先在它上面失败，再随机落到其他账号，缓存几乎每轮重建；AssumeRole 的情况下还有一部分请求直接失败。

因此，一个账号加进 `model_list` 之前：

1. **逐账号预检**：按 [`iam.md`](./session-affinity/iam.md) §4 的步骤，用 pod 的 ServiceAccount 实际 AssumeRole 到该账号，并对 `model_list` 里**每一个实际使用的模型**发一次最小调用（Claude 用 `bedrock-runtime invoke-model` 或 `converse`，GPT 走 bedrock-mantle）。任何一步失败都不能上线这个账号。
2. **上线后告警**：对 LiteLLM 日志里按 deployment 统计的 `APIConnectionError`（含 `AssumeRole`）和 `PermissionDeniedError` 告警，阈值可以很低，这两类错误正常情况下应为 0。
3. **处置**：发现后从 `model_list` 删除该账号的 deployment（或修好角色）。删除会让钉在它上面的 session 迁移一次（§6）。

---

## 5. 配置

完整文件见 [`session-affinity/litellm-config.yaml`](./session-affinity/litellm-config.yaml)，每一项设置的理由都写在行内注释里。下面讲要点。

### 5.1 deployments：每个（模型 × 账号）一条

```yaml
x-bedrock-accounts:
  acct-a: &acct_a
    aws_role_name: os.environ/BEDROCK_ROLE_ARN_A
    aws_external_id: os.environ/BEDROCK_EXTERNAL_ID
    aws_session_name: litellm-acct-a
  # acct-b / acct-c 同理

x-bedrock-models:
  claude-sonnet-5-5: &claude_sonnet_5_5
    model: bedrock/invoke/global.anthropic.claude-sonnet-5-5
    aws_region_name: us-west-2
    cache_control_injection_points:
      - {location: message, role: system}
      - {location: message, index: -1}
  gpt-6.1-sol: &gpt_6_1_sol
    model: bedrock_mantle/openai.gpt-6.1-sol
    aws_region_name: us-east-1

model_list:
  - model_name: claude-sonnet-5-5
    litellm_params: {<<: [*claude_sonnet_5_5, *acct_a], weight: 1}
    model_info: {id: claude-sonnet-5-5@acct-a}
  - model_name: claude-sonnet-5-5
    litellm_params: {<<: [*claude_sonnet_5_5, *acct_b], weight: 1}
    model_info: {id: claude-sonnet-5-5@acct-b}
  # ... 每个模型 × 每个账号
```

三条容易踩的坑：

1. **`model_info.id` 必须手写并保持稳定**。pin 里存的就是这个 id。不手写时，LiteLLM 会用 `litellm_params` 的哈希生成 id，改一次价格或参数，id 就变了，所有在途 session 会被重新随机分配一次。
2. **账号块和模型块的字段不能重叠**。不要让"模型模板"自己再 merge 一个账号，再被另一个账号 merge。PyYAML 下的实测结果是：三个"账号"最后**全部用了第一个账号的角色**，配置看起来没问题，实际上只有一个账号在干活。上面这种"模型块 + 账号块互不相交"的写法不依赖 merge 优先级（Helm 用 Go 的 YAML 库解析 `values.yaml`，优先级规则未必和 PyYAML 一致，互不相交就不受影响）。LiteLLM 会忽略未知的顶层 key（`x-…`），已在 v1.113.0 实测。
3. **其余字段要分两处放**。`x-bedrock-models` 的锚点被 merge 进的是 `litellm_params`，所以模板里只能放 `litellm_params` 的字段：价格（`input_cost_per_token`、`cache_read_input_token_cost` 等）可以放进去。`max_tokens`、`max_input_tokens`、`mode`、`supports_*` 这些是 `model_info` 的字段，放进模板会落到 `litellm_params` 里，不起作用；它们要另建一个锚点，在每条 deployment 的 `model_info` 里和 `id` 一起 merge。更省事的做法是直接用 [`gen-multi-account.py`](./session-affinity/gen-multi-account.py)，它从 `values.yaml` 原样复制 `litellm_params` 和 `model_info`，输出完全展开的 YAML。

`weight` 表示新 session 的分配比例，建议按各账号的 Bedrock 配额（TPM/RPM）设置。调整 weight 只影响之后的新 session，已有 session 不会移动。

### 5.2 router_settings

```yaml
router_settings:
  routing_strategy: simple-shuffle
  redis_host: os.environ/REDIS_HOST          # 必需：pin 和 cooldown 计数在所有 pod/worker 间共享
  redis_port: os.environ/REDIS_PORT
  redis_password: os.environ/REDIS_PASSWORD
  optional_pre_call_checks:
    - encrypted_content_affinity              # GPT 加密 reasoning 回到原账号（正确性）
    - responses_api_deployment_check          # previous_response_id 回到原账号
    - session_affinity                        # 主机制
    - prompt_caching                          # 无 session id 时按前缀尽力而为
  model_group_affinity_config:
    wb-claude-sonnet-5-5: [deployment_affinity, session_affinity]   # 见 §5.4
  deployment_affinity_ttl_seconds: 7200       # pin 滑动 TTL，大于 Claude 最长缓存 TTL（1h）
  session_affinity_repin_on_failover: true    # 切走后留在新账号，不来回跳
  num_retries: 2
  retry_policy:
    AuthenticationErrorRetries: 2             # Bedrock 的 401 是账号侧问题 → 换账号重试
    NotFoundErrorRetries: 2                   # 模型没在该账号开通 → 换账号重试
    BadRequestErrorRetries: 0
    ContentPolicyViolationErrorRetries: 0
    RateLimitErrorRetries: 2
    TimeoutErrorRetries: 1
    InternalServerErrorRetries: 2
    ServiceUnavailableErrorRetries: 2         # Bedrock 的 500/503 映射成 ServiceUnavailableError
  enable_weighted_failover: true              # 重试用尽后排除失败过的 deployment 再选一次
  allowed_fails_policy:                       # 什么时候进 cooldown，语义见下文
    RateLimitErrorAllowedFails: 5
    TimeoutErrorAllowedFails: 3
    InternalServerErrorAllowedFails: 3
    ServiceUnavailableErrorAllowedFails: 3
    BadGatewayErrorAllowedFails: 3
    AuthenticationErrorAllowedFails: 0
    NotFoundErrorAllowedFails: 0
  cooldown_time: 60
```

**`allowed_fails_policy` 的真实语义**（`router-core/src/health.rs:300-366, 538-566`）：

- **一个计数器**：配置的是路由级 policy 时，每个 deployment 只有一个计数器 `deployment:<id>:allowed_fails`，**所有错误类型共用**。3 次 429 加 1 次 500，计数就是 4。
- **全局计数**：计数器在 Redis 里，统计所有 pod、所有 worker、所有 session 打到这个账号上的失败，不是某一个 session 的。
- **固定窗口**：窗口从第一次失败开始，长度等于 `cooldown_time`（这里 60 秒），期间成功**不会**清零。所以没有"连续"的概念。
- **超过才 cooldown**：每次失败先加一，再和**当前这次错误类型**的上限比较，`计数 > 上限` 才 cooldown。429 上限 5 是第 6 次，5xx 上限 3 是第 4 次，401/404 上限 0 是第 1 次。前面 3 次 429、这次是 500 时，4 > 3，立即 cooldown。

**为什么要配，以及怎么定上限**：不配 policy 时，v1.113.0 的默认规则是：组内还有其他 deployment 时，**一次 429 就立即 cooldown**（`health.rs:262`），账号 A 的一个瞬时限流就会让 A 上所有 session 在下一轮集体迁走。配了 policy 也要按流量定上限：计数是整个账号的，一个承载几百个 session 的账号，正常的 Bedrock 限流一分钟就可能超过 5 次，结果所有 session 被迁走。建议按"账号 RPM × 每个 `cooldown_time` 窗口内能容忍的失败比例"来设，并在上线后看 cooldown 日志的频率调整。上限设得越低，§6 里"持续故障期间随机落点"的窗口越短，但对正常限流越敏感。

**为什么 401/404 重试且立即 cooldown**：调用方的 virtual key 错误在 proxy 鉴权阶段就会被拒，到不了 router。到达 router 的 401/404 **绝大多数**是账号侧问题，比如凭证失效、Anthropic use case 未提交。这类错误应该当轮换账号，不该把 401 返回给用户。但这一判断有例外：`NotFoundErrorRetries` 对**任何** 404 都生效，调用方自己造成的 404（如查询不存在的对象）也会被换账号重试，其中一部分会让账号进 cooldown；一次瞬时的 "security token invalid" 401 也会让账号 cooldown 60 秒。**403 和 AssumeRole 失败不在此列**：它们不触发 cooldown，见 §4.1。

**重试语义**：见 §3.3。只有 400/401/403/404 的重试一定换账号；429/5xx/超时的重试可能再次选中失败的账号。`enable_weighted_failover` 只在 `simple-shuffle` 下生效：重试用尽后，在同一个组里排除本请求所有失败过的 deployment 再选一次，只要还有没在 cooldown 的就继续。

**不要做的**：

- 不要在这些模型组上用 `routing_groups` 的 priority 策略：源码中 `is_priority_group` 为真时，session 亲和和前缀亲和都会直接跳过。也不要给 deployment 设 `order`：路由会先把候选限制在 order 最小的 deployment 上，order fallback（`_target_order`）时亲和检查也会直接放行。
- 不要为这些模型配跨模型 fallback（如 opus → sonnet）。换模型等于丢掉缓存，只能作为最后手段。
- 不要全局开 `deployment_affinity`（原因见 §5.4）。

### 5.3 与本仓库现有配置合并

- **Helm（[`values.yaml`](../../values.yaml)）**：把 `litellm-config.yaml` 里的 `x-bedrock-*`、`model_list` 和 `router_settings` 合并进 `proxy_config`，或者直接用 `gen-multi-account.py` 的输出（`proxy_config.model_list` 和 `router_settings`）替换对应部分。
- **CloudFormation 栈**：`LiteLLMValues` 是 **JSON**，不能放 YAML 锚点和 merge key。必须用完全展开的配置：用 `gen-multi-account.py` 生成，再转成 JSON 填进 `LiteLLMValues` 的 `proxy_config`。
- 其余部分保持不变：`general_settings`、`litellm_settings`、`access_policy` 回调、`key_generation_settings`。现有 `router_settings.redis_*` 已经指向栈内的 ElastiCache Serverless（Valkey），直接沿用即可。

### 5.4 客户端

各客户端可直接复制的配置和验证方法见 [`clients.md`](./session-affinity/clients.md)。

| 客户端 | 如何带 session id | 需要配置吗 |
|---|---|---|
| **Claude Code** | 每个会话带 `X-Claude-Code-Session-Id`。subagent 会额外带 `x-claude-code-agent-id`，但 session id 不变，所以和主会话落在**同一账号**。走 `/v1/messages` 时还会在 `metadata.user_id` 里带 `_session_<id>` 作为兜底 | 不需要：`ANTHROPIC_BASE_URL=https://<GA 域名>`，`ANTHROPIC_AUTH_TOKEN=<virtual key>` |
| **Codex** | `session-id` / `thread-id`，**仅在 User-Agent 以 `codex_` / `codex-` 开头时被识别**。旧版本发的 `session_id` / `conversation_id` 会被网关整体拒绝（见下文） | 不需要：`~/.codex/config.toml` 里配 `[model_providers.litellm]`，`base_url = "https://<GA 域名>/v1"`，`wire_api = "responses"`。不要经过会改写 User-Agent 的中间代理 |
| **opencode** | `x-opencode-session-id`（§3.1 规则 3）；同时发的 `X-Session-Id` 是后备（规则 5），主会话里两者的值相同。subagent 另带 `x-opencode-parent-session-id` / `x-parent-session-id`，最终取子会话 id 还是父会话 id 取决于请求头顺序，见 clients.md | 不需要：provider 的 `baseURL` 指向 `https://<GA 域名>/v1` |
| **WorkBuddy** | 不发 LiteLLM 能识别的会话头，也没有自定义请求头的入口（clients.md） | 需要：用 `wb-claude-sonnet-5-5` 组，每个用户一把 key |

**带下划线的请求头会被网关拒绝（已在线上网关实测）。** Envoy Gateway 在请求到达 LiteLLM 之前就拒绝名字里带 `_` 的请求头，所以发 `session_id` / `conversation_id` 的旧版 Codex（codex-api 拆分之前）**整个请求失败**，不只是丢失亲和。要求：使用发连字符头 `session-id` / `thread-id` 的 Codex 版本。网关侧的替代方案是把 ClientTrafficPolicy 设为 `headers.withUnderscoresAction: Allow`，但这条策略（`edge-http`）由网关上的所有路由共用，也是 CloudFormation 客户端 IP 配置的一部分（见 CloudFormation/README.md），不要从本文直接修改，只能作为需要单独评审的变更。检查方法（只读请求）：

```bash
curl -sS -o /dev/null -w '%{http_code}\n' https://<GA 域名>/v1/models                                   # 200
curl -sS -o /dev/null -w '%{http_code}\n' -H 'session-id: abcdefgh12' https://<GA 域名>/v1/models      # 200
curl -sS -o /dev/null -w '%{http_code}\n' --http1.1 -H 'session_id: abcdefgh12' https://<GA 域名>/v1/models  # 400
curl -sS -o /dev/null -w '%{http_code}\n' --http2 -H 'session_id: abcdefgh12' https://<GA 域名>/v1/models    # HTTP/2 流被重置（INTERNAL_ERROR）
```

**WorkBuddy（以及任何不在上表的客户端）**，按以下顺序选择：

1. **先确认它发了什么**：用它跑一个多轮对话，然后查 spend log（§7.1）。如果同一对话的每一行 `session_id` 都相同，说明它的请求头里已经带了某个 `x-<vendor>-session-id`，规则 3 自动生效，**不需要任何配置**。
2. **能加自定义请求头、并且有会话级变量时**：配 `x-litellm-session-id: <会话 id>`。当前 WorkBuddy 没有这个入口。
3. **都做不到时（WorkBuddy 的推荐做法）**：让这类客户端改用 **`wb-claude-sonnet-5-5` 模型组**（`litellm-config.yaml` 里的 per-key 组），并**给每个用户单独发一把 virtual key**。这个组开启了按 key 亲和（`deployment_affinity`），同一个 key 的所有请求固定在一个账号上，缓存稳定。代价是同一用户的多个对话不再分散到多个账号，但不同用户之间仍按 weight 分摊。组名不含 `/`：WorkBuddy 的模型名称字段是否接受 `/` 没有实测，用 `wb-` 前缀避开这个问题。注意 key pin 没有 re-pin（§6）。
4. **什么都不做**：只能依赖 `prompt_caching` 前缀亲和。它在请求成功后**异步**记录"这个前缀上次在哪个账号"，只对达到缓存最小 token 数的 prompt 生效。实测（§8）无 session id 时 9 组对话中只有 6 组全程在同一账号，**不满足"一定同账号"的要求**，只能算尽力而为。

**为什么 `deployment_affinity` 不全局开**：它的 pin 是"key → 账号"。新 session 第一轮没有 session pin 时，会先命中 key pin，于是这个 session 的 pin 也被写成 key 的账号。结果是**一个 key 的所有 session 都挤到一个账号上**；如果是团队共用一个 key，整个团队都压在一个账号上，账号配额会被打穿。`model_group_affinity_config` 里列出的组**整体替换**全局开关（所以 `wb-` 组没有 `responses_api_deployment_check`，对 Claude 无影响），未列出的组仍按全局设置（只开 `session_affinity`），实测互不影响。`encrypted_content_affinity` 例外，它是全局开关和组配置取并集。

---

### 5.5 部署形态：多 pod + HPA，Redis 必需

LiteLLM 始终以**多个 pod、由 HPA 按 CPU 扩缩**的形态部署，所以：

- **必须配置 Redis**：`router_settings.redis_host` / `redis_port` / `redis_password`，用栈内的 ElastiCache Serverless（Valkey），值从 `litellm-env` Secret 注入。不支持不配 Redis 的部署。
- 有了 Redis，pod 就是**无状态**的：session pin、按 key 的 pin（`wb-` 组）、cooldown 状态、`allowed_fails` 计数和 `prompt_caching` 的前缀 pin 都在 Redis 里。加密 reasoning 和 `previous_response_id` 的亲和把 deployment id 编码在响应本身里，不依赖任何存储。HPA 扩容、缩容、滚动重启、节点回收时，任何一个 session 都不会换账号（§8 `scale-test.sh` 实测）。
- 不需要在 Envoy、GA 或 Service 上做任何粘性（cookie、一致性哈希、`sessionAffinity: ClientIP`）：请求落到哪个 pod 都一样。

**worker 数在哪里配**：`num_workers` 是 proxy 进程的启动参数，不在 `config.yaml` 里。改两处，保持一致：

- [`values.yaml`](../../values.yaml) 的 `args`：`["--config", "/etc/litellm/config.yaml", "--host", "::", "--num_workers", "4"]`
- `CloudNativeFormationLitellm.yaml` 中 `LiteLLMValues` 的 `"args"`（同上）

也可以用环境变量 `NUM_WORKERS` 设置；两者都写时以启动参数为准，都不写时默认 1。

两种模式的 session 亲和配置**完全相同**（同一份 `router_settings`，同样必须配 Redis），区别只在 pod 的粒度：

| | `--num_workers 4`（当前默认） | `--num_workers 1` |
|---|---|---|
| 每个 pod | 4 个进程，一个 pod 占一台 m8g.xlarge | 1 个进程，pod 更小，一台节点可放多个 |
| 资源（每 pod） | requests 2 CPU / 10Gi，limits 4 CPU / 10Gi（`values.yaml` 现有规格） | 起步：requests 500m CPU / 2.5Gi，limits 1 CPU / 2.5Gi（内存 request = limit），即 4 worker 规格的 1/4。实测（§8，测试配置）1 worker 实例约 1.05GiB，4 worker 约 5.1GiB，内存基本按进程数线性增长；上线前用生产 `model_list` 实测空载内存再定，至少留 2 倍余量 |
| HPA | min 3、max 30，CPU 60% | 同样 CPU 60%；要达到同样的总容量，min / max 约为 4 worker 模式的 4 倍（如 min 6、max 120），并保证 min ≥ 2 且分布在不同 AZ |
| 扩缩粒度 | 每次增减 4 个进程 | 每次增减 1 个进程，更细 |
| 数据库连接 | `database_connection_pool_limit` 按每个 worker 计：4 × 10 × 30 = 1200 | 1 × 10 × maxReplicas；maxReplicas 放大 4 倍时总数不变，仍要核对 Aurora `max_connections` |
| 进程内负载 | 4 个 worker 之间由内核分配连接，长流式请求可能让某个 worker 偏忙 | 每个 pod 一个进程，负载均衡完全由 Service / Envoy 完成 |
| 注意 | — | 不要同时设置 `--max_requests_before_restart`：只有 1 个 worker 时进程回收期间 pod 无法服务，v1.113.0 启动时会对此告警 |

选择建议：

- **默认用 `--num_workers 4`**：现有规格、HPA 和连接数估算都按它测过，pod 数少。
- 需要更细的扩缩粒度、想用更小的节点，或者希望负载均衡完全交给 Service / Envoy 时，用 `--num_workers 1`，同时按上表同步调整资源、HPA 上下限和连接数估算。

两种模式都要保持本仓库原有的约束：HPA 只按 CPU（内存是固定基线，按内存扩会一直顶在 maxReplicas），`preStop` + `terminationGracePeriodSeconds 660` 保证缩容不切断长流式请求，PDB `maxUnavailable: 1`。

## 6. 故障语义

只有两件事会让 session 的 pin 迁走：pin 指向的账号**进入 cooldown**，或者它的 deployment **被删除**（`session_affinity_repin_on_failover` 的迁移条件是"不在 cooldown 中的已注册 deployment"，`router_rust/steps/callbacks.py:213-224`）。其他任何失败都只影响当轮。

| 情况 | 行为 | pin |
|---|---|---|
| 账号健康 | 每轮都在 pin 的账号 | 滑动续期 |
| **单次** 429/5xx/超时（账号没进 cooldown） | 这一轮重试，可能落到其他账号，也可能再次选中原账号（§3.3）；下一轮回到原账号 | 不变 |
| 持续 429/5xx（计数超过上限之前） | 每一轮都先在原账号上失败，再**随机**重试（可能再次落回原账号，实测先 B 后 A）；有一定概率三次都失败、错误返回给客户端 | 不变 |
| 持续 429/5xx（计数超过上限，原账号 cooldown） | session 迁到接管的账号并固定下来 | 迁到新账号 |
| 401/404（账号侧） | 当轮重试到其他账号（一定排除原账号），原账号立即 cooldown | 迁到新账号 |
| **403 / AssumeRole 失败**（模型未授权、信任策略或 ExternalId 错误） | **不 cooldown**。每一轮都先在这个账号上失败，再随机落到其他账号；AssumeRole 失败时重试还可能再选中它，部分请求直接失败 | **永远不迁**，缓存几乎每轮重建。靠 §4.1 的预检和告警发现，删除该 deployment 后才迁 |
| 原账号恢复、cooldown 结束 | **不切回**：session 留在新账号，避免缓存第二次重建 | 保持新账号 |
| Codex/GPT：原账号恢复 | `encrypted_content_affinity` 按 input 里**第一个**带标记的加密 item 选账号，它的优先级高于 session pin。历史里还有原账号生成的 item 时，会话会被**拉回原账号**。原账号 cooldown 期间，这些 item 会被剥掉再转发（请求不失败，但推理上下文丢失） | pin 仍指向新账号，但实际被加密内容覆盖 |
| `wb-` 组的 key pin，账号 cooldown | key pin 没有 re-pin：cooldown 期间这个用户的每个请求都随机落到其他账号，恢复后回到原账号 | key pin 不变 |
| 级联 cooldown / 只剩一个健康账号 | 账号 A cooldown 后，A 上的 session 全部迁到 B、C 并留在那里；B、C 可能因此被打出 429、也进 cooldown。全部 cooldown 时 healthy 为空，整个模型组报错，最长持续 `cooldown_time`。A 恢复后，迁走的 session 也不会回来，B、C 的负载要等这些 session 结束才回落 | 迁走后不回 |
| 流式响应中途失败 | 重试和换账号只发生在**第一个字节之前**。Bedrock 的 ThrottlingException 可能出现在事件流内部，这时错误直接返回给客户端（Claude Code / Codex 会自己重试，下一轮仍按 pin 走）。re-pin 只在完整成功的响应之后发生。LiteLLM 有 `enable_mid_stream_fallback_continuation`，本配置未开启 | 不变 |
| 删除某个账号的 deployment | 视同不可用，该账号上的 session 迁移一次 | 迁到新账号 |
| 新增账号 | 只接新 session，已有 session 不动 | 不变 |
| pod 滚动重启、扩缩容 | pin 存在 Redis 里，pod 无状态，不受影响（§8 `scale-test.sh`：缩容、扩容后 0 个 session 换账号） | 不变 |
| Redis 故障 | 这是故障，不是可选的运行方式（§5.5）。故障期间请求不会失败，但 session 可能落到多个账号、缓存命中率下降，cooldown 判断也不再全局一致。需要对 Redis 可用性告警并尽快恢复；恢复后 pin 重新生效 | 故障期间不可靠 |
| session 空闲超过 2h（TTL） | pin 过期，下一轮按 weight 重新分配。此时 Claude 缓存（≤1h）早已失效，没有额外损失 | 重新分配 |

"持续故障时随机落点"是 v1.113.0 的固有行为：在原账号进入 cooldown 之前，每个失败轮次都先打原账号，再从候选里随机挑（原账号仍在候选里），没有"固定备用账号"的选项。`prompt_caching` 有时会让这些轮次落到同一个账号（上次服务过这个前缀的账号），但不保证。把 `allowed_fails` 调小，这个窗口就更短，但对正常限流也更敏感（§5.2）。

---

## 7. 线上验证

### 7.1 每个 session 是否只用了一个账号（Postgres，`LiteLLM_SpendLogs`）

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

-- 各账号的新 session 分摊情况（按 session 首次请求统计）
SELECT model_group, model_id, count(*) AS sessions
FROM (SELECT DISTINCT ON (session_id) session_id, model_group, model_id
      FROM "LiteLLM_SpendLogs"
      WHERE "startTime" > now() - interval '24 hours' AND session_id IS NOT NULL
      ORDER BY session_id, "startTime") first_calls
GROUP BY 1, 2 ORDER BY 1, 2;
```

`model_id` 就是 §5.1 手写的 `<模型>@acct-x`，账号一目了然。缓存命中情况看同一张表 `metadata.usage_object` 里的 cache read token，或者直接看 Prometheus/日志里的 `cache_read_input_tokens`。

### 7.2 Redis 里的 pin

ElastiCache Serverless 只接受 TLS，并以 cluster 模式对外，所以 `redis-cli` 要加 `--tls` 和 `-c`。`--scan` 只遍历当前连上的那个节点，结果可能不完整，只适合抽查：

```bash
R="redis-cli --tls -c -h <valkey endpoint> -p 6379"   # 有密码时加 --user/--pass
$R --scan --pattern '*deployment_affinity:v1:session:*' | head
$R GET  '<key>'   # {"model_id": "claude-sonnet-5-5@acct-b"}
$R TTL  '<key>'   # ≤ 7200，活跃 session 每轮刷新
```

### 7.3 Bedrock 侧

- 各账号 CloudWatch 的 `AWS/Bedrock` 指标 `CacheReadInputTokenCount` 与 `CacheWriteInputTokenCount` 的比值，是衡量效果的最终指标。亲和生效后，长会话的读写比应该远大于 1。
- Claude 走的是 `global.` 跨区推理配置文件，由 AWS 决定实际在哪个 Region 执行。如果同一账号内的请求被调度到不同 Region，缓存仍可能未命中。这部分 LiteLLM 无法控制，以上面的实测比值为准。如果比值明显偏低，可以评估改用区域型推理配置文件。
- 按账号统计 403 `AccessDeniedException` 和 AssumeRole 失败（CloudTrail 里 `aws_session_name` = `litellm-acct-x`）。这两类错误不会触发 cooldown（§4.1），只能靠告警发现。

---

## 8. 本地验证记录（2026-12-08，v1.113.0）

`./session-affinity/scale-test.sh 4` 和 `./session-affinity/scale-test.sh 1`（无状态扩缩容，§5.5）：两个 LiteLLM 实例共享一个 Redis，请求在实例间轮流分发（模拟 Service / Envoy 把请求分到不同 pod）；然后删掉一个实例（缩容），再新起一个实例（扩容），同一批 session 继续发请求。两种模式退出码均为 0：

```
--num_workers 4
[PASS] no session split across instances        30 sessions x 8 turns over 2 instances: 0 split, 0 errors
[PASS] scale-in kept every session on its account   0 sessions left their account, 0 errors
[PASS] scale-out kept every session on its account  0 sessions left their account, 0 errors
memory after traffic: 5.17GiB / 5.10GiB per instance

--num_workers 1
[PASS] no session split across instances        30 sessions x 8 turns over 2 instances: 0 split, 0 errors
[PASS] scale-in kept every session on its account   0 sessions left their account, 0 errors
[PASS] scale-out kept every session on its account  0 sessions left their account, 0 errors
memory after traffic: 1.05GiB / 1.05GiB per instance
```

内存数字来自测试配置（只有 mock 模型、没有数据库），只用于比较两种模式；生产规格以 `values.yaml` 和线上实测为准。

`./session-affinity/affinity-test.sh`：3 个模拟账号 + Redis + LiteLLM 4 workers，`router_settings` 原样取自 `litellm-config.yaml`。每项故障检查使用独立的模型组，所以各项检查的失败计数器、cooldown 和 pin 互不影响。脚本另外启动一个关闭 `enable_weighted_failover` 的对照实例。全程约 2 分钟，不需要 AWS。退出码 0：

```
[PASS] sticky: 40 sessions x 12 turns: 0 sessions split, 0 client-visible errors []; account of each session's first turn {'acct-b': 22, 'acct-a': 9, 'acct-c': 9}
[PASS] spread: new sessions use every account
[PASS] single 429: home acct-a, failed turn -> acct-c, then ['acct-a', 'acct-a', 'acct-a', 'acct-a', 'acct-a']
[PASS] 401 -> re-pin: home acct-c, during ['acct-a' x5], after fix ['acct-a' x3]
[PASS] sustained 500 -> re-pin, no ping-pong: home acct-c, during ['acct-a','acct-a','acct-b','acct-a',...], after recovery+cooldown ['acct-a' x4]
[PASS] wb-claude-sonnet-5-5 group: per-key pin without session id: {'acct-a': 20}
[PASS] normal group not pinned per key: {'acct-b': 10, 'acct-c': 8, 'acct-a': 2}
[PASS] sustained 429 on the pinned account: enable_weighted_failover=True: 30 turns, 0 client-visible errors, pin now acct-c
[LIMIT] 403 on the pinned account: pin stayed on home, every turn failed over (0 errors reached the client)
[LIMIT] connection error on the pinned account: pin MOVED to acct-b, 0 errors reached the client
[INFO] sustained 429, enable_weighted_failover=False: 0 client-visible errors in this run (1 x HTTP429 in an earlier run)
```

几项结果的解读：

- **持续 429**：开启 `enable_weighted_failover` 时，两次运行都是 0 个客户端错误。关闭时，一次运行出现了 1 个 HTTP429，另一次为 0。这和 H2 一致：重试可能再次选中刚失败的账号，所以客户端会不会看到错误是概率性的。`enable_weighted_failover` 的作用是在重试用完之后，排除失败的账号再选一次。
- **403（LIMIT）**：账号不会进入 cooldown，pin 也不会迁走。每一轮都会先在原账号上失败一次，再切到其他账号，这一轮的缓存就浪费了。所以必须依赖 §4.1 的上线前预检和告警来发现这种账号。
- **连接错误（LIMIT）**：模拟账号直接断开 socket 时，pin 迁走了。原因是 openai provider 会把这种断开映射成可以触发 cooldown 的错误类型，这和"连接错误不触发 cooldown"的源码结论不矛盾，只是这里走了另一条映射。但 Bedrock 的 AssumeRole 失败（STS ClientError 被映射为 `APIConnectionError`）这条路径，mock 模拟不了，目前只在源码层面确认它不会触发 cooldown。

40 个 session 覆盖 Claude Code、Codex、opencode 和显式 header 四种标识方式，每类 10 个。另外两项单独测试：

- 无 session id、只靠 `prompt_caching`：9 组 × 4 轮中有 6 组全程同账号（§5.4 第 4 条）。
- 30 个共享同一段长 system prompt 的 Claude Code 式会话：首次落点分布为 11/9/10，`prompt_caching` 没有把新 session 集中到同一个账号。

这两项 `prompt_caching` 的数字来自一次性的临时脚本，**不是**随仓库提供的 `affinity-test.sh` 的输出，用 `affinity-test.sh` 无法复现。

升级 LiteLLM 后先运行 `./affinity-test.sh <新镜像>`，全部 PASS 后再上线。
