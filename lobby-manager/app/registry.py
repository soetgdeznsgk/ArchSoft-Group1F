"""Registro de esta réplica en bololo_registry (Service Discovery, docs/p4/service-discovery.md).

Cada réplica anuncia su propia dirección al arrancar y la retira al apagarse. Consul le pregunta
a /healthz y solo entrega las réplicas sanas. El registro vive en la memoria de Consul, así que
la réplica revisa cada pocos segundos que siga ahí y, si Consul se reinició, se registra de nuevo.

El mismo archivo está en lobby-manager y en ratings-service: cada imagen se construye sola.
"""

from __future__ import annotations

import asyncio
import json
import logging
import os
import socket
from dataclasses import dataclass
from urllib.error import HTTPError
from urllib.parse import urlsplit
from urllib.request import Request, urlopen

log = logging.getLogger("registry")

TIMEOUT_S = 2


@dataclass(frozen=True)
class RegistrySettings:
    url: str
    token: str
    service: str
    port: int = 8000
    heartbeat_s: float = 5

    @classmethod
    def from_env(cls) -> RegistrySettings | None:
        """Sin REGISTRY_URL (pruebas y compose de desarrollo) el servicio funciona sin registrarse."""
        url = os.environ.get("REGISTRY_URL")
        if not url:
            return None
        path = os.environ.get("REGISTRY_TOKEN_FILE", "")
        try:
            with open(path, encoding="ascii") as file:
                token = file.read().strip()
        except OSError as exc:
            raise RuntimeError(f"No se pudo leer REGISTRY_TOKEN_FILE={path}: {exc}") from None
        return cls(url=url.rstrip("/"), token=token, service=os.environ["REGISTRY_SERVICE"])


class ServiceRegistration:
    def __init__(self, settings: RegistrySettings) -> None:
        self._settings = settings
        self._id = f"{settings.service}-{socket.gethostname()}"

    async def run(self) -> None:
        """Mantiene la réplica registrada para siempre. Si Consul no responde, el servicio sigue atendiendo."""
        available = True
        while True:
            try:
                if await asyncio.to_thread(self._ensure_registered):
                    log.info("Réplica %s registrada en %s", self._id, self._settings.url)
                available = True
            except Exception as exc:
                if available:
                    log.warning("El registro no responde (%r); reintento cada %s s", exc, self._settings.heartbeat_s)
                available = False
            await asyncio.sleep(self._settings.heartbeat_s)

    async def deregister(self) -> None:
        """Apagado ordenado: sale del catálogo sin esperar a que falle el chequeo de salud."""
        try:
            await asyncio.to_thread(self._call, "PUT", f"/v1/agent/service/deregister/{self._id}")
        except Exception as exc:
            log.warning("No se pudo retirar la réplica %s del registro: %r", self._id, exc)

    def _ensure_registered(self) -> bool:
        """Devuelve True si tuvo que registrarse."""
        address = self._own_address()
        current = self._call("GET", f"/v1/agent/service/{self._id}")
        if current and current["Address"] == address:
            return False
        self._call("PUT", "/v1/agent/service/register", self._definition(address))
        return True

    def _definition(self, address: str) -> dict:
        return {
            "ID": self._id,
            "Name": self._settings.service,
            "Address": address,
            "Port": self._settings.port,
            "Check": {
                "Name": "healthz",
                "HTTP": f"http://{address}:{self._settings.port}/healthz",
                "Interval": "1s",
                "Timeout": "3s",
                "FailuresBeforeCritical": 2,
                "DeregisterCriticalServiceAfter": "1m",
            },
        }

    def _own_address(self) -> str:
        """IP de esta réplica en la red del registro (services): las réplicas están en varias redes."""
        target = urlsplit(self._settings.url)
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as probe:
            probe.connect((target.hostname, target.port or 80))
            return probe.getsockname()[0]

    def _call(self, method: str, path: str, body: dict | None = None) -> dict | None:
        request = Request(
            self._settings.url + path,
            method=method,
            data=json.dumps(body).encode() if body is not None else None,
            headers={"X-Consul-Token": self._settings.token, "Content-Type": "application/json"},
        )
        try:
            with urlopen(request, timeout=TIMEOUT_S) as response:
                payload = response.read()
        except HTTPError as exc:
            if method == "GET" and exc.code == 404:
                return None
            raise
        return json.loads(payload) if payload else None
