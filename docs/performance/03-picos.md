# Prueba de picos

## Objetivo

Evaluar la reacción del ranking a un aumento súbito de usuarios y medir la recuperación posterior. Este informe presenta únicamente las tres corridas actuales.

## Escenario y configuración

`GET /api/ratings/leaderboard?mode=CLASSIC&limit=20`, vía HTTPS verificado por el reverse proxy, con 10 000 puntuaciones sintéticas y rate limit desactivado.

| Parámetro | Valor |
|---|---:|
| Herramienta | k6 1.3.0 en Docker |
| Repeticiones | 3 |
| Fase antes | 60 s a 100 VUs |
| Subida | 10 s de 100 a 1000 VUs |
| Meseta del pico | 60 s a 1000 VUs |
| Bajada | 10 s de 1000 a 100 VUs |
| Recuperación | 300 s a 100 VUs |

## Línea de tiempo

`100 VUs / 60 s → subida a 1000 / 10 s → 1000 VUs / 60 s → bajada a 100 / 10 s → recuperación / 300 s`

La tabla de fase «durante» usa únicamente la meseta de 60 s a 1000 VUs, no las rampas. Se reportan medianas de las tres repeticiones.

## Resultados por fase

| Fase | VUs | Throughput req/s | Promedio ms | P95 ms | P99 ms | Errores HTTP % |
|---|---:|---:|---:|---:|---:|---:|
| Antes (60 s) | 100 | 98,95 | 15,59 | 31,71 | 390,77 | 0,00 |
| Durante, meseta (60 s) | 1000 | 618,22 | 589,98 | 1508,22 | 2479,37 | 0,00 |
| Después, primer minuto | 100 | 99,18 | 6,44 | 12,02 | 22,20 | 0,00 |

| Repetición | Antes: req/s / P95 ms | Pico: req/s / P95 ms | Después, min 1: req/s / P95 ms | Errores durante % |
|---:|---:|---:|---:|---:|
| 1 | 98,95 / 31,71 | 634,03 / 1495,50 | 98,93 / 12,51 | 0,00 |
| 2 | 99,17 / 27,22 | 618,22 / 1508,22 | 99,32 / 12,02 | 0,00 |
| 3 | 98,92 / 35,23 | 609,30 / 1812,10 | 99,18 / 11,66 | 0,00 |

## Gráfica de pico y recuperación

El gráfico separa la subida, la meseta de 60 s, la bajada y los cinco intervalos de recuperación de un minuto.

![Throughput y latencia P95 medianos por fase del pico y recuperación](./graficas/03-picos.svg)

En las cinco ventanas de recuperación de 60 s por repetición se mantuvieron 0 % de errores y P95 entre 11,33 y 15,92 ms. El P95 volvió al rango de la fase antes en la primera ventana de recuperación. El monitor de los servicios del camino de ranking registró hasta 105,6 % de CPU y 116,1 MiB de memoria en Ratings durante las corridas; las métricas no representan CPU total del host.

## Interpretación y conclusión

El throughput del pico se calcula como solicitudes completadas en la meseta divididas entre sus 60 s; no es una tasa instantánea. El sistema pasó de aproximadamente 99 a 618 req/s, pero el P95 subió de 31,71 ms a 1,51 s y el P99 a 2,48 s. No hubo errores HTTP en las tres repeticiones. La latencia regresó a un nivel inferior al de la fase inicial dentro de los primeros 60 s de recuperación.

**Conclusión:** el ranking recuperó su latencia operativa rápidamente y no mostró errores tras el pico, pero la degradación de latencia a 1000 VUs fue marcada. La medición solo delimita la ruta de ranking bajo esta configuración y no certifica la recuperación de todos los servicios.
