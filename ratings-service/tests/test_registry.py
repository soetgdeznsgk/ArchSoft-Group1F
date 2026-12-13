"""Registro de la réplica en bololo_registry, contra un Consul simulado por HTTP."""

from __future__ import annotations

import asyncio
import json
import threading
from contextlib import suppress
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import pytest

from app.registry import RegistrySettings, ServiceRegistration


class FakeConsul(ThreadingHTTPServer):
    def __init__(self) -> None:
        super().__init__(("127.0.0.1", 0), Handler)
        self.services: dict[str, dict] = {}
        self.tokens: set[str | None] = set()
        self.registrations = 0
        self.down = False


class Handler(BaseHTTPRequestHandler):
    server: FakeConsul

    def _reply(self, status: int, body: dict | None = None) -> None:
        payload = json.dumps(body).encode() if body is not None else b""
        self.send_response(status)
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def do_GET(self) -> None:
        service = self.server.services.get(self.path.rsplit("/", 1)[1])
        if self.server.down:
            self._reply(500)
        else:
            self._reply(200, service) if service else self._reply(404)

    def do_PUT(self) -> None:
        self.server.tokens.add(self.headers["X-Consul-Token"])
        raw = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        if self.path == "/v1/agent/service/register":
            body = json.loads(raw)
            self.server.services[body["ID"]] = body
            self.server.registrations += 1
        else:
            self.server.services.pop(self.path.rsplit("/", 1)[1], None)
        self._reply(200)

    def log_message(self, *args) -> None:
        pass


@pytest.fixture
def consul():
    server = FakeConsul()
    threading.Thread(target=server.serve_forever, daemon=True).start()
    yield server
    server.shutdown()
    server.server_close()


@pytest.fixture
async def registration(consul):
    settings = RegistrySettings(
        url=f"http://127.0.0.1:{consul.server_port}", token="secreto", service="ratings-service", heartbeat_s=0.02
    )
    replica = ServiceRegistration(settings)
    task = asyncio.create_task(replica.run())
    yield replica
    task.cancel()
    with suppress(asyncio.CancelledError):
        await task


async def eventually(condition) -> None:
    async with asyncio.timeout(3):
        while not condition():
            await asyncio.sleep(0.01)


async def test_registers_its_own_address_and_health_check(consul, registration):
    await eventually(lambda: consul.services)
    (service,) = consul.services.values()
    assert service["Name"] == "ratings-service"
    assert (service["Address"], service["Port"]) == ("127.0.0.1", 8000)
    assert service["Check"]["HTTP"] == "http://127.0.0.1:8000/healthz"
    assert consul.tokens == {"secreto"}


async def test_heartbeat_does_not_register_again(consul, registration):
    await eventually(lambda: consul.services)
    await asyncio.sleep(0.2)
    assert consul.registrations == 1


async def test_registers_again_when_the_registry_restarts_empty(consul, registration):
    await eventually(lambda: consul.services)
    consul.down = True
    consul.services.clear()
    await asyncio.sleep(0.1)
    assert not consul.services
    consul.down = False
    await eventually(lambda: consul.services)


async def test_registers_again_when_its_address_changed(consul, registration):
    await eventually(lambda: consul.services)
    (service,) = consul.services.values()
    service["Address"] = "10.0.0.9"
    await eventually(lambda: next(iter(consul.services.values()))["Address"] == "127.0.0.1")


async def test_deregisters_on_shutdown(consul):
    replica = ServiceRegistration(
        RegistrySettings(url=f"http://127.0.0.1:{consul.server_port}", token="secreto", service="ratings-service")
    )
    replica._ensure_registered()
    assert consul.services
    await replica.deregister()
    assert not consul.services


async def test_deregister_without_registry_does_not_fail():
    await ServiceRegistration(
        RegistrySettings(url="http://127.0.0.1:1", token="secreto", service="ratings-service")
    ).deregister()


def test_without_registry_url_the_service_does_not_register(monkeypatch):
    monkeypatch.delenv("REGISTRY_URL", raising=False)
    assert RegistrySettings.from_env() is None


def test_token_is_read_from_the_secret_file(monkeypatch, tmp_path):
    secret = tmp_path / "token"
    secret.write_text("abc\n")
    monkeypatch.setenv("REGISTRY_URL", "http://registry:8500/")
    monkeypatch.setenv("REGISTRY_SERVICE", "ratings-service")
    monkeypatch.setenv("REGISTRY_TOKEN_FILE", str(secret))
    assert RegistrySettings.from_env() == RegistrySettings("http://registry:8500", "abc", "ratings-service")
