import { env as cloudflareEnv, exports } from "cloudflare:workers";
import { runInDurableObject } from "cloudflare:test";
import { afterEach, describe, expect, it, vi } from "vitest";
import { Room, sha256hex, type Env } from "../src/index";

// The main Worker's fetch handler (`exports` is untyped without `wrangler types`).
const relay = (exports as unknown as { default: Fetcher }).default;
const workerEnv = cloudflareEnv as unknown as Env;
const ENROLL = "test-enroll-token";
const PHONE = "p".repeat(43);
const CLIENT = "c".repeat(43);
const TURN_KEY_ID = "test-turn-key-id";
const TURN_KEY_TOKEN = "test-turn-key-token";
const TURN_URL = `https://rtc.live.cloudflare.com/v1/turn/keys/${TURN_KEY_ID}/credentials/generate-ice-servers`;
let roomSeq = 0;

function newRoomId(): string {
  roomSeq += 1;
  return `room${String(roomSeq).padStart(18, "0")}`; // 22 chars
}

async function createRoom(room = newRoomId(), token = ENROLL): Promise<{ room: string; res: Response }> {
  const res = await relay.fetch("https://relay.test/v1/rooms", {
    method: "POST",
    headers: { Authorization: `Bearer ${token}`, "content-type": "application/json" },
    body: JSON.stringify({ room, phoneHash: await sha256hex(PHONE), clientHash: await sha256hex(CLIENT) }),
  });
  return { room, res };
}

interface Sock {
  ws: WebSocket;
  texts: Record<string, unknown>[];
  rawTexts: string[];
  bins: Uint8Array[];
  closed: { code: number } | null;
}

async function connect(room: string, role: string, secret: string): Promise<Sock> {
  const res = await relay.fetch(`https://relay.test/v1/rooms/${room}/ws?role=${role}`, {
    headers: { Upgrade: "websocket", Authorization: `Bearer ${secret}` },
  });
  expect(res.status).toBe(101);
  const ws = res.webSocket!;
  const s: Sock = { ws, texts: [], rawTexts: [], bins: [], closed: null };
  ws.addEventListener("message", (e: MessageEvent) => {
    if (typeof e.data === "string") {
      s.rawTexts.push(e.data);
      s.texts.push(e.data === "pong" ? { t: "pong" } : JSON.parse(e.data));
    }
    else s.bins.push(new Uint8Array(e.data as ArrayBuffer));
  });
  ws.addEventListener("close", (e: CloseEvent) => { s.closed = { code: e.code }; });
  ws.binaryType = "arraybuffer";
  ws.accept();
  return s;
}

async function until(cond: () => boolean, ms = 2000): Promise<void> {
  const end = Date.now() + ms;
  while (!cond()) {
    if (Date.now() > end) throw new Error("timed out");
    await new Promise((r) => setTimeout(r, 10));
  }
}

const TRACE_URL = "https://www.cloudflare.com/cdn-cgi/trace";

function barkCalls(spy: { mock: { calls: Parameters<typeof fetch>[] } }) {
  return spy.mock.calls.filter(([input]) => String(input) !== TRACE_URL);
}

const peerEvents = (s: Sock) => s.texts.filter((m) => m.t === "peer").map((m) => m.up);

const DIAG_ENTRY = { t: 1_797_000_000_000, first: 1_797_000_000_000, sev: "error", code: "relay.connect_failed", msg: "relay failed", n: 2 };
const DIAG_BODY = { app: "Homecell Android 1.3.8 (42)", sent: 1_797_000_000_000, entries: [DIAG_ENTRY] };

async function postDiag(room: string, role = "phone", secret = PHONE, body: unknown = DIAG_BODY): Promise<Response> {
  return relay.fetch(`https://relay.test/v1/rooms/${room}/diag?role=${role}`, {
    method: "POST",
    headers: { Authorization: `Bearer ${secret}`, "content-type": "application/json" },
    body: JSON.stringify(body),
  });
}

async function getDiag(room: string, token = ENROLL): Promise<Response> {
  return relay.fetch(`https://relay.test/v1/rooms/${room}/diag`, {
    headers: { Authorization: `Bearer ${token}` },
  });
}

afterEach(() => vi.restoreAllMocks());

describe("room creation", () => {
  it("creates a room once with the enrollment token", async () => {
    const { room, res } = await createRoom();
    expect(res.status).toBe(201);
    expect((await createRoom(room)).res.status).toBe(409);
  });

  it("rejects a wrong enrollment token", async () => {
    expect((await createRoom(newRoomId(), "nope")).res.status).toBe(401);
  });

  it("rejects a malformed room id", async () => {
    expect((await createRoom("short")).res.status).toBe(400);
  });
});

describe("diagnostics", () => {
  it("stores uploads by role and returns newest first to the enrollment token", async () => {
    const { room } = await createRoom();
    const log = vi.spyOn(console, "log").mockImplementation(() => {});

    expect((await postDiag(room)).status).toBe(204);
    expect((await postDiag(room, "client", CLIENT, { ...DIAG_BODY, app: "Homecell iPhone 1.3.8 (42)" })).status).toBe(204);

    const response = await getDiag(room);
    expect(response.status).toBe(200);
    const { uploads } = await response.json() as { uploads: { role: string; app: string; entries: unknown[] }[] };
    expect(uploads.map(({ role, app }) => [role, app])).toEqual([
      ["client", "Homecell iPhone 1.3.8 (42)"],
      ["phone", "Homecell Android 1.3.8 (42)"],
    ]);
    expect(uploads[0].entries).toEqual([DIAG_ENTRY]);
    const lines = log.mock.calls.map(([line]) => String(line));
    expect(lines.map((line) => JSON.parse(line))).toContainEqual({ ev: "diag", role: "phone", entries: 1 });
    expect(lines.join("\n")).not.toContain("relay failed");
  });

  it("rejects a wrong role secret and an unknown room", async () => {
    const { room } = await createRoom();
    expect((await postDiag(room, "phone", CLIENT)).status).toBe(401);
    expect((await postDiag(newRoomId())).status).toBe(404);
  });

  it("requires the enrollment token to read diagnostics", async () => {
    const { room } = await createRoom();
    const response = await getDiag(room, "wrong");
    expect(response.status).toBe(401);
  });

  it("rejects malformed entries", async () => {
    const { room } = await createRoom();
    const response = await postDiag(room, "phone", PHONE, {
      ...DIAG_BODY, entries: [{ ...DIAG_ENTRY, n: "2" }],
    });
    expect(response.status).toBe(400);
    expect(await response.json()).toEqual({ error: "bad_shape" });
  });

  it("rejects bodies larger than 32 KiB", async () => {
    const { room } = await createRoom();
    const response = await postDiag(room, "phone", PHONE, {
      app: "x".repeat(32 * 1024), sent: DIAG_BODY.sent, entries: [],
    });
    expect(response.status).toBe(413);
  });

  it("drops uploads older than 35 days on write", async () => {
    const start = Date.now();
    const clock = vi.spyOn(Date, "now").mockReturnValue(start);
    try {
      const { room } = await createRoom();
      expect((await postDiag(room, "phone", PHONE, { ...DIAG_BODY, app: "old" })).status).toBe(204);
      clock.mockReturnValue(start + 36 * 24 * 60 * 60 * 1000);
      expect((await postDiag(room, "phone", PHONE, { ...DIAG_BODY, app: "new" })).status).toBe(204);
      const response = await getDiag(room);
      const { uploads } = await response.json() as { uploads: { app: string }[] };
      expect(uploads.map(({ app }) => app)).toEqual(["new"]);
    } finally {
      clock.mockRestore();
    }
  });

  it("keeps at most 30 uploads per role in newest-first order", async () => {
    const { room } = await createRoom();
    for (let i = 0; i < 32; i++) {
      const response = await postDiag(room, "phone", PHONE, { ...DIAG_BODY, app: `phone-${i}` });
      expect(response.status).toBe(204);
    }
    expect((await postDiag(room, "client", CLIENT, { ...DIAG_BODY, app: "client" })).status).toBe(204);

    const response = await getDiag(room);
    const { uploads } = await response.json() as { uploads: { role: string; app: string; received: number }[] };
    expect(uploads).toHaveLength(31);
    expect(uploads.map(({ app }) => app)).toEqual([
      "client", ...Array.from({ length: 30 }, (_, i) => `phone-${31 - i}`),
    ]);
    expect(uploads.every((upload, i) => i === 0 || uploads[i - 1].received > upload.received)).toBe(true);
  });
});

describe("sockets", () => {
  it("logs the room Durable Object colo on accepted sockets", async () => {
    const { room } = await createRoom();
    const log = vi.spyOn(console, "log").mockImplementation(() => {});
    vi.spyOn(globalThis, "fetch").mockImplementation(async (input) => {
      expect(String(input)).toBe("https://www.cloudflare.com/cdn-cgi/trace");
      return new Response("colo=FRA\n");
    });

    await connect(room, "phone", PHONE);
    await until(() => log.mock.calls.some(([line]) =>
      (JSON.parse(String(line)) as Record<string, unknown>).ev === "where",
    ));
    const where = log.mock.calls
      .map(([line]) => JSON.parse(String(line)) as Record<string, unknown>)
      .find((event) => event.ev === "where");
    expect(where).toMatchObject({ ev: "where", role: "phone", doColo: "FRA" });
  });

  it("refuses a wrong secret and an unknown room", async () => {
    const { room } = await createRoom();
    const bad = await relay.fetch(`https://relay.test/v1/rooms/${room}/ws?role=phone`, {
      headers: { Upgrade: "websocket", Authorization: `Bearer ${CLIENT}` },
    });
    expect(bad.status).toBe(401);
    const unknown = await relay.fetch(`https://relay.test/v1/rooms/${newRoomId()}/ws?role=phone`, {
      headers: { Upgrade: "websocket", Authorization: `Bearer ${PHONE}` },
    });
    expect(unknown.status).toBe(404);
  });

  it("requires an upgrade", async () => {
    const { room } = await createRoom();
    const res = await relay.fetch(`https://relay.test/v1/rooms/${room}/ws?role=phone`, {
      headers: { Authorization: `Bearer ${PHONE}` },
    });
    expect(res.status).toBe(426);
  });

  it("announces peers and forwards bytes both ways unchanged", async () => {
    const { room } = await createRoom();
    const phone = await connect(room, "phone", PHONE);
    await until(() => phone.texts.length > 0);
    expect(peerEvents(phone)).toEqual([false]);
    const client = await connect(room, "client", CLIENT);
    await until(() => peerEvents(phone).length === 2 && peerEvents(client).length === 1);
    expect(peerEvents(phone)).toEqual([false, true]);
    expect(peerEvents(client)).toEqual([true]);

    client.ws.send(new Uint8Array([1, 2, 3, 255]));
    phone.ws.send(new Uint8Array([9, 8]));
    await until(() => phone.bins.length === 1 && client.bins.length === 1);
    expect([...phone.bins[0]]).toEqual([1, 2, 3, 255]);
    expect([...client.bins[0]]).toEqual([9, 8]);
  });

  it("replaces an older socket of the same role without a peer-down", async () => {
    const { room } = await createRoom();
    const phone = await connect(room, "phone", PHONE);
    const c1 = await connect(room, "client", CLIENT);
    await until(() => peerEvents(phone).length === 2);
    const c2 = await connect(room, "client", CLIENT);
    await until(() => c1.closed !== null);
    expect(c1.closed!.code).toBe(4000);
    await until(() => peerEvents(phone).length === 3);
    expect(peerEvents(phone)).toEqual([false, true, true]);
    c2.ws.send(new Uint8Array([7]));
    await until(() => phone.bins.length === 1);
    expect([...phone.bins[0]]).toEqual([7]);
    // The old socket's close reached the relay before this frame: it must not have announced a peer-down.
    expect(peerEvents(phone)).toEqual([false, true, true]);
  });

  it("tells the phone when the client leaves", async () => {
    const { room } = await createRoom();
    const phone = await connect(room, "phone", PHONE);
    const client = await connect(room, "client", CLIENT);
    await until(() => peerEvents(phone).length === 2);
    client.ws.close(1000, "bye");
    await until(() => peerEvents(phone).length === 3);
    expect(peerEvents(phone)).toEqual([false, true, false]);
  });

  it("answers the ping keep-alive", async () => {
    const { room } = await createRoom();
    const phone = await connect(room, "phone", PHONE);
    phone.ws.send("ping");
    await until(() => phone.texts.some((m) => m.t === "pong"));
  });
});

describe("signaling", () => {
  it("forwards client signaling text verbatim to the phone", async () => {
    const { room } = await createRoom();
    const phone = await connect(room, "phone", PHONE);
    const client = await connect(room, "client", CLIENT);
    const frame = '{ "t" : "sig", "k" : "offer", "sdp" : "offer-sdp", "extra" : [1,2] }';

    client.ws.send(frame);
    await until(() => phone.rawTexts.includes(frame));
    expect(phone.rawTexts).toContain(frame);
  });

  it("forwards phone signaling text verbatim to the client", async () => {
    const { room } = await createRoom();
    const phone = await connect(room, "phone", PHONE);
    const client = await connect(room, "client", CLIENT);
    const frame = '{ "t" : "sig", "k" : "answer", "sdp" : "answer-sdp", "extra" : [3,4] }';

    phone.ws.send(frame);
    await until(() => client.rawTexts.includes(frame));
    expect(client.rawTexts).toContain(frame);
  });

  it("drops oversized signaling frames", async () => {
    const { room } = await createRoom();
    const phone = await connect(room, "phone", PHONE);
    const client = await connect(room, "client", CLIENT);
    const frame = JSON.stringify({ t: "sig", sdp: "x".repeat(16_384) });
    expect(frame.length).toBeGreaterThan(16_384);

    client.ws.send(frame);
    client.ws.send(new Uint8Array([1]));
    await until(() => phone.bins.length === 1);
    expect(phone.rawTexts).not.toContain(frame);
  });

  it("does not throw when there is no peer for a signaling frame", async () => {
    const { room } = await createRoom();
    await connect(room, "phone", PHONE);
    const stub = workerEnv.ROOMS.get(workerEnv.ROOMS.idFromName(room));

    await expect(runInDurableObject<Room, void>(stub, async (instance, state) => {
      const socket = state.getWebSockets("phone")[0];
      await instance.webSocketMessage(socket, JSON.stringify({ t: "sig", k: "bye", id: "test-1" }));
    })).resolves.toBeUndefined();
  });
});

describe("TURN credentials", () => {
  async function turn(room: string, role = "phone", secret = PHONE, method = "POST"): Promise<Response> {
    return relay.fetch(`https://relay.test/v1/rooms/${room}/turn?role=${role}`, {
      method,
      headers: { Authorization: `Bearer ${secret}` },
    });
  }

  it.each([
    ["phone", PHONE],
    ["client", CLIENT],
  ])("passes through upstream ICE JSON for the %s role", async (role, secret) => {
    const upstreamJson = '{"iceServers":[{"urls":["turn:turn.example.test:3478"],"username":"u","credential":"c"}]}';
    const upstream = vi.spyOn(globalThis, "fetch").mockImplementation(async (input, init) => {
      expect(String(input)).toBe(TURN_URL);
      expect(init?.method).toBe("POST");
      const headers = new Headers(init?.headers);
      expect(headers.get("authorization")).toBe(`Bearer ${TURN_KEY_TOKEN}`);
      expect(headers.get("content-type")).toBe("application/json");
      expect(init?.body).toBe('{"ttl":7200}');
      return new Response(upstreamJson, { status: 200, headers: { "content-type": "application/json" } });
    });
    const timeout = vi.spyOn(AbortSignal, "timeout");
    const { room } = await createRoom();

    const response = await turn(room, role, secret);
    expect(response.status).toBe(200);
    expect(await response.text()).toBe(upstreamJson);
    expect(upstream).toHaveBeenCalledTimes(1);
    expect(timeout).toHaveBeenCalledWith(10_000);
  });

  it("rejects a wrong role secret", async () => {
    const { room } = await createRoom();
    expect((await turn(room, "phone", CLIENT)).status).toBe(401);
  });

  it("returns not found for an unknown room", async () => {
    expect((await turn(newRoomId())).status).toBe(404);
  });

  it("rejects an invalid role", async () => {
    expect((await turn(newRoomId(), "admin")).status).toBe(400);
  });

  it("requires POST", async () => {
    expect((await turn(newRoomId(), "phone", PHONE, "GET")).status).toBe(405);
  });

  it.each(["TURN_KEY_ID", "TURN_KEY_TOKEN"] as const)("returns 503 when %s is missing", async (missing) => {
    const { room } = await createRoom();
    const stub = workerEnv.ROOMS.get(workerEnv.ROOMS.idFromName(room));
    const response = await runInDurableObject<Room, Response>(stub, async (instance) => {
      // The callback hides DurableObject's protected binding, so replace it only for this direct DO request.
      const instanceWithEnv = instance as unknown as { env: Env };
      const originalEnv = instanceWithEnv.env;
      const missingEnv = { ...originalEnv };
      delete missingEnv[missing];
      Object.defineProperty(instance, "env", { configurable: true, value: missingEnv });
      try {
        return await instance.fetch(new Request(`https://relay.test/v1/rooms/${room}/turn?role=phone`, {
          method: "POST",
          headers: { Authorization: `Bearer ${PHONE}` },
        }));
      } finally {
        Object.defineProperty(instance, "env", { configurable: true, value: originalEnv });
      }
    });

    expect(response.status).toBe(503);
    expect(await response.json()).toEqual({ error: "turn_unconfigured" });
  });

  it("returns 502 when Cloudflare TURN returns an error", async () => {
    vi.spyOn(globalThis, "fetch").mockResolvedValue(new Response("upstream failure", { status: 500 }));
    const { room } = await createRoom();

    const response = await turn(room);
    expect(response.status).toBe(502);
    expect(await response.json()).toEqual({ error: "turn_upstream" });
  });
});
describe("push", () => {
  const push = { t: "push", id: "push-1", device: "AbCd_1234", ct: "Y2lwaGVy", iv: "abcdefgh12345678" };

  async function pushed(phone: Sock, n: number): Promise<Record<string, unknown>> {
    await until(() => phone.texts.filter((m) => m.t === "pushed").length === n);
    return phone.texts.filter((m) => m.t === "pushed")[n - 1];
  }

  it("posts the ciphertext to Bark when the client is not in the foreground", async () => {
    const spy = vi.spyOn(globalThis, "fetch").mockResolvedValue(new Response("{}", { status: 200 }));
    const { room } = await createRoom();
    const phone = await connect(room, "phone", PHONE);
    phone.ws.send(JSON.stringify({ ...push, nid: "call-7" }));
    expect(await pushed(phone, 1)).toEqual({ t: "pushed", id: "push-1", sent: true, status: 200 });
    expect(barkCalls(spy)).toHaveLength(1);
    const [url, init] = barkCalls(spy)[0] as [string, RequestInit];
    expect(url).toBe("https://bark.test/AbCd_1234");
    expect(new URLSearchParams(init.body as string).get("id")).toBe("call-7");
    expect(new URLSearchParams(init.body as string).get("ciphertext")).toBe("Y2lwaGVy");
    expect(new URLSearchParams(init.body as string).get("iv")).toBe("abcdefgh12345678");
  });

  it("posts a delete to Bark using the plaintext notification id and no ciphertext", async () => {
    const spy = vi.spyOn(globalThis, "fetch").mockResolvedValue(new Response("{}", { status: 200 }));
    const { room } = await createRoom();
    const phone = await connect(room, "phone", PHONE);
    phone.ws.send(JSON.stringify({
      t: "push", id: "clear-1", device: "AbCd_1234", nid: "call-7", delete: true, force: true,
    }));

    expect(await pushed(phone, 1)).toEqual({ t: "pushed", id: "clear-1", sent: true, status: 200 });
    const [url, init] = barkCalls(spy)[0] as [string, RequestInit];
    expect(url).toBe("https://bark.test/AbCd_1234");
    expect(init.body).toBe("id=call-7&delete=1");
  });

  it("rejects malformed notification ids without calling Bark", async () => {
    const spy = vi.spyOn(globalThis, "fetch");
    const { room } = await createRoom();
    const phone = await connect(room, "phone", PHONE);
    phone.ws.send(JSON.stringify({ ...push, nid: "call/7" }));
    expect(await pushed(phone, 1)).toEqual({ t: "pushed", id: "push-1", sent: false, status: 0, reason: "bad_request" });

    phone.ws.send(JSON.stringify({ ...push, id: "push-2", nid: "x".repeat(65) }));
    expect(await pushed(phone, 2)).toEqual({ t: "pushed", id: "push-2", sent: false, status: 0, reason: "bad_request" });
    expect(barkCalls(spy)).toHaveLength(0);
  });

  it("rejects a delete without a valid notification id", async () => {
    const spy = vi.spyOn(globalThis, "fetch");
    const { room } = await createRoom();
    const phone = await connect(room, "phone", PHONE);
    phone.ws.send(JSON.stringify({ t: "push", id: "clear-1", device: "AbCd_1234", delete: true }));

    expect(await pushed(phone, 1)).toEqual({
      t: "pushed", id: "clear-1", sent: false, status: 0, reason: "bad_request",
    });
    expect(barkCalls(spy)).toHaveLength(0);
  });

  it("skips the push while the client is in the foreground, unless forced", async () => {
    const spy = vi.spyOn(globalThis, "fetch").mockResolvedValue(new Response("{}", { status: 200 }));
    const { room } = await createRoom();
    const phone = await connect(room, "phone", PHONE);
    const client = await connect(room, "client", CLIENT);
    client.ws.send(JSON.stringify({ t: "fg" }));
    // A socket's messages are handled in order: once this marker reaches the phone, the fg was recorded.
    client.ws.send(new Uint8Array([0]));
    await until(() => phone.bins.length === 1);
    phone.ws.send(JSON.stringify(push));
    expect(await pushed(phone, 1)).toEqual({ t: "pushed", id: "push-1", sent: false, status: 0, reason: "foreground" });
    phone.ws.send(JSON.stringify({ ...push, id: "push-2", force: true }));
    expect(await pushed(phone, 2)).toEqual({ t: "pushed", id: "push-2", sent: true, status: 200 });
    expect(barkCalls(spy)).toHaveLength(1);
  });

  it("clears foreground suppression when the client sends a background frame", async () => {
    const spy = vi.spyOn(globalThis, "fetch").mockResolvedValue(new Response("{}", { status: 200 }));
    const { room } = await createRoom();
    const phone = await connect(room, "phone", PHONE);
    const client = await connect(room, "client", CLIENT);
    client.ws.send(JSON.stringify({ t: "fg" }));
    client.ws.send(new Uint8Array([0]));
    await until(() => phone.bins.length === 1);

    client.ws.send(JSON.stringify({ t: "bg" }));
    client.ws.send(new Uint8Array([0]));
    await until(() => phone.bins.length === 2);
    phone.ws.send(JSON.stringify(push));

    expect(await pushed(phone, 1)).toEqual({ t: "pushed", id: "push-1", sent: true, status: 200 });
    expect(barkCalls(spy)).toHaveLength(1);
  });

  it("rejects a malformed push without calling Bark", async () => {
    const spy = vi.spyOn(globalThis, "fetch");
    const { room } = await createRoom();
    const phone = await connect(room, "phone", PHONE);
    phone.ws.send(JSON.stringify({ ...push, iv: "short" }));
    expect(await pushed(phone, 1)).toEqual({ t: "pushed", id: "push-1", sent: false, status: 0, reason: "bad_request" });
    expect(barkCalls(spy)).toHaveLength(0);
  });

  it("rejects an invalid push id without calling Bark", async () => {
    const spy = vi.spyOn(globalThis, "fetch");
    const { room } = await createRoom();
    const phone = await connect(room, "phone", PHONE);
    phone.ws.send(JSON.stringify({ ...push, id: "invalid id" }));
    expect(await pushed(phone, 1)).toEqual({ t: "pushed", sent: false, status: 0, reason: "bad_request" });
    expect(barkCalls(spy)).toHaveLength(0);
  });

  it("reports Bark network failures", async () => {
    vi.spyOn(globalThis, "fetch").mockRejectedValue(new Error("network down"));
    const { room } = await createRoom();
    const phone = await connect(room, "phone", PHONE);
    phone.ws.send(JSON.stringify({ ...push, force: true }));
    expect(await pushed(phone, 1)).toEqual({ t: "pushed", id: "push-1", sent: false, status: 0, reason: "network" });
  });
  it("sets a ten-second timeout on Bark fetch", async () => {
    const timeout = vi.spyOn(AbortSignal, "timeout");
    vi.spyOn(globalThis, "fetch").mockResolvedValue(new Response("{}", { status: 200 }));
    const { room } = await createRoom();
    const phone = await connect(room, "phone", PHONE);
    phone.ws.send(JSON.stringify({ ...push, force: true }));
    expect(await pushed(phone, 1)).toEqual({ t: "pushed", id: "push-1", sent: true, status: 200 });
    expect(timeout).toHaveBeenCalledWith(10_000);
  });

  it("ignores messages from sockets that are no longer open", async () => {
    const socket = {
      readyState: WebSocket.READY_STATE_CLOSED,
      deserializeAttachment: () => { throw new Error("closed socket was inspected"); },
    } as unknown as WebSocket;
    const room = Object.create(Room.prototype) as Room;

    await expect(room.webSocketMessage(socket, JSON.stringify(push))).resolves.toBeUndefined();
  });

  it("keeps request ids attached when Bark responses complete out of order", async () => {
    const bark = vi.spyOn(globalThis, "fetch").mockImplementation(async () => {
      // Workerd rejects a deferred Response created/resolved by the test outside its Durable Object context.
      await new Promise((resolve) => setTimeout(resolve, 250));
      return new Response("{}", { status: 200 });
    });
    const { room } = await createRoom();
    const phone = await connect(room, "phone", PHONE);
    const client = await connect(room, "client", CLIENT);
    phone.ws.send(JSON.stringify({ ...push, id: "request-1", force: true }));
    await until(() => barkCalls(bark).length === 1);

    client.ws.send(JSON.stringify({ t: "fg" }));
    client.ws.send(new Uint8Array([0]));
    await until(() => phone.bins.length === 1);
    phone.ws.send(JSON.stringify({ ...push, id: "request-2" }));
    expect(await pushed(phone, 1)).toEqual({
      t: "pushed", id: "request-2", sent: false, status: 0, reason: "foreground",
    });

    expect(await pushed(phone, 2)).toEqual({ t: "pushed", id: "request-1", sent: true, status: 200 });
  });

  it("ignores push requests from the client role", async () => {
    const spy = vi.spyOn(globalThis, "fetch");
    const { room } = await createRoom();
    const phone = await connect(room, "phone", PHONE);
    const client = await connect(room, "client", CLIENT);
    client.ws.send(JSON.stringify(push));
    client.ws.send(new Uint8Array([0])); // handled after the push request
    await until(() => phone.bins.length === 1);
    expect(client.texts.filter((m) => m.t === "pushed")).toEqual([]);
    expect(barkCalls(spy)).toHaveLength(0);
  });
});
