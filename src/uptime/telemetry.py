"""OpenTelemetry setup: traces, metrics and logs pushed over OTLP to the collector.

Telemetry is opt-in: nothing is configured unless OTEL_EXPORTER_OTLP_ENDPOINT is set
(docker-compose.yml sets it), so tests and `make api` / `make worker` behave as before.
The collector then fans the data out to Prometheus, Loki and Tempo
(see observability/otel-collector/config.yaml).
"""

import logging
import os
from importlib.metadata import PackageNotFoundError, version

from opentelemetry import metrics, trace
from opentelemetry.exporter.otlp.proto.grpc.log_exporter import OTLPLogExporter
from opentelemetry.exporter.otlp.proto.grpc.metric_exporter import OTLPMetricExporter
from opentelemetry.exporter.otlp.proto.grpc.trace_exporter import OTLPSpanExporter
from opentelemetry.instrumentation.httpx import HTTPXClientInstrumentor
from opentelemetry.instrumentation.logging.handler import LoggingHandler
from opentelemetry.instrumentation.sqlalchemy import SQLAlchemyInstrumentor
from opentelemetry.logs import set_logger_provider
from opentelemetry.sdk.logs import LoggerProvider
from opentelemetry.sdk.logs.export import BatchLogRecordProcessor
from opentelemetry.sdk.metrics import MeterProvider
from opentelemetry.sdk.metrics.export import PeriodicExportingMetricReader
from opentelemetry.sdk.resources import Resource
from opentelemetry.sdk.trace import TracerProvider
from opentelemetry.sdk.trace.export import BatchSpanProcessor

from uptime.db import engine


def _service_version() -> str:
    try:
        return version("uptime-monitor")
    except PackageNotFoundError:
        return "unknown"


def setup_telemetry(service_name: str) -> bool:
    """Configure OTLP exporters for all three signals. Returns False when disabled."""
    if not os.getenv("OTEL_EXPORTER_OTLP_ENDPOINT"):
        return False

    resource = Resource.create(
        {
            # OTEL_SERVICE_NAME wins if set; it becomes the "job" label in Prometheus
            # and the "service_name" label in Loki.
            "service.name": os.getenv("OTEL_SERVICE_NAME", service_name),
            "service.version": _service_version(),
            "deployment.environment": os.getenv("DEPLOYMENT_ENVIRONMENT", "local"),
        }
    )

    # Exporters read the endpoint from OTEL_EXPORTER_OTLP_ENDPOINT; an http:// URL
    # means plaintext gRPC, which is what the collector on the compose network speaks.
    tracer_provider = TracerProvider(resource=resource)
    tracer_provider.add_span_processor(BatchSpanProcessor(OTLPSpanExporter()))
    trace.set_tracer_provider(tracer_provider)

    reader = PeriodicExportingMetricReader(OTLPMetricExporter(), export_interval_millis=5000)
    metrics.set_meter_provider(MeterProvider(resource=resource, metric_readers=[reader]))

    logger_provider = LoggerProvider(resource=resource)
    logger_provider.add_log_record_processor(BatchLogRecordProcessor(OTLPLogExporter()))
    set_logger_provider(logger_provider)
    root = logging.getLogger()
    root.addHandler(LoggingHandler(level=logging.INFO, logger_provider=logger_provider))
    if root.level > logging.INFO:
        root.setLevel(logging.INFO)

    # Auto-instrumentation: a span for every SQL query and every outgoing HTTP check.
    SQLAlchemyInstrumentor().instrument(engine=engine)
    HTTPXClientInstrumentor().instrument()
    return True
