const { readFile } = require("node:fs/promises");
const path = require("node:path");

const { createDiscovery } = require("./discovery");

const VIEW_FILES = {
  menu: "menu.html",
  ingame: "ingame.html",
  chameleon: "chameleon.html",
};

const RATINGS_READ_URL = process.env.RATINGS_READ_URL || "http://ratings-read:8000";
const RATINGS_URL = process.env.RATINGS_URL || "http://ratings-service:8000";
const DATA_TIMEOUT_MS = Number.parseInt(process.env.SSR_DATA_TIMEOUT_MS || "800", 10);
const HEADERS = ["#", "Jugador", "Puntos", "Partidas", "Victorias"];

const MAX_ATTEMPTS = 2;

const discover = (service, fallbackUrl) => createDiscovery({
  registryUrl: process.env.REGISTRY_URL,
  service,
  fallbackUrl,
});
const resolveRead = discover("ratings-read", RATINGS_READ_URL);
const resolveWrite = discover("ratings-service", RATINGS_URL);

// El menú lee de bololo_ratings_read, que consulta la réplica (docs/p4/replication.md). Si falla,
// el segundo intento va a bololo_ratings, que consulta el primario.
async function resolveRatings(read = resolveRead, write = resolveWrite) {
  const [readers, writers] = await Promise.all([read(), write()]);
  return [readers[0], ...writers];
}

async function requestLeaderboard(baseUrl) {
  try {
    const response = await fetch(`${baseUrl}/api/ratings/leaderboard?mode=CLASSIC&limit=10`, {
      signal: AbortSignal.timeout(DATA_TIMEOUT_MS),
    });
    if (!response.ok) return null;
    const board = await response.json();
    return Array.isArray(board.players) ? board : null;
  } catch {
    return null;
  }
}

// El ranking es público, así que se puede pedir sin la sesión del jugador.
// Si una instancia de Ratings falla, se intenta en otra: el registro tarda unos segundos en retirarla.
// Si ninguna responde a tiempo, el menú se entrega igual, sin ranking.
async function fetchLeaderboard(resolve = resolveRatings) {
  for (const baseUrl of (await resolve()).slice(0, MAX_ATTEMPTS)) {
    const board = await requestLeaderboard(baseUrl);
    if (board) return board;
  }
  return null;
}

function escapeHtml(value) {
  return String(value).replace(/[&<>"']/g, (ch) => (
    { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[ch]
  ));
}

function rankingHtml(board) {
  if (!board) return "<p>El ranking no está disponible por ahora.</p>";
  if (board.players.length === 0) return "<p>Aún no hay rankings disponibles.</p>";
  const head = HEADERS.map((h) => `<th>${escapeHtml(h)}</th>`).join("");
  const rows = board.players.map((p) => {
    const cells = [p.position, p.nickname, p.rating, p.games, p.wins];
    return `<tr>${cells.map((c) => `<td>${escapeHtml(c)}</td>`).join("")}</tr>`;
  }).join("");
  return `<h3>Ranking · Clásico</h3><table><tr>${head}</tr>${rows}</table>`;
}

// JSON dentro de <script>: se escapa "<" para que un apodo no pueda cerrar la etiqueta.
function dataScript(data) {
  const json = JSON.stringify(data).replace(/</g, "\\u003c");
  return `<script id="ssr-data" type="application/json">${json}</script>`;
}

async function renderPage(page, viewsRoot) {
  const fileName = VIEW_FILES[page];
  if (!fileName) throw new Error(`Unknown SSR page: ${page}`);
  const template = await readFile(path.join(viewsRoot, fileName), "utf8");
  if (page !== "menu") return template;
  const leaderboard = await fetchLeaderboard();
  return template
    .replace("<!--ssr:ranking-->", rankingHtml(leaderboard))
    .replace("<!--ssr:data-->", dataScript({ leaderboard }));
}

module.exports = { renderPage, fetchLeaderboard, resolveRatings, rankingHtml, dataScript, escapeHtml };
