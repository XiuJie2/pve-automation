#!/usr/bin/env bash
#
# Proxmox VE Backup Job Sync
#
# 與 create-pve-backup-jobs.sh 使用相同規則，
# 在 VM/CT 遷移或 Tag 變更後，同步既有 AUTO- Backup Job。
#
# Daily  : 0N + Online
# Weekly : 0N + Beta
# Exclude: NO-Backup
#
# Conflict:
#   0N + Online + Beta = ABORT
#
# Default: DRY-RUN
# Apply  : --apply
#

set -Eeuo pipefail

# ============================================================
# Configuration（須與 create-pve-backup-jobs.sh 保持一致）
# ============================================================

DAILY_TAG_1="0N"
DAILY_TAG_2="Online"

WEEKLY_TAG_1="0N"
WEEKLY_TAG_2="Beta"

EXCLUDED_TAG="NO-Backup"

DAILY_START="00:00"
WEEKLY_DAY="sat"
WEEKLY_START="08:00"

NODE_INTERVAL=30

BACKUP_MODE="snapshot"
BACKUP_COMPRESS="zstd"

JOB_PREFIX="AUTO"

DAILY_COMMENT="EveryDay - Managed by PVE Backup Automation"
WEEKLY_COMMENT="EveryWeek - Managed by PVE Backup Automation"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BACKUP_DIR="${SCRIPT_DIR}/config-backup"
LOCK_FILE="/run/lock/pve-backup-automation.lock"

STORAGE=""
APPLY=false

# ============================================================
# Logging
# ============================================================

log()   { echo "[INFO] $*"; }
warn()  { echo "[WARN] $*" >&2; }
error() { echo "[ERROR] $*" >&2; }
die()   { error "$*"; exit 1; }

trap 'error "Script failed at line ${LINENO}. Sync aborted."' ERR

# ============================================================
# Usage
# ============================================================

usage() {
    cat <<EOF
Usage:
  $0 --storage <storage-id>
  $0 --storage <storage-id> --apply

Options:
  --storage <id>   PVE backup storage ID
  --apply          Actually update / create / disable jobs
  -h, --help       Show this help

Default mode:
  DRY-RUN (preview only)

Example:
  $0 --storage backup
  $0 --storage backup --apply
EOF
}

# ============================================================
# Parse arguments
# ============================================================

while [[ $# -gt 0 ]]; do
    case "$1" in
        --storage)
            [[ $# -ge 2 ]] || die "Missing value for --storage"
            STORAGE="$2"
            shift 2
            ;;
        --apply)
            APPLY=true
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            die "Unknown argument: $1"
            ;;
    esac
done

[[ -n "$STORAGE" ]] || {
    usage
    die "Please specify --storage"
}

# ============================================================
# Dependency check & lock
# ============================================================

for cmd in pvesh pvesm jq sort paste date cp mkdir flock; do
    command -v "$cmd" >/dev/null 2>&1 ||
        die "Required command not found: $cmd"
done

exec 9>"$LOCK_FILE"
flock -n 9 || die "Another backup automation script is running."

# ============================================================
# Get cluster data
# ============================================================

log "Retrieving PVE cluster resources..."

RESOURCES_JSON="$(pvesh get /cluster/resources --type vm --output-format json)"
NODES_JSON="$(pvesh get /nodes --output-format json)"
EXISTING_JOBS_JSON="$(pvesh get /cluster/backup --output-format json)"

echo "$RESOURCES_JSON"     | jq empty
echo "$NODES_JSON"         | jq empty
echo "$EXISTING_JOBS_JSON" | jq empty

# ============================================================
# Tag conflict validation
# ============================================================

validate_tag_conflicts() {
    log "Checking VM/CT tag conflicts..."

    local conflicts
    conflicts="$(
        jq -r \
            --arg tag0 "$DAILY_TAG_1" \
            --arg online "$DAILY_TAG_2" \
            --arg beta "$WEEKLY_TAG_2" \
            --arg excluded "$EXCLUDED_TAG" '
            .[]
            | select(.type == "qemu" or .type == "lxc")
            | (.tags // "" | split(";") | map(gsub("^\\s+|\\s+$"; ""))) as $tags
            | select(($tags | index($excluded)) == null)
            | select(
                ($tags | index($tag0)) != null
                and ($tags | index($online)) != null
                and ($tags | index($beta)) != null
            )
            | "VMID=\(.vmid) NODE=\(.node) TYPE=\(.type) TAGS=\(.tags)"
            ' <<< "$RESOURCES_JSON"
    )"

    if [[ -n "$conflicts" ]]; then
        echo
        echo "================================================="
        echo "[ERROR] Backup Tag Conflict Detected!"
        echo "================================================="
        echo "$conflicts"
        echo
        echo "A VM/CT cannot have both Online and Beta tags"
        echo "when it is managed by this backup automation."
        echo
        echo "Please adjust the tags to one of the following:"
        echo
        echo "  Daily  : 0N;Online"
        echo "  Weekly : 0N;Beta"
        echo
        echo "If the VM/CT should not be backed up:"
        echo "  Add the NO-Backup tag."
        echo
        echo "[ABORT] No backup jobs have been changed."
        echo "================================================="
        exit 1
    fi

    log "Tag conflict validation passed."
}

validate_tag_conflicts

# ============================================================
# Validate storage
# ============================================================

log "Checking storage: ${STORAGE}"
pvesm status --storage "$STORAGE" >/dev/null 2>&1 ||
    die "Storage '${STORAGE}' does not exist or is unavailable."
log "Storage validation passed."

# ============================================================
# Node list (same order as create script)
# ============================================================

mapfile -t NODES < <(jq -r '.[].node' <<< "$NODES_JSON" | sort -u)
NODE_COUNT="${#NODES[@]}"
[[ "$NODE_COUNT" -gt 0 ]] || die "No PVE nodes found."

# ============================================================
# Time calculation
# ============================================================

time_to_minutes() {
    local value="$1" hour minute
    IFS=: read -r hour minute <<< "$value"
    [[ "$hour"   =~ ^[0-9]{2}$ ]] || die "Invalid time format: $value"
    [[ "$minute" =~ ^[0-9]{2}$ ]] || die "Invalid time format: $value"
    (( 10#$hour <= 23 && 10#$minute <= 59 )) || die "Invalid time value: $value"
    echo $((10#$hour * 60 + 10#$minute))
}

minutes_to_time() {
    printf "%02d:%02d" $(($1 / 60)) $(($1 % 60))
}

DAILY_START_MINUTES="$(time_to_minutes "$DAILY_START")"
WEEKLY_START_MINUTES="$(time_to_minutes "$WEEKLY_START")"

# ============================================================
# Helpers
# ============================================================

get_vmids() {
    local node="$1" tag1="$2" tag2="$3"

    jq -r \
        --arg node "$node" \
        --arg tag1 "$tag1" \
        --arg tag2 "$tag2" \
        --arg excluded "$EXCLUDED_TAG" '
        .[]
        | select(.node == $node)
        | select(.type == "qemu" or .type == "lxc")
        | (.tags // "" | split(";") | map(gsub("^\\s+|\\s+$"; ""))) as $tags
        | select(($tags | index($excluded)) == null)
        | select(($tags | index($tag1)) != null)
        | select(($tags | index($tag2)) != null)
        | .vmid
        ' <<< "$RESOURCES_JSON" |
        sort -n |
        paste -sd ',' -
}

normalize_vmids() {
    tr ',' '\n' <<< "$1" | sed '/^[[:space:]]*$/d' | sort -n -u | paste -sd ',' -
}

# 取得既有 Job 的欄位，Job 不存在時回傳空字串
job_field() {
    local job_id="$1" field="$2"
    jq -r --arg id "$job_id" --arg f "$field" '
        (.[] | select(.id == $id) | .[$f]) // empty | tostring
        ' <<< "$EXISTING_JOBS_JSON"
}

job_exists() {
    jq -e --arg id "$1" 'any(.[]; .id == $id)' <<< "$EXISTING_JOBS_JSON" >/dev/null
}

CONFIG_BACKED_UP=false

backup_config() {
    [[ "$CONFIG_BACKED_UP" == true ]] && return 0

    local timestamp
    timestamp="$(date +%Y%m%d-%H%M%S)"
    mkdir -p "$BACKUP_DIR"

    if [[ -f /etc/pve/jobs.cfg ]]; then
        cp -a /etc/pve/jobs.cfg "${BACKUP_DIR}/jobs.cfg.${timestamp}"
        log "Configuration backup saved: ${BACKUP_DIR}/jobs.cfg.${timestamp}"
    else
        warn "/etc/pve/jobs.cfg not found. Skipping config backup."
    fi

    CONFIG_BACKED_UP=true
}

run_pvesh() {
    if [[ "$APPLY" == true ]]; then
        backup_config
        pvesh "$@"
    else
        echo "[DRY-RUN] pvesh $*"
    fi
}

CREATED=0
UPDATED=0
DISABLED=0
UNCHANGED=0

# ============================================================
# Sync one job
# ============================================================

sync_job() {
    local job_id="$1" node="$2" schedule="$3" vmids="$4" comment="$5"

    # ---------- Job 不存在 ----------
    if ! job_exists "$job_id"; then
        if [[ -z "$vmids" ]]; then
            return 0
        fi

        echo
        echo "[CREATE] $job_id"
        echo "  Node     : $node"
        echo "  Schedule : $schedule"
        echo "  Storage  : $STORAGE"
        echo "  VMIDs    : $vmids"

        run_pvesh create /cluster/backup \
            --id "$job_id" \
            --node "$node" \
            --storage "$STORAGE" \
            --mode "$BACKUP_MODE" \
            --compress "$BACKUP_COMPRESS" \
            --schedule "$schedule" \
            --vmid "$vmids" \
            --comment "$comment" \
            --enabled 1

        CREATED=$((CREATED + 1))
        return 0
    fi

    # ---------- Job 已存在 ----------
    local cur_vmids cur_node cur_schedule cur_storage cur_comment cur_enabled
    cur_vmids="$(normalize_vmids "$(job_field "$job_id" vmid)")"
    cur_node="$(job_field "$job_id" node)"
    cur_schedule="$(job_field "$job_id" schedule)"
    cur_storage="$(job_field "$job_id" storage)"
    cur_comment="$(job_field "$job_id" comment)"
    cur_enabled="$(job_field "$job_id" enabled)"
    cur_enabled="${cur_enabled:-1}"

    # 該 Node 已沒有符合的 VM/CT：停用（不刪除，保留設定）
    if [[ -z "$vmids" ]]; then
        if [[ "$cur_enabled" != "0" ]]; then
            echo
            echo "[DISABLE] $job_id  (no matching VM/CT on $node, old VMIDs: ${cur_vmids:-None})"
            run_pvesh set "/cluster/backup/${job_id}" --enabled 0
            DISABLED=$((DISABLED + 1))
        else
            UNCHANGED=$((UNCHANGED + 1))
        fi
        return 0
    fi

    local -a args=()
    local -a changes=()

    if [[ "$cur_vmids" != "$vmids" ]]; then
        args+=(--vmid "$vmids")
        changes+=("VMIDs    : ${cur_vmids:-None} -> $vmids")
    fi
    if [[ "$cur_node" != "$node" ]]; then
        args+=(--node "$node")
        changes+=("Node     : ${cur_node:-None} -> $node")
    fi
    if [[ "$cur_schedule" != "$schedule" ]]; then
        args+=(--schedule "$schedule")
        changes+=("Schedule : ${cur_schedule:-None} -> $schedule")
    fi
    if [[ "$cur_storage" != "$STORAGE" ]]; then
        args+=(--storage "$STORAGE")
        changes+=("Storage  : ${cur_storage:-None} -> $STORAGE")
    fi
    if [[ "$cur_comment" != "$comment" ]]; then
        args+=(--comment "$comment")
        changes+=("Comment  : ${cur_comment:-None} -> $comment")
    fi
    if [[ "$cur_enabled" == "0" ]]; then
        args+=(--enabled 1)
        changes+=("Enabled  : 0 -> 1")
    fi

    if [[ ${#args[@]} -eq 0 ]]; then
        UNCHANGED=$((UNCHANGED + 1))
        return 0
    fi

    echo
    echo "[UPDATE] $job_id"
    printf '  %s\n' "${changes[@]}"

    run_pvesh set "/cluster/backup/${job_id}" "${args[@]}"
    UPDATED=$((UPDATED + 1))
}

# ============================================================
# Display configuration
# ============================================================

echo
echo "================================================="
echo " PVE Backup Job Sync"
echo "================================================="
echo "Storage       : $STORAGE"
echo "Nodes         : $NODE_COUNT"
echo "Daily Start   : $DAILY_START"
echo "Weekly        : $WEEKLY_DAY $WEEKLY_START"
echo "Node Interval : ${NODE_INTERVAL} minutes"
echo "Excluded Tag  : $EXCLUDED_TAG"
echo "Mode          : $([[ "$APPLY" == true ]] && echo APPLY || echo DRY-RUN)"
echo "================================================="

# ============================================================
# Sync jobs per node
# ============================================================

declare -A EXPECTED_IDS=()

for index in "${!NODES[@]}"; do
    node="${NODES[$index]}"
    offset=$((index * NODE_INTERVAL))

    daily_schedule="$(minutes_to_time $(((DAILY_START_MINUTES + offset) % 1440)))"
    weekly_schedule="${WEEKLY_DAY} $(minutes_to_time $(((WEEKLY_START_MINUTES + offset) % 1440)))"

    daily_job_id="${JOB_PREFIX}-${node}-DAILY"
    weekly_job_id="${JOB_PREFIX}-${node}-WEEKLY"
    EXPECTED_IDS["$daily_job_id"]=1
    EXPECTED_IDS["$weekly_job_id"]=1

    daily_vmids="$(get_vmids "$node" "$DAILY_TAG_1" "$DAILY_TAG_2")"
    weekly_vmids="$(get_vmids "$node" "$WEEKLY_TAG_1" "$WEEKLY_TAG_2")"

    echo
    echo "-------------------------------------------------"
    echo "Node: $node"
    echo "  Daily  ($daily_schedule) : ${daily_vmids:-None}"
    echo "  Weekly ($weekly_schedule) : ${weekly_vmids:-None}"

    sync_job "$daily_job_id"  "$node" "$daily_schedule"  "$daily_vmids"  "$DAILY_COMMENT"
    sync_job "$weekly_job_id" "$node" "$weekly_schedule" "$weekly_vmids" "$WEEKLY_COMMENT"
done

# ============================================================
# Orphan AUTO- jobs (node 已移出叢集)：停用，不刪除
# ============================================================

while IFS=$'\t' read -r job_id enabled; do
    [[ -z "$job_id" ]] && continue
    [[ -n "${EXPECTED_IDS[$job_id]+x}" ]] && continue

    if [[ "$enabled" != "0" ]]; then
        echo
        warn "Orphan job (node not in cluster): $job_id"
        echo "[DISABLE] $job_id"
        run_pvesh set "/cluster/backup/${job_id}" --enabled 0
        DISABLED=$((DISABLED + 1))
    fi
done < <(
    jq -r --arg p "${JOB_PREFIX}-" '
        .[] | select(.id | startswith($p)) | [.id, (.enabled // 1 | tostring)] | @tsv
        ' <<< "$EXISTING_JOBS_JSON"
)

# ============================================================
# Summary
# ============================================================

echo
echo "================================================="
echo " Backup Job Sync Summary"
echo "================================================="
echo "Mode      : $([[ "$APPLY" == true ]] && echo APPLY || echo DRY-RUN)"
echo "Created   : $CREATED"
echo "Updated   : $UPDATED"
echo "Disabled  : $DISABLED"
echo "Unchanged : $UNCHANGED"

if [[ "$APPLY" != true ]] && (( CREATED + UPDATED + DISABLED > 0 )); then
    echo
    echo "To apply changes, run:"
    echo "$0 --storage $STORAGE --apply"
fi
echo "================================================="
