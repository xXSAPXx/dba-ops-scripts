# MySQL restore script: workflow

How [`mysql_restore_v2.sh`](mysql_restore_v2.sh) (GCP) and [`mysql_restore_v2_aws.sh`](mysql_restore_v2_aws.sh) (AWS) work: the same logic, with different cloud commands. They restore the encrypted backups of [`mysql_backup_v3.sh`](../mysql_prod_backup_scripts/mysql_backup_v3.sh) and fetch the binlogs of [`mysql_binlog_backup_v2.sh`](../mysql_prod_backup_scripts/mysql_binlog_backup_v2.sh). [`mysql_restore.sh`](mysql_restore.sh) stays for the old unencrypted backups.

The diagrams leave the cloud out: **bucket** is the GCS or S3 bucket, and **secret store** is where the encryption key is kept (GCP Secret Manager or AWS Secrets Manager). What to set up before the first run is at the top of the script.

| Command | What it does |
|---|---|
| `mysql_restore_v2.sh <full> [<incremental> ...]` | **Replaces the datadir** with the backups, then starts MySQL closed to clients. |
| `mysql_restore_v2.sh --local <full> [<incremental> ...]` | The same, but reads the full backup from `/backup` instead of the bucket. Its incrementals still come from the bucket. A full taken with `--xtrabackup_local` works too, but without incrementals: the ones in the bucket belong to the last uploaded full. |
| `mysql_restore_v2.sh --fetch_binlogs <server>` | After that restore: fetches the binlogs and prints how to replay them. MySQL is not touched, and a DBA runs the replay by hand. |
| `mysql_restore_v2.sh <archive>.tar.xbcrypt` | Fetches a MySQL Shell archive and prints how to load it. MySQL is not touched. |

## 1. One run

Red: the run ends with exit 1, and MySQL has not been touched.

```mermaid
%%{init: {"flowchart": {"wrappingWidth": 400}}}%%
flowchart TD
    START(["A person runs the script"]) --> ARGS{"Right arguments?"}
    ARGS -->|"no"| USAGE["Print the error and the help (--help)"]:::fail
    ARGS -->|"yes"| LOG["Start the log /var/log/mysql/mysql_restore.log, with a header line:<br/>a new log for a restore or a MySQL Shell fetch,<br/>the bottom of the restore's log for --fetch_binlogs"]
    LOG --> WHICH{"What was given?"}
    WHICH -->|"a full backup and<br/>its incrementals"| XCHECK["Check: the tools, the names,<br/>their time order, all in the bucket<br/>(with --local, the full backup in /backup)"]
    WHICH -->|"--fetch_binlogs server"| BCHECK["Check: the tools, an XtraBackup restore in the datadir,<br/>no folder from an earlier fetch.<br/>Print where the replay starts: binlog, position, backup end, GTIDs.<br/>Check: one unbroken binlog sequence in the bucket"]
    WHICH -->|"a MySQL Shell archive"| SCHECK["Check: given alone, xbcrypt,<br/>no folder from an earlier fetch, in the bucket"]
    XCHECK -->|"failed"| F1["Fail"]:::fail
    BCHECK -->|"failed"| F2["Fail"]:::fail
    SCHECK -->|"failed"| F3["Fail"]:::fail
    XCHECK -->|"ok"| KEY["Read the encryption key from the secret store<br/>into a file on the RAM disk (/dev/shm)"]
    BCHECK -->|"ok"| KEY
    SCHECK -->|"ok"| KEY
    KEY -->|"failed"| F4["Fail"]:::fail
    KEY -->|"full and incrementals"| X(["Diagram 2"]):::ok
    KEY -->|"--fetch_binlogs"| B(["Diagram 3"]):::ok
    KEY -->|"MySQL Shell archive"| S(["Diagram 4"]):::ok

    classDef fail fill:#ffebe9,stroke:#cf222e,color:#1f2328
    classDef ok fill:#dafbe1,stroke:#1a7f37,color:#1f2328
```

The key file is removed however the script ends. The key is never printed or written to the log.

## 2. The XtraBackup restore

A failure from "Stop mysqld" on leaves MySQL stopped and the datadir incomplete. The script says so: fix the error and run it again.

```mermaid
%%{init: {"flowchart": {"wrappingWidth": 400}}}%%
flowchart TD
    START(["From diagram 1"]) --> STOP["Stop mysqld"]
    STOP --> WIPE["Delete everything in the datadir,<br/>binlogs not in the bucket yet included"]
    WIPE --> STATES["Delete both chain states:<br/>incremental and binlog"]
    STATES --> FULL["Full backup: stream from the bucket (on GCP in parallel parts,<br/>see below) or, with --local, from /backup. Decrypted and<br/>decompressed on the way (xbstream), into the datadir"]
    FULL --> PREP["Prepare (--use-memory=PREPARE_MEMORY),<br/>with --apply-log-only if incrementals follow"]
    PREP --> POS1["Print how long it took (fetch + extract, prepare)<br/>and the binlog position it reached"]
    POS1 --> MORE{"Another incremental?"}
    MORE -->|"yes"| INC["Stream it from the bucket into INCREMENTAL_DIR (on GCP in<br/>parallel parts), decrypted and decompressed on the way"]
    INC --> APPLY["Apply it to the datadir,<br/>with --apply-log-only unless it is the last"]
    APPLY --> RMINC["Delete INCREMENTAL_DIR"]
    RMINC --> POS2["Print how long it took (fetch + extract, apply)<br/>and the binlog position it reached"]
    POS2 --> MORE
    MORE -->|"no"| RMKEY["Delete the key file"]
    RMKEY --> DIRS["Create relaylog, doublebuff, binlog and log,<br/>chown to mysql, restorecon"]
    DIRS --> CLOSED["Start mysqld CLOSED:<br/>--skip-networking --skip-replica-start --event-scheduler=OFF"]
    CLOSED -->|"did not start"| F1["Fail"]:::fail
    CLOSED --> GOT{"mysqld really has<br/>--skip-networking?"}
    GOT -->|"no: /etc/sysconfig/mysql overrode it"| F2["Stop mysqld, fail:<br/>never left open by mistake"]:::fail
    GOT -->|"yes"| DONE(["Print: how long each backup took, MySQL is closed,<br/>the next binlog to replay, what changed"]):::ok

    classDef fail fill:#ffebe9,stroke:#cf222e,color:#1f2328
    classDef ok fill:#dafbe1,stroke:#1a7f37,color:#1f2328
```

Each incremental is extracted, applied and deleted before the next one, so `INCREMENTAL_DIR` never holds more than one.

Each step prints how long it took and the position it reached, and the end sums the durations up, for example:

```
Full backup: fetch + extract: 0h 41m 12s, prepare: 0h 6m 3s
Full backup reached: mysql-bin.000150, position 4571 (backup ended 2026-11-02 03:12:44)
Incremental 1 of 2: fetch + extract: 0h 3m 10s, apply: 0h 1m 2s
Incremental backup 1 of 2 reached: mysql-bin.000171, position 982 (backup ended 2026-11-03 01:40:10)
Incremental 2 of 2: fetch + extract: 0h 2m 55s, apply: 0h 0m 58s
Incremental backup 2 of 2 reached: mysql-bin.000190, position 1337 (backup ended 2026-11-04 01:38:52)
...
Restore Completed - ⏳ Total restore duration: 0h 56m 40s

How long each backup took:
  - Full backup: fetch + extract: 0h 41m 12s, prepare: 0h 6m 3s
  - Incremental 1 of 2: fetch + extract: 0h 3m 10s, apply: 0h 1m 2s
  - Incremental 2 of 2: fetch + extract: 0h 2m 55s, apply: 0h 0m 58s
...
Next binlog to replay (the restored data ends here): mysql-bin.000190, position 1337 (backup ended 2026-11-04 01:38:52)
```

The replay starts inside that same binlog, not the one after it.

### The parallel download (GCP only)

One `gcloud storage cat` is a single stream, slower than `xbstream` (the XtraBackup tool that unpacks the backup) can read. So `mysql_restore_v2.sh` cuts each XtraBackup backup into parts of 256 MB, downloads 8 of them at the same time, and passes them to `xbstream` **in the right order**. `xbstream` sees one normal download and doesn't know there were parts. In a test with a 5.1 GB file in GCS, one stream reached 184-230 MB/s and the parts 419-529 MB/s.

The AWS script doesn't need this: `aws s3 cp` already downloads in parallel by itself.

```
8 downloads at once                 RAM disk (/dev/shm)           main loop, one part at a time

gcloud: part 200  ── writes ──►  file "200"  (complete)  ──►  cat 200 ──┐
gcloud: part 201  ── writes ──►  file "201"  (complete)       waits     ├──►  pipe  ──►  xbstream
gcloud: part 202  ── writes ──►  file "202"  (half done)      waits     │
   ...                                                                  │
gcloud: part 207  ── writes ──►  file "207"  (half done)      waits   ──┘
```

The life of one part, for example part 200:

1. The main loop (`download_backup`) starts a background process for it (`download_part`).
2. The process downloads its 256 MB into a file on the RAM disk, checks the file's size, and ends. If that fails, it tries again, up to 3 times.
3. The file waits until parts 0-199 have been passed on.
4. The main loop sends it into the pipe to `xbstream` (`cat`), and deletes it.
5. That frees a place, so the main loop starts part 208.

The same from start to end, for a small backup of 5 parts with 3 at a time:

| Step | Pass on the oldest part | Start the next part |
|---|---|---|
| 0 | | part 0 |
| 1 | | part 1 |
| 2 | | part 2: now 3 are running |
| 3 | wait for part 0, pass it on, delete it | part 3 |
| 4 | wait for part 1, pass it on, delete it | part 4: the last one |
| 5 | wait for part 2, pass it on, delete it | |
| 6 | wait for part 3, pass it on, delete it | |
| 7 | wait for part 4, pass it on, delete it | |

- **How many parts:** the size of the backup in the bucket divided by the part size, rounded up. A 9.1 GB backup has 35 parts, and a 2 TB one about 7,450. The 8 is only how many exist at the same time.
- **Where the parts are joined:** in the pipe. There is never one big file in RAM: the first byte of part 201 follows the last byte of part 200, as in the original backup.
- **Why the downloads don't write into the pipe themselves:** 8 processes writing at once would mix their bytes. Only the main loop writes, so the order is always right, even if part 202 is ready before part 200.
- **How much RAM:** at most 8 x 256 MB = 2 GB of `/dev/shm`, for any backup size. If `xbstream` is slow, the main loop waits for it and no new part starts.
- **The settings:** `DOWNLOAD_PARTS` and `DOWNLOAD_PART_SIZE`, at the top of the script. Parts of 512 MB were 15-20% faster in the same test, and need 4 GB.
- **Not for everything:** MySQL Shell archives and binlogs are still downloaded as one stream.

What happens if something goes wrong:

| Problem | Result |
|---|---|
| A part fails, or is too short | It is downloaded again. After 3 failed tries, the restore stops with an error. |
| The backup is replaced in the bucket during the download | The restore stops with an error: every part is asked for from the same version of the file (its `generation`). |
| The parts arrive swapped, repeated or damaged | `xbstream` stops with an error, before the prepare: every block in the backup has its position and a checksum. |
| The restore fails or is stopped | The downloads are stopped and the part files deleted. The backup in the bucket is not touched, so run the restore again. |

The size checks matter: `xbstream` gives no error for a backup that ends too early exactly between two of its blocks, and the prepare doesn't always notice it either.

## 3. Fetching the binlogs, and the replay by hand

Blue: a DBA does this by hand. The script ends before it.

```mermaid
%%{init: {"flowchart": {"wrappingWidth": 400}}}%%
flowchart TD
    START(["From diagram 1"]) --> DIR["Create /backup/restore_binlogs,<br/>readable by root only"]
    DIR --> NEXT{"Next binlog?"}
    NEXT -->|"yes"| GET["Stream it from the bucket, decrypted on the way"]
    GET -->|"failed"| F1["Delete the whole folder, fail:<br/>an incomplete set must not be replayed"]:::fail
    GET -->|"ok"| NEXT
    NEXT -->|"no more"| ENDG["Read the GTIDs in the last binlog (mysqlbinlog):<br/>where the replay ends"]
    ENDG -->|"unreadable"| F2["Fail: the binlogs stay, check them"]:::fail
    ENDG -->|"ok"| PRINT(["Print the GTID check, the faster setting, the replay command,<br/>the stop options and the progress command. The script ends"]):::ok
    PRINT --> GTID["The GTIDs in the backup and on the server must match"]:::dba
    GTID --> FIND["Find where to stop:<br/>mysqlbinlog --base64-output=decode-rows --verbose"]:::dba
    FIND --> FAST["SET GLOBAL innodb_flush_log_at_trx_commit = 2"]:::dba
    FAST --> REPLAY["Replay: mysqlbinlog --disable-log-bin ... | mysql --binary-mode<br/>(progress in a second terminal: watch ... GTID_SUBTRACT)"]:::dba
    REPLAY --> DIED{"Did the replay die?"}:::dba
    DIED -->|"yes: fix the cause"| REPLAY
    DIED -->|"no"| CHECK["Check the data"]:::dba
    CHECK --> OPEN["systemctl restart mysqld: MySQL opens"]:::dba

    classDef fail fill:#ffebe9,stroke:#cf222e,color:#1f2328
    classDef ok fill:#dafbe1,stroke:#1a7f37,color:#1f2328
    classDef dba fill:#ddf4ff,stroke:#0969da,color:#1f2328
```

- **Which binlogs:** from the binlog the restored data ended in, taken from the datadir's `xtrabackup_binlog_info`. So use it right after an XtraBackup restore: a server that has moved on since then still has the old file, and the GTID check shows the difference.
- **Which date folders:** from the day before the backup ended. Older folders can hold the same numbers from an old sequence.
- **Refused:** a missing number is a gap the replay can't cross, and a repeated one means two sequences.
- **Why on disk:** `mysqlbinlog` must read all the binlogs in one process, so they can't be streamed into the replay.
- **Where the replay starts** is printed before anything is fetched, so it is in the log even if the fetch fails.
- **The faster setting:** `innodb_flush_log_at_trx_commit = 2` for the replay, so commits don't wait for a disk flush. The restart that opens MySQL puts back the value from `my.cnf`. A crash of the server during the replay can lose its last second: run the replay again.
- **Progress:** the fetch reads where the replay ends from the last binlog (its earlier GTIDs, then its own), and prints a command for a second terminal: `GTID_SUBTRACT` shows the GTIDs still to replay, and nothing once every fetched binlog is replayed. With a stop option, what is left at the end is what you chose not to replay.
- **If the replay dies** (an error, a lost terminal): fix the cause and run the same command again. The server skips every transaction it already has, by its GTID, and goes on from the first one it doesn't have. A transaction cut off halfway was rolled back, so it runs again in full. This needs GTIDs on the server the binlogs came from; without them, the script says a rerun would apply transactions twice.

The stop options:

| Goal | Option |
|---|---|
| Everything fetched | No stop option |
| Stop at a time | `--stop-datetime="2026-11-04 14:32:00"`: the local time of the machine, and it stops at the first event at or after it |
| Stop just before a bad statement | `--stop-position=N`: it applies to the last file named, so name the files one by one, up to that file |
| Skip one bad transaction, keep the rest | `--exclude-gtids='uuid:N'`: only if later transactions do not depend on it |

## 4. Fetching a MySQL Shell archive

```mermaid
%%{init: {"flowchart": {"wrappingWidth": 400}}}%%
flowchart TD
    START(["From diagram 1"]) --> DIR["Create /backup/restore_shell,<br/>readable by root only"]
    DIR --> GET["Stream the archive from the bucket: decrypted (xbcrypt)<br/>and unpacked (tar) on the way, with the dump's zstd files as they are"]
    GET -->|"failed"| F1["Delete the incomplete folder, fail"]:::fail
    GET -->|"ok"| PRINT(["Print how to load it. The script ends"]):::ok
    PRINT --> LOAD["SET GLOBAL local_infile=ON, then util.loadDump:<br/>the whole instance, one database or one table"]:::dba
    LOAD --> CLEAN["SET GLOBAL local_infile=OFF, delete the folder"]:::dba

    classDef fail fill:#ffebe9,stroke:#cf222e,color:#1f2328
    classDef ok fill:#dafbe1,stroke:#1a7f37,color:#1f2328
    classDef dba fill:#ddf4ff,stroke:#0969da,color:#1f2328
```

The archive holds the dump's binlog position in its `@.json`. `--fetch_binlogs` doesn't use it, so a replay after a MySQL Shell load is done by hand.

## A restore to a chosen moment, step by step

The GCP commands, on the same server. On AWS, use the `_aws.sh` scripts and `aws s3 ls`.

```bash
# 1. Save what is not in the bucket yet: the restore deletes the binlogs in the datadir.
#    With MySQL down, copy the binlog files off the datadir by hand instead.
/opt/scripts/mysql_binlog_backup_v2.sh --continuous_binlog_backup

# 2. Pause the backups, so none starts during the restore or the replay.
mv /etc/cron.d/mysql_backup /etc/cron.d/mysql_binlog_backup /root/

# 3. Choose the backups: the last one that ENDED before the moment, its full and every incremental up to it.
#    The names show when a backup started, but its data reaches its end.
gcloud storage ls --long --readable-sizes gs://BUCKET/ | grep -E 'xbstream|xbcrypt'

# 4. Restore. MySQL comes up closed.
/opt/scripts/mysql_restore_v2.sh 2026-11-02-020001-dbfull.xbstream 2026-11-03-020001-dbincr.xbstream 2026-11-04-020001-dbincr.xbstream

# 5. Fetch the binlogs of the server the backups came from. Copy in any binlog saved by hand.
/opt/scripts/mysql_restore_v2.sh --fetch_binlogs <server>

# 6. Check the GTIDs it printed, make commits faster, then replay. The script prints these with the real values.
mysql --login-path=local -e "SET GLOBAL innodb_flush_log_at_trx_commit = 2"
mysqlbinlog --disable-log-bin --start-position=1337 --stop-datetime="2026-11-04 14:32:00" /backup/restore_binlogs/mysql-bin.* | mysql --login-path=local --binary-mode
#    In a second terminal, the GTIDs still to replay (nothing when it is done). If the replay dies, run it again: it skips what is done.
watch -n 10 "mysql --login-path=local -N -B -e \"SELECT GTID_SUBTRACT('<printed by the fetch>', @@GLOBAL.gtid_executed)\""

# 7. Check the data, then open MySQL and delete the unencrypted binlogs.
systemctl restart mysqld
rm -rf /backup/restore_binlogs

# 8. Start the new chains: a new full backup, then the binlog it starts from.
/opt/scripts/mysql_backup_v3.sh --xtrabackup
grep binlog_pos /opt/scripts/mysql_backup.state/xtrabackup_info
/opt/scripts/mysql_binlog_backup_v2.sh --init_binlog_chain mysql-bin.NNNNNN

# 9. Put the cron files back.
mv /root/mysql_backup /root/mysql_binlog_backup /etc/cron.d/
```

## What changes after an XtraBackup restore

| What | Why, and what to do |
|---|---|
| MySQL is closed to clients | Only the local socket works, with no replication and no scheduled events. `systemctl restart mysqld` opens it, and so does a reboot. |
| Both chains are stopped | The incremental and binlog backups fail, and alert, until a new full backup and `--init_binlog_chain`. Without this, an incremental would miss changes and the new binlogs would go into the old chain, both without any error. |
| A new binlog sequence | Whatever its numbers (`SHOW BINARY LOGS`), they can repeat names already in the bucket. The oldest binlog on the server is the backup's cut-off copy of an old one, so don't start the new chain from it. |
| New `server_uuid` | `auto.cnf` is not in the backup. |
| New TLS certificates | The `*.pem` files are not in the backup. Clients that verify the server need the new CA. |
| Replicas | `--disable-log-bin` keeps the replayed data out of the new binlogs, so replicas don't get it. Rebuild them from a new backup. |

## Limits

- **A restore to an older point:** the new binlog chain can reach names the old chain has in the bucket. Its upload then fails (it never overwrites), and a later `--fetch_binlogs` refuses two sequences with the same numbers. Move the old chain's binlogs from those numbers on out of the server's folder.
- **Replay speed:** `mysqlbinlog | mysql` applies one transaction at a time, with a round trip to the server for every event. In the lab (a t3.medium with gp3 disks, 606 MB of binlogs, 199,108 transactions of 5 inserts and 5 updates each), it took 1212 s with `innodb_flush_log_at_trx_commit = 1` and 821 s with `= 2`: a third less. A replay killed halfway and run again first skipped the 107,000 transactions already applied, in about 130 s. Measure it on a real server before counting on it.
- **`--local` has no size check:** a cut-off copy (from a backup that failed, for example) makes the restore fail, but only after the datadir is deleted. Use a copy whose backup finished successfully.
- **`PREPARE_MEMORY`:** too much can OOM the server, because xtrabackup can't use huge pages reserved for MySQL. Use about half of `MemAvailable`, checked with MySQL stopped.

## What it writes

| Where | What |
|---|---|
| The datadir | The restored backups, after deleting everything that was there |
| `/backup/restore_incremental` | One decompressed incremental at a time, deleted after it is applied |
| `/backup/restore_binlogs` | The fetched binlogs, **not encrypted**, readable by root only. A DBA deletes them. |
| `/backup/restore_shell` | The unpacked MySQL Shell dump, **not encrypted**, readable by root only. A DBA deletes it. |
| `/dev/shm/mysql_restore_key.*` | The key file, readable by root only, for the run only |
| `/dev/shm/mysql_restore_parts.*` | GCP only: the parts of the backup being downloaded, still encrypted, at most 2 GB. Deleted when the download ends. |
| `/var/log/mysql/mysql_restore.log` | Every run, with colors (`less -R`), each starting with a header line. A restore or a MySQL Shell fetch starts a new log, and `--fetch_binlogs` adds to the bottom, so a restore and its binlog fetch stay in one file. |
| Deleted | `/opt/scripts/mysql_backup.state` and `/opt/scripts/mysql_binlog_backup.state`: the two chain states |
