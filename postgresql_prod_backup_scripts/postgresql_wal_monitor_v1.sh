#!/bin/bash

# =================================================================================================================================
# BEFORE THE FIRST RUN ON A SERVER: what to set up and what to decide (details in the numbered notes and at the variables below).
#
# Set up:
#  - PostgreSQL 13 or later, archiving through pgBackRest (archive_command = 'pgbackrest --stanza=<stanza> archive-push %p'), with
#    pgBackRest configured and working as for postgresql_backup_v1_aws.sh: /etc/pgbackrest.conf with this cluster's stanza
#    (PGBACKREST_STANZA) and its data directory (pg1-path), and `pgbackrest --stanza=<stanza> check` passing as postgres.
#  - pgBackRest's log files in PGBACKREST_LOG_DIR (log-path), at log-level-file warn or more detailed (the default, info, is fine):
#    a dropped WAL file is reported only there (see 3).
#  - PostgreSQL's client tools of the server's major version in PG_BIN_DIR (psql).
#  - node_exporter reads TEXTFILE_COLLECTOR_DIR (--collector.textfile.directory), for the metrics.
#  - The log rotation: cp postgresql_wal_monitor.logrotate.example /etc/logrotate.d/postgresql_wal_monitor
#  - The cron entries in /etc/cron.d/postgresql_wal_monitor (example in 6).
#
# Decide:
#  - When --check and --verify run (example in 6). --verify reads every backup and WAL file of the repository from the bucket, so its run
#    time and its S3 requests grow with the retention: not at the same time as a full backup (in the lab, a full backup took 71 s
#    instead of 21 s while verify ran). VERIFY_TIMEOUT well above its slowest run.
#  - The alerts (see 5), e.g. how many waiting WAL segments are too many: archive-push-queue-max (4 GB = 256 segments of 16 MB) is where
#    pgBackRest starts dropping them.
# =================================================================================================================================

set -uo pipefail

# Monitor of a primary PostgreSQL server's WAL archiving into pgBackRest's repository, and of the WAL its replication slots hold. (Version 1)
# 1) PostgreSQL hands each finished WAL segment to pgBackRest (archive_command, archive-push), which puts it in its repository in the
#    bucket. Point-in-time recovery needs every WAL segment from the backup it starts from to the moment it recovers to.
#    Three options, each from its own cron entry: --archive_status (every minute), --check (e.g. hourly) and --verify (e.g. weekly).
# 2) --archive_status reads, without touching the repository:
#    - pg_stat_archiver: the last WAL archived and the last one that failed, with their times and counts. Archiving fails while the
#      last failure is newer than the last success (PostgreSQL retries the same segment until it goes through).
#    - The WAL waiting in pg_wal/archive_status (a .ready file for each finished WAL file that pgBackRest has not taken yet): how many,
#      and how long the oldest has waited. An idle server writes no WAL, so its last archived segment can be hours old while nothing
#      is wrong. The oldest waiting segment is 0 when nothing waits.
#    - pg_wal's size, its disk's free space, and the current WAL position (its rate is the WAL written per second).
#    - The replication slots: the WAL each one holds (from its restart_lsn), whether a client is using it, and whether PostgreSQL has
#      invalidated it (lost, past max_slot_wal_keep_size). A slot that nothing reads holds WAL until pg_wal's disk is full, unless
#      max_slot_wal_keep_size is set: then also how much more WAL the server can write before the slot is lost (safe_wal_size). It
#      falls as the slot's client falls behind, and below 0 the slot is past the limit: lost at the next checkpoint. Lab-tested
#      (PostgreSQL 17): a replica whose physical slot was lost catches up from the archive (restore_command) and then streams through
#      the lost slot again, but the slot keeps no WAL for it any more. It stays lost (invalidation_reason) until it is created again.
#    - pgBackRest's logs, for dropped WAL (see 3).
#    The waiting WAL and pg_wal are read from the disk, so they are still reported when PostgreSQL does not answer (e.g. a full pg_wal disk).
# 3) archive-push-queue-max: when more WAL waits than that (the bucket unreachable for a long time), pgBackRest tells PostgreSQL the WAL
#    was archived and DROPS it, so pg_wal cannot fill the disk. PostgreSQL keeps running and pg_stat_archiver counts the segments as
#    archived, but the repository has a hole: no point-in-time recovery across it. Its only trace is a warning in pgBackRest's
#    archive-push logs ("dropped WAL file '...' because archive queue exceeded ..."): the script counts those lines, reading only what is
#    new since its last run (STATE_FILE keeps how far it read each log; a rotated or truncated log is read from its start).
#    Lab-tested (pgBackRest 2.60.1): pgbackrest verify still passes and pgbackrest info shows no gap, so this count is the only sign. Right
#    after a drop archiving even looks fine for a while (nothing waits, the last WAL archived is new) while the bucket is still unreachable.
#    pgBackRest's package rotates its logs weekly with copytruncate: a drop written in the minute before a rotation is only in the rotated
#    copy and is not counted. In an outage pgBackRest drops again each time the queue is full, and those drops are counted.
#    After a drop: fix the archiving, then take a backup at once. Recovery to a moment after the hole needs a backup taken after it, so
#    the moments between the hole and that backup stay lost. The hole stays in the repository until the backups before it expire.
# 4) --check runs pgbackrest check: a restore point and a WAL switch, then it waits until that segment is in the repository. It tests the
#    whole way from PostgreSQL to the bucket (credentials, network, encryption). --verify runs pgbackrest verify: it reads every backup
#    and WAL file in the repository and checks them (checksums, sizes, a backup's missing files). It does not find a hole of dropped WAL
#    (see 3). pgbackrest verify ends with exit 0 also when its report says "status: error" (lab-tested: a damaged WAL file, the bucket
#    unreachable), so the script reads the report too. With --verbose the report also lists what was checked (WAL files, backups), for
#    the log. Both have a time limit (CHECK_TIMEOUT, VERIFY_TIMEOUT).
# 5) Updates node_exporter text collector files for Grafana and the alerts. Status 0 means OK and 1 a failure, as in the backup script.
#    The alerts: node_postgresql_wal_archive_status (archiving fails; over a window, e.g. max_over_time of 10 minutes, since it turns 0
#    for a while right after a drop, see 3), node_postgresql_wal_archive_oldest_waiting_seconds and
#    node_postgresql_wal_archive_waiting_files (falling behind, before archive-push-queue-max is reached), an increase of
#    node_postgresql_wal_archive_dropped_total (a hole in the repository), node_postgresql_wal_slot_retained_bytes with
#    node_postgresql_wal_slot_active (a slot that nothing reads), node_postgresql_wal_slot_safe_bytes (a slot close to being lost, e.g.
#    below 1 GB; only with max_slot_wal_keep_size), node_postgresql_wal_slot_lost, node_postgresql_pgbackrest_check_status
#    and node_postgresql_pgbackrest_verify_status with the age of their last success, and node_postgresql_wal_monitor_last_run_date (the
#    monitor itself has stopped).
# 6) Logs to /var/log/postgresql_wal_monitor.log (with colors). --archive_status runs every minute, so it logs only a change: archiving
#    fails or works again, WAL was dropped, PostgreSQL stops or starts answering, a slot is lost, the server goes into recovery or out of
#    it. Run by hand,
#    it prints what it reads. --check and --verify log every run. Cron's copy of the output goes to /dev/null, e.g. in
#    /etc/cron.d/postgresql_wal_monitor:
#    * * * * * root /opt/scripts/postgresql_wal_monitor_v1.sh --archive_status > /dev/null 2>&1
#    15 * * * * root /opt/scripts/postgresql_wal_monitor_v1.sh --check > /dev/null 2>&1
#    0 6 * * 0 root /opt/scripts/postgresql_wal_monitor_v1.sh --verify > /dev/null 2>&1
#    Each option has its own run lock (flock), so a long --verify never stops --archive_status.
# 7) Only the primary is watched: in recovery (a replica, or a point-in-time recovery not ended yet: pg_is_in_recovery(), or
#    standby.signal when PostgreSQL does not answer) a run removes this script's metrics, since PostgreSQL archives nothing then, and
#    ends with exit 0. The same cron entries can then sit on every server of a cluster. After a failover or a point-in-time recovery,
#    run --check and --verify by hand on the new primary for its first metrics of them.


# Colors for output:
WHITE="\e[1m"
GREEN="\e[32m"
CYAN="\e[36m"
RED="\e[31m"
YELLOW="\e[33m"
RESET="\e[0m"

# Variables:
# PostgreSQL's client tools, of the server's major version:
PG_BIN_DIR="/usr/pgsql-17/bin"
# The pgBackRest stanza of this cluster. Set it before the first run (the value below is the aws-dba-labs lab's):
PGBACKREST_STANZA="postgresql-single"
# pgBackRest's configuration: the cluster's data directory (pg1-path of the stanza) is read from it:
PGBACKREST_CONFIG="/etc/pgbackrest.conf"
# pgBackRest's log files (log-path), where it reports dropped WAL (see 3):
PGBACKREST_LOG_DIR="/var/log/pgbackrest"
TEXTFILE_COLLECTOR_DIR="/var/lib/node_exporter/textfile_collector/"
# How far the script has read pgBackRest's logs, the dropped WAL counted so far, and the last state it logged (see 3 and 6):
STATE_FILE="/var/lib/postgresql_wal_monitor.state"
# Each option's run lock is <prefix>_<option>.lock, e.g. /var/lock/postgresql_wal_monitor_check.lock:
LOCK_FILE_PREFIX="/var/lock/postgresql_wal_monitor"
LOG_FILE="/var/log/postgresql_wal_monitor.log"
# Time limits: each query to PostgreSQL (a server that hangs must not hang the monitor), pgbackrest check (it waits for its WAL segment
# up to pgBackRest's archive-timeout, 1 min by default) and pgbackrest verify (well above node_postgresql_pgbackrest_verify_duration_seconds):
PSQL_TIMEOUT="20s"
CHECK_TIMEOUT="10m"
VERIFY_TIMEOUT="12h"
RUN_TIMESTAMP=$(($(date +%s) * 1000))
# The server's name in the log and in the metrics (instance label):
SERVER_NAME=$(hostname -s)
# The name in the metrics and their files for --check and --verify (set in main): pgbackrest_check or pgbackrest_verify, e.g.
# node_postgresql_pgbackrest_check_status in postgresql_pgbackrest_check_status.prom:
METRICS_NAME=""
# Set while a run reads the state: the data directory, whether PostgreSQL answered, the last query's rows (fields separated by |) or error,
# the messages to print, and the state to compare with the last logged one:
PG_DATA_DIR=""
PG_ANSWERED="no"
PSQL_OUT=""
PSQL_ERROR=""
MESSAGES=()
STATE=""
# The --archive_status metrics, written to a temporary file first:
METRICS_FILE="${TEXTFILE_COLLECTOR_DIR}/postgresql_wal_archive.prom"
METRICS_TMP=""


# Function Help:
show_help() {
    echo "================================================================================================================================="
    echo
    echo -e "${GREEN}Available Monitor Options:${RESET} 🔧"
    echo
    echo -e "  ${CYAN}--archive_status${RESET}  | WAL archiving (pg_stat_archiver, the WAL waiting, dropped WAL), pg_wal and the replication slots."
    echo -e "                    | Run it from cron every minute: it logs only a change."
    echo -e "  ${CYAN}--check${RESET}           | pgbackrest check: a WAL switch, and a wait until that WAL segment is in the repository (e.g. hourly)."
    echo -e "  ${CYAN}--verify${RESET}          | pgbackrest verify: reads and checks every backup and WAL file in the repository (e.g. weekly)."
    echo -e "  ${CYAN}--help${RESET}            | Display this help message."
    echo
    echo -e "  Runs are logged to $LOG_FILE (with colors: less -R $LOG_FILE)."
    echo
    echo "================================================================================================================================="
}


# Function to copy everything this run prints (normal execution and errors, with their colors) to the log file as well as to the screen.
# Each logged run starts with a header line. Read the log with its colors: less -R on the log file.
start_log(){
    exec > >(tee -a "$LOG_FILE") 2>&1
    echo
    echo -e "${CYAN}===== $(date '+%Y-%m-%d %H:%M:%S') | $SERVER_NAME | $1 =====${RESET}"
}


# Function to add a message (color, text) for the end of the run (--archive_status prints them all at once, see 6):
say(){
    MESSAGES+=("${1}${2}${RESET}")
}


# Function to turn a time in ms into a date for the messages:
ms_to_date(){
    date -d "@$(($1 / 1000))" '+%Y-%m-%d %H:%M:%S'
}




# Function to run one query as postgres, with a time limit (PSQL_TIMEOUT). Its rows go to PSQL_OUT (fields separated by |), and the
# reason it failed to PSQL_ERROR. 9>&- keeps the run lock (flock) out of psql:
run_psql(){
    local RC
    PSQL_OUT=$(cd / && timeout --kill-after=5s "$PSQL_TIMEOUT" runuser -u postgres -- "${PG_BIN_DIR}/psql" -X -A -t -F '|' -c "$1" 2>&1 9>&-)
    RC=$?
    [ $RC -eq 0 ] && return 0
    # timeout exits with 124 when it stopped psql, and with 137 when it had to kill it:
    if [ $RC -eq 124 ] || [ $RC -eq 137 ]; then
        PSQL_ERROR="no answer within ${PSQL_TIMEOUT}"
    else
        PSQL_ERROR=$(head -n 1 <<< "${PSQL_OUT:-psql exited with $RC}")
    fi
    PSQL_OUT=""
    return 1
}


# Function to read the cluster's data directory, pg1-path of the stanza, from pgBackRest's configuration (the WAL waiting and pg_wal
# are read from it, on disk):
read_data_dir(){
    PG_DATA_DIR=$(awk -v stanza="[${PGBACKREST_STANZA}]" '
        /^[[:space:]]*\[/ { gsub(/[[:space:]]/, ""); in_stanza = ($0 == stanza); next }
        in_stanza && /^[[:space:]]*pg1-path[[:space:]]*=/ { sub(/^[^=]*=[[:space:]]*/, ""); sub(/[[:space:]]+$/, ""); print; exit }' \
        "$PGBACKREST_CONFIG" 2>/dev/null)
    [ -n "$PG_DATA_DIR" ]
}


# Function to check that this server is the primary: a server in recovery (a replica, a point-in-time recovery) is not watched (see 7).
# When PostgreSQL does not answer (PG_ANSWERED=no), standby.signal in the data directory tells:
check_primary(){
    if run_psql "SELECT pg_is_in_recovery()"; then
        PG_ANSWERED="yes"
        [ "$PSQL_OUT" != "t" ]
    else
        PG_ANSWERED="no"
        [ -z "$PG_DATA_DIR" ] || [ ! -e "${PG_DATA_DIR}/standby.signal" ]
    fi
}


# Function to remove this script's metrics in recovery: PostgreSQL archives nothing then (see 7):
remove_metrics(){
    rm -f "$METRICS_FILE" "${TEXTFILE_COLLECTOR_DIR}"/postgresql_pgbackrest_{check,verify}_{status,age}.prom
}




# Function to read one value from STATE_FILE (empty if there is none). Its lines: a key, a space, the value:
state_get(){
    awk -v key="$1" 'index($0, key " ") == 1 { print substr($0, length(key) + 2); exit }' "$STATE_FILE" 2>/dev/null
}


# Function to save the state for the next run: the state logged last, the dropped WAL counted so far, the time of the newest one, and
# how far each of pgBackRest's logs was read (the temporary file and mv: a run that dies cannot leave half a file):
save_state(){
    { echo "last_state $STATE"
      echo "dropped_total $DROPPED_TOTAL"
      echo "last_dropped_ms $LAST_DROPPED_MS"
      printf '%s' "$LOG_POSITIONS"
    } > "${STATE_FILE}.$$" && mv "${STATE_FILE}.$$" "$STATE_FILE" || {
        rm -f "${STATE_FILE}.$$"
        say "$RED" "Error: Unable to write $STATE_FILE: the next run cannot tell what is new in pgBackRest's logs."; }
}


# Function to add one metric to the --archive_status file. A metric with an empty or non-numeric value makes node_exporter drop the
# whole file, so such a value is left out with a warning. $1 the name after node_postgresql_, $2 the value, $3 more labels:
add_metric(){
    # Only whole numbers. Negative only for a slot past max_slot_wal_keep_size (wal_slot_safe_bytes):
    if [[ "$2" =~ ^-?[0-9]+$ ]]; then
        printf 'node_postgresql_%s{instance="%s"%s} %s\n' "$1" "$SERVER_NAME" "${3:-}" "$2" >> "$METRICS_TMP"
    else
        say "$YELLOW" "Warning: Unable to read a value for node_postgresql_$1 (got '$2'), so it is left out."
    fi
}




# Function to read pg_stat_archiver and the WAL position, into the metrics and STATE (see 2):
read_archiver(){
    local MODE ARCHIVED FAILED LAST_ARCHIVED LAST_FAILED LAST_ARCHIVED_WAL LAST_FAILED_WAL LSN ARCHIVE_STATUS=1

    if [ "$PG_ANSWERED" == "yes" ] && run_psql "SELECT current_setting('archive_mode'), archived_count, failed_count,
            coalesce(floor(extract(epoch FROM last_archived_time) * 1000)::bigint, 0),
            coalesce(floor(extract(epoch FROM last_failed_time) * 1000)::bigint, 0),
            coalesce(last_archived_wal, ''), coalesce(last_failed_wal, ''), pg_wal_lsn_diff(pg_current_wal_lsn(), '0/0')::bigint
            FROM pg_stat_archiver"; then
        IFS='|' read -r MODE ARCHIVED FAILED LAST_ARCHIVED LAST_FAILED LAST_ARCHIVED_WAL LAST_FAILED_WAL LSN <<< "$PSQL_OUT"
        [[ "$LAST_ARCHIVED" =~ ^[0-9]+$ ]] || LAST_ARCHIVED=0
        [[ "$LAST_FAILED" =~ ^[0-9]+$ ]] || LAST_FAILED=0

        if [ "$MODE" == "off" ]; then
            STATE="archive_mode off"
            say "$RED" "Archiving is off (archive_mode = off): PostgreSQL archives no WAL, so no point-in-time recovery after the last backup."
        elif [ "$LAST_FAILED" -gt "$LAST_ARCHIVED" ]; then
            STATE="archiving fails"
            say "$RED" "Archiving FAILS: the last failure was ${LAST_FAILED_WAL} at $(ms_to_date "$LAST_FAILED"), the last WAL archived ${LAST_ARCHIVED_WAL:-none}$( [ "$LAST_ARCHIVED" -gt 0 ] && echo " at $(ms_to_date "$LAST_ARCHIVED")" ). See pgBackRest's logs in ${PGBACKREST_LOG_DIR} and PostgreSQL's log."
        else
            STATE="archiving works"
            ARCHIVE_STATUS=0
            if [ "$LAST_ARCHIVED" -gt 0 ]; then
                say "$GREEN" "Archiving works: the last WAL archived was ${LAST_ARCHIVED_WAL} at $(ms_to_date "$LAST_ARCHIVED")."
            else
                say "$GREEN" "Archiving works: no WAL archived yet, and no failure."
            fi
        fi
        say "$WHITE" "pg_stat_archiver: ${ARCHIVED} archived, ${FAILED} failed (since its statistics were last reset)."

        add_metric wal_archive_archived_total "$ARCHIVED"
        add_metric wal_archive_failed_total "$FAILED"
        [ "$LAST_ARCHIVED" -gt 0 ] && add_metric wal_archive_last_archived_date "$LAST_ARCHIVED"
        [ "$LAST_FAILED" -gt 0 ] && add_metric wal_archive_last_failed_date "$LAST_FAILED"
        add_metric wal_lsn_bytes "$LSN"
    else
        [ "$PG_ANSWERED" == "yes" ] && PG_ANSWERED="no"
        STATE="no answer"
        say "$RED" "PostgreSQL does not answer (${PSQL_ERROR}): archiving cannot be confirmed. The WAL waiting and pg_wal below are read from the disk."
    fi

    add_metric wal_archive_status "$ARCHIVE_STATUS"
}


# Function to read the replication slots: the WAL each one holds, how much more it may hold before it is lost (only with
# max_slot_wal_keep_size), whether a client is using it, whether it is lost (see 2).
# One series per slot (labels slot and slot_type); a slot that is dropped disappears with the next run:
read_slots(){
    local SLOT TYPE ACTIVE LOST RETAINED SAFE LABELS ROOM COUNT=0

    [ "$PG_ANSWERED" == "yes" ] || return 0
    # Lost: wal_status, or invalidation_reason (PostgreSQL 17+, read through to_jsonb so older versions run the same query). A lost
    # physical slot whose replica streams through it again shows wal_status unreserved, but it keeps no WAL: lost, 0 held, and no
    # safe_wal_size. That is NULL without max_slot_wal_keep_size too: then the 6th column is empty.
    if ! run_psql "SELECT slot_name, slot_type, active::int, lost::int,
            CASE WHEN lost THEN 0 ELSE coalesce(pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn), 0) END::bigint,
            CASE WHEN NOT lost THEN safe_wal_size END
            FROM (SELECT s.*, coalesce(wal_status = 'lost' OR to_jsonb(s) ->> 'invalidation_reason' IS NOT NULL, false) AS lost
                  FROM pg_replication_slots s) AS slots ORDER BY 5 DESC, 1"; then
        say "$YELLOW" "Warning: Unable to read the replication slots (${PSQL_ERROR})."
        return 0
    fi

    while IFS='|' read -r SLOT TYPE ACTIVE LOST RETAINED SAFE; do
        [ -n "$SLOT" ] || continue
        COUNT=$((COUNT + 1))
        LABELS=",slot=\"${SLOT}\",slot_type=\"${TYPE}\""
        add_metric wal_slot_retained_bytes "$RETAINED" "$LABELS"
        [ -n "$SAFE" ] && add_metric wal_slot_safe_bytes "$SAFE" "$LABELS"
        add_metric wal_slot_active "$ACTIVE" "$LABELS"
        add_metric wal_slot_lost "$LOST" "$LABELS"
        if [ -z "$SAFE" ]; then
            ROOM=""
        elif [ "$SAFE" -gt 0 ]; then
            ROOM=", $(numfmt --to=iec "$SAFE" 2>/dev/null || echo "${SAFE} bytes") more before it is lost"
        else
            ROOM=", past max_slot_wal_keep_size: lost at the next checkpoint"
        fi
        if [ "$LOST" == "1" ]; then
            # A lost slot is part of the state, so it is logged when it happens:
            STATE+=", slot ${SLOT} lost"
            if [ "$TYPE" == "physical" ]; then
                say "$RED" "Slot ${SLOT} (physical, $( [ "$ACTIVE" == "1" ] && echo "in use" || echo "NOT in use" )): LOST, it keeps no WAL for its replica (max_slot_wal_keep_size). A replica with restore_command catches up from the archive: drop the slot and create it again."
            else
                say "$RED" "Slot ${SLOT} (${TYPE}): LOST, PostgreSQL removed the WAL it needed (max_slot_wal_keep_size). Its client must start again from a new copy."
            fi
        else
            say "$WHITE" "Slot ${SLOT} (${TYPE}, $( [ "$ACTIVE" == "1" ] && echo "in use" || echo "NOT in use" )): holds $(numfmt --to=iec "${RETAINED:-0}" 2>/dev/null || echo "${RETAINED} bytes") of WAL${ROOM}."
        fi
    done <<< "$PSQL_OUT"
    [ "$COUNT" -eq 0 ] && say "$WHITE" "Replication slots: none."
    return 0
}


# Function to read the WAL waiting in pg_wal/archive_status (.ready files: how many, the oldest one's age), pg_wal's size and its
# disk's free space. All from the disk, so this works when PostgreSQL does not answer (see 2):
read_pg_wal(){
    local WAITING OLDEST PG_WAL_SIZE AVAIL SIZE

    if [ ! -d "${PG_DATA_DIR}/pg_wal/archive_status" ]; then
        STATE+=", pg_wal not readable"
        say "$RED" "Error: Unable to read ${PG_DATA_DIR}/pg_wal/archive_status: the WAL waiting and pg_wal cannot be measured."
        return 0
    fi

    read -r WAITING OLDEST <<< "$(find "${PG_DATA_DIR}/pg_wal/archive_status" -maxdepth 1 -name '*.ready' -printf '%T@\n' 2>/dev/null | \
        awk -v now="$(date +%s)" 'NR == 1 || $1 < oldest { oldest = $1 }
            END { age = (NR ? int(now - oldest) : 0); print NR, (age > 0 ? age : 0) }')"
    add_metric wal_archive_waiting_files "$WAITING"
    add_metric wal_archive_oldest_waiting_seconds "$OLDEST"

    # The trailing / follows pg_wal when it is a link to another disk:
    PG_WAL_SIZE=$(du -sb "${PG_DATA_DIR}/pg_wal/" 2>/dev/null | cut -f 1)
    read -r AVAIL SIZE <<< "$(df -B1 --output=avail,size "${PG_DATA_DIR}/pg_wal/" 2>/dev/null | tail -n 1)"
    add_metric wal_size_bytes "$PG_WAL_SIZE"
    add_metric wal_filesystem_avail_bytes "$AVAIL"
    add_metric wal_filesystem_size_bytes "$SIZE"

    say "$WHITE" "WAL waiting for pgBackRest: ${WAITING} file(s)$( [ "${WAITING:-0}" -gt 0 ] && echo ", the oldest for ${OLDEST} s" )."
    say "$WHITE" "pg_wal: $(numfmt --to=iec "${PG_WAL_SIZE:-0}" 2>/dev/null), its disk: $(numfmt --to=iec "${AVAIL:-0}" 2>/dev/null) free of $(numfmt --to=iec "${SIZE:-0}" 2>/dev/null)."
}


# Function to count the WAL that pgBackRest dropped (see 3): the new "dropped WAL file" lines in its archive-push logs since the last run.
# A log with another inode (rotated) or smaller than before (truncated) is read from its start. Only what the log held when its size
# was read is read, so the next run starts exactly there. Sets NEW_DROPS, DROPPED_TOTAL, LAST_DROPPED_MS and LOG_POSITIONS:
scan_dropped_wal(){
    local LOG INODE SIZE OLD_INODE OLD_SIZE DROPS NEWEST POSITIONS=""

    NEW_DROPS=0
    for LOG in "${PGBACKREST_LOG_DIR}/${PGBACKREST_STANZA}-archive-push-async.log" "${PGBACKREST_LOG_DIR}/${PGBACKREST_STANZA}-archive-push.log"; do
        [ -f "$LOG" ] || continue
        read -r INODE SIZE <<< "$(stat -c '%i %s' "$LOG" 2>/dev/null)"
        [[ "${SIZE:-}" =~ ^[0-9]+$ ]] || continue
        read -r OLD_INODE OLD_SIZE <<< "$(state_get "log:${LOG}")"
        if [ "${OLD_INODE:-}" != "$INODE" ] || ! [[ "${OLD_SIZE:-}" =~ ^[0-9]+$ ]] || [ "$OLD_SIZE" -gt "$SIZE" ]; then
            OLD_SIZE=0
        fi

        DROPS=$(tail -c +"$((OLD_SIZE + 1))" "$LOG" 2>/dev/null | head -c "$((SIZE - OLD_SIZE))" | grep -a "dropped WAL file")
        if [ -n "$DROPS" ]; then
            NEW_DROPS=$((NEW_DROPS + $(wc -l <<< "$DROPS")))
            # The newest one's time, from its log line (pgBackRest starts each line with the date and time), else this run's:
            NEWEST=$(date -d "$(tail -n 1 <<< "$DROPS" | awk '{ print $1, $2 }')" +%s 2>/dev/null) || NEWEST=$(date +%s)
            [ $((NEWEST * 1000)) -gt "$LAST_DROPPED_MS" ] && LAST_DROPPED_MS=$((NEWEST * 1000))
            say "$RED" "pgBackRest DROPPED $(wc -l <<< "$DROPS") WAL file(s) (${LOG}). The newest: $(tail -n 1 <<< "$DROPS")"
        fi
        POSITIONS+="log:${LOG} ${INODE} ${SIZE}"$'\n'
    done
    LOG_POSITIONS="$POSITIONS"

    if [ "$NEW_DROPS" -gt 0 ]; then
        if [ "$STATE_FOUND" == "yes" ]; then
            DROPPED_TOTAL=$((DROPPED_TOTAL + NEW_DROPS))
            say "$RED" "The repository has a HOLE: no point-in-time recovery across it. Fix the archiving, then take a backup at once (see 3)."
        else
            # The first run (no STATE_FILE, or a damaged one) found drops from before: shown with their time, not counted, so an alert on
            # an increase of the total does not fire for them:
            say "$YELLOW" "These drops happened before this monitor's first run: they are not counted in node_postgresql_wal_archive_dropped_total."
        fi
    fi
}


# Function for --archive_status (see 2 and 6): reads everything into the metrics file, logs the run only when the state changed or WAL
# was dropped, prints the messages, saves the state. Exit 0 once the metrics are written, whatever they show:
archive_status(){
    local LAST_STATE RC=0

    LAST_STATE=$(state_get last_state)
    # No STATE_FILE, or a damaged one: like a first run (see scan_dropped_wal):
    DROPPED_TOTAL=$(state_get dropped_total)
    if [[ "$DROPPED_TOTAL" =~ ^[0-9]+$ ]]; then STATE_FOUND="yes"; else STATE_FOUND="no"; DROPPED_TOTAL=0; fi
    LAST_DROPPED_MS=$(state_get last_dropped_ms); [[ "$LAST_DROPPED_MS" =~ ^[0-9]+$ ]] || LAST_DROPPED_MS=0
    # Kept as they are when this run does not read the logs (in recovery, no data directory):
    LOG_POSITIONS=$(grep '^log:' "$STATE_FILE" 2>/dev/null); [ -n "$LOG_POSITIONS" ] && LOG_POSITIONS+=$'\n'
    NEW_DROPS=0

    if ! read_data_dir; then
        STATE="no data directory"
        say "$RED" "Error: No pg1-path for stanza ${PGBACKREST_STANZA} in ${PGBACKREST_CONFIG}: nothing can be measured."
        RC=1
    elif ! check_primary; then
        STATE="in recovery"
        remove_metrics
        say "$YELLOW" "-- This server is in recovery (a replica, or a point-in-time recovery not ended yet): only the primary is watched. This script's metrics are removed. --"
    else
        METRICS_TMP="${METRICS_FILE}.$$"
        if ! : > "$METRICS_TMP" 2>/dev/null; then
            STATE="metrics not writable"
            say "$RED" "Error: Unable to write ${METRICS_TMP}: no metrics."
            RC=1
        else
            read_archiver
            read_slots
            read_pg_wal
            scan_dropped_wal
            add_metric wal_archive_dropped_total "$DROPPED_TOTAL"
            [ "$LAST_DROPPED_MS" -gt 0 ] && add_metric wal_archive_last_dropped_date "$LAST_DROPPED_MS"
            [ "$DROPPED_TOTAL" -gt 0 ] && say "$YELLOW" "Dropped WAL counted so far: ${DROPPED_TOTAL}, the newest at $(ms_to_date "$LAST_DROPPED_MS")."
            add_metric wal_monitor_last_run_date "$RUN_TIMESTAMP"

            # Rename the temporary file atomically. This avoids the node exporter seeing half a file:
            mv "$METRICS_TMP" "$METRICS_FILE"
        fi
    fi

    save_state
    if [ "$STATE" != "$LAST_STATE" ] || [ "$NEW_DROPS" -gt 0 ]; then
        start_log "--archive_status"
        [ -n "$LAST_STATE" ] && [ "$STATE" != "$LAST_STATE" ] && echo -e "${YELLOW}Changed: ${LAST_STATE} -> ${STATE}${RESET}"
    fi
    local MESSAGE
    for MESSAGE in "${MESSAGES[@]}"; do echo -e "$MESSAGE"; done
    return $RC
}




# Function for pgbackrest check (see 4): a restore point and a WAL switch, then a wait until that WAL segment is in the repository.
# timeout stops a check that hangs, --kill-after kills it if it ignores the stop signal, and 9>&- keeps the run lock out of pgBackRest:
pgbackrest_check(){
    if command -v pgbackrest >/dev/null 2>&1; then
        echo -e "${YELLOW}Starting pgbackrest check (stanza ${PGBACKREST_STANZA}) ${RESET}"
        START_RUN="$(date +%s)"

        cd / && timeout --kill-after=1m "$CHECK_TIMEOUT" runuser -u postgres -- pgbackrest --stanza="${PGBACKREST_STANZA}" check 9>&-
        CHECK_EXIT_CODE=$?

        END_RUN="$(date +%s)"
        if [ $CHECK_EXIT_CODE -ne 0 ]; then
            echo -e "${RED}pgbackrest check failed: WAL does not reach the repository, or pgBackRest is not configured correctly.${RESET}"
            if [ $CHECK_EXIT_CODE -eq 124 ] || [ $CHECK_EXIT_CODE -eq 137 ]; then
                echo -e "${RED}It did not finish within ${CHECK_TIMEOUT} and was stopped.${RESET}"
            fi
            return 1
        fi

        DURATION_RUN="$(( ($END_RUN - $START_RUN) + 2 ))"
        echo -e "${GREEN}pgbackrest check passed: the WAL segment reached the repository.${RESET}"
        echo -e "${YELLOW}Duration in Seconds:${RESET} $(($END_RUN - $START_RUN))"
        return 0
    else
        echo -e "${RED}pgBackRest is not installed.${RESET}"
        return 1
    fi
}


# Function for pgbackrest verify (see 4): reads and checks every backup and WAL file in the repository. It fails on a non-zero exit, and
# also on "status: error" in its report: pgbackrest verify ends with exit 0 then (lab-tested). --verbose prints the report on success too:
pgbackrest_verify(){
    if command -v pgbackrest >/dev/null 2>&1; then
        echo -e "${YELLOW}Starting pgbackrest verify (stanza ${PGBACKREST_STANZA}): every backup and WAL file of the repository ${RESET}"
        START_RUN="$(date +%s)"

        local VERIFY_OUTPUT
        VERIFY_OUTPUT=$(cd / && timeout --kill-after=1m "$VERIFY_TIMEOUT" runuser -u postgres -- \
            pgbackrest --stanza="${PGBACKREST_STANZA}" --output=text --verbose verify 2>&1 9>&-)
        VERIFY_EXIT_CODE=$?
        printf '%s\n' "$VERIFY_OUTPUT"

        END_RUN="$(date +%s)"
        if [ $VERIFY_EXIT_CODE -ne 0 ] || grep -qiE '^[[:space:]]*status:[[:space:]]*error' <<< "$VERIFY_OUTPUT"; then
            echo -e "${RED}pgbackrest verify found problems in the repository, or could not run (see above and ${PGBACKREST_LOG_DIR}).${RESET}"
            if [ $VERIFY_EXIT_CODE -eq 124 ] || [ $VERIFY_EXIT_CODE -eq 137 ]; then
                echo -e "${RED}It did not finish within ${VERIFY_TIMEOUT} and was stopped.${RESET}"
            fi
            return 1
        fi

        DURATION_RUN="$(( ($END_RUN - $START_RUN) + 2 ))"
        echo -e "${GREEN}pgbackrest verify: every backup and WAL file is valid.${RESET}"
        echo -e "${YELLOW}Duration in Seconds:${RESET} $(($END_RUN - $START_RUN))"
        return 0
    else
        echo -e "${RED}pgBackRest is not installed.${RESET}"
        return 1
    fi
}


# Function to save the --check / --verify metrics in case of SUCCESS (METRICS_NAME: pgbackrest_check or pgbackrest_verify), with the time
# of this success (ms) in a separate prom. file: its age on the dashboards:
save_run_metrics_success() {
    printf "node_postgresql_${METRICS_NAME}_status{instance=\"$SERVER_NAME\"} 0\n" > "$TEXTFILE_COLLECTOR_DIR/postgresql_${METRICS_NAME}_status.prom.$$"
    printf "node_postgresql_${METRICS_NAME}_duration_seconds{instance=\"$SERVER_NAME\"} $DURATION_RUN\n" >> "$TEXTFILE_COLLECTOR_DIR/postgresql_${METRICS_NAME}_status.prom.$$"

    # Rename the temporary file atomically.
    # This avoids the node exporter seeing half a file.
    mv "$TEXTFILE_COLLECTOR_DIR/postgresql_${METRICS_NAME}_status.prom.$$" \
       "$TEXTFILE_COLLECTOR_DIR/postgresql_${METRICS_NAME}_status.prom"
    printf "node_postgresql_last_successful_${METRICS_NAME}_date{instance=\"$SERVER_NAME\"} $RUN_TIMESTAMP\n" > "$TEXTFILE_COLLECTOR_DIR/postgresql_${METRICS_NAME}_age.prom"
}


# Function to save the --check / --verify metrics in case of FAILURE (the age of the last success stays):
save_run_metrics_failure() {
    printf "node_postgresql_${METRICS_NAME}_status{instance=\"$SERVER_NAME\"} 1\n" > "$TEXTFILE_COLLECTOR_DIR/postgresql_${METRICS_NAME}_status.prom.$$"
    printf "node_postgresql_${METRICS_NAME}_duration_seconds{instance=\"$SERVER_NAME\"} 1\n" >> "$TEXTFILE_COLLECTOR_DIR/postgresql_${METRICS_NAME}_status.prom.$$"

    # Rename the temporary file atomically.
    # This avoids the node exporter seeing half a file.
    mv "$TEXTFILE_COLLECTOR_DIR/postgresql_${METRICS_NAME}_status.prom.$$" \
       "$TEXTFILE_COLLECTOR_DIR/postgresql_${METRICS_NAME}_status.prom"
}




function main() {
    if [ $# -ne 1 ]; then
        echo
        echo -e "${RED}Error: Exactly one argument is required (got $#).${RESET}"
        show_help
        exit 1
    fi

    # Each option has its own run lock, released automatically when the script exits: a run that finds it taken fails without touching
    # the metrics (the run that holds it writes its own). --check and --verify log every run; --archive_status logs these errors too.
    # In recovery the run ends with exit 0, without metrics (see 7). --help and invalid options are not logged:
    case "$1" in
        --archive_status|--check|--verify)
            [ "$1" != "--archive_status" ] && start_log "$1"

            exec 9> "${LOCK_FILE_PREFIX}_${1#--}.lock" || {
                [ "$1" == "--archive_status" ] && start_log "$1"
                echo -e "${RED}Error: Unable to open the lock file ${LOCK_FILE_PREFIX}_${1#--}.lock.${RESET}"
                exit 1; }

            if ! flock -n 9; then
                [ "$1" == "--archive_status" ] && start_log "$1"
                echo -e "${RED}Error: Another run of $1 is still running (it holds ${LOCK_FILE_PREFIX}_${1#--}.lock), so this one does not start.${RESET}"
                exit 1
            fi
            ;;
    esac

    case "$1" in
        --archive_status)
            archive_status || exit 1
            ;;
        --check|--verify)
            METRICS_NAME="pgbackrest_${1#--}"
            read_data_dir
            if ! check_primary; then
                remove_metrics
                echo -e "${YELLOW}-- This server is in recovery (a replica, or a point-in-time recovery not ended yet): only the primary is watched. This script's metrics are removed. --${RESET}"
                exit 0
            fi
            if [ "$1" == "--check" ]; then pgbackrest_check; else pgbackrest_verify; fi
            if [ $? -eq 0 ]; then
                save_run_metrics_success
                echo -e "${GREEN}Saved Success Metrics for pgbackrest ${1#--}.${RESET}"
            else
                save_run_metrics_failure
                echo -e "${RED}Saved Failure Metrics for pgbackrest ${1#--}!${RESET}"
                exit 1
            fi
            ;;
        --help)
            show_help
            ;;
        *)
            echo
            echo -e "${RED}Error: Invalid argument '$1'.${RESET}"
            show_help
            exit 1
            ;;
    esac
}

main "$@"
