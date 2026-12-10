from uptime.telemetry import setup_telemetry


def test_telemetry_disabled_without_endpoint(monkeypatch):
    monkeypatch.delenv("OTEL_EXPORTER_OTLP_ENDPOINT", raising=False)
    assert setup_telemetry("uptime-test") is False
