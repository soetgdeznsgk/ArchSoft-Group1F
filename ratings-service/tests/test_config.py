"""Modos de escritura y de lectura, y conexión con los dos nodos de bololo_ratings_db."""

from __future__ import annotations

import asyncio

import pytest

from app.config import Settings
from app.main import create_app
from tests.conftest import TEST_DATABASE_URL, game_event

BASE = {"POSTGRES_USER": "u", "POSTGRES_PASSWORD": "p@ss", "POSTGRES_DB": "db"}
VARIABLES = (*BASE, "DATABASE_URL", "RATINGS_MODE", "POSTGRES_HOST", "POSTGRES_PORT", "POSTGRES_PASSWORD_FILE", "RABBITMQ_URL")


def load(monkeypatch, **env: str) -> Settings:
    for name in VARIABLES:
        monkeypatch.delenv(name, raising=False)
    for name, value in {**BASE, **env}.items():
        monkeypatch.setenv(name, value)
    return Settings.from_env()


def test_el_modo_de_escritura_busca_el_primario_entre_los_dos_nodos(monkeypatch):
    settings = load(monkeypatch, POSTGRES_HOST="uno,dos", RABBITMQ_URL="amqp://x")

    assert settings.database_url == "postgresql://u:p%40ss@uno:5432,dos:5432/db?target_session_attrs=primary"
    assert not settings.read_only


def test_el_modo_de_lectura_prefiere_la_replica_y_no_necesita_broker(monkeypatch, tmp_path):
    secret = tmp_path / "reader"
    secret.write_text("secreta\n")

    settings = load(monkeypatch, RATINGS_MODE="read", POSTGRES_HOST="dos,uno", POSTGRES_PASSWORD_FILE=str(secret))

    assert settings.database_url == "postgresql://u:secreta@dos:5432,uno:5432/db?target_session_attrs=prefer-standby"
    assert settings.read_only


def test_un_modo_desconocido_o_sin_broker_no_arranca(monkeypatch):
    with pytest.raises(RuntimeError, match="RATINGS_MODE"):
        load(monkeypatch, RATINGS_MODE="otro", RABBITMQ_URL="amqp://x")
    with pytest.raises(RuntimeError, match="RABBITMQ_URL"):
        load(monkeypatch)


async def test_el_modo_de_lectura_consulta_sin_consumir_partidas(ctx):
    await ctx.deliver(game_event([("ana", 1), ("beto", 2)]))
    app = create_app(Settings(database_url=TEST_DATABASE_URL, rabbitmq_url="", read_only=True, read_refresh_s=0.05))

    async with app.router.lifespan_context(app):
        board = await app.state.service.leaderboard("CLASSIC", 10)
        assert [p.nickname for p in board.players] == ["ana", "beto"]
        assert not app.state.consumer.connected

        backend = await app.state.pool.fetchval("SELECT pg_backend_pid()")
        await asyncio.sleep(0.2)
        assert await app.state.pool.fetchval("SELECT pg_backend_pid()") != backend, "las conexiones se renuevan"
