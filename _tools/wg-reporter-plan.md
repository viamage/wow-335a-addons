# Wintergrasp Battle Reporter — Architecture & Implementation Plan

## 1. Goal

Let any guild member on Linux upload Wintergrasp battle recordings from `WintergraspAssist` to a small guild service at **`https://wow.ciemnosc.com`**, authenticate once via **"Login with WavePath"**, and have the server automatically pick the most complete recording for each battle, generate an AI battle summary, and post it to Mattermost.

---

## 2. Research Findings (Existing Infrastructure)

### 2.1 WavePath OAuth Server (`wavepath.org`)
- Implemented by `Golem15.OAuthServer` (`/media/nvme/dev/jz/wavepath.org/plugins/golem15/oauthserver`, integration guide in `INTEGRATING.md`).
- **Protocol:** Standard OpenID Connect Core 1.0 + **mandatory PKCE (`S256`)**, discovery at `https://wavepath.org/.well-known/openid-configuration`.
- **Client type:** Confidential (`client_secret_basic` / `client_secret_post`) with **byte-exact `redirect_uri`** (so the OAuth flow must terminate at `https://wow.ciemnosc.com/auth/wavepath/callback`, not directly in the CLI script).
- **Token lifetime:** **No refresh tokens**; WavePath `access_token` and `id_token` expire in 1 hour. Therefore `wow.ciemnosc.com` must mint its own long-lived, revocable CLI API token after verifying the WavePath login.
- **Identity & Guild Gating:** Requesting scopes `openid profile` returns `sub` (stable UUID), `name`, `picture`, `groups` (site group codes), and `communities` (`[{id, name, role}]`) directly inside the signed `RS256` `id_token` (no `/oauth/userinfo` call needed). We can gate report uploads to members of the guild's WavePath community ID.

### 2.2 Existing `ciemnosc.com` Service Pattern (`gamez.ciemnosc.com`)
- `/media/nvme/dev/jz/gamez-ciemnosc-com` already runs **PHP 8.2 + Slim 4 + SQLite + `firebase/php-jwt`** behind nginx + `php8.2-fpm`, with a `flock`-guarded cron job.
- It already contains a clean, reusable 5-file WavePath OIDC client (`src/Auth/Wavepath/{WavepathClient,WavepathConfig,WavepathException,WavepathIdentity,WavepathTierResolver}.php`) that handles discovery, PKCE, JWKS verification, `id_token` validation, and `WAVEPATH_AUTHORIZED_COMMUNITIES` gating.
- **Recommendation:** Build `wow.ciemnosc.com` on the exact same stack so the WavePath auth layer can be reused directly and deployment matches `gamez.ciemnosc.com`.

### 2.3 `WintergraspAssist` Addon (`WintergraspAssist/Core.lua`)
- Logs entries to `WintergraspAssistDB.log` in `WTF/Account/<ACCOUNT>/SavedVariables/WintergraspAssist.lua` (flushed on `/reload`, logout, or exit).
- **Current gaps to address with a small patch to `Core.lua`:**
  1. Log timestamps are local client `HH:MM:SS` with no date or UTC epoch — matching reports from players in different timezones or with skewed clocks is fragile without a Unix timestamp.
  2. `WALL_DESTROYED` currently only lists Alliance-defending destroyed icon IDs (`100`, `91`, `82`) and is missing Horde-defending IDs (`97`, `88`, `79`).

---

## 3. System Architecture

```
┌───────────────────────────┐       1. POST /api/cli-auth/start       ┌───────────────────────────────┐
│  Linux Guildie Machine    │ ──────────────────────────────────────▶ │     wow.ciemnosc.com          │
│  _tools/wg-upload.py      │ ◀── {session_id, poll_secret, auth_url} │  PHP 8.2 + Slim 4 + SQLite    │
│  (pure Python 3 stdlib)   │                                         │                               │
│                           │       2. Open auth_url in browser       │  GET /auth/cli/{session_id}   │
│  Browser ─────────────────┼───────────────────────────────────────▶ │   └─ "Login with WavePath"    │
│    └─ WavePath OIDC ──────┼───────────────────────────────────────▶ │  GET /auth/wavepath/callback  │
│       (PKCE + community   │                                         │   └─ verifies id_token &      │
│        membership check)  │                                         │      community, mints API token│
│                           │       3. Poll /api/cli-auth/poll        │                               │
│  Saves token (0600) ◀─────┼──────────────────────────────────────── │  Returns wga_<token> once     │
└─────────────┬─────────────┘                                         └──────────────┬────────────────┘
              │                                                                      │
              │ 4. After WG + /reload: POST /api/reports                             │
              │    Authorization: Bearer wga_<token>                                 │
              │    {battle_start_ts, battle_end_ts, faction, lines: [...]}           │
              └─────────────────────────────────────────────────────────────────────▶│
                                                                                     │
                                                                      ┌──────────────▼────────────────┐
                                                                      │ Incoming Webhook + Cron (1m)  │
                                                                      │ • Full report (>=28:00):      │
                                                                      │   post immediately            │
                                                                      │ • Partial report (<28:00):    │
                                                                      │   wait 3m for fuller report   │
                                                                      │ • Cross-check wg.json (+15m   │
                                                                      │   fallback if 0 uploads)      │
                                                                      └───────────────────────────────┘
```

### Why the Poll (Device-Style) CLI Auth Flow?
- Works identically on local desktops, Wayland, Flatpak browsers, and SSH sessions (no ephemeral `localhost` port or firewall issues).
- The minted API token never appears in a browser URL, redirect `Location:` header, or browser history.
- WavePath only needs **one** registered redirect URI: `https://wow.ciemnosc.com/auth/wavepath/callback`.

---

## 4. Component Details

### 4.1 Addon Patch (`WintergraspAssist/Core.lua`)
Minimal, Lua 5.1 / 3.3.5a-compatible changes:
1. On `battle|start`, log Unix epoch + player faction:
   ```lua
   Log("battle", "start|" .. time() .. "|" .. (myFaction or "?"))
   ```
2. On `battle|end`, log Unix epoch:
   ```lua
   Log("battle", "end|" .. time())
   ```
3. Add Horde-defending destroyed wall/gate IDs (`[97]`, `[88]`, `[79]`) to `WALL_DESTROYED`.
4. *(Optional)* Print a subtle chat hint on battle end when `db.record` is ON: `"WGA: battle recorded — /reload and run wg-upload to share."`

### 4.2 Server (`wow.ciemnosc.com`)

#### Database Schema (SQLite, `data/wga.sqlite`, WAL mode)
- **`users`**
  - `id`, `wavepath_sub` (UNIQUE), `display_name`, `avatar_url`, `is_authorized` (bool, from `WAVEPATH_AUTHORIZED_COMMUNITIES` / `GROUPS`), `claims_json`, `last_login_at`, `created_at`
- **`api_tokens`**
  - `id`, `user_id` (FK), `token_hash` (SHA-256 of `wga_<32 random bytes hex>`), `label` (e.g. hostname), `last_used_at`, `revoked_at`, `created_at`
- **`cli_auth_sessions`** (10-minute TTL, pruned by cron)
  - `id` (random 32-char hex), `poll_secret_hash` (SHA-256), `status` (`pending` | `approved` | `denied` | `claimed`), `user_id` (nullable), `plaintext_token` (nullable — cleared immediately on `claimed`), `expires_at`, `created_at`
- **`battles`**
  - `id`, `started_at` (int UTC), `ended_at` (int UTC), `first_report_at` (int UTC), `post_after` (int UTC — `now` for full report, `now + 180` for partial report), `status` (`collecting` | `summarizing` | `posted` | `posted_fallback` | `failed`), `winning_report_id` (FK, nullable for fallback), `summary_md`, `error_msg`, `posted_at`, `created_at`
- **`battle_reports`**
  - `id`, `battle_id` (FK), `user_id` (FK), `reporter_name`, `faction`, `started_at`, `ended_at`, `first_clock_sec` (parsed from first `ws` `Time Remaining: mm:ss`), `is_full` (bool: `first_clock_sec >= 1680` i.e. `28:00`, and has `battle|end`), `line_count`, `event_count` (non-baseline `lm` + `ws` + `CHAT_MSG_*` lines), `log_hash` (SHA-256, prevents duplicate upload of same battle by same user), `raw_log` (JSON array of strings), `created_at`
- **`wg_feed_state`** (singleton row tracking `wg.json` transitions for the fallback poster)
  - `last_next_battle_at`, `last_owner`, `last_recorded_at`, `checked_at`

#### HTTP Routes
- `POST /api/cli-auth/start` (rate-limited by IP)
  - Creates a `cli_auth_sessions` row; returns `{session_id, poll_secret, auth_url: "https://wow.ciemnosc.com/auth/cli/<session_id>", expires_in: 600}`.
- `GET /auth/cli/{session_id}`
  - Renders a minimal page showing the login request (hostname/label) and a **"Login with WavePath"** button (`GET /auth/wavepath?cli_session=<session_id>`).
- `GET /auth/wavepath` & `GET /auth/wavepath/callback`
  - Standard OIDC + PKCE flow against `wavepath.org` (reused from `gamez.ciemnosc.com`).
  - Verifies `id_token`, upserts `users`, checks community membership.
  - If authorized and `cli_session` is pending: mints a `wga_...` token, stores its SHA-256 hash in `api_tokens`, attaches plaintext once to `cli_auth_sessions` (`status = 'approved'`), and shows `"You're logged in — you can close this tab."`
  - If not in the authorized guild community: marks session `denied` and shows a clear message.
- `POST /api/cli-auth/poll`
  - Body: `{session_id, poll_secret}`.
  - Returns `{status: "pending"}` while waiting, `{status: "denied"}` if unauthorized, or `{status: "approved", token: "wga_...", user: "..."}` once (atomically flips to `claimed` and wipes `plaintext_token`).
- `POST /api/reports` (`Authorization: Bearer wga_<token>`)
  - Validates payload size (max 256 KB, max 1000 lines, valid `battle|start`…`battle|end`).
  - Classifies the report as **full** (`first_clock_sec >= 1680` / `28:00` and has `battle|end`) or **partial** (late join).
  - Matches an existing `battles` row where `ABS(started_at - :started_at) <= 2700` (45 minutes — Wintergrasp runs every 150 minutes, so 45m has zero overlap risk). Creates a new `battles` row if none exists.
  - Deduplicates per `(battle_id, user_id)` or `log_hash`.
  - **First-report-wins + partial grace logic (Incoming Webhook):**
    - If the battle is already `posted` (or `summarizing`): reject with `200 {status: "already_posted", message: "A summary for this battle has already been posted."}`. *(If the battle was `posted_fallback`, optionally allow upgrading or reject — default: reject to avoid double posts.)*
    - If this report is **full**: set `post_after = now` and trigger summarization immediately (or on next 1-min tick / async background spawn), returning `{status: "accepted_full", battle_id, message: "Your full report has been accepted. Summary is being posted now."}`.
    - If this report is **partial**:
      - On the first partial report for this battle, set `post_after = now + 180` (3 minutes) and return `{status: "accepted_partial", battle_id, message: "Your partial report has been accepted. Summary will be posted in 3 minutes"}`.
      - If another partial report arrives during the 3-minute window, store it (longest will win when the window expires) and return the same message with remaining wait or standard partial confirmation.
      - If a **full** report arrives during the 3-minute window, immediately set `post_after = now` and post it right away.
- `GET /` *(optional nice-to-have)*
  - Lightweight read-only archive of recent posted Wintergrasp summaries (public or WavePath-gated) + a "My Tokens / Revoke" section.

#### `wg.json` Feed Integration (`https://api.golem15.com/storage/app/uploads/public/wg.json`)
- Always fetch with `?t=<unix_ts>` cache-buster (reusing the same defensive parsing as `wavepath/wow`'s `WintergraspFeedService.php`: `NextBattleAt`, `Owner`, `RecordedAt`, ignoring errors/invalid JSON).
- **Mind the ~10-second bot delay:** The Warmane polling bot can lag real battle timestamps by ~10 seconds (plus client clock skew). Treat `NextBattleAt - 9000` (2h30m) as an approximate anchor (±2–5 min tolerance for sanity checks, never hard-rejecting reports over a few seconds of skew).
- **Three uses:**
  1. **Summary footer enrichment:** Include the verified next battle time from `wg.json` in every Mattermost post (e.g. `Next battle: 19:15 CET`).
  2. **Stale-upload guard:** Cross-check uploaded battle timestamps against `wg.json` so old logs from previous days don't get posted as the just-finished battle (still storable as historical if desired, or skipped).
  3. **No-upload fallback (15 min):** When `wg.json` shows a battle has ended (`NextBattleAt` advances by ~2h30m and `RecordedAt` is fresh) and no report has been received for that battle window after **15 minutes**, the cron posts a concise 1-liner to Mattermost:
     > `⚔️ Wintergrasp ended — now controlled by **Alliance**. Next battle at **19:15**. _(No battle recording uploaded)_`
     and records a `battles` row with `status = 'posted_fallback'` so it never double-posts.

#### Scheduled Summarizer (`scripts/process-battles.php`, cron every 1 min under `flock`)
1. Poll `wg.json` (cached / throttled to once per minute) and update `wg_feed_state`.
2. Query `battles` where `status = 'collecting'` and `now >= post_after`.
3. Atomically claim one battle (`UPDATE battles SET status = 'summarizing' WHERE id = ? AND status = 'collecting'`).
4. Select the **best report** for that battle:
   - Order by `is_full DESC, event_count DESC, line_count DESC, created_at ASC`.
   - Gather distinct `reporter_name`s for attribution.
5. Call the configured **AI API** (`AI_PROVIDER=gemini|openai|anthropic`, `AI_API_KEY`, `AI_MODEL`) with a strict system prompt:
   - Include icon-ID reference (Alliance & Horde walls/gates/towers/workshops) so the model interprets every landmark transition accurately.
   - Output clean Mattermost Markdown (Result, Duration, Peak Vehicles, Timeline table, 2-sentence Summary, next battle time from `wg.json`, and footer: `_Recorded by <reporters>_`).
6. `POST` `{"text": summary_md}` to `MATTERMOST_WEBHOOK_URL`.
7. Mark `battles.status = 'posted'`, store `summary_md` and `posted_at`. On transient AI/webhook error, revert to `collecting` (up to 3 retries before `failed`).
8. **Fallback check:** If `wg_feed_state` indicates a battle ended >= 15 minutes ago and no `battles` row exists within ±45 min of `last_next_battle_at - 9000`, post the 1-line fallback summary to Mattermost and insert `status = 'posted_fallback'`.

### 4.3 Linux Client Script (`_tools/wg-upload.py`)
- **Zero external dependencies:** Pure Python 3 stdlib (`urllib.request`, `json`, `re`, `pathlib`, `webbrowser`, `time`, `hashlib`, `socket`).
- **Config & state:** `~/.config/wga-reporter/config.json` (created with `0600` permissions):
  - `api_base` (default `https://wow.ciemnosc.com`)
  - `token` (`wga_...`)
  - `saved_vars_path` (remembered after auto-discovery or `--file`)
  - `uploaded_hashes` (list of battle hashes already uploaded, so re-running only uploads new battles)
- **First-run auth flow:**
  1. If no token is saved (or server returns `401`), call `POST /api/cli-auth/start`.
  2. Print the `auth_url` and open it with `webbrowser.open()` / `xdg-open`.
  3. Poll `POST /api/cli-auth/poll` every 2s (up to 5 min) until approved, then save `token` to `config.json`.
- **SavedVariables auto-discovery:**
  - If `--file` is not passed and not cached in config, search common Linux WoW/Lutris/Wine/Bottles/Steam paths (`~/Games`, `~/.wine`, `~/`, `/mnt`, `/media` shallowly or via `WTF/Account/*/SavedVariables/WintergraspAssist.lua`). If multiple accounts exist, pick the most recently modified or prompt once and save it.
- **Parsing & uploading:**
  - Parse `WintergraspAssistDB["log"]` entries as text (never executing Lua).
  - Split into completed `battle|start` … `battle|end` segments (ignore incomplete in-progress battles).
  - Skip segments whose hash is already in `uploaded_hashes` (unless `--force` or `--last`).
  - `POST` each new battle to `https://wow.ciemnosc.com/api/reports` and print the server's status message directly (e.g. `"Your partial report has been accepted. Summary will be posted in 3 minutes"`, `"Your full report has been accepted. Summary is being posted now."`, or `"A summary for this battle has already been posted."`).
- **Optional `--watch` mode:**
  - Guildies who want zero manual steps can run `wg-upload.py --watch` (or install a 10-line `systemd --user` unit) to watch `WintergraspAssist.lua` mtime and upload automatically whenever they `/reload` or log out.

---

## 5. Security & Operational Considerations

- **Least privilege on WavePath:** Request only `openid profile` (no `email` needed). Gate on `communities[].id` (stable integer ID, never community display name).
- **Token hygiene:** Store only `SHA-256(token)` on the server; store the client token with `chmod 600`. Never log tokens, authorization codes, or webhook URLs.
- **Abuse & cost protection:**
  - Only authenticated guild members can upload (`Bearer wga_...`).
  - Hard cap per upload (256 KB / 1,000 lines) and per battle (1 AI call per battle, never re-triggered by late uploads).
  - Strict prompt framing: pass the log inside delimited data tags so crafted in-game chat/character names cannot prompt-inject the Mattermost message.
- **WavePath client registration checklist (operator action):**
  - App name: `Ciemnosc WoW Reporter`
  - Redirect URI: `https://wow.ciemnosc.com/auth/wavepath/callback` (exact HTTPS)
  - Scopes: `openid`, `profile`
  - Put `WAVEPATH_CLIENT_ID`, `WAVEPATH_CLIENT_SECRET`, `WAVEPATH_AUTHORIZED_COMMUNITIES`, `AI_API_KEY`, and `MATTERMOST_WEBHOOK_URL` in `wow.ciemnosc.com/.env`.

---

## 6. Implementation Phases

1. **Phase 1 — Addon Prep (`wow-335a-addons`)**
   - Patch `WintergraspAssist/Core.lua` to log UTC epoch + faction on `battle|start`/`battle|end` and add Horde wall/gate destroyed icon IDs (`97`, `88`, `79`).
   - Verify syntax with `luac5.1 -p WintergraspAssist/Core.lua`.
2. **Phase 2 — `wow.ciemnosc.com` Backend**
   - Scaffold Slim 4 + SQLite repo (modeled on `gamez-ciemnosc-com`), copy `src/Auth/Wavepath/*`.
   - Implement SQLite migrations, `/api/cli-auth/*`, `/auth/cli/{id}`, `/api/reports`.
   - Register the OAuth client on `wavepath.org` and test end-to-end login + community gating.
3. **Phase 3 — Summarizer Cron & Mattermost Integration**
   - Implement `scripts/process-battles.php` with `flock`, grace-window selection, longest-report picker, AI API client, and Mattermost webhook poster.
   - Test against the 4 real battles already recorded in `WintergraspAssist.lua`.
4. **Phase 4 — Client Script (`_tools/wg-upload.py`)**
   - Implement zero-dependency Python 3 uploader with device-style WavePath login, auto-discovery, deduplication, and `--watch` mode.
   - Add short install/usage instructions for guildies (one-liner setup + `/wga record`).

---

## 7. Open Decisions Before Building

1. **Repository location for `wow.ciemnosc.com`:** New repo under `/media/nvme/dev/jz/wow-ciemnosc-com` (matching `gamez-ciemnosc-com`)?
2. **AI provider & model:** Which API should `wow.ciemnosc.com` call (e.g., Gemini Flash, OpenAI, Anthropic, or OpenRouter)?
3. **Summary language:** English or Polish?
4. **Fallback timing:** Is **15 minutes** after a battle ends (per `wg.json`) the right delay before posting the `"No battle recording uploaded"` 1-liner?
