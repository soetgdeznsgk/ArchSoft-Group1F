import http from 'k6/http';
import exec from 'k6/execution';
import { check, sleep } from 'k6';
import { Counter, Trend } from 'k6/metrics';

const BASE_URL = __ENV.BASE_URL || 'https://localhost';
const VUS = Number(__ENV.VUS || 50);
const DURATION = __ENV.DURATION || '20s';
const THINK_TIME = Number(__ENV.THINK_TIME || 0.2);
const EXPECT_OUTAGE = __ENV.EXPECT_OUTAGE === 'true';
const RECOVERY_ATTEMPTS = Number(__ENV.RECOVERY_ATTEMPTS || 5);
const lobbyRequests = new Counter('lobby_requests');
const lobbyRequestDuration = new Trend('lobby_request_duration', true);
// Veces que un VU tuvo que salir de una sala que quedó abierta por una petición perdida.
const lobbyRecoveries = new Counter('lobby_recoveries');
// Veces que un VU no logró salir de esa sala. Debe ser 0.
const lobbyRecoveryFailures = new Counter('lobby_recovery_failures');
const thresholds = {
  'http_req_failed{fase:carga}': [EXPECT_OUTAGE ? 'rate>0.99' : 'rate<0.01'],
  'checks{fase:carga}': [EXPECT_OUTAGE ? 'rate<0.01' : 'rate>0.99'],
};

if (!EXPECT_OUTAGE) {
  thresholds.lobby_recovery_failures = ['count==0'];
}

export const options = {
  scenarios: {
    lobby_live_demo: {
      executor: 'constant-vus',
      vus: VUS,
      duration: DURATION,
      gracefulStop: '5s',
    },
  },
  summaryTrendStats: ['avg', 'min', 'med', 'max', 'p(90)', 'p(95)', 'p(99)'],
  thresholds,
};

export function setup() {
  const tokens = [];
  for (let i = 0; i < VUS; i += 1) {
    const response = http.post(
      `${BASE_URL}/auth/guest`,
      JSON.stringify({ nickname: `Live-${Date.now().toString(36)}-${i}` }),
      {
        headers: { 'Content-Type': 'application/json' },
        tags: { fase: 'sesion' },
      },
    );
    if (response.status !== 201 || !response.json('token')) {
      throw new Error(`No se pudo crear la sesión ${i + 1}: HTTP ${response.status}`);
    }
    tokens.push(response.json('token'));
  }
  console.log('LIVE_DEMO_READY');
  return tokens;
}

function measure(response, tags) {
  lobbyRequests.add(1, tags);
  lobbyRequestDuration.add(response.timings.duration, tags);
  return response;
}

// Una petición cortada a mitad de camino (por ejemplo, al caer una réplica) puede haber
// confirmado su efecto sin que el cliente lo sepa: el jugador queda dentro de una sala y
// toda creación posterior da 409 already_in_lobby. Un cliente real consulta su sesión y
// sale de esa sala; este VU hace lo mismo. Estas peticiones no pasan por measure(), así que
// no entran en lobby_requests ni en los umbrales de la fase de carga.
function recover(headers) {
  const tags = { fase: 'recuperacion' };
  for (let attempt = 0; attempt < RECOVERY_ATTEMPTS; attempt += 1) {
    if (attempt > 0) {
      sleep(THINK_TIME);
    }
    const session = http.get(`${BASE_URL}/api/session`, { headers, tags });
    if (session.status !== 200) {
      continue;
    }
    const stuck = session.json('lobby');
    if (!stuck || !stuck.id) {
      return;
    }
    const left = http.post(`${BASE_URL}/api/lobbies/${stuck.id}/leave`, null, { headers, tags });
    if (left.status === 204) {
      lobbyRecoveries.add(1);
      return;
    }
  }
  lobbyRecoveryFailures.add(1);
}

export default function (tokens) {
  const token = tokens[exec.vu.idInTest - 1];
  if (!token) {
    throw new Error(`No hay sesión para el VU ${exec.vu.idInTest}`);
  }
  const headers = { Authorization: `Bearer ${token}` };
  const tags = { fase: 'carga' };
  const created = measure(http.post(`${BASE_URL}/api/lobbies`, null, { headers, tags }), tags);

  if (!check(created, { 'crear sala devuelve 201': (r) => r.status === 201 }, tags)) {
    if (!EXPECT_OUTAGE) {
      recover(headers);
    }
    sleep(THINK_TIME);
    return;
  }
  const lobbyId = created.json('id');
  if (!lobbyId) {
    check(created, { 'crear sala devuelve un id': (r) => Boolean(r.json('id')) }, tags);
    if (!EXPECT_OUTAGE) {
      recover(headers);
    }
    sleep(THINK_TIME);
    return;
  }

  check(
    measure(http.get(`${BASE_URL}/api/lobbies/${lobbyId}`, { headers, tags }), tags),
    { 'consultar sala devuelve 200': (r) => r.status === 200 },
    tags,
  );
  check(
    measure(http.get(`${BASE_URL}/api/lobbies`, { headers, tags }), tags),
    { 'listar salas devuelve 200': (r) => r.status === 200 && Array.isArray(r.json()) },
    tags,
  );
  const left = check(
    measure(http.post(`${BASE_URL}/api/lobbies/${lobbyId}/leave`, null, { headers, tags }), tags),
    { 'salir de sala devuelve 204': (r) => r.status === 204 },
    tags,
  );
  if (!left && !EXPECT_OUTAGE) {
    recover(headers);
  }
  sleep(THINK_TIME);
}
