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
# What the gate cannot read, it gates. A target only turns a denial into an
# allow when the whole command was read and every place the search can reach
# was resolved: an unquoted expansion, a launcher that moves the search
# (`git -C`), an xargs fed from anything but a judged `find`/`git ls-files`, a
# cd that may not have run, a tree holding an indexed checkout or a symlink
# into indexed code — each resolves to the denial this gate always issued for
# an unscoped search. Nested commands — a substitution, a here-doc fed to a
# shell, `sh -c`, `eval` — are read in their own right, six levels deep.
#
# Known limits, both toward denying: `cd x || exit 1; rg …` reads as a cd that
# may not have run, and a find -exec's `sh -c '… "$1"'` cannot be placed.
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
# the "conf" alternative.
NONCODE_RE='\.(md|markdown|mdx|txt|rst|json|jsonc|ya?ml|toml|lock|ini|cfg|conf|env|xml|csv|tsv|html?|svg|log|sql|gitignore|gitattributes|editorconfig|properties)([^a-zA-Z0-9]|$)'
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
canon() {
  if [ "$HAVE_REALPATH" = 1 ]; then realpath -q -- "$1" 2>/dev/null; return; fi
  phys_path "$1"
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
    t="$(phys_path "$t")" || continue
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
# judged as its nearest existing ancestor, the tree the search could reach —
# unless the path climbs out of what does not exist (`node_modules/*/../../src`),
# which lands wherever the expansion puts it.
judge_abs() {
  local p="$1"
  while [ ! -e "$p" ]; do
    [ -n "$p" ] && [ "$p" != / ] || return 1
    [ "${p##*/}" = .. ] && return 1
    p="${p%/*}"; [ -n "$p" ] || p=/
  done
  outside_index "$p"
}

# Absolute form of the word $1 (its flags $2) against the directory $3, in ABS;
# empty when it cannot be known — an expansion, or a relative word with no base.
abs_dir() {
  ABS=""
  case "$2" in *[eEc]*) return 0 ;; esac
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
# Not a shell parser — a tokenizer for the shapes agents write; what it
# misreads, the walker below resolves toward gating.
SHELL_WORDS_AWK='
function flush(  t, b) {
  if (!have) return
  gsub(/\n/, " ", tok)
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
  }
  tok = ""; have = 0; fl = ""
}
function endcmd(k) { print "\036" k; if (k == "|" && nd) hdpipe = 1; segcmd = "" }
function sep(k) { flush(); endcmd(k) }
function skipblank() { while (i < n && substr(buf, i + 1, 1) ~ /[ \t\n]/) i++ }
function nested(text) { gsub(/\n/, "\034", text); print "\035" text }
function heredocs(  k, rest, e, line, body, sink) {
  sink = 1
  for (k = 1; k <= nd; k++) {
    if (dc[k] ~ /^(cat|tee)$/) { if (hdpipe) sink = 0 }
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
    if (!sink) nested(body)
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
function subst_paren(  depth, ch, sq, dq, start) {
  depth = 0; sq = 0; dq = 0; start = i
  for (; i <= n; i++) {
    ch = substr(buf, i, 1); tok = tok ch
    if (sq) { if (ch == "\047") sq = 0; continue }
    if (ch == "\\") { i++; tok = tok substr(buf, i, 1); continue }
    if (dq) { if (ch == "\"") dq = 0; continue }
    if (ch == "\047") sq = 1
    else if (ch == "\"") dq = 1
    else if (ch == "(") depth++
    else if (ch == ")") { depth--; if (depth == 0) { nested(substr(buf, start + 1, i - start - 1)); return } }
  }
  nested(substr(buf, start + 1))
}
function subst_tick(  ch, start) {
  start = i
  for (i++; i <= n; i++) {
    ch = substr(buf, i, 1); tok = tok ch
    if (ch == "\\") { i++; tok = tok substr(buf, i, 1); continue }
    if (ch == "`") { nested(substr(buf, start + 1, i - start - 1)); return }
  }
  nested(substr(buf, start + 1))
}
{ buf = buf $0 "\n" }
END {
  n = length(buf); tok = ""; have = 0; fl = ""; q = ""; nd = 0; hdnext = 0; hdpipe = 0; segcmd = ""
  for (i = 1; i <= n; i++) {
    c = substr(buf, i, 1); d = substr(buf, i + 1, 1)
    if (q != "") {
      if (c == q) q = ""
      else if (q == "\"" && c == "\\" && (d == "\"" || d == "\\" || d == "$" || d == "`")) { tok = tok d; i++ }
      else if (q == "\"" && c == "$" && d == "(") { fl = fl "e"; tok = tok c; i++; subst_paren() }
      else if (q == "\"" && c == "`") { fl = fl "e"; tok = tok c; subst_tick() }
      else if (q == "\"" && c == "$" && d ~ /[A-Za-z_{0-9@*#?$!-]/) { fl = fl "e"; tok = tok c }
      else tok = tok c
      continue
    }
    if (c == "\047" || c == "\"") { q = c; have = 1; fl = fl "q" }
    else if (c == "$" && (d == "\047" || d == "\"")) { q = d; have = 1; fl = fl "q"; i++ }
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
    else if (c == ";") { if (d == ";" || d == "&") i++; sep(";") }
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
  flush()
}'

TOOL_WORD_RE='(^|[^A-Za-z0-9_.-])(grep|egrep|fgrep|rg|ag|ack)([^A-Za-z0-9_.-]|$)'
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
KICK_PATH=""          # the first path a search names, for the auto-index kick
SEG_PREV=""; SEG_NEXT=""; SEG_KIND=""
PF_OK=0; PF_ROOTS=(); PF_NC=0; PF_UNKNOWN=0       # a lister feeding this pipeline
FED_ROOTS=(); FED_NC=0; FED_UNKNOWN=0             # names a search is handed
FX=(); FXI=0                                      # a find expression, simplified

# Filter words: a glob, file regex or type a search restricts itself to.
# Counted into SC_NC / SC_C (non-code / code), case-insensitively, without a
# grep per word. An excluding glob (`!*.md`) restricts nothing it names.
scope_word() {
  case "$1" in '!'*) return 0 ;; esac
  shopt -s nocasematch
  [[ $1 =~ $NONCODE_RE ]] && SC_NC=$((SC_NC + 1))
  [[ $1 =~ $CODE_RE ]] && SC_C=$((SC_C + 1))
  shopt -u nocasematch
  return 0
}
# Only a type known to be non-code counts as non-code; any other (sh, lua, an
# unknown name) may be code the graph holds.
scope_type() {
  shopt -s nocasematch
  if [[ $1 =~ $NONCODE_TYPE_RE ]]; then SC_NC=$((SC_NC + 1)); else SC_C=$((SC_C + 1)); fi
  shopt -u nocasematch
  return 0
}
# A non-code file by its name: grep is the right tool for it wherever it is.
noncode_name() {
  local r=1
  shopt -s nocasematch
  [[ $1 =~ $NONCODE_RE ]] && ! [[ $1 =~ $CODE_RE ]] && r=0
  shopt -u nocasematch
  return "$r"
}
# A path operand ($1, absolute form $2 when known) that names a non-code FILE:
# judged by its last component, never through a `..` and never a directory
# (`docs.md/` can hold anything).
noncode_file() {
  local p="${1%/}"
  case "/$p/" in */../*) return 1 ;; esac
  [ -n "$2" ] && [ -d "$2" ] && return 1
  noncode_name "${p##*/}"
}

# A name test's pattern that matches only non-code names. A regex alternation
# (`.*\.(md|ts)`) can name code under a non-code suffix, so it never counts.
noncode_test() {
  case "$1" in *'|'*) return 1 ;; esac
  noncode_name "$1"
}

# The simplified find expression FX — ( ) ! -o, N+ for a name test on non-code,
# P for any other primary — is restricted to non-code names when every
# alternative holds a non-negated N+ (or a group that is restricted).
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
  local any=1
  while [ "$FXI" -lt "${#FX[@]}" ]; do
    case "${FX[$FXI]}" in
      -o|')') break ;;
      '!') FXI=$((FXI + 1)); fx_factor ;;      # negated: restricts nothing
      *) fx_factor && any=0 ;;
    esac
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
    p) pending=0 ;;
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
# names a find hands it — when that find's -name tests are non-code.
search_seg() {
  local tool="$1" j="$2" end="$3" scwd="$4" piped="$5" fed="$6" ph="$7"
  local w f r ch rest pending=1 endopts=0 want="" recursive=0 ph_seen=0 k filt=0 rewrites=0
  local stdin_file="$pre_in" stdin_flags="$pre_in_f" stdin_doc="$pre_doc"
  local -a opw opf
  opw=(); opf=()
  SC_NC=0; SC_C=0; SEG_UNKNOWN=0
  case "$tool" in grep|egrep|fgrep) ;; *) recursive=1 ;; esac
  while [ "$j" -lt "$end" ]; do
    w="${WT[$j]}"; f="${WF[$j]}"; j=$((j + 1))
    # An unquoted expansion may split into anything, extra paths included.
    case "$f" in *E*|*c*) SEG_UNKNOWN=1 ;; esac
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
        --files) pending=0; continue ;;
        --only-matching|--replace=*|--output=*) rewrites=1 ;;
        --replace|--output) rewrites=1 ;;
      esac
      case "$w" in
        --only-matching) continue ;;
        --*=*) long_kind "$tool" "${w%%=*}"; take_value "$OPTK" "${w#*=}" "$f"; continue ;;
        --*)
          long_kind "$tool" "$w"
          if [ -n "$OPTK" ]; then [ "$OPTK" = p ] && pending=0; want="$OPTK"; fi
          continue ;;
        -?*)
          rest="${w#-}"
          while [ -n "$rest" ]; do
            ch="${rest:0:1}"; rest="${rest:1}"
            case "$tool" in grep|egrep|fgrep) case "$ch" in r|R) recursive=1 ;; esac ;; esac
            # Printing only the match, or a replacement, rewrites the lines.
            case "$tool:$ch" in *:o|rg:r) rewrites=1 ;; esac
            short_kind "$tool" "$ch"
            if [ -n "$OPTK" ]; then
              [ "$OPTK" = p ] && pending=0
              if [ -n "$rest" ]; then take_value "$OPTK" "$rest" "$f"; else want="$OPTK"; fi
              break
            fi
          done
          continue ;;
      esac
    fi
    if [ "$pending" = 1 ]; then pending=0; continue; fi
    if [ -n "$ph" ]; then
      case "$w" in
        "$ph") ph_seen=1; continue ;;
        *"$ph"*)
          # A placeholder inside a longer word: each handed name is put in its
          # place. One that climbs (`{}/../src`) can land anywhere above it.
          ph_seen=1
          case "/$w/" in */../*) SEG_UNKNOWN=1; continue ;; esac
          for r in "${FED_ROOTS[@]}"; do opw+=("${w//"$ph"/$r}"); opf+=("$f"); done
          continue ;;
      esac
    fi
    [ "$w" = - ] && continue                    # stdin, named
    # git's pathspec magic (`:/`, `:(top)`) resolves from the top of the tree.
    if [ "$tool" = git-grep ]; then case "$w" in :*) SEG_UNKNOWN=1; continue ;; esac; fi
    opw+=("$w"); opf+=("$f")
  done
  [ "$fed" = unknown ] && SEG_UNKNOWN=1
  if [ "${#opw[@]}" = 0 ] && [ "$fed" != unknown ] && [ "$fed" != fed ] && [ "$ph_seen" = 0 ]; then
    if [ -n "$stdin_file" ]; then
      opw+=("$stdin_file"); opf+=("$stdin_flags")
    else
      # No path given. grep without -r reads stdin; rg/ag/ack read a piped or
      # redirected stdin; git grep and a recursive grep search the cwd.
      # A filter passes on (a subset of) the lines it reads — unless it prints
      # only the match or a replacement, which is not the lines it was handed.
      case "$tool" in
        git-grep) ;;
        grep|egrep|fgrep) [ "$recursive" = 1 ] || { seg_filter; return 0; } ;;
        *) if [ "$piped" = 1 ] || [ "$stdin_doc" = 1 ]; then seg_filter; return 0; fi ;;
      esac
      opw+=(.); opf+=("")
    fi
  fi
  SEG_KIND=search
  SEARCHES=$((SEARCHES + 1))
  if [ "$SEG_UNKNOWN" = 1 ]; then GATE=1; return 0; fi
  [ "$SC_NC" -gt 0 ] && [ "$SC_C" = 0 ] && filt=1
  k=0
  while [ "$k" -lt "${#opw[@]}" ]; do
    w="${opw[$k]}"; f="${opf[$k]}"; k=$((k + 1))
    abs_dir "$w" "$f" "$scwd"
    [ -z "$KICK_PATH" ] && [ -n "$ABS" ] && KICK_PATH="$ABS"
    # Scoped to non-code by a filter or by its own name: no need to judge it.
    [ "$filt" = 1 ] && continue
    noncode_file "$w" "$ABS" && continue
    [ -n "$ABS" ] || { GATE=1; return 0; }
    TARGETS+=("$ABS")
  done
  if [ "$fed" = fed ] || [ "$ph_seen" = 1 ]; then
    [ "$FED_UNKNOWN" = 1 ] && { GATE=1; return 0; }
    [ "$filt" = 1 ] || [ "$FED_NC" = 1 ] || TARGETS+=("${FED_ROOTS[@]}")
  fi
  return 0
}
seg_filter() { if [ "$rewrites" = 1 ]; then SEG_KIND=other; else SEG_KIND=filter; fi; }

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
        k="$j"
        while [ "$k" -lt "$end" ]; do
          case "${WT[$k]}" in ';'|'+') break ;; esac
          k=$((k + 1))
        done
        # -execdir runs in each found directory: relative operands are unknown.
        ex_s+=("$j"); ex_e+=("$k")
        case "$w" in -exec|-ok) ex_d+=("$scwd") ;; *) ex_d+=("") ;; esac
        FX+=(P); names=0; j=$((k + 1)) ;;
      -printf|-ls) FX+=(P); names=0; [ "$w" = -printf ] && j=$((j + 1)) ;;
      -fprintf) FX+=(P); j=$((j + 2)) ;;
      -type|-xtype|-maxdepth|-mindepth|-newer|-anewer|-cnewer|-Bnewer|-newer??|-perm|-size|-user|-group|-uid|-gid|-mtime|-mmin|-atime|-amin|-ctime|-cmin|-Btime|-Bmin|-links|-inum|-samefile|-fstype|-used|-regextype|-context|-lname|-ilname|-flags|-fprint|-fprint0|-fls)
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
  SEARCHES=$((SEARCHES + 1)); GATE=1; SEG_KIND=search
}

# The command in WT/WF[$1 .. $2-1]: steps over assignments, keywords,
# redirections and launchers to the command they run. $3 its cwd, $4 1 when its
# stdin is a pipe, $5/$6 the names it is handed (see search_seg), $7 1 for a
# command the shell runs itself (where cd, a compound's depth and a pipeline's
# lister count).
cmd_walk() {
  local i="$1" end="$2" scwd="$3" piped="$4" fed="$5" ph="$6" top="$7" w f c k xph xin moved=""
  local pre_in="" pre_in_f="" pre_doc=0 txt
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
        # leaves the cwd unknown (cd_seg).
        if|while|until|'{') [ "$top" = 1 ] && COMPOUND=$((COMPOUND + 1)); i=$((i + 1)); continue ;;
        fi|done|esac|'}')
          [ "$top" = 1 ] && [ "$COMPOUND" -gt 0 ] && COMPOUND=$((COMPOUND - 1))
          i=$((i + 1)); continue ;;
        for|select|case) [ "$top" = 1 ] && COMPOUND=$((COMPOUND + 1)); return 0 ;;
        function) i=$((i + 2)); continue ;;
        '!'|then|else|elif|do|time) i=$((i + 1)); continue ;;
      esac ;;
    esac
    if [[ $w =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; then i=$((i + 1)); continue; fi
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
      popd) [ "$top" = 1 ] && EFF_CWD=""; return 0 ;;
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
            -u|--unset|-P|-S|--split-string) i=$((i + 2)) ;;
            -*) i=$((i + 1)) ;;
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
            -D?*|--chdir=*) scwd=""; i=$((i + 1)) ;;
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
      # -c reads a file or stdin — a here-doc the tokenizer already handed on.
      sh|bash|zsh|dash|ksh)
        i=$((i + 1)); k=0
        while [ "$i" -lt "$end" ]; do
          w="${WT[$i]}"
          case "$w" in
            -o|+o|-O|+O|--rcfile|--init-file) i=$((i + 2)) ;;
            --*) i=$((i + 1)) ;;
            -*c*) k=1; i=$((i + 1)) ;;
            [-+]*) i=$((i + 1)) ;;
            *) break ;;
          esac
        done
        [ "$k" = 1 ] && [ "$i" -lt "$end" ] || return 0
        case "${WF[$i]}" in *[Ec]*) unreadable_run; return 0 ;; esac
        run_nested "${WT[$i]}" "$scwd" "$ph"
        return 0 ;;
      eval)
        i=$((i + 1)); txt=""
        while [ "$i" -lt "$end" ]; do
          case "${WF[$i]}" in *r*) ;; *) txt="$txt ${WT[$i]}" ;; esac
          i=$((i + 1))
        done
        run_nested "$txt" "$scwd" "$ph"
        return 0 ;;
      # Passes its input on, unchanged or cut, only when it reads nothing else:
      # every word an option or a count.
      head|tail|sort|uniq)
        k=$((i + 1))
        while [ "$k" -lt "$end" ]; do
          case "${WF[$k]}" in *r*) return 0 ;; esac
          case "${WT[$k]}" in -*) ;; ''|*[!0-9]*) return 0 ;; esac
          k=$((k + 1))
        done
        SEG_KIND=pass; return 0 ;;
      echo|printf|man|which|type|whereis|whatis|apropos|info|tldr|help|true|false|:) return 0 ;;
      *) break ;;
    esac
  done
  # A command this walker does not know, running a search tool among its
  # words: a search it cannot place.
  while [ "$i" -lt "$end" ]; do
    case "${WF[$i]}" in *q*) ;; *)
      case "${WT[$i]##*/}" in
        grep|egrep|fgrep|rg|ag|ack) SEARCHES=$((SEARCHES + 1)); GATE=1; SEG_KIND=search; return 0 ;;
      esac ;;
    esac
    i=$((i + 1))
  done
  return 0
}

# `cd DIR` moves the cwd later commands search from — but only where it runs
# unconditionally in this shell. After `a && cd x`, `cd x || …`, `… | cd x`,
# `cd x &` or inside an if, a loop, a case or a function, the cwd is one of two
# places (or a subshell's), so it is unknown.
cd_seg() {   # $1 first argument's index, $2 end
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
  local n="${#WT[@]}" piped=0 t
  local -a nest
  [ "$1" = '|' ] && piped=1
  [ "$piped" = 1 ] || PF_OK=0
  if [ "${#NEST[@]}" -gt 0 ]; then
    nest=("${NEST[@]}")
    for t in "${nest[@]}"; do run_nested "$t" "$EFF_CWD" ""; done
  fi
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
# or xargs substitutes into it. Past six levels it stops reading and, if the
# command names a search tool anywhere, gates.
run_nested() {
  local -a sw sf sn spr sfr
  local se="$EFF_CWD" sc="$COMPOUND" sp="$SEG_PREV" sx="$SEG_NEXT" sk="$SEG_KIND"
  local sok="$PF_OK" snc="$PF_NC" sun="$PF_UNKNOWN" sfn="$FED_NC" sfu="$FED_UNKNOWN" sph="$NEST_PH"
  sw=("${WT[@]}"); sf=("${WF[@]}"); sn=("${NEST[@]}")
  spr=("${PF_ROOTS[@]}"); sfr=("${FED_ROOTS[@]}")
  NEST_DEPTH=$((NEST_DEPTH + 1))
  if [ "$NEST_DEPTH" -gt 6 ]; then
    unreadable_run
  else
    [ -n "$3" ] && NEST_PH="$3"
    COMPOUND=0; PF_OK=0
    parse_text "$1" "$2"
  fi
  NEST_DEPTH=$((NEST_DEPTH - 1))
  WT=("${sw[@]}"); WF=("${sf[@]}"); NEST=("${sn[@]}")
  PF_ROOTS=("${spr[@]}"); FED_ROOTS=("${sfr[@]}")
  EFF_CWD="$se"; COMPOUND="$sc"; SEG_PREV="$sp"; SEG_NEXT="$sx"; SEG_KIND="$sk"
  PF_OK="$sok"; PF_NC="$snc"; PF_UNKNOWN="$sun"; FED_NC="$sfn"; FED_UNKNOWN="$sfu"; NEST_PH="$sph"
}

# A command text $1, run from the cwd $2: its commands, one seg_run each.
parse_text() {
  local line s n prev=';'
  local -a stack
  stack=()
  EFF_CWD="$2"
  WT=(); WF=(); NEST=()
  while IFS= read -r line; do
    case "$line" in
      $'\036'*)
        s="${line#?}"
        seg_run "$prev" "$s"
        WT=(); WF=(); NEST=()
        case "$s" in
          '(') stack+=("$EFF_CWD") ;;
          ')')
            n="${#stack[@]}"
            if [ "$n" -gt 0 ]; then
              EFF_CWD="${stack[$((n - 1))]}"; unset "stack[$((n - 1))]"
            else
              EFF_CWD=""
            fi ;;
        esac
        prev="$s" ;;
      $'\035'*) s="${line#?}"; NEST+=("${s//$'\034'/$'\n'}") ;;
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
    SC_NC=0; SC_C=0
    [ -n "$GTYPE" ] && scope_type "$GTYPE"
    [ -n "$GLOB" ] && scope_word "$GLOB"
    abs_dir "${GPATH:-.}" t "$CWD"
    GABS="$ABS"
    [ -n "$GPATH" ] && noncode_file "$GPATH" "$GABS" && SC_NC=$((SC_NC + 1))
    # Allow when clearly scoped to non-code; otherwise judge where it searches.
    if [ "$SC_NC" -gt 0 ] && [ "$SC_C" = 0 ]; then
      kick_if_unindexed "${GPATH:-$CWD}"; exit 0
    fi
    [ -n "$GABS" ] && judge_abs "$GABS" && exit 0
    emit_deny "$GREP_MSG"
    ;;
  Glob)
    GP="$(printf '%s' "$PAYLOAD" | jq -r '.tool_input.pattern // empty' 2>/dev/null)"
    GLOB_PATH="$(printf '%s' "$PAYLOAD" | jq -r '.tool_input.path // empty' 2>/dev/null)"
    # Redirect only code-targeted globs; arbitrary/non-code file discovery has
    # no graph equivalent, so allow it.
    if ! printf '%s' "$GP" | grep -Eiq "$CODE_RE"; then
      kick_if_unindexed "${GLOB_PATH:-$CWD}"; exit 0
    fi
    abs_dir "${GLOB_PATH:-.}" t "$CWD"
    base="$ABS"
    # The pattern's literal leading directories (`node_modules/x/**/*.js` ->
    # `node_modules/x`) are the tree it can match in.
    prefix="$(printf '%s' "$GP" | sed -E 's#(^|/)[^/]*[][*?{}].*$##')"
    # A `..` past the first wildcard climbs out of that tree to anywhere.
    case "/${GP#"$prefix"}/" in */../*) emit_deny "$GLOB_MSG" ;; esac
    case "$prefix" in
      /*) ABS="$prefix" ;;
      '') ABS="$base" ;;
      *) [ -n "$base" ] && ABS="$base/$prefix" ;;
    esac
    [ -n "$ABS" ] && judge_abs "$ABS" && exit 0
    emit_deny "$GLOB_MSG"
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
    # quotes and escapes removed (`g''rep`, `gr\ep`), is read.
    STRIPPED="${CMD//\\/}"; STRIPPED="${STRIPPED//\'/}"; STRIPPED="${STRIPPED//\"/}"
    [[ $STRIPPED =~ $TOOL_WORD_RE ]] && parse_text "$CMD" "$CWD"
    if [ "$SEARCHES" = 0 ]; then kick_bash; exit 0; fi
    [ "$GATE" = 1 ] && deny_or_ask "$GREP_MSG"
    for t in "${TARGETS[@]}"; do
      judge_abs "$t" || deny_or_ask "$GREP_MSG"
    done
    # Every search scoped to non-code, or reaching only what Cortex never indexed.
    kick_bash
    exit 0
    ;;
esac
exit 0
