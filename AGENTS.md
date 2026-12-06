# AGENTS.md — Notes for Codex working in this repo

This file captures context that isn't obvious from the code: architectural choices, where the seams are, conventions to preserve, and things that have burned us before. Read this before making non-trivial changes.

## What Prospero is

A reverse weather forecaster. Users define **activity patterns** (a set of weather + tide + time-of-day constraints plus a duration). Prospero scans a 14-day forecast and reports windows that satisfy the pattern, each tagged with a quality score 0–1. The calendar view renders these as colored bars — one track per day, hours across.

See `README.md` for the user-facing overview.

## Stack

- Swift 6.2, strict concurrency
- Hummingbird 2 + Plot (HTML DSL) + HTMX
- Fluent ORM — PostgreSQL in prod, SQLite in dev
- `hummingbird-auth` (passkeys, sessions, invitations, admin, masquerade) — sibling repo at `/Volumes/Campfire/Projects/hummingbird-auth`
- `plot-htmx` (HTMX attributes for Plot) — sibling repo

## Code layout

```
Sources/Prospero/
  Application.swift            — @main, subcommands (serve/migrate/invite), DI wiring
  AppRequestContext.swift      — conforms to AuthRequestContextProtocol
  ErrorLoggingMiddleware.swift
  Models/
    ProsperoUser.swift         — conforms to AuthUser
    ActivityPattern.swift      — the core domain model
  Migrations/                  — app-owned schema (auth migrations come from the library)
  Routes/
    PatternRoutes.swift        — CRUD for activity patterns
    ForecastRoutes.swift       — ad-hoc forecast (legacy / single-pattern)
    CalendarRoutes.swift       — /calendar, multi-pattern 14-day view
  Services/
    OpenMeteoClient.swift      — hourly forecast fetch
    TideClient.swift           — NOAA CO-OPS 6-minute harmonic predictions
    PatternMatcher.swift       — sliding-window scoring algorithm
    ForecastAssembler.swift    — orchestrates weather + tide + matcher
    HuePlacer.swift            — OKLCH color assignment + quality-modulated chroma
    PatternHueService.swift    — re-balances hues when the pattern set changes
  Views/                       — Plot components; PageLayout is the outer shell
  Static/                      — CSS, static JS (htmx.min.js)
```

## Architectural seams

### Auth is a library, not app code

All passkey / session / invitation / admin / masquerade logic lives in `hummingbird-auth`. This app:

1. Defines `ProsperoUser : AuthUser` (Fluent model)
2. Defines `AppRequestContext : AuthRequestContextProtocol`
3. Calls `installAuthRoutes`, `installProfileRoutes`, `installAdminRoutes` in `Application.swift`
4. Wraps library Views in `PageLayout` (the shared Plot component)

**Don't** reach into the auth library to special-case Prospero. If a feature needs an app-level hook, add it to the library's callbacks / configuration, not a Prospero-specific branch. Life Balance also consumes this library.

### Context hierarchy

- `AppRequestContext` — base request context. `user` is optional.
- `AuthenticatedContext<AppRequestContext>` — used for the `authed` route group. `user` is non-optional.
- `AdminContext<AppRequestContext>` — used for admin routes. `user` is non-optional and `isAdmin`.

Route groups pick the right context; handlers just read `context.user`.

### View layer

`PageLayout` conforms to `ResponseGenerator`, so handlers can `return PageLayout(...) { … }` directly — no explicit `.html.render()` call. Library views (`LoginView`, `RegistrationView`, `ProfileView`, `AdminUsersView`, `AdminInvitationsView`) are embedded inside Prospero's `PageLayout` via closure callbacks passed to the library's route installers.

## Data flow: calendar view

1. `CalendarRoutes` loads the user's patterns.
2. For each pattern, concurrently (`TaskGroup`) fetch Open-Meteo hourly forecast + NOAA tide series.
3. `PatternMatcher` slides a window of `durationHours` across the series, scoring each position 0–1.
4. Connected qualifying hours are merged into `CalendarWindow`s.
5. `CalendarView` renders 14 day rows, bars positioned by start/end fraction within the day, color = `HuePlacer.goalColor(hue:quality:)` (OKLCH, chroma scaled quadratically by quality).
6. Info cards show on hover **and** `:focus` / `:focus-within` (bars have `tabindex="0"` so touch devices can tap to focus).

## Color system (HuePlacer)

Each pattern gets a hue angle (0..<360). Hues are re-balanced when patterns are added/removed to maximize angular separation (binary search + greedy). A user can pin a pattern's hue via `isHueFixed`.

Colors are **OKLCH**:
- Legend / bar base: `goalColor(hue:)` — 65% L, 0.18 chroma
- Quality-modulated bar: `goalColor(hue:quality:)` — 85% L, chroma ramps quadratically `0.01 → 0.18`

The quadratic ramp + fixed 85% lightness was tuned so black text reads on every bar and the perceptible difference between Fair/Good/Excellent is visible. Don't switch to linear chroma without reconsidering text legibility.

## Conventions to preserve

- **Swift 6 strict concurrency** — no `Sendable` warnings. Library models are `@unchecked Sendable` where Fluent requires it.
- **All colors in OKLCH.** CSS (`Sources/Prospero/Static/styles.css`), inline styles generated from Swift, and any new color literals should use `oklch(...)` — not hex, `rgb()`, `rgba()`, or named colors. Alpha goes in the slash form: `oklch(L C H / A)`. The one exception is the vendored `leaflet.css` / `leaflet.js`, which we don't modify.
- **Base64 normalization at storage boundaries.** `swift-webauthn` mixes base64 and base64url between registration and authentication. The library handles this; don't add new WebAuthn code without `normalizeToBase64URL()` at every field write.
- **CSRF tokens on state-changing library forms.** PageLayout's masquerade form already wires this from `PageContext`. New POST endpoints that mutate user state should follow the same pattern.
- **Cookie path scoping.** Prospero is designed to coexist with other apps on one domain behind a reverse proxy. `SessionConfiguration` uses the default path — don't harden it to `/` without thinking about collisions.
- **Empty form fields → nil, not 0.0.** Optional Doubles on `ActivityPattern` are decoded from `String?` and parsed manually. Don't change them to `Double?` with auto-decoding — empty strings crash the decoder.
- **No multi-statement switches in `@ComponentBuilder`.** Swift 6 generics can't handle it. Use ternaries or compute the value first.

## Things that have burned us

- **`AuthRedirectMiddleware` redirecting API calls.** It now checks `Accept: application/json` and `Content-Type: application/json` before redirecting. If you see JSON API calls getting 302'd to `/login`, that's the check.
- **SQLite ALTER TABLE.** Use it sparingly — SQLite's ALTER is restricted. For new columns on existing tables, prefer adding to the base `Create…` migration if the schema hasn't shipped yet; otherwise write a proper add-column migration.
- **Three-way info card anchoring.** Calendar bars near the left or right edge overflow the viewport. Thresholds (currently `< 0.2` → left, `>= 0.65` → right, else center) were tuned by eye against real forecast data. Adjust if you add wider cards.
- **Generic closures nesting Decodable types.** Swift 6 can't always infer them. Move the struct to module scope if you hit `generic parameter could not be inferred`.

## Subcommands

- `prospero serve [--auto-migrate] [--base-path /prospero]` — web server. `--base-path` (or `PROSPERO_BASE_PATH`) mounts the app under a path prefix for path-based reverse-proxy sharing; defaults to `/`.
- `prospero migrate [--revert]` — schema
- `prospero invite --email … --expires-days N --base-url …` — produce an invitation URL

## Mount-path mechanics

When `--base-path /prospero` is set:

- `normalizeMountPath` produces `""` for root or `"/prospero"` (leading slash, no trailing).
- The normalized path is written back to `PROSPERO_BASE_PATH` so `AppRequestContext.mountPath` — a computed property — reads it.
- All app routes are registered on `app = router.group(RouterPath(mountPath))`, so `/patterns` at root becomes `/prospero/patterns`.
- Library route installers compose automatically: `installAuthRoutes(on: app, …)` lands auth routes at `/prospero/auth/…` because Hummingbird's `RouterGroup` prepends the outer path. `installProfileRoutes` and `installAdminRoutes` do the same.
- Admin handlers' internal redirects use `context.mountPath` (which `AuthenticatedContext`/`AdminContext` copy through) to stay inside the app.
- `FileMiddleware` takes `urlBasePath: mountPath` so `/prospero/styles.css` resolves to the file named `styles.css` in the static bundle.
- `SessionConfiguration.cookiePath` is set to the mount path, scoping the session cookie so siblings on the same domain don't see it.
- `AuthConfiguration.pathPrefix` / `.loginPagePath` / `.invitePagePath` carry the mount path, so anything reading them (notably `AuthRedirectMiddleware`) produces full-path redirects.
- `/healthz` is **outside** the mount path — probes don't need to know where the app is mounted.
- Views use the top-level `mountURL(_:)` helper to build href/action attributes.

First registered user is automatically promoted to admin — this makes bootstrap painless. Don't "fix" it unless you also build a first-run admin setup flow.

## Sibling projects

- **Life Balance** (`/Volumes/Campfire/life-balance`) — older, more mature HB2+HTMX app; still the canonical reference for library patterns. Consumes the same `hummingbird-auth` library.
- **Looseleaf** — older, less mature. Don't model new work on it.

## Deployment

Linode Kubernetes (`kubectl --context pc`). Shares a domain (`propercourse.app`, `proper-course.app`, `proper-score.app`) and a TLS cert (`proper-course-tls`) with `course-server` (ProperCourse) and `eyc-weather` via nginx-ingress path-based routing. Shares the PostgreSQL pod in the `life-balance` namespace (`postgres.life-balance.svc.cluster.local:5432`) — cost constraint, can't afford per-app block-storage PG.

**Layout:**

```
k8s/
  base/                        — shared deployment + service
    deployment.yaml            — app container, /healthz probes, envFrom config+secrets
    service.yaml               — ClusterIP 80 → 8080
    kustomization.yaml
  overlays/
    dev/                       — docker-desktop cluster, host=localhost, path=/prospero
      configmap.yaml           — PROSPERO_BASE_PATH=/prospero, RP_ID=localhost
      ingress.yaml             — nginx ingress alongside existing drupal6/registrar apps
      secrets.yaml.template    — 1Password op:// refs; `inject-secrets.sh dev` produces secrets.yaml
      kustomization.yaml
    prod/                      — pc cluster, three domains, path=/prospero
      configmap.yaml           — PROSPERO_BASE_PATH=/prospero, RP_ID=propercourse.app
      ingress.yaml             — three hosts → /prospero, shared proper-course-tls
      secrets.yaml.template    — 1Password op:// refs; `inject-secrets.sh prod` produces secrets.yaml
      kustomization.yaml       — image tag pinned here; bumped by scripts/release.sh
```

Dev mirrors prod (same mount path, same ingress pattern) so bugs show up in dev before hitting prod. The only differences are the domain, the WebAuthn RP ID, and the image tag.

**Scripts (in `scripts/`):**

- `bootstrap-database.sh [dev|prod]` — one-time: `exec` into the shared postgres pod and create the `prospero` role + database. Password pulled from 1Password.
- `inject-secrets.sh [dev|prod|all]` — `op inject` the `*.template` files to produce gitignored `secrets.yaml` files.
- `deploy-dev.sh` — build image, apply dev kustomization, rollout. Log to `logs/deploy-dev.log`.
- `bump.sh [major|minor|patch]` — update image tag in prod kustomization.
- `build-production-image.sh` — multi-platform buildx (amd64 + arm64), push to Docker Hub.
- `release.sh [major|minor|patch]` — bump + build + apply + rollout + git commit/tag/push. Reverts the version bump on build failure.

**Invariants / conventions:**

- Prospero runs in the `default` namespace on both clusters (same as course-server / eyc-weather / drupal6). Services referenced by an ingress must be in the same namespace as the ingress.
- `/healthz` is always at the domain root (not under the mount path) so readiness/liveness probes don't depend on config.
- `secrets.yaml` is never committed; only `secrets.yaml.template` with 1Password references.
- The shared Postgres pod is accessed over its ClusterIP service, not via a sidecar or port-forward.

## Memory / user preferences

- Commit when a feature is done, not after every tweak.
- User tests on desktop; phone testing happens post-deploy.
- Focus on Swift-native idioms and Hummingbird 2 patterns; don't suggest Vapor-specific approaches.

<!-- BEGIN BEADS INTEGRATION v:1 profile:minimal hash:46cd31e7 -->
## Beads Issue Tracker

This project uses **bd (beads)** for issue tracking. Run `bd prime` to see full workflow context and commands.

### Quick Reference

```bash
bd ready              # Find available work
bd show <id>          # View issue details
bd update <id> --claim  # Claim work
bd close <id>         # Complete work
```

### Rules

- Use `bd` for ALL task tracking — do NOT use TodoWrite, TaskCreate, or markdown TODO lists
- Run `bd prime` for detailed command reference and session close protocol
- Use `bd remember` for persistent knowledge — do NOT use MEMORY.md files

**Architecture in one line:** issues live in a local Dolt DB; sync uses `refs/dolt/data` on your git remote; `.beads/issues.jsonl` is a passive export. See https://github.com/gastownhall/beads/blob/main/docs/core-concepts/sync-concepts.md for details and anti-patterns.

## Agent Context Profiles

The managed Beads block is task-tracking guidance, not permission to override repository, user, or orchestrator instructions.

- **Conservative (default)**: Use `bd` for task tracking. Do not run git commits, git pushes, or Dolt remote sync unless explicitly asked. At handoff, report changed files, validation, and suggested next commands.
- **Minimal**: Keep tool instruction files as pointers to `bd prime`; use the same conservative git policy unless active instructions say otherwise.
- **Team-maintainer**: Only when the repository explicitly opts in, agents may close beads, run quality gates, commit, and push as part of session close. A current "do not commit" or "do not push" instruction still wins.

## Session Completion

This protocol applies when ending a Beads implementation workflow. It is subordinate to explicit user, repository, and orchestrator instructions.

1. **File issues for remaining work** - Create beads for anything that needs follow-up
2. **Run quality gates** (if code changed) - Tests, linters, builds
3. **Update issue status** - Close finished work, update in-progress items
4. **Handle git/sync by active profile**:
   ```bash
   # Conservative/minimal/default: report status and proposed commands; wait for approval.
   git status

   # Team-maintainer opt-in only, unless current instructions forbid it:
   git pull --rebase
   bd dolt push
   git push
   git status
   ```
5. **Hand off** - Summarize changes, validation, issue status, and any blocked sync/commit/push step

**Critical rules:**
- Explicit user or orchestrator instructions override this Beads block.
- Do not commit or push without clear authority from the active profile or the current user request.
- If a required sync or push is blocked, stop and report the exact command and error.
<!-- END BEADS INTEGRATION -->

<!-- BEGIN BEADS CODEX SETUP: generated by bd setup codex -->
## Beads Issue Tracker

Use Beads (`bd`) for durable task tracking in repositories that include it. Use the `beads` skill at `.agents/skills/beads/SKILL.md` (project install) or `~/.agents/skills/beads/SKILL.md` (global install) for Beads workflow guidance, then use the `bd` CLI for issue operations.

### Quick Reference

```bash
bd ready                # Find available work
bd show <id>            # View issue details
bd update <id> --claim  # Claim work
bd close <id>           # Complete work
bd prime                # Refresh Beads context
```

### Rules

- Use `bd` for all task tracking; do not create markdown TODO lists.
- Run `bd prime` when Beads context is missing or stale. Codex 0.129.0+ can load Beads context automatically through native hooks; use `/hooks` to inspect or toggle them.
- Keep persistent project memory in Beads via `bd remember`; do not create ad hoc memory files.

**Architecture in one line:** issues live in a local Dolt DB; sync uses `refs/dolt/data` on your git remote; `.beads/issues.jsonl` is a passive export. See https://github.com/gastownhall/beads/blob/main/docs/core-concepts/sync-concepts.md for details and anti-patterns.
<!-- END BEADS CODEX SETUP -->
