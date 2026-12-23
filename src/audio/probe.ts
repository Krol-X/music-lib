/**
 * Что за файл перед нами: кодек, контейнер, длительность, битрейт.
 *
 * Спрашиваем ffprobe, а не music-metadata: та не сообщает длительность Ogg, а
 * на части фрагментированных MP4 (так отдают музыку стриминги) бросает
 * исключение. Без длительности не измерить срез, и битрейт приходилось брать
 * наугад.
 */
export interface SourceProbe {
  /** Имя кодека по версии ffprobe: mp3, aac, opus, vorbis, flac, alac... */
  codec: string;
  /** Имя контейнера; у MP4 это список через запятую: "mov,mp4,m4a,...". */
  container: string;
  durationSec: number | null;
  sampleRate: number;
  bitrateKbps: number | null;
  /** Есть настоящая видеодорожка. Обложка в тегах ею не считается. */
  hasVideo: boolean;
}

/**
 * Битрейт потока ниже этого считаем ошибкой заголовка: у фрагментированного MP4
 * на 264 кбит/с ffprobe сообщал для потока 1,5 кбит/с.
 */
const MIN_PLAUSIBLE_BPS = 8000;

interface ProbeJson {
  streams?: {
    codec_type?: string;
    codec_name?: string;
    sample_rate?: string;
    bit_rate?: string;
    disposition?: { attached_pic?: number };
  }[];
  format?: { format_name?: string; duration?: string; bit_rate?: string };
}

function positive(value: string | undefined): number | null {
  const parsed = Number.parseFloat(value ?? "");
  return Number.isFinite(parsed) && parsed > 0 ? parsed : null;
}

/** null — файл не читается или в нём нет звука. Не бросает. */
export async function probeSource(path: string): Promise<SourceProbe | null> {
  try {
    const proc = Bun.spawn(
      ["ffprobe", "-v", "error", "-show_streams", "-show_format", "-of", "json", path],
      { stdout: "pipe", stderr: "ignore" },
    );
    const { streams = [], format = {} } = (await new Response(proc.stdout).json()) as ProbeJson;
    await proc.exited;

    const audio = streams.find((s) => s.codec_type === "audio");
    if (!audio?.codec_name) return null;

    const streamBps = positive(audio.bit_rate);
    // Битрейт контейнера чуть завышен обложкой и тегами, поэтому он запасной.
    const bps =
      streamBps !== null && streamBps >= MIN_PLAUSIBLE_BPS ? streamBps : positive(format.bit_rate);

    return {
      codec: audio.codec_name,
      container: format.format_name ?? "",
      durationSec: positive(format.duration),
      sampleRate: positive(audio.sample_rate) ?? 0,
      bitrateKbps: bps === null ? null : Math.round(bps / 1000),
      hasVideo: streams.some((s) => s.codec_type === "video" && s.disposition?.attached_pic !== 1),
    };
  } catch {
    return null;
  }
}
