#!/usr/bin/env bash
# Hook: prefer-cortex (PreToolUse, matches Grep | Glob | Bash)
#
# Goal: ENFORCE the CLAUDE.md routing table at the decision point, not just
# advertise it at SessionStart. The session-start banner and CLAUDE.md are
# advisory and get skipped (the agent reflexively reaches for grep). This hook
# runs in the harness — not the model — so it can't be rationalized away.
#
# Policy (chosen 2026-06-11): "block code, allow non-code." On an INDEXED repo,
# deny a Grep/Glob/Bash-grep that targets *code* and redirect to the matching
# Cortex MCP tool; allow searches scoped to non-code files (configs/docs/JSON)
# and anything on an unindexed repo. The redirect text rides back to the model
# via permissionDecisionReason, so it sees the right tool and re-issues.
#
# "Indexed" is judged per SEARCH TARGET, not per repo: a search is only gated
# when something it can reach is code Cortex holds AND search_code can see. A
# gitignored, vendored or hidden tree (node_modules, a build output, .githooks)
# inside an indexed repo is outside search_code's ripgrep walk — it honors
# .gitignore and skips hidden paths — so redirecting there pointed at a tool
# that cannot answer, and left the user-approved escape as the only route.
#
# What the gate cannot read, it gates — where indexed code is. A target only
# turns a denial into an allow when the whole command was read and every place
# the search can reach was resolved: an unquoted expansion, a launcher that
# moves the search (`git -C`), an xargs fed from anything but a judged lister,
# a cd that may not have run, a tree holding an indexed checkout or a symlink
# into indexed code — each resolves to the denial this gate always issued for
# an unscoped search, when the cwd (or the cwd the search ran from) is in an
# indexed checkout. In an unindexed repo, or in none, such a search passes, as
# every search there always has. Nested commands — a substitution, a here-doc
# piped into a shell, `sh -c`, `env -S`, `watch`, `eval`, `trap`, `flock -c`,
# a script file a shell or `source` runs, a function body — are read in their
# own right, six levels deep. A path that climbs (`*/../..`, `{pkg,..}`, `.*`)
# is judged at the highest directory it can reach.
#
# Known limits toward denying: `cd x || exit 1; rg …` reads as a cd that may
# not have run; a find -exec's `sh -c '… "$1"'` cannot be placed; a command
# that runs a script it cannot read (`… | bash`, a file over 16 KB) is gated
# whenever it also names a search tool; a search over ssh, docker, podman or
# kubectl is gated (a container may mount this tree); and once a function body
# or trap holding a search is read, a later cd gates, since a call from there
# searches elsewhere. Toward allowing: a quoted word is data — a sed address, a
# PR body — so a command line quoted to a launcher the gate does not know
# (`nodemon --exec 'rg …'`) is not read.
#
# Escape hatches (so a genuine code grep is never permanently wedged):
#   - scope the search to non-code files (a non-code glob / file arg), or
#   - add the token `cortex:grep-ok` to a Bash grep/rg command. This does NOT
#     authorize the grep: it converts the denial into `ask`, so the USER
#     approves it. The token is written by the model, so auto-allowing it made
#     this gate advisory rather than enforcing (decision D-7ca7).
#
# Degrade-safe by construction: missing jq, an empty payload, a non-search
# command, or an unindexed repo → exit 0 with no output (allow). A hook bug must
# never block the user's tools — but a search it could not read on an indexed
# repo is gated, exactly as it was before targets were judged at all.
#
# Runs under macOS's /bin/bash 3.2: no associative arrays, no ${x,,}, no
# negative array indices.

set +e

# Need jq to parse the PreToolUse payload. Without it, do nothing (allow).
command -v jq >/dev/null 2>&1 || exit 0

PAYLOAD="$(cat)"
[ -n "$PAYLOAD" ] || exit 0

TOOL="$(printf '%s' "$PAYLOAD" | jq -r '.tool_name // empty' 2>/dev/null)"
CWD="$(printf '%s' "$PAYLOAD" | jq -r '.cwd // empty' 2>/dev/null)"
[ -n "$CWD" ] || CWD="$PWD"

# Only the search/discovery tools are in scope. MCP tools (mcp__cortex__*),
# Read, Edit, etc. fall straight through.
case "$TOOL" in
  Grep|Glob|Bash) ;;
  *) exit 0 ;;
esac

# --- Repo resolution ---------------------------------------------------------
# Resolve a path arg (absolute / ~ / relative-to-cwd; file or dir) to its git
# root, printed on stdout. Returns non-zero (prints nothing) when the path
# doesn't exist or isn't in a git repo.
# Prefers `git rev-parse --show-toplevel`; falls back to walking up the tree
# looking for a .git entry (handles bare/fake .git dirs created in tests and
# on-disk repos not yet initialized by git).
git_root_of() {
  local p="$1"
  case "$p" in
    /*) ;;
    "~"/*) p="$HOME/${p#\~/}" ;;
    *) p="$CWD/$p" ;;
  esac
  local dir="$p"
  [ -f "$dir" ] && dir="$(dirname "$dir")"
  # Walk up to the first existing ancestor (handles paths like /repo/src/new
  # where /src doesn't exist yet but /repo does).
  while [ -n "$dir" ] && [ "$dir" != "/" ] && ! [ -d "$dir" ]; do
    dir="${dir%/*}"
  done
  [ -d "$dir" ] || return 1
  # Try git first (works for real repos).
  local root
  root="$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null)"
  if [ -n "$root" ]; then
    printf '%s' "$root"
    return 0
  fi
  # Fallback: walk up looking for a .git entry (covers fake/bare repos in tests).
  local d="$dir"
  while [ -n "$d" ] && [ "$d" != "/" ]; do
    if [ -e "$d/.git" ]; then
      printf '%s' "$d"
      return 0
    fi
    d="${d%/*}"
  done
  return 1
}

# `-s`: exists AND non-empty, so a 0-byte degraded DB reads as not-indexed.
# CHECKOUT-SCOPED: no canonical fallback. Under per-worktree indexing an
# unindexed worktree IS an unindexed repo — falling back to canonical would
# block the search while Cortex simultaneously refuses to answer from another
# branch's graph, leaving no retrieval path at all. The degrade-safe rule
# (allow, kick a background index) applies here as everywhere else.
#
# This used to collapse a linked worktree (or subdir) onto the repo's MAIN
# worktree root via `canonical_root()` (git --git-common-dir), matching
# decision D-b248 ("one index per repo, shared across all worktrees") from
# when `cortex index` run from a worktree wrote the main checkout's
# `.cortex/db` and never the worktree's own. Per-worktree indexing
# (graph-storage.md#two-axes) made that stale: `cortex index` now indexes the
# literal checkout it's pointed at, so a worktree genuinely gets its own
# store, and reading through to canonical here would report a worktree as
# "indexed" purely because its main checkout happens to be — while the MCP
# read path (src/mcp-server/repo-context.ts) now strictly refuses to serve
# that canonical graph for an unindexed checkout. `canonical_root()` is
# deleted along with this fallback; nothing else used it.
repo_indexed() {
  [ -s "$1/.cortex/db" ] || [ -s "$1/.cortex/graph.db" ]
}

# Denylist: never auto-index junk/vendored/eval-clone trees. Shared with
# hooks/check-index.sh via hooks/lib/auto-index-denylist.sh — a single
# definition sourced by both hooks — so the SessionStart auto-index and this
# gate's sibling auto-index can't drift apart. See that file for the rationale
# and the degrade-safe (fail-closed) contract when it can't be loaded.
HOOK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)"
AUTO_INDEX_DENYLIST_RE=""
if [ -n "$HOOK_DIR" ] && [ -r "$HOOK_DIR/lib/auto-index-denylist.sh" ]; then
  # shellcheck source=lib/auto-index-denylist.sh
  . "$HOOK_DIR/lib/auto-index-denylist.sh"
fi

# Best-effort detached index of an unindexed, high-certainty git root.
# Degrade-safe: any failure simply skips indexing — the grep is already allowed.
maybe_bg_index() {
  local root="$1"
  [ -n "$root" ] || return 0
  # Index the checkout it was given (root is already `--show-toplevel`, via
  # git_root_of), NOT the canonical (main-worktree) root. `cortex index` used
  # to collapse onto the main checkout regardless of what path you pointed it
  # at (D-b248), so this used to canonicalize first to avoid writing a
  # sentinel the index could never satisfy. Since the checkout-axis work
  # (v1.11.0, see graph-storage.md#two-axes), `cortex index` indexes the
  # literal checkout it's pointed at -- a linked worktree genuinely gets its
  # own `.cortex/db` -- so collapsing here would misfile the sentinel onto the
  # main checkout while the worktree (the thing actually being searched)
  # stays unindexed forever. `repo_indexed()` above is checkout-scoped too now
  # (the canonical read-through it used to fall back to is gone), so this and
  # the gate agree on what "indexed" means for a given checkout.
  [ "${CORTEX_AUTO_INDEX:-1}" = "0" ] && return 0
  printf '%s' "$root" | grep -Eq "$AUTO_INDEX_DENYLIST_RE" && return 0

  # The CLI comes from the resolver every hook shares ($CORTEX_BIN → plugin
  # root → PATH; hooks/lib/resolve-cortex-bin.sh). Missing lib → skip.
  [ -n "$HOOK_DIR" ] && [ -r "$HOOK_DIR/lib/resolve-cortex-bin.sh" ] || return 0
  # shellcheck source=lib/resolve-cortex-bin.sh
  . "$HOOK_DIR/lib/resolve-cortex-bin.sh"
  resolve_cortex_bin
  local bin="$CORTEX_BIN_RESOLVED"
  [ -n "$bin" ] || return 0

  local sentinel="$root/.cortex/.auto-index-attempted"
  # Skip only when the sentinel is provably FRESH: `-mmin -60` prints the file
  # when it's younger than 60 min. Positive-match (vs. `-z` of `-mmin +60`) so a
  # broken/absent `find` fails toward re-attempting, never toward permanent
  # suppression. (Retry is bounded by the CLI's withIndexLock and self-ends once
  # the first index succeeds — the repo then reads as indexed.)
  if [ -f "$sentinel" ] && find "$sentinel" -mmin -60 2>/dev/null | grep -q .; then
    return 0   # fresh attempt (<60 min) — skip
  fi
  # Gate the spawn on the sentinel actually being written (matches
  # check-index.sh's SessionStart discipline): if `.cortex/` can't be created
  # or the sentinel can't be touched, don't spawn either. An unrecorded spawn
  # has no recorded attempt to back off against, so it would re-fire on every
  # subsequent grep instead of backing off for 60 minutes — measured at 3
  # spawns over 3 greps with no backoff before this fix.
  mkdir -p "$root/.cortex" 2>/dev/null || return 0
  : > "$sentinel" 2>/dev/null || return 0

  local log="$root/.cortex/auto-index.log"
  # Detached subshell so the index survives this hook's exit (recipe verified
  # on macOS in the Gate 0 detachment probe). CLI form: `cortex index . <path>`
  # — the `.` makes "index" the command and <path> the positional target
  # (src/cli/commands/index.ts line 50-51). `index <path>` WITHOUT the `.` makes
  # <path> the command and errors; `index repository --path=…` is NOT a real
  # subcommand (a stale hint in RepoNotIndexedError). Verified end-to-end against
  # a throwaway repo before shipping.
  ( nohup "$bin" index . "$root" >"$log" 2>&1 </dev/null & ) 2>/dev/null || true
  return 0
}

# An allow that judged no target still kicks an index of an unindexed checkout
# it runs in, as every allow on an unindexed repo always has.
kick_if_unindexed() {
  local root
  root="$(git_root_of "$1")"
  [ -n "$root" ] && ! repo_indexed "$root" && maybe_bg_index "$root"
  return 0
}

# Code vs non-code file signals. NONCODE = grep is the right tool; CODE =
# redirect. Anchored to a separator/end so "config" in a path doesn't match
# the "conf" alternative — and a glob character after the extension is no
# end: `*.conf*` matches vite.config.ts.
NONCODE_RE='\.(md|markdown|mdx|txt|rst|json|jsonc|ya?ml|toml|lock|ini|cfg|conf|env|xml|csv|tsv|html?|svg|log|sql|gitignore|gitattributes|editorconfig|properties)([^a-zA-Z0-9*?[{]|$)'
CODE_RE='\.(ts|tsx|js|jsx|mjs|cjs|py|go|rs|java|c|h|cc|cpp|hpp|cxx|rb|php|swift|kt|kts|scala|vue|svelte|cs|mm|sh|bash|zsh)([^a-zA-Z0-9]|$)'
# A file TYPE (rg -t, the Grep tool's type) counts as non-code only when it is
# on this list; every other type, known code or not, is treated as code.
NONCODE_TYPE_RE='^(md|markdown|mdx|json|jsonl|jsonc|json5|yaml|yml|toml|txt|text|csv|tsv|xml|html|htm|rst|sql|svg|log|ini|cfg|conf|config|env|lock|license|readme|properties|asciidoc|adoc|org|tex|diff|patch)$'

GREP_MSG='This repo is indexed by Cortex. Use search_code(pattern="…") — the same ripgrep search, but each hit is annotated with its enclosing function/class. For a symbol by name use search_graph(name_pattern="…"); for callers/callees use trace_path; to read the code around a hit use get_code_snippet. Grep is fine for NON-code files (configs/docs/JSON) — scope it to those (a non-code glob/path) and it passes. It is also fine for code Cortex never indexed — a gitignored, vendored or hidden path such as node_modules/<pkg> or build output: give that directory as the search'"'"'s path argument, written out literally, and it passes unless it links into indexed code.'

GLOB_MSG='This repo is indexed by Cortex. To find code by name use search_graph(name_pattern="…"), or get_architecture for structure — not Glob over source files. Glob is fine for non-code files: scope the pattern to those (e.g. **/*.md, **/*.json) and it passes. It is also fine under a tree Cortex never indexed: start the pattern (or the path) there, e.g. node_modules/pkg/**/*.js.'

emit_deny() {
  jq -n --arg r "$1" \
    '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}'
  exit 0
}

# `cortex:grep-ok` no longer AUTHORIZES -- it REQUESTS. The token is written by
# the model, so auto-allowing it made the gate advisory: an observed session had
# a denied `grep … version.ts` re-issued verbatim with the token seconds later,
# no Cortex call in between. Routing it to "ask" keeps the escape usable for a
# genuine need while making the human the only party who can grant it.
emit_ask() {
  jq -n --arg r "$1" \
    '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"ask",permissionDecisionReason:$r}}'
  exit 0
}

ASK_MSG='cortex:grep-ok present — this needs your approval, not the agent'"'"'s. search_code is the same ripgrep with graph annotation, and covers non-code files too; a raw grep is warranted only for something it genuinely cannot express.'

# Convert a would-be denial into a request. Called INSTEAD of emit_deny on the
# Bash path, never before rule evaluation -- checking the token first would make
# it fire on any command merely containing the string.
deny_or_ask() {
  case "$CMD" in *cortex:grep-ok*) emit_ask "$ASK_MSG" ;; esac
  emit_deny "$1"
}

# --- Is a target outside the index? ------------------------------------------
# Only ever asked on the way to a denial, so a search that passes on scope, and
# every non-search command, pays nothing for it. 0 = outside, 1 = inside or
# cannot tell.

KNOWN_ROOTS=()   # indexed checkouts met so far (canonical)
KNOWN_INIT=0
HAVE_REALPATH=0
command -v realpath >/dev/null 2>&1 && HAVE_REALPATH=1

add_known_root() {
  local k
  for k in "${KNOWN_ROOTS[@]}"; do [ "$k" = "$1" ] && return 0; done
  KNOWN_ROOTS+=("$1")
}

# Symlink-resolved form of an EXISTING absolute path via cd/pwd -P; fails if it
# doesn't exist. Resolves directories fully, a file's directory only.
phys_path() {
  local p="$1" d
  if [ -d "$p" ]; then (CDPATH= cd -- "$p" 2>/dev/null && pwd -P); return; fi
  [ -e "$p" ] || return 1
  d="${p%/*}"; [ -n "$d" ] || d=/
  d="$(CDPATH= cd -- "$d" 2>/dev/null && pwd -P)" || return 1
  printf '%s/%s' "${d%/}" "${p##*/}"
}

# Canonical form of an existing path: every symlink resolved, and on a
# case-insensitive volume the on-disk case — the form git and the graph record.
# Without realpath (macOS 12 and older) a symlinked last component is followed
# by hand — phys_path alone resolves only a file's directory, and grep reads
# what a named link points at.
canon() {
  if [ "$HAVE_REALPATH" = 1 ]; then realpath -q -- "$1" 2>/dev/null; return; fi
  local p="$1" t n=0
  while [ -L "$p" ]; do
    [ "$n" -lt 40 ] || return 1
    t="$(readlink "$p")" || return 1
    case "$t" in /*) p="$t" ;; *) p="${p%/*}/$t" ;; esac
    p="$(phys_path "$p")" || return 1
    n=$((n + 1))
  done
  phys_path "$p"
}

# Does the graph DB $1 hold NO file at or under the repo-relative path $2, while
# holding files at all? 0 = provably none. 1 = it does, or we could not tell: no
# sqlite3, a placeholder or corrupt DB, a schema without `nodes`, an EMPTY graph
# (which proves nothing about any path), or a WAL we could not read.
#
# `nodes` rows of kind 'file' are the indexed file set (GraphStore's schema; the
# session banner's "N files" is the same count). Matched without case, so a path
# typed in another case on a case-insensitive volume still finds its row; on a
# case-sensitive one that can only over-match, toward gating.
#
# The live DB is in WAL mode, and while the MCP server holds it open a fresh
# index can sit uncheckpointed in db-wal — so read with mode=ro, which sees the
# WAL. macOS's /usr/bin/sqlite3 refuses mode=ro when no -shm exists, which is
# exactly when nothing holds the DB open and the WAL has been checkpointed into
# the main file; immutable=1 reads that file directly, and correctly — but only
# while db-wal is empty, since it ignores whatever the WAL holds.
graph_lacks() {
  local db="$1" rel="$2" sq="'" q sql uri out
  command -v sqlite3 >/dev/null 2>&1 || return 1
  q="${rel//$sq/$sq$sq}"
  sql="SELECT EXISTS(SELECT 1 FROM nodes WHERE kind='file') || EXISTS(SELECT 1 FROM nodes WHERE kind='file' AND (lower(file_path) = lower('$q') OR substr(lower(file_path), 1, length('$q') + 1) = lower('$q') || '/'));"
  # Escape the three characters a file: URI gives meaning to.
  uri="${db//%/%25}"; uri="${uri//\?/%3f}"; uri="${uri//#/%23}"
  if ! out="$(sqlite3 -init /dev/null -batch -noheader "file:$uri?mode=ro" "$sql" 2>/dev/null)"; then
    [ -s "$db-wal" ] && return 1
    out="$(sqlite3 -init /dev/null -batch -noheader "file:$uri?mode=ro&immutable=1" "$sql" 2>/dev/null)" || return 1
  fi
  [ "$out" = "10" ]
}

# The canonical, existing path $1 itself — not what lies below it. $2 nokick:
# met only as a symlink's target, so never the place to start an index.
basic_outside() {
  local phys="$1" root rel db
  root="$(git_root_of "$phys")"
  [ -n "$root" ] || return 0                 # in no git repo at all
  if ! repo_indexed "$root"; then            # a checkout Cortex never indexed
    [ "$2" = nokick ] || maybe_bg_index "$root"
    return 0
  fi
  add_known_root "$root"
  [ "$phys" != "$root" ] || return 1         # the indexed checkout itself
  rel="${phys#"$root"/}"
  [ "$rel" != "$phys" ] || return 1
  # Hidden: search_code's ripgrep skips dot-paths, indexed or not.
  case "/$rel" in */.*) return 0 ;; esac
  git -C "$root" check-ignore -q -- "$rel" 2>/dev/null && return 0
  for db in "$root/.cortex/db" "$root/.cortex/graph.db"; do
    [ -s "$db" ] || continue
    graph_lacks "$db" "$rel"
    return
  done
  return 1
}

# Does the directory $1 (canonical, itself outside the index) lead a recursive
# search INTO indexed code? 0 = yes: an indexed checkout lies below it, or a
# symlink below it resolves to indexed code. Scanned three levels deep — the
# depth of node_modules/@scope/pkg and of a worktree parked under a build dir.
# Followed whether or not the tool follows links: what the gate cannot read
# about the invocation, it gates. find resolves the links itself, in batches
# (`-exec realpath {} +`), so a tree of thousands never overflows one argument
# list; past 32 that leave the tree it stops looking and gates.
contains_index() {
  local dir="${1%/}" k e t esc=0
  local -a links
  if [ "$KNOWN_INIT" = 0 ]; then
    KNOWN_INIT=1
    k="$(git_root_of "$CWD")"
    if [ -n "$k" ] && repo_indexed "$k"; then
      k="$(canon "$k")" && [ -n "$k" ] && add_known_root "$k"
    fi
  fi
  for k in "${KNOWN_ROOTS[@]}"; do
    case "$k/" in "$dir"/*) return 0 ;; esac
  done
  links=()
  # Lines: C<dir> a .cortex below, L<path> a link (no realpath), /<path> a
  # link's resolved target.
  while IFS= read -r e; do
    case "$e" in
      C/*) e="${e#C}"; if [ -s "$e/db" ] || [ -s "$e/graph.db" ]; then return 0; fi; continue ;;
      L/*) links+=("${e#L}"); continue ;;
      /*) ;;
      *) continue ;;
    esac
    case "$e/" in "$dir"/*) continue ;; esac     # stays inside the tree
    esc=$((esc + 1))
    [ "$esc" -le 32 ] || return 0
    leads_into_index "$e" && return 0
  done <<EOF
$(if [ "$HAVE_REALPATH" = 1 ]; then
    find "$dir/" -maxdepth 3 \( -name .git -prune \) -o \( -name .cortex -type d -prune -exec printf 'C%s\n' {} + \) -o \( -type l -exec realpath -q -- {} + \) 2>/dev/null
  else
    find "$dir/" -maxdepth 3 \( -name .git -prune \) -o \( -name .cortex -type d -prune -exec printf 'C%s\n' {} + \) -o \( -type l -exec printf 'L%s\n' {} + \) 2>/dev/null
  fi)
EOF
  [ "${#links[@]}" -le 64 ] || return 0
  for e in "${links[@]}"; do
    t="$(readlink "$e")" || continue
    case "$t" in /*) ;; *) t="${e%/*}/$t" ;; esac
    t="$(canon "$t")" || continue
    case "$t/" in "$dir"/*) continue ;; esac
    esc=$((esc + 1))
    [ "$esc" -le 32 ] || return 0
    leads_into_index "$t" && return 0
  done
  return 1
}

# A link's canonical target $1, outside the tree that holds the link: is it
# indexed code, or a directory holding an indexed checkout?
leads_into_index() {
  local t="$1" k
  basic_outside "$t" nokick || return 0
  if [ -d "$t" ]; then
    for k in "${KNOWN_ROOTS[@]}"; do
      case "$k/" in "${t%/}"/*) return 0 ;; esac
    done
  fi
  return 1
}

outside_index() {
  local phys
  phys="$(canon "$1")" || return 1
  [ -n "$phys" ] || return 1
  basic_outside "$phys" || return 1
  [ -d "$phys" ] || return 0
  contains_index "$phys" && return 1
  return 0
}

# An absolute target that may not exist (a glob the shell would expand, a typo):
# judged as its nearest existing ancestor, the tree the search could reach. A
# path that climbs out of what does not exist (`node_modules/*/../../src`) can
# reach as high as its lowest point: each `..` climbs a level — as may a glob
# that can match one, `.*` — `**` may match nothing, any other part descends.
# It is judged from there, on the physical path, since `..` follows links.
judge_abs() {
  local p="$1" rest="" c d=0 min=0
  while [ ! -e "$p" ]; do
    [ -n "$p" ] && [ "$p" != / ] || return 1
    rest="${p##*/}/$rest"
    p="${p%/*}"; [ -n "$p" ] || p=/
  done
  while [ -n "$rest" ]; do
    c="${rest%%/*}"; rest="${rest#*/}"
    case "$c" in
      ''|.|'**') ;;
      ..) d=$((d - 1)) ;;
      # Only a glob that starts with a dot (or a bracket) can match one.
      .*|'['*) if [[ .. == $c ]]; then d=$((d - 1)); else d=$((d + 1)); fi ;;
      *) d=$((d + 1)) ;;
    esac
    [ "$d" -lt "$min" ] && min="$d"
  done
  if [ "$min" -lt 0 ]; then
    p="$(canon "$p")" || return 1
    while [ "$min" -lt 0 ]; do
      p="${p%/*}"; [ -n "$p" ] || p=/
      min=$((min + 1))
    done
  fi
  outside_index "$p"
}

# A search the gate could not place (GATE) is only denied where it may reach
# indexed code: when the shell's cwd, or the cwd a gated search ran from, sits
# in an indexed checkout. Anywhere else — an unindexed repo, no repo at all —
# it passes, as every search there always has.
GATE_DIRS=()
gate_here() { GATE=1; [ -n "$1" ] && GATE_DIRS+=("$1"); return 0; }
gate_indexed() {
  local d r
  for d in "$CWD" "${GATE_DIRS[@]}"; do
    [ -n "$d" ] || continue
    r="$(git_root_of "$d")"
    [ -n "$r" ] && repo_indexed "$r" && return 0
  done
  return 1
}

# Absolute form of the word $1 (its flags $2) against the directory $3, in ABS;
# empty when it cannot be known — an expansion, a relative word with no base,
# or a brace expansion with a `..` in it (`node_modules/{pkg,..}`).
abs_dir() {
  ABS=""
  case "$2" in *[eEc]*) return 0 ;; esac
  case "$1" in *'{'*..*'}'*) return 0 ;; esac
  case "$1" in
    /*) ABS="$1" ;;
    "~"|"~/"*) case "$2" in *t*) ABS="$HOME${1#\~}" ;; *) [ -z "$3" ] || ABS="$3/$1" ;; esac ;;
    "~"*) case "$2" in *t*) ;; *) [ -z "$3" ] || ABS="$3/$1" ;; esac ;;
    *) [ -z "$3" ] || ABS="$3/$1" ;;
  esac
  return 0
}

# --- Reading a Bash command --------------------------------------------------
# Shell words, one per line, as FLAGS \037 TEXT. Quotes are removed but their
# content kept as ONE word, so a quoted pattern still occupies the pattern
# position. FLAGS: q = some part was quoted or escaped; t = begins with an
# unquoted ~; r = holds an unquoted redirection operator (a word of its own,
# with its target attached when written so); E = an unquoted $-expansion, which
# may also split; e = one inside double quotes; c = an unquoted command or
# process substitution, kept whole.
# A line \036X ends a command: X is ; (also newline), a (&&), o (||), | (pipe),
# & (background), ( or ). A line \035TEXT is a nested command text belonging to
# the command it precedes the end of — a substitution's inside, or a here-doc
# body fed to anything but a data sink — with newlines as \034; the walker
# parses it in its own right. A sink's body is data and is skipped: one read by
# git, gh or an interpreter of another language (python, node, sqlite3, …), or
# by cat/tee when nothing reads their output (`cat <<EOF | sh` is a script).
# A here-doc body's text starts with \032, so the walker knows the script a
# shell reads from that pipe was read. A line \033 says a quote or
# substitution ran to the end of the text and swallowed what followed: the
# command was not read.
# Not a shell parser — a tokenizer for the shapes agents write; what it
# misreads, the walker below resolves toward gating.
SHELL_WORDS_AWK='
function flush(  t, b, kw) {
  if (!have) return
  gsub(/\n/, " ", tok)
  # A case statement: `case W in` opens its pattern list, whose words are
  # patterns and not printed; `)` opens a body, `;;` the next pattern, `esac`
  # ends it.
  if (cdep && cst[cdep] == "pat") {
    if (fl == "" && tok == "esac") cdep--
    else { tok = ""; have = 0; fl = ""; return }
  }
  else if (cdep && fl == "" && tok == "esac" && segcmd == "") cdep--
  else if (cdep && cst[cdep] == "head" && fl == "" && tok == "in") cst[cdep] = "pat"
  kw = (segcmd == "" && fl == "" && tok == "case")
  print fl "\037" tok
  if (hdnext) { nd++; dl[nd] = tok; dt[nd] = hdtab; dc[nd] = segcmd; dq[nd] = index(fl, "q") > 0; hdnext = 0 }
  else if (index(fl, "r") && tok ~ /^[0-9]*<</ && tok !~ /^[0-9]*<<</) {
    t = tok; sub(/^[0-9]*<</, "", t); hdtab = 0
    if (substr(t, 1, 1) == "-") { t = substr(t, 2); hdtab = 1 }
    if (t == "") hdnext = 1; else { nd++; dl[nd] = t; dt[nd] = hdtab; dc[nd] = segcmd; dq[nd] = index(fl, "q") > 0 }
  }
  else if (segcmd == "" && !index(fl, "r") && tok !~ /^[A-Za-z_][A-Za-z0-9_]*=/ \
           && !(fl == "" && tok ~ /^(!|[{]|[}]|if|then|else|elif|do|while|until|time)$/)) {
    b = tok; sub(/.*\//, "", b); segcmd = b
    # The command a here-doc is piped into decides whether the body is a
    # script (1) or data (3).
    if (hdpipe == 2) hdpipe = (b ~ /^(sh|bash|zsh|dash|ksh|source|\.)$/) ? 1 : 3
  }
  if (kw) { cdep++; cst[cdep] = "head" }
  tok = ""; have = 0; fl = ""
}
function endcmd(k) { print "\036" k; if (k == "|" && nd && !hdpipe) hdpipe = 2; segcmd = "" }
# `name()` (or `function name()`): a function header. Its body runs later, from
# wherever the caller is.
function fnparen(  k) {
  k = i + 1
  while (k <= n && substr(buf, k, 1) ~ /[ \t]/) k++
  if (substr(buf, k, 1) != ")") return 0
  i = k; return 1
}
function sep(k) { flush(); endcmd(k) }
function skipblank() { while (i < n && substr(buf, i + 1, 1) ~ /[ \t\n]/) i++ }
function nested(text) { gsub(/\n/, "\034", text); print "\035" text }
function heredocs(  k, rest, e, line, body, sink) {
  sink = 1
  for (k = 1; k <= nd; k++) {
    if (dc[k] ~ /^(cat|tee)$/) { if (hdpipe == 1) sink = 0 }
    else if (dc[k] !~ /^(git|gh|python|python3|node|ruby|perl|php|psql|sqlite3|mysql|jq|awk|sed|patch|base64|wc)$/) sink = 0
  }
  for (k = 1; k <= nd; k++) {
    body = ""
    while (i < n) {
      rest = substr(buf, i + 1); e = index(rest, "\n")
      if (e == 0) { line = rest; i = n } else { line = substr(rest, 1, e - 1); i += e }
      if (dt[k]) sub(/^\t+/, "", line)
      if (line == dl[k]) break
      body = body line "\n"
    }
    if (!sink) nested("\032" body)
    else if (!dq[k]) body_substs(body)
  }
  nd = 0; hdpipe = 0
}
# A data body still has its substitutions run when its delimiter is unquoted.
function body_substs(body,  sb, sn, si, st, ch) {
  sb = buf; sn = n; si = i; st = tok
  buf = body; n = length(body)
  for (i = 1; i <= n; i++) {
    ch = substr(buf, i, 1)
    if (ch == "\\") i++
    else if (ch == "$" && substr(buf, i + 1, 1) == "(") { i++; subst_paren() }
    else if (ch == "`") subst_tick()
  }
  buf = sb; n = sn; i = si; tok = st
}
function subst_paren(  depth, ch, sq, dq, start, nh, hl, htab, ht, h, k, w, c2, rest, e, line, wd, pn, pst) {
  depth = 0; sq = 0; dq = 0; start = i; nh = 0; wd = ""; pn = 0
  for (; i <= n; i++) {
    ch = substr(buf, i, 1); tok = tok ch
    if (sq) { if (ch == "\047") sq = 0; continue }
    if (ch == "\\") { i++; tok = tok substr(buf, i, 1); wd = wd "\\"; continue }
    if (dq) { if (ch == "\"") dq = 0; continue }
    if (ch !~ /[ \t\n;&|()<>\047"]/) { wd = wd ch; continue }
    # A word ended. A case statement inside is followed, so the `)` closing
    # one of its patterns does not close the substitution.
    if (wd == "case") { pn++; pst[pn] = "head" }
    else if (pn && wd == "in" && pst[pn] == "head") pst[pn] = "pat"
    else if (pn && wd == "esac") pn--
    wd = ""
    if (ch == "\047") { sq = 1; wd = "q" }
    else if (ch == "\"") { dq = 1; wd = "q" }
    else if (ch == ";" && pn && pst[pn] == "body" && substr(buf, i + 1, 1) ~ /[;&]/) pst[pn] = "pat"
    else if (ch == "(" && pn && pst[pn] == "pat") { }
    else if (ch == ")" && pn && pst[pn] == "pat") pst[pn] = "body"
    else if (ch == "<" && substr(buf, i + 1, 1) == "<" && substr(buf, i + 2, 1) != "<") {
      # A here-doc inside: its body is text up to the delimiter, whatever
      # quotes it holds (an apostrophe in a commit message).
      k = i + 2; ht = 0
      if (substr(buf, k, 1) == "-") { k++; ht = 1 }
      while (substr(buf, k, 1) ~ /[ \t]/) k++
      w = ""
      for (; k <= n; k++) {
        c2 = substr(buf, k, 1)
        if (c2 ~ /[ \t\n;|&()<>]/) break
        if (c2 != "\047" && c2 != "\"" && c2 != "\\") w = w c2
      }
      if (w != "") { nh++; hl[nh] = w; htab[nh] = ht }
      tok = tok substr(buf, i + 1, k - i - 1); i = k - 1
    }
    else if (ch == "\n" && nh) {
      for (h = 1; h <= nh; h++) {
        while (i < n) {
          rest = substr(buf, i + 1); e = index(rest, "\n")
          if (e == 0) { line = rest; tok = tok rest; i = n }
          else { line = substr(rest, 1, e - 1); tok = tok substr(rest, 1, e); i += e }
          if (htab[h]) sub(/^\t+/, "", line)
          if (line == hl[h]) break
        }
      }
      nh = 0
    }
    else if (ch == "(") depth++
    else if (ch == ")") { depth--; if (depth == 0) { nested(substr(buf, start + 1, i - start - 1)); return } }
  }
  unread(); nested(substr(buf, start + 1))
}
function subst_tick(  ch, start) {
  start = i
  for (i++; i <= n; i++) {
    ch = substr(buf, i, 1); tok = tok ch
    if (ch == "\\") { i++; tok = tok substr(buf, i, 1); continue }
    if (ch == "`") { nested(substr(buf, start + 1, i - start - 1)); return }
  }
  unread(); nested(substr(buf, start + 1))
}
# A quote or substitution that runs to the end of the text: whatever followed
# it was swallowed, so the walker cannot have read the command.
function unread() { print "\033" }
{ buf = buf $0 "\n" }
END {
  n = length(buf); tok = ""; have = 0; fl = ""; q = ""; qa = 0; nd = 0; hdnext = 0; hdpipe = 0; segcmd = ""; cdep = 0
  for (i = 1; i <= n; i++) {
    c = substr(buf, i, 1); d = substr(buf, i + 1, 1)
    if (q != "") {
      # Inside ANSI-C quoting (a $ before the quote) a backslash escapes the
      # next character, a quote included.
      if (qa && c == "\\") { tok = tok d; i++ }
      else if (c == q) { q = ""; qa = 0 }
      else if (q == "\"" && c == "\\" && (d == "\"" || d == "\\" || d == "$" || d == "`")) { tok = tok d; i++ }
      else if (q == "\"" && c == "$" && d == "(") { fl = fl "e"; tok = tok c; i++; subst_paren() }
      else if (q == "\"" && c == "`") { fl = fl "e"; tok = tok c; subst_tick() }
      else if (q == "\"" && c == "$" && d ~ /[A-Za-z_{0-9@*#?$!-]/) { fl = fl "e"; tok = tok c }
      else tok = tok c
      continue
    }
    if (c == "\047" || c == "\"") { q = c; have = 1; fl = fl "q" }
    else if (c == "$" && (d == "\047" || d == "\"")) { q = d; qa = (d == "\047"); have = 1; fl = fl "q"; i++ }
    else if (c == "\\") { if (d != "\n") { tok = tok d; have = 1; fl = fl "q" } i++ }
    else if (c == "#" && !have) { while (i < n && substr(buf, i + 1, 1) != "\n") i++ }
    else if (c == "~" && !have) { tok = tok c; have = 1; fl = fl "t" }
    else if ((c == "$" || c == "<" || c == ">") && d == "(") {
      if (c != "$" && have && tok !~ /^[0-9]*$/) flush()
      tok = tok c; have = 1; fl = fl "c"; i++; subst_paren()
    }
    else if (c == "`") { tok = tok c; have = 1; fl = fl "c"; subst_tick() }
    else if (c == "$" && d ~ /[A-Za-z_{0-9@*#?$!-]/) { tok = tok c; have = 1; fl = fl "E" }
    else if (c == " " || c == "\t") flush()
    else if (c == "\n") { flush(); if (nd) heredocs(); endcmd(";") }
    else if (c == ";") {
      if (d == ";" || d == "&") {
        i++
        if (d == ";" && substr(buf, i + 1, 1) == "&") i++
        flush(); if (cdep && cst[cdep] == "body") cst[cdep] = "pat"; endcmd(";")
      }
      else sep(";")
    }
    else if (cdep && cst[cdep] == "pat" && (c == "(" || c == ")" || c == "|")) {
      flush()
      if (c == ")") { cst[cdep] = "body"; endcmd(";") }
    }
    else if (c == "(" && !(have && tok ~ /=$/) && fnparen()) { flush(); endcmd("F") }
    else if (c == "(" || c == ")") sep(c)
    else if (c == "|") { if (d == "|") { i++; sep("o") } else { if (d == "&") i++; sep("|") } skipblank() }
    else if (c == "&") {
      if (d == "&") { i++; sep("a"); skipblank() }
      else if (d == ">") { flush(); tok = "&"; have = 1; fl = "r" }
      else sep("&")
    }
    else if (c == "<" || c == ">") {
      if (have && tok !~ /^[0-9]+$/ && tok != "&") flush()
      tok = tok c; have = 1; fl = fl "r"
      if (c == "<" && d == "<") { tok = tok d; i++; d = substr(buf, i + 1, 1); if (d == "<" || d == "-") { tok = tok d; i++ } }
      else if (c == ">" && (d == ">" || d == "|")) { tok = tok d; i++ }
      if (substr(buf, i + 1, 1) == "&") { tok = tok "&"; i++ }
    }
    else { tok = tok c; have = 1 }
  }
  if (q != "") unread()
  flush()
}'

TOOL_WORD_RE='(^|[^A-Za-z0-9_.-])(grep|egrep|fgrep|rg|ag|ack)([^A-Za-z0-9_.-]|$)'
# A shell or `source`/`.` that may run a script file.
NL=$'\n'
SCRIPT_RE="(^|[^A-Za-z0-9_.-])(sh|bash|zsh|dash|ksh|source)([^A-Za-z0-9_.-]|\$)|(^|[;&|( 	${NL}])\\.[ 	]"
REDIR_RE='^([0-9]*|&)(<<<|<<-|<<|<&|>&|>>|>\||<|>)(.*)$'

WT=(); WF=()          # the current command's words, and their flags
NEST=()               # nested command texts that belong to it
SEARCHES=0            # search invocations found
GATE=0                # 1 = a search the gate could not place
TARGETS=()            # absolute paths the searches reach
EFF_CWD=""            # the shell's cwd at this point; empty = unknown
COMPOUND=0            # depth inside if/while/for/case/{ }: a cd there may not run
NEST_DEPTH=0          # nested texts being read; past 6 the search is gated
NEST_PH=""            # a placeholder an enclosing find/xargs substitutes into a script
SEG_HDOC=0            # 1 = this command came with a here-doc body that was read
KICK_PATH=""          # the first path a search names, for the auto-index kick
SEG_PREV=""; SEG_NEXT=""; SEG_KIND=""
DEFER=0               # 1 = a function body or trap holding a search was read (defer_moved)
PF_OK=0; PF_ROOTS=(); PF_NC=0; PF_UNKNOWN=0       # a lister feeding this pipeline
FED_ROOTS=(); FED_NC=0; FED_UNKNOWN=0             # names a search is handed
FX=(); FXI=0                                      # a find expression, simplified

# Brace expansion of one word, a word per line; past 64 words it prints \033
# instead, and a `${…}` is left alone. Globs and the shell both expand braces,
# so a scope or a path is judged by every word it stands for.
BRACE_AWK='
function ex(s,   i, c, d, st, en, cm, body, pre, post, k, start, n) {
  if (cnt > 64) return
  if (s ~ /\$\{/) { cnt++; print s; return }
  d = 0; st = 0; en = 0; cm = 0; n = length(s)
  for (i = 1; i <= n; i++) {
    c = substr(s, i, 1)
    if (c == "\\") { i++; continue }
    if (c == "{") { if (d == 0) { st = i; cm = 0 } d++ }
    else if (c == "}" && d > 0) { d--; if (d == 0) { if (cm) { en = i; break } st = 0 } }
    else if (c == "," && d == 1) cm = 1
  }
  if (!en) { cnt++; if (cnt <= 64) print s; return }
  pre = substr(s, 1, st - 1); post = substr(s, en + 1); body = substr(s, st + 1, en - st - 1)
  d = 0; start = 1; n = length(body)
  for (k = 1; k <= n + 1; k++) {
    c = (k <= n) ? substr(body, k, 1) : ","
    if (k <= n && c == "\\") { k++; continue }
    if (c == "{") d++
    else if (c == "}") d--
    else if (c == "," && d == 0) { ex(pre substr(body, start, k - start) post); start = k + 1 }
  }
}
{ ex($0) }
END { if (cnt > 64) print "\033" }'

# The words $1 stands for, in BR; fails when there are too many to read. Only
# a word holding a group forks awk.
BR=()
brace_alts() {
  BR=()
  case "$1" in *'{'*,*'}'*) ;; *) BR=("$1"); return 0 ;; esac
  local l
  while IFS= read -r l; do
    [ "$l" = $'\033' ] && { BR=(); return 1; }
    BR+=("$l")
  done <<EOF
$(printf '%s\n' "$1" | awk "$BRACE_AWK")
EOF
  [ "${#BR[@]}" -gt 0 ]
}

# Filter words: a glob, file regex or type a search restricts itself to,
# counted into SC_NC / SC_C (non-code / code). Filters are a union, so one that
# is not positively non-code — `*`, `src/**`, `*.{ts,tsx}` — counts as code.
# An excluding glob (`!*.md`) restricts nothing it names.
scope_word() {
  case "$1" in '!'*) return 0 ;; esac
  if noncode_name "$1"; then SC_NC=$((SC_NC + 1)); else SC_C=$((SC_C + 1)); fi
  return 0
}
# Only a type known to be non-code counts as non-code; any other (sh, lua, an
# unknown name) may be code the graph holds. SC_TNC counts the non-code ones,
# which a --type-add may yet redefine.
scope_type() {
  shopt -s nocasematch
  if [[ $1 =~ $NONCODE_TYPE_RE ]]; then SC_NC=$((SC_NC + 1)); SC_TNC=$((SC_TNC + 1))
  else SC_C=$((SC_C + 1)); fi
  shopt -u nocasematch
  return 0
}
# A non-code file by its name: grep is the right tool for it wherever it is.
# Every word a brace group stands for must be one.
noncode_name() {
  local r=0 a
  local -a alts
  brace_alts "$1" || return 1
  alts=("${BR[@]}")
  shopt -s nocasematch
  for a in "${alts[@]}"; do
    [[ $a =~ $NONCODE_RE ]] && ! [[ $a =~ $CODE_RE ]] || { r=1; break; }
  done
  shopt -u nocasematch
  return "$r"
}
# A path operand ($1, absolute form $2 when known) that names a non-code FILE:
# judged by its last component, never through a `..` and never a directory
# (`docs.md/` can hold anything).
noncode_file() {
  local p a
  local -a al
  brace_alts "$1" || return 1
  al=("${BR[@]}")
  for a in "${al[@]}"; do
    p="${a%/}"
    case "/$p/" in */../*) return 1 ;; esac
    noncode_name "${p##*/}" || return 1
  done
  [ -n "$2" ] && [ -d "$2" ] && return 1
  return 0
}

# A name test's pattern that matches only non-code names. A regex alternation
# (`.*\.(md|ts)`) can name code under a non-code suffix, so it never counts.
noncode_test() {
  case "$1" in *'|'*) return 1 ;; esac
  noncode_name "$1"
}

# The simplified find expression FX — ( ) ! -o, N+ for a name test on non-code,
# A for an action, P for any other primary — is restricted to non-code names
# when every alternative holds a non-negated N+ (or a restricted group) BEFORE
# its first action: find evaluates left to right, so an action ahead of the
# test runs on every file. FX_ACTS counts the actions read so far.
FX_ACTS=0
fx_or() {
  local all=0
  while :; do
    fx_and || all=1
    [ "$FXI" -lt "${#FX[@]}" ] && [ "${FX[$FXI]}" = -o ] || break
    FXI=$((FXI + 1))
  done
  return "$all"
}
fx_and() {
  local any=1 acted=0 before r
  while [ "$FXI" -lt "${#FX[@]}" ]; do
    before="$FX_ACTS"
    case "${FX[$FXI]}" in
      -o|')') break ;;
      '!') FXI=$((FXI + 1)); fx_factor ;;      # negated: restricts nothing
      *) fx_factor; r=$?; [ "$r" = 0 ] && [ "$acted" = 0 ] && any=0 ;;
    esac
    [ "$FX_ACTS" != "$before" ] && acted=1
  done
  return "$any"
}
fx_factor() {
  local t="${FX[$FXI]}" r
  FXI=$((FXI + 1))
  case "$t" in
    '(')
      fx_or; r=$?
      [ "$FXI" -lt "${#FX[@]}" ] && [ "${FX[$FXI]}" = ')' ] && FXI=$((FXI + 1))
      return "$r" ;;
    N+) return 0 ;;
    A) FX_ACTS=$((FX_ACTS + 1)) ;;
    '!') fx_factor; return 1 ;;
  esac
  return 1
}

# A redirection word: RD_KIND = in (stdin from a file), doc (a here-doc or
# here-string), bad (unreadable) or other; RD_TGT = its attached target, empty
# when the target is the next word.
read_redir() {
  RD_KIND=other; RD_TGT=""
  [[ $1 =~ $REDIR_RE ]] || { RD_KIND=bad; return 0; }
  RD_TGT="${BASH_REMATCH[3]}"
  case "${BASH_REMATCH[2]}" in
    '<<<'|'<<'|'<<-') RD_KIND=doc ;;
    '<') case "${BASH_REMATCH[1]}" in ''|0) RD_KIND=in ;; esac ;;
    '<&') case "${BASH_REMATCH[1]}" in ''|0) RD_KIND=dup ;; esac ;;
  esac
  return 0
}

find_root() {
  abs_dir "$1" "$2" "$3"
  if [ -n "$ABS" ]; then FED_ROOTS+=("$ABS"); else FED_UNKNOWN=1; fi
}

# Option tables: OPTK is the kind of argument an option takes — "" none, a
# plain, p a pattern (no positional pattern follows), g a glob or file regex
# (scope), t a file type (scope), d grep's directory action, x a file list from
# elsewhere. When unsure an option takes an argument, it is listed as taking
# none: a misread argument is then judged as a path (toward gating), where the
# opposite mistake would skip a real path.
short_kind() {   # $1 tool, $2 option letter
  OPTK=""
  case "$1" in
    grep|egrep|fgrep) case "$2" in e|f) OPTK=p ;; d) OPTK=d ;; A|B|C|m|D) OPTK=a ;; esac ;;
    rg) case "$2" in e|f) OPTK=p ;; g) OPTK=g ;; t) OPTK=t ;; A|B|C|E|j|M|m|r|T|d) OPTK=a ;; esac ;;
    ag) case "$2" in g) OPTK=p ;; G) OPTK=g ;; A|B|C|m|p|W) OPTK=a ;; esac ;;
    ack) case "$2" in g) OPTK=p ;; t) OPTK=t ;; A|B|C|m) OPTK=a ;; esac ;;
    git-grep) case "$2" in e|f) OPTK=p ;; A|B|C|m) OPTK=a ;; esac ;;
  esac
}
long_kind() {    # $1 tool, $2 option (no =value)
  OPTK=""
  case "$2" in
    --regexp|--file|--match) OPTK=p ;;
    --glob|--iglob|--include|--file-search-regex) OPTK=g ;;
    --type) OPTK=t ;;
    --directories) OPTK=d ;;
    --files-from) OPTK=x ;;
    --after-context|--before-context|--max-count|--max-depth|--depth|--devices|--exclude|--exclude-from|--exclude-dir|--include-dir|--label|--binary-files|--group-separator|--type-not|--type-add|--type-clear|--replace|--threads|--sort|--sortr|--encoding|--max-filesize|--max-columns|--context-separator|--field-context-separator|--field-match-separator|--path-separator|--colors|--ignore-file|--pre|--pre-glob|--dfa-size-limit|--regex-size-limit|--engine|--hostname-bin|--hyperlink-format|--ignore|--ignore-dir|--noignore-dir|--path-to-ignore|--pager|--width|--workers|--output|--range-start|--range-end)
      OPTK=a ;;
    --context) [ "$1" = rg ] && OPTK=a ;;
    --color|--colour) [ "$1" = rg ] && OPTK=a ;;
  esac
}
take_value() {   # $1 kind, $2 the option's argument, $3 its flags
  case "$1" in
    p) pat_opt ;;
    g) scope_word "$2" ;;
    t) scope_type "$2" ;;
    d) [ "$2" = recurse ] && recursive=1 ;;
    x) SEG_UNKNOWN=1 ;;
    in) stdin_file="$2"; stdin_flags="$3" ;;
  esac
}

# A search tool's invocation; its arguments are WT/WF[$2 .. $3-1].
# $1 tool (grep|egrep|fgrep|rg|ag|ack|git-grep), $4 its cwd, $5 1 when its stdin
# is a pipe, $6 how it is handed file names: "" not at all, fed = appended
# (xargs after a judged find), ph = only where the placeholder $7 stands
# (-exec's {}, xargs -I), unknown = from anywhere.
# Adds its targets to TARGETS, or sets GATE; a filter of piped input is no
# search at all. A target needs no judging when it is a non-code file by name,
# when the search filters itself to non-code (--glob/--include/-t), or — for
# names a find hands it — when that find's -name tests are non-code. One that
# lists file names (-l, --files) is a lister for what it pipes into.
search_seg() {
  local tool="$1" j="$2" end="$3" scwd="$4" piped="$5" fed="$6" ph="$7"
  local w f r ch rest pending=1 endopts=0 want="" recursive=0 ph_seen=0 k filt=0 rewrites=0 splits=0
  local patw="" patf="" patset="" lists=0 typeadd=0 lnc=1
  local stdin_file="$pre_in" stdin_flags="$pre_in_f" stdin_doc="$pre_doc"
  local -a opw opf lroots
  opw=(); opf=(); lroots=()
  SC_NC=0; SC_C=0; SC_TNC=0; SEG_UNKNOWN=0
  [ -n "$rgcfg" ] && typeadd=1
  case "$tool" in grep|egrep|fgrep) ;; *) recursive=1 ;; esac
  while [ "$j" -lt "$end" ]; do
    w="${WT[$j]}"; f="${WF[$j]}"; j=$((j + 1))
    # An unquoted expansion may split into anything — extra paths, a -r — and
    # so may a quoted "$@" or "${a[@]}".
    case "$f" in
      *E*|*c*) SEG_UNKNOWN=1; splits=1 ;;
      *e*) case "$w" in *'$@'*|*'[@]}'*) SEG_UNKNOWN=1; splits=1 ;; esac ;;
    esac
    # A name an enclosing find or xargs puts into this script.
    if [ -n "$NEST_PH" ]; then case "$w" in *"$NEST_PH"*) SEG_UNKNOWN=1 ;; esac; fi
    if [ -n "$want" ]; then take_value "$want" "$w" "$f"; want=""; continue; fi
    case "$f" in *r*)
      read_redir "$w"
      case "$RD_KIND" in
        bad) SEG_UNKNOWN=1 ;;
        doc|dup) stdin_doc=1 ;;
        in) [ -n "$RD_TGT" ] && { stdin_file="$RD_TGT"; stdin_flags="$f"; } ;;
      esac
      if [ -z "$RD_TGT" ]; then
        if [ "$RD_KIND" = in ]; then want=in; else want=a; fi
      fi
      continue ;;
    esac
    if [ "$endopts" = 0 ]; then
      case "$w" in
        --) endopts=1; continue ;;
        --version|--help|--type-list) SEG_KIND=other; return 0 ;;
        --recursive|--dereference-recursive) recursive=1; continue ;;
        --files) lists=1; pat_opt; continue ;;
        --only-matching|--replace=*|--output=*) rewrites=1 ;;
        --replace|--output) rewrites=1 ;;
        --files-with-matches|--files-without-match|--files-without-matches|--name-only) lists=1 ;;
        # A type defined here — or in a config file named here — may be code
        # under a non-code name (`--type-add 'md:*.ts'`).
        --type-add|--type-add=*|--type-clear|--type-clear=*) typeadd=1 ;;
      esac
      case "$w" in
        --only-matching) continue ;;
        --*=*) long_kind "$tool" "${w%%=*}"; take_value "$OPTK" "${w#*=}" "$f"; continue ;;
        --*)
          long_kind "$tool" "$w"
          if [ -n "$OPTK" ]; then [ "$OPTK" = p ] && pat_opt; want="$OPTK"; fi
          continue ;;
        -?*)
          rest="${w#-}"
          while [ -n "$rest" ]; do
            ch="${rest:0:1}"; rest="${rest:1}"
            case "$tool" in grep|egrep|fgrep) case "$ch" in r|R) recursive=1 ;; esac ;; esac
            # Printing only the match, or a replacement, rewrites the lines.
            case "$tool:$ch" in *:o|rg:r) rewrites=1 ;; esac
            # Printing file names: a lister.
            case "$tool:$ch" in *grep:l|*grep:L|rg:l|ag:l|ag:L|ag:g|ack:l|ack:L|ack:g) lists=1 ;; ack:f) lists=1; pat_opt ;; esac
            short_kind "$tool" "$ch"
            if [ -n "$OPTK" ]; then
              [ "$OPTK" = p ] && pat_opt
              if [ -n "$rest" ]; then take_value "$OPTK" "$rest" "$f"; else want="$OPTK"; fi
              break
            fi
          done
          continue ;;
      esac
    fi
    # The first operand is the pattern — until a -e/-f shows up, anywhere: the
    # tools read every option first, so it was a path after all (pat_opt).
    if [ "$pending" = 1 ]; then pending=0; patset=1; patw="$w"; patf="$f"; continue; fi
    seg_operand "$w" "$f"
  done
  [ "$fed" = unknown ] && SEG_UNKNOWN=1
  if [ "$typeadd" = 1 ] && [ "$SC_TNC" -gt 0 ]; then
    SC_NC=$((SC_NC - SC_TNC)); SC_C=$((SC_C + SC_TNC))
  fi
  if [ "${#opw[@]}" = 0 ] && [ "$fed" != unknown ] && [ "$fed" != fed ] && [ "$ph_seen" = 0 ]; then
    # No path given. Arguments hidden in an expansion may hold one, or the -r:
    # only a filter of piped input stays a filter.
    if [ "$splits" = 1 ] && [ "$piped" = 0 ] && [ "$stdin_doc" = 0 ]; then
      SEG_KIND=search; SEARCHES=$((SEARCHES + 1)); gate_here "$scwd"; return 0
    fi
    # git grep and a recursive grep walk the cwd, whatever stdin is. grep
    # without -r reads stdin. rg/ag/ack read stdin when it is a pipe, a here-doc
    # or a regular file, and walk the cwd when it is anything else (/dev/null).
    # A filter passes on (a subset of) the lines it reads — unless it prints
    # only the match or a replacement, which is not the lines it was handed.
    case "$tool" in
      git-grep) ;;
      grep|egrep|fgrep)
        if [ "$recursive" = 0 ]; then
          [ -n "$stdin_file" ] || { seg_filter; return 0; }
          opw+=("$stdin_file"); opf+=("$stdin_flags")
        fi ;;
      *)
        if [ -n "$stdin_file" ]; then
          abs_dir "$stdin_file" "$stdin_flags" "$scwd"
          if [ -n "$ABS" ] && [ -f "$ABS" ]; then opw+=("$stdin_file"); opf+=("$stdin_flags")
          elif [ -n "$ABS" ] && [ -p "$ABS" ]; then seg_filter; return 0
          fi
        elif [ "$piped" = 1 ] || [ "$stdin_doc" = 1 ]; then
          seg_filter; return 0
        fi ;;
    esac
    [ "${#opw[@]}" = 0 ] && { opw+=(.); opf+=(""); }
  fi
  SEG_KIND=search
  SEARCHES=$((SEARCHES + 1))
  if [ "$SEG_UNKNOWN" = 1 ]; then gate_here "$scwd"; return 0; fi
  [ "$SC_NC" -gt 0 ] && [ "$SC_C" = 0 ] && filt=1
  k=0
  while [ "$k" -lt "${#opw[@]}" ]; do
    w="${opw[$k]}"; f="${opf[$k]}"; k=$((k + 1))
    abs_dir "$w" "$f" "$scwd"
    [ -z "$KICK_PATH" ] && [ -n "$ABS" ] && KICK_PATH="$ABS"
    [ -n "$ABS" ] && lroots+=("$ABS")
    # Scoped to non-code by its own name, or a directory the search filters to
    # non-code: no need to judge it. A filter never limits a file named
    # outright — rg searches `src/a.ts` whatever its -g says.
    [ "$filt" = 1 ] && [ -n "$ABS" ] && [ -d "$ABS" ] && continue
    noncode_file "$w" "$ABS" && continue
    [ -n "$ABS" ] || { gate_here "$scwd"; return 0; }
    TARGETS+=("$ABS"); lnc=0
  done
  # Names handed in are named outright too: only the lister's own scope counts.
  if [ "$fed" = fed ] || [ "$ph_seen" = 1 ]; then
    [ "$FED_UNKNOWN" = 1 ] && { gate_here "$scwd"; return 0; }
    if [ "$FED_NC" != 1 ]; then TARGETS+=("${FED_ROOTS[@]}"); lnc=0; fi
    lroots+=("${FED_ROOTS[@]}")
  fi
  # Listing names: what it pipes into is handed names under the places it
  # searched, all non-code when its own scope was.
  if [ "$lists" = 1 ]; then
    SEG_KIND=find; FED_ROOTS=("${lroots[@]}"); FED_NC="$lnc"; FED_UNKNOWN=0
  fi
  return 0
}
seg_filter() { if [ "$rewrites" = 1 ]; then SEG_KIND=other; else SEG_KIND=filter; fi; }

# One operand of search_seg (its locals): a placeholder an enclosing find or
# xargs fills, a brace group's every word, or a path.
seg_operand() {
  local w="$1" f="$2" r
  local -a al
  if [ -n "$ph" ]; then
    case "$w" in
      "$ph") ph_seen=1; return 0 ;;
      *"$ph"*)
        # A placeholder inside a longer word: each handed name is put in its
        # place. One that climbs (`{}/../src`) can land anywhere above it.
        ph_seen=1
        case "/$w/" in */../*) SEG_UNKNOWN=1; return 0 ;; esac
        for r in "${FED_ROOTS[@]}"; do opw+=("${w//"$ph"/$r}"); opf+=("$f"); done
        return 0 ;;
    esac
  fi
  [ "$w" = - ] && return 0                    # stdin, named
  # git's pathspec magic (`:/`, `:(top)`) resolves from the top of the tree.
  if [ "$tool" = git-grep ]; then case "$w" in :*) SEG_UNKNOWN=1; return 0 ;; esac; fi
  case "$w" in *'{'*,*'}'*)
    brace_alts "$w" || { SEG_UNKNOWN=1; return 0; }
    al=("${BR[@]}")
    for r in "${al[@]}"; do opw+=("$r"); opf+=("$f"); done
    return 0 ;;
  esac
  opw+=("$w"); opf+=("$f")
}
# A pattern option (-e, -f, --regexp): no positional pattern — and a word
# already taken for one is an operand.
pat_opt() {
  if [ -n "$patset" ]; then patset=""; seg_operand "$patw" "$patf"; fi
  pending=0
}

# `find ROOTS… EXPRESSION`: its roots are what an -exec'd search, or an xargs
# search downstream, is handed. FED_NC = 1 when its expression can only match
# non-code names (fx_or). Its output is a list of names (SEG_KIND find) only
# when no action prints anything else. $4 non-empty when xargs hands it
# arguments: its roots are then unknown.
find_seg() {   # $1 first argument's index, $2 end, $3 cwd, $4 handed
  local j="$1" end="$2" scwd="$3" handed="$4" k w f nroots=0 names=1 x
  local -a ex_s ex_e ex_d
  ex_s=(); ex_e=(); ex_d=()
  FED_ROOTS=(); FED_NC=0; FED_UNKNOWN=0; FX=(); FXI=0
  [ -n "$handed" ] && FED_UNKNOWN=1
  while [ "$j" -lt "$end" ]; do
    case "${WT[$j]}" in
      -H|-L|-P|-E|-X|-d|-s|-x) j=$((j + 1)) ;;
      -f) find_root "${WT[$((j + 1))]}" "${WF[$((j + 1))]}" "$scwd"; nroots=$((nroots + 1)); j=$((j + 2)) ;;
      *) break ;;
    esac
  done
  while [ "$j" -lt "$end" ]; do
    w="${WT[$j]}"
    case "${WF[$j]}" in *r*) break ;; esac
    case "$w" in -*|'('|')'|'!'|,) break ;; esac
    find_root "$w" "${WF[$j]}" "$scwd"; nroots=$((nroots + 1)); j=$((j + 1))
  done
  [ "$nroots" -gt 0 ] || find_root . "" "$scwd"
  while [ "$j" -lt "$end" ]; do
    w="${WT[$j]}"; f="${WF[$j]}"; j=$((j + 1))
    case "$f" in *r*)
      read_redir "$w"; [ -z "$RD_TGT" ] && j=$((j + 1))
      continue ;;
    esac
    case "$w" in
      '('|')'|'!') FX+=("$w") ;;
      -not) FX+=('!') ;;
      -o|-or|,) FX+=(-o) ;;
      -a|-and) ;;
      -name|-iname|-path|-ipath|-wholename|-iwholename|-regex|-iregex)
        if noncode_test "${WT[$j]}"; then FX+=(N+); else FX+=(P); fi
        j=$((j + 1)) ;;
      -exec|-execdir|-ok|-okdir)
        # Ended by `;`, or by a `+` right after `{}` — a `+` anywhere else is
        # an argument (`-exec grep -n + {} \;`).
        k="$j"
        while [ "$k" -lt "$end" ]; do
          case "${WT[$k]}" in
            ';') break ;;
            '+') [ "$k" -gt "$j" ] && [ "${WT[$((k - 1))]}" = '{}' ] && break ;;
          esac
          k=$((k + 1))
        done
        # -execdir runs in each found directory: relative operands are unknown.
        ex_s+=("$j"); ex_e+=("$k")
        case "$w" in -exec|-ok) ex_d+=("$scwd") ;; *) ex_d+=("") ;; esac
        FX+=(A); names=0; j=$((k + 1)) ;;
      # Actions: each runs on whatever passed the tests before it.
      # A format, or ls's columns, is not a name — written to a file that may
      # be stdout (`-fprintf /dev/stdout`) as much as printed.
      -printf|-ls) FX+=(A); names=0; [ "$w" = -printf ] && j=$((j + 1)) ;;
      -fprintf) FX+=(A); names=0; j=$((j + 2)) ;;
      -fls) FX+=(A); names=0; j=$((j + 1)) ;;
      -fprint|-fprint0) FX+=(A); j=$((j + 1)) ;;
      -print|-print0|-delete) FX+=(A) ;;
      -type|-xtype|-maxdepth|-mindepth|-newer|-anewer|-cnewer|-Bnewer|-newer??|-perm|-size|-user|-group|-uid|-gid|-mtime|-mmin|-atime|-amin|-ctime|-cmin|-Btime|-Bmin|-links|-inum|-samefile|-fstype|-used|-regextype|-context|-lname|-ilname|-flags)
        FX+=(P); j=$((j + 1)) ;;
      *) FX+=(P) ;;
    esac
  done
  fx_or && [ "$FXI" -ge "${#FX[@]}" ] && FED_NC=1
  x=0
  while [ "$x" -lt "${#ex_s[@]}" ]; do
    cmd_walk "${ex_s[$x]}" "${ex_e[$x]}" "${ex_d[$x]}" 0 ph "{}" 0
    x=$((x + 1))
  done
  if [ "$names" = 1 ]; then SEG_KIND=find; else SEG_KIND=other; fi
}

# `git ls-files [PATHSPEC…]` lists names like a find over its pathspecs (or
# the cwd): FED_ROOTS, FED_NC. An option that changes what a line holds — a
# stage, a tag, a format — makes its output something other than names.
lsfiles_seg() {   # $1 first argument's index, $2 end, $3 cwd, $4 handed
  local j="$1" end="$2" scwd="$3" w f endopts=0 names=1 nc=1 nps=0
  FED_ROOTS=(); FED_NC=0; FED_UNKNOWN=0
  [ -n "$4" ] && FED_UNKNOWN=1
  while [ "$j" -lt "$end" ]; do
    w="${WT[$j]}"; f="${WF[$j]}"; j=$((j + 1))
    case "$f" in *E*|*c*) FED_UNKNOWN=1 ;; esac
    case "$f" in *r*)
      read_redir "$w"; [ -z "$RD_TGT" ] && j=$((j + 1))
      continue ;;
    esac
    if [ "$endopts" = 0 ]; then
      case "$w" in
        --) endopts=1; continue ;;
        -x|-X|--exclude|--exclude-from|--exclude-per-directory) j=$((j + 1)); continue ;;
        --full-name|--with-tree*|--recurse-submodules) FED_UNKNOWN=1; continue ;;
        -c|-d|-m|-o|-i|-k|-z|--cached|--deleted|--modified|--others|--ignored|--killed|--exclude-standard|--directory|--no-empty-directory|--error-unmatch|--sparse|--deduplicate|--exclude=*|--exclude-from=*|--exclude-per-directory=*) continue ;;
        -*) names=0; continue ;;
      esac
    fi
    nps=$((nps + 1))
    case "$w" in :*) FED_UNKNOWN=1; continue ;; esac
    noncode_test "$w" || nc=0
    find_root "$w" "$f" "$scwd"
  done
  if [ "$nps" = 0 ]; then nc=0; find_root . "" "$scwd"; fi
  FED_NC="$nc"
  if [ "$names" = 1 ]; then SEG_KIND=find; else SEG_KIND=other; fi
}

# Steps $i past a launcher's options; $1 lists those that take an argument.
skip_opts() {
  local argful=" $1 " w
  while [ "$i" -lt "$end" ]; do
    w="${WT[$i]}"
    case "$w" in
      --) i=$((i + 1)); return 0 ;;
      -*) case "$argful" in *" $w "*) i=$((i + 2)) ;; *) i=$((i + 1)) ;; esac ;;
      *) return 0 ;;
    esac
  done
}

# Does any word in WT/WF[$1 .. $2-1] point stdin somewhere: a file, a here-doc,
# a duplicated descriptor, or a redirection it cannot read?
stdin_redirected() {
  local k="$1"
  while [ "$k" -lt "$2" ]; do
    case "${WF[$k]}" in *r*)
      read_redir "${WT[$k]}"
      case "$RD_KIND" in in|doc|dup|bad) return 0 ;; esac ;;
    esac
    k=$((k + 1))
  done
  return 1
}

# A command whose program is an expansion (`$RG x src`, `$(which grep) …`):
# what runs cannot be read, so if the command names a search tool anywhere,
# that search is one the gate cannot place.
unreadable_run() {
  [[ $STRIPPED =~ $TOOL_WORD_RE ]] || return 0
  SEARCHES=$((SEARCHES + 1)); gate_here "$EFF_CWD"; SEG_KIND=search
}

# A function body runs when the function is called, from wherever the caller
# then is. It is read where it is defined — where a call runs it, unless the
# cwd moves first — and once one holding a search has been read (DEFER, as a
# trap's action sets it), any later move of the cwd gates (defer_moved): a call
# from there searches somewhere else. A cd inside a body (FN_CD) happens at
# each call, so it leaves the cwd after the definition unknown.
# FN_ARM: a header was read, its body comes next. FN_LV/FN_CWD/FN_SN: per open
# body, the compound depth it opened at, the cwd outside it and the searches
# counted before it — parse_text's locals.
fn_open() {
  [ "$FN_ARM" = 1 ] || return 0
  FN_ARM=0
  FN_LV+=("$COMPOUND"); FN_CWD+=("$EFF_CWD"); FN_SN+=("$SEARCHES")
}
fn_close() {
  local n="${#FN_LV[@]}"
  [ "$n" -gt 0 ] && [ "${FN_LV[$((n - 1))]}" = "$COMPOUND" ] || return 0
  EFF_CWD="${FN_CWD[$((n - 1))]}"
  [ "$SEARCHES" != "${FN_SN[$((n - 1))]}" ] && DEFER=1
  unset "FN_LV[$((n - 1))]" "FN_CWD[$((n - 1))]" "FN_SN[$((n - 1))]"
  [ "$FN_CD" = 1 ] && EFF_CWD=""
  [ "$n" = 1 ] && FN_CD=0
  return 0
}
defer_moved() { [ "$DEFER" = 1 ] && gate_here "$EFF_CWD"; return 0; }

# The command in WT/WF[$1 .. $2-1]: steps over assignments, keywords,
# redirections and launchers to the command they run. $3 its cwd, $4 1 when its
# stdin is a pipe, $5/$6 the names it is handed (see search_seg), $7 1 for a
# command the shell runs itself (where cd, a compound's depth and a pipeline's
# lister count).
cmd_walk() {
  local i="$1" end="$2" scwd="$3" piped="$4" fed="$5" ph="$6" top="$7" w f c k xph xin moved=""
  local pre_in="" pre_in_f="" pre_doc=0 txt rgcfg="" cs cf cdir
  while [ "$i" -lt "$end" ]; do
    w="${WT[$i]}"; f="${WF[$i]}"
    case "$f" in *r*)
      read_redir "$w"
      case "$RD_KIND" in
        in) if [ -n "$RD_TGT" ]; then pre_in="$RD_TGT"; pre_in_f="$f"
            else pre_in="${WT[$((i + 1))]}"; pre_in_f="${WF[$((i + 1))]}"; fi ;;
        doc|dup) pre_doc=1 ;;
      esac
      if [ -z "$RD_TGT" ]; then i=$((i + 2)); else i=$((i + 1)); fi
      continue ;;
    esac
    case "$f" in *q*) ;; *)
      case "$w" in
        # A compound's body may run once, many times or never: a cd inside it
        # leaves the cwd unknown (cd_seg). One that is a function's body runs
        # from an unknown cwd (fn_open).
        if|while|until|'{')
          if [ "$top" = 1 ]; then fn_open; COMPOUND=$((COMPOUND + 1)); fi
          i=$((i + 1)); continue ;;
        fi|done|esac|'}')
          if [ "$top" = 1 ] && [ "$COMPOUND" -gt 0 ]; then COMPOUND=$((COMPOUND - 1)); fn_close; fi
          i=$((i + 1)); continue ;;
        for|select|case)
          if [ "$top" = 1 ]; then fn_open; COMPOUND=$((COMPOUND + 1)); fi
          return 0 ;;
        function) [ "$top" = 1 ] && FN_ARM=1; i=$((i + 2)); continue ;;
        '!'|then|else|elif|do|time) i=$((i + 1)); continue ;;
      esac ;;
    esac
    if [[ $w =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; then
      case "$w" in RIPGREP_CONFIG_PATH=*) rgcfg=1 ;; esac
      i=$((i + 1)); continue
    fi
    case "$f" in *[Eec]*) unreadable_run; return 0 ;; esac
    c="${w##*/}"
    case "$c" in
      grep|egrep|fgrep|rg|ag|ack)
        search_seg "$c" $((i + 1)) "$end" "$scwd" "$piped" "$fed" "$ph"
        return 0 ;;
      git)
        i=$((i + 1))
        while [ "$i" -lt "$end" ]; do
          w="${WT[$i]}"
          case "$w" in
            -C) abs_dir "${WT[$((i + 1))]}" "${WF[$((i + 1))]}" "$scwd"; scwd="$ABS"; moved=1; i=$((i + 2)) ;;
            -c|--namespace|--config-env|--super-prefix|--exec-path) i=$((i + 2)) ;;
            --git-dir|--work-tree) scwd=""; i=$((i + 2)) ;;
            --git-dir=*|--work-tree=*) scwd=""; i=$((i + 1)) ;;
            -*) i=$((i + 1)) ;;
            *) break ;;
          esac
        done
        [ "$i" -lt "$end" ] || return 0
        case "${WT[$i]}" in
          grep) search_seg git-grep $((i + 1)) "$end" "$scwd" "$piped" "$fed" "$ph" ;;
          # Names relative to another directory than the shell's: unknown.
          ls-files) [ "$top" = 1 ] && lsfiles_seg $((i + 1)) "$end" "$scwd" "$fed$moved" ;;
        esac
        return 0 ;;
      xargs)
        i=$((i + 1)); xph=""; xin=""
        while [ "$i" -lt "$end" ]; do
          w="${WT[$i]}"
          case "$w" in
            -I|-J) xph="${WT[$((i + 1))]}"; i=$((i + 2)) ;;
            -I?*|-J?*) xph="${w:2}"; i=$((i + 1)) ;;
            --replace=*) xph="${w#*=}"; i=$((i + 1)) ;;
            -i|--replace) xph="{}"; i=$((i + 1)) ;;
            -a|--arg-file) xin=file; i=$((i + 2)) ;;
            -a?*|--arg-file=*) xin=file; i=$((i + 1)) ;;
            -L|-n|-P|-s|-E|-d|-R|-S|--max-args|--max-procs|--max-chars|--delimiter|--max-lines) i=$((i + 2)) ;;
            -*) i=$((i + 1)) ;;
            *) break ;;
          esac
        done
        # Its names come from a lister earlier in this pipeline — and only when
        # nothing points its stdin elsewhere — or from anywhere.
        if [ "$piped" = 1 ] && [ "$PF_OK" = 1 ] && [ -z "$xin" ] && [ -z "$pre_in" ] &&
           [ "$pre_doc" = 0 ] && ! stdin_redirected "$i" "$end"; then
          FED_ROOTS=("${PF_ROOTS[@]}"); FED_NC="$PF_NC"; FED_UNKNOWN="$PF_UNKNOWN"
          if [ -n "$xph" ]; then fed=ph; ph="$xph"; else fed=fed; ph=""; fi
        else
          fed=unknown; ph="$xph"
        fi
        piped=0; pre_in=""; pre_doc=0
        continue ;;
      find)
        if [ "$top" = 1 ]; then find_seg $((i + 1)) "$end" "$scwd" "$fed"; return 0; fi
        break ;;
      cd|pushd)
        [ "$top" = 1 ] && cd_seg $((i + 1)) "$end"
        return 0 ;;
      popd)
        if [ "$top" = 1 ]; then EFF_CWD=""; [ "${#FN_LV[@]}" -gt 0 ] && FN_CD=1; defer_moved; fi
        return 0 ;;
      command)
        i=$((i + 1))
        case "${WT[$i]}" in -v|-V) return 0 ;; -p) i=$((i + 1)) ;; esac
        continue ;;
      env)
        i=$((i + 1))
        while [ "$i" -lt "$end" ]; do
          w="${WT[$i]}"
          case "$w" in
            -C|--chdir) abs_dir "${WT[$((i + 1))]}" "${WF[$((i + 1))]}" "$scwd"; scwd="$ABS"; moved=1; i=$((i + 2)) ;;
            --chdir=*) abs_dir "${w#*=}" "${WF[$i]}" "$scwd"; scwd="$ABS"; moved=1; i=$((i + 1)) ;;
            # -S STRING: the command, split from one string, then any words after.
            -S|--split-string|-S?*|--split-string=*)
              case "$w" in
                -S|--split-string) i=$((i + 1)); w="${WT[$i]}"; f="${WF[$i]}" ;;
                -S?*) w="${w#-S}"; f="${WF[$i]}" ;;
                *) w="${w#*=}"; f="${WF[$i]}" ;;
              esac
              case "$f" in *[Ec]*) unreadable_run; return 0 ;; esac
              txt="$w"; i=$((i + 1))
              while [ "$i" -lt "$end" ]; do txt="$txt ${WT[$i]}"; i=$((i + 1)); done
              run_nested "$txt" "$scwd" "$ph"
              return 0 ;;
            -u|--unset|-P) i=$((i + 2)) ;;
            -*) i=$((i + 1)) ;;
            RIPGREP_CONFIG_PATH=*) rgcfg=1; i=$((i + 1)) ;;
            *=*) i=$((i + 1)) ;;
            *) break ;;
          esac
        done
        continue ;;
      sudo|doas)
        i=$((i + 1))
        while [ "$i" -lt "$end" ]; do
          w="${WT[$i]}"
          case "$w" in
            -D|--chdir) scwd=""; i=$((i + 2)) ;;
            -D?*|--chdir=*|-i|--login) scwd=""; i=$((i + 1)) ;;
            -u|-g|-p|-C|-h|-r|-t|-U|-T|--user|--group|--prompt|--close-from|--host|--role|--type|--other-user|--command-timeout) i=$((i + 2)) ;;
            --) i=$((i + 1)); break ;;
            -*) i=$((i + 1)) ;;
            *) break ;;
          esac
        done
        continue ;;
      nice) i=$((i + 1)); skip_opts "-n"; continue ;;
      stdbuf) i=$((i + 1)); skip_opts "-i -o -e"; continue ;;
      exec) i=$((i + 1)); skip_opts "-a"; continue ;;
      caffeinate) i=$((i + 1)); skip_opts "-t -w"; continue ;;
      timeout)
        i=$((i + 1)); skip_opts "-s -k --signal --kill-after"
        i=$((i + 1))                            # the duration
        continue ;;
      nohup|builtin) i=$((i + 1)); continue ;;
      # `sh -c SCRIPT`: the script is a command text of its own. One with no
      # -c runs a script file, or reads its script from stdin: a here-doc the
      # tokenizer already handed on, a file, or a pipe it cannot read.
      sh|bash|zsh|dash|ksh)
        i=$((i + 1)); k=0; xin=""
        while [ "$i" -lt "$end" ]; do
          w="${WT[$i]}"
          case "${WF[$i]}" in *r*) break ;; esac
          case "$w" in
            -o|+o|-O|+O|--rcfile|--init-file) i=$((i + 2)) ;;
            --*) i=$((i + 1)) ;;
            -*c*) k=1; i=$((i + 1)) ;;
            -*s*) xin=s; i=$((i + 1)) ;;
            [-+]*) i=$((i + 1)) ;;
            *) break ;;
          esac
        done
        if [ "$k" = 1 ]; then
          [ "$i" -lt "$end" ] || return 0
          case "${WF[$i]}" in *[Ec]*) unreadable_run; return 0 ;; esac
          run_nested "${WT[$i]}" "$scwd" "$ph"
          return 0
        fi
        if [ -z "$xin" ] && [ "$i" -lt "$end" ]; then
          case "${WF[$i]}" in *r*) ;; *) run_script "${WT[$i]}" "${WF[$i]}" "$scwd" ""; return 0 ;; esac
        fi
        stdin_script "$i" "$end" "$scwd"
        return 0 ;;
      source|.)
        [ $((i + 1)) -lt "$end" ] || return 0
        if [ "$top" = 1 ]; then run_script "${WT[$((i + 1))]}" "${WF[$((i + 1))]}" "$scwd" here
        else run_script "${WT[$((i + 1))]}" "${WF[$((i + 1))]}" "$scwd" ""; fi
        return 0 ;;
      # Runs in this shell: a cd inside it moves the cwd later commands use.
      eval)
        i=$((i + 1)); txt=""
        while [ "$i" -lt "$end" ]; do
          case "${WF[$i]}" in *r*) ;; *) txt="$txt ${WT[$i]}" ;; esac
          i=$((i + 1))
        done
        if [ "$top" = 1 ]; then run_nested "$txt" "$scwd" "$ph" here
        else run_nested "$txt" "$scwd" "$ph"; fi
        return 0 ;;
      # `watch CMD…` runs its words as one shell command.
      watch)
        i=$((i + 1))
        while [ "$i" -lt "$end" ]; do
          case "${WT[$i]}" in
            -n|--interval|-q|--equexit) i=$((i + 2)) ;;
            -*) i=$((i + 1)) ;;
            *) break ;;
          esac
        done
        txt=""
        while [ "$i" -lt "$end" ]; do txt="$txt ${WT[$i]}"; i=$((i + 1)); done
        run_nested "$txt" "$scwd" "$ph"
        return 0 ;;
      # Passes its input on, unchanged or cut by whole lines, only when it reads
      # nothing else and rewrites nothing: head/tail counting lines, sort and
      # uniq without counts. `head -c` cuts a name into its own ancestor.
      head|tail|sort|uniq)
        k=$((i + 1))
        while [ "$k" -lt "$end" ]; do
          case "${WF[$k]}" in *r*) return 0 ;; esac
          w="${WT[$k]}"
          case "$c" in
            head|tail) case "$w" in -n|-q|--quiet|-[0-9]*|-n[0-9+]*|--lines=*|[0-9]*|+[0-9]*) ;; *) return 0 ;; esac
              case "$w" in -n|-q|--quiet|--lines=*) ;; *[!0-9n+-]*) return 0 ;; esac ;;
            sort) case "$w" in -[bdfhnrsuRV]*) case "${w#-}" in *[!bdfhnrsuRV]*) return 0 ;; esac ;; *) return 0 ;; esac ;;
            uniq) case "$w" in -[udi]*) case "${w#-}" in *[!udi]*) return 0 ;; esac ;; *) return 0 ;; esac ;;
          esac
          k=$((k + 1))
        done
        SEG_KIND=pass; return 0 ;;
      # `ls NAMES…` lists names that resolve from its own cwd — non-code only
      # when every operand is a non-code file and no glob of them matches a
      # directory, whose contents ls would list instead.
      ls) [ "$top" = 1 ] && ls_seg $((i + 1)) "$end" "$scwd"; return 0 ;;
      # Launchers handed a command line as one string. A trap's runs later,
      # from wherever the shell then is — as a function body does (DEFER).
      trap)
        i=$((i + 1)); [ "${WT[$i]}" = -- ] && i=$((i + 1))
        case "${WT[$i]}" in -*|'') return 0 ;; esac
        case "${WF[$i]}" in *[Ec]*) unreadable_run; return 0 ;; esac
        k="$SEARCHES"
        run_nested "${WT[$i]}" "$scwd" "$ph"
        [ "$SEARCHES" != "$k" ] && DEFER=1
        return 0 ;;
      # su/runuser -c STRING (a login shell starts from home); with no -c they
      # start a shell nothing feeds — and no argv command.
      su|runuser)
        cs=""; cdir="$scwd"; k=$((i + 1))
        while [ "$k" -lt "$end" ]; do
          case "${WT[$k]}" in
            -|-l|--login) cdir="" ;;
            --command=*) cs=2; break ;;
            -c|--command) cs=1; k=$((k + 1)); break ;;
            --*) ;;
            -*c) case "${WT[$k]}" in *l*) cdir="" ;; esac; cs=1; k=$((k + 1)); break ;;
            -*l*) cdir="" ;;
          esac
          k=$((k + 1))
        done
        [ -n "$cs" ] && cmd_string "$cdir"
        return 0 ;;
      # flock [OPTS] FILE -c STRING, or FILE CMD…; script -c STRING
      # (util-linux), or script [OPTS] FILE CMD… (BSD). The -c is read only
      # where it can stand — a `-c` further on is the command's own.
      flock|script)
        k=$((i + 1)); cs=""
        while [ "$k" -lt "$end" ]; do
          case "$c:${WT[$k]}" in
            *:-c|*:--command) cs=1; k=$((k + 1)); break ;;
            *:--command=*) cs=2; break ;;
            flock:-w|flock:--wait|flock:--timeout|flock:-E|flock:--conflict-exit-code) k=$((k + 2)) ;;
            *:--) k=$((k + 1)); break ;;
            *:--*) k=$((k + 1)) ;;
            *:-*c) cs=1; k=$((k + 1)); break ;;
            *:-*) k=$((k + 1)) ;;
            *) break ;;
          esac
        done
        if [ -z "$cs" ] && [ "$c" = flock ]; then
          case "${WT[$((k + 1))]}" in
            -c|--command) cs=1; k=$((k + 2)) ;;
            --command=*) cs=2; k=$((k + 1)) ;;
          esac
        fi
        if [ -n "$cs" ]; then cmd_string "$scwd"; return 0; fi
        i=$((k + 1))                            # past the lock or log file
        continue ;;
      # GNU parallel: the words before `:::` are a command template whose `{}`
      # — or appended arguments — are names from anywhere.
      parallel)
        i=$((i + 1)); txt=""
        while [ "$i" -lt "$end" ]; do txt="$txt ${WT[$i]}"; i=$((i + 1)); done
        run_nested "$txt" "$scwd" "{}"
        return 0 ;;
      # Another host or a container — which may mount this tree. A search tool
      # among its words, or starting a quoted command line, is one the gate
      # cannot place.
      ssh|docker|podman|kubectl)
        i=$((i + 1))
        while [ "$i" -lt "$end" ]; do
          w="${WT[$i]}"
          case "${WF[$i]}" in *q*) w="${w%% *}" ;; *) w="${w##*/}" ;; esac
          case "$w" in
            grep|egrep|fgrep|rg|ag|ack) SEARCHES=$((SEARCHES + 1)); gate_here "$scwd"; SEG_KIND=search; return 0 ;;
          esac
          i=$((i + 1))
        done
        return 0 ;;
      echo|printf|man|which|type|whereis|whatis|apropos|info|tldr|help|true|false|:) return 0 ;;
      *) break ;;
    esac
  done
  # A program at a path that does not exist yet is one this command writes —
  # a script it cannot read.
  if [ "$i" -lt "$end" ]; then
    case "${WT[$i]}" in */*)
      abs_dir "${WT[$i]}" "${WF[$i]}" "$scwd"
      if [ -z "$ABS" ] || [ ! -e "$ABS" ]; then unreadable_run; return 0; fi ;;
    esac
  fi
  # A command this walker does not know, running a search tool among its
  # words: a search it cannot place. A quoted word is its data — a sed
  # address, a PR body — never a command line it runs; the launchers that do
  # run one are read above.
  while [ "$i" -lt "$end" ]; do
    case "${WF[$i]}" in *q*) ;; *)
      case "${WT[$i]##*/}" in
        grep|egrep|fgrep|rg|ag|ack) SEARCHES=$((SEARCHES + 1)); gate_here "$scwd"; SEG_KIND=search; return 0 ;;
      esac ;;
    esac
    i=$((i + 1))
  done
  return 0
}

# The command string a launcher's -c takes (cmd_walk's locals): WT[$k] itself
# when cs is 1, the value of its `--command=` when cs is 2. $1 its cwd.
cmd_string() {
  [ "$k" -lt "$end" ] || return 0
  case "${WF[$k]}" in *[Ec]*) unreadable_run; return 0 ;; esac
  if [ "$cs" = 1 ]; then run_nested "${WT[$k]}" "$1" "$ph"
  else run_nested "${WT[$k]#*=}" "$1" "$ph"; fi
}

# `ls NAMES…`: FED_ROOTS each operand as written (ls prints a name as given)
# and its cwd (a directory's entries print bare, and resolve from there);
# FED_NC when every operand is a non-code file that no directory hides behind.
# An option that changes what a line holds (-l, -F, -R) makes its output
# something other than names.
ls_seg() {   # $1 first argument's index, $2 end, $3 cwd
  local j="$1" end="$2" scwd="$3" w f names=1 nc=1 nops=0 dirs=0 a
  local -a al
  FED_ROOTS=(); FED_NC=0; FED_UNKNOWN=0
  if [ -n "$scwd" ]; then FED_ROOTS+=("$scwd"); else FED_UNKNOWN=1; fi
  while [ "$j" -lt "$end" ]; do
    w="${WT[$j]}"; f="${WF[$j]}"; j=$((j + 1))
    case "$f" in *[Ec]*) FED_UNKNOWN=1 ;; esac
    case "$f" in *r*) read_redir "$w"; [ -z "$RD_TGT" ] && j=$((j + 1)); continue ;; esac
    case "$w" in
      -d) dirs=1; continue ;;
      -[1aAdtrSUcu]*) case "${w#-}" in *[!1aAdtrSUcu]*) names=0 ;; *d*) dirs=1 ;; esac; continue ;;
      -*) names=0; continue ;;
    esac
    nops=$((nops + 1))
    brace_alts "$w" || { FED_UNKNOWN=1; continue; }
    al=("${BR[@]}")
    for a in "${al[@]}"; do
      abs_dir "$a" "$f" "$scwd"
      if [ -n "$ABS" ]; then FED_ROOTS+=("$ABS"); else FED_UNKNOWN=1; fi
    done
    noncode_file "$w" "" || { nc=0; continue; }
    [ "$dirs" = 1 ] && continue
    # The words the shell globs it into: one that is a directory is listed by
    # its contents, which can be anything.
    for a in "${al[@]}"; do
      ( cd "$scwd" 2>/dev/null || exit 1
        for e in $a; do [ -d "$e" ] && exit 1; done; exit 0 ) || nc=0
    done
  done
  [ "$nops" -gt 0 ] || nc=0
  FED_NC="$nc"
  if [ "$names" = 1 ]; then SEG_KIND=find; else SEG_KIND=other; fi
}

# A script a shell runs from the file $1 (flags $2, relative to $3): read when
# it can be — a regular file of at most 16 KB, named only once in the command
# (one the command also writes is not yet what will run) — and unreadable
# otherwise. $4 `here` when it runs in this shell (source).
run_script() {
  local w="$1" rest="$CMD" c=0 n
  [ -n "$w" ] || { unreadable_run; return 0; }
  abs_dir "$w" "$2" "$3"
  if [ -z "$ABS" ] || [ ! -f "$ABS" ]; then unreadable_run; return 0; fi
  while :; do
    case "$rest" in *"$w"*) rest="${rest#*"$w"}"; c=$((c + 1)) ;; *) break ;; esac
  done
  n="$(wc -c < "$ABS" 2>/dev/null)"; n="${n//[!0-9]/}"
  if [ "$c" -gt 1 ] || [ -z "$n" ] || [ "$n" -gt 16384 ]; then unreadable_run; return 0; fi
  run_nested "$(cat "$ABS" 2>/dev/null)" "$3" "" "$4"
}

# A shell given no script reads one from stdin: words [$1, $2) may redirect it,
# as may the redirections before the command (pre_in, pre_doc); a pipe is a
# script it cannot read. A here-doc was already read as commands.
stdin_script() {
  local k="$1" t="$pre_in" tf="$pre_in_f" doc="$pre_doc"
  while [ "$k" -lt "$2" ]; do
    case "${WF[$k]}" in *r*)
      read_redir "${WT[$k]}"
      case "$RD_KIND" in
        in)
          if [ -n "$RD_TGT" ]; then t="$RD_TGT"; tf="${WF[$k]}"
          else t="${WT[$((k + 1))]}"; tf="${WF[$((k + 1))]}"; fi ;;
        doc)
          if [ "${BASH_REMATCH[2]}" = '<<<' ]; then
            # A here-string: the script is that word.
            if [ -n "$RD_TGT" ]; then t="$RD_TGT"; tf="${WF[$k]}"
            else t="${WT[$((k + 1))]}"; tf="${WF[$((k + 1))]}"; fi
            case "$tf" in *[Ec]*) unreadable_run; return 0 ;; esac
            run_nested "$t" "$3" ""
            return 0
          fi
          doc=1 ;;
        dup|bad) unreadable_run; return 0 ;;
      esac ;;
    esac
    k=$((k + 1))
  done
  if [ -n "$t" ]; then run_script "$t" "$tf" "$3" ""; return 0; fi
  # A here-doc — its own, or one `cat <<EOF |` pipes in — was read already.
  [ "$doc" = 1 ] || [ "$SEG_HDOC" = 1 ] && return 0
  [ "$piped" = 1 ] && unreadable_run
  return 0
}

# `cd DIR` moves the cwd later commands search from — but only where it runs
# unconditionally in this shell. After `a && cd x`, `cd x || …`, `… | cd x`,
# `cd x &` or inside an if, a loop, a case or a function, the cwd is one of two
# places (or a subshell's), so it is unknown.
cd_seg() {   # $1 first argument's index, $2 end
  [ "${#FN_LV[@]}" -gt 0 ] && FN_CD=1
  cd_to "$1" "$2"
  defer_moved
}
cd_to() {
  local i="$1" end="$2" w f
  [ "$COMPOUND" -gt 0 ] && { EFF_CWD=""; return 0; }
  case "$SEG_PREV" in a|o|'|') EFF_CWD=""; return 0 ;; esac
  case "$SEG_NEXT" in '|'|o|'&') EFF_CWD=""; return 0 ;; esac
  while [ "$i" -lt "$end" ]; do
    case "${WT[$i]}" in -L|-P|-e|-@) i=$((i + 1)) ;; --) i=$((i + 1)); break ;; *) break ;; esac
  done
  if [ "$i" -ge "$end" ]; then w="$HOME"; f=""
  else w="${WT[$i]}"; f="${WF[$i]}"; fi
  [ "$w" = - ] && { EFF_CWD=""; return 0; }
  abs_dir "$w" "$f" "$EFF_CWD"
  if [ -n "$ABS" ]; then EFF_CWD="$(phys_path "$ABS")" || EFF_CWD=""; else EFF_CWD=""; fi
  return 0
}

# One command, between the separators $1 (before) and $2 (after). Its nested
# texts run first — a substitution before the command it sits in, a here-doc
# as that command's script.
seg_run() {
  local n="${#WT[@]}" piped=0 t hd=0
  local -a nest
  [ "$1" = '|' ] && piped=1
  [ "$piped" = 1 ] || PF_OK=0
  if [ "${#NEST[@]}" -gt 0 ]; then
    nest=("${NEST[@]}")
    for t in "${nest[@]}"; do
      case "$t" in $'\032'*) hd=1; t="${t#?}" ;; esac
      run_nested "$t" "$EFF_CWD" ""
    done
  fi
  SEG_HDOC="$hd"
  [ "$n" -gt 0 ] || return 0
  SEG_KIND=other; SEG_PREV="$1"; SEG_NEXT="$2"
  cmd_walk 0 "$n" "$EFF_CWD" "$piped" "" "" 1
  case "$SEG_KIND" in
    find) PF_OK=1; PF_ROOTS=("${FED_ROOTS[@]}"); PF_NC="$FED_NC"; PF_UNKNOWN="$FED_UNKNOWN" ;;
    filter|pass) ;;
    *) PF_OK=0 ;;
  esac
}

# Reads a nested command text $1 in its own right, from the cwd $2, and puts
# the enclosing command's state back after. $3 a placeholder an enclosing find
# or xargs substitutes into it. $4 `here` when the text runs in this shell (eval,
# source): a cd inside it carries over — or, when the command holding it may
# not run, leaves the cwd unknown. Past six levels it stops reading and, if the
# command names a search tool anywhere, gates.
run_nested() {
  local -a sw sf sn spr sfr
  local se="$EFF_CWD" sc="$COMPOUND" sp="$SEG_PREV" sx="$SEG_NEXT" sk="$SEG_KIND"
  local sok="$PF_OK" snc="$PF_NC" sun="$PF_UNKNOWN" sfn="$FED_NC" sfu="$FED_UNKNOWN" sph="$NEST_PH"
  local ne="$EFF_CWD" shd="$SEG_HDOC"
  sw=("${WT[@]}"); sf=("${WF[@]}"); sn=("${NEST[@]}")
  spr=("${PF_ROOTS[@]}"); sfr=("${FED_ROOTS[@]}")
  NEST_DEPTH=$((NEST_DEPTH + 1))
  if [ "$NEST_DEPTH" -gt 6 ]; then
    unreadable_run
  else
    [ -n "$3" ] && NEST_PH="$3"
    COMPOUND=0; PF_OK=0
    parse_text "$1" "$2"
    ne="$EFF_CWD"
  fi
  NEST_DEPTH=$((NEST_DEPTH - 1))
  WT=("${sw[@]}"); WF=("${sf[@]}"); NEST=("${sn[@]}")
  PF_ROOTS=("${spr[@]}"); FED_ROOTS=("${sfr[@]}")
  EFF_CWD="$se"; COMPOUND="$sc"; SEG_PREV="$sp"; SEG_NEXT="$sx"; SEG_KIND="$sk"
  PF_OK="$sok"; PF_NC="$snc"; PF_UNKNOWN="$sun"; FED_NC="$sfn"; FED_UNKNOWN="$sfu"; NEST_PH="$sph"
  SEG_HDOC="$shd"
  # Inside a function body, whatever it does to the cwd happens at each call.
  [ "$4" = here ] && [ "${#FN_LV[@]}" -gt 0 ] && FN_CD=1
  if [ "$4" = here ] && [ "$ne" != "$se" ]; then
    EFF_CWD="$ne"
    [ "$COMPOUND" -gt 0 ] && EFF_CWD=""
    case "$SEG_PREV" in a|o|'|') EFF_CWD="" ;; esac
    case "$SEG_NEXT" in '|'|o|'&') EFF_CWD="" ;; esac
    defer_moved
  fi
  return 0
}

# A command text $1, run from the cwd $2: its commands, one seg_run each. A
# separator F follows a function header (fn_open).
parse_text() {
  local line s n prev=';' FN_ARM=0 FN_CD=0
  local -a stack pfn FN_LV FN_CWD FN_SN
  stack=(); pfn=(); FN_LV=(); FN_CWD=(); FN_SN=()
  EFF_CWD="$2"
  WT=(); WF=(); NEST=()
  while IFS= read -r line; do
    case "$line" in
      $'\036'*)
        s="${line#?}"
        seg_run "$prev" "$s"
        WT=(); WF=(); NEST=()
        case "$s" in
          F) FN_ARM=1 ;;
          # A subshell that is a function's body: pfn holds the searches
          # counted before it, so its end can tell whether it held one.
          '(')
            stack+=("$EFF_CWD")
            if [ "$FN_ARM" = 1 ]; then FN_ARM=0; pfn+=("$SEARCHES"); else pfn+=(""); fi ;;
          ')')
            n="${#stack[@]}"
            if [ "$n" -gt 0 ]; then
              EFF_CWD="${stack[$((n - 1))]}"
              [ -n "${pfn[$((n - 1))]}" ] && [ "$SEARCHES" != "${pfn[$((n - 1))]}" ] && DEFER=1
              unset "stack[$((n - 1))]" "pfn[$((n - 1))]"
            else
              EFF_CWD=""
            fi ;;
        esac
        prev="$s" ;;
      $'\035'*) s="${line#?}"; NEST+=("${s//$'\034'/$'\n'}") ;;
      $'\033'*) unreadable_run ;;
      *) WF+=("${line%%$'\037'*}"); WT+=("${line#*$'\037'}") ;;
    esac
  done <<EOF
$(printf '%s' "$1" | awk "$SHELL_WORDS_AWK")
EOF
  seg_run "$prev" ';'
}

# The first path-like word of the command, quoted strings removed: what an
# allow that judged nothing kicks an index for, as it always has.
first_path_token() {
  local tok
  for tok in $1; do
    case "$tok" in
      -*) continue ;;
      *=*) continue ;;
      /*|./*|../*|"~"/*) printf '%s' "$tok"; return 0 ;;
      */*) printf '%s' "$tok"; return 0 ;;
    esac
  done
  return 0
}
kick_bash() {
  local p="$KICK_PATH"
  if [ -z "$p" ]; then
    set -f
    p="$(first_path_token "$(printf '%s' "$CMD" | sed -E "s/'[^']*'//g; s/\"[^\"]*\"//g")")"
    set +f
  fi
  kick_if_unindexed "${p:-$CWD}"
}

case "$TOOL" in
  Grep)
    GLOB="$(printf '%s' "$PAYLOAD" | jq -r '.tool_input.glob // empty' 2>/dev/null)"
    GTYPE="$(printf '%s' "$PAYLOAD" | jq -r '.tool_input.type // empty' 2>/dev/null)"
    GPATH="$(printf '%s' "$PAYLOAD" | jq -r '.tool_input.path // empty' 2>/dev/null)"
    SC_NC=0; SC_C=0; SC_TNC=0
    abs_dir "${GPATH:-.}" t "$CWD"
    GABS="$ABS"
    # A type or glob limits a directory's walk, never a file named as the path.
    if [ -n "$GABS" ] && [ -d "$GABS" ]; then
      [ -n "$GTYPE" ] && scope_type "$GTYPE"
      [ -n "$GLOB" ] && scope_word "$GLOB"
    fi
    [ -n "$GPATH" ] && noncode_file "$GPATH" "$GABS" && SC_NC=$((SC_NC + 1))
    # Allow when clearly scoped to non-code; otherwise judge where it searches.
    if [ "$SC_NC" -gt 0 ] && [ "$SC_C" = 0 ]; then
      kick_if_unindexed "${GPATH:-$CWD}"; exit 0
    fi
    # A path it cannot place (`~user/x`) is gated only where indexed code is.
    if [ -z "$GABS" ]; then
      gate_indexed && emit_deny "$GREP_MSG"
      kick_if_unindexed "$CWD"; exit 0
    fi
    judge_abs "$GABS" && exit 0
    emit_deny "$GREP_MSG"
    ;;
  Glob)
    GP="$(printf '%s' "$PAYLOAD" | jq -r '.tool_input.pattern // empty' 2>/dev/null)"
    GLOB_PATH="$(printf '%s' "$PAYLOAD" | jq -r '.tool_input.path // empty' 2>/dev/null)"
    # Redirect only code-targeted globs; arbitrary/non-code file discovery has
    # no graph equivalent, so allow it. Every word a brace group stands for
    # counts: `*.{ts,tsx}` is code.
    code=0
    if brace_alts "$GP"; then GALTS=("${BR[@]}"); else GALTS=("$GP"); code=1; fi
    shopt -s nocasematch
    for a in "${GALTS[@]}"; do [[ $a =~ $CODE_RE ]] && code=1; done
    shopt -u nocasematch
    if [ "$code" = 0 ]; then
      kick_if_unindexed "${GLOB_PATH:-$CWD}"; exit 0
    fi
    abs_dir "${GLOB_PATH:-.}" t "$CWD"
    base="$ABS"
    for a in "${GALTS[@]}"; do
      # The pattern's literal leading directories (`node_modules/x/**/*.js` ->
      # `node_modules/x`) are the tree it can match in; judge_abs climbs to
      # wherever a `..` after them can reach.
      prefix="$(printf '%s' "$a" | sed -E 's#(^|/)[^/]*[][*?{}].*$##')"
      rest="${a#"$prefix"}"; rest="${rest#/}"
      case "$prefix" in
        /*) ABS="$prefix" ;;
        '') ABS="$base" ;;
        *) ABS=""; [ -n "$base" ] && ABS="$base/$prefix" ;;
      esac
      if [ -z "$ABS" ]; then gate_indexed && emit_deny "$GLOB_MSG"; continue; fi
      [ -n "$rest" ] && ABS="${ABS%/}/$rest"
      judge_abs "$ABS" || emit_deny "$GLOB_MSG"
    done
    kick_if_unindexed "${GLOB_PATH:-$CWD}"; exit 0
    ;;
  Bash)
    CMD="$(printf '%s' "$PAYLOAD" | jq -r '.tool_input.command // empty' 2>/dev/null)"
    [ -n "$CMD" ] || exit 0
    # Does the command run a search tool against FILES? Read it as shell words:
    # a tool word at a command position — after a launcher (xargs, command, git,
    # env), inside a find -exec, a substitution, a here-doc fed to a shell or a
    # `sh -c` script — is a search; one quoted inside an argument (`git commit
    # -m "…grep…"`) is not, and neither is a grep that only filters piped input
    # (`ps … | grep x | grep -v grep`). Only a command that names a tool at all,
    # quotes and escapes removed (`g''rep`, `gr\ep`), or runs a script file
    # whose own text may (`bash x.sh`, `source x.sh`), is read.
    STRIPPED="${CMD//\\/}"; STRIPPED="${STRIPPED//\'/}"; STRIPPED="${STRIPPED//\"/}"
    if [[ $STRIPPED =~ $TOOL_WORD_RE ]] || [[ $STRIPPED =~ $SCRIPT_RE ]]; then
      parse_text "$CMD" "$CWD"
    fi
    if [ "$SEARCHES" = 0 ]; then kick_bash; exit 0; fi
    [ "$GATE" = 1 ] && gate_indexed && deny_or_ask "$GREP_MSG"
    for t in "${TARGETS[@]}"; do
      judge_abs "$t" || deny_or_ask "$GREP_MSG"
    done
    # Every search scoped to non-code, or reaching only what Cortex never indexed.
    kick_bash
    exit 0
    ;;
esac
exit 0
