# k3s DeerFlow 部署记录

在 Linux 服务器（`aiit`，Ubuntu 22.04，IP `10.129.114.43`）上通过 k3s 部署 DeerFlow 的全过程。

## 部署进度

| 阶段 | 状态 | 说明 |
|------|------|------|
| 1. 镜像构建与推送 | ✅ | 三个组件镜像已推送至 harbor.haier.net/s04656 |
| 2. k3s 集群准备 | ✅ | k3s 已安装，containerd mirror 已配置 |
| 3. Helm 部署 | ✅ | 6 个 Pod 全部 Running |
| 4. 客户端访问 | ⚠️ | Mac 浏览器 DoH 绕过 hosts，需 SSH 隧道 |

---

## 环境信息

| 项 | 值 |
|---|-----|
| 服务器 | aiit (Ubuntu 22.04.5 LTS) |
| 服务器 IP | 10.129.114.43 |
| k3s 版本 | v1.37.3+k3s1 |
| Docker 版本 | 29.2.0 (Community) |
| containerd | v2.2.1 |
| Helm 版本 | v3.22.2 |
| Harbor 地址 | harbor.haier.net |
| Harbor 项目 | s04656 |
| Harbor 用户 | s04656 |
| 部署 namespace | deer-flow |

## 网络约束

服务器存在以下网络限制，需要使用国内镜像源：

| 目标 | 原始地址 | 可用镜像源 |
|------|---------|-----------|
| Docker Hub 基础镜像 | docker.io | `docker.1ms.run` |
| PyPI | pypi.org | `mirrors.aliyun.com/pypi/simple/` |
| APT | deb.debian.org | `mirrors.aliyun.com` |
| npm | registry.npmjs.org | `registry.npmmirror.com` |

> **注意**: `pypi.tuna.tsinghua.edu.cn` 返回 403，不可用。

---

## 阶段 1：镜像构建与推送到 Harbor

将 DeerFlow 的三个组件镜像构建并推送到 Harbor 私有仓库，供 k3s 集群拉取。

### 1.1 Frontend 镜像

- **Dockerfile**: `frontend/Dockerfile`
- **镜像大小**: 2.84 GB（未压缩）/ 775 MB（压缩后）
- 体积原因：`COPY /app/frontend ./frontend` 包含 `.next` 构建产物和 `node_modules`

```bash
# 前端镜像之前已构建，只需推送
docker push harbor.haier.net/s04656/deer-flow-frontend:latest
```

### 1.2 Provisioner 镜像

- **Dockerfile**: `docker/provisioner/Dockerfile`
- **基础镜像**: `python:3.12-slim-bookworm`

#### 故障：Docker 29.x 推送报 `does not provide any platform`

**现象**：
```
docker push harbor.haier.net/s04656/deer-flow-provisioner:latest
# image with reference ... was found but does not provide any platform
```

**根因**：Docker 29.x + containerd 2.x 推送时把镜像包装成 manifest list。containerd content store 中有之前构建留下的碎片 blob，push 引用到不完整的 manifest，platform 校验失败。

**解决**：
```bash
# 1. 彻底清理 Docker 资源
docker system prune -a -f --volumes

# 2. 从镜像源拉取基础镜像
docker pull docker.1ms.run/library/python:3.12-slim-bookworm
docker tag docker.1ms.run/library/python:3.12-slim-bookworm python:3.12-slim-bookworm

# 3. 构建（--provenance=false 跳过 attestation）
docker build --provenance=false \
  -t harbor.haier.net/s04656/deer-flow-provisioner:latest \
  docker/provisioner/

# 4. 推送
docker push harbor.haier.net/s04656/deer-flow-provisioner:latest
```

### 1.3 Backend 镜像（含 PostgreSQL 支持 + Skills）

- **Dockerfile**: `backend/Dockerfile`
- **架构**: 3 阶段多阶段构建
  - **builder**：编译 Python 原生扩展，安装 Node.js、lark-cli、uv
  - **dev**：保留编译器工具链，用于开发容器
  - **runtime**：生产镜像，不含编译工具链（减小约 200 MB）
- **基础镜像**: `python:3.12-slim-bookworm`、`ghcr.io/astral-sh/uv:0.11.1`、`docker:cli`

#### Build Args 说明

| 参数 | 默认值 | 说明 |
|------|--------|------|
| `UV_EXTRAS` | (空) | 可选依赖，`postgres` 启用 PostgreSQL 支持 |
| `APT_MIRROR` | (空) | Debian apt 镜像地址 |
| `UV_INDEX_URL` | pypi.org | PyPI 镜像地址 |
| `NPM_REGISTRY` | registry.npmjs.org | npm 镜像地址 |
| `UV_IMAGE` | ghcr.io/astral-sh/uv:0.11.1 | uv 源码镜像 |

#### 前置 1：修复 `.dockerignore`（skills 目录 + SKILL.md 被排除）

`.dockerignore` 有两处规则会阻止 skills 进入镜像：

1. `skills/` — 整个 skills 目录被排除，Docker 构建上下文不包含它
2. `*.md` — 所有 Markdown 文件被排除，导致 skills 的 `SKILL.md` 定义文件无法进入

需要做两处修改：

```diff
- skills/
+ skills/custom/          # 只排除自定义技能，public/ 允许进入
```

```diff
 *.md                     # 在已有例外后追加一行
 !frontend/README.md
 !backend/README.md
+!skills/public/**/*.md   # skills 定义文件（SKILL.md）必须保留
```

> `.dockerignore` 第二处已预先存在，无需重复修改。

#### 构建

```bash
# 1. 拉取基础镜像
docker pull docker.1ms.run/library/python:3.12-slim-bookworm
docker tag docker.1ms.run/library/python:3.12-slim-bookworm python:3.12-slim-bookworm

docker pull docker.1ms.run/library/docker:cli
docker tag docker.1ms.run/library/docker:cli docker:cli

docker pull ghcr.io/astral-sh/uv:0.11.1          # ghcr.io 可直接访问

# 2. 构建（从仓库根目录执行，UV_EXTRAS=postgres 启用 PostgreSQL）
#    不要加 --no-cache，利用 Docker 层缓存可大幅加速
docker build --provenance=false \
  --build-arg UV_EXTRAS=postgres \
  --build-arg APT_MIRROR=mirrors.aliyun.com \
  --build-arg UV_INDEX_URL=https://mirrors.aliyun.com/pypi/simple/ \
  --build-arg NPM_REGISTRY=https://registry.npmmirror.com \
  -f backend/Dockerfile \
  -t harbor.haier.net/s04656/deer-flow-backend:latest \
  .

# 3. 推送
docker push harbor.haier.net/s04656/deer-flow-backend:latest
```

#### 故障：`uv sync --locked` 失败

**现象**：
```
The lockfile at `uv.lock` needs to be updated, but `--locked` was provided.
```

**原因**：`UV_EXTRAS=postgres` 引入了新依赖，但 `--locked` 要求 lock 文件已包含所有依赖。

**解决**：临时修改 `backend/Dockerfile`，去掉 `--locked`，构建后恢复（不要提交此修改）。

```diff
- UV_INDEX_URL=... uv sync --locked --extra redis $extras_flags'
+ UV_INDEX_URL=... uv sync --extra redis $extras_flags'
```

### 1.4 阶段 1 成果 — Harbor 镜像清单

| 镜像 | Tag | Digest |
|------|-----|--------|
| `harbor.haier.net/s04656/deer-flow-frontend` | latest | sha256:111e56b5... |
| `harbor.haier.net/s04656/deer-flow-provisioner` | latest | sha256:586b36dd... |
| `harbor.haier.net/s04656/deer-flow-backend` | latest | sha256:24c01ec4... |

---

## 阶段 2：k3s 集群准备

### 2.1 k3s 安装

服务器上 k3s 已安装并运行（通过 `systemctl` 开机自启）：

```bash
# k3s 版本
k3s --version
# k3s version v1.37.3+k3s1 (77c47460)

# 服务状态
systemctl status k3s
# Active: active (running)
```

k3s 内置 Traefik Ingress Controller 和 local-path-provisioner（本地存储）。

### 2.2 配置 containerd 镜像加速

由于 Docker Hub 被墙，k3s 内置的 containerd 需要配置镜像源。

编辑 `/etc/rancher/k3s/registries.yaml`：

```yaml
mirrors:
  docker.io:
    endpoint:
      - "https://docker.1ms.run"
      - "https://docker.m.daocloud.io"
      - "https://registry.cn-hangzhou.aliyuncs.com"
```

重启 k3s 使配置生效：
```bash
sudo systemctl restart k3s
```

### 2.3 配置 kubectl

k3s 的 kubeconfig 位于 `/etc/rancher/k3s/k3s.yaml`，默认仅 root 可读。复制到用户目录：

```bash
sudo cp /etc/rancher/k3s/k3s.yaml ~/.kube/config
sudo chown $(id -u):$(id -g) ~/.kube/config

# 写入 shell 配置，每次登录自动生效
echo 'export KUBECONFIG=$HOME/.kube/config' >> ~/.bashrc
export KUBECONFIG=$HOME/.kube/config
```

验证：
```bash
kubectl get nodes
# NAME   STATUS   ROLES           AGE   VERSION
# aiit   Ready    control-plane   2d    v1.37.3+k3s1
```

### 2.4 创建 Namespace 和 Harbor 拉取凭证

```bash
# 创建命名空间
kubectl create namespace deer-flow

# 创建 Harbor 拉取凭证（用于 k3s 拉取私有镜像）
kubectl create secret docker-registry harbor-regcred \
  --docker-server=harbor.haier.net \
  --docker-username=s04656 \
  --docker-password='<Harbor密码>' \
  -n deer-flow
```

---

## 阶段 3：Helm 部署

### 3.1 安装 Helm

```bash
curl -fsSL https://get.helm.sh/helm-v3.22.2-linux-amd64.tar.gz -o /tmp/helm.tar.gz
tar -xzf /tmp/helm.tar.gz -C /tmp/
sudo mv /tmp/linux-amd64/helm /usr/local/bin/helm
helm version
```

### 3.2 创建 my-values.yaml

在 `deploy/helm/deer-flow/my-values.yaml` 创建自定义配置，包含四个部分：

**镜像与拉取凭证：**

```yaml
image:
  registry: harbor.haier.net/s04656
  tag: latest
  pullPolicy: IfNotPresent
  pullSecrets:
    - name: harbor-regcred
  gatewayImage: deer-flow-backend
  frontendImage: deer-flow-frontend
  provisionerImage: deer-flow-provisioner
```

**Ingress 入口：**

```yaml
ingress:
  enabled: true
  className: traefik
  host: "deer-flow.local"
  tls:
    enabled: false
```

**模型密钥（注入为环境变量，config.yaml 中用 `$变量名` 引用）：**

```yaml
secrets:
  GLM_API_KEY: "apikey-6983f9cde4b0c281d943b404"
```

**完整 config.yaml（覆盖默认配置，主要是 models 列表和 sandbox/tools）：**

```yaml
config: |
  config_version: 69
  log_level: info
  recursion_limit: 100
  max_recursion_limit: 1000
  knowledge_base:
    enabled: false
    scope_selection_enabled: false
  models:
    - name: GLM-5.3-Flash
      display_name: GLM-5.3-Flash
      use: langchain_openai:ChatOpenAI
      model: GLM-5.3-Flash
      api_key: $GLM_API_KEY
      base_url: https://modelapi-test.haier.net/model/v1
      request_timeout: 600.0
  scheduler:
    enabled: false
    tool_enabled: false
  sandbox:
    # ... 使用 values.yaml 默认值 ...
  database:
    backend: postgres
    postgres_url: $DATABASE_URL
    # ...
  stream_bridge:
    type: redis
  # ... 其余配置（checkpointer、run、memory、tools 等）使用 chart 默认值 ...
```

> **关键**：
> - `config:` 是整段字符串替换，不是字段合并，所以必须包含完整 config.yaml 内容。上面的省略部分直接沿用 `values.yaml` 默认即可。
> - 公共镜像（postgres、redis、nginx、busybox）**不要**在 values 中覆盖为 `docker.1ms.run/library/...`，否则会绕过 containerd 的 mirror 机制。保持默认的 docker.io 地址，由 `registries.yaml` 自动路由。

### 3.3 Skills 机制：镜像烘焙 + 条件挂载

Skills 文件不通过外部 PVC 或 ConfigMap 挂载，而是直接烘焙到 Backend 镜像中，并修改 Helm 模板让挂载变为可选。

**设计原理：**

原 Helm 模板中，gateway 容器的 skills 卷始终被挂载。当 `skills.existingClaim` 和 `skills.configMap` 都未配置时，fallthrough 到 `emptyDir: {}`——一个空的临时目录挂在 `/app/skills`，会**覆盖**镜像中可能存在的 skills 文件。

**改动 1：Dockerfile 烘焙 skills**

```dockerfile
# backend/Dockerfile runtime 阶段新增
COPY skills/public/ /app/skills/public/
```

构建后镜像内 `/app/skills/public/` 包含 23 个技能目录（`academic-paper-review`、`data-analysis` 等）。

> **注意**：必须在构建前修复 `.dockerignore`（见 1.3 前置步骤），否则 skills 无法进入构建上下文。

**改动 2：Helm 模板改为条件挂载**

`gateway-deployment.yaml` 中 skills 的 volumeMount 和 volume 都加上条件：

```yaml
# volumeMounts 部分
{{- if or .Values.skills.existingClaim .Values.skills.configMap }}
- name: skills
  mountPath: /app/skills
  readOnly: true
{{- end }}

# volumes 部分
{{- if or .Values.skills.existingClaim .Values.skills.configMap }}
- name: skills
  persistentVolumeClaim: ...   # 或 configMap
{{- end }}
```

**效果：**

| 场景 | 行为 |
|------|------|
| 未配置外部 skills（默认） | 无 volume 挂载 → `/app/skills` 使用镜像内置的 23 个技能 |
| `skills.configMap` 已设置 | ConfigMap 挂载到 `/app/skills`（覆盖内置） |
| `skills.existingClaim` 已设置 | PVC 挂载到 `/app/skills`（覆盖内置） |

### 3.4 执行部署

```bash
cd /home/songjianping/projects/super-deer-flow

helm install deer-flow deploy/helm/deer-flow \
  -n deer-flow \
  -f deploy/helm/deer-flow/my-values.yaml
```

### 3.5 部署结果

```bash
kubectl -n deer-flow get pods
```

| Pod | READY | 说明 |
|-----|-------|------|
| deer-flow-deer-flow-frontend | 1/1 | Next.js 前端 |
| deer-flow-deer-flow-gateway | 1/1 | FastAPI 网关 + Agent 运行时 |
| deer-flow-deer-flow-nginx | 1/1 | 反向代理（入口） |
| deer-flow-deer-flow-postgres | 1/1 | PostgreSQL 16 数据库 |
| deer-flow-deer-flow-provisioner | 1/1 | K8s Sandbox 管理 |
| deer-flow-deer-flow-redis | 1/1 | Redis 7 流桥接 |

Services：

| Service | Type | Port |
|---------|------|------|
| nginx | ClusterIP | 2026 |
| gateway | ClusterIP | 8001 |
| frontend | ClusterIP | 3000 |
| provisioner | ClusterIP | 8002 |
| postgres | ClusterIP | 5432 |
| redis | ClusterIP | 6379 |

Ingress：

| Host | Class | Address |
|------|-------|---------|
| deer-flow.local | traefik | 10.129.114.43:80 |

### 3.6 故障修复：nginx ImagePullBackOff

`helm install` 后 nginx Pod 报 `ImagePullBackOff`。

**原因**：my-values.yaml 中覆盖了 `nginx.image.repository: docker.1ms.run/library/nginx`，直接指向镜像源绕过了 containerd mirror 机制，而 `docker.1ms.run` 没有缓存 `nginx:alpine`。

**解决**：去掉 my-values.yaml 中所有公共镜像的 repository 覆盖，让 containerd 自行通过 `registries.yaml` 路由：

```bash
helm upgrade deer-flow deploy/helm/deer-flow \
  -n deer-flow \
  -f deploy/helm/deer-flow/my-values.yaml
```

---

## 阶段 4：访问验证

### 4.1 请求链路

```
客户端 → Traefik LoadBalancer (:80)
       → Ingress (Host: deer-flow.local)
       → nginx ClusterIP (:2026)
       → frontend (:3000) / gateway (:8001)
```

### 4.2 本机测试

```bash
# 带 Host 头访问
curl -H "Host: deer-flow.local" http://127.0.0.1:80
# HTTP 200，返回 DeerFlow 首页 HTML
```

### 4.3 局域网客户端访问

在客户端机器 `/etc/hosts` 添加：
```
10.129.114.43    deer-flow.local
```

> **注意**：Mac 版 Chrome/Safari 默认启用 DNS-over-HTTPS，会绕过系统 hosts 文件。ping 能通但浏览器不行，就是这个原因。

**备选方案（不依赖 hosts/DNS）**：

在客户端执行 SSH 隧道：
```bash
ssh -L 2026:127.0.0.1:80 songjianping@10.129.114.43
```
然后浏览器访问 `http://deer-flow.local:2026`。

### 4.4 关机重启后

k3s 通过 systemd 开机自启，DeerFlow 所有 Pod 会自动恢复到 Running：

```bash
kubectl -n deer-flow get pods
# 全部 Running
```

---

## 集群拓扑总结

```
服务器: aiit (10.129.114.43)
├── k3s (v1.37.3+k3s1) — 单节点 control-plane
│   ├── Traefik Ingress (:80/:443)
│   ├── local-path-provisioner
│   └── Namespace: deer-flow
│       ├── Pod: nginx       (入口反向代理)
│       ├── Pod: frontend    (Next.js 前端)
│       ├── Pod: gateway     (FastAPI + Agent 运行时)
│       ├── Pod: provisioner (K8s Sandbox 管理)
│       ├── Pod: postgres    (PostgreSQL 16)
│       ├── Pod: redis       (Redis 7)
│       ├── PVC: deer-flow-home (10Gi)
│       ├── PVC: postgres-data  (20Gi)
│       └── PVC: redis-data     (5Gi)
└── Harbor: harbor.haier.net/s04656 (镜像仓库)
```

---

## 常见问题排查

| 问题 | 原因 | 解决 |
|------|------|------|
| `does not provide any platform` | Docker 29.x manifest list 碎片 | `docker system prune -a -f` |
| Docker Hub 镜像拉取超时 | docker.io 被墙 | 用 `docker.1ms.run` 先拉再 tag |
| `uv sync --locked` 失败 | lock 文件不含新 extra 依赖 | 临时去掉 `--locked` |
| PyPI 403 Forbidden | Tsinghua 镜像限制 | 换 `mirrors.aliyun.com/pypi/simple/` |
| nginx `ImagePullBackOff` | 覆盖了 repository 绕过 containerd mirror | 去掉 my-values 中公共镜像的 repository 覆盖 |
| curl 返回 404 | 缺少 Host 头 | `curl -H "Host: deer-flow.local"` |
| Mac ping 通但浏览器不通 | 浏览器 DoH 绕过 hosts | SSH 隧道或关闭浏览器 DoH |
| Gateway 容器 `/app/skills` 为空 | 1. `.dockerignore` 中 `skills/` 排除了整个目录 2. `*.md` 排除了 `SKILL.md` 3. Helm 模板 `emptyDir: {}` 覆盖了镜像内置文件 | 1. `skills/` → `skills/custom/` 2. 加 `!skills/public/**/*.md` 到 `.dockerignore` 3. gateway-deployment.yaml 中 skills 卷改为条件挂载（无外部 source 时不挂）
| 更新镜像后 Pod 还是旧的 | `pullPolicy: IfNotPresent` + `latest` tag 不会重新拉取 | `sudo crictl rmi <image>` 删旧镜像后重启 Pod |

---

## 常用操作命令

> 以下命令均在服务器 `aiit` 上执行，默认使用 `export KUBECONFIG=$HOME/.kube/config`。

### 速查卡片（Top 10）

日常巡检只记这几条就够了：

```bash
# 1. 看 Pod 都活着没
kubectl -n deer-flow get pods -o wide

# 2. 看 Service 和端口
kubectl -n deer-flow get svc

# 3. 看最近事件（排错第一站）
kubectl -n deer-flow get events --sort-by=.metadata.creationTimestamp | tail -20

# 4. 看某个 Pod 日志（实时）
kubectl -n deer-flow logs -f deploy/deer-flow-deer-flow-gateway --tail=100

# 5. 看 Pod 详情（镜像拉取失败、OOM 等）
kubectl -n deer-flow describe pod <pod-name>

# 6. 滚动重启某个组件
kubectl -n deer-flow rollout restart deployment <deployment-name>

# 7. 进入容器排查
kubectl -n deer-flow exec -it <pod-name> -- bash

# 8. 端口转发到本机测试
kubectl -n deer-flow port-forward svc/nginx 2026:2026

# 9. Helm 状态
helm status deer-flow -n deer-flow

# 10. 一键健康检查
bash docs/k3s-health-check.sh
```

### k3s 服务管理

```bash
# 启动 / 停止 / 重启 k3s
sudo systemctl start k3s
sudo systemctl stop k3s
sudo systemctl restart k3s

# 查看 k3s 状态
sudo systemctl status k3s

# 查看 k3s 日志
sudo journalctl -u k3s -f            # 实时
sudo journalctl -u k3s -n 100        # 最近 100 行
sudo journalctl -u k3s --since "10 min ago"  # 最近 10 分钟
```

### 集群概览

```bash
# 查看节点
kubectl get nodes                    # 简略
kubectl get nodes -o wide            # 含 IP、版本、容器运行时

# 查看节点资源使用（需要 metrics-server，k3s 默认内置）
kubectl top nodes
kubectl top nodes --sort-by=cpu      # 按 CPU 排序

# 查看所有 namespace
kubectl get ns

# 查看集群信息
kubectl cluster-info

# 查看 API 资源类型
kubectl api-resources
```

### DeerFlow 应用管理

```bash
# 查看所有 Pod
kubectl -n deer-flow get pods
kubectl -n deer-flow get pods -o wide                 # 含节点和 IP
kubectl -n deer-flow get pods -w                      # 实时监控
kubectl -n deer-flow get pods --sort-by=.status.startTime  # 按启动时间排序

# 查看 Deployment 和 StatefulSet
kubectl -n deer-flow get deploy
kubectl -n deer-flow get statefulset

# 查看 Service
kubectl -n deer-flow get svc
kubectl -n deer-flow get endpoints                    # 查看 Service 后端 Pod IP

# 查看 Ingress
kubectl -n deer-flow get ingress
kubectl -n deer-flow describe ingress deer-flow-deer-flow

# 查看 PVC 和 PV
kubectl -n deer-flow get pvc
kubectl get pv

# 查看 ConfigMap 和 Secret
kubectl -n deer-flow get configmap
kubectl -n deer-flow get secret

# 查看 Pod 资源使用
kubectl -n deer-flow top pods
kubectl -n deer-flow top pods --sort-by=memory        # 按内存排序
```

### 资源详情（describe 系列）

```bash
# Pod（事件、状态、镜像拉取错误、OOM 等）
kubectl -n deer-flow describe pod <pod-name>

# Deployment（副本数、更新策略、条件）
kubectl -n deer-flow describe deployment <deployment-name>

# Service（端口映射、Endpoints）
kubectl -n deer-flow describe svc <service-name>

# Ingress（路由规则、TLS）
kubectl -n deer-flow describe ingress deer-flow-deer-flow

# PVC（存储类、容量、绑定状态）
kubectl -n deer-flow describe pvc <pvc-name>

# Node（资源容量、条件、事件）
kubectl describe node aiit
```

### Pod 详情和日志

```bash
# 查看 Pod 详情（事件、状态、镜像拉取错误等）
kubectl -n deer-flow describe pod <pod-name>

# 查看某个 Pod 日志
kubectl -n deer-flow logs <pod-name>

# 查看 Pod 日志（实时）
kubectl -n deer-flow logs -f <pod-name>

# 查看 Pod 内特定容器日志
kubectl -n deer-flow logs <pod-name> -c <container-name>

# 查看最近崩溃的日志
kubectl -n deer-flow logs <pod-name> --previous

# 带时间戳查看
kubectl -n deer-flow logs <pod-name> --timestamps

# 查看最近 N 行
kubectl -n deer-flow logs <pod-name> --tail=200
```

### 进入容器

```bash
# 进入 Pod 执行命令
kubectl -n deer-flow exec -it <pod-name> -- bash

# 在 Pod 中执行单条命令
kubectl -n deer-flow exec <pod-name> -- ls -la /app

# 进入 postgres Pod
kubectl -n deer-flow exec -it deer-flow-deer-flow-postgres-0 -- psql -U deerflow -d deerflow

# 进入 redis Pod
kubectl -n deer-flow exec -it deer-flow-deer-flow-redis-0 -- redis-cli
```

### 重启和扩缩

```bash
# 重启 Deployment（滚动重启，不会中断服务）
kubectl -n deer-flow rollout restart deployment <deployment-name>

# 同时重启多个 Deployment
kubectl -n deer-flow rollout restart deployment deer-flow-deer-flow-gateway
kubectl -n deer-flow rollout restart deployment deer-flow-deer-flow-frontend
kubectl -n deer-flow rollout restart deployment deer-flow-deer-flow-nginx

# 查看 rollout 状态
kubectl -n deer-flow rollout status deployment <deployment-name>

# 回滚到上一个版本
kubectl -n deer-flow rollout undo deployment <deployment-name>

# 查看 rollout 历史
kubectl -n deer-flow rollout history deployment <deployment-name>

# 扩缩副本
kubectl -n deer-flow scale deployment <deployment-name> --replicas=2

# 重启 StatefulSet（逐个重启）
kubectl -n deer-flow rollout restart statefulset deer-flow-deer-flow-postgres
```

### 删除 Pod（让它自动重建）

```bash
kubectl -n deer-flow delete pod <pod-name>

# 强制删除（卡在 Terminating 时）
kubectl -n deer-flow delete pod <pod-name> --force --grace-period=0
```

### 端口转发（本地调试）

```bash
# 将 nginx 端口转发到本机（绕过 Ingress，推荐用来测试）
kubectl -n deer-flow port-forward svc/nginx 2026:2026
# 然后本机访问 http://localhost:2026

# 后台运行
kubectl -n deer-flow port-forward svc/nginx 2026:2026 &

# 转发 gateway
kubectl -n deer-flow port-forward svc/gateway 8001:8001

# 转发 postgres（本机 pgAdmin 等工具连接）
kubectl -n deer-flow port-forward svc/postgres 5432:5432

# 转发 redis
kubectl -n deer-flow port-forward svc/redis 6379:6379

# 查看转发进程、关闭
jobs -l          # 查看后台任务
kill %1          # 关闭第 1 个后台转发
```

### Helm 管理

```bash
# 查看已安装的 release
helm list -n deer-flow
helm list -n deer-flow -a                      # 含已卸载的

# 查看 release 状态和版本历史
helm status deer-flow -n deer-flow
helm history deer-flow -n deer-flow

# 查看实际生效的 values
helm get values deer-flow -n deer-flow          # 用户提供的 values
helm get values deer-flow -n deer-flow --all    # 含默认值

# 查看实际渲染的 manifest
helm get manifest deer-flow -n deer-flow

# 查看 release 备注（部署后输出的提示信息）
helm get notes deer-flow -n deer-flow

# 升级（修改 my-values.yaml 后）
helm upgrade deer-flow deploy/helm/deer-flow \
  -n deer-flow \
  -f deploy/helm/deer-flow/my-values.yaml

# 升级前 dry-run（预览将要变更的内容）
helm upgrade deer-flow deploy/helm/deer-flow \
  -n deer-flow \
  -f deploy/helm/deer-flow/my-values.yaml \
  --dry-run --debug

# 回滚到上一个版本
helm rollback deer-flow -n deer-flow

# 回滚到指定版本
helm rollback deer-flow 2 -n deer-flow

# 卸载（删除所有资源，PVC 不会自动删除）
helm uninstall deer-flow -n deer-flow

# 卸载并删除 PVC（彻底清理）
helm uninstall deer-flow -n deer-flow
kubectl -n deer-flow delete pvc --all
```

### 日志聚合

```bash
# 查看所有 Pod 日志（最近 10 行）
kubectl -n deer-flow logs -l app.kubernetes.io/instance=deer-flow --tail=10 --all-containers=true

# 按组件查看日志（实时跟踪）
kubectl -n deer-flow logs deploy/deer-flow-deer-flow-gateway --tail=50 -f
kubectl -n deer-flow logs deploy/deer-flow-deer-flow-frontend --tail=50 -f
kubectl -n deer-flow logs deploy/deer-flow-deer-flow-nginx --tail=50 -f
kubectl -n deer-flow logs deploy/deer-flow-deer-flow-provisioner --tail=50 -f
kubectl -n deer-flow logs statefulset/deer-flow-deer-flow-postgres --tail=50
kubectl -n deer-flow logs statefulset/deer-flow-deer-flow-redis --tail=50

# 带时间戳的聚合日志
kubectl -n deer-flow logs -l app.kubernetes.io/instance=deer-flow \
  --tail=20 --all-containers=true --timestamps --prefix=true
```

### 事件和故障排查

```bash
# 查看 namespace 下所有事件
kubectl -n deer-flow get events

# 按时间排序
kubectl -n deer-flow get events --sort-by=.metadata.creationTimestamp

# 查看 warning 事件
kubectl -n deer-flow get events --field-selector type=Warning

# 查看最近 30 分钟的事件
kubectl -n deer-flow get events --sort-by=.metadata.creationTimestamp | tail -30

# 持续监控事件
kubectl -n deer-flow get events -w
```

### Containerd 镜像管理

```bash
# 查看 containerd 镜像（k3s 内置 crictl）
sudo crictl images | grep deer-flow

# 查看镜像拉取配置
cat /etc/rancher/k3s/registries.yaml

# 修改配置后重启 k3s
sudo systemctl restart k3s

# 清理未使用的镜像
sudo crictl rmi --prune
```

> **更新镜像注意事项**：`my-values.yaml` 中 `pullPolicy: IfNotPresent` + `latest` tag 组合下，`rollout restart` 不会重新拉取镜像（节点上已有 `latest` 缓存）。重新构建 + 推送后，需要先删除节点上的旧镜像再重启：
> ```bash
> sudo crictl rmi harbor.haier.net/s04656/deer-flow-backend:latest
> kubectl -n deer-flow rollout restart deployment deer-flow-deer-flow-gateway
> ```

### 存储管理

```bash
# 查看 PVC 详情
kubectl -n deer-flow describe pvc deer-flow-deer-flow-home

# 查看数据目录
# k3s local-path 默认在 /var/lib/rancher/k3s/storage/
ls -lh /var/lib/rancher/k3s/storage/

# 查看各 PVC 磁盘使用
kubectl -n deer-flow get pvc
# 在对应 Pod 内查看实际使用量
kubectl -n deer-flow exec <pod-name> -- df -h
```

### 网络连通性测试

```bash
# 从网关 Pod 测试 nginx 连通性
kubectl -n deer-flow exec deploy/deer-flow-deer-flow-gateway -- \
  curl -s -o /dev/null -w "%{http_code}" http://nginx:2026

# 从网关 Pod 测试 postgres 连通性
kubectl -n deer-flow exec deploy/deer-flow-deer-flow-gateway -- \
  python3 -c "import socket; s=socket.socket(); s.settimeout(3); s.connect(('postgres',5432)); print('OK')"

# 从网关 Pod 测试 redis 连通性
kubectl -n deer-flow exec deploy/deer-flow-deer-flow-gateway -- \
  python3 -c "import socket; s=socket.socket(); s.settimeout(3); s.connect(('redis',6379)); print('OK')"

# 本机测试 Ingress
curl -s -o /dev/null -w "HTTP %{http_code}\n" -H "Host: deer-flow.local" http://127.0.0.1:80
```

### 便捷别名（可选）

在 `~/.bashrc` 中添加快捷别名，减少重复输入：

```bash
alias k='kubectl'
alias kdf='kubectl -n deer-flow'
alias kdfp='kubectl -n deer-flow get pods'
alias kdfsvc='kubectl -n deer-flow get svc'
alias kdfe='kubectl -n deer-flow get events --sort-by=.metadata.creationTimestamp'
alias kdfl='kubectl -n deer-flow logs'
alias kdflf='kubectl -n deer-flow logs -f'
alias kdfx='kubectl -n deer-flow exec -it'
alias kdfd='kubectl -n deer-flow describe'
```

### 一键健康检查脚本

将以下内容保存为 `docs/k3s-health-check.sh`，执行 `bash docs/k3s-health-check.sh`：

```bash
#!/bin/bash
# DeerFlow k3s 一键健康检查
set -e

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
NC='\033[0m'

check() {
    local label="$1"; shift
    if "$@" &>/dev/null; then
        echo -e "  ${GREEN}✓${NC} $label"
        return 0
    else
        echo -e "  ${RED}✗${NC} $label"
        return 1
    fi
}

echo "========== k3s 服务 =========="
systemctl is-active k3s 2>/dev/null && echo -e "${GREEN}k3s: active${NC}" || echo -e "${RED}k3s: inactive${NC}"

echo ""
echo "========== 节点状态 =========="
kubectl get nodes 2>/dev/null || echo -e "${RED}无法连接集群${NC}"

echo ""
echo "========== DeerFlow Pods =========="
kubectl -n deer-flow get pods 2>/dev/null

echo ""
echo "========== 组件连通性 =========="
check "gateway → nginx (:2026)" \
    kubectl -n deer-flow exec deploy/deer-flow-deer-flow-gateway -- \
    curl -s -o /dev/null -w "%{http_code}" http://nginx:2026
check "gateway → postgres (:5432)" \
    kubectl -n deer-flow exec deploy/deer-flow-deer-flow-gateway -- \
    python3 -c "import socket;s=socket.socket();s.settimeout(3);s.connect(('postgres',5432));print('OK')"
check "gateway → redis (:6379)" \
    kubectl -n deer-flow exec deploy/deer-flow-deer-flow-gateway -- \
    python3 -c "import socket;s=socket.socket();s.settimeout(3);s.connect(('redis',6379));print('OK')"

echo ""
echo "========== PVC 状态 =========="
kubectl -n deer-flow get pvc 2>/dev/null

echo ""
echo "========== 最近 Warning 事件 =========="
kubectl -n deer-flow get events --field-selector type=Warning --sort-by=.metadata.creationTimestamp 2>/dev/null | tail -10

echo ""
echo -e "${GREEN}检查完成${NC}"
```