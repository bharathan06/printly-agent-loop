# Running Printly Admin locally on Macserver

Tested on `develop` on 2026-12-04. No production secrets exist on this machine, and none are
needed. Everything below is local-only: never commit `configs/local.env`, never point anything at
Neon, Render or other production services.

Paths: `API=/home/bharathan/projects/printly-admin/printly-admin-api`,
`WEB=/home/bharathan/projects/printly-admin/printly-admin-web`.

| What | Where |
|---|---|
| Postgres 17 (Docker, `make db-up`) | `localhost:5432`, user/password `postgres`/`postgres`, DBs `printly_admin` and `printly_admin_test` |
| API (Go) | `http://localhost:8080` (`/healthz`, Swagger at `/api/docs`) |
| Web dev server (Vite, hot reload) | `http://localhost:5173`, the only origin the local API allows (CORS) |
| Web preview build (e2e specs) | `http://localhost:4173` |

**What this machine can't do.** There is no Android or iOS device, emulator or `adb`, no real
Google sign-in, and no access to the Render deployments. Headless Chromium (Playwright, with CDP)
is the only browser. A symptom that only shows on a phone, in another browser or in production
(for example how Android installs the PWA) can't be watched here. Reproduce the closest step you
can observe (CDP `Page.getInstallabilityErrors` / `Page.getAppManifest`, response headers, the
origin and port the app is served from), and use official docs or Chromium source to connect that
step to the reported symptom. Remember that `make phone` serves the app to the phone as
`http://localhost:5173` through `adb reverse`, not from a public origin.

**Inspect data directly:** `cd "$API" && docker compose exec -T postgres psql -U postgres -d printly_admin`.

**Shell state doesn't persist between your tool calls.** Prefix web commands with
`source /home/bharathan/projects/printly-admin/agent-loop/lib/dev-env.sh &&`. It loads Node 24
and works around this CPU's lack of AVX2 (without it, `knip` crashes with "Illegal
instruction"). It also supplies Chromium's libraries if the system packages aren't installed yet.

## 1. API

```sh
cd "$API"
make db-up                                   # Postgres in Docker; waits until healthy
APP_ENV=dev go run ./cmd/api -migrate-only   # apply migrations (idempotent)
docker compose exec -T postgres psql -U postgres -d printly_admin -c \
  "INSERT INTO admins.allowed_admins (email, display_name) VALUES ('local-admin@example.com','Local Admin') ON CONFLICT DO NOTHING;"
go build -o bin/api ./cmd/api                # bin/ is gitignored
(APP_ENV=dev nohup bin/api > /tmp/printly-api.log 2>&1 & echo $! > /tmp/printly-api.pid)
curl -s localhost:8080/healthz               # {"status":"ok"}
```

Config loads `configs/base.env` → `configs/dev.env` → `configs/local.env`. `configs/local.env`
already exists (gitignored) with the local DB URLs and a random `ADMINS_JWT_SECRET`. If it's ever
missing, recreate it:

```sh
cat > "$API/configs/local.env" <<EOF
DATABASE_URL=postgres://postgres:postgres@localhost:5432/printly_admin?sslmode=disable
DATABASE_MIGRATION_URL=postgres://postgres:postgres@localhost:5432/printly_admin?sslmode=disable
ADMINS_JWT_SECRET=$(openssl rand -hex 32)
EOF
```

### Signing in without Google

Real sign-in needs a Google account, which isn't available here. App tokens are HS256 JWTs
(`sub` = email) signed with `ADMINS_JWT_SECRET`, so mint one for the seeded admin:

```sh
TOKEN=$(/home/bharathan/projects/printly-admin/agent-loop/bin/dev-token.sh)   # local-admin@example.com
curl -s -H "Authorization: Bearer $TOKEN" localhost:8080/api/v1/admins/me
# {"displayName":"Local Admin","email":"local-admin@example.com"}
```

This is a test credential only. Never add a sign-in bypass to the code.

### Checks

```sh
cd "$API"
make test-unit     # fast, no Docker
make verify        # everything CI runs: fmt vet lint gitleaks vuln migrate-test test-unit stale-types docker-build
```

The first `make verify` installs golangci-lint and gitleaks into the gitignored `bin/`. The docker
build is slow on this machine (several minutes). `make generate` regenerates `api/types_gen.go`
from `api/openapi.yaml`. If you change the spec, also run `make gen-api` in the web repo.

## 2. Web

```sh
source /home/bharathan/projects/printly-admin/agent-loop/lib/dev-env.sh && cd "$WEB" && make install
```

The committed `.env` already points at `http://localhost:8080`, so you don't need a local env
file. If you need an override, use `.env.local` (gitignored).

Dev server against the local API (start the API first):

```sh
source /home/bharathan/projects/printly-admin/agent-loop/lib/dev-env.sh && cd "$WEB" && \
  (nohup corepack pnpm dev --port 5173 --strictPort > /tmp/printly-web-dev.log 2>&1 & echo $! > /tmp/printly-web-dev.pid)
curl -s -o /dev/null -w '%{http_code}\n' localhost:5173   # 200
```

Checks (the definition of done, F25):

```sh
source /home/bharathan/projects/printly-admin/agent-loop/lib/dev-env.sh && cd "$WEB" && make verify
```

That runs install, check-api, format-check, lint, typecheck, knip, jscpd, test-unit, build and
test-e2e. The e2e specs start their own `vite preview` on :4173 when none is running.

### Load the app signed in (headless Playwright)

The token lives in `localStorage["printly-admin-token"]`. Run the script from inside `$WEB` so it
resolves `@playwright/test`, and put it in a gitignored or temporary location (for example
`test-results/`), never in `src/` or `tests/`:

```js
// $WEB/test-results/smoke.mjs   (run: TOKEN=$(.../dev-token.sh) node test-results/smoke.mjs)
import { chromium } from "@playwright/test";
const browser = await chromium.launch();
const page = await browser.newPage();
await page.goto("http://localhost:5173/");
await page.evaluate((t) => localStorage.setItem("printly-admin-token", t), process.env.TOKEN);
await page.goto("http://localhost:5173/");
await page.waitForLoadState("networkidle");
console.log((await page.locator("body").innerText()).slice(0, 500));
await page.screenshot({ path: "test-results/smoke.png" });
await browser.close();
```

Expected on an empty database: the **Orders** screen with "No orders match your search."
and calls to `/api/v1/admins/me` and `/api/v1/orders`, both 200. Without a token you get the
login screen.

## 3. Stop

```sh
kill "$(cat /tmp/printly-web-dev.pid)" 2>/dev/null
kill "$(cat /tmp/printly-api.pid)" 2>/dev/null
cd "$WEB" && make down        # stops a `make up` preview server, if any ("Error 127 (ignored)" = no adb; harmless)
cd "$API" && make down        # stops Postgres, keeps its data
```

Never run `make reset-db` (it wipes the volume; owner only, B65).

## 4. Before you finish

`git status --porcelain` must be empty in both repos once you're back on `develop`. Local files
(`configs/local.env`, `bin/`, `node_modules`, `test-results/`) are gitignored. Don't leave
anything else behind, because the next run refuses to start while a tree is dirty.
