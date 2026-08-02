-- =====================================================================
-- File: 02_enable_cdc.sql
-- Purpose: Turn on everything Oracle needs so that Debezium (our CDC
--          tool) can detect and stream row-level changes to Kafka.
--
-- Run these as the SYS admin user, using a LOCAL connection (not the
-- network one), because some of these steps require shutting the
-- database down and starting it back up:
--
--   docker exec -it oracle-xe sqlplus / as sysdba
--
-- Why "/ as sysdba" instead of the usual "sys/password@//localhost..."?
-- The normal connection goes through the Oracle "listener" -- a network
-- traffic cop that only works while the database is fully running.
-- During shutdown/startup, the database isn't in a state the listener
-- can route to, so we use a direct, local, no-network connection instead
-- (this only works because we are already "inside" the same machine/
-- container as Oracle, via `docker exec`).
-- =====================================================================


-- ---------------------------------------------------------------------
-- WHY DO WE NEED ANY OF THIS AT ALL?
-- ---------------------------------------------------------------------
-- Debezium doesn't ask Oracle "hey, tell me about changes" directly.
-- Instead, it reads Oracle's internal "redo logs" -- a running diary
-- that Oracle already keeps of every change made to the database, so it
-- can recover data after a crash. Debezium essentially looks over this
-- diary and turns each entry into a Kafka event.
--
-- The catch: by default, Oracle (a) throws old diary pages away once
-- they're no longer needed for crash recovery, and (b) only writes
-- brief notes in the diary, not the full "before and after" picture of
-- a row. We need to fix both of those for CDC to work properly.


-- ---------------------------------------------------------------------
-- STEP 1: Tell Oracle where to keep archived redo logs, and how much
--         space it's allowed to use for them
-- ---------------------------------------------------------------------
-- This is like telling Oracle "start keeping copies of your diary pages
-- in this folder, and you can use up to 10GB of space for that."

ALTER SYSTEM SET DB_RECOVERY_FILE_DEST_SIZE = 10G SCOPE=BOTH;
ALTER SYSTEM SET DB_RECOVERY_FILE_DEST = '/opt/oracle/oradata/recovery_area' SCOPE=BOTH;

-- Note: this folder must already exist inside the container and be
-- owned by the "oracle" OS user, otherwise this step fails with an
-- ORA-01261 error. If needed (run from your normal terminal, not SQL*Plus):
--   docker exec -u root oracle-xe mkdir -p /opt/oracle/oradata/recovery_area
--   docker exec -u root oracle-xe chown -R oracle:oracle /opt/oracle/oradata/recovery_area


-- ---------------------------------------------------------------------
-- STEP 2: Restart the database into ARCHIVELOG mode
-- ---------------------------------------------------------------------
-- ARCHIVELOG mode = "keep every diary page instead of throwing old ones
-- away." Enabling this is a structural change, so Oracle requires the
-- database to be shut down and brought back up in a special "MOUNT"
-- state (control files loaded, but data not yet accessible) before the
-- mode can actually be switched.

SHUTDOWN IMMEDIATE;
-- Closes all connections and shuts the database down cleanly.
-- Your SQL*Plus session will likely disconnect here -- that's expected.
-- Reconnect with: docker exec -it oracle-xe sqlplus / as sysdba

STARTUP MOUNT;
-- Starts the Oracle instance and loads the control files, but does NOT
-- open the database for normal use yet -- this in-between state is
-- required to change the archiving mode.

ALTER DATABASE ARCHIVELOG;
-- The actual switch: from now on, Oracle preserves redo log history
-- instead of discarding it.

ALTER DATABASE OPEN;
-- Brings the database fully online again, now in ARCHIVELOG mode.

-- Verify:
SELECT log_mode FROM v$database;
-- Expected result: ARCHIVELOG   (was previously: NOARCHIVELOG)


-- ---------------------------------------------------------------------
-- STEP 3: Enable supplemental logging
-- ---------------------------------------------------------------------
-- Even with ARCHIVELOG mode on, Oracle's diary entries are minimal by
-- default -- often just "row X changed," without saying what the row's
-- old and new values actually were. Debezium needs that full picture
-- to build a meaningful change event (e.g. "stock_quantity went from
-- 50 to 49"), so we tell Oracle to log complete before/after values
-- for every column.

ALTER DATABASE ADD SUPPLEMENTAL LOG DATA;
-- Minimal supplemental logging: ensures enough info is logged to
-- uniquely identify which row changed.

ALTER DATABASE ADD SUPPLEMENTAL LOG DATA (ALL) COLUMNS;
-- Full supplemental logging: logs the before/after value of every
-- column in every changed row, database-wide.

-- Verify:
SELECT SUPPLEMENTAL_LOG_DATA_MIN, SUPPLEMENTAL_LOG_DATA_ALL FROM v$database;
-- Expected result: both columns = YES


-- ---------------------------------------------------------------------
-- STEP 4: Create a dedicated user for Debezium
-- ---------------------------------------------------------------------
-- Just like we made "myapp" instead of using "system" for our own app,
-- we make a separate, narrowly-permissioned user just for Debezium.
-- This way, if Debezium's credentials were ever compromised, the
-- damage it could do is limited to exactly what's listed below --
-- nothing more.
--
-- Why the "c##" prefix? Oracle 21c uses a "multitenant" architecture:
-- one root "container database" (CDB) can host multiple "pluggable
-- databases" (PDBs) inside it -- our XEPDB1 is one such PDB. A user
-- that needs to operate at the CDB (root) level -- which Debezium does,
-- since it reads redo logs that span the whole container -- MUST have
-- a name starting with "c##". This is an Oracle naming rule, not a
-- stylistic choice.

CREATE USER c##dbzuser IDENTIFIED BY dbz123
  DEFAULT TABLESPACE USERS QUOTA UNLIMITED ON USERS;

GRANT CREATE SESSION TO c##dbzuser;
-- Without this, the user cannot even log in.

GRANT SELECT ANY TABLE TO c##dbzuser;
-- Debezium needs to read data from our tables (e.g. inventory) to know
-- their structure and take an initial snapshot before streaming changes.

GRANT SELECT_CATALOG_ROLE TO c##dbzuser;
-- Lets Debezium read Oracle's internal "catalog" -- system tables that
-- describe what tables/columns exist, their types, etc. Debezium needs
-- this metadata to correctly interpret the raw redo log entries.

GRANT EXECUTE_CATALOG_ROLE TO c##dbzuser;
-- Lets Debezium call certain built-in Oracle system procedures that
-- LogMiner (see below) relies on internally.

GRANT SELECT ANY TRANSACTION TO c##dbzuser;
-- Redo logs are organized around "transactions" (a group of changes
-- that were committed together). This lets Debezium read transaction
-- metadata so it only reports changes that were actually committed,
-- not ones that were rolled back.

GRANT LOGMINING TO c##dbzuser;
-- THE most important grant here. LogMiner is Oracle's own built-in
-- tool for reading and interpreting redo logs in a structured way.
-- Debezium uses LogMiner under the hood -- without this permission,
-- Debezium cannot mine the logs at all.

GRANT CREATE TABLE TO c##dbzuser;
GRANT CREATE SEQUENCE TO c##dbzuser;
-- Debezium keeps its own small "bookkeeping" tables inside the database
-- to track its progress (e.g. "I've already processed logs up to this
-- point"). These grants let it create those tracking objects.

GRANT LOCK ANY TABLE TO c##dbzuser;
GRANT ALTER ANY TABLE TO c##dbzuser;
-- Occasionally needed by LogMiner for internal consistency when it
-- needs to briefly lock or inspect table structures while mining.

GRANT SET CONTAINER TO c##dbzuser;
-- Lets this CDB-level user switch into our specific pluggable database
-- (XEPDB1) to actually read our inventory table's data, since the user
-- itself was created at the root/CDB level, not inside XEPDB1.

-- Analogy for this whole block: think of Debezium as a security guard
-- reviewing a building's CCTV footage (the redo logs). To do that job
-- properly, the guard needs: a badge to enter the building (CREATE
-- SESSION), access to view any room's footage (SELECT ANY TABLE), a
-- copy of the building directory (SELECT_CATALOG_ROLE), access to the
-- actual CCTV system (LOGMINING), and a small desk to keep their own
-- notes (CREATE TABLE/SEQUENCE).
