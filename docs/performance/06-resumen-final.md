# Resumen final de pruebas de rendimiento

## Alcance

Este resumen consolida las mediciones de carga, estrés, picos y resistencia realizadas en la campaña actual. Se probaron el ranking, el renderizado SSR del menú y el flujo de Lobby, con k6 1.3.0 sobre Docker y HTTPS verificado. Se usaron 10 000 puntuaciones sintéticas; el rate limit estuvo desactivado para medir capacidad interna.

Los umbrales de P95 < 1000 ms y errores HTTP < 1 % fueron criterios diagnósticos de esta campaña, no un SLA acordado para producción. Los resultados detallados, configuraciones y límites metodológicos están en los informes individuales:

En las gráficas y tablas de carga y estrés, throughput se normaliza por la duración sostenida medida y excluye el ramp-up.

- [Prueba de carga](./01-carga.md)
- [Prueba de estrés](./02-estres.md)
- [Prueba de picos](./03-picos.md)
- [Prueba de resistencia](./04-resistencia.md)

## Resultados ejecutivos

| Tipo de prueba | Resultado principal | Evaluación |
|---|---|---|
| Carga | A 200/400 VUs, ranking alcanzó 198/393 req/s y menú 198/389 req/s; el mayor P95 mediano reportado fue 92 ms. Errores HTTP: 0 %. | Cumple los umbrales diagnósticos para los niveles probados. |
| Estrés — ranking | Entre 400 y 600 VUs el throughput pasó de 393 a 555 req/s y P95 de 67 a 357 ms. P95 cruzó 1 s en 800 VUs; a 1000 VUs llegó a 628 req/s y 1,57 s, sin errores HTTP. | La rodilla comienza cerca de 600 VUs; latencia se satura antes de una caída total. |
| Estrés — menú SSR | De 600 a 800 VUs, throughput pasó de 525 a 586 req/s mientras P95 subió de 571 a 830 ms. A 1000 VUs throughput cayó a 538 req/s y P95 llegó a 2,05 s. | Degradación marcada entre 400–600 VUs; caída de throughput a 1000 VUs. |
| Estrés — Lobby | El throughput se mantuvo cerca de 451 req/s entre 100 y 200 VUs y bajó a 399 req/s a 1000 VUs. P95 fue 514 ms a 200 VUs, 1,45 s a 400 VUs y 4,36 s a 1000 VUs; a ese nivel hubo 0,90 % de errores. | Rodilla entre 100–200 VUs; el flujo se degrada antes y más intensamente que los otros escenarios. |
| Picos — ranking | En la meseta de 1000 VUs, mediana de 618 req/s, P95 de 1,51 s y 0 % de errores. La latencia regresó al rango de la fase inicial en el primer intervalo de recuperación de 60 s. | Recuperación observada en ≤60 s, con degradación de latencia durante el pico. |
| Resistencia — ranking | A 100 VUs durante 15 min: ~99 req/s, P95 de 12,04–13,71 ms y 0 % de errores. La memoria máxima muestreada de Ratings se mantuvo entre 98,98 y 99,17 MiB. | Estable en la ventana de 15 min; no permite descartar fugas lentas ni sustituye una corrida prolongada. |

## Conclusión global

El sistema sostuvo las cargas de 200 y 400 VUs para ranking y menú SSR sin errores y con latencias bajas. Al escalar, el ranking y el menú conservaron throughput hasta acercarse a 500 req/s, pero su latencia superó el umbral diagnóstico; el Lobby comenzó a degradarse desde niveles menores y presentó errores a 1000 VUs. El pico de ranking mostró recuperación rápida, aunque el P95 durante la meseta superó 1,5 s. La corrida corta de resistencia no mostró degradación progresiva durante los 15 minutos observados.

**El sistema cumple para los niveles de carga ensayados de 200/400 VUs en ranking y menú, pero no mantiene el objetivo diagnóstico de latencia bajo estrés alto. El flujo de Lobby es el primer candidato de mejora; después, el camino Ratings/PostgreSQL y la dependencia SSR del menú.**

## Gráficas de rendimiento

### Carga

![Throughput sostenido y latencia P95 bajo carga](./graficas/01-carga.svg)

### Estrés y puntos de rodilla

![Throughput en el barrido de estrés y puntos de rodilla](./graficas/02-estres-throughput.svg)

![Latencia P95 en estrés, con umbral diagnóstico](./graficas/02-estres-latencia.svg)

### Pico y recuperación

![Throughput y latencia P95 durante el pico y la recuperación](./graficas/03-picos.svg)

### Resistencia

![Evolución de throughput, P95, CPU y memoria durante 15 minutos](./graficas/04-resistencia.svg)

## Cierre de la campaña

Se validaron 34 archivos JSON de resultados: 12 corridas de carga, 18 de estrés, 3 de picos y 1 de resistencia. Al terminar, se restauró `RATE_LIMIT=on`, se eliminaron las 10 000 puntuaciones sintéticas (`perf-%`) y se verificó la salud de los servicios.
