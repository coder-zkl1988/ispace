#!/usr/bin/env bash
# Docker 重启 / 宿主重启后，把 iSpace 自己的三个 compose 项目拉起来。
#
# 为什么需要它：compose 里的 restart: unless-stopped 只覆盖守护进程
# **正常地**逐个重启容器的情况。实测 Docker 重启时 40 个容器同时收 SIGTERM，
# deploy-service 没在 10 秒内退出被强杀；恢复时又起在 dokploy-network 就绪之前，
# 报 "swarm container ... not found" 后 Exited(255)，Docker 不会替它重试——
# 于是 /deploy/api 全线 503，直到有人手工 docker start。
#
# 这个脚本幂等地对三个项目各跑一次 up -d --no-recreate：在跑的不动，退了的原样拉起。
# 服务端的 SIGTERM 处理（见 apps/deploy-service/src/server.ts）负责正常收尾，
# 这里负责收尾失败或起太早时的兜底，两层都要有。
#
# 装法见 infra/scripts/16-install-ensure-timer.sh（用户级 systemd timer，无需 root）。
# 手工跑一次：
#   ./infra/scripts/remote.sh 'bash -s' < infra/scripts/15-ensure-ispace-up.sh
set -uo pipefail

cd "$HOME/ispace-deploy" || { echo "没有 ~/ispace-deploy，这台机器没部署过 iSpace" >&2; exit 1; }

log() { echo "$(date '+%F %T') $*"; }

# ── 0. 与部署脚本互斥 ────────────────────────────────────────────────
# 06-deploy-service.sh 重建容器期间若被这里的 up 插进来，compose 的 recreate
# 会被打断：旧容器已删、新容器没建成，服务直接消失（实测）。两边拿同一把
# flock；拿不到就说明有人正在管，本轮直接跳过，不是错误。
mkdir -p "$HOME/.ispace"
exec 9>"$HOME/.ispace/ensure.lock"
if ! flock -n 9; then
  log "SKIP 另一个 compose 实例（多半是部署脚本）正在运行，本轮跳过"
  exit 0
fi

# ── 1. 等 Docker 守护进程 ────────────────────────────────────────────
# 刚开机时 socket 文件可能已经在了但 daemon 还没就位，docker info 是最直接的探针。
docker_ready=0
for _ in $(seq 1 30); do
  docker info >/dev/null 2>&1 && { docker_ready=1; break; }
  sleep 2
done
[ "$docker_ready" = 1 ] || { log "FAIL docker 60 秒内未就绪，本轮放弃（timer 下一轮会再试）"; exit 1; }

# ── 2. 等两张外部网络 ────────────────────────────────────────────────
# compose 文件里它们是 external: true，不存在时 up 直接报错；deploy-service
# 上一轮正是倒在 dokploy-network 没就绪上。supabase_default 由 Supabase 那套
# compose 建，Docker 重启后通常已在；不在就一起等。
net_ready=0
for _ in $(seq 1 30); do
  docker network inspect dokploy-network supabase_default >/dev/null 2>&1 && { net_ready=1; break; }
  sleep 2
done
[ "$net_ready" = 1 ] || log "WARN 外部网络 60 秒内未全部就绪，仍尝试 up（由 compose 报具体哪张缺）"

# ── 3. 注入与 06-deploy-service.sh 相同的密钥来源 ──────────────────────
# ISPACE_DOMAIN / ISPACE_PUBLIC_BASE 等非密钥项在 ~/ispace-deploy/.env，
# compose 会自己读；这里的只负责密钥。
set -a
. "$HOME/.ispace/supabase.env"
for f in env agent.env voice.env auth.env session.env; do
  # shellcheck disable=SC1090
  [ -f "$HOME/.ispace/$f" ] && . "$HOME/.ispace/$f"
done
set +a

# ── 4. 逐项目拉起 ────────────────────────────────────────────────────
# --no-recreate：配置变了也不在此时重建，那是部署脚本的事；这里只把停了的
# 原样启动。一个项目失败不影响其余两个，最后汇总退出码。
FAILED=0
ensure() {
  local f="$1" p="$2" out
  [ -f "$f" ] || { log "SKIP $p：没有 $f"; return 0; }
  if out=$(docker compose -f "$f" -p "$p" up -d --no-recreate 2>&1); then
    log "OK   $p"
  else
    log "FAIL $p：$(echo "$out" | tail -3 | tr '\n' ' ')"
    FAILED=1
  fi
}

ensure static-hosting.compose.yml   ispace
ensure deploy-service.compose.yml   ispace-deploy
ensure updates-service.compose.yml  ispace-updates

exit "$FAILED"
