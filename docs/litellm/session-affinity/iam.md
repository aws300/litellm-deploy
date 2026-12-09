# 跨账号 Bedrock 角色：部署与验证

本文是 [`../session-affinity.md`](../session-affinity.md) §4 的落地步骤。涉及两个文件：

| 文件 | 部署位置 | 作用 |
|---|---|---|
| [`bedrock-account-role.yaml`](./bedrock-account-role.yaml) | **每个** Bedrock 账号各一次 | 建角色 `litellm-bedrock`：信任 LiteLLM 的 pod 角色（要求 ExternalId），权限与 pod 角色的 Bedrock 部分完全一致 |
| [`litellm-pod-assume-policy.json`](./litellm-pod-assume-policy.json) | LiteLLM 所在账号，挂到 pod 角色上 | 允许 pod 角色对 N 个账号角色执行 `sts:AssumeRole` / `sts:TagSession` |

角色的权限照抄 `CloudNativeFormationLitellm.yaml` 中 `PodRole` 的内联策略 `CNFPodReadOnly`（Sid `BedrockFullAccess`、`BedrockMantleInference`），没有放宽也没有收窄。主模板改了这两段，这里要同步改。模板头部注释写明了它**不做**的事：不开通模型、不管配额、不收窄到具体模型 ARN、不授予 Bedrock 以外的任何权限。

下文用到的变量：

```bash
export POD_ROLE_ARN=$(aws cloudformation describe-stacks --stack-name <LITELLM_STACK> \
  --query "Stacks[0].Outputs[?OutputKey=='PodRoleArn'].OutputValue" --output text)
export EXTERNAL_ID=$(openssl rand -hex 24)   # 生成一次，所有账号共用，保存到密码库
```

ExternalId 不是密钥，作用是防止 confused deputy，但也不要写进 Git 或配置文件。

---

## 1. 在每个 Bedrock 账号部署角色

### 1.1 逐账号 `aws cloudformation deploy`

用对应账号的凭证（profile）各执行一次。IAM 是全局服务，选任意一个 region 部署即可，建议各账号统一用同一个 region，方便以后查找：

```bash
for P in bedrock-a bedrock-b bedrock-c; do
  aws cloudformation deploy --profile "$P" --region us-west-2 \
    --stack-name litellm-bedrock-role \
    --template-file docs/litellm/session-affinity/bedrock-account-role.yaml \
    --capabilities CAPABILITY_NAMED_IAM \
    --parameter-overrides \
      TrustedPrincipalArn="$POD_ROLE_ARN" \
      ExternalId="$EXTERNAL_ID"
  aws cloudformation describe-stacks --profile "$P" --region us-west-2 \
    --stack-name litellm-bedrock-role \
    --query "Stacks[0].Outputs[?OutputKey=='RoleArn'].OutputValue" --output text
done
```

`CAPABILITY_NAMED_IAM` 是必需的，因为模板指定了 `RoleName`。角色名可用 `RoleName=...` 覆盖，但要和 Secret 里的 ARN 一致。

### 1.2 StackSets（账号多、或用 AWS Organizations 时）

在管理账号（或委托管理员账号）中执行。service-managed 方式按 OU 下发，新账号加入 OU 后自动部署：

```bash
aws cloudformation create-stack-set --region us-west-2 \
  --stack-set-name litellm-bedrock-role \
  --template-body file://docs/litellm/session-affinity/bedrock-account-role.yaml \
  --capabilities CAPABILITY_NAMED_IAM \
  --permission-model SERVICE_MANAGED \
  --auto-deployment Enabled=true,RetainStacksOnAccountRemoval=false \
  --parameters \
    ParameterKey=TrustedPrincipalArn,ParameterValue="$POD_ROLE_ARN" \
    ParameterKey=ExternalId,ParameterValue="$EXTERNAL_ID"

# 只下发到一个 region：IAM 是全局的，多个 region 会因为角色重名而失败
aws cloudformation create-stack-instances --region us-west-2 \
  --stack-set-name litellm-bedrock-role \
  --deployment-targets OrganizationalUnitIds=<OU_ID> \
  --regions us-west-2 \
  --operation-preferences FailureToleranceCount=0,MaxConcurrentCount=5
```

不用 Organizations 时改为 `--permission-model SELF_MANAGED`（各目标账号需事先有 `AWSCloudFormationStackSetExecutionRole`），`create-stack-instances` 改用 `--accounts <A> <B> <C>`。

如果 LiteLLM 所在账号本身也是 Bedrock 账号之一，可以同样部署这个角色（pod 角色 assume 同账号的角色），也可以让那个 deployment 不设 `aws_role_name`、直接用 pod 自身凭证。前者的好处是所有账号的配置形态一致，CloudTrail 里都能看到 `aws_session_name`。

---

## 2. 给 LiteLLM 的 pod 角色加 AssumeRole 权限

把 `litellm-pod-assume-policy.json` 里的 `<ACCOUNT_A>`、`<ACCOUNT_B>`、`<ACCOUNT_C>` 换成真实账号 ID，账号多就继续加行。然后在 LiteLLM 所在账号建一个托管策略，挂到 pod 角色上：

```bash
POD_ROLE_NAME=${POD_ROLE_ARN##*/}
sed -e 's/<ACCOUNT_A>/111111111111/' -e 's/<ACCOUNT_B>/222222222222/' -e 's/<ACCOUNT_C>/333333333333/' \
  docs/litellm/session-affinity/litellm-pod-assume-policy.json > /tmp/litellm-pod-assume-policy.json

POLICY_ARN=$(aws iam create-policy --policy-name litellm-assume-bedrock-accounts \
  --policy-document file:///tmp/litellm-pod-assume-policy.json --query Policy.Arn --output text)
aws iam attach-role-policy --role-name "$POD_ROLE_NAME" --policy-arn "$POLICY_ARN"
```

用托管策略而不是 `put-role-policy`：主模板的 `PodRole` 只声明了内联策略 `CNFPodReadOnly`，没有声明 `ManagedPolicyArns`，所以栈更新不会动这个单独挂上去的托管策略。以后增减账号时用 `aws iam create-policy-version --set-as-default` 更新策略文档。长期更干净的做法是把这条语句直接写进主模板的 `PodRole`。

---

## 3. 填 `litellm-env` Secret

`litellm-env` 里已经有 `GENERIC_CLIENT_SECRET`、`REDIS_PASSWORD` 等其他键。用 `kubectl create secret ... | kubectl apply` 会整体覆盖，漏写的键就丢了。只追加新键时用 patch：

```bash
kubectl patch secret litellm-env -n litellm --type merge -p "$(cat <<EOF
{"stringData": {
  "BEDROCK_ROLE_ARN_A": "arn:aws:iam::111111111111:role/litellm-bedrock",
  "BEDROCK_ROLE_ARN_B": "arn:aws:iam::222222222222:role/litellm-bedrock",
  "BEDROCK_ROLE_ARN_C": "arn:aws:iam::333333333333:role/litellm-bedrock",
  "BEDROCK_EXTERNAL_ID": "$EXTERNAL_ID"
}}
EOF
)"
kubectl rollout restart deployment -n litellm <litellm-deployment>   # 环境变量只在启动时读取
```

键名要和 [`litellm-config.yaml`](./litellm-config.yaml) 里 `os.environ/BEDROCK_ROLE_ARN_<X>`、`os.environ/BEDROCK_EXTERNAL_ID` 一一对应。

---

## 4. 只读验证

用与 LiteLLM 相同的身份来验证：主模板的 Pod Identity 绑定的是 namespace `litellm`、ServiceAccount `litellm-sa`，所以起一个使用该 ServiceAccount 的临时 pod，它拿到的就是 pod 角色的凭证。

```bash
kubectl run aws-check -n litellm --rm -it --restart=Never \
  --image=public.ecr.aws/aws-cli/aws-cli:latest \
  --overrides='{"spec":{"serviceAccountName":"litellm-sa"}}' \
  --env=EXTERNAL_ID="$EXTERNAL_ID" --command -- bash
```

在 pod 里：

```bash
aws sts get-caller-identity          # 应为 assumed-role/<...>-PodRole/...

ROLE=arn:aws:iam::111111111111:role/litellm-bedrock
eval "$(aws sts assume-role --role-arn "$ROLE" --role-session-name litellm-check \
  --external-id "$EXTERNAL_ID" \
  --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' --output text |
  awk '{print "export AWS_ACCESS_KEY_ID="$1" AWS_SECRET_ACCESS_KEY="$2" AWS_SESSION_TOKEN="$3}')"

aws sts get-caller-identity          # 应为 111111111111 的 assumed-role/litellm-bedrock/litellm-check
aws bedrock list-foundation-models --region us-west-2 --query 'modelSummaries[].modelId' --output text | tr '\t' '\n' | head
aws bedrock list-inference-profiles --region us-west-2 --query 'inferenceProfileSummaries[].inferenceProfileId' --output text | tr '\t' '\n' | grep -i -e claude -e glm -e kimi
```

以上全部是只读调用。要确认模型确实已开通，可以再发一次最小调用（会产生几个 token 的费用）：

```bash
aws bedrock-runtime converse --region us-west-2 \
  --model-id global.anthropic.claude-haiku-5-5 \
  --messages '[{"role":"user","content":[{"text":"ping"}]}]' \
  --inference-config maxTokens=5 --query 'output.message.content[0].text'
```

每个账号重复一遍（`unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN` 后换 `ROLE`）。

常见失败：

| 现象 | 原因 |
|---|---|
| `assume-role` 返回 `AccessDenied ... not authorized to perform: sts:AssumeRole on resource` | pod 角色缺 §2 的策略，或策略里的账号 ID / 角色名写错 |
| `assume-role` 返回 `AccessDenied`，且 pod 侧策略已确认正确 | 目标账号信任策略不匹配：ExternalId 不一致，或 pod 角色删掉重建过（信任策略里的 principal 变成了旧角色的唯一 ID，重新 update 一次该账号的栈即可） |
| `get-caller-identity` 仍是节点角色 | 临时 pod 没用 `litellm-sa`，或 Pod Identity agent 未运行 |
| `converse` 返回 `AccessDeniedException ... model access` / 404 | 该账号未在 Bedrock 控制台开通这个模型 |

这几类失败上线后**不会**被 LiteLLM 自动隔离：AssumeRole 失败在 LiteLLM 里是 `APIConnectionError`，Bedrock 的 `AccessDeniedException` 是 403，两者都不触发 cooldown，钉在该账号上的 session 永远不会迁走（[`../session-affinity.md`](../session-affinity.md) §4.1、§6）。所以本节必须逐账号、逐个实际使用的模型跑通，才能把这个账号加进 `model_list`。

角色链（Pod Identity 凭证 → AssumeRole）的会话时长上限是 1 小时，与模板的 `MaxSessionDuration` 无关；LiteLLM 会在到期前自动刷新，不需要调大。
