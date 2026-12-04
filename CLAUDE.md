# Cortex — Agent Instructions

## First thing every session

1. Run `index_status` against the cwd. If the repo is not indexed, run
   `index_repository` before any code exploration — without an index the
   Cortex read tools return empty.
2. After a non-trivial commit on a code file, run `detect_changes` and then
   incremental `index_repository` to keep the graph current.

The SessionStart hook (`hooks/check-index.sh`) prints the current index
state and the repo path; act on it. If the checkout is unindexed, this same
hook also kicks off a detached first `cortex index` for it automatically —
this is the more visible of the plugin's two auto-index points (the other is
the retrieval gate below); both share one opt-out (`CORTEX_AUTO_INDEX=0`) and
one denylist (`hooks/lib/auto-index-denylist.sh`) that skips junk/vendored/
eval-clone trees (`.tmp`, `node_modules`, `vendor`, `dist`, `build`, `.cache`)
so a session started inside one of those never spawns an index there.

## Tool routing — READ THIS BEFORE REACHING FOR GREP OR READ

| If you want to… | Use | Not |
|---|---|---|
| Find a function/class/route by name | `search_graph(name_pattern="…")` | `Grep`, `Glob` |
| Read source for a known symbol | `get_code_snippet(qualified_name="…")` | `Read`, `cat`, `head` |
| Get full context for a symbol (code + callers + callees + decisions + commits) | `context_pack(qualified_name="…")` | 3–4 separate calls |
| Find who calls X / what X calls | `trace_path(function_name, mode="callers"\|"calls")` | `Grep` for call sites |
| Understand project shape | `get_architecture(aspects=…)` | manual `ls`/`find` |
| Text search across code with structural annotation | `search_code(pattern="…")` | `Grep` |
| Complex graph query | `query_graph(query=Cypher)` | grep + manual joins |
| Check why code looks the way it does | `decision({action:"why", qualified_name:"…"})` | guessing |
| What changed since a ref/date/decision | `changes_since(since="…")` | git spelunking |
| Find decisions across ALL repos | `decision({action:"search", cross_repo:true})` | per-repo searches |

Finding a symbol is a **ladder** — descend only when the rung above came
back empty: `search_graph`/`trace_path`/`get_code_snippet` → `search_code`
→ `Grep`/`Glob`/`Read`. A `search_graph` miss is not proof the symbol is
absent: the graph holds named definitions, and a shape it carries no node
for reads exactly like one that does not exist, so `search_code` is the
next call. Fall back to `Grep`/`Glob`/`Read` only when the target is a
non-code file (config, JSON, Markdown, log), code Cortex never indexed
(`node_modules/<pkg>`, build output, anything gitignored or hidden —
`search_code` cannot reach it either; give grep that directory as its path
argument), or you need a regex feature `search_code` doesn't support.

An empty result is **not** a staleness signal — staleness has its own, the
`⚠ cortex freshness` line (see below). With no such line the graph considers
itself current, so an empty response is unlikely to be fixed by reindexing.
Treat that as best-effort rather than a guarantee: `CORTEX_FRESHNESS=0`
switches the signal off, and the dirty-tree check cannot see a re-edit of an
already-modified file.

### Hook-enforced, not advisory

On an indexed repo, a `PreToolUse` hook ([hooks/prefer-cortex.sh](hooks/prefer-cortex.sh))
**blocks code-targeted searches** (`Grep`/`Glob` over code; `Bash`
`grep`/`rg`/`git grep`/etc.) and the denial text names the Cortex tool to
re-issue with. Non-code-scoped searches, pipe filters (`ps aux | grep node`),
and searches whose **target repo** is unindexed pass through — the gate keys
on the search target, not the cwd, and an unindexed sibling repo triggers a
detached background `cortex index` for it (opt out: `CORTEX_AUTO_INDEX=0`).
Inside an indexed repo the gate also judges **each path the search names**:
one that is gitignored, hidden (a dot-path, which `search_code`'s ripgrep
skips), or under which the graph holds no file (the indexer's skip-list, a
`.cortexignore`), passes — `node_modules/<pkg>`, `out/` and vendored trees are
greppable, because `search_code` cannot reach them. A search is denied when any
place it can reach is indexed code, and **what the gate cannot read, it gates**
wherever the cwd (or the cwd the search ran from) is in an indexed checkout:
an unquoted variable or `$( )` anywhere in the search, a program run from an
expansion (`$RG x src`), a launcher that moves the search (`git -C`, `env -C`),
an `xargs` not fed by a lister it judged, a `cd` that may not have run (after
`&&`/`||`, inside an `if` or a loop), a script a shell runs that it cannot read
(`… | bash`), a quote that never closes, an empty graph or a WAL it could not
read. In an unindexed checkout or no repo at all, such a search passes. A
directory that holds an indexed checkout or a symlink into indexed code (a
workspace package under `node_modules`) within three levels is denied
wherever the search runs, and a path that climbs (`*/../..`, `{pkg,..}`, `.*`)
is judged at the highest directory it can reach. Nested commands are read in
their own right — a `$( )`, a here-doc piped into a shell, a `sh -c` script,
`env -S`, `watch`, an `eval`, a `trap` action, `flock -c`, a script file
`bash` or `source` runs, a function body (a later `cd` gates, since a call
from there searches elsewhere) — while a here-doc written to a file, a commit
or a non-shell pipe is data, and so is any quoted argument (a sed address, a
PR body). A search is judged by what it walks: `rg x < /dev/null` walks the
cwd. Scope comes from what the search names — a non-code file operand, a
`--glob`/`--include` or a known non-code `--type` over a directory (never over
a file named outright; several globs are a union, a brace group counts by
every word, `*.conf*` is not non-code, `--type-add` makes every type code), a
feeding lister whose own scope is non-code (`find -name`, `rg --files -g`,
`ls *.md`) — not from anywhere in the command line.
The `cortex:grep-ok` token no longer authorizes: it returns `ask`, so **the
user** approves a raw grep, never the agent itself. Denial text never mentions
the token — advertising the bypass at the moment of denial is what taught the
habit.

**A worktree is judged on its own index — gate and reads agree.** The gate
resolves its target on the **checkout axis** (`--show-toplevel`, the shell
mirror of `worktreeRoot`), so a linked worktree with no `.cortex/db` of its
own reads as *unindexed* and the grep **passes through**. It no longer
collapses onto the main checkout, and the earlier asymmetry — where the gate
could deny a grep on the strength of the main checkout's index while the
worktree itself had none — is gone.

That pairing is load-bearing, not incidental. Reads in an unindexed checkout
**refuse** (`WorktreeIndexPendingError` while a background index is in flight,
`RepoNotIndexedError` otherwise) rather than quietly serving another
checkout's graph. If the gate still blocked greps on the main checkout's
index, an agent in a fresh worktree would have *neither* a working read nor a
permitted search. Gate scoping and strict reads must therefore stay on the
same axis: change one and you must change the other.

Degrade-safe where it cannot run at all — no `jq`, no payload, an unindexed
repo, a command that runs no search tool: it allows. Fail-closed where it can:
a search it could not read on an indexed repo is denied, as every unscoped
search was before targets were judged. Loads at session start. Rationale:
decisions `D-sq61`, `D-mmtb`, `D-7ca7` (and `D-b248`, superseded by the
two-axis model — see
[graph-storage.md](docs/architecture/graph-storage.md#two-axes)).

### Freshness signal — trust the graph, don't pre-emptively grep

Every Cortex read tool carries a freshness verdict: `fresh` (trust fully),
`stale:dirty`/`stale:commits`/`stale:both` (tree/HEAD moved since last index),
`empty` (degraded DB), `unknown` (pre-freshness index). A `stale`/`empty`
signal means **reindex** (`index_repository`), never "fall back to grep."
Auto-refresh runs at SessionStart and after every `git commit`; the staging-
build + transactional-publish write path makes mid-session refresh safe. See
[docs/architecture/graph-storage.md](docs/architecture/graph-storage.md).
Gates: `CORTEX_FRESHNESS=0` (signal), `CORTEX_AUTO_REFRESH=0` (refresh).

Auto-refresh needs a working CLI, and the hooks find it as `$CORTEX_BIN` →
plugin `bin/cortex` → `PATH`, never the open repo's own `./bin/cortex`
(`hooks/lib/resolve-cortex-bin.sh`; Mesh pins its sidecar through
`CORTEX_BIN`). A `⚠ cortex CLI broken|unavailable` banner line, or
`Index state: indexed (unverified — …)`, means **nothing is checking or
refreshing the graph this session**: refresh with `index_repository`
yourself, and tell the user so the CLI gets fixed.

### Source-drift signal — is this CHECKOUT current?

Freshness answers "is the index current for this checkout?". It says nothing
about whether the **checkout** is current for its base. A `⚠ cortex source
drift` line means this worktree is far enough behind `origin/main` (or its
upstream) to matter — the answers you are reading may be true of a tree nobody
ships from. The remedy is `git fetch` + rebase/merge, **never reindex**.

**An absent line is not a clean bill of health.** The signal is silent whenever
git cannot resolve a base ref (no upstream, no `origin/HEAD`, no remote), and
silence is never a reassurance — it never reports "current" off a failed git
call. It is also silent below its thresholds: `CORTEX_SOURCE_DRIFT_COMMITS`
(default 25) **or** `CORTEX_SOURCE_DRIFT_DAYS` (default 7) trips it.

On demand: `cortex source-drift` (silent unless behind; needs no index, so it
answers on an unindexed checkout where `cortex freshness` cannot). Also fires
once at SessionStart. Gate off: `CORTEX_SOURCE_DRIFT=0`. Details:
[source-drift.md](docs/architecture/source-drift.md).

### Briefing signal — study-time pre-edit context

`get_code_snippet`/`trace_path` add a briefing headline when the symbol is
*gated* (decision-governed, or blast radius above `CORTEX_BRIEF_FANOUT`,
default 12): governing decision + reconciliation verdict + caller count. A
`partial`/`drift`/`unreconciled` verdict = read the decision before editing.
On demand: `cortex brief <path-or-qn>`. Gate off: `CORTEX_BRIEF=0`.

### Staleness signal — authored content whose basis moved

Every index runs a **staleness sweep** over decisions and todos, comparing each
row's stored reference point (`basis_hash`, captured when it was authored)
against its governed source now. Three populations, three treatments: rows with
**no reference point** (`basis_hash IS NULL` — everything authored before 2.1.0)
are **counted, never itemized**; rows whose **basis moved** or whose **verdict
went stale** are itemized, but only when their governed files changed since the
last index. Everything else is counted as `outstanding`.

Surfaced three ways from one computation: a bounded `cortex index` line, the
SessionStart headline (`cortex staleness`), and — the one that matters — a
`⚠ basis moved` line on the study-time briefing, which re-fires on every read
until the row is judged. A `match` verdict whose basis moved still escalates:
that row reads clean while being wrong.

**The output is a queue of questions, never findings.** `equal` is sound;
`differs` proves nothing (a reformat fires as hard as a real shift). The remedy
is always a judgment — `decision({action:"reconcile"})` or
`todo({action:"transition"})` — **never a deletion**. The sweep itself mutates
no row of any kind. NULL is *unknowable*, not *unchanged*, and is never
backfilled.

Gate: `CORTEX_STALENESS=0`. Details:
[staleness-detection.md](docs/architecture/staleness-detection.md).

### Graph-quality signal — how much of the call graph is a guess

Every index labels each call edge `resolved`, `likely`, `name guess` or
`unscored`, finds **suspect hubs** (repo functions that built-in methods bind
to by name), and judges the graph `ok`, `degraded` or `poor` in
`.cortex/quality.json`. It is silent when `ok`. Otherwise you see a `⚠ graph
quality` block in the index output and a `⚠ cortex quality` line at
SessionStart; on demand, run `cortex quality [--json]`.

A `degraded`/`poor` verdict means **treat callers/callees as hints and confirm
with `search_code`**. It does **not** mean reindex, because the same tree
yields the same graph. Gate: `CORTEX_QUALITY=0`. Release gate:
`npm run eval:gate`. Details:
[graph-quality.md](docs/architecture/graph-quality.md).

### Architecture hotspots — ranked-by-risk modules

`get_architecture(aspects=["hotspots"])` returns `{ project, hotspots:
HotspotArea[] }` — source modules ranked by a composite **`score`** (0–100)
that blends three signals, each max-normalized across the modules then
weighted-summed (equal weight by default): **external inbound fan-in**
(`in_edges` — distinct CALLS/IMPORTS callers from outside the module,
dependency risk), **`governing_decisions`** (distinct active decisions
governing refs in the module), and **`open_todos`** (distinct non-terminal
todos governing refs in the module). This surfaces both *dependency* hotspots
(much depends on it) and *attention* hotspots (much governance / open work
lives there). `nodes` is a display annotation only, not scored. It's computed
TS-side (no indexer round-trip). Other aspects (`all`/`structure`/…)
still route to the indexer unchanged. Use it before touching a module you
don't know well — a high fan-in module is the one most apt to break other
things.

The same ranking is available from the CLI: `cortex code arch --hotspots`
prints the ranked table, and `cortex code arch --headline` prints the bounded
(≤8-line) onboarding summary (scale + top hotspots + entrypoints) — empty on
an empty graph. The onboarding headline also fires **once per session** from
the SessionStart hook (session-id-sentinel-gated, inside the `CORTEX_BRIEF`
block); set `CORTEX_ONBOARD=0` to disable it.

## MCP tool routing — always pass repo_path

Every Cortex MCP tool **requires an absolute `repo_path`** naming the git
root the call is about (exceptions: `list_projects`, `delete_project`). For
multi-repo work pass the path of the repo the call is *about*, not the cwd.
Error shapes (`MissingRepoPathError`, `RepoNotIndexedError`,
`PathNotFoundError`, `NotAGitRepoError`) carry an `available_projects`
payload or the inferred `gitRoot` so you can re-issue without a second
lookup — full contract in [docs/mcp-tools.md](docs/mcp-tools.md).

## Decision capture — when to use it

Capture a decision **proactively** when:
- You picked one library / pattern / approach over another and the choice wasn't obvious
- You introduced or changed a public API contract
- You merged a non-trivial branch (anything not pure docs/typo)
- You found a latent bug and chose a specific fix shape over alternatives
- You changed a default that affects behavior on real workloads

The shape:

```
decision({ action: "search", query: "…" })   # check for duplicates first
decision({ action: "create", title, description, rationale, alternatives, governs: ["path/or/qn"] })
decision({ action: "link", decision_id, target, relation: "GOVERNS" })
```

Before modifying existing code, check `decision({action:"why", qualified_name})`.
If your change contradicts a governing decision, either update the decision
(with reasoning) or reconsider the change.

## Decision reconciliation

Drift detection hashes the **current working tree** of governed files, so
in-session edits flip a governed decision stale-pending before any commit.
When drift is flagged, judge whether the decision's prose still matches the
code and record `decision({action:"reconcile", decision_id, verdict})` with
`match`/`partial`/`drift`; `decision({action:"pending"})` lists the backlog.
Reconciliation is always on — the `CORTEX_RECONCILE` flag has been removed. A
`match` verdict is refused while any governed ref is missing or unresolvable
(named in the error); use `partial`/`drift` instead, or fix the decision's
`governs` list. Full flow in [docs/mcp-tools.md](docs/mcp-tools.md).

## Storage — the one gotcha plus pointers

The durable decisions/todos store lives **out of the repo** at
`~/.cortex/<repoId>/decisions.db` (repoId from committed `cortex.json`; all
worktrees/clones share it). ⚠️ **Never inspect decisions via raw `sqlite3`
on the in-repo `.cortex/decisions.db`** — that's the stale legacy migration
source. Use the MCP decision tools, or sqlite the `~/.cortex/<repoId>` path.
Decision links use string qualified-names/paths (not graph node IDs); PR
links key on PR number. Details:
[docs/architecture/decisions-storage.md](docs/architecture/decisions-storage.md).

The canonical **graph** store is `<repo>/.cortex/db` (derived, fully
replaceable by reindex; decisions survive every indexing operation). Repo
enumeration lives in a machine-wide registry under the XDG data home.
Details + read/write path resolution:
[docs/architecture/graph-storage.md](docs/architecture/graph-storage.md).
Root derivation is two independent axes — a checkout axis (`worktreeRoot`,
which graph paths use) and a repo-identity axis (`mainWorktreeRoot`, which
decisions use); a linked worktree now gets its own graph store instead of
collapsing onto the main checkout. See
[graph-storage.md#two-axes](docs/architecture/graph-storage.md#two-axes).

The native **indexer** is a prebuilt binary fetched at `npm install` from
the separate cortex-indexer repo (pinned by `CORTEX_INDEXER_VERSION` in
[src/indexer/version.ts](src/indexer/version.ts); `CORTEX_INDEXER_PATH`
overrides for dev). Don't look for indexer sources in-tree (decision
`D-chfd`); to change it, work in cortex-indexer, release, bump the pin.

A freshly-indexed repo has zero decisions — the check-index hook prompts the
`seed-decisions` skill (machine-proposed, `status: "proposed"`, never active
without user ratification). See the cold-start section of
[decisions-storage.md](docs/architecture/decisions-storage.md).

## Tools available

Full per-tool reference (params, return shapes, errors):
[docs/mcp-tools.md](docs/mcp-tools.md).

- `decision` — action-dispatched: `create|update|delete|get|search|why|candidates|link|promote|propose|supersede|reconcile|pending`
- `pr` — `open|touch|merge|get` · `todo` — `propose|get|list|search|update|link|transition`
- `show` — `focus` (held spotlight) · `story|advance|get|list|close|delete`
  (durable walkthroughs the viewer pages through; steps 1-based)
- Code & graph: `search_graph`, `trace_path`, `get_code_snippet`, `get_graph_schema`, `search_code`, `query_graph`, `get_architecture`, `check_contracts`, `changes_since`
- Index lifecycle: `index_repository`, `detect_changes`, `index_status`, `list_projects`, `delete_project`, `ingest_traces`

## Viewer

Frames viewer: http://localhost:3334/viewer in dev (`npm run dev`),
http://localhost:3333/viewer as a plugin. The HTTP endpoints are a
versioned, Zod-enforced contract — edit `src/mcp-server/api-schemas.ts` and
run `npm run gen:api-schemas`; **never hand-edit `docs/api/*.schema.json`**.
See [docs/architecture/http-api-contract.md](docs/architecture/http-api-contract.md)
and [docs/architecture/graph-ui.md](docs/architecture/graph-ui.md#frames-viewer).

## Architecture docs

Read the matching doc before working in an area — the index is
[docs/architecture/README.md](docs/architecture/README.md). In particular:
[graph-ui.md](docs/architecture/graph-ui.md) before the event pipeline,
WebSocket server, or viewers.
