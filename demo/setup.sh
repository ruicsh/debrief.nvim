#!/usr/bin/env bash
# Build the throwaway repository the demo GIF records against.
#
#   demo/work/acme-api   a small TypeScript service on feature/retries:
#                        src/api.ts modified in the working tree, src/db.ts
#                        staged with a retry loop.
#
# The agent's tour of that round is generated below into
# demo/work/demo-tour.json, outside the store. demo/simulated-agent.lua
# (loaded by demo/run.sh) installs a demo `request.sink` that writes it to
# debrief's per-branch store a few seconds after `:Debrief request`, so the
# recording shows the waiting HUD and the arrival without a live agent.
#
# Re-running resets the repo and drops any tour recorded against it, so the
# recording always starts from the same state. Generated, gitignored.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$here/work/acme-api"

# debrief.nvim keys its store by a hash of the repository's root commit plus
# the branch (lua/debrief/tour.lua). The demo repository is rebuilt below
# with a fresh root commit, so capture the previous one first: its hash names
# the store file a previous take left behind.
prev_root=""
if [ -d "$repo/.git" ]; then
  prev_root="$(git -C "$repo" rev-list --max-parents=0 HEAD 2>/dev/null | head -n 1 || true)"
fi

rm -rf "$repo"
mkdir -p "$repo/src"
cd "$repo"

git init -q -b main
git config user.email "dev@acme.test"
git config user.name "Dev"

cat > src/api.ts <<'EOF'
import { fetchJson } from "./http";
import type { Order, User } from "./types";

const BASE_URL = "https://api.acme.dev/v1";

export async function getUser(id: string): Promise<User> {
  const res = await fetch(`${BASE_URL}/users/${id}`);
  const data = await res.json();
  return data;
}

export async function listOrders(userId: string): Promise<Order[]> {
  const res = await fetch(`${BASE_URL}/orders?user=${userId}`);
  const data = await res.json();
  return data.orders;
}
EOF

cat > src/db.ts <<'EOF'
import { pool } from "./pool";

type Row = Record<string, unknown>;

export async function query(sql: string, params: unknown[] = []): Promise<Row[]> {
  const res = await pool.query(sql, params);
  return res.rows;
}
EOF

cat > src/http.ts <<'EOF'
export async function fetchJson(url: string) {
  const res = await fetch(url);
  return res.json();
}
EOF

cat > package.json <<'EOF'
{
  "name": "acme-api",
  "private": true,
  "type": "module",
  "scripts": {
    "test": "node --test"
  }
}
EOF

git add -A
git commit -qm "feat: add the orders endpoints"

# The round is on this branch: staged retry loop, unstaged endpoint changes.
git checkout -q -b feature/retries

cat > src/db.ts <<'EOF'
import { pool } from "./pool";

type Row = Record<string, unknown>;

const ATTEMPTS = 3;
const BACKOFF_MS = 50;

export async function query(sql: string, params: unknown[] = []): Promise<Row[]> {
  let lastError: unknown;
  for (let attempt = 0; attempt < ATTEMPTS; attempt++) {
    try {
      const res = await pool.query(sql, params);
      return res.rows;
    } catch (err) {
      lastError = err;
      await sleep(BACKOFF_MS * 2 ** attempt);
    }
  }
  throw lastError;
}
EOF

git add src/db.ts

cat > src/api.ts <<'EOF'
import { fetchJson } from "./http";
import type { Order, User } from "./types";

const BASE_URL = "https://api.acme.dev/v1";

export async function getUser(id: string): Promise<User> {
  const res = await fetch(`${BASE_URL}/users/${id}`);
  const data = await res.json();
  return data;
}

export async function listOrders(userId: string, status?: string): Promise<Order[]> {
  const query = status ? `?user=${userId}&status=${status}` : `?user=${userId}`;
  const res = await fetch(`${BASE_URL}/orders${query}`);
  const data = await res.json();
  return data.orders;
}

export async function cancelOrder(orderId: string): Promise<void> {
  const res = await fetch(`${BASE_URL}/orders/${orderId}`, { method: "DELETE" });
  if (!res.ok) {
    throw new Error(`cancel failed: ${res.status}`);
  }
}
EOF

# Drop any store from a previous take for this repository (keyed by its
# previous and this run's root commits: lua/debrief/tour.lua, sha256 of the
# root commit, first 16 hex digits, plus the sanitized branch), so the
# recording starts with no tour to load. Then generate this take's tour
# into the holding file the simulated agent copies into the store.
store="$HOME/.local/share/nvim/debrief"
root_commit="$(git rev-list --max-parents=0 HEAD | head -n 1)"
for key in $(python3 -c 'import hashlib,sys
for s in sys.argv[1:]:
    if s: print(hashlib.sha256(s.encode()).hexdigest()[:16])' "$prev_root" "$root_commit"); do
  rm -f "$store/$key-feature_retries.json"
done

holding="$here/work/demo-tour.json"
mkdir -p "$(dirname "$holding")"
python3 - "$repo" "$(git rev-parse --short HEAD)" "$holding" <<'PY'
import json
import sys
import time

repo, head, holding = sys.argv[1:4]
tour = {
    "timestamp": int(time.time()),
    "repo": repo,
    "branch": "feature/retries",
    "head": head,
    "title": "Retries and order cancellation",
    "summary": "listOrders filters by status, cancelOrder is new, and db queries retry with backoff.",
    "steps": [
        {
            "file": "src/api.ts",
            "line": 12,
            "end_line": 17,
            "why": "Entry point: listOrders gains an optional status filter, threaded into the request URL.",
        },
        {
            "file": "src/api.ts",
            "line": 19,
            "end_line": 24,
            "why": "New endpoint: cancelOrder DELETEs the order and throws on a non-ok response.",
        },
        {
            "file": "src/db.ts",
            "line": 10,
            "end_line": 13,
            "why": "Core logic: query retries the pooled query, returning on the first success.",
        },
        {
            "file": "src/db.ts",
            "line": 14,
            "end_line": 19,
            "why": "Backoff: a failed attempt waits BACKOFF_MS * 2 ** attempt; the last error is rethrown.",
        },
    ],
}
with open(holding, "w") as f:
    json.dump(tour, f, indent=2)
    f.write("\n")
PY

echo "demo repo ready: $repo"
