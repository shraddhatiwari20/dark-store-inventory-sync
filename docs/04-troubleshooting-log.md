# Troubleshooting Log: Getting the Oracle CDC Connector Running

This document is a chronological record of every error we hit while
setting up the Debezium Oracle connector, why each one happened, and how
it was fixed. Kept separate from the main setup docs so it's easy to
revisit specific issues later without re-reading the whole setup guide.

---

## Error 1: `Unable to resolve Oracle database version`

**Where:** First attempt to register the connector.

**Full context:** Kafka Connect returned a `400` error saying the
connector configuration was invalid because it couldn't resolve the
Oracle database version.

**Root cause:** Debezium's Docker image does not include Oracle's own
JDBC driver, because Oracle's licensing terms don't allow it to be
redistributed inside a third-party image. Without this driver, Debezium
has no way to actually communicate with Oracle over the network -- it's
like having a phone but no working phone line.

**Fix:** Downloaded the Oracle JDBC driver (`ojdbc11-23.3.0.23.09.jar`)
directly from Maven Central (a public, free software repository -- no
Oracle account/login needed), and mounted it into the Kafka Connect
container via a Docker volume.

---

## Error 2: `Failed to find any class that implements Connector ... io.debezium.connector.oracle.OracleConnector`

**Where:** Right after adding the JDBC driver volume mount.

**Root cause:** A Docker volume mount **replaces** the entire target
folder rather than adding files to it. The folder we mounted our driver
into already contained Debezium's own Oracle connector files -- by
mounting our own (initially empty, then driver-only) folder over it, we
accidentally wiped out the original connector files that Kafka Connect
needed to even recognize `OracleConnector` as an available plugin.

**Analogy:** like moving your own single box into an already-furnished
room by first throwing out all the existing furniture -- the room now
only has your one box in it.

**Fix:**
1. Copied the original connector files out of a fresh (never-modified)
   image using `docker cp`, into a local folder (`oracle-connector-full`).
2. Added our JDBC driver `.jar` into that *same* folder, so both the
   original files and our addition existed together.
3. Updated the volume mount to point at this combined folder instead.

---

## Error 3: `ORA-01031: insufficient privileges` (on `alter session set container=XEPDB1`)

**Where:** After the connector could finally talk to Oracle, but failed
while trying to switch into the pluggable database (`XEPDB1`) to read
our table.

**Root cause:** Oracle's multitenant architecture requires a "common"
user (one whose name starts with `c##`, like our `c##dbzuser`) to be
explicitly granted permissions **across all containers** -- not just the
root container -- using a `CONTAINER=ALL` clause. Our original `GRANT
SET CONTAINER TO c##dbzuser;` command was missing this clause, so the
permission only applied at the root level and didn't actually let the
user switch into `XEPDB1`.

**Fix:** Re-ran the grant with the missing clause:
```sql
GRANT SET CONTAINER TO c##dbzuser CONTAINER=ALL;
```
As a precaution, all the other earlier grants were also re-issued with
`CONTAINER=ALL` to make sure none of them were silently incomplete in
the same way.

---

## Error 4: `ORA-01031: insufficient privileges` again (this time on a `SELECT ... AS OF SCN ...` query)

**Where:** During the connector's initial table snapshot.

**Root cause:** This looked identical to Error 3 at first glance, but
was actually a *different* missing privilege. Debezium takes its initial
snapshot using an Oracle feature called **Flashback Query**
(`AS OF SCN ...`), which lets it read the table exactly as it looked at
one specific past moment, to guarantee a consistent snapshot even if
other changes happen at the same time. Reading data this way requires a
separate privilege beyond ordinary `SELECT` access.

**Fix:**
```sql
GRANT FLASHBACK ANY TABLE TO c##dbzuser CONTAINER=ALL;
```
Note: after granting this, simply calling the connector's `/restart`
endpoint did *not* pick up the new privilege -- the existing
database session had already been established before the grant took
effect. The fix required **deleting the connector and registering it
fresh** (`DELETE` then `POST` again), which forces a brand-new database
connection that correctly sees the updated privileges.

---

## Error 5: Connector running, but live UPDATE/COMMIT changes never appeared in Kafka

**Where:** After the connector was fully `RUNNING` and the initial
snapshot succeeded, a manual `UPDATE ... COMMIT;` on the `inventory`
table did not produce any new Kafka message.

**Investigation steps taken:**
- Confirmed the SQL update actually succeeded (`1 row updated.`,
  `Commit complete.`)
- Confirmed the connector was still `RUNNING` with no errors in its status
- Watched the Kafka Connect logs live while making the change -- no new
  activity appeared at all
- Tried forcing a redo log switch (`ALTER SYSTEM SWITCH LOGFILE;`) --
  did not help

**Root cause:** Over the course of troubleshooting, the connector had
been registered, deleted, and restarted multiple times, across multiple
days (including once after a `docker compose down -v`, which wipes all
container state). This repeated churn left Kafka Connect's internal
tracking data (which topics/offsets record "how far it has already
read") in an inconsistent state -- the connector believed it was already
"caught up" to a point that didn't correspond to reality anymore.

**Fix:** A full clean reset of Kafka Connect's internal state:
1. Deleted the connector.
2. Deleted Kafka Connect's internal bookkeeping topics
   (`connect_configs`, `connect_offsets`, `connect_statuses`) as well as
   the schema history and data topics
   (`schema-changes.darkstore`, `darkstore.MYAPP.INVENTORY`).
3. Restarted the Kafka Connect container.
4. Registered the connector fresh.

---

## Error 6: Kafka Connect crashed on restart with `ConfigException: Topic 'connect_offsets' ... is required to have 'cleanup.policy=compact'`

**Where:** Immediately after deleting and letting Kafka Connect
auto-recreate its internal topics (Error 5's fix, step 2-3).

**Root cause:** Kafka Connect's internal topics (`connect_configs`,
`connect_offsets`, `connect_statuses`) are meant to store *current
state*, not a running history -- so they require a special Kafka setting,
`cleanup.policy=compact` (keep only the latest value per key, discard
older ones). When these topics were deleted and Kafka auto-recreated
them on the fly, it used Kafka's normal default policy
(`cleanup.policy=delete`, which is meant for regular event-history
topics) instead. Kafka Connect detected this mismatch on startup and
refused to start at all, to avoid silently losing connector state in
the future.

**Fix:** Manually deleted the auto-created topics, then recreated them
explicitly with the correct setting:
```
docker exec -it kafka kafka-topics --bootstrap-server localhost:9092 \
  --create --topic connect_offsets --partitions 25 --replication-factor 1 \
  --config cleanup.policy=compact
```
(and similarly for `connect_configs` and `connect_statuses`, with 1 and
5 partitions respectively -- Kafka Connect's conventional defaults).

---

## Error 7: Even after all fixes, changes still weren't appearing (final root cause)

**Root cause:** Debezium's default log-mining strategy
(`redo_log_catalog`) relies on Oracle periodically embedding schema
("dictionary") information directly into the redo logs. On a small,
low-traffic local database like ours, this embedding doesn't happen
often, so recent changes could be effectively invisible to this mining
strategy for a long time.

**Fix:** Switched to a different strategy that reads schema information
directly from Oracle's live catalog instead of waiting for it to appear
in the logs -- more reliable for local/low-traffic setups:
```json
"log.mining.strategy": "online_catalog"
```
Combined with the clean state reset from Error 5/6, this finally
resulted in live UPDATE events correctly appearing in the Kafka topic.

---

## Key lessons from this whole debugging process

1. **Permission errors in Oracle's multitenant architecture are easy to
   under-grant** -- always double check whether a grant needs
   `CONTAINER=ALL` to actually take effect where you need it.
2. **Restarting a connector doesn't always pick up new permissions** --
   if a fix involves a database-level privilege change, deleting and
   re-registering the connector (forcing a fresh connection) is more
   reliable than a simple restart.
3. **Kafka Connect's internal topics are not ordinary topics** -- they
   have specific configuration requirements (`cleanup.policy=compact`)
   that aren't obvious unless you read the error message carefully.
4. **Default configurations aren't always right for small/local
   setups** -- `log.mining.strategy` is a good example of a setting
   that behaves differently at low data volume than it does in a
   production-scale deployment.
