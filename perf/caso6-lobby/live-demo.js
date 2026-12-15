import http from 'k6/http';
import exec from 'k6/execution';
import { check, sleep } from 'k6';
import { Counter, Trend } from 'k6/metrics';

const BASE_URL = __ENV.BASE_URL || 'https://localhost';
const VUS = Number(__ENV.VUS || 50);
const DURATION = __ENV.DURATION || '20s';
const THINK_TIME = Number(__ENV.THINK_TIME || 0.2);
const lobbyRequests = new Counter('lobby_requests');
const lobbyRequestDuration = new Trend('lobby_request_duration', true);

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
  thresholds: {
    'http_req_failed{fase:carga}': ['rate<0.01'],
    'checks{fase:carga}': ['rate>0.99'],
  },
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

export default function (tokens) {
  const token = tokens[exec.vu.idInTest - 1];
  if (!token) {
    throw new Error(`No hay sesión para el VU ${exec.vu.idInTest}`);
  }
  const headers = { Authorization: `Bearer ${token}` };
  const tags = { fase: 'carga' };
  const created = measure(http.post(`${BASE_URL}/api/lobbies`, null, { headers, tags }), tags);

  if (!check(created, { 'crear sala devuelve 201': (r) => r.status === 201 }, tags)) {
    return;
  }
  const lobbyId = created.json('id');
  if (!lobbyId) {
    check(created, { 'crear sala devuelve un id': (r) => Boolean(r.json('id')) }, tags);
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
  check(
    measure(http.post(`${BASE_URL}/api/lobbies/${lobbyId}/leave`, null, { headers, tags }), tags),
    { 'salir de sala devuelve 204': (r) => r.status === 204 },
    tags,
  );
  sleep(THINK_TIME);
}
