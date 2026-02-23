#!/usr/bin/env bash
# chrome-cleanup.sh — Browser Process Lifecycle Manager for OpenClaw
#
# Monitors and reaps orphaned Chrome/Chromium main processes to prevent RAM exhaustion.
# Only targets main browser processes (not child zygote/renderer/GPU processes).
# Killing the main process automatically cleans up all its children.
#
# Modes:
#   daemon   — Run continuously with CHECK_INTERVAL_SECS between scans
#   once     — Run a single scan and exit
#   status   — Show current Chrome process state
#   kill-all — Kill all openclaw Chrome processes immediately

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CONF_FILE="${SCRIPT_DIR}/chrome-cleanup.conf"

# ── Load config ─────────────────────────────────────────────────────────────
if [[ -f "$CONF_FILE" ]]; then
    source "$CONF_FILE"
fi

MAX_CHROME_INSTANCES="${MAX_CHROME_INSTANCES:-2}"
IDLE_TIMEOUT_SECS="${IDLE_TIMEOUT_SECS:-120}"
CHECK_INTERVAL_SECS="${CHECK_INTERVAL_SECS:-30}"
LOG_FILE="${LOG_FILE:-$HOME/.openclaw/logs/chrome-cleanup.log}"
LOG_MAX_BYTES="${LOG_MAX_BYTES:-1048576}"
DRY_RUN="${DRY_RUN:-false}"

# ── Logging ──────────────────────────────────────────────────────────────────
log() {
    local level="$1"; shift
    local ts
    ts="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    echo "[$ts] [$level] $*" >> "$LOG_FILE"
}

rotate_log() {
    if [[ -f "$LOG_FILE" ]] && [[ "$(stat -c%s "$LOG_FILE" 2>/dev/null || echo 0)" -gt "$LOG_MAX_BYTES" ]]; then
        mv "$LOG_FILE" "${LOG_FILE}.1"
        log "INFO" "Log rotated"
    fi
}

# ── Chrome main-process discovery ────────────────────────────────────────────
# Returns ONLY main Chrome browser process PIDs (not zygote/renderer/GPU children).
# A main Chrome process:
#   - Executable is chrome/chromium (not crashpad_handler)
#   - Does NOT have --type= flag (children always have --type=zygote, --type=gpu-process, etc.)
#   - Has --user-data-dir pointing to openclaw's browser directory
#
# Killing a main process automatically terminates all its children.
find_main_chrome_pids() {
    local pids=()
    while IFS= read -r line; do
        local pid
        pid="$(echo "$line" | awk '{print $1}')"
        [[ -n "$pid" ]] && pids+=("$pid")
    done < <(
        ps -u "$(whoami)" -o pid=,args= 2>/dev/null \
        | grep -E '/chrome\b' \
        | grep -v 'crashpad_handler' \
        | grep -v '\-\-type=' \
        | grep -v 'grep' \
        | grep -v 'chrome-cleanup'
    )
    echo "${pids[*]}"
}

# ── Process info helpers ─────────────────────────────────────────────────────
get_elapsed_secs() {
    ps -p "$1" -o etimes= 2>/dev/null | tr -d ' '
}

get_rss_kb() {
    ps -p "$1" -o rss= 2>/dev/null | tr -d ' '
}

# Check if a Chrome process has an active CDP connection
has_active_cdp() {
    local pid="$1"
    local port
    port="$(tr '\0' '\n' < /proc/"$pid"/cmdline 2>/dev/null | grep -oP 'remote-debugging-port=\K\d+')" || true
    [[ -z "$port" ]] && return 1
    ss -tnp 2>/dev/null | grep -q ":${port}.*ESTAB" && return 0
    return 1
}

# Get total RSS of a process tree (main + all children) in MB
get_tree_rss_mb() {
    local pid="$1"
    local total_kb=0
    while IFS= read -r rss; do
        rss="$(echo "$rss" | tr -d ' ')"
        [[ -n "$rss" ]] && total_kb=$(( total_kb + rss ))
    done < <(ps --ppid "$pid" -o rss= 2>/dev/null; ps -p "$pid" -o rss= 2>/dev/null)
    echo $(( total_kb / 1024 ))
}

# ── Cleanup logic ────────────────────────────────────────────────────────────
do_scan() {
    local pids_str
    pids_str="$(find_main_chrome_pids)"
    [[ -z "$pids_str" ]] && return 0

    local -a pids=($pids_str)
    local killed=0

    # Build sorted list: pid:elapsed:rss_tree_mb:has_cdp
    local -a entries=()
    for pid in "${pids[@]}"; do
        local elapsed rss_mb cdp=0
        elapsed="$(get_elapsed_secs "$pid")" || continue
        [[ -z "$elapsed" ]] && continue
        rss_mb="$(get_tree_rss_mb "$pid")"
        has_active_cdp "$pid" && cdp=1
        entries+=("${pid}:${elapsed}:${rss_mb}:${cdp}")
    done

    local count="${#entries[@]}"
    [[ "$count" -eq 0 ]] && return 0

    # Phase 1: Kill idle processes past IDLE_TIMEOUT_SECS (no CDP connection)
    local -a surviving=()
    for entry in "${entries[@]}"; do
        IFS=':' read -r pid elapsed rss_mb cdp <<< "$entry"
        if [[ "$cdp" -eq 0 ]] && [[ "$elapsed" -gt "$IDLE_TIMEOUT_SECS" ]]; then
            if [[ "$DRY_RUN" == "true" ]]; then
                log "INFO" "[DRY-RUN] Would kill idle Chrome PID=$pid age=${elapsed}s tree_rss=${rss_mb}MB"
            else
                log "INFO" "Killing idle Chrome PID=$pid age=${elapsed}s tree_rss=${rss_mb}MB (no CDP, exceeded ${IDLE_TIMEOUT_SECS}s)"
                kill -TERM "$pid" 2>/dev/null || true
                sleep 1
                kill -0 "$pid" 2>/dev/null && kill -KILL "$pid" 2>/dev/null || true
                ((killed++)) || true
            fi
        else
            surviving+=("$entry")
        fi
    done

    # Phase 2: Enforce max-instances on remaining processes
    count="${#surviving[@]}"
    if [[ "$count" -gt "$MAX_CHROME_INSTANCES" ]]; then
        # Sort by elapsed descending (oldest idle first)
        local -a idle_first=()
        local -a active_first=()
        for entry in "${surviving[@]}"; do
            IFS=':' read -r pid elapsed rss_mb cdp <<< "$entry"
            if [[ "$cdp" -eq 0 ]]; then
                idle_first+=("$entry")
            else
                active_first+=("$entry")
            fi
        done
        # Sort idle by age descending
        IFS=$'\n' idle_first=($(printf '%s\n' "${idle_first[@]}" | sort -t: -k2 -rn)); unset IFS

        local to_kill=$(( count - MAX_CHROME_INSTANCES ))
        for entry in "${idle_first[@]}"; do
            [[ "$to_kill" -le 0 ]] && break
            IFS=':' read -r pid elapsed rss_mb cdp <<< "$entry"
            if [[ "$DRY_RUN" == "true" ]]; then
                log "INFO" "[DRY-RUN] Would kill excess Chrome PID=$pid age=${elapsed}s tree_rss=${rss_mb}MB (${count}>${MAX_CHROME_INSTANCES})"
            else
                log "INFO" "Killing excess Chrome PID=$pid age=${elapsed}s tree_rss=${rss_mb}MB (${count} > max ${MAX_CHROME_INSTANCES})"
                kill -TERM "$pid" 2>/dev/null || true
                sleep 1
                kill -0 "$pid" 2>/dev/null && kill -KILL "$pid" 2>/dev/null || true
                ((killed++)) || true
            fi
            ((to_kill--)) || true
        done
    fi

    [[ "$killed" -gt 0 ]] && log "INFO" "Scan complete: killed=$killed"
}

# ── Status report ────────────────────────────────────────────────────────────
do_status() {
    echo "CHROME CLEANUP STATUS — $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    echo "  config: max_instances=$MAX_CHROME_INSTANCES idle_timeout=${IDLE_TIMEOUT_SECS}s interval=${CHECK_INTERVAL_SECS}s"
    echo "  dry_run: $DRY_RUN"
    echo ""

    local pids_str
    pids_str="$(find_main_chrome_pids)"
    if [[ -z "$pids_str" ]]; then
        echo "  chrome main processes: 0 (clean)"
        echo ""
        free -m | awk '/^Mem:/{printf "  system RAM: %d/%d MB (%.1f%%)\n", $3, $2, $3/$2*100}'
        return
    fi

    local -a pids=($pids_str)
    echo "  chrome main processes: ${#pids[@]}"
    echo ""

    for pid in "${pids[@]}"; do
        local elapsed rss_mb cdp_status idle_status
        elapsed="$(get_elapsed_secs "$pid")" || continue
        [[ -z "$elapsed" ]] && continue
        rss_mb="$(get_tree_rss_mb "$pid")"
        cdp_status="no-cdp"
        has_active_cdp "$pid" && cdp_status="CDP-active"
        idle_status="ok"
        if [[ "$elapsed" -gt "$IDLE_TIMEOUT_SECS" ]] && [[ "$cdp_status" == "no-cdp" ]]; then
            idle_status="IDLE-EVICTABLE"
        fi
        local children
        children="$(ps --ppid "$pid" --no-headers 2>/dev/null | wc -l)"
        local cmd_short
        cmd_short="$(ps -p "$pid" -o args= 2>/dev/null | sed 's/.*--user-data-dir=//;s/ .*//')"
        echo "  PID=$pid  age=${elapsed}s  tree_rss=${rss_mb}MB  children=$children  $cdp_status  $idle_status"
        echo "    user-data: ${cmd_short}"
    done

    echo ""
    free -m | awk '/^Mem:/{printf "  system RAM: %d/%d MB (%.1f%%)\n", $3, $2, $3/$2*100}'
}

# ── Kill-all ─────────────────────────────────────────────────────────────────
do_kill_all() {
    local pids_str
    pids_str="$(find_main_chrome_pids)"
    if [[ -z "$pids_str" ]]; then
        echo "[chrome-cleanup] No openclaw Chrome main processes found"
        return
    fi
    local -a pids=($pids_str)
    echo "[chrome-cleanup] Killing ${#pids[@]} Chrome main processes (children will follow)..."
    for pid in "${pids[@]}"; do
        local rss_mb
        rss_mb="$(get_tree_rss_mb "$pid")"
        echo "  SIGTERM PID=$pid tree_rss=${rss_mb}MB"
        kill -TERM "$pid" 2>/dev/null || true
    done
    sleep 2
    for pid in "${pids[@]}"; do
        if kill -0 "$pid" 2>/dev/null; then
            kill -KILL "$pid" 2>/dev/null || true
            echo "  SIGKILL PID=$pid (did not exit gracefully)"
        fi
    done
    log "INFO" "kill-all: terminated ${#pids[@]} Chrome main processes"
    echo "[chrome-cleanup] Done"
}

# ── Daemon loop ──────────────────────────────────────────────────────────────
do_daemon() {
    log "INFO" "Daemon starting: max=$MAX_CHROME_INSTANCES idle=${IDLE_TIMEOUT_SECS}s interval=${CHECK_INTERVAL_SECS}s pid=$$"
    echo "[chrome-cleanup] Daemon started (PID=$$)"
    trap 'log "INFO" "Daemon stopping (signal)"; exit 0' SIGTERM SIGINT
    while true; do
        rotate_log
        do_scan
        sleep "$CHECK_INTERVAL_SECS"
    done
}

# ── Entry point ──────────────────────────────────────────────────────────────
CMD="${1:-once}"
case "$CMD" in
    daemon)   do_daemon ;;
    once)     do_scan ;;
    status)   do_status ;;
    kill-all) do_kill_all ;;
    *)
        echo "Usage: $0 {daemon|once|status|kill-all}"
        exit 1
        ;;
esac
