import asyncio
import logging
import os
import time
from datetime import datetime

import asyncpg
import httpx
from fastapi import FastAPI, HTTPException
from fastapi.responses import Response
from prometheus_client import (
    CONTENT_TYPE_LATEST,
    Counter,
    Gauge,
    Histogram,
    generate_latest,
)
from pydantic import BaseModel, Field

logging.basicConfig(level=logging.INFO)
logger = logging.getLogger(__name__)

app = FastAPI(title="Bangkok Air Monitor Ingestor", version="1.0.0")

BANGKOK_STATIONS = [
    {"station_id": "@1862", "district": "Chatuchak"},
    {"station_id": "@1861", "district": "Din Daeng"},
    {"station_id": "@1857", "district": "Pathum Wan"},
    {"station_id": "@1834", "district": "Bang Na"},
    {"station_id": "@5773", "district": "Bangkok"},
]

WAQI_TOKEN = os.getenv("WAQI_TOKEN", "")
WAQI_BASE = "https://api.waqi.info/feed"

ingest_requests_total = Counter(
    "ingest_requests_total", "Total ingest requests", ["status"]
)
ingest_duration_seconds = Histogram(
    "ingest_duration_seconds", "Ingest request duration in seconds"
)
aqi_last_ingest_timestamp = Gauge(
    "aqi_last_ingest_timestamp", "Unix timestamp of last successful sensor ingest"
)

db_pool: asyncpg.Pool | None = None
db_healthy: bool = False
fetch_task: asyncio.Task | None = None


async def create_db_pool() -> asyncpg.Pool:
    retries = int(os.getenv("DB_CONNECT_RETRIES", "30"))
    delay = float(os.getenv("DB_CONNECT_DELAY_SECONDS", "2"))
    last_exc: Exception | None = None

    for attempt in range(1, retries + 1):
        try:
            return await asyncpg.create_pool(
                host=os.getenv("DB_HOST", "timescaledb"),
                port=int(os.getenv("DB_PORT", "5432")),
                database=os.getenv("DB_NAME", "aqi"),
                user=os.getenv("DB_USER", "postgres"),
                password=os.getenv("DB_PASSWORD"),
                min_size=2,
                max_size=10,
                command_timeout=10,
            )
        except Exception as exc:
            last_exc = exc
            logger.warning(
                "DB connection attempt %d/%d failed: %s", attempt, retries, exc
            )
            if attempt < retries:
                await asyncio.sleep(delay)

    raise last_exc or RuntimeError("DB connection failed")

class SensorReading(BaseModel):
    district: str = Field(min_length=1, max_length=100)
    station_id: str = Field(min_length=1, max_length=100)
    pm25: float = Field(ge=0, allow_inf_nan=False)
    timestamp: float | None = Field(default=None, ge=0, le=253402300799)

async def init_schema(pool: asyncpg.Pool) -> None:
    async with pool.acquire() as conn:
        await conn.execute("""
            CREATE TABLE IF NOT EXISTS sensor_readings (
                time        TIMESTAMPTZ      NOT NULL DEFAULT NOW(),
                district    TEXT             NOT NULL,
                station_id  TEXT             NOT NULL,
                pm25        DOUBLE PRECISION NOT NULL
            );
        """)
        await conn.execute("""
            CREATE TABLE IF NOT EXISTS station_aqi_latest (
                station_id TEXT PRIMARY KEY,
                district TEXT NOT NULL,
                reported_at TIMESTAMPTZ NOT NULL,
                aqi DOUBLE PRECISION NOT NULL CHECK (aqi >= 0 AND aqi <= 500)
            );
        """)
        try:
            await conn.execute(
                "SELECT create_hypertable('sensor_readings', 'time', if_not_exists => TRUE);"
            )
        except Exception as exc:
            logger.warning("Hypertable init skipped: %s", exc)

async def fetch_station_aqi(
    client: httpx.AsyncClient, station_id: str
) -> tuple[float, datetime] | None:
    try:
        response = await client.get(
            f"{WAQI_BASE}/{station_id}/", params={"token": WAQI_TOKEN}, timeout=10
        )
        response.raise_for_status()
        payload = response.json()
        if payload.get("status") != "ok":
            return None

        report = payload["data"]
        aqi = float(report["iaqi"]["pm25"]["v"])
        reported_at = datetime.fromisoformat(report["time"]["iso"])
        if not 0 <= aqi <= 500 or reported_at.utcoffset() is None:
            return None
        return aqi, reported_at
    except (httpx.HTTPError, KeyError, TypeError, ValueError) as exc:
        # HTTP errors can contain the request URL, which carries the token.
        logger.warning("WAQI report unavailable for %s (%s)", station_id, type(exc).__name__)
        return None


async def refresh_stations() -> list[dict]:
    if db_pool is None:
        raise RuntimeError("Database pool is unavailable")

    results = []
    started = time.monotonic()
    try:
        async with httpx.AsyncClient() as client:
            readings = await asyncio.gather(*(
                fetch_station_aqi(client, station["station_id"]) for station in BANGKOK_STATIONS
            ))

        async with db_pool.acquire() as conn:
            for station, reading in zip(BANGKOK_STATIONS, readings, strict=True):
                if reading is None:
                    continue
                aqi, reported_at = reading
                updated = await conn.fetchval("""
                    INSERT INTO station_aqi_latest (station_id, district, reported_at, aqi)
                    VALUES ($1, $2, $3, $4)
                    ON CONFLICT (station_id) DO UPDATE
                    SET reported_at = EXCLUDED.reported_at, aqi = EXCLUDED.aqi
                    WHERE EXCLUDED.reported_at > station_aqi_latest.reported_at
                    RETURNING reported_at
                """, station["station_id"], station["district"], reported_at, aqi)
                if updated:
                    aqi_last_ingest_timestamp.set_to_current_time()
                    ingest_requests_total.labels(status="success").inc()
                    results.append({"district": station["district"], "aqi": aqi})
    finally:
        ingest_duration_seconds.observe(time.monotonic() - started)
    return results


@app.post("/fetch-bangkok")
async def fetch_bangkok():
    if not db_healthy or db_pool is None:
        raise HTTPException(status_code=503, detail="Database unavailable")
    if not WAQI_TOKEN:
        raise HTTPException(status_code=503, detail="Live feed is disabled")
    try:
        results = await refresh_stations()
    except Exception:
        logger.exception("Station refresh failed")
        raise HTTPException(status_code=503, detail="Could not refresh station readings")
    return {"fetched": len(results), "stations": results}


async def auto_fetch_loop() -> None:
    while True:
        try:
            await refresh_stations()
        except Exception:
            ingest_requests_total.labels(status="error").inc()
            logger.exception("Scheduled station refresh failed")
        await asyncio.sleep(300)


@app.on_event("startup")
async def startup() -> None:
    global db_pool, db_healthy, fetch_task
    try:
        db_pool = await create_db_pool()
        await init_schema(db_pool)
        db_healthy = True
    except Exception as exc:
        logger.error("DB startup failed: %s", exc)
        raise

    if WAQI_TOKEN:
        fetch_task = asyncio.create_task(auto_fetch_loop())


@app.on_event("shutdown")
async def shutdown() -> None:
    if fetch_task is not None:
        fetch_task.cancel()
        await asyncio.gather(fetch_task, return_exceptions=True)
    if db_pool:
        await db_pool.close()


@app.post("/ingest", status_code=201)
async def ingest(reading: SensorReading):
    """Accept a manual PM2.5 concentration into the legacy sensor stream."""
    if not db_healthy or db_pool is None:
        ingest_requests_total.labels(status="error").inc()
        raise HTTPException(status_code=503, detail="Database unavailable")

    ts = reading.timestamp if reading.timestamp is not None else time.time()
    start = time.time()
    try:
        async with db_pool.acquire() as conn:
            await conn.execute(
                "INSERT INTO sensor_readings (time, district, station_id, pm25) VALUES (to_timestamp($1), $2, $3, $4)",
                ts, reading.district, reading.station_id, reading.pm25,
            )
        aqi_last_ingest_timestamp.set(time.time())
        ingest_requests_total.labels(status="success").inc()
        return {"status": "ok", "district": reading.district, "pm25": reading.pm25}
    except Exception as exc:
        ingest_requests_total.labels(status="error").inc()
        logger.error("Ingest failed: %s", exc)
        raise HTTPException(status_code=500, detail="Could not save the reading")
    finally:
        ingest_duration_seconds.observe(time.time() - start)


@app.get("/healthz")
async def healthz():
    return {"status": "alive"}


@app.get("/ready")
async def ready():
    if not db_healthy or db_pool is None:
        raise HTTPException(status_code=503, detail="DB pool not initialised")
    try:
        async with db_pool.acquire() as conn:
            await conn.fetchval("SELECT 1")
        return {"status": "ready"}
    except Exception as exc:
        raise HTTPException(status_code=503, detail=f"DB check failed: {exc}")


@app.get("/metrics")
async def metrics():
    return Response(generate_latest(), media_type=CONTENT_TYPE_LATEST)
