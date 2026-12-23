import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { Knex } from "knex";
import { createDb } from "./db/index.js";
import { buildApp, buildReadOnlyApp } from "./app";

let dir: string;
let db: Knex;
let readOnly: ReturnType<typeof buildReadOnlyApp>;

beforeAll(async () => {
  dir = await mkdtemp(join(tmpdir(), "musiclib-m3u-"));
  process.env.MUSICLIB_STORAGE = dir;
  db = await createDb({ connection: { filename: join(dir, "test.sqlite") } });
  await db.migrate.latest();

  const track = (id: string, fields: Record<string, unknown>) => ({
    id,
    filename: `${id}.mp3`,
    ext: "mp3",
    size_bytes: 1,
    opus_path: join(dir, `${id}.opus`),
    meta_source: "tags",
    ...fields,
  });
  await db("tracks").insert(
    track("second", { title: "Финал", artist: "СТИНТ", album: "Ёлка", track_no: 2, duration_sec: 200 }),
  );
  await db("tracks").insert(
    track("first", { title: "Игра", artist: "СТИНТ", album: "Ёлка", track_no: 1, duration_sec: 179 }),
  );
  await db("tracks").insert(track("rip", { filename: "Без тегов.v2.mp3" }));
  await db("tracks").insert(track("evil", { title: "a\n#EXTINF:1,b", artist: "Beta", genre: "Rap" }));
  await writeFile(join(dir, "first.opus"), "opus-bytes");

  readOnly = buildReadOnlyApp(db);
});

afterAll(async () => {
  await db.destroy();
  await rm(dir, { recursive: true, force: true });
});

function request(path: string, init?: RequestInit) {
  return readOnly.handle(new Request(`http://nas:3001${path}`, init));
}

async function playlist(query = ""): Promise<string[]> {
  const text = await (await request(`/playlist.m3u${query}`)).text();
  return text.trimEnd().split("\n");
}

const urls = (lines: string[]) => lines.filter((line) => !line.startsWith("#"));

describe("GET /playlist.m3u", () => {
  test("без параметров: все треки, альбомы по порядку", async () => {
    const res = await request("/playlist.m3u");
    expect(res.headers.get("Content-Type")).toStartWith("audio/x-mpegurl");
    const lines = await playlist();
    expect(lines[0]).toBe("#EXTM3U");
    expect(urls(lines).slice(1, 3)).toEqual([
      "http://nas:3001/audio/first",
      "http://nas:3001/audio/second",
    ]);
    expect(urls(lines)).toHaveLength(4);
  });

  test("подпись из базы, без названия берётся имя файла", async () => {
    const lines = await playlist();
    expect(lines).toContain("#EXTINF:179,СТИНТ - Игра");
    expect(lines).toContain("#EXTINF:-1,Без тегов.v2");
  });

  test("перевод строки в теге не создаёт лишних строк", async () => {
    expect(await playlist("?genre=rap")).toEqual([
      "#EXTM3U",
      "#EXTINF:-1,Beta - a #EXTINF:1,b",
      "http://nas:3001/audio/evil",
    ]);
  });

  test("фильтры, порядок и limit", async () => {
    const artist = encodeURIComponent("стинт");
    expect(urls(await playlist(`?artist=${artist}&sort=title&order=desc`))).toEqual([
      "http://nas:3001/audio/second",
      "http://nas:3001/audio/first",
    ]);
    expect(urls(await playlist(`?artist=${artist}&limit=1`))).toEqual(["http://nas:3001/audio/first"]);
    expect(await playlist("?q=nothing")).toEqual(["#EXTM3U"]);
  });

  test("список не обрезается потолком /tracks", async () => {
    const rows = Array.from({ length: 250 }, (_, i) => ({
      id: `many-${i}`, filename: "x.mp3", ext: "mp3", size_bytes: 1, opus_path: "x", genre: "Many",
    }));
    await db.batchInsert("tracks", rows, 50);
    expect(urls(await playlist("?genre=many"))).toHaveLength(250);
    await db("tracks").where("genre", "Many").del();
  });

  test("за HTTPS-прокси ссылки тоже https", async () => {
    const res = await request("/playlist.m3u?limit=1", { headers: { "X-Forwarded-Proto": "https" } });
    expect(await res.text()).toContain("https://nas:3001/audio/");
  });
});

describe("регистр кириллицы в /tracks", () => {
  test("q и точные фильтры не различают регистр", async () => {
    for (const query of ["q=стинт", "q=ИГР", "artist=Стинт&q=игра", "album=ёлка&q=игра"]) {
      const res = await request(`/tracks?${encodeURI(query)}`);
      const { items } = (await res.json()) as { items: { id: string }[] };
      expect(items.map((t) => t.id)).toContain("first");
    }
  });
});

describe("порт только для чтения", () => {
  test("чтение работает", async () => {
    expect((await request("/tracks/first")).status).toBe(200);
    const audio = await request("/audio/first", { headers: { Range: "bytes=0-3" } });
    expect(audio.status).toBe(206);
    expect(await audio.text()).toBe("opus");
  });

  /**
   * Маршруты берутся из полного приложения, а не из списка в тесте: новый
   * изменяющий маршрут, случайно попавший в readRoutes, уронит этот тест.
   */
  test("ни один изменяющий маршрут не доступен", async () => {
    const safe = (method: string) => method === "GET" || method === "HEAD";
    expect(readOnly.routes.filter((route) => !safe(route.method))).toEqual([]);

    const writes = buildApp(db).routes.filter((route) => !safe(route.method));
    expect(writes.length).toBeGreaterThanOrEqual(4);
    for (const { method, path } of writes) {
      const res = await request(path.replace(":id", "first"), { method });
      expect(res.status).toBe(404);
    }
    expect(await db("tracks").where("id", "first").first()).toBeDefined();
    expect(await Bun.file(join(dir, "first.opus")).exists()).toBe(true);
  });
});
