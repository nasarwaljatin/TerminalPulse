# TerminalPulse

[![CI](https://github.com/nasarwaljatin/TerminalPulse/actions/workflows/ci.yml/badge.svg)](https://github.com/nasarwaljatin/TerminalPulse/actions/workflows/ci.yml)

Real-time monitoring for a fleet of card-payment (POS) terminals. Terminals report transactions and heartbeats over MQTT; TerminalPulse stores every transaction exactly once, shows fleet health on a live dashboard, flags terminals that are likely faulty, and sends remote commands (reboot, ping, clear queue) back to them.

**Live demos:**
- **AWS EC2 (Docker Compose): [13.237.244.225](http://13.237.244.225)** — 200 simulated terminals, always on.
- **Render: [terminalpulse.onrender.com](https://terminalpulse.onrender.com)** — 150 simulated terminals; a free instance, so the first visit after a quiet period takes about a minute to wake up.

## Highlights

- **Exactly-once storage on top of at-least-once delivery.** MQTT QoS 1 and Redis consumer groups both redeliver; a unique idempotency key and `ON CONFLICT DO NOTHING` make every redelivery harmless.
- **No acknowledged message is ever lost.** The gateway sends the MQTT PUBACK only after the message is in a Redis Stream, and acknowledges the stream entry only after the Postgres transaction commits.
- **Horizontally scalable.** Stateless gateway workers share one MQTT subscription and one Redis consumer group, so adding pods adds throughput; Kubernetes manifests include an HPA (2 → 6 pods).
- **Live dashboard.** Fleet state reaches the browser over WebSockets in 250 ms ticks; the header shows measured device-to-browser latency.
- **Fault detection.** A scikit-learn Isolation Forest scores each terminal's recent behaviour and explains every flag in plain terms, e.g. "temperature high: 71.0 C (fleet typical 38.0 C)".
- **Tested in CI on every push:** a 100,000-transaction reconciliation with 10% forced redelivery, a 5,000 msg/s load test that fails the build if p99 latency exceeds 200 ms, and an ML recall gate.

## Architecture

```mermaid
flowchart LR
  subgraph Terminals["POS terminals (simulated)"]
    T1[terminal] & T2[terminal] & T3[terminal]
  end
  T1 & T2 & T3 -- "MQTT QoS 1<br/>txn / hb / ack" --> B[(MQTT broker<br/>Mosquitto or embedded Aedes)]
  B -- "$share/tp-gateway" --> G1[gateway pod<br/>ingest + persist]
  B -- "$share/tp-gateway" --> G2[gateway pod<br/>ingest + persist]
  G1 & G2 -- "XADD, then PUBACK" --> R[(Redis Stream<br/>tp:ingest)]
  R -- "XREADGROUP batches" --> G1 & G2
  G1 & G2 -- "UNNEST batch insert<br/>ON CONFLICT DO NOTHING" --> PG[(PostgreSQL)]
  G1 & G2 -- "pub/sub tp:events" --> API[API + WebSocket hub]
  API -- "WebSocket ticks / 250 ms" --> D[React dashboard]
  J[jobs: scoring, retention] -- "per-terminal features" --> ML[FastAPI + scikit-learn<br/>Isolation Forest]
  J --> PG
  API -- "cmd (QoS 1)" --> B
```

1. Each terminal publishes to `tp/terminals/<id>/txn`, `/hb` (heartbeat) and `/ack` (command result) with QoS 1.
2. **ingest** appends each message to the Redis Stream and only then sends the PUBACK, so the broker redelivers anything the gateway didn't store.
3. **persist** reads up to 500 stream entries at a time, writes them in one Postgres transaction with multi-row `UNNEST` inserts, then `XACK`s them. Entries left pending by a crashed worker are reclaimed with `XAUTOCLAIM`.
4. Each batch's changes go out on Redis pub/sub; every **api** pod folds them into a WebSocket tick for its dashboards.
5. **jobs** builds features for each terminal every 30 s (transaction rate, decline and error rates, auth latency, missed heartbeats, battery, signal, temperature, offline queue, reboots), asks the ML service to score them, and prunes old rows.

## Tech stack

| Area | Technology |
| --- | --- |
| Gateway, simulator | TypeScript on Node.js 22, mqtt.js, Aedes, ioredis, node-postgres, Express 5, ws, zod, pino |
| Messaging and storage | MQTT (Mosquitto), Redis Streams + pub/sub, PostgreSQL 17 |
| Anomaly detection | Python 3.12, FastAPI, scikit-learn (Isolation Forest) |
| Dashboard | React, Vite, Tailwind CSS |
| Infrastructure | Docker, Docker Compose, Kubernetes (k3s) with HPA, Render, GitHub Actions |

## Repository layout

| Path | What it is |
| --- | --- |
| `services/gateway` | The gateway. One image; `ROLES` picks what a process runs: **ingest** (MQTT → Redis Stream), **persist** (stream → Postgres), **api** (REST, WebSocket hub, dashboard hosting), **jobs** (anomaly scoring, retention), **sim** (bundled simulator). Can run an embedded MQTT broker for single-container deploys. |
| `services/gateway/migrations` | Postgres schema, applied automatically on startup. |
| `services/simulator` | Fleet simulator (fault profiles, remote-command handling), plus the load test (`loadtest.ts`) and the exactly-once reconciliation test (`reconcile.ts`). |
| `services/ml` | FastAPI scoring service and the Isolation Forest, trained on a labeled synthetic fleet. |
| `dashboard` | React live dashboard. |
| `shared/fault-profiles.json` | Terminal behaviour (healthy and four fault types), shared by the simulator and the ML training-data generator. |
| `deploy/` | EC2 Docker Compose setup (`deploy/ec2`), Mosquitto config, Kubernetes manifests with the HPA and a load-test job, k3s bootstrap script. |
| `render.yaml` | Free deployment on Render (Blueprint). |
| `.github/workflows/ci.yml` | Build, ML recall gate, reconciliation test, load test, image publishing to GHCR, EC2 Compose smoke test. |

## Results

Measured by CI on GitHub-hosted runners (4 vCPU), with Mosquitto, Redis and Postgres on the same machine and two gateway workers. Numbers vary a little between runs; these are from a recent run on `main`.

| What | How it's measured | Result |
| --- | --- | --- |
| Throughput and latency | `loadtest.ts`: 1,000 terminals at 5,000 txn/s for 60 s after a 15 s warm-up. Latency is device timestamp → row committed in Postgres, computed in SQL. CI fails if p99 > 200 ms. | 4,967 txn/s, p50 16 ms, p95 27 ms, **p99 159 ms** |
| Exactly-once storage | `reconcile.ts`: 100,000 transactions, about 10% republished with the same idempotency key, while the gateways skip the stream ack on 5% of batches (`CHAOS_NOACK_RATE`) to force `XAUTOCLAIM` redelivery. The simulator's ledger is then compared with Postgres per terminal. | 100,000 txns + 9,927 redeliveries → **100,000 rows, 0 duplicates** |
| Fault detection | Isolation Forest trained without labels; its threshold is calibrated on a labeled validation split, then evaluated on 5,000 held-out terminals. CI fails if recall < 0.88. | **recall 0.90**, precision 0.83, false-positive rate 1.5% |

Recall by fault type: network degraded 1.00, overheating 0.92, battery failing 0.90, card-reader fault 0.80.

The autoscaling setup (Kubernetes HPA, 2 → 6 gateway pods at 60% CPU, driven by a 3x load job) is in `deploy/k8s` and can be reproduced on EC2 with the steps below; it isn't part of CI.

## Run it locally

### Option A: Docker Compose (whole stack)

```bash
docker compose up --build
```

Open <http://localhost:8080>. Compose starts Postgres, Redis, Mosquitto, two gateway workers (`ingest,persist`), one API/jobs process that also serves the dashboard, the ML service and a 1,000-terminal simulator. Terminals get flagged once they have 5 minutes of history.

Run the load test and the reconciliation test inside the Compose network, so Docker Desktop's port forwarding doesn't sit between 1,000 MQTT connections and the broker:

```bash
docker compose run --rm simulator node services/simulator/dist/loadtest.js --mqtt mqtt://mosquitto:1883 --api http://api:8080 --terminals 1000 --rate 5000 --duration 60
```

```bash
docker compose run --rm -e DATABASE_URL=postgres://terminalpulse:terminalpulse@postgres:5432/terminalpulse simulator node services/simulator/dist/reconcile.js --mqtt mqtt://mosquitto:1883 --txns 100000 --dup-rate 0.1 --terminals 1000 --rate 5000
```

### Option B: Node.js directly

Needs Node.js 22+, PostgreSQL, Redis 6.2+ and Python 3.12. Without `DATABASE_URL` / `REDIS_URL` the gateway connects to `postgres://terminalpulse:terminalpulse@localhost:5432/terminalpulse` and `redis://localhost:6379`.

```bash
npm ci && npm run build
```

Everything in one process, with the embedded MQTT broker and 200 simulated terminals:

```bash
MQTT_EMBEDDED=true ROLES=ingest,persist,api,jobs,sim SIM_TERMINALS=200 ML_URL=http://localhost:8000 STATIC_DIR=dashboard/dist node services/gateway/dist/index.js
```

The ML service, in a second terminal (on Windows, use `.venv\Scripts\` instead of `.venv/bin/`):

```bash
cd services/ml && python -m venv .venv && .venv/bin/pip install -r requirements.txt && .venv/bin/python train.py && .venv/bin/uvicorn app.main:app --port 8000
```

For dashboard hot reload, run `npm run dev -w dashboard` and open <http://localhost:5173> (it proxies `/api` and `/ws` to `:8080`).

## Configuration

All settings are environment variables; `.env.example` lists them. The main ones:

| Variable | Default | Meaning |
| --- | --- | --- |
| `ROLES` | `ingest,persist,api,jobs` | What this process runs (`sim` adds the bundled simulator). |
| `DATABASE_URL` | local Postgres | Postgres connection string. |
| `REDIS_URL` | `redis://localhost:6379` | Redis for the stream and pub/sub. |
| `MQTT_URL` | `mqtt://localhost:1883` | Broker to subscribe to. |
| `MQTT_EMBEDDED` | `false` | Run an in-process Aedes broker instead (single-container deploys). |
| `ML_URL` | (empty) | Scoring service URL; anomaly scoring is off without it. |
| `ADMIN_API_KEY` | (empty) | If set, remote commands require it in the `x-api-key` header. |
| `MQTT_INGEST_CONNECTIONS` | `16` | Parallel MQTT connections per ingest process. |
| `BATCH_SIZE` / `PERSIST_CONCURRENCY` | `500` / `2` | Stream entries per Postgres transaction / persist workers per process. |
| `RETENTION_HOURS` | `24` | Transactions older than this are pruned (also the dedupe window). |
| `SIM_TERMINALS` | `200` | Terminals simulated by the `sim` role. |

## API

| Endpoint | Description |
| --- | --- |
| `GET /api/overview` | Fleet summary: online/offline/flagged counts, approved/declined/error transactions, publish-to-persist latency. |
| `GET /api/terminals` | Terminal list; filter with `status`, `city`, `merchantId`, `firmware`, `q`, `limit`, `offset`. |
| `GET /api/terminals/:id` | One terminal's details and health. |
| `GET /api/terminals/:id/transactions` | Its recent transactions (`limit`, `status`). |
| `POST /api/terminals/:id/commands` | Send `{"command": "reboot" \| "ping" \| "clear_queue"}`; needs `x-api-key` when `ADMIN_API_KEY` is set. |
| `GET /api/anomalies` | Terminals currently flagged, with reasons. |
| `GET /api/transactions/recent` | Latest transactions across the fleet. |
| `GET /api/metrics`, `GET /api/metrics/latency` | Pipeline counters for this instance, publish-to-persist latency percentiles. |
| `GET /metrics` | Prometheus metrics. |
| `GET /healthz`, `GET /readyz` | Liveness; readiness (Postgres and Redis reachable, and on ingest workers every MQTT subscription confirmed). |
| `WS /ws` | Live fleet ticks for the dashboard. |

## Deploy for free

Two ways, neither needs anything installed on your computer:

- **AWS EC2 with Docker Compose:** the whole stack in Docker containers on one free-tier machine. Always on, no cold starts.
- **Render + Neon:** managed free services; this is what the live demo uses. Sleeps when idle.

Either way, the images come from GitHub Actions, which tests every push and publishes the images to GitHub Container Registry (`ghcr.io/nasarwaljatin/terminalpulse`, `ghcr.io/nasarwaljatin/terminalpulse-ml`).

### Option 1: AWS EC2 with Docker Compose

Runs Postgres, Redis, Mosquitto, the gateway, the API/dashboard, the ML service and a 200-terminal simulator as containers on a single `t3.micro` (1 GB RAM, plus 2 GB swap that the setup script adds). Only port 80 is open to the internet. CI runs this exact setup after every push to `main`: on a GitHub runner the whole stack used about 320 MB of memory, and the 1,000 msg/s load test measured p99 9 ms (expect higher latency on a `t3.micro`, which has slower CPUs).

**What it costs.** Accounts created on or after 15 July 2025 get the AWS Free plan: $100 in credits (up to $200 with the sign-up activities) for 6 months, and nothing is charged unless you upgrade to a paid plan. This setup uses about $13–14 of credits a month (the `t3.micro`, its public IPv4 address and a 20 GB disk). Older accounts get 750 hours a month of `t3.micro` and of a public IPv4 address free for their first 12 months. Either way, set a budget alert (step 1).

1. **Create the account.** Sign up at [aws.amazon.com](https://aws.amazon.com/free) and choose the **Free plan** (a card is needed for verification). In the console, pick a region near you in the top-right corner, e.g. **Asia Pacific (Mumbai)**. Then open **Billing → Budgets → Create budget → Use a template → Zero spend budget** so AWS emails you if anything ever costs money.
2. **Launch the instance.** Go to **EC2 → Launch instance** and set:
   - **Name:** `terminalpulse`
   - **Application and OS image:** Ubuntu Server 24.04 LTS or newer (marked *Free tier eligible*), 64-bit (x86)
   - **Instance type:** `t3.micro`
   - **Key pair:** *Create new key pair*, keep the downloaded `.pem` file (a backup way in; the browser terminal below doesn't need it)
   - **Network settings:** tick **Allow SSH traffic** (needed by the browser terminal) and **Allow HTTP traffic from the internet**
   - **Configure storage:** 20 GiB gp3

   Click **Launch instance**.
3. **Open a terminal on it.** Select the instance → **Connect** → **EC2 Instance Connect** → **Connect**. A Linux terminal opens in your browser.
4. **Install and start TerminalPulse** by pasting:

   ```bash
   git clone https://github.com/nasarwaljatin/TerminalPulse.git
   ```

   ```bash
   sudo bash TerminalPulse/deploy/ec2/setup.sh
   ```

   The script installs Docker, adds swap, generates a database password and an admin API key into `deploy/ec2/.env`, pulls the images and starts everything. It ends by printing the dashboard address.
5. **Open the dashboard** at `http://<public IPv4 address>` (shown on the instance's page). Type `http://` yourself; there's no HTTPS on a bare IP. 200 terminals come online within a minute, and anomaly flags appear after about 5 minutes of history.
6. **Send remote commands.** Click a terminal → *reboot / ping / clear queue*. Print the admin key the dashboard asks for with:

   ```bash
   grep ADMIN_API_KEY TerminalPulse/deploy/ec2/.env
   ```

7. **Keep the address fixed (optional).** The public IP changes if you stop and start the instance. To keep one address, go to **EC2 → Elastic IPs → Allocate**, then **Actions → Associate** it with the instance. Release it if you delete the instance, because an unattached Elastic IP is billed.

Run the load test on the instance (1,000 msg/s from 200 extra terminals for 60 s; prints p50/p95/p99):

```bash
cd ~/TerminalPulse/deploy/ec2 && sudo docker compose run --rm simulator node services/simulator/dist/loadtest.js --mqtt mqtt://mosquitto:1883 --api http://api:8080 --terminals 200 --rate 1000 --duration 60
```

A `t3.micro` has 2 vCPUs but is meant for light use: it can burst to full speed for a while, then slows down. A one-minute test is fine; a constant heavy load isn't.

Everyday commands, from `~/TerminalPulse/deploy/ec2`:

| Task | Command |
| --- | --- |
| Status | `sudo docker compose ps` |
| Logs | `sudo docker compose logs -f --tail 50 api` |
| Update to the latest images | `git pull && sudo docker compose pull && sudo docker compose up -d` |
| Stop / start | `sudo docker compose stop` / `sudo docker compose start` |
| Change the fleet size | edit `SIM_TERMINALS` in `.env`, then `sudo docker compose up -d` |

The containers restart on their own after a reboot. When you're done with the project, **terminate** the instance (and release any Elastic IP).

### Option 2: Render + Neon

| Piece | Free service | What runs there |
| --- | --- | --- |
| Gateway + MQTT broker + simulator + dashboard | Render web service | root `Dockerfile`, `ROLES=ingest,persist,api,jobs,sim`, embedded Aedes broker |
| Anomaly model | Render web service | `services/ml/Dockerfile` |
| Redis Streams + pub/sub | Render Key Value (25 MB) | |
| PostgreSQL | Neon (0.5 GB) | |
| Tests | GitHub Actions | `.github/workflows/ci.yml` with real Postgres, Redis and Mosquitto |

1. **Fork this repository** on GitHub. The fork's **Actions** tab runs CI on every push; the *Reconciliation* job prints the reconciliation summary and the load-test percentiles.
2. **Create the database.** Sign up at [neon.tech](https://neon.tech) → *New project* (region **AWS US West (Oregon)**, next to Render's default region) → *Connect* → copy the connection string. It looks like `postgresql://user:pass@ep-xxx.us-west-2.aws.neon.tech/neondb?sslmode=require`.
   *Using Supabase instead?* Copy the **Session pooler** URI and change the end to `?sslmode=no-verify`, because the pooler's certificate fails strict verification.
3. **Deploy on Render.** Sign up at [render.com](https://render.com) with GitHub → **New → Blueprint** → pick your fork. Render reads `render.yaml` and proposes `terminalpulse`, `terminalpulse-ml` and `terminalpulse-redis`, all on the Free plan, and asks for two values:
   - `DATABASE_URL`: the connection string from step 2.
   - `ML_URL`: the ML service's URL, e.g. `https://terminalpulse-ml.onrender.com`. Render adds a suffix when a name is taken; if the URL turns out different, update it later under *terminalpulse → Environment*.

   Click **Apply**. The first build takes about 5–10 minutes.
4. **Open the web service's URL.** On boot the tables are created, 150 simulated terminals come online and the dashboard starts updating. Anomaly flags appear after about 5 minutes of history.
5. **Send remote commands.** Click a terminal → *reboot / ping / clear queue*. The dashboard asks for the admin key: copy `ADMIN_API_KEY` from *terminalpulse → Environment* on Render.

Render redeploys on every push to `main`.

Free-tier notes:
- Free web services sleep after 15 minutes without traffic and take about a minute to wake. The simulator runs inside the service, so the fleet restarts when it wakes. Sleeping is what keeps both services within Render's 750 free instance-hours per month, so don't add an uptime pinger.
- If the dashboard shows "API unreachable" right after opening, the service is still waking up; it reconnects on its own.
- `render.yaml` caps the Redis stream at 10,000 entries (the free Key Value instance has 25 MB) and keeps 6 hours of transactions, which keeps a 0.5 GB Postgres under quota.
- The ML image also runs unchanged as a free Docker Space on Hugging Face (set `app_port: 8000`).
- To point a local simulator at the cloud broker: `MQTT_URL=wss://<your-service>.onrender.com/mqtt MQTT_USERNAME=terminal MQTT_PASSWORD=<from Render> npm run sim -- --terminals 50`

### Kubernetes on AWS EC2 (autoscaling, optional)

This reproduces the HPA scaling from 2 to 6 gateway pods. It needs a bigger instance than Option 1: Ubuntu 24.04 with at least 2 vCPU / 4 GB (e.g. `m7i-flex.large`, Free plan eligible but about 9x the credits of a `t3.micro`, so terminate it when you're done), with TCP 22 and 30080 open:

```bash
GH_OWNER=<your-github-user> bash deploy/ec2/k3s-bootstrap.sh
```

The script installs k3s (with metrics-server for the HPA), applies `deploy/k8s` with the images CI pushes to GHCR, and replaces the placeholder admin key with a random one saved in `~/.terminalpulse-admin-key`. On a fork, make your GHCR packages public or add a pull secret. The dashboard is then on `http://<instance-ip>:30080`.

Start the load job, which adds 3,400 txn/s on top of the simulator's 1,700 txn/s baseline, and watch the HPA scale the gateway:

```bash
kubectl apply -k deploy/k8s/loadtest
```

```bash
kubectl -n terminalpulse get hpa gateway -w
```

## Design notes

- **At-least-once in, exactly-once stored.** Instead of trying to prevent redelivery, every path converges on `INSERT … ON CONFLICT (idempotency_key) DO NOTHING`, and each batch's `RETURNING` shows how many rows were duplicates (shown on the dashboard).
- **Ack ordering.** Broker → gateway: the PUBACK goes out after `XADD`. Stream → Postgres: `XACK` comes after `COMMIT`. A crash at any point leaves the message un-acked upstream, never lost.
- **Throughput.** mqtt.js handles one QoS 1 message per connection at a time, so each pod opens several connections in one shared-subscription group. Persist workers amortize Postgres round-trips with 500-row `UNNEST` inserts, and sort rows by key so concurrent batches lock in the same order and can't deadlock.
- **Dedupe window = retention.** Idempotency keys live as long as their rows (`RETENTION_HOURS`). A redelivery older than that would be stored again; a production system would keep a longer-lived key table.
- **One source of truth for behaviour.** `shared/fault-profiles.json` drives both the simulator and the ML training-data generator, so live features and training features come from the same distribution. The model trains on 5–10 minute windows, matching what the live scorer sees.
- **Verdicts expire.** A flag is only shown while it's fresh, and features only use data from the current process's lifetime, so a restart doesn't flag the whole fleet.

## Tests

| Command | What it checks |
| --- | --- |
| `npm run typecheck` | TypeScript across the gateway, simulator and dashboard. |
| `cd services/ml && pip install -r requirements.txt -r requirements-dev.txt && pytest` | Isolation Forest recall ≥ 0.88 on held-out data, deterministic data generator, `/score` flags an overheating terminal with a temperature reason. |
| `node services/simulator/dist/reconcile.js --txns 100000 --dup-rate 0.1` | Ledger vs Postgres after 10% redelivery; exits non-zero on any mismatch. Needs a running gateway and `DATABASE_URL`. |
| `node services/simulator/dist/loadtest.js --rate 5000 --duration 60 --max-p99 200` | Throughput and publish-to-persist p50/p95/p99 from persisted rows; fails if p99 > 200 ms. Needs a running gateway and API. |

## License

[MIT](LICENSE) © 2026 Jatin Nasarwal
