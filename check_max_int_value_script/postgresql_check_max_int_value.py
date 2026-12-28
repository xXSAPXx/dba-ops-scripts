#!/usr/bin/env python3


# Requirements:
# -------------------
#- $ python3 --version                                        /// Check Python Version
#- $ dnf install python3-psycopg2                             /// psycopg2 - PostgreSQL driver (or: pip3 install psycopg2-binary)
#- PostgreSQL 10 or newer
#- A user that can read all tables and sequences              /// postgres, or a user with the pg_read_all_data role (PostgreSQL 14+)
#- Password (if needed) in ~/.pgpass                          /// host:port:database:user:password - chmod 600


# Description:
# -------------------
#- Connects to one PostgreSQL database (or to all of them) and checks in every schema:
#-   1) SEQUENCES - the last value of each sequence against its limit: the sequence's own maximum, or the maximum of the column it fills, whichever is smaller. No table is read.
#-   2) COLUMNS   - the current maximum value of each integer-based column (smallint, integer, bigint and domains based on them) against the maximum of its type (WITH MULTITHREADING).
#- Reports the fill ratio in 2 files - One full log - and one report with only the warnings in a table format.
#- Shows how close they are to their maximum allowed value to avoid unexpected downtime due to an overflow.
#- A column without an index is read with a full table scan: run it on a replica, or outside the busy hours.
#- Exit code: 0 = everything was checked / 1 = something could not be checked (see the report).


import sys
import psycopg2
import time
import concurrent.futures
import threading
from datetime import datetime

# Configurable Variables:
DB_HOST=''                                  # Host name, or leave empty '' for the local socket
DB_PORT=5432                                # PostgreSQL port
DB_USER='postgres'                          # User to connect with
DATABASE_TO_CHECK=''                        # Set database to check (leave empty '' to check all databases)
SCHEMA_TO_CHECK=''                          # Set optional schema for check (leave empty '' if checking all schemas)
TABLE_TO_CHECK=''                           # Set optional table for check (leave empty '' if checking all tables)
WARNING_THRESHOLD=70.0                      # Warn if a column or a sequence is more than 70% full
NUMBER_OF_THREADS=5                         # Set number of threads for column checking (Number of PostgreSQL connections)

# Log File Names:
FULL_LOG_FILE = "postgresql_max_int_value_full.log"
WARNING_REPORT_FILE = "postgresql_max_int_value_table_report.log"

# Hardcoded Variables:
start_time_final = time.time()              # Start time of the Script
lock = threading.Lock()                     # Lock Multithreading
COLUMNS_CHECKED = 0                         # Counter for columns checked, used for progress display (defined globally for thread access)
SEQUENCES_CHECKED = 0                       # Counter for sequences checked
WARNINGS_FOUND = []                         # List to store data for the final table
FAILED_CHECKS = []                          # What could not be checked: the report is INCOMPLETE if there is anything here
TOTAL_COLUMNS_EXTRACTED = 0                 # Defined globally for thread access
TOTAL_SEQUENCES_EXTRACTED = 0

# The integer types and domains based on them (also a domain based on another domain), with the maximum of each type:
INTEGER_TYPES_CTE = """
    WITH RECURSIVE integer_types AS (
        SELECT oid AS type_oid,
               CASE typname WHEN 'int2' THEN 32767 WHEN 'int4' THEN 2147483647 ELSE 9223372036854775807 END AS max_value
        FROM pg_catalog.pg_type
        WHERE typname IN ('int2', 'int4', 'int8') AND typnamespace = 'pg_catalog'::regnamespace
        UNION ALL
        SELECT t.oid, i.max_value
        FROM pg_catalog.pg_type t
        JOIN integer_types i ON t.typbasetype = i.type_oid
        WHERE t.typtype = 'd'
    )
"""

def log_message(message):
    """Prints to console and appends to the full log file."""
    timestamp = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    formatted_msg = f"[{timestamp}] {message}"

    with lock:
        print(message)
        with open(FULL_LOG_FILE, "a") as f:
            f.write(formatted_msg + "\n")

def log_failure(what, error):
    """Logs a check that failed and remembers it, so the report can not say that all is OK."""
    error = str(error).strip().split("\n")[0]
    with lock:
        FAILED_CHECKS.append(f"{what}: {error}")
    log_message(f"FAILED: {what}: {error}")

def connect(database):
    """Opens a read-only connection. Autocommit: no transaction stays open, so the script does not hold back VACUUM."""
    connection = psycopg2.connect(host=DB_HOST or None, port=DB_PORT, user=DB_USER, dbname=database,
                                  application_name="check_max_int_value")
    connection.set_session(readonly=True, autocommit=True)
    return connection

def quote_name(name):
    """Double quotes for all identifiers to prevent SQL errors on reserved words and upper case names."""
    return '"' + name.replace('"', '""') + '"'

def fetch_databases():
    """The databases to check: the one that is set, or all that accept connections."""
    if DATABASE_TO_CHECK:
        return [DATABASE_TO_CHECK]
    connection = connect("postgres")
    cursor = connection.cursor()
    cursor.execute("SELECT datname FROM pg_catalog.pg_database WHERE datallowconn AND NOT datistemplate ORDER BY datname;")
    databases = [row[0] for row in cursor.fetchall()]
    connection.close()
    return databases


# ===== Function to fetch all integer columns of a database: =====
def fetch_columns(connection):
    # A partitioned table is checked once, through its parent: its partitions are left out.
    CHECK_COLUMNS_QUERY = INTEGER_TYPES_CTE + """
    SELECT n.nspname, c.relname, a.attname, pg_catalog.format_type(a.atttypid, a.atttypmod), i.max_value, c.relkind = 'p'
    FROM pg_catalog.pg_attribute a
    JOIN pg_catalog.pg_class c ON c.oid = a.attrelid
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    JOIN integer_types i ON i.type_oid = a.atttypid
    WHERE c.relkind IN ('r', 'p')
      AND NOT c.relispartition
      AND c.relpersistence != 't'
      AND a.attnum > 0 AND NOT a.attisdropped
      AND n.nspname NOT IN ('pg_catalog', 'information_schema', 'pg_toast')
      AND (%(schema)s = '' OR n.nspname = %(schema)s)
      AND (%(table)s = '' OR c.relname = %(table)s)
    ORDER BY n.nspname, c.relname, a.attnum;
    """
    cursor = connection.cursor()
    cursor.execute(CHECK_COLUMNS_QUERY, {"schema": SCHEMA_TO_CHECK, "table": TABLE_TO_CHECK})
    return cursor.fetchall()


# ===== Function to fetch all sequences of a database, with the smallest integer column each one fills: =====
def fetch_sequences(connection):
    # A sequence fills a column when it belongs to it (serial, identity) or when the column's default calls it (nextval).
    CHECK_SEQUENCES_QUERY = INTEGER_TYPES_CTE + """
    , sequence_columns AS (
        SELECT d.objid AS sequence_oid, d.refobjid AS table_oid, d.refobjsubid AS column_number
        FROM pg_catalog.pg_depend d
        WHERE d.classid = 'pg_catalog.pg_class'::regclass AND d.refclassid = 'pg_catalog.pg_class'::regclass
          AND d.deptype IN ('a', 'i') AND d.refobjsubid > 0
        UNION
        SELECT d.refobjid, ad.adrelid, ad.adnum
        FROM pg_catalog.pg_depend d
        JOIN pg_catalog.pg_attrdef ad ON ad.oid = d.objid
        WHERE d.classid = 'pg_catalog.pg_attrdef'::regclass AND d.refclassid = 'pg_catalog.pg_class'::regclass
    )
    SELECT n.nspname, c.relname, s.seqmin, s.seqmax, s.seqincrement, s.seqcycle, f.column_name, f.max_value
    FROM pg_catalog.pg_sequence s
    JOIN pg_catalog.pg_class c ON c.oid = s.seqrelid
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    LEFT JOIN LATERAL (
        SELECT tn.nspname || '.' || tc.relname || '.' || a.attname AS column_name, i.max_value
        FROM sequence_columns sc
        JOIN pg_catalog.pg_class tc ON tc.oid = sc.table_oid
        JOIN pg_catalog.pg_namespace tn ON tn.oid = tc.relnamespace
        JOIN pg_catalog.pg_attribute a ON a.attrelid = sc.table_oid AND a.attnum = sc.column_number
        LEFT JOIN integer_types i ON i.type_oid = a.atttypid
        WHERE sc.sequence_oid = s.seqrelid
        ORDER BY i.max_value NULLS LAST, tc.relispartition, tc.relname
        LIMIT 1
    ) f ON true
    WHERE c.relpersistence != 't'
      AND (%(schema)s = '' OR n.nspname = %(schema)s)
      AND (%(table)s = '' OR EXISTS (SELECT 1 FROM sequence_columns sc JOIN pg_catalog.pg_class tc ON tc.oid = sc.table_oid
                                     WHERE sc.sequence_oid = s.seqrelid AND tc.relname = %(table)s))
    ORDER BY n.nspname, c.relname;
    """
    cursor = connection.cursor()
    cursor.execute(CHECK_SEQUENCES_QUERY, {"schema": SCHEMA_TO_CHECK, "table": TABLE_TO_CHECK})
    return cursor.fetchall()


# ===== Function to check one sequence (instant: a sequence is a single row): =====
def check_sequence(connection, database, sequence):
    global SEQUENCES_CHECKED
    schema_name, sequence_name, seq_min, seq_max, increment, cycle, column_name, column_max = sequence
    name = f"{database}.{schema_name}.{sequence_name}"

    try:
        cursor = connection.cursor()
        cursor.execute(f"SELECT last_value FROM {quote_name(schema_name)}.{quote_name(sequence_name)};")
        last_value = cursor.fetchone()[0]

        # The limit is the sequence's own maximum, or the column's when that is smaller (descending: the minimum):
        if increment > 0:
            max_value = seq_max if column_max is None else min(seq_max, column_max)
        else:
            max_value = seq_min if column_max is None else max(seq_min, -column_max - 1)
        # Same sign as the limit = on the way to it. Integers here: Python does not lose digits on a bigint.
        ratio = round(last_value * 10000 / max_value) / 100 if last_value * max_value > 0 else 0.0

        fills = f" (fills {column_name})" if column_name else " (no column uses it)"
        # A CYCLE sequence starts again at its own end, so only the column can overflow:
        restarts = cycle and max_value in (seq_max, seq_min)

        SEQUENCES_CHECKED += 1
        padding = len(str(TOTAL_SEQUENCES_EXTRACTED))
        progress = f"[{SEQUENCES_CHECKED:>{padding}}/{TOTAL_SEQUENCES_EXTRACTED}]"

        if ratio >= WARNING_THRESHOLD and not restarts:
            msg = (f"{progress} 🚩 WARNING: sequence '{name}' is {ratio}% full!\n"
                   f"    Max: {max_value} | Last value: {last_value}{fills}")
            WARNINGS_FOUND.append(["SEQUENCE", name, column_name or "-", max_value, last_value, ratio])
        else:
            msg = f"{progress} Checked sequence '{name}'... OK ({ratio}%{', CYCLE' if restarts else ''})"
        log_message(msg)

    # Handle errors:
    except Exception as e:
        log_failure(f"sequence {name}", e)


# ===== Function to multithread column MAX VALUE Scan: =====
def check_column_max(task):
    global COLUMNS_CHECKED
    database, (schema_name, table_name, column_name, column_type, max_value, partitioned) = task
    name = f"{database}.{schema_name}.{table_name}.{column_name}"
    connection = None

    try:
        # Connect to the DB with a new thread:
        connection = connect(database)
        cursor = connection.cursor()

        # ::numeric - PostgreSQL cuts the decimals when it divides integers, and the ratio would always be 0.
        # ONLY - a table that others inherit from is read without them: they are checked on their own.
        MAX_VALUE_QUERY = (f"SELECT MAX({quote_name(column_name)}), ROUND(MAX({quote_name(column_name)})::numeric / {max_value} * 100, 2) "
                           f"FROM {'' if partitioned else 'ONLY '}{quote_name(schema_name)}.{quote_name(table_name)};")

        # Execute this block with multiple threads defined in main execution logic, and measure execution time for each column:
        start_time = time.time()
        cursor.execute(MAX_VALUE_QUERY)
        current_value, ratio = cursor.fetchone()
        elapsed = time.time() - start_time

        # Check if ratio is above the warning threshold and log accordingly with thread lock to prevent mixed console output:
        with lock:
            COLUMNS_CHECKED += 1
            # Pre-calculating padding for clean progress display:
            padding = len(str(TOTAL_COLUMNS_EXTRACTED))
            progress = f"[{COLUMNS_CHECKED:>{padding}}/{TOTAL_COLUMNS_EXTRACTED}]"

            # If table is empty, ratio is None:
            if ratio is not None and ratio >= WARNING_THRESHOLD:
                msg = (f"{progress} 🚩 WARNING: column '{name}' is {ratio}% full!\n"
                       f"    Type: {column_type} | Max: {max_value} | Current: {current_value} | Time: {elapsed:.2f}s")

                # Store data for the table report:
                WARNINGS_FOUND.append(["COLUMN", name, column_type, max_value, current_value, float(ratio)])
            else:
                msg = f"{progress} Checked column '{name}'... OK ({'empty' if ratio is None else f'{ratio}%'}, {elapsed:.2f}s)"

        # Write to console and full log
        log_message(msg)

    # Handle errors:
    except Exception as e:
        log_failure(f"column {name}", e)
    finally:
        if connection:
            connection.close()


# ===== Function to write the report with the warnings, and everything that could not be checked: =====
def write_report():
    scope = DATABASE_TO_CHECK or "ALL DATABASES"
    lines = []

    if FAILED_CHECKS:
        lines += [f"!!! INCOMPLETE: {len(FAILED_CHECKS)} checks FAILED - these were NOT checked:"]
        lines += [f"    - {failure}" for failure in FAILED_CHECKS] + [""]

    if WARNINGS_FOUND:
        # (Table Rows) Sort by ratio descending
        WARNINGS_FOUND.sort(key=lambda x: x[5], reverse=True)
        header = f"{'Kind':<8} | {'Name':<75} | {'Type / Fills column':<45} | {'Max Value':<20} | {'Current Val':<20} | {'Ratio':<10}"
        lines += [header, "-" * len(header)]
        lines += [f"{row[0]:<8} | {row[1]:<75} | {row[2]:<45} | {row[3]:<20} | {row[4]:<20} | {row[5]:>8.2f}%" for row in WARNINGS_FOUND]
    elif FAILED_CHECKS:
        lines += [f"Nothing over {WARNING_THRESHOLD}% in what WAS checked."]
    else:
        lines += [f"No columns or sequences exceeded the warning threshold ({WARNING_THRESHOLD}%). All systems nominal."]

    report = "\n".join(lines)
    with open(WARNING_REPORT_FILE, "w") as wf:
        wf.write(f"CRITICAL FILL RATIO REPORT - {scope}\n")
        wf.write(f"Generated: {datetime.now()} | Threshold: > {WARNING_THRESHOLD}%\n")
        wf.write(f"Checked: {SEQUENCES_CHECKED}/{TOTAL_SEQUENCES_EXTRACTED} sequences, {COLUMNS_CHECKED}/{TOTAL_COLUMNS_EXTRACTED} columns\n\n")
        wf.write(report + "\n")

    # Also append the same report to the end of the full log, so it's visible without opening a second file:
    with open(FULL_LOG_FILE, "a") as f:
        f.write(f"\n=== REPORT (> {WARNING_THRESHOLD}% full) ===\n{report}\n")

    if WARNINGS_FOUND:
        log_message(f"\n[!] ALERT: {len(WARNINGS_FOUND)} columns / sequences exceeded threshold. See '{WARNING_REPORT_FILE}'")
    if FAILED_CHECKS:
        log_message(f"\n[!] INCOMPLETE: {len(FAILED_CHECKS)} checks failed. See '{WARNING_REPORT_FILE}'")


# ==================== MAIN EXECUTION =================== #

def main():
    global TOTAL_COLUMNS_EXTRACTED, TOTAL_SEQUENCES_EXTRACTED

    # Initialize the log file with a header
    with open(FULL_LOG_FILE, "a") as f:
        f.write(f"\n--- Starting Scan: {datetime.now()} ---\n")

    try:
        databases = fetch_databases()
        log_message(f"Databases to check: {', '.join(databases)}")
    except Exception as e:
        log_failure("connection to PostgreSQL", e)
        databases = []

    # Collect the sequences and the columns of every database first, for the totals in the progress display:
    sequences, columns = [], []
    for database in databases:
        try:
            connection = connect(database)
            sequences += [(database, s) for s in fetch_sequences(connection)]
            columns += [(database, c) for c in fetch_columns(connection)]
            connection.close()
        except Exception as e:
            log_failure(f"database {database}", e)
    TOTAL_SEQUENCES_EXTRACTED = len(sequences)
    TOTAL_COLUMNS_EXTRACTED = len(columns)
    log_message(f"Total sequences extracted: {TOTAL_SEQUENCES_EXTRACTED} | Total integer columns extracted: {TOTAL_COLUMNS_EXTRACTED}")

    # Nothing found is not "all OK": most likely a wrong name in the settings above.
    if not sequences and not columns and not FAILED_CHECKS and (DATABASE_TO_CHECK or SCHEMA_TO_CHECK or TABLE_TO_CHECK):
        log_failure("settings", "no sequences or integer columns found - check DATABASE_TO_CHECK / SCHEMA_TO_CHECK / TABLE_TO_CHECK")

    # 1) Sequences: one connection per database, one after another (instant)
    for database in databases:
        in_database = [s for d, s in sequences if d == database]
        if not in_database:
            continue
        try:
            connection = connect(database)
        except Exception as e:
            log_failure(f"sequences of database {database}", e)
            continue
        for sequence in in_database:
            check_sequence(connection, database, sequence)
        connection.close()

    # 2) Columns: multithreaded
    with concurrent.futures.ThreadPoolExecutor(max_workers=NUMBER_OF_THREADS) as executor:
        list(executor.map(check_column_max, columns))

    elapsed_final = time.time() - start_time_final
    log_message(f"\nFinished checking. {SEQUENCES_CHECKED}/{TOTAL_SEQUENCES_EXTRACTED} sequences and "
                f"{COLUMNS_CHECKED}/{TOTAL_COLUMNS_EXTRACTED} columns evaluated in {elapsed_final:.2f} sec.")
    write_report()
    sys.exit(1 if FAILED_CHECKS else 0)

if __name__ == "__main__":
    main()
