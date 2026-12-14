# Línea base y comparación controlada

## Alcance

Este es el único documento de `docs/performance/` que conserva evidencia histórica. Reúne datos previos documentados de P3/Lab 6 y los resultados de la campaña actual; no se presenta como comparación de dos versiones binarias equivalentes. Las configuraciones, datasets y perfiles de carga pueden diferir, por lo que las cifras sirven como contexto y no como prueba causal de que una táctica produjo una mejora.

## Evidencia histórica documentada

| Escenario/táctica | Evidencia previa |
|---|---|
| Ranking, 200–300 usuarios | Trabajo previo con TLS/1024: 44,8 / 189,5 ms promedio; táctica posterior con Nginx 4096: 39,9 / 138,9 ms promedio |
| Ranking, 2000 usuarios | Lab 6 con 1024: 17,25 % de errores y primer límite en Nginx; caso posterior con 4096: 0,008–0,021 % de errores y límite desplazado a Ratings |
| Ranking, 400 usuarios | Techo documentado cercano a 302,2 req/s |
| Menú SSR | Cerca de 284 páginas/s; rodilla documentada en 950 usuarios; timeout de 800 ms hacia Ratings para entregar el menú degradado |
| Lobby | 1 réplica: 217 peticiones exitosas/s y rodilla a 600 usuarios; 3 réplicas: 384 peticiones/s y rodilla a 800 usuarios |
| Lobby/SSE | 1 réplica: 12 de 40 cambios; 3 réplicas: 40 de 40 cambios |
| Rate limiting | 100 logins desde una IP: 100 llegaron a Auth sin límite; con límite, 22 llegaron y 78 recibieron 429 |
| Tráfico API | Una prueba previa de 10 000 peticiones en 20 s informó 430 solicitudes admitidas con límite; el resto fue rechazado en el borde según esa evidencia |
| Usuario legítimo bajo ataque | P95 documentado de 210,8 ms sin límite y 67,3 ms con límite |

## Resultados de la campaña actual

| Prueba actual | Resultado mediano observado |
|---|---|
| Carga, ranking | 198,35 req/s a 200 VUs; 393,32 req/s a 400 VUs; errores 0 % |
| Carga, menú SSR | 197,93 req/s a 200 VUs; 388,80 req/s a 400 VUs; errores 0 % |
| Estrés, ranking | Rodilla iniciando entre 400 y 600 VUs; 627,50 req/s a 1000 VUs, P95 de 1569,67 ms |
| Estrés, menú SSR | Degradación marcada entre 400 y 600 VUs; 537,50 req/s a 1000 VUs, P95 de 2045,32 ms |
| Estrés, Lobby | Rodilla entre 100 y 200 VUs; a 1000 VUs, 398,85 req/s, P95 de 4356,73 ms y 0,90 % de errores |
| Pico, ranking | Meseta de 1000 VUs: mediana 618,22 req/s, P95 de 1508,22 ms y 0 % de errores; latencia recuperada dentro del primer minuto |
| Resistencia, ranking | 100 VUs durante 15 min: ~99 req/s, P95 de 12,04–13,71 ms, 0 % de errores y memoria de Ratings estable entre 98,98 y 99,17 MiB; no descarta fugas lentas |

El detalle de resultados actuales está en [carga](01-carga.md), [estrés](02-estres.md), [picos](03-picos.md) y [resistencia](04-resistencia.md).

## Lectura de la línea base

Los resultados actuales muestran capacidad y puntos de degradación bajo las condiciones descritas en sus informes. No permiten atribuir causalmente una diferencia a TLS, Nginx, rate limiting, replicación de Lobby ni a otra táctica, porque no se repitieron aquí todos los perfiles históricos con controles idénticos. En particular, el rate limit estuvo desactivado durante las pruebas de capacidad; la prueba de resistencia actual fue de 15 minutos y no descarta fugas lentas.
