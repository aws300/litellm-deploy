# acp-proxy 升级到 0.3.0（ghcr.io/heisnash）并扩到 6 副本

适用于用 [`acp-proxy/CloudNativeFormation.yaml`](../acp-proxy/CloudNativeFormation.yaml)
建的 Stack（`DeployAcpProxy=true`）。目标：

- 镜像 `ghcr.io/aws300/acp-proxy-server:0.2.3` → **`ghcr.io/heisnash/acp-proxy:0.3.0`**
- Chart `oci://ghcr.io/aws300/charts/acp-proxy` 0.2.3 → **`oci://ghcr.io/heisnash/charts/acp-proxy` 0.3.0**
- 副本 2 → **6**

全部步骤做成了一个脚本：[`acp-proxy-upgrade/upgrade.sh`](acp-proxy-upgrade/upgrade.sh)。下文说明它做什么、为什么这样做、
不用脚本时怎么手动做，以及如何回滚。

---

## 1. 改什么

只改 Stack 的 5 个参数，模板不动（`--use-previous-template`），其它参数全部 `UsePreviousValue`：

| 参数 | 模板默认（旧） | 新值 |
|---|---|---|
| `AcpProxyChartRef` | `oci://ghcr.io/aws300/charts/acp-proxy` | `oci://ghcr.io/heisnash/charts/acp-proxy` |
| `AcpProxyChartVersion` | `0.2.3` | `0.3.0` |
| `AcpProxyImageRepository` | `ghcr.io/aws300/acp-proxy-server` | `ghcr.io/heisnash/acp-proxy` |
| `AcpProxyImageTag` | `""`（= chart appVersion） | `0.3.0`（显式钉住，不依赖 appVersion） |
| `AcpProxyReplicas` | `2` | `6`（模板允许 1–10） |

已核对：

- **chart 0.2.3 与 0.3.0 只差默认镜像仓库和 Chart 元数据**（`home`/`sources`），StatefulSet 模板完全相同。所以
  `helm upgrade` 不会碰到 "Forbidden: updates to statefulset spec"，也不会走 Lambda 里"孤儿删除 StatefulSet 再删全部 Pod"
  的分支。
- 这 5 个参数**只被 `AcpProxyDeploy`（`Custom::AcpProxyDeploy`）引用**，所以 change set 里应该只有这一个资源是 `Modify`。
  脚本发现还有别的资源要改时会拒绝执行（除非加 `--allow-other-changes`）。
- `ghcr.io/heisnash/charts/acp-proxy:0.3.0` 和 `ghcr.io/heisnash/acp-proxy:0.3.0`（linux/arm64）都能**匿名拉取**。
  Lambda 拉 chart 不带凭据，节点拉镜像也没有 imagePullSecret，两者都必须是 public。脚本在 preflight 里会再查一次。

### 为什么走 Stack Update，而不是直接 `helm upgrade`

`AcpProxyDeploy` 的 Lambda 在**每次** Stack Update 时都会重新执行
`helm upgrade --install ... -f <它重新生成的 values>`。values 里的 admin token、API key、store key、Aurora/Valkey DSN、
Cognito client secret 和两个域名都由它重新生成。手工 `helm upgrade --set image.tag=...` 当时能生效，但下一次 Stack Update
（哪怕只是改别的参数）就会被覆盖回 Stack 参数里的值。所以版本和副本数必须写进 Stack 参数。

另外，Lambda 只等**一个** Pod Ready 就向 CloudFormation 报 SUCCESS，而且它不带 `--wait`。所以 Stack 变成 `UPDATE_COMPLETE`
时，StatefulSet 往往还在滚动。脚本会自己等 `kubectl rollout status`，并确认 6 个 Pod 都在新镜像上。

---

## 2. 影响（升级前必读）

### 2.1 所有 Pod 滚动重启

镜像变了，`acp-proxy-0`/`acp-proxy-1` 会逐个重建，`acp-proxy-2..5` 会同时新建（`podManagementPolicy: Parallel`）。
Pod 退出时只排空 **25 秒**（`terminationGracePeriodSeconds: 30`），而一轮请求最长可以跑 15 分钟，所以**正在进行的长请求会被切断**。
请选低峰时段。

### 2.2 约 2/3 的账号换 Pod：登录态要跟过去

账号归哪个 Pod 由 rendezvous（HRW）哈希决定，哈希的是 `acct\0<账号 id>` 和各 Pod 的稳定 DNS 名。从 2 个 Pod 变成 6 个：

- 约 **(6−2)/6 ≈ 2/3** 的账号会换 owner。HRW 的性质保证它们**只会去新 Pod `acp-proxy-2..5`**，0 和 1 之间不会互换。
  拿 100 个随机账号 id 模拟：迁移 64–68 个，6 个 Pod 各分到 12–22 个（按 id 哈希，不是严格平均）。
- 每个账号的 kiro 登录（独立 `HOME`）存在**原 owner 的 EBS 卷**上：`/data/accounts/<id>/home`。新 Pod 的卷是空的。
- 本模板只用 **custom 账号**（device flow，人工批准，见 [kiro-init.md](../acp-proxy/kiro-init.md)），
  它们不能无头重新登录。所以换到新 Pod 后会显示"需要重新登录"，等人去点 Login 批准。

**脚本会把登录态复制过去**。具体做法：

| 步骤 | 内容 |
|---|---|
| 判定迁移对象 | 未禁用、非 autoLogin，且 owner 由旧 Pod 变为新 Pod 的账号（预测用的 HRW 是 Go 代码的逐行移植，已对照 Go 实现验证一致；执行前还会和运行中 Pod 报告的 owner 对账，对不上就停） |
| 已登录则跳过 | 先在新 owner 上做一次 check。已经登录（重跑脚本，或有人已手工 Login）就**不复制**，避免用旧凭据覆盖新的 |
| 复制 | `kubectl exec <旧 Pod> tar` → `kubectl exec -i <新 Pod> tar`：复制整个 `home`，但不带 `tmp/`、`.run/`、`work/`（临时文件）和 `.kiro/agents/`（agent 文件由新 owner 自己写；新 Pod 上已有的保留）。先解到 `.migrate` 临时目录，再整体替换 |
| 校验 | 调 `POST /admin/api/accounts/<id>/check`：新 owner 跑一次 `kiro-cli whoami`，返回 `loggedIn` |
| 封存旧副本 | 新 Pod 确认已登录后，把旧 Pod 上的副本改名为 `home.migrated-<时间戳>`。这样**同一账号不会有两份可用凭据**：如果新 Pod 短暂掉线、ownership 临时退回旧 Pod，旧 Pod 找不到登录，只会提示重新登录，而不会拿旧 token 去刷新 |

autoLogin 账号（managed Identity Center 模式，本模板默认不开）不复制：它们会在新 Pod 上自动无头登录。

### 2.3 `AcpProxyPersistence=false` 时无法迁移

`/data` 是 emptyDir 时，Pod 一重启登录就没了。这次升级会重启所有 Pod，所以**每个 custom 账号都要人工重新 Login**。
脚本检测到后会给出警告，并关闭迁移。

### 2.4 资源与成本

- 新增 4 个 Pod，每个一块 gp3 EBS 卷（`AcpProxyVolumeSize`，默认 20 GiB，StorageClass `acp-proxy-gp3`，`reclaimPolicy: Delete`）。
- 每个 Pod 的资源请求沿用 chart 默认值（requests 500m CPU / 1Gi，limit 4Gi 内存），EKS Auto Mode 可能因此增加节点。
  模板没有暴露 resources 参数。如果账号多、同时活跃的也多，4Gi 可能不够：kiro-cli 子进程和 Go 进程在同一个 cgroup 里，
  OOM 会杀掉整个 Pod。届时需要改模板，往 Lambda 生成的 values 里加 `resources`。

### 2.5 会话粘性会重新分布

Envoy 按会话头做一致性哈希，Pod 数一变，大部分现有会话会落到别的 Pod，从而换一个账号继续。结果不受影响，只是之前的上下文缓存用不上了。

---

## 3. 前置条件

- 在 **AWS CloudShell**（与 Stack 同 Region）或任何装有 `aws`、`kubectl`、`jq`、`python3`、`curl` 的 Linux 上执行。
  CloudShell 自带 `jq`/`python3`/`curl`/`tmux`，`kubectl` 按 [README §四](../acp-proxy/README.md) 下载。
- `kubectl` 已指向**这个 Stack 的集群**。脚本会把当前 kubeconfig 的 server 和 `EksClusterName` 的 endpoint 对比，
  不一致就停：
  ```bash
  aws eks update-kubeconfig --region <region> --name <Outputs 里的 EksClusterName>
  ```
- 当前身份有 EKS 集群管理员权限（要读 Secret `acp-proxy`、`exec` 进 Pod、`port-forward`；见 README §四 步骤 3），
  以及 CloudFormation `CreateChangeSet`/`ExecuteChangeSet`/`DescribeChangeSet`/`DeleteChangeSet` 权限
  （另需 `CAPABILITY_NAMED_IAM`，脚本已带上）。
- Stack 状态是 `CREATE_COMPLETE` / `UPDATE_COMPLETE` / `UPDATE_ROLLBACK_COMPLETE`，现有 Pod 全部 Ready。

---

## 4. 执行

整个过程 10–20 分钟（账号越多越久：每个账号要 check 一次）。CloudShell 掉线会中断前台进程，**请在 tmux 里跑**：

```bash
tmux new -s acp-upgrade               # 断线后用 tmux attach -t acp-upgrade 回来
REGION=ap-southeast-1                  # Stack 所在 Region
STACK=<stack 名>

# 1) 预览：不改任何东西。会打印当前/目标版本、迁移前后各 Pod 的账号数、要迁移的账号清单，
#    并建一个 change set 展示要改的资源，然后删掉它
./upgrade.sh --stack "$STACK" --region "$REGION" --plan

# 2) 执行（展示 change set 后会再确认一次；无人值守时加 --yes）
./upgrade.sh --stack "$STACK" --region "$REGION"
```

默认值就是 `--version 0.3.0 --replicas 6`。其它选项见 `./upgrade.sh --help`。

脚本的阶段（全部日志打在 stderr）：

| 阶段 | 做什么 | 失败时 |
|---|---|---|
| 0 preflight | 校验 Stack 状态和参数（确认是这个模板建的）、kubectl 目标集群、chart/镜像能匿名拉取、现有 Pod 全部 Ready；拒绝缩容 + 迁移的组合 | 直接退出，什么都没改 |
| 1 快照 | 通过 `port-forward` 调 admin API（token 从 Secret `acp-proxy` 读，存在 600 权限的临时文件里，退出时删除），记录每个账号的 owner 和登录状态，并和 HRW 预测对账 | 对不上就退出 |
| 2 change set | `--use-previous-template` + 5 个参数，展示资源变化，确认后执行，等 `stack-update-complete` | 打印失败事件。CloudFormation 会自动回滚参数，Lambda 用旧参数再跑一次 helm |
| 3 rollout | `kubectl rollout status`，确认 6/6 Ready、全部在新镜像；轮询直到各账号 owner 等于"6 个 Pod 的 HRW 预测"，再等过 8 秒的 handoff grace | 超时退出（此时 Stack 已更新，修好后用 `--migrate-only` 继续） |
| 4 迁移 | 按 2.2 的方式逐个复制登录 | 单个账号失败只记录，继续下一个 |
| 5 核对 | 对每个启用的账号调一次 check，输出结果表 | 有"升级前已登录、现在没登录"的 device-flow 账号时，以退出码 1 结束 |

工作目录 `./acp-proxy-upgrade-<stack>-<UTC 时间>/` 里保留以下文件（只有账号 id 和用户名，不含任何密钥）：

| 文件 | 内容 |
|---|---|
| `before.json` / `after.json` | 升级前 / 后的账号快照（owner、登录状态） |
| `target.json`、`owners-target.json`、`moves.json` | 目标版本 / 副本数、新的 owner 映射、迁移清单 |
| `changeset.json` | 执行的 change set |
| `migrate.log` | 每个迁移账号的结果：`copied` / `already` / `no-home` / `copy-failed`，以及 kubectl 的报错 |
| `result.tsv` | 最终核对表：`username id owner before migration logged_in_now` |

**中断后继续**：Stack 已经更新完、但脚本在 rollout 或迁移阶段断了，就用同一个工作目录重跑迁移和核对。它会读回当时的
`before.json` 和 `target.json`，已经迁移好的账号会被识别为 `already`，不会重复覆盖：

```bash
./upgrade.sh --stack "$STACK" --region "$REGION" --migrate-only ./acp-proxy-upgrade-<stack>-<时间>
```

---

## 5. 不用脚本：手动等价步骤

```bash
REGION=...; STACK=...
# 5.1 生成参数：5 个新值，其余 UsePreviousValue
aws cloudformation describe-stacks --region $REGION --stack-name $STACK --query 'Stacks[0]' > stack.json
jq -c '[.Parameters[].ParameterKey | if . == "AcpProxyChartRef" then {ParameterKey: ., ParameterValue: "oci://ghcr.io/heisnash/charts/acp-proxy"}
  elif . == "AcpProxyChartVersion" then {ParameterKey: ., ParameterValue: "0.3.0"}
  elif . == "AcpProxyImageRepository" then {ParameterKey: ., ParameterValue: "ghcr.io/heisnash/acp-proxy"}
  elif . == "AcpProxyImageTag" then {ParameterKey: ., ParameterValue: "0.3.0"}
  elif . == "AcpProxyReplicas" then {ParameterKey: ., ParameterValue: "6"}
  else {ParameterKey: ., UsePreviousValue: true} end]' stack.json > params.json

# 5.2 change set：确认 Changes 里只有 AcpProxyDeploy 一个 Modify，再执行
aws cloudformation create-change-set --region $REGION --stack-name $STACK --change-set-name acp-proxy-0-3-0 \
  --use-previous-template --parameters file://params.json --capabilities CAPABILITY_NAMED_IAM
aws cloudformation wait change-set-create-complete --region $REGION --stack-name $STACK --change-set-name acp-proxy-0-3-0
aws cloudformation describe-change-set --region $REGION --stack-name $STACK --change-set-name acp-proxy-0-3-0 \
  --query 'Changes[].ResourceChange.[Action,LogicalResourceId]' --output table
aws cloudformation execute-change-set --region $REGION --stack-name $STACK --change-set-name acp-proxy-0-3-0
aws cloudformation wait stack-update-complete --region $REGION --stack-name $STACK

# 5.3 等滚动完成（Stack 完成 ≠ 滚动完成）
kubectl -n acp-proxy rollout status sts/acp-proxy --timeout=20m
kubectl -n acp-proxy get pods -o custom-columns=NAME:.metadata.name,IMAGE:.spec.containers[0].image,READY:.status.containerStatuses[0].ready
```

**5.4 迁移单个账号的登录**：先在控制台 Accounts 页看该账号的 owner（`replica` 列），旧 owner 是升级前它所在的 Pod。

```bash
ID=<账号 id>; SRC=acp-proxy-0; DST=acp-proxy-4; D=/data/accounts/$ID
kubectl -n acp-proxy exec $SRC -- tar -C $D -cf - --anchored --exclude=home/tmp --exclude=home/.run \
    --exclude=home/work --exclude=home/.kiro/agents home \
  | kubectl -n acp-proxy exec -i $DST -- sh -c 'set -e; d="$1"; s="$d/.migrate"; mkdir -p "$d"; rm -rf "$s"; mkdir -m 700 "$s";
      tar -C "$s" -xpf -; [ ! -d "$d/home/.kiro/agents" ] || { mkdir -p "$s/home/.kiro"; cp -a "$d/home/.kiro/agents" "$s/home/.kiro/"; };
      rm -rf "$d/home"; mv "$s/home" "$d/home"; rmdir "$s"; mkdir -p -m 700 "$d/home/tmp" "$d/home/.run" "$d/home/work"' sh $D
# 然后在控制台对该账号点 Check（或 POST /admin/api/accounts/$ID/check）。显示已登录后，把旧副本改名封存：
kubectl -n acp-proxy exec $SRC -- sh -c 'mv "$1/home" "$1/home.migrated-$(date -u +%Y%m%dT%H%M%SZ)"' sh $D
```

不想迁移的账号，直接在控制台对它点 **Login**，用该 Kiro 用户批准 device flow 即可。

---

## 6. 验证

```bash
kubectl -n acp-proxy get sts,pods,pvc -o wide        # 6/6 Ready，data-acp-proxy-0..5 都 Bound
kubectl -n acp-proxy logs acp-proxy-3 --tail=50       # 有 "rebalance" 日志，无 panic / 反复重启
```

- 控制台（Outputs `B2AcpProxyConsole`）→ **Accounts**：每个账号的 `replica` 分布在 `acp-proxy-0..5`，状态为已登录。
- 发一个真实请求（会消耗一次 Kiro 用量）：
  ```bash
  curl -sS "<B1AcpProxyApiBaseUrl>/v1/messages" -H "x-api-key: <B3AcpProxyApiKey>" \
    -H 'anthropic-version: 2023-06-01' -H 'content-type: application/json' \
    -d '{"model":"claude-sonnet-5.5","max_tokens":64,"messages":[{"role":"user","content":"ping"}]}'
  ```
  然后在控制台 **Logs** 页确认该请求由哪个账号 / 哪个 Pod 服务。

---

## 7. 回滚

- **首选：只回滚版本，保持 6 副本**。副本数不变，ownership 就不动，不需要再迁移任何登录。前提是旧的 aws300 包仍可匿名拉取
  （脚本会检查）：
  ```bash
  ./upgrade.sh --stack "$STACK" --region "$REGION" --version 0.2.3 \
    --chart-ref oci://ghcr.io/aws300/charts/acp-proxy --image-repo ghcr.io/aws300/acp-proxy-server
  ```
- **缩回 2 副本**：脚本拒绝"缩容 + 迁移"的组合，因为被删的 Pod 在滚动后就不在了，没法再从里面复制登录。必须用
  `--replicas 2 --no-migrate`。之后 `acp-proxy-2..5` 上的账号回到 0/1，需要在控制台逐个 **Login**。0/1 上的
  `home.migrated-*` 是升级时的旧副本，token 可能已失效，不要指望它。
- **Stack Update 本身失败**：CloudFormation 自动回滚，Lambda 用旧参数再跑一次 helm，回到旧 chart 和 2 副本。迁移是在
  Stack 完成之后才做的，所以这种情况下没有任何账号被复制过。
- 缩容后 `data-acp-proxy-2..5` 这些 PVC 不会自动删除（StatefulSet 默认保留），EBS 会继续计费。确认不再需要后，用
  `kubectl -n acp-proxy delete pvc data-acp-proxy-N` 删除；StorageClass 是 `reclaimPolicy: Delete`，EBS 卷会随之删除。

---

## 8. 新建 Stack 时

模板默认值仍是 aws300 的 0.2.3 和 2 副本。新建时直接把第 1 节的 5 个参数传进去即可，不需要再走本文的升级流程，
新 Stack 也没有需要迁移的登录。

---

## 9. 脚本的测试情况

尚未在真实 Stack 上跑过。验证过的部分：

- **HRW 预测**：Python 移植和 acp-proxy 仓库 `backend/internal/cluster/cluster.go` 的 Go 实现，对 200 个 id、2 和 6 个成员逐一比对，结果完全一致。
- **模拟环境**：6 个 `debian:bookworm-slim` 容器（与镜像的 runtime base 相同，同样是 dash + GNU tar）充当 Pod，
  配上假的 `aws`/`kubectl` 和 admin API。跑通了 `--plan`、完整执行、`--migrate-only` 重跑三种模式，以及以下几种防护：
  缩容 + 迁移、kubectl 指向别的集群、非本模板的 Stack、emptyDir、非交互终端没加 `--yes`。
  核对过的磁盘结果：
  - 凭据和 sqlite WAL 复制到了新 owner
  - 新 owner 已有的 agent 文件被保留，旧的没有带过去
  - `tmp`、`.run`、`work` 重建为空目录
  - `home` 权限保持 700
  - 旧副本被封存
  - 没迁移的账号原样不动
  - 新 owner 上已有的较新登录在重跑时没被覆盖

  另外确认了 port-forward 进程在脚本退出后都被清理。
- `shellcheck` 无告警。

第一次在真实环境执行时，请先跑 `--plan`，核对迁移清单和 change set 后再执行。
