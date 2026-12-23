import type { SourceProbe } from "./probe";

/**
 * Решает, нужно ли перекодировать исходник, или его лучше сохранить как есть.
 *
 * Каждый проход через lossy-кодек добавляет потери, и вернуть их нельзя.
 * Поэтому сжатый файл перекодируем, только если это заметно экономит место.
 */

/**
 * Во сколько раз битрейт исходника должен превышать битрейт Opus, чтобы второе
 * сжатие окупилось: 1,5 — это экономия хотя бы в треть. Порог выбран на глаз.
 */
export const MIN_GAIN = 1.5;

/**
 * Что умеем хранить и отдавать без перекодирования. Расширение берётся отсюда, а
 * не из имени файла: имя приходит от клиента и с содержимым может не совпадать.
 * Всё остальное (lossless, WMA, сырой AAC, Matroska) идёт в Opus.
 */
const STORABLE: { codec: string; container: string; ext: string; mime: string }[] = [
  { codec: "opus", container: "ogg", ext: "opus", mime: "audio/ogg" },
  { codec: "vorbis", container: "ogg", ext: "ogg", mime: "audio/ogg" },
  { codec: "mp3", container: "mp3", ext: "mp3", mime: "audio/mpeg" },
  { codec: "aac", container: "mp4", ext: "m4a", mime: "audio/mp4" },
];

/** Content-Type файла из audio/ по его расширению. */
export function audioMime(path: string): string {
  return STORABLE.find(({ ext }) => path.endsWith(`.${ext}`))?.mime ?? "audio/ogg";
}

export interface KeepDecision {
  /** Расширение, под которым хранить исходник. */
  ext: string;
  reason: string;
}

/** null — перекодировать в Opus. */
export function pickKeep(probe: SourceProbe, opusBitrate: string): KeepDecision | null {
  // Клип с видеодорожкой весит в разы больше звука, хранить его целиком незачем.
  if (probe.hasVideo) return null;

  const format = STORABLE.find(
    ({ codec, container }) =>
      codec === probe.codec && probe.container.split(",").includes(container),
  );
  if (!format) return null;

  const { ext } = format;
  if (probe.codec === "opus") return { ext, reason: "уже Opus, сохраняем как есть" };

  const { bitrateKbps } = probe;
  if (bitrateKbps === null || bitrateKbps >= Number.parseInt(opusBitrate, 10) * MIN_GAIN) {
    return null;
  }
  return {
    ext,
    reason: `${probe.codec} ${bitrateKbps}k: Opus ${opusBitrate} сэкономит меньше трети, сохраняем как есть`,
  };
}
