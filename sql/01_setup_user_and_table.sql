-- =====================================================================
-- File: 01_setup_user_and_table.sql
-- Purpose: Create the application database user and the core inventory
--          table that this project tracks for real-time change events.
--
-- How to run this file:
--   1. Connect to the database as the "system" admin user:
--      docker exec -it oracle-xe sqlplus system/MyPassword123@//localhost:1521/XEPDB1
--   2. Paste these commands in one at a time, or run the whole file with:
--      @01_setup_user_and_table.sql   (if the file is inside the container)
-- =====================================================================


-- ---------------------------------------------------------------------
-- STEP 1: Create a dedicated application user
-- ---------------------------------------------------------------------
-- Why do we do this instead of just using the "system" admin account?
-- Think of "system" like the master key to an entire apartment building --
-- it can open every door, rewire the electricity, anything. We don't want
-- our application using that master key for everyday work, because one
-- mistake (a bad query, a bug) could damage the whole building.
-- Instead, we create "myapp" -- a key that only opens OUR apartment
-- (our own tables and data). This is a standard real-world practice
-- called the "Principle of Least Privilege": give an account only the
-- access it actually needs, nothing more.

CREATE USER myapp IDENTIFIED BY MyPassword123;
-- CREATE USER myapp        -> creates a new database login called "myapp"
-- IDENTIFIED BY ...        -> sets its password

GRANT CONNECT, RESOURCE, DBA TO myapp;
-- CONNECT   -> allows this user to log in to the database at all
-- RESOURCE  -> allows this user to create objects like tables, indexes
-- DBA       -> gives broad admin rights (fine for local learning; in a
--              real company, you would grant much narrower permissions)

ALTER USER myapp QUOTA UNLIMITED ON USERS;
-- Oracle organizes stored data into "tablespaces" (think of them as
-- storage drives). By default, a brand-new user has ZERO space quota,
-- meaning it technically can't save any data even after CREATE TABLE
-- succeeds. This line says: "myapp is allowed to use as much space as
-- it needs on the USERS tablespace."


-- ---------------------------------------------------------------------
-- STEP 2: Switch to the new user
-- ---------------------------------------------------------------------
-- (Run this as a separate connection, or use CONNECT if inside SQL*Plus)
-- CONNECT myapp/MyPassword123@//localhost:1521/XEPDB1


-- ---------------------------------------------------------------------
-- STEP 3: Create the "inventory" table
-- ---------------------------------------------------------------------
-- This table represents stock levels at different dark stores (small
-- warehouses used for fast local deliveries, like Blinkit/Zepto use).
-- Every time a row in this table changes -- for example, stock_quantity
-- drops because someone bought milk -- that change is what our whole
-- CDC (Change Data Capture) pipeline will detect and stream out.

CREATE TABLE inventory (
    item_id         NUMBER PRIMARY KEY,   -- unique ID per product, e.g. 101
    item_name       VARCHAR2(100),        -- e.g. 'Amul Milk 500ml'
    dark_store_id   VARCHAR2(20),         -- which warehouse, e.g. 'DS_DELHI_01'
    stock_quantity  NUMBER,               -- how many units are left -- THE
                                           -- field we care about most, since
                                           -- this is what changes constantly
    price           NUMBER(10,2),         -- price with 2 decimal places
    last_updated    TIMESTAMP DEFAULT SYSTIMESTAMP  -- auto-filled with the
                                           -- current time whenever a row
                                           -- is inserted, unless overridden
);

-- Why does item_id have to be a PRIMARY KEY?
-- CDC tools like Debezium need a reliable way to say "THIS row changed."
-- A primary key is a column (or set of columns) guaranteed to be unique
-- per row -- like a fingerprint. Without one, Debezium cannot reliably
-- tell rows apart when reporting changes.


-- ---------------------------------------------------------------------
-- STEP 4: Insert some sample data
-- ---------------------------------------------------------------------
-- Three products across two different dark stores, so we can later see
-- CDC events firing when we update these rows (e.g. simulate a sale
-- by reducing stock_quantity).

INSERT INTO inventory VALUES (101, 'Amul Milk 500ml', 'DS_DELHI_01', 50, 28.00, SYSTIMESTAMP);
INSERT INTO inventory VALUES (102, 'Maggi Noodles', 'DS_DELHI_01', 120, 14.00, SYSTIMESTAMP);
INSERT INTO inventory VALUES (103, 'Britannia Bread', 'DS_MUMBAI_01', 30, 40.00, SYSTIMESTAMP);

COMMIT;
-- IMPORTANT: In Oracle, changes made by INSERT / UPDATE / DELETE are not
-- permanently saved until you COMMIT. Until then, they only exist in
-- YOUR session, like a draft. COMMIT makes them final and visible to
-- everyone else -- including tools like Debezium that read the redo logs,
-- which only record COMMITTED changes.
-- (You can undo uncommitted changes with ROLLBACK; instead.)


-- ---------------------------------------------------------------------
-- STEP 5: Verify
-- ---------------------------------------------------------------------
SELECT * FROM inventory;
-- Should show all 3 rows we just inserted.
