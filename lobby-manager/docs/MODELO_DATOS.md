# Modelo de datos: Lobby Manager (PostgreSQL)

PostgreSQL pertenece solo al Lobby Manager. Guarda jugadores (incluida la referencia a una cuenta de Auth), salas, quién está en cada sala y el resultado de cada partida. Las credenciales de cuenta viven en la base propia de Auth. El estado de la partida en curso no vive aquí: es de Game Logic (Redis).

El esquema está en [`app/schema.sql`](../app/schema.sql) y el servicio lo aplica al arrancar.

## 1. Diagrama

```mermaid
erDiagram
    players ||--o{ lobby_players : "está en"
    lobbies ||--o{ lobby_players : "tiene"
    lobbies ||--o| game_results : "termina en"
    players |o--o{ game_results : "gana"

    players {
        text id PK "p_ + 12 hex"
        text nickname "1 a 20 caracteres"
        text account_id UK "nulo para invitados"
        timestamptz created_at
    }
    lobbies {
        text id PK "l_ + 12 hex"
        text code "6 caracteres, único entre salas vivas"
        text mode "CLASSIC | CHAMELEON (por defecto CLASSIC)"
        text status "WAITING, IN_GAME o CLOSED"
        text game_id UK "g_ + 12 hex; nulo mientras espera"
        timestamptz created_at
        timestamptz started_at
        timestamptz closed_at
    }
    lobby_players {
        text lobby_id PK, FK
        text player_id PK, FK
        smallint seat "único por sala"
        timestamptz joined_at
        timestamptz last_seen "latido del SSE"
    }
    game_results {
        text game_id PK
        text lobby_id FK, UK
        text winner_id FK "nulo si no hay ganador único"
        text end_reason
        jsonb payload "lo que envió Go, completo"
        timestamptz recorded_at
    }
```

## 2. Tablas

### `players`

Un jugador invitado se crea por ingreso con nombre (RF-01). Para cuentas registradas, `account_id` guarda el UUID externo de Auth y tiene un índice único; es nulo en jugadores invitados. Las contraseñas no se guardan aquí. El `id` de jugador se genera en el Lobby y viaja firmado dentro del token de sesión. Dos jugadores pueden tener el mismo `nickname`.

### `lobbies`

| Columna | Notas |
|---|---|
| `id` | Identificador que usan las rutas y Go (`lobbyId`) |
| `code` | Código que se comparte para entrar (RF-05). Alfabeto sin `0 O 1 I L` para que se pueda dictar. El índice `lobbies_active_code` lo hace único solo entre salas no cerradas, así una sala cerrada libera su código |
| `status` | Ver los estados abajo |
| `game_id` | Lo genera el Lobby al iniciar. La restricción `(status = 'WAITING') = (game_id IS NULL)` impide una sala iniciada sin partida o una sala en espera con partida |

### `lobby_players`

Quién está en cada sala. `seat` es el orden de llegada y es el orden en que se envían los jugadores a Go, que lo usa como orden de la mesa. Si alguien sale, su asiento no se reutiliza: quien entra después recibe el siguiente número, así el orden relativo se conserva.

Al eliminar una sala vacía, sus filas se borran en cascada. En una sala cerrada se conservan como registro de quiénes jugaron.

`last_seen` es el último latido del SSE del jugador, venga de la réplica que venga: el stream lo renueva al conectar y cada 15 s. Queda nulo si el jugador nunca abrió la sala de espera. La limpieza de cualquier réplica saca de las salas `WAITING` a quien lleva más de 30 s sin latido (presencia compartida, Prototipo 4).

### `game_results`

Un registro por partida terminada (RF-36). `game_id` es la clave primaria: es lo que garantiza el registro único (RNF-04). `payload` guarda el cuerpo completo que envió Go (por ejemplo la tabla de posiciones), sin que este servicio tenga que conocer su forma. `published_at` queda nulo hasta que RabbitMQ confirma el evento `game.finished`; funciona como bandeja de salida hacia Ratings ([contrato](../../docs/ratings-service.md)).

## 3. Estados de la sala

```mermaid
stateDiagram-v2
    [*] --> WAITING: crear sala
    WAITING --> WAITING: entra o sale un jugador
    WAITING --> [*]: sale el último jugador (se elimina la fila)
    WAITING --> IN_GAME: iniciar con minPlayers (4 CLASSIC, 2 CHAMELEON) y Go acepta la partida
    IN_GAME --> CLOSED: Go reporta el resultado
    IN_GAME --> CLOSED: 3 h sin resultado
    CLOSED --> [*]
```

| Estado | Aparece en la lista | Se puede entrar o salir |
|---|---|---|
| `WAITING` | Sí | Sí |
| `IN_GAME` | No | No |
| `CLOSED` | No | No |

No hay tope de salas desde el Prototipo 4: el servicio escala con réplicas (docs/p4/escalamiento-horizontal.md).

## 4. Control de concurrencia

Los límites del reglamento deben cumplirse aunque varias peticiones lleguen a la vez, también a réplicas distintas: todos los candados son de PostgreSQL. Cada operación es una transacción que primero toma un candado, de modo que las que compiten se aplican una tras otra y la segunda ve lo que dejó la primera.

| Regla | Mecanismo | Qué pasaría sin él |
|---|---|---|
| Máximo 4 jugadores por sala (RF-06, ambos modos) | `SELECT ... FROM lobbies WHERE id = $1 FOR UPDATE` antes de contar los cupos | Dos jugadores verían 3 ocupados y entrarían ambos: 5 en la sala |
| Código de sala único entre las vivas | Índice único parcial `lobbies_active_code`; si dos réplicas eligen el mismo código a la vez, el `INSERT` se reintenta dentro de un savepoint | Dos salas vivas con el mismo código |
| Un jugador en una sola sala | `SELECT ... FROM players WHERE id = $1 FOR UPDATE` antes de revisar en qué sala está | El mismo jugador, con dos pestañas, quedaría en dos salas |
| Una sola partida por sala | El inicio bloquea la sala con `FOR UPDATE`; el segundo en llegar la encuentra `IN_GAME` y recibe la misma partida | Go recibiría dos partidas para la misma sala |
| Resultado registrado una vez (RNF-04) | `INSERT ... ON CONFLICT (game_id) DO NOTHING`, con la sala bloqueada | Un reintento de Go crearía un segundo resultado |

Los candados siempre se toman en el mismo orden (jugador, límite de salas, sala), así que dos transacciones nunca se esperan mutuamente.

`tests/test_concurrency.py` lanza estas carreras de verdad: 8 jugadores por 3 cupos, 15 creaciones simultáneas, un jugador entrando a 4 salas a la vez, 4 inicios simultáneos y el resultado enviado 6 veces en paralelo.

## 5. Consultas útiles

```sql
-- Salas vivas y cuántos jugadores tienen
SELECT l.code, l.status, count(lp.player_id) AS jugadores
FROM lobbies l LEFT JOIN lobby_players lp ON lp.lobby_id = l.id
WHERE l.status <> 'CLOSED' GROUP BY l.id;

-- Historial de partidas con su ganador
SELECT r.game_id, p.nickname AS ganador, r.end_reason, r.recorded_at
FROM game_results r LEFT JOIN players p ON p.id = r.winner_id
ORDER BY r.recorded_at DESC;
```

En el entorno de desarrollo: `docker compose -f lobby-manager/compose.dev.yaml exec postgres psql -U bololo -d bololo`.

## Modos de juego

`lobbies.mode` guarda el modo elegido al crear la sala (`POST /api/lobbies {"mode": "CHAMELEON"}`; sin cuerpo es `CLASSIC`). Se envía a Go en `POST /internal/games` y viaja en `Lobby.mode`, `LobbySummary.mode` y `GameAccess.mode` (evento SSE `game_starting`), para que el cliente abra la pantalla correcta.

| Modo | Mínimo para iniciar | Máximo en la sala | Reglas |
|---|---|---|---|
| `CLASSIC` | 4 | 4 | [docs/game-logic-design.md](../../docs/game-logic-design.md) |
| `CHAMELEON` | 2 | 4 | [game-logic/docs/MODO_CAMALEON.md](../../game-logic/docs/MODO_CAMALEON.md) |

Los límites están en `app/modes.py`. Las bases creadas antes de los modos reciben la columna con `ALTER TABLE ... ADD COLUMN IF NOT EXISTS` al arrancar; sus salas quedan como `CLASSIC`. En `game_results.payload` el resultado del camaleón trae `mode`, `endReason` (`all_colors` o `time_up`) y `standings` con `{player, colors, rank}`.
