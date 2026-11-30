# Hatl3ab database

Supabase (Postgres 17). Everything is defined in `supabase/migrations/` — never change the
database from the dashboard without adding a migration.

## Diagram

```mermaid
erDiagram
  auth_users ||--|| profiles : "1:1 (trigger)"
  sections ||--o{ categories : has
  categories ||--o{ questions : has
  questions ||--|| question_answers : "answer (admin only)"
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
| `sections`, `categories` | Content tree. Arabic names + optional English | Everyone reads active rows (works signed out), admins write |
| `questions` | Question bank. `kind` = `paid` / `free` / `preview`; `value` = 200/400/600 | **Admins only.** Users get questions through RPCs |
| `question_answers` | Answer text + media, 1:1 with `questions` | **Admins only** |
| `games` | One game: names, scores, turn, status, `is_free`, `state` (app snapshot) | Own rows, read only. Written by RPCs |
| `game_categories` | The 6 categories of a game, by position | Own, read only |
| `game_questions` | The 36 cells: slot, question, value, `answered_by` | Own, read only |
| `user_question_history` | Paid questions a user has received (prevents repeats) | Own, read only |
| `packages` | Store packages (1/2/3 games), product ids, reference price | Everyone reads active, admins write |
| `purchases` | Verified store purchases. `store_transaction_id` is unique | Own, read only. Written by the edge function |
| `balance_ledger` | +games (purchase/admin) and −1 per paid game start | Own, read only. Written by RPCs |
| `private.free_game_claims` | SHA-256 of email & phone of people who used their free game | Nobody via the API |

## RPCs (app calls `supabase.rpc(...)`)

| Function | Who | What |
|---|---|---|
| `is_phone_available(country_code, phone)` | anyone | Sign-up form check |
| `remaining_plays()` | anyone | "N plays left" for every category |
| `get_preview(category_id)` | anyone | The "try it" question + answer |
| `get_balance()` | user | `{ paid_games, free_games }` |
| `start_game(category_ids, name, team1_name, team2_name, state?, replay_of?)` | user | Uses the free game or 1 paid game, picks 36 unplayed questions, returns the full game **with answers** (works offline after this) |
| `get_game(game_id)` | user | Reload a game (continue on another device). Free |
| `save_game_progress(game_id, team1_score, team2_score, turn, state?, answers?, finish?)` | user | Sync the local game; `finish = true` ends it |
| `admin_dashboard(from?, to?)` | admin | Users, games sold/played, revenue, top categories |
| `admin_adjust_balance(user_id, delta, note?)` | admin | Give/take games |
| `admin_set_role(user_id, role)` | admin | Make/remove admins |
| `credit_purchase(...)`, `refund_purchase(...)` | service role | Called only by the `verify-purchase` edge function |

Errors come back as Postgres error `P0001` with a stable code as the message:
`not_authenticated`, `forbidden`, `invalid_categories`, `invalid_game_name` (required, 1–60),
`invalid_team_name` (required, 1–40), `insufficient_balance`,
`not_enough_questions`, `category_exhausted`, `invalid_replay`, `game_not_found`,
`game_finished`, `negative_score_not_allowed`, `invalid_answers`, `preview_not_found`,
`unknown_product`, `purchase_not_found`, `invalid_argument`.

## Edge functions

| Function | Status | What |
|---|---|---|
| `delete-account` | ready | Deletes the signed-in user (Apple requirement) |
| `verify-purchase` | placeholder | Verifies App Store / Play receipts, then `credit_purchase` |

## Rules worth knowing

- **Sign-up:** `auth.signUp(email, password, data: { first_name, last_name, country_code, phone, birth_date, terms_accepted })`.
  A trigger creates the profile; bad data aborts the sign-up. Email confirmation is required.
  Phones are stored normalized: `+20` / `1001234567` (no leading zero).
- **Free game:** a person gets `free_games_per_account` free games, tracked by email/phone hash,
  so deleting and re-creating the account does not give another one. Free games use the fixed
  `free` questions and do not touch the paid history.
- **No repeats (provisional):** a paid question counts as played when the game **starts**.
  When a tier runs out, `exhausted_category_policy` decides: `recycle_oldest` (default) or `lock`.
- **Balance:** never stored as a number; it is `sum(delta)` of the ledger, so it is auditable.
- **Account deletion:** deletes profile, games, history and balance. Purchases stay with
  `user_id = null` for revenue reports. The remaining balance is lost.
- **Media:** `category-images` bucket is public. `question-media` is private: the app requests
  signed URLs, allowed only for questions in the user's own games and preview questions.
- **Note on hashes:** phone numbers are a small space, so a phone hash could be brute-forced by
  someone with database access. They are only used inside the private schema.
