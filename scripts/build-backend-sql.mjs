// Bundles the store backend's migrations into a few SQL files you can paste into the Supabase SQL editor
// (Dashboard > SQL Editor), in order. Nothing here talks to the network.
//
//   node scripts/build-backend-sql.mjs
//
// Writes supabase/manual-sql/01-*.sql ... NN-*.sql  (each <= ~110 KB so the editor stays responsive).
// The Delite demo migration (20260101000000_init.sql: products, catalog_search, newsletter, models bucket)
// is NOT included - it is already applied on the project.
import { readdirSync, readFileSync, writeFileSync, mkdirSync, rmSync } from 'node:fs';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = join(dirname(fileURLToPath(import.meta.url)), '..');
const migrations = join(root, 'supabase', 'migrations');
const out = join(root, 'supabase', 'manual-sql');
const ALREADY_APPLIED = new Set(['20260101000000_init.sql']);
const LIMIT = 110 * 1024;

const files = readdirSync(migrations)
  .filter((f) => f.endsWith('.sql') && !ALREADY_APPLIED.has(f))
  .sort();

const parts = [];
let cur = { names: [], text: '' };
// A migration that adds an enum value must be committed on its own before anything uses the new value,
// so it always becomes its own part (the Supabase CLI does the same: one transaction per migration file).
const ENUM_ADD = /alter\s+type\s+[\w."]+\s+add\s+value/i;
for (const f of files) {
  const body = readFileSync(join(migrations, f), 'utf8').replace(/\r\n/g, '\n').trimEnd();
  const block = `-- ===== ${f} =====\n${body}\n\n`;
  const alone = ENUM_ADD.test(body);
  if ((alone || cur.text.length + block.length > LIMIT) && cur.names.length) {
    parts.push(cur);
    cur = { names: [], text: '' };
  }
  cur.names.push(f);
  cur.text += block;
  if (alone) {
    parts.push(cur);
    cur = { names: [], text: '' };
  }
}
if (cur.names.length) parts.push(cur);

rmSync(out, { recursive: true, force: true });
mkdirSync(out, { recursive: true });
parts.forEach((p, i) => {
  const n = String(i + 1).padStart(2, '0');
  const header =
    `-- Store backend - SQL part ${i + 1} of ${parts.length}. Run the parts in order, each one once.\n` +
    `-- Contains ${p.names.length} migrations: ${p.names[0].slice(0, 14)} .. ${p.names[p.names.length - 1].slice(0, 14)}\n\n`;
  writeFileSync(join(out, `${n}-part-${i + 1}-of-${parts.length}.sql`), header + p.text);
});
console.log(`${files.length} migrations -> ${parts.length} files in supabase/manual-sql/`);
parts.forEach((p, i) => console.log(`  part ${i + 1}: ${p.names.length} migrations, ${(p.text.length / 1024).toFixed(0)} KB`));
