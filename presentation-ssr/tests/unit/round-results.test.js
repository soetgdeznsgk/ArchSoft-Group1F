// @vitest-environment jsdom

import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

const { sockets } = vi.hoisted(() => ({ sockets: [] }));

vi.mock("../../../presentation/game/client/ingame/game-socket.js", () => ({
  GameSocket: class {
    constructor(url) {
      this.url = url;
      sockets.push(this);
    }

    connect() {}
  },
}));

const audioInstances = [];

class FakeAudio {
  constructor(src) {
    this.src = src;
    this.currentTime = 0;
    this.duration = 20;
    this.readyState = 1;
    this.listeners = new Map();
    this.pause = vi.fn();
    this.play = vi.fn(() => Promise.resolve());
    audioInstances.push(this);
  }

  addEventListener(type, listener, options = {}) {
    const listeners = this.listeners.get(type) || [];
    listeners.push({ listener, once: options.once });
    this.listeners.set(type, listeners);
  }

  removeEventListener(type, listener) {
    this.listeners.set(
      type,
      (this.listeners.get(type) || []).filter((entry) => entry.listener !== listener)
    );
  }

  dispatch(type) {
    for (const entry of [...(this.listeners.get(type) || [])]) {
      entry.listener();
      if (entry.once) this.removeEventListener(type, entry.listener);
    }
  }
}

describe("classic round result notice", () => {
  beforeEach(() => {
    document.body.innerHTML = `
      <aside id="round-result" hidden>
        <p id="round-result-message"></p>
        <button id="dismiss-round-result" type="button">Cerrar</button>
      </aside>
    `;
    sessionStorage.clear();
    sessionStorage.setItem("bololo.game", JSON.stringify({
      players: [{ id: "p1", nickname: "Ana" }],
      wsPath: "/ws/games/test",
      token: "test-token",
    }));
    sockets.length = 0;
    audioInstances.length = 0;
    vi.stubGlobal("Audio", FakeAudio);
  });

  afterEach(() => {
    vi.unstubAllGlobals();
  });

  it("plays the requested clip for a joker winner and announces every round", async () => {
    await import("../../../presentation/game/client/ingame/connection.js");
    window.dispatchEvent(new Event("load"));

    const socket = sockets[0];
    socket.onMessage({
      type: "round_ended",
      result: { round: 1, winner: "p1", used_joker: true },
    });

    const notice = document.getElementById("round-result");
    const message = document.getElementById("round-result-message");
    expect(notice.hidden).toBe(false);
    expect(message.textContent).toBe("¡Ana ganó la ronda 1!");

    const audio = audioInstances[0];
    expect(audio.src).toBe("/ingame/assets/paz.mp3");
    expect(audio.currentTime).toBe(8);
    expect(audio.play).toHaveBeenCalledOnce();
    audio.currentTime = 12;
    audio.dispatch("timeupdate");
    expect(audio.pause).toHaveBeenCalledTimes(2);

    document.getElementById("dismiss-round-result").click();
    expect(notice.hidden).toBe(true);

    socket.onMessage({
      type: "round_ended",
      result: { round: 2, winner: "p1", used_joker: false },
    });
    expect(audio.play).toHaveBeenCalledOnce();

    socket.onMessage({ type: "round_ended", result: { round: 3 } });
    expect(notice.hidden).toBe(false);
    expect(message.textContent).toBe("La ronda 3 terminó sin ganador.");
  });
});
