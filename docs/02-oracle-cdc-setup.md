# Enabling CDC (Change Data Capture) on Oracle

This document explains what CDC actually is, why each setup step was
required, and how it all fits together -- in plain language, with
examples.

---

## What is CDC, really?

CDC stands for **Change Data Capture**. In plain terms: it's a way of
automatically detecting every time a row in a database changes (insert,
update, or delete), and turning each of those changes into an event that
other systems can react to -- in near real time, without anyone having to
write code that repeatedly asks "has anything changed yet?"

**Example:** Say a customer at a dark store buys the last 2 packets of
Maggi noodles. Someone's checkout system runs:
```sql
UPDATE inventory SET stock_quantity = stock_quantity - 2 WHERE item_id = 102;
COMMIT;
```
Without CDC, other systems (like the delivery app showing "Maggi: 120 in
stock") wouldn't know this happened until they went and re-checked the
database themselves -- usually on some delay (polling every few minutes,
for example). With CDC, the moment this UPDATE is committed, an event
like `{"item_id": 102, "old_quantity": 120, "new_quantity": 118}` gets
generated automatically and can be pushed out to Kafka, and from there to
any app that's listening -- within seconds.

## Where do these change events actually come from?

They come from something Oracle already does for its own purposes:
**redo logs**. Every database needs a way to recover data after a crash,
so Oracle keeps a continuous, detailed diary of every change made --
these are the redo logs. Our CDC tool, **Debezium**, doesn't hook into
the application or the table directly -- it reads this existing diary and
translates each entry into a structured event.

**Analogy:** imagine a hotel that keeps a security logbook of every room
key swipe, purely for its own safety records. A CDC tool is like someone
who's allowed to read that logbook and immediately notify a manager
whenever specific activity happens -- without ever needing to install a
new camera or change how the hotel operates day to day.

The problem: by default, Oracle's "diary" (a) gets old pages thrown away
once they're no longer needed for crash recovery, and (b) doesn't always
write down the full "before vs after" detail for every column. We had to
fix both.

---

## Step 1: ARCHIVELOG mode -- "don't throw away old diary pages"

```sql
SELECT log_mode FROM v$database;   -- initially showed: NOARCHIVELOG
```

By default, Oracle runs in `NOARCHIVELOG` mode: once a redo log file is
no longer needed to recover from a crash, Oracle recycles (overwrites)
it. That's fine for basic crash recovery, but it means older change
history simply disappears -- which is a problem if a CDC tool needs to
mine that history.

`ARCHIVELOG` mode tells Oracle: "before you recycle a redo log file, save
a permanent copy first." We had to specify *where* to save those copies
and *how much space* to allow:

```sql
ALTER SYSTEM SET DB_RECOVERY_FILE_DEST_SIZE = 10G SCOPE=BOTH;
ALTER SYSTEM SET DB_RECOVERY_FILE_DEST = '/opt/oracle/oradata/recovery_area' SCOPE=BOTH;
```

Switching this mode on is a structural change, so Oracle requires the
database to be restarted into an intermediate "MOUNT" state first:

```sql
SHUTDOWN IMMEDIATE;   -- close the database cleanly
STARTUP MOUNT;        -- start it back up, but don't open it for use yet
ALTER DATABASE ARCHIVELOG;   -- flip the switch
ALTER DATABASE OPEN;         -- bring it fully back online
```

**Real hiccup we hit:** the very first attempt at setting
`DB_RECOVERY_FILE_DEST` failed with `ORA-01261 ... No such file or
directory`, because the target folder didn't exist yet inside the
container. Fixed by creating it and setting the right ownership:
```
docker exec -u root oracle-xe mkdir -p /opt/oracle/oradata/recovery_area
docker exec -u root oracle-xe chown -R 54321:54321 /opt/oracle/oradata/recovery_area
```
(`54321` is the numeric user/group ID that the `oracle` OS user maps to
inside this particular container image.)

## Step 2: Supplemental logging -- "write down the full before/after picture"

Even with ARCHIVELOG mode on, Oracle's default log entries are minimal --
often just enough to identify *that* a row changed, not necessarily every
column's old and new value. Debezium needs the complete picture to build
a useful event.

```sql
ALTER DATABASE ADD SUPPLEMENTAL LOG DATA;              -- minimal: identify which row changed
ALTER DATABASE ADD SUPPLEMENTAL LOG DATA (ALL) COLUMNS; -- full: log every column's before/after value
```

**Example of the difference:** without full supplemental logging, an
update to `inventory` might only log "row with item_id 102 changed."
With it enabled, the log captures "item_id 102: stock_quantity changed
from 120 to 118" -- which is the level of detail Debezium needs to
produce a meaningful Kafka message.

Verified with:
```sql
SELECT SUPPLEMENTAL_LOG_DATA_MIN, SUPPLEMENTAL_LOG_DATA_ALL FROM v$database;
-- both returned YES
```

## Step 3: A dedicated, narrowly-permissioned user for Debezium

Just like we avoided using the powerful `system` account for our own
application (creating `myapp` instead), we don't want Debezium
connecting with an all-powerful admin account either. We created
`c##dbzuser` with only the specific permissions CDC requires.

**Why the `c##` prefix?** Oracle 21c organizes databases using a
"multitenant" architecture: one root **Container Database (CDB)** can
host multiple **Pluggable Databases (PDBs)** inside it -- our data lives
in a PDB called `XEPDB1`. Any user that needs to operate at the CDB
(root) level -- which Debezium does, since redo logs span the whole
container -- is required by Oracle to have a name starting with `c##`.
This isn't a style choice, it's an Oracle naming rule.

Each permission granted, explained:

| Permission | Plain-English purpose |
|---|---|
| `CREATE SESSION` | Allows logging in at all -- the most basic access |
| `SELECT ANY TABLE` | Lets Debezium read table data (needed to take an initial snapshot before it starts streaming live changes) |
| `SELECT_CATALOG_ROLE` | Lets Debezium read Oracle's internal "directory" of what tables/columns exist and their types |
| `EXECUTE_CATALOG_ROLE` | Lets Debezium call certain built-in Oracle system procedures that its log-reading mechanism depends on |
| `SELECT ANY TRANSACTION` | Lets Debezium see transaction metadata, so it only reports changes that were actually committed (not ones that were rolled back) |
| `LOGMINING` | The core permission -- grants access to **LogMiner**, Oracle's own built-in tool for reading and interpreting redo logs. Without this, Debezium cannot read change history at all |
| `CREATE TABLE`, `CREATE SEQUENCE` | Debezium keeps its own small internal tables to track "how far it's already read" -- these let it create that bookkeeping storage |
| `LOCK ANY TABLE`, `ALTER ANY TABLE` | Occasionally needed internally by LogMiner for consistency while inspecting table structures |
| `SET CONTAINER` | Lets this root-level (`c##`) user switch into our specific PDB (`XEPDB1`) to actually read the `inventory` table's data |

**Analogy:** think of Debezium as a security guard reviewing a building's
CCTV archive. To do the job, the guard needs: a badge to enter the
building (`CREATE SESSION`), permission to view footage from any room
(`SELECT ANY TABLE`), a copy of the building directory
(`SELECT_CATALOG_ROLE`), access to the actual CCTV control system
(`LOGMINING`), and a small desk to keep personal notes on what's already
been reviewed (`CREATE TABLE`/`CREATE SEQUENCE`).

---

## Where this leaves us

At this point, Oracle is fully prepared to be read by a CDC tool:
- Change history is preserved (`ARCHIVELOG`)
- That history includes full before/after detail (`SUPPLEMENTAL LOG DATA (ALL) COLUMNS`)
- A dedicated, minimally-privileged account exists for Debezium to use (`c##dbzuser`)

**Next step:** set up Kafka and the actual Debezium connector, which will
use this `c##dbzuser` account to start streaming `inventory` table
changes into a Kafka topic. Covered in the next module.
