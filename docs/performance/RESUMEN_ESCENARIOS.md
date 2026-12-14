# Resumen de escenarios y estado de ejecución

Este resumen describe exclusivamente la campaña de rendimiento actual. La evidencia histórica y las comparativas permitidas están aisladas en [Prueba de línea base](05-linea-base.md).

Consulta el [resumen final de resultados y recomendaciones](06-resumen-final.md) para una vista ejecutiva de todas las pruebas.

## Arquitectura bajo prueba

El entorno Docker Compose incluye reverse proxy Nginx, Traefik, frontend SSR, Auth, Lobby Manager detrás de HAProxy, Game Logic, Bot Service, Ratings, PostgreSQL, Redis y RabbitMQ. El ranking consulta Ratings/PostgreSQL; el menú realiza una consulta SSR de ranking; el flujo de Lobby crea/consulta/abandona salas, usa Auth y publica eventos.

## Escenarios ejecutados

| Tipo | Rutas y flujos | Carga realizada | Estado |
|---|---|---|---|
| Carga | Ranking y menú SSR | 200 y 400 VUs, rampa 15 s, 5 min sostenidos, 3 repeticiones por combinación | Completada |
| Estrés | Ranking, menú SSR y Lobby | 100, 200, 400, 600, 800 y 1000 VUs; rampa 15 s y 60 s sostenidos por nivel | Completada |
| Picos | Ranking | 100 VUs → 1000 en 10 s → 60 s en pico → vuelta a 100 y 5 min de recuperación; 3 repeticiones | Completada |
| Resistencia | Ranking | 100 VUs, rampa 30 s, 15 min sostenidos, métricas cada 5 min | Completada como corrida corta; no descarta fugas lentas |

## Condiciones

- k6 1.3.0 ejecutado en Docker, mediante HTTPS verificado y el reverse proxy.
- Dataset sintético de 10 000 puntuaciones creado para estas corridas.
- Rate limit desactivado en escenarios de capacidad.
- Las pruebas fueron secuenciales; se comprobó que k6 finalizara y se conservaron logs y JSON por corrida en `resultados/`.
- El monitor consultó los contenedores Compose cada 10–12 s. Las métricas de CPU/memoria son observaciones por contenedor, no CPU total del host.
- La resistencia de 15 min no debe usarse para inferir estabilidad de varias horas ni ausencia de fugas lentas.
