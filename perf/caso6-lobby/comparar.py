"""Compara el barrido del caso 6 con 1 y con 3 réplicas del Lobby (docs/p4/escalamiento-horizontal.md §7.4).

Uso: python3 comparar.py [resultados]
Lee <resultados>/replicas-1.csv y replicas-3.csv, escribe <resultados>/comparacion.png e imprime
la tabla en Markdown. "Exitosas/s" descuenta las respuestas con error: con errores el total
por segundo crece aunque el servicio atienda menos.
"""
import csv
import os
import sys

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt

DIR = sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(__file__), "resultados")
SERIES = [("1 réplica", "replicas-1.csv", "#ea580c", "o"), ("3 réplicas", "replicas-3.csv", "#2563eb", "s")]
TEXTO, EJES = "#1f2937", "#9ca3af"


def leer(nombre):
    filas = sorted(csv.DictReader(open(os.path.join(DIR, nombre), encoding="utf-8")), key=lambda f: int(f["vus"]))
    return [
        {
            "vus": int(f["vus"]),
            "ok_s": float(f["pet_s"]) * (1 - float(f["error_pct"]) / 100),
            "p95": float(f["p95_ms"]),
            "err": float(f["error_pct"]),
            "cpu_lobby": float(f.get("cpu_max_lobby") or 0),
            "cpu_pg": float(f.get("cpu_max_lobby_pg") or 0),
        }
        for f in filas
    ]


datos = {etiqueta: leer(archivo) for etiqueta, archivo, _, _ in SERIES}
paneles = [("ok_s", "Peticiones exitosas por segundo", "{:.0f}"), ("p95", "Latencia p95 (ms)", "{:.0f}"), ("err", "Errores (%)", "{:.0f} %")]

fig, ejes = plt.subplots(1, 3, figsize=(15, 4.6))
for ax, (clave, titulo, fmt) in zip(ejes, paneles):
    for etiqueta, _, color, marca in SERIES:
        xs = [d["vus"] for d in datos[etiqueta]]
        ys = [d[clave] for d in datos[etiqueta]]
        ax.plot(xs, ys, color=color, linewidth=2, marker=marca, markersize=7, label=etiqueta)
        ax.annotate(etiqueta, (xs[-1], ys[-1]), xytext=(6, 0), textcoords="offset points", va="center", fontsize=9, color=TEXTO)
    ax.set_title(titulo, loc="left", fontsize=11, color=TEXTO)
    ax.set_xlabel("Usuarios virtuales", color=TEXTO)
    ax.set_ylim(bottom=0)
    ax.grid(axis="y", color="#e5e7eb", linewidth=0.8)
    ax.set_axisbelow(True)
    for lado in ("top", "right"):
        ax.spines[lado].set_visible(False)
    for lado in ("left", "bottom"):
        ax.spines[lado].set_color(EJES)
    ax.tick_params(colors=TEXTO)
    ax.margins(x=0.12)
ejes[0].legend(frameon=False, loc="upper left")
fig.suptitle("Caso 6 · salas del Lobby: 1 réplica frente a 3 (misma carga, mismo host)", x=0.01, ha="left", fontsize=12, color=TEXTO)
fig.tight_layout()
salida = os.path.join(DIR, "comparacion.png")
fig.savefig(salida, dpi=130)
print(f"Escrito {salida}\n")

uno, tres = datos["1 réplica"], datos["3 réplicas"]
print("| Usuarios | Exitosas/s (1 → 3) | p95 ms (1 → 3) | Errores % (1 → 3) | CPU réplica más cargada % (1 → 3) | CPU Postgres % (1 → 3) |")
print("|---|---|---|---|---|---|")
for a, b in zip(uno, tres):
    assert a["vus"] == b["vus"]
    print(
        f"| {a['vus']} | {a['ok_s']:.0f} → {b['ok_s']:.0f} | {a['p95']:.0f} → {b['p95']:.0f} | {a['err']:.1f} → {b['err']:.1f} "
        f"| {a['cpu_lobby']:.0f} → {b['cpu_lobby']:.0f} | {a['cpu_pg']:.0f} → {b['cpu_pg']:.0f} |"
    )
