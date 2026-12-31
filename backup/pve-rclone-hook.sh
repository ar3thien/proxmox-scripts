#!/bin/bash
# ===== ONLY RUN ON BACKUP END =====
PHASE="${1:-}"
[ "$PHASE" = "job-end" ] || exit 0

# ===== CONFIG =====
RCLONE_BIN="/usr/bin/rclone"
RCLONE_CONFIG="/root/.config/rclone/rclone.conf"
SENDMAIL="/usr/sbin/sendmail"
REMOTE="gdrive_union:"
MAIL_TO="root"
HOST=$(hostname)
MAX_ATTACH=600000          # bytes of .gz; stays under 1 MB after base64
MAX_LINES=20               # max lines per section in the body
KEEP_DIR="/var/log/rclone-hook"   # full log kept here if too big to attach

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
LOG_FILE="$WORK/rclone.log"
RCLONE_LOG=(--log-file "$LOG_FILE" --log-level INFO)

# ===== FUNCTIONS =====
log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $1" >> "$LOG_FILE"; }

exit_desc() {
    case "$1" in
        0)  echo "SUCCESS - completed without errors" ;;
        1)  echo "GENERIC ERROR - not otherwise categorised" ;;
        2)  echo "USAGE ERROR - syntax or invalid arguments" ;;
        3)  echo "NOT FOUND - directory not found" ;;
        4)  echo "FILE NOT FOUND" ;;
        5)  echo "TEMPORARY ERROR - retry may succeed" ;;
        6)  echo "LESS SERIOUS ERROR - some operations failed" ;;
        7)  echo "FATAL ERROR - unrecoverable failure" ;;
        8)  echo "LIMIT REACHED - max transfer exceeded" ;;
        9)  echo "NO TRANSFER - nothing to sync" ;;
        10) echo "DURATION LIMIT - max duration exceeded" ;;
        *)  echo "UNKNOWN EXIT CODE" ;;
    esac
}

# --full returns raw bytes, so units can't get mixed up
drive_usage() {
    "$RCLONE_BIN" --config "$RCLONE_CONFIG" about "$REMOTE" --full 2>>"$LOG_FILE" |
    awk '/^Total:/ {t=$2} /^Used:/ {u=$2} /^Free:/ {f=$2}
         END {
           if (t > 0) printf "used %.1f GiB (%.1f%%), free %.1f GiB (%.1f%%), total %.1f GiB",
                u/2^30, u*100/t, f/2^30, f*100/t, t/2^30
           else printf "unavailable"
         }'
}

# print a titled, capped list from a file
section() {
    local title="$1" file="$2" n
    n=$(wc -l < "$file")
    [ "$n" -gt 0 ] || return 0
    echo
    echo "--- $title ($n) ---"
    tail -n "$MAX_LINES" "$file" | cut -c1-200
    [ "$n" -le "$MAX_LINES" ] || echo "... $((n - MAX_LINES)) earlier lines in attachment"
}

# ===== RUN =====
START=$(date +%s)
log "===== SCRIPT START ====="

"$RCLONE_BIN" selfupdate "${RCLONE_LOG[@]}" --config "$RCLONE_CONFIG"
UPDATE_EXIT=$?
log "selfupdate exit $UPDATE_EXIT - $(exit_desc $UPDATE_EXIT)"

USAGE_PRE=$(drive_usage)
log "Drive pre-sync: $USAGE_PRE"

log "Starting rclone sync..."
"$RCLONE_BIN" sync /backup/dump "${REMOTE}/pvebackup/" \
    --modify-window 2s \
    --retries-sleep 31s \
    --delete-before \
    --max-age 335h \
    --delete-excluded \
    --retries 3 \
    --stats-one-line \
    --exclude 'vzdump-qemu-*' \
    --config "$RCLONE_CONFIG" \
    "${RCLONE_LOG[@]}"
SYNC_EXIT=$?
log "sync exit $SYNC_EXIT - $(exit_desc $SYNC_EXIT)"

USAGE_POST=$(drive_usage)
log "Drive post-sync: $USAGE_POST"
DURATION=$(( $(date +%s) - START ))
log "===== SCRIPT END ====="

# ===== SUMMARY =====
grep -E ' (ERROR|CRITICAL) *:|Failed to ' "$LOG_FILE" > "$WORK/errors"
grep -E ': (Multi-thread )?Copied \(' "$LOG_FILE" | sed 's/^.*INFO *: //' > "$WORK/copied"
grep -E ': Deleted$' "$LOG_FILE" | sed 's/^.*INFO *: //' > "$WORK/deleted"
STATS=$(grep -E 'INFO *: *[0-9.]+ *([KMGTPE]i)?B / ' "$LOG_FILE" | tail -n 1 | sed 's/^.*INFO *: *//')

if   [ "$SYNC_EXIT" -ne 0 ] && [ "$SYNC_EXIT" -ne 9 ]; then STATUS="FAILED"
elif [ -s "$WORK/errors" ] || [ "$UPDATE_EXIT" -ne 0 ]; then STATUS="WARNING"
else STATUS="OK"
fi

# ===== ATTACHMENT (truncate only if still too big) =====
ATTACH_NAME="rclone-${HOST}-$(date '+%Y%m%d-%H%M').log.gz"
ATTACH="$WORK/$ATTACH_NAME"
gzip -9 -c "$LOG_FILE" > "$ATTACH"
NOTE="Full log attached: $ATTACH_NAME"
KEEP_BYTES=$(stat -c %s "$LOG_FILE")
if [ "$(stat -c %s "$ATTACH")" -gt "$MAX_ATTACH" ]; then
    mkdir -p "$KEEP_DIR" && cp "$ATTACH" "$KEEP_DIR/"
    while [ "$(stat -c %s "$ATTACH")" -gt "$MAX_ATTACH" ]; do
        KEEP_BYTES=$((KEEP_BYTES / 2))
        tail -c "$KEEP_BYTES" "$LOG_FILE" | gzip -9 > "$ATTACH"
    done
    NOTE="Log TRUNCATED to its last part. Full copy on $HOST: $KEEP_DIR/$ATTACH_NAME"
fi

# ===== SEND MAIL (MIME multipart) =====
BOUNDARY="=_rclone_$(date +%s)_$$"
{
cat <<HDR
From: rclone@${HOST}
To: ${MAIL_TO}
Subject: [RCLONE] ${STATUS} on ${HOST} (sync=${SYNC_EXIT} update=${UPDATE_EXIT})
MIME-Version: 1.0
Content-Type: multipart/mixed; boundary="${BOUNDARY}"

--${BOUNDARY}
Content-Type: text/plain; charset=UTF-8
Content-Transfer-Encoding: 8bit

HDR
echo "Status    : $STATUS"
echo "Date      : $(date '+%Y-%m-%d %H:%M:%S')"
echo "Duration  : $(printf '%02dh%02dm%02ds' $((DURATION/3600)) $((DURATION%3600/60)) $((DURATION%60)))"
echo "Sync      : $SYNC_EXIT - $(exit_desc $SYNC_EXIT)"
echo "Update    : $UPDATE_EXIT - $(exit_desc $UPDATE_EXIT)"
echo "Stats     : ${STATS:-n/a}"
echo "Copied    : $(wc -l < "$WORK/copied")"
echo "Deleted   : $(wc -l < "$WORK/deleted")"
echo "Errors    : $(wc -l < "$WORK/errors")"
echo "Drive pre : $USAGE_PRE"
echo "Drive post: $USAGE_POST"
section "Errors" "$WORK/errors"
section "Copied" "$WORK/copied"
section "Deleted" "$WORK/deleted"
echo
echo "$NOTE"
echo
echo "--${BOUNDARY}"
echo "Content-Type: application/gzip; name=\"$ATTACH_NAME\""
echo "Content-Transfer-Encoding: base64"
echo "Content-Disposition: attachment; filename=\"$ATTACH_NAME\""
echo
base64 "$ATTACH"
echo "--${BOUNDARY}--"
} | "$SENDMAIL" -t
