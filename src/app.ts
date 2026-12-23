import { mkdir, rename, rm } from "node:fs/promises";
import { readFileSync } from "node:fs";
import { createHash } from "node:crypto";
import { dirname } from "node:path";
/**
 * sharp грузится ЛЕНИВО и с проглатыванием ошибки.
 *
 * sharp — нативный модуль (`.node`), и `bun build --compile` его в бинарник не
 * встраивает: прод-сборка падала бы на старте с «Could not load the sharp
 * module». При обычном запуске из исходников sharp есть в node_modules, при
 * запуске бинарника — может отсутствовать, и тогда сервер поднимается, а
 * превью обложек не делается (coverPreview отдаёт оригинал). Ставить sharp
 * обязательным ради превью 64×64 — неоправданно.
 *
 * Результат кэшируем промисом: первый запрос грузит модуль, остальные берут
 * готовое (в том числе null, если модуля нет — второй раз не пытаемся).
 */
let sharpModule: Promise<typeof import("sharp") | null> | null = null;
function loadSharp(): Promise<typeof import("sharp") | null> {
  if (!sharpModule) {
    sharpModule = import("sharp").catch(() => null);
  }
  return sharpModule;
}
import { Elysia, status, t } from "elysia";
import type { Knex } from "knex";
import { errorResponse } from "./http";
import { analyzeQuality } from "./audio/quality";
import { audioMime } from "./audio/keep";
import { parseRange } from "./audio/range";
import {
  InvalidAudioError,
  checkConversion,
  checkDecoded,
  inspectInput,
  type ConversionCheck,
} from "./audio/validate";
import { readTags, toColumns, type TrackTags } from "./audio/tags";
import { extractCover, coverMime } from "./audio/cover";
import { resolveTags, type MetaSource } from "./audio/filename-tags";
import { buildM3u, requestOrigin } from "./m3u";
import {
  listTracks,
  markTrackPlayed,
  patchToColumns,
  selectForPlaylist,
  trackToJson,
  type PatchBody,
  type TrackRow,
} from "./tracks";
import { broadcastPlayed, broadcastConvert } from "./push";

/**
 * Каталоги вычисляются на вызов: тесты задают MUSICLIB_STORAGE в
 * beforeAll, уже после импорта модуля, и ничего не рвётся.
 */
const storageDir = () => process.env.MUSICLIB_STORAGE ?? "./storage";
/** Что мы отдаём на прослушивание. */
const audioDir = () => `${storageDir()}/audio`;
/** Обложки, извлечённые из тегов. */
const coverDir = () => `${storageDir()}/cover`;
/** Промежуточное: сюда ffmpeg пишет .part, отсюда rename в audio/. */
const tmpDir = () => `${storageDir()}/tmp`;

/**
 * Файл на диске по значению из БД. Там лежит только имя: каталог подставляется
 * при чтении, чтобы библиотеку можно было перенести в другое место. Значение
 * с разделителем — полный путь, вписанный мимо сервера, он берётся как есть.
 */
const storedPath = (dir: string, stored: string) =>
  /[\\/]/.test(stored) ? stored : `${dir}/${stored}`;
const storedAudio = (row: TrackRow) => storedPath(audioDir(), row.opus_path as string);
const storedCover = (row: TrackRow) =>
  row.cover_path ? storedPath(coverDir(), row.cover_path as string) : null;

export async function ensureDirs() {
  for (const dir of [audioDir(), coverDir(), tmpDir()]) {
    await mkdir(dir, { recursive: true });
  }
}

/**
 * tmp/ — единственное место, где могут валяться огрызки. Стираем на старте:
 * если процесс упал посреди конвертации, .part-файлы уже никому не нужны.
 */
export async function sweepTmp() {
  await rm(tmpDir(), { recursive: true, force: true });
  await mkdir(tmpDir(), { recursive: true });
}

/**
 * ID трека = SHA-256 исходного файла. Одинаковый файл всегда даёт одинаковый
 * id, поэтому повторная загрузка бесплатно дедуплицируется, а перекодирование
 * в другой битрейт не ломает ссылку на трек.
 *
 * Хеш считается потоком по temp-файлу, а не по буферу: WebCrypto требует
 * весь файл в памяти, node:crypto — нет.
 */
async function sha256File(file: Bun.BunFile): Promise<string> {
  const hash = createHash("sha256");
  for await (const chunk of file.stream()) hash.update(chunk);
  return hash.digest("hex");
}
function extOf(name: string): string {
  return (name.match(/\.([A-Za-z0-9]+)$/)?.[1] ?? "bin").toLowerCase();
}

/**
 * Конвертирует в Opus через temp-файл в обе стороны: ffmpeg читает исходник с
 * диска и пишет .part прямо на диск, поэтому в памяти не оказывается ни байта
 * аудио. Итоговый файл появляется только через rename, так что оборванный
 * ffmpeg не оставит после себя нечитаемый Opus с финальным именем.
 *
 * Битрейт приходит снаружи: он выбирается по измеренному диапазону исходника,
 * а не зашит намертво. Путь результата передаётся снаружи и обязан вести в tmp/:
 * пока файл не проверен, он не имеет права стоять в audio/ под финальным
 * именем.
 *
 * Возвращает строки stderr как warnings: при -loglevel error там появляется
 * только действительно подозрительное, и проглотить такое в console.log хуже,
 * чем показать клиенту. Финальный судья всё равно checkConversion.
 */
async function convertToOpus(
  sourcePath: string,
  outputPath: string,
  bitrate: string,
  progress: { name: string; durationSec: number | null },
): Promise<string[]> {
  // ffmpeg открывает stdout на append, поэтому старый .part надо убрать,
  // иначе повторная конвертация допишет в конец.
  await rm(outputPath, { force: true });
  try {
    const { warnings } = await runFfmpeg(
      sourcePath,
      [
        "-map_metadata", "0",
        "-c:a", "libopus",
        "-b:a", bitrate,
        "-vbr", "on",
        "-compression_level", "10",
        "-f", "opus",
        "pipe:1",
      ],
      Bun.file(outputPath),
      progress,
    );
    return warnings;
  } catch (err) {
    await rm(outputPath, { force: true });
    throw err;
  }
}

/** Последняя позиция из файла прогресса ffmpeg, в секундах. */
function lastProgressSec(text: string): number | null {
  const last = text.match(/out_time_us=\d+/g)?.pop();
  return last ? Number(last.split("=")[1]) / 1e6 : null;
}

/**
 * Запускает ffmpeg над исходником и рапортует прогресс в push-канал.
 * decodedSec — сколько звука ffmpeg на самом деле обработал.
 */
async function runFfmpeg(
  sourcePath: string,
  outputArgs: string[],
  stdout: Bun.BunFile | "ignore",
  progress: { name: string; durationSec: number | null },
): Promise<{ warnings: string[]; decodedSec: number | null }> {
  // Прогресс наружу: ffmpeg пишет key=value в отдельный файл, сервер
  // опрашивает его таймером и рапортует имя+N% в push-канал. Конвертация —
  // длинная фаза заливки, у виджета иначе только «converting…» без цифры.
  const progressPath = `${tmpDir()}/${crypto.randomUUID()}.progress`;
  const proc = Bun.spawn(
    [
      "ffmpeg",
      "-hide_banner",
      "-loglevel", "error",
      "-progress", progressPath,
      "-i", sourcePath,
      ...outputArgs,
    ],
    { stdout, stderr: "pipe" },
  );

  const duration = progress.durationSec ?? 0;
  let lastPct = -1;
  const report = setInterval(() => {
    if (duration <= 0) return;
    try {
      const sec = lastProgressSec(readFileSync(progressPath, "utf8"));
      if (sec === null) return;
      const pct = Math.min(99, Math.round((sec / duration) * 100));
      if (pct !== lastPct) {
        lastPct = pct;
        broadcastConvert({ name: progress.name, pct });
      }
    } catch {
      // Файла ещё нет / только что снесён — тик пропускается.
    }
  }, 400);

  let err = "";
  let decodedSec: number | null = null;
  try {
    err = await new Response(proc.stderr).text();
    await proc.exited;
    decodedSec = lastProgressSec(await Bun.file(progressPath).text().catch(() => ""));
  } finally {
    clearInterval(report);
    await rm(progressPath, { force: true });
  }

  if (proc.exitCode !== 0) {
    throw new Error(`ffmpeg exited with ${proc.exitCode}: ${err.trim()}`);
  }

  broadcastConvert({ name: progress.name, pct: 100 });

  const text = err.trim();
  return { warnings: text ? text.split("\n").map((l) => `ffmpeg: ${l}`) : [], decodedSec };
}

/**
 * Отдаёт файл трека, понимая заголовок Range.
 *
 * Путь к файлу берётся из БД, а не собирается из id, поэтому подставить
 * ../../etc/passwd через параметр нельзя: id используется только как ключ
 * выборки, и несуществующий просто даёт 404.
 */
async function serveAudio(db: Knex, id: string, request: Request, withBody: boolean): Promise<Response> {
  const track = await db("tracks").where("id", id).first();
  if (!track) return errorResponse(404, "трек не найден");

  const path = storedAudio(track);
  const file = Bun.file(path);
  if (!(await file.exists())) return errorResponse(404, "файл аудио отсутствует на диске");

  const size = file.size;
  const range = parseRange(request.headers.get("range"), size);

  if (range === "unsatisfiable") {
    return new Response(null, {
      status: 416,
      headers: { "Content-Range": `bytes */${size}`, "Accept-Ranges": "bytes" },
    });
  }

  const headers: Record<string, string> = {
    "Content-Type": audioMime(path),
    "Accept-Ranges": "bytes",
    // Не immutable: при смене политики битрейтов тот же id получит другое
    // содержимое, и кэш с иммунитетом отдал бы игроку старый файл.
    "Cache-Control": "private, max-age=3600",
  };

  if (!range) {
    headers["Content-Length"] = String(size);
    return new Response(withBody ? file : null, { status: 200, headers });
  }

  headers["Content-Length"] = String(range.end - range.start + 1);
  headers["Content-Range"] = `bytes ${range.start}-${range.end}/${size}`;
  const slice = file.slice(range.start, range.end + 1);
  return new Response(withBody ? slice : null, { status: 206, headers });
}

/**
 * Отдаёт обложку трека. Range тут не нужен: картинка маленькая, а иммунитетный
 * кэш не включаем по той же причине, что и у аудио — алгоритм извлечения может
 * поменяться, и тот же id получит другие байты.
 *
 * ?w=<пиксели> — resized-превьюида: виджет грузит обложки строками плейлиста
 * (по до 200 штук), и без этой опции каждая тянет полный джепег из тегов.
 * Кэш на диске в tmp: переживает жизнь процессов, чистится перезагрузкой.
 */
async function serveCover(
  db: Knex,
  id: string,
  request: Request,
  withBody: boolean,
): Promise<Response> {
  const track = await db("tracks").where("id", id).first();
  if (!track) return errorResponse(404, "трек не найден");

  const coverPath = storedCover(track);
  if (!coverPath) return errorResponse(404, "у трека нет обложки");

  const file = Bun.file(coverPath);
  if (!(await file.exists())) return errorResponse(404, "файл обложки отсутствует на диске");

  const raw = parseInt(new URL(request.url).searchParams.get("w") ?? "", 10);
  const width = Number.isFinite(raw) && raw >= 16 && raw <= 512 ? raw : null;
  if (width !== null) return coverPreview(coverPath, id, width, withBody);

  return new Response(withBody ? file : null, {
    status: 200,
    headers: {
      "Content-Type": coverMime(extOf(coverPath)),
      "Content-Length": String(file.size),
      "Cache-Control": "private, max-age=3600",
    },
  });
}

/**
 * Resized-превью обложки: виджет рисует строки плейлиста и мелкий
 * now-playing (до 200 штук за один попап) и тащить за каждый полный джепег
 * из тегов расточительно. Кэш на диске в tmp: дёшево, чистится
 * перезагрузкой, а битый/устаревший файл не страшен — превью по id детерминировано.
 */
async function coverPreview(
  coverPath: string,
  id: string,
  width: number,
  withBody: boolean,
): Promise<Response> {
  const source = Bun.file(coverPath);
  if (!(await source.exists())) return errorResponse(404, "файл обложки отсутствует на диске");

  const cachePath = `${tmpDir()}/cover-cache/${width}/${id}.jpg`;
  const cached = Bun.file(cachePath);

  // Оригинал как есть: и когда sharp не загрузился, и когда он не смог
  // отмасштабировать (битый файл/неизвестный формат). Сервер из-за обложки
  // падать не должен ни в одном из двух случаев.
  const original = (): Response => new Response(withBody ? source : null, {
    status: 200,
    headers: {
      "Content-Type": coverMime(extOf(coverPath)),
      "Content-Length": String(source.size),
      "Cache-Control": "private, max-age=3600",
    },
  });

  if (!(await cached.exists())) {
    const sharp = await loadSharp();
    if (!sharp) return original();
    try {
      await mkdir(dirname(cachePath), { recursive: true });
      const resized = await sharp.default(coverPath)
        .resize(width, width, { fit: "inside" })
        .jpeg({ quality: 75 })
        .toBuffer();
      await Bun.write(cachePath, resized);
    } catch {
      return original();
    }
  }

  const preview = Bun.file(cachePath);
  if (!(await preview.exists())) return errorResponse(500, "не собрали превью обложки");

  return new Response(withBody ? preview : null, {
    status: 200,
    headers: {
      "Content-Type": "image/jpeg",
      "Content-Length": String(preview.size),
      "Cache-Control": "private, max-age=3600",
    },
  });
}

/** Ответ загрузки: ровно то, что видит клиент. */
interface UploadResult {
  success: true;
  id: string;
  existed: boolean;
  filename: string;
  audioUrl: string;
  coverUrl: string | null;
  quality: unknown;
  tags: TrackTags;
  metaSource: MetaSource;
  warnings: string[];
}

/**
 * Весь путь файла от multipart до строки в БД.
 *
 * Вынесено из хендлера по двум причинам. Первая: выброс InvalidAudioError
 * ловится в хендлере, то есть в другой функции, — иначе получается выброс,
 * пойманный тут же, в паре строк ниже. Вторая и важнее: пока файл не прошёл
 * проверки, он лежит только в tmp/. Поэтому отказ не может удалить оригинал
 * или opus уже существующего трека, а при повторной загрузке того же файла
 * ничего лишнего не потеряется.
 */
async function runUploadPipeline(db: Knex, file: File): Promise<UploadResult> {
  await ensureDirs();
  const ext = extOf(file.name);
  const uploadPath = `${tmpDir()}/${crypto.randomUUID()}.upload`;
  const partPath = `${tmpDir()}/${crypto.randomUUID()}.opus.part`;

  try {
    // Сначала на диск, дальше весь пайплайн читает файл, а не память.
    await Bun.write(uploadPath, file);

    const uploaded = Bun.file(uploadPath);
    // BunFile.size ленивый: после rename пути уже нет и он вернул бы 0.
    const sizeBytes = uploaded.size;
    const id = await sha256File(uploaded);

    // Дедупликация по SHA-256: если трек с таким хешем уже есть в базе,
    // не перекодируем и не перезаписываем файлы заново.
    const existing = await db("tracks").where("id", id).first();
    if (existing) {
      return {
        success: true,
        id,
        existed: true,
        filename: String(existing.filename),
        audioUrl: `/audio/${id}`,
        coverUrl: existing.cover_path ? `/cover/${id}` : null,
        quality: {
          sourceBitrateKbps: existing.bitrate_kbps,
          vbr: existing.vbr === null ? null : Boolean(existing.vbr),
          vbrMethod: existing.vbr_method,
          encoder: existing.encoder,
          durationSec: existing.duration_sec,
          cutoffHz: existing.cutoff_hz,
          opusBitrate: existing.opus_bitrate,
          reason: "файл уже был загружен ранее (дедупликация по SHA-256)",
        },
        tags: {
          title: (existing.title as string) ?? null,
          artist: (existing.artist as string) ?? null,
          album: (existing.album as string) ?? null,
          genre: (existing.genre as string) ?? null,
          year: (existing.year as number) ?? null,
          trackNo: (existing.track_no as number) ?? null,
          trackTotal: (existing.track_total as number) ?? null,
          discNo: (existing.disc_no as number) ?? null,
          discTotal: (existing.disc_total as number) ?? null,
        },
        metaSource: (existing.meta_source as MetaSource) ?? "none",
        warnings: [],
      };
    }

    // Дешёвая проверка до всей работы: если файл не декодируется как аудио,
    // незачем ни спектр смотреть, ни гонять кодировщик.
    const input = await inspectInput(uploadPath);
    if (input.durationSec === null) {
      throw new InvalidAudioError("файл не читается как аудио");
    }

    // Теги и обложка читаются параллельно: это два независимых прохода
    // parseFile, но зато ни один не блокирует другой.
    const [fileTags, cover] = await Promise.all([
      readTags(uploadPath),
      extractCover(uploadPath),
    ]);
    const { tags, source: metaSource } = resolveTags(fileTags, file.name);

    // Разбор исходника идёт до конвертации: результат решает, какой битрейт
    // вообще имеет смысл. analyzeQuality не бросает исключений — при неудаче
    // просто вернётся 160k.
    const quality = await analyzeQuality(uploadPath);
    const { keep } = quality;
    // null в opus_bitrate означает, что исходник сохранён без перекодирования.
    const opusBitrate = keep ? null : quality.opusBitrate;
    const reason = keep ? keep.reason : quality.reason;
    // Ключ для push-сообщений: до вставки в БД у трека есть только имя.
    const progress = { name: file.name, durationSec: input.durationSec };

    // Сверяем, сколько звука в файле на самом деле. Обрезанный MP3 даёт код 0 и
    // валидный Opus, поэтому единственный способ это заметить — сравнить
    // длительности. Если исходник остаётся как есть, сверять его не с чем,
    // поэтому он один раз декодируется вхолостую.
    let ffmpegWarnings: string[];
    let conversion: ConversionCheck;
    if (keep) {
      const args = ["-map", "0:a:0", "-f", "null", "-"];
      const { warnings, decodedSec } = await runFfmpeg(uploadPath, args, "ignore", progress);
      ffmpegWarnings = warnings;
      conversion = checkDecoded(input, decodedSec);
    } else {
      ffmpegWarnings = await convertToOpus(uploadPath, partPath, quality.opusBitrate, progress);
      conversion = await checkConversion(uploadPath, partPath, input);
    }

    // Всё проверено — только теперь трогаем постоянное хранилище. Файл всегда
    // один: либо Opus, либо сам исходник. Параметры источника
    // (битрейт/обрез/длительность) analyzeQuality уже насчитал.
    const audioName = `${id}.${keep ? keep.ext : "opus"}`;
    await rename(keep ? uploadPath : partPath, `${audioDir()}/${audioName}`);
    // Оставшиеся черновики убирает finally, как и при любом отказе.

    // Обложка не обязательна: её битость или отсутствие — не повод отказывать
    // треку, звук уже проверен и лежит на месте.
    let coverName: string | null = null;
    if (cover) {
      await mkdir(coverDir(), { recursive: true });
      coverName = `${id}.${cover.ext}`;
      await Bun.write(`${coverDir()}/${coverName}`, cover.data);
    }

    // Повторная загрузка того же файла не должна падать: onConflict игнорирует
    // дубль по первичному ключу, а нам важно лишь, что он был.
    const [insertedId] = await db("tracks")
      .insert({
        id,
        filename: file.name,
        ext,
        size_bytes: sizeBytes,
        // Имя колонки историческое: здесь может лежать и сохранённый исходник.
        // Пишется только имя файла, без каталога: см. storedPath.
        opus_path: audioName,
        cover_path: coverName,
        bitrate_kbps: quality.bitrateKbps,
        vbr: quality.vbr,
        vbr_method: quality.vbrMethod,
        encoder: quality.encoder,
        duration_sec: quality.durationSec === null ? null : Math.round(quality.durationSec),
        cutoff_hz: quality.cutoffHz,
        opus_bitrate: opusBitrate,
        // Теги раскладываются в ту же вставку, а не отдельным запросом:
        // трек без тегов — это тот же трек, просто с пустыми полями.
        ...toColumns(tags),
        // Отметка о происхождении: догадки из имени файла не должны
        // выглядеть в базе так же, как прочитанные теги.
        meta_source: metaSource,
      })
      .onConflict("id")
      .ignore()
      .returning("id");

    return {
      success: true,
      id,
      existed: insertedId === undefined,
      filename: file.name,
      audioUrl: `/audio/${id}`,
      coverUrl: coverName ? `/cover/${id}` : null,
      quality: {
        sourceBitrateKbps: quality.bitrateKbps,
        vbr: quality.vbr,
        vbrMethod: quality.vbrMethod,
        encoder: quality.encoder,
        durationSec: quality.durationSec,
        cutoffHz: quality.cutoffHz,
        opusBitrate,
        reason,
      },
      tags,
      metaSource,
      // Звук декодируется целиком, но сам файл короче, чем обещает его
      // Xing/Info. Не повод отказывать, зато клиенту полезно знать.
      warnings: [
        ...ffmpegWarnings,
        ...(conversion.truncatedBySize
          ? [
              `файл короче заявленного: ${conversion.actualBytes} байт вместо ${conversion.declaredBytes}`,
            ]
          : []),
      ],
    };
  } finally {
    // Успех: rename уже унёс нужный файл, второй черновик больше не нужен.
    // После отказа здесь остаются оба — убираем.
    await rm(uploadPath, { force: true });
    await rm(partPath, { force: true });
  }
}

/**
 * Тело PATCH. Поля необязательны: правится только то, что пришло.
 * Очистка поля — пустой строкой: отдельный null в API не заводим, схема
 * остаётся без Union (exact-mirror в этой версии Elysia ругается на него
 * при каждом запросе). Числа — числа, строки — строки.
 */
const patchSchema = t.Object({
  title: t.Optional(t.String()),
  artist: t.Optional(t.String()),
  album: t.Optional(t.String()),
  genre: t.Optional(t.String()),
  year: t.Optional(t.Integer()),
  trackNo: t.Optional(t.Integer()),
  trackTotal: t.Optional(t.Integer()),
  discNo: t.Optional(t.Integer()),
  discTotal: t.Optional(t.Integer()),
});

/**
 * Elysia приходит сюда с thrown-ошибками и уже выставила статус: 404 для
 * NotFound, 400 для ParseError, 422 для ValidationError, 500 для остального.
 * Статус не переопределяем, иначе потеряем различие клиентских и серверных
 * ошибок. Клиент ждёт {"error": "..."} от любого провала, а не HTML страницу
 * или пустой ответ.
 */
function errorBody({ error }: { error: unknown }) {
  return { error: error instanceof Error ? error.message : String(error) };
}

async function servePlaylist(
  db: Knex,
  query: Record<string, string | undefined>,
  request: Request,
  withBody: boolean,
): Promise<Response> {
  const body = buildM3u(await selectForPlaylist(db, query), requestOrigin(request));
  return new Response(withBody ? body : null, {
    headers: { "Content-Type": "audio/x-mpegurl; charset=utf-8", "Cache-Control": "no-cache" },
  });
}

/**
 * Всё, что нужно для воспроизведения. Ни один маршрут здесь не меняет ни базу,
 * ни файлы треков: этот набор целиком доступен и на порту только для чтения.
 */
function readRoutes(db: Knex) {
  return new Elysia()
    .get("/", () => status("OK"))
    .get(
      "/tracks",
      ({ query }) =>
        listTracks(db, {
          q: query.q ?? null,
          artist: query.artist ?? null,
          album: query.album ?? null,
          genre: query.genre ?? null,
          sort: query.sort ?? null,
          order: query.order ?? null,
          limit: query.limit ?? null,
          offset: query.offset ?? null,
        }),
    )
    .get("/tracks/:id", async ({ params }) => {
      const row = await db("tracks").where("id", params.id).first();
      if (!row) return errorResponse(404, "трек не найден");
      return trackToJson(row);
    })
    .get("/playlist.m3u", ({ query, request }) => servePlaylist(db, query, request, true))
    .head("/playlist.m3u", ({ query, request }) => servePlaylist(db, query, request, false))
    .get("/audio/:id", ({ params, request }) => serveAudio(db, params.id, request, true))
    .head("/audio/:id", ({ params, request }) => serveAudio(db, params.id, request, false))
    .get("/cover/:id", ({ params, request }) => serveCover(db, params.id, request, true))
    .head("/cover/:id", ({ params, request }) => serveCover(db, params.id, request, false));
}

/** Приложение для порта только для чтения (MUSICLIB_READONLY_PORT). */
export function buildReadOnlyApp(db: Knex) {
  return new Elysia().error("global", errorBody).use(readRoutes(db));
}

/**
 * Сборка приложения отдельно от прослушивания порта.
 *
 * db приходит параметром, а не импортом-синглтоном: так тесты могут
 * подставить временную базу и гонять хендлеры через app.handle(),
 * не трогая и даже не создавая storage/боевую БД.
 */
export function buildApp(db: Knex) {
  return new Elysia()
    .error("global", errorBody)
    .use(readRoutes(db))
    .post(
      "/tracks/:id/play",
      // Тело целиком необязательное: curl без -d тоже имеет право на штамп.
      // Elysia без Optional() отвечает 422 на пустое тело.
      { body: t.Optional(t.Object({ duration: t.Optional(t.Number()) })) },
      async ({ params, body }) => {
        const duration = typeof body?.duration === "number" ? body.duration : null;
        const updated = await markTrackPlayed(db, params.id, duration);
        if (!updated) return errorResponse(404, "трек не найден");
        broadcastPlayed({
          trackId: params.id,
          lastPlayed: String(updated.lastPlayed),
          playCount: Number(updated.playCount),
        });
        return updated;
      },
    )
    .patch(
      "/tracks/:id",
      { body: patchSchema },
      async ({ params, body }) => {
        const row = await db("tracks").where("id", params.id).first();
        if (!row) return errorResponse(404, "трек не найден");

        let columns: Record<string, string | number | null>;
        try {
          columns = patchToColumns(body as PatchBody);
        } catch (err) {
          const message = err instanceof RangeError ? "год вне диапазона 1000–3000" : String(err);
          return errorResponse(400, message);
        }
        if (Object.keys(columns).length === 0) return trackToJson(row);

        await db("tracks").where("id", params.id).update({ ...columns, meta_source: "edited" });
        const updated = await db("tracks").where("id", params.id).first();
        return trackToJson(updated!);
      },
    )
    .delete("/tracks/:id", async ({ params }) => {
      const row = await db("tracks").where("id", params.id).first();
      if (!row) return errorResponse(404, "трек не найден");

      // Сначала строка: после ответа клиенту трек не должен числиться в
      // библиотеке ни одним запросом, а с файлами, если что-то оборвалось
      // посреди rm, разберётся сканер storage/ (осиротевшие файлы — его
      // основная работа). В обратном порядке отказ unlink оставил бы трек,
      // указывающий в никуда.
      await db("tracks").where("id", params.id).del();

      const paths = [storedAudio(row), storedCover(row)].filter((p) => p !== null);
      await Promise.all(paths.map((p) => rm(p, { force: true })));

      // Чистим кэш превью обложки под этот id, если был
      try {
        const coverCacheBase = `${tmpDir()}/cover-cache`;
        for (const w of [64, 128, 256, 512]) {
          await rm(`${coverCacheBase}/${w}/${params.id}.jpg`, { force: true });
        }
      } catch {
        // Игнорируем
      }

      return { success: true, id: params.id };
    })
    .post(
      "/audio/upload",
      {
        body: t.Object({
          file: t.File({ format: "audio/*" }),
        }),
      },
      async ({ body: { file } }) => {
        try {
          return await runUploadPipeline(db, file);
        } catch (err) {
          // Мусор на входе — это вина клиента, а не сервера: 400 с внятным
          // текстом полезнее, чем 500 с простыней от ffmpeg.
          if (err instanceof InvalidAudioError) {
            return errorResponse(400, err.message);
          }
          throw err;
        }
      },
    );
}
