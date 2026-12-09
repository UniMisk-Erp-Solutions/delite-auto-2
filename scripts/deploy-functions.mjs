// Deploys the store backend's Edge Functions (supabase/functions/*) to the Supabase project in .env, and
// optionally sets their secrets. Needs a Supabase personal access token (NOT the project's secret key -
// that key cannot deploy code):
//
//   1. https://supabase.com/dashboard/account/tokens  ->  Generate new token
//   2. add this line to the repo-root .env (git-ignored):   SUPABASE_ACCESS_TOKEN=sbp_xxxxxxxx
//   3. npm run backend:functions                     (all functions)
//      npm run backend:functions -- catalog-products (just one)
//   4. optional secrets: copy supabase/functions/.env.example to supabase/functions/.env, fill it in, then
//      npm run backend:secrets
//
// The per-function verify_jwt switches come from supabase/config.toml.
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { root } from './_env.mjs';

const mode = process.argv[2] === 'secrets' ? 'secrets' : 'functions';
const extra = process.argv.slice(mode === 'secrets' ? 3 : 2);

// read the repo-root .env without requiring the service key
const envFile = path.join(root, '.env');
if (fs.existsSync(envFile)) {
  for (const line of fs.readFileSync(envFile, 'utf8').split(/\r?\n/)) {
    const m = line.match(/^\s*([A-Z0-9_]+)\s*=\s*(.*?)\s*$/i);
    if (m && process.env[m[1]] === undefined) process.env[m[1]] = m[2].replace(/^(['"])(.*)\1$/, '$2');
  }
}
const token = process.env.SUPABASE_ACCESS_TOKEN;
const url = (process.env.SUPABASE_URL || '').trim();
const ref = (url.match(/^https:\/\/([a-z0-9]+)\.supabase\.co/i) || [])[1] || process.env.SUPABASE_PROJECT_REF;
if (!token || !/^sbp_/.test(token)) {
  console.error('SUPABASE_ACCESS_TOKEN (a personal access token that starts with sbp_) is missing from .env.\nSee the comment at the top of scripts/deploy-functions.mjs.');
  process.exit(1);
}
if (!ref) {
  console.error('Could not work out the project ref: set SUPABASE_URL (https://<ref>.supabase.co) in .env.');
  process.exit(1);
}

const run = (args) => {
  const r = spawnSync('npx', ['--yes', 'supabase', ...args], { cwd: root, stdio: 'inherit', shell: true, env: { ...process.env, SUPABASE_ACCESS_TOKEN: token } });
  return r.status ?? 1;
};
const major = Number((spawnSync('npx', ['--yes', 'supabase', '--version'], { cwd: root, shell: true, encoding: 'utf8' }).stdout || '').trim().split('.')[0]) || 2;
const target = major >= 3 ? [`--remote=${ref}`] : ['--project-ref', ref];

if (mode === 'secrets') {
  const file = path.join(root, 'supabase', 'functions', '.env');
  if (!fs.existsSync(file)) {
    console.error('supabase/functions/.env not found. Copy supabase/functions/.env.example to it and fill in what you have.');
    process.exit(1);
  }
  process.exit(run(['secrets', 'set', '--env-file', file, ...extra, ...target]));
}
process.exit(run(['functions', 'deploy', ...extra, '--use-api', ...target]));
