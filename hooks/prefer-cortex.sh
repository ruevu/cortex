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
# when something it searches is code Cortex actually holds. A gitignored or
# vendored tree (node_modules, a build output) inside an indexed repo is in
# neither the graph nor search_code's ripgrep walk — which honors .gitignore —
# so redirecting there pointed at a tool that cannot answer, and left the
# user-approved escape as the only retrieval path. See targets_outside_index.
#
# Escape hatches (so a genuine code grep is never permanently wedged):
#   - scope the search to non-code files (a non-code glob / file arg), or
#   - add the token `cortex:grep-ok` to a Bash grep/rg command. This does NOT
#     authorize the grep: it converts the denial into `ask`, so the USER
#     approves it. The token is written by the model, so auto-allowing it made
#     this gate advisory rather than enforcing (decision D-7ca7).
#
# Degrade-safe by construction: ANY failure, missing jq, empty payload, or
# unindexed repo → exit 0 with no output (allow). A hook bug must never block
# the user's tools.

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

# --- Target resolution -------------------------------------------------------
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

# First path-like token in a Bash command: starts with / ./ ../ ~ or contains
# a slash; not a -flag; not an =assignment. Quoted literals already stripped by
# the caller. Prints the first match (empty if none).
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

# Resolve the SEARCH TARGET (not necessarily the cwd) and its git root.
TARGET_PATH=""
case "$TOOL" in
  Grep|Glob)
    TARGET_PATH="$(printf '%s' "$PAYLOAD" | jq -r '.tool_input.path // empty' 2>/dev/null)"
    ;;
  Bash)
    _CMD="$(printf '%s' "$PAYLOAD" | jq -r '.tool_input.command // empty' 2>/dev/null)"
    _CMD_STRIPPED="$(printf '%s' "$_CMD" | sed -E "s/'[^']*'//g; s/\"[^\"]*\"//g")"
    # Pass the stripped command as a SINGLE quoted arg: first_path_token splits
    # it internally via `for tok in $1`. Unquoting here would make $1 only the
    # first word (the tool name), so the path token is never seen.
    TARGET_PATH="$(first_path_token "$_CMD_STRIPPED")"
    ;;
esac

TARGET_ROOT=""
if [ -n "$TARGET_PATH" ]; then
  TARGET_ROOT="$(git_root_of "$TARGET_PATH")"
fi
# Bare pattern (no path arg) or unresolvable target → fall back to cwd's root.
if [ -z "$TARGET_ROOT" ]; then
  TARGET_ROOT="$(git_root_of "$CWD")"
fi

# Index gate, now anchored to the TARGET repo. Unindexed → kick off a detached
# index for next time (if it's a real git root), then allow immediately.
if [ -n "$TARGET_ROOT" ] && repo_indexed "$TARGET_ROOT"; then
  indexed=1
else
  # Unindexed target. If it's a real git root (high-certainty), kick off a
  # detached index for next time. Either way, allow the grep now.
  if [ -n "$TARGET_ROOT" ]; then maybe_bg_index "$TARGET_ROOT"; fi
  exit 0
fi

# Code vs non-code file signals. NONCODE = grep is the right tool; CODE =
# redirect. Anchored to a separator/end so "config" in a path doesn't match
# the "conf" alternative.
NONCODE_RE='\.(md|markdown|mdx|txt|rst|json|jsonc|ya?ml|toml|lock|ini|cfg|conf|env|xml|csv|tsv|html?|svg|log|sql|gitignore|gitattributes|editorconfig|properties)([^a-zA-Z0-9]|$)'
CODE_RE='\.(ts|tsx|js|jsx|mjs|cjs|py|go|rs|java|c|h|cc|cpp|hpp|cxx|rb|php|swift|kt|kts|scala|vue|svelte|cs|mm|sh|bash|zsh)([^a-zA-Z0-9]|$)'
CODE_TYPE_RE='^(ts|tsx|typescript|js|jsx|javascript|py|python|go|rust|rs|java|c|cpp|cxx|ruby|rb|php|swift|kotlin|kt|scala|vue|svelte|cs|csharp)$'

GREP_MSG='This repo is indexed by Cortex. Use search_code(pattern="…") — the same ripgrep search, but each hit is annotated with its enclosing function/class. For a symbol by name use search_graph(name_pattern="…"); for callers/callees use trace_path; to read the code around a hit use get_code_snippet. Grep is fine for NON-code files (configs/docs/JSON) — scope it to those (a non-code glob/path) and it passes. It is also fine for code Cortex never indexed (gitignored or vendored trees such as node_modules, build output): name that path in the search and it passes.'

GLOB_MSG='This repo is indexed by Cortex. To find code by name use search_graph(name_pattern="…"), or get_architecture for structure — not Glob over source files. Glob is fine for non-code files: scope the pattern to those (e.g. **/*.md, **/*.json) and it passes. It is also fine under a tree Cortex never indexed (e.g. node_modules/pkg/**/*.js).'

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

# --- Targets outside the index -------------------------------------------------
# The index gate above anchors on a target REPO, which is too coarse inside an
# indexed checkout: node_modules, a build output and a vendored tree all sit
# under the indexed root, yet the indexer skipped them (.gitignore, its
# skip-list, a .cortexignore) and search_code cannot reach them either — it runs
# ripgrep from the checkout root, and ripgrep honors .gitignore. A denial there
# redirected to two tools that both come back empty. So before any denial below,
# the gate asks of every path the search names: did Cortex index it? Only if
# some target is indexed code does the denial stand.
#
# Asked lazily — only on the way to a deny — so a search that passes anyway, and
# every non-search command, pays nothing. Every "can't tell" resolves toward
# gating (the old behavior), never toward a silent hole.

# Absolute form of $1, relative to the directory $2. Fails when $1 is relative
# and the base is unknown (a `cd` the tokenizer could not follow).
abs_of() {
  case "$1" in
    /*) printf '%s' "$1" ;;
    "~") printf '%s' "$HOME" ;;
    "~"/*) printf '%s/%s' "$HOME" "${1#\~/}" ;;
    *) [ -n "$2" ] || return 1; printf '%s/%s' "$2" "$1" ;;
  esac
}

# Symlink-resolved form of an EXISTING absolute path; fails if it doesn't exist.
# Physical so a workspace link under node_modules (-> ../packages/core) is judged
# where its code lives, which is the path the graph records.
phys_path() {
  local p="$1" d
  if [ -d "$p" ]; then (CDPATH= cd -- "$p" 2>/dev/null && pwd -P); return; fi
  [ -e "$p" ] || return 1
  d="${p%/*}"; [ -n "$d" ] || d=/
  d="$(CDPATH= cd -- "$d" 2>/dev/null && pwd -P)" || return 1
  printf '%s/%s' "${d%/}" "${p##*/}"
}

# Does the graph DB $1 hold NO file at or under the repo-relative path $2?
# 0 = provably none. 1 = it does, or we could not tell (no sqlite3, a
# placeholder or corrupt DB, a schema without `nodes`).
#
# `nodes` rows of kind 'file' are the indexed file set (GraphStore's schema; the
# session banner's "N files" is the same count). The range test is the prefix
# match `REL/…`, in a form the (kind, file_path) index can serve.
#
# The live DB is in WAL mode, and while the MCP server holds it open a fresh
# index can sit uncheckpointed in db-wal — so read with mode=ro, which sees the
# WAL. macOS's /usr/bin/sqlite3 refuses mode=ro when no -shm exists, which is
# exactly when nothing holds the DB open and the WAL has been checkpointed into
# the main file; immutable=1 reads that file directly, and correctly.
graph_lacks() {
  local db="$1" rel="$2" q sql uri out
  command -v sqlite3 >/dev/null 2>&1 || return 1
  q="${rel//\'/\'\'}"
  sql="SELECT EXISTS(SELECT 1 FROM nodes WHERE kind='file' AND (file_path='$q' OR (file_path>'$q/' AND file_path<'${q}0')));"
  # Escape the three characters a file: URI gives meaning to.
  uri="${db//%/%25}"; uri="${uri//\?/%3f}"; uri="${uri//#/%23}"
  out="$(sqlite3 -init /dev/null -batch -noheader "file:$uri?mode=ro" "$sql" 2>/dev/null)" \
    || out="$(sqlite3 -init /dev/null -batch -noheader "file:$uri?mode=ro&immutable=1" "$sql" 2>/dev/null)" \
    || return 1
  [ "$out" = "0" ]
}

# Is the EXISTING absolute path $1 outside what Cortex indexed?
# 0 = outside (grep is the right tool there), 1 = inside, or unknown.
outside_index() {
  local phys root rel db
  phys="$(phys_path "$1")" || return 1
  root="$(git_root_of "$phys")"
  [ -n "$root" ] || return 0                 # in no git repo at all
  if ! repo_indexed "$root"; then            # a checkout Cortex never indexed
    maybe_bg_index "$root"
    return 0
  fi
  [ "$phys" != "$root" ] || return 1         # the indexed checkout itself
  rel="${phys#"$root"/}"
  [ "$rel" != "$phys" ] || return 1
  git -C "$root" check-ignore -q -- "$rel" 2>/dev/null && return 0
  for db in "$root/.cortex/db" "$root/.cortex/graph.db"; do
    [ -s "$db" ] || continue
    graph_lacks "$db" "$rel" && return 0
    return 1
  done
  return 1
}

# Judge one path a search names ($1, relative to $2). A word that is not a real
# path (a pattern, a `{}`) is no evidence either way: skipped, not counted.
NAMED=0
judge() {
  local abs
  abs="$(abs_of "$1" "$2")" || return 1
  [ -e "$abs" ] || return 0
  NAMED=$((NAMED + 1))
  outside_index "$abs"
}

# Shell words, one per line. A line holding just \036 ends a simple command;
# \036| ends one whose successor reads it through a pipe. Quotes are removed but
# their content kept as ONE word, so a quoted pattern still occupies the pattern
# position and a quoted path is still a path. Not a shell parser — a tokenizer
# for the shapes agents write; anything it misplaces resolves toward gating.
SHELL_WORDS_AWK='
function flush() { if (have) { gsub(/\n/, " ", tok); print tok } tok = ""; have = 0 }
function sep(k) { flush(); print "\036" k }
{ buf = buf $0 "\n" }
END {
  n = length(buf); tok = ""; have = 0; q = ""
  for (i = 1; i <= n; i++) {
    c = substr(buf, i, 1); d = substr(buf, i + 1, 1)
    if (q != "") {
      if (c == q) q = ""
      else if (q == "\"" && c == "\\" && (d == "\"" || d == "\\" || d == "$" || d == "`")) { tok = tok d; i++ }
      else tok = tok c
      continue
    }
    if (c == "\047" || c == "\"") { q = c; have = 1 }
    else if (c == "\\") { if (d != "\n") { tok = tok d; have = 1 } i++ }
    else if (c == "#" && !have) { while (i < n && substr(buf, i + 1, 1) != "\n") i++ }
    else if (c == " " || c == "\t") flush()
    else if (c == "\n" || c == ";" || c == "(" || c == ")") sep("")
    else if (c == "|") { if (d == "|") { i++; sep("") } else sep("|") }
    else if (c == "&") {
      if (tok ~ /[<>]$/ || d == ">") { tok = tok c; have = 1 }
      else { if (d == "&") i++; sep("") }
    }
    else { tok = tok c; have = 1 }
  }
  flush()
}'

# One simple command: $1 is 1 when its stdin is a pipe, the rest are its words.
# Follows `cd`, judges `find`'s roots, and judges a search tool's PATH operands
# — never its pattern. Returns 1 as soon as one target is inside the index.
EFF_CWD=""
bash_segment() {
  local piped="$1" fed=0 tool="" w
  shift
  while [ $# -gt 0 ]; do case "$1" in [A-Za-z_]*=*) shift ;; *) break ;; esac; done
  [ $# -gt 0 ] || return 0
  case "${1##*/}" in
    cd)
      case "${2:-}" in -*) EFF_CWD=""; return 0 ;; esac
      EFF_CWD="$(phys_path "$(abs_of "${2:-$HOME}" "$EFF_CWD")")" || EFF_CWD=""
      return 0
      ;;
    find)
      # Roots run from after the leading options to the first predicate. An
      # -exec'd search runs on find's own results, so the roots ARE its targets.
      local roots=0
      shift
      while [ $# -gt 0 ]; do case "$1" in -H|-L|-P|-E|-X|-d|-s|-x) shift ;; *) break ;; esac; done
      while [ $# -gt 0 ]; do
        case "$1" in -*|'('|'!') break ;; esac
        roots=1
        judge "$1" "$EFF_CWD" || return 1
        shift
      done
      [ "$roots" = 1 ] || judge . "$EFF_CWD" || return 1
      return 0
      ;;
  esac
  # Locate the search tool; what precedes it (xargs, command, git, env) is a
  # launcher, and xargs means the file list arrives on stdin.
  while [ $# -gt 0 ]; do
    w="${1##*/}"
    shift
    case "$w" in
      grep|egrep|fgrep|rg|ag|ack) tool="$w"; break ;;
      xargs) fed=1 ;;
    esac
  done
  [ -n "$tool" ] || return 0
  local pending=1 skip=0 endopts=0 before="$NAMED"
  for w in "$@"; do
    if [ "$skip" = 1 ]; then skip=0; continue; fi
    if [ "$endopts" = 0 ]; then
      case "$w" in
        --) endopts=1; continue ;;
        -e|-f|--regexp|--file) pending=0; skip=1; continue ;;
        --regexp=*|--file=*) pending=0; continue ;;
        -A|-B|-C|-m|-d|-D|--max-count|--context|--after-context|--before-context|--max-depth)
          skip=1; continue ;;
        -t|-T|-g|-j|-M|-E|-r|--type|--type-not|--glob|--iglob|--replace|--threads|--sort|--sortr|--encoding|--max-filesize)
          [ "$tool" = rg ] && skip=1; continue ;;
        --files) [ "$tool" = rg ] && pending=0; continue ;;
        -*) continue ;;
        *[\<\>]*)
          # `2>/dev/null` carries its own target; a bare `>`/`2>` takes the next word.
          case "$w" in *[\<\>]) skip=1 ;; esac
          continue ;;
      esac
    fi
    if [ "$pending" = 1 ]; then pending=0; continue; fi
    judge "$w" "$EFF_CWD" || return 1
  done
  [ "$NAMED" -gt "$before" ] && return 0
  # No path operand of its own: a search fed through a pipe or xargs reads its
  # input from upstream (whose `find` roots were judged there); otherwise it
  # searches the directory it runs in.
  [ "$piped" = 1 ] || [ "$fed" = 1 ] && return 0
  judge . "$EFF_CWD"
}

# 0 when EVERY path the search names is outside the index (and it names one).
# A search that names no path searches its working directory, judged the same.
targets_outside_index() {
  local base prefix line piped=0 seg_piped
  NAMED=0
  case "$TOOL" in
    Grep)
      judge "${GPATH:-.}" "$CWD" || return 1
      ;;
    Glob)
      base="$CWD"
      [ -n "$GLOB_PATH" ] && { base="$(abs_of "$GLOB_PATH" "$CWD")" || return 1; }
      # The pattern's literal leading directories (`node_modules/x/**/*.js` ->
      # `node_modules/x`) are the tree it can match in.
      prefix="$(printf '%s' "$GP" | sed -E 's#(^|/)[^/]*[][*?{}].*$##')"
      judge "${prefix:-.}" "$base" || return 1
      ;;
    Bash)
      local -a words
      words=()
      EFF_CWD="$CWD"
      while IFS= read -r line; do
        case "$line" in
          $'\036'*)
            seg_piped=0; [ "$line" = $'\036|' ] && seg_piped=1
            bash_segment "$piped" "${words[@]}" || return 1
            words=(); piped="$seg_piped"
            continue ;;
        esac
        words+=("$line")
      done <<EOF
$(printf '%s' "$CMD" | awk "$SHELL_WORDS_AWK")
EOF
      bash_segment "$piped" "${words[@]}" || return 1
      [ "$NAMED" -gt 0 ] || judge . "$EFF_CWD" || return 1
      ;;
    *) return 1 ;;
  esac
  [ "$NAMED" -gt 0 ]
}

# Every denial passes through here: a search whose targets all lie outside the
# index goes to grep, where it belongs.
deny_unless_outside() {
  targets_outside_index && exit 0
  emit_deny "$1"
}

# Convert a would-be denial into a request. Called INSTEAD of emit_deny on the
# Bash path, never before rule evaluation -- checking the token first would make
# it fire on any command merely containing the string. A search outside the
# index needs no one's approval, so that is settled first.
deny_or_ask() {
  targets_outside_index && exit 0
  if printf '%s' "$CMD" | grep -q 'cortex:grep-ok'; then emit_ask "$ASK_MSG"; fi
  emit_deny "$1"
}

case "$TOOL" in
  Grep)
    GLOB="$(printf '%s' "$PAYLOAD" | jq -r '.tool_input.glob // empty' 2>/dev/null)"
    GTYPE="$(printf '%s' "$PAYLOAD" | jq -r '.tool_input.type // empty' 2>/dev/null)"
    GPATH="$(printf '%s' "$PAYLOAD" | jq -r '.tool_input.path // empty' 2>/dev/null)"
    scoped_noncode=0
    scoped_code=0
    if [ -n "$GTYPE" ]; then
      if printf '%s' "$GTYPE" | grep -Eiq "$CODE_TYPE_RE"; then scoped_code=1; else scoped_noncode=1; fi
    fi
    if [ -n "$GLOB" ]; then
      printf '%s' "$GLOB" | grep -Eiq "$NONCODE_RE" && scoped_noncode=1
      printf '%s' "$GLOB" | grep -Eiq "$CODE_RE" && scoped_code=1
    fi
    if [ -n "$GPATH" ] && printf '%s' "$GPATH" | grep -Eiq "$NONCODE_RE"; then scoped_noncode=1; fi
    # Allow only when clearly scoped to non-code; unscoped or code → redirect.
    if [ "$scoped_noncode" = "1" ] && [ "$scoped_code" = "0" ]; then exit 0; fi
    deny_unless_outside "$GREP_MSG"
    ;;
  Glob)
    GP="$(printf '%s' "$PAYLOAD" | jq -r '.tool_input.pattern // empty' 2>/dev/null)"
    GLOB_PATH="$(printf '%s' "$PAYLOAD" | jq -r '.tool_input.path // empty' 2>/dev/null)"
    # Redirect only code-targeted globs; arbitrary/non-code file discovery has
    # no graph equivalent, so allow it.
    if printf '%s' "$GP" | grep -Eiq "$CODE_RE"; then deny_unless_outside "$GLOB_MSG"; fi
    exit 0
    ;;
  Bash)
    CMD="$(printf '%s' "$PAYLOAD" | jq -r '.tool_input.command // empty' 2>/dev/null)"
    [ -n "$CMD" ] || exit 0
    # Does the command run a search tool against FILES (vs. merely filtering a
    # pipe)? First delete pipe-fed search invocations (`… | grep …`): a grep
    # reading stdin is filtering output, not searching the tree, so it is not in
    # scope. Then look for any remaining search token at a command position —
    # start, or after whitespace/;/&/(// — which catches `grep`, `rg`,
    # `git grep`, `xargs grep`, `command grep`, `/usr/bin/grep`, env-prefixed
    # greps, and `find … -exec grep`. (Heuristic, not a shell parser: a code
    # extension inside the search PATTERN can still over-trigger a deny — use the
    # cortex:grep-ok escape for those.)
    # NB: BSD/macOS sed has no \b — bound the tool with whitespace/end instead.
    # First strip quoted string literals so a search word inside an argument
    # (e.g. `git commit -m "…grep…"`, `echo "rg …"`) is not mistaken for a
    # command-position search invocation; a real code grep has the tool word
    # UNQUOTED at a command position, so it survives the strip. (Scope detection
    # below still runs against the original $CMD, so a quoted non-code glob like
    # `--glob '*.md'` is preserved.) Then delete pipe-fed search invocations.
    STRIPPED="$(printf '%s' "$CMD" \
      | sed -E "s/'[^']*'//g; s/\"[^\"]*\"//g" \
      | sed -E 's/\|[[:space:]]*(grep|egrep|fgrep|rg|ag|ack)([[:space:]]|$)/ /g')"
    printf '%s' "$STRIPPED" \
      | grep -Eq '(^|[[:space:];&(/])(grep|egrep|fgrep|rg|ag|ack)([[:space:]]|$)' \
      || exit 0
    # Allow when clearly scoped to non-code and not to code.
    targets_code=0
    targets_noncode=0
    printf '%s' "$CMD" | grep -Eiq "$CODE_RE" && targets_code=1
    printf '%s' "$CMD" | grep -Eiq "$NONCODE_RE" && targets_noncode=1
    if [ "$targets_noncode" = "1" ] && [ "$targets_code" = "0" ]; then exit 0; fi
    deny_or_ask "$GREP_MSG"
    ;;
esac
exit 0
