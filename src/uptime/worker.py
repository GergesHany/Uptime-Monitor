"""Background worker: checks every monitor, stores the results, sleeps, repeats."""

import asyncio
import logging
from dataclasses import asdict

import httpx
from opentelemetry import metrics, trace
from opentelemetry.metrics import CallbackOptions, Observation
from opentelemetry.trace import Status, StatusCode
from sqlalchemy import select

from uptime.checker import check_url
from uptime.config import settings
from uptime.db import SessionLocal
from uptime.models import CheckResult, Monitor
from uptime.telemetry import setup_telemetry

log = logging.getLogger("uptime.worker")
tracer = trace.get_tracer("uptime.worker")
meter = metrics.get_meter("uptime.worker")

# Instruments are no-ops until setup_telemetry() installs a real MeterProvider.
# Prometheus names after remote-write: uptime_checks_total, uptime_check_duration_seconds,
# uptime_check_cycle_failures_total, uptime_monitor_up.
checks_counter = meter.create_counter(
    "uptime_checks", unit="1", description="Checks performed, by result (up/down)"
)
check_duration = meter.create_histogram(
    "uptime_check_duration", unit="s", description="Response time of successful HTTP checks"
)
cycle_failures = meter.create_counter(
    "uptime_check_cycle_failures", unit="1", description="Check cycles that raised an error"
)

# Last result per monitor; replaced every cycle so deleted monitors drop out of the gauge.
_last_status: dict[tuple[str, str], int] = {}


def _observe_monitor_up(_options: CallbackOptions) -> list[Observation]:
    return [
        Observation(value, {"monitor": name, "url": url})
        for (name, url), value in _last_status.items()
    ]


meter.create_observable_gauge(
    "uptime_monitor_up",
    callbacks=[_observe_monitor_up],
    description="1 if the monitor's last check was up, 0 if down",
)


async def run_once(client: httpx.AsyncClient) -> int:
    with SessionLocal() as session:
        monitors = session.scalars(select(Monitor)).all()

    outcomes = await asyncio.gather(*(check_url(client, m.url) for m in monitors))

    latest: dict[tuple[str, str], int] = {}
    with SessionLocal() as session:
        for monitor, outcome in zip(monitors, outcomes, strict=True):
            session.add(CheckResult(monitor_id=monitor.id, **asdict(outcome)))
            log.info("%s %s -> %s", "UP  " if outcome.is_up else "DOWN", monitor.url, outcome)

            result = "up" if outcome.is_up else "down"
            checks_counter.add(1, {"result": result})
            if outcome.latency_ms is not None:
                check_duration.record(outcome.latency_ms / 1000, {"result": result})
            latest[(monitor.name, monitor.url)] = int(outcome.is_up)
        session.commit()

    _last_status.clear()
    _last_status.update(latest)
    return len(monitors)


async def main() -> None:
    # basicConfig first: it does nothing once root has a handler (the OTel one).
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s %(message)s")
    setup_telemetry("uptime-worker")
    log.info("worker started, interval=%ss", settings.check_interval_seconds)
    async with httpx.AsyncClient(
        timeout=settings.check_timeout_seconds, headers={"User-Agent": "uptime-monitor/0.1"}
    ) as client:
        while True:
            # One trace per cycle: SQL queries and each HTTP check appear as child spans,
            # and log lines emitted inside it carry its trace_id (Loki -> Tempo link).
            with tracer.start_as_current_span("check-cycle") as span:
                try:
                    count = await run_once(client)
                    span.set_attribute("uptime.monitors", count)
                    log.info("checked %d monitors", count)
                except Exception as exc:
                    span.record_exception(exc)
                    span.set_status(Status(StatusCode.ERROR))
                    cycle_failures.add(1)
                    log.exception("check cycle failed")
            await asyncio.sleep(settings.check_interval_seconds)


if __name__ == "__main__":
    asyncio.run(main())
