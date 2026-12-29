# Bangkok Air Monitor

A Bangkok air-quality dashboard and Kubernetes operations project developed at university. The React map displays recent PM2.5 air quality index values from a fixed set of stations. Sample readings are clearly marked when the feed is empty or unavailable.

![Bangkok Air Monitor with explicitly labeled sample station readings](docs/demo.png)

## Try the dashboard

```sh
cp .env.example .env
# Set DB_PASSWORD in .env before starting.
docker compose up --build --wait
```

Open `http://127.0.0.1:5173`. The sample map works without a provider token. To activate authorized live reads, set `WAQI_TOKEN` and recreate the ingestor. Check [WAQI’s data-use terms](https://aqicn.org/api/) before sharing live results. The database and Redis are private to the Compose network, and the published web and diagnostic API ports bind to loopback.

```mermaid
flowchart LR
  WAQI[WAQI station feed] --> Ingest[Ingestor and station refresh]
  Ingest --> DB[(TimescaleDB)]
  DB --> API[Dashboard API]
  API <--> Cache[(Redis)]
  API --> Web[React map]
  DB --> Aggregate[District metrics worker]
  Aggregate --> Prometheus[Prometheus and Grafana]
```

The live path reports PM2.5 AQI as an index. The latest upstream timestamp controls deduplication and freshness. The read API returns `aqi` and `last_reading` for each visible district, omitting reports older than three hours. The server stores one latest report per station. Legacy manual concentration input is stored in its original table so old concentration rows cannot be confused with AQI.

## Kubernetes operations

The Kubernetes path uses the dedicated `guardian` Minikube profile. It builds and loads the images, then configures HPA, readiness probes, Prometheus, and Grafana. Set a database password in `.env`. WAQI and Discord credentials are optional. Run `bash setup.sh` with Docker, Minikube, kubectl, Helm, and OpenSSL available. Setup prints the local endpoints. The public ingress routes to the read-only map.

```sh
bash chaos/rto-test.sh pod
# Use only on a dedicated Minikube cluster with at least two schedulable nodes.
bash chaos/rto-test.sh node
```

The script times recovery of the desired number of ready dashboard replicas. It does not time a browser-visible outage. The targets are 30 seconds for pod recovery and 90 seconds for node recovery. The node run cordons one node, evicts its dashboard replicas, and uncordons it on exit. The database and cache remain in place. This validates dashboard replica relocation. The single-instance storage layer has no failover in this demo. Use `bash teardown.sh` to stop the profile and preserve local state.

The [verification workflow](.github/workflows/verify.yml) exercises Compose startup, the proxy, the station response, and stale-reading filtering with synthetic data. Public deployment requires real DNS and TLS, provider authorization, and validation on the target cluster.
