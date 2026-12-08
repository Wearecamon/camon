// Carica i file SQL del progetto in un Postgres locale (PGlite) per i test.
import { PGlite } from '@electric-sql/pglite';
import { pgcrypto } from '@electric-sql/pglite/contrib/pgcrypto';
import fs from 'fs';
import path from 'path';
import { fileURLToPath } from 'url';
const S = path.join(path.dirname(fileURLToPath(import.meta.url)), '..') + path.sep;
export async function db(files) {
  const pg = new PGlite({ extensions: { pgcrypto } });
  for (const f of files) {
    try { await pg.exec(fs.readFileSync(S + f, 'utf8')); console.log('OK  ', f); }
    catch (e) { console.log('ERR ', f, '→', e.message); }
  }
  return pg;
}
