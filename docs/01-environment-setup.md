# Environment Setup

This document explains everything we did to get a working Oracle database
running locally, and *why* each piece was necessary. All of this runs for
free, entirely on a personal laptop, using Docker.

---

## 1. What is Docker, and why are we using it?

Docker lets you run software inside a lightweight, isolated "container" --
think of it like a sealed box that has everything a piece of software
needs to run (the right OS libraries, the right version of the software,
its configuration) already packed inside. This means:

- We don't have to manually install Oracle Database on our actual laptop
  (which is a complex, heavy install).
- If something breaks, we can just delete the container and start a fresh
  one in seconds -- no messy uninstall process.
- The exact same setup will work identically on any machine (a teammate's
  laptop, a cloud server, etc.) because the container carries its own
  environment with it.

**Analogy:** imagine buying furniture that comes as a fully pre-assembled
shipping container, instead of a flat-pack you have to build yourself
piece by piece, hoping you don't lose a screw. Docker containers are the
pre-assembled version of software.

## 2. What is WSL2, and why did we need it?

Docker containers are fundamentally a Linux technology -- the isolation
"magic" Docker uses is built into the Linux kernel. Windows doesn't have
this natively, so to run Docker on Windows, Docker Desktop uses **WSL2
(Windows Subsystem for Linux, version 2)** -- a real, lightweight Linux
environment that runs *inside* Windows.

**Analogy:** it's like Windows renting a small apartment (WSL2) next door
that's built entirely to Linux specifications, so Docker can live there
comfortably, while everything still feels integrated into your normal
Windows desktop.

We checked this with:
```
wsl --status
```
and confirmed WSL version 2 was already installed, so no extra install
step was needed.

## 3. Installing Docker Desktop

Downloaded and installed from docker.com, keeping the default option
"Use WSL 2 instead of Hyper-V" checked during setup. After installing,
Docker Desktop must be **running** (visible as a whale icon in the
system tray) for any `docker` command to work -- the CLI (`docker
--version`) can respond even if the engine isn't running yet, but actual
container commands (like `docker run`) need the full application open.

Verified with:
```
docker --version
docker compose version
docker run hello-world
```

The `hello-world` test container is a tiny official image whose only job
is to print a success message -- confirming Docker can download images,
start containers, and clean up after itself.

## 4. Running Oracle Database in a container

```
docker run -d --name oracle-xe -p 1521:1521 -e ORACLE_PASSWORD=MyPassword123 gvenzl/oracle-xe:21-slim
```

Breaking this down piece by piece:

| Part | Meaning |
|---|---|
| `-d` | "Detached" mode -- run in the background, don't tie up the terminal |
| `--name oracle-xe` | Give this container a friendly name to refer to later |
| `-p 1521:1521` | Map port 1521 on the laptop to port 1521 inside the container (1521 is Oracle's standard database port) |
| `-e ORACLE_PASSWORD=...` | Set an environment variable the image uses to configure the admin password on first startup |
| `gvenzl/oracle-xe:21-slim` | The specific, free, community-maintained image being used |

**Why this specific image (`gvenzl/oracle-xe`)?** Oracle's official
images involve more complex licensing/setup steps. `gvenzl/oracle-xe` is
a widely-used, actively maintained community image that packages the
free "Express Edition" of Oracle in a way that's simple to run with
Docker -- a common choice for learning and local development.

We watched startup progress with:
```
docker logs -f oracle-xe
```
and waited for the line `DATABASE IS READY TO USE!`, confirming Oracle
had finished its internal first-time initialization.

## 5. Connecting to the database

Two different ways to connect, and when each is needed:

### a) Network connection (the "normal" way)
```
docker exec -it oracle-xe sqlplus system/MyPassword123@//localhost:1521/XEPDB1
```
This goes through Oracle's **listener** -- a background service that
listens on port 1521 and routes incoming connections to the right
database. This only works when the database is fully up and running,
because the listener needs a running database to route to.

### b) Local/OS-level connection (the "always works" way)
```
docker exec -it oracle-xe sqlplus / as sysdba
```
This bypasses the listener entirely. Because `docker exec` already puts
us "inside" the same container as Oracle, Oracle trusts our OS-level
identity directly -- no username/password/network needed. This is the
only connection type that works while the database is **down**,
**starting up**, or in an intermediate state (like MOUNT) -- which is
exactly why it was needed during the ARCHIVELOG setup, when the
database had to be shut down and restarted.

**Analogy:** the network connection is like calling a building's front
desk to be let in -- if the front desk (listener) isn't staffed because
the building (database) is closed, you can't get through. The local
connection is like already having your own key to a side door -- it
works no matter what state the front desk is in.

## 6. Creating an application-specific database user

Rather than using the powerful built-in `system` admin account for
everyday work, we created a dedicated user:
```sql
CREATE USER myapp IDENTIFIED BY MyPassword123;
GRANT CONNECT, RESOURCE, DBA TO myapp;
ALTER USER myapp QUOTA UNLIMITED ON USERS;
```
This follows the **Principle of Least Privilege** -- a standard security
practice of giving any account only the access it actually needs. Full
details and the table creation are in `sql/01_setup_user_and_table.sql`.

---

**Summary of what's running right now:** a fully functional, free, local
Oracle Database, inside a Docker container, with our own `myapp` schema
and an `inventory` table containing sample data -- ready for the next
stage: enabling Change Data Capture (see `02-oracle-cdc-setup.md`).
