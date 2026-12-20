// End-to-end Realtime test of online play (Migrations 0016, 0018, 0023, 0024) on the LOCAL stack.
//
// Four players and one outsider, each with their own client and their own
// subscription to the private `room:<code>` channel, join a room and play: the
// owner sets up, opens cells, reveals, judges, leaves and comes back, plays again
// and takes the game offline. Every step checks that each player hears the server's `room_changed`
// event and that get_room_game shows each player only what they may see.
// Prints PASS/FAIL per check.
//
//   npm run rt:test        (needs `npm run db:start` first)
import { createClient } from '@supabase/supabase-js';
import ws from 'ws';
import { execSync } from 'node:child_process';

const status = JSON.parse(execSync('npx supabase status -o json', { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] })
  .replace(/^[^{]*/, ''));
const url = status.API_URL;
const publishable = status.PUBLISHABLE_KEY;
const secret = status.SECRET_KEY;
const opts = { auth: { persistSession: false, autoRefreshToken: false }, realtime: { transport: ws } };
const admin = createClient(url, secret, opts);

let failures = 0;
const check = (ok, label, extra = '') => {
  if (!ok) failures++;
  console.log(`${ok ? 'PASS' : 'FAIL'}  ${label}${extra ? '  -> ' + extra : ''}`);
};
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// ---- players ---------------------------------------------------------------
const stamp = Date.now();
async function makePlayer(n) {
  const email = `rt${n}-${stamp}@test.local`;
  const password = 'Pw-' + stamp + '-' + n;
  const { data, error } = await admin.auth.admin.createUser({
    email, password, email_confirm: true,
    user_metadata: {
      first_name: 'RT' + n, last_name: 'Player', country_code: '+20',
      phone: '10' + String(stamp).slice(-7) + n, birth_date: '1990-01-01', terms_accepted: true,
    },
  });
  if (error) throw new Error(`createUser ${n}: ${error.message}`);
  const client = createClient(url, publishable, opts);
  const s = await client.auth.signInWithPassword({ email, password });
  if (s.error) throw new Error(`signIn ${n}: ${s.error.message}`);
  client.realtime.setAuth(s.data.session.access_token);
  return { n, id: data.user.id, client, events: [], channel: null };
}

async function subscribe(p, code) {
  p.channel = p.client.channel(`room:${code}`, { config: { private: true } });
  p.channel.on('broadcast', { event: 'room_changed' }, (msg) =>
    p.events.push({ event: msg.payload?.event, at: Date.now() }));
  return new Promise((resolve) => {
    const t = setTimeout(() => resolve('TIMEOUT'), 8000);
    p.channel.subscribe((status) => {
      if (status === 'SUBSCRIBED' || status === 'CHANNEL_ERROR' || status === 'TIMED_OUT') {
        clearTimeout(t);
        // The app refetches the state on SUBSCRIBED, so a broadcast racing the
        // join is harmless there; the test waits a moment instead.
        setTimeout(() => resolve(status), status === 'SUBSCRIBED' ? 300 : 0);
      }
    });
  });
}

async function rpc(p, fn, args) {
  const { data, error } = await p.client.rpc(fn, args);
  if (error) throw Object.assign(new Error(`${fn}: ${error.message}`), { code: error.message });
  return data;
}
async function rpcError(p, fn, args) {
  const { error } = await p.client.rpc(fn, args);
  return error ? error.message : null;
}

// Runs an action and waits until every listener got `event`; returns the latency per player.
async function expectEvent(listeners, event, action, label) {
  const before = listeners.map((p) => p.events.length);
  const t0 = Date.now();
  await action();
  const deadline = Date.now() + 5000;
  const got = () => listeners.map((p, i) => p.events.slice(before[i]).find((e) => e.event === event));
  while (Date.now() < deadline && got().some((e) => !e)) await sleep(50);
  const hits = got();
  const lat = hits.map((e, i) => `p${listeners[i].n}:${e ? e.at - t0 + 'ms' : 'missed'}`).join(' ');
  check(hits.every(Boolean), `${label}: everyone gets "${event}"`, lat);
}

// ---- run -------------------------------------------------------------------
const [p1, p2, p3, p4, p5] = await Promise.all([1, 2, 3, 4, 5].map(makePlayer));
const players = [p1, p2, p3, p4];

const { data: cats, error: catErr } = await admin.from('categories').select('id')
  .eq('mode', 'standard').eq('is_active', true).order('sort').limit(6);
if (catErr) throw new Error('categories: ' + catErr.message);

const room = await rpc(p1, 'create_room', { p_category_ids: cats.map((c) => c.id), p_name: 'Realtime night' });
const R = { p_room_id: room.id };
console.log(`room ${room.code}`);
check((await subscribe(p1, room.code)) === 'SUBSCRIBED', 'owner subscribes to the room channel');

for (const [p, team] of [[p3, 'team2'], [p2, 'team1'], [p4, 'team2']]) {
  await expectEvent([p1], 'joined', () => rpc(p, 'join_room', { p_code: room.code }), `p${p.n} joins`);
  check((await subscribe(p, room.code)) === 'SUBSCRIBED', `p${p.n} subscribes after joining`);
  await expectEvent([p1, p], 'members', () => rpc(p, 'pick_team', { ...R, p_team: team }), `p${p.n} takes a seat`);
}
const outsider = await subscribe(p5, room.code);
check(outsider !== 'SUBSCRIBED', 'an outsider cannot subscribe to the room', outsider);

// ---- lobby -------------------------------------------------------------------
await expectEvent(players, 'setup', () => rpc(p1, 'update_room', {
  ...R, p_team1_name: 'Lions', p_team2_name: 'Eagles',
  p_team1_helpers: ['callFriend', 'ambush', 'twoAnswers'],
  p_team2_helpers: ['benchPlayer', 'bounceBack', 'callFriend'],
}), 'the owner names the teams');
check((await rpc(p3, 'get_room', R)).team1_name === 'Lions', 'players see the team names');
await expectEvent(players, 'started', () => rpc(p1, 'start_room', R), 'start');

// ---- question 1: opened, left for the board, opened again, judged -------------
check((await rpcError(p2, 'pick_cell', { ...R, p_slot: 0 }))?.includes('forbidden'), 'a player cannot open a cell');
await expectEvent(players, 'question', () => rpc(p1, 'pick_cell', { ...R, p_slot: 0 }), 'Q1 opened');
let s3 = await rpc(p3, 'get_room_game', R);
check(!!s3.active?.question?.question_text, 'everyone sees the question text');
check(s3.active?.reveal == null, 'no answer before the reveal');
await expectEvent(players, 'board', () => rpc(p1, 'return_to_board', R), 'back to the board');
check((await rpc(p3, 'get_room_game', R)).active == null, 'the board is back for the players');
await rpc(p1, 'pick_cell', { ...R, p_slot: 0 });

await expectEvent(players, 'revealed', () => rpc(p1, 'reveal_answer', R), 'Q1 revealed');
s3 = await rpc(p3, 'get_room_game', R);
check(!!s3.active?.reveal?.answer_text, 'the answer shows after the reveal');
check((await rpcError(p2, 'judge', { ...R, p_answered_by: 'team1' }))?.includes('forbidden'), 'only the owner judges');
await expectEvent(players, 'judged', () => rpc(p1, 'judge', { ...R, p_answered_by: 'team1' }), 'Q1 judged');
let g = (await rpc(p4, 'get_room_game', R)).game;
check(g.turn === 'team2' && g.team1_score > 0, 'team 1 scores and the turn moves', JSON.stringify({ turn: g.turn, t1: g.team1_score }));

// ---- question 2: p2 sits out, the owner leaves and comes back -----------------
await rpc(p1, 'pick_cell', { ...R, p_slot: 1 });
await expectEvent(players, 'helper', () => rpc(p1, 'use_room_helper', { ...R, p_helper: 'benchPlayer', p_target_user: p2.id }), 'Q2 bench p2');
const b2 = await rpc(p2, 'get_room_game', R);
check(b2.active?.is_benched === true && b2.active?.question == null, 'the benched player does not get the question');

await expectEvent(players, 'paused', () => rpc(p1, 'leave_room', R), 'the owner leaves');
s3 = await rpc(p3, 'get_room_game', R);
check(s3.room.paused === true && s3.room.owner_id === p1.id, 'the game waits for its owner');
const stopped = s3.active.elapsed_seconds;
await sleep(2500);
check((await rpc(p3, 'get_room_game', R)).active.elapsed_seconds === stopped, 'the timer stands still');
check((await rpc(p1, 'get_my_rooms', {}))[0]?.id === room.id, 'the owner finds the game again');
check((await rpc(p1, 'join_room', { p_code: room.code })).paused === true, 'the owner is back, the game still waits');
await expectEvent(players, 'resumed', () => rpc(p1, 'resume_room', R), 'the owner continues');
s3 = await rpc(p3, 'get_room_game', R);
check(s3.active?.slot === 1 && s3.active.elapsed_seconds <= stopped + 1, 'on the same question, the timer goes on',
  `${stopped} -> ${s3.active?.elapsed_seconds}`);
await rpc(p1, 'reveal_answer', R);
await rpc(p1, 'judge', { ...R, p_answered_by: 'nobody' });

// ---- reconnect: p4 drops the channel and comes back ------------------------
await p4.client.removeChannel(p4.channel);
check((await subscribe(p4, room.code)) === 'SUBSCRIBED', 'p4 re-subscribes after dropping');
await expectEvent(players, 'score', () => rpc(p1, 'adjust_room_score', { ...R, p_team: 'team2', p_steps: 1 }), 'score adjust after reconnect');

// ---- finish, then play again --------------------------------------------------
await expectEvent(players, 'finished', () => rpc(p1, 'finish_room', R), 'finish');
g = (await rpc(p3, 'get_room_game', R)).game;
check(g.status === 'finished' && !!g.winner, 'everyone sees the finished game and the winner', `${g.status} ${g.winner}`);
const { error: giftErr } = await admin.from('balance_ledger').insert({ user_id: p1.id, delta: 1, reason: 'admin' });
if (giftErr) throw new Error('balance: ' + giftErr.message);
await expectEvent(players, 'replay', () => rpc(p1, 'replay_room', R), 'play again');
await expectEvent(players, 'started', () => rpc(p1, 'start_room', R), 'the new game starts');
check((await rpc(p3, 'get_room_game', R)).cells.every((c) => !c.closed), 'with a fresh board');

// ---- continue offline -----------------------------------------------------------
let offline;
await expectEvent(players, 'offline', async () => { offline = await rpc(p1, 'continue_offline', R); }, 'the owner goes offline');
check(offline.cells.length === 36 && !!offline.cells[0].answer_text, 'the owner gets the whole game');
check((await rpc(p3, 'get_room', R)).continued_offline === true, 'the players see why the room closed');
check((await rpcError(p4, 'join_room', { p_code: room.code }))?.includes('room_ended'), 'its code no longer works');
check(p5.events.length === 0, 'the outsider heard nothing', String(p5.events.length));

for (const p of [p1, p2, p3, p4, p5]) await p.client.removeAllChannels();
console.log(failures ? `\n${failures} FAILED` : '\nALL PASSED');
process.exit(failures ? 1 : 0);
