#!/usr/bin/env bash
# reinstall-backup.sh — 本機 + 手機 → 外接 btrfs 碟(fat1 → fat2)增量備份
#   2026-12-09 重建草稿;2026-12-12 實碟修正(UUID 比對、LOGDIR 權限、claude/hermes 排除、
#   rsync exit 24、來源補齊、scrub 平行)後第一次成功跑完 data-2026-12-12。
#   正本在 dotfiles backup/reinstall-backup.sh,init.sh config_backup 裝到 ~/.local/bin/。
#   說明與紀錄:~/wiki/personal/homelab/btrfs-usb-backup.md
#
# 流程:找碟(LABEL/UUID) → 掛載 → 確認 parent 兩邊一致 → rsync 到 fat1:data/pc
#       → 唯讀快照 → btrfs send -p | receive 到 fat2 → scrub → 檔案數 + sha256 抽樣
#       → 結果寫進 wiki 頁的「上次成功備份紀錄表」
#
# 用法:
#   reinstall-backup.sh                 # DRY_RUN=1(預設):只印計畫,不動任何東西
#   DRY_RUN=0 reinstall-backup.sh       # 真的執行(會呼叫 sudo)
# 其他參數(環境變數):
#   PARENT=data-2026-12-12         指定 parent;不給就自動找「兩邊都有且 UUID 對得上」的最新快照
#   SKIP_SCRUB=1                   跳過 scrub(預設會跑,兩顆平行約 25 分鐘)
#   SAMPLE=50                      sha256 抽樣檔案數
#   WIKI_PAGE=/nonexistent         不自動寫 wiki 紀錄表(只把紀錄列印在 log)
# log:~/backups/logs/backup-<日期>.d/(send.err、receive.err、scrub、sample.sha256)
#
# 以使用者身分執行,只在 btrfs / 寫入碟時用 sudo(gvfs/MTP 掛載 root 讀不到,wiki 也不該變成 root 擁有)。
# 手機照片(MTP)不在本腳本內:先以一般使用者手動複製到 ~/phone-export,再跑本腳本。

set -euo pipefail

DRY_RUN="${DRY_RUN:-1}"
SKIP_SCRUB="${SKIP_SCRUB:-0}"
SAMPLE="${SAMPLE:-50}"
PARENT="${PARENT:-}"

FAT1_LABEL="fat1"
FAT1_UUID="${FAT1_UUID:-}"                                   # TBD:第一次插碟後填入
FAT2_LABEL="fat2"
FAT2_UUID="${FAT2_UUID:-758d210e-4a8f-473d-a3ea-70afcf6db9b5}" # journal 2026-11-15

WIKI_PAGE="${WIKI_PAGE:-$HOME/wiki/personal/homelab/btrfs-usb-backup.md}"
WIKI_MARKER="<!-- backup-log:"
DATE="$(date +%F)"
PC_DIR="pc"                       # fat1:data/pc —— 固定名稱,增量才小
PC_SEED="pc-2026-11-15"           # 第一次:用 reflink 從這份複製出 data/pc(不佔額外空間)
LOGDIR="$HOME/backups/logs/backup-$DATE.d"   # 使用者擁有(send.err 等由使用者 shell 重導向,不能是 root 目錄)

# ---------- 備份來源:"來源|目的地(相對 data/pc/)" ----------
SOURCES=(
  "$HOME/Games/|games/"
  "$HOME/.config/rpcs3/|config/rpcs3/"
  "$HOME/.config/PCSX2/|config/PCSX2/"
  "$HOME/projects/willyhutw/pawapuro-lab/|pawapuro-lab/"
  "$HOME/.hermes/|hermes/"
  "$HOME/.claude/|claude/"
  "$HOME/.claude.json|claude.json"
  "$HOME/.local/state/syncthing/|syncthing-state/"
  "$HOME/.config/systemd/user/|systemd-user/"
  "$HOME/.config/monitors.xml|monitors.xml"
  "$HOME/finance/|finance/"
  "$HOME/syncthing/sync-personal/|sync-personal/"
  "$HOME/syncthing/sync-obsidian/|sync-obsidian/"   # 2026-12-12 起納入(Obsidian Sync 不續訂,個人 vault 只靠 Syncthing)
  "$HOME/.ssh/|ssh/"
  "$HOME/bin/|bin/"
  "$HOME/cks-notebooklm/|cks-notebooklm/"
  "$HOME/projects/willyhutw/dotfiles/|dotfiles/"
  "$HOME/.bashrc|shell/bashrc"
  "$HOME/.bash_profile|shell/bash_profile"
  "$HOME/.profile|shell/profile"
  "$HOME/.bash_logout|shell/bash_logout"
  "$HOME/.gnupg/|gnupg/"                            # 目前不存在 → 自動略過
)
# 個別來源的額外排除(rsync pattern 以「來源根」為基準,所以要寫 /projects/ 而不是 claude/projects/)
CLAUDE_FILTER=( --exclude='/projects/' --exclude='/file-history/' --exclude='/shell-snapshots/' )
HERMES_FILTER=( --exclude='/logs/' --exclude='/cron/output/' --exclude='/tools/' --exclude='/installs/' )

# 全域排除:cache / node_modules / venv / 模型 / 執行期檔案
EXCLUDES=(
  --exclude='.cache/' --exclude='cache/' --exclude='Cache/' --exclude='*_cache/'
  --exclude='shadercache/' --exclude='shaderlog/' --exclude='GPUCache/'
  --exclude='node_modules/' --exclude='.venv/' --exclude='venv/' --exclude='__pycache__/'
  --exclude='models/' --exclude='*.gguf' --exclude='*.safetensors' --exclude='*.ckpt'
  --exclude='*.pt' --exclude='*.pth' --exclude='*.onnx' --exclude='*.bin.part'
  --exclude='*.lock' --exclude='*.sock' --exclude='*.pid' --exclude='*.fifo'
  --exclude='hermes-agent/'                     # 程式本體,可重裝
)
# pawapuro-lab:runs/ 只留 *.json 與 states/(其餘 ~170G 是可重跑的產物)
PAWAPURO_FILTER=(
  --include='runs/' --include='runs/*.json' --include='runs/states/***' --exclude='runs/**'
)

# ---------- helpers ----------
log()    { printf '[%s] %s\n' "$(date +%T)" "$*"; }
die()    { log "ERROR: $*"; notify "reinstall-backup FAILED: $*"; exit 1; }
notify() {
  echo "$1"
  if [[ "$DRY_RUN" == 0 ]] && command -v hermes >/dev/null 2>&1; then
    hermes send --to telegram "$1" >/dev/null 2>&1 || true
  fi
}
run() {   # 寫入類指令:DRY_RUN 只印
  if [[ "$DRY_RUN" == 1 ]]; then printf '  [dry-run] %s\n' "$*"; else log "+ $*"; "$@"; fi
}

find_dev() {  # $1=label $2=uuid(可空) → 印出裝置路徑或空字串
  local dev=""
  [[ -n "$2" && -e "/dev/disk/by-uuid/$2" ]] && dev="$(readlink -f "/dev/disk/by-uuid/$2")"
  [[ -z "$dev" ]] && dev="$(blkid -L "$1" 2>/dev/null || true)"
  [[ -n "$dev" ]] && [[ "$(blkid -o value -s TYPE "$dev" 2>/dev/null)" == btrfs ]] && echo "$dev"
  return 0   # 找不到時不可回非 0(set -e 會讓「沒插碟」路徑直接中止)
}

mountpoint_of() { findmnt -n -o TARGET --source "$1" 2>/dev/null | head -1; }

ensure_mounted() {  # $1=dev $2=label → 印出掛載點
  local mp; mp="$(mountpoint_of "$1")"
  if [[ -z "$mp" ]]; then
    if [[ "$DRY_RUN" == 1 ]]; then
      printf '  [dry-run] udisksctl mount -b %s\n' "$1" >&2
      echo "/run/media/$USER/$2"; return
    fi
    udisksctl mount -b "$1" >/dev/null
    mp="$(mountpoint_of "$1")"
  fi
  [[ -n "$mp" ]] || die "無法掛載 $2 ($1)"
  echo "$mp"
}

subvol_field() {  # $1=path $2=欄位名(UUID / Received UUID)
  # 用 $NF:輸出是「欄位名:<tab...>值」,用 -F': *' 會留下前導 tab(fat1 3 個、fat2 2 個)→ 永遠比對失敗
  sudo btrfs subvolume show "$1" 2>/dev/null | awk -F':' -v k="$2" '$1 ~ "^[[:space:]]*"k"$" {gsub(/[[:space:]]/,"",$2); print $2; exit}'
}

# ---------- 1. 找碟(在任何 mkdir/mount 之前) ----------
DEV1="$(find_dev "$FAT1_LABEL" "$FAT1_UUID")"
DEV2="$(find_dev "$FAT2_LABEL" "$FAT2_UUID")"
if [[ -z "$DEV1" || -z "$DEV2" ]]; then
  missing=(); [[ -z "$DEV1" ]] && missing+=(fat1); [[ -z "$DEV2" ]] && missing+=(fat2)
  notify "reinstall-backup: 外接碟未插 (${missing[*]}),跳過 $DATE 備份"
  exit 0
fi

log "DRY_RUN=$DRY_RUN  fat1=$DEV1  fat2=$DEV2"
F1="$(ensure_mounted "$DEV1" "$FAT1_LABEL")"
F2="$(ensure_mounted "$DEV2" "$FAT2_LABEL")"
log "mount: fat1=$F1  fat2=$F2"

if [[ "$DRY_RUN" == 1 && ! -d "$F1" ]]; then
  log "碟未掛載,以下計畫以預設路徑表示(實跑時才會偵測快照目錄與 parent)"
  SNAPDIR="$F1/snapshots"; PARENT="${PARENT:-<碟掛上後自動偵測>}"
else
  # ---------- 2. 快照目錄:9/5 runbook 用 snapshots/,另一說在根目錄 → 兩邊都探 ----------
  if   ls -d "$F1"/snapshots/data-* >/dev/null 2>&1; then SNAPDIR="$F1/snapshots"
  elif ls -d "$F1"/data-*           >/dev/null 2>&1; then SNAPDIR="$F1"
  else die "fat1 上找不到任何 data-* 快照"; fi

  # ---------- 3. parent:兩邊都有,且 fat1.UUID == fat2.Received UUID ----------
  if [[ -z "$PARENT" ]]; then
    for cand in $(ls -1d "$F2"/data-* 2>/dev/null | xargs -n1 basename | sort -r); do
      [[ -d "$SNAPDIR/$cand" ]] || continue
      u1="$(subvol_field "$SNAPDIR/$cand" UUID)"; r2="$(subvol_field "$F2/$cand" 'Received UUID')"
      if [[ -n "$u1" && "$u1" == "$r2" ]]; then PARENT="$cand"; break; fi
    done
    [[ -n "$PARENT" ]] || die "找不到兩邊 UUID 相符的共同快照,不能做增量"
  else
    u1="$(subvol_field "$SNAPDIR/$PARENT" UUID)"; r2="$(subvol_field "$F2/$PARENT" 'Received UUID')"
    [[ -n "$u1" && "$u1" == "$r2" ]] || die "PARENT=$PARENT 兩邊 UUID 不符 (fat1=$u1 fat2.received=$r2)"
  fi
fi
log "snapdir=$SNAPDIR  parent=$PARENT  (wiki「下次增量 parent」應與此相同)"

NEW="data-$DATE"
[[ -e "$SNAPDIR/$NEW" || -e "$F2/$NEW" ]] && NEW="data-$DATE-$(date +%H%M)"
DEST="$F1/data/$PC_DIR"

# ---------- 4. 同步資料到 fat1:data/pc ----------
log "== rsync → $DEST"
if [[ ! -d "$DEST" && -d "$F1/data/$PC_SEED" ]]; then
  run sudo cp -a --reflink=always "$F1/data/$PC_SEED" "$DEST"   # CoW,send 時只送差異
fi
run sudo mkdir -p "$DEST"
mkdir -p "$LOGDIR"   # 使用者身分(只是 log 目錄)
RSYNC=(sudo rsync -aHAX --mkpath --delete --delete-excluded --info=stats1 "${EXCLUDES[@]}")
[[ "$DRY_RUN" == 1 ]] && RSYNC+=(--dry-run)
for pair in "${SOURCES[@]}"; do
  src="${pair%%|*}"; dst="${pair##*|}"
  [[ -e "$src" ]] || { log "  略過(不存在): $src"; continue; }
  extra=()
  [[ "$src" == *pawapuro-lab/ ]] && extra=("${PAWAPURO_FILTER[@]}")
  [[ "$src" == "$HOME/.claude/" ]] && extra=("${CLAUDE_FILTER[@]}")
  [[ "$src" == "$HOME/.hermes/" ]] && extra=("${HERMES_FILTER[@]}")
  if [[ "$DRY_RUN" == 1 && ! -d "$F1" ]]; then
    printf '  [dry-run] rsync %s → %s\n' "$src" "$DEST/$dst"
  else
    log "  $src → $dst"
    rc=0; "${RSYNC[@]}" "${extra[@]}" "$src" "$DEST/$dst" > "$LOGDIR/rsync.out" 2>&1 || rc=$?
    tail -3 "$LOGDIR/rsync.out"
    # 24 = 複製途中有檔案消失(live 的 hermes/claude 很常見),不算失敗
    [[ "$rc" == 0 || "$rc" == 24 ]] || die "rsync $src 失敗 (exit $rc)"
  fi
done
tmpd="$(mktemp)"; dconf dump / > "$tmpd"
run sudo cp "$tmpd" "$DEST/gnome.dconf"; rm -f "$tmpd"
[[ -d "$HOME/phone-export" ]] && run sudo rsync -a "$HOME/phone-export/" "$F1/data/phone/"

# ---------- 5. 快照 + 增量 send ----------
log "== snapshot $SNAPDIR/$NEW ; send -p $PARENT → $F2"
run sudo btrfs subvolume snapshot -r "$F1/data" "$SNAPDIR/$NEW"
run sync
if [[ "$DRY_RUN" == 1 ]]; then
  printf '  [dry-run] sudo btrfs send -p %s %s 2>%s | sudo btrfs receive %s 2>%s\n' \
    "$SNAPDIR/$PARENT" "$SNAPDIR/$NEW" "$LOGDIR/send.err" "$F2/" "$LOGDIR/receive.err"
else
  # stderr 各自進檔案;絕不可 2>&1 混進串流(會 unexpected header)
  sudo btrfs send -p "$SNAPDIR/$PARENT" "$SNAPDIR/$NEW" 2>"$LOGDIR/send.err" \
    | sudo btrfs receive "$F2/" 2>"$LOGDIR/receive.err" \
    || die "send/receive 失敗,見 $LOGDIR/{send,receive}.err"
  [[ "$(subvol_field "$SNAPDIR/$NEW" UUID)" == "$(subvol_field "$F2/$NEW" 'Received UUID')" ]] \
    || die "receive 後 UUID 不符"
fi

# ---------- 6. scrub ----------
SCRUB="skipped"
if [[ "$SKIP_SCRUB" != 1 ]]; then
  log "== scrub(前景,會花一段時間)"
  if [[ "$DRY_RUN" == 1 ]]; then
    printf '  [dry-run] sudo btrfs scrub start -B %s & sudo btrfs scrub start -B %s(兩顆平行)\n' "$F1" "$F2"
  else
    # 兩顆是不同實體碟,平行跑省一半時間;輸出各自寫檔
    sudo btrfs scrub start -B "$F1" > "$LOGDIR/scrub-fat1.txt" 2>&1 & p1=$!
    sudo btrfs scrub start -B "$F2" > "$LOGDIR/scrub-fat2.txt" 2>&1 || true
    wait "$p1" || true
    cat "$LOGDIR/scrub-fat1.txt" "$LOGDIR/scrub-fat2.txt"
  fi
  if [[ "$DRY_RUN" == 0 ]]; then
    s1="$(sudo btrfs scrub status "$F1" | grep -c 'no errors found' || true)"
    s2="$(sudo btrfs scrub status "$F2" | grep -c 'no errors found' || true)"
    [[ "$s1" -ge 1 && "$s2" -ge 1 ]] && SCRUB="兩邊 no errors" || SCRUB="有錯誤!見 scrub status"
  fi
fi

# ---------- 7. 驗證:檔案數 + sha256 抽樣 ----------
VERIFY="dry-run"; SIZE="-"
if [[ "$DRY_RUN" == 1 ]]; then
  printf '  [dry-run] find 兩邊 %s 檔案數比對;隨機 %s 檔 sha256 比對;du -sh\n' "$NEW" "$SAMPLE"
else
  n1="$(sudo find "$SNAPDIR/$NEW" -type f | wc -l)"; n2="$(sudo find "$F2/$NEW" -type f | wc -l)"
  ( cd "$SNAPDIR/$NEW" && sudo find . -type f -print0 | shuf -z -n "$SAMPLE" \
      | sudo xargs -0 sha256sum ) > "$LOGDIR/sample.sha256"
  if ( cd "$F2/$NEW" && sudo sha256sum -c --quiet "$LOGDIR/sample.sha256" ); then h="sha256 ${SAMPLE} 檔一致"; else h="sha256 不一致!"; fi
  [[ "$n1" == "$n2" ]] && VERIFY="檔案數 $n1 一致; $h" || VERIFY="檔案數不符 $n1/$n2; $h"
  SIZE="$(sudo du -sh "$F1/data" | cut -f1)"
fi

# ---------- 8. 寫回 wiki 紀錄表(加在 marker 後那張表的最後一列之後) ----------
ROW="| $DATE | $NEW | $PARENT | data/$PC_DIR 更新 | $SIZE | $SCRUB | $VERIFY | reinstall-backup.sh |"
if [[ "$DRY_RUN" == 1 ]]; then
  printf '  [dry-run] append to %s:\n    %s\n' "$WIKI_PAGE" "$ROW"
elif [[ -f "$WIKI_PAGE" ]] && grep -qF "$WIKI_MARKER" "$WIKI_PAGE"; then
  awk -v row="$ROW" -v m="$WIKI_MARKER" '
    { lines[NR]=$0 }
    index($0,m)==1 { seen=1 }
    seen && !done && /^\|/ { last=NR; next }
    seen && last && !done { done=1 }   # 只認 marker 後的第一張表
    END { for (i=1;i<=NR;i++) { print lines[i]; if (i==last) print row } }
  ' "$WIKI_PAGE" > "$WIKI_PAGE.tmp" && mv "$WIKI_PAGE.tmp" "$WIKI_PAGE"
  sed -i "s/^updated: .*/updated: $DATE/" "$WIKI_PAGE"
else
  log "WARN: wiki 頁或 marker 不在,紀錄列:$ROW"
fi

notify "reinstall-backup $([[ $DRY_RUN == 1 ]] && echo '(dry-run) ')完成: $NEW (parent $PARENT) size=$SIZE scrub=$SCRUB verify=$VERIFY"
log "下次增量 parent = $NEW"
