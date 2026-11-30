validate_tag_conflicts() {
    log "Checking VM/CT tag conflicts..."

    local conflicts

    conflicts=$(
        pvesh get /cluster/resources --type vm --output-format json |
        jq -r '
            .[]
            | select(.type == "qemu" or .type == "lxc")
            | (.tags // "" | split(";")) as $tags
            | select(
                ($tags | index("NO-Backup")) == null
                and
                ($tags | index("Online")) != null
                and
                ($tags | index("Beta")) != null
            )
            | "VMID=\(.vmid) NODE=\(.node) TYPE=\(.type) TAGS=\(.tags)"
        '
    )

    if [[ -n "$conflicts" ]]; then
        echo
        echo "================================================="
        echo "[ERROR] 發現衝突的 Backup Tags！"
        echo "================================================="
        echo "$conflicts"
        echo
        echo "同一台 VM/CT 不允許同時具有 Online 和 Beta。"
        echo
        echo "請調整成以下其中一種："
        echo "  Daily : 0N;Online"
        echo "  Weekly: 0N;Beta"
        echo
        echo "若不需要備份，請使用 NO-Backup Tag。"
        echo
        echo "[ABORT] Backup Job 建立程序已停止。"
        exit 1
    fi

    log "Tag validation passed."
}
