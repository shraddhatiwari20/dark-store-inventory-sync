# Kafka + Kafka Connect + Debezium Setup

This document explains the second half of our CDC pipeline: how change
events actually get from Oracle's redo logs into Kafka, and how we
configured each piece.

---

## The pieces involved, and why each one exists

Our full pipeline looks like this:

```
Oracle DB  →  Debezium (running inside Kafka Connect)  →  Kafka Topic
```

But to run Kafka itself, a few supporting pieces are needed too. All of
them are defined together in one file: `docker-compose.yml`, which lets
us start every piece with a single command instead of running four
separate `docker run` commands by hand.

### 1. Zookeeper

Kafka is a **distributed system** -- in a real deployment, multiple
Kafka "broker" servers work together. They need a central coordinator
to track things like "which broker is currently the leader for this
topic." Zookeeper is that coordinator. (Newer Kafka versions can run
without Zookeeper using a mode called "KRaft," but the Zookeeper-based
setup is still the most common one to learn, so that's what we used.)

**Analogy:** if multiple Kafka brokers are branch offices, Zookeeper is
the head office that keeps track of which branch is currently
responsible for what.

### 2. Kafka (the broker)

This is the actual message broker -- the system that stores topics and
lets producers write to them and consumers read from them. We configured
it with two separate "listener" addresses: one for other containers to
talk to it internally (`kafka:29092`) and one for our own laptop to
reach it from outside Docker (`localhost:9092`) -- like a building having
a staff-only entrance and a main entrance, both leading to the same
place.

### 3. Kafka Connect (running the Debezium plugin)

Kafka Connect is a **framework for moving data in and out of Kafka**
using plug-in "connectors" -- you don't write custom code, you just
configure a connector via a REST API (HTTP requests), and Kafka Connect
runs it for you. Debezium is one such connector -- specifically a
**source connector** (it pulls data *into* Kafka, as opposed to a "sink"
connector which pushes data *out*).

We used the `debezium/connect` Docker image, which comes with several
database connectors pre-installed (MySQL, Postgres, Oracle, SQL Server,
etc.) -- we only needed the Oracle one.

---

## Problem #1: Oracle connector couldn't actually connect (missing driver)

**Error seen:** `Unable to resolve Oracle database version`

**Cause:** Due to Oracle's licensing terms, Debezium's Docker image
cannot legally bundle Oracle's own JDBC driver (the piece of software
that knows how to actually speak Oracle's specific network protocol).
Without it, Debezium has the logic to read change events, but no way to
actually talk to Oracle at all.

**Fix:** We downloaded the official Oracle JDBC driver (a `.jar` file)
from Maven Central (a public, free repository), and used a Docker
**volume mount** to place it inside the Kafka Connect container, at the
exact folder where the Oracle connector plugin looks for its supporting
files. One subtlety we ran into: a volume mount *replaces* the target
folder entirely rather than adding to it, so we first had to copy the
original Debezium-provided files out of the container (using
`docker cp`), combine them with our new driver file in one local folder,
and mount *that* combined folder -- otherwise we'd overwrite Debezium's
own connector files and Kafka Connect could no longer find the
`OracleConnector` class at all.

---

## Registering the connector

Kafka Connect exposes a REST API on port 8083. To create a connector,
you send a `POST` request to `http://localhost:8083/connectors` with a
JSON body describing the connector's configuration. The final, working
configuration is saved in `connectors/inventory-connector-config.json`
in this repo.

### Key configuration fields explained

| Field | What it means |
|---|---|
| `connector.class` | Which connector implementation to use -- here, Debezium's Oracle connector |
| `database.hostname: host.docker.internal` | A special Docker DNS name meaning "reach out of this container, to the host machine" -- needed because Oracle runs in a *separate* container from Kafka Connect (it wasn't started via the same docker-compose file) |
| `database.user` / `database.password` | The dedicated `c##dbzuser` account created specifically for Debezium |
| `topic.prefix: darkstore` | Kafka topics get auto-named using this prefix, e.g. `darkstore.MYAPP.INVENTORY` |
| `table.include.list` | Restricts Debezium to only watch the `inventory` table, not every table in the schema |
| `database.connection.adapter: logminer` | Tells Debezium explicitly to use Oracle's LogMiner tool to read redo logs |
| `schema.history.internal.kafka.topic` | A separate Kafka topic where Debezium tracks the table's structure (columns, types) over time -- needed for a "historized" connector like Oracle's, which must interpret older log entries against the schema as it existed at that time |
| `log.mining.strategy: online_catalog` | Tells Debezium to read table/column metadata directly from Oracle's live catalog, rather than waiting for it to be periodically embedded into the redo logs -- more reliable for small/low-traffic local setups like ours |

Every one of these fields exists to solve a real problem we hit while
getting this connector running -- see `docs/04-troubleshooting-log.md`
for the full story of each error and its fix.

---

## Verifying it works

Once running, you can watch events flow into the topic using Kafka's
built-in console consumer:

```
docker exec -it kafka kafka-console-consumer --bootstrap-server localhost:9092 --topic darkstore.MYAPP.INVENTORY --from-beginning
```

Each event is a JSON message with (among other fields):
- `"before"` -- the row's values before the change (null for inserts/snapshots)
- `"after"` -- the row's values after the change
- `"op"` -- the type of operation: `"r"` = read (snapshot), `"c"` = create/insert, `"u"` = update, `"d"` = delete

Numeric columns appear Base64-encoded (e.g. `"Zg=="`) rather than as
plain numbers -- this is Kafka Connect's `VariableScaleDecimal` format,
used to preserve exact precision for Oracle's `NUMBER` type. A
downstream consumer (like the Java API we'll build next) decodes this
automatically using the right deserializer library.
