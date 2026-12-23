import type { Knex } from "knex";

/**
 * Пути файлов — без каталога хранилища: в opus_path и cover_path остаётся
 * только имя, `{id}.{ext}`, а каталог сервер подставляет при чтении.
 *
 * Раньше туда попадал и MUSICLIB_STORAGE. Под mise он абсолютный, поэтому после
 * переноса библиотеки в другую папку или на другую систему все треки отдавали
 * 404, хотя файлы лежали на месте.
 *
 * Обрезаются только пути, которые записал сам сервер: `…/audio/{id}.…` и
 * `…/cover/{id}.…` (разделитель перед именем — «/» и на Windows). Остальные,
 * вписанные руками, остаются полными, и сервер читает их как есть.
 */
const COLUMNS = [
  ["opus_path", "audio"],
  ["cover_path", "cover"],
] as const;

export async function up(knex: Knex): Promise<void> {
  for (const [column, dir] of COLUMNS) {
    await knex.raw(
      `update tracks
       set ${column} = substr(${column}, instr(${column}, '/${dir}/' || id || '.') + ${dir.length + 2})
       where instr(${column}, '/${dir}/' || id || '.') > 0`,
    );
  }
}

/** Прежний каталог не записан нигде, поэтому подставляется текущий. */
export async function down(knex: Knex): Promise<void> {
  const storage = process.env.MUSICLIB_STORAGE ?? "./storage";
  for (const [column, dir] of COLUMNS) {
    await knex.raw(
      `update tracks set ${column} = ? || ${column} where instr(${column}, id || '.') = 1`,
      [`${storage}/${dir}/`],
    );
  }
}
