# Prueba de carga

## Objetivo

Medir el comportamiento del sistema bajo carga elevada y representativa, mantenida el tiempo suficiente para estabilizar latencia y throughput. Este informe contiene solo corridas de esta ejecución.

## Escenarios

| Escenario | Solicitud medida |
|---|---|
| Ranking | `GET /api/ratings/leaderboard?mode=CLASSIC&limit=20` |
| Menú SSR | `GET /menu/`, que consulta el ranking durante el renderizado |

Cada VU ejecuta el ciclo del script k6 correspondiente, valida el estado y el cuerpo de respuesta, y espera 1 s antes de repetir.

## Configuración

| Parámetro | Valor |
|---|---|
| Herramienta | k6 1.3.0 en contenedor Docker |
| Usuarios | 200 y 400 VUs por escenario |
| Ramp-up | 15 s |
| Carga sostenida | 5 min por corrida |
| Repeticiones | 3 por nivel y escenario; se reporta la mediana |
| Datos | 10 000 puntuaciones sintéticas de prueba |
| Rate limit | Desactivado para medir capacidad del backend |
| TLS | HTTPS por el reverse proxy, con certificado verificado |
| Pausa | 20 s entre corridas; se verificaron los servicios y que no hubiera otro k6 activo |
| Umbrales diagnósticos | P95 < 1000 ms y fallos HTTP < 1 %; no constituyen un SLA de negocio |

## Resultados

| Escenario | VUs | Throughput req/s | Promedio ms | P95 ms | P99 ms | Errores HTTP % |
|---|---:|---:|---:|---:|---:|---:|
| Ranking | 200 | 198,35 | 7,26 | 17,28 | 30,60 | 0,00 |
| Ranking | 400 | 393,32 | 16,30 | 50,37 | 121,70 | 0,00 |
| Menú SSR | 200 | 197,93 | 9,75 | 23,43 | 40,66 | 0,00 |
| Menú SSR | 400 | 388,80 | 27,56 | 92,01 | 193,85 | 0,00 |

Los valores representan la mediana de tres corridas independientes. Throughput se calcula con solicitudes completadas en los 300 s sostenidos, excluyendo el ramp-up de 15 s. En las seis corridas se validaron las respuestas esperadas y no hubo errores HTTP.

## Gráfica

![Throughput sostenido y latencia P95 para ranking y menú SSR a 200 y 400 VUs](./graficas/01-carga.svg)

## Interpretación y conclusión

Throughput es el número de solicitudes completadas por segundo. El promedio, P95 y P99 describen la latencia completa de la respuesta; los percentiles muestran la experiencia de la mayoría y de la cola lenta, respectivamente. Al pasar de 200 a 400 VUs, el throughput creció cerca de 2× en ambos escenarios, mientras el P95 permaneció debajo de 100 ms.

**Conclusión:** los escenarios cumplen los umbrales diagnósticos definidos para 200 y 400 VUs, con 0 % de errores observados. Esta conclusión se limita a estas rutas, a los datos sintéticos preparados y al rate limit desactivado; no representa un SLA para todo el sistema.
