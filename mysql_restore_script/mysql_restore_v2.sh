#!/bin/bash

# =================================================================================================================================
# BEFORE THE FIRST RUN ON A SERVER: what to set up and what to decide (details in the notes and at the variables below).
#
# Set up:
#  - GCP_BUCKET: the bucket and folder of the backups to restore.
#  - BINLOG_GCP_BUCKET: the bucket and folder of the binlog backups (mysql_binlog_backup_v2.sh), to fetch binlogs.
#  - ENCRYPTION_KEY_SECRET: the GCP Secret Manager secret the backups were encrypted with.
#  - ENCRYPTION_KEY_SERVICE_ACCOUNT: the service account gcloud impersonates to read the secret (--impersonate-service-account).
#  - The server's service account: storage.objects.get and storage.objects.list on the bucket, and iam.serviceAccounts.getAccessToken on
#    ENCRYPTION_KEY_SERVICE_ACCOUNT (roles/iam.serviceAccountTokenCreator), which has secretmanager.versions.access on the secret.
#    The VM's access scopes must also allow Cloud Storage, Secret Manager and IAM credentials (the cloud-platform scope does), and the
#    project needs the IAM Service Account Credentials API enabled.
#  - Installed: Percona XtraBackup for the MySQL version of the backups (8.4 for MySQL 8.4), and the Google Cloud CLI (gcloud). To replay binlogs: mysqlbinlog and mysql.
#  - DATA_DIR: this server's datadir, on a disk with room for the whole database (decompressed). MySQL runs as the systemd service mysqld.
#  - The mysqld service starts mysqld with $MYSQLD_OPTS (Percona's does), and /etc/sysconfig/mysql does not set MYSQLD_OPTS: the script starts MySQL closed with it.
#  - INCREMENTAL_DIR: a folder on a disk with room for one incremental backup (decompressed).
#  - LOCAL_BACKUP_DIR: BACKUP_DIR of the backup script, to restore a full backup from its local copy (--local).
#  - SHELL_RESTORE_DIR: a folder on a disk with room for one MySQL Shell dump, to fetch MySQL Shell archives.
#  - BINLOG_RESTORE_DIR: a folder on a disk with room for the binlogs to replay, to fetch binlogs.
#  - DOWNLOAD_PARTS and DOWNLOAD_PART_SIZE: the parallel download of the XtraBackup backups. It needs their product free on the RAM disk /dev/shm (2 GB).
#  - PREPARE_MEMORY: about half of MemAvailable, checked with MySQL stopped. xtrabackup can't use huge pages reserved for MySQL (see the variable below).
#  - The relaylog, doublebuff, binlog and log folders the script creates in DATA_DIR: they must match this server's my.cnf.
#  - MySQL login over the local socket: mysql_config_editor set --login-path=local, or /root/.my.cnf. While MySQL is closed, TCP (127.0.0.1) does not work.
#  - Run it as root.
#
# Decide:
#  - Which backups: the full backup, then its incremental backups up to the moment to restore (see --help).
#    For a moment between two backups: the last backup that ENDED before it, then the binlogs. The backup names show when a backup started, but its data reaches its end.
#  - Restoring on the same server: the restore deletes the binlogs in the datadir, also those not in the bucket yet (up to one cron interval of changes).
#    To keep them: run mysql_binlog_backup_v2.sh --continuous_binlog_backup first or, with MySQL down, copy them off the datadir by hand.
#  - Restoring to an older point: the new binlog chain can reach binlog names the old chain already has in the bucket. Its upload then fails (PreconditionFailed),
#    and a later --fetch_binlogs refuses two sequences with the same numbers. Move the old chain's binlogs from those numbers on out of the server's folder.
#  - Or a MySQL Shell archive: what to load from it once it is fetched (the whole instance, one database, one table).
#  - After the restore: MySQL is CLOSED to clients until a person runs systemctl restart mysqld. Check the data and replay any binlogs first.
#  - After the restore: a new full backup and a new binlog chain, and what clients and replicas need for the new server_uuid
#    and TLS certificates (the reminders at the end of the run).
# =================================================================================================================================

# -E: the ERR trap set before mysqld is stopped also covers the functions (restore_backup):
set -Eeuo pipefail

# No core dumps: a crashing xbstream would write its memory, and the encryption key in it, to disk (systemd-coredump):
ulimit -c 0

# Script for restoring MySQL from the XtraBackup backups in the GCP bucket. (Version 2)
# The GCP version of mysql_restore_v2_aws.sh, for the backups of mysql_backup_v3.sh: encrypted, full or incremental (a chain). mysql_restore.sh stays for the old unencrypted backups.
# 1) Checks what it can before it stops MySQL: the backup names and their order, that they are in the bucket, and the encryption key.
# 2) Restores each backup with one command: streamed from the bucket (in parallel parts), then decrypted and decompressed on the way (xbstream),
#    so nothing encrypted is stored on disk. The full backup goes straight into the datadir, each incremental into INCREMENTAL_DIR.
#    With --local, the full backup is read from LOCAL_BACKUP_DIR instead of the bucket (--xtrabackup_local backups too).
# 3) Prepares each backup with a separate command (--use-memory=PREPARE_MEMORY), with --apply-log-only for all but the last one.
# 4) Restores the incremental backups one at a time: extract, apply, delete. INCREMENTAL_DIR never holds more than one.
# 5) Reads the encryption key from GCP Secret Manager into a file on the RAM disk (/dev/shm), removed when the script ends.
# 6) Logs every run to LOG_FILE: a restore or a MySQL Shell fetch starts a new log, --fetch_binlogs adds to the bottom of the restore's log.
#    Prints how long each backup took (fetch + extract, then prepare), and ends with a summary of the durations and what changed with the restore.
# 7) Deletes the backup chains of this server: the incremental one (BACKUP_CHAIN_STATE), so the next incremental backup fails until a full backup
#    runs, and the binlog one (BINLOG_CHAIN_STATE), so the next binlog backup fails until a person starts a new chain.
# 8) A MySQL Shell archive (full-instance-backup-<time>.tar.xbcrypt) is only fetched: streamed from the bucket, decrypted and unpacked into
#    SHELL_RESTORE_DIR with one command. MySQL is not touched: a DBA then loads what is needed with util.loadDump (the script prints how).
# 9) After every prepare it prints the binary log position the data reached. A later moment needs the binlogs from that position on.
# 10) MySQL comes up CLOSED after an XtraBackup restore, so nothing can write before a binlog replay or the DBA's checks: only the local socket
#     works, with no replication and no scheduled events. It stays closed until a person runs: systemctl restart mysqld
# 11) --fetch_binlogs <server>, after an XtraBackup restore, only fetches the binlogs: streamed from the bucket and decrypted into BINLOG_RESTORE_DIR,
#     from the position the data reached. A DBA then replays them by hand with mysqlbinlog (the script prints how), up to the chosen moment.
#     It prints where the replay starts before anything is fetched, and with the replay commands how to follow its progress (GTIDs).
# WARNING: an XtraBackup restore stops MySQL and deletes everything in the datadir, and MySQL stays closed to clients until it is restarted by hand.

# === Colors ===
GREEN="\e[32m"
CYAN="\e[36m"
RED="\e[31m"
YELLOW="\e[33m"
RESET="\e[0m"

# === Log file ===
# A restore or a MySQL Shell fetch replaces it. --fetch_binlogs adds to it, below the restore it follows:
LOG_FILE="/var/log/mysql/mysql_restore.log"

# === Settings ===
# Set the GCP bucket and folder of the backups before the first run (the value below is a placeholder):
GCP_BUCKET="gs://<BUCKET_NAME>"
# The GCP Secret Manager secret with the encryption key of the backups (32 characters): the secret of the server the backups came from,
# in the same GCP project as that server (the value below is a placeholder):
ENCRYPTION_KEY_SECRET="<ENCRYPT_KEY>"
# The service account gcloud impersonates to read that secret (--impersonate-service-account), by its email (the value below is
# a placeholder):
ENCRYPTION_KEY_SERVICE_ACCOUNT="<SERVICE_ACCOUNT>"
DATA_DIR="/var/lib/mysql"
# Each incremental backup is extracted here, applied to DATA_DIR, and deleted before the next one:
INCREMENTAL_DIR="/backup/restore_incremental"
# With --local, the full backup is read from here instead of the bucket:
LOCAL_BACKUP_DIR="/backup"
# A MySQL Shell archive is unpacked into a folder here. Not directly in /backup: the backup script's cleanup deletes full-instance-backup*
# folders there that are over a day old, and tar restores the folder's old date, so the next backup run would delete it:
SHELL_RESTORE_DIR="/backup/restore_shell"
# The binlogs of mysql_binlog_backup_v2.sh: <this folder>/<server name>/<date>/<binary log>.xbcrypt
BINLOG_GCP_BUCKET="$GCP_BUCKET/binlog_backups"
# The binlogs are decrypted into this folder. They can't be streamed to the replay: mysqlbinlog must read all of them in one process, as files:
BINLOG_RESTORE_DIR="/backup/restore_binlogs"
# The XtraBackup backups are downloaded in parts of this many bytes (256 MB), this many at a time. The parts wait on the RAM disk (8 x 256 MB = 2 GB):
DOWNLOAD_PARTS=8
DOWNLOAD_PART_SIZE=268435456
# Memory for the prepare (xtrabackup's default is only 100M). Too much can OOM the server: xtrabackup can't use huge pages reserved for MySQL (vm.nr_hugepages).
# Check with MySQL stopped: grep -E 'HugePages_Total|Hugepagesize|MemAvailable' /proc/meminfo. Then use about half of MemAvailable:
PREPARE_MEMORY="2G"
# The incremental backup chain of mysql_backup_v3.sh on this server. The restore deletes it: an incremental from the old chain
# would succeed without an error but miss changes, so --xtrabackup_incremental fails instead until a full backup starts a new chain:
BACKUP_CHAIN_STATE="/opt/scripts/mysql_backup.state"
# The binlog chain of mysql_binlog_backup_v2.sh on this server. The restore deletes it: the restored server's new binlogs would go into the old
# chain without an error (tested), so --continuous_binlog_backup fails instead until a person starts a new chain with --init_binlog_chain:
BINLOG_CHAIN_STATE="/opt/scripts/mysql_binlog_backup.state"
# Set to the key file on the RAM disk once the key is read:
KEY_FILE=""

# Function Help:
show_help() {
    echo "================================================================================================================================="
    echo
    echo -e "${GREEN}Available Restore Options:${RESET} 🔧"
    echo
    echo -e "  ${CYAN}<full backup>${RESET}                    | Restore a full XtraBackup backup from the GCP bucket. It stops MySQL and DELETES everything in $DATA_DIR."
    echo -e "  ${CYAN}<full backup> <incrementals>${RESET}     | The same, then apply its incremental backups: give them in order, up to the one to restore."
    echo -e "  ${CYAN}--local <full backup> ...${RESET}        | The same, but the full backup is read from $LOCAL_BACKUP_DIR instead of the bucket."
    echo -e "                                   | Its incremental backups still come from the bucket. --xtrabackup_local backups work too, without incrementals."
    echo -e "  ${CYAN}<MySQL Shell archive>${RESET}            | Only fetch the archive into $SHELL_RESTORE_DIR. MySQL is not touched: you choose what to load."
    echo -e "  ${CYAN}--fetch_binlogs <server>${RESET}         | After an XtraBackup restore, for a later moment: only fetch the binlogs of the server the backup came from,"
    echo -e "                                   | into $BINLOG_RESTORE_DIR. You replay them by hand (the script prints how)."
    echo -e "  ${CYAN}--help${RESET}                           | Display this help message."
    echo
    echo -e "${GREEN}Examples:${RESET}"
    echo
    echo -e "  Full backup:           $0 2026-10-31-130108-dbfull.xbstream"
    echo -e "  Full + 1 incremental:  $0 2026-10-31-130108-dbfull.xbstream 2026-10-31-131934-dbincr.xbstream"
    echo -e "  The same, local full:  $0 --local 2026-10-31-130108-dbfull.xbstream 2026-10-31-131934-dbincr.xbstream"
    echo -e "  MySQL Shell archive:   $0 full-instance-backup-2026-10-31-130108.tar.xbcrypt"
    echo -e "  Binlogs:               $0 --fetch_binlogs mysql-server-1"
    echo
    echo -e "${GREEN}Find the names:${RESET}"
    echo
    echo -e "  Backups: gcloud storage ls --long --readable-sizes $GCP_BUCKET/ | grep -E 'xbstream|xbcrypt'"
    echo -e "  Servers: gcloud storage ls $BINLOG_GCP_BUCKET/"
    echo
    echo -e "  ${YELLOW}After an XtraBackup restore, MySQL is CLOSED to clients until you run: systemctl restart mysqld${RESET}"
    echo -e "  Every run is logged to $LOG_FILE (with colors: less -R $LOG_FILE)."
    echo
    echo "================================================================================================================================="
}


# === Backup arguments: the full backup, then its incremental backups in order (names as gcloud storage ls shows them) ===
# With --local before them, this is the local copy of the full backup (empty without it). The incremental backups always come from the bucket:
LOCAL_FULL_BACKUP=""
if [ "${1:-}" = "--local" ]; then
    LOCAL_FULL_BACKUP="$LOCAL_BACKUP_DIR/${2:-}"
    shift
fi
FULL_BACKUP="${1:-}"
INCREMENTAL_BACKUPS=("${@:2}")
# The file name decides the path: for a MySQL Shell archive, this is the folder it unpacks to (empty for an XtraBackup restore):
DUMP_FOLDER=""
[[ "$FULL_BACKUP" == full-instance-backup-*.tar.xbcrypt ]] && DUMP_FOLDER="$SHELL_RESTORE_DIR/${FULL_BACKUP%.tar.xbcrypt}-mysql-shell"
# --fetch_binlogs <server> is the third path: the server the backup came from, whose binlogs are fetched (empty for the other two paths):
SOURCE_SERVER=""
if [ "$FULL_BACKUP" = "--fetch_binlogs" ]; then
    SOURCE_SERVER="${2:-}"
    INCREMENTAL_BACKUPS=()
fi

# --help, and wrong arguments, end here: nothing is logged or changed:
ARGUMENT_ERROR=""
case "$*" in
    --help)
        show_help
        exit 0
        ;;
    "")
        ARGUMENT_ERROR="Missing backup argument."
        ;;
    --fetch_binlogs)
        ARGUMENT_ERROR="--fetch_binlogs needs the server the backup came from."
        ;;
    --fetch_binlogs\ *)
        ;;
    --*)
        ARGUMENT_ERROR="Invalid argument '$1'."
        ;;
esac
[ -n "$LOCAL_FULL_BACKUP" ] && [[ "$FULL_BACKUP" != *-dbfull.xbstream ]] && ARGUMENT_ERROR="--local needs a full XtraBackup backup (<time>-dbfull.xbstream)."

if [ -n "$ARGUMENT_ERROR" ]; then
    echo
    echo -e "${RED}╰┈➤ Error: $ARGUMENT_ERROR${RESET}"
    show_help
    exit 1
fi


# Function to stop the restore with an error:
fail(){
    echo -e "${RED}╰┈➤ Error: $1${RESET}"
    exit 1
}


# Function to print a number of seconds as a duration (1h 2m 3s):
format_duration(){
    echo "$(($1 / 3600))h $((($1 % 3600) / 60))m $(($1 % 60))s"
}


# Function to download one part of a backup into a file: the bytes from $2 to $3. It tries 3 times, and checks the size:
download_part(){
    local TRY
    for TRY in 1 2 3; do
        gcloud storage cat --range="$2-$3" "$1" > "$4" && [ "$(stat -c %s "$4")" -eq $(($3 - $2 + 1)) ] && return 0
        echo -e "${YELLOW}The download of bytes $2-$3 failed (try $TRY of 3).${RESET}" >&2
        sleep 5
    done
    return 1
}


# Function to stream a backup from the bucket, several parts at a time for speed. The parts are printed in order.
# It runs in a subshell ( ), with its own EXIT trap. Messages go to stderr: stdout is the backup.
# How it works, with a picture: "The parallel download" in mysql_restore_workflow.md.
download_backup()(
    OBJECT=$(gcloud storage objects describe "$1" --format="value(size,generation)") || fail "Unable to read the size of $1." >&2
    read -r SIZE GENERATION <<< "$OBJECT"
    [ "$SIZE" -gt 0 ] || fail "Unable to read the size of $1." >&2
    PARTS_DIR=$(mktemp -d -p /dev/shm mysql_restore_parts.XXXXXX) || fail "Unable to create a folder on the RAM disk /dev/shm." >&2
    trap 'kill $(jobs -p) 2> /dev/null || true; rm -rf "$PARTS_DIR"' EXIT

    PART_COUNT=$(((SIZE + DOWNLOAD_PART_SIZE - 1) / DOWNLOAD_PART_SIZE))
    PIDS=()
    for ((NEXT = 0; NEXT < PART_COUNT + DOWNLOAD_PARTS; NEXT++)); do
        # Once DOWNLOAD_PARTS are started, print the oldest one before the next one starts:
        PART=$((NEXT - DOWNLOAD_PARTS))
        if [ "$PART" -ge 0 ]; then
            wait "${PIDS[$PART]}" || fail "Part $((PART + 1)) of $PART_COUNT of $1 could not be downloaded." >&2
            cat "$PARTS_DIR/$PART"
            rm -f "$PARTS_DIR/$PART"
        fi
        # Start the next part in the background:
        if [ "$NEXT" -lt "$PART_COUNT" ]; then
            START=$((NEXT * DOWNLOAD_PART_SIZE))
            END=$((START + DOWNLOAD_PART_SIZE - 1))
            [ "$END" -lt "$SIZE" ] || END=$((SIZE - 1))
            # The generation: every part comes from the same version of the file:
            download_part "$1#$GENERATION" "$START" "$END" "$PARTS_DIR/$NEXT" &
            PIDS[$NEXT]=$!
        fi
    done
)


# Function to print a backup: from the bucket, or the full backup from its local copy (--local).
# It runs in a pipeline, with the backup on stdout, so the ERR message of the main script is off in it:
read_backup(){
    trap - ERR
    if [ -n "$LOCAL_FULL_BACKUP" ] && [ "$1" = "$FULL_BACKUP" ]; then
        cat "$LOCAL_FULL_BACKUP"
    else
        download_backup "$GCP_BUCKET/$1"
    fi
}


# Function to restore one backup into a folder with one command: streamed (read_backup), then decrypted and decompressed by xbstream.
# xbstream 8.4 prints "encryption: both encryption key and key file specified." a few times: harmless, only the key file is given:
restore_backup(){
    read_backup "$1" | xbstream -x -C "$2" --parallel=16 --decompress --decompress-threads=16 \
        --decrypt=AES256 --encrypt-key-file="$KEY_FILE" --encrypt-threads=16 --verbose
}


# Function to print the binary log position the data reached, and when that backup ended. Each prepare copies xtrabackup_binlog_info and
# xtrabackup_info from the incremental backup, so they describe the last backup applied. Without them (binlogs off) there is nothing to print:
show_binlog_position(){
    [ -f "$DATA_DIR/xtrabackup_binlog_info" ] || return 0
    local BINLOG_FILE BINLOG_POSITION
    read -r BINLOG_FILE BINLOG_POSITION _ < "$DATA_DIR/xtrabackup_binlog_info"
    echo -e "${CYAN}$1: $BINLOG_FILE, position $BINLOG_POSITION (backup ended $(sed -n 's/^end_time = //p' "$DATA_DIR/xtrabackup_info"))${RESET}"
}


echo
echo "======================================================================================================================"
echo
if [ -n "$SOURCE_SERVER" ]; then
    echo -e "${GREEN} Fetching the binlogs of $SOURCE_SERVER (MySQL is not touched)${RESET}"
elif [ -n "$DUMP_FOLDER" ]; then
    echo -e "${GREEN} Fetching the MySQL Shell archive (MySQL is not touched):${RESET} $FULL_BACKUP"
else
    echo -e "${GREEN} Starting MySQL restore using Xtrabackup:${RESET} $FULL_BACKUP + ${#INCREMENTAL_BACKUPS[@]} incremental backup(s)${LOCAL_FULL_BACKUP:+, the full backup from $LOCAL_BACKUP_DIR}"
fi
echo
echo -e "${CYAN} All output is being logged to:${RESET} $LOG_FILE"
echo
echo "======================================================================================================================"
echo

# A restore or a MySQL Shell fetch starts a new log. --fetch_binlogs follows a restore, so it goes at the bottom of that restore's log.
# Each run starts with a header line: when, on which server, and what it does:
if [ -n "$SOURCE_SERVER" ]; then
    exec > >(tee -a "$LOG_FILE") 2>&1
    RUN_HEADER="Fetch of the binlogs of $SOURCE_SERVER"
elif [ -n "$DUMP_FOLDER" ]; then
    exec > >(tee "$LOG_FILE") 2>&1
    RUN_HEADER="Fetch of the MySQL Shell archive $FULL_BACKUP"
else
    exec > >(tee "$LOG_FILE") 2>&1
    RUN_HEADER="XtraBackup restore: $FULL_BACKUP + ${#INCREMENTAL_BACKUPS[@]} incremental backup(s)${LOCAL_FULL_BACKUP:+, the full backup from $LOCAL_BACKUP_DIR}"
fi
echo
echo -e "${CYAN}===== $(date '+%Y-%m-%d %H:%M:%S') | $(hostname -s) | $RUN_HEADER =====${RESET}"

START_TIME="$(date +%s)"
echo -e "${GREEN}Restore started at: $(date) ${RESET}"
echo

# === Checks before MySQL is stopped: a mistake found later would leave an empty datadir ===
echo -e "${YELLOW}Checking the backups and the encryption key...${RESET}"
command -v gcloud > /dev/null || fail "gcloud CLI is not installed or not in PATH. Please install Google Cloud SDK."

if [ -n "$SOURCE_SERVER" ]; then
    command -v xbcrypt > /dev/null || fail "xbcrypt (part of Percona XtraBackup) is not installed."
    command -v mysqlbinlog > /dev/null || fail "mysqlbinlog is not installed: it is needed to replay the binlogs."
    [ ! -e "$BINLOG_RESTORE_DIR" ] || fail "$BINLOG_RESTORE_DIR already exists: replay from it, or delete it first."
    [ -f "$DATA_DIR/xtrabackup_binlog_info" ] || fail "$DATA_DIR/xtrabackup_binlog_info does not exist: run this after an XtraBackup restore of a server with binlogs on."

    # The replay starts inside the binary log the restored data ended in:
    read -r START_BINLOG START_POSITION _ < "$DATA_DIR/xtrabackup_binlog_info"
    # The GTID set is the third column. The server prints a line for each server_uuid in it, so the spaces and new lines go to compare them:
    GTIDS_IN_BACKUP=$(cut -f3- "$DATA_DIR/xtrabackup_binlog_info" | tr -d '\n ')
    # Where the replay starts, printed before anything is fetched, so it is in the log even if the fetch fails:
    echo -e "${CYAN}The replay starts where the restored backup ended:${RESET}"
    echo -e "  - Binlog: $START_BINLOG, position $START_POSITION"
    echo -e "  - The backup ended at: $(sed -n 's/^end_time = //p' "$DATA_DIR/xtrabackup_info")"
    echo -e "  - GTIDs in the backup: $GTIDS_IN_BACKUP"

    # Only the date folders from the backup's end on, and a day before it for a binlog uploaded just before a backup ended around midnight:
    # after an earlier restore, older date folders can hold the same binlog numbers from the old sequence:
    FIRST_DATE=$(date -d "$(sed -n 's/^end_time = \([0-9-]*\).*/\1/p' "$DATA_DIR/xtrabackup_info") -1 day" +%F) || fail "Unable to read the backup's end_time from $DATA_DIR/xtrabackup_info."
    BINLOG_OBJECTS=$(gcloud storage ls "$BINLOG_GCP_BUCKET/$SOURCE_SERVER/**" | awk -F/ -v first_date="$FIRST_DATE" -v first_binlog="$START_BINLOG.xbcrypt" \
        '$(NF-1) >= first_date && $NF >= first_binlog {print $(NF-1) "/" $NF}' | sort -t/ -k2) || \
        fail "No binlogs of $SOURCE_SERVER found in $BINLOG_GCP_BUCKET. Servers: gcloud storage ls $BINLOG_GCP_BUCKET/"
    [ -n "$BINLOG_OBJECTS" ] || fail "$START_BINLOG is not in $BINLOG_GCP_BUCKET/$SOURCE_SERVER/: the replay must start from it."

    # They must be one unbroken sequence from START_BINLOG: a missing number is a gap the replay can't cross, a repeated one means two sequences:
    EXPECTED_NUMBER=$((10#${START_BINLOG##*.}))
    for OBJECT in $BINLOG_OBJECTS; do
        BINLOG="${OBJECT##*/}"
        BINLOG="${BINLOG%.xbcrypt}"
        [ $((10#${BINLOG##*.})) -eq "$EXPECTED_NUMBER" ] || fail "The binlogs in the bucket are not one unbroken sequence from $START_BINLOG: number $EXPECTED_NUMBER was expected, but the next one is $OBJECT. A gap, or the same numbers from two sequences (after an earlier restore)."
        EXPECTED_NUMBER=$((EXPECTED_NUMBER + 1))
    done
elif [ -n "$DUMP_FOLDER" ]; then
    [ ${#INCREMENTAL_BACKUPS[@]} -eq 0 ] || fail "A MySQL Shell archive has no incremental backups: give it alone."
    command -v xbcrypt > /dev/null || fail "xbcrypt (part of Percona XtraBackup) is not installed."
    [ ! -e "$DUMP_FOLDER" ] || fail "$DUMP_FOLDER already exists: load from it, or delete it first."
else
    [[ "$FULL_BACKUP" == *-dbfull.xbstream ]] || fail "The first backup must be a full backup (<time>-dbfull.xbstream) or a MySQL Shell archive (full-instance-backup-<time>.tar.xbcrypt): $FULL_BACKUP"
    command -v xtrabackup > /dev/null || fail "xtrabackup (part of Percona XtraBackup) is not installed."
    command -v xbstream > /dev/null || fail "xbstream (part of Percona XtraBackup) is not installed."
fi
PREVIOUS_BACKUP="$FULL_BACKUP"
for BACKUP in "${INCREMENTAL_BACKUPS[@]}"; do
    [[ "$BACKUP" == *-dbincr.xbstream ]] || fail "Not an incremental backup (<time>-dbincr.xbstream): $BACKUP"
    # The names start with the backup time, so the chain must be in increasing order:
    [[ "$BACKUP" > "$PREVIOUS_BACKUP" ]] || fail "The incremental backups must follow the full backup in time order: $BACKUP comes before $PREVIOUS_BACKUP"
    PREVIOUS_BACKUP="$BACKUP"
done

if [ -z "$SOURCE_SERVER" ]; then
    for BACKUP in "$FULL_BACKUP" "${INCREMENTAL_BACKUPS[@]}"; do
        # With --local, the full backup only has to be in LOCAL_BACKUP_DIR (--xtrabackup_local backups are never in the bucket):
        if [ -n "$LOCAL_FULL_BACKUP" ] && [ "$BACKUP" = "$FULL_BACKUP" ]; then
            [ -f "$LOCAL_FULL_BACKUP" ] || fail "$LOCAL_FULL_BACKUP does not exist."
            continue
        fi
        gcloud storage ls "$GCP_BUCKET/$BACKUP" > /dev/null || fail "Not in the bucket: $GCP_BUCKET/$BACKUP"
    done
fi

# The key goes into a file on the RAM disk, readable by root only (mktemp): xbstream reads it from there, so it never goes on
# a command line (ps shows those to every user) and is never printed. The trap removes it however the script ends:
KEY_FILE=$(mktemp -p /dev/shm mysql_restore_key.XXXXXX) || fail "Unable to create the encryption key file on the RAM disk /dev/shm."
trap 'rm -f "$KEY_FILE"' EXIT
ENCRYPTION_KEY=$(gcloud secrets versions access latest --secret="$ENCRYPTION_KEY_SECRET" --impersonate-service-account="$ENCRYPTION_KEY_SERVICE_ACCOUNT") || \
    fail "Unable to read the encryption key $ENCRYPTION_KEY_SECRET from GCP Secret Manager as $ENCRYPTION_KEY_SERVICE_ACCOUNT."
[ ${#ENCRYPTION_KEY} -eq 32 ] || fail "The encryption key $ENCRYPTION_KEY_SECRET has ${#ENCRYPTION_KEY} characters instead of 32."
printf '%s' "$ENCRYPTION_KEY" > "$KEY_FILE"
unset ENCRYPTION_KEY
echo -e "${YELLOW}Backups found, encryption key read from GCP Secret Manager ($ENCRYPTION_KEY_SECRET).${RESET}"
echo

# === Binlogs: only fetched, then the script ends here, so MySQL and the datadir are not touched. A DBA replays them by hand ===
if [ -n "$SOURCE_SERVER" ]; then
    # Only root can read them: they are not encrypted:
    mkdir -p -m 700 "$BINLOG_RESTORE_DIR"

    # One at a time: streamed from the bucket, decrypted on the way. With pipefail, a failure of either fails the line. An incomplete set could be replayed by mistake, so it is deleted:
    for OBJECT in $BINLOG_OBJECTS; do
        BINLOG="${OBJECT##*/}"
        BINLOG="${BINLOG%.xbcrypt}"
        echo -e "${YELLOW}Fetching $OBJECT...${RESET}"
        gcloud storage cat "$BINLOG_GCP_BUCKET/$SOURCE_SERVER/$OBJECT" | xbcrypt --decrypt --encrypt-algo=AES256 --encrypt-key-file="$KEY_FILE" > "$BINLOG_RESTORE_DIR/$BINLOG" || {
            rm -rf "$BINLOG_RESTORE_DIR"
            fail "The fetch of $BINLOG failed (see above) and $BINLOG_RESTORE_DIR was deleted. MySQL was not touched."; }
    done
    echo

    echo -e "${GREEN}Fetch Completed - ⏳ Total duration: $(format_duration $(($(date +%s) - START_TIME))) ${RESET}"
    echo

    # Where the replay ends: the last binlog fetched (BINLOG, after the loop) lists the GTIDs before it (Previous-GTIDs), then holds its own,
    # from the first to the last of each server_uuid. MySQL works out the rest: GTID_SUBTRACT gives what is still to replay, also during the replay:
    echo -e "${YELLOW}Reading the GTIDs in $BINLOG...${RESET}"
    GTIDS_AT_END=$(mysqlbinlog "$BINLOG_RESTORE_DIR/$BINLOG" | awk '
        /Previous-GTIDs[[:space:]]*$/ { previous = 1; next }
        previous && /^# [0-9a-f-]+:/ { gtids = gtids substr($0, 3); next }
        { previous = 0 }
        /GTID_NEXT= .[0-9a-f-]+:[0-9]+./ {
            split($0, quoted, "\047"); split(quoted[2], gtid, ":"); number = gtid[2] + 0
            if (!(gtid[1] in first) || number < first[gtid[1]]) first[gtid[1]] = number
            if (number > last[gtid[1]]) last[gtid[1]] = number
        }
        END { for (uuid in first) gtids = gtids (gtids == "" ? "" : ",") uuid ":" first[uuid] "-" last[uuid]; print gtids }') || \
        fail "mysqlbinlog could not read $BINLOG (see above). The binlogs are fetched into $BINLOG_RESTORE_DIR: check them before a replay."
    GTIDS_ON_SERVER=$(mysql --login-path=local -N -B -r -e "SELECT @@GLOBAL.gtid_executed" | tr -d '\n ') || GTIDS_ON_SERVER="(unable to read it: check mysql --login-path=local)"
    GTIDS_TO_REPLAY=""
    [ -z "$GTIDS_AT_END" ] || GTIDS_TO_REPLAY=$(mysql --login-path=local -N -B -r -e "SELECT GTID_SUBTRACT('$GTIDS_AT_END', @@GLOBAL.gtid_executed)" | tr -d '\n ') || \
        GTIDS_TO_REPLAY="(unable to read it: check mysql --login-path=local)"

    echo -e "${CYAN}Nothing is replayed yet. First, the server must be where the backup ended, so these two must match:${RESET}"
    echo -e "  - GTIDs in the backup: $GTIDS_IN_BACKUP"
    echo -e "  - GTIDs on the server: $GTIDS_ON_SERVER"
    echo
    echo -e "${CYAN}Then find where to stop, reading the binlogs as text:${RESET}"
    echo -e "  mysqlbinlog --base64-output=decode-rows --verbose --start-position=$START_POSITION $BINLOG_RESTORE_DIR/${START_BINLOG%.*}.* | less"
    echo
    echo -e "${CYAN}Before the replay, make commits faster: no disk flush at every commit. The restart at the end (systemctl restart mysqld) sets it back:${RESET}"
    echo -e "  mysql --login-path=local -e \"SET GLOBAL innodb_flush_log_at_trx_commit = 2\""
    echo
    echo -e "${CYAN}Then replay, with one stop option or none. One command for all the binlogs (--start-position applies to the first one):${RESET}"
    echo -e "  mysqlbinlog --disable-log-bin --start-position=$START_POSITION <stop option> $BINLOG_RESTORE_DIR/${START_BINLOG%.*}.* | mysql --login-path=local --binary-mode"
    echo
    echo -e "${CYAN}The stop options:${RESET}"
    echo -e "  - Everything fetched:                    no stop option"
    echo -e "  - Stop at a time:                        --stop-datetime=\"2026-11-04 14:32:00\" (the local time of this machine: it stops at the first event at or after it)"
    echo -e "  - Stop just before a bad statement:      --stop-position=<position> (applies to the last file named: name the files one by one, up to that file)"
    echo -e "  - Skip one bad transaction, keep the rest: --exclude-gtids='<uuid>:<number>' (only if later transactions do not depend on it)"
    echo
    if [ -n "$GTIDS_AT_END" ]; then
        echo -e "${CYAN}The replay's progress, in a second terminal: the GTIDs still to replay. Now: $GTIDS_TO_REPLAY${RESET}"
        echo -e "${CYAN}Nothing is left once every fetched binlog is replayed. With a stop option, what is left at the end is what you chose not to replay.${RESET}"
        echo -e "  watch -n 10 \"mysql --login-path=local -N -B -e \\\"SELECT GTID_SUBTRACT('$GTIDS_AT_END', @@GLOBAL.gtid_executed)\\\"\""
        echo
        echo -e "${CYAN}If the replay dies (an error, a lost terminal): fix the cause and run the same replay command again.${RESET}"
        echo -e "  The server skips every transaction it already has (by its GTID) and goes on from the first one it does not have."
        echo -e "  Skipping is quicker than replaying, but not instant: the command reads through the skipped binlogs again."
    else
        echo -e "${CYAN}These binlogs have no GTIDs: if the replay dies, it can't simply run again (it would apply transactions twice).${RESET}"
    fi
    echo
    echo -e "${CYAN}Reminders for the replay:${RESET}"
    echo -e "  - Binlogs not in the bucket yet (kept from the old server)? Copy them into $BINLOG_RESTORE_DIR first: mysqlbinlog also reads one that was not closed."
    echo -e "  - --disable-log-bin keeps the replayed data out of this server's binlogs (each transaction leaves only an empty GTID entry), so replicas do not get it: rebuild them from a new backup."
    echo -e "  - With innodb_flush_log_at_trx_commit = 2, a crash of the server can lose its last second of the replay: run the replay again."
    echo -e "  - MySQL stays CLOSED to clients until the replay is done and you run: systemctl restart mysqld"
    echo -e "  - The binlogs are not encrypted. When you finish: rm -rf $BINLOG_RESTORE_DIR"
    exit 0
fi

# === MySQL Shell archive: only fetched, then the script ends here, so MySQL, the datadir and the backup chains are not touched ===
if [ -n "$DUMP_FOLDER" ]; then
    # Only root can read the unpacked dump: it is not encrypted:
    mkdir -p -m 700 "$SHELL_RESTORE_DIR"
    echo -e "${YELLOW}Fetching $FULL_BACKUP into $SHELL_RESTORE_DIR...${RESET}"

    # One command: streamed from the bucket, decrypted and unpacked on the way. tar does not decompress the dump's files: util.loadDump reads them as they are (zstd).
    # With pipefail, a failure of any of the three fails the line. An incomplete folder could be loaded by mistake, so it is deleted:
    gcloud storage cat "$GCP_BUCKET/$FULL_BACKUP" | xbcrypt --decrypt --encrypt-algo=AES256 --encrypt-key-file="$KEY_FILE" | tar -xvf - -C "$SHELL_RESTORE_DIR" || {
        rm -rf "$DUMP_FOLDER"
        fail "The fetch failed (see above) and the incomplete folder was deleted. MySQL was not touched."; }
    echo

    echo -e "${GREEN}Fetch Completed - ⏳ Total duration: $(format_duration $(($(date +%s) - START_TIME))) ${RESET}"
    echo
    echo -e "${CYAN}Nothing is restored yet. Choose what to load, in MySQL Shell (mysqlsh --login-path=local --js):${RESET}"
    echo -e "  - Check first, without changing anything: util.loadDump('$DUMP_FOLDER', {dryRun: true})"
    echo -e "  - The whole instance: util.loadDump('$DUMP_FOLDER')"
    echo -e "  - One database:       util.loadDump('$DUMP_FOLDER', {includeSchemas: ['db_name']})"
    echo -e "  - One table:          util.loadDump('$DUMP_FOLDER', {includeTables: ['db_name.table_name']})"
    echo
    echo -e "${CYAN}Reminders for the load:${RESET}"
    echo -e "  - The server needs local_infile=ON for the check and for the load: SET GLOBAL local_infile=ON, then OFF again afterwards."
    echo -e "  - Objects that already exist stop the load: drop them first, or load on another server."
    echo -e "  - Users are loaded only with {loadUsers: true}."
    echo -e "  - The load is written to the binary log, so replicas get it too. To keep it on this server only: {skipBinlog: true}."
    echo -e "  - The dump's binary log position, for a point-in-time recovery, is in $DUMP_FOLDER/@.json"
    echo -e "  - The folder is not encrypted. When you finish: rm -rf $DUMP_FOLDER"
    exit 0
fi

# From here on, a failure leaves MySQL stopped and the datadir incomplete: say so before the script ends (set -e):
trap 'echo -e "${RED}╰┈➤ Error: The restore failed (line $LINENO). mysqld is stopped and ${DATA_DIR} is incomplete: fix the error above and run the script again.${RESET}"' ERR

echo -e  "${YELLOW}Stopping mysqld...${RESET}"
systemctl stop mysqld
echo -e  "${YELLOW}Stopped mysqld.${RESET}"
echo
echo -e "${YELLOW}Cleaning ${DATA_DIR}...${RESET}"
rm -rf "${DATA_DIR:?}"/*
mkdir -p "$DATA_DIR"
chown -R mysql:mysql "$DATA_DIR"
echo -e "${YELLOW}Directory prepared at: $(date) ${RESET}"
# The old data is gone, so the old backup chains no longer match this server, even if the restore fails later:
rm -rf "$BACKUP_CHAIN_STATE" "$BINLOG_CHAIN_STATE"
echo -e "${YELLOW}Incremental backup chain and binlog chain stopped (${BACKUP_CHAIN_STATE} and ${BINLOG_CHAIN_STATE} deleted).${RESET}"
echo

# === Full backup: straight into the datadir ===
# How long each backup took, for the summary at the end:
DURATIONS=()
echo -e "${YELLOW}Starting restore from the full backup ${LOCAL_FULL_BACKUP:-$FULL_BACKUP}...${RESET}"
STEP_START=$(date +%s)
restore_backup "$FULL_BACKUP" "$DATA_DIR"
FETCH_TIME=$(format_duration $(($(date +%s) - STEP_START)))
echo -e "${YELLOW}Restore finished at: $(date) (fetch + extract: $FETCH_TIME)${RESET}"
echo

# With incremental backups to follow, --apply-log-only: redo only, no rollback of the open transactions yet,
# since a later incremental backup may hold their commit:
APPLY_LOG_ONLY=""
[ ${#INCREMENTAL_BACKUPS[@]} -gt 0 ] && APPLY_LOG_ONLY="--apply-log-only"
echo -e "${YELLOW}Preparing the full backup ${APPLY_LOG_ONLY}...${RESET}"
STEP_START=$(date +%s)
xtrabackup --prepare $APPLY_LOG_ONLY --use-memory="$PREPARE_MEMORY" --target-dir="$DATA_DIR"
PREPARE_TIME=$(format_duration $(($(date +%s) - STEP_START)))
echo -e "${YELLOW}Backup prepared at: $(date) (prepare: $PREPARE_TIME)${RESET}"
DURATIONS+=("Full backup: fetch + extract: $FETCH_TIME, prepare: $PREPARE_TIME")
echo -e "${YELLOW}${DURATIONS[-1]}${RESET}"
show_binlog_position "Full backup reached"
echo

# === Incremental backups: one at a time, extracted into INCREMENTAL_DIR, applied to the datadir, then deleted ===
for i in "${!INCREMENTAL_BACKUPS[@]}"; do
    BACKUP="${INCREMENTAL_BACKUPS[$i]}"

    # Every incremental but the last is applied with --apply-log-only; the last one also rolls back the open transactions:
    APPLY_LOG_ONLY="--apply-log-only"
    [ $((i + 1)) -eq ${#INCREMENTAL_BACKUPS[@]} ] && APPLY_LOG_ONLY=""

    echo -e "${YELLOW}Starting restore from incremental backup $((i + 1)) of ${#INCREMENTAL_BACKUPS[@]}: $BACKUP...${RESET}"
    rm -rf "$INCREMENTAL_DIR"
    mkdir -p "$INCREMENTAL_DIR"
    STEP_START=$(date +%s)
    restore_backup "$BACKUP" "$INCREMENTAL_DIR"
    FETCH_TIME=$(format_duration $(($(date +%s) - STEP_START)))
    echo -e "${YELLOW}Restore finished at: $(date) (fetch + extract: $FETCH_TIME)${RESET}"
    echo
    echo -e "${YELLOW}Applying incremental backup $((i + 1)) to ${DATA_DIR} ${APPLY_LOG_ONLY}...${RESET}"
    STEP_START=$(date +%s)
    xtrabackup --prepare $APPLY_LOG_ONLY --use-memory="$PREPARE_MEMORY" --target-dir="$DATA_DIR" --incremental-dir="$INCREMENTAL_DIR"
    APPLY_TIME=$(format_duration $(($(date +%s) - STEP_START)))
    rm -rf "$INCREMENTAL_DIR"
    echo -e "${YELLOW}Incremental backup applied and its folder deleted at: $(date) (apply: $APPLY_TIME)${RESET}"
    DURATIONS+=("Incremental $((i + 1)) of ${#INCREMENTAL_BACKUPS[@]}: fetch + extract: $FETCH_TIME, apply: $APPLY_TIME")
    echo -e "${YELLOW}${DURATIONS[-1]}${RESET}"
    show_binlog_position "Incremental backup $((i + 1)) of ${#INCREMENTAL_BACKUPS[@]} reached"
    echo
done

# Every backup is restored: the key is no longer needed (the trap removes it as well).
rm -f "$KEY_FILE"
echo -e "${YELLOW}Encryption key removed from the RAM disk.${RESET}"
echo

echo -e "${YELLOW}Creating relaylog, doublebuff, binlog, log directories...${RESET}"
cd "$DATA_DIR" && mkdir -p relaylog doublebuff binlog log
# xbstream wrote the files as root. restorecon gives them the SELinux label MySQL may use (mysqld_db_t) where SELinux is installed:
chown -R mysql:mysql "$DATA_DIR"
command -v restorecon > /dev/null && restorecon -R "$DATA_DIR"
echo
echo -e "${YELLOW}Starting mysqld, CLOSED to clients...${RESET}"
# MySQL comes up closed, so nothing can write before a binlog replay or the DBA's checks: only the local socket works, with no replication and no scheduled events.
# MYSQLD_OPTS is set only for this start: unset right after it, so a plain systemctl restart mysqld opens MySQL (a reboot does too):
systemctl set-environment MYSQLD_OPTS="--skip-networking --skip-replica-start --event-scheduler=OFF"
systemctl start mysqld || { systemctl unset-environment MYSQLD_OPTS; fail "mysqld did not start (see systemctl status mysqld). ${DATA_DIR} is restored: fix the error, then run systemctl start mysqld."; }
systemctl unset-environment MYSQLD_OPTS
# /etc/sysconfig/mysql overrides MYSQLD_OPTS, so check that mysqld really got it. An open server could take writes before the DBA is ready, so it is stopped:
grep -qa -- --skip-networking "/proc/$(systemctl show --property=MainPID --value mysqld)/cmdline" || {
    systemctl stop mysqld
    fail "mysqld started without --skip-networking, so it would be open to clients, and it was stopped. Check /etc/sysconfig/mysql and systemctl cat mysqld. ${DATA_DIR} is restored."; }
echo -e "${YELLOW}Started mysqld, CLOSED to clients.${RESET}"
trap - ERR
echo
echo -e "${GREEN}Restore Completed - ⏳ Total restore duration: $(format_duration $(($(date +%s) - START_TIME))) ${RESET}"
echo
echo -e "${CYAN}How long each backup took:${RESET}"
for LINE in "${DURATIONS[@]}"; do echo -e "  - $LINE"; done
echo

# === MySQL is closed, and where the restored data ends ===
echo -e "${YELLOW}MySQL is CLOSED to clients: only the local socket works, with no replication and no scheduled events.${RESET}"
echo -e "${YELLOW}It stays closed until you finish your checks and any binlog replay, and run: systemctl restart mysqld${RESET}"
echo
show_binlog_position "Next binlog to replay (the restored data ends here)"
echo -e "${CYAN}To fetch it and the binlogs after it: $0 --fetch_binlogs <server the backup came from> (servers: gcloud storage ls $BINLOG_GCP_BUCKET/)${RESET}"
echo

# === What changed with the restore ===
echo -e "${CYAN}Reminders after the restore:${RESET}"
echo -e "  - New server_uuid: auto.cnf is not in the backup, so MySQL generated a new one: $(sed -n 's/^server-uuid=//p' "$DATA_DIR/auto.cnf" 2>/dev/null)"
echo -e "  - New TLS certificates: the *.pem files are not in the backup and were generated again. Clients that verify the server need the new CA."
echo -e "  - A new binary log sequence starts, whatever its numbers (SHOW BINARY LOGS): they can repeat names already in the bucket."
echo -e "  - The binlog chain was stopped: --continuous_binlog_backup fails until a new full backup, then --init_binlog_chain (see its --help)."
echo -e "  - The incremental backup chain was stopped: --xtrabackup_incremental fails until a full backup (--xtrabackup) starts a new chain."
