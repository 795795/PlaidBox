#!/bin/bash
# PlaidBox v2.10.1 Zero-Patch Real-Car Boot Autostart & Offline Reactivation Hook
# Safe to invoke from /etc/rc.local, cron @reboot, USB recovery, SSH shortcut, or custom boot script.
# Always escapes restricted cgroups first, honors USB PLAIDBOX_SAFE_MODE / PLAIDBOX_RESET,
# verifies actual mount status before showing success popups, and propagates honest exit codes.
# Optional flags: --popup, --force, --reload
set -Eeuo pipefail
umask 0022
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"
STORE_DIR="${APPSTORE_DIR:-/opt/games/usr/appstore}"
LOG="/var/log/appstore-boot.log"
POPUP=0
FORCE=0
RELOAD=0
for arg in "$@"; do
    case "$arg" in
        --popup)  POPUP=1 ;;
        --force)  FORCE=1 ;;
        --reload) RELOAD=1 ;;
    esac
done

mkdir -p "$(dirname "$LOG")" 2>/dev/null || true
exec >> "$LOG" 2>&1

# Escape restricted cgroups (e.g. QtCar / Chromium / USB mounter transient cgroups)
# so a concurrent QtCar restart never SIGKILLs boot-enable mid-mount.
for cg in /sys/fs/cgroup/memory/cgroup.procs /sys/fs/cgroup/pids/cgroup.procs /sys/fs/cgroup/freezer/cgroup.procs /sys/fs/cgroup/cpu/cgroup.procs /sys/fs/cgroup/cgroup.procs; do
    if [ -w "$cg" ]; then
        printf '%s\n' "${BASHPID:-$$}" > "$cg" 2>/dev/null || true
    fi
done

echo "=== [PlaidBox boot-hook] $(date -Iseconds) (popup=$POPUP force=$FORCE reload=$RELOAD) ==="
if [ ! -f "$STORE_DIR/bin/appstore-ctl.sh" ]; then
    echo "PlaidBox controller not found under $STORE_DIR; skipping."
    exit 0
fi

send_popup() {
    [ "$POPUP" -eq 1 ] || return 0
    /bin/bash "$STORE_DIR/bin/appstore-ctl.sh" popup "$1" "${2:-#e2e8f0}" || true
}

send_popup "PlaidBox · 正在执行开机/重启后快速恢复激活..." "#60a5fa"

WAS_MOUNTED=0
if awk '$2 == "/usr/tesla/UI/assets/web-apps" {found=1} END {exit !found}' /proc/mounts 2>/dev/null; then
    WAS_MOUNTED=1
fi

rc=0
if [ "$FORCE" -eq 1 ]; then
    /bin/bash "$STORE_DIR/bin/appstore-ctl.sh" boot-enable --force || rc=$?
else
    /bin/bash "$STORE_DIR/bin/appstore-ctl.sh" boot-enable || rc=$?
fi

CUR_VER="$(cat "$STORE_DIR/current_version" 2>/dev/null | tr -d ' \r\n' || echo "2.10.1")"
NOW_MOUNTED=0
if awk '$2 == "/usr/tesla/UI/assets/web-apps" {found=1} END {exit !found}' /proc/mounts 2>/dev/null; then
    NOW_MOUNTED=1
fi

case "$rc" in
    0)
        if [ "$NOW_MOUNTED" -eq 1 ]; then
            if [ "$RELOAD" -eq 1 ] && [ "$WAS_MOUNTED" -eq 0 ] && pgrep -f '/usr/tesla/UI/bin/QtCar' >/dev/null 2>&1; then
                if /bin/bash "$STORE_DIR/bin/appstore-ctl.sh" check-park >/dev/null 2>&1; then
                    /bin/bash "$STORE_DIR/bin/appstore-ctl.sh" reload-ui || true
                fi
            fi
            send_popup "✓ PlaidBox v${CUR_VER} 后台服务与内存挂载已恢复就绪" "#34d399"
            exit 0
        else
            echo "[PlaidBox boot-hook] ERROR: boot-enable returned 0 but /usr/tesla/UI/assets/web-apps is NOT mounted."
            send_popup "✗ PlaidBox 挂载校验未通过，未恢复商店入口，请检查启动日志" "#ef4444"
            exit 1
        fi
        ;;
    20)
        echo "[PlaidBox boot-hook] SKIPPED: 2/2 bootloop circuit breaker tripped (exit=20). Place PLAIDBOX_RESET on USB or run with --force to recover."
        send_popup "⚠ PlaidBox 触发启动熔断已跳过挂载：U 盘根目录新建 PLAIDBOX_RESET 重插或执行 --force 即可无损恢复" "#f59e0b"
        exit 20
        ;;
    21)
        echo "[PlaidBox boot-hook] SKIPPED: USB PLAIDBOX_SAFE_MODE kill-switch active (exit=21)."
        send_popup "PlaidBox 检测到 U 盘物理安全阀 (PLAIDBOX_SAFE_MODE)，已保持 100% 原厂系统" "#f59e0b"
        exit 21
        ;;
    22)
        echo "[PlaidBox boot-hook] SKIPPED: autostart disabled by user (exit=22)."
        send_popup "PlaidBox 开机自动激活已关闭，本次已跳过挂载" "#94a3b8"
        exit 0
        ;;
    *)
        echo "[PlaidBox boot-hook] ERROR: boot-enable failed with exit=${rc}."
        send_popup "✗ PlaidBox 恢复激活异常中断 (code=${rc})，请重试或查看启动日志" "#ef4444"
        exit "$rc"
        ;;
esac
