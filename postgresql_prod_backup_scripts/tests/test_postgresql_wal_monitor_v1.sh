#!/bin/bash

# Tests postgresql_wal_monitor_v1.sh against a mocked PostgreSQL (psql), pgBackRest and runuser, with a real data directory (pg_wal and its
# .ready files), real pgBackRest archive-push logs, real locks and real time limits. No PostgreSQL server, bucket or root needed.
#
# Run on Linux (WSL works):         bash postgresql_prod_backup_scripts/tests/test_postgresql_wal_monitor_v1.sh
# With GNU timeout where the default timeout is uutils (Ubuntu 25.10+, as on WSL Ubuntu 26.04):
#                                    TIMEOUT_BIN=gnutimeout bash postgresql_prod_backup_scripts/tests/test_postgresql_wal_monitor_v1.sh
#
# The script is copied with its paths pointed at a temporary directory and its time limits cut to 1-4 s.
# Each case checks the exit code and the output, plus a condition, and the run ends with a PASS/FAIL count.

set -u

HERE=$(cd "$(dirname "$0")" && pwd)
SRC="$HERE/../postgresql_wal_monitor_v1.sh"
T=$(mktemp -d /tmp/pgwalmontest.XXXX)
PGDATA="$T/pgdata"
mkdir -p "$T/bin" "$T/textfile" "$T/pgbr_log" "$PGDATA/pg_wal/archive_status"
printf '[global]\nrepo1-type=s3\nrepo1-cipher-pass=not-read-by-this-script\n\n[other-stanza]\npg1-path=/wrong/dir\n\n[test-stanza]\npg1-path = %s  \n' "$PGDATA" > "$T/pgbackrest.conf"
# Two WAL segments of pg_wal (16 MB each in PostgreSQL; small files here):
head -c 4096 /dev/zero > "$PGDATA/pg_wal/000000010000000000000029"; head -c 4096 /dev/zero > "$PGDATA/pg_wal/00000001000000000000002A"

# Hung checks, queries and lock holders leave processes behind; kill them at the end.
cleanup(){
    [ -f "$T/pids" ] && xargs -r kill -9 < "$T/pids" 2>/dev/null
    rm -rf "$T"
}
trap cleanup EXIT

bash -n "$SRC" || { echo "FAIL  syntax check of $SRC"; exit 1; }

TB="${TIMEOUT_BIN:-timeout}"
sed -e "s|^PG_BIN_DIR=.*|PG_BIN_DIR=\"$T/bin\"|" \
    -e "s|^PGBACKREST_STANZA=.*|PGBACKREST_STANZA=\"test-stanza\"|" \
    -e "s|^PGBACKREST_CONFIG=.*|PGBACKREST_CONFIG=\"$T/pgbackrest.conf\"|" \
    -e "s|^PGBACKREST_LOG_DIR=.*|PGBACKREST_LOG_DIR=\"$T/pgbr_log\"|" \
    -e "s|^TEXTFILE_COLLECTOR_DIR=.*|TEXTFILE_COLLECTOR_DIR=\"$T/textfile/\"|" \
    -e "s|^STATE_FILE=.*|STATE_FILE=\"$T/monitor.state\"|" \
    -e "s|^LOCK_FILE_PREFIX=.*|LOCK_FILE_PREFIX=\"$T/run\"|" \
    -e "s|^LOG_FILE=.*|LOG_FILE=\"$T/monitor.log\"|" \
    -e 's|^PSQL_TIMEOUT=.*|PSQL_TIMEOUT="1s"|' \
    -e 's|^CHECK_TIMEOUT=.*|CHECK_TIMEOUT="4s"|' \
    -e 's|^VERIFY_TIMEOUT=.*|VERIFY_TIMEOUT="2s"|' \
    -e 's|--kill-after=[0-9]*[sm]|--kill-after=1s|g' \
    -e "s|\([ (]\)timeout --kill-after|\1$TB --kill-after|g" "$SRC" > "$T/monitor.sh"

REPLACED=$(grep -cE "^(PG_BIN_DIR|PGBACKREST_STANZA|PGBACKREST_CONFIG|PGBACKREST_LOG_DIR|TEXTFILE_COLLECTOR_DIR|STATE_FILE|LOCK_FILE_PREFIX|LOG_FILE|PSQL_TIMEOUT|CHECK_TIMEOUT|VERIFY_TIMEOUT)=" "$T/monitor.sh")
[ "$REPLACED" -eq 11 ] && [ "$(grep -c -- "$TB --kill-after=1s" "$T/monitor.sh")" -eq 3 ] && ! grep -q -- "--kill-after=[0-9]*m" "$T/monitor.sh" || {
    echo "FAIL  could not point the script's settings at the test directory (did a variable name change?)"; exit 1; }
sed "s|^TEXTFILE_COLLECTOR_DIR=.*|TEXTFILE_COLLECTOR_DIR=\"/nonexistent/textfile/\"|" "$T/monitor.sh" > "$T/monitor_badtextfile.sh"
sed "s|^STATE_FILE=.*|STATE_FILE=\"/nonexistent/dir/monitor.state\"|" "$T/monitor.sh" > "$T/monitor_badstate.sh"
sed "s|^LOCK_FILE_PREFIX=.*|LOCK_FILE_PREFIX=\"/nonexistent/dir/run\"|" "$T/monitor.sh" > "$T/monitor_badlock.sh"
echo "Testing $SRC with $($TB --version | head -n 1)"
echo


# Mock runuser: only "runuser -u postgres -- command ...", recorded, then the command runs as this user.
cat > "$T/bin/runuser" <<'EOF'
#!/bin/bash
echo "$*" >> "$T/runuser.args"
[ "$1 $2 $3" = "-u postgres --" ] || { echo "mock runuser: unexpected arguments: $*" >&2; exit 2; }
shift 3
exec "$@"
EOF

# Mock psql: answers the script's three queries from variables. PSQL_DOWN fails the connection, PSQL_HANG never answers, SLOTS_FAIL fails
# the slots' query. PG_SLOTS: one line per slot, name|type|active|lost|bytes held|bytes before it is lost (\n between lines; the last
# field empty without max_slot_wal_keep_size, and for a lost slot).
cat > "$T/bin/psql" <<'EOF'
#!/bin/bash
echo "$*" >> "$T/psql.args"
[ -e "/proc/$$/fd/9" ] && echo yes > "$T/psql_has_fd9"
[ -n "${PSQL_HANG:-}" ] && { sleep 600 & echo $! >> "$T/pids"; wait; }
[ -n "${PSQL_DOWN:-}" ] && { echo 'psql: error: connection to server on socket "/run/postgresql/.s.PGSQL.5432" failed: No such file or directory' >&2; exit 2; }
query=""; while [ $# -gt 0 ]; do [ "$1" = -c ] && query="$2"; shift; done
case "$query" in
    *pg_is_in_recovery*) echo "${PG_IN_RECOVERY:-f}";;
    *pg_stat_archiver*) echo "${ARCHIVE_MODE:-on}|${ARCHIVED:-120}|${FAILED:-0}|${LAST_ARCHIVED_MS}|${LAST_FAILED_MS:-0}|${LAST_ARCHIVED_WAL:-00000001000000000000002A}|${LAST_FAILED_WAL:-}|${LSN:-704643072}";;
    *pg_replication_slots*)
        [ -n "${SLOTS_FAIL:-}" ] && { echo "ERROR:  permission denied for view pg_replication_slots" >&2; exit 1; }
        [ -n "${PG_SLOTS:-}" ] && printf '%b\n' "$PG_SLOTS";;
    *) echo "mock psql: unexpected query: $query" >&2; exit 1;;
esac
exit 0
EOF

# Mock pgbackrest: check (CHECK_FAIL, CHECK_SLEEP, CHECK_HANG) and verify (VERIFY_OUTPUT, VERIFY_RC, VERIFY_HANG). It records its
# arguments, and whether it inherited the run lock (fd 9). verify's reports are pgBackRest 2.60.1's, from the lab drill of 2026-11-28.
cat > "$T/bin/pgbackrest" <<'EOF'
#!/bin/bash
echo "$*" >> "$T/pgbackrest.args"
[ -e "/proc/$$/fd/9" ] && echo yes > "$T/pgbackrest_has_fd9"
case " $* " in
    *" check "*)
        touch "$T/check.started"
        [ -n "${CHECK_HANG:-}" ] && { sleep 600 & echo $! >> "$T/pids"; wait; }
        [ -n "${CHECK_SLEEP:-}" ] && sleep "$CHECK_SLEEP"
        [ -n "${CHECK_FAIL:-}" ] && { echo "P00  ERROR: [082]: WAL segment 000000010000000000000031 was not archived before the 60000ms timeout" >&2; exit 82; }
        echo "P00   INFO: check command end: completed successfully"; exit 0;;
    *" verify "*)
        [ -n "${VERIFY_HANG:-}" ] && { sleep 600 & echo $! >> "$T/pids"; wait; }
        printf '%b\n' "${VERIFY_OUTPUT:-stanza: test-stanza\nstatus: ok\n  archiveId: 17-1, total WAL checked: 266, total valid WAL: 266\n    missing: 0, checksum invalid: 0, size invalid: 0, other: 0\n  backup: 20261128-162113F, status: valid, total files checked: 2211, total valid files: 2211\n    missing: 0, checksum invalid: 0, size invalid: 0, other: 0}"
        exit "${VERIFY_RC:-0}";;
esac
echo "mock pgbackrest: unexpected arguments: $*" >&2; exit 2
EOF
printf '#!/bin/bash\necho pg-test-src\n' > "$T/bin/hostname"
chmod +x "$T"/bin/*
NOW_MS=$(( $(date +%s) * 1000 ))
LAST_ARCHIVED_MS=$((NOW_MS - 30000))
export T PATH="$T/bin:$PATH" LAST_ARCHIVED_MS


# run SCRIPT OPTION: one run; its output (without colors) goes to $T/out, its exit code to RC
# The output goes through tee (the log), which can finish a moment after the script, hence the short wait:
run_script(){ local s="$1"; shift; bash "$s" "$@" > "$T/out" 2>&1; RC=$?; sleep 0.3; sed -i 's/\x1b\[[0-9;]*m//g' "$T/out"; cat "$T/out" >> "$T/all_out"; }
run(){ run_script "$T/monitor.sh" "$@"; }

PASSED=0; FAILED=0
# check NAME EXIT [TEXT] [CONDITION]: EXIT "-" skips the exit code, CONDITION is a shell test
check(){
    local name="$1" want_rc="$2" text="${3:-}" cond="${4:-}" problems=""
    [ "$want_rc" = "-" ] || [ "$RC" = "$want_rc" ] || problems+=" exit $RC, expected $want_rc;"
    [ -z "$text" ] || grep -qF -- "$text" "$T/out" || problems+=" output lacks '$text';"
    [ -z "$cond" ] || eval "$cond" || problems+=" failed: $cond;"
    if [ -z "$problems" ]; then
        PASSED=$((PASSED + 1)); echo "PASS  $name"
    else
        FAILED=$((FAILED + 1)); echo "FAIL  $name:$problems"; sed 's/^/        /' "$T/out" | tail -n 15
    fi
}

M="$T/textfile/postgresql_wal_archive.prom"
# metric NAME [LABELS]: its value in the --archive_status file (empty if it is not there)
metric(){ awk -v m="node_postgresql_$1{instance=\"pg-test-src\"${2:-}}" 'index($0, m " ") == 1 {v=$2} END {print v}' "$M" 2>/dev/null; }
run_metric(){ awk -v m="$2{" 'index($0, m) == 1 {v=$2} END {print v}' "$T/textfile/postgresql_$1.prom" 2>/dev/null; }
# Every line of the file is a valid metric (one bad line makes node_exporter drop the whole file), each metric once:
valid_metrics(){ [ -s "$M" ] && ! grep -vqE '^node_postgresql_[a-z_]+\{instance="pg-test-src"(,slot="[a-z0-9_]+",slot_type="[a-z]+")?\} -?[0-9]+$' "$M" && [ -z "$(awk '{print $1}' "$M" | sort | uniq -d)" ]; }
logged(){ grep -c "| pg-test-src | --archive_status =====" "$T/monitor.log" 2>/dev/null; }
ready(){ touch -d "$2" "$PGDATA/pg_wal/archive_status/$1.ready"; }
no_ready(){ rm -f "$PGDATA"/pg_wal/archive_status/*; }
ASYNC_LOG="$T/pgbr_log/test-stanza-archive-push-async.log"
SYNC_LOG="$T/pgbr_log/test-stanza-archive-push.log"
# drop_lines LOG TIME N: N pgBackRest warnings of a dropped WAL file, with other lines around them
drop_lines(){ local i; for i in $(seq "$3"); do
    echo "$2 P00   INFO: pushed WAL file '0000000100000000000000$((10 + i))' to the archive asynchronously" >> "$1"
    echo "$2 P00   WARN: dropped WAL file '0000000100000000000000$((40 + i))' because archive queue exceeded 4GB" >> "$1"; done; }
ms_of(){ echo $(( $(date -d "$1" +%s) * 1000 )); }
wait_for(){ for _ in $(seq 50); do [ -e "$1" ] && return 0; sleep 0.1; done; return 1; }
reset_state(){ rm -f "$T/monitor.state" "$M" "$T"/textfile/*.prom "$T/monitor.log" "$ASYNC_LOG" "$SYNC_LOG"; no_ready; }


echo "--- archive_status: archiving works"
reset_state; run --archive_status
check "first run: exit 0, archiving works, status 0" 0 "Archiving works: the last WAL archived was 00000001000000000000002A" '[ "$(metric wal_archive_status)" = 0 ]'
check "pg_stat_archiver's counters, the last archived time and the WAL position" - "120 archived, 0 failed" '[ "$(metric wal_archive_archived_total)" = 120 ] && [ "$(metric wal_archive_failed_total)" = 0 ] && [ "$(metric wal_archive_last_archived_date)" = "$LAST_ARCHIVED_MS" ] && [ -z "$(metric wal_archive_last_failed_date)" ] && [ "$(metric wal_lsn_bytes)" = 704643072 ]'
check "nothing waiting: 0 files, 0 s; pg_wal size and its disk" - "WAL waiting for pgBackRest: 0 file(s)." '[ "$(metric wal_archive_waiting_files)" = 0 ] && [ "$(metric wal_archive_oldest_waiting_seconds)" = 0 ] && [ "$(metric wal_size_bytes)" -ge 8192 ] && [ "$(metric wal_filesystem_avail_bytes)" -gt 0 ] && [ "$(metric wal_filesystem_size_bytes)" -ge "$(metric wal_filesystem_avail_bytes)" ]'
check "no drops yet, the run's time, no slots" - "Replication slots: none." '[ "$(metric wal_archive_dropped_total)" = 0 ] && [ -z "$(metric wal_archive_last_dropped_date)" ] && [ "$(metric wal_monitor_last_run_date)" -ge "$NOW_MS" ] && ! grep -q wal_slot "$M"'
check "every line is a valid metric, each once" - "" 'valid_metrics'
check "the data directory is the stanza's pg1-path (not another stanza's), psql runs as postgres" - "" 'grep -q "^-u postgres -- $T/bin/psql -X -A -t -F | -c" "$T/runuser.args" && ! grep -q "/wrong/dir" "$T/out"'
check "psql does not inherit the run lock (fd 9)" - "" '[ ! -e "$T/psql_has_fd9" ]'
check "the first run is logged, and its state saved" - "" '[ "$(logged)" = 1 ] && grep -q "^last_state archiving works$" "$T/monitor.state"'
run --archive_status
check "the same state again: printed, not logged" 0 "Archiving works" '[ "$(logged)" = 1 ]'

echo "--- the WAL waiting"
ready 00000001000000000000002B "10 minutes ago"; ready 00000001000000000000002C "5 minutes ago"; ready 00000002.history "1 minute ago"; ready 00000001000000000000002D "now"
touch "$PGDATA/pg_wal/archive_status/000000010000000000000028.done"
run --archive_status
check "4 .ready files (a timeline history file too, not the .done): 4 waiting, the oldest about 600 s" 0 "WAL waiting for pgBackRest: 4 file(s), the oldest for" '[ "$(metric wal_archive_waiting_files)" = 4 ] && [ "$(metric wal_archive_oldest_waiting_seconds)" -ge 599 ] && [ "$(metric wal_archive_oldest_waiting_seconds)" -le 660 ]'
check "WAL waiting is not a change of state: not logged" - "" '[ "$(logged)" = 1 ]'
no_ready

echo "--- archiving fails"
LAST_FAILED_MS=$((NOW_MS - 5000)) LAST_FAILED_WAL=00000001000000000000002B FAILED=7 run --archive_status
check "the last failure is newer than the last success: status 1, logged with the change" 0 "Archiving FAILS: the last failure was 00000001000000000000002B" '[ "$(metric wal_archive_status)" = 1 ] && [ "$(metric wal_archive_failed_total)" = 7 ] && [ "$(metric wal_archive_last_failed_date)" = $((NOW_MS - 5000)) ] && [ "$(logged)" = 2 ] && grep -q "Changed: archiving works -> archiving fails" "$T/monitor.log"'
LAST_FAILED_MS=$((NOW_MS - 5000)) LAST_FAILED_WAL=00000001000000000000002B FAILED=8 run --archive_status
check "still failing: not logged again" 0 "Archiving FAILS" '[ "$(logged)" = 2 ]'
LAST_ARCHIVED_MS=$((NOW_MS - 1000)) LAST_FAILED_MS=$((NOW_MS - 5000)) FAILED=8 run --archive_status
check "archiving works again: status 0, logged" 0 "Archiving works" '[ "$(metric wal_archive_status)" = 0 ] && [ "$(logged)" = 3 ] && grep -q "Changed: archiving fails -> archiving works" "$T/monitor.log"'
ARCHIVE_MODE=off run --archive_status
check "archive_mode off: status 1, logged" 0 "Archiving is off (archive_mode = off)" '[ "$(metric wal_archive_status)" = 1 ] && [ "$(logged)" = 4 ]'
LAST_ARCHIVED_MS=0 LAST_ARCHIVED_WAL=" " ARCHIVED=0 run --archive_status
check "nothing archived yet and no failure (a new cluster): status 0, no last archived time" 0 "no WAL archived yet, and no failure" '[ "$(metric wal_archive_status)" = 0 ] && [ -z "$(metric wal_archive_last_archived_date)" ]'
LAST_ARCHIVED_MS=0 ARCHIVED=0 LAST_FAILED_MS=$((NOW_MS - 5000)) LAST_FAILED_WAL=000000010000000000000001 run --archive_status
check "never archived, and a failure: status 1" 0 "Archiving FAILS" '[ "$(metric wal_archive_status)" = 1 ] && valid_metrics'
LSN="1.5e9" ARCHIVED="n/a" run --archive_status
check "a value that is not a whole number: left out with a warning, the file stays valid" 0 "Unable to read a value for node_postgresql_wal_lsn_bytes (got '1.5e9')" '[ -z "$(metric wal_lsn_bytes)" ] && [ -z "$(metric wal_archive_archived_total)" ] && [ "$(metric wal_archive_status)" = 0 ] && valid_metrics'

echo "--- PostgreSQL does not answer"
ready 00000001000000000000002B "3 minutes ago"
PSQL_DOWN=1 run --archive_status
check "PostgreSQL down: status 1, the reason, logged" 0 "PostgreSQL does not answer (psql: error: connection to server" '[ "$(metric wal_archive_status)" = 1 ] && grep -q "Changed: .* -> no answer" "$T/monitor.log"'
check "PostgreSQL down: the WAL waiting and pg_wal still measured, nothing from PostgreSQL" - "" '[ "$(metric wal_archive_waiting_files)" = 1 ] && [ "$(metric wal_archive_oldest_waiting_seconds)" -ge 179 ] && [ -n "$(metric wal_size_bytes)" ] && [ -z "$(metric wal_archive_archived_total)" ] && [ -z "$(metric wal_lsn_bytes)" ] && valid_metrics'
rm -f "$T/psql.args"; S=$(date +%s); PSQL_HANG=1 run --archive_status; E=$(date +%s)
check "PostgreSQL hangs: stopped by the time limit, only once (no other query tried)" 0 "no answer within 1s" '[ "$(metric wal_archive_status)" = 1 ] && [ "$(wc -l < "$T/psql.args")" = 1 ] && [ $((E - S)) -le 5 ]'
touch "$PGDATA/standby.signal"; cp "$M" "$T/m.before"
PSQL_DOWN=1 run --archive_status
check "PostgreSQL down with standby.signal: a replica, metrics removed, exit 0" 0 "This server is in recovery" '[ ! -e "$M" ]'
rm -f "$PGDATA/standby.signal"; no_ready

echo "--- replicas"
run --archive_status; printf 'x 0\n' > "$T/textfile/postgresql_pgbackrest_check_status.prom"; printf 'x 0\n' > "$T/textfile/postgresql_pgbackrest_verify_age.prom"
L=$(logged); PG_IN_RECOVERY=t run --archive_status
check "on a replica: exit 0, every metrics file of this script removed, logged" 0 "This server is in recovery (a replica, or a point-in-time recovery" '[ -z "$(ls -A "$T/textfile")" ] && [ "$(logged)" = $((L + 1)) ]'
PG_IN_RECOVERY=t run --archive_status
check "still a replica: not logged again" 0 "" '[ "$(logged)" = $((L + 1)) ]'
run --archive_status
check "the primary again: metrics back, logged" 0 "Archiving works" '[ "$(metric wal_archive_status)" = 0 ] && [ "$(logged)" = $((L + 2)) ] && grep -q "Changed: in recovery -> archiving works" "$T/monitor.log"'

echo "--- replication slots"
PG_SLOTS='debezium|logical|0|0|3221225472\nreplica1|physical|1|0|16777216' run --archive_status
check "a series per slot, with the WAL it holds, in use or not, lost or not" 0 "Slot debezium (logical, NOT in use): holds 3.0G of WAL." '[ "$(metric wal_slot_retained_bytes ",slot=\"debezium\",slot_type=\"logical\"")" = 3221225472 ] && [ "$(metric wal_slot_active ",slot=\"debezium\",slot_type=\"logical\"")" = 0 ] && [ "$(metric wal_slot_active ",slot=\"replica1\",slot_type=\"physical\"")" = 1 ] && [ "$(metric wal_slot_lost ",slot=\"replica1\",slot_type=\"physical\"")" = 0 ] && valid_metrics'
check "slots held or not in use are not a change of state" - "Slot replica1 (physical, in use)" '[ "$(logged)" = $((L + 2)) ]'
check "without max_slot_wal_keep_size: no safe_bytes series" - "" '! grep -q wal_slot_safe_bytes "$M"'
PG_SLOTS='debezium|logical|0|0|3221225472|2147483648\nreplica1|physical|1|0|16777216|5352980480' run --archive_status
check "with max_slot_wal_keep_size: the WAL each slot may still fall behind, logged with what it holds" 0 "Slot debezium (logical, NOT in use): holds 3.0G of WAL, 2.0G more before it is lost." '[ "$(metric wal_slot_safe_bytes ",slot=\"debezium\",slot_type=\"logical\"")" = 2147483648 ] && [ "$(metric wal_slot_safe_bytes ",slot=\"replica1\",slot_type=\"physical\"")" = 5352980480 ] && valid_metrics'
PG_SLOTS='debezium|logical|0|0|5905580032|-536870912' run --archive_status
check "past the limit, not yet removed: a negative value, not a change of state" 0 "Slot debezium (logical, NOT in use): holds 5.5G of WAL, past max_slot_wal_keep_size: lost at the next checkpoint." '[ "$(metric wal_slot_safe_bytes ",slot=\"debezium\",slot_type=\"logical\"")" = -536870912 ] && [ "$(metric wal_slot_lost ",slot=\"debezium\",slot_type=\"logical\"")" = 0 ] && [ "$(logged)" = $((L + 2)) ] && valid_metrics'
L=$(logged); PG_SLOTS='debezium|logical|0|1|0|' run --archive_status
check "a lost slot: lost 1, logged, no safe_bytes (PostgreSQL gives none)" 0 "Slot debezium (logical): LOST" '[ "$(metric wal_slot_lost ",slot=\"debezium\",slot_type=\"logical\"")" = 1 ] && ! grep -q wal_slot_safe_bytes "$M" && [ "$(logged)" = $((L + 1)) ] && grep -q "archiving works, slot debezium lost" "$T/monitor.state"'
L=$(logged); PG_SLOTS='replica1|physical|1|1|0|' run --archive_status
check "a lost physical slot its replica streams through again: lost 1, create it again" 0 "Slot replica1 (physical, in use): LOST, it keeps no WAL for its replica (max_slot_wal_keep_size). A replica with restore_command catches up from the archive: drop the slot and create it again." '[ "$(metric wal_slot_lost ",slot=\"replica1\",slot_type=\"physical\"")" = 1 ] && [ "$(metric wal_slot_retained_bytes ",slot=\"replica1\",slot_type=\"physical\"")" = 0 ] && ! grep -q wal_slot_safe_bytes "$M" && [ "$(logged)" = $((L + 1)) ] && valid_metrics'
run --archive_status
check "the slot dropped: its series are gone" 0 "Replication slots: none." '! grep -q wal_slot "$M"'
SLOTS_FAIL=1 run --archive_status
check "the slots cannot be read: a warning, the rest is written" 0 "Unable to read the replication slots (ERROR:  permission denied" '[ "$(metric wal_archive_status)" = 0 ] && valid_metrics'

echo "--- dropped WAL"
reset_state
drop_lines "$ASYNC_LOG" "2026-11-20 03:00:01.100" 3
run --archive_status
check "first run (no state): earlier drops shown with their time, not counted" 0 "happened before this monitor's first run" '[ "$(metric wal_archive_dropped_total)" = 0 ] && [ "$(metric wal_archive_last_dropped_date)" = "$(ms_of "2026-11-20 03:00:01")" ]'
drop_lines "$ASYNC_LOG" "2026-11-28 09:15:02.250" 2
run --archive_status
check "new drops: counted, the newest's time, logged, the hole reported" 0 "pgBackRest DROPPED 2 WAL file(s)" '[ "$(metric wal_archive_dropped_total)" = 2 ] && [ "$(metric wal_archive_last_dropped_date)" = "$(ms_of "2026-11-28 09:15:02")" ] && grep -q "The repository has a HOLE" "$T/monitor.log" && [ "$(logged)" = 2 ]'
check "a drop without a change of state: no 'Changed:' line" - "" '! grep -q "Changed: archiving works -> archiving works" "$T/monitor.log"'
echo "2026-11-28 09:16:00.000 P00   INFO: pushed WAL file '000000010000000000000060' to the archive asynchronously" >> "$ASYNC_LOG"
run --archive_status
check "no new drop lines: the total stays, not logged" 0 "Dropped WAL counted so far: 2" '[ "$(metric wal_archive_dropped_total)" = 2 ] && [ "$(logged)" = 2 ]'
mv "$ASYNC_LOG" "$ASYNC_LOG.1"; drop_lines "$ASYNC_LOG" "2026-11-28 09:20:00.000" 1
run --archive_status
check "a rotated log (new file): read from its start" 0 "pgBackRest DROPPED 1 WAL file(s)" '[ "$(metric wal_archive_dropped_total)" = 3 ]'
mv "$ASYNC_LOG" "$ASYNC_LOG.2"; drop_lines "$ASYNC_LOG" "2026-11-28 09:20:30.000" 4
run --archive_status
check "a rotated log already bigger than the old one: still read from its start (another inode)" 0 "pgBackRest DROPPED 4 WAL file(s)" '[ "$(metric wal_archive_dropped_total)" = 7 ]'
drop_lines "$ASYNC_LOG" "2026-11-28 09:21:00.000" 1; run --archive_status
: > "$ASYNC_LOG"; drop_lines "$ASYNC_LOG" "2026-11-28 09:22:00.000" 2
run --archive_status
check "a truncated log (copytruncate, same file, smaller): read from its start" 0 "pgBackRest DROPPED 2 WAL file(s)" '[ "$(metric wal_archive_dropped_total)" = 10 ]'
drop_lines "$SYNC_LOG" "2026-11-28 09:23:00.000" 1
run --archive_status
check "drops in the archive-push log (archive-async off) count too" 0 "test-stanza-archive-push.log" '[ "$(metric wal_archive_dropped_total)" = 11 ] && [ "$(metric wal_archive_last_dropped_date)" = "$(ms_of "2026-11-28 09:23:00")" ]'
echo "garbage line without a date: dropped WAL file '000000010000000000000070' because archive queue exceeded 4GB" >> "$SYNC_LOG"
run --archive_status
check "a drop line without a date: counted, with this run's time" 0 "" '[ "$(metric wal_archive_dropped_total)" = 12 ] && [ "$(metric wal_archive_last_dropped_date)" -ge "$NOW_MS" ]'
PG_IN_RECOVERY=t run --archive_status; run --archive_status
check "a replica's runs keep how far the logs were read: nothing counted twice" 0 "" '[ "$(metric wal_archive_dropped_total)" = 12 ]'
printf 'garbage\nlast_state\ndropped_total many\nlog:%s x y\n' "$ASYNC_LOG" > "$T/monitor.state"
run --archive_status
check "a damaged state file: no shell error, the total starts again from 0" 0 "Archiving works" '[ "$(metric wal_archive_dropped_total)" = 0 ] && valid_metrics'

echo "--- errors"
cp "$T/pgbackrest.conf" "$T/pgbackrest.conf.saved"; sed -i '/pg1-path = /d' "$T/pgbackrest.conf"
L=$(logged); run --archive_status
check "no pg1-path for the stanza: exit 1, logged" 1 "No pg1-path for stanza test-stanza" '[ "$(logged)" = $((L + 1)) ]'
run --archive_status
check "still no pg1-path: exit 1, not logged again" 1 "No pg1-path" '[ "$(logged)" = $((L + 1)) ]'
rm -f "$T/pgbackrest.conf"; run --archive_status
check "pgbackrest.conf missing: exit 1" 1 "No pg1-path for stanza test-stanza"
mv "$T/pgbackrest.conf.saved" "$T/pgbackrest.conf"
mv "$PGDATA/pg_wal" "$PGDATA/pg_wal.away"; run --archive_status
check "pg_wal not readable: archiving still reported, the error logged" 0 "Unable to read $PGDATA/pg_wal/archive_status" '[ "$(metric wal_archive_status)" = 0 ] && [ -z "$(metric wal_archive_waiting_files)" ] && grep -q "pg_wal not readable" "$T/monitor.state" && valid_metrics'
mv "$PGDATA/pg_wal.away" "$PGDATA/pg_wal"
run_script "$T/monitor_badtextfile.sh" --archive_status
check "metrics folder not writable: exit 1, said so" 1 "Unable to write /nonexistent/textfile//postgresql_wal_archive.prom"
run_script "$T/monitor_badstate.sh" --archive_status
check "state file not writable: said so, the metrics are still written" 0 "Unable to write /nonexistent/dir/monitor.state" '[ "$(metric wal_archive_status)" = 0 ]'
run_script "$T/monitor_badlock.sh" --archive_status
check "run lock file cannot be opened: exit 1" 1 "Unable to open the lock file /nonexistent/dir/run_archive_status.lock"

echo "--- check"
run --check
check "--check passes: status 0, duration, the age of its success" 0 "Saved Success Metrics for pgbackrest check." '[ "$(run_metric pgbackrest_check_status node_postgresql_pgbackrest_check_status)" = 0 ] && [ "$(run_metric pgbackrest_check_status node_postgresql_pgbackrest_check_duration_seconds)" -ge 2 ] && [ "$(run_metric pgbackrest_check_age node_postgresql_last_successful_pgbackrest_check_date)" -ge "$NOW_MS" ]'
check "pgBackRest runs as postgres, check on the stanza, without the run lock" - "" 'grep -q "^-u postgres -- pgbackrest --stanza=test-stanza check$" "$T/runuser.args" && [ ! -e "$T/pgbackrest_has_fd9" ]'
check "every --check run is logged" - "" 'grep -q "| pg-test-src | --check =====" "$T/monitor.log"'
cp "$T/textfile/postgresql_pgbackrest_check_age.prom" "$T/age.before"
CHECK_FAIL=1 run --check
check "--check fails: exit 1, status 1, the age of the last success stays" 1 "pgbackrest check failed" '[ "$(run_metric pgbackrest_check_status node_postgresql_pgbackrest_check_status)" = 1 ] && cmp -s "$T/age.before" "$T/textfile/postgresql_pgbackrest_check_age.prom" && grep -q "was not archived before the 60000ms timeout" "$T/monitor.log"'
S=$(date +%s); CHECK_HANG=1 run --check; E=$(date +%s)
check "--check hangs: stopped by its time limit" 1 "It did not finish within 4s and was stopped." '[ "$(run_metric pgbackrest_check_status node_postgresql_pgbackrest_check_status)" = 1 ] && [ $((E - S)) -le 8 ]'
PG_IN_RECOVERY=t run --check
check "--check on a replica: exit 0, nothing run, metrics removed" 0 "This server is in recovery" '[ ! -e "$T/textfile/postgresql_pgbackrest_check_status.prom" ] && [ ! -e "$T/textfile/postgresql_pgbackrest_check_age.prom" ]'

echo "--- verify"
rm -f "$T/pgbackrest.args"; run --verify
check "--verify passes: --output=text --verbose, status 0, the age of its success" 0 "every backup and WAL file is valid" 'grep -q -- "--stanza=test-stanza --output=text --verbose verify" "$T/pgbackrest.args" && [ "$(run_metric pgbackrest_verify_status node_postgresql_pgbackrest_verify_status)" = 0 ] && [ -n "$(run_metric pgbackrest_verify_age node_postgresql_last_successful_pgbackrest_verify_date)" ]'
check "the report, with what was checked, is in the log" - "" 'grep -q "^status: ok" "$T/monitor.log" && grep -q "total WAL checked: 266" "$T/monitor.log"'
VERIFY_RC=1 VERIFY_OUTPUT='P00  ERROR: [029]: unable to load info file' run --verify
check "--verify exits 1: fails, status 1" 1 "found problems in the repository" '[ "$(run_metric pgbackrest_verify_status node_postgresql_pgbackrest_verify_status)" = 1 ]'
VERIFY_OUTPUT='stanza: test-stanza\nstatus: error\n  archiveId: 17-1, total WAL checked: 320, total valid WAL: 319\n    checksum invalid: 1' run --verify
check "a damaged WAL file: exit 0 and status: error (as in the lab): fails" 1 "found problems in the repository" '[ "$(run_metric pgbackrest_verify_status node_postgresql_pgbackrest_verify_status)" = 1 ]'
VERIFY_OUTPUT='stanza: test-stanza\nstatus: error\n  No usable backup.info file\n  No usable archive.info file' run --verify
check "the bucket unreachable: exit 0 and status: error (as in the lab): fails" 1 "found problems in the repository" '[ "$(run_metric pgbackrest_verify_status node_postgresql_pgbackrest_verify_status)" = 1 ]'
VERIFY_HANG=1 run --verify
check "--verify hangs: stopped by its time limit" 1 "It did not finish within 2s and was stopped."

echo "--- run locks"
run --check
CHECK_SLEEP=3 bash "$T/monitor.sh" --check > "$T/out_a" 2>&1 & A=$!
wait_for "$T/check.started"; rm -f "$T/check.started"
run --archive_status
check "--archive_status runs while a --check runs (each option its own lock)" 0 "Archiving works"
cp "$T/textfile/postgresql_pgbackrest_check_status.prom" "$T/check.before"; run --check
check "a second --check while one runs: refused, metrics untouched" 1 "Another run of --check is still running" 'cmp -s "$T/check.before" "$T/textfile/postgresql_pgbackrest_check_status.prom"'
wait $A; RC=$?; sleep 0.3; cp "$T/out_a" "$T/out"
check "the first --check finishes normally" 0 "Saved Success Metrics for pgbackrest check."
( exec 9> "$T/run_archive_status.lock"; flock 9; sleep 3 ) & H=$!; echo $H >> "$T/pids"; sleep 0.5
L=$(logged); run --archive_status
check "--archive_status while another one runs: refused and logged" 1 "Another run of --archive_status is still running" '[ "$(logged)" = $((L + 1)) ]'
wait $H

echo "--- options"
run;                   check "no option is rejected" 1 "Exactly one argument is required (got 0)"
run --check --verify;  check "two options are rejected" 1 "Exactly one argument is required (got 2)"
run --archive;         check "an unknown option is rejected" 1 "Invalid argument '--archive'"
run --help;            check "--help" 0 "Available Monitor Options"
check "--help, unknown and missing options are not logged" - "" '! grep -qE "\| pg-test-src \| (--help|--archive|) =====" "$T/monitor.log"'
cp "$T/all_out" "$T/out"; RC=-
check "no run printed a shell error" - "" '! grep -nE "unbound variable|Bad file descriptor|command not found|syntax error|ambiguous redirect|integer expression expected|unary operator expected" "$T/all_out"'

echo
echo "$PASSED passed, $FAILED failed"
[ "$FAILED" -eq 0 ]
