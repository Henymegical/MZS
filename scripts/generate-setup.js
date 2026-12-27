import { readFileSync, writeFileSync } from 'node:fs';

const directory = new URL('../supabase/', import.meta.url);
const migrations = [3, 4, ...Array.from({ length: 27 }, (_, index) => index + 7)];
const sources = ['schema.sql', ...migrations.map(version => `migrate-v${version}.sql`)];

const sections = sources.map(name => {
  const source = readFileSync(new URL(name, directory), 'utf8').replace(/\r\n/g, '\n');
  // The standalone migrations own their transaction. A clean install uses one
  // transaction and reloads the PostgREST schema once after all changes.
  const sql = source
    .replace(/^(?:BEGIN|COMMIT);[ \t]*$/gim, '')
    .replace(/^NOTIFY pgrst, 'reload schema';[ \t]*$/gim, '')
    .trim();
  return `-- ${name}\n\n${sql}`;
});

const header = `-- МЗС. Установка в чистый проект Supabase, схема до v33 включительно.
-- Выполните весь файл одной командой в SQL Editor.
-- Файл собирается командой node scripts/generate-setup.js.
-- v7 уже включает изменения v5 и v6.
-- Для существующего проекта применяйте только пропущенные миграции по порядку.

BEGIN;

DO $setup$
BEGIN
  IF to_regclass('public.collections') IS NOT NULL
     OR to_regclass('public.restaurant_catalog') IS NOT NULL THEN
    RAISE EXCEPTION 'MZS is already installed. Apply pending migrations instead of setup.sql.';
  END IF;
END
$setup$;`;

const setup = [header, ...sections, "NOTIFY pgrst, 'reload schema';\nCOMMIT;"].join('\n\n') + '\n';
writeFileSync(new URL('setup.sql', directory), setup, 'utf8');
