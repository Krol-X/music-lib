import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import { mkdtemp, readdir, rename, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { buildApp } from "./app";
import { createDb } from "./db/index.js";
import { down, up } from "./db/migrations/20260101000700_portable_track_paths";

let root: string;
const previousStorage = process.env.MUSICLIB_STORAGE;

beforeAll(async () => {
  root = await mkdtemp(join(tmpdir(), "musiclib-paths-test-"));
});

afterAll(async () => {
  if (previousStorage === undefined) delete process.env.MUSICLIB_STORAGE;
  else process.env.MUSICLIB_STORAGE = previousStorage;
  await rm(root, { recursive: true, force: true });
});

describe("миграция путей", () => {
  test("каталог отрезается, вписанные руками пути не трогаются", async () => {
    const db = await createDb({ connection: { filename: join(root, "migration.sqlite") } });
    await db.migrate.latest();
    const rows: [id: string, audio: string, cover: string | null][] = [
      ["aa", "C:\\Users\\Крол\\music-lib/storage/audio/aa.mp3", null],
      ["bb", "/home/krol/audio/lib/storage/audio/bb.opus", "/home/krol/audio/lib/storage/cover/bb.jpg"],
      ["cc", "./storage/audio/cc.m4a", "./storage/cover/cc.png"],
      ["dd", "/mnt/music/Своё имя.mp3", "/mnt/music/folder.jpg"],
    ];
    for (const [id, opus_path, cover_path] of rows) {
      await db("tracks").insert({ id, filename: "x", ext: "mp3", size_bytes: 1, opus_path, cover_path });
    }
    const read = async () =>
      (await db("tracks").orderBy("id")).map((r) => [r.id, r.opus_path, r.cover_path]);
    const portable = [
      ["aa", "aa.mp3", null],
      ["bb", "bb.opus", "bb.jpg"],
      ["cc", "cc.m4a", "cc.png"],
      rows[3],
    ];

    await up(db);
    expect(await read()).toEqual(portable);
    await up(db);
    expect(await read()).toEqual(portable);

    process.env.MUSICLIB_STORAGE = "/srv/music";
    await down(db);
    expect(await read()).toEqual([
      ["aa", "/srv/music/audio/aa.mp3", null],
      ["bb", "/srv/music/audio/bb.opus", "/srv/music/cover/bb.jpg"],
      ["cc", "/srv/music/audio/cc.m4a", "/srv/music/cover/cc.png"],
      rows[3],
    ]);
    await db.destroy();
  });
});

test("библиотека переезжает в другую папку вместе с базой", async () => {
  const source = join(root, "source.mp3");
  const ffmpeg = Bun.spawn([
    "ffmpeg", "-loglevel", "error", "-nostdin",
    "-f", "lavfi", "-i", "sine=duration=3",
    "-f", "lavfi", "-i", "color=red:size=64x64:rate=1:duration=1",
    "-map", "0:a", "-map", "1:v", "-c:v", "mjpeg",
    "-disposition:v", "attached_pic", "-c:a", "libmp3lame", "-b:a", "128k", source,
  ]);
  expect(await ffmpeg.exited).toBe(0);

  const before = join(root, "before");
  process.env.MUSICLIB_STORAGE = before;
  let db = await createDb({ connection: { filename: join(before, "music.sqlite") } });
  await db.migrate.latest();
  const form = new FormData();
  form.append("file", new File([await Bun.file(source).arrayBuffer()], "song.mp3", { type: "audio/mpeg" }));
  const uploaded = await buildApp(db).handle(
    new Request("http://localhost/audio/upload", { method: "POST", body: form }),
  );
  expect(uploaded.status).toBe(200);
  const { id } = (await uploaded.json()) as { id: string };
  await db.destroy();

  const after = join(root, "after");
  await rename(before, after);
  process.env.MUSICLIB_STORAGE = after;
  db = await createDb({ connection: { filename: join(after, "music.sqlite") } });
  const app = buildApp(db);

  for (const path of [`/audio/${id}`, `/cover/${id}`, `/cover/${id}?w=32`]) {
    const res = await app.handle(new Request(`http://localhost${path}`));
    expect(res.status).toBe(200);
    expect((await res.arrayBuffer()).byteLength).toBeGreaterThan(0);
  }

  const removed = await app.handle(new Request(`http://localhost/tracks/${id}`, { method: "DELETE" }));
  expect(removed.status).toBe(200);
  expect(await readdir(join(after, "audio"))).toEqual([]);
  expect(await readdir(join(after, "cover"))).toEqual([]);
  await db.destroy();
});
