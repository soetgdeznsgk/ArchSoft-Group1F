from html import escape
from pathlib import Path


OUTPUT = Path(__file__).resolve().parents[1] / "docs" / "performance" / "graficas"
WIDTH = 1080
COLORS = {"Ranking": "#2563eb", "Menu SSR": "#16a34a", "Lobby": "#dc2626"}


def label(x, y, value, size=12, anchor="middle", color="#1f2937", extra=""):
    return (
        f'<text x="{x:.1f}" y="{y:.1f}" text-anchor="{anchor}" '
        f'font-family="Arial,sans-serif" font-size="{size}" fill="{color}" '
        f'{extra}>{escape(str(value))}</text>'
    )


def panel(title, ylabel, xlabel, xvalues, series, ymin, ymax, top, height,
          knee=None, xlabels=None, hline=None):
    left, right = 90, 42
    plot_top, plot_height = top + 44, height - 100
    plot_bottom = plot_top + plot_height
    plot_width = WIDTH - left - right

    def x_position(value):
        return left + (value - min(xvalues)) / (max(xvalues) - min(xvalues)) * plot_width

    def y_position(value):
        return plot_bottom - (value - ymin) / (ymax - ymin) * plot_height

    parts = [label(left, top + 20, title, 17, "start", "#111827", 'font-weight="bold"')]
    if knee:
        start, end, caption = knee
        x1, x2 = x_position(start), x_position(end)
        parts.append(
            f'<rect x="{x1:.1f}" y="{plot_top}" width="{x2-x1:.1f}" '
            f'height="{plot_height}" fill="#f59e0b" opacity="0.16"/>'
        )
        parts.append(label((x1+x2)/2, plot_top+15, caption, 10, color="#92400e"))
    if hline:
        value, caption = hline
        y = y_position(value)
        parts.append(
            f'<line x1="{left}" y1="{y:.1f}" x2="{WIDTH-right}" y2="{y:.1f}" '
            'stroke="#b45309" stroke-width="2" stroke-dasharray="6 4"/>'
        )
        parts.append(label(WIDTH-right-4, y-6, caption, 10, "end", "#92400e"))

    for tick in range(5):
        value = ymin + (ymax-ymin) * tick / 4
        y = y_position(value)
        parts.append(
            f'<line x1="{left}" y1="{y:.1f}" x2="{WIDTH-right}" y2="{y:.1f}" '
            'stroke="#d1d5db"/>'
        )
        parts.append(label(left-9, y+4, f"{value:g}", 10, "end", "#4b5563"))

    parts.extend([
        f'<line x1="{left}" y1="{plot_top}" x2="{left}" y2="{plot_bottom}" stroke="#374151"/>',
        f'<line x1="{left}" y1="{plot_bottom}" x2="{WIDTH-right}" y2="{plot_bottom}" stroke="#374151"/>',
    ])
    for index, value in enumerate(xvalues):
        x = x_position(value)
        tick_label = xlabels[index] if xlabels else value
        parts.append(label(x, plot_bottom+19, tick_label, 10, color="#374151"))

    for index, item in enumerate(series):
        color = item.get("color", COLORS.get(item["name"], "#7c3aed"))
        coords = [(x_position(x), y_position(y)) for x, y in zip(xvalues, item["values"])]
        points = " ".join(f"{x:.1f},{y:.1f}" for x, y in coords)
        parts.append(f'<polyline points="{points}" fill="none" stroke="{color}" stroke-width="3"/>')
        for x, y in coords:
            parts.append(f'<circle cx="{x:.1f}" cy="{y:.1f}" r="4" fill="{color}" stroke="#fff"/>')
        lx, ly = WIDTH-right-145, top+18+index*18
        parts.append(f'<line x1="{lx}" y1="{ly-4}" x2="{lx+22}" y2="{ly-4}" stroke="{color}" stroke-width="3"/>')
        parts.append(label(lx+28, ly, item["name"], 11, "start"))

    parts.append(
        label(22, plot_top+plot_height/2, ylabel, 11, color="#374151",
              extra=f'transform="rotate(-90 22 {plot_top+plot_height/2:.1f})"')
    )
    parts.append(label(left+plot_width/2, top+height-5, xlabel, 11, color="#374151"))
    return "".join(parts)


def write_chart(filename, title, panels, height):
    svg = [
        f'<svg xmlns="http://www.w3.org/2000/svg" width="{WIDTH}" height="{height}" viewBox="0 0 {WIDTH} {height}">',
        f"<title>{escape(title)}</title>",
        '<rect width="100%" height="100%" fill="#fff"/>',
        label(WIDTH/2, 28, title, 21, color="#111827", extra='font-weight="bold"'),
    ]
    svg.extend(panel(**item) for item in panels)
    svg.append("</svg>")
    (OUTPUT / filename).write_text("\n".join(svg), encoding="utf-8")


def main():
    OUTPUT.mkdir(parents=True, exist_ok=True)
    load_x = [200, 400]
    write_chart("01-carga.svg", "Carga: throughput y latencia P95", [
        dict(title="Throughput sostenido (req/s)", ylabel="req/s", xlabel="VUs",
             xvalues=load_x, ymin=0, ymax=430, top=50, height=330,
             series=[{"name":"Ranking","values":[198.35,393.32]},
                     {"name":"Menu SSR","values":[197.93,388.80]}]),
        dict(title="Latencia P95 (ms)", ylabel="ms", xlabel="VUs",
             xvalues=load_x, ymin=0, ymax=110, top=400, height=330,
             series=[{"name":"Ranking","values":[17.28,50.37]},
                     {"name":"Menu SSR","values":[23.43,92.01]}]),
    ], 750)

    levels = [100, 200, 400, 600, 800, 1000]
    stress = [
        ("Ranking", [99.40,198.82,392.87,555.43,610.08,627.50],
         [10.56,13.79,66.54,356.65,1075.39,1569.67], (400,600,"Rodilla ~600 VUs")),
        ("Menu SSR", [99.10,197.82,390.98,524.75,585.68,537.50],
         [14.03,26.90,68.30,571.43,830.26,2045.32], (400,600,"Rodilla 400-600 VUs")),
        ("Lobby", [451.40,451.30,425.00,426.70,413.40,398.85],
         [151.37,513.92,1447.25,2295.00,3408.82,4356.73], (100,200,"Rodilla 100-200 VUs")),
    ]
    throughput, latency = [], []
    for index, (name, reqs, p95, knee) in enumerate(stress):
        top = 50 + index*300
        color = COLORS[name]
        throughput.append(dict(title=f"{name}: throughput", ylabel="req/s", xlabel="VUs",
            xvalues=levels, ymin=0, ymax=max(reqs)*1.18, top=top, height=280, knee=knee,
            series=[{"name":"Throughput","values":reqs,"color":color}]))
        latency.append(dict(title=f"{name}: latencia P95", ylabel="ms", xlabel="VUs",
            xvalues=levels, ymin=0, ymax=max(p95)*1.18, top=top, height=280, knee=knee,
            hline=(1000,"Umbral diagnóstico: 1000 ms"),
            series=[{"name":"P95","values":p95,"color":color}]))
    write_chart("02-estres-throughput.svg", "Estrés: throughput y rodilla", throughput, 960)
    write_chart("02-estres-latencia.svg", "Estrés: latencia P95 y rodilla", latency, 960)

    phases = list(range(9))
    phase_names = ["Antes","Subida","Pico","Bajada","Rec. 1","Rec. 2","Rec. 3","Rec. 4","Rec. 5"]
    write_chart("03-picos.svg", "Picos: throughput y recuperación", [
        dict(title="Throughput mediano (req/s)", ylabel="req/s", xlabel="Fase",
             xvalues=phases, ymin=0, ymax=700, top=50, height=350,
             xlabels=phase_names,
             series=[{"name":"Throughput","values":[98.95,476.20,618.22,418.20,99.18,99.33,99.27,99.38,98.95]}]),
        dict(title="Latencia P95 mediana (ms)", ylabel="ms", xlabel="Fase",
             xvalues=phases, ymin=0, ymax=1800, top=420, height=350,
             xlabels=phase_names,
             series=[{"name":"P95","values":[31.71,1467.77,1508.22,909.65,12.02,11.88,11.96,12.80,11.63],"color":"#dc2626"}]),
    ], 790)

    intervals = [0, 1, 2]
    names = ["0-5 min","5-10 min","10-15 min"]
    write_chart("04-resistencia.svg", "Resistencia: estabilidad en 15 minutos", [
        dict(title="Throughput (req/s)", ylabel="req/s", xlabel="Intervalo",
             xvalues=intervals, ymin=90, ymax=105, top=50, height=255,
             xlabels=names,
             series=[{"name":"Throughput","values":[99.26,99.20,99.20]}]),
        dict(title="Latencia P95 (ms)", ylabel="ms", xlabel="Intervalo",
             xvalues=intervals, ymin=0, ymax=18, top=325, height=255,
             xlabels=names,
             series=[{"name":"P95","values":[13.71,12.04,13.18],"color":"#dc2626"}]),
        dict(title="Memoria máxima Ratings (MiB)", ylabel="MiB", xlabel="Intervalo",
             xvalues=intervals, ymin=97, ymax=101, top=600, height=255,
             xlabels=names,
             series=[{"name":"Memoria","values":[99.12,98.98,99.17],"color":"#16a34a"}]),
        dict(title="CPU máxima Ratings (%)", ylabel="CPU %", xlabel="Intervalo",
             xvalues=intervals, ymin=0, ymax=60, top=875, height=255,
             xlabels=names,
             series=[{"name":"CPU","values":[43.04,49.46,48.28],"color":"#7c3aed"}]),
    ], 1150)
    for path in sorted(OUTPUT.glob("*.svg")):
        print(path.name, path.stat().st_size)


if __name__ == "__main__":
    main()
