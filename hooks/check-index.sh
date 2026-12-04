#!/usr/bin/env bash
# Hook: check-index (SessionStart)
#
# Goal: prevent agents from defaulting to grep/Read for code exploration
# when Cortex MCP tools are available. Fires on session start / resume /
# clear / compact via the plugin's hooks.json.
#
# Behavior:
#   1. Try to detect whether the current working directory is indexed by
#      Cortex (uses bin/cortex-indexer if available, else degrades to a
#      protocol reminder).
#   2. Emit a *specific* routing table for this project, naming the tools
#      the agent should reach for first.
#
# The hook MUST be safe to run in any cwd — including non-Cortex repos
# that happen to have this plugin installed. It never errors out; the
# worst case is an emitted reminder with no index status info.

REPO="$PWD"

# Resolve the checkout root ONCE, up front, so every downstream consumer —
# index-state detection, the sentinel, the auto-index log path, and the
# spawned index target — agrees on the same directory. This used to happen
# only inside index-state detection's own fallback, and only when a store was
# actually FOUND there: a session starting in an UNINDEXED subdirectory left
# REPO pointing at the subdirectory for the rest of the script. The auto-index
# branch below would still spawn `cortex index` correctly (`runIndexCommand`
# re-roots to the checkout via `worktreeRoot()`), but INDEX_STATE kept
# checking `<subdir>/.cortex/db` — which can never exist — so the banner never
# flipped to "indexed" and the hook re-indexed every session, forever: the
# same "re-indexing every 60 minutes forever while reading as unindexed"
# pathology `maybe_bg_index`'s old comment (retired in prefer-cortex.sh)
# described, reintroduced through a different door.
# Degrade-safe: outside a git repo (or an ancient git lacking rev-parse), this
# fails silently and REPO simply stays $PWD, unchanged from before.
GIT_ROOT="$(git -C "$REPO" rev-parse --show-toplevel 2>/dev/null)"
[ -n "$GIT_ROOT" ] && REPO="$GIT_ROOT"

# Shared auto-index denylist (never auto-index junk/vendored/eval-clone
# trees) — sourced from hooks/lib/auto-index-denylist.sh so this hook and
# prefer-cortex.sh's maybe_bg_index enforce the identical rule instead of two
# copies that can drift. Degrade-safe: if unreadable, AUTO_INDEX_DENYLIST_RE
# stays empty and the auto-index branch below's `grep -Eq ""` guard matches
# unconditionally, so auto-index fails CLOSED (skipped) rather than open.
HOOK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)"
AUTO_INDEX_DENYLIST_RE=""
if [ -n "$HOOK_DIR" ] && [ -r "$HOOK_DIR/lib/auto-index-denylist.sh" ]; then
    # shellcheck source=lib/auto-index-denylist.sh
    . "$HOOK_DIR/lib/auto-index-denylist.sh"
fi

# SessionStart passes a JSON payload on stdin ({session_id, source, cwd, ...}).
# Capture it once; degrade to empty on missing jq. Guard on `[ ! -t 0 ]` so a
# developer running this hook by hand in a terminal (no piped stdin) never
# blocks on a bare `cat` waiting for EOF.
HOOK_INPUT=""
if [ ! -t 0 ]; then HOOK_INPUT="$(cat 2>/dev/null || true)"; fi
SESSION_ID=""
if command -v jq >/dev/null 2>&1 && [ -n "$HOOK_INPUT" ]; then
    SESSION_ID="$(printf '%s' "$HOOK_INPUT" | jq -r '.session_id // empty' 2>/dev/null)"
fi

# The MCP server resolves the read DB via resolveGraphDbForRead(), preferring
# the canonical <repo>/.cortex/db and falling back to the legacy graph.db /
# cache slot. We replicate the common cases here. We use `-s` (exists AND
# non-empty) rather than `-f`: a 0-byte `.cortex/db` is a degraded/aborted
# index, NOT an indexed repo — treating it as indexed would mask the stale-read
# fallback (see the graph-db-stale-reads field note).
INDEX_STATE="not-indexed"
DB_PATH=""
if [ -n "$CORTEX_DB" ] && [ -s "$CORTEX_DB" ]; then
    DB_PATH="$CORTEX_DB"
    INDEX_STATE="indexed"
elif [ -s "$REPO/.cortex/db" ]; then
    DB_PATH="$REPO/.cortex/db"
    INDEX_STATE="indexed"
elif [ -s "$REPO/.cortex/graph.db" ]; then
    DB_PATH="$REPO/.cortex/graph.db"
    INDEX_STATE="indexed"
fi
# (REPO is already resolved to the git root above when inside a git repo, so
# no separate subdirectory walk-up is needed here anymore.)

# Locate the cortex CLI through the resolver every hook shares
# (hooks/lib/resolve-cortex-bin.sh): $CORTEX_BIN → plugin root → PATH, never
# the open repo's ./bin/cortex. CORTEX_CLI_PROBLEM collects why the CLI can't
# be used — unresolvable here, or crashing on the freshness probe below — and
# is printed as a loud banner line, because every signal this hook produces
# (freshness, auto-refresh, briefing, staleness) silently vanishes without it.
# (The resolver reads the inherited $CORTEX_BIN, so it runs BEFORE this script
# reuses that name for the resolved path.)
CORTEX_CLI_PROBLEM=""
CORTEX_CLI_STATE=""
if [ -n "$HOOK_DIR" ] && [ -r "$HOOK_DIR/lib/resolve-cortex-bin.sh" ]; then
    # shellcheck source=lib/resolve-cortex-bin.sh
    . "$HOOK_DIR/lib/resolve-cortex-bin.sh"
    resolve_cortex_bin
    CORTEX_BIN="$CORTEX_BIN_RESOLVED"
    if [ -n "$CORTEX_BIN_PROBLEM" ]; then
        CORTEX_CLI_PROBLEM="$CORTEX_BIN_PROBLEM"
        CORTEX_CLI_STATE="unavailable"
    fi
else
    CORTEX_BIN=""
    CORTEX_CLI_PROBLEM="hooks/lib/resolve-cortex-bin.sh is missing from the plugin"
    CORTEX_CLI_STATE="unavailable"
fi

# Unindexed checkout: kick a detached first index so strict reads have a store
# to answer from. Uses the same sentinel discipline as prefer-cortex.sh's
# maybe_bg_index — a bounded retry that self-ends once the index succeeds.
# REPO is already the checkout root (resolved up front, above), so a linked
# worktree indexes ITSELF, not the main checkout. Reuses $GIT_ROOT from that
# same resolution instead of re-running rev-parse.
# Denylisted: never auto-index junk/vendored/eval-clone trees (`.tmp`,
# node_modules, vendor, dist, build, .cache — see
# hooks/lib/auto-index-denylist.sh). An empty $AUTO_INDEX_DENYLIST_RE (shared
# file unreadable) makes `grep -Eq ""` match unconditionally, so this reads as
# denylisted and auto-index fails CLOSED rather than open.
#
# Before any retry overwrites it, read how the LAST background index ended.
# A CLI that resolves but crashes (a plugin copy missing its native binding,
# say) can't be caught by the freshness probe below on a checkout that has no
# store yet — that probe never opens one — so its only trace is this log.
# Reported when the log carries an error-shaped line and no `OK indexed`;
# Chromium's own `[pid/ts:ERROR:…]` lines (Mesh's Electron-as-node CLI prints
# one on every run) are not failures.
AUTO_INDEX_PROBLEM=""
if [ "$INDEX_STATE" = "not-indexed" ] && [ -s "$REPO/.cortex/auto-index.log" ]; then
    AUTO_INDEX_PROBLEM="$(awk '
        /^OK indexed/ { ok = 1 }
        /^\[[0-9]+\/[0-9.]+:[A-Z]+:/ { next }
        err == "" && (/(^|[^[:alpha:]])Error: / || /^ERROR:? /) { err = $0 }
        END { if (!ok && err != "") { sub(/^[[:space:]]+/, "", err); print substr(err, 1, 200) } }
    ' "$REPO/.cortex/auto-index.log" 2>/dev/null)"
fi

REPO_DENYLISTED=0
printf '%s' "$REPO" | grep -Eq "$AUTO_INDEX_DENYLIST_RE" && REPO_DENYLISTED=1
if [ "$INDEX_STATE" = "not-indexed" ] && [ -n "$CORTEX_BIN" ] && [ "${CORTEX_AUTO_INDEX:-1}" != "0" ] && [ -n "$GIT_ROOT" ] && [ "$REPO_DENYLISTED" != "1" ]; then
    SENTINEL="$REPO/.cortex/.auto-index-attempted"
    if ! { [ -f "$SENTINEL" ] && find "$SENTINEL" -mmin -60 2>/dev/null | grep -q .; }; then
        # Gate the spawn on the sentinel actually being written: if `.cortex/`
        # can't be created or the sentinel can't be touched, don't spawn
        # either — an unrecorded attempt would just retry every session
        # forever instead of backing off for 60 minutes. This hook has always
        # had this discipline; prefer-cortex.sh's maybe_bg_index is tightened
        # to match it (a prior version there wrote the sentinel `|| true` and
        # spawned regardless of whether the write actually landed).
        if mkdir -p "$REPO/.cortex" 2>/dev/null && : > "$SENTINEL" 2>/dev/null; then
            echo "Cortex: checkout not indexed — indexing in background…" >&2
            ( nohup "$CORTEX_BIN" index . "$REPO" >"$REPO/.cortex/auto-index.log" 2>&1 </dev/null & ) 2>/dev/null || true
        fi
    fi
fi

# Compute the freshness verdict, optionally auto-refresh out-of-band (this runs
# at SessionStart, BEFORE the agent reads — a clean boundary), then fold the
# verdict into the banner so a stale/degraded graph is loud.
#
# Auto-refresh runs at SessionStart (here) AND mid-session after every commit
# (hooks/post-commit-refresh.sh). Both are safe now that the write path builds
# into a staging DB and publishes via a single WAL transaction (publishStagedDb,
# decision D-syde supersedes D-qmv5): the live .cortex/db is never truncated or
# unlinked out-of-band, so the MCP server's open pooled handle sees the new
# snapshot with no reopen. `cortex index` auto-selects incremental when a
# populated DB exists and a full reindex otherwise — one verb covers both the
# empty/degraded and the stale cases. Gated by CORTEX_AUTO_REFRESH=0.
#
# The first freshness call doubles as the CLI health probe. It used to run as
# `freshness 2>/dev/null | head -1`, so a crashing CLI (e.g. a plugin copy
# missing its better-sqlite3 binding) produced empty output, the empty verdict
# matched no refresh case, and the banner read a clean "indexed" over a graph
# nothing would ever refresh (T-085p). `cortex freshness` exits 0 for every
# verdict, so a non-zero exit or empty stdout means the CLI itself is broken:
# record why, and drop CORTEX_BIN so nothing below calls it again.
if [ "$INDEX_STATE" = "indexed" ] && [ -n "$CORTEX_BIN" ]; then
    # No predictable fallback path if mktemp fails: lose the error line
    # (stderr → /dev/null) rather than write through a guessable /tmp name.
    PROBE_ERR="$(mktemp 2>/dev/null)"
    PROBE_OUT="$(cd "$REPO" && "$CORTEX_BIN" freshness 2>"${PROBE_ERR:-/dev/null}")"
    PROBE_RC=$?
    FRESHNESS="$(printf '%s\n' "$PROBE_OUT" | head -1)"
    if [ "$PROBE_RC" -ne 0 ] || [ -z "$FRESHNESS" ]; then
        PROBE_LINE=""
        [ -n "$PROBE_ERR" ] && PROBE_LINE="$(cortex_first_error_line "$PROBE_ERR")"
        [ -n "$PROBE_LINE" ] || PROBE_LINE="exited $PROBE_RC with no output"
        CORTEX_CLI_PROBLEM="$PROBE_LINE ($CORTEX_BIN)"
        CORTEX_CLI_STATE="broken"
        CORTEX_BIN=""
        FRESHNESS=""
    fi
    [ -n "$PROBE_ERR" ] && rm -f "$PROBE_ERR" 2>/dev/null
fi
if [ "$INDEX_STATE" = "indexed" ] && [ -n "$CORTEX_BIN" ]; then
    if [ "${CORTEX_AUTO_REFRESH:-1}" != "0" ]; then
        case "$FRESHNESS" in
            empty*|unknown*)
                echo "Cortex: index missing/degraded — rebuilding (one-time)…" >&2
                (cd "$REPO" && "$CORTEX_BIN" index >/dev/null 2>&1) || true
                FRESHNESS="$(cd "$REPO" && "$CORTEX_BIN" freshness 2>/dev/null | head -1)"
                ;;
            stale:*)
                echo "Cortex: index stale — incremental refresh…" >&2
                (cd "$REPO" && "$CORTEX_BIN" index >/dev/null 2>&1) || true
                FRESHNESS="$(cd "$REPO" && "$CORTEX_BIN" freshness 2>/dev/null | head -1)"
                ;;
        esac
    fi
    if [ -n "$FRESHNESS" ] && [ "$FRESHNESS" != "fresh" ]; then
        INDEX_STATE="indexed ($FRESHNESS)"
    fi
fi
# A store exists, but with no working CLI nothing checked it — say so rather
# than letting a bare "indexed" vouch for it.
if [ "$INDEX_STATE" = "indexed" ] && [ -n "$CORTEX_CLI_PROBLEM" ]; then
    INDEX_STATE="indexed (unverified — cortex CLI $CORTEX_CLI_STATE)"
fi

# SessionStart briefing setup: clear the stale per-session ledger and pre-build
# the gate-cache so brief-edit.sh's pre-filter is cheap. Best-effort — never
# aborts the banner. Gated by CORTEX_BRIEF (default on).
if [[ "$INDEX_STATE" == indexed* ]] && [ "${CORTEX_BRIEF:-1}" != "0" ] && [ -n "$CORTEX_BIN" ]; then
    rm -f "$REPO/.cortex/.briefed" "$REPO/.cortex/.brief-blocked" 2>/dev/null || true
    (cd "$REPO" && "$CORTEX_BIN" brief --build-gate-cache >/dev/null 2>&1) || true

    # Onboarding headline: once per session, silence-by-default. Gated by a
    # session-id sentinel so it fires on a genuinely-new session but not on
    # resume/compact. CORTEX_ONBOARD=0 disables.
    if [ "${CORTEX_ONBOARD:-1}" != "0" ]; then
        ORIENT_FILE="$REPO/.cortex/.oriented"
        PREV_ID=""
        [ -f "$ORIENT_FILE" ] && PREV_ID="$(cat "$ORIENT_FILE" 2>/dev/null)"
        if [ "$PREV_ID" != "$SESSION_ID" ] || [ -z "$SESSION_ID" ]; then
            HEADLINE="$(cd "$REPO" && "$CORTEX_BIN" code arch --headline 2>/dev/null)"
            if [ -n "$HEADLINE" ]; then
                printf '%s\n\n' "$HEADLINE"
            fi
            printf '%s' "$SESSION_ID" > "$ORIENT_FILE" 2>/dev/null || true
        fi
    fi
fi

# Storage GC: reap this repo's consumed slug cache + stale staging. Best-effort,
# current-repo only; machine-wide orphans are handled by `cortex doctor --fix`.
if [ "${CORTEX_GC:-1}" != "0" ] && [ -n "$CORTEX_BIN" ]; then
    (cd "$REPO" && "$CORTEX_BIN" index sweep >/dev/null 2>&1) || true
fi

cat <<EOF
=== Cortex routing for this session ===

Repo: $REPO
Repo path: $REPO
Index state: $INDEX_STATE
EOF

if [ -n "$CORTEX_CLI_PROBLEM" ]; then
    cat <<EOF
⚠ cortex CLI $CORTEX_CLI_STATE: $CORTEX_CLI_PROBLEM
  Session start could not check freshness, auto-index or refresh the graph,
  or build the edit-briefing cache, so the graph may be stale with no warning.
  Refresh it with index_repository(repo_path="$REPO"), and fix the CLI.
EOF
fi

if [ -n "$AUTO_INDEX_PROBLEM" ]; then
    cat <<EOF
⚠ cortex background index failed: $AUTO_INDEX_PROBLEM
  (last attempt, from .cortex/auto-index.log). Index with
  index_repository(repo_path="$REPO"), and fix the CLI if the error names it.
EOF
fi

cat <<EOF

Cortex MCP tools require an absolute repo_path argument (except
list_projects / delete_project). Use the Repo path above when calling
tools about this repo; for multi-repo work, pass the explicit path of
the repo the call is about.

EOF

case "$INDEX_STATE" in
    indexed*)
        cat <<'EOF'
FIRST — load the Cortex tool schemas, before your first code question.
If the Cortex tools reach you as bare NAMES in a deferred-tools reminder,
you cannot call them yet: there is no parameter schema, and the reflex that
fills that gap is grep. Rung 1 then costs two calls where grep costs one,
and that gradient — not preference — is what decides the next hour. Spend
the call now, once:

  ToolSearch(query="+cortex search_graph search_code get_code_snippet trace_path",
             max_results=6)

Use that keyword form, not select:<exact-name>. This plugin registers the
server as `cortex`, but an embedding host may register it under another
name, and an exact-name select matches nothing there. If the full schemas
are already in your context, skip this — it is a no-op, not a required step.

The repo is indexed by Cortex. For code exploration, prefer these MCP tools
over grep/Read:

  - search_graph(name_pattern="…")    → find functions/classes by name
  - get_code_snippet(qualified_name)  → read source for a known symbol
  - trace_path(function_name, mode="callers"|"calls")
                                       → who calls X / what X calls
  - decision({action:"why", qualified_name}) → check governing decisions
  - search_code(pattern)              → graph-augmented grep
  - get_architecture(aspects)         → project structure overview

Finding a symbol is a ladder. Go down a rung only when the rung above
came back empty:

  1. search_graph / trace_path / get_code_snippet — structure, by name.
  2. search_code(pattern="…") when (1) is empty. The graph holds named
     definitions, so a shape it carries no node for reads exactly like a
     symbol that does not exist. search_code searches the same indexed
     tree as text and still annotates each hit with its enclosing symbol.
  3. Grep/Glob/Read only for non-code files (configs, docs, JSON), code
     search_code cannot see (node_modules/<pkg>, build output, anything
     gitignored or hidden — give grep that directory as its path argument
     and it passes), or a regex feature search_code lacks.

An empty result is NOT a staleness signal. Staleness has its own signal:
a "⚠ cortex freshness" line on the response. Without one the graph
considers itself current, so re-indexing is unlikely to change the answer
and the fix is the next rung — not index_repository. (Best-effort, not a
guarantee: CORTEX_FRESHNESS=0 switches the signal off entirely, and the
dirty-tree check cannot see a re-edit of an already-modified file.)

After any non-trivial commit, consider:
  - decision({action:"propose"}) / decision({action:"create"}) if an architectural choice was made
  - detect_changes + index_repository to keep the graph current
EOF
        # Cold-start decision seeding: if the durable decisions store is empty,
        # nudge the agent to bootstrap it. Degrade-safe — never errors, and only
        # prompts when we can confirm a zero count. Reuses $CORTEX_BIN resolved
        # above.
        if [ -n "$CORTEX_BIN" ]; then
            DECISION_COUNT="$(cd "$REPO" && "$CORTEX_BIN" decision count 2>/dev/null | tr -dc '0-9')"
            if [ "$DECISION_COUNT" = "0" ]; then
                cat <<'EOF'

--- Cold-start: no decisions captured yet ---
This repo is indexed but has zero decisions, so decision({action:"why"}) and
decision({action:"search"}) are empty. Offer to bootstrap them:

  Run the `seed-decisions` skill — it frames candidates from git history and
  docs (via decision({action:"candidates"})), writes them as `proposed`
  decisions with provenance, and asks you to ratify a subset.
EOF
            fi
        fi
        # Index-time staleness headline (spec C3). Replaces the raw
        # `reconcile status` count that used to live here: that line printed
        # the whole never-reconciled backlog every session with no delta — it
        # read "56 drifted" for weeks — and a channel that cries wolf once is
        # ignored permanently. `cortex staleness` prints nothing unless the
        # LAST INDEX actually flagged a row whose basis moved, and carries the
        # backlog as a trailing count behind that. Degrade-safe: no report, no
        # sweep, or an older CLI all yield empty output and no line.
        if [ -n "$CORTEX_BIN" ]; then
            STALENESS="$(cd "$REPO" && "$CORTEX_BIN" staleness 2>/dev/null)"
            if [ -n "$STALENESS" ]; then
                printf '%s\n' "$STALENESS"
            fi
        fi
        # Graph quality (Layer 2): one line when the last index judged this graph
        # degraded or poor; silent when ok, with no report, or with CORTEX_QUALITY=0.
        # It reads the report the index wrote and never computes one. Degrade-safe:
        # an older CLI without `quality` fails to stderr and prints no line.
        if [ -n "$CORTEX_BIN" ]; then
            QUALITY="$(cd "$REPO" && "$CORTEX_BIN" quality --headline 2>/dev/null)"
            if [ -n "$QUALITY" ]; then
                printf '%s\n' "$QUALITY"
            fi
        fi
        # Source drift (checkout <-> base ref) — the OTHER staleness axis. The
        # freshness line answers "is the index current for this HEAD?"; this
        # answers "is this HEAD current for its base?". A worktree resumed after
        # a week is near-certain to be addressing a dead tree while every index
        # signal reads green. Silent unless demonstrably behind; degrade-safe
        # (no binary, or an older CLI, yields no output and no line).
        if [ -n "$CORTEX_BIN" ]; then
            SOURCE_DRIFT="$(cd "$REPO" && "$CORTEX_BIN" source-drift 2>/dev/null)"
            if [ -n "$SOURCE_DRIFT" ]; then
                printf '%s\n' "$SOURCE_DRIFT"
            fi
        fi
        ;;
    not-indexed)
        cat <<'EOF'
The repo is NOT indexed by Cortex. Before any code exploration, run:

  index_repository(path="<repo path>")

Without an index, search_graph / get_code_snippet / trace_path return empty
and you'll be forced to fall back to grep. Index once up front and the
session's code-discovery is hash-O(1) for the rest of the work.

After indexing, use:
  - search_graph, get_code_snippet, trace_path, decision({action:"why"})
  - search_code for text patterns with structural context
EOF
        # Source drift fires here too, and this is where it matters most: an
        # unindexed checkout has no graph, so no freshness or staleness signal
        # can speak — yet a freshly-created worktree on a long-merged branch is
        # the likeliest dead tree of all. Source drift is pure git and needs no
        # index, so it is the one signal still able to answer.
        if [ -n "$CORTEX_BIN" ]; then
            SOURCE_DRIFT="$(cd "$REPO" && "$CORTEX_BIN" source-drift 2>/dev/null)"
            if [ -n "$SOURCE_DRIFT" ]; then
                printf '%s\n' "$SOURCE_DRIFT"
            fi
        fi
        ;;
    unknown)
        cat <<'EOF'
Could not determine index state (no cortex-indexer binary found in
\$PWD/bin/ or \$PATH).

If this repo IS the Cortex repo: build the indexer first
(\`make -f internal/indexer/Makefile.indexer indexer && cp build/c/cortex-indexer bin/\`).

If this repo USES Cortex as a plugin: ensure the cortex MCP server is
configured and call \`index_status\` directly via the MCP tool to learn
the state. Then proceed with search_graph etc. before reaching for grep.
EOF
        ;;
esac
