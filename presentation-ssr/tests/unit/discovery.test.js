import { afterEach, describe, expect, it, vi } from "vitest";
import discovery from "../../src/discovery";
import views from "../../src/views";

const { createDiscovery } = discovery;
const { fetchLeaderboard, resolveRatings } = views;

const entry = (address) => ({ Service: { Address: address, Port: 8000 } });
const reply = (addresses) => ({ ok: true, json: async () => addresses.map(entry) });

function build(fetchImpl, options = {}) {
  return createDiscovery({
    registryUrl: "http://registry:8500",
    service: "ratings-service",
    fallbackUrl: "http://ratings-service:8000",
    ttlMs: 0,
    fetchImpl,
    ...options,
  });
}

describe("service discovery", () => {
  it("asks only for passing instances and rotates them", async () => {
    const fetchImpl = vi.fn(async () => reply(["10.0.0.1", "10.0.0.2"]));
    const resolve = build(fetchImpl);
    expect(await resolve()).toEqual(["http://10.0.0.1:8000", "http://10.0.0.2:8000"]);
    expect(await resolve()).toEqual(["http://10.0.0.2:8000", "http://10.0.0.1:8000"]);
    expect(fetchImpl.mock.calls[0][0]).toBe("http://registry:8500/v1/health/service/ratings-service?passing=true");
  });

  it("caches the list and shares one refresh between simultaneous requests", async () => {
    const fetchImpl = vi.fn(async () => reply(["10.0.0.1"]));
    const resolve = build(fetchImpl, { ttlMs: 60000 });
    await Promise.all([resolve(), resolve(), resolve()]);
    await resolve();
    expect(fetchImpl).toHaveBeenCalledTimes(1);
  });

  it("keeps the last known list when the registry fails or comes back empty", async () => {
    const fetchImpl = vi.fn()
      .mockResolvedValueOnce(reply(["10.0.0.1"]))
      .mockRejectedValueOnce(new Error("down"))
      .mockResolvedValueOnce(reply([]))
      .mockResolvedValueOnce({ ok: false });
    const resolve = build(fetchImpl);
    for (let i = 0; i < 4; i += 1) expect(await resolve()).toEqual(["http://10.0.0.1:8000"]);
  });

  it("falls back to the fixed address without registry or without a known list", async () => {
    const down = async () => { throw new Error("down"); };
    expect(await build(down)()).toEqual(["http://ratings-service:8000"]);
    expect(await build(down, { registryUrl: undefined })()).toEqual(["http://ratings-service:8000"]);
  });
});

describe("leaderboard with discovered instances", () => {
  afterEach(() => vi.unstubAllGlobals());

  it("reads from the replica side first and falls back to the primary side", async () => {
    const order = await resolveRatings(async () => ["http://read1", "http://read2"], async () => ["http://write"]);
    expect(order).toEqual(["http://read1", "http://write"]);
  });

  it("tries another instance when the first one fails, up to two", async () => {
    const board = { players: [] };
    const fetchMock = vi.fn(async (url) => {
      if (url.startsWith("http://a")) throw new Error("frozen");
      return { ok: true, json: async () => board };
    });
    vi.stubGlobal("fetch", fetchMock);
    expect(await fetchLeaderboard(async () => ["http://a", "http://b", "http://c"])).toEqual(board);
    expect(await fetchLeaderboard(async () => ["http://a", "http://a", "http://c"])).toBeNull();
    expect(fetchMock).toHaveBeenCalledTimes(4);
  });
});
