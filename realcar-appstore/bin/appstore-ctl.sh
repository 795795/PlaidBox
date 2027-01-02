#!/bin/bash
# PlaidBox (Tesla INFOZ Pure-Chromium Zero-Patch Reversible AppStore v2.2) Controller
#
# Stock tools ONLY: bash, jq, curl, openssl, sha256sum, tar, mount, umount, sv, dbus-send, ip.
# Zero binary patches, zero SquashFS (/) writes, 100% RAM bind-mount reversible.
# Supports:
#   - Pure Chromium WebApp Ecosystem (L1-L4) + L4 Companion Services (zero Native X11 slot mounts)
#   - System Top Status Bar Indicator Service (plaidbox-statusbar) + StatusBar API
#   - Vehicle Hardware/OS Compatibility Profiler (infoz/ice, fw_min..fw_max, Chromium, orientation)
#   - Boot Autostart + USB PLAIDBOX_SAFE_MODE Kill-Switch + 2/2 Bootloop Circuit Breaker
#   - Async Background Package Downloads with Real-Time Percentage & Speed (KB/s, MB/s)
#   - Built-in App Log Viewer, Companion Service Restart & App Data/Cache Cleaner
#   - Official + Custom 3rd-Party Multi-Source Engine (ECDSA P-256 + TOFU + Source-Pinning)
#   - Atomic A/B Hot Self-Upgrade with pre-flight --self-test & watchdog auto-rollback

set -Eeuo pipefail
umask 0022
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

# Pure-pipe jq wrapper for Tesla OS AppArmor (`usr.bin.jq` allows only anonymous
# pipefs stdin/stdout and zero direct regular-file open() or inherited file fds).
jq() {
    local args=() files=() big_jsons=()
    local filter_seen=0 filter_idx=-1 has_null_in=0 has_slurp=0 has_raw_in=0
    local filter_prefix=""
    local _a _pre_raw=0 _skip=0
    for _a in "$@"; do
        if [ "$_skip" -gt 0 ]; then
            _skip=$((_skip - 1))
            continue
        fi
        case "$_a" in
            --) break ;;
            --arg|--argjson) _skip=2 ;;
            --indent) _skip=1 ;;
            --raw-input) _pre_raw=1 ;;
            -?*) case "$_a" in *R*) _pre_raw=1 ;; esac ;;
            *) break ;;
        esac
    done
    while [ $# -gt 0 ]; do
        if [ "$filter_seen" -eq 0 ]; then
            case "$1" in
                --arg)
                    if [ "$_pre_raw" -eq 0 ] && [ "${#3}" -ge 16384 ]; then
                        local _enc_s=""
                        _enc_s="$(printf '%s' "${3:-}" | /usr/bin/jq -Rs '.' 6>&- 7>&- 8>&- 9>&- | /bin/cat 2>/dev/null)" || return 2
                        [ -n "$_enc_s" ] || _enc_s='""'
                        big_jsons+=("$_enc_s")
                        filter_prefix="${filter_prefix}(input) as \$${2:-} | "
                    else
                        args+=("$1" "${2:-}" "${3:-}")
                    fi
                    shift 3 || break
                    ;;
                --argjson)
                    if [ "$_pre_raw" -eq 0 ] && [ "${#3}" -ge 16384 ]; then
                        big_jsons+=("${3:-}")
                        filter_prefix="${filter_prefix}(input) as \$${2:-} | "
                    else
                        args+=("$1" "${2:-}" "${3:-}")
                    fi
                    shift 3 || break
                    ;;
                --indent)
                    args+=("$1" "${2:-}")
                    shift 2 || break
                    ;;
                --null-input)
                    has_null_in=1
                    args+=("$1")
                    shift
                    ;;
                --slurp)
                    has_slurp=1
                    args+=("$1")
                    shift
                    ;;
                --raw-input)
                    has_raw_in=1
                    args+=("$1")
                    shift
                    ;;
                --)
                    shift
                    if [ $# -gt 0 ]; then
                        filter_idx="${#args[@]}"
                        args+=("$1")
                        filter_seen=1
                        shift
                    fi
                    while [ $# -gt 0 ]; do
                        files+=("$1")
                        shift
                    done
                    break
                    ;;
                -?*)
                    case "$1" in *n*) has_null_in=1 ;; esac
                    case "$1" in *s*) has_slurp=1 ;; esac
                    case "$1" in *R*) has_raw_in=1 ;; esac
                    args+=("$1")
                    shift
                    ;;
                *)
                    filter_idx="${#args[@]}"
                    args+=("$1")
                    filter_seen=1
                    shift
                    ;;
            esac
        else
            files+=("$1")
            shift
        fi
    done

    local rc=0 _ps=()
    if [ "${#files[@]}" -gt 0 ]; then
        local f
        for f in "${files[@]}"; do
            if [ ! -r "$f" ]; then
                echo "jq: error: Could not open file $f: No such file or unreadable" >&2
                return 2
            fi
        done
    fi

    # Stream any >=16KB --argjson payloads via anonymous pipefs stdin (avoids Linux 128KB MAX_ARG_STRLEN E2BIG
    # while obeying Tesla OS AppArmor usr.bin.jq pipe-only confinement).
    if [ "${#big_jsons[@]}" -gt 0 ] && [ "$filter_idx" -ge 0 ] && [ "$has_raw_in" -eq 0 ]; then
        if [ "$has_null_in" -eq 1 ]; then
            args[$filter_idx]="${filter_prefix}${args[$filter_idx]}"
            if {
                local _bj
                for _bj in "${big_jsons[@]}"; do
                    printf '%s\n' "$_bj"
                done
            } | /usr/bin/jq "${args[@]}" 6>&- 7>&- 8>&- 9>&- | /bin/cat 2>/dev/null; then
                rc=0
            else
                _ps=("${PIPESTATUS[@]}")
                rc="${_ps[1]:-1}"
            fi
            return "$rc"
        else
            local new_args=("-n") i=0 orig_filter="${args[$filter_idx]}"
            while [ "$i" -lt "${#args[@]}" ]; do
                if [ "$i" -eq "$filter_idx" ]; then
                    if [ "$has_slurp" -eq 1 ]; then
                        new_args+=("${filter_prefix}[inputs] | (${orig_filter})")
                    else
                        new_args+=("${filter_prefix}inputs | (${orig_filter})")
                    fi
                elif [ "${args[$i]}" = "--slurp" ]; then
                    :
                elif [ "$i" -lt "$filter_idx" ] && [[ "${args[$i]}" == -* ]] && [[ "${args[$i]}" != --* ]] && [[ "${args[$i]}" == *s* ]]; then
                    local stripped="${args[$i]//s/}"
                    [ "$stripped" != "-" ] && new_args+=("$stripped")
                else
                    new_args+=("${args[$i]}")
                fi
                i=$((i + 1))
            done
            if [ "${#files[@]}" -gt 0 ]; then
                if {
                    local _bj _f
                    for _bj in "${big_jsons[@]}"; do
                        printf '%s\n' "$_bj"
                    done
                    for _f in "${files[@]}"; do
                        /bin/cat -- "$_f" 2>/dev/null
                        printf '\n'
                    done
                } | /usr/bin/jq "${new_args[@]}" 6>&- 7>&- 8>&- 9>&- | /bin/cat 2>/dev/null; then
                    rc=0
                else
                    _ps=("${PIPESTATUS[@]}")
                    rc="${_ps[1]:-1}"
                fi
            else
                if {
                    local _bj
                    for _bj in "${big_jsons[@]}"; do
                        printf '%s\n' "$_bj"
                    done
                    /bin/cat 2>/dev/null
                } | /usr/bin/jq "${new_args[@]}" 6>&- 7>&- 8>&- 9>&- | /bin/cat 2>/dev/null; then
                    rc=0
                else
                    _ps=("${PIPESTATUS[@]}")
                    rc="${_ps[1]:-1}"
                fi
            fi
            return "$rc"
        fi
    fi

    if [ "${#files[@]}" -gt 0 ]; then
        if [ "${#files[@]}" -eq 1 ]; then
            if /bin/cat -- "${files[0]}" 2>/dev/null | /usr/bin/jq "${args[@]}" 6>&- 7>&- 8>&- 9>&- | /bin/cat 2>/dev/null; then
                rc=0
            else
                _ps=("${PIPESTATUS[@]}")
                rc="${_ps[1]:-1}"
            fi
        else
            if { for f in "${files[@]}"; do /bin/cat -- "$f" 2>/dev/null; printf '\n'; done; } | /usr/bin/jq "${args[@]}" 6>&- 7>&- 8>&- 9>&- | /bin/cat 2>/dev/null; then
                rc=0
            else
                _ps=("${PIPESTATUS[@]}")
                rc="${_ps[1]:-1}"
            fi
        fi
    elif [ "$has_null_in" -eq 1 ] && { [ "$filter_idx" -lt 0 ] || [[ "${args[$filter_idx]}" != *input* ]]; }; then
        if printf '' | /usr/bin/jq "${args[@]}" 6>&- 7>&- 8>&- 9>&- | /bin/cat 2>/dev/null; then
            rc=0
        else
            _ps=("${PIPESTATUS[@]}")
            rc="${_ps[1]:-1}"
        fi
    else
        if /bin/cat 2>/dev/null | /usr/bin/jq "${args[@]}" 6>&- 7>&- 8>&- 9>&- | /bin/cat 2>/dev/null; then
            rc=0
        else
            _ps=("${PIPESTATUS[@]}")
            rc="${_ps[1]:-1}"
        fi
    fi
    return "$rc"
}

STORE_DIR="${APPSTORE_DIR:-/opt/games/usr/appstore}"
CUR_VER="$(cat "$STORE_DIR/current_version" 2>/dev/null | tr -d ' \r\n' || echo "2.10.3")"
REL_DIR="$STORE_DIR/releases/$CUR_VER"
RUN_DIR="/run/appstore"
PENDING_RELOAD_FILE="$RUN_DIR/pending_ui_reload.json"

mark_lifecycle_transition() {
    mkdir -p "$RUN_DIR" 2>/dev/null || true
    chmod 755 "$RUN_DIR" 2>/dev/null || true
    : > "$RUN_DIR/lifecycle.transition" 2>/dev/null || true
}

current_qtcar_token() {
    local qpid qstart=""
    qpid="$(pgrep -x QtCar 2>/dev/null | head -n 1 || true)"
    if [ -n "$qpid" ] && [ -r "/proc/$qpid/stat" ]; then
        qstart="$(awk '{sub(/^.*\)[ \t]+/, ""); print $20; exit}' "/proc/$qpid/stat" 2>/dev/null || true)"
        printf '%s:%s' "$qpid" "${qstart:-0}"
    fi
}

record_pending_ui_reload() {
    local aid="$1" aname="${2:-$1}"
    [ -n "$aid" ] || return 0
    mkdir -p "$RUN_DIR" 2>/dev/null || true
    chmod 755 "$RUN_DIR" 2>/dev/null || true
    local qtok cur_json='{"qtcar_token":"","apps":[]}'
    qtok="$(current_qtcar_token)"
    if [ -s "$PENDING_RELOAD_FILE" ]; then
        local stok
        stok="$(cat "$PENDING_RELOAD_FILE" 2>/dev/null | jq -r '.qtcar_token // ""' 2>/dev/null || true)"
        if [ -z "$stok" ] || [ -z "$qtok" ] || [ "$stok" = "$qtok" ]; then
            cur_json="$(cat "$PENDING_RELOAD_FILE" 2>/dev/null || echo '{"qtcar_token":"","apps":[]}')"
        fi
    fi
    local ptmp="${PENDING_RELOAD_FILE}.tmp.$$"
    printf '%s\n' "$cur_json" | jq --arg tok "$qtok" --arg id "$aid" --arg nm "$aname" '
        {
            qtcar_token: (if $tok != "" then $tok else (.qtcar_token // "") end),
            apps: (((.apps // []) | map(select(.app_id != $id))) + [{app_id:$id, name:$nm}])
        }
    ' > "$ptmp" && chmod 644 "$ptmp" && mv -f "$ptmp" "$PENDING_RELOAD_FILE"
}

remove_pending_ui_reload_app() {
    local aid="$1"
    [ -n "$aid" ] && [ -s "$PENDING_RELOAD_FILE" ] || return 0
    local ptmp="${PENDING_RELOAD_FILE}.tmp.$$"
    if cat "$PENDING_RELOAD_FILE" 2>/dev/null | jq --arg id "$aid" '
        .apps = ((.apps // []) | map(select(.app_id != $id)))
    ' > "$ptmp" 2>/dev/null; then
        local rem_cnt
        rem_cnt="$(cat "$ptmp" 2>/dev/null | jq '(.apps // []) | length' 2>/dev/null || echo 0)"
        if [ "${rem_cnt:-0}" -gt 0 ]; then
            chmod 644 "$ptmp" && mv -f "$ptmp" "$PENDING_RELOAD_FILE"
        else
            rm -f "$ptmp" "$PENDING_RELOAD_FILE" 2>/dev/null || true
        fi
    else
        rm -f "$ptmp" 2>/dev/null || true
    fi
}

clear_pending_ui_reload() {
    rm -f "$PENDING_RELOAD_FILE" 2>/dev/null || true
}

get_pending_ui_reload_json() {
    if [ ! -s "$PENDING_RELOAD_FILE" ]; then
        printf '{"needed":false,"apps":[]}'
        return 0
    fi
    local stok qtok
    stok="$(cat "$PENDING_RELOAD_FILE" 2>/dev/null | jq -r '.qtcar_token // ""' 2>/dev/null || true)"
    qtok="$(current_qtcar_token)"
    if [ -n "$stok" ] && [ -n "$qtok" ] && [ "$stok" != "$qtok" ]; then
        rm -f "$PENDING_RELOAD_FILE" 2>/dev/null || true
        printf '{"needed":false,"apps":[]}'
        return 0
    fi
    local inst_json='{}'
    if [ -s "$INSTALLED_FILE" ]; then
        inst_json="$(cat "$INSTALLED_FILE" 2>/dev/null || echo '{}')"
    fi
    cat "$PENDING_RELOAD_FILE" 2>/dev/null | jq -c --argjson im "$inst_json" '
        ((.apps // []) | map(select(($im[.app_id] // null) != null))) as $valid |
        { needed: (($valid | length) > 0), apps: $valid }
    ' 2>/dev/null || printf '{"needed":false,"apps":[]}'
}

relax_xpin_if_writable() {
    if [ -w /sys/kernel/security/xpin/enforce ]; then
        echo 0 > /sys/kernel/security/xpin/enforce 2>/dev/null || true
    fi
}

is_under_subreaper() {
    [ -f "$RUN_DIR/supervisor.pid" ] || return 1
    local spid cur hop ppid
    spid="$(cat "$RUN_DIR/supervisor.pid" 2>/dev/null | tr -dc '0-9' || true)"
    [ -n "$spid" ] && kill -0 "$spid" 2>/dev/null || return 1
    cur="${BASHPID:-$$}"
    for hop in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16; do
        [ "$cur" = "$spid" ] && return 0
        [ "$cur" -le 1 ] 2>/dev/null && return 1
        ppid="$(awk '/^PPid:/ {print $2; exit}' "/proc/$cur/status" 2>/dev/null || echo 0)"
        [ -n "$ppid" ] && [ "$ppid" -gt 0 ] 2>/dev/null || return 1
        cur="$ppid"
    done
    return 1
}

# Run a command with anonymous pipefs stdout/stderr (Tesla AppArmor usr.bin.jq compatible)
# while guaranteeing immediate return when timeout/command exits even if a setsid grandchild leaks fd 1/2.
run_pipe_cmd_bounded_timeout() {
    local sec="$1" out_var="$2" rc_var="$3"
    shift 3
    mkdir -p "$RUN_DIR" 2>/dev/null || true
    chmod 755 "$RUN_DIR" 2>/dev/null || true
    find "$RUN_DIR" -maxdepth 1 -name 'pipe.out.*' -mmin +5 -delete 2>/dev/null || true
    local tmpf sentinel _rc=0 _out=""
    tmpf="$(mktemp "$RUN_DIR/pipe.out.XXXXXX")"
    if [ -r /proc/sys/kernel/random/uuid ]; then
        sentinel="__PB_PIPE_DONE_$(tr -d '-' < /proc/sys/kernel/random/uuid 2>/dev/null || printf '%s_%s_%s' "$RANDOM" "$RANDOM" "$$")_"
    else
        sentinel="__PB_PIPE_DONE_${RANDOM}_${RANDOM}_$$_"
    fi
    (
        {
            _c_rc=0
            APPSTORE_LOCK_HELD=0 timeout -k 1 "$sec" "$@" </dev/null 2>&1 6>&- 7>&- 8>&- 9>&- || _c_rc=$?
            printf '\n%s%d\n' "$sentinel" "$_c_rc"
        } | LC_ALL=C awk -v out="$tmpf" -v mark="$sentinel" -v mlen="${#sentinel}" -v maxb=262144 '
            index($0, mark) == 1 {
                rc = substr($0, mlen + 1)
                print rc > (out ".rc")
                close(out)
                close(out ".rc")
                exit 0
            }
            {
                if (bytes < maxb) {
                    chunk = (n > 0 ? "\n" : "") $0
                    rem = maxb - bytes
                    if (length(chunk) > rem) {
                        chunk = substr(chunk, 1, rem)
                    }
                    printf "%s", chunk > out
                    bytes += length(chunk)
                }
                n++
            }
            END { close(out) }
        '
    ) 2>/dev/null || true
    if [ -f "${tmpf}.rc" ]; then
        _rc="$(cat "${tmpf}.rc" 2>/dev/null | tr -dc '0-9' || echo 1)"
        [ -n "$_rc" ] || _rc=1
    else
        _rc=1
    fi
    if [ -f "$tmpf" ]; then
        _out="$(head -c 262144 "$tmpf" 2>/dev/null || true)"
    fi
    rm -f "$tmpf" "${tmpf}.rc" 2>/dev/null || true
    printf -v "$out_var" '%s' "$_out"
    printf -v "$rc_var" '%s' "$_rc"
}

app_keeps_service_on_switch_off() {
    local aid="$1"
    [ "$aid" = "tesla.toolbox" ] && return 0
    jq -e --arg id "$aid" '.[$id].switch_meta.keep_service_on_switch_off == true' "$INSTALLED_FILE" >/dev/null 2>&1
}
STATE_LOCK="$RUN_DIR/state.lock"
STATE_DIR="$STORE_DIR/state"
CACHE_DIR="$STORE_DIR/cache"
KEYS_DIR="$STORE_DIR/keys"
WEBAPPS_DIR="$STORE_DIR/webapps"
SERVICES_DIR="$STORE_DIR/services"
ROLLBACK_DIR="$STORE_DIR/rollbacks"
SOURCES_FILE="$STATE_DIR/sources.json"
INSTALLED_FILE="$STATE_DIR/installed.json"
LAST_UPD_FILE="$STATE_DIR/last_self_update.json"
AUTOSTART_FILE="$STATE_DIR/autostart.json"
UI_PREFS_FILE="$STATE_DIR/ui_prefs.json"
RUN_UI_PREFS="$RUN_DIR/ui_prefs.json"
RUN_UI_THEME="$RUN_DIR/ui_theme.json"
JOBS_DIR="$RUN_DIR/jobs"
STATUSBAR_DIR="$RUN_DIR/statusbar"
SWITCHES_DIR="$RUN_DIR/switches"
DAEMON_PIDFILE="$RUN_DIR/daemon.pid"
STATUSBAR_PIDFILE="$RUN_DIR/statusbar.pid"
DAEMON_LOG="/var/log/appstore-daemon.log"
STATUSBAR_LOG="/var/log/appstore-statusbar.log"
BOOT_LOG="/var/log/appstore-boot.log"
JOBS_LOG="/var/log/appstore-jobs.log"
PAIR_PENDING_FILE="$RUN_DIR/pair_pending.json"
MOCK_PROFILE_FILE="$RUN_DIR/mock_vehicle_profile.json"
DETECTED_PROFILE_FILE="$RUN_DIR/detected_vehicle_profile.json"

die_json() {
    local code="${1:-1}"
    shift
    local msg="$*"
    jq -n --arg m "$msg" '{ok:false, message:$m}'
    exit "$code"
}

die() {
    echo "ERROR: $*" >&2
    exit 1
}

install_popup_step() {
    [ "${PLAIDBOX_INSTALL_POPUP:-0}" = "1" ] || return 0
    cmd_popup "$1" "${2:-#94a3b8}" || true
}

escape_restricted_cgroup() {
    local cg
    for cg in /sys/fs/cgroup/memory/cgroup.procs /sys/fs/cgroup/pids/cgroup.procs /sys/fs/cgroup/freezer/cgroup.procs /sys/fs/cgroup/cpu/cgroup.procs /sys/fs/cgroup/cgroup.procs; do
        if [ -w "$cg" ]; then
            printf '%s\n' "${BASHPID:-$$}" > "$cg" 2>/dev/null || true
        fi
    done
}

try_acquire_or_heal_flock() {
    local lock_path="$1" fd_num="$2" ctl_glob="$3"
    mkdir -p "$RUN_DIR"
    chmod 755 "$RUN_DIR" 2>/dev/null || true
    exec 6>"$RUN_DIR/.lock-heal.mutex"
    if ! flock -x -w 5 6; then
        exec 6>&-
        return 1
    fi
    eval "exec ${fd_num}>\"\$lock_path\""
    if flock -x -n "$fd_num"; then
        exec 6>&-
        return 0
    fi

    local real_lock h p fd cmd any_holder=0 ctl_holder=0
    real_lock="$(readlink -f "$lock_path" 2>/dev/null || printf '%s' "$lock_path")"
    while IFS= read -r h; do
        [ -n "$h" ] || continue
        p="$(printf '%s' "$h" | cut -d/ -f3)"
        fd="$(printf '%s' "$h" | cut -d/ -f5)"
        [ -n "$p" ] && [ -n "$fd" ] || continue
        grep -q '^lock:.*FLOCK' "/proc/$p/fdinfo/$fd" 2>/dev/null || continue
        any_holder=1
        if [ "$p" = "$$" ] || [ "$p" = "${BASHPID:-$$}" ]; then
            continue
        fi
        cmd="$(cat "/proc/$p/cmdline" 2>/dev/null | tr '\0' ' ' || true)"
        if [[ "$cmd" == $ctl_glob ]] || [[ "$cmd" == *flock* ]]; then
            ctl_holder=1
            break
        fi
    done < <(find /proc/[0-9]*/fd -maxdepth 1 -lname "$real_lock" 2>/dev/null || true)

    if [ "$any_holder" -ge 1 ] && [ "$ctl_holder" -eq 0 ]; then
        rm -f "$lock_path" 2>/dev/null || true
        eval "exec ${fd_num}>\"\$lock_path\""
        if flock -x -n "$fd_num"; then
            exec 6>&-
            return 0
        fi
    fi

    exec 6>&-
    return 1
}

acquire_state_lock() {
    if [ "${APPSTORE_LOCK_HELD:-0}" = "1" ]; then return 0; fi
    mkdir -p "$RUN_DIR"
    chmod 755 "$RUN_DIR" 2>/dev/null || true
    exec 9>"$STATE_LOCK"
    if flock -x -n 9; then
        export APPSTORE_LOCK_HELD=1
        return 0
    fi
    local _lw
    for _lw in 1 2 3 4 5 6 7 8 9 10; do
        if try_acquire_or_heal_flock "$STATE_LOCK" 9 "*appstore-ctl.sh*"; then
            export APPSTORE_LOCK_HELD=1
            return 0
        fi
        if flock -x -w 3 9; then
            export APPSTORE_LOCK_HELD=1
            return 0
        fi
    done
    if try_acquire_or_heal_flock "$STATE_LOCK" 9 "*appstore-ctl.sh*"; then
        export APPSTORE_LOCK_HELD=1
        return 0
    fi
    die_json 49 "状态互斥锁等待超时 ($STATE_LOCK)"
}

compute_sas_code() {
    local hex
    hex="$(printf '%s' "${1:-000000}" | tr '[:lower:]' '[:upper:]')"
    printf '%s-%s' "${hex:0:4}" "${hex:4:2}"
}

valid_id() {
    local id="${1:-}"
    [[ "$id" =~ ^[a-z0-9][a-z0-9._-]{0,46}$ ]] || return 1
    [[ "$id" != *".."* ]] || return 1
    return 0
}

valid_webapp_id() {
    local id="${1:-}"
    [[ "$id" =~ ^[a-z][a-z-]*\.[a-z][a-z-]*$ ]] || return 1
    return 0
}

is_mounted() {
    local target="$1"
    awk -v t="$target" '$2 == t { found = 1; exit } END { exit !found }' /proc/mounts
}

mount_layer_count() {
    local target="$1"
    awk -v t="$target" '$2 == t { c++ } END { print c + 0 }' /proc/mounts
}

unmount_all_layers() {
    local target="$1"
    local i=0
    while is_mounted "$target" && [ "$i" -lt 32 ]; do
        umount -l "$target" 2>/dev/null || umount -f "$target" 2>/dev/null || break
        i=$((i + 1))
    done
    ! is_mounted "$target"
}

semver_gt() {
    # Returns 0 if $1 > $2 using strict SemVer (1.3.0 > 1.3.0-beta > 1.2.0)
    local a="${1#v}" b="${2#v}"
    if [ "$a" = "$b" ]; then return 1; fi
    jq -nre --arg a "$a" --arg b "$b" '
        def vp: (tostring | ltrimstr("v") | ltrimstr("V") | split("-") as $sp |
                 ($sp[0] | split(".") | map(tonumber? // 0)) as $nums |
                 { nums: $nums, pre: ($sp[1:] | join("-")) });
        ($a | vp) as $pa | ($b | vp) as $pb |
        ([($pa.nums|length), ($pb.nums|length)] | max) as $n |
        (reduce range(0; $n) as $i (0; if . != 0 then . else (($pa.nums[$i] // 0) - ($pb.nums[$i] // 0)) end)) as $nc |
        (if $nc != 0 then $nc
         elif ($pa.pre == "" and $pb.pre != "") then 1
         elif ($pa.pre != "" and $pb.pre == "") then -1
         elif $pa.pre == $pb.pre then 0
         elif $pa.pre > $pb.pre then 1 else -1 end) > 0
    ' >/dev/null 2>&1
}

official_pubkey_fp() {
    local pub="$KEYS_DIR/official.pub"
    [ -f "$pub" ] || pub="$REL_DIR/keys/official.pub"
    if [ -f "$pub" ]; then
        openssl pkey -pubin -in "$pub" -outform DER 2>/dev/null | sha256sum | awk '{print $1}'
    else
        echo ""
    fi
}

enforce_runtime_dir_perms() {
    [ -d "$RUN_DIR" ] && [ ! -L "$RUN_DIR" ] || return 0
    chmod 755 "$RUN_DIR" 2>/dev/null || true
    local d
    for d in "$RUN_DIR/bin" "$RUN_DIR/stock" "$RUN_DIR/stock/web-apps" "$RUN_DIR/stock/sandbox-vars" \
             "$RUN_DIR/merged-webapps" "$RUN_DIR/sandbox-vars" "$RUN_DIR/services" \
             "$STATUSBAR_DIR" "$SWITCHES_DIR" "$RUN_DIR/fontcache" \
             "$RUN_DIR/sv" "$RUN_DIR/sv/plaidbox" "$RUN_DIR/run-modes"; do
        [ -d "$d" ] && [ ! -L "$d" ] && chmod 755 "$d" 2>/dev/null || true
    done
    if [ -d "$RUN_DIR/run-modes" ] && [ ! -L "$RUN_DIR/run-modes" ]; then
        local md
        for md in "$RUN_DIR/run-modes"/*; do
            [ -d "$md" ] && [ ! -L "$md" ] && chmod 755 "$md" 2>/dev/null || true
        done
    fi
    # Keep root-only job/pairing staging paths strictly non-world-readable
    [ -d "$JOBS_DIR" ] && [ ! -L "$JOBS_DIR" ] && chmod 700 "$JOBS_DIR" 2>/dev/null || true
    [ -f "$PAIR_PENDING_FILE" ] && [ ! -L "$PAIR_PENDING_FILE" ] && chmod 600 "$PAIR_PENDING_FILE" 2>/dev/null || true
    [ -f "$RUN_DIR/pair-upload.tpkg.tar.gz" ] && [ ! -L "$RUN_DIR/pair-upload.tpkg.tar.gz" ] && chmod 600 "$RUN_DIR/pair-upload.tpkg.tar.gz" 2>/dev/null || true
}

ensure_dirs() {
    local mode="${1:-full}"
    # Heal any pre-existing 0700 tmpfs directories BEFORE fast-path return (fixes live hot-upgrade from <=v2.10.0)
    enforce_runtime_dir_perms
    if [ "$mode" = "fast" ] && [ -f "$RUN_DIR/.dirs_ready" ] && \
       [ -s "$INSTALLED_FILE" ] && [ -s "$SOURCES_FILE" ] && [ -s "$AUTOSTART_FILE" ] && \
       [ -s "$UI_PREFS_FILE" ] && [ -s "$LAST_UPD_FILE" ]; then
        return 0
    fi
    mkdir -p "$STORE_DIR" "$STATE_DIR" "$CACHE_DIR/repos" "$CACHE_DIR/icons" "$CACHE_DIR/pkgs" \
             "$KEYS_DIR" "$WEBAPPS_DIR" "$SERVICES_DIR" "$ROLLBACK_DIR" "$STORE_DIR/staging" \
             "$RUN_DIR" "$RUN_DIR/bin" "$RUN_DIR/stock" "$RUN_DIR/merged-webapps" \
             "$RUN_DIR/sandbox-vars" "$RUN_DIR/services" "$STATUSBAR_DIR" "$SWITCHES_DIR"
    mkdir -m 700 -p "$JOBS_DIR"
    chmod 700 "$JOBS_DIR" 2>/dev/null || true

    if [ ! -f "$KEYS_DIR/official.pub" ] && [ -f "$REL_DIR/keys/official.pub" ]; then
        cp -f "$REL_DIR/keys/official.pub" "$KEYS_DIR/official.pub"
    fi
    # Clean retired v1/v2.0 native X11 remnants & stray AppleDouble metadata
    [ ! -d "$STORE_DIR/native" ] || rm -rf "$STORE_DIR/native" 2>/dev/null || true
    [ ! -f "$STATE_DIR/slots.json" ] || rm -f "$STATE_DIR/slots.json" 2>/dev/null || true
    find "$STORE_DIR" -maxdepth 3 -name '._*' -type f -delete 2>/dev/null || true

    if [ ! -s "$INSTALLED_FILE" ] || ! jq -e 'type == "object"' "$INSTALLED_FILE" >/dev/null 2>&1; then
        printf '{}\n' > "$INSTALLED_FILE"
    fi
    if [ ! -s "$LAST_UPD_FILE" ] || ! jq -e 'type == "object"' "$LAST_UPD_FILE" >/dev/null 2>&1; then
        printf '{"ok":true,"action":"none","rolled_back":false}\n' > "$LAST_UPD_FILE"
    fi
    if [ ! -s "$UI_PREFS_FILE" ] || ! jq -e 'type == "object"' "$UI_PREFS_FILE" >/dev/null 2>&1; then
        printf '{"theme_mode":"auto","language":"auto","resolved_language":"zh-CN","privacy_hide_all_capsules":false,"hide_switch_center":false,"hidden_capsules":[],"error_report_enabled":false,"auto_self_update":true}\n' > "$UI_PREFS_FILE"
    fi
    if [ ! -s "$RUN_UI_PREFS" ] || [ "$UI_PREFS_FILE" -nt "$RUN_UI_PREFS" ]; then
        cp -f "$UI_PREFS_FILE" "${RUN_UI_PREFS}.tmp.$$" 2>/dev/null && chmod 644 "${RUN_UI_PREFS}.tmp.$$" && mv -f "${RUN_UI_PREFS}.tmp.$$" "$RUN_UI_PREFS" || true
    fi
    if [ ! -s "$AUTOSTART_FILE" ] || ! jq -e 'type == "object"' "$AUTOSTART_FILE" >/dev/null 2>&1; then
        cat > "$AUTOSTART_FILE" <<'EOF'
{
  "enabled": true,
  "max_crashes": 2,
  "crash_count": 0,
  "safe_mode_tripped": false,
  "usb_safe_mode_detected": false,
  "trip_reason": "",
  "last_boot_at": "",
  "last_healthy_at": "",
  "boot_confirmed": true
}
EOF
    fi

    if [ ! -s "$SOURCES_FILE" ] || ! jq -e '.sources | type == "array"' "$SOURCES_FILE" >/dev/null 2>&1; then
        local off_fp gfp
        off_fp="$(official_pubkey_fp)"
        gfp="28e890da5e3eb89378f4ffbab82417b76862b8ac0a7f6454344731c91c52e74b"
        local geek_idx="$STORE_DIR/local-repos/geek-community/index.json"
        if [ -f "$geek_idx" ]; then
            local local_gfp
            local_gfp="$(jq -r '.repo.pubkey_sha256 // ""' "$geek_idx" 2>/dev/null || true)"
            if [ -n "$local_gfp" ]; then gfp="$local_gfp"; fi
        fi
        jq -n --arg fp "$off_fp" --arg gfp "$gfp" --arg off_url "https://plaidbox.lolis.in/official-v2/index.json" --arg geek_url "https://plaidbox.lolis.in/geek-community-v2/index.json" '{
            schema: "tesla-appstore-sources/v2",
            sources: [
                {
                    id: "official",
                    name: "官方精选源",
                    url: $off_url,
                    fallback: "builtin://official",
                    trust_level: "official",
                    pinned_pubkey_sha256: $fp,
                    enabled: true,
                    priority: 100,
                    last_sync: "",
                    last_status: "pending",
                    sync_mode: "remote"
                },
                {
                    id: "geek-community",
                    name: "车友极客高权限源",
                    url: $geek_url,
                    fallback: "file:///opt/games/usr/appstore/local-repos/geek-community/index.json",
                    trust_level: "signed",
                    pinned_pubkey_sha256: $gfp,
                    enabled: true,
                    priority: 50,
                    last_sync: "",
                    last_status: "pending",
                    sync_mode: "remote"
                }
            ]
        }' > "$SOURCES_FILE"
    else
        # Migrate legacy bench/placeholder source URLs automatically on upgrade
        if grep -qE 'repo\.tesla-appstore\.cn|192\.168\.90\.2:18088|192\.168\.2\.217:18088' "$SOURCES_FILE" 2>/dev/null; then
            local tmp="${SOURCES_FILE}.mig.$$"
            jq --arg off_url "https://plaidbox.lolis.in/official-v2/index.json" --arg geek_url "https://plaidbox.lolis.in/geek-community-v2/index.json" '
                .sources |= map(
                    if .id == "official" and ((.url // "") | (contains("repo.tesla-appstore.cn") or contains("192.168.90.2:18088") or contains("192.168.2.217:18088"))) then
                        .url = $off_url
                    elif .id == "geek-community" and ((.url // "") | (contains("192.168.90.2:18088") or contains("192.168.2.217:18088"))) then
                        .url = $geek_url
                    else . end
                )
            ' "$SOURCES_FILE" > "$tmp" && mv -f "$tmp" "$SOURCES_FILE"
        fi
    fi

    # Ensure built-in appstore.hub exists in WEBAPPS_DIR
    if [ ! -d "$WEBAPPS_DIR/appstore.hub" ] && [ -d "$REL_DIR/webapps/appstore.hub" ]; then
        cp -a "$REL_DIR/webapps/appstore.hub" "$WEBAPPS_DIR/appstore.hub"
    fi

    # Seed builtin official cache on first boot so offline UI has immediate catalog
    if [ ! -s "$CACHE_DIR/repos/official/index.json" ] && [ -f "$REL_DIR/builtin/official-index.json" ]; then
        mkdir -p "$CACHE_DIR/repos/official" "$CACHE_DIR/icons/official"
        cp -f "$REL_DIR/builtin/official-index.json" "$CACHE_DIR/repos/official/index.json"
        if [ -d "$REL_DIR/builtin/icons" ]; then
            cp -f "$REL_DIR/builtin/icons"/*.png "$CACHE_DIR/icons/official/" 2>/dev/null || true
        fi
        local tmp="${SOURCES_FILE}.tmp.$$"
        jq --arg ts "$(date -Iseconds)" '
            .sources |= map(if .id == "official" then . + {last_sync:$ts, last_status:"ok (离线内置源)", sync_mode:"builtin-offline"} else . end)
        ' "$SOURCES_FILE" > "$tmp" && mv -f "$tmp" "$SOURCES_FILE"
    fi

    # Seed bundled geek-community local mirror cache on first boot for real-car offline use
    if [ ! -s "$CACHE_DIR/repos/geek-community/index.json" ] && [ -f "$STORE_DIR/local-repos/geek-community/index.json" ]; then
        mkdir -p "$CACHE_DIR/repos/geek-community" "$CACHE_DIR/icons/geek-community"
        cp -f "$STORE_DIR/local-repos/geek-community/index.json" "$CACHE_DIR/repos/geek-community/index.json"
        if [ -d "$STORE_DIR/local-repos/geek-community/icons" ]; then
            cp -f "$STORE_DIR/local-repos/geek-community/icons"/*.png "$CACHE_DIR/icons/geek-community/" 2>/dev/null || true
        fi
        local tmp="${SOURCES_FILE}.tmp.$$"
        jq --arg ts "$(date -Iseconds)" '
            .sources |= map(if .id == "geek-community" then . + {last_sync:$ts, last_status:"ok (离线内置验签源)", sync_mode:"local-fallback"} else . end)
        ' "$SOURCES_FILE" > "$tmp" && mv -f "$tmp" "$SOURCES_FILE"
    fi
    enforce_runtime_dir_perms
    touch "$RUN_DIR/.dirs_ready" 2>/dev/null || true
}

snapshot_stock_once() {
    mkdir -p "$RUN_DIR/stock/web-apps" "$RUN_DIR/stock/sandbox-vars" "$RUN_DIR/merged-webapps" "$RUN_DIR/sandbox-vars"

    # Guard against poisoned self-bind (e.g. stacked bind mounts caused stock/* to alias writable RAM dir)
    if is_mounted "$RUN_DIR/stock/web-apps" && [[ "$RUN_DIR/stock/web-apps" -ef "$RUN_DIR/merged-webapps" ]]; then
        echo "[WARN] snapshot_stock_once: detected self-bound stock/web-apps -> merged-webapps; unmounting" >&2
        if ! unmount_all_layers "$RUN_DIR/stock/web-apps"; then
            echo "[ERROR] snapshot_stock_once: failed to detach self-bound stock/web-apps" >&2
            return 1
        fi
    fi
    if ! is_mounted "$RUN_DIR/stock/web-apps"; then
        if is_mounted /usr/tesla/UI/assets/web-apps; then
            unmount_all_layers /usr/tesla/UI/assets/web-apps || true
        fi
        if is_mounted /usr/tesla/UI/assets/web-apps; then
            echo "[ERROR] snapshot_stock_once: /usr/tesla/UI/assets/web-apps still mounted after peeling layers" >&2
            return 1
        fi
        mount --bind /usr/tesla/UI/assets/web-apps "$RUN_DIR/stock/web-apps"
        if [[ "$RUN_DIR/stock/web-apps" -ef "$RUN_DIR/merged-webapps" ]]; then
            echo "[ERROR] snapshot_stock_once: post-mount stock/web-apps still aliases merged-webapps; aborting" >&2
            unmount_all_layers "$RUN_DIR/stock/web-apps" || true
            return 1
        fi
    fi

    if is_mounted "$RUN_DIR/stock/sandbox-vars" && [[ "$RUN_DIR/stock/sandbox-vars" -ef "$RUN_DIR/sandbox-vars" ]]; then
        echo "[WARN] snapshot_stock_once: detected self-bound stock/sandbox-vars -> sandbox-vars; unmounting" >&2
        if ! unmount_all_layers "$RUN_DIR/stock/sandbox-vars"; then
            echo "[ERROR] snapshot_stock_once: failed to detach self-bound stock/sandbox-vars" >&2
            return 1
        fi
    fi
    if ! is_mounted "$RUN_DIR/stock/sandbox-vars"; then
        if is_mounted /etc/sandbox.d/vars; then
            unmount_all_layers /etc/sandbox.d/vars || true
        fi
        if is_mounted /etc/sandbox.d/vars; then
            echo "[ERROR] snapshot_stock_once: /etc/sandbox.d/vars still mounted after peeling layers" >&2
            return 1
        fi
        mount --bind /etc/sandbox.d/vars "$RUN_DIR/stock/sandbox-vars"
        if [[ "$RUN_DIR/stock/sandbox-vars" -ef "$RUN_DIR/sandbox-vars" ]]; then
            echo "[ERROR] snapshot_stock_once: post-mount stock/sandbox-vars still aliases sandbox-vars; aborting" >&2
            unmount_all_layers "$RUN_DIR/stock/sandbox-vars" || true
            return 1
        fi
    fi
}

verify_ecdsa_sig() {
    local pub_pem="$1" data_file="$2" sig_b64_file="$3"
    local sig_bin
    sig_bin="$(mktemp /run/appstore/sig.XXXXXX)"
    if ! tr -d ' \t\r\n' < "$sig_b64_file" | openssl base64 -d -A -out "$sig_bin" 2>/dev/null; then
        rm -f "$sig_bin"
        return 1
    fi
    if openssl dgst -sha256 -verify "$pub_pem" -signature "$sig_bin" "$data_file" >/dev/null 2>&1; then
        rm -f "$sig_bin"
        return 0
    fi
    rm -f "$sig_bin"
    return 1
}

is_valid_icon_file() {
    local f="$1"
    [ -f "$f" ] || return 1
    local sz
    sz="$(wc -c < "$f" 2>/dev/null || echo 0)"
    [ "$sz" -gt 16 ] && [ "$sz" -le 262144 ] || return 1
    local magic
    magic="$(head -c 4 "$f" | od -An -tx1 | tr -d ' \n')"
    case "$magic" in
        89504e47|52494646|3c737667|3c3f786d) return 0 ;;
        *) return 1 ;;
    esac
}

mirror_repo_icons() {
    local dst="$RUN_DIR/merged-webapps/appstore.hub/http/repo-cache"
    mkdir -p "$dst"
    local d sid f bn
    # Prune only removed source directories
    for d in "$dst"/*; do
        [ -d "$d" ] || continue
        sid="$(basename "$d")"
        if [ ! -d "$CACHE_DIR/icons/$sid" ]; then
            rm -rf "$d" 2>/dev/null || true
        fi
    done
    # Incremental copy: only copy missing or newer icon files
    if [ -d "$CACHE_DIR/icons" ]; then
        for d in "$CACHE_DIR/icons"/*; do
            [ -d "$d" ] || continue
            sid="$(basename "$d")"
            mkdir -p "$dst/$sid"
            for f in "$d"/*; do
                [ -f "$f" ] || continue
                bn="$(basename "$f")"
                if [ ! -f "$dst/$sid/$bn" ] || [ "$f" -nt "$dst/$sid/$bn" ]; then
                    cp -f "$f" "$dst/$sid/$bn" 2>/dev/null || true
                    chmod 644 "$dst/$sid/$bn" 2>/dev/null || true
                fi
            done
        done
    fi
}

plaidbox_client_hdr() {
    local plat="infoz" vmod="3" fwv="unknown"
    if [ -f "$MOCK_PROFILE_FILE" ]; then
        plat="$(jq -r '.platform // "infoz"' "$MOCK_PROFILE_FILE" 2>/dev/null || echo infoz)"
        vmod="$(jq -r '.vehicle_model // "3"' "$MOCK_PROFILE_FILE" 2>/dev/null || echo 3)"
        fwv="$(jq -r '.firmware_version // "unknown"' "$MOCK_PROFILE_FILE" 2>/dev/null || echo unknown)"
    else
        local vp
        vp="$(detect_vehicle_profile 2>/dev/null || true)"
        if [ -n "$vp" ]; then
            plat="$(echo "$vp" | jq -r '.platform // "infoz"' 2>/dev/null || echo infoz)"
            vmod="$(echo "$vp" | jq -r '.vehicle_model // "3"' 2>/dev/null || echo 3)"
            fwv="$(echo "$vp" | jq -r '.firmware_version // "unknown"' 2>/dev/null || echo unknown)"
        fi
    fi
    printf 'X-PlaidBox-Client: PlaidBox/%s; platform=%s; model=%s; fw=%s' "${CUR_VER:-2.10.3}" "$plat" "$vmod" "$fwv"
}

CF_BEST_IP_CACHE="/run/appstore/cf_best_ip"
CF_CURL_OPTS=()
CF_ACTIVE_IP=""

cf_extract_https_host() {
    local url="${1:-}"
    [[ "$url" == https://* ]] || return 1
    local rest="${url#https://}"
    local hostport="${rest%%/*}"
    hostport="${hostport%%\?*}"
    local host="${hostport%%:*}"
    local port=""
    if [[ "$hostport" == *:* ]]; then
        port="${hostport#*:}"
        [ "$port" = "443" ] || return 1
    fi
    host="$(printf '%s' "$host" | tr '[:upper:]' '[:lower:]')"
    [ -n "$host" ] || return 1
    # Reject localhost, IPv4 literals, and IPv6 literals
    if [ "$host" = "localhost" ] || [[ "$host" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || [[ "$host" == *[* ]]; then
        return 1
    fi
    printf '%s' "$host"
}

cf_is_public_ipv4() {
    local ip="${1:-}"
    [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    local a="${BASH_REMATCH[1]}" b="${BASH_REMATCH[2]}" c="${BASH_REMATCH[3]}" d="${BASH_REMATCH[4]}"
    [ "$a" -le 255 ] && [ "$b" -le 255 ] && [ "$c" -le 255 ] && [ "$d" -le 255 ] || return 1
    [ "$a" -eq 0 ] || [ "$a" -eq 10 ] || [ "$a" -eq 127 ] || [ "$a" -ge 224 ] && return 1
    [ "$a" -eq 169 ] && [ "$b" -eq 254 ] && return 1
    [ "$a" -eq 192 ] && [ "$b" -eq 168 ] && return 1
    [ "$a" -eq 198 ] && { [ "$b" -eq 18 ] || [ "$b" -eq 19 ]; } && return 1
    [ "$a" -eq 172 ] && [ "$b" -ge 16 ] && [ "$b" -le 31 ] && return 1
    [ "$a" -eq 100 ] && [ "$b" -ge 64 ] && [ "$b" -le 127 ] && return 1
    return 0
}

cf_official_host() {
    local off_url=""
    if [ -f "$SOURCES_FILE" ]; then
        off_url="$(jq -r '.sources[] | select(.id == "official") | .url // empty' "$SOURCES_FILE" 2>/dev/null | head -n1 || true)"
    fi
    if [ -z "$off_url" ] && [ -n "${PLAIDBOX_SERVER_URL:-}" ]; then
        off_url="$PLAIDBOX_SERVER_URL"
    fi
    [ -n "$off_url" ] || return 1
    cf_extract_https_host "$off_url"
}

cf_invalidate_cache() {
    rm -f "$CF_BEST_IP_CACHE" 2>/dev/null || true
}

cf_select_best_ip() {
    local host="${1:-}" exclude_ip="${2:-}"
    [ -n "$host" ] || return 0
    [ "${PLAIDBOX_NO_CF_PREFER:-0}" != "1" ] || return 0
    if [ -n "${PLAIDBOX_CF_IP:-}" ]; then
        if [ "${PLAIDBOX_CF_IP}" != "$exclude_ip" ] && cf_is_public_ipv4 "$PLAIDBOX_CF_IP"; then
            printf '%s' "$PLAIDBOX_CF_IP"
        fi
        return 0
    fi

    local off_host=""
    off_host="$(cf_official_host 2>/dev/null || true)"
    if [ -z "$off_host" ] || [ "$host" != "$off_host" ]; then
        return 0
    fi

    local now
    now="$(date +%s)"
    if [ -r "$CF_BEST_IP_CACHE" ]; then
        local c_host="" c_ip="" c_ts=0
        IFS='|' read -r c_host c_ip c_ts < "$CF_BEST_IP_CACHE" 2>/dev/null || true
        if [ "$c_host" = "$host" ] && [ -n "$c_ip" ] && [ "$c_ip" != "$exclude_ip" ] && [[ "$c_ts" =~ ^[0-9]+$ ]]; then
            if [ $((now - c_ts)) -lt 600 ]; then
                [ "$c_ip" != "DIRECT" ] && printf '%s' "$c_ip"
                return 0
            fi
        fi
    fi

    mkdir -p "$RUN_DIR" 2>/dev/null || true
    local rdir
    rdir="$(mktemp -d "${RUN_DIR}/cfrace.XXXXXX" 2>/dev/null || mktemp -d /tmp/pbcfrace.XXXXXX)"

    local -a cands=()
    if [ "$exclude_ip" != "DIRECT" ]; then
        cands+=("DIRECT")
    fi

    # Optional dynamic CF preferred domains (strictly filtered for public IPv4)
    if command -v getent >/dev/null 2>&1; then
        local dom dip added
        for dom in cf.090227.xyz cloudflare.182682.xyz freeyx.cloudflare88.eu.org; do
            added=0
            while read -r dip _; do
                if cf_is_public_ipv4 "$dip" && [ "$dip" != "$exclude_ip" ]; then
                    local dup=0 ex
                    for ex in "${cands[@]}"; do [ "$ex" = "$dip" ] && dup=1 && break; done
                    if [ "$dup" -eq 0 ]; then
                        cands+=("$dip")
                        added=$((added + 1))
                        [ "$added" -ge 2 ] && break
                    fi
                fi
            done < <(timeout 1.5 getent ahostsv4 "$dom" 2>/dev/null || true)
        done
    fi

    # Empirically verified multi-subnet Cloudflare Anycast pool (HTTP 200 on Tunnel /health)
    local ip dup ex
    for ip in 172.64.32.1 104.21.80.1 172.67.160.1 188.114.97.3 162.159.135.42 104.18.16.1 104.19.144.1 104.21.32.1 172.64.80.1 188.114.96.3; do
        [ "$ip" = "$exclude_ip" ] && continue
        dup=0
        for ex in "${cands[@]}"; do [ "$ex" = "$ip" ] && dup=1 && break; done
        [ "$dup" -eq 0 ] && cands+=("$ip")
    done

    local -a pids=()
    local idx=0 cand
    for cand in "${cands[@]}"; do
        idx=$((idx + 1))
        (
            exec </dev/null 7>&- 8>&- 9>&- 2>/dev/null || true
            local bfile="$rdir/body.$idx" meta="" code="" ttot=""
            if [ "$cand" = "DIRECT" ]; then
                meta="$(curl -4 -fsS --connect-timeout 2 --max-time 3 -o "$bfile" -w '%{http_code}|%{time_total}' "https://${host}/health" 2>/dev/null || true)"
            else
                meta="$(curl -4 -fsS --connect-timeout 2 --max-time 3 --resolve "${host}:443:${cand}" -o "$bfile" -w '%{http_code}|%{time_total}' "https://${host}/health" 2>/dev/null || true)"
            fi
            code="${meta%%|*}"
            ttot="${meta#*|}"
            if [ "$code" = "200" ] && grep -q '"plaidbox-server"' "$bfile" 2>/dev/null; then
                local ms
                ms="$(awk -v t="$ttot" 'BEGIN{printf "%06d", int(t*1000+0.5)}' 2>/dev/null || echo 009999)"
                printf '%s|%s\n' "$ms" "$cand" > "$rdir/ok.$idx"
            fi
        ) &
        pids+=("$!")
    done

    local tick=0 ok_cnt=0 alive=0 p
    while [ "$tick" -lt 20 ]; do
        sleep 0.15
        tick=$((tick + 1))
        ok_cnt=0
        for _ in "$rdir"/ok.*; do
            [ -f "$_" ] && ok_cnt=$((ok_cnt + 1))
        done
        alive=0
        for p in "${pids[@]}"; do
            if kill -0 "$p" 2>/dev/null; then alive=$((alive + 1)); fi
        done
        if [ "$alive" -eq 0 ]; then break; fi
        if [ "$tick" -ge 4 ] && [ "$ok_cnt" -ge 3 ]; then break; fi
    done

    for p in "${pids[@]}"; do
        kill "$p" 2>/dev/null || true
    done
    for p in "${pids[@]}"; do
        wait "$p" 2>/dev/null || true
    done

    local best_line="" winner=""
    best_line="$(cat "$rdir"/ok.* 2>/dev/null | sort -n | head -n1 || true)"
    rm -rf "$rdir" 2>/dev/null || true
    if [ -n "$best_line" ]; then
        winner="${best_line#*|}"
        printf '%s|%s|%s\n' "$host" "$winner" "$(date +%s)" > "${CF_BEST_IP_CACHE}.tmp.$$" 2>/dev/null \
            && mv -f "${CF_BEST_IP_CACHE}.tmp.$$" "$CF_BEST_IP_CACHE" 2>/dev/null || true
        [ "$winner" != "DIRECT" ] && printf '%s' "$winner"
    fi
}

cf_prepare_curl_opts() {
    local url="${1:-}" exclude_ip="${2:-}"
    CF_CURL_OPTS=()
    CF_ACTIVE_IP=""
    local host=""
    host="$(cf_extract_https_host "$url" 2>/dev/null || true)"
    [ -n "$host" ] || return 0
    local best=""
    best="$(cf_select_best_ip "$host" "$exclude_ip" 2>/dev/null || true)"
    if [ -n "$best" ] && cf_is_public_ipv4 "$best"; then
        CF_ACTIVE_IP="$best"
        CF_CURL_OPTS=("--resolve" "${host}:443:${best}")
    fi
}

fetch_url_to_file() {
    local url="$1" dst="$2" max_sz="${3:-5242880}" hdr_override="${4:-}"
    if [[ "$url" == file://* ]]; then
        local fp="${url#file://}"
        [ -f "$fp" ] || return 1
        cp -f "$fp" "$dst"
        return 0
    fi
    local chdr="$hdr_override"
    if [ -z "$chdr" ]; then chdr="$(plaidbox_client_hdr)"; fi
    cf_prepare_curl_opts "$url"
    local rc=0
    if curl -fsSL --http1.1 --connect-timeout 8 --max-time 45 --retry 1 --retry-delay 1 --max-filesize "$max_sz" \
        ${CF_CURL_OPTS[@]+"${CF_CURL_OPTS[@]}"} -H "$chdr" -o "$dst" "$url" 2>/dev/null; then
        return 0
    else
        rc=$?
    fi
    # Retry once with a fresh preferred CF node (supports -C - resume for partial > 4KB archives)
    local failed_ip="$CF_ACTIVE_IP"
    cf_invalidate_cache
    cf_prepare_curl_opts "$url" "$failed_ip"
    local -a resume_opt=()
    if [ -s "$dst" ]; then
        local dsz
        dsz="$(wc -c < "$dst" 2>/dev/null | tr -d ' \r\n' || echo 0)"
        if [ "${dsz:-0}" -gt 4096 ] && [ "$rc" -ne 33 ]; then
            resume_opt=("-C" "-")
        else
            rm -f "$dst" 2>/dev/null || true
        fi
    fi
    if curl -fsSL --http1.1 --connect-timeout 10 --max-time 60 --max-filesize "$max_sz" \
        ${CF_CURL_OPTS[@]+"${CF_CURL_OPTS[@]}"} ${resume_opt[@]+"${resume_opt[@]}"} -H "$chdr" -o "$dst" "$url" 2>/dev/null; then
        return 0
    else
        rc=$?
    fi
    if [ "$rc" -eq 33 ]; then
        rm -f "$dst" 2>/dev/null || true
        curl -fsSL --http1.1 --connect-timeout 10 --max-time 60 --max-filesize "$max_sz" \
            ${CF_CURL_OPTS[@]+"${CF_CURL_OPTS[@]}"} -H "$chdr" -o "$dst" "$url" 2>/dev/null && return 0
    fi
    return 1
}

# Fast bounded fetch for repo index/signature probes (<= 25s total, never exceeds daemon timeout)
fetch_index_fast() {
    local url="$1" dst="$2" max_sz="${3:-5242880}" hdr_override="${4:-}"
    if [[ "$url" == file://* ]]; then
        local fp="${url#file://}"
        [ -f "$fp" ] || return 1
        cp -f "$fp" "$dst"
        return 0
    fi
    local chdr="$hdr_override"
    if [ -z "$chdr" ]; then chdr="$(plaidbox_client_hdr)"; fi
    cf_prepare_curl_opts "$url"
    if curl -fsSL --http1.1 --connect-timeout 5 --max-time 12 --max-filesize "$max_sz" \
        ${CF_CURL_OPTS[@]+"${CF_CURL_OPTS[@]}"} -H "$chdr" -o "$dst" "$url" 2>/dev/null; then
        return 0
    fi
    local failed_ip="$CF_ACTIVE_IP"
    if [ -n "$failed_ip" ]; then
        cf_invalidate_cache
        cf_prepare_curl_opts "$url" "$failed_ip"
        rm -f "$dst" 2>/dev/null || true
        if curl -fsSL --http1.1 --connect-timeout 5 --max-time 12 --max-filesize "$max_sz" \
            ${CF_CURL_OPTS[@]+"${CF_CURL_OPTS[@]}"} -H "$chdr" -o "$dst" "$url" 2>/dev/null; then
            return 0
        fi
    fi
    rm -f "$dst" 2>/dev/null || true
    return 1
}

# Ultra-fast non-blocking fetch for optional cosmetic app icons (single 8s cap, never stalls source sync)
fetch_icon_fast() {
    local url="$1" dst="$2" max_sz="${3:-262144}" hdr_override="${4:-}"
    if [[ "$url" == file://* ]]; then
        local fp="${url#file://}"
        [ -f "$fp" ] || return 1
        cp -f "$fp" "$dst"
        return 0
    fi
    local chdr="$hdr_override"
    if [ -z "$chdr" ]; then chdr="$(plaidbox_client_hdr)"; fi
    cf_prepare_curl_opts "$url"
    curl -fsSL --http1.1 --connect-timeout 4 --max-time 8 --max-filesize "$max_sz" \
        ${CF_CURL_OPTS[@]+"${CF_CURL_OPTS[@]}"} -H "$chdr" -o "$dst" "$url" 2>/dev/null && return 0
    rm -f "$dst" 2>/dev/null || true
    return 1
}

emit_source_patch() {
    local patch_out="$1" sid="$2" ok_b="$3" ts="$4" st="$5" tr="${6:-}" fp="${7:-}" sm="${8:-}" rn="${9:-}"
    if [ -n "$patch_out" ]; then
        jq -n --arg id "$sid" --argjson ok "$ok_b" --arg ts "$ts" --arg st "$st" \
              --arg tr "$tr" --arg fp "$fp" --arg sm "$sm" --arg rn "$rn" \
            '{id:$id, ok:$ok, last_sync:$ts, last_status:$st, trust_level:$tr, pinned_pubkey_sha256:$fp, sync_mode:$sm, name_remote:$rn}' > "$patch_out"
    else
        local tmp="${SOURCES_FILE}.tmp.$$"
        jq --arg id "$sid" --arg ts "$ts" --arg st "$st" --arg tr "$tr" --arg fp "$fp" --arg sm "$sm" --arg rn "$rn" '
            .sources |= map(if .id == $id then . + {
                last_status: $st
            } + (if $ts != "" then {last_sync:$ts} else {} end) + (if $tr != "" then {trust_level:$tr} else {} end)
              + (if $fp != "" then {pinned_pubkey_sha256:$fp} else {} end)
              + (if $sm != "" then {sync_mode:$sm} else {} end)
              + (if (.name == "" or .name == .id) and ($rn != "") then {name:$rn} else {} end)
            else . end)
        ' "$SOURCES_FILE" > "$tmp" && mv -f "$tmp" "$SOURCES_FILE"
    fi
}

sync_one_source() {
    local sid="$1"
    local patch_out="${2:-}"
    local prefetch_dir="${3:-}"
    local src_json
    src_json="$(jq -c --arg id "$sid" '.sources[] | select(.id == $id)' "$SOURCES_FILE")"
    [ -n "$src_json" ] || return 1

    local url trust pinned enabled
    url="$(echo "$src_json" | jq -r '.url')"
    trust="$(echo "$src_json" | jq -r '.trust_level')"
    pinned="$(echo "$src_json" | jq -r '.pinned_pubkey_sha256 // ""')"
    enabled="$(echo "$src_json" | jq -r '.enabled')"
    [ "$enabled" = "true" ] || return 0

    local client_hdr
    client_hdr="$(plaidbox_client_hdr)"

    local tmpd
    tmpd="$(mktemp -d /run/appstore/sync.XXXXXX)"
    local idx_tmp="$tmpd/index.json"
    local sig_tmp="$tmpd/index.json.sig"
    local pub_tmp="$tmpd/pub.pem"
    local hdr_tmp="$tmpd/hdr.txt"
    local cached_idx="$CACHE_DIR/repos/$sid/index.json"
    local cached_etag="$CACHE_DIR/repos/$sid/index.etag"
    local sync_mode="remote"
    local got_idx=0
    local now_ts
    now_ts="$(date -Iseconds)"

    # Reuse already-fetched index/sig from cmd_source_add to avoid double network fetch
    if [ -n "$prefetch_dir" ] && [ -s "$prefetch_dir/index.json" ]; then
        cp -f "$prefetch_dir/index.json" "$idx_tmp"
        if [ -s "$prefetch_dir/index.json.sig" ]; then
            cp -f "$prefetch_dir/index.json.sig" "$sig_tmp"
        fi
        got_idx=1
    fi

    # Fast path: Conditional HTTP 304 Not Modified via ETag when cached index & etag exist
    if [ "$got_idx" -ne 1 ] && [[ "$url" == http://* || "$url" == https://* ]] && [ -s "$cached_idx" ] && [ -s "$cached_etag" ]; then
        local cur_etag hcode
        cur_etag="$(cat "$cached_etag" 2>/dev/null | tr -d '\r\n' || true)"
        if [ -n "$cur_etag" ]; then
            cf_prepare_curl_opts "$url"
            hcode="$(curl -sSL --http1.1 --connect-timeout 6 --max-time 15 --max-filesize 5242880 \
                ${CF_CURL_OPTS[@]+"${CF_CURL_OPTS[@]}"} -H "$client_hdr" -H "If-None-Match: $cur_etag" \
                -D "$hdr_tmp" -w '%{http_code}' -o "$idx_tmp" "$url" 2>/dev/null || echo 000)"
            if [ "$hcode" = "304" ]; then
                # Check if any icon is missing; only fetch missing icons with bounded 8s timeout
                local miss_rows aid iurl
                miss_rows="$(jq -r '.packages | unique_by(.app_id)[] | "\(.app_id)|\(.icon_url // "")"' "$cached_idx" 2>/dev/null || true)"
                mkdir -p "$CACHE_DIR/icons/$sid"
                while IFS='|' read -r aid iurl; do
                    [ -n "$aid" ] && [ -n "$iurl" ] || continue
                    valid_id "$aid" || continue
                    if ! is_valid_icon_file "$CACHE_DIR/icons/$sid/${aid}.png"; then
                        local itmp="$tmpd/icon_${aid}"
                        if fetch_icon_fast "$iurl" "$itmp" 262144 "$client_hdr" && is_valid_icon_file "$itmp"; then
                            local idst="$CACHE_DIR/icons/$sid/${aid}.png"
                            cp -f "$itmp" "$CACHE_DIR/icons/$sid/.${aid}.png.tmp.${BASHPID:-$$}" && mv -f "$CACHE_DIR/icons/$sid/.${aid}.png.tmp.${BASHPID:-$$}" "$idst"
                        fi
                    fi
                done <<< "$miss_rows"
                rm -rf "$tmpd"
                local st304="ok (未签名源 · 304 极速同步)"
                if [ "$sid" = "official" ] || [ "$trust" = "official" ]; then
                    st304="ok (官方 ECDSA 已验签 · 304 极速同步)"
                elif [ "$trust" = "signed" ]; then
                    st304="ok (TOFU 公钥已验签 · 304 极速同步)"
                fi
                emit_source_patch "$patch_out" "$sid" "true" "$now_ts" "$st304" "" "" "remote" ""
                if [ -z "$patch_out" ]; then mirror_repo_icons; fi
                return 0
            elif [ "$hcode" = "200" ] && [ -s "$idx_tmp" ]; then
                got_idx=1
                fetch_index_fast "${url}.sig" "$sig_tmp" 4096 "$client_hdr" || true
            fi
        fi
    fi

    # Cold/fallback fetch: reuse a single TLS connection for index.json + index.json.sig (with CF preferred IP)
    if [ "$got_idx" -ne 1 ]; then
        if [[ "$url" == http://* || "$url" == https://* ]]; then
            cf_prepare_curl_opts "$url"
            local c_rc=0 sync_try=0
            for sync_try in 1 2; do
                c_rc=0
                curl -fsSL --http1.1 --connect-timeout 6 --max-time 18 --max-filesize 5242880 \
                    ${CF_CURL_OPTS[@]+"${CF_CURL_OPTS[@]}"} -H "$client_hdr" -D "$hdr_tmp" -o "$idx_tmp" "$url" \
                    --next -sSL --http1.1 --connect-timeout 6 --max-time 12 --max-filesize 4096 \
                    ${CF_CURL_OPTS[@]+"${CF_CURL_OPTS[@]}"} -H "$client_hdr" -o "$sig_tmp" "${url}.sig" 2>/dev/null || c_rc=$?
                if [ -s "$idx_tmp" ] && jq -e '.schema == "tesla-appstore-index/v2"' "$idx_tmp" >/dev/null 2>&1; then
                    got_idx=1
                    break
                fi
                if [ "$sync_try" -eq 1 ]; then
                    local failed_ip="$CF_ACTIVE_IP"
                    cf_invalidate_cache
                    cf_prepare_curl_opts "$url" "$failed_ip"
                fi
            done
        elif [ "$url" != "builtin://official" ] && fetch_url_to_file "$url" "$idx_tmp" 5242880 "$client_hdr"; then
            got_idx=1
            fetch_url_to_file "${url}.sig" "$sig_tmp" 4096 "$client_hdr" || true
        fi
    fi

    if [ "$got_idx" -ne 1 ]; then
        if [ -s "$cached_idx" ]; then
            rm -rf "$tmpd"
            emit_source_patch "$patch_out" "$sid" "true" "" "ok (使用已缓存源 · 远端暂不可达)" "" "" "" ""
            return 0
        elif [ "$sid" = "official" ] && [ -f "$REL_DIR/builtin/official-index.json" ]; then
            cp -f "$REL_DIR/builtin/official-index.json" "$idx_tmp"
            if [ -f "$REL_DIR/builtin/official-index.json.sig" ]; then cp -f "$REL_DIR/builtin/official-index.json.sig" "$sig_tmp"; fi
            sync_mode="builtin-offline"
            got_idx=1
        elif [ -f "$STORE_DIR/local-repos/$sid/index.json" ]; then
            cp -f "$STORE_DIR/local-repos/$sid/index.json" "$idx_tmp"
            if [ -f "$STORE_DIR/local-repos/$sid/index.json.sig" ]; then cp -f "$STORE_DIR/local-repos/$sid/index.json.sig" "$sig_tmp"; fi
            sync_mode="local-fallback"
            got_idx=1
        fi
    fi

    if [ "$got_idx" -ne 1 ]; then
        rm -rf "$tmpd"
        emit_source_patch "$patch_out" "$sid" "false" "$now_ts" "error: 网络不可达或地址无效" "" "" "" ""
        return 1
    fi

    if ! jq -e '.schema == "tesla-appstore-index/v2" and (.packages | type == "array")' "$idx_tmp" >/dev/null 2>&1; then
        rm -rf "$tmpd"
        emit_source_patch "$patch_out" "$sid" "false" "$now_ts" "error: index.json 格式不符合 v2 规范" "" "" "" ""
        return 1
    fi

    local new_trust="$trust"
    local new_pinned="$pinned"
    local status_msg="ok"
    local repo_name_remote
    repo_name_remote="$(jq -r '.repo.name // ""' "$idx_tmp")"

    if [ "$sid" = "official" ] || [ "$trust" = "official" ]; then
        if [ ! -f "$sig_tmp" ] || ! verify_ecdsa_sig "$KEYS_DIR/official.pub" "$idx_tmp" "$sig_tmp"; then
            rm -rf "$tmpd"
            emit_source_patch "$patch_out" "$sid" "false" "$now_ts" "REJECTED: 官方源 ECDSA 签名校验失败" "" "" "" ""
            return 1
        fi
        new_trust="official"
        new_pinned="$(official_pubkey_fp)"
        if [ "$sync_mode" = "builtin-offline" ]; then
            status_msg="ok (离线内置验签源)"
        else
            status_msg="ok (官方 ECDSA 已验签)"
        fi
    else
        local pub_pem
        pub_pem="$(jq -r '.repo.pubkey_ecdsa_p256_pem // ""' "$idx_tmp")"
        if [ -n "$pub_pem" ] && [ -f "$sig_tmp" ]; then
            printf '%s\n' "$pub_pem" > "$pub_tmp"
            local fp
            fp="$(openssl pkey -pubin -in "$pub_tmp" -outform DER 2>/dev/null | sha256sum | awk '{print $1}' || true)"
            if [ -z "$fp" ]; then
                rm -rf "$tmpd"
                return 1
            fi
            if [ -n "$pinned" ] && [ "$pinned" != "$fp" ]; then
                rm -rf "$tmpd"
                emit_source_patch "$patch_out" "$sid" "false" "$now_ts" "REJECTED: 公钥指纹变更告警(疑似劫持)" "" "" "" ""
                return 1
            fi
            if ! verify_ecdsa_sig "$pub_tmp" "$idx_tmp" "$sig_tmp"; then
                rm -rf "$tmpd"
                emit_source_patch "$patch_out" "$sid" "false" "$now_ts" "REJECTED: 第三方源 ECDSA 签名无效" "" "" "" ""
                return 1
            fi
            new_trust="signed"
            new_pinned="$fp"
            status_msg="ok (TOFU 公钥已验签)"
        else
            if [ -n "$pinned" ]; then
                rm -rf "$tmpd"
                emit_source_patch "$patch_out" "$sid" "false" "$now_ts" "REJECTED: 已钉扎签名源降级为无签名" "" "" "" ""
                return 1
            fi
            new_trust="unverified"
            status_msg="ok (未签名源 · 默认L1)"
        fi
    fi

    mkdir -p "$CACHE_DIR/repos/$sid" "$CACHE_DIR/icons/$sid"
    cp -f "$idx_tmp" "${cached_idx}.tmp.${BASHPID:-$$}" && mv -f "${cached_idx}.tmp.${BASHPID:-$$}" "$cached_idx"
    if [ -s "$sig_tmp" ]; then
        cp -f "$sig_tmp" "$CACHE_DIR/repos/$sid/index.json.sig.tmp.${BASHPID:-$$}" && mv -f "$CACHE_DIR/repos/$sid/index.json.sig.tmp.${BASHPID:-$$}" "$CACHE_DIR/repos/$sid/index.json.sig"
    fi
    if [ "$sync_mode" = "remote" ] && [ -s "$hdr_tmp" ]; then
        local new_etag
        new_etag="$(awk 'tolower($1)=="etag:" {sub(/^[^:]+:[ \t]*/,""); sub(/[\r\n]+$/,""); print; exit}' "$hdr_tmp" 2>/dev/null || true)"
        if [ -n "$new_etag" ]; then
            printf '%s\n' "$new_etag" > "${cached_etag}.tmp.${BASHPID:-$$}" && mv -f "${cached_etag}.tmp.${BASHPID:-$$}" "$cached_etag"
        fi
    else
        rm -f "$cached_etag"
    fi

    # Cache sanitized icons (deduplicated per app_id; fetch missing remote icons in parallel)
    local icon_rows ipids=()
    icon_rows="$(jq -r '.packages | unique_by(.app_id)[] | "\(.app_id)|\(.icon_url // "")"' "$idx_tmp")"
    while IFS='|' read -r aid iurl; do
        [ -n "$aid" ] || continue
        valid_id "$aid" || continue
        local idst="$CACHE_DIR/icons/$sid/${aid}.png"
        if [ "$sync_mode" = "builtin-offline" ] && [ -f "$REL_DIR/builtin/icons/${aid}.png" ]; then
            cp -f "$REL_DIR/builtin/icons/${aid}.png" "$CACHE_DIR/icons/$sid/.${aid}.png.tmp.${BASHPID:-$$}" && mv -f "$CACHE_DIR/icons/$sid/.${aid}.png.tmp.${BASHPID:-$$}" "$idst"
        elif [ "$sync_mode" = "local-fallback" ] && [ -f "$STORE_DIR/local-repos/$sid/icons/${aid}.png" ]; then
            cp -f "$STORE_DIR/local-repos/$sid/icons/${aid}.png" "$CACHE_DIR/icons/$sid/.${aid}.png.tmp.${BASHPID:-$$}" && mv -f "$CACHE_DIR/icons/$sid/.${aid}.png.tmp.${BASHPID:-$$}" "$idst"
        elif [ -n "$iurl" ] && ! is_valid_icon_file "$idst"; then
            (
                local itmp="$tmpd/icon_${aid}"
                if fetch_icon_fast "$iurl" "$itmp" 262144 "$client_hdr" && is_valid_icon_file "$itmp"; then
                    cp -f "$itmp" "$CACHE_DIR/icons/$sid/.${aid}.png.tmp.${BASHPID:-$$}" && mv -f "$CACHE_DIR/icons/$sid/.${aid}.png.tmp.${BASHPID:-$$}" "$idst"
                fi
            ) &
            ipids+=("$!")
            if [ "${#ipids[@]}" -ge 4 ]; then
                wait "${ipids[0]}" 2>/dev/null || true
                ipids=("${ipids[@]:1}")
            fi
        fi
    done <<< "$icon_rows"
    local p
    if [ "${#ipids[@]}" -gt 0 ]; then
        for p in "${ipids[@]}"; do
            [ -n "$p" ] && wait "$p" 2>/dev/null || true
        done
    fi

    rm -rf "$tmpd"
    emit_source_patch "$patch_out" "$sid" "true" "$now_ts" "$status_msg" "$new_trust" "$new_pinned" "$sync_mode" "$repo_name_remote"
    if [ -z "$patch_out" ]; then mirror_repo_icons; fi
    return 0
}

sync_ui_prefs_to_run() {
    mkdir -p "$RUN_DIR"
    cp -f "$UI_PREFS_FILE" "${RUN_UI_PREFS}.tmp.$$"
    chmod 644 "${RUN_UI_PREFS}.tmp.$$"
    mv -f "${RUN_UI_PREFS}.tmp.$$" "$RUN_UI_PREFS"
}

get_ui_theme_json() {
    local prefs='{"theme_mode":"auto","language":"auto","resolved_language":"zh-CN","privacy_hide_all_capsules":false,"hide_switch_center":false,"hidden_capsules":[],"error_report_enabled":false,"auto_self_update":true}'
    if [ -f "$UI_PREFS_FILE" ]; then prefs="$(cat "$UI_PREFS_FILE" 2>/dev/null || echo "$prefs")"; fi
    local vtheme='{"vehicle_theme":"day","is_day":true,"luma":223,"bg_hex":"#dfe0df","source":"default"}'
    if [ -f "$RUN_UI_THEME" ]; then vtheme="$(cat "$RUN_UI_THEME" 2>/dev/null || echo "$vtheme")"; fi
    jq -nc --argjson p "$prefs" --argjson v "$vtheme" '
        ($p.theme_mode // "auto") as $mode |
        ($p.language // "auto") as $lang |
        ($p.resolved_language // (if (($lang | ascii_downcase) | startswith("zh")) then "zh-CN" elif $lang == "auto" then "zh-CN" else "en" end)) as $rlang |
        ($v.vehicle_theme // (if ($v.is_day == false) then "night" else "day" end)) as $vt |
        (if $mode == "day" then true elif $mode == "night" then false else ($vt != "night") end) as $eff_day |
        {
            mode: $mode,
            language: $lang,
            resolved_language: $rlang,
            vehicle_theme: $vt,
            effective_theme: (if $eff_day then "day" else "night" end),
            is_day: $eff_day,
            luma: ($v.luma // 223),
            bg_hex: ($v.bg_hex // "#dfe0df"),
            privacy_hide_all_capsules: ($p.privacy_hide_all_capsules == true),
            hide_switch_center: ($p.hide_switch_center == true),
            hidden_capsules: ($p.hidden_capsules // []),
            error_report_enabled: ($p.error_report_enabled == true),
            auto_self_update: (if $p.auto_self_update == false then false else true end)
        }
    '
}

generate_bridge_js() {
    local app_id="$1" dst_js="$2"
    local meta level perms token
    meta="$(jq -c --arg id "$app_id" '.[$id] // {}' "$INSTALLED_FILE")"
    level="$(echo "$meta" | jq -r '.permission_level // "L1"')"
    perms="$(echo "$meta" | jq -c '.permissions // []')"
    token="$(echo "$meta" | jq -r '.bridge_token // ""')"
    if [ "$level" = "L1" ]; then
        token=""
    fi

    cat > "$dst_js" <<EOF
/* Auto-generated by PlaidBox (Tesla INFOZ AppStore v2.6) Zero-Patch Bridge */
(function(){
  const APP_ID = $(jq -Rn --arg s "$app_id" '$s');
  const LEVEL = $(jq -Rn --arg s "$level" '$s');
  const PERMS = ${perms};
  const TOKEN = $(jq -Rn --arg s "$token" '$s');
  const BASE = 'http://127.0.0.1:49509/api/v2/bridge';
  async function post(action, payload) {
    const r = await fetch(BASE + '/' + action, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(Object.assign({ app_id: APP_ID, token: TOKEN }, payload || {}))
    });
    const txt = await r.text();
    try { return JSON.parse(txt); } catch (e) { return { ok: false, status: r.status, raw: txt }; }
  }
  window.TeslaAppStoreBridge = {
    appId: APP_ID,
    permissionLevel: LEVEL,
    permissions: PERMS,
    hasToken: Boolean(TOKEN),
    getSystemInfo: () => post('info', {}),
    getVehicleProfile: () => post('profile', {}),
    getTheme: () => post('theme', {}),
    setStatusBar: (st) => post('statusbar', st || {}),
    clearStatusBar: () => post('statusbar', { mode: 'clear' }),
    readDataValues: (keys) => post('dv', { keys: keys || ['VAPI_gear', 'GUI_locale', 'VAPI_countryCode'] }),
    listFiles: (path) => post('fs-list', { path: path || '/opt/games/usr' }),
    execHost: (cmd, helperArgs) => post('exec', helperArgs !== undefined ? { helper_args: helperArgs } : { cmd: cmd })
  };
})();
EOF
}

detect_tesla_webapp_http_port() {
    local sv_dir="${PLAIDBOX_TEST_SV_DIR:-/etc/sv}"
    local port="" f=""
    for f in "$sv_dir/chromium-webapp-http/run" "$sv_dir/chromium1-webapp-http/run"; do
        if [ -r "$f" ]; then
            port="$(sed -nE 's/^[[:space:]]*LISTENING_PORT=["'\'']?([0-9]+).*/\1/p' "$f" 2>/dev/null | head -n1 || true)"
            if [[ "$port" =~ ^[0-9]+$ ]] && [ "$port" -gt 1024 ] && [ "$port" -lt 65535 ]; then
                printf '%s' "$port"
                return 0
            fi
        fi
    done
    if [ -r "$sv_dir/chromium/run" ]; then
        port="$(sed -nE 's/.*CHROMIUM_CONFIG_STARTING_URL="http:\/\/(localhost|127\.0\.0\.1):([0-9]+).*/\2/p' "$sv_dir/chromium/run" 2>/dev/null | head -n1 || true)"
        if [[ "$port" =~ ^[0-9]+$ ]] && [ "$port" -gt 1024 ] && [ "$port" -lt 65535 ]; then
            printf '%s' "$port"
            return 0
        fi
    fi
    printf '49508'
}

adapt_webapp_for_firmware() {
    local dst="$1" bn="$2"
    local lport
    lport="$(detect_tesla_webapp_http_port)"

    if [ -f "$dst/config" ]; then
        sed -i -E \
            -e "s#^export CHROMIUM_CONFIG_LOCAL_HTTP_DIRECTORY=.*#export CHROMIUM_CONFIG_LOCAL_HTTP_DIRECTORY=\"/usr/tesla/UI/assets/web-apps/${bn}/http\"#g" \
            -e "s#http://(127\.0\.0\.1|localhost):(49508|29941)/index\.html#http://127.0.0.1:${lport}/#g" \
            -e "s#http://(127\.0\.0\.1|localhost):(49508|29941)#http://127.0.0.1:${lport}#g" \
            "$dst/config"
    fi

    if [ -f "$dst/webapp.json" ]; then
        local wtmp="${dst}/webapp.json.tmp.$$"
        local has_icon="false"
        [ -f "$dst/icon.png" ] && has_icon="true"
        if jq --arg id "$bn" --arg port "$lport" --argjson has_icon "$has_icon" '
            (if (.[$id] | type) == "object" then .
             elif (type == "object" and (.url != null or .title != null)) then { ($id): . }
             else . end)
            | if (.[$id] | type) == "object" then
                .[$id] |= (
                    (if (.url | type) == "string" then
                        .url |= (
                            split("http://127.0.0.1:49508/index.html") | join("http://127.0.0.1:" + $port + "/")
                            | split("http://localhost:49508/index.html") | join("http://127.0.0.1:" + $port + "/")
                            | split("http://127.0.0.1:29941/index.html") | join("http://127.0.0.1:" + $port + "/")
                            | split("http://localhost:29941/index.html") | join("http://127.0.0.1:" + $port + "/")
                            | split("http://127.0.0.1:49508") | join("http://127.0.0.1:" + $port)
                            | split("http://localhost:49508") | join("http://127.0.0.1:" + $port)
                            | split("http://127.0.0.1:29941") | join("http://127.0.0.1:" + $port)
                            | split("http://localhost:29941") | join("http://127.0.0.1:" + $port)
                        )
                    else . end)
                    | (if .showInLauncher == null then .showInLauncher = true else . end)
                    | (if (.appIconIsVisibleExpression // "") == "" then .appIconIsVisibleExpression = "{true}" else . end)
                    | (if ($has_icon and ((.iconImage // "") == "")) then .iconImage = "./icon.png" else . end)
                    | .platforms = (((.platforms // ["ice", "infoz"]) + ["ice", "infoz", "krk2e"]) | unique)
                    | .allowedUrls = (((.allowedUrls // []) + [
                        ("^http[s]*://localhost:" + $port + "/.*"),
                        ("^http[s]*://127\\.0\\.0\\.1:" + $port + "/.*"),
                        "^http[s]*://localhost(:[0-9]+)?/.*",
                        "^http[s]*://127\\.0\\.0\\.1(:[0-9]+)?/.*",
                        "^http[s]*://localhost:49508/.*",
                        "^http[s]*://127\\.0\\.0\\.1:49508/.*",
                        "^http[s]*://localhost:29941/.*",
                        "^http[s]*://127\\.0\\.0\\.1:29941/.*"
                    ]) | unique)
                )
            else . end
        ' "$dst/webapp.json" > "$wtmp" 2>/dev/null && [ -s "$wtmp" ]; then
            mv -f "$wtmp" "$dst/webapp.json"
        else
            rm -f "$wtmp" 2>/dev/null || true
        fi
    fi

    # Hot-upgrade already-installed tesla.toolbox helper.sh popup arity on 2026.26+ without forcing app reinstall
    if [ "$bn" = "tesla.toolbox" ]; then
        local hpath
        for hpath in "$STORE_DIR/webapps/tesla.toolbox/backend/helper.sh" "$dst/backend/helper.sh"; do
            if [ -f "$hpath" ] && grep -q 'com.tesla.CenterDisplayDbus.displayMessage' "$hpath" 2>/dev/null && ! grep -q 'string:popup' "$hpath" 2>/dev/null; then
                sed -i 's|dbus-send --system --dest=com.tesla.CenterDisplayDbus --type=method_call \\|dbus-send --system --dest=com.tesla.CenterDisplayDbus --type=method_call --print-reply --reply-timeout=1200 /CenterDisplayDbus com.tesla.CenterDisplayDbus.displayMessage "string:${msg}" "string:${color}" "string:popup" >/dev/null 2>\&1 || dbus-send --system --dest=com.tesla.CenterDisplayDbus --type=method_call \\|' "$hpath" 2>/dev/null || true
            fi
        done
    fi
}

sync_webapps() {
    mkdir -p "$RUN_DIR/merged-webapps" "$RUN_DIR/sandbox-vars"

    # Require a valid, non-self-bound stock/web-apps snapshot before mutating merged-webapps
    if ! is_mounted "$RUN_DIR/stock/web-apps" || [[ "$RUN_DIR/stock/web-apps" -ef "$RUN_DIR/merged-webapps" ]]; then
        echo "[WARN] sync_webapps: stock/web-apps missing or aliases merged-webapps; repairing snapshot" >&2
        snapshot_stock_once || return 1
        if ! is_mounted "$RUN_DIR/stock/web-apps" || [[ "$RUN_DIR/stock/web-apps" -ef "$RUN_DIR/merged-webapps" ]]; then
            echo "[ERROR] sync_webapps: stock/web-apps still invalid/aliased; aborting" >&2
            return 1
        fi
    fi

    if [ -d "$REL_DIR/webapps/appstore.hub" ]; then
        chmod -R u+w "$WEBAPPS_DIR/appstore.hub" 2>/dev/null || true
        rm -rf "$WEBAPPS_DIR/appstore.hub"
        cp -a "$REL_DIR/webapps/appstore.hub" "$WEBAPPS_DIR/appstore.hub"
    fi

    # Incremental copy of stock Tesla web-apps (138 MB): copy each stock app dir only once per boot
    local copied_stock=0
    for d in "$RUN_DIR/stock/web-apps"/*; do
        [ -d "$d" ] || continue
        local sbn
        sbn="$(basename "$d")"
        if [ ! -d "$RUN_DIR/merged-webapps/$sbn" ]; then
            if [ "$copied_stock" -eq 0 ]; then
                install_popup_step "• 正在首次构建原厂应用内存镜像层..." "#94a3b8"
                copied_stock=1
            fi
            cp -a "$d" "$RUN_DIR/merged-webapps/$sbn"
            chmod -R a+rX "$RUN_DIR/merged-webapps/$sbn" 2>/dev/null || true
        fi
    done

    # Remove stale third-party app directories without touching cached stock Tesla web-apps
    for d in "$RUN_DIR/merged-webapps"/*; do
        [ -e "$d" ] || continue
        local mbn
        mbn="$(basename "$d")"
        if [ ! -d "$RUN_DIR/stock/web-apps/$mbn" ]; then
            chmod -R u+w "$d" 2>/dev/null || true
            rm -rf "$d"
        fi
    done

    for d in "$WEBAPPS_DIR"/*; do
        [ -d "$d" ] || continue
        local bn
        bn="$(basename "$d")"
        if [ "$bn" != "appstore.hub" ]; then
            local has_dock
            has_dock="$(jq -r --arg id "$bn" 'if ((.[$id].surfaces // ["dock"]) | index("dock")) != null then "true" else "false" end' "$INSTALLED_FILE" 2>/dev/null || echo "true")"
            if [ "$has_dock" != "true" ] || [ ! -f "$d/webapp.json" ]; then
                continue
            fi
        fi
        chmod -R u+w "$RUN_DIR/merged-webapps/$bn" 2>/dev/null || true
        rm -rf "$RUN_DIR/merged-webapps/$bn"
        cp -a "$d" "$RUN_DIR/merged-webapps/$bn"

        local dst="$RUN_DIR/merged-webapps/$bn"
        chmod -R u+w "$dst" 2>/dev/null || true
        adapt_webapp_for_firmware "$dst" "$bn"

        # Enforce granted permission_level for non-core WebApps
        if [ "$bn" != "appstore.hub" ]; then
            local meta level has_net
            meta="$(jq -c --arg id "$bn" '.[$id] // {}' "$INSTALLED_FILE")"
            level="$(echo "$meta" | jq -r '.permission_level // "L1"')"
            has_net="$(echo "$meta" | jq -r 'if (.permission_level == "L4" or ((.permissions // []) | index("net.internet") != null)) then "yes" else "no" end')"
            if [ "$level" = "L1" ]; then
                has_net="no"
            fi
            if [ -f "$dst/config" ]; then
                if [ "$has_net" = "yes" ]; then
                    sed -i \
                        -e 's|^export CHROMIUM_CONFIG_SANDBOX_PROFILE=.*|export CHROMIUM_CONFIG_SANDBOX_PROFILE="chromium"|g' \
                        -e 's|^export CHROMIUM_CONFIG_HTTP_SANDBOX_PROFILE=.*|export CHROMIUM_CONFIG_HTTP_SANDBOX_PROFILE="chromium-webapp-http"|g' \
                        -e 's|^export CHROMIUM_CONFIG_ADAPTER_SANDBOX_PROFILE=.*|export CHROMIUM_CONFIG_ADAPTER_SANDBOX_PROFILE="chromium-webapp-adapter"|g' \
                        "$dst/config"
                else
                    sed -i \
                        -e 's|^export CHROMIUM_CONFIG_SANDBOX_PROFILE=.*|export CHROMIUM_CONFIG_SANDBOX_PROFILE="chromium-nointernet"|g' \
                        -e 's|^export CHROMIUM_CONFIG_HTTP_SANDBOX_PROFILE=.*|export CHROMIUM_CONFIG_HTTP_SANDBOX_PROFILE="chromium-webapp-http-nointernet"|g' \
                        -e 's|^export CHROMIUM_CONFIG_ADAPTER_SANDBOX_PROFILE=.*|export CHROMIUM_CONFIG_ADAPTER_SANDBOX_PROFILE="chromium-webapp-adapter-nointernet"|g' \
                        "$dst/config"
                fi
            fi
            if [ -d "$dst/http" ]; then
                generate_bridge_js "$bn" "$dst/http/appstore-bridge.js"
            fi
        fi
        chmod -R u+rwX,go+rX "$dst" 2>/dev/null || true
    done

    mirror_repo_icons
    chmod 755 "$RUN_DIR/merged-webapps" 2>/dev/null || true

    local wa_layers
    wa_layers="$(mount_layer_count /usr/tesla/UI/assets/web-apps)"
    if [ "$wa_layers" -gt 1 ] || { [ "$wa_layers" -eq 1 ] && ! [[ /usr/tesla/UI/assets/web-apps -ef "$RUN_DIR/merged-webapps" ]]; }; then
        if ! unmount_all_layers /usr/tesla/UI/assets/web-apps; then
            echo "[ERROR] sync_webapps: failed to peel stacked /usr/tesla/UI/assets/web-apps mounts" >&2
            return 1
        fi
        wa_layers="$(mount_layer_count /usr/tesla/UI/assets/web-apps)"
    fi
    if [ "$wa_layers" -eq 0 ]; then
        mount --bind "$RUN_DIR/merged-webapps" /usr/tesla/UI/assets/web-apps
    fi

    # Require a valid, non-self-bound stock/sandbox-vars snapshot before clearing sandbox-vars
    if ! is_mounted "$RUN_DIR/stock/sandbox-vars" || [[ "$RUN_DIR/stock/sandbox-vars" -ef "$RUN_DIR/sandbox-vars" ]]; then
        echo "[WARN] sync_webapps: stock/sandbox-vars missing or aliases sandbox-vars; repairing snapshot" >&2
        snapshot_stock_once || return 1
        if ! is_mounted "$RUN_DIR/stock/sandbox-vars" || [[ "$RUN_DIR/stock/sandbox-vars" -ef "$RUN_DIR/sandbox-vars" ]]; then
            echo "[ERROR] sync_webapps: stock/sandbox-vars still invalid/aliased; aborting before rm -rf" >&2
            return 1
        fi
    fi

    chmod -R u+w "$RUN_DIR/sandbox-vars" 2>/dev/null || true
    rm -rf "$RUN_DIR/sandbox-vars"/*
    cp -a "$RUN_DIR/stock/sandbox-vars"/. "$RUN_DIR/sandbox-vars/"
    for vf in "$RUN_DIR/sandbox-vars"/chromium*.vars; do
        [ -f "$vf" ] || continue
        if ! grep -q -- "-b${RUN_DIR}/merged-webapps,/usr/tesla/UI/assets/web-apps" "$vf"; then
            chmod u+w "$vf" 2>/dev/null || true
            sed -i "s|-b/usr,/usr|-b/usr,/usr -b${RUN_DIR}/merged-webapps,/usr/tesla/UI/assets/web-apps|g" "$vf"
        fi
    done
    chmod -R a+rX "$RUN_DIR/sandbox-vars"
    local sv_layers
    sv_layers="$(mount_layer_count /etc/sandbox.d/vars)"
    if [ "$sv_layers" -gt 1 ] || { [ "$sv_layers" -eq 1 ] && ! [[ /etc/sandbox.d/vars -ef "$RUN_DIR/sandbox-vars" ]]; }; then
        if ! unmount_all_layers /etc/sandbox.d/vars; then
            echo "[ERROR] sync_webapps: failed to peel stacked /etc/sandbox.d/vars mounts" >&2
            return 1
        fi
        sv_layers="$(mount_layer_count /etc/sandbox.d/vars)"
    fi
    if [ "$sv_layers" -eq 0 ]; then
        mount --bind "$RUN_DIR/sandbox-vars" /etc/sandbox.d/vars
    fi
}

# Fast targeted single-app sync (<0.4s): avoids re-copying all webapps & probing unrelated switches during install/remove
sync_single_webapp() {
    local bn="$1"
    ensure_dirs fast
    snapshot_stock_once
    if ! is_mounted /usr/tesla/UI/assets/web-apps || ! is_mounted /etc/sandbox.d/vars; then
        sync_webapps
        sync_services
        sync_switches
        return 0
    fi

    local src="$WEBAPPS_DIR/$bn"
    local dst="$RUN_DIR/merged-webapps/$bn"
    local has_dock="false"
    if [ "$bn" = "appstore.hub" ]; then
        has_dock="true"
    elif [ -d "$src" ] && [ -f "$src/webapp.json" ]; then
        has_dock="$(jq -r --arg id "$bn" 'if ((.[$id].surfaces // ["dock"]) | index("dock")) != null then "true" else "false" end' "$INSTALLED_FILE" 2>/dev/null || echo "true")"
    fi

    if [ "$has_dock" = "true" ] && [ -d "$src" ]; then
        chmod -R u+w "$dst" 2>/dev/null || true
        rm -rf "$dst"
        cp -a "$src" "$dst"
        chmod -R u+w "$dst" 2>/dev/null || true
        adapt_webapp_for_firmware "$dst" "$bn"
        if [ "$bn" != "appstore.hub" ]; then
            local meta level has_net
            meta="$(jq -c --arg id "$bn" '.[$id] // {}' "$INSTALLED_FILE")"
            level="$(echo "$meta" | jq -r '.permission_level // "L1"')"
            has_net="$(echo "$meta" | jq -r 'if (.permission_level == "L4" or ((.permissions // []) | index("net.internet") != null)) then "yes" else "no" end')"
            if [ "$level" = "L1" ]; then has_net="no"; fi
            if [ -f "$dst/config" ]; then
                if [ "$has_net" = "yes" ]; then
                    sed -i \
                        -e 's|^export CHROMIUM_CONFIG_SANDBOX_PROFILE=.*|export CHROMIUM_CONFIG_SANDBOX_PROFILE="chromium"|g' \
                        -e 's|^export CHROMIUM_CONFIG_HTTP_SANDBOX_PROFILE=.*|export CHROMIUM_CONFIG_HTTP_SANDBOX_PROFILE="chromium-webapp-http"|g' \
                        -e 's|^export CHROMIUM_CONFIG_ADAPTER_SANDBOX_PROFILE=.*|export CHROMIUM_CONFIG_ADAPTER_SANDBOX_PROFILE="chromium-webapp-adapter"|g' \
                        "$dst/config"
                else
                    sed -i \
                        -e 's|^export CHROMIUM_CONFIG_SANDBOX_PROFILE=.*|export CHROMIUM_CONFIG_SANDBOX_PROFILE="chromium-nointernet"|g' \
                        -e 's|^export CHROMIUM_CONFIG_HTTP_SANDBOX_PROFILE=.*|export CHROMIUM_CONFIG_HTTP_SANDBOX_PROFILE="chromium-webapp-http-nointernet"|g' \
                        -e 's|^export CHROMIUM_CONFIG_ADAPTER_SANDBOX_PROFILE=.*|export CHROMIUM_CONFIG_ADAPTER_SANDBOX_PROFILE="chromium-webapp-adapter-nointernet"|g' \
                        "$dst/config"
                fi
            fi
            if [ -d "$dst/http" ]; then
                generate_bridge_js "$bn" "$dst/http/appstore-bridge.js"
            fi
        fi
        chmod -R u+rwX,go+rX "$dst" 2>/dev/null || true
    elif [ ! -d "$RUN_DIR/stock/web-apps/$bn" ]; then
        chmod -R u+w "$dst" 2>/dev/null || true
        rm -rf "$dst"
    fi

    sync_services
    sync_one_switch "$bn"
    start_daemon
    start_statusbar
}

stop_service_one() {
    local app_id="$1" mode="${2:-stop}"
    local app_dir=""
    if [ -d "$WEBAPPS_DIR/$app_id" ]; then app_dir="$WEBAPPS_DIR/$app_id"
    elif [ -d "$SERVICES_DIR/$app_id" ]; then app_dir="$SERVICES_DIR/$app_id"; fi

    # P0-4: Standard plugin lifecycle cleanup hook (on-stop / on-uninstall)
    if [ -n "$app_dir" ] && [ -f "$app_dir/backend/helper.sh" ] && \
       grep -qE "on-stop|on-uninstall" "$app_dir/backend/helper.sh" 2>/dev/null; then
        local hstop="$RUN_DIR/bin/helper-${app_id}.stop.$$"
        mkdir -p "$RUN_DIR/bin"
        cp -f "$app_dir/backend/helper.sh" "$hstop"
        chmod 755 "$hstop"
        { APPSTORE_LOCK_HELD=0 timeout -k 1 8 /bin/bash "$hstop" "on-${mode}" </dev/null >/dev/null 2>&1 6>&- 7>&- 8>&- 9>&-; } 2>/dev/null || true
        rm -f "$hstop"
    fi
    if [ -n "$app_dir" ] && [ -f "$app_dir/service/stop" ]; then
        local sstop="$RUN_DIR/bin/svcstop-${app_id}.$$"
        mkdir -p "$RUN_DIR/bin"
        cp -f "$app_dir/service/stop" "$sstop"
        chmod 755 "$sstop"
        { APPSTORE_LOCK_HELD=0 timeout -k 1 8 /bin/bash "$sstop" "$mode" </dev/null >/dev/null 2>&1 6>&- 7>&- 8>&- 9>&-; } 2>/dev/null || true
        rm -f "$sstop"
    fi

    local pfile="$RUN_DIR/services/$app_id/service.pid"
    if [ -f "$pfile" ]; then
        local pid
        pid="$(cat "$pfile" 2>/dev/null || true)"
        if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
            # Reap entire process group (launched with setsid) + direct children
            kill -TERM -- "-$pid" 2>/dev/null || true
            pkill -TERM -P "$pid" 2>/dev/null || true
            kill "$pid" 2>/dev/null || true
            sleep 0.25
            kill -KILL -- "-$pid" 2>/dev/null || true
            pkill -KILL -P "$pid" 2>/dev/null || true
            kill -9 "$pid" 2>/dev/null || true
        fi
        rm -f "$pfile"
    fi
    rm -f "$RUN_DIR/services/$app_id/.active" 2>/dev/null || true
}

stop_all_services() {
    local seen=""
    if [ -d "$RUN_DIR/services" ]; then
        for d in "$RUN_DIR/services"/*; do
            [ -d "$d" ] || continue
            local aid
            aid="$(basename "$d")"
            stop_service_one "$aid" "stop"
            seen="$seen $aid "
        done
    fi
    if [ -f "$INSTALLED_FILE" ]; then
        while IFS= read -r aid; do
            [ -n "$aid" ] || continue
            case "$seen" in *" $aid "*) continue ;; esac
            stop_service_one "$aid" "stop"
        done < <(jq -r 'keys[]' "$INSTALLED_FILE" 2>/dev/null || true)
    fi
}

sync_services() {
    local app_dir app_id svc_src perm_level sw_en
    for root_dir in "$WEBAPPS_DIR" "$SERVICES_DIR"; do
        for app_dir in "$root_dir"/*; do
            [ -d "$app_dir" ] || continue
            app_id="$(basename "$app_dir")"
            if [ "$app_id" = "appstore.hub" ]; then continue; fi
            svc_src="$app_dir/service"
            [ -f "$svc_src/run" ] || continue
            perm_level="$(jq -r --arg id "$app_id" '.[$id].permission_level // "L1"' "$INSTALLED_FILE")"
            sw_en="$(jq -r --arg id "$app_id" 'if .[$id].switch_enabled == false then "false" else "true" end' "$INSTALLED_FILE")"
            local dst="$RUN_DIR/services/$app_id"
            local pfile="$dst/service.pid"
            if [ "$perm_level" != "L4" ] || { [ "$sw_en" = "false" ] && ! app_keeps_service_on_switch_off "$app_id"; }; then
                if [ -f "$pfile" ] || [ -f "$dst/.active" ]; then
                    stop_service_one "$app_id" "stop"
                fi
                continue
            fi
            if [ -f "$pfile" ]; then
                local oldpid
                oldpid="$(cat "$pfile" 2>/dev/null || true)"
                if [ -n "$oldpid" ] && kill -0 "$oldpid" 2>/dev/null; then
                    if is_under_subreaper; then
                        local old_ppid
                        old_ppid="$(awk '/^PPid:/ {print $2; exit}' "/proc/$oldpid/status" 2>/dev/null || echo 0)"
                        if [ "$old_ppid" = "1" ]; then
                            # Re-adopt orphaned PPID=1 L4 companion service into appstore-supervisor subreaper
                            stop_service_one "$app_id" "restart"
                        else
                            : > "$dst/.active" 2>/dev/null || true
                            continue
                        fi
                    else
                        : > "$dst/.active" 2>/dev/null || true
                        continue
                    fi
                fi
            fi
            mkdir -p "$dst"
            cp -a "$svc_src"/. "$dst/"
            chmod 755 "$dst/run"
            : > "$dst/.active" 2>/dev/null || true
            (
                APPSTORE_LOCK_HELD=0
                export APPSTORE_LOCK_HELD
                exec </dev/null >> "/var/log/appstore-svc-${app_id}.log" 2>&1 6>&- 7>&- 8>&- 9>&-
                setsid /bin/bash "$dst/run" &
                echo "$!" > "$pfile"
            )
        done
    done
}

start_statusbar() {
    escape_restricted_cgroup
    local src_bin="$REL_DIR/bin/plaidbox-statusbar"
    if [ ! -f "$src_bin" ]; then src_bin="$STORE_DIR/bin/plaidbox-statusbar"; fi
    if [ -f "$STATUSBAR_PIDFILE" ]; then
        local oldpid
        oldpid="$(cat "$STATUSBAR_PIDFILE" 2>/dev/null || true)"
        if [ -n "$oldpid" ] && kill -0 "$oldpid" 2>/dev/null; then
            if is_under_subreaper; then
                local old_ppid
                old_ppid="$(awk '/^PPid:/ {print $2; exit}' "/proc/$oldpid/status" 2>/dev/null || echo 0)"
                if [ "$old_ppid" = "1" ]; then
                    # Re-adopt orphaned PPID=1 statusbar into appstore-supervisor subreaper so runmode_helper cannot SIGKILL it
                    mark_lifecycle_transition
                    stop_statusbar
                else
                    return 0
                fi
            else
                return 0
            fi
        fi
    fi
    if [ ! -f "$src_bin" ]; then
        echo "[statusbar] ERROR: missing native C11 binary $src_bin" >> "$STATUSBAR_LOG" 2>&1 || true
        return 1
    fi
    mkdir -p "$RUN_DIR/bin" "$RUN_DIR/fontcache"
    if [ ! -x "$RUN_DIR/bin/plaidbox-statusbar" ] || ! cmp -s "$src_bin" "$RUN_DIR/bin/plaidbox-statusbar" 2>/dev/null; then
        relax_xpin_if_writable
        local tmp_sb="$RUN_DIR/bin/plaidbox-statusbar.stage.$$"
        cp -f "$src_bin" "$tmp_sb"
        chmod 755 "$tmp_sb"
        if ! "$tmp_sb" --version >/dev/null 2>&1; then
            rm -f "$tmp_sb"
            local xpin_st
            xpin_st="$(cat /sys/kernel/security/xpin/enforce 2>/dev/null || echo unknown)"
            echo "[statusbar] ERROR: 无法执行自有二进制 plaidbox-statusbar (xpin/enforce=${xpin_st})，已中止启动（不再回退脚本拼装）" >> "$STATUSBAR_LOG" 2>&1 || true
            return 1
        fi
        mv -f "$tmp_sb" "$RUN_DIR/bin/plaidbox-statusbar"
    fi
    (
        APPSTORE_LOCK_HELD=0
        DISPLAY=:0
        XDG_CACHE_HOME="$RUN_DIR/fontcache"
        export APPSTORE_LOCK_HELD DISPLAY XDG_CACHE_HOME
        exec </dev/null >> "$STATUSBAR_LOG" 2>&1 6>&- 7>&- 8>&- 9>&-
        nohup "$RUN_DIR/bin/plaidbox-statusbar" &
        echo "$!" > "$STATUSBAR_PIDFILE"
    )
}

stop_statusbar() {
    mark_lifecycle_transition
    if [ -f "$STATUSBAR_PIDFILE" ]; then
        local pid
        pid="$(cat "$STATUSBAR_PIDFILE" 2>/dev/null || true)"
        if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
            kill "$pid" 2>/dev/null || true
            for _ in 1 2 3 4 5; do
                kill -0 "$pid" 2>/dev/null || break
                sleep 0.15
            done
            kill -9 "$pid" 2>/dev/null || true
        fi
        rm -f "$STATUSBAR_PIDFILE"
    fi
    pkill -f '/run/appstore/bin/plaidbox-statusbar' 2>/dev/null || true
    pkill -f 'plaidbox-verity-statusbar.sh' 2>/dev/null || true
    pkill -f 'feh.*--title TeslaTest' 2>/dev/null || true
    pkill -f 'gst-launch-1.0.*--prog-name=TeslaTest' 2>/dev/null || true
    pkill -f 'evtest /dev/input/' 2>/dev/null || true
    rm -f "$RUN_DIR/sb_pill.png" "$RUN_DIR/sb_pop.png" "$RUN_DIR/sb_touch.fifo" "$RUN_DIR/sb_state.json" 2>/dev/null || true
}

cleanup_legacy_native_mounts() {
    for slot in mambu cadmium carbonado lime teardrop; do
        if is_mounted "/etc/sv/${slot}/run" || is_mounted "/etc/sv/${slot}/finish" || is_mounted "/opt/games/mnt/${slot}"; then
            sv down "$slot" "${slot}-input" 2>/dev/null || true
            is_mounted "/etc/sv/${slot}/run" && umount -l "/etc/sv/${slot}/run" 2>/dev/null || true
            is_mounted "/etc/sv/${slot}/finish" && umount -l "/etc/sv/${slot}/finish" 2>/dev/null || true
            is_mounted "/opt/games/mnt/${slot}" && umount -l "/opt/games/mnt/${slot}" 2>/dev/null || true
        fi
    done
    is_mounted /usr/tesla/UI/assets/games.json && umount -l /usr/tesla/UI/assets/games.json 2>/dev/null || true
    is_mounted /usr/tesla/UI/assets/day/teslatari/games && umount -l /usr/tesla/UI/assets/day/teslatari/games 2>/dev/null || true
    is_mounted /usr/tesla/UI/assets/night/teslatari/games && umount -l /usr/tesla/UI/assets/night/teslatari/games 2>/dev/null || true
    for sdir in "$RUN_DIR/stock/day-games" "$RUN_DIR/stock/night-games"; do
        is_mounted "$sdir" && umount -l "$sdir" 2>/dev/null || true
    done
}

detect_vehicle_profile() {
    ensure_dirs fast
    if [ -f "$MOCK_PROFILE_FILE" ]; then
        jq '. + {is_mock: true}' "$MOCK_PROFILE_FILE" 2>/dev/null && return 0
    fi
    if [ -s "$DETECTED_PROFILE_FILE" ] && jq -e 'type == "object" and .profile_schema == 3' "$DETECTED_PROFILE_FILE" >/dev/null 2>&1; then
        cat "$DETECTED_PROFILE_FILE"
        return 0
    fi

    local p_token p_family platform cpu_vendor cpu_model flags isa_level fw_raw fw_ver glibc_ver chrom_maj chassis vmodel orient region
    p_token="$(cat /etc/product-platform 2>/dev/null | tr -d ' \r\n' || true)"
    p_family="$(cat /etc/product 2>/dev/null | tr -d ' \r\n' || true)"
    cpu_vendor="$(awk -F: '/vendor_id/ {gsub(/^[ \t]+/, "", $2); print $2; exit}' /proc/cpuinfo 2>/dev/null || echo 'Unknown')"
    cpu_model="$(awk -F: '/model name/ {gsub(/^[ \t]+/, "", $2); print $2; exit}' /proc/cpuinfo 2>/dev/null || echo 'x86_64')"
    flags="$(awk -F: '/^flags/ {print $2; exit}' /proc/cpuinfo 2>/dev/null || true)"

    # Normalize hardware revision tokens (e.g. Intel MCU2 `mrb`) back to canonical product family (`ice`/`infoz`/`krk2e`/`mcu`)
    platform="$p_token"
    case "$platform" in
        ice|infoz|krk2e|mcu) ;;
        *)
            case "$p_family" in
                ice|infoz|krk2e|mcu) platform="$p_family" ;;
                *)
                    if [ "$p_token" = "mrb" ] || echo "$cpu_vendor $cpu_model" | grep -qiE 'Intel|Atom'; then
                        platform="ice"
                    else
                        platform="infoz"
                    fi
                    ;;
            esac
            ;;
    esac

    isa_level="x86-64-v1"
    if echo "$flags" | grep -qw "sse4_2" && echo "$flags" | grep -qw "popcnt"; then
        isa_level="x86-64-v2"
    fi
    if echo "$flags" | grep -qw "avx2" && echo "$flags" | grep -qw "bmi2" && echo "$flags" | grep -qw "fma"; then
        isa_level="x86-64-v3"
    fi

    fw_raw="$(cat /etc/product-release 2>/dev/null | tr -d '\r\n' || true)"
    fw_ver="$(printf '%s' "$fw_raw" | grep -oE '[0-9]{4}\.[0-9]+(\.[0-9]+)*' | head -n 1 || true)"
    if [ -z "$fw_ver" ]; then fw_ver="2025.45.0"; fi

    glibc_ver="$(strings /lib/libc.so.6 /lib/x86_64-linux-gnu/libc.so.6 2>/dev/null | grep -E '^GLIBC_[0-9]+\.[0-9]+$' | sed 's/GLIBC_//' | sort -V | tail -n 1 || true)"
    if [ -z "$glibc_ver" ]; then glibc_ver="2.34"; fi

    chrom_maj="$(timeout 2 /usr/lib/tesla-chromium/tesla-chromium --version 2>/dev/null | grep -oE '[0-9]+' | head -n 1 || true)"
    if ! [[ "$chrom_maj" =~ ^[0-9]+$ ]]; then chrom_maj=136; fi

    # Multi-source authoritative vehicle model detection (VAPI_carType -> /var/etc/modeltype -> VIN 4th char -> /var/etc/chassistype)
    vmodel=""
    local dv_car="" modeltype_raw="" vin_raw=""
    if [ -x /usr/local/bin/get-local-dv ]; then
        dv_car="$(timeout 1 /usr/local/bin/get-local-dv VehicleService VAPI_carType 2>/dev/null | sed -n "s/.*'\([^']*\)'.*/\1/p" | head -n 1 | tr '[:upper:]' '[:lower:]' || true)"
        case "$dv_car" in
            *modely*|*model_y*|*my*)   vmodel="y" ;;
            *model3*|*model_3*|*m3*)   vmodel="3" ;;
            *models*|*model_s*|*ms*)   vmodel="s" ;;
            *modelx*|*model_x*|*mx*)   vmodel="x" ;;
            *cyber*|*ct*)              vmodel="ct" ;;
        esac
    fi
    if [ -z "$vmodel" ] && [ -f /var/etc/modeltype ]; then
        modeltype_raw="$(cat /var/etc/modeltype 2>/dev/null | tr -d ' \r\n' | tr '[:upper:]' '[:lower:]' || true)"
        case "$modeltype_raw" in
            *modely*|*model_y*|my*|y)  vmodel="y" ;;
            *model3*|*model_3*|m3*|3)  vmodel="3" ;;
            *models*|*model_s*|ms*|s)  vmodel="s" ;;
            *modelx*|*model_x*|mx*|x)  vmodel="x" ;;
            *cyber*|ct*)               vmodel="ct" ;;
        esac
    fi
    if [ -z "$vmodel" ] && [ -f /var/etc/vin ]; then
        vin_raw="$(cat /var/etc/vin 2>/dev/null | tr -dc 'A-Za-z0-9' | tr '[:lower:]' '[:upper:]' || true)"
        if [ "${#vin_raw}" -eq 17 ]; then
            case "$vin_raw" in
                UNKNOWN*) ;;
                *)
                    case "${vin_raw:3:1}" in
                        Y)   vmodel="y" ;;
                        3)   vmodel="3" ;;
                        S)   vmodel="s" ;;
                        X)   vmodel="x" ;;
                        C|T) vmodel="ct" ;;
                    esac
                    ;;
            esac
        fi
    fi
    chassis="$(cat /var/etc/chassistype 2>/dev/null | tr -d ' \r\n' | tr '[:upper:]' '[:lower:]' || true)"
    if [ -z "$vmodel" ]; then
        case "$chassis" in
            *modely*|*my*|y*|*suv*) vmodel="y" ;;
            *cyber*|*truck*|ct*)    vmodel="ct" ;;
            *models*|ms*|s*)        vmodel="s" ;;
            *modelx*|mx*|x*)        vmodel="x" ;;
            *model3*|m3*|3*)        vmodel="3" ;;
            *)                      vmodel="3" ;;
        esac
    fi
    if [ -z "$chassis" ]; then chassis="m${vmodel}"; fi

    orient="landscape"
    if [ "$platform" = "ice" ] && { [ "$vmodel" = "s" ] || [ "$vmodel" = "x" ]; }; then
        orient="portrait"
    fi

    region="CN"
    if [ -x /usr/local/bin/get-local-dv ]; then
        local cc
        cc="$(timeout 1 /usr/local/bin/get-local-dv VehicleService VAPI_countryCode 2>/dev/null | sed -n "s/.*'\([^']*\)'.*/\1/p" | head -n 1 || true)"
        if [ -n "$cc" ] && [ "$cc" != "<invalid>" ]; then region="$cc"; fi
    fi

    local p_label="AMD Ryzen (infoz)"
    case "$platform" in
        ice)   p_label="Intel Atom (ice)" ;;
        mcu)   p_label="Tegra (mcu)" ;;
        krk2e) p_label="AMD Ryzen (krk2e)" ;;
        *)     p_label="AMD Ryzen (infoz)" ;;
    esac

    jq -n \
        --arg plat "$platform" --arg plbl "$p_label" --arg ptok "$p_token" --arg pfam "$p_family" \
        --arg cv "$cpu_vendor" --arg cm "$cpu_model" \
        --arg isa "$isa_level" --arg fw "$fw_ver" --arg fwr "$fw_raw" \
        --arg gl "$glibc_ver" --argjson ch "$chrom_maj" \
        --arg vm "$vmodel" --arg chs "$chassis" --arg ori "$orient" --arg reg "$region" \
        '{
            profile_schema: 3,
            platform: $plat, platform_label: $plbl, platform_token: $ptok, product_family: $pfam,
            cpu_vendor: $cv, cpu_model: $cm,
            cpu_isa_level: $isa, firmware_version: $fw, firmware_raw: $fwr,
            glibc_version: $gl, chromium_major: $ch,
            vehicle_model: $vm, chassis: $chs, screen_orientation: $ori,
            region: $reg, is_mock: false
        }' > "$DETECTED_PROFILE_FILE"
    cat "$DETECTED_PROFILE_FILE"
}

cmd_mock_profile_set() {
    ensure_dirs
    local req="${1:-}"
    local do_reset
    do_reset="$(jq -r 'if .reset == true then "true" else "false" end' "$req")"
    if [ "$do_reset" = "true" ]; then
        rm -f "$MOCK_PROFILE_FILE"
        local realp
        realp="$(detect_vehicle_profile)"
        jq -n --argjson p "$realp" '{ok:true, vehicle_profile:$p, message:"已恢复本车真实硬件与固件画像"}'
        return 0
    fi

    local plat fw vm ori ch gl isa plbl
    plat="$(jq -r '.platform // "ice"' "$req")"
    fw="$(jq -r '.firmware_version // "2023.44.30"' "$req")"
    vm="$(jq -r '.vehicle_model // "s"' "$req")"
    ori="$(jq -r '.screen_orientation // "portrait"' "$req")"
    ch="$(jq -r '.chromium_major // 108' "$req")"
    gl="$(jq -r '.glibc_version // "2.31"' "$req")"
    isa="$(jq -r '.cpu_isa_level // "x86-64-v2"' "$req")"
    plbl="Intel Atom (ice · 模拟)"
    if [ "$plat" = "infoz" ]; then plbl="AMD Ryzen (infoz · 模拟)"; fi

    jq -n \
        --arg plat "$plat" --arg plbl "$plbl" --arg fw "$fw" --arg vm "$vm" \
        --arg ori "$ori" --argjson ch "$ch" --arg gl "$gl" --arg isa "$isa" \
        '{
            platform: $plat, platform_label: $plbl,
            cpu_vendor: (if $plat == "ice" then "GenuineIntel" else "AuthenticAMD" end),
            cpu_model: (if $plat == "ice" then "Intel Atom x7-E3950 (Mock)" else "AMD Ryzen Embedded (Mock)" end),
            cpu_isa_level: $isa, firmware_version: $fw, firmware_raw: ("mock-" + $fw),
            glibc_version: $gl, chromium_major: $ch,
            vehicle_model: $vm, chassis: ("m" + $vm), screen_orientation: $ori,
            region: "CN", is_mock: true
        }' > "$MOCK_PROFILE_FILE"

    jq -n --argjson p "$(cat "$MOCK_PROFILE_FILE")" \
        '{ok:true, vehicle_profile:$p, message:("已切换至模拟车机画像：" + $p.platform_label + " · v" + $p.firmware_version)}'
}

cmd_statusbar_json() {
    ensure_dirs fast
    local spid srun="false"
    spid="$(cat "$STATUSBAR_PIDFILE" 2>/dev/null || true)"
    if [ -n "$spid" ] && kill -0 "$spid" 2>/dev/null; then srun="true"; fi
    local prefs='{"theme_mode":"auto","privacy_hide_all_capsules":false,"hidden_capsules":[]}'
    if [ -f "$UI_PREFS_FILE" ]; then prefs="$(cat "$UI_PREFS_FILE" 2>/dev/null || echo "$prefs")"; fi
    local hide_all hidden_list
    hide_all="$(echo "$prefs" | jq -r 'if .privacy_hide_all_capsules == true then "true" else "false" end')"
    hidden_list="$(echo "$prefs" | jq -c '.hidden_capsules // []')"
    local items='[]'
    for f in "$STATUSBAR_DIR"/*.json; do
        [ -f "$f" ] || continue
        local it
        it="$(cat "$f" 2>/dev/null || true)"
        [ -n "$it" ] || continue
        items="$(echo "$items" | jq --argjson x "$it" --argjson hall "$hide_all" --argjson hlist "$hidden_list" '
            . + [$x + {
                hidden: ($hall or (($hlist | index($x.app_id)) != null))
            }]
        ' 2>/dev/null || echo "$items")"
    done
    jq -n --argjson running "$srun" --argjson items "$items" \
          --argjson hall "$hide_all" --argjson hlist "$hidden_list" \
        '{ok:true, running:$running, privacy_hide_all:$hall, hidden_capsules:$hlist, items:$items}'
}

cmd_prefs_set() {
    ensure_dirs
    acquire_state_lock
    local req="${1:-}"
    [ -f "$req" ] || die_json 1 "缺少偏好设置参数"
    local has_tm tm has_ha ha has_er er has_asu asu has_lang lang has_rlang rlang
    local hide_switch_center
    hide_switch_center="$(jq -r 'if has("hide_switch_center") then (.hide_switch_center == true) else empty end' "$req")"
    has_tm="$(jq -r 'has("theme_mode")' "$req")"
    has_ha="$(jq -r 'has("privacy_hide_all_capsules")' "$req")"
    has_er="$(jq -r 'has("error_report_enabled")' "$req")"
    has_asu="$(jq -r 'has("auto_self_update")' "$req")"
    has_lang="$(jq -r 'has("language")' "$req")"
    has_rlang="$(jq -r 'has("resolved_language")' "$req")"
    local tmp="${UI_PREFS_FILE}.tmp.$$"
    cp -f "$UI_PREFS_FILE" "$tmp"
    if [ "$has_tm" = "true" ]; then
        tm="$(jq -r '.theme_mode // "auto"' "$req")"
        case "$tm" in
            auto|day|night) ;;
            *) rm -f "$tmp"; die_json 1 "无效主题模式: $tm (仅支持 auto/day/night)" ;;
        esac
        jq --arg m "$tm" '.theme_mode = $m' "$tmp" > "${tmp}.2" && mv -f "${tmp}.2" "$tmp"
    fi
    if [ "$has_lang" = "true" ]; then
        lang="$(jq -r '.language // "auto"' "$req")"
        if [ "$lang" != "auto" ] && ! [[ "$lang" =~ ^[a-zA-Z]{2,3}(-[a-zA-Z0-9]{2,8})?$ ]]; then
            rm -f "$tmp"
            die_json 1 "无效语言设置: $lang"
        fi
        jq --arg l "$lang" '.language = $l' "$tmp" > "${tmp}.2" && mv -f "${tmp}.2" "$tmp"
        if [ "$lang" != "auto" ] && [ "$has_rlang" != "true" ]; then
            jq --arg rl "$lang" '.resolved_language = $rl' "$tmp" > "${tmp}.2" && mv -f "${tmp}.2" "$tmp"
        fi
    fi
    if [ "$has_rlang" = "true" ]; then
        rlang="$(jq -r '.resolved_language // ""' "$req")"
        if ! [[ "$rlang" =~ ^[a-zA-Z]{2,3}(-[a-zA-Z0-9]{2,8})?$ ]]; then
            rm -f "$tmp"
            die_json 1 "无效解析语言: $rlang"
        fi
        jq --arg rl "$rlang" '.resolved_language = $rl' "$tmp" > "${tmp}.2" && mv -f "${tmp}.2" "$tmp"
    fi
    if [ "$has_ha" = "true" ]; then
        ha="$(jq -r 'if .privacy_hide_all_capsules == true then "true" else "false" end' "$req")"
        jq --argjson h "$ha" '.privacy_hide_all_capsules = $h' "$tmp" > "${tmp}.2" && mv -f "${tmp}.2" "$tmp"
    fi
    if [ -n "$hide_switch_center" ]; then
        jq --argjson hide "$hide_switch_center" '.hide_switch_center = $hide' "$tmp" > "${tmp}.2" && mv -f "${tmp}.2" "$tmp"
    fi
    if [ "$has_er" = "true" ]; then
        er="$(jq -r 'if .error_report_enabled == true then "true" else "false" end' "$req")"
        jq --argjson e "$er" '.error_report_enabled = $e' "$tmp" > "${tmp}.2" && mv -f "${tmp}.2" "$tmp"
    fi
    if [ "$has_asu" = "true" ]; then
        asu="$(jq -r 'if .auto_self_update == false then "false" else "true" end' "$req")"
        jq --argjson a "$asu" '.auto_self_update = $a' "$tmp" > "${tmp}.2" && mv -f "${tmp}.2" "$tmp"
    fi
    mv -f "$tmp" "$UI_PREFS_FILE"
    sync_ui_prefs_to_run
    local ut eff_rl is_en=0
    ut="$(get_ui_theme_json)"
    eff_rl="$(echo "$ut" | jq -r '.resolved_language // "zh-CN"')"
    case "$eff_rl" in
        zh|zh-*|ZH|ZH-*) is_en=0 ;;
        *) is_en=1 ;;
    esac
    local msg="已保存界面偏好设置"
    [ "$is_en" -eq 1 ] && msg="Preferences saved"
    if [ "$has_lang" = "true" ]; then
        if [ "$is_en" -eq 1 ]; then
            case "$lang" in
                auto) msg="Language set to: Follow System (${eff_rl})" ;;
                *)    msg="Language switched to: English (${lang})" ;;
            esac
        else
            case "$lang" in
                auto) msg="语言已切换为：跟随系统 (${eff_rl})" ;;
                *)    msg="语言已切换为：简体中文 (${lang})" ;;
            esac
        fi
    elif [ "$has_tm" = "true" ]; then
        if [ "$is_en" -eq 1 ]; then
            case "$tm" in
                auto)  msg="Theme set to: Follow Vehicle Day/Night" ;;
                day)   msg="Theme set to: Force Light Mode" ;;
                night) msg="Theme set to: Force Dark Mode" ;;
            esac
        else
            case "$tm" in
                auto)  msg="主题已切换为：自动跟随车机昼夜" ;;
                day)   msg="主题已切换为：强制日间模式" ;;
                night) msg="主题已切换为：强制夜间模式" ;;
            esac
        fi
    elif [ "$has_er" = "true" ]; then
        if [ "$er" = "true" ]; then
            msg="$( [ "$is_en" -eq 1 ] && echo "Automatic error reporting enabled (anonymized diagnostics)" || echo "已开启遇错自动上报（异常发生时自动脱敏回传诊断日志）" )"
        else
            msg="$( [ "$is_en" -eq 1 ] && echo "Automatic error reporting disabled" || echo "已关闭遇错自动上报" )"
        fi
    elif [ "$has_asu" = "true" ]; then
        if [ "$asu" = "true" ]; then
            msg="$( [ "$is_en" -eq 1 ] && echo "Silent background auto-update enabled (updates when idle in Park)" || echo "已开启后台空闲自动更新商店（驻车 P 档离前台静默升级）" )"
        else
            msg="$( [ "$is_en" -eq 1 ] && echo "Background auto-update disabled (manual updates only)" || echo "已关闭后台自动更新商店（仅手动点击升级）" )"
        fi
    elif [ -n "$hide_switch_center" ]; then
        if [ "$hide_switch_center" = "true" ]; then
            msg="$( [ "$is_en" -eq 1 ] && echo "Hidden top-bar Quick Switches & capsule restore icon (services keep running)" || echo "已隐藏顶栏快捷开关入口与胶囊恢复图标（后台服务继续运行）" )"
        else
            msg="$( [ "$is_en" -eq 1 ] && echo "Restored top-bar Quick Switches entry" || echo "已恢复显示顶栏快捷开关入口" )"
        fi
    fi
    jq -n --argjson ut "$ut" --arg msg "$msg" '{ok:true, ui_theme:$ut, language:$ut.language, resolved_language:$ut.resolved_language, error_report_enabled:($ut.error_report_enabled == true), auto_self_update:($ut.auto_self_update != false), message:$msg}'
}

cmd_capsule_visibility() {
    ensure_dirs
    acquire_state_lock
    local arg1="${1:-}" arg2="${2:-}"
    local app_id="" action="toggle" has_hide_all="false" hide_all_val="false"
    if [ -f "$arg1" ]; then
        has_hide_all="$(jq -r 'has("hide_all")' "$arg1")"
        hide_all_val="$(jq -r 'if .hide_all == true then "true" else "false" end' "$arg1")"
        app_id="$(jq -r '.app_id // .id // ""' "$arg1")"
        action="$(jq -r '.action // "toggle"' "$arg1")"
    else
        app_id="$arg1"
        action="${arg2:-toggle}"
    fi

    local tmp="${UI_PREFS_FILE}.tmp.$$"
    if [ "$has_hide_all" = "true" ] && [ -z "$app_id" ]; then
        jq --argjson h "$hide_all_val" '.privacy_hide_all_capsules = $h | (if $h == false then .hidden_capsules = [] else . end)' \
            "$UI_PREFS_FILE" > "$tmp" && mv -f "$tmp" "$UI_PREFS_FILE"
        sync_ui_prefs_to_run
        local sb_json
        sb_json="$(cmd_statusbar_json)"
        local msg="已恢复全部顶栏胶囊显示"
        if [ "$hide_all_val" = "true" ]; then msg="已开启隐私模式：隐藏全部顶栏状态胶囊"; fi
        echo "$sb_json" | jq --arg msg "$msg" '. + {message:$msg}'
        return 0
    fi

    valid_id "$app_id" || die_json 1 "无效 app_id: $app_id"
    case "$action" in
        hide|show|toggle) ;;
        *) die_json 1 "无效显隐动作: $action" ;;
    esac

    local cur_hidden
    cur_hidden="$(jq -r --arg id "$app_id" 'if (.privacy_hide_all_capsules == true) or ((.hidden_capsules // []) | index($id) != null) then "true" else "false" end' "$UI_PREFS_FILE")"
    local want_hide="false"
    if [ "$action" = "hide" ]; then
        want_hide="true"
    elif [ "$action" = "show" ]; then
        want_hide="false"
    else
        [ "$cur_hidden" = "true" ] && want_hide="false" || want_hide="true"
    fi

    if [ "$want_hide" = "true" ]; then
        jq --arg id "$app_id" '.hidden_capsules = (((.hidden_capsules // []) + [$id]) | unique)' \
            "$UI_PREFS_FILE" > "$tmp" && mv -f "$tmp" "$UI_PREFS_FILE"
    else
        # If global hide-all was active and user explicitly shows one capsule, turn off hide-all and hide only other currently active capsules
        local was_all
        was_all="$(jq -r 'if .privacy_hide_all_capsules == true then "true" else "false" end' "$UI_PREFS_FILE")"
        if [ "$was_all" = "true" ]; then
            local others='[]'
            for f in "$STATUSBAR_DIR"/*.json; do
                [ -f "$f" ] || continue
                local oid
                oid="$(jq -r '.app_id // empty' "$f" 2>/dev/null || true)"
                if [ -n "$oid" ] && [ "$oid" != "$app_id" ]; then
                    others="$(echo "$others" | jq --arg o "$oid" '. + [$o]')"
                fi
            done
            jq --arg id "$app_id" --argjson oth "$others" \
                '.privacy_hide_all_capsules = false | .hidden_capsules = ((((.hidden_capsules // []) + $oth) | unique) | map(select(. != $id)))' \
                "$UI_PREFS_FILE" > "$tmp" && mv -f "$tmp" "$UI_PREFS_FILE"
        else
            jq --arg id "$app_id" '.hidden_capsules = ((.hidden_capsules // []) | map(select(. != $id)))' \
                "$UI_PREFS_FILE" > "$tmp" && mv -f "$tmp" "$UI_PREFS_FILE"
        fi
    fi
    sync_ui_prefs_to_run
    local sb_json
    sb_json="$(cmd_statusbar_json)"
    local msg
    if [ "$want_hide" = "true" ]; then
        msg="已隐私隐藏顶栏胶囊：${app_id}（后台服务继续正常运行）"
    else
        msg="已恢复顶栏胶囊显示：${app_id}"
    fi
    echo "$sb_json" | jq --arg id "$app_id" --argjson hd "$want_hide" --arg msg "$msg" \
        '. + {app_id:$id, hidden:$hd, message:$msg}'
}

cmd_statusbar_action() {
    ensure_dirs
    local arg1="${1:-}" arg2="${2:-}"
    local app_id="" action="toggle"
    if [ -f "$arg1" ]; then
        app_id="$(jq -r '.app_id // ""' "$arg1")"
        action="$(jq -r '.action // "toggle"' "$arg1")"
    else
        app_id="$arg1"
        action="${arg2:-toggle}"
    fi
    valid_id "$app_id" || die_json 1 "无效 app_id: $app_id"
    [[ "$action" =~ ^[a-zA-Z0-9_.-]{1,48}$ ]] || die_json 1 "无效 action: $action"

    printf '%s\n' "$action" > "$STATUSBAR_DIR/${app_id}.cmd"
    local out="" _sb_rc=0
    if [ -f "$WEBAPPS_DIR/$app_id/backend/helper.sh" ]; then
        local htmp="$RUN_DIR/bin/helper-${app_id}.sh.tmp.$$"
        cp -f "$WEBAPPS_DIR/$app_id/backend/helper.sh" "$htmp"
        chmod 755 "$htmp"
        mv -f "$htmp" "$RUN_DIR/bin/helper-${app_id}.sh"
        run_pipe_cmd_bounded_timeout 8 out _sb_rc /bin/bash "$RUN_DIR/bin/helper-${app_id}.sh" "statusbar-${action}"
    fi
    jq -n --arg id "$app_id" --arg act "$action" --arg out "$out" \
        '{ok:true, app_id:$id, action:$act, output:$out, message:("已执行顶栏动作: " + $id + " (" + $act + ")")}'
}

write_switch_state_json() {
    local app_id="$1" title="$2" subtitle="$3" enabled="$4"
    local tmp="$SWITCHES_DIR/${app_id}.json.tmp.$$"
    jq -n --arg id "$app_id" --arg tit "$title" --arg sub "$subtitle" \
          --argjson en "$enabled" --arg ts "$(date -Iseconds)" \
          '{app_id:$id, title:$tit, subtitle:$sub, enabled:$en, updated_at:$ts}' > "$tmp"
    mv -f "$tmp" "$SWITCHES_DIR/${app_id}.json"
}

sync_one_switch() {
    local app_id="$1"
    local has_sw
    has_sw="$(jq -r --arg id "$app_id" 'if ((.[$id].surfaces // ["dock"]) | index("switch")) != null then "true" else "false" end' "$INSTALLED_FILE" 2>/dev/null || echo "false")"
    if [ "$has_sw" != "true" ]; then
        rm -f "$SWITCHES_DIR/${app_id}.json"
        return 0
    fi

    local app_dir="$WEBAPPS_DIR/$app_id"
    [ -d "$app_dir" ] || app_dir="$SERVICES_DIR/$app_id"
    if [ -f "$app_dir/backend/helper.sh" ]; then
        local htmp="$RUN_DIR/bin/helper-${app_id}.sh.tmp.$$"
        cp -f "$app_dir/backend/helper.sh" "$htmp"
        chmod 755 "$htmp"
        mv -f "$htmp" "$RUN_DIR/bin/helper-${app_id}.sh"
        { APPSTORE_LOCK_HELD=0 timeout -k 1 8 /bin/bash "$RUN_DIR/bin/helper-${app_id}.sh" "switch-status" </dev/null >/dev/null 2>&1 6>&- 7>&- 8>&- 9>&-; } 2>/dev/null || true
    fi

    # Fallback synthesis for L4 companion-service apps without custom switch-status
    if [ ! -f "$app_dir/backend/helper.sh" ] || [ ! -f "$SWITCHES_DIR/${app_id}.json" ]; then
        local title sub_on sub_off pfile pid en="false" sub="" pref_en
        title="$(jq -r --arg id "$app_id" '.[$id].switch_meta.title // .[$id].name // $id' "$INSTALLED_FILE" 2>/dev/null || echo "$app_id")"
        sub_on="$(jq -r --arg id "$app_id" '.[$id].switch_meta.subtitle_on // "L4 伴生后台服务运行中"' "$INSTALLED_FILE" 2>/dev/null || echo "L4 伴生后台服务运行中")"
        sub_off="$(jq -r --arg id "$app_id" '.[$id].switch_meta.subtitle_off // "后台服务已暂停"' "$INSTALLED_FILE" 2>/dev/null || echo "后台服务已暂停")"
        pref_en="$(jq -r --arg id "$app_id" 'if .[$id].switch_enabled == false then "false" else "true" end' "$INSTALLED_FILE" 2>/dev/null || echo "true")"
        pfile="$RUN_DIR/services/$app_id/service.pid"
        if [ "$pref_en" = "true" ] && [ -f "$pfile" ]; then
            pid="$(cat "$pfile" 2>/dev/null || true)"
            if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
                en="true"
                sub="${sub_on} (PID ${pid})"
            fi
        fi
        [ "$en" = "true" ] || sub="$sub_off"
        write_switch_state_json "$app_id" "$title" "$sub" "$en"
    fi
}

sync_switches() {
    ensure_dirs
    local f bn base_id
    for f in "$SWITCHES_DIR"/*.json; do
        [ -f "$f" ] || continue
        bn="$(basename "$f" .json)"
        base_id="${bn%%__*}"
        if ! jq -e --arg id "$base_id" 'has($id) and (((.[$id].surfaces // ["dock"]) | index("switch")) != null)' "$INSTALLED_FILE" >/dev/null 2>&1; then
            rm -f "$f"
        fi
    done
    while IFS= read -r aid; do
        [ -n "$aid" ] || continue
        sync_one_switch "$aid"
    done < <(jq -r 'to_entries[] | select(((.value.surfaces // ["dock"]) | index("switch")) != null) | .key' "$INSTALLED_FILE" 2>/dev/null || true)
}

cmd_switches_json() {
    ensure_dirs fast
    local sws='[]'
    for f in "$SWITCHES_DIR"/*.json; do
        [ -f "$f" ] || continue
        local it
        it="$(cat "$f" 2>/dev/null || true)"
        [ -n "$it" ] || continue
        sws="$(echo "$sws" | jq --argjson x "$it" --argjson inst "$(cat "$INSTALLED_FILE")" '
            (($x.parent_app_id // (($x.app_id // "") | split("__")[0])) as $pid | ($inst[$pid] // {})) as $m |
            . + [$x + {
                surfaces: ($m.surfaces // ["switch"]),
                permission_level: ($m.permission_level // "L4"),
                version: ($m.version // ""),
                source_id: ($m.pinned_source_id // "")
            }]
        ' 2>/dev/null || echo "$sws")"
    done
    jq -n --argjson switches "$sws" '{ok:true, switches:$switches}'
}

cmd_switch_toggle() {
    ensure_dirs
    acquire_state_lock
    local arg1="${1:-}" arg2="${2:-}"
    local app_id="" action="toggle"
    if [ -f "$arg1" ]; then
        app_id="$(jq -r '.app_id // .id // ""' "$arg1")"
        action="$(jq -r '.action // "toggle"' "$arg1")"
    else
        app_id="$arg1"
        action="${arg2:-toggle}"
    fi
    valid_id "$app_id" || die_json 1 "无效 app_id: $app_id"
    case "$action" in
        toggle|on|off) ;;
        *) die_json 1 "无效开关动作: $action" ;;
    esac

    local is_sub=0 parent_id="$app_id" sub_id=""
    if [[ "$app_id" == *"__"* ]]; then
        is_sub=1
        parent_id="${app_id%%__*}"
        sub_id="${app_id#*__}"
        valid_id "$parent_id" || die_json 1 "无效父应用 app_id: $parent_id"
        valid_id "$sub_id" || die_json 1 "无效子开关 ID: $sub_id"
        [[ "$sub_id" != *"__"* ]] || die_json 1 "无效子开关 ID: $sub_id"
    fi

    local app_dir="$WEBAPPS_DIR/$parent_id"
    [ -d "$app_dir" ] || app_dir="$SERVICES_DIR/$parent_id"
    [ -d "$app_dir" ] || die_json 1 "开关组件未安装: $parent_id"

    local handled=0 out="" _sw_rc=0
    if [ "$is_sub" -eq 1 ]; then
        [ -f "$app_dir/backend/helper.sh" ] || die_json 1 "子开关宿主缺少 helper.sh: $parent_id"
        local htmp="$RUN_DIR/bin/helper-${parent_id}.sh.tmp.$$"
        cp -f "$app_dir/backend/helper.sh" "$htmp"
        chmod 755 "$htmp"
        mv -f "$htmp" "$RUN_DIR/bin/helper-${parent_id}.sh"
        run_pipe_cmd_bounded_timeout 12 out _sw_rc /bin/bash "$RUN_DIR/bin/helper-${parent_id}.sh" "subswitch-${action}" "$sub_id"
        handled=1
        sync_one_switch "$parent_id"
    elif [ -f "$app_dir/backend/helper.sh" ] && grep -qE "switch-toggle|switch-status" "$app_dir/backend/helper.sh" 2>/dev/null; then
        local htmp="$RUN_DIR/bin/helper-${app_id}.sh.tmp.$$"
        cp -f "$app_dir/backend/helper.sh" "$htmp"
        chmod 755 "$htmp"
        mv -f "$htmp" "$RUN_DIR/bin/helper-${app_id}.sh"
        run_pipe_cmd_bounded_timeout 8 out _sw_rc /bin/bash "$RUN_DIR/bin/helper-${app_id}.sh" "switch-${action}"
        handled=1
    fi

    if [ "$is_sub" -eq 0 ]; then
        if [ "$handled" -eq 0 ] && [ -f "$app_dir/service/run" ]; then
            # Built-in L4 companion service switch toggle
            local pfile="$RUN_DIR/services/$app_id/service.pid"
            local cur="false" target="true"
            if [ -f "$pfile" ]; then
                local pid
                pid="$(cat "$pfile" 2>/dev/null || true)"
                if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then cur="true"; fi
            fi
            if [ "$action" = "on" ]; then target="true"
            elif [ "$action" = "off" ]; then target="false"
            else [ "$cur" = "true" ] && target="false" || target="true"; fi

            local title sub_on sub_off
            title="$(jq -r --arg id "$app_id" '.[$id].switch_meta.title // .[$id].name // $id' "$INSTALLED_FILE" 2>/dev/null || echo "$app_id")"
            sub_on="$(jq -r --arg id "$app_id" '.[$id].switch_meta.subtitle_on // "L4 伴生后台服务运行中"' "$INSTALLED_FILE" 2>/dev/null || echo "L4 伴生后台服务运行中")"
            sub_off="$(jq -r --arg id "$app_id" '.[$id].switch_meta.subtitle_off // "后台服务已暂停"' "$INSTALLED_FILE" 2>/dev/null || echo "后台服务已暂停")"

            if [ "$target" = "true" ]; then
                local dst="$RUN_DIR/services/$app_id"
                mkdir -p "$dst"
                cp -a "$app_dir/service"/. "$dst/"
                chmod 755 "$dst/run"
                : > "$dst/.active" 2>/dev/null || true
                (
                    APPSTORE_LOCK_HELD=0
                    export APPSTORE_LOCK_HELD
                    exec </dev/null >> "/var/log/appstore-svc-${app_id}.log" 2>&1 6>&- 7>&- 8>&- 9>&-
                    setsid /bin/bash "$dst/run" &
                    echo "$!" > "$pfile"
                )
                local npid
                npid="$(cat "$pfile" 2>/dev/null || echo 0)"
                write_switch_state_json "$app_id" "$title" "${sub_on} (PID ${npid})" "true"
            else
                stop_service_one "$app_id" "stop"
                write_switch_state_json "$app_id" "$title" "$sub_off" "false"
            fi
        else
            if [ ! -f "$SWITCHES_DIR/${app_id}.json" ] || [ "$_sw_rc" -ne 0 ]; then
                sync_one_switch "$app_id"
            fi
        fi
    fi

    local sw_obj='{}'
    if [ -f "$SWITCHES_DIR/${app_id}.json" ]; then sw_obj="$(cat "$SWITCHES_DIR/${app_id}.json")"; fi
    local en_bool new_en
    en_bool="$(echo "$sw_obj" | jq -r 'if .enabled == true then "true" else "false" end' 2>/dev/null || echo "true")"
    new_en="$( [ "$en_bool" = "true" ] && echo "开启" || echo "关闭" )"

    # P0-3: Persist switch_enabled in installed.json so cmd_sync & reboots honor user OFF state (top-level app switches only)
    if [ "$is_sub" -eq 0 ]; then
        if jq -e --arg id "$app_id" 'has($id)' "$INSTALLED_FILE" >/dev/null 2>&1; then
            local stmp="${INSTALLED_FILE}.tmp.$$"
            jq --arg id "$app_id" --argjson en "$en_bool" '.[$id].switch_enabled = $en' "$INSTALLED_FILE" > "$stmp" && mv -f "$stmp" "$INSTALLED_FILE"
        fi
        if [ "$handled" -eq 1 ]; then
            if [ "$en_bool" = "false" ] && ! app_keeps_service_on_switch_off "$app_id"; then
                stop_service_one "$app_id" "stop"
                # Preserve switch JSON written by helper (off state)
                printf '%s\n' "$sw_obj" > "$SWITCHES_DIR/${app_id}.json.tmp.$$" && mv -f "$SWITCHES_DIR/${app_id}.json.tmp.$$" "$SWITCHES_DIR/${app_id}.json"
            else
                sync_services
            fi
        fi
    fi

    jq -n --arg id "$app_id" --argjson sw "$sw_obj" --arg out "$out" --arg st "$new_en" \
        '{ok:true, app_id:$id, switch:$sw, output:$out, message:("已将 " + $id + " 切换为" + $st)}'
}

_probe_nonroot_svc_chdir() {
    local rsv_dir="$1" probe_user="$2" probe_svc="$3"
    local cur_real d perm
    cur_real="$(readlink -f "$rsv_dir/current" 2>/dev/null || true)"
    for d in "$RUN_DIR" "$RUN_DIR/run-modes" "$cur_real"; do
        [ -n "$d" ] && [ -d "$d" ] && [ ! -L "$d" ] || return 1
        perm="$(stat -c '%a' "$d" 2>/dev/null || echo 0)"
        case "$perm" in
            [0-7][0-7][0-7]|[0-7][0-7][0-7][0-7]) ;;
            *) return 1 ;;
        esac
        if [ "$(( 8#$perm & 8#005 ))" -ne "$(( 8#005 ))" ]; then
            return 1
        fi
    done
    if command -v chpst >/dev/null 2>&1 && [ -n "$probe_user" ]; then
        local target_dir="${probe_svc:-$cur_real}"
        case "$target_dir" in
            /*) (cd / && chpst -u "$probe_user" -- /bin/sh -c 'cd "$1" && pwd >/dev/null' _ "$target_dir") >/dev/null 2>&1 || return 1 ;;
            *)  chpst -u "$probe_user" -- /bin/sh -c 'cd "$1" && pwd >/dev/null' _ "$target_dir" >/dev/null 2>&1 || return 1 ;;
        esac
    fi
    return 0
}

verify_stock_runit_traversal() {
    local rsv_dir="${PLAIDBOX_RUNSVDIR_DIR:-/run/runit/runsvdir}"
    local svc_root="${PLAIDBOX_SERVICE_ROOT:-/service}"
    [ -L "$rsv_dir/current" ] || return 0
    local cur_link
    cur_link="$(readlink "$rsv_dir/current" 2>/dev/null || true)"
    case "$cur_link" in
        "$RUN_DIR/run-modes"/*) ;;
        *) return 0 ;;
    esac

    local probe_user="" u
    for u in dashcam tesla nobody; do
        if awk -F: -v u="$u" '$1 == u {found=1} END {exit !found}' /etc/passwd 2>/dev/null; then
            probe_user="$u"
            break
        fi
    done

    local probe_svc="" cand real_c cperm
    for cand in dashcam-front dashcam usbwriter photobooth-fileserver; do
        if [ -d "$svc_root/$cand" ]; then
            real_c="$(readlink -f "$svc_root/$cand" 2>/dev/null || true)"
            cperm="$(stat -c '%a' "$real_c" 2>/dev/null || echo 0)"
            case "$cperm" in
                [0-7][0-7][0-7]|[0-7][0-7][0-7][0-7])
                    if [ "$(( 8#$cperm & 8#001 ))" -eq "$(( 8#001 ))" ]; then
                        probe_svc="$svc_root/$cand"
                        break
                    fi
                    ;;
            esac
        fi
    done
    if [ -z "$probe_svc" ] && [ -d "$svc_root" ]; then
        for cand in "$svc_root"/*; do
            [ -d "$cand" ] || continue
            [ "$(basename "$cand")" = "plaidbox" ] && continue
            real_c="$(readlink -f "$cand" 2>/dev/null || true)"
            cperm="$(stat -c '%a' "$real_c" 2>/dev/null || echo 0)"
            case "$cperm" in
                [0-7][0-7][0-7]|[0-7][0-7][0-7][0-7])
                    if [ "$(( 8#$cperm & 8#001 ))" -eq "$(( 8#001 ))" ]; then
                        probe_svc="$cand"
                        break
                    fi
                    ;;
            esac
        done
    fi

    if _probe_nonroot_svc_chdir "$rsv_dir" "$probe_user" "$probe_svc"; then
        return 0
    fi
    enforce_runtime_dir_perms
    if _probe_nonroot_svc_chdir "$rsv_dir" "$probe_user" "$probe_svc"; then
        return 0
    fi
    echo "[PlaidBox runit-guard] ERROR: non-root /service traversal failed even after chmod 755; restoring stock /etc/sv/run-modes symlinks!" >&2
    : > "$RUN_DIR/runit.fallback" 2>/dev/null || true
    teardown_runit_persistence
    return 1
}

setup_runit_persistence() {
    local rsv_dir="${PLAIDBOX_RUNSVDIR_DIR:-/run/runit/runsvdir}"
    local modes_src="${PLAIDBOX_RUNMODES_SRC:-/etc/sv/run-modes}"
    if [ ! -d "$rsv_dir" ] || [ ! -d "$modes_src" ]; then
        return 0
    fi
    # If start_daemon explicitly fell back to detached nohup supervisor and that supervisor is still alive,
    # do NOT silently re-wire runsv from adopt-runtime (which would start a second fighting supervisor).
    if [ -f "$RUN_DIR/runit.fallback" ] && [ -f "$RUN_DIR/supervisor.pid" ]; then
        local fb_spid
        fb_spid="$(cat "$RUN_DIR/supervisor.pid" 2>/dev/null || true)"
        if [ -n "$fb_spid" ] && kill -0 "$fb_spid" 2>/dev/null; then
            return 0
        fi
        rm -f "$RUN_DIR/runit.fallback"
    fi

    mkdir -p "$RUN_DIR/sv/plaidbox" "$RUN_DIR/run-modes"
    chmod 755 "$RUN_DIR" "$RUN_DIR/sv" "$RUN_DIR/sv/plaidbox" "$RUN_DIR/run-modes" 2>/dev/null || true
    cat > "$RUN_DIR/sv/plaidbox/run.tmp.$$" << 'EOF'
#!/bin/sh
umask 0022
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
mkdir -p /run/appstore /run/appstore/bin /var/log
chmod 755 /run/appstore /run/appstore/bin 2>/dev/null || true
if [ ! -x /run/appstore/bin/appstore-daemon ] && [ -x /opt/games/usr/appstore/bin/appstore-daemon ]; then
    cp -f /opt/games/usr/appstore/bin/appstore-daemon /run/appstore/bin/appstore-daemon.tmp.$$ 2>/dev/null \
        && chmod 755 /run/appstore/bin/appstore-daemon.tmp.$$ 2>/dev/null \
        && mv -f /run/appstore/bin/appstore-daemon.tmp.$$ /run/appstore/bin/appstore-daemon 2>/dev/null || true
fi
EOF
    if [[ "${PLAIDBOX_BACKLIGHT_DIR:-}" =~ ^/[a-zA-Z0-9_./-]+$ ]]; then
        printf 'export PLAIDBOX_BACKLIGHT_DIR=%q\n' "$PLAIDBOX_BACKLIGHT_DIR" >> "$RUN_DIR/sv/plaidbox/run.tmp.$$"
    fi
    if [[ "${PLAIDBOX_RUNSVDIR_DIR:-}" =~ ^/[a-zA-Z0-9_./-]+$ ]]; then
        printf 'export PLAIDBOX_RUNSVDIR_DIR=%q\n' "$PLAIDBOX_RUNSVDIR_DIR" >> "$RUN_DIR/sv/plaidbox/run.tmp.$$"
    fi
    cat >> "$RUN_DIR/sv/plaidbox/run.tmp.$$" << 'EOF'
exec /run/appstore/bin/appstore-daemon --supervise >> /var/log/appstore-daemon.log 2>&1
EOF
    chmod 755 "$RUN_DIR/sv/plaidbox/run.tmp.$$"
    mv -f "$RUN_DIR/sv/plaidbox/run.tmp.$$" "$RUN_DIR/sv/plaidbox/run"

    local fallback_mode="infotainment"
    if [ ! -d "$modes_src/$fallback_mode" ]; then
        local _fm
        for _fm in "$modes_src"/*; do
            if [ -d "$_fm" ]; then
                fallback_mode="$(basename "$_fm")"
                break
            fi
        done
    fi

    local orig_def="" orig_cur=""
    if [ -f "$RUN_DIR/runit_orig_default" ]; then
        orig_def="$(cat "$RUN_DIR/runit_orig_default" 2>/dev/null | tr -d ' \r\n' || true)"
    elif [ -e "$rsv_dir/default" ]; then
        orig_def="$(basename "$(readlink -f "$rsv_dir/default" 2>/dev/null || echo "$modes_src/$fallback_mode")")"
    fi
    case "$orig_def" in
        ""|"."|".."|*/*) orig_def="$fallback_mode" ;;
        *) [ -d "$modes_src/$orig_def" ] || orig_def="$fallback_mode" ;;
    esac
    printf '%s\n' "$orig_def" > "$RUN_DIR/runit_orig_default" 2>/dev/null || true

    if [ -e "$rsv_dir/current" ]; then
        orig_cur="$(basename "$(readlink -f "$rsv_dir/current" 2>/dev/null || echo "$modes_src/$orig_def")")"
    elif [ -f "$RUN_DIR/runit_orig_current" ]; then
        orig_cur="$(cat "$RUN_DIR/runit_orig_current" 2>/dev/null | tr -d ' \r\n' || true)"
    fi
    case "$orig_cur" in
        ""|"."|".."|*/*) orig_cur="$orig_def" ;;
        *) [ -d "$modes_src/$orig_cur" ] || orig_cur="$orig_def" ;;
    esac
    if [ ! -f "$RUN_DIR/runit_orig_current" ]; then
        printf '%s\n' "$orig_cur" > "$RUN_DIR/runit_orig_current" 2>/dev/null || true
    fi

    local mdir mname
    for mdir in "$modes_src"/*; do
        [ -d "$mdir" ] || continue
        mname="$(basename "$mdir")"
        mkdir -p "$RUN_DIR/run-modes/$mname"
        cp -af "$mdir"/. "$RUN_DIR/run-modes/$mname/" 2>/dev/null || true
        chmod 755 "$RUN_DIR/run-modes/$mname" 2>/dev/null || true
        ln -sfn "$RUN_DIR/sv/plaidbox" "$RUN_DIR/run-modes/$mname/plaidbox"
        ln -sfn "$RUN_DIR/run-modes/$mname" "$rsv_dir/$mname"
    done

    if [ -n "$orig_def" ] && [ -d "$RUN_DIR/run-modes/$orig_def" ]; then
        ln -sfn "$RUN_DIR/run-modes/$orig_def" "$rsv_dir/default"
    fi
    if [ -n "$orig_cur" ] && [ -d "$RUN_DIR/run-modes/$orig_cur" ]; then
        ln -sfn "$RUN_DIR/run-modes/$orig_cur" "$rsv_dir/current"
    fi
    enforce_runtime_dir_perms
    verify_stock_runit_traversal || true
}

teardown_runit_persistence() {
    local rsv_dir="${PLAIDBOX_RUNSVDIR_DIR:-/run/runit/runsvdir}"
    local modes_src="${PLAIDBOX_RUNMODES_SRC:-/etc/sv/run-modes}"
    if [ -d "$rsv_dir" ] && [ -d "$modes_src" ]; then
        local fallback_mode="infotainment"
        if [ ! -d "$modes_src/$fallback_mode" ]; then
            local _fm
            for _fm in "$modes_src"/*; do
                if [ -d "$_fm" ]; then
                    fallback_mode="$(basename "$_fm")"
                    break
                fi
            done
        fi
        local orig_def="" orig_cur=""
        [ -f "$RUN_DIR/runit_orig_default" ] && orig_def="$(cat "$RUN_DIR/runit_orig_default" 2>/dev/null | tr -d ' \r\n' || true)"
        case "$orig_def" in
            ""|"."|".."|*/*) orig_def="$fallback_mode" ;;
            *) [ -d "$modes_src/$orig_def" ] || orig_def="$fallback_mode" ;;
        esac
        if [ -e "$rsv_dir/current" ]; then
            orig_cur="$(basename "$(readlink -f "$rsv_dir/current" 2>/dev/null || echo "$modes_src/$orig_def")")"
        elif [ -f "$RUN_DIR/runit_orig_current" ]; then
            orig_cur="$(cat "$RUN_DIR/runit_orig_current" 2>/dev/null | tr -d ' \r\n' || true)"
        fi
        case "$orig_cur" in
            ""|"."|".."|*/*) orig_cur="$orig_def" ;;
            *) [ -d "$modes_src/$orig_cur" ] || orig_cur="$orig_def" ;;
        esac
        local mdir mname
        for mdir in "$modes_src"/*; do
            [ -d "$mdir" ] || continue
            mname="$(basename "$mdir")"
            ln -sfn "$modes_src/$mname" "$rsv_dir/$mname"
        done
        [ -n "$orig_def" ] && [ -d "$modes_src/$orig_def" ] && ln -sfn "$modes_src/$orig_def" "$rsv_dir/default"
        [ -n "$orig_cur" ] && [ -d "$modes_src/$orig_cur" ] && ln -sfn "$modes_src/$orig_cur" "$rsv_dir/current"
    fi
    if [ -d "$RUN_DIR/sv/plaidbox" ] && command -v sv >/dev/null 2>&1; then
        sv force-stop "$RUN_DIR/sv/plaidbox" >/dev/null 2>&1 || true
    fi
}

stage_daemon_bin() {
    local src_bin="$REL_DIR/bin/appstore-daemon"
    [ -f "$src_bin" ] || src_bin="$STORE_DIR/bin/appstore-daemon"
    if [ ! -f "$src_bin" ]; then
        echo "ERROR: missing native C11 binary $src_bin" >&2
        return 1
    fi
    mkdir -p "$RUN_DIR/bin"
    if [ -x "$RUN_DIR/bin/appstore-daemon" ] && cmp -s "$src_bin" "$RUN_DIR/bin/appstore-daemon" 2>/dev/null; then
        return 0
    fi
    relax_xpin_if_writable
    local tmp_bin="$RUN_DIR/bin/appstore-daemon.stage.$$"
    cp -f "$src_bin" "$tmp_bin"
    chmod 755 "$tmp_bin"
    if ! "$tmp_bin" --version >/dev/null 2>&1; then
        rm -f "$tmp_bin"
        local xpin_st
        xpin_st="$(cat /sys/kernel/security/xpin/enforce 2>/dev/null || echo unknown)"
        echo "ERROR: 无法执行自有二进制 appstore-daemon (xpin/enforce=${xpin_st})，已中止激活（不再回退脚本拼装），请检查车机开发环境权限" >&2
        return 1
    fi
    mv -f "$tmp_bin" "$RUN_DIR/bin/appstore-daemon"
}

is_daemon_live() {
    if [ -f "$DAEMON_PIDFILE" ]; then
        local dpid_chk
        dpid_chk="$(cat "$DAEMON_PIDFILE" 2>/dev/null || true)"
        if [ -n "$dpid_chk" ] && kill -0 "$dpid_chk" 2>/dev/null; then
            return 0
        fi
    fi
    if [ -f "$RUN_DIR/daemon.lock" ] && command -v flock >/dev/null 2>&1; then
        if ! flock -n "$RUN_DIR/daemon.lock" true 2>/dev/null; then
            return 0
        fi
    fi
    return 1
}

clear_stale_pair_fw_rules() {
    command -v iptables >/dev/null 2>&1 || return 0
    local cur_in="" p i
    cur_in="$(iptables -w 2 -S INPUT 2>/dev/null)" || return 0
    case "$cur_in" in
        *"--dport 4951"[0-9]" "*|*"--dport 4951"[0-9]$'\n'*|*"--dport 4951"[0-9]) ;;
        *) return 0 ;;
    esac
    for p in 49510 49511 49512 49513 49514 49515 49516 49517 49518 49519; do
        case "$cur_in" in
            *"--dport ${p} "*|*"--dport ${p}"$'\n'*|*"--dport ${p}")
                for i in 1 2 3 4; do
                    iptables -w 2 -D INPUT -p tcp --dport "$p" -j ACCEPT 2>/dev/null || break
                done
                ;;
        esac
    done
}

start_daemon() {
    escape_restricted_cgroup
    if is_daemon_live && [ -x "$RUN_DIR/bin/appstore-daemon" ]; then
        setup_runit_persistence
        return 0
    fi
    stage_daemon_bin || return 1

    # Always keep native runit persistence wired in /run/runit/runsvdir so runmode_helper never kills PlaidBox
    setup_runit_persistence

    if is_daemon_live; then
        return 0
    fi
    clear_stale_pair_fw_rules

    # If supervisor is already alive (e.g. respawning inner daemon after inner-only bounce),
    # wait for it rather than spawning a competing supervisor.
    local sup_alive=0
    if [ -f "$RUN_DIR/supervisor.pid" ]; then
        local spid
        spid="$(cat "$RUN_DIR/supervisor.pid" 2>/dev/null || true)"
        if [ -n "$spid" ] && kill -0 "$spid" 2>/dev/null; then
            sup_alive=1
            local w
            for w in $(seq 1 20); do
                if is_daemon_live; then
                    return 0
                fi
                sleep 0.2
            done
        fi
    fi

    local rsv_dir="${PLAIDBOX_RUNSVDIR_DIR:-/run/runit/runsvdir}"
    local dpid="" alive=0 rsv_wired=0 runsv_attached=0 kicked_sv=0
    if [ -L "$rsv_dir/current" ] && pgrep -x runsvdir >/dev/null 2>&1 \
        && [ -x "$RUN_DIR/sv/plaidbox/run" ] && [ -e "$rsv_dir/current/plaidbox" ]; then
        rsv_wired=1
        # Native Tesla runsvdir polls /service every <=5s; wait up to 10s for runsv plaidbox -> appstore-daemon --supervise
        local i
        for i in $(seq 1 50); do
            if [ -p "$RUN_DIR/sv/plaidbox/supervise/control" ]; then
                runsv_attached=1
                if [ "$kicked_sv" -eq 0 ] && command -v sv >/dev/null 2>&1; then
                    sv start "$RUN_DIR/sv/plaidbox" >/dev/null 2>&1 || true
                    kicked_sv=1
                fi
            fi
            if is_daemon_live; then
                alive=1
                break
            fi
            sleep 0.2
        done
        # If runsv attached or supervisor is alive, NEVER spawn a competing nohup supervisor;
        # kick sv restart once and wait up to 5s more.
        if [ "$alive" -ne 1 ]; then
            local spid2
            spid2="$(cat "$RUN_DIR/supervisor.pid" 2>/dev/null || true)"
            if [ -n "$spid2" ] && kill -0 "$spid2" 2>/dev/null; then sup_alive=1; fi
            if [ "$runsv_attached" -eq 1 ] || [ "$sup_alive" -eq 1 ]; then
                if [ "$runsv_attached" -eq 1 ] && command -v sv >/dev/null 2>&1; then
                    sv restart "$RUN_DIR/sv/plaidbox" >/dev/null 2>&1 || true
                fi
                local k
                for k in $(seq 1 25); do
                    if is_daemon_live; then
                        alive=1
                        break
                    fi
                    sleep 0.2
                done
            fi
        fi
    fi

    if [ "$alive" -ne 1 ] && [ "$runsv_attached" -eq 0 ] && [ "$sup_alive" -eq 0 ]; then
        # Fallback ONLY for non-runit environments (QEMU/containers) or if runsvdir never attached at all;
        # mark fallback & tear down runit symlinks so neither runsvdir nor adopt-runtime fights over supervisor.lock.
        if [ "$rsv_wired" -eq 1 ]; then
            teardown_runit_persistence
        fi
        : > "$RUN_DIR/runit.fallback" 2>/dev/null || true
        (
            APPSTORE_LOCK_HELD=0
            export APPSTORE_LOCK_HELD
            exec </dev/null >> "$DAEMON_LOG" 2>&1 6>&- 7>&- 8>&- 9>&-
            nohup "$RUN_DIR/bin/appstore-daemon" --supervise &
        )
        local j
        for j in 1 2 3 4 5 6 7 8 9 10 11 12; do
            if is_daemon_live; then
                alive=1
                break
            fi
            sleep 0.2
        done
    fi

    if [ "$alive" -ne 1 ]; then
        dpid="$(cat "$DAEMON_PIDFILE" 2>/dev/null || true)"
        echo "ERROR: appstore-daemon exited immediately after start (pid=${dpid:-none})" >&2
        tail -n 10 "$DAEMON_LOG" >&2 2>/dev/null || true
        return 1
    fi
}

stop_daemon() {
    mark_lifecycle_transition
    local mode="${1:-full}"
    if [ "$mode" = "inner-only" ]; then
        # Hot self-update path: bounce only the inner appstore-daemon so --supervise keeps subreaper & L4 services alive
        if [ -f "$DAEMON_PIDFILE" ]; then
            local pid
            pid="$(cat "$DAEMON_PIDFILE" 2>/dev/null || true)"
            if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
                # Remove old pidfile BEFORE killing so we can never race and delete the respawned daemon's new pidfile
                rm -f "$DAEMON_PIDFILE"
                kill "$pid" 2>/dev/null || true
                for _ in 1 2 3 4 5 6 7 8; do
                    kill -0 "$pid" 2>/dev/null || break
                    sleep 0.2
                done
                kill -9 "$pid" 2>/dev/null || true
            else
                rm -f "$DAEMON_PIDFILE"
            fi
            if [ -f "$DAEMON_PIDFILE" ] && [ "$(cat "$DAEMON_PIDFILE" 2>/dev/null || true)" = "$pid" ]; then
                rm -f "$DAEMON_PIDFILE"
            fi
        fi
        return 0
    fi

    rm -f "$RUN_DIR/runit.fallback"
    teardown_runit_persistence
    if [ -f "$RUN_DIR/supervisor.pid" ]; then
        local spid
        spid="$(cat "$RUN_DIR/supervisor.pid" 2>/dev/null || true)"
        if [ -n "$spid" ] && kill -0 "$spid" 2>/dev/null; then
            kill "$spid" 2>/dev/null || true
            for _ in 1 2 3 4 5 6; do
                kill -0 "$spid" 2>/dev/null || break
                sleep 0.2
            done
            kill -9 "$spid" 2>/dev/null || true
        fi
        rm -f "$RUN_DIR/supervisor.pid"
    fi
    if [ -f "$DAEMON_PIDFILE" ]; then
        local pid
        pid="$(cat "$DAEMON_PIDFILE" 2>/dev/null || true)"
        if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
            kill "$pid" 2>/dev/null || true
            for _ in 1 2 3 4 5 6; do
                kill -0 "$pid" 2>/dev/null || break
                sleep 0.2
            done
            kill -9 "$pid" 2>/dev/null || true
        fi
        rm -f "$DAEMON_PIDFILE"
    fi
    pkill -f '/run/appstore/bin/appstore-daemon' 2>/dev/null || true
    pkill -f 'appstore-verity-daemon.sh' 2>/dev/null || true
    pkill -f 'UNIX-LISTEN:/run/appstore/api.sock' 2>/dev/null || true
    pkill -f 'UNIX-CONNECT:/run/appstore/api.sock' 2>/dev/null || true
    pkill -f 'appstore-pair-handler.sh' 2>/dev/null || true
    rm -rf "$RUN_DIR/netns" 2>/dev/null || true
    rm -f "$RUN_DIR/api.sock" "$RUN_DIR/daemon.lock" "$RUN_DIR/supervisor.lock" "$RUN_DIR/pair_session.json" 2>/dev/null || true
}

get_gear_state() {
    local mode="${1:-}"
    local cache_f="$RUN_DIR/gear.cache"
    if [ "$mode" != "--nocache" ] && [ "$mode" != "--strict" ] && [ -s "$cache_f" ]; then
        local now_s mtime_s
        now_s="$(date +%s)"
        mtime_s="$(stat -c '%Y' "$cache_f" 2>/dev/null || echo 0)"
        if [ $((now_s - mtime_s)) -le 2 ]; then
            cat "$cache_f"
            return 0
        fi
    fi
    local gear=""
    if [ -x /usr/local/bin/get-local-dv ]; then
        gear="$(timeout 1 /usr/local/bin/get-local-dv VehicleService VAPI_gear 2>/dev/null | sed -n "s/.*'\([^']*\)'.*/\1/p" | head -n 1 || true)"
        if [ -z "$gear" ] || [ "$gear" = "<invalid>" ]; then
            gear="$(timeout 1 /usr/local/bin/get-local-dv CenterDisplay GUI_shiftState 2>/dev/null | sed -n "s/.*'\([^']*\)'.*/\1/p" | head -n 1 || true)"
        fi
        if [ "$mode" = "--strict" ]; then
            if [ -z "$gear" ] || [ "$gear" = "<invalid>" ]; then
                echo "UNKNOWN"
                return 0
            fi
        fi
    fi
    if [ -z "$gear" ]; then gear="P"; fi
    printf '%s\n' "$gear" > "${cache_f}.tmp.$$" 2>/dev/null && mv -f "${cache_f}.tmp.$$" "$cache_f" 2>/dev/null || true
    echo "$gear"
}

cmd_check_park() {
    local mode="${1:-}"
    local gear
    if [ "$mode" = "--strict" ]; then
        gear="$(get_gear_state --strict)"
        case "$gear" in
            P|Park|PARK)
                echo "PARK ($gear)"
                return 0
                ;;
            *)
                echo "NOT_PARK ($gear)" >&2
                return 1
                ;;
        esac
    fi
    gear="$(get_gear_state)"
    case "$gear" in
        P|Park|PARK|"<invalid>"|"")
            echo "PARK ($gear)"
            return 0
            ;;
        *)
            echo "NOT_PARK ($gear)" >&2
            return 1
            ;;
    esac
}

collect_lan_candidates_tsv() {
    local raw=""
    if [ -n "${PLAIDBOX_MOCK_IP_ADDR_FILE:-}" ] && [ -r "${PLAIDBOX_MOCK_IP_ADDR_FILE}" ]; then
        raw="$(cat "${PLAIDBOX_MOCK_IP_ADDR_FILE}" 2>/dev/null || true)"
    else
        raw="$(ip -4 -o addr show scope global 2>/dev/null || true)"
    fi
    [ -n "$raw" ] || return 0
    printf '%s\n' "$raw" | awk '
    {
        iface = $2;
        sub(/:.*/, "", iface);
        ip = "";
        for (i = 1; i <= NF; i++) {
            if ($i == "inet" && (i + 1) <= NF) {
                ip = $(i + 1);
                sub(/\/.*/, "", ip);
                break;
            }
        }
        if (ip == "") next;
        # Always exclude loopback, link-local, and Tesla internal eth0/APE/Gateway/IC bus (192.168.90.0/22)
        if (ip ~ /^127\./ || ip ~ /^169\.254\./ || ip ~ /^192\.168\.9[0-3]\./) next;
        # Exclude cellular CGNAT modems and virtual/container/diagnostic links unreachable from phone LAN
        if (iface ~ /^(lo|wwan|rmnet|ccmni|pdp|docker|br-|veth|virbr|doip|tunl|sit|can|vcan)/) next;
        if (seen[ip]++) next;
        prio = 50;
        lbl = "有线网络";
        if (iface ~ /^(wlan|wl|ap|uap)/) { prio = 10; lbl = "Wi-Fi / 热点"; }
        else if (iface ~ /^zt/) { prio = 20; lbl = "ZeroTier 组网"; }
        else if (iface ~ /^tailscale/) { prio = 30; lbl = "Tailscale 组网"; }
        else if (iface ~ /^(usb|enx|eth[1-9])/) { prio = 40; lbl = "外接网卡"; }
        printf "%02d\t%s\t%s\t%s\n", prio, ip, iface, lbl;
    }' | sort -t$'\t' -k1,1n -k2,2
}

cmd_lan_ip() {
    local ipaddr
    ipaddr="$(collect_lan_candidates_tsv | awk -F'\t' 'NR==1 {print $2}')"
    [ -n "$ipaddr" ] || ipaddr="127.0.0.1"
    echo "$ipaddr"
}

cmd_pair_urls_json() {
    local port="${1:-49510}"
    local tok="${2:-}"
    local tsv
    tsv="$(collect_lan_candidates_tsv)"
    if [ -z "$tsv" ]; then
        jq -nc '{lan_ip:"", url:"", no_lan:true, candidates:[]}'
        return 0
    fi
    printf '%s\n' "$tsv" | jq -Rsc --arg port "$port" --arg tok "$tok" '
        split("\n")
        | map(select(length > 0) | split("\t"))
        | map(select(length >= 4) | {
            ip: .[1],
            iface: .[2],
            label: .[3],
            url: ("http://" + .[1] + ":" + $port + "/pair?t=" + $tok)
        })
        | {
            lan_ip: (.[0].ip // ""),
            url: (.[0].url // ""),
            no_lan: (length == 0),
            candidates: .
        }'
}

# --- Subsystem A: Boot Autostart + USB Physical Kill-Switch + 2/2 Bootloop Circuit Breaker ---
check_usb_safe_mode() {
    # Fast O(1) root-only check (< 5ms, 100% Dashcam ecryptfs/exfat-fuse safe).
    # NEVER runs recursive `find` over /mnt or /media!
    local mode="${1:-normal}"
    local d fn
    for d in /media /media/* /mnt/usb /mnt/usb[-_0-9]* /mnt/media/* /run/media/* /run/media/*/*; do
        [ -d "$d" ] || continue
        case "$d" in
            *dashcam*|*ecryptfs*|*crypto*|*TeslaCam*|*lightshow*|*LightShow*|*update*) continue ;;
        esac
        for fn in PLAIDBOX_SAFE_MODE PLAIDBOX_SAFE_MODE.txt plaidbox_safe_mode plaidbox_safe_mode.txt; do
            if timeout 1 test -e "$d/$fn" 2>/dev/null; then
                echo "$d/$fn"
                return 0
            fi
        done
    done

    # 2) Early-boot fallback ONLY (never during interactive enable or when mounterd/FUSE USB is already mounted)
    if [ "$mode" != "early-boot" ]; then
        return 1
    fi
    if pgrep -x mounterd >/dev/null 2>&1 || grep -qE ' /mnt/(usb|dashcam|crypto)|fuse' /proc/mounts 2>/dev/null; then
        return 1
    fi

    local bdev devname partpath probe
    for bdev in /sys/block/sd*; do
        [ -d "$bdev" ] || continue
        [ "$(cat "$bdev/removable" 2>/dev/null || echo 0)" = "1" ] || continue
        devname="$(basename "$bdev")"
        local parts=()
        for p in /dev/"${devname}"[0-9]*; do
            if [ -b "$p" ]; then parts+=("$p"); fi
        done
        if [ "${#parts[@]}" -eq 0 ] && [ -b "/dev/$devname" ]; then
            parts+=("/dev/$devname")
        fi
        for partpath in "${parts[@]}"; do
            if awk -v d="$partpath" '$1 == d {found=1; exit} END {exit !found}' /proc/mounts; then
                continue
            fi
            probe="$RUN_DIR/usb-probe-$$"
            mkdir -p "$probe"
            if timeout 2 mount -o ro,nosuid,nodev,noexec "$partpath" "$probe" 2>/dev/null; then
                local hit=""
                for fn in PLAIDBOX_SAFE_MODE PLAIDBOX_SAFE_MODE.txt plaidbox_safe_mode plaidbox_safe_mode.txt; do
                    if timeout 1 test -e "$probe/$fn" 2>/dev/null; then
                        hit="$fn"
                        break
                    fi
                done
                umount "$probe" 2>/dev/null || umount -l "$probe" 2>/dev/null || true
                rmdir "$probe" 2>/dev/null || true
                if [ -n "$hit" ]; then
                    echo "${partpath}:/${hit}"
                    return 0
                fi
            else
                rmdir "$probe" 2>/dev/null || true
            fi
        done
    done
    return 1
}

check_usb_reset_breaker() {
    # Fast O(1) root-only check for physical USB recovery flag (PLAIDBOX_RESET / PLAIDBOX_FORCE).
    # Allows USB-only owners to reset a tripped 2/2 circuit breaker without interactive SSH.
    local d fn
    for d in /media /media/* /mnt/usb /mnt/usb[-_0-9]* /mnt/media/* /run/media/* /run/media/*/*; do
        [ -d "$d" ] || continue
        case "$d" in
            *dashcam*|*ecryptfs*|*crypto*|*TeslaCam*|*lightshow*|*LightShow*|*update*) continue ;;
        esac
        for fn in PLAIDBOX_RESET PLAIDBOX_RESET.txt plaidbox_reset plaidbox_reset.txt PLAIDBOX_FORCE PLAIDBOX_FORCE.txt; do
            if timeout 1 test -e "$d/$fn" 2>/dev/null; then
                echo "$d/$fn"
                return 0
            fi
        done
    done
    return 1
}

consume_usb_reset_flag() {
    local hit="${1:-}"
    [ -n "$hit" ] || return 0
    mv -f "$hit" "${hit}.done" 2>/dev/null || rm -f "$hit" 2>/dev/null || true
}

get_kernel_boot_id() {
    cat /proc/sys/kernel/random/boot_id 2>/dev/null | tr -d ' \r\n' || echo ""
}

update_autostart_json() {
    local jq_expr="$1"
    shift
    local tmp="${AUTOSTART_FILE}.tmp.$$"
    jq "$@" "$jq_expr" "$AUTOSTART_FILE" > "$tmp" && mv -f "$tmp" "$AUTOSTART_FILE"
    sync || true
}

cmd_confirm_boot_healthy() {
    escape_restricted_cgroup
    ensure_dirs
    local wait_sec="${PLAIDBOX_HEALTH_WAIT:-20}"
    echo "[boot-monitor] $(date -Iseconds) waiting ${wait_sec}s to confirm system health..."
    sleep "$wait_sec"

    local api_ok=0 ui_ok=0 runit_ok=0
    if curl -fsS --max-time 4 -H "X-PlaidBox-Internal: 1" "http://127.0.0.1:49509/api/v2/status?internal=1" 2>/dev/null | jq -e '.ok == true' >/dev/null 2>&1; then
        api_ok=1
    fi
    if pgrep -x Xorg >/dev/null 2>&1 || pgrep -f 'QtCar' >/dev/null 2>&1 || pgrep -f 'qtcar' >/dev/null 2>&1; then
        ui_ok=1
    fi
    if verify_stock_runit_traversal; then
        runit_ok=1
    fi

    if [ "$api_ok" -eq 1 ] && [ "$ui_ok" -eq 1 ] && [ "$runit_ok" -eq 1 ]; then
        update_autostart_json '. + {crash_count:0, safe_mode_tripped:false, usb_safe_mode_detected:false, trip_reason:"", boot_confirmed:true, last_healthy_at:$ts}' \
            --arg ts "$(date -Iseconds)"
        echo "[boot-monitor] $(date -Iseconds) HEALTHY (api=1 ui=1 runit=1): crash_count reset to 0."
    else
        echo "[boot-monitor] $(date -Iseconds) UNHEALTHY (api=${api_ok} ui=${ui_ok} runit=${runit_ok}): preserving crash_count for bootloop breaker." >&2
    fi
}

cmd_boot_enable() {
    escape_restricted_cgroup
    ensure_dirs
    acquire_state_lock
    local now_ts cur_boot_id force=0 arg
    now_ts="$(date -Iseconds)"
    cur_boot_id="$(get_kernel_boot_id)"
    if [ "${PLAIDBOX_FORCE:-0}" = "1" ]; then force=1; fi
    for arg in "$@"; do
        case "$arg" in
            --force) force=1 ;;
        esac
    done

    # 1) USB physical kill-switch has highest priority
    local usb_hit=""
    if [ "$force" -eq 0 ] && usb_hit="$(check_usb_safe_mode early-boot)"; then
        update_autostart_json '. + {safe_mode_tripped:true, usb_safe_mode_detected:true, boot_confirmed:false, last_boot_at:$ts, trip_reason:$r}' \
            --arg ts "$now_ts" \
            --arg r "检测到 U 盘物理安全阀 (${usb_hit})，已跳过开机挂载并保持 100% 原厂系统"
        echo "[PlaidBox SAFE MODE] USB kill-switch detected (${usb_hit}); skipping all overlays."
        return 21
    fi

    # 1b) USB physical recovery reset valve (PLAIDBOX_RESET / PLAIDBOX_FORCE) or explicit --force
    local usb_reset_hit=""
    if [ "$force" -eq 0 ] && usb_reset_hit="$(check_usb_reset_breaker)"; then
        local last_reset_bid
        last_reset_bid="$(jq -r '.last_usb_reset_boot_id // ""' "$AUTOSTART_FILE")"
        if [ -z "$cur_boot_id" ] || [ "$cur_boot_id" != "$last_reset_bid" ]; then
            force=1
            consume_usb_reset_flag "$usb_reset_hit"
            update_autostart_json '. + {crash_count:0, safe_mode_tripped:false, usb_safe_mode_detected:false, trip_reason:"", boot_confirmed:true, last_usb_reset_boot_id:$bid}' \
                --arg bid "$cur_boot_id"
            echo "[PlaidBox RECOVERY] USB reset flag (${usb_reset_hit}) cleared circuit breaker; resuming mount."
        fi
    elif [ "$force" -eq 1 ]; then
        update_autostart_json '. + {crash_count:0, safe_mode_tripped:false, usb_safe_mode_detected:false, trip_reason:"", boot_confirmed:true}'
    fi

    # 2) Respect user autostart toggle (unless explicitly forced)
    local auto_en
    auto_en="$(jq -r 'if .enabled == false then "false" else "true" end' "$AUTOSTART_FILE")"
    if [ "$force" -eq 0 ] && [ "$auto_en" != "true" ]; then
        update_autostart_json '. + {usb_safe_mode_detected:false}'
        echo "[PlaidBox] Autostart disabled by user; skipping boot mount."
        return 22
    fi

    # 3) Check consecutive crash circuit breaker (default 2/2) with kernel boot_id deduplication
    local cur_cnt max_cnt prev_boot_id prev_tripped prev_usb_safe
    cur_cnt="$(jq -r '.crash_count // 0' "$AUTOSTART_FILE")"
    max_cnt="$(jq -r '.max_crashes // 2' "$AUTOSTART_FILE")"
    prev_boot_id="$(jq -r '.last_boot_id // ""' "$AUTOSTART_FILE")"
    prev_tripped="$(jq -r 'if .safe_mode_tripped == true then "true" else "false" end' "$AUTOSTART_FILE")"
    prev_usb_safe="$(jq -r 'if .usb_safe_mode_detected == true then "true" else "false" end' "$AUTOSTART_FILE")"

    # If the previous trip was ONLY caused by a USB safe-mode key that has now been unplugged, auto-clear it
    if [ "$prev_usb_safe" = "true" ] && [ "$cur_cnt" -lt "$max_cnt" ]; then
        prev_tripped="false"
        update_autostart_json '. + {safe_mode_tripped:false, usb_safe_mode_detected:false, trip_reason:""}'
    fi

    if [ "$force" -eq 0 ] && { [ "$prev_tripped" = "true" ] || [ "$cur_cnt" -ge "$max_cnt" ]; }; then
        update_autostart_json '. + {safe_mode_tripped:true, usb_safe_mode_detected:false, boot_confirmed:false, last_boot_at:$ts, trip_reason:$r}' \
            --arg ts "$now_ts" \
            --arg r "连续启动异常熔断 (${cur_cnt}/${max_cnt})，已自动跳过开机挂载以保护原厂车机。在 U 盘根目录新建 PLAIDBOX_RESET 重插或执行 enable --force 即可无损恢复。"
        echo "[PlaidBox CIRCUIT BREAKER] Consecutive crash limit reached (${cur_cnt}/${max_cnt}); skipping all overlays."
        return 20
    fi

    # 4) Increment crash_count at most once per kernel boot_id (repeated USB triggers in one boot are NOT bootloops!)
    local next_cnt
    if [ -n "$cur_boot_id" ] && [ "$cur_boot_id" = "$prev_boot_id" ] && [ "$cur_cnt" -gt 0 ]; then
        next_cnt="$cur_cnt"
    else
        next_cnt=$((cur_cnt + 1))
    fi
    update_autostart_json '. + {crash_count:$c, safe_mode_tripped:false, usb_safe_mode_detected:false, trip_reason:"", boot_confirmed:false, last_boot_at:$ts, last_boot_id:$bid}' \
        --argjson c "$next_cnt" --arg ts "$now_ts" --arg bid "$cur_boot_id"

    # 5) Activate Pure-Chromium overlays & native runit-supervised daemon (which adopts statusbar & L4 services)
    mark_lifecycle_transition
    cleanup_legacy_native_mounts
    snapshot_stock_once
    sync_webapps
    start_daemon
    delegate_or_run_subreaper_adopt

    # 6) Spawn detached post-boot stability monitor (20s) in root cgroup to clear crash_count once healthy
    (
        APPSTORE_LOCK_HELD=0
        export APPSTORE_LOCK_HELD
        exec </dev/null >> "$BOOT_LOG" 2>&1 6>&- 7>&- 8>&- 9>&-
        setsid /bin/bash "$STORE_DIR/bin/appstore-ctl.sh" confirm-boot-healthy &
    )
    echo "PlaidBox v${CUR_VER} boot-enabled (attempt ${next_cnt}/${max_cnt}; 20s stability monitor started)."
}

cmd_autostart_json() {
    ensure_dirs
    local usb_hit="" usb_now="false"
    if usb_hit="$(check_usb_safe_mode)"; then
        usb_now="true"
    fi
    local st
    st="$(cat "$AUTOSTART_FILE")"
    jq -n --argjson a "$st" --argjson un "$usb_now" --arg uh "$usb_hit" \
        --arg hook "$STORE_DIR/bin/plaidbox-boot-hook.sh" \
        '{ok:true, autostart:($a + {usb_present_now:$un, usb_flag_path:$uh}), boot_hook_path:$hook}'
}

cmd_autostart_set() {
    ensure_dirs
    acquire_state_lock
    local req="${1:-}"
    local has_en has_mc has_reset en mc reset
    has_en="$(jq -r 'has("enabled")' "$req")"
    has_mc="$(jq -r 'has("max_crashes")' "$req")"
    has_reset="$(jq -r 'if .reset_breaker == true then "true" else "false" end' "$req")"

    if [ "$has_en" = "true" ]; then
        en="$(jq -r 'if .enabled == true then "true" else "false" end' "$req")"
        update_autostart_json '.enabled = $e' --argjson e "$en"
    fi
    if [ "$has_mc" = "true" ]; then
        mc="$(jq -r '.max_crashes | tonumber | floor' "$req" 2>/dev/null || echo 2)"
        [ "$mc" -ge 1 ] && [ "$mc" -le 5 ] || mc=2
        update_autostart_json '.max_crashes = $m' --argjson m "$mc"
    fi
    if [ "$has_reset" = "true" ]; then
        update_autostart_json '. + {crash_count:0, safe_mode_tripped:false, usb_safe_mode_detected:false, trip_reason:"", boot_confirmed:true}'
    fi

    local out
    out="$(cmd_autostart_json)"
    echo "$out" | jq '. + {message:"开机自动激活与防变砖安全阀设置已保存"}'
}

delegate_or_run_subreaper_adopt() {
    if is_under_subreaper; then
        sync_services
        sync_switches
        start_statusbar
        return 0
    fi
    if is_daemon_live; then
        local was_locked="${APPSTORE_LOCK_HELD:-0}"
        if [ "$was_locked" = "1" ]; then
            exec 9>&- 2>/dev/null || true
            export APPSTORE_LOCK_HELD=0
        fi
        local adopted=0 _at
        for _at in 1 2; do
            if curl -fsS --max-time 95 -X POST "http://127.0.0.1:49509/api/v2/internal/adopt-runtime?sync=1" >/dev/null 2>&1; then
                adopted=1
                break
            fi
            sleep 0.3
        done
        if [ "$was_locked" = "1" ]; then
            acquire_state_lock
        fi
        if [ "$adopted" -eq 1 ]; then
            return 0
        fi
    fi
    sync_services
    sync_switches
    start_statusbar
}

cmd_enable() {
    escape_restricted_cgroup
    ensure_dirs
    acquire_state_lock
    local force=0 skip_usb=0 arg
    if [ "${PLAIDBOX_FORCE:-0}" = "1" ]; then force=1; fi
    if [ "${PLAIDBOX_SKIP_USB_SAFE_CHECK:-0}" = "1" ]; then skip_usb=1; fi
    for arg in "$@"; do
        case "$arg" in
            --force)          force=1 ;;
            --skip-usb-check) skip_usb=1 ;;
        esac
    done
    if [ "$force" -eq 1 ]; then
        update_autostart_json '. + {crash_count:0, safe_mode_tripped:false, usb_safe_mode_detected:false, trip_reason:"", boot_confirmed:true, last_healthy_at:$ts}' \
            --arg ts "$(date -Iseconds)"
    else
        if [ "$skip_usb" -eq 0 ]; then
            local usb_hit=""
            if usb_hit="$(check_usb_safe_mode normal)"; then
                update_autostart_json '. + {safe_mode_tripped:true, usb_safe_mode_detected:true, trip_reason:$r}' \
                    --arg r "检测到 U 盘物理安全阀 (${usb_hit})，已跳过挂载。拔出 U 盘或使用 enable --force 恢复。"
                echo "[PlaidBox SAFE MODE] USB kill-switch active (${usb_hit}); refusing to mount without --force."
                return 21
            fi
        fi
        local usb_reset_hit=""
        if usb_reset_hit="$(check_usb_reset_breaker)"; then
            consume_usb_reset_flag "$usb_reset_hit"
            update_autostart_json '. + {crash_count:0, safe_mode_tripped:false, usb_safe_mode_detected:false, trip_reason:"", boot_confirmed:true, last_healthy_at:$ts}' \
                --arg ts "$(date -Iseconds)"
            echo "[PlaidBox RECOVERY] USB reset flag (${usb_reset_hit}) cleared circuit breaker."
        fi
        local tripped prev_usb_safe cur_cnt max_cnt
        tripped="$(jq -r 'if .safe_mode_tripped == true then "true" else "false" end' "$AUTOSTART_FILE")"
        prev_usb_safe="$(jq -r 'if .usb_safe_mode_detected == true then "true" else "false" end' "$AUTOSTART_FILE")"
        cur_cnt="$(jq -r '.crash_count // 0' "$AUTOSTART_FILE")"
        max_cnt="$(jq -r '.max_crashes // 2' "$AUTOSTART_FILE")"
        if [ "$prev_usb_safe" = "true" ] && [ "$cur_cnt" -lt "$max_cnt" ]; then
            tripped="false"
            update_autostart_json '. + {safe_mode_tripped:false, usb_safe_mode_detected:false, trip_reason:""}'
        fi
        if [ "$tripped" = "true" ]; then
            echo "[PlaidBox SAFE MODE] Breaker is tripped; refusing to mount without --force (or USB PLAIDBOX_RESET)."
            return 20
        fi
    fi
    mark_lifecycle_transition
    cleanup_legacy_native_mounts
    snapshot_stock_once
    if [ ! -d "$RUN_DIR/merged-webapps/tesla.photobooth" ]; then
        install_popup_step "• 正在构建原厂与商店零补丁内存层..." "#94a3b8"
    fi
    sync_webapps
    purge_stale_jobs_all
    install_popup_step "• 正在启动本地守护进程与顶栏服务..." "#94a3b8"
    start_daemon
    delegate_or_run_subreaper_adopt
    echo "PlaidBox v${CUR_VER} enabled (Multi-Surface zero-patch RAM overlays + runit S3 survival + L1-L4 engine active)."
}

cmd_adopt_runtime() {
    escape_restricted_cgroup
    ensure_dirs fast
    acquire_state_lock
    setup_runit_persistence
    if ! is_mounted /usr/tesla/UI/assets/web-apps || ! is_mounted /etc/sandbox.d/vars; then
        snapshot_stock_once
        sync_webapps
    fi
    sync_services
    sync_switches
    start_statusbar
}

cmd_ensure_services_fast() {
    ensure_dirs fast
    local need_heal=0
    if ! is_mounted /usr/tesla/UI/assets/web-apps || ! is_mounted /etc/sandbox.d/vars; then
        need_heal=1
    fi
    if [ "$need_heal" -eq 0 ] && [ -f "$INSTALLED_FILE" ]; then
        local aid app_dir pfile pid
        while IFS= read -r aid; do
            [ -n "$aid" ] || continue
            app_dir="$WEBAPPS_DIR/$aid"
            [ -d "$app_dir" ] || app_dir="$SERVICES_DIR/$aid"
            [ -f "$app_dir/service/run" ] || continue
            pfile="$RUN_DIR/services/$aid/service.pid"
            if [ ! -f "$pfile" ]; then
                need_heal=1
                break
            fi
            pid="$(cat "$pfile" 2>/dev/null || true)"
            if [ -z "$pid" ] || ! kill -0 "$pid" 2>/dev/null; then
                need_heal=1
                break
            fi
        done < <(jq -r 'to_entries[] | select(.value.permission_level == "L4" and (.value.switch_enabled != false or .key == "tesla.toolbox" or .value.switch_meta.keep_service_on_switch_off == true)) | .key' "$INSTALLED_FILE" 2>/dev/null || true)
    fi
    if [ "$need_heal" -eq 1 ]; then
        cmd_adopt_runtime
    fi
}

cmd_on_s3_resume() {
    local wave="${1:-fast}"
    escape_restricted_cgroup
    ensure_dirs fast
    acquire_state_lock
    mark_lifecycle_transition
    setup_runit_persistence
    if ! is_mounted /usr/tesla/UI/assets/web-apps || ! is_mounted /etc/sandbox.d/vars; then
        snapshot_stock_once
        sync_webapps
    fi
    sync_services
    sync_switches
    start_statusbar
    # Notify every running L4 companion service (ZeroTier, Tailscale, etc.) to refresh post-S3 network sockets
    local sd now_s
    now_s="$(date +%s)"
    if [ -d "$RUN_DIR/services" ]; then
        for sd in "$RUN_DIR/services"/*; do
            [ -d "$sd" ] || continue
            printf '%s:%s\n' "$wave" "$now_s" > "$sd/s3_resume" 2>/dev/null || true
            printf '%s\n' "$now_s" > "$sd/wake" 2>/dev/null || true
        done
    fi
}

cmd_sync() {
    ensure_dirs
    acquire_state_lock
    mark_lifecycle_transition
    snapshot_stock_once
    sync_webapps
    start_daemon
    delegate_or_run_subreaper_adopt
    echo "PlaidBox overlays synchronized."
}

cmd_disable() {
    acquire_state_lock
    mark_lifecycle_transition
    clear_pending_ui_reload
    stop_statusbar
    stop_daemon
    clear_stale_pair_fw_rules
    stop_all_services
    cleanup_legacy_native_mounts
    unmount_all_layers /etc/sandbox.d/vars || true
    unmount_all_layers /usr/tesla/UI/assets/web-apps || true

    local stock_still_mounted=0
    for sdir in "$RUN_DIR/stock/web-apps" "$RUN_DIR/stock/sandbox-vars"; do
        if ! unmount_all_layers "$sdir"; then
            echo "[ERROR] cmd_disable: $sdir still mounted; refusing rm -rf $RUN_DIR to protect stock files" >&2
            stock_still_mounted=1
        fi
    done
    if [ "$stock_still_mounted" -ne 0 ]; then
        return 1
    fi
    rm -rf "$RUN_DIR" 2>/dev/null || { sleep 0.3; rm -rf "$RUN_DIR" 2>/dev/null || true; }
    echo "PlaidBox disabled: all RAM bind mounts, statusbar & companion services removed, system restored to 100% stock."
}

cmd_sources_json() {
    ensure_dirs fast
    local out='[]'
    while IFS= read -r src; do
        local sid count=0
        sid="$(echo "$src" | jq -r '.id')"
        if [ -f "$CACHE_DIR/repos/$sid/index.json" ]; then
            count="$(jq '.packages | length' "$CACHE_DIR/repos/$sid/index.json" 2>/dev/null || echo 0)"
        fi
        out="$(echo "$out" | jq --argjson s "$src" --argjson c "$count" '. + [$s + {package_count:$c}]')"
    done < <(jq -c '.sources[]' "$SOURCES_FILE")
    jq -n --argjson sources "$out" '{ok:true, sources:$sources}'
}

cmd_source_add() {
    ensure_dirs
    acquire_state_lock
    local req="${1:-}"
    local url name sid
    url="$(jq -r '.url // ""' "$req")"
    name="$(jq -r '.name // ""' "$req")"
    sid="$(jq -r '.id // ""' "$req")"
    [[ "$url" =~ ^(https?://|file://) ]] || die_json 1 "软件源地址必须以 https://、http:// 或 file:// 开头"

    # Allow updating official URL explicitly if id == official
    if [ "$sid" = "official" ]; then
        local tmp="${SOURCES_FILE}.tmp.$$"
        jq --arg u "$url" '.sources |= map(if .id == "official" then . + {url:$u} else . end)' "$SOURCES_FILE" > "$tmp" && mv -f "$tmp" "$SOURCES_FILE"
        if sync_one_source "official"; then
            jq -n --arg id "official" '{ok:true, id:$id, message:"官方源地址已更新并验签同步完成"}'
            return 0
        else
            local err
            err="$(jq -r '.sources[] | select(.id=="official") | .last_status' "$SOURCES_FILE")"
            die_json 1 "官方源同步失败: $err"
        fi
    fi

    # Fetch remote index + optional signature once with bounded timeout (<= 25s) and reuse in sync_one_source
    local tmpd
    tmpd="$(mktemp -d /run/appstore/addsrc.XXXXXX)"
    if ! fetch_index_fast "$url" "$tmpd/index.json" 5242880; then
        rm -rf "$tmpd"
        die_json 1 "无法连接软件源地址（超时或不可达）: $url"
    fi
    if ! jq -e '.schema == "tesla-appstore-index/v2" and (.packages | type == "array")' "$tmpd/index.json" >/dev/null 2>&1; then
        rm -rf "$tmpd"
        die_json 1 "该地址不是有效的 TeslaRepoIndex v2 (index.json)"
    fi
    fetch_index_fast "${url}.sig" "$tmpd/index.json.sig" 4096 || true

    local r_id r_name
    r_id="$(jq -r '.repo.id // ""' "$tmpd/index.json")"
    r_name="$(jq -r '.repo.name // ""' "$tmpd/index.json")"
    [ -n "$sid" ] || sid="$r_id"
    [ -n "$sid" ] || sid="repo-$(printf '%s' "$url" | sha256sum | cut -c1-8)"
    sid="$(printf '%s' "$sid" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9._-]/-/g')"
    [ "$sid" != "official" ] || sid="custom-official"
    valid_id "$sid" || { rm -rf "$tmpd"; die_json 1 "无效的源 ID: $sid"; }
    [ -n "$name" ] || name="${r_name:-$sid}"

    local tmp="${SOURCES_FILE}.tmp.$$"
    jq --arg id "$sid" --arg name "$name" --arg url "$url" '
        .sources = ([.sources[] | select(.id != $id)] + [{
            id: $id, name: $name, url: $url, fallback: "",
            trust_level: "unverified", pinned_pubkey_sha256: "",
            enabled: true, priority: 50, last_sync: "", last_status: "syncing", sync_mode: "remote"
        }])
    ' "$SOURCES_FILE" > "$tmp" && mv -f "$tmp" "$SOURCES_FILE"

    if sync_one_source "$sid" "" "$tmpd"; then
        rm -rf "$tmpd"
        local added
        added="$(jq -c --arg id "$sid" '.sources[] | select(.id == $id)' "$SOURCES_FILE")"
        jq -n --argjson src "$added" '{ok:true, source:$src, message:("已添加并同步软件源：" + $src.name + " (" + $src.last_status + ")")}'
    else
        rm -rf "$tmpd"
        local err
        err="$(jq -r --arg id "$sid" '.sources[] | select(.id==$id) | .last_status' "$SOURCES_FILE")"
        die_json 1 "软件源验签或同步失败：$err"
    fi
}

cmd_source_toggle() {
    ensure_dirs
    acquire_state_lock
    local req="${1:-}"
    local sid en
    sid="$(jq -r '.id // ""' "$req")"
    en="$(jq -r 'if .enabled == true then "true" else "false" end' "$req")"
    [ "$sid" != "official" ] || [ "$en" = "true" ] || die_json 1 "官方精选源为核心源，不可停用"
    local tmp="${SOURCES_FILE}.tmp.$$"
    jq --arg id "$sid" --argjson en "$en" '.sources |= map(if .id == $id then .enabled = $en else . end)' "$SOURCES_FILE" > "$tmp" && mv -f "$tmp" "$SOURCES_FILE"
    jq -n --arg id "$sid" --argjson en "$en" '{ok:true, id:$id, enabled:$en, message:"软件源状态已更新"}'
}

cmd_source_remove() {
    ensure_dirs
    acquire_state_lock
    local req="${1:-}"
    local sid
    sid="$(jq -r '.id // ""' "$req")"
    [ "$sid" != "official" ] || die_json 1 "官方精选源不可移除"
    valid_id "$sid" || die_json 1 "无效源 ID"
    local tmp="${SOURCES_FILE}.tmp.$$"
    jq --arg id "$sid" '.sources |= map(select(.id != $id))' "$SOURCES_FILE" > "$tmp" && mv -f "$tmp" "$SOURCES_FILE"
    rm -rf "$CACHE_DIR/repos/$sid" "$CACHE_DIR/icons/$sid"
    mirror_repo_icons
    jq -n --arg id "$sid" '{ok:true, id:$id, message:"已移除软件源（已安装的应用仍保留在车机内）"}'
}

cmd_sync_sources() {
    ensure_dirs fast
    local req="${1:-}"
    local target_id="" is_auto="false"
    if [ -n "$req" ] && [ -f "$req" ]; then
        target_id="$(jq -r '.id // ""' "$req" 2>/dev/null || true)"
        is_auto="$(jq -r 'if .auto == true then "true" else "false" end' "$req" 2>/dev/null || echo "false")"
    fi

    # Serialize source syncs via dedicated sources-sync.lock (NOT state.lock!)
    # so user actions (switches, prefs, install/uninstall) NEVER block on network I/O.
    local sync_lock="$RUN_DIR/sources-sync.lock"
    mkdir -p "$RUN_DIR"
    chmod 755 "$RUN_DIR" 2>/dev/null || true
    exec 8>"$sync_lock"
    if ! flock -x -n 8; then
        if [ "$is_auto" = "true" ] && [ -z "$target_id" ]; then
            if flock -s -w 35 8; then
                flock -u 8 2>/dev/null || true
                cmd_bootstrap_json | jq '{ok:true, coalesced:true, synced:(.sources | map(select(.enabled == true)) | length), failed:0, cached_offline:(.sources | map(select(.enabled == true and ((.last_status // "") | contains("远端暂不可达")))) | length), sources:(.sources // []), bootstrap:., message:"已同步最新软件源"}'
                return 0
            fi
            jq -n '{ok:true, skipped:true, reason:"sync_busy", message:"后台正在同步软件源"}'
            return 0
        fi
        if ! try_acquire_or_heal_flock "$sync_lock" 8 "*appstore-ctl.sh*"; then
            flock -x -w 35 8 || die_json 49 "软件源同步任务繁忙，请稍候几秒再试"
        fi
    fi

    local pdir
    pdir="$(mktemp -d /run/appstore/syncbatch.XXXXXX)"
    local pids=() sids=() sid
    while IFS= read -r sid; do
        [ -n "$sid" ] || continue
        if [ -n "$target_id" ] && [ "$sid" != "$target_id" ]; then
            continue
        fi
        sids+=("$sid")
        ( exec 8>&-; sync_one_source "$sid" "$pdir/${sid}.json" ) &
        pids+=("$!")
    done < <(jq -r '.sources[] | select(.enabled == true) | .id' "$SOURCES_FILE")

    local ok_cnt=0 fail_cnt=0 pid
    if [ "${#pids[@]}" -gt 0 ]; then
        for pid in "${pids[@]}"; do
            [ -n "$pid" ] || continue
            if wait "$pid"; then
                ok_cnt=$((ok_cnt + 1))
            else
                fail_cnt=$((fail_cnt + 1))
            fi
        done
    fi

    # Collect per-source status patches before acquiring short state.lock commit
    local patches_arr='[]' pf off_cnt=0
    for pf in "$pdir"/*.json; do
        [ -s "$pf" ] || continue
        patches_arr="$(jq -nc --argjson a "$patches_arr" --argjson b "$(cat "$pf")" '$a + [$b]')"
    done
    rm -rf "$pdir"
    off_cnt="$(echo "$patches_arr" | jq '[.[] | select((.last_status // "") | contains("远端暂不可达"))] | length' 2>/dev/null || echo 0)"

    # Short state.lock critical section (~15ms): merge status into sources.json, clean removed sources, mirror icons
    (
        acquire_state_lock
        if [ "$patches_arr" != "[]" ]; then
            local stmp="${SOURCES_FILE}.tmp.$$"
            jq --argjson ps "$patches_arr" '
                ($ps | map({key:.id, value:.}) | from_entries) as $pm |
                .sources |= map(
                    if ($pm[.id] // null) != null then
                        ($pm[.id]) as $u |
                        . + {
                            last_status: $u.last_status
                        }
                        + (if ($u.last_sync // "") != "" then {last_sync:$u.last_sync} else {} end)
                        + (if ($u.trust_level // "") != "" then {trust_level:$u.trust_level} else {} end)
                        + (if ($u.pinned_pubkey_sha256 // "") != "" then {pinned_pubkey_sha256:$u.pinned_pubkey_sha256} else {} end)
                        + (if ($u.sync_mode // "") != "" then {sync_mode:$u.sync_mode} else {} end)
                        + (if (.name == "" or .name == .id) and (($u.name_remote // "") != "") then {name:$u.name_remote} else {} end)
                    else . end
                )
            ' "$SOURCES_FILE" > "$stmp" && mv -f "$stmp" "$SOURCES_FILE"
        fi
        local chk_sid
        for chk_sid in "${sids[@]+"${sids[@]}"}"; do
            [ -n "$chk_sid" ] || continue
            if ! jq -e --arg id "$chk_sid" '.sources[] | select(.id == $id)' "$SOURCES_FILE" >/dev/null 2>&1; then
                rm -rf "$CACHE_DIR/repos/$chk_sid" "$CACHE_DIR/icons/$chk_sid"
            fi
        done
        mirror_repo_icons
    )

    flock -u 8 2>/dev/null || true

    local msg
    if [ "$ok_cnt" -gt 0 ] && [ "$off_cnt" -eq "$ok_cnt" ] && [ "$fail_cnt" -eq 0 ]; then
        msg="当前网络暂不可达，已加载本地缓存源"
    elif [ "$fail_cnt" -gt 0 ]; then
        msg="已并发同步 ${ok_cnt} 个软件源，${fail_cnt} 个失败"
    else
        msg="已并发同步 ${ok_cnt} 个软件源"
    fi

    cmd_bootstrap_json | jq --argjson okc "$ok_cnt" --argjson fc "$fail_cnt" --argjson offc "$off_cnt" --arg msg "$msg" \
        '{ok:true, synced:$okc, failed:$fc, cached_offline:$offc, sources:(.sources // []), bootstrap:., message:$msg}'
}

cmd_catalog_json() {
    ensure_dirs fast
    # Fast mtime+size RAM cache: avoids recomputing SemVer/compat when sources & installed are unchanged
    local ckey
    ckey="${CUR_VER}|$(stat -c '%n=%Y:%s' "$INSTALLED_FILE" "$MOCK_PROFILE_FILE" "$DETECTED_PROFILE_FILE" "$CACHE_DIR"/repos/*/index.json "$WEBAPPS_DIR"/*/tpkg.json "$SERVICES_DIR"/*/tpkg.json 2>/dev/null | tr '\n' ';')|$(jq -c '[.sources[] | {id,enabled,priority,trust_level,pinned_pubkey_sha256,name}]' "$SOURCES_FILE" 2>/dev/null || true)"
    if [ -s "$RUN_DIR/catalog.cache.json" ] && [ -f "$RUN_DIR/catalog.cache.key" ]; then
        if [ "$(cat "$RUN_DIR/catalog.cache.key" 2>/dev/null || true)" = "$ckey" ]; then
            cat "$RUN_DIR/catalog.cache.json"
            return 0
        fi
    fi

    local vprof
    vprof="$(detect_vehicle_profile)"
    local official_ids='[]'
    local official_hero='null'
    if [ -f "$CACHE_DIR/repos/official/index.json" ]; then
        official_ids="$(jq '[.packages[].app_id]' "$CACHE_DIR/repos/official/index.json" 2>/dev/null || echo '[]')"
        official_hero="$(jq -c '.hero // null' "$CACHE_DIR/repos/official/index.json" 2>/dev/null || echo 'null')"
    fi
    if [ "$official_hero" = "null" ] && [ -f "$REL_DIR/builtin/official-index.json" ]; then
        official_hero="$(jq -c '.hero // null' "$REL_DIR/builtin/official-index.json" 2>/dev/null || echo 'null')"
    fi

    local cdir
    cdir="$(mktemp -d /run/appstore/cat.XXXXXX)"
    : > "$cdir/arrays.ndjson"
    while IFS= read -r src; do
        local sid sname strust spinned
        sid="$(echo "$src" | jq -r '.id')"
        sname="$(echo "$src" | jq -r '.name')"
        strust="$(echo "$src" | jq -r '.trust_level')"
        spinned="$(echo "$src" | jq -r '.pinned_pubkey_sha256 // ""')"
        local idxf="$CACHE_DIR/repos/$sid/index.json"
        [ -f "$idxf" ] || continue

        jq -c \
            --arg sid "$sid" --arg sname "$sname" --arg strust "$strust" --arg spinned "$spinned" \
            --arg cur_store_ver "$CUR_VER" \
            --argjson off_ids "$official_ids" \
            --argjson inst "$(cat "$INSTALLED_FILE")" \
            --argjson vprof "$vprof" \
            '
            def ver_parts:
                (tostring | ltrimstr("v") | ltrimstr("V") | split("-") as $sp |
                 ($sp[0] | split(".") | map(tonumber? // 0)) as $nums |
                 { nums: $nums, pre: ($sp[1:] | join("-")) });
            def ver_sort_key:
                ver_parts as $p |
                [ ($p.nums[0] // 0), ($p.nums[1] // 0), ($p.nums[2] // 0), ($p.nums[3] // 0),
                  (if $p.pre == "" then 1 else 0 end), $p.pre ];
            def ver_cmp($a; $b):
                ($a | ver_parts) as $pa | ($b | ver_parts) as $pb |
                ([($pa.nums|length), ($pb.nums|length)] | max) as $n |
                (reduce range(0; $n) as $i (0; if . != 0 then . else (($pa.nums[$i] // 0) - ($pb.nums[$i] // 0)) end)) as $nc |
                if $nc != 0 then $nc
                elif ($pa.pre == "" and $pb.pre != "") then 1
                elif ($pa.pre != "" and $pb.pre == "") then -1
                elif $pa.pre == $pb.pre then 0
                elif $pa.pre > $pb.pre then 1 else -1 end;
            def eval_compat($p; $vp):
                ($p.compatibility // {}) as $c |
                ($c.platforms // ["infoz","ice"]) as $plats |
                ($c.fw_min // "") as $fw_min |
                ($c.fw_max // "") as $fw_max |
                ($c.min_chromium // 0) as $min_ch |
                ($c.vehicles // ["3","y","s","x","ct"]) as $vehs |
                ($c.orientations // ["landscape","portrait"]) as $oris |
                (($plats | length == 0) or ($plats | index($vp.platform) != null)) as $ok_plat |
                (($fw_min == "") or (ver_cmp($vp.firmware_version; $fw_min) >= 0)) as $ok_fwmin |
                (($fw_max == "") or (ver_cmp($vp.firmware_version; $fw_max) <= 0)) as $ok_fwmax |
                (($min_ch <= 0) or (($vp.chromium_major // 136) >= $min_ch)) as $ok_ch |
                (($vehs | length == 0) or ($vehs | index($vp.vehicle_model) != null)) as $ok_veh |
                (($oris | length == 0) or ($oris | index($vp.screen_orientation) != null)) as $ok_ori |
                ([
                    {item:"处理器平台", ok:$ok_plat, detail:(if $ok_plat then ("支持 " + $vp.platform) else ("仅支持 " + ($plats|join("/")) + "，当前为 " + $vp.platform) end)},
                    {item:"固件版本范围", ok:($ok_fwmin and $ok_fwmax), detail:(
                        if ($fw_min == "" and $fw_max == "") then "不限固件版本"
                        elif ($ok_fwmin and $ok_fwmax) then ("当前 v" + $vp.firmware_version + " 符合 " + (if $fw_min != "" then (">=" + $fw_min) else "" end) + (if $fw_max != "" then (" <=" + $fw_max) else "" end))
                        elif ($ok_fwmin | not) then ("需固件 >= " + $fw_min + "，当前 v" + $vp.firmware_version)
                        else ("最高支持 <= " + $fw_max + "，当前 v" + $vp.firmware_version) end
                    )},
                    {item:"Chromium 内核", ok:$ok_ch, detail:(if $min_ch <= 0 then "无最低内核要求" elif $ok_ch then ("Chromium " + ($vp.chromium_major|tostring) + " >= " + ($min_ch|tostring)) else ("需 Chromium >= " + ($min_ch|tostring) + "，当前 " + ($vp.chromium_major|tostring)) end)},
                    {item:"车型与屏幕方向", ok:($ok_veh and $ok_ori), detail:(if ($ok_veh and $ok_ori) then ("Model " + ($vp.vehicle_model|ascii_upcase) + " · " + $vp.screen_orientation) else ("要求 " + ($oris|join("/")) + " (" + ($vehs|join(",")) + ")，当前为 " + $vp.screen_orientation) end)}
                ]) as $checks |
                ([$checks[] | select(.ok | not) | .detail]) as $reasons |
                {
                    status: (if ($reasons | length) == 0 then "compatible" else "warning" end),
                    badge: (if ($reasons | length) == 0 then "完美兼容本车"
                            elif ($ok_plat | not) then ("仅推荐 " + ($plats|join("/")))
                            elif ($ok_fwmin | not) then ("需固件 >= " + $fw_min)
                            elif ($ok_fwmax | not) then ("建议固件 <= " + $fw_max)
                            elif ($ok_ori | not) then ("未适配" + (if $vp.screen_orientation == "portrait" then "竖屏" else "横屏" end))
                            else "需注意兼容性" end),
                    reasons: $reasons,
                    checks: $checks
                };
            .packages
            | map(select((.type // "webapp") != "native"))
            | map(select(if $sid != "official" then (.app_id != "appstore.core" and .app_id != "appstore.hub") else true end))
            | map(. + { compat_report: eval_compat(.; $vprof) })
            | group_by(.app_id)
            | map(
                (sort_by(.version | ver_sort_key) | reverse) as $sorted |
                ([ $sorted[] | select(.compat_report.status == "compatible") ]) as $compat_list |
                (if ($compat_list | length) > 0 then $compat_list[0] else $sorted[0] end) as $p |
                ($inst[$p.app_id] // null) as $in |
                (if $sid != "official" and ($off_ids | index($p.app_id) != null) then true
                 elif ($in != null and ($in.pinned_source_id // "") != "" and $in.pinned_source_id != $sid) then true
                 else false end) as $hijack |
                (if ($in != null and ($hijack | not) and (ver_cmp($p.version; $in.version) > 0)) then true else false end) as $upd |
                $p + {
                    id: $p.app_id,
                    source_id: $sid,
                    source_name: $sname,
                    trust_level: $strust,
                    pubkey_sha256: $spinned,
                    local_icon: ("./repo-cache/" + $sid + "/" + $p.app_id + ".png"),
                    installed: ($in != null and (($in.pinned_source_id // $sid) == $sid)),
                    installed_elsewhere: ($in != null and (($in.pinned_source_id // "") != $sid)),
                    installed_version: ($in.version // null),
                    installed_changelog: ($in.changelog // ""),
                    rollback_version: ($in.rollback_version // null),
                    granted_level: ($in.permission_level // null),
                    granted_permissions: ($in.permissions // null),
                    update_available: $upd,
                    hijack_blocked: $hijack,
                    surfaces: ($p.surfaces // ["dock"]),
                    has_dock: ((($p.surfaces // ["dock"]) | index("dock")) != null),
                    latest_overall_version: $sorted[0].version,
                    auto_pinned_for_compat: ($p.version != $sorted[0].version),
                    version_count: ($sorted | length),
                    min_store_version: ($p.min_store_version // ""),
                    store_upgrade_required: ((($p.min_store_version // "") != "") and (ver_cmp($p.min_store_version; $cur_store_ver) > 0)),
                    available_versions: [ $sorted[] | {
                        version: .version,
                        package_url: .package_url,
                        sha256: .sha256,
                        size_bytes: (.size_bytes // 0),
                        changelog: (.changelog // ""),
                        surfaces: (.surfaces // ["dock"]),
                        min_store_version: (.min_store_version // ""),
                        store_upgrade_required: (((.min_store_version // "") != "") and (ver_cmp(.min_store_version; $cur_store_ver) > 0)),
                        compatibility: (.compatibility // {}),
                        compat_report: .compat_report
                    } ]
                }
            )
            ' "$idxf" >> "$cdir/arrays.ndjson"
    done < <(jq -c '.sources | sort_by(-.priority)[] | select(.enabled == true)' "$SOURCES_FILE")

    # Synthesize catalog entries for locally sideloaded (LAN Drop / archive) or orphaned-source installed apps
    local local_icons_updated=0
    local aid
    while IFS= read -r aid; do
        [ -n "$aid" ] || continue
        case "$aid" in appstore.core|appstore.hub) continue ;; esac
        if [ -s "$cdir/arrays.ndjson" ] && jq -se --arg id "$aid" '(add // []) | any(.[]; .app_id == $id and .installed == true)' "$cdir/arrays.ndjson" >/dev/null 2>&1; then
            continue
        fi
        local pdir="" meta_json='{}' dir_bytes=0
        if [ -d "$WEBAPPS_DIR/$aid" ]; then pdir="$WEBAPPS_DIR/$aid"
        elif [ -d "$SERVICES_DIR/$aid" ]; then pdir="$SERVICES_DIR/$aid"; fi
        if [ -n "$pdir" ]; then
            if [ -f "$pdir/tpkg.json" ] && jq -e 'type == "object"' "$pdir/tpkg.json" >/dev/null 2>&1; then
                meta_json="$(cat "$pdir/tpkg.json")"
            fi
            local dkb
            dkb="$(du -sk "$pdir" 2>/dev/null | awk '{print $1}' || echo 0)"
            case "$dkb" in ''|*[!0-9]*) dkb=0 ;; esac
            dir_bytes=$((dkb * 1024))

            local src_ico=""
            if is_valid_icon_file "$pdir/store_icon.png"; then src_ico="$pdir/store_icon.png"
            elif is_valid_icon_file "$pdir/icon.png"; then src_ico="$pdir/icon.png"; fi
            if [ -n "$src_ico" ]; then
                mkdir -p "$CACHE_DIR/icons/local"
                local dst_ico="$CACHE_DIR/icons/local/${aid}.png"
                if [ ! -f "$dst_ico" ] || [ "$src_ico" -nt "$dst_ico" ]; then
                    cp -f "$src_ico" "$dst_ico" 2>/dev/null || true
                    chmod 644 "$dst_ico" 2>/dev/null || true
                    local_icons_updated=1
                fi
            fi
        fi

        local local_entry
        local_entry="$(jq -n \
            --arg aid "$aid" \
            --argjson meta "$meta_json" \
            --argjson inst "$(cat "$INSTALLED_FILE")" \
            --argjson vprof "$vprof" \
            --argjson sz "$dir_bytes" \
            '
            def ver_parts:
                (tostring | ltrimstr("v") | ltrimstr("V") | split("-") as $sp |
                 ($sp[0] | split(".") | map(tonumber? // 0)) as $nums |
                 { nums: $nums, pre: ($sp[1:] | join("-")) });
            def ver_cmp($a; $b):
                ($a | ver_parts) as $pa | ($b | ver_parts) as $pb |
                ([($pa.nums|length), ($pb.nums|length)] | max) as $n |
                (reduce range(0; $n) as $i (0; if . != 0 then . else (($pa.nums[$i] // 0) - ($pb.nums[$i] // 0)) end)) as $nc |
                if $nc != 0 then $nc
                elif ($pa.pre == "" and $pb.pre != "") then 1
                elif ($pa.pre != "" and $pb.pre == "") then -1
                elif $pa.pre == $pb.pre then 0
                elif $pa.pre > $pb.pre then 1 else -1 end;
            ($inst[$aid] // {}) as $in |
            ($meta.compatibility // {}) as $c |
            ($c.platforms // ["infoz","ice"]) as $plats |
            ($c.fw_min // "") as $fw_min |
            ($c.fw_max // "") as $fw_max |
            ($c.min_chromium // 0) as $min_ch |
            ($c.vehicles // ["3","y","s","x","ct"]) as $vehs |
            ($c.orientations // ["landscape","portrait"]) as $oris |
            (($plats | length == 0) or ($plats | index($vprof.platform) != null)) as $ok_plat |
            (($fw_min == "") or (ver_cmp($vprof.firmware_version; $fw_min) >= 0)) as $ok_fwmin |
            (($fw_max == "") or (ver_cmp($vprof.firmware_version; $fw_max) <= 0)) as $ok_fwmax |
            (($min_ch <= 0) or (($vprof.chromium_major // 136) >= $min_ch)) as $ok_ch |
            (($vehs | length == 0) or ($vehs | index($vprof.vehicle_model) != null)) as $ok_veh |
            (($oris | length == 0) or ($oris | index($vprof.screen_orientation) != null)) as $ok_ori |
            ([
                {item:"处理器平台", ok:$ok_plat, detail:(if $ok_plat then ("支持 " + $vprof.platform) else ("仅支持 " + ($plats|join("/")) + "，当前为 " + $vprof.platform) end)},
                {item:"固件版本范围", ok:($ok_fwmin and $ok_fwmax), detail:(if ($fw_min == "" and $fw_max == "") then "不限固件版本" elif ($ok_fwmin and $ok_fwmax) then ("当前 v" + $vprof.firmware_version + " 符合要求") else ("需注意固件范围要求") end)},
                {item:"Chromium 内核", ok:$ok_ch, detail:(if $min_ch <= 0 then "无最低内核要求" elif $ok_ch then ("Chromium " + ($vprof.chromium_major|tostring) + " >= " + ($min_ch|tostring)) else ("需 Chromium >= " + ($min_ch|tostring)) end)},
                {item:"车型与屏幕方向", ok:($ok_veh and $ok_ori), detail:(if ($ok_veh and $ok_ori) then ("Model " + ($vprof.vehicle_model|ascii_upcase) + " · " + $vprof.screen_orientation) else ("不适配当前车型或屏幕方向") end)}
            ]) as $checks |
            ([$checks[] | select(.ok | not) | .detail]) as $reasons |
            {
                status: (if ($reasons | length) == 0 then "compatible" else "warning" end),
                badge: (if ($reasons | length) == 0 then "完美兼容本车" else "需注意兼容性" end),
                reasons: $reasons,
                checks: $checks
            } as $cr |
            ($in.pinned_source_id // "local-archive") as $sid |
            ($in.pinned_pubkey_sha256 // "") as $fp |
            (if $sid == "local-signed" then "开发者离线签名包"
             elif $sid == "local-archive" then "本地扫码离线安装"
             else ("本地已装 (" + $sid + ")") end) as $sname |
            (if $sid == "official" then "official"
             elif $fp != "" then "self-signed"
             else "local" end) as $trust |
            ($in.version // $meta.version // "1.0.0") as $ver |
            ($in.surfaces // $meta.surfaces // ["dock"]) as $surfs |
            ($meta.name // $in.name // $aid) as $nm |
            ($meta.summary // "通过手机扫码投送或离线归档包安装的本地应用，可在抽屉中调整 L1~L4 权限、查看日志或一键卸载。") as $sum |
            ($in.changelog // $meta.changelog // "本地离线包安装") as $cl |
            {
                id: $aid,
                app_id: $aid,
                name: $nm,
                summary: $sum,
                version: $ver,
                type: ($in.type // $meta.type // "webapp"),
                category: ($meta.category // "tools"),
                color: ($meta.color // "linear-gradient(135deg,#0f766e,#0284c7)"),
                glyph: ($meta.glyph // ($aid[0:2] | ascii_upcase)),
                permission_level: ($meta.permission_level // $in.permission_level // "L1"),
                permissions: ($meta.permissions // $in.permissions // []),
                runtime: ($meta.runtime // {allow_in_drive: false}),
                compatibility: $c,
                compat_report: $cr,
                size_bytes: $sz,
                sha256: "",
                changelog: $cl,
                package_url: "",
                source_id: $sid,
                source_name: $sname,
                trust_level: $trust,
                pubkey_sha256: $fp,
                local_icon: ("./repo-cache/local/" + $aid + ".png"),
                is_local_only: true,
                installed: true,
                installed_elsewhere: false,
                installed_version: $ver,
                installed_changelog: $cl,
                rollback_version: ($in.rollback_version // null),
                granted_level: ($in.permission_level // "L1"),
                granted_permissions: ($in.permissions // []),
                update_available: false,
                hijack_blocked: false,
                surfaces: $surfs,
                has_dock: (($surfs | index("dock")) != null),
                latest_overall_version: $ver,
                auto_pinned_for_compat: false,
                version_count: 1,
                min_store_version: "",
                store_upgrade_required: false,
                available_versions: [{
                    version: $ver,
                    package_url: "",
                    sha256: "",
                    size_bytes: $sz,
                    changelog: $cl,
                    surfaces: $surfs,
                    min_store_version: "",
                    store_upgrade_required: false,
                    compatibility: $c,
                    compat_report: $cr
                }]
            }
            ')"
        printf '[%s]\n' "$local_entry" >> "$cdir/arrays.ndjson"
    done < <(jq -r 'keys[]' "$INSTALLED_FILE" 2>/dev/null || true)

    if [ "$local_icons_updated" -eq 1 ]; then
        mirror_repo_icons
    fi

    if [ -s "$cdir/arrays.ndjson" ]; then
        jq -sc 'add // []' "$cdir/arrays.ndjson" > "$cdir/apps.json"
    else
        printf '[]\n' > "$cdir/apps.json"
    fi

    {
        printf '%s\n' "$vprof"
        printf '%s\n' "$official_hero"
        /bin/cat "$cdir/apps.json"
        printf '\n'
        /bin/cat "$INSTALLED_FILE"
        printf '\n'
    } | jq -n '(input) as $vp | (input) as $hero | (input) as $apps | (input) as $installed | {ok:true, vehicle_profile:$vp, hero:$hero, apps:$apps, installed:$installed}' \
        > "$RUN_DIR/catalog.cache.json.tmp.$$"
    rm -rf "$cdir"
    mv -f "$RUN_DIR/catalog.cache.json.tmp.$$" "$RUN_DIR/catalog.cache.json"
    printf '%s' "$ckey" > "$RUN_DIR/catalog.cache.key.tmp.$$" && mv -f "$RUN_DIR/catalog.cache.key.tmp.$$" "$RUN_DIR/catalog.cache.key"
    /bin/cat "$RUN_DIR/catalog.cache.json"
}

cmd_bootstrap_json() {
    ensure_dirs fast
    local bdir
    bdir="$(mktemp -d /run/appstore/boot.XXXXXX)"
    cmd_status_json > "$bdir/st.json" &
    local p1=$!
    cmd_sources_json > "$bdir/srcs.json" &
    local p2=$!
    cmd_catalog_json > "$bdir/cat.json" &
    local p3=$!
    cmd_jobs_json > "$bdir/jobs.json" &
    local p4=$!
    cmd_switches_json > "$bdir/sw.json" &
    local p5=$!
    cmd_statusbar_json > "$bdir/sb.json" &
    local p6=$!
    cmd_storage_json > "$bdir/stg.json" &
    local p7=$!
    wait "$p1" "$p2" "$p3" "$p4" "$p5" "$p6" "$p7" 2>/dev/null || true
    [ -s "$bdir/st.json" ]   || printf '{"ok":false}\n' > "$bdir/st.json"
    [ -s "$bdir/srcs.json" ] || printf '{"ok":false,"sources":[]}\n' > "$bdir/srcs.json"
    [ -s "$bdir/cat.json" ]  || printf '{"ok":false,"apps":[],"installed":{}}\n' > "$bdir/cat.json"
    [ -s "$bdir/jobs.json" ] || printf '{"ok":false,"jobs":[]}\n' > "$bdir/jobs.json"
    [ -s "$bdir/sw.json" ]   || printf '{"ok":false,"switches":[]}\n' > "$bdir/sw.json"
    [ -s "$bdir/sb.json" ]   || printf '{"ok":false,"items":[]}\n' > "$bdir/sb.json"
    [ -s "$bdir/stg.json" ]  || printf 'null\n' > "$bdir/stg.json"
    {
        local _bf
        for _bf in "$bdir/st.json" "$bdir/srcs.json" "$bdir/cat.json" "$bdir/jobs.json" "$bdir/sw.json" "$bdir/sb.json" "$bdir/stg.json"; do
            /bin/cat "$_bf"
            printf '\n'
        done
    } | jq -n '(input) as $st | (input) as $srcs | (input) as $cat | (input) as $jobs | (input) as $sw | (input) as $sb | (input) as $stg | {ok:true, status:$st, sources:($srcs.sources // []), catalog:$cat, jobs:($jobs.jobs // []), switches:($sw.switches // []), statusbar:$sb, storage:$stg}'
    rm -rf "$bdir"
}

install_extracted_pkg() {
    acquire_state_lock
    local pkg_dir="$1" app_id="$2" source_id="$3" pub_fp="$4" perm_override="$5"
    local tpkg="$pkg_dir/tpkg.json"
    [ -f "$tpkg" ] || die_json 1 "安装包缺少 tpkg.json"

    local ptype pver pname req_level req_perms surfaces switch_meta has_dock changelog min_store_ver
    ptype="$(jq -r '.type // "webapp"' "$tpkg")"
    pver="$(jq -r '.version // "1.0.0"' "$tpkg")"
    pname="$(jq -r '.name // .app_id // ""' "$tpkg")"
    req_level="$(jq -r '.permission_level // "L1"' "$tpkg")"
    req_perms="$(jq -c '.permissions // []' "$tpkg")"
    surfaces="$(jq -c '.surfaces // ["dock"]' "$tpkg")"
    switch_meta="$(jq -c '.switch_meta // {}' "$tpkg")"
    has_dock="$(echo "$surfaces" | jq -r 'if index("dock") != null then "true" else "false" end')"
    changelog="$(jq -r '.changelog // ""' "$tpkg")"
    min_store_ver="$(jq -r '.min_store_version // ""' "$tpkg")"
    if [ -n "$min_store_ver" ] && semver_gt "$min_store_ver" "$CUR_VER"; then
        jq -n --arg req "$min_store_ver" --arg cur "$CUR_VER" --arg nm "${pname:-$app_id}" \
            '{ok:false, store_upgrade_required:true, min_store_version:$req, current_store_version:$cur, message:("应用「" + $nm + "」要求 PlaidBox 应用商店 >= v" + $req + "（当前 v" + $cur + "），请先升级商店")}'
        exit 49
    fi

    # Inspect previous installation for seamless upgrade (preserve level/token/switch_enabled + N-1 rollback snapshot)
    local prev_rec was_installed=0 prev_ver="" prev_level="" prev_tok="" prev_rb_ver="" rb_ver="" sw_en="true"
    prev_rec="$(jq -c --arg id "$app_id" '.[$id] // empty' "$INSTALLED_FILE" 2>/dev/null || true)"
    if [ -n "$prev_rec" ]; then
        was_installed=1
        prev_ver="$(echo "$prev_rec" | jq -r '.version // ""')"
        prev_level="$(echo "$prev_rec" | jq -r '.permission_level // ""')"
        prev_tok="$(echo "$prev_rec" | jq -r '.bridge_token // ""')"
        prev_rb_ver="$(echo "$prev_rec" | jq -r '.rollback_version // ""')"
        sw_en="$(echo "$prev_rec" | jq -r 'if .switch_enabled == false then "false" else "true" end')"
    else
        sw_en="$(echo "$switch_meta" | jq -r 'if .default_enabled == false then "false" else "true" end')"
    fi

    local eff_level="$req_level"
    if [ -n "$perm_override" ]; then
        eff_level="$perm_override"
    elif [ "$was_installed" -eq 1 ] && [ -n "$prev_level" ]; then
        eff_level="$prev_level"
    fi
    case "$eff_level" in
        L1|L2|L3|L4) ;;
        *) eff_level="$req_level" ;;
    esac

    # Adjust effective capability list if user downgraded/elevated level
    local eff_perms="$req_perms"
    if [ "$eff_level" = "L1" ]; then
        eff_perms='[]'
    elif [ "$eff_level" = "L4" ]; then
        eff_perms="$(echo "$req_perms" | jq '. + ["host.root_exec","vehicle.dv_read","fs.usb_media","fs.persistent_rw"] | unique')"
    fi

    # Reuse existing bridge_token on upgrade so running WebApps keep valid auth seamlessly
    local token=""
    if [ "$eff_level" != "L1" ]; then
        if [ "$was_installed" -eq 1 ] && [ -n "$prev_tok" ]; then
            token="$prev_tok"
        else
            token="$(openssl rand -hex 16)"
        fi
    fi

    # Determine whether QtCar launcher UI reload is actually needed
    local needs_reload="true"
    if [ "$has_dock" != "true" ]; then
        needs_reload="false"
    elif [ "$was_installed" -eq 1 ] && [ -d "$WEBAPPS_DIR/$app_id" ]; then
        if [ -f "$WEBAPPS_DIR/$app_id/webapp.json" ] && [ -f "$pkg_dir/webapp.json" ] && \
           cmp -s "$WEBAPPS_DIR/$app_id/webapp.json" "$pkg_dir/webapp.json" && \
           cmp -s "$WEBAPPS_DIR/$app_id/config" "$pkg_dir/config" && \
           { [ ! -f "$WEBAPPS_DIR/$app_id/icon.png" ] && [ ! -f "$pkg_dir/icon.png" ] || \
             cmp -s "$WEBAPPS_DIR/$app_id/icon.png" "$pkg_dir/icon.png"; }; then
            needs_reload="false"
        fi
    fi

    # Backup N-1 version snapshot before replacing code directory (user data in /opt/games/var is untouched)
    if [ "$was_installed" -eq 1 ] && [ -n "$prev_ver" ] && [ "$prev_ver" != "$pver" ]; then
        local old_dir=""
        if [ -d "$WEBAPPS_DIR/$app_id" ]; then old_dir="$WEBAPPS_DIR/$app_id"
        elif [ -d "$SERVICES_DIR/$app_id" ]; then old_dir="$SERVICES_DIR/$app_id"; fi
        if [ -n "$old_dir" ]; then
            local rb_tmp="$ROLLBACK_DIR/${app_id}.tmp.$$"
            rm -rf "$rb_tmp"
            mkdir -p "$rb_tmp"
            cp -a "$old_dir" "$rb_tmp/pkg"
            printf '%s\n' "$prev_rec" > "$rb_tmp/prev_meta.json"
            rm -rf "$ROLLBACK_DIR/$app_id"
            mv -f "$rb_tmp" "$ROLLBACK_DIR/$app_id"
            rb_ver="$prev_ver"
        fi
    elif [ -d "$ROLLBACK_DIR/$app_id/pkg" ] && [ -n "$prev_rb_ver" ]; then
        rb_ver="$prev_rb_ver"
    fi

    # Stop old L4 companion service BEFORE overwriting so cmd_sync hot-restarts the new version cleanly
    if [ "$was_installed" -eq 1 ]; then
        stop_service_one "$app_id"
        rm -rf "$RUN_DIR/services/$app_id"
    fi

    local note=""
    if [ "$ptype" = "webapp" ] || [ "$ptype" = "plugin" ]; then
        valid_webapp_id "$app_id" || die_json 1 "应用 ID 必须为 <vendor>.<app> 纯小写字母与连字符格式: $app_id"
        if [ "$has_dock" = "true" ]; then
            [ -f "$pkg_dir/webapp.json" ] && [ -f "$pkg_dir/config" ] || die_json 1 "含 Dock 形态的应用包缺少 webapp.json 或 config"
        fi
        rm -rf "$WEBAPPS_DIR/$app_id"
        cp -a "$pkg_dir" "$WEBAPPS_DIR/$app_id"
        chmod -R a+rX "$WEBAPPS_DIR/$app_id"
        if [ "$has_dock" != "true" ]; then
            if [ "$was_installed" -eq 1 ]; then
                note="已热升级免图标组件 ${pname:-$app_id} 至 v${pver}（伴生服务已自动重启，无需刷新车机 UI）"
            else
                note="已安装免图标组件 ${pname:-$app_id}（权限等级 ${eff_level}），顶栏/快捷开关已即时生效，无需刷新车机 UI！"
            fi
        elif [ "$was_installed" -eq 1 ] && [ "$needs_reload" = "false" ]; then
            note="已热升级 ${pname:-$app_id} 至 v${pver}（用户数据与令牌保留、伴生服务已重启，重开应用即生效）"
        else
            note="已安装应用 ${pname:-$app_id} v${pver}（权限等级 ${eff_level}），点击「刷新车机 UI」即可在启动器打开。"
        fi
    elif [ "$ptype" = "native" ]; then
        die_json 1 "PlaidBox v2.2 起仅支持纯 Chromium 应用与无图标顶栏/开关插件，已放弃原生 X11 槽位包"
    elif [ "$ptype" = "service" ]; then
        [ -f "$pkg_dir/service/run" ] || die_json 1 "后台服务包缺少 service/run"
        rm -rf "$SERVICES_DIR/$app_id"
        cp -a "$pkg_dir" "$SERVICES_DIR/$app_id"
        chmod -R a+rX "$SERVICES_DIR/$app_id"
        has_dock="false"
        needs_reload="false"
        note="已安装并启动 L4 后台服务 ${pname:-$app_id} v${pver}（无需刷新车机 UI）。"
    else
        die_json 1 "不支持的应用类型: $ptype"
    fi

    local tmp="${INSTALLED_FILE}.tmp.$$"
    jq --arg id "$app_id" --arg tp "$ptype" --arg ver "$pver" --arg nm "$pname" --arg sid "$source_id" \
       --arg fp "$pub_fp" --arg lv "$eff_level" --argjson perms "$eff_perms" \
       --argjson surfs "$surfaces" --argjson swm "$switch_meta" --argjson hd "$has_dock" \
       --argjson swen "$sw_en" \
       --arg tok "$token" --arg ts "$(date -Iseconds)" --arg cl "$changelog" --arg rbv "$rb_ver" '
        .[$id] = {
            app_id: $id, name: $nm, type: $tp, version: $ver, changelog: $cl,
            surfaces: $surfs, has_dock: $hd, switch_meta: $swm, switch_enabled: $swen,
            pinned_source_id: $sid, pinned_pubkey_sha256: $fp,
            permission_level: $lv, permissions: $perms,
            bridge_token: $tok,
            rollback_version: (if $rbv == "" then null else $rbv end),
            installed_at: $ts
        }
    ' "$INSTALLED_FILE" > "$tmp" && mv -f "$tmp" "$INSTALLED_FILE"

    sync_single_webapp "$app_id" >/dev/null
    if [ "$needs_reload" = "true" ]; then
        record_pending_ui_reload "$app_id" "${pname:-$app_id}"
    fi
    jq -n --arg id "$app_id" --arg ver "$pver" --arg lv "$eff_level" --arg msg "$note" \
          --arg rbv "$rb_ver" --argjson nrl "$needs_reload" \
        '{ok:true, id:$id, version:$ver, permission_level:$lv, rollback_version:(if $rbv == "" then null else $rbv end), needs_ui_reload:$nrl, message:$msg}'
}

cmd_app_install() {
    ensure_dirs
    local req="${1:-}"
    local app_id source_id perm_override force_compat target_ver
    app_id="$(jq -r '.app_id // .id // ""' "$req")"
    source_id="$(jq -r '.source_id // ""' "$req")"
    perm_override="$(jq -r '.permission_level // ""' "$req")"
    force_compat="$(jq -r 'if .force_compat == true then "true" else "false" end' "$req")"
    target_ver="$(jq -r '.target_version // ""' "$req")"

    valid_id "$app_id" || die_json 1 "无效 app_id: $app_id"
    [ "$app_id" != "appstore.core" ] && [ "$app_id" != "appstore.hub" ] || die_json 43 "商店核心包请通过自升级通道更新"

    # Find matching catalog entry
    local cat_json entry
    cat_json="$(cmd_catalog_json)"
    if [ -n "$source_id" ]; then
        entry="$(echo "$cat_json" | jq -c --arg id "$app_id" --arg sid "$source_id" '.apps[] | select(.app_id == $id and .source_id == $sid)' | head -n 1 || true)"
    else
        entry="$(echo "$cat_json" | jq -c --arg id "$app_id" '.apps[] | select(.app_id == $id and .hijack_blocked == false)' | head -n 1 || true)"
    fi
    [ -n "$entry" ] || die_json 1 "目录中未找到应用: $app_id"

    local hijack compat_st compat_rsn
    hijack="$(echo "$entry" | jq -r '.hijack_blocked')"
    [ "$hijack" != "true" ] || die_json 43 "Source-Pinning 安全拦截：该第三方源试图覆盖官方源或已钉扎来源的应用 (${app_id})"
    if [ -n "$target_ver" ]; then
        local chosen_v
        chosen_v="$(echo "$entry" | jq -c --arg v "$target_ver" '(.available_versions // [])[] | select(.version == $v)' | head -n 1 || true)"
        [ -n "$chosen_v" ] || die_json 1 "源内未找到指定版本: ${app_id} v${target_ver}"
        entry="$(jq -nc --argjson e "$entry" --argjson v "$chosen_v" '$e + $v')"
    fi
    local min_sv
    min_sv="$(echo "$entry" | jq -r '.min_store_version // ""')"
    if [ -n "$min_sv" ] && semver_gt "$min_sv" "$CUR_VER"; then
        jq -n --arg req "$min_sv" --arg cur "$CUR_VER" --arg id "$app_id" \
            '{ok:false, store_upgrade_required:true, min_store_version:$req, current_store_version:$cur, message:("该应用 (" + $id + ") 要求 PlaidBox 商店 >= v" + $req + "（当前 v" + $cur + "），请先完成商店升级")}'
        exit 49
    fi
    compat_st="$(echo "$entry" | jq -r '.compat_report.status // "compatible"')"
    if [ "$compat_st" != "compatible" ] && [ "$force_compat" != "true" ]; then
        compat_rsn="$(echo "$entry" | jq -r '(.compat_report.reasons // []) | join("；")')"
        die_json 49 "兼容性检查拦截：${compat_rsn}（如需尝试请勾选强制安装）"
    fi

    local sid purl exp_sha pver pub_fp strust
    sid="$(echo "$entry" | jq -r '.source_id')"
    purl="$(echo "$entry" | jq -r '.package_url')"
    exp_sha="$(echo "$entry" | jq -r '.sha256')"
    pver="$(echo "$entry" | jq -r '.version')"
    pub_fp="$(echo "$entry" | jq -r '.pubkey_sha256 // ""')"
    strust="$(echo "$entry" | jq -r '.trust_level // "unverified"')"

    # Default unverified sources to L1 if no explicit override was chosen
    if [ -z "$perm_override" ] && [ "$strust" = "unverified" ]; then
        perm_override="L1"
    fi

    local pkg_file="$CACHE_DIR/pkgs/${app_id}-${pver}.tpkg.tar.gz"
    local pkg_bn
    pkg_bn="$(basename "$purl")"
    local builtin_pkg="$REL_DIR/builtin/pkgs/${pkg_bn}"
    local local_repo_pkg="$STORE_DIR/local-repos/${sid}/pkgs/${pkg_bn}"
    if fetch_url_to_file "$purl" "$pkg_file" 67108864; then
        :
    elif [ -f "$local_repo_pkg" ]; then
        cp -f "$local_repo_pkg" "$pkg_file"
    elif [ -f "$builtin_pkg" ] && [ "$sid" = "official" ]; then
        cp -f "$builtin_pkg" "$pkg_file"
    else
        die_json 1 "下载安装包失败: $purl"
    fi

    local got_sha
    got_sha="$(sha256sum "$pkg_file" | awk '{print $1}')"
    if [ -n "$exp_sha" ] && [ "$got_sha" != "$exp_sha" ]; then
        # Auto-heal stale local repo cache: resync signed source once before declaring tamper
        if sync_one_source "$sid" >/dev/null 2>&1 && [ -s "$CACHE_DIR/repos/$sid/index.json" ]; then
            local fresh_sha
            fresh_sha="$(jq -r --arg id "$app_id" --arg v "$pver" '.packages[] | select(.app_id == $id and .version == $v) | .sha256 // ""' "$CACHE_DIR/repos/$sid/index.json" 2>/dev/null | head -n 1 || true)"
            if [ -n "$fresh_sha" ]; then exp_sha="$fresh_sha"; fi
        fi
        if [ "$got_sha" != "$exp_sha" ]; then
            rm -f "$pkg_file"
            die_json 43 "安装包 SHA-256 校验失败（已重新同步软件源核验仍不匹配，疑似被篡改）"
        fi
    fi

    local tmpd
    mkdir -p "$STORE_DIR/staging"
    tmpd="$(mktemp -d "$STORE_DIR/staging/unpack.sync.XXXXXX")"
    if ! tar -xzf "$pkg_file" -C "$tmpd" 2>/dev/null; then
        rm -rf "$tmpd"
        report_auto_error_bg "app-install" "$app_id" 1 "安装包 tar.gz 解压失败"
        die_json 1 "安装包 tar.gz 解压失败"
    fi
    local top
    top="$(find "$tmpd" -mindepth 1 -maxdepth 1 -type d | head -n 1 || true)"
    if [ -z "$top" ] || [ "$(basename "$top")" != "$app_id" ]; then
        rm -rf "$tmpd"
        die_json 1 "安装包顶层目录名必须为 ${app_id}"
    fi
    install_extracted_pkg "$top" "$app_id" "$sid" "$pub_fp" "$perm_override"
    rm -rf "$tmpd"
    auto_trim_pkg_cache "$app_id"
}

cmd_app_set_permission() {
    ensure_dirs
    acquire_state_lock
    local req="${1:-}"
    local app_id new_level
    app_id="$(jq -r '.app_id // .id // ""' "$req")"
    new_level="$(jq -r '.permission_level // ""' "$req")"
    valid_id "$app_id" || die_json 1 "无效 app_id"
    case "$new_level" in L1|L2|L3|L4) ;; *) die_json 1 "无效权限等级: $new_level" ;; esac
    jq -e --arg id "$app_id" 'has($id)' "$INSTALLED_FILE" >/dev/null || die_json 1 "应用未安装: $app_id"

    local new_perms new_tok=""
    case "$new_level" in
        L1) new_perms='[]'; new_tok="" ;;
        L2) new_perms='["net.internet","vehicle.bridge_9010"]'; new_tok="$(openssl rand -hex 16)" ;;
        L3) new_perms='["net.internet","vehicle.bridge_9010","vehicle.dv_read","fs.usb_media","fs.persistent_rw"]'; new_tok="$(openssl rand -hex 16)" ;;
        L4) new_perms='["net.internet","vehicle.bridge_9010","vehicle.dv_read","fs.usb_media","fs.persistent_rw","host.root_exec","host.companion_service"]'; new_tok="$(openssl rand -hex 16)" ;;
    esac

    local tmp="${INSTALLED_FILE}.tmp.$$"
    jq --arg id "$app_id" --arg lv "$new_level" --argjson perms "$new_perms" --arg tok "$new_tok" '
        .[$id] |= (. + {permission_level:$lv, permissions:$perms, bridge_token:$tok})
    ' "$INSTALLED_FILE" > "$tmp" && mv -f "$tmp" "$INSTALLED_FILE"
    sync_single_webapp "$app_id" >/dev/null
    jq -n --arg id "$app_id" --arg lv "$new_level" \
        '{ok:true, id:$id, permission_level:$lv, message:("已将 " + $id + " 权限调整为 " + $lv + "，重新打开应用即生效")}'
}

cmd_app_remove() {
    ensure_dirs
    acquire_state_lock
    local req="${1:-}" opt2="${2:-}"
    local app_id wipe_data="false"
    if [ -f "$req" ]; then
        app_id="$(jq -r '.app_id // .id // ""' "$req")"
        wipe_data="$(jq -r 'if .wipe_data == true then "true" else "false" end' "$req")"
    else
        app_id="$req"
        if [ "$opt2" = "--wipe-data" ]; then wipe_data="true"; fi
    fi
    valid_id "$app_id" || die_json 1 "无效 app_id"
    [ "$app_id" != "appstore.hub" ] || die_json 1 "不可卸载商店主程序，请使用 appstore-ctl.sh disable"

    local had_dock
    had_dock="$(jq -r --arg id "$app_id" 'if ((.[$id].surfaces // ["dock"]) | index("dock")) != null then "true" else "false" end' "$INSTALLED_FILE" 2>/dev/null || echo "true")"
    stop_service_one "$app_id" "uninstall"
    rm -rf "$RUN_DIR/services/$app_id"
    rm -f "$STATUSBAR_DIR/${app_id}.json" "$STATUSBAR_DIR/${app_id}.cmd" "$SWITCHES_DIR/${app_id}.json"
    local removed=0
    if [ -d "$WEBAPPS_DIR/$app_id" ]; then rm -rf "$WEBAPPS_DIR/$app_id"; removed=1; fi
    if [ -d "$SERVICES_DIR/$app_id" ]; then rm -rf "$SERVICES_DIR/$app_id"; removed=1; fi
    rm -rf "$ROLLBACK_DIR/$app_id"

    # Remove from hidden_capsules preference list if present
    if [ -f "$UI_PREFS_FILE" ]; then
        local ptmp="${UI_PREFS_FILE}.tmp.$$"
        jq --arg id "$app_id" '.hidden_capsules = ((.hidden_capsules // []) | map(select(. != $id)))' "$UI_PREFS_FILE" > "$ptmp" && mv -f "$ptmp" "$UI_PREFS_FILE"
        sync_ui_prefs_to_run
    fi

    local freed_kb=0
    if [ "$wipe_data" = "true" ]; then
        local dd
        while IFS= read -r dd; do
            [ -n "$dd" ] && [ -d "$dd" ] || continue
            case "$dd" in
                /opt/games/var/WebApp.?*|/opt/games/var/Plugin.?*|/opt/games/var/service-?*)
                    local kb
                    kb="$(du -sk "$dd" 2>/dev/null | awk '{print $1}' || echo 0)"
                    freed_kb=$((freed_kb + ${kb:-0}))
                    rm -rf "$dd" 2>/dev/null || true
                    ;;
            esac
        done < <(list_app_data_dirs "$app_id")
        if [ -f "/var/log/appstore-svc-${app_id}.log" ]; then
            local lkb
            lkb="$(du -sk "/var/log/appstore-svc-${app_id}.log" 2>/dev/null | awk '{print $1}' || echo 0)"
            freed_kb=$((freed_kb + ${lkb:-0}))
            rm -f "/var/log/appstore-svc-${app_id}.log" 2>/dev/null || true
        fi
    fi

    local tmp="${INSTALLED_FILE}.tmp.$$"
    local was_in_installed=0
    if jq -e --arg id "$app_id" 'has($id)' "$INSTALLED_FILE" >/dev/null 2>&1; then
        was_in_installed=1
    fi
    jq --arg id "$app_id" 'del(.[$id])' "$INSTALLED_FILE" > "$tmp" && mv -f "$tmp" "$INSTALLED_FILE"
    rm -f "$CACHE_DIR/icons/local/${app_id}.png" "$RUN_DIR/merged-webapps/appstore.hub/http/repo-cache/local/${app_id}.png" 2>/dev/null || true
    [ "$removed" -eq 1 ] || [ "$was_in_installed" -eq 1 ] || die_json 1 "应用未安装: $app_id"
    sync_single_webapp "$app_id" >/dev/null
    remove_pending_ui_reload_app "$app_id"
    local rmsg="已卸载 ${app_id}，点击「刷新车机 UI」立即生效"
    if [ "$had_dock" != "true" ]; then
        rmsg="已卸载免图标组件 ${app_id}（已即时清理，无需刷新车机 UI）"
    fi
    if [ "$wipe_data" = "true" ]; then
        rmsg="${rmsg}；已同步清除应用数据与日志（释放 ${freed_kb} KB）"
    fi
    jq -n --arg id "$app_id" --arg msg "$rmsg" --argjson nrl "$had_dock" \
          --argjson wd "$wipe_data" --argjson fkb "$freed_kb" \
        '{ok:true, id:$id, needs_ui_reload:$nrl, wiped_data:$wd, freed_kb:$fkb, message:$msg}'
}

cmd_app_rollback() {
    ensure_dirs
    acquire_state_lock
    local req="${1:-}"
    local app_id
    if [ -f "$req" ]; then
        app_id="$(jq -r '.app_id // .id // ""' "$req")"
    else
        app_id="$req"
    fi
    valid_id "$app_id" || die_json 1 "无效 app_id: $app_id"
    [ -d "$ROLLBACK_DIR/$app_id/pkg" ] && [ -f "$ROLLBACK_DIR/$app_id/prev_meta.json" ] || die_json 1 "该应用暂无可回退的上一版本备份"

    local prev_meta prev_ver prev_type prev_name prev_has_dock cur_rec cur_lv cur_perms cur_tok
    prev_meta="$(cat "$ROLLBACK_DIR/$app_id/prev_meta.json")"
    prev_ver="$(echo "$prev_meta" | jq -r '.version // "1.0.0"')"
    prev_type="$(echo "$prev_meta" | jq -r '.type // "webapp"')"
    prev_name="$(echo "$prev_meta" | jq -r '.name // .app_id // ""')"
    prev_has_dock="$(echo "$prev_meta" | jq -r 'if ((.surfaces // ["dock"]) | index("dock")) != null then "true" else "false" end')"

    cur_rec="$(jq -c --arg id "$app_id" '.[$id] // {}' "$INSTALLED_FILE")"
    cur_lv="$(echo "$cur_rec" | jq -r '.permission_level // empty')"
    cur_perms="$(echo "$cur_rec" | jq -c '.permissions // empty')"
    cur_tok="$(echo "$cur_rec" | jq -r '.bridge_token // empty')"

    local needs_reload="true"
    if [ "$prev_has_dock" != "true" ]; then
        needs_reload="false"
    elif [ -d "$WEBAPPS_DIR/$app_id" ] && [ -f "$WEBAPPS_DIR/$app_id/webapp.json" ] && [ -f "$ROLLBACK_DIR/$app_id/pkg/webapp.json" ] && \
         cmp -s "$WEBAPPS_DIR/$app_id/webapp.json" "$ROLLBACK_DIR/$app_id/pkg/webapp.json" && \
         cmp -s "$WEBAPPS_DIR/$app_id/config" "$ROLLBACK_DIR/$app_id/pkg/config" && \
         { [ ! -f "$WEBAPPS_DIR/$app_id/icon.png" ] && [ ! -f "$ROLLBACK_DIR/$app_id/pkg/icon.png" ] || \
           cmp -s "$WEBAPPS_DIR/$app_id/icon.png" "$ROLLBACK_DIR/$app_id/pkg/icon.png"; }; then
        needs_reload="false"
    fi

    stop_service_one "$app_id"
    rm -rf "$RUN_DIR/services/$app_id"

    if [ "$prev_type" = "service" ]; then
        rm -rf "$SERVICES_DIR/$app_id"
        cp -a "$ROLLBACK_DIR/$app_id/pkg" "$SERVICES_DIR/$app_id"
        chmod -R a+rX "$SERVICES_DIR/$app_id"
        needs_reload="false"
    else
        rm -rf "$WEBAPPS_DIR/$app_id"
        cp -a "$ROLLBACK_DIR/$app_id/pkg" "$WEBAPPS_DIR/$app_id"
        chmod -R a+rX "$WEBAPPS_DIR/$app_id"
    fi

    local tmp="${INSTALLED_FILE}.tmp.$$"
    jq --arg id "$app_id" --argjson pm "$prev_meta" --arg lv "$cur_lv" --argjson perms "${cur_perms:-null}" \
       --arg tok "$cur_tok" --arg ts "$(date -Iseconds)" '
        .[$id] = ($pm + {
            permission_level: (if $lv != "" then $lv else ($pm.permission_level // "L1") end),
            permissions: (if $perms != null then $perms else ($pm.permissions // []) end),
            bridge_token: (if $tok != "" then $tok else ($pm.bridge_token // "") end),
            rollback_version: null,
            rolled_back_at: $ts
        })
    ' "$INSTALLED_FILE" > "$tmp" && mv -f "$tmp" "$INSTALLED_FILE"

    rm -rf "$ROLLBACK_DIR/$app_id"
    sync_single_webapp "$app_id" >/dev/null
    if [ "$needs_reload" = "true" ]; then
        record_pending_ui_reload "$app_id" "${prev_name:-$app_id}"
    fi
    jq -n --arg id "$app_id" --arg ver "$prev_ver" --arg nm "${prev_name:-$app_id}" --argjson nrl "$needs_reload" \
        '{ok:true, id:$id, version:$ver, needs_ui_reload:$nrl, message:("已将 " + $nm + " 回退至上一版本 v" + $ver + "（配置数据保留，伴生服务已热重启）")}'
}

# --- Subsystem B: Async Background Downloads with Real-Time Percentage & Speed ---
format_speed_bps() {
    local bps="${1:-0}"
    awk -v b="$bps" 'BEGIN {
        if (b >= 1048576) printf "%.2f MB/s", b / 1048576.0;
        else if (b >= 1024) printf "%.1f KB/s", b / 1024.0;
        else printf "%d B/s", b;
    }'
}

now_uptime_ms() {
    awk '{printf "%.0f\n", $1 * 1000}' /proc/uptime 2>/dev/null || echo "$(($(date +%s) * 1000))"
}

write_job_json() {
    local jid="$1" aid="$2" sid="$3" ver="$4" phase="$5" label="$6" pct="${7:-0}" dl="${8:-0}" tot="${9:-0}" spd="${10:-0}" done_b="${11:-false}" ok_v="${12:-null}" msg="${13:-}" started="${14:-}" fin_ep="${15:-0}"
    case "$pct" in ''|*[!0-9]*) pct=0 ;; esac
    case "$dl" in ''|*[!0-9]*) dl=0 ;; esac
    case "$tot" in ''|*[!0-9]*) tot=0 ;; esac
    case "$spd" in ''|*[!0-9]*) spd=0 ;; esac
    case "$fin_ep" in ''|*[!0-9]*) fin_ep=0 ;; esac
    case "$done_b" in true|false) ;; *) done_b=false ;; esac
    case "$ok_v" in true|false|null) ;; *) ok_v=null ;; esac
    local spd_h
    spd_h="$(format_speed_bps "$spd")"
    local jfile="$JOBS_DIR/${jid}.json"
    local tmp="${jfile}.tmp.$$"
    jq -n \
        --arg jid "$jid" --arg aid "$aid" --arg sid "$sid" --arg ver "$ver" \
        --arg ph "$phase" --arg lbl "$label" --argjson pct "$pct" \
        --argjson dl "$dl" --argjson tot "$tot" --argjson spd "$spd" --arg spdh "$spd_h" \
        --argjson done_b "$done_b" --argjson ok_v "$ok_v" --arg msg "$msg" \
        --arg st "$started" --arg upd "$(date -Iseconds)" --argjson fin "$fin_ep" \
        '{
            job_id: $jid, app_id: $aid, source_id: $sid, version: $ver,
            phase: $ph, phase_label: $lbl, percent: $pct,
            downloaded_bytes: $dl, total_bytes: $tot,
            speed_bps: $spd, speed_human: $spdh,
            done: $done_b, ok: $ok_v, message: $msg,
            started_at: $st, updated_at: $upd, finished_epoch: $fin
        }' > "$tmp" && mv -f "$tmp" "$jfile"
}

purge_stale_jobs_all() {
    [ -d "$JOBS_DIR" ] || return 0
    local jf jid_base is_done pfile wpid
    for jf in "$JOBS_DIR"/*.json; do
        [ -f "$jf" ] || continue
        jid_base="$(basename "$jf" .json)"
        is_done="$(jq -r 'if .done == true then "true" else "false" end' "$jf" 2>/dev/null || echo "true")"
        pfile="$JOBS_DIR/${jid_base}.pid"
        if [ "$is_done" = "true" ]; then
            rm -f "$jf" "$pfile" "$JOBS_DIR/${jid_base}.req" 2>/dev/null || true
        else
            wpid=""
            if [ -f "$pfile" ]; then wpid="$(cat "$pfile" 2>/dev/null | tr -dc '0-9' || true)"; fi
            if [ -z "$wpid" ] || ! kill -0 "$wpid" 2>/dev/null; then
                rm -f "$jf" "$pfile" "$JOBS_DIR/${jid_base}.req" "$CACHE_DIR/pkgs/.${jid_base}.part" 2>/dev/null || true
            fi
        fi
    done
}

# Purge finished or dead jobs for a specific app_id; echoes existing live job_id if already actively running
purge_old_app_jobs() {
    local target_aid="$1"
    [ -d "$JOBS_DIR" ] || return 0
    local jf jid_base jaid is_done pfile wpid live_jid=""
    for jf in "$JOBS_DIR"/*.json; do
        [ -f "$jf" ] || continue
        jid_base="$(basename "$jf" .json)"
        jaid="$(jq -r '.app_id // ""' "$jf" 2>/dev/null || true)"
        if [ "$jaid" != "$target_aid" ]; then continue; fi
        is_done="$(jq -r 'if .done == true then "true" else "false" end' "$jf" 2>/dev/null || echo "true")"
        pfile="$JOBS_DIR/${jid_base}.pid"
        if [ "$is_done" = "true" ]; then
            rm -f "$jf" "$pfile" "$JOBS_DIR/${jid_base}.req" 2>/dev/null || true
        else
            wpid=""
            if [ -f "$pfile" ]; then wpid="$(cat "$pfile" 2>/dev/null | tr -dc '0-9' || true)"; fi
            if [ -n "$wpid" ] && kill -0 "$wpid" 2>/dev/null; then
                if [ -z "$live_jid" ]; then live_jid="$jid_base"; fi
            else
                rm -f "$jf" "$pfile" "$JOBS_DIR/${jid_base}.req" "$CACHE_DIR/pkgs/.${jid_base}.part" 2>/dev/null || true
            fi
        fi
    done
    if [ -n "$live_jid" ]; then
        printf '%s\n' "$live_jid"
    fi
}

cmd_jobs_json() {
    ensure_dirs fast
    local now_ep
    now_ep="$(date +%s)"
    local jobs='[]'
    for jf in "$JOBS_DIR"/*.json; do
        [ -f "$jf" ] || continue
        local jid_base is_done fin_ep
        jid_base="$(basename "$jf" .json)"
        is_done="$(jq -r 'if .done == true then "true" else "false" end' "$jf" 2>/dev/null || echo "false")"
        fin_ep="$(jq -r '.finished_epoch // 0' "$jf" 2>/dev/null || echo 0)"
        if [ "$is_done" = "true" ] && [ "$fin_ep" -gt 0 ] && [ $((now_ep - fin_ep)) -gt 25 ]; then
            rm -f "$jf" "$JOBS_DIR/${jid_base}.pid" "$JOBS_DIR/${jid_base}.req" 2>/dev/null || true
            continue
        fi
        # Auto-reap orphaned/crashed workers with startup grace window so t=0ms pollJobs never races
        if [ "$is_done" != "true" ]; then
            local pfile="$JOBS_DIR/${jid_base}.pid"
            local mtime_s age_s is_dead=0
            mtime_s="$(stat -c '%Y' "$jf" 2>/dev/null || echo "$now_ep")"
            age_s=$((now_ep - mtime_s))
            if [ -f "$pfile" ]; then
                if [ "$age_s" -ge 5 ]; then
                    local wpid
                    wpid="$(cat "$pfile" 2>/dev/null | tr -dc '0-9' || true)"
                    if [ -z "$wpid" ] || ! kill -0 "$wpid" 2>/dev/null; then
                        is_dead=1
                    fi
                fi
            else
                if [ "$age_s" -ge 30 ]; then
                    is_dead=1
                fi
            fi
            if [ "$is_dead" -eq 1 ]; then
                local tmp_reap="${jf}.reap.$$"
                if jq --argjson fin "$now_ep" --arg upd "$(date -Iseconds)" '
                    . + {
                        phase: "error", phase_label: "已重置",
                        done: true, ok: false, speed_bps: 0, speed_human: "0 B/s",
                        message: "检测到残留的未完成下载任务，已自动重置，请重新点击安装",
                        updated_at: $upd, finished_epoch: $fin
                    }
                ' "$jf" > "$tmp_reap" 2>/dev/null; then
                    mv -f "$tmp_reap" "$jf"
                else
                    rm -f "$tmp_reap" "$jf" 2>/dev/null || true
                fi
                rm -f "$pfile" "$JOBS_DIR/${jid_base}.req" "$CACHE_DIR/pkgs/.${jid_base}.part" 2>/dev/null || true
            fi
        fi
        local item
        item="$(cat "$jf" 2>/dev/null || true)"
        [ -n "$item" ] || continue
        jobs="$(echo "$jobs" | jq --argjson it "$item" '. + [$it]')"
    done
    jobs="$(echo "$jobs" | jq 'sort_by(.started_at) | reverse')"
    jq -n --argjson jobs "$jobs" '{ok:true, jobs:$jobs}'
}

cmd_job_cancel() {
    ensure_dirs fast
    local req="${1:-}"
    local jid="" app_id=""
    if [ -n "$req" ] && [ -f "$req" ]; then
        jid="$(jq -r '.job_id // ""' "$req" 2>/dev/null || true)"
        app_id="$(jq -r '.app_id // ""' "$req" 2>/dev/null || true)"
    fi
    local now_ep
    now_ep="$(date +%s)"
    local cancelled=0
    local jf
    for jf in "$JOBS_DIR"/*.json; do
        [ -f "$jf" ] || continue
        local bjid jaid
        bjid="$(basename "$jf" .json)"
        jaid="$(jq -r '.app_id // ""' "$jf" 2>/dev/null || true)"
        if [ -n "$jid" ] && [ "$bjid" != "$jid" ]; then continue; fi
        if [ -z "$jid" ] && [ -n "$app_id" ] && [ "$jaid" != "$app_id" ]; then continue; fi
        local pfile="$JOBS_DIR/${bjid}.pid"
        # Mark cancelled BEFORE signaling worker so EXIT trap & download loop never overwrite or false-report job-crash
        : > "$JOBS_DIR/${bjid}.cancelled" 2>/dev/null || true
        rm -f "$JOBS_DIR/${bjid}.req" 2>/dev/null || true
        if [ -f "$pfile" ]; then
            local wpid wcmd
            wpid="$(cat "$pfile" 2>/dev/null | tr -dc '0-9' || true)"
            if [ -n "$wpid" ] && kill -0 "$wpid" 2>/dev/null; then
                wcmd="$(tr '\0' ' ' < "/proc/${wpid}/cmdline" 2>/dev/null || true)"
                if [[ "$wcmd" == *job-worker-install* ]]; then
                    kill -TERM -- "-$wpid" 2>/dev/null || true
                    kill -TERM "$wpid" 2>/dev/null || true
                    pkill -TERM -P "$wpid" 2>/dev/null || true
                    local _wt
                    for _wt in 1 2 3 4 5; do
                        kill -0 "$wpid" 2>/dev/null || break
                        sleep 0.1
                    done
                    if kill -0 "$wpid" 2>/dev/null; then
                        kill -KILL -- "-$wpid" 2>/dev/null || true
                        pkill -KILL -P "$wpid" 2>/dev/null || true
                        kill -KILL "$wpid" 2>/dev/null || true
                    fi
                fi
            fi
            rm -f "$pfile" 2>/dev/null || true
        fi
        # Write terminal cancelled state AFTER worker is confirmed dead so no 250ms progress tick can race-overwrite it
        local tmp_c="${jf}.cancel.$$"
        if jq --argjson fin "$now_ep" --arg upd "$(date -Iseconds)" '
            . + {phase:"error", phase_label:"已取消", done:true, ok:false, speed_bps:0, speed_human:"0 B/s", message:"已取消下载任务，可随时重试", updated_at:$upd, finished_epoch:$fin}
        ' "$jf" > "$tmp_c" 2>/dev/null; then
            mv -f "$tmp_c" "$jf"
        else
            rm -f "$tmp_c" "$jf" 2>/dev/null || true
        fi
        rm -f "$CACHE_DIR/pkgs/.${bjid}.part" "$JOBS_DIR/${bjid}.cancelled" 2>/dev/null || true
        cancelled=$((cancelled + 1))
    done
    jq -n --argjson c "$cancelled" '{ok:true, cancelled:$c, message:"已取消下载任务，可重新点击安装"}'
}

cmd_job_start_install() {
    ensure_dirs
    local req="${1:-}"
    local app_id source_id perm_override rate_limit force_compat target_ver
    app_id="$(jq -r '.app_id // .id // ""' "$req")"
    source_id="$(jq -r '.source_id // ""' "$req")"
    perm_override="$(jq -r '.permission_level // ""' "$req")"
    rate_limit="$(jq -r '.rate_limit // ""' "$req")"
    force_compat="$(jq -r 'if .force_compat == true then "true" else "false" end' "$req")"
    target_ver="$(jq -r '.target_version // ""' "$req")"

    valid_id "$app_id" || die_json 1 "无效 app_id: $app_id"
    [ "$app_id" != "appstore.core" ] && [ "$app_id" != "appstore.hub" ] || die_json 43 "商店核心包请通过自升级通道更新"
    if [ -n "$rate_limit" ] && ! [[ "$rate_limit" =~ ^[0-9]+[kKmM]?$ ]]; then
        rate_limit=""
    fi

    local cat_json entry
    cat_json="$(cmd_catalog_json)"
    if [ -n "$source_id" ]; then
        entry="$(echo "$cat_json" | jq -c --arg id "$app_id" --arg sid "$source_id" '.apps[] | select(.app_id == $id and .source_id == $sid)' | head -n 1 || true)"
    else
        entry="$(echo "$cat_json" | jq -c --arg id "$app_id" '.apps[] | select(.app_id == $id and .hijack_blocked == false)' | head -n 1 || true)"
    fi
    [ -n "$entry" ] || die_json 1 "目录中未找到应用: $app_id"

    local hijack compat_st compat_rsn
    hijack="$(echo "$entry" | jq -r '.hijack_blocked')"
    [ "$hijack" != "true" ] || die_json 43 "Source-Pinning 安全拦截：该第三方源试图覆盖官方源或已钉扎来源的应用 (${app_id})"
    if [ -n "$target_ver" ]; then
        local chosen_v
        chosen_v="$(echo "$entry" | jq -c --arg v "$target_ver" '(.available_versions // [])[] | select(.version == $v)' | head -n 1 || true)"
        [ -n "$chosen_v" ] || die_json 1 "源内未找到指定版本: ${app_id} v${target_ver}"
        entry="$(jq -nc --argjson e "$entry" --argjson v "$chosen_v" '$e + $v')"
    fi
    local min_sv
    min_sv="$(echo "$entry" | jq -r '.min_store_version // ""')"
    if [ -n "$min_sv" ] && semver_gt "$min_sv" "$CUR_VER"; then
        jq -n --arg req "$min_sv" --arg cur "$CUR_VER" --arg id "$app_id" \
            '{ok:false, store_upgrade_required:true, min_store_version:$req, current_store_version:$cur, message:("该应用 (" + $id + ") 要求 PlaidBox 商店 >= v" + $req + "（当前 v" + $cur + "），请先完成商店升级")}'
        exit 49
    fi
    compat_st="$(echo "$entry" | jq -r '.compat_report.status // "compatible"')"
    if [ "$compat_st" != "compatible" ] && [ "$force_compat" != "true" ]; then
        compat_rsn="$(echo "$entry" | jq -r '(.compat_report.reasons // []) | join("；")')"
        die_json 49 "兼容性检查拦截：${compat_rsn}（如需尝试请勾选强制安装）"
    fi

    local sid pver total_sz
    sid="$(echo "$entry" | jq -r '.source_id')"
    pver="$(echo "$entry" | jq -r '.version')"
    total_sz="$(echo "$entry" | jq -r '.size_bytes // 0')"

    # Clean stale/finished jobs for this app; reuse live worker if one is already actively running
    local existing_live
    existing_live="$(purge_old_app_jobs "$app_id")"
    if [ -n "$existing_live" ]; then
        jq -n --arg jid "$existing_live" --arg aid "$app_id" --arg sid "$sid" --arg ver "$pver" \
            '{ok:true, job_id:$jid, app_id:$aid, source_id:$sid, version:$ver, message:("应用 " + $aid + " 正在后台下载中，已自动接管进度")}'
        return 0
    fi

    local jid started_at
    jid="job-$(date +%s)-$$-$(openssl rand -hex 3)"
    started_at="$(date -Iseconds)"

    jq -n --argjson entry "$entry" --arg po "$perm_override" --arg rl "$rate_limit" --arg st "$started_at" \
        '{entry:$entry, perm_override:$po, rate_limit:$rl, started_at:$st}' > "$JOBS_DIR/${jid}.req"
    chmod 600 "$JOBS_DIR/${jid}.req"

    write_job_json "$jid" "$app_id" "$sid" "$pver" "queued" "准备下载" 1 0 "${total_sz:-0}" 0 false null "正在启动下载任务..." "$started_at" 0

    (
        APPSTORE_LOCK_HELD=0
        export APPSTORE_LOCK_HELD
        exec </dev/null >> "$JOBS_LOG" 2>&1 6>&- 7>&- 8>&- 9>&-
        setsid /bin/bash "$STORE_DIR/bin/appstore-ctl.sh" job-worker-install "$jid" &
        local wpid="$!"
        printf '%s\n' "$wpid" > "$JOBS_DIR/${jid}.pid.tmp.$$" && mv -f "$JOBS_DIR/${jid}.pid.tmp.$$" "$JOBS_DIR/${jid}.pid"
    )

    jq -n --arg jid "$jid" --arg aid "$app_id" --arg sid "$sid" --arg ver "$pver" \
        '{ok:true, job_id:$jid, app_id:$aid, source_id:$sid, version:$ver, message:("已开始后台下载并安装 " + $aid + " v" + $ver)}'
}

cmd_job_update_all() {
    ensure_dirs
    local cat_json updatables
    cat_json="$(cmd_catalog_json)"
    updatables="$(echo "$cat_json" | jq -c '[.apps[] | select(.installed == true and .update_available == true and .hijack_blocked == false and (.store_upgrade_required != true) and ((.compat_report.status // "compatible") == "compatible"))]')"
    local cnt
    cnt="$(echo "$updatables" | jq 'length')"
    if [ "$cnt" -eq 0 ]; then
        jq -n '{ok:true, count:0, job_ids:[], app_ids:[], message:"所有已安装应用均已是当前车机最新兼容版本"}'
        return 0
    fi

    local jids='[]' aids='[]' started_cnt=0
    while IFS= read -r entry; do
        [ -n "$entry" ] || continue
        local aid sid pver total_sz granted_lv active_dup=0
        aid="$(echo "$entry" | jq -r '.app_id')"
        sid="$(echo "$entry" | jq -r '.source_id')"
        pver="$(echo "$entry" | jq -r '.version')"
        total_sz="$(echo "$entry" | jq -r '.size_bytes // 0')"
        granted_lv="$(echo "$entry" | jq -r '.granted_level // ""')"

        local existing_live
        existing_live="$(purge_old_app_jobs "$aid")"
        if [ -n "$existing_live" ]; then continue; fi

        local jid started_at
        jid="job-$(date +%s)-$$-$(openssl rand -hex 3)"
        started_at="$(date -Iseconds)"
        jq -n --argjson entry "$entry" --arg po "$granted_lv" --arg rl "" --arg st "$started_at" \
            '{entry:$entry, perm_override:$po, rate_limit:$rl, started_at:$st}' > "$JOBS_DIR/${jid}.req"
        chmod 600 "$JOBS_DIR/${jid}.req"
        write_job_json "$jid" "$aid" "$sid" "$pver" "queued" "准备升级" 1 0 "${total_sz:-0}" 0 false null "正在启动升级至 v${pver}..." "$started_at" 0
        (
            APPSTORE_LOCK_HELD=0
            export APPSTORE_LOCK_HELD
            exec </dev/null >> "$JOBS_LOG" 2>&1 6>&- 7>&- 8>&- 9>&-
            setsid /bin/bash "$STORE_DIR/bin/appstore-ctl.sh" job-worker-install "$jid" &
            local wpid="$!"
            printf '%s\n' "$wpid" > "$JOBS_DIR/${jid}.pid.tmp.$$" && mv -f "$JOBS_DIR/${jid}.pid.tmp.$$" "$JOBS_DIR/${jid}.pid"
        )

        jids="$(echo "$jids" | jq --arg j "$jid" '. + [$j]')"
        aids="$(echo "$aids" | jq --arg a "$aid" '. + [$a]')"
        started_cnt=$((started_cnt + 1))
    done < <(echo "$updatables" | jq -c '.[]')

    jq -n --argjson c "$started_cnt" --argjson jids "$jids" --argjson aids "$aids" \
        '{ok:true, count:$c, job_ids:$jids, app_ids:$aids, message:("已启动 " + ($c|tostring) + " 款应用的后台批量更新")}'
}

# Global state for job-worker EXIT trap (MUST NOT be function-local so EXIT trap never hits unbound variable)
JW_TERMINAL_WRITTEN=0
JW_JID=""
JW_APP_ID=""
JW_SID=""
JW_PVER=""
JW_TOTAL_SZ=0
JW_STARTED_AT=""
JW_PFILE=""
JW_SPEC=""
JW_PART_FILE=""
JW_INST_TMP=""
JW_UNPACK_DIR=""
JW_CURL_PID=""
JW_LAST_LINE=0
JW_SIGNAL=""

is_lifecycle_transition_active() {
    local lt="$RUN_DIR/lifecycle.transition"
    [ -f "$lt" ] || return 1
    local now_s mtime_s
    now_s="$(date +%s)"
    mtime_s="$(stat -c '%Y' "$lt" 2>/dev/null || echo 0)"
    [ $((now_s - mtime_s)) -lt 45 ]
}

job_worker_cleanup_trap() {
    local exit_rc=$?
    set +eu
    if [ -n "${JW_CURL_PID:-}" ] && kill -0 "$JW_CURL_PID" 2>/dev/null; then
        kill -TERM "$JW_CURL_PID" 2>/dev/null || true
        kill -KILL "$JW_CURL_PID" 2>/dev/null || true
    fi
    JW_CURL_PID=""
    if [ "${JW_TERMINAL_WRITTEN:-0}" -ne 1 ] && [ -n "${JW_JID:-}" ]; then
        local jf="$JOBS_DIR/${JW_JID}.json"
        local is_cancelled=0
        if [ -f "$JOBS_DIR/${JW_JID}.cancelled" ]; then
            is_cancelled=1
        elif [ -f "$jf" ] && jq -e '.done == true and (.phase_label == "已取消")' "$jf" >/dev/null 2>&1; then
            is_cancelled=1
        fi
        if [ "$is_cancelled" -eq 1 ]; then
            rm -f "$JOBS_DIR/${JW_JID}.cancelled" 2>/dev/null || true
        elif [ -n "${JW_SIGNAL:-}" ] && is_lifecycle_transition_active; then
            write_job_json "$JW_JID" "${JW_APP_ID:-unknown}" "${JW_SID:-official}" "${JW_PVER:-}" "error" "已暂停" 0 0 "${JW_TOTAL_SZ:-0}" 0 true false "商店服务重载，下载已暂停，请点击重试" "${JW_STARTED_AT:-}" "$(date +%s)" 2>/dev/null || true
        else
            local reason="后台下载异常中断 (line=${JW_LAST_LINE:-0}, rc=${exit_rc}${JW_SIGNAL:+, sig=${JW_SIGNAL}})，请点击重试"
            write_job_json "$JW_JID" "${JW_APP_ID:-unknown}" "${JW_SID:-official}" "${JW_PVER:-}" "error" "下载中断" 0 0 "${JW_TOTAL_SZ:-0}" 0 true false "$reason" "${JW_STARTED_AT:-}" "$(date +%s)" 2>/dev/null || true
            report_auto_error_bg "job-crash" "${JW_APP_ID:-unknown}" "$exit_rc" "$reason"
        fi
    fi
    if [ -n "${JW_PFILE:-}" ]; then rm -f "$JW_PFILE" 2>/dev/null || true; fi
    if [ -n "${JW_SPEC:-}" ]; then rm -f "$JW_SPEC" 2>/dev/null || true; fi
    if [ -n "${JW_PART_FILE:-}" ]; then rm -f "$JW_PART_FILE" 2>/dev/null || true; fi
    if [ -n "${JW_INST_TMP:-}" ]; then rm -f "$JW_INST_TMP" 2>/dev/null || true; fi
    if [ -n "${JW_UNPACK_DIR:-}" ]; then rm -rf "$JW_UNPACK_DIR" 2>/dev/null || true; fi
}

cmd_job_worker_install() {
    escape_restricted_cgroup
    ensure_dirs fast
    JW_TERMINAL_WRITTEN=0
    JW_LAST_LINE=0
    JW_SIGNAL=""
    JW_JID="${1:-}"
    JW_SPEC="$JOBS_DIR/${JW_JID}.req"
    JW_PFILE="$JOBS_DIR/${JW_JID}.pid"
    JW_PART_FILE="$CACHE_DIR/pkgs/.${JW_JID}.part"
    JW_INST_TMP="$RUN_DIR/inst.${JW_JID}.out"
    JW_UNPACK_DIR=""
    local jid="$JW_JID"
    local spec="$JW_SPEC"
    local pfile="$JW_PFILE"
    local part_file="$JW_PART_FILE"
    [ -f "$spec" ] || exit 1
    printf '%s\n' "$$" > "${pfile}.tmp.$$" && mv -f "${pfile}.tmp.$$" "$pfile"

    trap 'JW_LAST_LINE=$LINENO' ERR
    trap 'JW_SIGNAL=TERM; exit 143' TERM INT HUP
    trap job_worker_cleanup_trap EXIT

    local entry perm_override rate_limit started_at
    entry="$(jq -c '.entry' "$spec")"
    perm_override="$(jq -r '.perm_override // ""' "$spec")"
    rate_limit="$(jq -r '.rate_limit // ""' "$spec")"
    started_at="$(jq -r '.started_at // ""' "$spec")"
    JW_STARTED_AT="$started_at"

    local app_id sid purl exp_sha pver pub_fp strust total_sz
    app_id="$(echo "$entry" | jq -r '.app_id')"
    sid="$(echo "$entry" | jq -r '.source_id')"
    purl="$(echo "$entry" | jq -r '.package_url')"
    exp_sha="$(echo "$entry" | jq -r '.sha256 // ""')"
    pver="$(echo "$entry" | jq -r '.version')"
    pub_fp="$(echo "$entry" | jq -r '.pubkey_sha256 // ""')"
    strust="$(echo "$entry" | jq -r '.trust_level // "unverified"')"
    total_sz="$(echo "$entry" | jq -r '.size_bytes // 0')"
    JW_APP_ID="$app_id"
    JW_SID="$sid"
    JW_PVER="$pver"
    JW_TOTAL_SZ="${total_sz:-0}"

    # Serialize multi-app burst installs cleanly via job-worker.lock so RAM, bandwidth & state.lock never thrash
    local jw_lock="$RUN_DIR/job-worker.lock"
    exec 8>"$jw_lock"
    if ! flock -x -n 8 && ! try_acquire_or_heal_flock "$jw_lock" 8 "*job-worker-install*"; then
        local q_waits=0
        while ! flock -x -w 2 8; do
            q_waits=$((q_waits + 1))
            if [ $((q_waits % 3)) -eq 0 ]; then
                if try_acquire_or_heal_flock "$jw_lock" 8 "*job-worker-install*"; then
                    break
                fi
            fi
            write_job_json "$jid" "$app_id" "$sid" "$pver" "queued" "排队等待安装" 1 0 "${total_sz:-0}" 0 false null "前方应用正在安装，排队依次执行中..." "$started_at" 0
            if [ "$q_waits" -ge 180 ]; then
                JW_TERMINAL_WRITTEN=1
                write_job_json "$jid" "$app_id" "$sid" "$pver" "error" "排队超时" 0 0 "${total_sz:-0}" 0 true false "安装队列等待超时，请重试" "$started_at" "$(date +%s)"
                report_auto_error_bg "job-queue-timeout" "$app_id" 124 "安装队列等待超时"
                exit 1
            fi
        done
    fi

    if [ -z "$perm_override" ] && [ "$strust" = "unverified" ]; then
        perm_override="L1"
    fi

    # Probe Content-Length via HEAD if catalog omitted size_bytes
    if [ "${total_sz:-0}" -le 0 ] && [[ "$purl" == http* ]]; then
        cf_prepare_curl_opts "$purl"
        local cl
        cl="$(curl -fsSI --http1.1 --connect-timeout 4 --max-time 6 ${CF_CURL_OPTS[@]+"${CF_CURL_OPTS[@]}"} "$purl" 2>/dev/null | awk 'tolower($1)=="content-length:" {gsub(/\r/,"",$2); print $2; exit}' || true)"
        if [[ "$cl" =~ ^[0-9]+$ ]] && [ "$cl" -gt 0 ]; then
            total_sz="$cl"
        fi
    fi

    local pkg_file="$CACHE_DIR/pkgs/${app_id}-${pver}.tpkg.tar.gz"
    local pkg_bn
    pkg_bn="$(basename "$purl")"
    local builtin_pkg="$REL_DIR/builtin/pkgs/${pkg_bn}"
    local local_repo_pkg="$STORE_DIR/local-repos/${sid}/pkgs/${pkg_bn}"
    rm -f "$part_file"

    write_job_json "$jid" "$app_id" "$sid" "$pver" "downloading" "正在下载" 2 0 "${total_sz:-0}" 0 false null "正在连接软件源下载..." "$started_at" 0

    local dl_ok=0
    local start_ms prev_ms prev_bytes cur_bytes cur_ms dt_ms dbytes spd pct
    start_ms="$(now_uptime_ms)"
    prev_ms="$start_ms"
    prev_bytes=0
    spd=0

    if [[ "$purl" == file://* ]]; then
        local fp="${purl#file://}"
        if [ -f "$fp" ]; then
            cp -f "$fp" "$part_file"
            cur_bytes="$(wc -c < "$part_file" 2>/dev/null | tr -d ' \r\n' || echo 0)"
            if [ "${total_sz:-0}" -le 0 ]; then total_sz="$cur_bytes"; fi
            write_job_json "$jid" "$app_id" "$sid" "$pver" "downloading" "本地镜像读取完成" 88 "$cur_bytes" "$total_sz" "$cur_bytes" false null "本地包读取完成" "$started_at" 0
            dl_ok=1
        fi
    else
        local chdr
        chdr="$(plaidbox_client_hdr)"
        cf_prepare_curl_opts "$purl"
        local dl_try=1 dl_rc=1 dl_msg="正在下载安装包..."
        for dl_try in 1 2 3; do
            local -a curl_args=(-fsSL --http1.1 --connect-timeout 10 --max-time 300 --speed-time 15 --speed-limit 1024 --max-filesize 268435456 -H "$chdr" -o "$part_file")
            if [ "${#CF_CURL_OPTS[@]}" -gt 0 ]; then
                curl_args+=("${CF_CURL_OPTS[@]}")
            fi
            if [ -s "$part_file" ]; then
                curl_args+=(-C -)
            fi
            if [ -n "$rate_limit" ]; then
                curl_args+=(--limit-rate "$rate_limit")
            fi
            if [ "$dl_try" -gt 1 ]; then
                dl_msg="网络波动，已切换优选节点断点续传 (${dl_try}/3)..."
            elif [ -n "$CF_ACTIVE_IP" ]; then
                dl_msg="正在通过优选节点下载安装包..."
            fi
            curl "${curl_args[@]}" "$purl" >/dev/null 2>&1 &
            local cpid=$!
            JW_CURL_PID="$cpid"
            local tick=0
            while kill -0 "$cpid" 2>/dev/null; do
                { sleep 0.25; } 2>/dev/null || true
                if [ -f "$JOBS_DIR/${jid}.cancelled" ]; then
                    kill -TERM "$cpid" 2>/dev/null || true
                    exit 143
                fi
                tick=$((tick + 1))
                cur_bytes=0
                if [ -f "$part_file" ]; then
                    cur_bytes="$(wc -c < "$part_file" 2>/dev/null | tr -d ' \r\n' || echo 0)"
                    if [ -z "$cur_bytes" ]; then cur_bytes=0; fi
                fi
                cur_ms="$(now_uptime_ms)"
                dt_ms=$((cur_ms - prev_ms))
                dbytes=$((cur_bytes - prev_bytes))
                if [ "$dt_ms" -ge 100 ] && [ "$dbytes" -gt 0 ]; then
                    spd=$((dbytes * 1000 / dt_ms))
                    prev_ms="$cur_ms"
                    prev_bytes="$cur_bytes"
                elif [ "$cur_bytes" -gt 0 ]; then
                    local tot_ms=$((cur_ms - start_ms))
                    if [ "$tot_ms" -gt 0 ]; then spd=$((cur_bytes * 1000 / tot_ms)); fi
                fi
                if [ "${total_sz:-0}" -gt 0 ]; then
                    pct=$((2 + (cur_bytes * 86 / total_sz)))
                    if [ "$pct" -lt 2 ]; then pct=2; fi
                    if [ "$pct" -gt 88 ]; then pct=88; fi
                else
                    pct=$((10 + tick * 3))
                    if [ "$pct" -gt 82 ]; then pct=82; fi
                fi
                write_job_json "$jid" "$app_id" "$sid" "$pver" "downloading" "正在下载" "$pct" "$cur_bytes" "${total_sz:-0}" "$spd" false null "$dl_msg" "$started_at" 0
            done
            dl_rc=0
            wait "$cpid" 2>/dev/null || dl_rc=$?
            JW_CURL_PID=""
            if [ "$dl_rc" -eq 0 ] && [ -s "$part_file" ]; then
                dl_ok=1
                break
            fi
            if [ "$dl_rc" -eq 33 ]; then
                rm -f "$part_file" 2>/dev/null || true
            fi
            if [ "$dl_try" -lt 3 ]; then
                local next_try=$((dl_try + 1))
                local failed_ip="$CF_ACTIVE_IP"
                cf_invalidate_cache
                if [ "$dl_try" -eq 1 ]; then
                    cf_prepare_curl_opts "$purl" "$failed_ip"
                else
                    CF_CURL_OPTS=()
                    CF_ACTIVE_IP=""
                fi
                write_job_json "$jid" "$app_id" "$sid" "$pver" "downloading" "切换优选重试" "$pct" "$cur_bytes" "${total_sz:-0}" 0 false null "网络波动，已切换优选节点断点续传 (${next_try}/3)..." "$started_at" 0
            fi
        done
    fi

    if [ "$dl_ok" -ne 1 ]; then
        rm -f "$part_file"
        if [ -f "$local_repo_pkg" ]; then
            cp -f "$local_repo_pkg" "$part_file"
            dl_ok=1
            write_job_json "$jid" "$app_id" "$sid" "$pver" "downloading" "切换离线镜像包" 88 "$(wc -c < "$part_file" 2>/dev/null | tr -d ' \r\n' || echo 0)" "${total_sz:-0}" 0 false null "网络不可达，已切换本地验签镜像包" "$started_at" 0
        elif [ -f "$builtin_pkg" ] && [ "$sid" = "official" ]; then
            cp -f "$builtin_pkg" "$part_file"
            dl_ok=1
            write_job_json "$jid" "$app_id" "$sid" "$pver" "downloading" "切换离线内置包" 88 "$(wc -c < "$part_file" 2>/dev/null | tr -d ' \r\n' || echo 0)" "${total_sz:-0}" 0 false null "网络不可达，已切换官方内置离线包" "$started_at" 0
        else
            rm -f "$spec"
            JW_TERMINAL_WRITTEN=1
            write_job_json "$jid" "$app_id" "$sid" "$pver" "error" "下载失败" 0 0 "${total_sz:-0}" 0 true false "下载安装包失败: $purl" "$started_at" "$(date +%s)"
            report_auto_error_bg "job-download" "$app_id" 1 "下载安装包失败: $purl"
            exit 1
        fi
    fi

    mv -f "$part_file" "$pkg_file"
    cur_bytes="$(wc -c < "$pkg_file" 2>/dev/null | tr -d ' \r\n' || echo 0)"
    if [ "${total_sz:-0}" -le 0 ]; then total_sz="$cur_bytes"; fi
    local end_ms tot_ms
    end_ms="$(now_uptime_ms)"
    tot_ms=$((end_ms - start_ms))
    if [ "$tot_ms" -gt 0 ]; then spd=$((cur_bytes * 1000 / tot_ms)); fi

    write_job_json "$jid" "$app_id" "$sid" "$pver" "verifying" "SHA-256 校验中" 92 "$cur_bytes" "$total_sz" "$spd" false null "正在校验 SHA-256 签名完整性..." "$started_at" 0

    local got_sha
    got_sha="$(sha256sum "$pkg_file" | awk '{print $1}')"
    if [ -n "$exp_sha" ] && [ "$got_sha" != "$exp_sha" ]; then
        # Auto-heal stale local index cache: resync signed source once before declaring tamper
        if sync_one_source "$sid" >/dev/null 2>&1 && [ -s "$CACHE_DIR/repos/$sid/index.json" ]; then
            local fresh_sha
            fresh_sha="$(jq -r --arg id "$app_id" --arg v "$pver" '.packages[] | select(.app_id == $id and .version == $v) | .sha256 // ""' "$CACHE_DIR/repos/$sid/index.json" 2>/dev/null | head -n 1 || true)"
            if [ -n "$fresh_sha" ]; then exp_sha="$fresh_sha"; fi
        fi
        if [ "$got_sha" != "$exp_sha" ]; then
            rm -f "$pkg_file" "$spec"
            JW_TERMINAL_WRITTEN=1
            write_job_json "$jid" "$app_id" "$sid" "$pver" "error" "校验失败" 92 "$cur_bytes" "$total_sz" 0 true false "安装包 SHA-256 校验失败（已重新同步软件源核验仍不匹配，疑似被篡改）" "$started_at" "$(date +%s)"
            report_auto_error_bg "job-sha256" "$app_id" 43 "安装包 SHA-256 校验失败"
            exit 1
        fi
    fi

    write_job_json "$jid" "$app_id" "$sid" "$pver" "installing" "解压并挂载应用" 96 "$cur_bytes" "$total_sz" "$spd" false null "正在解压并挂载应用到车机..." "$started_at" 0

    local tmpd
    mkdir -p "$STORE_DIR/staging"
    tmpd="$(mktemp -d "$STORE_DIR/staging/unpack.${jid}.XXXXXX")"
    JW_UNPACK_DIR="$tmpd"
    if ! tar -xzf "$pkg_file" -C "$tmpd" 2>>"$JOBS_LOG"; then
        rm -rf "$tmpd" "$spec"
        JW_UNPACK_DIR=""
        JW_TERMINAL_WRITTEN=1
        write_job_json "$jid" "$app_id" "$sid" "$pver" "error" "解压失败" 96 "$cur_bytes" "$total_sz" 0 true false "安装包 tar.gz 解压失败" "$started_at" "$(date +%s)"
        report_auto_error_bg "job-unpack" "$app_id" 1 "安装包 tar.gz 解压失败"
        exit 1
    fi
    local top
    top="$(find "$tmpd" -mindepth 1 -maxdepth 1 -type d | head -n 1 || true)"
    if [ -z "$top" ] || [ "$(basename "$top")" != "$app_id" ]; then
        rm -rf "$tmpd" "$spec"
        JW_UNPACK_DIR=""
        JW_TERMINAL_WRITTEN=1
        write_job_json "$jid" "$app_id" "$sid" "$pver" "error" "包结构无效" 96 "$cur_bytes" "$total_sz" 0 true false "安装包顶层目录名必须为 ${app_id}" "$started_at" "$(date +%s)"
        report_auto_error_bg "job-manifest" "$app_id" 1 "安装包顶层目录名无效"
        exit 1
    fi

    local inst_out="" inst_rc=0
    install_extracted_pkg "$top" "$app_id" "$sid" "$pub_fp" "$perm_override" > "$JW_INST_TMP" 2>>"$JOBS_LOG" || inst_rc=$?
    inst_out="$(cat "$JW_INST_TMP" 2>/dev/null || true)"
    rm -rf "$tmpd" "$spec" "$JW_INST_TMP"
    JW_UNPACK_DIR=""

    JW_TERMINAL_WRITTEN=1
    if [ "$inst_rc" -eq 0 ]; then
        auto_trim_pkg_cache "$app_id"
        local ok_msg
        ok_msg="$(echo "$inst_out" | jq -r '.message // "安装完成"' 2>/dev/null || echo "安装完成")"
        write_job_json "$jid" "$app_id" "$sid" "$pver" "done" "安装完成" 100 "$cur_bytes" "$total_sz" "$spd" true true "$ok_msg" "$started_at" "$(date +%s)"
    else
        local err_msg
        err_msg="$(echo "$inst_out" | jq -r '.message // empty' 2>/dev/null || echo "$inst_out")"
        if [ -z "$err_msg" ]; then err_msg="安装过程返回错误 (rc=$inst_rc)"; fi
        write_job_json "$jid" "$app_id" "$sid" "$pver" "error" "安装失败" 96 "$cur_bytes" "$total_sz" 0 true false "$err_msg" "$started_at" "$(date +%s)"
        report_auto_error_bg "job-install" "$app_id" "$inst_rc" "$err_msg"
    fi
}

# --- Subsystem C: Built-in App Log Viewer, Companion Service Restart, Data Cleaner & Storage GC ---
list_app_data_dirs() {
    local app_id="$1"
    valid_id "$app_id" || return 0
    [ "$app_id" != "appstore.hub" ] || return 0
    local found=0 cand
    for cand in "/opt/games/var/WebApp.${app_id}" "/opt/games/var/Plugin.${app_id}" "/opt/games/var/service-${app_id}"; do
        if [ -d "$cand" ]; then
            echo "$cand"
            found=1
        fi
    done
    if [ "$found" -eq 0 ]; then
        echo "/opt/games/var/WebApp.${app_id}"
    fi
}

is_stock_webapp_id() {
    local id="$1"
    if [ "$id" = "appstore.hub" ]; then return 0; fi
    if [ -d "$RUN_DIR/stock/web-apps" ]; then
        if [ -d "$RUN_DIR/stock/web-apps/$id" ]; then return 0; fi
        return 1
    fi
    if [ -d "/usr/tesla/UI/assets/web-apps/$id" ]; then return 0; fi
    return 1
}

auto_trim_pkg_cache() {
    local keep_app="${1:-}"
    [ -d "$CACHE_DIR/pkgs" ] || return 0
    # Remove old cached packages for the just-installed app (keep newest 1 if any)
    if [ -n "$keep_app" ]; then
        local f cnt=0
        while IFS= read -r f; do
            [ -f "$f" ] || continue
            cnt=$((cnt + 1))
            [ "$cnt" -gt 1 ] && rm -f "$f" 2>/dev/null || true
        done < <(ls -1t "$CACHE_DIR/pkgs/${keep_app}-"*.tpkg.tar.gz 2>/dev/null || true)
    fi
    # Cap total pkg cache at 24 MB by evicting oldest archives
    local cur_kb
    cur_kb="$(du -sk "$CACHE_DIR/pkgs" 2>/dev/null | awk '{print $1}' || echo 0)"
    if [ "${cur_kb:-0}" -gt 24576 ]; then
        local f
        while IFS= read -r f; do
            [ -f "$f" ] || continue
            rm -f "$f" 2>/dev/null || true
            cur_kb="$(du -sk "$CACHE_DIR/pkgs" 2>/dev/null | awk '{print $1}' || echo 0)"
            if [ "${cur_kb:-0}" -le 16384 ]; then break; fi
        done < <(ls -1tr "$CACHE_DIR/pkgs"/*.tpkg.tar.gz 2>/dev/null || true)
    fi
}

app_has_companion_service() {
    local app_id="$1"
    [ -f "$WEBAPPS_DIR/$app_id/service/run" ] || [ -f "$SERVICES_DIR/$app_id/service/run" ]
}

cmd_storage_json() {
    ensure_dirs fast
    local df_line total_mb=0 used_mb=0 free_mb=0 used_pct=0
    df_line="$(df -Pm /opt/games/usr 2>/dev/null | awk 'NR==2 {print $2, $3, $4, $5}' || true)"
    if [ -n "$df_line" ]; then
        read -r total_mb used_mb free_mb used_pct <<< "$df_line"
        used_pct="${used_pct%%%}"
    fi
    [[ "$total_mb" =~ ^[0-9]+$ ]] || total_mb=0
    [[ "$used_mb" =~ ^[0-9]+$ ]] || used_mb=0
    [[ "$free_mb" =~ ^[0-9]+$ ]] || free_mb=0
    [[ "$used_pct" =~ ^[0-9]+$ ]] || used_pct=0

    local pkg_cache_kb=0 staging_kb=0
    if [ -d "$CACHE_DIR/pkgs" ]; then pkg_cache_kb="$(du -sk "$CACHE_DIR/pkgs" 2>/dev/null | awk '{print $1}' || echo 0)"; fi
    if [ -d "$STORE_DIR/staging" ]; then staging_kb="$(du -sk "$STORE_DIR/staging" 2>/dev/null | awk '{print $1}' || echo 0)"; fi
    local cache_total_kb=$(( ${pkg_cache_kb:-0} + ${staging_kb:-0} ))

    local prev_ver
    prev_ver="$(cat "$STORE_DIR/previous_version" 2>/dev/null | tr -d ' \r\n' || true)"
    local old_rel_kb=0 old_rels='[]'
    if [ -d "$STORE_DIR/releases" ]; then
        for rd in "$STORE_DIR/releases"/*; do
            [ -d "$rd" ] || continue
            local rver
            rver="$(basename "$rd")"
            if [ "$rver" = "$CUR_VER" ]; then continue; fi
            if [ -n "$prev_ver" ] && [ "$rver" = "$prev_ver" ]; then continue; fi
            local rkb
            rkb="$(du -sk "$rd" 2>/dev/null | awk '{print $1}' || echo 0)"
            old_rel_kb=$((old_rel_kb + ${rkb:-0}))
            old_rels="$(echo "$old_rels" | jq --arg v "$rver" --argjson kb "${rkb:-0}" '. + [{version:$v, size_kb:$kb}]')"
        done
    fi

    local rb_kb=0 orphan_rb_kb=0
    if [ -d "$ROLLBACK_DIR" ]; then
        for rbd in "$ROLLBACK_DIR"/*; do
            [ -d "$rbd" ] || continue
            local rid kb
            rid="$(basename "$rbd")"
            kb="$(du -sk "$rbd" 2>/dev/null | awk '{print $1}' || echo 0)"
            rb_kb=$((rb_kb + ${kb:-0}))
            if ! jq -e --arg id "$rid" 'has($id)' "$INSTALLED_FILE" >/dev/null 2>&1; then
                orphan_rb_kb=$((orphan_rb_kb + ${kb:-0}))
            fi
        done
    fi

    local orphan_data_kb=0 orphan_apps='[]'
    for vd in /opt/games/var/Plugin.* /opt/games/var/service-* /opt/games/var/WebApp.*; do
        [ -d "$vd" ] || continue
        local bn aid=""
        bn="$(basename "$vd")"
        case "$bn" in
            Plugin.*)   aid="${bn#Plugin.}" ;;
            service-*)  aid="${bn#service-}" ;;
            WebApp.*)   aid="${bn#WebApp.}" ;;
            *) continue ;;
        esac
        valid_id "$aid" || continue
        is_stock_webapp_id "$aid" && continue
        if jq -e --arg id "$aid" 'has($id)' "$INSTALLED_FILE" >/dev/null 2>&1; then
            continue
        fi
        local okb
        okb="$(du -sk "$vd" 2>/dev/null | awk '{print $1}' || echo 0)"
        orphan_data_kb=$((orphan_data_kb + ${okb:-0}))
        orphan_apps="$(echo "$orphan_apps" | jq --arg id "$aid" --arg dir "$vd" --argjson kb "${okb:-0}" '. + [{app_id:$id, path:$dir, size_kb:$kb}]')"
    done

    local ad_cnt
    ad_cnt="$(find "$STORE_DIR" -name '._*' -type f 2>/dev/null | wc -l | tr -d ' ' || echo 0)"
    local safe_reclaim_kb=$((cache_total_kb + old_rel_kb + orphan_rb_kb))

    jq -n \
        --argjson tot "$total_mb" --argjson used "$used_mb" --argjson free "$free_mb" --argjson pct "$used_pct" \
        --argjson pkb "$cache_total_kb" --argjson rkb "$old_rel_kb" --argjson orels "$old_rels" \
        --argjson rbkb "$rb_kb" --argjson orbkb "$orphan_rb_kb" \
        --argjson odkb "$orphan_data_kb" --argjson oapps "$orphan_apps" \
        --argjson adcnt "${ad_cnt:-0}" --argjson safe "$safe_reclaim_kb" \
        '{
            ok: true,
            total_mb: $tot, used_mb: $used, free_mb: $free, used_percent: $pct,
            pkg_cache_kb: $pkb,
            old_releases_kb: $rkb, old_releases: $orels,
            rollbacks_kb: $rbkb, orphan_rollbacks_kb: $orbkb,
            orphan_data_kb: $odkb, orphan_data_apps: $oapps,
            appledouble_count: $adcnt,
            safe_reclaimable_kb: $safe
        }'
}

cmd_storage_gc() {
    ensure_dirs
    acquire_state_lock
    local req="${1:-}"
    local inc_rb="false" inc_od="false"
    if [ -n "$req" ] && [ -f "$req" ]; then
        inc_rb="$(jq -r 'if .include_rollbacks == true then "true" else "false" end' "$req")"
        inc_od="$(jq -r 'if .include_orphan_data == true then "true" else "false" end' "$req")"
    fi

    local before_json
    before_json="$(cmd_storage_json)"
    local freed_kb=0

    # 1. Clear pkg cache & staging
    if [ -d "$CACHE_DIR/pkgs" ]; then
        local ckb
        ckb="$(du -sk "$CACHE_DIR/pkgs" 2>/dev/null | awk '{print $1}' || echo 0)"
        rm -rf "$CACHE_DIR/pkgs"/* 2>/dev/null || true
        freed_kb=$((freed_kb + ${ckb:-0}))
    fi
    if [ -d "$STORE_DIR/staging" ]; then
        local skb
        skb="$(du -sk "$STORE_DIR/staging" 2>/dev/null | awk '{print $1}' || echo 0)"
        rm -rf "$STORE_DIR/staging"/* 2>/dev/null || true
        freed_kb=$((freed_kb + ${skb:-0}))
    fi

    # 2. Remove stray macOS AppleDouble files
    find "$STORE_DIR" -name '._*' -type f -delete 2>/dev/null || true

    # 3. Prune historical releases (strictly preserve CUR_VER and previous_version)
    local prev_ver
    prev_ver="$(cat "$STORE_DIR/previous_version" 2>/dev/null | tr -d ' \r\n' || true)"
    if [ -d "$STORE_DIR/releases" ]; then
        for rd in "$STORE_DIR/releases"/*; do
            [ -d "$rd" ] || continue
            local rver
            rver="$(basename "$rd")"
            if [ "$rver" = "$CUR_VER" ]; then continue; fi
            if [ -n "$prev_ver" ] && [ "$rver" = "$prev_ver" ]; then continue; fi
            local rkb
            rkb="$(du -sk "$rd" 2>/dev/null | awk '{print $1}' || echo 0)"
            rm -rf "$rd" 2>/dev/null || true
            freed_kb=$((freed_kb + ${rkb:-0}))
        done
    fi

    # 4. Clean orphan rollbacks (or all rollbacks if requested)
    if [ -d "$ROLLBACK_DIR" ]; then
        for rbd in "$ROLLBACK_DIR"/*; do
            [ -d "$rbd" ] || continue
            local rid kb
            rid="$(basename "$rbd")"
            if [ "$inc_rb" = "true" ] || ! jq -e --arg id "$rid" 'has($id)' "$INSTALLED_FILE" >/dev/null 2>&1; then
                kb="$(du -sk "$rbd" 2>/dev/null | awk '{print $1}' || echo 0)"
                rm -rf "$rbd" 2>/dev/null || true
                freed_kb=$((freed_kb + ${kb:-0}))
            fi
        done
    fi
    if [ "$inc_rb" = "true" ]; then
        local itmp="${INSTALLED_FILE}.tmp.$$"
        jq 'with_entries(.value.rollback_version = null)' "$INSTALLED_FILE" > "$itmp" && mv -f "$itmp" "$INSTALLED_FILE"
    fi

    # 5. Clean completed job files in RAM
    if [ -d "$JOBS_DIR" ]; then
        for jf in "$JOBS_DIR"/*.json; do
            [ -f "$jf" ] || continue
            if jq -e '.done == true' "$jf" >/dev/null 2>&1; then
                rm -f "$jf" 2>/dev/null || true
            fi
        done
    fi

    # 6. Optional: clean orphan app data dirs under /opt/games/var (strict stock-webapp protection)
    if [ "$inc_od" = "true" ]; then
        for vd in /opt/games/var/Plugin.* /opt/games/var/service-* /opt/games/var/WebApp.*; do
            [ -d "$vd" ] || continue
            local bn aid=""
            bn="$(basename "$vd")"
            case "$bn" in
                Plugin.*)   aid="${bn#Plugin.}" ;;
                service-*)  aid="${bn#service-}" ;;
                WebApp.*)   aid="${bn#WebApp.}" ;;
                *) continue ;;
            esac
            valid_id "$aid" || continue
            is_stock_webapp_id "$aid" && continue
            if jq -e --arg id "$aid" 'has($id)' "$INSTALLED_FILE" >/dev/null 2>&1; then
                continue
            fi
            local okb
            okb="$(du -sk "$vd" 2>/dev/null | awk '{print $1}' || echo 0)"
            rm -rf "$vd" "/var/log/appstore-svc-${aid}.log" 2>/dev/null || true
            freed_kb=$((freed_kb + ${okb:-0}))
        done
    fi

    local after_json
    after_json="$(cmd_storage_json)"
    local msg
    if [ "$freed_kb" -ge 1024 ]; then
        msg="缓存与存储清理完成，共释放 $((freed_kb / 1024)).$(((freed_kb % 1024) * 10 / 1024)) MB 空间"
    else
        msg="缓存与存储清理完成，共释放 ${freed_kb} KB 空间"
    fi
    jq -n --argjson fkb "$freed_kb" --argjson st "$after_json" --arg msg "$msg" \
        '{ok:true, freed_kb:$fkb, storage:$st, message:$msg}'
}

cmd_app_logs() {
    ensure_dirs
    local req="${1:-}"
    local app_id lines
    app_id="$(jq -r '.app_id // .id // ""' "$req")"
    lines="$(jq -r '.lines // 120' "$req" 2>/dev/null || echo 120)"
    valid_id "$app_id" || die_json 1 "无效 app_id: $app_id"
    [[ "$lines" =~ ^[0-9]+$ ]] || lines=120
    if [ "$lines" -lt 20 ]; then lines=20; fi
    if [ "$lines" -gt 400 ]; then lines=400; fi

    local rec ptype perm_lv
    rec="$(jq -c --arg id "$app_id" '.[$id] // {}' "$INSTALLED_FILE")"
    ptype="$(echo "$rec" | jq -r '.type // "webapp"')"
    perm_lv="$(echo "$rec" | jq -r '.permission_level // "L1"')"

    local has_svc="false" svc_running="false" svc_pid=0 svc_hb="null"
    if app_has_companion_service "$app_id"; then
        has_svc="true"
        local pfile="$RUN_DIR/services/$app_id/service.pid"
        if [ -f "$pfile" ]; then
            local p
            p="$(cat "$pfile" 2>/dev/null || true)"
            if [[ "$p" =~ ^[0-9]+$ ]] && kill -0 "$p" 2>/dev/null; then
                svc_running="true"
                svc_pid="$p"
            fi
        fi
        if [ -f "$RUN_DIR/services/$app_id/heartbeat.json" ]; then
            svc_hb="$(jq -c '.' "$RUN_DIR/services/$app_id/heartbeat.json" 2>/dev/null || echo null)"
        fi
    fi

    local data_dir="" data_dirs='[]' data_kb=0 dd
    while IFS= read -r dd; do
        [ -n "$dd" ] || continue
        data_dirs="$(echo "$data_dirs" | jq --arg d "$dd" '. + [$d]')"
        if [ -z "$data_dir" ]; then data_dir="$dd"; else data_dir="${data_dir}, ${dd}"; fi
        if [ -d "$dd" ]; then
            local dkb
            dkb="$(du -sk "$dd" 2>/dev/null | awk '{print $1}' || echo 0)"
            data_kb=$((data_kb + ${dkb:-0}))
        fi
    done < <(list_app_data_dirs "$app_id")

    local log_sources='[]'
    local combined=""

    local svc_log="/var/log/appstore-svc-${app_id}.log"
    if [ -f "$svc_log" ] && [ -s "$svc_log" ]; then
        log_sources="$(echo "$log_sources" | jq --arg s "$svc_log" '. + [$s]')"
        combined+="=== [L4 伴生服务日志] ${svc_log} ==="$'\n'"$(tail -n "$lines" "$svc_log" 2>/dev/null || true)"$'\n\n'
    fi

    if [ "$ptype" = "webapp" ] || [ "$ptype" = "plugin" ]; then
        local wproc
        wproc="$(pgrep -af "WebApp\.${app_id}" 2>/dev/null | head -n 5 || true)"
        if [ -n "$wproc" ]; then
            combined+="=== [WebApp 运行进程] ==="$'\n'"${wproc}"$'\n\n'
        else
            combined+="=== [组件运行状态] ==="$'\n'"权限等级 ${perm_lv} · 数据目录 ${data_dir:-无} · 占用 ${data_kb} KB"$'\n\n'
        fi
    fi

    if [ -f "$DAEMON_LOG" ]; then
        local dmatch
        dmatch="$(grep -F "$app_id" "$DAEMON_LOG" 2>/dev/null | tail -n 30 || true)"
        if [ -n "$dmatch" ]; then
            log_sources="$(echo "$log_sources" | jq --arg s "$DAEMON_LOG" '. + [$s]')"
            combined+="=== [商店守护进程相关日志] ==="$'\n'"${dmatch}"$'\n\n'
        fi
    fi

    if [ -f "$JOBS_LOG" ]; then
        local jmatch
        jmatch="$(grep -F "$app_id" "$JOBS_LOG" 2>/dev/null | tail -n 20 || true)"
        if [ -n "$jmatch" ]; then
            log_sources="$(echo "$log_sources" | jq --arg s "$JOBS_LOG" '. + [$s]')"
            combined+="=== [安装任务日志] ==="$'\n'"${jmatch}"$'\n\n'
        fi
    fi

    [ -n "$combined" ] || combined="(暂无该应用的运行日志记录)"

    jq -n \
        --arg id "$app_id" --arg tp "$ptype" --arg lv "$perm_lv" \
        --argjson hsvc "$has_svc" --argjson srun "$svc_running" --argjson spid "$svc_pid" \
        --argjson shb "$svc_hb" --arg ddir "$data_dir" --argjson ddirs "$data_dirs" --argjson dkb "${data_kb:-0}" \
        --argjson srcs "$log_sources" --arg logs "$combined" \
        '{
            ok: true, app_id: $id, type: $tp, permission_level: $lv,
            has_service: $hsvc, service_running: $srun, service_pid: $spid,
            service_heartbeat: $shb, data_dir: $ddir, data_dirs: $ddirs, data_size_kb: $dkb,
            log_sources: $srcs, logs: $logs
        }'
}

cmd_app_clear_logs() {
    ensure_dirs
    local req="${1:-}"
    local app_id
    app_id="$(jq -r '.app_id // .id // ""' "$req")"
    valid_id "$app_id" || die_json 1 "无效 app_id: $app_id"
    local svc_log="/var/log/appstore-svc-${app_id}.log"
    if [ -f "$svc_log" ]; then
        : > "$svc_log"
    fi
    jq -n --arg id "$app_id" '{ok:true, app_id:$id, message:"已清空应用运行日志"}'
}

cmd_app_restart_service() {
    ensure_dirs
    local req="${1:-}"
    local app_id
    app_id="$(jq -r '.app_id // .id // ""' "$req")"
    valid_id "$app_id" || die_json 1 "无效 app_id: $app_id"
    app_has_companion_service "$app_id" || die_json 1 "该应用不包含 L4 伴生服务"

    local perm_lv
    perm_lv="$(jq -r --arg id "$app_id" '.[$id].permission_level // "L1"' "$INSTALLED_FILE")"
    [ "$perm_lv" = "L4" ] || die_json 43 "伴生服务仅在 L4 满血权限下允许运行（当前为 ${perm_lv}）"

    stop_service_one "$app_id"
    sync_services
    sleep 0.4

    local spid=0 srun="false"
    local pfile="$RUN_DIR/services/$app_id/service.pid"
    if [ -f "$pfile" ]; then
        local p
        p="$(cat "$pfile" 2>/dev/null || true)"
        if [[ "$p" =~ ^[0-9]+$ ]] && kill -0 "$p" 2>/dev/null; then
            spid="$p"
            srun="true"
        fi
    fi
    jq -n --arg id "$app_id" --argjson srun "$srun" --argjson spid "$spid" \
        '{ok:$srun, app_id:$id, service_running:$srun, service_pid:$spid, message:(if $srun then ("已重启伴生服务 (新 PID " + ($spid|tostring) + ")") else "伴生服务重启后未保持运行，请查看运行日志" end)}'
}

cmd_app_clear_data() {
    ensure_dirs
    acquire_state_lock
    local req="${1:-}"
    local app_id
    app_id="$(jq -r '.app_id // .id // ""' "$req")"
    valid_id "$app_id" || die_json 1 "无效 app_id: $app_id"
    [ "$app_id" != "appstore.hub" ] || die_json 43 "不可清理商店主程序自身数据"

    local was_svc_running=0
    if [ -f "$RUN_DIR/services/$app_id/service.pid" ]; then
        local spid
        spid="$(cat "$RUN_DIR/services/$app_id/service.pid" 2>/dev/null || true)"
        if [[ "$spid" =~ ^[0-9]+$ ]] && kill -0 "$spid" 2>/dev/null; then
            was_svc_running=1
            stop_service_one "$app_id" "stop"
        fi
    fi

    local freed_kb=0 cleaned_dirs='[]' primary_dir="" dd
    while IFS= read -r dd; do
        [ -n "$dd" ] || continue
        case "$dd" in
            /opt/games/var/WebApp.?*|/opt/games/var/Plugin.?*|/opt/games/var/service-?*) ;;
            *) die_json 43 "非法数据目录路径: $dd" ;;
        esac
        [ -n "$primary_dir" ] || primary_dir="$dd"
        if [ -d "$dd" ]; then
            local kb
            kb="$(du -sk "$dd" 2>/dev/null | awk '{print $1}' || echo 0)"
            freed_kb=$((freed_kb + ${kb:-0}))
            rm -rf "${dd:?}"/* "${dd:?}"/.[!.]* "${dd:?}"/..?* 2>/dev/null || true
            cleaned_dirs="$(echo "$cleaned_dirs" | jq --arg d "$dd" '. + [$d]')"
        fi
    done < <(list_app_data_dirs "$app_id")

    if [ "$was_svc_running" -eq 1 ]; then
        sync_services
    fi

    jq -n --arg id "$app_id" --arg dir "$primary_dir" --argjson dirs "$cleaned_dirs" --argjson fkb "${freed_kb:-0}" \
        '{ok:true, app_id:$id, data_dir:$dir, cleaned_dirs:$dirs, freed_kb:$fkb, message:("已清理全部应用数据与插件配置（释放 " + ($fkb|tostring) + " KB），重新打开应用即生效")}'
}

audit_and_unpack_tpkg() {
    local tgz="$1" unpack_dir="$2"
    [ -f "$tgz" ] || die_json 1 "离线安装包文件不存在: $tgz"
    local fsz
    fsz="$(wc -c < "$tgz" 2>/dev/null || echo 0)"
    if [ "$fsz" -le 0 ] || [ "$fsz" -gt 33554432 ]; then
        die_json 43 "离线包体积异常（允许 1B ~ 32MB，当前 ${fsz} 字节）"
    fi

    # P0-5 Layer 5: Pre-extract tar audit (block symlinks/hardlinks/devices, path traversal, zip-bomb)
    local tar_list tar_rc=0
    tar_list="$(tar -tzvf "$tgz" 2>&1)" || tar_rc=$?
    if [ "$tar_rc" -ne 0 ] || [ -z "$tar_list" ]; then
        die_json 1 "压缩包损坏或非有效 tar.gz 格式"
    fi

    local audit_res
    audit_res="$(printf '%s\n' "$tar_list" | awk '
        BEGIN { cnt=0; total=0; err="" }
        NF < 6 { next }
        {
            cnt++
            if (cnt > 2000) { err="压缩包内文件数超过上限 (2000)"; exit }
            fc = substr($1, 1, 1)
            if (fc != "-" && fc != "d") {
                err="安全拦截：离线包包含禁止的符号链接/硬链接或特殊设备文件 (" $1 " " $6 ")"
                exit
            }
            sz = $3 + 0
            total += sz
            if (total > 100663296) {
                err="安全拦截：离线包解压后体积超过 96MB 上限（疑似解压炸弹）"
                exit
            }
            line = $0
            sub(/^([^[:space:]]+[[:space:]]+){5}/, "", line)
            if (substr(line, 1, 1) == "/") {
                err="安全拦截：离线包包含绝对路径 (" line ")"
                exit
            }
            if (line == ".." || line ~ /^\.\.\// || line ~ /\/\.\.\// || line ~ /\/\.\.$/) {
                err="安全拦截：离线包包含路径穿越序列 (" line ")"
                exit
            }
        }
        END {
            if (err != "") print "ERR|" err
            else print "OK|" total
        }
    ')"
    case "$audit_res" in
        ERR\|*)
            die_json 43 "${audit_res#ERR|}"
            ;;
        OK\|*)
            local total_bytes="${audit_res#OK|}"
            local total_kb=$(( (total_bytes + 1023) / 1024 ))
            local free_kb
            free_kb="$(df -Pk /opt/games/usr 2>/dev/null | awk 'NR==2 {print $4}' || echo 0)"
            if [ "${free_kb:-0}" -lt $((total_kb + 65536)) ]; then
                die_json 1 "持久化分区 /opt/games/usr 剩余空间不足（需至少 $((total_kb + 65536)) KB，当前 ${free_kb} KB）"
            fi
            ;;
        *)
            die_json 1 "压缩包安全预检失败"
            ;;
    esac

    mkdir -p "$unpack_dir"
    if ! tar -xzf "$tgz" -C "$unpack_dir" 2>/dev/null; then
        die_json 1 "安装包解压失败"
    fi
    local top_cnt top
    top_cnt="$(find "$unpack_dir" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ')"
    top="$(find "$unpack_dir" -mindepth 1 -maxdepth 1 -type d | head -n 1 || true)"
    if [ "$top_cnt" -ne 1 ] || [ -z "$top" ] || [ ! -f "$top/tpkg.json" ]; then
        die_json 1 "离线包结构无效：必须包含单一顶层目录 <app_id>/tpkg.json"
    fi
    local app_id meta_id ptype
    app_id="$(basename "$top")"
    valid_id "$app_id" || die_json 1 "无效应用 ID: $app_id"
    meta_id="$(jq -r '.app_id // ""' "$top/tpkg.json" 2>/dev/null || true)"
    [ "$meta_id" = "$app_id" ] || die_json 43 "离线包目录名 (${app_id}) 与 tpkg.json 中的 app_id (${meta_id}) 不一致"
    if [ "$app_id" = "appstore.hub" ] || [ "$app_id" = "appstore.core" ]; then
        die_json 43 "安全拦截：禁止通过离线包覆盖商店核心组件 (${app_id})，请使用官方签名自升级通道"
    fi
    ptype="$(jq -r '.type // "webapp"' "$top/tpkg.json" 2>/dev/null || echo "webapp")"
    if [ "$ptype" = "native" ]; then
        die_json 1 "PlaidBox 仅支持纯 Chromium 应用与无头顶栏/开关插件，已拒绝原生 X11 包"
    fi
    echo "$top"
}

verify_offline_pkg_trust_and_pinning() {
    local top="$1" app_id="$2"
    local sig_trust="unsigned" pub_fp="" matched_sid="local-archive" matched_sname="未签名离线包"
    local blocked="false" block_reason=""

    # P0-5 Layer 3: Embedded per-package ECDSA P-256 signature verification
    if [ -f "$top/tpkg.manifest.json" ] || [ -f "$top/tpkg.manifest.json.sig" ] || [ -f "$top/tpkg.pub" ]; then
        if [ ! -f "$top/tpkg.manifest.json" ] || [ ! -f "$top/tpkg.manifest.json.sig" ] || [ ! -f "$top/tpkg.pub" ]; then
            blocked="true"
            block_reason="离线包签名文件不完整（缺少 tpkg.manifest.json / .sig / tpkg.pub），疑似被篡改"
        elif ! jq -e --arg id "$app_id" '.app_id == $id and (.files_sha256 | type == "object")' "$top/tpkg.manifest.json" >/dev/null 2>&1; then
            blocked="true"
            block_reason="离线包签名清单格式无效或 app_id 不匹配"
        elif ! verify_ecdsa_sig "$top/tpkg.pub" "$top/tpkg.manifest.json" "$top/tpkg.manifest.json.sig"; then
            blocked="true"
            block_reason="离线包内嵌 ECDSA 数字签名校验失败（疑似被局域网中间人篡改）"
        else
            # Verify every file hash listed in manifest AND ensure no unlisted files were injected
            local hash_ok=1
            while IFS='|' read -r rpath exp_h; do
                [ -n "$rpath" ] || continue
                if [ ! -f "$top/$rpath" ] || [ "$(sha256sum "$top/$rpath" | awk '{print $1}')" != "$exp_h" ]; then
                    hash_ok=0
                    block_reason="离线包文件哈希校验失败: ${rpath}（疑似被篡改）"
                    break
                fi
            done < <(jq -r '.files_sha256 | to_entries[] | "\(.key)|\(.value)"' "$top/tpkg.manifest.json")

            if [ "$hash_ok" -eq 1 ]; then
                while IFS= read -r rf; do
                    local rel="${rf#${top}/}"
                    case "$rel" in tpkg.manifest.json|tpkg.manifest.json.sig|tpkg.pub) continue ;; esac
                    if ! jq -e --arg k "$rel" '.files_sha256 | has($k)' "$top/tpkg.manifest.json" >/dev/null 2>&1; then
                        hash_ok=0
                        block_reason="离线包包含未在签名清单中声明的注入文件: ${rel}"
                        break
                    fi
                done < <(find "$top" -type f)
            fi

            if [ "$hash_ok" -ne 1 ]; then
                blocked="true"
            else
                pub_fp="$(openssl pkey -pubin -in "$top/tpkg.pub" -outform DER 2>/dev/null | sha256sum | awk '{print $1}' || true)"
                local off_fp
                off_fp="$(official_pubkey_fp)"
                if [ -n "$pub_fp" ] && [ -n "$off_fp" ] && [ "$pub_fp" = "$off_fp" ]; then
                    sig_trust="official"
                    matched_sid="official"
                    matched_sname="官方 ECDSA 离线签名"
                else
                    local msrc=""
                    if [ -n "$pub_fp" ] && [ -f "$SOURCES_FILE" ]; then
                        msrc="$(jq -c --arg fp "$pub_fp" '.sources[] | select(.pinned_pubkey_sha256 == $fp)' "$SOURCES_FILE" | head -n 1 || true)"
                    fi
                    if [ -n "$msrc" ]; then
                        sig_trust="signed"
                        matched_sid="$(echo "$msrc" | jq -r '.id')"
                        matched_sname="已匹配源签名：$(echo "$msrc" | jq -r '.name')"
                    else
                        sig_trust="self-signed"
                        matched_sid="local-signed"
                        matched_sname="开发者独立签名 (首次将自动钉扎公钥)"
                    fi
                fi
            fi
        fi
    fi

    # P0-5 Layer 4: Source-Pinning & Key-Pinning Anti-Hijacking
    if [ "$blocked" != "true" ]; then
        if [ -f "$CACHE_DIR/repos/official/index.json" ] && \
           jq -e --arg id "$app_id" '.packages[] | select(.app_id == $id)' "$CACHE_DIR/repos/official/index.json" >/dev/null 2>&1; then
            if [ "$sig_trust" != "official" ]; then
                blocked="true"
                block_reason="Source-Pinning 防劫持拦截：${app_id} 属于官方源命名空间，禁止非官方签名离线包冒充或覆盖"
            fi
        fi
    fi
    if [ "$blocked" != "true" ] && jq -e --arg id "$app_id" 'has($id)' "$INSTALLED_FILE" >/dev/null 2>&1; then
        local inst_fp inst_src
        inst_fp="$(jq -r --arg id "$app_id" '.[$id].pinned_pubkey_sha256 // ""' "$INSTALLED_FILE")"
        inst_src="$(jq -r --arg id "$app_id" '.[$id].pinned_source_id // ""' "$INSTALLED_FILE")"
        if [ -n "$inst_fp" ]; then
            if [ -z "$pub_fp" ] || [ "$pub_fp" != "$inst_fp" ]; then
                blocked="true"
                block_reason="Key-Pinning 防劫持拦截：离线包签名公钥与车机已装 ${app_id}（指纹 ${inst_fp:0:12}...）不一致，拒绝覆盖以保护 /opt/games/var 用户数据"
            fi
        elif [ -n "$inst_src" ] && [ "$inst_src" != "local-archive" ]; then
            blocked="true"
            block_reason="Source-Pinning 防劫持拦截：${app_id} 已绑定在线源 ${inst_src}，禁止未签名离线包跨源覆盖（如需替换请先卸载旧应用）"
        fi
    fi

    local vprof meta_json compat_json req_lv def_lv
    vprof="$(detect_vehicle_profile)"
    meta_json="$(cat "$top/tpkg.json")"
    compat_json="$(jq -n --argjson p "$meta_json" --argjson vp "$vprof" '
        def ver_parts: (tostring | ltrimstr("v") | ltrimstr("V") | split("-") as $sp | ($sp[0] | split(".") | map(tonumber? // 0)) as $nums | { nums: $nums, pre: ($sp[1:] | join("-")) });
        def ver_cmp($a; $b):
            ($a | ver_parts) as $pa | ($b | ver_parts) as $pb |
            ([($pa.nums|length), ($pb.nums|length)] | max) as $n |
            (reduce range(0; $n) as $i (0; if . != 0 then . else (($pa.nums[$i] // 0) - ($pb.nums[$i] // 0)) end)) as $nc |
            if $nc != 0 then $nc elif ($pa.pre == "" and $pb.pre != "") then 1 elif ($pa.pre != "" and $pb.pre == "") then -1 elif $pa.pre == $pb.pre then 0 elif $pa.pre > $pb.pre then 1 else -1 end;
        ($p.compatibility // {}) as $c |
        ($c.platforms // ["infoz","ice"]) as $plats | ($c.fw_min // "") as $fw_min | ($c.fw_max // "") as $fw_max |
        ($c.min_chromium // 0) as $min_ch | ($c.vehicles // ["3","y","s","x","ct"]) as $vehs | ($c.orientations // ["landscape","portrait"]) as $oris |
        (($plats | length == 0) or ($plats | index($vp.platform) != null)) as $ok_plat |
        (($fw_min == "") or (ver_cmp($vp.firmware_version; $fw_min) >= 0)) as $ok_fwmin |
        (($fw_max == "") or (ver_cmp($vp.firmware_version; $fw_max) <= 0)) as $ok_fwmax |
        (($min_ch <= 0) or (($vp.chromium_major // 136) >= $min_ch)) as $ok_ch |
        (($vehs | length == 0) or ($vehs | index($vp.vehicle_model) != null)) as $ok_veh |
        (($oris | length == 0) or ($oris | index($vp.screen_orientation) != null)) as $ok_ori |
        ([
            {item:"处理器平台", ok:$ok_plat, detail:(if $ok_plat then ("支持 " + $vp.platform) else ("仅支持 " + ($plats|join("/")) + "，当前为 " + $vp.platform) end)},
            {item:"固件版本范围", ok:($ok_fwmin and $ok_fwmax), detail:(if ($fw_min == "" and $fw_max == "") then "不限固件版本" elif ($ok_fwmin and $ok_fwmax) then ("当前 v" + $vp.firmware_version + " 符合要求") else ("不满足固件版本要求") end)},
            {item:"Chromium 内核", ok:$ok_ch, detail:(if $min_ch <= 0 then "无最低内核要求" elif $ok_ch then ("Chromium " + ($vp.chromium_major|tostring) + " >= " + ($min_ch|tostring)) else ("需 Chromium >= " + ($min_ch|tostring)) end)},
            {item:"车型与屏幕方向", ok:($ok_veh and $ok_ori), detail:(if ($ok_veh and $ok_ori) then ("Model " + ($vp.vehicle_model|ascii_upcase) + " · " + $vp.screen_orientation) else ("不适配当前车型或屏幕方向") end)}
        ]) as $checks |
        ([$checks[] | select(.ok | not) | .detail]) as $reasons |
        {
            status: (if ($reasons | length) == 0 then "compatible" else "warning" end),
            badge: (if ($reasons | length) == 0 then "完美兼容本车" else "需注意兼容性" end),
            reasons: $reasons,
            checks: $checks
        }
    ')"
    req_lv="$(echo "$meta_json" | jq -r '.permission_level // "L1"')"
    local pkg_min_sv
    pkg_min_sv="$(echo "$meta_json" | jq -r '.min_store_version // ""')"
    if [ "$blocked" != "true" ] && [ -n "$pkg_min_sv" ] && semver_gt "$pkg_min_sv" "$CUR_VER"; then
        blocked="true"
        block_reason="该离线包要求 PlaidBox 应用商店 >= v${pkg_min_sv}（当前 v${CUR_VER}），请先升级应用商店"
    fi
    if [ "$sig_trust" = "unsigned" ]; then
        def_lv="L1"
    else
        def_lv="$req_lv"
    fi

    jq -n \
        --argjson blk "$blocked" --arg br "$block_reason" \
        --arg st "$sig_trust" --arg fp "$pub_fp" --arg msid "$matched_sid" --arg msn "$matched_sname" \
        --arg dlv "$def_lv" --arg rlv "$req_lv" --argjson cr "$compat_json" --argjson meta "$meta_json" \
        '{
            ok: ($blk | not),
            hijack_blocked: $blk,
            block_reason: $br,
            sig_trust: $st,
            pubkey_sha256: $fp,
            matched_source_id: $msid,
            matched_source_name: $msn,
            default_level: $dlv,
            requested_level: $rlv,
            compat_report: $cr,
            app_id: $meta.app_id,
            name: ($meta.name // $meta.app_id),
            version: ($meta.version // "1.0.0"),
            surfaces: ($meta.surfaces // ["dock"]),
            changelog: ($meta.changelog // "")
        }'
}

cmd_install_archive() {
    local tgz="${1:-}" perm_override="${2:-}" force_compat="${3:-false}"
    ensure_dirs
    acquire_state_lock
    local tmpd
    tmpd="$(mktemp -d /run/appstore/unpack.XXXXXX)"
    local top="" rc=0
    top="$(audit_and_unpack_tpkg "$tgz" "$tmpd")" || rc=$?
    if [ "$rc" -ne 0 ] || [ -z "$top" ] || [ ! -d "$top" ]; then
        rm -rf "$tmpd"
        [ -n "$top" ] && echo "$top" || jq -n '{ok:false, message:"离线包安全预检失败"}'
        exit "${rc:-1}"
    fi
    local app_id audit_json blk br sig_trust pub_fp msid compat_st compat_rsn eff_perm
    app_id="$(basename "$top")"
    audit_json="$(verify_offline_pkg_trust_and_pinning "$top" "$app_id")"
    blk="$(echo "$audit_json" | jq -r '.hijack_blocked')"
    if [ "$blk" = "true" ]; then
        br="$(echo "$audit_json" | jq -r '.block_reason')"
        rm -rf "$tmpd"
        die_json 43 "$br"
    fi
    compat_st="$(echo "$audit_json" | jq -r '.compat_report.status // "compatible"')"
    if [ "$compat_st" != "compatible" ] && [ "$force_compat" != "true" ]; then
        compat_rsn="$(echo "$audit_json" | jq -r '(.compat_report.reasons // []) | join("；")')"
        rm -rf "$tmpd"
        die_json 49 "离线包兼容性检查拦截：${compat_rsn}（如需尝试请勾选强制安装）"
    fi
    sig_trust="$(echo "$audit_json" | jq -r '.sig_trust')"
    pub_fp="$(echo "$audit_json" | jq -r '.pubkey_sha256 // ""')"
    msid="$(echo "$audit_json" | jq -r '.matched_source_id // "local-archive"')"
    eff_perm="$perm_override"
    if [ -z "$eff_perm" ] && [ "$sig_trust" = "unsigned" ]; then
        eff_perm="L1"
    fi
    install_extracted_pkg "$top" "$app_id" "$msid" "$pub_fp" "$eff_perm"
    rm -rf "$tmpd"
}

# --- Privileged Host Capability Bridge (/api/v2/bridge/<action>) ---
cmd_bridge_dispatch() {
    ensure_dirs
    local action="${1:-}" req="${2:-}"
    local app_id tok
    app_id="$(jq -r '.app_id // ""' "$req")"
    tok="$(jq -r '.token // ""' "$req")"
    valid_id "$app_id" || die_json 43 "Bridge: invalid app_id"
    [ -n "$tok" ] || die_json 43 "Bridge: missing token (L1 断网沙箱应用禁止访问宿主机桥接)"

    local rec exp_tok level
    rec="$(jq -c --arg id "$app_id" '.[$id] // empty' "$INSTALLED_FILE")"
    [ -n "$rec" ] || die_json 43 "Bridge: app not registered"
    exp_tok="$(echo "$rec" | jq -r '.bridge_token // ""')"
    level="$(echo "$rec" | jq -r '.permission_level // "L1"')"
    [ -n "$exp_tok" ] && [ "$tok" = "$exp_tok" ] || die_json 43 "Bridge: token rejected (权限凭证无效)"

    case "$action" in
        info)
            local cpu mem_avail hb="null"
            cpu="$(awk -F: '/model name/ {gsub(/^[ \t]+/, "", $2); print $2; exit}' /proc/cpuinfo 2>/dev/null || echo x86_64)"
            mem_avail="$(awk '/MemAvailable/ {print int($2/1024)}' /proc/meminfo 2>/dev/null || echo 0)"
            if [ -f "$RUN_DIR/services/$app_id/heartbeat.json" ]; then
                hb="$(cat "$RUN_DIR/services/$app_id/heartbeat.json" 2>/dev/null || echo null)"
            fi
            jq -n --arg id "$app_id" --arg lv "$level" --arg cpu "$cpu" \
                  --argjson mem "$mem_avail" --argjson perms "$(echo "$rec" | jq '.permissions')" \
                  --argjson hb "$hb" --arg ver "$CUR_VER" \
                  '{ok:true, app_id:$id, permission_level:$lv, permissions:$perms, appstore_version:$ver, cpu:$cpu, mem_avail_mb:$mem, service_heartbeat:$hb}'
            ;;
        profile)
            local vp
            vp="$(detect_vehicle_profile)"
            jq -n --argjson vp "$vp" '{ok:true, vehicle_profile:$vp}'
            ;;
        theme)
            local ut
            ut="$(get_ui_theme_json)"
            jq -n --argjson ut "$ut" '{ok:true, ui_theme:$ut}'
            ;;
        statusbar)
            if [ "$level" != "L3" ] && [ "$level" != "L4" ]; then
                die_json 43 "顶栏状态栏 API 需要 L3/L4 权限"
            fi
            local mode
            mode="$(jq -r '.mode // "set"' "$req")"
            if [ "$mode" = "clear" ]; then
                rm -f "$STATUSBAR_DIR/${app_id}.json"
                jq -n --arg id "$app_id" '{ok:true, app_id:$id, cleared:true}'
            else
                local lbl det tit sub nwid dot onl theme dmode anchor bgc txtc bdc rad sdot
                lbl="$(jq -r '.label // "APP"' "$req" | cut -c1-24)"
                det="$(jq -r '.detail // ""' "$req" | cut -c1-32)"
                tit="$(jq -r '.title // .label // ""' "$req" | cut -c1-48)"
                sub="$(jq -r '.subtitle // ""' "$req" | cut -c1-64)"
                nwid="$(jq -r '.nwid // ""' "$req" | cut -c1-20)"
                dot="$(jq -r '.dot // .dot_color // "green"' "$req")"
                onl="$(jq -r 'if .online == true then "true" else "false" end' "$req")"
                theme="$(jq -r '.theme // "auto"' "$req")"
                dmode="$(jq -r '.display_mode // "full"' "$req")"
                anchor="$(jq -r '.anchor // "auto_left"' "$req")"
                bgc="$(jq -r '.bg_color // ""' "$req")"
                txtc="$(jq -r '.text_color // ""' "$req")"
                bdc="$(jq -r '.border_color // ""' "$req")"
                rad="$(jq -r '.radius // 16 | tonumber | floor' "$req" 2>/dev/null || echo 16)"
                sdot="$(jq -r 'if .show_dot == false then "false" else "true" end' "$req")"
                local tmp="$STATUSBAR_DIR/${app_id}.json.tmp.$$"
                jq -n --arg id "$app_id" --arg lbl "$lbl" --arg det "$det" --arg tit "$tit" \
                      --arg sub "$sub" --arg nwid "$nwid" --arg dot "$dot" --argjson onl "$onl" \
                      --arg theme "$theme" --arg dmode "$dmode" --arg anchor "$anchor" \
                      --arg bgc "$bgc" --arg txtc "$txtc" --arg bdc "$bdc" \
                      --argjson rad "$rad" --argjson sdot "$sdot" --arg ts "$(date -Iseconds)" \
                      '{app_id:$id, label:$lbl, detail:$det, title:$tit, subtitle:$sub, nwid:$nwid, dot:$dot, online:$onl, theme:$theme, display_mode:$dmode, anchor:$anchor, bg_color:$bgc, text_color:$txtc, border_color:$bdc, radius:$rad, show_dot:$sdot, updated_at:$ts}' > "$tmp"
                mv -f "$tmp" "$STATUSBAR_DIR/${app_id}.json"
                jq -n --arg id "$app_id" --argjson st "$(cat "$STATUSBAR_DIR/${app_id}.json")" '{ok:true, statusbar:$st}'
            fi
            ;;
        dv)
            if [ "$level" != "L3" ] && [ "$level" != "L4" ]; then
                echo "$rec" | jq -e '(.permissions // []) | index("vehicle.dv_read") != null' >/dev/null || die_json 43 "需要 L3/L4 或 vehicle.dv_read 权限"
            fi
            local result='{}' dv_deadline
            dv_deadline=$(( $(date +%s) + 20 ))
            while IFS= read -r k; do
                [ -n "$k" ] || continue
                [[ "$k" =~ ^[A-Za-z0-9_.:-]+$ ]] || continue
                local val=""
                if [ -x /usr/local/bin/get-local-dv ] && [ "$(date +%s)" -lt "$dv_deadline" ]; then
                    for svc in VehicleService CenterDisplay Infotainment CarServer; do
                        [ "$(date +%s)" -lt "$dv_deadline" ] || break
                        local raw
                        raw="$(timeout 1 /usr/local/bin/get-local-dv "$svc" "$k" 2>/dev/null | head -n 1 || true)"
                        if [ -n "$raw" ] && [[ "$raw" != *"<invalid>"* ]]; then
                            val="$(echo "$raw" | sed -n "s/.*'\([^']*\)'.*/\1/p" | head -n 1 || true)"
                            [ -n "$val" ] || val="$raw"
                            break
                        fi
                    done
                fi
                result="$(echo "$result" | jq --arg k "$k" --arg v "${val:-<unavailable>}" '.[$k] = $v')"
            done < <(jq -r '(.keys // ["VAPI_gear","GUI_locale","VAPI_countryCode"])[]' "$req")
            jq -n --argjson values "$result" '{ok:true, values:$values}'
            ;;
        fs-list)
            if [ "$level" != "L3" ] && [ "$level" != "L4" ]; then
                echo "$rec" | jq -e '((.permissions // []) | index("fs.usb_media") != null) or ((.permissions // []) | index("fs.persistent_rw") != null)' >/dev/null || die_json 43 "需要 L3/L4 或文件读写权限"
            fi
            local path
            path="$(jq -r '.path // "/opt/games/usr"' "$req")"
            [[ "$path" != *".."* ]] || die_json 43 "非法路径"
            case "$path" in
                /media|/media/*|/opt/games/usr|/opt/games/usr/*|/run/appstore|/run/appstore/*|/var/log|/var/log/*) ;;
                *)
                    if [ "$level" != "L4" ]; then
                        die_json 43 "L3 仅允许访问 /media、/opt/games/usr、/run/appstore、/var/log（升级到 L4 可访问全路径）"
                    fi
                    ;;
            esac
            [ -d "$path" ] || die_json 1 "目录不存在: $path"
            local entries='[]'
            for item in "$path"/*; do
                [ -e "$item" ] || continue
                local bn tp sz=0
                bn="$(basename "$item")"
                if [ -d "$item" ]; then tp="dir"; else tp="file"; sz="$(wc -c < "$item" 2>/dev/null || echo 0)"; fi
                entries="$(echo "$entries" | jq --arg n "$bn" --arg t "$tp" --argjson s "$sz" '. + [{name:$n, type:$t, size:$s}]')"
            done
            jq -n --arg p "$path" --argjson entries "$entries" '{ok:true, path:$p, entries:$entries}'
            ;;
        exec)
            [ "$level" = "L4" ] || die_json 43 "需要 L4 满血 Root 权限才能执行宿主机命令"
            echo "$rec" | jq -e '(.permissions // []) | index("host.root_exec") != null' >/dev/null || die_json 43 "缺少 host.root_exec 权限"
            local helper_args cmd out="" rc=0
            helper_args="$(jq -r '.helper_args // ""' "$req")"
            cmd="$(jq -r '.cmd // ""' "$req")"
            if [ -n "$helper_args" ] && [ -f "$WEBAPPS_DIR/$app_id/backend/helper.sh" ]; then
                local htmp="$RUN_DIR/bin/helper-${app_id}.sh.tmp.$$"
                cp -f "$WEBAPPS_DIR/$app_id/backend/helper.sh" "$htmp"
                chmod 755 "$htmp"
                mv -f "$htmp" "$RUN_DIR/bin/helper-${app_id}.sh"
                run_pipe_cmd_bounded_timeout 12 out rc /bin/bash "$RUN_DIR/bin/helper-${app_id}.sh" "$helper_args"
            elif [ -n "$cmd" ]; then
                run_pipe_cmd_bounded_timeout 12 out rc /bin/bash -c "$cmd"
            else
                die_json 1 "请提供 cmd 或 helper_args"
            fi
            jq -n --argjson rc "$rc" --arg out "$out" --arg uid "$(id -u)" \
                '{ok:($rc == 0), uid:($uid|tonumber), exit_code:$rc, stdout:$out}'
            ;;
        *)
            die_json 1 "Unknown bridge action: $action"
            ;;
    esac
}

# --- Phone QR LAN-Drop Pairing Staging (5-Layer Anti-Hijacking) ---
cmd_pair_stage_source() {
    ensure_dirs
    local req="${1:-}" client_ip="${2:-unknown}" client_sha="${3:-}"
    local url name got_sha sas
    url="$(jq -r '.url // ""' "$req")"
    name="$(jq -r '.name // ""' "$req")"
    [[ "$url" =~ ^(https?://|file://) ]] || die_json 1 "无效软件源 URL"
    got_sha="$(printf '%s' "$url" | sha256sum | awk '{print $1}')"
    if [ -n "$client_sha" ] && [ "$client_sha" != "$got_sha" ]; then
        die_json 43 "LAN 传输防篡改拦截：软件源 URL 校验哈希与手机端不一致（疑似局域网中间人篡改）"
    fi
    sas="$(compute_sas_code "$got_sha")"
    jq -n --arg tp "source" --arg u "$url" --arg n "$name" --arg ip "$client_ip" \
          --arg sha "$got_sha" --arg sas "$sas" --arg ts "$(date -Iseconds)" \
        '{type:$tp, url:$u, name:$n, client_ip:$ip, sha256:$sha, sas_code:$sas, received_at:$ts}' > "${PAIR_PENDING_FILE}.tmp.$$" \
        && chmod 600 "${PAIR_PENDING_FILE}.tmp.$$" \
        && mv -f "${PAIR_PENDING_FILE}.tmp.$$" "$PAIR_PENDING_FILE"
    jq -n --arg u "$url" --arg sas "$sas" '{ok:true, sas_code:$sas, message:("已接收软件源：" + $u + " · 核验码 " + $sas)}'
}

cmd_pair_stage_pkg() {
    ensure_dirs
    local fpath="${1:-}" fname="${2:-upload.tpkg.tar.gz}" client_ip="${3:-unknown}" client_sha="${4:-}"
    [ -f "$fpath" ] || die_json 1 "上传文件缺失"
    local sha sz sas
    sha="$(sha256sum "$fpath" | awk '{print $1}')"
    sz="$(wc -c < "$fpath" 2>/dev/null || echo 0)"
    if [ -n "$client_sha" ] && [ "$client_sha" != "$sha" ]; then
        rm -f "$fpath"
        die_json 43 "LAN 传输防篡改拦截：车机接收包哈希 (${sha:0:12}...) 与手机端 (${client_sha:0:12}...) 不一致，已销毁文件"
    fi
    sas="$(compute_sas_code "$sha")"

    # Pre-inspect archive structure + embedded ECDSA signature + Source/Key-Pinning BEFORE presenting to driver
    local tmpd top="" rc=0
    mkdir -p "$STORE_DIR/staging"
    tmpd="$(mktemp -d "$STORE_DIR/staging/inspect.XXXXXX")"
    top="$(audit_and_unpack_tpkg "$fpath" "$tmpd")" || rc=$?
    if [ "$rc" -ne 0 ] || [ -z "$top" ] || [ ! -d "$top" ]; then
        rm -rf "$tmpd" "$fpath"
        [ -n "$top" ] && echo "$top" || jq -n '{ok:false, message:"离线包安全预检未通过，已销毁"}'
        exit "${rc:-43}"
    fi
    local app_id audit_json
    app_id="$(basename "$top")"
    audit_json="$(verify_offline_pkg_trust_and_pinning "$top" "$app_id")"
    rm -rf "$tmpd"

    jq -n --arg tp "package" --arg fp "$fpath" --arg fn "$fname" --arg ip "$client_ip" \
          --arg sha "$sha" --arg sas "$sas" --argjson sz "$sz" --arg ts "$(date -Iseconds)" \
          --argjson audit "$audit_json" \
        '($audit + {
            type: $tp, file_path: $fp, filename: $fn, client_ip: $ip,
            sha256: $sha, sas_code: $sas, size_bytes: $sz, received_at: $ts
        })' > "${PAIR_PENDING_FILE}.tmp.$$" \
        && chmod 600 "${PAIR_PENDING_FILE}.tmp.$$" \
        && mv -f "${PAIR_PENDING_FILE}.tmp.$$" "$PAIR_PENDING_FILE"

    local blk br st_name
    blk="$(echo "$audit_json" | jq -r '.hijack_blocked')"
    br="$(echo "$audit_json" | jq -r '.block_reason')"
    st_name="$(echo "$audit_json" | jq -r '.matched_source_name')"
    if [ "$blk" = "true" ]; then
        jq -n --arg fn "$fname" --arg sas "$sas" --arg br "$br" \
            '{ok:true, hijack_blocked:true, sas_code:$sas, message:("已接收 " + $fn + "（核验码 " + $sas + "），但已被车机防劫持规则拦截：" + $br)}'
    else
        jq -n --arg fn "$fname" --arg sas "$sas" --arg sn "$st_name" \
            '{ok:true, hijack_blocked:false, sas_code:$sas, message:("已接收离线包 " + $fn + " · 核验码 " + $sas + " · " + $sn)}'
    fi
}

cmd_pair_confirm() {
    ensure_dirs
    acquire_state_lock
    local req="${1:-}"
    local action
    action="$(jq -r '.action // "accept"' "$req")"
    [ -f "$PAIR_PENDING_FILE" ] || die_json 1 "当前没有待确认的扫码投送内容"
    if [ "$action" = "reject" ]; then
        rm -f "$PAIR_PENDING_FILE" "$RUN_DIR/pair-upload.tpkg.tar.gz" "$STORE_DIR/staging/pair-upload.tpkg.tar.gz"
        jq -n '{ok:true, message:"已忽略并销毁本次投送文件"}'
        return 0
    fi
    local ptype
    ptype="$(jq -r '.type' "$PAIR_PENDING_FILE")"
    if [ "$ptype" = "source" ]; then
        local out rc=0
        out="$(cmd_source_add "$PAIR_PENDING_FILE")" || rc=$?
        rm -f "$PAIR_PENDING_FILE"
        echo "$out"
        return "$rc"
    elif [ "$ptype" = "package" ]; then
        local fpath perm_ov force_compat out rc=0
        fpath="$(jq -r '.file_path' "$PAIR_PENDING_FILE")"
        perm_ov="$(jq -r '.permission_level // ""' "$req")"
        force_compat="$(jq -r 'if .force_compat == true then "true" else "false" end' "$req")"
        out="$(cmd_install_archive "$fpath" "$perm_ov" "$force_compat")" || rc=$?
        if [ "$rc" -eq 0 ] || [ "$rc" -eq 43 ]; then
            rm -f "$PAIR_PENDING_FILE" "$fpath"
        fi
        echo "$out"
        return "$rc"
    else
        rm -f "$PAIR_PENDING_FILE"
        die_json 1 "未知投送类型"
    fi
}

# --- Atomic A/B Hot Self-Upgrade with --self-test, 5s Watchdog Auto-Rollback & Silent Idle Auto-Update ---
stage_self_update_release() {
    local su_ver="$1" su_url="$2" su_sha="$3"
    local pkg_tmp="$STORE_DIR/staging/appstore.core-${su_ver}.$$.tpkg.tar.gz"
    local stage_dir="$STORE_DIR/staging/unpack-${su_ver}.$$"
    local stage_rel="$STORE_DIR/releases/.${su_ver}.staging.$$"
    mkdir -p "$STORE_DIR/staging" "$STORE_DIR/releases"
    STAGE_ERR=""
    STAGE_ERR_CODE=1
    STAGE_SELFTEST_OUT=""

    if [ -z "$su_sha" ] || ! [[ "$su_sha" =~ ^[0-9a-fA-F]{64}$ ]]; then
        STAGE_ERR_CODE=43
        STAGE_ERR="自升级包缺少有效的 SHA-256 摘要，拒绝升级"
        return 1
    fi

    if ! fetch_url_to_file "$su_url" "$pkg_tmp" 33554432; then
        rm -f "$pkg_tmp"
        STAGE_ERR="下载自升级包失败: $su_url"
        return 1
    fi
    local got_sha got_sha_lc su_sha_lc
    got_sha="$(sha256sum "$pkg_tmp" | awk '{print $1}')"
    got_sha_lc="$(printf '%s' "$got_sha" | tr 'A-F' 'a-f')"
    su_sha_lc="$(printf '%s' "$su_sha" | tr 'A-F' 'a-f')"
    if [ "$got_sha_lc" != "$su_sha_lc" ]; then
        rm -f "$pkg_tmp"
        STAGE_ERR_CODE=43
        STAGE_ERR="自升级包 SHA-256 校验失败"
        return 1
    fi

    rm -rf "$stage_dir" "$stage_rel"
    mkdir -p "$stage_dir" "$stage_rel"
    if ! tar -xzf "$pkg_tmp" -C "$stage_dir" 2>/dev/null; then
        rm -rf "$stage_dir" "$stage_rel" "$pkg_tmp"
        STAGE_ERR="自升级包解压失败"
        return 1
    fi

    local core_dir="$stage_dir/appstore.core"
    if [ ! -f "$core_dir/release.manifest.json" ] || [ ! -f "$core_dir/release.manifest.json.sig" ]; then
        rm -rf "$stage_dir" "$stage_rel" "$pkg_tmp"
        STAGE_ERR_CODE=43
        STAGE_ERR="自升级包缺少官方签名清单 (release.manifest.json.sig)"
        return 1
    fi
    if ! verify_ecdsa_sig "$KEYS_DIR/official.pub" "$core_dir/release.manifest.json" "$core_dir/release.manifest.json.sig"; then
        rm -rf "$stage_dir" "$stage_rel" "$pkg_tmp"
        STAGE_ERR_CODE=43
        STAGE_ERR="REJECTED: 自升级包官方 ECDSA 公钥验签失败"
        return 1
    fi

    # Bind signed release.manifest.json .version to requested su_ver
    local man_ver
    man_ver="$(jq -r '.version // ""' "$core_dir/release.manifest.json" 2>/dev/null || true)"
    if [ "$man_ver" != "$su_ver" ]; then
        rm -rf "$stage_dir" "$stage_rel" "$pkg_tmp"
        STAGE_ERR_CODE=43
        STAGE_ERR="REJECTED: 签名清单版本号 (${man_ver}) 与目标版本 (${su_ver}) 不一致"
        return 1
    fi

    # Verify every file's sha256 listed in signed release.manifest.json and copy ONLY verified safe paths into $stage_rel
    local verified_cnt=0
    while IFS='|' read -r relpath fsha; do
        [ -n "$relpath" ] || continue
        case "$relpath" in
            /*|../*|*/../*|*/..|..)
                rm -rf "$stage_dir" "$stage_rel" "$pkg_tmp"
                STAGE_ERR_CODE=43
                STAGE_ERR="REJECTED: 非法清单路径: $relpath"
                return 1
                ;;
        esac
        local fp="$core_dir/release/$relpath"
        if [ ! -f "$fp" ] || [ -L "$fp" ] || [ "$(sha256sum "$fp" | awk '{print $1}')" != "$fsha" ]; then
            rm -rf "$stage_dir" "$stage_rel" "$pkg_tmp"
            STAGE_ERR_CODE=43
            STAGE_ERR="自升级包内文件校验失败: $relpath"
            return 1
        fi
        mkdir -p "$stage_rel/$(dirname "$relpath")"
        cp -a "$fp" "$stage_rel/$relpath"
        verified_cnt=$((verified_cnt + 1))
    done < <(jq -r '.files_sha256 | to_entries[] | "\(.key)|\(.value)"' "$core_dir/release.manifest.json")

    if [ "$verified_cnt" -eq 0 ]; then
        rm -rf "$stage_dir" "$stage_rel" "$pkg_tmp"
        STAGE_ERR_CODE=43
        STAGE_ERR="REJECTED: 签名清单文件列表为空"
        return 1
    fi

    chmod -R a+rX "$stage_rel"
    rm -rf "$stage_dir" "$pkg_tmp"

    # Pre-flight self-test of new native C11 daemon BEFORE moving staged slot into releases/$su_ver
    relax_xpin_if_writable
    local next_dm="$RUN_DIR/bin/appstore-daemon.next.$$"
    local next_sb="$RUN_DIR/bin/plaidbox-statusbar.next.$$"
    cp -f "$stage_rel/bin/appstore-daemon" "$next_dm" 2>/dev/null || true
    chmod 755 "$next_dm" 2>/dev/null || true
    local st_out="" st_ok=0
    if [ -f "$next_dm" ] && st_out="$("$next_dm" --self-test 2>&1)"; then
        st_ok=1
    fi
    rm -f "$next_dm" 2>/dev/null || true
    if [ "$st_ok" -ne 1 ]; then
        rm -rf "$stage_rel"
        STAGE_ERR="新版本预检 (--self-test) 失败，已中止升级：$st_out"
        return 1
    fi
    if [ -f "$stage_rel/bin/plaidbox-statusbar" ]; then
        cp -f "$stage_rel/bin/plaidbox-statusbar" "$next_sb" 2>/dev/null || true
        chmod 755 "$next_sb" 2>/dev/null || true
        local sb_ok=0
        if [ -f "$next_sb" ] && "$next_sb" --version >/dev/null 2>&1; then
            sb_ok=1
        fi
        rm -f "$next_sb" 2>/dev/null || true
        if [ "$sb_ok" -ne 1 ]; then
            rm -rf "$stage_rel"
            STAGE_ERR="新版本顶栏二进制预检 (--version) 失败，已中止升级"
            return 1
        fi
    fi

    # Write verified marker and atomically publish into releases/<su_ver> as the FINAL step
    jq -n --arg v "$su_ver" --arg s "$su_sha" --arg ts "$(date -Iseconds)" \
        '{version:$v, sha256:$s, verified_at:$ts}' > "$stage_rel/.verified_v1"
    local new_rel="$STORE_DIR/releases/$su_ver"
    rm -rf "$new_rel"
    mv "$stage_rel" "$new_rel"
    STAGE_SELFTEST_OUT="$st_out"
    return 0
}

prune_old_release_slots() {
    local keep_a="$1" keep_b="${2:-}"
    [ -d "$STORE_DIR/releases" ] || return 0
    local rd bn
    for rd in "$STORE_DIR/releases"/*; do
        [ -d "$rd" ] || continue
        bn="$(basename "$rd")"
        if [ "$bn" != "$keep_a" ] && [ "$bn" != "$keep_b" ]; then
            rm -rf "$rd" 2>/dev/null || true
        fi
    done
}

sync_official_index_lockfree() {
    # Sync official source without holding state.lock during network I/O
    local pfile
    pfile="$(mktemp /run/appstore/offpatch.XXXXXX)"
    if sync_one_source "official" "$pfile" >/dev/null 2>&1 && [ -s "$pfile" ]; then
        (
            acquire_state_lock
            local stmp="${SOURCES_FILE}.tmp.$$"
            jq --argjson u "$(cat "$pfile")" '
                .sources |= map(
                    if .id == "official" then
                        . + { last_status: $u.last_status }
                        + (if ($u.last_sync // "") != "" then {last_sync:$u.last_sync} else {} end)
                        + (if ($u.trust_level // "") != "" then {trust_level:$u.trust_level} else {} end)
                        + (if ($u.pinned_pubkey_sha256 // "") != "" then {pinned_pubkey_sha256:$u.pinned_pubkey_sha256} else {} end)
                        + (if ($u.sync_mode // "") != "" then {sync_mode:$u.sync_mode} else {} end)
                    else . end
                )
            ' "$SOURCES_FILE" > "$stmp" && mv -f "$stmp" "$SOURCES_FILE"
            mirror_repo_icons
        ) >/dev/null 2>&1 || true
        rm -f "$pfile" 2>/dev/null || true
        return 0
    fi
    rm -f "$pfile" 2>/dev/null || true
    return 1
}

cmd_prepare_self_update() {
    ensure_dirs
    local upd_lock="$RUN_DIR/self-update.lock"
    exec 7>"$upd_lock"
    flock -w 5 7 || die_json 49 "后台正在执行商店自升级预检，请稍候几秒后重试"

    local req="${1:-}"
    local off_idx="$CACHE_DIR/repos/official/index.json"
    [ -f "$off_idx" ] || die_json 1 "缺少官方源索引，请先同步官方源"

    local su_ver su_url su_sha
    su_ver="$(jq -r '.self_update.version // ""' "$off_idx")"
    su_url="$(jq -r '.self_update.package_url // ""' "$off_idx")"
    su_sha="$(jq -r '.self_update.sha256 // ""' "$off_idx")"
    [ -n "$su_ver" ] && [ -n "$su_url" ] || die_json 1 "官方源当前没有可用的商店自升级包"
    valid_id "$su_ver" || die_json 1 "无效版本号: $su_ver"

    if ! stage_self_update_release "$su_ver" "$su_url" "$su_sha"; then
        die_json "${STAGE_ERR_CODE:-1}" "${STAGE_ERR:-自升级预检失败}"
    fi

    jq -n --arg tv "$su_ver" --arg st "$STAGE_SELFTEST_OUT" \
        '{ok:true, status:"restarting", target_version:$tv, self_test:$st, message:("官方验签与预检通过，正在无感热升级至 v" + $tv + "...")}'
}

activate_release_atomic() {
    local target_ver="$1"
    local rel="$STORE_DIR/releases/$target_ver"
    [ -d "$rel" ] || return 1

    echo "$target_ver" > "$STORE_DIR/current_version"
    cp -f "$rel/bin/appstore-daemon" "$STORE_DIR/bin/appstore-daemon"
    chmod 755 "$STORE_DIR/bin/appstore-daemon"
    if [ -f "$rel/bin/appstore-ctl.sh" ]; then
        cp -f "$rel/bin/appstore-ctl.sh" "$STORE_DIR/bin/appstore-ctl.sh.tmp.$$"
        chmod 755 "$STORE_DIR/bin/appstore-ctl.sh.tmp.$$"
        mv -f "$STORE_DIR/bin/appstore-ctl.sh.tmp.$$" "$STORE_DIR/bin/appstore-ctl.sh"
    fi
    if [ -f "$rel/bin/plaidbox-boot-hook.sh" ]; then
        cp -f "$rel/bin/plaidbox-boot-hook.sh" "$STORE_DIR/bin/plaidbox-boot-hook.sh.tmp.$$"
        chmod 755 "$STORE_DIR/bin/plaidbox-boot-hook.sh.tmp.$$"
        mv -f "$STORE_DIR/bin/plaidbox-boot-hook.sh.tmp.$$" "$STORE_DIR/bin/plaidbox-boot-hook.sh"
    fi
    rm -rf "$WEBAPPS_DIR/appstore.hub"
    cp -a "$rel/webapps/appstore.hub" "$WEBAPPS_DIR/appstore.hub"

    enforce_runtime_dir_perms
    verify_stock_runit_traversal || true
    # Hot-swap appstore.hub UI in RAM without restarting QtCar (preserving repo-cache icons!)
    if [ -d "$RUN_DIR/merged-webapps" ]; then
        rm -rf "$RUN_DIR/merged-webapps/appstore.hub"
        cp -a "$WEBAPPS_DIR/appstore.hub" "$RUN_DIR/merged-webapps/appstore.hub"
        adapt_webapp_for_firmware "$RUN_DIR/merged-webapps/appstore.hub" "appstore.hub"
        mirror_repo_icons
        chmod -R a+rX "$RUN_DIR/merged-webapps/appstore.hub"
    fi
    rm -rf "/opt/games/var/WebApp.appstore.hub/Cache" "/opt/games/var/WebApp.appstore.hub/Code Cache" 2>/dev/null || true

    # Mark planned hot self-update transition and stop statusbar BEFORE bouncing daemon
    # so the old statusbar never false-reports daemon-crash during the swap window.
    mark_lifecycle_transition
    local has_new_sb=0
    if [ -f "$rel/bin/plaidbox-statusbar" ]; then
        cp -f "$rel/bin/plaidbox-statusbar" "$STORE_DIR/bin/plaidbox-statusbar"
        chmod 755 "$STORE_DIR/bin/plaidbox-statusbar"
        stop_statusbar
        has_new_sb=1
    fi

    # Atomically stage new daemon binary first; if subreaper supervisor is active, bounce inner daemon only
    CUR_VER="$target_ver" REL_DIR="$rel" stage_daemon_bin || true
    if [ -f "$RUN_DIR/supervisor.pid" ] && kill -0 "$(cat "$RUN_DIR/supervisor.pid" 2>/dev/null || echo 0)" 2>/dev/null; then
        stop_daemon inner-only
    else
        stop_daemon
    fi
    CUR_VER="$target_ver" REL_DIR="$rel" start_daemon

    if [ "$has_new_sb" -eq 1 ]; then
        CUR_VER="$target_ver" REL_DIR="$rel" start_statusbar
    fi
}

cmd_commit_self_update() {
    local target_ver="${1:-}"
    local trigger_mode="${2:-manual}"
    [ -n "$target_ver" ] || exit 1
    if [ "${PLAIDBOX_SELF_UPD_LOCK_HELD:-0}" != "1" ]; then
        local upd_lock="$RUN_DIR/self-update.lock"
        exec 7>"$upd_lock"
        flock -w 15 7 || exit 1
    fi
    rm -f "$RUN_DIR/self_update.pending" 2>/dev/null || true

    local old_ver
    old_ver="$(cat "$STORE_DIR/current_version" 2>/dev/null | tr -d ' \r\n' || echo "2.0.0")"
    echo "$old_ver" > "$STORE_DIR/previous_version"

    # Hold state.lock around activate_release_atomic, then release before watchdog HTTP poll
    (
        acquire_state_lock
        activate_release_atomic "$target_ver"
    ) || true

    # Watchdog Health Check (up to ~6s window): verify BOTH /api/v2/status .version AND live .daemon_version
    local healthy=0
    for _ in $(seq 1 8); do
        sleep 0.6
        local st_json got_ver got_dver
        st_json="$(curl -fsS --max-time 4 -H "X-PlaidBox-Internal: 1" "http://127.0.0.1:49509/api/v2/status?internal=1" 2>/dev/null || true)"
        got_ver="$(echo "$st_json" | jq -r '.version // ""' 2>/dev/null || true)"
        got_dver="$(echo "$st_json" | jq -r '.daemon_version // ""' 2>/dev/null || true)"
        if [ "$got_ver" = "$target_ver" ] && [ "$got_dver" = "$target_ver" ]; then
            healthy=1
            break
        fi
    done

    if [ "$healthy" -eq 1 ]; then
        prune_old_release_slots "$target_ver" "$old_ver"
        jq -n --arg from "$old_ver" --arg to "$target_ver" --arg trig "$trigger_mode" --arg ts "$(date -Iseconds)" \
            '{ok:true, action:"upgrade", trigger:$trig, from:$from, to:$to, rolled_back:false, at:$ts}' > "$LAST_UPD_FILE"
        echo "[self-update] SUCCESS ($trigger_mode): $old_ver -> $target_ver"
    else
        echo "[self-update] WATCHDOG FAILED ($trigger_mode) for $target_ver; AUTO-ROLLBACK -> $old_ver" >&2
        (
            acquire_state_lock
            activate_release_atomic "$old_ver"
        )
        jq -n --arg from "$old_ver" --arg to "$target_ver" --arg trig "$trigger_mode" --arg ts "$(date -Iseconds)" \
            '{ok:false, action:"upgrade", trigger:$trig, from:$from, to:$to, rolled_back:true, reason:"5秒看门狗健康检查失败，已自动回滚至旧版", at:$ts}' > "$LAST_UPD_FILE"
    fi
}

has_active_download_jobs() {
    [ -d "$JOBS_DIR" ] || return 1
    local jf
    for jf in "$JOBS_DIR"/*.json; do
        [ -f "$jf" ] || continue
        if jq -e '.done != true' "$jf" >/dev/null 2>&1; then
            return 0
        fi
    done
    if [ -e "$RUN_DIR/job-worker.lock" ]; then
        if ! ( exec 7>"$RUN_DIR/job-worker.lock"; flock -n 7 ) 2>/dev/null; then
            return 0
        fi
    fi
    return 1
}

is_daemon_hub_idle() {
    local idle_json
    idle_json="$(curl -fsS --max-time 2 -H "X-PlaidBox-Internal: 1" "http://127.0.0.1:49509/api/v2/internal/idle-check?internal=1" 2>/dev/null || true)"
    [ -n "$idle_json" ] || return 1
    echo "$idle_json" | jq -e '.ok == true and .hub_idle == true and .pair_active == false' >/dev/null 2>&1
}

cmd_bg_auto_self_update() {
    escape_restricted_cgroup
    ensure_dirs fast
    local mode="${1:-full}"

    # Non-blocking single-instance lock (NEVER holds state.lock during network fetch or staging!)
    local upd_lock="$RUN_DIR/self-update.lock"
    exec 7>"$upd_lock"
    flock -n 7 || return 0

    # Respect user preference (default ON unless explicitly set false)
    local auto_en
    auto_en="$(jq -r 'if .auto_self_update == false then "false" else "true" end' "$UI_PREFS_FILE" 2>/dev/null || echo "true")"
    [ "$auto_en" = "true" ] || return 0

    # Require >= 100 MB free space on persistent storage
    local free_mb
    free_mb="$(df -Pm "$STORE_DIR" 2>/dev/null | awk 'NR==2 {print $4}' || echo 0)"
    [ "${free_mb:-0}" -ge 100 ] || return 0

    # Must not be in foreground before starting
    is_daemon_hub_idle || return 0

    # Cooldown-throttled official index fetch (at most once every 4 hours for remote fetch)
    local stamp_file="$STATE_DIR/bg_self_update_check.stamp"
    local now_ep last_ep=0
    now_ep="$(date +%s)"
    if [ -f "$stamp_file" ]; then
        last_ep="$(cat "$stamp_file" 2>/dev/null | tr -dc '0-9' || echo 0)"
        [ -n "$last_ep" ] || last_ep=0
    fi
    if [ "$mode" != "--cached-only" ] && [ $((now_ep - last_ep)) -ge 14400 ]; then
        if sync_official_index_lockfree; then
            printf '%s\n' "$now_ep" > "${stamp_file}.tmp.$$" && mv -f "${stamp_file}.tmp.$$" "$stamp_file"
        fi
    fi

    local off_idx="$CACHE_DIR/repos/official/index.json"
    [ -s "$off_idx" ] || return 0

    local su_ver su_url su_sha su_auto
    su_ver="$(jq -r '.self_update.version // ""' "$off_idx" 2>/dev/null || true)"
    su_url="$(jq -r '.self_update.package_url // ""' "$off_idx" 2>/dev/null || true)"
    su_sha="$(jq -r '.self_update.sha256 // ""' "$off_idx" 2>/dev/null || true)"
    su_auto="$(jq -r 'if .self_update.auto_update == false then "false" else "true" end' "$off_idx" 2>/dev/null || echo "true")"
    [ -n "$su_ver" ] && [ -n "$su_url" ] || return 0
    valid_id "$su_ver" || return 0
    [ "$su_auto" = "true" ] || return 0
    semver_gt "$su_ver" "$CUR_VER" || return 0

    # Anti-loop circuit breaker: never auto-retry a version that previously failed watchdog and rolled back
    if [ -s "$LAST_UPD_FILE" ] && jq -e --arg v "$su_ver" '.rolled_back == true and .to == $v' "$LAST_UPD_FILE" >/dev/null 2>&1; then
        echo "[bg-self-update] target v${su_ver} previously rolled back; skipping automatic retry." >&2
        return 0
    fi

    # Phase 1: Silent download, ECDSA verify & --self-test stage (zero impact on running daemon/UI)
    # Only skip staging when a complete verified marker (.verified_v1) matching su_ver + su_sha exists!
    local already_verified=0
    if [ -f "$STORE_DIR/releases/$su_ver/.verified_v1" ] && \
       jq -e --arg v "$su_ver" --arg s "$su_sha" '.version == $v and ((.sha256 | ascii_downcase) == ($s | ascii_downcase))' "$STORE_DIR/releases/$su_ver/.verified_v1" >/dev/null 2>&1; then
        already_verified=1
    fi
    if [ "$already_verified" -ne 1 ]; then
        echo "[bg-self-update] Staging official v${su_ver} in background..." >&2
        if ! stage_self_update_release "$su_ver" "$su_url" "$su_sha"; then
            echo "[bg-self-update] Stage failed for v${su_ver}: ${STAGE_ERR:-unknown}" >&2
            return 0
        fi
    fi

    # Phase 2: Re-verify ALL safety gates right before the ~1s atomic hot-swap
    auto_en="$(jq -r 'if .auto_self_update == false then "false" else "true" end' "$UI_PREFS_FILE" 2>/dev/null || echo "true")"
    [ "$auto_en" = "true" ] || { rm -f "$RUN_DIR/self_update.pending" 2>/dev/null || true; return 0; }
    if ! cmd_check_park --strict >/dev/null 2>&1; then
        : > "$RUN_DIR/self_update.pending" 2>/dev/null || true
        echo "[bg-self-update] Staged v${su_ver} ready; deferring commit until vehicle is strictly in Park (P)." >&2
        return 0
    fi
    if has_active_download_jobs; then
        : > "$RUN_DIR/self_update.pending" 2>/dev/null || true
        echo "[bg-self-update] Staged v${su_ver} ready; deferring commit while app download job is active." >&2
        return 0
    fi
    if ! is_daemon_hub_idle; then
        : > "$RUN_DIR/self_update.pending" 2>/dev/null || true
        echo "[bg-self-update] Staged v${su_ver} ready; PlaidBox became active during download, deferring commit." >&2
        return 0
    fi
    if ! ( exec 9>"$STATE_LOCK"; flock -n 9 ) 2>/dev/null; then
        : > "$RUN_DIR/self_update.pending" 2>/dev/null || true
        echo "[bg-self-update] Staged v${su_ver} ready; state.lock busy, deferring commit." >&2
        return 0
    fi

    echo "[bg-self-update] All safety gates passed; committing silent hot-upgrade ${CUR_VER} -> ${su_ver}" >&2
    PLAIDBOX_SELF_UPD_LOCK_HELD=1 cmd_commit_self_update "$su_ver" "auto"
}

cmd_prepare_self_rollback() {
    ensure_dirs
    local prev
    prev="$(cat "$STORE_DIR/previous_version" 2>/dev/null | tr -d ' \r\n' || true)"
    [ -n "$prev" ] && [ "$prev" != "$CUR_VER" ] && [ -d "$STORE_DIR/releases/$prev" ] || die_json 1 "没有可回退的上一版本"
    jq -n --arg pv "$prev" '{ok:true, status:"rolling_back", target_version:$pv, message:("正在热回滚至上一版本 v" + $pv + "...")}'
}

cmd_rollback_self_update() {
    local upd_lock="$RUN_DIR/self-update.lock"
    exec 7>"$upd_lock"
    flock -w 15 7 || exit 1
    rm -f "$RUN_DIR/self_update.pending" 2>/dev/null || true
    local prev old_ver
    old_ver="$(cat "$STORE_DIR/current_version" 2>/dev/null | tr -d ' \r\n' || echo "2.0.0")"
    prev="$(cat "$STORE_DIR/previous_version" 2>/dev/null | tr -d ' \r\n' || true)"
    [ -n "$prev" ] && [ -d "$STORE_DIR/releases/$prev" ] || exit 1
    echo "$old_ver" > "$STORE_DIR/previous_version"
    (
        acquire_state_lock
        activate_release_atomic "$prev"
    )
    jq -n --arg from "$old_ver" --arg to "$prev" --arg ts "$(date -Iseconds)" \
        '{ok:true, action:"rollback", from:$from, to:$to, rolled_back:false, at:$ts}' > "$LAST_UPD_FILE"
}

cmd_popup() {
    local msg="${1:-}"
    local color="${2:-#e2e8f0}"
    [ -n "$msg" ] || return 0
    command -v dbus-send >/dev/null 2>&1 || return 0
    local cache="/run/appstore/dbus_popup_arity"
    # Always try 3-arg (2026.26+ signature) first so an early-boot timeout never poisons arity to 2
    if dbus-send --system --dest=com.tesla.CenterDisplayDbus --type=method_call \
        --print-reply --reply-timeout=1200 /CenterDisplayDbus \
        com.tesla.CenterDisplayDbus.displayMessage \
        "string:${msg}" "string:${color}" "string:popup" >/dev/null 2>&1; then
        if [ ! -r "$cache" ] || [ "$(cat "$cache" 2>/dev/null | tr -d ' \r\n')" != "3" ]; then
            mkdir -p /run/appstore 2>/dev/null && chmod 755 /run/appstore 2>/dev/null && printf '3\n' > "$cache" 2>/dev/null || true
        fi
        return 0
    fi
    # Fallback to 2-arg (older firmware) without caching "2"
    dbus-send --system --dest=com.tesla.CenterDisplayDbus --type=method_call \
        --print-reply --reply-timeout=1200 /CenterDisplayDbus \
        com.tesla.CenterDisplayDbus.displayMessage \
        "string:${msg}" "string:${color}" >/dev/null 2>&1 || true
    return 0
}

cmd_reload_ui() {
    cmd_check_park >/dev/null || die "Safety interlock: vehicle must be in Park (P) before reloading QtCar UI"
    mark_lifecycle_transition
    clear_pending_ui_reload
    sv restart qtcar
    echo "QtCar UI restarted."
}

cmd_status_json() {
    ensure_dirs fast
    local gear park_ok cpu_model is_real_car free_mb daemon_pid daemon_up prev_ver lan_ip
    gear="$(get_gear_state)"
    case "$gear" in
        P|Park|PARK|"<invalid>"|"") park_ok="true" ;;
        *) park_ok="false" ;;
    esac
    cpu_model="$(awk -F: '/model name/ {gsub(/^[ \t]+/, "", $2); print $2; exit}' /proc/cpuinfo 2>/dev/null || echo 'x86_64')"
    if [ -d /sys/class/backlight/amdgpu_bl0 ] || echo "$cpu_model" | grep -qi "Ryzen"; then
        is_real_car="true"
    else
        is_real_car="false"
    fi
    free_mb="$(df -Pm /opt/games/usr 2>/dev/null | awk 'NR==2 {print $4}' || echo 0)"
    daemon_pid="$(cat "$DAEMON_PIDFILE" 2>/dev/null || true)"
    if [ -n "$daemon_pid" ] && kill -0 "$daemon_pid" 2>/dev/null; then daemon_up="true"; else daemon_up="false"; fi
    prev_ver="$(cat "$STORE_DIR/previous_version" 2>/dev/null | tr -d ' \r\n' || true)"
    lan_ip="$(cmd_lan_ip)"

    local mounts_json
    mounts_json="$(awk '$2 ~ /^\/usr\/tesla\/UI\/assets|^\/etc\/sandbox\.d\/vars/ {print $2}' /proc/mounts | sort -u | jq -R . | jq -s .)"

    local sb_pid sb_up="false"
    sb_pid="$(cat "$STATUSBAR_PIDFILE" 2>/dev/null || true)"
    if [ -n "$sb_pid" ] && kill -0 "$sb_pid" 2>/dev/null; then sb_up="true"; fi

    local vprof_json
    vprof_json="$(detect_vehicle_profile)"

    local running_svcs="[]"
    if [ -d "$RUN_DIR/services" ]; then
        for sd in "$RUN_DIR/services"/*; do
            [ -d "$sd" ] || continue
            local spid
            spid="$(cat "$sd/service.pid" 2>/dev/null || true)"
            if [ -n "$spid" ] && kill -0 "$spid" 2>/dev/null; then
                running_svcs="$(echo "$running_svcs" | jq --arg id "$(basename "$sd")" '. + [$id]')"
            fi
        done
    fi

    local self_update_json="null"
    if [ -f "$CACHE_DIR/repos/official/index.json" ]; then
        local su_ver su_min su_force su_ftitle su_fmsg force_req="false"
        su_ver="$(jq -r '.self_update.version // ""' "$CACHE_DIR/repos/official/index.json" 2>/dev/null || true)"
        if [ -n "$su_ver" ] && semver_gt "$su_ver" "$CUR_VER"; then
            su_min="$(jq -r '.self_update.min_required_version // ""' "$CACHE_DIR/repos/official/index.json" 2>/dev/null || true)"
            su_force="$(jq -r 'if .self_update.force == true then "true" else "false" end' "$CACHE_DIR/repos/official/index.json" 2>/dev/null || echo false)"
            su_ftitle="$(jq -r '.self_update.force_title // ""' "$CACHE_DIR/repos/official/index.json" 2>/dev/null || true)"
            su_fmsg="$(jq -r '.self_update.force_message // ""' "$CACHE_DIR/repos/official/index.json" 2>/dev/null || true)"
            if [ "$su_force" = "true" ]; then
                force_req="true"
            elif [ -n "$su_min" ] && semver_gt "$su_min" "$CUR_VER"; then
                force_req="true"
            fi
            self_update_json="$(jq -c \
                --arg cur "$CUR_VER" \
                --arg minv "$su_min" \
                --arg ftitle "$su_ftitle" \
                --arg fmsg "$su_fmsg" \
                --argjson freq "$force_req" '
                .self_update + {
                    force_required: $freq,
                    min_required_version: $minv,
                    force_title: (if $ftitle != "" then $ftitle else "PlaidBox 应用商店强制安全更新" end),
                    force_reason: (
                        if $fmsg != "" then $fmsg
                        elif $minv != "" then ("当前商店版本 v" + $cur + " 低于服务端最低要求版本 v" + $minv + "，请立即完成热升级后继续使用")
                        else "官方服务端已下发必装核心更新，请完成热升级后继续使用" end
                    )
                }' "$CACHE_DIR/repos/official/index.json")"
        fi
    fi

    local autostart_json ui_theme_json webapp_port pending_reload_json
    autostart_json="$(cat "$AUTOSTART_FILE" 2>/dev/null || echo '{"enabled":true,"max_crashes":2,"crash_count":0,"safe_mode_tripped":false}')"
    ui_theme_json="$(get_ui_theme_json)"
    webapp_port="$(detect_tesla_webapp_http_port)"
    pending_reload_json="$(get_pending_ui_reload_json)"

    jq -n \
        --arg ver "$CUR_VER" \
        --arg prev "$prev_ver" \
        --arg dver "${APPSTORE_DAEMON_VERSION:-$CUR_VER}" \
        --arg mode "pure-chromium-zero-patch" \
        --arg gear "$gear" \
        --arg lan_ip "$lan_ip" \
        --argjson park_ok "$park_ok" \
        --arg cpu "$cpu_model" \
        --argjson is_real_car "$is_real_car" \
        --argjson free_mb "${free_mb:-0}" \
        --argjson daemon_up "$daemon_up" \
        --argjson sb_up "$sb_up" \
        --argjson webapp_port "${webapp_port:-49508}" \
        --argjson mounts "$mounts_json" \
        --argjson running_services "$running_svcs" \
        --argjson self_update "$self_update_json" \
        --argjson last_update "$(cat "$LAST_UPD_FILE")" \
        --argjson autostart "$autostart_json" \
        --argjson vprof "$vprof_json" \
        --argjson utheme "$ui_theme_json" \
        --argjson pending_reload "$pending_reload_json" \
        '{
            ok: true,
            version: $ver,
            daemon_version: $dver,
            previous_version: (if $prev != "" and $prev != $ver then $prev else null end),
            mode: $mode,
            zero_binary_patch: true,
            reboot_reversible: true,
            gear: $gear,
            park_safe: $park_ok,
            lan_ip: $lan_ip,
            cpu: $cpu,
            is_real_vehicle: $is_real_car,
            storage_free_mb: $free_mb,
            daemon_running: $daemon_up,
            statusbar_running: $sb_up,
            webapp_http_port: $webapp_port,
            active_mounts: $mounts,
            running_services: $running_services,
            self_update: $self_update,
            last_self_update: $last_update,
            autostart: $autostart,
            vehicle_profile: $vprof,
            ui_theme: $utheme,
            pending_ui_reload: $pending_reload,
            language: ($utheme.language // "auto"),
            resolved_language: ($utheme.resolved_language // "zh-CN"),
            error_report_enabled: ($utheme.error_report_enabled == true),
            auto_self_update: ($utheme.auto_self_update != false)
        }'
}

# --- Subsystem D: Opt-In Sanitized Error Reporting & Diagnostics ---
is_error_report_enabled() {
    [ -f "$UI_PREFS_FILE" ] || return 1
    local en
    en="$(jq -r 'if .error_report_enabled == true then "true" else "false" end' "$UI_PREFS_FILE" 2>/dev/null || echo "false")"
    [ "$en" = "true" ]
}

resolve_error_report_endpoint() {
    local off_url=""
    if [ -f "$SOURCES_FILE" ]; then
        off_url="$(jq -r '(.sources[] | select(.id == "official") | .url) // ""' "$SOURCES_FILE" 2>/dev/null | head -n1 || true)"
    fi
    if [[ "$off_url" =~ ^(https?://[^/]+) ]]; then
        printf '%s/api/v2/telemetry/error-report\n' "${BASH_REMATCH[1]}"
        return 0
    fi
    return 1
}

sanitize_diag_text() {
    # Strip secrets, tokens, passwords, private keys and 17-char VINs before upload
    sed -E \
        -e 's/(bridge_token|auth_key|temp_pwd|password|token|Authorization|secret)([[:space:]]*[:=][[:space:]]*["'"'"']?)[^"'"'"'[:space:],;}]+/\1\2[REDACTED]/gi' \
        -e 's/\b[A-HJ-NPR-Z0-9]{17}\b/[VIN_REDACTED]/g' \
        -e '/-----BEGIN .*PRIVATE[[:space:]]KEY-----/,/-----END .*PRIVATE[[:space:]]KEY-----/d'
}

send_error_report_now() {
    local source="${1:-unknown}" app_id="${2:-}" exit_code="${3:-0}" err_msg="${4:-}" force="${5:-false}" extra_ctx="${6:-}"
    ensure_dirs fast
    if [ "$force" != "true" ] && ! is_error_report_enabled; then
        jq -n '{ok:true, skipped:true, reason:"disabled", message:"遇错自动上报开关未开启"}'
        return 0
    fi

    local endpoint
    if ! endpoint="$(resolve_error_report_endpoint)"; then
        jq -n '{ok:false, message:"未配置有效的官方服务端地址，无法上报诊断"}'
        return 1
    fi

    # Deduplicate identical automatic reports within 60 seconds
    local now_s sig_key
    now_s="$(date +%s)"
    sig_key="$(printf '%s|%s|%s|%s' "$source" "$app_id" "$exit_code" "${err_msg:0:120}" | sha256sum | awk '{print $1}')"
    if [ "$force" != "true" ] && [ -f "$RUN_DIR/err_dedup.cache" ]; then
        local prev_line prev_sig prev_ts
        prev_line="$(cat "$RUN_DIR/err_dedup.cache" 2>/dev/null || true)"
        prev_sig="${prev_line%% *}"
        prev_ts="${prev_line#* }"
        if [ "$prev_sig" = "$sig_key" ] && [[ "$prev_ts" =~ ^[0-9]+$ ]] && [ $((now_s - prev_ts)) -lt 60 ]; then
            jq -n '{ok:true, skipped:true, reason:"deduplicated", message:"60 秒内相同错误已上报"}'
            return 0
        fi
    fi
    printf '%s %s\n' "$sig_key" "$now_s" > "$RUN_DIR/err_dedup.cache" 2>/dev/null || true

    local rid vprof plat vmod fw gear run_tot run_free run_pct opt_free mem_avail xpin_st cgrp_txt inst_list
    rid="err-$(date +%Y%m%d%H%M%S)-$(openssl rand -hex 3 2>/dev/null || echo $$)"
    vprof="$(detect_vehicle_profile 2>/dev/null || echo '{}')"
    plat="$(echo "$vprof" | jq -r '.platform // "infoz"' 2>/dev/null || echo "infoz")"
    vmod="$(echo "$vprof" | jq -r '.vehicle_model // "3"' 2>/dev/null || echo "3")"
    fw="$(echo "$vprof" | jq -r '.firmware_version // ""' 2>/dev/null || true)"
    gear="$(get_gear_state 2>/dev/null || echo "P")"
    read -r run_tot run_free run_pct <<< "$(df -Pm /run 2>/dev/null | awk 'NR==2 {gsub(/%/,"",$5); print $2, $4, $5}' || echo '0 0 0')"
    opt_free="$(df -Pm /opt/games/usr 2>/dev/null | awk 'NR==2 {print $4}' || echo 0)"
    mem_avail="$(awk '/MemAvailable:/ {print int($2/1024)}' /proc/meminfo 2>/dev/null || echo 0)"
    xpin_st="$(cat /sys/kernel/security/xpin/enforce 2>/dev/null | tr -d ' \r\n' || echo "absent")"
    cgrp_txt="$(grep -E '(memory|pids|0::)' /proc/self/cgroup 2>/dev/null | tr '\n' ';' | cut -c1-180 || true)"
    inst_list="$(jq -c 'to_entries | map("\(.key)@\(.value.version // "?")(\(.value.permission_level // "L1"))")' "$INSTALLED_FILE" 2>/dev/null || echo '[]')"

    local d_log j_log s_log svc_log app_ver=""
    d_log="$(tail -n 25 "$DAEMON_LOG" 2>/dev/null | sanitize_diag_text | tail -c 3072 || true)"
    j_log="$(tail -n 25 "$JOBS_LOG" 2>/dev/null | sanitize_diag_text | tail -c 3072 || true)"
    s_log="$(tail -n 15 "$STATUSBAR_LOG" 2>/dev/null | sanitize_diag_text | tail -c 2048 || true)"
    svc_log=""
    if [ -n "$app_id" ] && valid_id "$app_id"; then
        app_ver="$(jq -r --arg id "$app_id" '.[$id].version // ""' "$INSTALLED_FILE" 2>/dev/null || true)"
        if [ -f "/var/log/appstore-svc-${app_id}.log" ]; then
            svc_log="$(tail -n 20 "/var/log/appstore-svc-${app_id}.log" 2>/dev/null | sanitize_diag_text | tail -c 2048 || true)"
        fi
    fi

    local clean_msg clean_ctx
    clean_msg="$(printf '%s' "$err_msg" | sanitize_diag_text | cut -c1-600)"
    clean_ctx="$(printf '%s' "$extra_ctx" | sanitize_diag_text | cut -c1-800)"
    case "$exit_code" in ''|*[!0-9-]*) exit_code=0 ;; esac
    case "$run_tot" in ''|*[!0-9]*) run_tot=0 ;; esac
    case "$run_free" in ''|*[!0-9]*) run_free=0 ;; esac
    case "$run_pct" in ''|*[!0-9]*) run_pct=0 ;; esac
    case "$opt_free" in ''|*[!0-9]*) opt_free=0 ;; esac
    case "$mem_avail" in ''|*[!0-9]*) mem_avail=0 ;; esac

    local payload
    payload="$(jq -nc \
        --arg rid "$rid" \
        --arg src "$source" \
        --arg aid "$app_id" \
        --arg aver "$app_ver" \
        --argjson ec "$exit_code" \
        --arg msg "$clean_msg" \
        --arg ctx "$clean_ctx" \
        --arg sver "$CUR_VER" \
        --arg dver "${APPSTORE_DAEMON_VERSION:-$CUR_VER}" \
        --arg plat "$plat" \
        --arg vmod "$vmod" \
        --arg fw "$fw" \
        --arg gear "$gear" \
        --argjson rtot "$run_tot" \
        --argjson rfree "$run_free" \
        --argjson rpct "$run_pct" \
        --argjson ofree "$opt_free" \
        --argjson mavail "$mem_avail" \
        --arg xpin "$xpin_st" \
        --arg cgrp "$cgrp_txt" \
        --argjson inst "$inst_list" \
        --arg dlog "$d_log" \
        --arg jlog "$j_log" \
        --arg slog "$s_log" \
        --arg svclog "$svc_log" \
        --arg ts "$(date -Iseconds)" \
        '{
            report_id: $rid,
            source: $src,
            app_id: $aid,
            app_version: $aver,
            exit_code: $ec,
            error_message: $msg,
            store_version: $sver,
            daemon_version: $dver,
            platform: $plat,
            vehicle_model: $vmod,
            firmware_version: $fw,
            ts: $ts,
            diagnostics: {
                gear: $gear,
                run_total_mb: $rtot,
                run_free_mb: $rfree,
                run_used_pct: $rpct,
                opt_free_mb: $ofree,
                mem_avail_mb: $mavail,
                xpin_enforce: $xpin,
                cgroup: $cgrp,
                installed_apps: $inst,
                extra_context: $ctx,
                daemon_log: $dlog,
                jobs_log: $jlog,
                statusbar_log: $slog,
                service_log: $svclog
            }
        }')"

    local chdr resp=""
    chdr="$(plaidbox_client_hdr 2>/dev/null || echo "PlaidBox/${CUR_VER}")"
    cf_prepare_curl_opts "$endpoint"
    if resp="$(curl -fsSL --http1.1 --connect-timeout 5 --max-time 10 ${CF_CURL_OPTS[@]+"${CF_CURL_OPTS[@]}"} -X POST \
        -H "Content-Type: application/json" \
        -H "X-PlaidBox-Client: $chdr" \
        --data-binary "$payload" \
        "$endpoint" 2>/dev/null)"; then
        local srv_rid
        srv_rid="$(printf '%s' "$resp" | jq -r '.report_id // empty' 2>/dev/null || true)"
        jq -n --arg rid "${srv_rid:-$rid}" '{ok:true, uploaded:true, report_id:$rid, message:("诊断日志已脱敏上报至服务端 (#" + $rid + ")")}'
        return 0
    fi
    jq -n --arg rid "$rid" '{ok:false, uploaded:false, report_id:$rid, message:"上报服务端暂不可达，已跳过（不影响正常使用）"}'
    return 1
}

report_auto_error_bg() {
    local source="${1:-unknown}" app_id="${2:-}" exit_code="${3:-1}" err_msg="${4:-}"
    is_error_report_enabled || return 0
    (
        APPSTORE_LOCK_HELD=0
        export APPSTORE_LOCK_HELD
        exec </dev/null >/dev/null 2>&1 6>&- 7>&- 8>&- 9>&-
        send_error_report_now "$source" "$app_id" "$exit_code" "$err_msg" "false" "" >/dev/null 2>&1 || true
    ) &
}

cmd_error_report() {
    ensure_dirs fast
    local req="${1:-}"
    [ -f "$req" ] || die_json 1 "缺少错误上报内容"
    local src aid ec msg force ctx
    src="$(jq -r '.source // "ui"' "$req" 2>/dev/null || echo "ui")"
    aid="$(jq -r '.app_id // ""' "$req" 2>/dev/null || true)"
    ec="$(jq -r '.exit_code // 0' "$req" 2>/dev/null || echo 0)"
    msg="$(jq -r '.error_message // .message // "车机主动上报诊断"' "$req" 2>/dev/null || echo "车机主动上报诊断")"
    force="$(jq -r 'if .force == true then "true" else "false" end' "$req" 2>/dev/null || echo "false")"
    ctx="$(jq -r '.context // ""' "$req" 2>/dev/null || true)"
    send_error_report_now "$src" "$aid" "$ec" "$msg" "$force" "$ctx"
}

cmd_report_auto_error() {
    local src="${1:-watchdog}" aid="${2:-}" ec="${3:-1}" msg="${4:-守护进程异常退出后已自动拉起}"
    if [ "$src" = "daemon-crash" ] && [ -z "${4:-}" ]; then
        msg="appstore-daemon 异常退出，已由 plaidbox-statusbar 互看门狗自动拉起"
    elif [ "$src" = "statusbar-crash" ] && [ -z "${4:-}" ]; then
        msg="plaidbox-statusbar 异常退出，已由 appstore-daemon 互看门狗自动拉起"
    fi
    send_error_report_now "$src" "$aid" "$ec" "$msg" "false" "" >/dev/null 2>&1 || true
}

cmd_list() {
    ensure_dirs
    echo "=== PlaidBox AppStore v${CUR_VER} (Pure-Chromium Zero-Patch Reversible) ==="
    echo "=== Subscribed Sources ==="
    jq -r '.sources[] | "  [\(.trust_level)] \(.id): \(.name) -> \(.url) (\(.last_status))"' "$SOURCES_FILE"
    echo "=== Installed Apps & Permissions ==="
    jq -r 'to_entries[] | "  \(.key) (\(.value.type) v\(.value.version)) level=\(.value.permission_level) source=\(.value.pinned_source_id)"' "$INSTALLED_FILE"
    echo "=== UI Theme & Capsule Privacy ==="
    get_ui_theme_json
    echo "=== Active Reversible Mounts ==="
    awk '$2 ~ /^\/usr\/tesla\/UI\/assets|^\/etc\/sandbox\.d\/vars/ {print "  " $2}' /proc/mounts | sort -u
}

cmd_uninstall_all() {
    cmd_disable
    rm -rf "$STORE_DIR"
    echo "AppStore completely removed from $STORE_DIR."
}

case "${1:-help}" in
    enable)                shift; cmd_enable "$@" ;;
    boot-enable)           shift; cmd_boot_enable "$@" ;;
    confirm-boot-healthy)  cmd_confirm_boot_healthy ;;
    bg-auto-self-update)   cmd_bg_auto_self_update "${2:-full}" ;;
    ensure-daemon)         ensure_dirs; start_daemon ;;
    ensure-statusbar)      ensure_dirs fast; acquire_state_lock; [ -d "$RUN_DIR/merged-webapps/appstore.hub" ] && start_statusbar ;;
    adopt-runtime)         cmd_adopt_runtime ;;
    ensure-services-fast)  cmd_ensure_services_fast ;;
    on-s3-resume)          cmd_on_s3_resume "${2:-fast}" ;;
    pair-urls-json)        cmd_pair_urls_json "${2:-49510}" "${3:-}" ;;
    error-report)          cmd_error_report "${2:-}" ;;
    report-auto-error)     cmd_report_auto_error "${2:-}" "${3:-}" "${4:-1}" "${5:-}" ;;
    autostart-json)        cmd_autostart_json ;;
    autostart-set)         cmd_autostart_set "${2:-}" ;;
    statusbar-json)        cmd_statusbar_json ;;
    statusbar-action)      cmd_statusbar_action "${2:-}" "${3:-}" ;;
    capsule-visibility)    cmd_capsule_visibility "${2:-}" "${3:-}" ;;
    prefs-set)             cmd_prefs_set "${2:-}" ;;
    storage-json)          cmd_storage_json ;;
    storage-gc)            cmd_storage_gc "${2:-}" ;;
    switches-json)         cmd_switches_json ;;
    switch-toggle)         cmd_switch_toggle "${2:-}" "${3:-}" ;;
    mock-profile-set)      cmd_mock_profile_set "${2:-}" ;;
    vehicle-profile)       detect_vehicle_profile ;;
    jobs-json)             cmd_jobs_json ;;
    job-start-install)     cmd_job_start_install "${2:-}" ;;
    job-cancel)            cmd_job_cancel "${2:-}" ;;
    job-update-all)        cmd_job_update_all ;;
    job-worker-install)    cmd_job_worker_install "${2:-}" ;;
    app-logs)              cmd_app_logs "${2:-}" ;;
    app-clear-logs)        cmd_app_clear_logs "${2:-}" ;;
    app-restart-service)   cmd_app_restart_service "${2:-}" ;;
    app-clear-data)        cmd_app_clear_data "${2:-}" ;;
    sync)                  cmd_sync ;;
    disable)               cmd_disable ;;
    lan-ip)                cmd_lan_ip ;;
    bootstrap-json)        cmd_bootstrap_json ;;
    status-json)           cmd_status_json ;;
    catalog-json)          cmd_catalog_json ;;
    sources-json)          cmd_sources_json ;;
    source-add)            cmd_source_add "${2:-}" ;;
    source-toggle)         cmd_source_toggle "${2:-}" ;;
    source-remove)         cmd_source_remove "${2:-}" ;;
    sync-sources)          cmd_sync_sources "${2:-}" ;;
    app-install|install)   cmd_app_install "${2:-}" ;;
    app-set-permission)    cmd_app_set_permission "${2:-}" ;;
    app-rollback)          cmd_app_rollback "${2:-}" ;;
    app-remove|remove)     cmd_app_remove "${2:-}" "${3:-}" ;;
    install-archive)       cmd_install_archive "${2:-}" "${3:-}" "${4:-false}" ;;
    bridge-dispatch)       cmd_bridge_dispatch "${2:-}" "${3:-}" ;;
    pair-stage-source)     cmd_pair_stage_source "${2:-}" "${3:-unknown}" "${4:-}" ;;
    pair-stage-pkg)        cmd_pair_stage_pkg "${2:-}" "${3:-upload.tpkg.tar.gz}" "${4:-unknown}" "${5:-}" ;;
    pair-confirm)          cmd_pair_confirm "${2:-}" ;;
    prepare-self-update)   cmd_prepare_self_update "${2:-}" ;;
    commit-self-update)    cmd_commit_self_update "${2:-}" "${3:-manual}" ;;
    prepare-self-rollback) cmd_prepare_self_rollback ;;
    rollback-self-update)  cmd_rollback_self_update ;;
    popup)                 cmd_popup "${2:-}" "${3:-}" ;;
    reload-ui)             cmd_reload_ui ;;
    check-park)            cmd_check_park ;;
    list|status)           cmd_list ;;
    uninstall-all)         cmd_uninstall_all ;;
    *)
        echo "Usage: bash $0 {enable [--force]|boot-enable|disable|sync|list|status-json|autostart-json|jobs-json|catalog-json|sources-json|sync-sources|install-archive <tpkg>|reload-ui|uninstall-all}"
        exit 1
        ;;
esac
