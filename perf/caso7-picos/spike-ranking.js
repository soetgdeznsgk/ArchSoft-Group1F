import http from 'k6/http';
import { check, sleep } from 'k6';
import exec from 'k6/execution';
import { Counter } from 'k6/metrics';

const BASE_URL = __ENV.BASE_URL || 'https://localhost';
const PROXY_IP = __ENV.PROXY_IP;

const errores4xx = new Counter('errores_4xx');
const errores5xx = new Counter('errores_5xx');
const erroresSinRespuesta = new Counter('errores_sin_respuesta');
const cuerposInvalidos = new Counter('errores_cuerpo');

const thresholds = {
  'http_req_duration{fase:antes}': ['p(95)<60000'],
  'http_req_duration{fase:durante}': ['p(95)<60000'],
  'http_req_duration{fase:despues}': ['p(95)<60000'],
  'http_reqs{fase:antes}': ['count>0'],
  'http_reqs{fase:durante}': ['count>0'],
  'http_reqs{fase:despues}': ['count>0'],
  'http_req_failed{fase:antes}': ['rate<1'],
  'http_req_failed{fase:durante}': ['rate<1'],
  'http_req_failed{fase:despues}': ['rate<1'],
};

for (const segmento of [
  'antes',
  'rampa_subida',
  'pico',
  'rampa_bajada',
  'recuperacion_1',
  'recuperacion_2',
  'recuperacion_3',
  'recuperacion_4',
  'recuperacion_5',
]) {
  thresholds[`http_req_duration{segmento:${segmento}}`] = ['p(95)<60000'];
  thresholds[`http_reqs{segmento:${segmento}}`] = ['count>0'];
  thresholds[`http_req_failed{segmento:${segmento}}`] = ['rate<1'];
}

export const options = {
  hosts: PROXY_IP ? { localhost: PROXY_IP } : undefined,
  scenarios: {
    pico: {
      executor: 'ramping-vus',
      startVUs: 100,
      stages: [
        { duration: '60s', target: 100 },
        { duration: '10s', target: 1000 },
        { duration: '60s', target: 1000 },
        { duration: '10s', target: 100 },
        { duration: '300s', target: 100 },
      ],
      gracefulRampDown: '0s',
    },
  },
  summaryTrendStats: ['avg', 'min', 'med', 'max', 'p(90)', 'p(95)', 'p(99)'],
  thresholds,
};

export default function () {
  const elapsed = exec.instance.currentTestRunDuration;
  const fase = elapsed < 60000 ? 'antes' : elapsed < 140000 ? 'durante' : 'despues';
  let segmento = 'antes';
  if (elapsed < 60000) segmento = 'antes';
  else if (elapsed < 70000) segmento = 'rampa_subida';
  else if (elapsed < 130000) segmento = 'pico';
  else if (elapsed >= 130000 && elapsed < 140000) segmento = 'rampa_bajada';
  else segmento = `recuperacion_${Math.min(5, Math.floor((elapsed - 140000) / 60000) + 1)}`;
  const tags = { fase, segmento };
  const response = http.get(
    `${BASE_URL}/api/ratings/leaderboard?mode=CLASSIC&limit=20`,
    { tags, timeout: '60s' },
  );

  if (response.status === 0) erroresSinRespuesta.add(1, tags);
  else if (response.status >= 500) errores5xx.add(1, tags);
  else if (response.status >= 400) errores4xx.add(1, tags);

  const valid = check(response, {
    'status 200': (res) => res.status === 200,
    'cuerpo valido': (res) => res.status === 200 && Array.isArray(res.json('players')),
  }, tags);
  if (response.status === 200 && !valid) cuerposInvalidos.add(1, tags);
  sleep(1);
}
