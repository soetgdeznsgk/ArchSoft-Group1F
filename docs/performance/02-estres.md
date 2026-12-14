# Prueba de estrés

## Objetivo

Encontrar la saturación y el punto de rodilla observando cómo cambia el throughput, la latencia y los errores al aumentar la demanda. Los resultados son exclusivamente de las corridas realizadas en esta ejecución.

## Escenarios

| Escenario | Solicitud o flujo |
|---|---|
| Ranking | `GET /api/ratings/leaderboard?mode=CLASSIC&limit=20` |
| Menú SSR | `GET /menu/` con consulta SSR del ranking |
| Lobby | Flujo autenticado: crear sala, entrar por código, consultar/listar y salir |

## Configuración

| Parámetro | Valor |
|---|---|
| Herramienta | k6 1.3.0 en Docker, HTTPS verificado |
| Niveles | 100, 200, 400, 600, 800 y 1000 VUs por escenario |
| Ramp-up y sostenida | 15 s + 60 s por nivel |
| Pausa | 20 s entre niveles |
| Rate limit | Desactivado para medir capacidad del backend |
| Base de datos | 10 000 puntuaciones sintéticas |
| Umbral diagnóstico | P95 < 1000 ms y fallos HTTP < 1 %; un incumplimiento no detuvo la escalada |

## Curva y resultados

| Escenario | VUs | Throughput req/s | Promedio ms | P95 ms | P99 ms | Errores HTTP % |
|---|---:|---:|---:|---:|---:|---:|
| Ranking | 100 | 99,40 | 6,04 | 10,56 | 18,44 | 0,00 |
| Ranking | 200 | 198,82 | 6,39 | 13,79 | 22,31 | 0,00 |
| Ranking | 400 | 392,87 | 18,73 | 66,54 | 164,20 | 0,00 |
| Ranking | 600 | 555,43 | 81,05 | 356,65 | 847,36 | 0,00 |
| Ranking | 800 | 610,08 | 314,49 | 1075,39 | 1737,62 | 0,00 |
| Ranking | 1000 | 627,50 | 581,17 | 1569,67 | 2552,21 | 0,00 |
| Menú SSR | 100 | 99,10 | 7,95 | 14,03 | 23,12 | 0,00 |
| Menú SSR | 200 | 197,82 | 10,12 | 26,90 | 54,25 | 0,00 |
| Menú SSR | 400 | 390,98 | 21,53 | 68,30 | 120,12 | 0,00 |
| Menú SSR | 600 | 524,75 | 137,31 | 571,43 | 831,62 | 0,00 |
| Menú SSR | 800 | 585,68 | 359,26 | 830,26 | 901,51 | 0,00 |
| Menú SSR | 1000 | 537,50 | 854,91 | 2045,32 | 2876,11 | 0,00 |
| Lobby | 100 | 451,40 | 54,91 | 151,37 | 234,49 | 0,00 |
| Lobby | 200 | 451,30 | 274,60 | 513,92 | 698,74 | 0,00 |
| Lobby | 400 | 425,00 | 760,37 | 1447,25 | 1957,35 | 0,00 |
| Lobby | 600 | 426,70 | 1232,56 | 2295,00 | 2958,44 | 0,00 |
| Lobby | 800 | 413,40 | 1767,04 | 3408,82 | 4371,06 | 0,00 |
| Lobby | 1000 | 398,85 | 2265,20 | 4356,73 | 5731,00 | 0,90 |

Throughput se calcula como solicitudes completadas durante los 60 s sostenidos, excluyendo el ramp-up de 15 s.

## Gráficas de estrés

El área sombreada señala el intervalo estimado del punto de rodilla; en la gráfica de latencia, la línea discontinua marca el umbral diagnóstico de P95 de 1000 ms.

![Throughput por nivel de VUs y rodilla estimada para ranking, menú SSR y Lobby](./graficas/02-estres-throughput.svg)

![Latencia P95 por nivel de VUs, rodilla estimada y umbral diagnóstico](./graficas/02-estres-latencia.svg)

### Punto de rodilla y recursos

- **Ranking:** el throughput crece casi linealmente hasta 400 VUs. Entre 400 y 600 VUs el crecimiento se desvía de la proporción de carga y P95 sube de 67 a 357 ms; la rodilla comienza cerca de 600 VUs. P95 cruza 1 s a 800 VUs; a 1000 VUs el throughput llega a 628 req/s y P95 a 1,57 s.
- **Menú SSR:** la degradación de latencia se acelera entre 400 y 600 VUs. El throughput aumenta de 525 a 586 req/s entre 600 y 800 VUs, pero cae a 538 req/s a 1000 VUs; P95 alcanza 2,05 s.
- **Lobby:** el throughput se aplana entre 100 y 200 VUs (451 req/s en ambos niveles) mientras P95 sube de 151 a 514 ms. La rodilla se ubica entre 100 y 200 VUs. A 1000 VUs se observó 0,90 % de errores HTTP.

El monitor de recursos revisó los contenedores Compose cada 10–12 s. En la ventana del nivel final de ranking (1000 VUs y su estabilización inmediata), las máximas muestras fueron: Ratings 112,3 % CPU y 100,3 MiB; PostgreSQL de Ratings 36,7 % y 57,8 MiB; reverse proxy 29,6 % y 85,6 MiB; Traefik 68,2 % y 354,8 MiB. Son picos por contenedor, no una medición de CPU total del host. Los servicios críticos permanecieron saludables tras completar las escaladas.

## Interpretación y conclusión

El punto de saturación es donde el throughput deja de crecer en proporción a los VUs; el punto de rodilla añade una degradación clara de latencia. Las corridas de ranking y menú mantuvieron 0 % de errores, aunque rebasaron el umbral diagnóstico de P95 desde 800 y 1000 VUs, respectivamente. El flujo de Lobby perdió throughput al subir la carga y llegó a 0,90 % de errores a 1000 VUs.

**Conclusión:** bajo la configuración actual, la mayor carga observada antes de la rodilla es aproximadamente 400 VUs para ranking, 400 VUs para menú SSR y 100 VUs para Lobby. En 600 VUs, ranking todavía cumple P95 < 1 s, aunque la degradación ya comienza. No se observó caída total del sistema hasta 1000 VUs; en Lobby ese nivel ya presenta errores y una latencia P95 de 4,36 s. Estos límites aplican únicamente a los escenarios, dataset y condiciones descritos.
