#!/usr/bin/env bash
# 构建并部署 deploy-service。幂等：重复执行即滚动更新。
#
# 源码经 rsync 送到目标机后在那边构建镜像——本机没装 Docker，且目标机
# 直连 docker.io 有 4-8 MB/s，构建比传镜像快。
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
HOST="${TARGET_HOST:?需要设置 TARGET_HOST，形如 deploy@ispace.example.com}"
KEY="${DEPLOY_KEY:-$HOME/.ssh/ispace_deploy}"
REMOTE_DIR="~/ispace-src"

echo "== 1. 同步源码 =="
rsync -az --delete \
  --exclude node_modules --exclude dist --exclude .turbo --exclude .git \
  --exclude '*.tsbuildinfo' \
  --exclude /apps/mobile-shell/ios --exclude /apps/mobile-shell/android \
  --exclude /apps/mobile-shell/composed \
  -e "/usr/bin/ssh -i $KEY -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR" \
  "$REPO_ROOT/" "$HOST:$REMOTE_DIR/"

echo "== 2. 构建镜像并启动 =="
"$SCRIPT_DIR/remote.sh" 'bash -s' <<'REMOTE'
set -eu
cd ~/ispace-src

# 可选国内 alpine 镜像源。镜像里要 apk add chromium（截图封面用），而官方
# CDN dl-cdn.alpinelinux.org 在国内极慢甚至超时——实测卡 40 分钟仍装不完。
# ISPACE_ALPINE_MIRROR 设成 mirrors.aliyun.com 之类即秒下。build 早于下面的
# 密钥注入，所以这里单独先 source 一次 env 取这两个变量。
# ISPACE_NPM_REGISTRY 同理：目标机直连 registry.npmjs.org 超时，corepack 拉不到
# pnpm；设成 https://registry.npmmirror.com 即可。
[ -f ~/.ispace/env ] && . ~/.ispace/env
docker build -f apps/deploy-service/Dockerfile \
  --build-arg "ALPINE_MIRROR=${ISPACE_ALPINE_MIRROR:-}" \
  --build-arg "GITHUB_PROXY=${ISPACE_GITHUB_PROXY:-}" \
  --build-arg "NPM_REGISTRY=${ISPACE_NPM_REGISTRY:-}" \
  -t ispace/deploy-service:latest . 2>&1 | tail -6

# 从 ~/.ispace 注入密钥；不落进 compose 文件，也不进仓库
set -a
. ~/.ispace/supabase.env
# Dokploy 凭据供编排器使用；缺失时服务会回落 Mock 编排器
[ -f ~/.ispace/env ] && . ~/.ispace/env
# Agent 模型通道
[ -f ~/.ispace/agent.env ] && . ~/.ispace/agent.env
# 语音转写（StepFun ASR）。缺失时该端点返回 NOT_IMPLEMENTED。
[ -f ~/.ispace/voice.env ] && . ~/.ispace/voice.env
# 公司 SSO（可选）。三个 OIDC_* 都在才会启用。
# 缺失时**不再**回落开发登录页——那曾是一个任何人都能选管理员进来的后门，
# 而平台改用邮箱密码后 OIDC 很可能永远不配，后门就一直开着。
# 本地要用开发登录，显式设 ISPACE_DEV_LOGIN=1。
# 见 docs/runbooks/sso-setup.md
[ -f ~/.ispace/auth.env ] && . ~/.ispace/auth.env
set +a
# 会话密钥首次生成后固化，重启不失效（否则所有人被登出）
if [ ! -f ~/.ispace/session.env ]; then
  printf 'SESSION_SECRET=%s\n' "$(head -c 48 /dev/urandom | base64 | tr -d '/+=' | head -c 48)" > ~/.ispace/session.env
  chmod 600 ~/.ispace/session.env
fi
set -a; . ~/.ispace/session.env; set +a

# 1024 参赛附件目录。先建好再 up：交给 Docker 自动创建的话属主是 root，
# 而容器以 1000 运行，第一次上传就 EACCES——且失败发生在用户点「上传」的
# 那一刻，不是部署时，排查起来要绕一圈。
# 用 || true 兜住非特权环境：目录已存在且属主正确时 chown 可能无权限。
sudo -n mkdir -p /srv/event-files 2>/dev/null || mkdir -p /srv/event-files || true
sudo -n chown "$(id -u):$(id -g)" /srv/event-files 2>/dev/null || true

mkdir -p ~/ispace-deploy
cp ~/ispace-src/infra/dokploy/deploy-service.compose.yml ~/ispace-deploy/
cd ~/ispace-deploy
# 与 15-ensure-ispace-up.sh 的定时兜底互斥（同一把 flock）。两者同时 up 同一个
# 项目会撞坏 compose 的 recreate 流程：实测部署重建到一半被 timer 的 up 插进来，
# 旧容器删了、新容器没建成，服务直接消失。等锁最多 120 秒——timer 一轮只有几秒。
POSTGRES_PASSWORD="$POSTGRES_PASSWORD" SESSION_SECRET="$SESSION_SECRET" \
  DOKPLOY_URL="${DOKPLOY_URL:-}" DOKPLOY_TOKEN="${DOKPLOY_TOKEN:-}" \
  AGENT_BASE_URL="${AGENT_BASE_URL:-}" AGENT_API_KEY="${AGENT_API_KEY:-}" AGENT_MODEL="${AGENT_MODEL:-gpt-5.6}" \
  AGENT_MODELS="${AGENT_MODELS:-}" AGENT_EFFORT="${AGENT_EFFORT:-}" AGENT_FANOUT_N="${AGENT_FANOUT_N:-}" \
  AGENT_IMAGE_MODELS="${AGENT_IMAGE_MODELS:-}" AGENT_IMAGE_TIMEOUT_MS="${AGENT_IMAGE_TIMEOUT_MS:-}" \
  AGENT_MAX_TOKENS="${AGENT_MAX_TOKENS:-}" AGENT_TIMEOUT_MS="${AGENT_TIMEOUT_MS:-}" \
  flock -w 120 "$HOME/.ispace/ensure.lock" \
  docker compose -f deploy-service.compose.yml -p ispace-deploy up -d 2>&1 | tail -5

sleep 6
docker ps --filter name=ispace-deploy-service --format "  {{.Names}}|{{.Status}}"
REMOTE
