# Prueba de resistencia

## Objetivo

Comprobar la estabilidad del ranking bajo carga constante y buscar aumento progresivo de latencia, errores, memoria o reinicios. La duración se limitó a 15 minutos; los resultados no permiten descartar fugas lentas que aparezcan después.

## Escenario y configuración

| Parámetro | Valor |
|---|---|
| Escenario | `GET /api/ratings/leaderboard?mode=CLASSIC&limit=20` |
| Herramienta | k6 1.3.0 en Docker, HTTPS verificado |
| Usuarios | 100 VUs |
| Ramp-up | 30 s |
| Carga sostenida | 15 min |
| Intervalos | 5 min |
| Datos | 10 000 puntuaciones sintéticas |
| Rate limit | Desactivado para medir capacidad del backend |
| Monitor de recursos | Contenedores Compose cada 10–12 s |

## Métricas por intervalo

Throughput se calcula como solicitudes completadas en el intervalo divididas entre 300 s. CPU y memoria corresponden al contenedor de Ratings; son máximos de muestras del intervalo, no CPU total del host.

| Intervalo | VUs | Throughput req/s | Promedio ms | P95 ms | P99 ms | Memoria Ratings MiB | CPU Ratings % | Errores HTTP acumulados % |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 0–5 min | 100 | 99,26 | 7,10 | 13,71 | 25,74 | 99,12 | 43,04 | 0,00 |
| 5–10 min | 100 | 99,20 | 6,72 | 12,04 | 24,39 | 98,98 | 49,46 | 0,00 |
| 10–15 min | 100 | 99,20 | 6,91 | 13,18 | 24,09 | 99,17 | 48,28 | 0,00 |

## Gráfica de estabilidad

![Evolución de throughput, P95, memoria y CPU de Ratings en intervalos de cinco minutos](./graficas/04-resistencia.svg)

## Interpretación y conclusión

El throughput y los percentiles se mantuvieron estables en los tres intervalos, con 0 % de errores HTTP. La memoria máxima muestreada de Ratings se mantuvo entre 98,98 y 99,17 MiB, sin crecimiento progresivo visible durante estos 15 minutos. No se observó pérdida de salud de los servicios durante la corrida.

**Conclusión:** el sistema cumple la observación de estabilidad para el ranking a 100 VUs durante 15 minutos. No hay indicios de degradación ni fuga de memoria en esta ventana, pero esta prueba corta no permite afirmar ausencia de fugas lentas ni sustituye una corrida de varias horas.
