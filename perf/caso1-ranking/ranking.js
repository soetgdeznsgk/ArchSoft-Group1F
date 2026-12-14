import http from 'k6/http';
import { check, sleep } from 'k6';
import exec from 'k6/execution';
import { Counter } from 'k6/metrics';

const BASE_URL = __ENV.BASE_URL || 'https://localhost';
const PROXY_IP = __ENV.PROXY_IP;
const ENDPOINT = '/api/ratings/leaderboard?mode=CLASSIC&limit=20';
const VUS = Number(__ENV.VUS || 1);
const RAMPA = __ENV.RAMPA || '15s';
const SOSTENIDA = __ENV.SOSTENIDA || '60s';
const INTERVALO_MIN = Number(__ENV.INTERVALO_MIN || 0);
const RAMPA_MS = parseInt(RAMPA, 10) * 1000;

const sinRespuesta = new Counter('errores_sin_respuesta');
const errores4xx = new Counter('errores_4xx');
const errores5xx = new Counter('errores_5xx');
const cuerpoInvalido = new Counter('errores_cuerpo');

const thresholds = {
  'http_req_duration{fase:sostenida}': ['p(95)<1000'],
  'http_req_failed{fase:sostenida}': ['rate<0.01'],
  'http_reqs{fase:sostenida}': ['count>0'],
  'errores_sin_respuesta{fase:sostenida}': ['count<1'],
  'errores_4xx{fase:sostenida}': ['count<1'],
  'errores_5xx{fase:sostenida}': ['count<1'],
  'errores_cuerpo{fase:sostenida}': ['count<1'],
};

if (INTERVALO_MIN > 0) {
  const duracionMin = parseInt(SOSTENIDA, 10);
  for (let inicio = 0; inicio < duracionMin; inicio += INTERVALO_MIN) {
    const intervalo = `${inicio}-${Math.min(inicio + INTERVALO_MIN, duracionMin)}min`;
    thresholds[`http_req_duration{intervalo:${intervalo}}`] = ['p(95)<60000'];
    thresholds[`http_req_failed{intervalo:${intervalo}}`] = ['rate<0.01'];
    thresholds[`http_reqs{intervalo:${intervalo}}`] = ['count>0'];
  }
}

export const options = {
  hosts: PROXY_IP ? { localhost: PROXY_IP } : undefined,
  scenarios: {
    ranking: {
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
  thresholds,
};

export default function () {
  const elapsed = exec.instance.currentTestRunDuration;
  const fase = elapsed < RAMPA_MS ? 'rampa' : 'sostenida';
  const tags = { fase };
  if (fase === 'sostenida' && INTERVALO_MIN > 0) {
    const intervalo = Math.floor((elapsed - RAMPA_MS) / (INTERVALO_MIN * 60000));
    tags.intervalo = `${intervalo * INTERVALO_MIN}-${(intervalo + 1) * INTERVALO_MIN}min`;
  }
  const res = http.get(`${BASE_URL}${ENDPOINT}`, { tags });

  if (res.status === 0) sinRespuesta.add(1, tags);
  else if (res.status >= 500) errores5xx.add(1, tags);
  else if (res.status >= 400) errores4xx.add(1, tags);

  const ok = check(res, {
    'status 200': (r) => r.status === 200,
    'trae la lista players': (r) => r.status === 200 && Array.isArray(r.json('players')),
  }, tags);
  if (res.status === 200 && !ok) cuerpoInvalido.add(1, tags);

  sleep(1);
}
