# Hatl3ab database

Supabase (Postgres 17). Everything is defined in `supabase/migrations/` — never change the
database from the dashboard without adding a migration.

## Diagram

```mermaid
erDiagram
  auth_users ||--|| profiles : "1:1 (trigger)"
  sections ||--o{ categories : has
  categories ||--o{ questions : has
  profiles ||--o{ games : plays
  games ||--|{ game_categories : "6 categories"
  games ||--|{ game_questions : "36 cells"
  questions ||--o{ game_questions : "used in"
  profiles ||--o{ user_question_history : "played (no repeats)"
  questions ||--o{ user_question_history : ""
  profiles ||--o{ balance_ledger : "balance = sum(delta)"
  profiles |o--o{ purchases : "kept after deletion"
  packages ||--o{ purchases : ""
```

## Tables

| Table | What it holds | Who can read / write |
|---|---|---|
| `profiles` | Name, phone (+country code, **unique**), birth date, role (`user`/`admin`) | Own row; can edit names only. Admins read all |
| `app_settings` | Game numbers (6 categories, 200/400/600, free games, ...) as key/value | Everyone reads, admins write |
| `sections`, `categories` | Content tree. Arabic names + optional Franco (`name_franco`, `description_franco`; 0019 renamed the English columns) | Everyone reads active rows (works signed out), admins write |
| `questions` | Question bank **with its answer** (`answer_text` is required; optional `question_text_franco` / `answer_text_franco`, 0019). `kind` = `paid` / `free` / `preview`; `value` = 200/400/600 | **Admins only.** Users get questions and answers through RPCs |
| `games` | One game: names, scores, turn, status, `is_free`, picked helpers (`team1_helpers`, `team2_helpers`), used helpers (`team*_used_helpers`), armed ambush (`pending_ambush`), `state` (app snapshot) | Own rows, read only. Written by RPCs |
| `game_categories` | The 6 categories of a game, by position | Own, read only |
| `game_questions` | The 36 cells: slot, question, value, `answered_by` | Own, read only |
| `user_question_history` | Paid questions a user has opened (prevents repeats; 0017) | Own, read only |
| `packages` | Store packages (1/2/3 games), product ids, reference price | Everyone reads active, admins write |
| `purchases` | Verified store purchases. `store_transaction_id` is unique | Own, read only. Written by the edge function |
| `balance_ledger` | +games (purchase/admin) and −1 per paid game start | Own, read only. Written by RPCs |
| `room_questions` | Online (0018): one row per opened cell: asking / answering team, ambush, bounceBack, twoAnswers, benched player, countdown, reveal, verdict | Nobody directly: room RPCs only |
| `room_answers` | Online (0018): each team's typed answer per cell, hidden until reveal | Nobody directly: room RPCs only |
| `rooms` | Online room (0016): code `HT-1234` (unique while open), owner (can move), status `lobby` / `playing` / `finished`, the owner's game setup, `game_id` once started, reveal seconds | Nobody directly: room RPCs only |
| `room_members` | Players of a room: team, captain (one per team), `joined_at`, `last_seen_at` (heartbeat) | Nobody directly: room RPCs only |
| `private.free_game_claims` | SHA-256 of email & phone of people who used their free game | Nobody via the API |

## RPCs (app calls `supabase.rpc(...)`)

> **Online rooms will change (client decisions, 2026-12-19).** The room tables and RPCs here describe what is deployed today. Not built yet: only the room owner picks cells, uses helpers and reveals; typed answers (`submit_answer`, `room_answers`), captains (`set_captain`) and the 90 s reveal (`reveal_if_due`) go away; the game pauses while the owner is away instead of moving the role. See `docs/ONLINE_DESIGN.md`.

| Function | Who | What |
|---|---|---|
| `is_phone_available(country_code, phone)` | anyone | Sign-up form check |
| `remaining_plays()` | anyone | "N plays left" for every category |
| `get_preview(category_id)` | anyone | The "try it" question + answer |
| `home_categories()` | anyone (signed out too) | The home carousel cards (0022): categories with `home_sort` first by place, then the newest fill up to `home_categories_count`; each with `is_new` (added in the last `new_category_days`) |
| `get_balance()` | user | `{ paid_games, free_games }`. `paid_games` can be **negative** after a refund of games already played (0013); the app shows it as games owed |
| `start_game(category_ids, name, team1_name, team2_name, team1_helpers, team2_helpers, state?, replay_of?)` | user | Uses the free game or 1 paid game (**"play again" with `replay_of` is always paid**), checks each team picked 3 distinct helpers, picks 36 questions that are neither played nor held by another unfinished game (nothing is recorded as played yet), sets the first turn from `starting_team`, returns the full game **with answers** (works offline after this) |
| `get_game(game_id)` | user | Reload a game (continue on another device). Free. Refuses a room game (`room_game`) |
| `save_game_progress(game_id, team1_score, team2_score, turn, team1_used_helpers, team2_used_helpers, pending_ambush, state?, answers?, finish?)` | user | Sync the local game. A team may only use helpers it picked, each once, and a used helper stays used; `pending_ambush` needs that team to have used `ambush`. `finish = true` ends it. Answered slots of a paid game are recorded as played. Refuses a room game (`room_game`) |
| `create_room(category_ids, name, team1_name, team2_name, team1_helpers, team2_helpers, team)` | user | Online room with the game setup (checked now, charged on start). Returns the room state with its code |
| `join_room(code, team)` | user | Join by `HT-4821` / `4821`, also after the start. 12 players, 6 per team (`room_full`, `team_full`). A member calling again keeps their team |
| `room_heartbeat(room_id)` | member | "I'm here" (about every 10 s) + the room state. Moves the owner / a captain away > 2 min to the oldest connected player |
| `get_room(room_id)` | member | The room state: setup, members (team, captain, owner, connected) |
| `set_member_team(room_id, user_id, team)` | member / owner | Yourself in the lobby; the owner moves anyone any time |
| `set_captain(room_id, user_id)` | owner | That player becomes their team's captain |
| `leave_room(room_id)` | member | Leave for good; the last one out closes the room and its game |
| `start_room(room_id)` | owner | Both teams need a player. Charges the owner one game (`start_game`). Phones get no answers |
| `get_room_game(room_id)` | member | (0018) Board (no question text), scores, turn, helpers, `waiting_for`, `server_now`, and the open question in `active`: its text (left out for a benched viewer), timers, `sent` per team, `my_answers`; after the reveal, `reveal` holds the right answer and both teams' answers. Works after the game ended |
| `pick_cell(room_id, slot)` | turn team's captain | Opens a cell, applies an armed ambush, starts the `reveal_seconds` countdown, records the question as played for the payer. `room_waiting` while a dropped player is inside the reconnect window |
| `use_room_helper(room_id, helper, target_user?)` | turn team's captain | `ambush` on the board; `callFriend` (+`call_friend_seconds` to the countdown), `twoAnswers`, `benchPlayer` (a player of the other team), `bounceBack` (only before the asking team sent) on the open question |
| `submit_answer(room_id, answers[])` | member | The team's answer, first send is final; two with `twoAnswers`; 1–200 chars each. Revealed as soon as every team that may answer sent |
| `reveal_if_due(room_id)` | member | Reveals when the countdown is over (phones call it at zero) |
| `judge(room_id, answered_by)` | owner | After the reveal: `team1` / `team2` / `nobody`, scored like `GameEngine` (bounceBack: only the bounced-to team can win, `nobody` costs it; ambush). Turn passes; the 36th verdict ends the game |
| `adjust_room_score(room_id, team, steps)` | owner | `steps * score_step` |
| `finish_room(room_id)` | owner | Ends the room and its game |
| `admin_dashboard(from?, to?)` | admin | Users, games sold/played, revenue, top categories |
| `admin_adjust_balance(user_id, delta, note?)` | admin | Give/take games |
| `admin_set_role(user_id, role)` | admin | Make/remove admins |
| `credit_purchase(...)`, `refund_purchase(...)` | service role | Called only by the `verify-purchase` edge function |

Errors come back as Postgres error `P0001` with a stable code as the message:
`not_authenticated`, `forbidden`, `invalid_categories`, `invalid_game_name` (required, 1–60),
`invalid_team_name` (required, 1–40), `invalid_helpers`, `invalid_helper_usage`, `insufficient_balance`,
`not_enough_questions`, `category_exhausted`, `invalid_replay`, `game_not_found`,
`game_finished`, `negative_score_not_allowed`, `invalid_answers`, `preview_not_found`,
`unknown_product`, `purchase_not_found`, `invalid_argument`,
`room_not_found`, `room_full`, `team_full`, `room_not_in_lobby`, `room_teams_incomplete`,
`room_code_unavailable`, `room_game`, `room_not_playing`, `room_waiting`, `question_open`,
`no_open_question`, `cell_closed`, `answers_closed`, `answer_already_sent`, `not_revealed`,
`invalid_verdict`.

**Realtime (online rooms):** the server broadcasts `room_changed` (`{room_id, event}`) on the private channel
`room:<code>` after every change; phones then call `get_room`. Only room members may subscribe or track
presence there, and phones cannot broadcast.

## Edge functions

| Function | Status | What |
|---|---|---|
| `delete-account` | ready | Deletes the signed-in user (Apple requirement) |
| `verify-purchase` | ready (needs store secrets) | Player JWT. Android `{platform, product_id, purchase_token}` → Google Play `purchases.products.get`, then consume. iOS `{platform, transaction_id}` → App Store Server API Get Transaction Info (production, then sandbox). Checks the purchase belongs to the player (Android `obfuscatedAccountId` / iOS `appAccountToken` = user id) and to our app, then `credit_purchase`. Secrets: `GOOGLE_SERVICE_ACCOUNT_JSON`, `ANDROID_PACKAGE_NAME`, `APPLE_ISSUER_ID`, `APPLE_KEY_ID`, `APPLE_PRIVATE_KEY`, `APPLE_BUNDLE_ID`. Error codes in the function header. Test: `npm run fn:test` |
| `store-notifications` | ready (needs store setup) | JWT off. Apple Server Notifications V2 (`?store=apple`): on `REFUND`, asks the App Store Server API and refunds only if Apple reports the transaction revoked. Google RTDN Pub/Sub push (`?store=google&token=<GOOGLE_PUBSUB_TOKEN>`): `voidedPurchaseNotification` → refund by orderId. Both call `refund_purchase`; the balance may go negative. Test: `npm run fn:test` |

## Rules worth knowing

- **Grants are explicit (0020):** new Supabase projects give the API roles no table privileges,
  so never rely on project defaults. Tables and sequences in `public` default to anon /
  authenticated / service_role (RLS guards the rows); a new function is callable only by
  service_role until its migration grants anon / authenticated. `13_api_grants` checks this.

- **Sign-up:** `auth.signUp(email, password, data: { first_name, last_name, country_code, phone, birth_date, terms_accepted })`.
  A trigger creates the profile; bad data aborts the sign-up. No email confirmation in phase 1:
  sign-up returns a session right away.
- **Forgot password (6-digit code, no link):** `auth.resetPasswordForEmail(email)` emails a code
  (template `supabase/templates/recovery.html`, valid 1 hour) -> `auth.verifyOTP(email, token,
  type: recovery)` returns a session -> `auth.updateUser(password)`.
  Phones are stored normalized: `+20` / `1001234567` (no leading zero).
- **Free game:** a person gets `free_games_per_account` free games, tracked by email/phone hash,
  so deleting and re-creating the account does not give another one. Free games use the fixed
  `free` questions and do not touch the paid history.
- **No repeats (0017, client decision 2026-12-06):** a paid question counts as played when it is
  **opened**: `save_game_progress` records it the first time its slot gets an `answered_by`
  (`team1` / `team2` / `nobody`). Clearing the slot later does not un-play it.
  The unopened questions of an unfinished game stay **held** for that game for
  `question_hold_days` (7) after its last save, so another game does not get them; finishing
  the game frees them at once. `remaining_plays` counts only questions neither played nor held.
  When a tier runs out, `exhausted_category_policy` decides: `recycle_oldest` (default: played
  questions oldest first, then held ones) or `lock`.
  Room games cannot call `save_game_progress`; `pick_cell` records the opened question instead.
- **Balance:** never stored as a number; it is `sum(delta)` of the ledger, so it is auditable.
- **Account deletion:** deletes profile, games, history and balance. Purchases stay with
  `user_id = null` for revenue reports. The remaining balance is lost.
- **Media:** `category-images` bucket is public. `question-media` is private: the app requests
  signed URLs, allowed only for questions in the user's own games and preview questions.
- **Note on hashes:** phone numbers are a small space, so a phone hash could be brute-forced by
  someone with database access. They are only used inside the private schema.

## Content publishing (Google Sheet)

The client edits content in a Google Sheet; see [GOOGLE_SHEETS.md](GOOGLE_SHEETS.md).

| Piece | What |
|---|---|
| `code` columns | `SEC-0001` / `CAT-0001` / `Q-00001` on sections, categories, questions (unique). The sheet upserts by code |
| Franco (0019) | The app speaks Arabic and Franco (Egyptian Arabic in Latin letters and digits). Every Franco column is optional and the app falls back to Arabic. The sheet's «فرانكو» columns publish them; `get_preview`, `start_game` / `get_game` (categories `name_franco`, cells `question_text_franco` / `answer_text_franco`) and `get_room_game` (categories, open question, reveal) return them. No English content is left |
| `categories.home_sort` (0022) | Place in the home carousel (1 = first), null = not chosen. Sent by the sheet («ترتيب في الرئيسية»). Settings `home_categories_count` (6) and `new_category_days` (14) |
| `categories.mode` | `standard` (default) or `acting`: every question is a word to act out; the app shows `question_text` as a QR code to the actor only. Sent by the sheet («نوع الفئة») and in `start_game` / `get_game` categories |
| `private.media_files` | Which Drive file / link (and version) was copied to which Storage object, so it uploads once |
| `content_media_plan(items)` | Service role only. Storage path per media reference + whether it still needs uploading |
| `content_publish(payload)` | Service role only. Upserts by code, Arabic error per bad row, never deletes, keeps a played question's category / kind / value |
| `content-publish` edge function | Called by the sheet with header `x-publish-secret` (= `CONTENT_PUBLISH_SECRET`); JWT check is off for it |
| Size limits (0012) | `app_settings.media_max_bytes` (category image 500 KB, image 2 MB, audio 5 MB, video 15 MB). `content_media_plan` rejects a file over the limit by the `size` the sheet sends and returns `max_bytes`; `content_publish` rejects an uploaded object over the limit; buckets cap at 500 KB / 15 MB |
