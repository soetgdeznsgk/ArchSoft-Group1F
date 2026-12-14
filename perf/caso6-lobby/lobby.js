// Caso 6 · Salas del Lobby (Prototipo 4: Load Balancer + escalamiento horizontal).
// Camino: proxy -> gateway -> lobby-lb -> réplicas de lobby-manager -> postgres (+ fanout lobby.sse).
// Cada usuario virtual es un anfitrión con un invitado: crea una sala, el invitado entra por código,
// ambos la consultan y salen (la sala se elimina). 6 peticiones al Lobby por iteración, todas
// transacciones o lecturas de PostgreSQL, y 3 eventos SSE publicados en el fanout.
// Las sesiones se piden una vez por usuario virtual: este caso mide el Lobby, no Auth.
import http from 'k6/http';
import { check, sleep } from 'k6';
import exec from 'k6/execution';
import { Counter } from 'k6/metrics';

const BASE_URL = __ENV.BASE_URL || 'https://localhost';
const PROXY_IP = __ENV.PROXY_IP;
const VUS = Number(__ENV.VUS || 1);
const RAMPA = __ENV.RAMPA || '15s';
const SOSTENIDA = __ENV.SOSTENIDA || '60s';
const RAMPA_MS = parseInt(RAMPA, 10) * 1000;

const sinRespuesta = new Counter('errores_sin_respuesta');
const errores4xx = new Counter('errores_4xx');
const errores5xx = new Counter('errores_5xx');
const cuerpoInvalido = new Counter('errores_cuerpo');

export const options = {
  hosts: PROXY_IP ? { localhost: PROXY_IP } : undefined,
  scenarios: {
    salas: {
      executor: 'ramping-vus',
      startVUs: 0,
      stages: [
        { duration: RAMPA, target: VUS },
        { duration: SOSTENIDA, target: VUS },
      ],
      gracefulRampDown: '0s',
      gracefulStop: '30s',
    },
  },
  summaryTrendStats: ['avg', 'min', 'med', 'max', 'p(90)', 'p(95)', 'p(99)'],
  thresholds: {
    'http_req_duration{fase:sostenida}': ['p(95)<1000'],
    'http_req_failed{fase:sostenida}': ['rate<0.01'],
    'http_reqs{fase:sostenida}': ['count>0'],
    'errores_sin_respuesta{fase:sostenida}': ['count<1'],
    'errores_4xx{fase:sostenida}': ['count<1'],
    'errores_5xx{fase:sostenida}': ['count<1'],
    'errores_cuerpo{fase:sostenida}': ['count<1'],
  },
};

let anfitrion = null;
let invitado = null;

function sesion(nombre) {
  const res = http.post(`${BASE_URL}/auth/guest`, JSON.stringify({ nickname: nombre }), {
    headers: { 'Content-Type': 'application/json' },
    tags: { fase: 'sesion' },
  });
  if (res.status !== 201) return null;
  const headers = { Authorization: `Bearer ${res.json('token')}`, 'Content-Type': 'application/json' };
  http.get(`${BASE_URL}/api/session`, { headers, tags: { fase: 'sesion' } });
  return headers;
}

function registrar(res, tags, esperado, cuerpoOk) {
  if (res.status === 0) sinRespuesta.add(1, tags);
  else if (res.status >= 500) errores5xx.add(1, tags);
  else if (res.status >= 400) errores4xx.add(1, tags);
  const ok = check(res, { [`status ${esperado}`]: (r) => r.status === esperado }, tags);
  if (ok && cuerpoOk && !cuerpoOk(res)) cuerpoInvalido.add(1, tags);
  return ok;
}

export default function () {
  if (anfitrion === null) {
    anfitrion = sesion(`H${exec.vu.idInTest}`);
    invitado = sesion(`G${exec.vu.idInTest}`);
    if (anfitrion === null || invitado === null) {
      anfitrion = null;
      sleep(1);
      return;
    }
  }
  const fase = exec.instance.currentTestRunDuration < RAMPA_MS ? 'rampa' : 'sostenida';
  const tags = { fase };

  const creada = http.post(`${BASE_URL}/api/lobbies`, null, { headers: anfitrion, tags });
  if (!registrar(creada, tags, 201, (r) => typeof r.json('code') === 'string')) {
    // Si quedó en una sala de una iteración anterior (409 already_in_lobby), sale y reintenta.
    const actual = http.get(`${BASE_URL}/api/session`, { headers: anfitrion, tags: { fase: 'limpieza' } });
    const sala = actual.status === 200 ? actual.json('lobby.id') : null;
    if (sala) http.post(`${BASE_URL}/api/lobbies/${sala}/leave`, null, { headers: anfitrion, tags: { fase: 'limpieza' } });
    sleep(1);
    return;
  }
  const id = creada.json('id');
  const codigo = creada.json('code');

  registrar(http.post(`${BASE_URL}/api/lobbies/join`, JSON.stringify({ code: codigo }), { headers: invitado, tags }), tags, 200,
    (r) => r.json('playerCount') === 2);
  registrar(http.get(`${BASE_URL}/api/lobbies/${id}`, { headers: anfitrion, tags }), tags, 200,
    (r) => r.json('id') === id);
  registrar(http.get(`${BASE_URL}/api/lobbies`, { headers: invitado, tags }), tags, 200, (r) => Array.isArray(r.json()));
  registrar(http.post(`${BASE_URL}/api/lobbies/${id}/leave`, null, { headers: invitado, tags }), tags, 204);
  registrar(http.post(`${BASE_URL}/api/lobbies/${id}/leave`, null, { headers: anfitrion, tags }), tags, 204);

  sleep(1);
}
