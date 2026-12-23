// ПЕРВЫМ, до app: схемы строятся в теле app.ts, и TypeBox к этому моменту
// должен быть уже подключён явно. Подробности в src/typebox-setup.ts.
import "./typebox-setup";
import type { Knex } from "knex";
import { buildApp, buildReadOnlyApp, ensureDirs, sweepTmp } from "./app";
import { startPushServer, stopPushServer } from "./push";

const HOST = process.env.MUSICLIB_HOST ?? "127.0.0.1";
const PORT = Number.parseInt(process.env.MUSICLIB_PORT ?? "3000", 10);

/**
 * Второй порт, только для чтения: его можно открыть телефону через VPN, не
 * отдавая наружу загрузку, правку и удаление. Без MUSICLIB_READONLY_PORT
 * выключен.
 */
const READONLY_HOST = process.env.MUSICLIB_READONLY_HOST ?? "127.0.0.1";
const READONLY_PORT = process.env.MUSICLIB_READONLY_PORT;
const READONLY_RETRY_MS = 10_000;

/**
 * Адрес VPN при входе в систему может появиться позже сервера, поэтому неудача
 * здесь не роняет основной сервер, а повторяется.
 */
function listenReadOnly(db: Knex, port: number, complained = false): void {
  try {
    buildReadOnlyApp(db).listen({ hostname: READONLY_HOST, port });
    console.log(`* только чтение: http://${READONLY_HOST}:${port}`);
  } catch (err) {
    if (!complained) {
      const reason = err instanceof Error ? err.message : String(err);
      console.error(
        `* порт только для чтения ${READONLY_HOST}:${port} не открылся, повторяю: ${reason}`,
      );
    }
    setTimeout(() => listenReadOnly(db, port, true), READONLY_RETRY_MS);
  }
}

/**
 * Поднимает сервер.
 *
 * Базу можно передать: прод-сборка (bun build --compile) встраивает миграции
 * в бинарник, потому что файлов миграций рядом с ним нет, и обычный путь
 * «прочитать каталог» там не работает. Без аргумента берётся обычная база из
 * ./db, и всё как раньше.
 */
export async function startServer(dbArg?: Knex): Promise<void> {
  // Импорт динамический: при импорте этого модуля (из точки входа бинарника)
  // создавать соединение с БД не нужно и нельзя — путь к миграциям там
  // невалиден, и провиснет всё подряд.
  const db = dbArg ?? (await import("./db")).db;

  const readOnlyPort = READONLY_PORT ? Number(READONLY_PORT) : null;
  if (readOnlyPort !== null && !(Number.isInteger(readOnlyPort) && readOnlyPort > 0)) {
    throw new Error(`MUSICLIB_READONLY_PORT: «${READONLY_PORT}» — не номер порта`);
  }

  const app = buildApp(db);

  const shutdown = (signal: string) => {
    void (async () => {
      console.log(`* ${signal}: закрываюсь`);
      try {
        app.stop(true);
      } catch {
        // Может не остановиться, если сервер ещё не начал слушать.
      }
      try {
        // Push-канал: мёртвый сокет не нужен следующему запуску — имя должно
        // быть свободно к рестарту юнита.
        stopPushServer();
      } catch {
        // Не было — норм.
      }
      await db.destroy();
      process.exit(0);
    })();
  };

  // Папки и миграции готовятся до listen, чтобы первый же запрос не упал
  // ни на mkdir, ни на отсутствующую таблицу.
  await sweepTmp();
  await ensureDirs();
  const [, applied] = await db.migrate.latest();
  if (applied.length > 0) console.log(`* миграции: ${applied.join(", ")}`);

  startPushServer();
  app.listen({ hostname: HOST, port: PORT });

  console.log(`* Elysia is running at http://${HOST}:${PORT}`);
  if (readOnlyPort !== null) listenReadOnly(db, readOnlyPort);

  // Выход только через db.destroy(): закрытый reply не оставит висящих
  // соединений. SIGTERM отдельно, потому что systemd и docker останавливают
  // сервис именно им, а не SIGINT.
  process.on("SIGINT", () => shutdown("SIGINT"));
  process.on("SIGTERM", () => shutdown("SIGTERM"));
}

if (import.meta.main) {
  await startServer();
}