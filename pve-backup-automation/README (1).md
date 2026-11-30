# PVE Backup Automation

依照 VM/CT 的 **Tag** 自動建立與同步 Proxmox VE 叢集的 Backup Jobs。

| 腳本 | 用途 | 時機 |
| --- | --- | --- |
| `create-pve-backup-jobs.sh` | 初次建立每個 Node 的 Daily / Weekly Backup Job | 第一次部署、新增 Node 後 |
| `update-backup-jobs.sh` | 同步既有 Job 的 VMID、Node、排程等設定 | VM/CT 遷移、Tag 變更、Node 增減後（可排入 cron） |

兩支腳本使用**相同的 Tag 規則、Job ID 與排程計算方式**，修改設定時請兩邊一起改。

---

## 目錄

- [備份規則](#備份規則)
- [Job 命名與排程](#job-命名與排程)
- [需求](#需求)
- [安裝](#安裝)
- [create-pve-backup-jobs.sh](#create-pve-backup-jobssh)
- [update-backup-jobs.sh](#update-backup-jobssh)
- [自動同步（cron）](#自動同步cron)
- [驗證](#驗證)
- [設定參數](#設定參數)
- [還原設定](#還原設定)
- [注意事項](#注意事項)

---

## 備份規則

| Tag 條件 | 備份類型 | 說明 |
| --- | --- | --- |
| `0N` + `Online` | Daily | 每日備份 |
| `0N` + `Beta` | Weekly | 每週備份 |
| `0N` + `Online` + `Beta` | **衝突** | 腳本中止，不做任何變更 |
| 包含 `NO-Backup` | 排除 | 不加入任何 Job，也不觸發衝突檢查 |
| 沒有上述 Tag | 不處理 | 不會被備份 |

- `NO-Backup` 優先級最高。
- Tag 以 `;` 分隔，前後空白會自動去除。
- 適用 QEMU VM 與 LXC Container。

Tag 設定範例：

```bash
# Daily
qm set 101 --tags "0N;Online"

# Weekly
pct set 201 --tags "0N;Beta"

# 不備份
qm set 301 --tags "NO-Backup"
```

---

## Job 命名與排程

每個 Node 會有 2 個 Job：

| Job ID | 類型 | Comment |
| --- | --- | --- |
| `AUTO-<node>-DAILY` | Daily | `EveryDay - Managed by PVE Backup Automation` |
| `AUTO-<node>-WEEKLY` | Weekly | `EveryWeek - Managed by PVE Backup Automation` |

排程依 Node 名稱排序後，每個 Node 錯開 30 分鐘：

| Node（排序後） | Daily | Weekly |
| --- | --- | --- |
| 第 1 個（例：`pve180`） | `00:00` | `sat 08:00` |
| 第 2 個（例：`pve181`） | `00:30` | `sat 08:30` |
| 第 3 個 | `01:00` | `sat 09:00` |

> 錯開只是錯開「開始時間」，不保證前一個 Node 備份完成後下一個才開始。

---

## 需求

- Proxmox VE 叢集，以 `root` 在任一 Node 上執行
- `jq`
- 已存在的 Backup Storage（例如 `backup`、PBS）

```bash
apt update
apt install -y jq
```

---

## 安裝

```bash
mkdir -p /root/pve-backup-automation
cd /root/pve-backup-automation

# 放入兩支腳本後
chmod +x create-pve-backup-jobs.sh update-backup-jobs.sh
```

目錄結構：

```
pve-backup-automation/
├── README.md
├── create-pve-backup-jobs.sh
├── update-backup-jobs.sh
└── config-backup/            # 執行 --apply 時自動產生
    └── jobs.cfg.YYYYmmdd-HHMMSS
```

---

## create-pve-backup-jobs.sh

初次建立 Backup Job。

```bash
# Dry-run（預設，只預覽）
./create-pve-backup-jobs.sh --storage backup

# 正式建立
./create-pve-backup-jobs.sh --storage backup --apply
```

| 參數 | 說明 |
| --- | --- |
| `--storage <id>` | **必填**，備份目的 Storage ID |
| `--apply` | 實際建立 Job；未加則為 Dry-run |
| `-h`, `--help` | 顯示說明 |

執行流程：

1. 讀取叢集 VM/CT、Node、既有 Backup Job
2. **Tag 衝突檢查**（有衝突即中止）
3. 檢查 Storage 是否存在
4. 計算每個 Node 的 Daily / Weekly VMID 清單與排程
5. `--apply` 時先備份 `/etc/pve/jobs.cfg`，再建立 Job

行為：

- 已存在的 `AUTO-` Job **會跳過，不會覆蓋**
- 某 Node 沒有符合的 VM/CT 時，不建立該 Job

---

## update-backup-jobs.sh

同步既有的 `AUTO-` Job。VM/CT 在 Node 之間遷移、Tag 變更、Node 增減後執行。

```bash
# Dry-run（預設，只預覽）
./update-backup-jobs.sh --storage backup

# 正式套用
./update-backup-jobs.sh --storage backup --apply
```

參數與 `create-pve-backup-jobs.sh` 相同。

同步行為：

| 情況 | 動作 |
| --- | --- |
| Job 不存在，且 Node 上有符合的 VM/CT | **CREATE** 建立 Job |
| Job 存在，VMID / Node / 排程 / Storage / Comment 有差異 | **UPDATE** 只更新有差異的欄位 |
| Job 存在但已停用，Node 上又有符合的 VM/CT | **UPDATE** 重新啟用 |
| Job 存在，但 Node 上已沒有符合的 VM/CT | **DISABLE** 停用（不刪除） |
| `AUTO-` Job 所屬 Node 已不在叢集 | **DISABLE** 停用並顯示 WARN |
| 設定完全一致 | 不動作 |

其他：

- 只處理 ID 以 `AUTO-` 開頭的 Job，**手動建立的 Job 不受影響**
- 不會刪除任何 Job，需要刪除請手動處理
- `--apply` 時，第一次變更前會先備份 `/etc/pve/jobs.cfg`
- 使用 `flock` 鎖定，避免 cron 重疊執行

範例：VM 101 從 `pve180` 遷移到 `pve181`

```
Node: pve180
  Daily  (00:00) : 102
[UPDATE] AUTO-pve180-DAILY
  VMIDs    : 101,102 -> 102

Node: pve181
  Daily  (00:30) : 101
[CREATE] AUTO-pve181-DAILY
  Node     : pve181
  Schedule : 00:30
  VMIDs    : 101
```

---

## 自動同步（cron）

Backup Job 設定是整個叢集共用的（`/etc/pve/jobs.cfg`），**只需要在一台 Node 上排程**。

```bash
crontab -e
```

```cron
# 每 15 分鐘同步一次
*/15 * * * * /root/pve-backup-automation/update-backup-jobs.sh --storage backup --apply >> /var/log/pve-backup-automation.log 2>&1
```

> VM 遷移後、下一次同步前若剛好到備份時間，該次備份可能會漏掉，cron 間隔不宜過長。

---

## 驗證

列出所有自動建立的 Job：

```bash
pvesh get /cluster/backup --output-format json |
jq -r '
.[] |
select(.id | startswith("AUTO-")) |
[.id, .node, .schedule, .storage, .vmid, (.enabled // 1), .comment] | @tsv
' | column -t -s $'\t'
```

找出有備份 Tag 但不在任何 `AUTO-` Job 中的 VM/CT：

```bash
comm -23 \
  <(pvesh get /cluster/resources --type vm --output-format json |
    jq -r '.[] | (.tags // "" | split(";")) as $t
           | select(($t|index("NO-Backup"))==null and ($t|index("0N"))!=null
                    and (($t|index("Online"))!=null or ($t|index("Beta"))!=null))
           | .vmid' | sort -u) \
  <(pvesh get /cluster/backup --output-format json |
    jq -r '.[] | select(.id|startswith("AUTO-")) | select((.enabled // 1) != 0)
           | .vmid | split(",")[]' | sort -u)
```

沒有輸出代表全部都有被備份。

---

## 設定參數

位於兩支腳本開頭的 `Configuration` 區塊，**修改時兩支腳本需保持一致**。

| 變數 | 預設值 | 說明 |
| --- | --- | --- |
| `DAILY_TAG_1` / `DAILY_TAG_2` | `0N` / `Online` | Daily 判斷 Tag |
| `WEEKLY_TAG_1` / `WEEKLY_TAG_2` | `0N` / `Beta` | Weekly 判斷 Tag |
| `EXCLUDED_TAG` | `NO-Backup` | 排除 Tag |
| `DAILY_START` | `00:00` | 第一個 Node 的 Daily 開始時間 |
| `WEEKLY_DAY` | `sat` | Weekly 執行日 |
| `WEEKLY_START` | `08:00` | 第一個 Node 的 Weekly 開始時間 |
| `NODE_INTERVAL` | `30` | 每個 Node 錯開分鐘數 |
| `BACKUP_MODE` | `snapshot` | `snapshot` / `suspend` / `stop` |
| `BACKUP_COMPRESS` | `zstd` | 壓縮方式 |
| `JOB_PREFIX` | `AUTO` | Job ID 前綴 |
| `DAILY_COMMENT` / `WEEKLY_COMMENT` | 見上表 | Job 註解 |

---

## 還原設定

`--apply` 前的設定會備份在 `config-backup/`：

```bash
ls -lt /root/pve-backup-automation/config-backup/

cp /root/pve-backup-automation/config-backup/jobs.cfg.YYYYmmdd-HHMMSS /etc/pve/jobs.cfg
```

---

## 注意事項

1. **衝突檢查會在任何變更前執行**，發現 `0N;Online;Beta` 會直接中止；同時有 `NO-Backup` 則不視為衝突。
2. 排程依 Node 名稱排序計算，**新增或移除 Node 會改變後面 Node 的排程時間**，執行 `update-backup-jobs.sh` 會一併更新。
3. `update-backup-jobs.sh` 只更新 VMID、Node、排程、Storage、Comment、啟用狀態；`mode`、`compress` 等其他設定不會同步，需要的話請手動修改。
4. 建議先在測試環境（例如 `pve180`、`pve181`）執行 Dry-run，確認清單正確後再加上 `--apply`。
