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

// Signs up a throwaway account with the email and password YOU type, checks
// what a new player sees, sends the reset-password code email, then deletes the account.
async function smoke() {
  const { createClient } = await import('@supabase/supabase-js');
  const keys = JSON.parse(
    spawnSync('npx', ['supabase', 'projects', 'api-keys', remote, '-o', 'json'], {
      encoding: 'utf8', shell: process.platform === 'win32',
    }).stdout.replace(/^[^[]*/, ''),
  );
  const publishable = keys.find((k) => k.type === 'publishable')?.api_key;
  if (!publishable) throw new Error('No publishable key on the prod project');

  const rl = createInterface({ input: process.stdin, output: process.stdout });
  const email = (await rl.question('Test email (a real inbox, to get the code): ')).trim();
  const password = await rl.question('Test password (8+ letters and digits, typed by you): ');
  rl.close();

  const { default: ws } = await import('ws'); // Node 20 has no WebSocket
  const db = createClient(`https://${PROD_REF}.supabase.co`, publishable, {
    auth: { persistSession: false }, realtime: { transport: ws },
  });
  let failures = 0;
  const check = (ok, label, extra = '') => {
    if (!ok) failures++;
    console.log(`${ok ? 'PASS' : 'FAIL'}  ${label}${extra ? '  -> ' + extra : ''}`);
  };

  const signUp = await db.auth.signUp({
    email, password,
    options: { data: {
      first_name: 'Prod', last_name: 'Check', country_code: '+20',
      phone: '19' + String(Date.now()).slice(-8), birth_date: '1995-01-01', terms_accepted: true,
    } },
  });
  check(!signUp.error && !!signUp.data.session, 'sign up logs in at once (no email confirmation)', signUp.error?.message);
  if (!signUp.data.session) process.exit(1);

  const profile = await db.from('profiles').select('first_name').eq('id', signUp.data.user.id).single();
  check(profile.data?.first_name === 'Prod', 'the profile is created', profile.error?.message);
  const settings = await db.from('app_settings').select('key');
  check((settings.data?.length ?? 0) > 0, 'game settings are readable', settings.error?.message ?? `${settings.data?.length} keys`);
  const packages = await db.from('packages').select('android_product_id').eq('is_active', true);
  check(!packages.error, 'store packages are readable', packages.error?.message ?? `${packages.data.length} active`);
  const sections = await db.from('sections').select('code');
  check(!sections.error, 'the catalog is readable (empty until the client sheet publishes)',
    sections.error?.message ?? `${sections.data.length} sections`);
  const plays = await db.rpc('remaining_plays');
  check(!plays.error, 'free games / balance', plays.error?.message ?? JSON.stringify(plays.data));

  const reset = await db.auth.resetPasswordForEmail(email);
  check(!reset.error, 'the reset-password code email is sent (check the inbox and the template)', reset.error?.message);

  const del = await db.functions.invoke('delete-account', { method: 'POST' });
  check(!del.error, 'the account deletes itself (delete-account function)', del.error?.message);

  console.log(failures ? `\n${failures} FAILED` : '\nALL PASSED');
  process.exit(failures ? 1 : 0);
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

  case 'smoke':
    await smoke();
    break;

  default:
    console.log('Usage: npm run prod -- <check|push|functions|secret|smoke>');
    process.exit(1);
}
