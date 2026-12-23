import type { TrackRow } from "./tracks";

/**
 * Плейлист M3U для внешних плееров: подпись берётся из базы, поэтому в списке
 * видны и правки, которых нет в тегах самих файлов.
 *
 * Адреса абсолютные: относительные понимают не все мобильные плееры.
 */
export function buildM3u(rows: TrackRow[], origin: string): string {
  const lines = ["#EXTM3U"];
  for (const row of rows) {
    const title = row.title ?? String(row.filename).replace(/\.[^.]+$/, "");
    const label = row.artist ? `${row.artist} - ${title}` : String(title);
    // -1 по соглашению означает «длительность неизвестна». Перевод строки в
    // теге сломал бы построчный формат.
    lines.push(`#EXTINF:${row.duration_sec ?? -1},${label.replace(/\s+/g, " ").trim()}`);
    lines.push(`${origin}/audio/${row.id}`);
  }
  return `${lines.join("\n")}\n`;
}

/**
 * Адрес, по которому клиент обратился к серверу: он же годится для ссылок. За
 * HTTPS-прокси сам сервер видит http, поэтому схему уточняет заголовок.
 */
export function requestOrigin(request: Request): string {
  const url = new URL(request.url);
  const https = request.headers.get("x-forwarded-proto") === "https";
  return https ? `https://${url.host}` : url.origin;
}
