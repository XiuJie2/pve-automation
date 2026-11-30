#!/usr/bin/env bash
#
# update-backup-jobs.sh
#
# 依照 VM/CT 目前所在的節點與 Tag，同步 PVE Cluster 的 Backup Jobs。
# VM 遷移到其他節點後執行本腳本，Job 的 node / vmid 會自動修正。
#
# Tag 規則：
#   Daily : 0N;Online     (0N = 排程時段，例如 01、02 ...)
#   Weekly: 0N;Beta
#   不備份 : NO-Backup
#
# Job 命名：auto-<node>-<daily|weekly>-<slot>
#   只會管理 ID 以 JOB_PREFIX 開頭的 Job，手動建立的 Job 不會被動到。
#
# 用法：
#   ./update-backup-jobs.sh             # 實際套用
#   ./update-backup-jobs.sh --dry-run   # 只顯示將要做的變更
#

set -euo pipefail

########################################
# 設定
########################################
STORAGE="${STORAGE:-pbs}"            # 備份目的 storage ID
MODE="${MODE:-snapshot}"             # snapshot | suspend | stop
JOB_PREFIX="auto"
MANAGED_COMMENT="managed-by=update-backup-jobs.sh"

DAILY_TAG="Online"
WEEKLY_TAG="Beta"
SKIP_TAG="NO-Backup"
SLOT_REGEX='^0[0-9]$'                # 時段 Tag 格式：00 ~ 09

WEEKLY_DAY="sat"                     # Weekly 備份在星期幾執行

# 額外的 vzdump 參數（需要的話再打開）
EXTRA_OPTS=(
    # --prune-backups "keep-daily=7,keep-weekly=4"
    # --mailnotification failure
)

LOCK_FILE="/run/lock/update-backup-jobs.lock"
LOG_FILE="/var/log/update-backup-jobs.log"

DRY_RUN=0

########################################
# 共用函式
########################################
log() {
    local msg="[$(date '+%F %T')] $*"
    echo "$msg"
    echo "$msg" >> "$LOG_FILE" 2>/dev/null || true
}

die() {
    log "[ERROR] $*"
    exit 1
}

run() {
    if (( DRY_RUN )); then
        log "[DRY-RUN] $*"
    else
        log "[EXEC] $*"
        "$@"
    fi
}

# 時段 → PVE calendar event
#   daily  01 -> "01:00"
#   weekly 01 -> "sat 01:00"
slot_schedule() {
    local tier="$1" slot="$2"
    local hour=$((10#$slot))
    case "$tier" in
        daily)  printf '%02d:00' "$hour" ;;
        weekly) printf '%s %02d:00' "$WEEKLY_DAY" "$hour" ;;
        *)      die "未知的 tier: $tier" ;;
    esac
}

# node 名稱轉為合法的 Job ID 字元
sanitize() {
    echo "$1" | tr -c 'A-Za-z0-9_-\n' '-'
}

# "103,101,102" -> "101,102,103"
sort_vmids() {
    tr ',' '\n' <<<"$1" | sed '/^$/d' | sort -n -u | paste -sd, -
}

########################################
# 前置檢查
########################################
preflight() {
    [[ $EUID -eq 0 ]] || die "請以 root 執行。"
    command -v pvesh >/dev/null || die "找不到 pvesh，請在 PVE 節點上執行。"
    command -v jq    >/dev/null || die "找不到 jq，請先 apt install jq。"

    pvesh get /storage/"$STORAGE" --output-format json >/dev/null 2>&1 \
        || die "Storage '$STORAGE' 不存在。"
}

########################################
# 驗證 1：Online 與 Beta 不可同時存在
########################################
validate_tag_conflicts() {
    log "Checking VM/CT tag conflicts..."

    local conflicts
    conflicts=$(
        jq -r --arg d "$DAILY_TAG" --arg w "$WEEKLY_TAG" --arg s "$SKIP_TAG" '
            .[]
            | select(.type == "qemu" or .type == "lxc")
            | (.tags // "" | split(";")) as $tags
            | select(
                ($tags | index($s)) == null
                and ($tags | index($d)) != null
                and ($tags | index($w)) != null
              )
            | "VMID=\(.vmid) NODE=\(.node) TYPE=\(.type) TAGS=\(.tags)"
        ' <<<"$RESOURCES"
    )

    if [[ -n "$conflicts" ]]; then
        echo
        echo "================================================="
        echo "[ERROR] 發現衝突的 Backup Tags！"
        echo "================================================="
        echo "$conflicts"
        echo
        echo "同一台 VM/CT 不允許同時具有 ${DAILY_TAG} 和 ${WEEKLY_TAG}。"
        echo
        echo "請調整成以下其中一種："
        echo "  Daily : 0N;${DAILY_TAG}"
        echo "  Weekly: 0N;${WEEKLY_TAG}"
        echo
        echo "若不需要備份，請使用 ${SKIP_TAG} Tag。"
        echo
        echo "[ABORT] Backup Job 更新程序已停止。"
        exit 1
    fi

    log "Tag validation passed."
}

########################################
# 驗證 2：有 Online/Beta 的必須剛好有一個時段 Tag
########################################
validate_slot_tags() {
    log "Checking slot tags (0N)..."

    local bad
    bad=$(
        jq -r --arg d "$DAILY_TAG" --arg w "$WEEKLY_TAG" --arg s "$SKIP_TAG" \
              --arg re "$SLOT_REGEX" '
            .[]
            | select(.type == "qemu" or .type == "lxc")
            | (.tags // "" | split(";")) as $tags
            | select(($tags | index($s)) == null)
            | select(($tags | index($d)) != null or ($tags | index($w)) != null)
            | ($tags | map(select(test($re))) | length) as $n
            | select($n != 1)
            | "VMID=\(.vmid) NODE=\(.node) TAGS=\(.tags)  (時段 Tag 數量=\($n))"
        ' <<<"$RESOURCES"
    )

    if [[ -n "$bad" ]]; then
        echo
        echo "================================================="
        echo "[ERROR] 時段 Tag 缺少或重複！"
        echo "================================================="
        echo "$bad"
        echo
        echo "每台需要備份的 VM/CT 必須剛好有一個時段 Tag（例如 01）。"
        echo
        echo "[ABORT] Backup Job 更新程序已停止。"
        exit 1
    fi

    log "Slot validation passed."
}

########################################
# 警告：沒有任何備份 Tag 的 VM/CT
########################################
warn_untagged() {
    local untagged
    untagged=$(
        jq -r --arg d "$DAILY_TAG" --arg w "$WEEKLY_TAG" --arg s "$SKIP_TAG" '
            .[]
            | select(.type == "qemu" or .type == "lxc")
            | (.tags // "" | split(";")) as $tags
            | select(
                ($tags | index($s)) == null
                and ($tags | index($d)) == null
                and ($tags | index($w)) == null
              )
            | "VMID=\(.vmid) NODE=\(.node) NAME=\(.name // "-")"
        ' <<<"$RESOURCES"
    )

    if [[ -n "$untagged" ]]; then
        log "[WARN] 以下 VM/CT 沒有任何備份 Tag，不會被備份："
        while IFS= read -r line; do log "  $line"; done <<<"$untagged"
    fi
}

########################################
# 計算應有的 Job（desired state）
########################################
declare -A DESIRED_VMIDS=()   # job_id -> vmid list
declare -A DESIRED_NODE=()    # job_id -> node
declare -A DESIRED_SCHED=()   # job_id -> schedule

build_desired() {
    local node tier slot vmid id

    while read -r node tier slot vmid; do
        [[ -z "${node:-}" ]] && continue
        id="${JOB_PREFIX}-$(sanitize "$node")-${tier}-${slot}"
        DESIRED_VMIDS[$id]+="${vmid},"
        DESIRED_NODE[$id]="$node"
        DESIRED_SCHED[$id]="$(slot_schedule "$tier" "$slot")"
    done < <(
        jq -r --arg d "$DAILY_TAG" --arg w "$WEEKLY_TAG" --arg s "$SKIP_TAG" \
              --arg re "$SLOT_REGEX" '
            .[]
            | select(.type == "qemu" or .type == "lxc")
            | (.tags // "" | split(";")) as $tags
            | select(($tags | index($s)) == null)
            | (if   ($tags | index($d)) != null then "daily"
               elif ($tags | index($w)) != null then "weekly"
               else empty end) as $tier
            | ($tags | map(select(test($re))) | .[0]) as $slot
            | "\(.node) \($tier) \($slot) \(.vmid)"
        ' <<<"$RESOURCES"
    )

    for id in "${!DESIRED_VMIDS[@]}"; do
        DESIRED_VMIDS[$id]="$(sort_vmids "${DESIRED_VMIDS[$id]}")"
    done
}

########################################
# 讀取現有的 managed Job（current state）
########################################
declare -A CURRENT_VMIDS=()
declare -A CURRENT_NODE=()
declare -A CURRENT_SCHED=()
declare -A CURRENT_STORAGE=()

load_current() {
    local id vmids node sched storage

    while IFS=$'\t' read -r id vmids node sched storage; do
        [[ -z "${id:-}" ]] && continue
        CURRENT_VMIDS[$id]="$(sort_vmids "$vmids")"
        CURRENT_NODE[$id]="$node"
        CURRENT_SCHED[$id]="$sched"
        CURRENT_STORAGE[$id]="$storage"
    done < <(
        pvesh get /cluster/backup --output-format json |
        jq -r --arg p "${JOB_PREFIX}-" '
            .[]
            | select(.id | startswith($p))
            | [.id, (.vmid // ""), (.node // ""), (.schedule // ""), (.storage // "")]
            | @tsv
        '
    )
}

########################################
# 套用差異
########################################
apply_changes() {
    local id created=0 updated=0 deleted=0 unchanged=0

    # 新增 / 更新
    for id in $(printf '%s\n' "${!DESIRED_VMIDS[@]}" | sort); do
        local want_vmids="${DESIRED_VMIDS[$id]}"
        local want_node="${DESIRED_NODE[$id]}"
        local want_sched="${DESIRED_SCHED[$id]}"

        if [[ -z "${CURRENT_VMIDS[$id]+x}" ]]; then
            log "[CREATE] $id  node=$want_node  schedule='$want_sched'  vmid=$want_vmids"
            run pvesh create /cluster/backup \
                --id "$id" \
                --schedule "$want_sched" \
                --storage "$STORAGE" \
                --mode "$MODE" \
                --node "$want_node" \
                --vmid "$want_vmids" \
                --enabled 1 \
                --comment "$MANAGED_COMMENT" \
                "${EXTRA_OPTS[@]}"
            created=$((created + 1))
            continue
        fi

        if [[ "${CURRENT_VMIDS[$id]}"   != "$want_vmids" ||
              "${CURRENT_NODE[$id]}"    != "$want_node"  ||
              "${CURRENT_SCHED[$id]}"   != "$want_sched" ||
              "${CURRENT_STORAGE[$id]}" != "$STORAGE" ]]; then
            log "[UPDATE] $id"
            log "         vmid    : ${CURRENT_VMIDS[$id]} -> $want_vmids"
            log "         node    : ${CURRENT_NODE[$id]} -> $want_node"
            log "         schedule: '${CURRENT_SCHED[$id]}' -> '$want_sched'"
            log "         storage : ${CURRENT_STORAGE[$id]} -> $STORAGE"
            run pvesh set /cluster/backup/"$id" \
                --schedule "$want_sched" \
                --storage "$STORAGE" \
                --node "$want_node" \
                --vmid "$want_vmids"
            updated=$((updated + 1))
        else
            unchanged=$((unchanged + 1))
        fi
    done

    # 刪除：已不再需要的 managed Job（例如節點上已沒有該時段的 VM）
    for id in $(printf '%s\n' "${!CURRENT_VMIDS[@]}" | sort); do
        if [[ -z "${DESIRED_VMIDS[$id]+x}" ]]; then
            log "[DELETE] $id  (原 vmid=${CURRENT_VMIDS[$id]}, node=${CURRENT_NODE[$id]})"
            run pvesh delete /cluster/backup/"$id"
            deleted=$((deleted + 1))
        fi
    done

    log "Summary: created=$created updated=$updated deleted=$deleted unchanged=$unchanged"
}

########################################
# main
########################################
main() {
    case "${1:-}" in
        --dry-run) DRY_RUN=1 ;;
        "")        ;;
        -h|--help) sed -n '2,22p' "$0"; exit 0 ;;
        *)         die "未知參數: $1（可用 --dry-run）" ;;
    esac

    # 避免 cron 重疊執行
    exec 9>"$LOCK_FILE"
    flock -n 9 || die "已有另一個 update-backup-jobs.sh 正在執行。"

    preflight

    log "========== Update Backup Jobs (dry-run=$DRY_RUN) =========="

    RESOURCES="$(pvesh get /cluster/resources --type vm --output-format json)"

    validate_tag_conflicts
    validate_slot_tags
    warn_untagged

    build_desired
    load_current
    apply_changes

    log "========== Done =========="
}

main "$@"
