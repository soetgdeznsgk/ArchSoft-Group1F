// Conexión de la mesa con Game Logic por WebSocket (/ws/games/{id}, a través de Traefik).
// Solo conecta: traduce la vista del servidor al estado `game` de sketch.js y
// envía los botones como acciones. Las reglas las decide el servidor.

import { GameSocket } from "./game-socket.js";
import { findDepositBank } from "./deposit.js";

const access = JSON.parse(sessionStorage.getItem("bololo.game") || "null");
const names = Object.fromEntries((access?.players || []).map((p) => [p.id, p.nickname]));
const meldNames = { 3: "trío", 4: "cuarteto" };
const JOKER_SOUND_START_SECONDS = 8;
const JOKER_SOUND_END_SECONDS = 12;
let socket = null;
let lastAnnouncedRound = 0;
const jokerWinSound = new Audio("/ingame/assets/paz.mp3");
jokerWinSound.preload = "auto";
jokerWinSound.addEventListener("error", () => {
  console.error("No se pudo cargar /ingame/assets/paz.mp3.", jokerWinSound.error);
});

function nameOf(id) {
  return names[id] || id;
}

function announceRoundResult(result) {
  if (!result || !Number.isInteger(result.round) || result.round <= lastAnnouncedRound) return false;

  const notice = document.getElementById("round-result");
  const message = document.getElementById("round-result-message");
  if (!notice || !message) return false;

  message.textContent = result.winner
    ? `¡${nameOf(result.winner)} ganó la ronda ${result.round}!`
    : `La ronda ${result.round} terminó sin ganador.`;
  notice.hidden = false;
  lastAnnouncedRound = result.round;
  return true;
}

function playJokerWinSound() {
  const startPlayback = () => {
    if (jokerWinSound.duration < JOKER_SOUND_END_SECONDS) {
      console.error("paz.mp3 debe durar al menos 12 segundos para reproducir el fragmento solicitado.");
      return;
    }

    jokerWinSound.pause();
    jokerWinSound.currentTime = JOKER_SOUND_START_SECONDS;
    const stopPlayback = () => {
      if (jokerWinSound.currentTime < JOKER_SOUND_END_SECONDS) return;
      jokerWinSound.pause();
      jokerWinSound.removeEventListener("timeupdate", stopPlayback);
    };

    jokerWinSound.addEventListener("timeupdate", stopPlayback);
    const playback = jokerWinSound.play();
    if (playback) {
      playback.catch((error) => {
        jokerWinSound.removeEventListener("timeupdate", stopPlayback);
        console.error("No se pudo reproducir el sonido de victoria con comodín.", error);
        say("El navegador no permitió reproducir el sonido de victoria.");
      });
    }
  };

  if (jokerWinSound.readyState >= HTMLMediaElement.HAVE_METADATA) {
    startPlayback();
  } else {
    jokerWinSound.addEventListener("loadedmetadata", startPlayback, { once: true });
  }
}

document.getElementById("dismiss-round-result").addEventListener("click", () => {
  document.getElementById("round-result").hidden = true;
});

function toCard(card) {
  return { id: card.id, figure: card.joker ? -1 : card.figure - 1, joker: card.joker };
}

function setConnection(text) {
  const el = document.querySelector(".connection");
  if (el) el.lastChild.textContent = ` ${text}`;
}

function applyView(view) {
  const seats = [...view.players].sort((a, b) => a.seat - b.seat);
  const me = seats.findIndex((p) => p.id === view.you);
  const ordered = seats.slice(me).concat(seats.slice(0, me));

  game.players = ordered.map((p) => ({
    name: nameOf(p.id) + (p.is_turn ? " ▶" : ""),
    cards: p.id === view.you ? view.hand.map(toCard) : Array(p.card_count).fill(null),
    local: p.id === view.you,
  }));
  game.banks = (view.banks || []).map((bank) => ({
    ...bank,
    figure: bank.figure - 1,
    cards: (bank.cards || []).map(toCard),
  }));
  game.canDeposit = view.can_deposit;
  game.hiddenCount = view.hidden_count;
  game.visibleCard = view.top_discard ? toCard(view.top_discard) : null;
  game.hasDrawn = view.can_discard;
  game.timer = Math.ceil(view.turn_remaining_ms / 1000);
  game.lastTick = millis();
  const handIds = new Set(view.hand.map((c) => c.id));
  for (const id of [...game.selected]) if (!handIds.has(id)) game.selected.delete(id);

  if (view.spec) {
    document.getElementById("round-number").textContent = `${view.round} de 5`;
    document.getElementById("round-target").textContent = view.spec.melds.map((k) => meldNames[k]).join(" y ");
  }
  if (Array.isArray(view.results) && view.results.length > 0) {
    announceRoundResult(view.results[view.results.length - 1]);
  }
  if (view.final) {
    game.finished = true;
    const winners = view.final.winners.map(nameOf);
    say(
      winners.length
        ? `¡Juego finalizado! Ganador: ${winners.join(", ")}`
        : "¡Juego finalizado! No hubo ganador."
    );
  } else if (view.current_turn) {
    game.finished = false;
    say(view.current_turn === view.you ? "Es tu turno." : `Turno de ${nameOf(view.current_turn)}.`);
  } else {
    updateInterface();
  }
}

function onMessage(msg) {
  switch (msg.type) {
    case "view":
      applyView(msg.view);
      break;
    case "game_waiting":
      say(`Esperando jugadores: ${msg.connectedPlayers.length}/${msg.requiredPlayers}`);
      break;
    case "round_ended":
      if (announceRoundResult(msg.result) && msg.result?.used_joker) {
        playJokerWinSound();
      }
      break;
    case "error":
      say(msg.message);
      break;
    default:
      if (msg.player) console.info(`[mesa] ${nameOf(msg.player)}: ${msg.type}`);
  }
}

function selectedCards() {
  return [...game.selected];
}

function send(action) {
  if (!socket || !socket.send(action)) say("Sin conexión con el servidor.");
}

function connectButtons() {
  document.getElementById("draw-hidden").onclick = () => send({ type: "draw", source: "hidden" });
  document.getElementById("draw-visible").onclick = () => send({ type: "draw", source: "discard" });
  document.getElementById("discard").onclick = () => {
    const cards = selectedCards();
    if (cards.length !== 1) return say("Selecciona exactamente una carta para botar.");
    send({ type: "discard", card: cards[0] });
  };
  document.getElementById("meld").onclick = () => {
    const cards = selectedCards();
    if (cards.length === 0) return say("Selecciona las cartas de tu jugada.");
    send({ type: "lay_down", melds: [cards] });
  };
  document.getElementById("deposit").onclick = () => {
    const cards = selectedCards();
    if (cards.length !== 1) return say("Selecciona una carta para depositar.");
    const card = game.players[0].cards.find((held) => held.id === cards[0]);
    if (!card) return say("No se encontró la carta seleccionada.");
    const bank = findDepositBank(card, game.banks);
    if (!bank) return say("Selecciona una carta que coincida con una jugada bajada.");
    send({ type: "deposit", card: card.id, bank: bank.id });
  };
}

if (!access) {
  window.location.href = "/menu/";
} else {
  window.bindButtons = connectButtons;
  window.addEventListener("load", () => {
    const scheme = location.protocol === "https:" ? "wss" : "ws";
    socket = new GameSocket(`${scheme}://${location.host}${access.wsPath}?token=${encodeURIComponent(access.token)}`);
    socket.onMessage = onMessage;
    socket.onStatus = (status) => setConnection(status === "connected" ? "Conectado" : status);
    socket.connect();
  });
}
