import asyncio
import logging
import os
import time

import asyncpg
from fastapi import FastAPI
from fastapi.responses import Response
from prometheus_client import (
    CONTENT_TYPE_LATEST,
    Counter,
    Gauge,
    generate_latest,
)

logging.basicConfig(level=logging.INFO)
logger = logging.getLogger(__name__)

app = FastAPI(title="Data Aggregator", version="1.0.0")

aggregation_runs_total = Counter(
    "aggregation_runs_total", "Total aggregation worker runs", ["status"]
)
aqi_computed_value = Gauge(
    "aqi_computed_value", "Latest computed AQI index", ["district"]
)
last_aggregation_timestamp = Gauge(
    "last_aggregation_timestamp", "Unix timestamp of last successful aggregation"
)

db_pool: asyncpg.Pool | None = None
aggregation_task: asyncio.Task | None = None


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
                max_size=5,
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


async def run_aggregation() -> None:
    while True:
        try:
            async with db_pool.acquire() as conn:
                rows = await conn.fetch("""
                    SELECT district, AVG(aqi) AS station_mean_aqi
                    FROM station_aqi_latest
                    WHERE reported_at BETWEEN NOW() - INTERVAL '3 hours' AND NOW()
                    GROUP BY district
                """)

            aqi_computed_value.clear()
            for row in rows:
                aqi_computed_value.labels(district=row["district"]).set(row["station_mean_aqi"])

            last_aggregation_timestamp.set(time.time())
            aggregation_runs_total.labels(status="success").inc()
            logger.info("Aggregation complete for %d districts", len(rows))

        except Exception as exc:
            aggregation_runs_total.labels(status="error").inc()
            logger.error("Aggregation error: %s", exc)

        await asyncio.sleep(60)


@app.on_event("startup")
async def startup() -> None:
    global db_pool, aggregation_task
    db_pool = await create_db_pool()
    aggregation_task = asyncio.create_task(run_aggregation())
    logger.info("Aggregation worker started")


@app.on_event("shutdown")
async def shutdown() -> None:
    if aggregation_task is not None:
        aggregation_task.cancel()
        await asyncio.gather(aggregation_task, return_exceptions=True)
    if db_pool:
        await db_pool.close()


@app.get("/healthz")
async def healthz():
    return {"status": "alive"}


@app.get("/metrics")
async def metrics():
    return Response(generate_latest(), media_type=CONTENT_TYPE_LATEST)
