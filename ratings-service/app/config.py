"""Configuración del servicio, leída del entorno."""

from __future__ import annotations

import os
from dataclasses import dataclass
from pathlib import Path
from urllib.parse import quote


@dataclass(frozen=True)
class Settings:
    database_url: str
    rabbitmq_url: str
    # bololo_ratings_read: solo consultas, sobre la réplica y sin consumir partidas.
    read_only: bool = False

    initial_rating: float = 1000
    # Máximo que se puede ganar o perder en una partida.
    k_factor: float = 32
    # Con menos cuentas no hay rivales reales: los bots e invitados no dan puntos.
    min_rated_accounts: int = 2

    db_connect_timeout_s: float = 30
    broker_retry_s: float = 3
    # Cada cuánto el lado de lectura vuelve a elegir nodo.
    read_refresh_s: float = 10

    @classmethod
    def from_env(cls) -> Settings:
        def required(name: str) -> str:
            value = os.environ.get(name, "")
            if not value:
                raise RuntimeError(f"Falta la variable de entorno {name}")
            return value

        mode = os.environ.get("RATINGS_MODE", "write")
        if mode not in ("write", "read"):
            raise RuntimeError(f"RATINGS_MODE debe ser write o read, no {mode!r}")
        read_only = mode == "read"

        database_url = os.environ.get("DATABASE_URL")
        if not database_url:
            user = quote(required("POSTGRES_USER"), safe="")
            password_file = os.environ.get("POSTGRES_PASSWORD_FILE")
            password = quote(
                Path(password_file).read_text(encoding="utf-8").strip() if password_file else required("POSTGRES_PASSWORD"),
                safe="",
            )
            port = os.environ.get("POSTGRES_PORT", "5432")
            hosts = ",".join(
                f"{host.strip()}:{port}" for host in os.environ.get("POSTGRES_HOST", "ratings-postgres").split(",")
            )
            database = required("POSTGRES_DB")
            # Con dos nodos, el cliente encuentra solo al que le sirve, también después de una promoción.
            target = "prefer-standby" if read_only else "primary"
            database_url = f"postgresql://{user}:{password}@{hosts}/{database}?target_session_attrs={target}"

        rabbitmq_url = "" if read_only else required("RABBITMQ_URL")
        return cls(database_url=database_url, rabbitmq_url=rabbitmq_url, read_only=read_only)
