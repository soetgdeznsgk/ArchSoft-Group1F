-- Esquema del Lobby Manager. Se aplica al arrancar el servicio y es idempotente.
-- Descripción de cada tabla: docs/MODELO_DATOS.md

CREATE TABLE IF NOT EXISTS players (
    id          TEXT PRIMARY KEY,
    nickname    TEXT NOT NULL CHECK (char_length(nickname) BETWEEN 1 AND 20),
    account_id  TEXT UNIQUE,
    created_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);

ALTER TABLE players ADD COLUMN IF NOT EXISTS account_id TEXT;
CREATE UNIQUE INDEX IF NOT EXISTS players_account_id ON players (account_id);

CREATE TABLE IF NOT EXISTS lobbies (
    id          TEXT PRIMARY KEY,
    code        TEXT NOT NULL,
    mode        TEXT NOT NULL DEFAULT 'CLASSIC' CHECK (mode IN ('CLASSIC', 'CHAMELEON')),
    status      TEXT NOT NULL DEFAULT 'WAITING' CHECK (status IN ('WAITING', 'IN_GAME', 'CLOSED')),
    game_id     TEXT UNIQUE,
    created_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
    started_at  TIMESTAMPTZ,
    closed_at   TIMESTAMPTZ,
    CHECK ((status = 'WAITING') = (game_id IS NULL))
);

-- Bases creadas antes de los modos de juego: sus salas quedan como CLASSIC.
ALTER TABLE lobbies ADD COLUMN IF NOT EXISTS mode TEXT NOT NULL DEFAULT 'CLASSIC'
    CHECK (mode IN ('CLASSIC', 'CHAMELEON'));

-- El código solo debe ser único entre las salas vivas; una sala cerrada lo libera.
CREATE UNIQUE INDEX IF NOT EXISTS lobbies_active_code ON lobbies (code) WHERE status <> 'CLOSED';
-- GET /api/lobbies: las salas en espera más recientes, sin recorrer las demás.
CREATE INDEX IF NOT EXISTS lobbies_waiting_created ON lobbies (created_at) WHERE status = 'WAITING';

CREATE TABLE IF NOT EXISTS lobby_players (
    lobby_id    TEXT NOT NULL REFERENCES lobbies (id) ON DELETE CASCADE,
    player_id   TEXT NOT NULL REFERENCES players (id),
    seat        SMALLINT NOT NULL,
    joined_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (lobby_id, player_id),
    UNIQUE (lobby_id, seat)
);

CREATE INDEX IF NOT EXISTS lobby_players_player ON lobby_players (player_id);

-- Último latido del SSE del jugador, venga de la réplica que venga. Null si nunca abrió la sala de espera.
-- Con él cualquier réplica decide quién cerró la página (presencia compartida, docs/p4/escalamiento-horizontal.md).
ALTER TABLE lobby_players ADD COLUMN IF NOT EXISTS last_seen TIMESTAMPTZ;

-- game_id como clave primaria es lo que hace idempotente el registro del resultado (RNF-04).
CREATE TABLE IF NOT EXISTS game_results (
    game_id     TEXT PRIMARY KEY,
    lobby_id    TEXT NOT NULL UNIQUE REFERENCES lobbies (id),
    winner_id   TEXT REFERENCES players (id),
    end_reason  TEXT,
    payload     JSONB NOT NULL,
    recorded_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Null mientras el resultado no llegue al broker: esta columna es la bandeja de salida hacia Ratings.
ALTER TABLE game_results ADD COLUMN IF NOT EXISTS published_at TIMESTAMPTZ;
CREATE INDEX IF NOT EXISTS game_results_unpublished ON game_results (recorded_at) WHERE published_at IS NULL;
