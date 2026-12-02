#!/usr/bin/env bash
# 把「Docker 重启后自动拉起 iSpace」装到目标机。用户级 systemd timer，不需要 root。
#
# 为什么是 timer 而不是只靠 compose 的 restart 策略：见 15-ensure-ispace-up.sh。
# 为什么是用户级：目标机的运维账号没有免密 sudo，写 /etc/systemd/system 要 root；
# 而 yangke 已开 Linger（loginctl enable-linger），用户单元开机即随 user manager 起来。
#
# 用法（本机执行，需 .env 里的 TARGET_HOST / DEPLOY_KEY）：
#   set -a; . ./.env; set +a; ./infra/scripts/16-install-ensure-timer.sh
# 幂等：重复执行只是覆盖同名文件并 reload。
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
R="$REPO_ROOT/infra/scripts/remote.sh"

"$R" 'mkdir -p ~/ispace-deploy ~/.config/systemd/user'
"$R" 'cat > ~/ispace-deploy/ensure-ispace-up.sh' < "$SCRIPT_DIR/15-ensure-ispace-up.sh"
"$R" 'cat > ~/.config/systemd/user/ispace-ensure.service' < "$REPO_ROOT/infra/systemd/ispace-ensure.service"
"$R" 'cat > ~/.config/systemd/user/ispace-ensure.timer' < "$REPO_ROOT/infra/systemd/ispace-ensure.timer"

"$R" 'bash -s' <<'REMOTE'
set -euo pipefail
chmod +x ~/ispace-deploy/ensure-ispace-up.sh

loginctl show-user "$USER" -p Linger | grep -q yes || cat <<EOF
警告：$USER 未开 Linger，重启后用户单元不会自动启动。请管理员执行：
  sudo loginctl enable-linger $USER
EOF

# 非交互 SSH 默认没有 XDG_RUNTIME_DIR，systemctl --user 会连不上 bus
export XDG_RUNTIME_DIR="/run/user/$(id -u)"

systemctl --user daemon-reload
systemctl --user enable --now ispace-ensure.timer
echo "timer 已启用："
systemctl --user list-timers ispace-ensure.timer --no-pager

echo
echo "立即跑一轮："
systemctl --user start ispace-ensure.service
systemctl --user status ispace-ensure.service --no-pager | sed -n '1,14p' || true
REMOTE
