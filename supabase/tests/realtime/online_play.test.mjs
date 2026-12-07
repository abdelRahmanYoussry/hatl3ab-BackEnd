// End-to-end Realtime test of online play (Migrations 0016 + 0018) on the LOCAL stack.
//
// Four players and one outsider, each with their own client and their own
// subscription to the private `room:<code>` channel, join a room, play two
// questions (hidden answers, reveal, judge, benchPlayer, bounceBack), drop and
// rejoin the channel, and finish. Every step checks that each player hears the
// server's `room_changed` event and that get_room_game shows each player only
// what they may see. Prints PASS/FAIL per check.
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

const { data: cats, error: catErr } = await admin.from('categories').select('id').order('sort').limit(6);
if (catErr) throw new Error('categories: ' + catErr.message);

const room = await rpc(p1, 'create_room', {
  p_category_ids: cats.map((c) => c.id), p_name: 'Realtime night',
  p_team1_name: 'Lions', p_team2_name: 'Eagles',
  p_team1_helpers: ['callFriend', 'ambush', 'twoAnswers'],
  p_team2_helpers: ['benchPlayer', 'bounceBack', 'callFriend'], p_team: 'team1',
});
const R = { p_room_id: room.id };
console.log(`room ${room.code}`);
check((await subscribe(p1, room.code)) === 'SUBSCRIBED', 'owner subscribes to the room channel');

for (const [p, team] of [[p2, 'team1'], [p3, 'team2'], [p4, 'team2']]) {
  await expectEvent([p1], 'joined', () => rpc(p, 'join_room', { p_code: room.code, p_team: team }), `p${p.n} joins`);
  check((await subscribe(p, room.code)) === 'SUBSCRIBED', `p${p.n} subscribes after joining`);
}
const outsider = await subscribe(p5, room.code);
check(outsider !== 'SUBSCRIBED', 'an outsider cannot subscribe to the room', outsider);

const startEventBefore = p2.events.length;
await rpc(p1, 'start_room', R);
await sleep(1500);
const startEvent = p2.events.slice(startEventBefore).map((e) => e.event).join(',');
check(players.every((p) => p.events.length > 0) && startEvent.length > 0, 'everyone hears the start', startEvent);

// ---- question 1: team 1, both teams answer, revealed, team 1 wins ----------
await expectEvent(players, 'question', () => rpc(p1, 'pick_cell', { ...R, p_slot: 0 }), 'Q1 picked');
let s3 = await rpc(p3, 'get_room_game', R);
check(!!s3.active?.question?.question_text, 'the other team sees the question text');
check(s3.active?.reveal == null, 'no answer before the reveal');

await expectEvent(players, 'answered', () => rpc(p2, 'submit_answer', { ...R, p_answers: ['Cairo'] }), 'Q1 team 1 sends');
s3 = await rpc(p3, 'get_room_game', R);
check(s3.active?.sent?.team1 === true, 'team 2 sees "team 1 sent"');
check(!JSON.stringify(s3).includes('Cairo'), 'team 2 cannot see team 1\'s answer');
const s1 = await rpc(p1, 'get_room_game', R);
check(JSON.stringify(s1.active?.my_answers ?? null).includes('Cairo'), 'team 1 sees its own answer');
check((await rpcError(p1, 'submit_answer', { ...R, p_answers: ['Giza'] }))?.includes('answer_already_sent'),
  'a second send from the same team is refused');

await expectEvent(players, 'revealed', () => rpc(p4, 'submit_answer', { ...R, p_answers: ['Alex'] }), 'Q1 team 2 sends -> reveal');
const s2 = await rpc(p2, 'get_room_game', R);
check(!!s2.active?.reveal?.answer_text, 'the correct answer shows after the reveal');
check(JSON.stringify(s2.active?.reveal).includes('Cairo') && JSON.stringify(s2.active?.reveal).includes('Alex'),
  'both teams\' answers show after the reveal');
check((await rpcError(p2, 'judge', { ...R, p_answered_by: 'team1' }))?.includes('forbidden'), 'only the owner judges');
const v1 = s2.active.values?.team1 ?? null;
await expectEvent(players, 'judged', () => rpc(p1, 'judge', { ...R, p_answered_by: 'team1' }), 'Q1 judged');
let g = (await rpc(p4, 'get_room_game', R)).game;
check(g.turn === 'team2' && g.team1_score > 0, 'team 1 scores and the turn moves', JSON.stringify({ turn: g.turn, t1: g.team1_score, t2: g.team2_score, v1 }));

// ---- question 2: team 2 benches p2, bounces to team 1, nobody -------------
await expectEvent(players, 'question', () => rpc(p3, 'pick_cell', { ...R, p_slot: 1 }), 'Q2 picked by team 2');
await expectEvent(players, 'helper', () => rpc(p3, 'use_room_helper', { ...R, p_helper: 'benchPlayer', p_target_user: p2.id }), 'Q2 bench p2');
const b2 = await rpc(p2, 'get_room_game', R);
check(b2.active?.is_benched === true && b2.active?.question == null, 'the benched player does not get the question');
check(!!(await rpc(p1, 'get_room_game', R)).active?.question, 'the benched player\'s teammate still gets it');
check((await rpcError(p2, 'submit_answer', { ...R, p_answers: ['x'] }))?.includes('answers_closed'), 'the benched player cannot answer');

await expectEvent(players, 'helper', () => rpc(p3, 'use_room_helper', { ...R, p_helper: 'bounceBack' }), 'Q2 bounce back');
check((await rpcError(p4, 'submit_answer', { ...R, p_answers: ['x'] }))?.includes('answers_closed'), 'after bouncing, team 2 cannot answer');
await expectEvent(players, 'revealed', () => rpc(p1, 'submit_answer', { ...R, p_answers: ['wrong'] }), 'Q2 team 1 sends -> reveal');
const before2 = (await rpc(p1, 'get_room_game', R)).game.team1_score;
await expectEvent(players, 'judged', () => rpc(p1, 'judge', { ...R, p_answered_by: 'nobody' }), 'Q2 judged nobody');
g = (await rpc(p1, 'get_room_game', R)).game;
check(g.team1_score < before2, 'bounced and wrong: team 1 loses the points', `${before2} -> ${g.team1_score}`);

// ---- reconnect: p4 drops the channel and comes back ------------------------
await p4.client.removeChannel(p4.channel);
check((await subscribe(p4, room.code)) === 'SUBSCRIBED', 'p4 re-subscribes after dropping');
await expectEvent(players, 'score', () => rpc(p1, 'adjust_room_score', { ...R, p_team: 'team2', p_steps: 1 }), 'score adjust after reconnect');

// ---- finish ------------------------------------------------------------------
await expectEvent(players, 'finished', () => rpc(p1, 'finish_room', R), 'finish');
g = (await rpc(p3, 'get_room_game', R)).game;
check(g.status === 'finished' && !!g.winner, 'everyone sees the finished game and the winner', `${g.status} ${g.winner}`);
check(p5.events.length === 0, 'the outsider heard nothing', String(p5.events.length));

for (const p of [p1, p2, p3, p4, p5]) await p.client.removeAllChannels();
console.log(failures ? `\n${failures} FAILED` : '\nALL PASSED');
process.exit(failures ? 1 : 0);
