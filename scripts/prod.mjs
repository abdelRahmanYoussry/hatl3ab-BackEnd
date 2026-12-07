// Production steps for hatl3ab-prod (the client's organization).
// The repo stays linked to hatl3ab-dev; every command here passes the prod ref
// explicitly, never uses --include-seed, and asks before it changes anything.
//
//   npm run prod -- check       list the migrations prod does not have yet (changes nothing)
//   npm run prod -- push        apply those migrations
//   npm run prod -- functions   deploy the edge functions in PROD_FUNCTIONS
//   npm run prod -- secret      new content-publish secret, saved to supabase/.env.prod (git-ignored)
import { spawnSync } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { existsSync, writeFileSync } from 'node:fs';
import { createInterface } from 'node:readline/promises';

const PROD_REF = 'orasqbkqmkcsabumtjqm'; // hatl3ab-prod, eu-central-1 (Frankfurt)
// Purchases (verify-purchase, store-notifications) wait for the store accounts and their secrets.
const PROD_FUNCTIONS = ['delete-account', 'content-publish'];
const SECRET_FILE = 'supabase/.env.prod';

function supabase(...args) {
  console.log(`\n> supabase ${args.join(' ')}\n`);
  const run = spawnSync('npx', ['supabase', ...args], { stdio: 'inherit', shell: process.platform === 'win32' });
  if (run.status !== 0) process.exit(run.status ?? 1);
}

async function confirm(what) {
  const rl = createInterface({ input: process.stdin, output: process.stdout });
  const answer = await rl.question(`\n${what} on PRODUCTION (${PROD_REF}).\nType "prod" to go on: `);
  rl.close();
  if (answer.trim() !== 'prod') {
    console.log('Stopped. Nothing changed.');
    process.exit(1);
  }
}

const remote = `--remote=${PROD_REF}`;
const step = process.argv[2];

switch (step) {
  case 'check':
    supabase('db', 'push', remote, '--dry-run');
    break;

  case 'push':
    supabase('db', 'push', remote, '--dry-run');
    await confirm('Apply the migrations above (no seed)');
    supabase('db', 'push', remote);
    break;

  case 'functions':
    await confirm(`Deploy ${PROD_FUNCTIONS.join(', ')}`);
    for (const fn of PROD_FUNCTIONS) supabase('functions', 'deploy', fn, remote);
    break;

  case 'secret': {
    if (existsSync(SECRET_FILE)) {
      console.log(`${SECRET_FILE} already exists. Delete it first to make a new secret (the sheet must then get the new one).`);
      process.exit(1);
    }
    await confirm('Set a new CONTENT_PUBLISH_SECRET');
    writeFileSync(SECRET_FILE, `CONTENT_PUBLISH_SECRET=${randomBytes(32).toString('hex')}\n`);
    supabase('secrets', 'set', remote, '--env-file', SECRET_FILE);
    console.log(`\nSaved in ${SECRET_FILE}. Put it in the client's sheet ("إعدادات الاتصال"); never in chat or the repo.`);
    break;
  }

  default:
    console.log('Usage: npm run prod -- <check|push|functions|secret>');
    process.exit(1);
}
