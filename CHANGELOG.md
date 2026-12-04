# Changelog

All notable changes to Cortex are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/), and Cortex aims for
[Semantic Versioning](https://semver.org/).

> **Note — 2026-06-23: repository cleanup & version renumber.** The project
> history was cleaned up and the release line renumbered to a tidy, monotonic
> range that better fits the release cadence going forward — the former `0.3.x`
> series is now `0.8.x` and `0.4.0` is now `0.9.0` (the release current at the
> time of the renumber; the top entry below is always the current release).
> CHANGELOG, version metadata, tags/releases, and commit history were all
> brought onto the new scheme.
>
> **`cortex-indexer` is a separate project with its own versioning and is
> deliberately untouched by this.** Its pinned `CORTEX_INDEXER_VERSION`
> (`v0.3.0`) refers to the standalone
> [`ruevu/cortex-indexer`](https://github.com/ruevu/cortex-indexer) release and
> stays as-is — it is not part of this repository's version line.

## [2.4.16] — 2026-12-04

### Fixed

- **A test run no longer fills the system temp dir.** Tests made their
  fixtures in the temp dir and most never removed them, so a full run left
  about 230 directories behind. Each run now gets its own temp root, deleted
  when the run ends. Each test file gets its own directory under it, deleted
  when the file finishes. No test changed. Fixtures made under an explicit
  `/tmp` are outside it, and still clean up after themselves.

## [2.4.15] — 2026-12-04

### Fixed

- **Code Cortex never indexed is greppable again.** The grep gate
  (`hooks/prefer-cortex.sh`) only asked whether the searched repo was indexed,
  so inside an indexed checkout a grep over `node_modules`, a build output or a
  vendored tree was denied, and the denial sent the agent to `search_code`,
  whose ripgrep walk honors `.gitignore` and could not see those paths either.
  The only remaining route was `cortex:grep-ok`, which interrupts the user. The
  gate now resolves every place a search can reach and lets it through when
  all of them lie outside what `search_code` can answer for: in no repo, in an
  unindexed checkout, gitignored, hidden (ripgrep skips dot-paths), or holding
  no file in the graph. A search over indexed code is denied as before,
  including one that names an unindexed path beside it.
  - **What the gate cannot read, it gates — where indexed code is.** An
    unquoted variable or `$( )` anywhere in a search (it may split into extra
    paths), a program run from an expansion (`RG=rg; $RG x src`), a launcher
    that moves the search (`git -C`, `env -C`, `sudo -i`), git pathspec magic
    (`:/`), a placeholder that climbs (`{}/../src`), an `xargs` whose stdin is
    not a judged lister (a redirect, `head FILE`, a find whose `-exec` or
    `-fprintf` prints, a `grep -o` that rewrites the names), a find whose roots
    `xargs` supplies, a `cd` that may not have run (after `&&`/`||`, inside a
    pipe, an `if` or a loop) or one scoped to a `( )` subshell that has ended,
    a grep whose arguments all come from an expansion (`grep "${args[@]}"`), a
    script a shell runs that the gate cannot read (`… | bash`, one the same
    command writes), a quote that never closes, an empty graph, or a WAL it
    could not read all resolve toward the denial when the cwd, or the cwd the
    search ran from, is in an indexed checkout. In an unindexed checkout or
    outside any repo such a search passes, as it always did. A directory that
    holds an indexed checkout, or a symlink into indexed code (a workspace
    package under `node_modules`), within three levels is denied wherever the
    search runs — found in batches, so a `node_modules/.bin` of thousands of
    links cannot hide one — and, where no `realpath` exists, a file symlink is
    followed by hand.
  - **A path that climbs is judged where it lands.** A glob or brace group
    that climbs (`node_modules/*/../../src`, `node_modules/{pkg,..}`, and
    `node_modules/.*/src`, since `.*` matches `..`) is judged at the highest
    directory it can reach — in Bash and in the Glob tool alike.
  - **A search is judged by what it walks.** `rg x < /dev/null` and
    `grep -r x < file` walk the cwd, not the file on their stdin; only a
    non-recursive grep, or rg reading a regular file, searches stdin. A
    find `-exec` ends at `;` or at a `+` right after `{}`, as find ends it.
  - Bash commands are read as shell words: the pattern never counts as a path
    (`grep -rn node_modules` searches the cwd) — until a `-e`, `-f` or
    `--regexp` anywhere says the first operand was a path after all
    (`grep -rn src node_modules -e x`). Options that take an argument are
    skipped with it, a quoted `<` or `>` is not a redirection, a glob operand
    is judged by its literal directory, a brace operand by each word it
    expands to, and a find `-exec`'s search by its own operands. A `case`
    pattern is neither a command nor the end of a subshell. A tool name
    written with escapes or empty quotes (`gr\ep`, `g''rep`) is still a tool
    name. A quoted argument is data — a sed address, a PR body, a Python
    one-liner — never a command line, unless a launcher runs it.
  - **Nested commands are read, not gated on sight.** A `$( )` (also inside
    double quotes, where 2.4.14 never looked), a `<( )`, a here-doc piped into
    a shell, a `sh -c` script, `env -S`, `watch`, an `eval`, a `trap` action,
    `flock`/`su`/`runuser`/`script -c`, a `parallel` template and a script
    file a shell or `source` runs (up to 16 KB) are each parsed as commands,
    so `n=$(ps aux | grep node | wc -l)` passes and `echo "$(grep -rn x src)"`
    is denied. An `eval` or a sourced file runs in this shell, so a `cd` inside
    it carries over. A function body is read where it is defined; once one
    holding a search has been read, a later `cd` gates, since a call from
    there searches elsewhere. A here-doc written to a file, to git or gh, to
    another language's interpreter, or piped into anything but a shell
    (`cat <<EOF | gh pr create --body-file -`) is data — though an unquoted
    delimiter still runs its substitutions, and those are read. A here-doc
    inside `$( )` (the `git commit -m "$(cat <<'EOF' …)"` idiom) and an
    escaped quote inside `$'…'` no longer throw the reader off the rest of the
    command. A search over ssh, docker, podman or kubectl is gated — a
    container may mount this tree.
  - The graph is read with `mode=ro`, which sees a WAL that the MCP server
    holds open. Where macOS's `/usr/bin/sqlite3` refuses `mode=ro`, which it
    does when no `-shm` exists, the read falls back to `immutable=1` only if
    the WAL is empty. Paths match without case, so `src/A.TS` on a
    case-insensitive volume finds `src/a.ts`. Without `sqlite3`, only the
    `.gitignore` and hidden-path tests apply.
  - The denial text and the SessionStart ladder now say that unindexed code is
    greppable when named as the search's path argument.
- **Non-code scope is read from what a search names**, not from anywhere in
  the command. A redirect target (`grep -rn x src > /tmp/x.txt`) or an unrelated
  file (`cat README.md && grep -rn x src`) no longer waves a code grep through.
  Each operand is weighed alone (`grep -rn x src README.md` still judges
  `src`), and only as a file (`package.json/../src` is judged). An excluding
  glob (`-g '!*.md'`) limits nothing; a file type counts as non-code only when
  it is a known non-code type (`-t md`), never an unknown one (`-t sh`, the
  Grep tool's `type: "sh"`); a glob or type limits a directory's walk, never a
  file named outright (`rg -g '*.md' x src/a.ts` searches `a.ts`); a feeding
  `find`'s `-name` tests count only when every `-o` alternative holds one that
  is not negated and comes before the alternative's first action; and `head`,
  `tail`, `sort` or `uniq` between a lister and `xargs` pass its names on only
  when they cut whole lines (`head -c` does not). Include globs are a union,
  so one that is not positively non-code (`*`, `src/**`) makes the search
  code; a brace group counts by every word it stands for (`*.{ts,tsx}` is
  code, `*.{md,json}` is not — in the Glob tool too); a non-code extension
  followed by a wildcard (`*.conf*`, which matches `vite.config.ts`) is not
  non-code; and once a command defines types (`--type-add`, `--type-clear`,
  `RIPGREP_CONFIG_PATH=`), every `-t` counts as code. A search that lists
  names (`rg -l`, `rg --files`) and `ls` are listers too: a non-code-scoped
  one (`rg --files -g '*.md'`, `ls *.md`) feeds `xargs grep` as a find does.
- **A grep that filters piped input is never a search** (T-1kpz):
  `ps -ax | grep -- '--plugin-dir' | grep -v grep` is allowed; a recursive
  grep fed by a pipe still searches its cwd and is judged.

## [2.4.14] — 2026-11-24

> **Upgrading:** the build cache keys on the indexer version, so the first
> index after upgrading is a full one.

### Changed

- **The indexer is pinned to
  [cortex-indexer 0.3.7](https://github.com/ruevu/cortex-indexer/releases/tag/v0.3.7)
  (was 0.3.6).**
  - **A call to a name imported from a package no longer lands on a project
    function.** `render()` imported from `@testing-library/react` used to bind
    to the repo's own `render` by name. In JS/TS, a name-only guess is now
    refused when every import of the name comes from the runtime (`node:`,
    `bun:`, a Node built-in) or from a dependency some `package.json` takes
    from outside the tree. Anything else, aliases included, keeps its edge.
    Across seven measured repos, 7,624 such guesses go; on this repo, 61.
  - **`.mjs`, `.cjs`, `.mts` and `.cts` files are indexed.** They were
    dropped before, so this repo's `scripts/*.mjs` (`fetch-indexer`,
    `check-release-consistency` and others) were missing from the graph.
  - **Cortex's own state is never indexed:** `.cortex/`, `cortex.json` at the
    repo root or beside `.cortex/`, `.superpowers/` and `.playwright-mcp/`. A
    repo whose `.gitignore` didn't list `.cortex/` had `staleness.json` in its
    graph. A `cortex.json` elsewhere, such as `evals/baselines/cortex.json`,
    stays.
- **The eval baselines are recaptured on 0.3.7**, at the same target commits
  as the 0.3.6 capture. Call edges and `guess_share`, before → after:
  - `cortex`: 3,437 → 3,400, 18.6% → 17.6%;
  - `open-pencil`: 66,863 → 60,969, 39.4% → 34.6%;
  - `trpc`: 6,887 → 6,682, 33.1% → 31.1%;
  - `nuxt-ui`: 2,695 → 2,584, 23.4% → 19.2%;
  - `vueuse`: 1,757 → 1,711, 22.3% → 20.5%;
  - `elk`: 967 → 965; `nuxthub-starter` gains one `.mjs` module.

  On `cortex`, `call_attribution_rate` dips (59.21 → 59.09). It is the share
  of call edges made inside a function or method, and the refused guesses were
  mostly made inside functions. CONFIGURES and a few other relations vary
  between runs of the same binary on the same tree: open-pencil's CONFIGURES
  read 597 and 583 in two 0.3.7 runs.

## [2.4.13] — 2026-11-19

### Fixed

- **Hooks now run the Cortex they were configured with, and never the open
  repo's own `bin/cortex`.** `check-index.sh` and `post-commit-refresh.sh`
  ignored an exported `CORTEX_BIN` and fell back to `./bin/cortex` in the
  repo. Mesh exports its bundled sidecar CLI as `CORTEX_BIN`, and the sidecar
  plugin ships no `bin/cortex`. So inside a Cortex checkout, a Mesh session ran
  that checkout's code against the graph; anywhere else it ran no CLI at all.
  All four CLI-calling hooks now share one resolver
  (`hooks/lib/resolve-cortex-bin.sh`): `$CORTEX_BIN` → plugin `bin/cortex` →
  `PATH`. A set-but-missing `CORTEX_BIN` fails instead of quietly falling
  through to another copy. `brief-edit.sh` and `prefer-cortex.sh` gain the
  plugin-root step, so a plugin install no longer needs `cortex` on `PATH` for
  the edit-time briefing or the search gate's background index.
- **A broken or missing CLI is loud.** The SessionStart freshness check used to
  read a crash (for example a plugin copy missing its `better-sqlite3` binding)
  as empty output. Empty output matched no refresh case, so the banner said a
  clean "indexed" over a graph that nothing would ever refresh. It now prints
  `⚠ cortex CLI broken: <first error line>` (or `unavailable`), reports
  `Index state: indexed (unverified — …)`, and stops calling the CLI. On a
  checkout with no store yet, a failed background index now shows up as
  `⚠ cortex background index failed: …`, taken from `.cortex/auto-index.log`.
  `post-commit-refresh.sh` tells the agent when a refresh is skipped or fails
  instead of discarding the error. It stays quiet when it only lost the index
  lock to an index that was already running.
- **Plugin copies build their `better-sqlite3` binding again.** npm 12 blocks
  dependency install scripts unless `package.json` approves them, and still
  exits 0. So a git install of the plugin under npm 12 got no native binding,
  and every CLI command a hook ran died on "Could not locate the bindings file".
  `bin/cortex-mcp.sh`'s one-time rebuild was blocked the same way, while
  reporting success. `package.json` now declares `allowScripts` for
  `better-sqlite3` and `esbuild`.
- **`bin/cortex` repairs a missing binding itself.** The CLI launcher now does
  the one-time rebuild the MCP launcher already did, for the directory-
  marketplace cache copies that arrive without `build/`. It checks for the
  binding file without starting Node, so hooks pay nothing once it is built. It
  writes only to stderr, takes a lock so concurrent hooks don't run two npm
  processes on one tree, and judges success by the binding file rather than
  npm's exit code.
- **An index built before the first commit is no longer `unknown`.** It records
  a null `indexed_commit`, which the freshness classifier read as "indexed
  before freshness tracking". SessionStart then rebuilt it every session, and
  the first real commits never showed up as stale. It now compares like any
  other baseline: `fresh` until HEAD or the tree moves, then `stale:*`.

### Changed

- **The post-commit refresh only touches a checkout that already has a graph,
  and runs from its root.** It used to run `cortex index` in the current
  directory after every commit in any repo. In a repo that was never indexed,
  that was a full first index that skipped the denylist, `CORTEX_AUTO_INDEX=0`
  and the 60-minute sentinel. First indexes are left to the SessionStart and
  search-gate auto-index paths, which apply all three.

## [2.4.12] — 2026-11-18

> **Upgrading:** the build cache keys on the indexer version, so the first
> index after upgrading is a full one, and TypeScript graphs change a lot.

### Changed

- **The indexer is pinned to
  [cortex-indexer 0.3.6](https://github.com/ruevu/cortex-indexer/releases/tag/v0.3.6)
  (was 0.3.2).**
  - **Imports resolve the way TypeScript resolves them:**
    - tsconfig/jsconfig `paths` and `baseUrl`, through `extends`;
    - barrels (`index.ts`);
    - dotted file names (`tag.mapper.ts`);
    - every name of a multi-name import.

    On a large private TS monorepo, the share of call edges resolved through
    an import went from under 0.1% to 46%.
  - **Member calls stop binding builtins to repo code by name.**
    - `items.map()` no longer lands on a repo function named `map`.
    - `counts.get()` on a Map no longer lands on the one repo class with a
      `get` method. On this repo, 157 calls pointed at
      `TodosRepository.get`.
  - **Every file gets its own File node** (0.3.3). A File node's qualified
    name keeps its extension, so `Component.tsx` and `Component.css` are two
    nodes, and `lib.ts` beside `lib/index.ts` no longer folds into one.
  - **A module keeps its name when something else shares it** (0.3.5).
    - `Button.tsx` keeps its module over `Button.css` beside it.
    - `store.ts` keeps its module over the folder `store/`.
    - A module keeps its name over a variable of the same name in another
      file.

    Imports of the module land on it. Indexers 0.3.3 and 0.3.4 picked by file
    path and got these wrong: on mesh, 78 code files had no module node.
  - **A function keeps its name over the doc heading beside it** (0.3.6).
    When `useThing/index.md` opens with `# useThing` beside the `index.ts`
    that exports `useThing`, the two share a qualified name. Earlier indexers
    could give it to the heading, so calls to the function landed on the
    docs. On vueuse, which documents every composable this way, 956 of 1,757
    call edges did under 0.3.5.
  - **Name guesses** in the graph-quality verdict, before → after:
    - this repo: 33.3% → 18.6%;
    - mesh: 30.0% → 18.8%;
    - a private TS monorepo: 54.0% (`poor`) → 19.7% (`ok`).
- **The eval baselines are recaptured for the new indexer:** `cortex`, plus
  the public targets `elk`, `nuxt-ui`, `nuxthub-starter`, `open-pencil`,
  `trpc` and `vueuse`.
  - On `cortex`, `guess_share` goes from 33.3% to 18.6% and
    `suspect_hub_share` from 9.9% to 0.
  - On `cortex`, `call_attribution_rate` drops (62.17 → 59.21; CALLS 4,272 →
    3,437). That metric is the share of call edges made inside a function or
    method. The edges removed were wrong guesses, mostly made inside
    functions, so the share falls although no remaining call loses its
    caller.
  - The public baselines record `guess_share` and `suspect_hub_share` for the
    first time. Five of the six targets have also moved upstream since their
    last capture, so their other counts compare different trees.

### Fixed

- **A Mac older than macOS 14 is told why the indexer won't run.** Both
  prebuilt macOS binaries need macOS 14.0 or later.
  - On an older Mac, the installer skips the download and says so.
  - A binary that can't start there is reported as needing macOS 14, not as
    corrupt. Reinstalling would only fetch the same binary.

### Added

- **Intel Macs get a prebuilt indexer again** (`darwin-x64`), on macOS 14 or
  later.

## [2.4.11] — 2026-11-13

### Added

- **Graph quality: how much of the call graph is a guess.** Every index now:
  - labels each call edge `resolved`, `likely`, `name guess` or `unscored`,
    from the confidence the indexer already stores;
  - finds *suspect hubs*, repo functions that built-in methods such as
    `Array.map` bind to by name;
  - judges the graph `ok`, `degraded` or `poor`, and writes the verdict to
    `.cortex/quality.json`.

  It is silent when `ok`. Otherwise `cortex index` and `index_repository` show
  a short `⚠ graph quality` block. Its advice is to treat callers and callees as
  hints and confirm them with `search_code`, not to reindex, because the same
  tree yields the same graph. `CORTEX_QUALITY=0` turns it off. See
  [graph-quality.md](docs/architecture/graph-quality.md).
- **`cortex quality [--json|--headline]`** prints the last index's report: the
  label counts, the shares against their thresholds, the suspect hubs and the
  reasons. `--headline` prints one line or nothing, and SessionStart now shows
  that line when the graph is `degraded` or `poor`.
- **`GET /api/quality?project=<name>`** serves the report as `{ version,
  report }`, where `report` is nullable. It is served under the index-baseline
  ETag, so a client revalidating with `If-None-Match` gets a `304` until the
  next index. Schema: [`quality.schema.json`](docs/api/quality.schema.json).
  The contract version stays 1.
- **Four eval metrics and a release gate.** `guess_share`,
  `suspect_hub_share`, `unscored_share` and `quality_level` join the universal
  pack. `npm run eval:gate` runs the new `self` suite under the new `--strict`
  flag. The suite is cortex at a pinned SHA, plus any private targets listed in
  `~/.cortex/<repoId>/evals/targets.private.json`. Every checkout of the
  repository shares that file, and none can commit it. `--strict` exits
  non-zero on a regression, on a baseline metric the run could not measure,
  compare or find, and on a target that failed or judged nothing. Its verdict
  line names the targets it gated.

### Changed

- **Eval scratch lives under `evals/.cache/`.** That covers target clones,
  their graphs, and the run reports (`evals/.cache/reports/`).
  cortex-indexer skips directories named `.cache` at any depth, but a linked
  worktree's index does not read the root `.gitignore`. A worktree that ran
  the eval therefore indexed the clones in `evals/cache/` into its own graph,
  and its answers and quality verdict described them. Delete any old
  `evals/cache/` and `evals/reports/`.

### Fixed

- **The eval harness grades the indexer it is given.** A cached graph was
  reused whenever it was newer than the target's HEAD, so a run with a new
  indexer binary scored the previous binary's graph. The cache now records
  which binary built it (realpath, size and mtime, honouring
  `CORTEX_INDEXER_PATH`) and rebuilds when that changes. Each rebuild starts
  from an empty graph, because cortex-indexer is incremental and would
  otherwise leave an unchanged tree's old graph in place.
- **`index_repository` signals `index: completed` last.** Over MCP the signal
  fired at the graph's publish, before the staleness sweep, the quality report,
  the freshness baseline and the registry entry. A client refreshing on it
  (Mesh does) read the previous report and freshness verdict, and after a first
  index found no project at all. Now it fires once all of those exist.

## [2.4.10] — 2026-11-13

### Fixed

- **`trace_path`, `context_pack` and `cortex code where|calls` trace the
  symbol they resolved.** Having resolved the input to one node, they looked
  its bare name up again with `LIMIT 1` and no ordering. In a repo with several
  same-named definitions — a monorepo with a `useApp` per app — they answered
  for whichever one SQLite returned first: another app's caller, callees the
  symbol never calls, all reported under the name that was asked about. They
  now walk from the resolved node's id, and `get_code_snippet` and
  `context_pack` read that node by id rather than re-matching its qualified
  name with `LIKE`.
- **The `path::Name` IDs the tools print resolve back.** `search_graph`,
  `trace_path` and `context_pack` show a JS/TS symbol as
  `path/to/file.ts::Name`, but `trace_path` could not resolve that form and
  answered "No results" for every ID copied from a result — so a symbol seemed
  to have two IDs, only one of which had calls. The shared resolver now reads
  it exactly, for any source extension, so `trace_path`, `context_pack`,
  `get_code_snippet` and `cortex code show|where|calls` all accept it. A
  shortened path (`use-app.ts::useApp`) lists one candidate per matching file
  — its least-nested definition, or every one nested equally deep.
- **An ambiguous name lists its candidates — up to 25, with the true count.**
  The list stopped at five with no sign that more existed, which in a monorepo
  often left out the definition wanted. It now shows up to 25, says
  `showing 25 of N` past that, and prints each candidate the way
  `search_graph` does (`path::Name` for JS/TS), a form the tools now accept
  back.
- **The resolver closes the database handle it opens.** Every resolution left
  a SQLite connection open for the life of the MCP server.

### Changed

- **An exact name beats names that merely contain it.** A bare name matched
  `name = ? OR name LIKE '%name%'` in one query, so `useInject` was ambiguous
  with `useInjectAll`, and `route` with the `router` module. Exact matches now
  come first; substring matching applies only when nothing has that exact
  name, and only to an input with no `/` or `.`. Decision, PR and todo nodes
  are no longer candidates.
- **Path and qualified-name suffixes match from a boundary.** They were
  `LIKE '%…'` matches, so `Card.vue` matched `apps/IdCard.vue` and `a.render`
  matched `…data.render` — a silent wrong answer whenever that was the only
  match. A trailing part of a path must now start after a `/`, and of a
  qualified name after a `.` or a C++ `::`. Names compare case-sensitively; a
  path ignores case only when no file has that exact path, and a leading `/`
  or `./` on it is ignored.
- **`.cortexignore` is documented.** Every indexer release Cortex has pinned
  skips paths matched by a `.cortexignore` at the repo root (gitignore syntax,
  on top of `.gitignore`), but nothing said so. The README and the `index_repository`
  reference now do, with the case for it: committed vendor or minified bundles
  otherwise become thousands of nodes whose calls bind to unrelated functions
  by name.
## [2.4.9] — 2026-11-13

### Fixed

- **Releases get their sidecar tarball again.** The `sidecar-tarball`
  workflow ran on `macos-14`, an image GitHub has retired: it refused the
  v2.4.8 job ("The configuration 'macos-14-arm64-us-default' is not
  supported") before any step ran, so that release shipped without the
  tarball Mesh embeds. It now runs on `macos-15`, also arm64. The v2.4.8
  tarball was built from this branch with a manual run against the v2.4.8 tag.

## [2.4.8] — 2026-11-12

### Fixed

- **`decision` and `pr` enforce each action's required fields.** Both tools
  advertise one schema in which every field but `action` is optional, and
  until now nothing else checked a call against its action's own params, so
  `create` without `description`, `get` without `id` or `merge` without
  `pr_number` ran with missing values. Each call is now checked against its
  action's schema first and refused as `malformed_input` naming the field
  (`decision action 'create': description: Required`). Well-formed calls are
  forwarded unchanged.
- **`decision({action:"propose"})` keeps a `description`.** It was silently
  dropped, leaving the proposal's description empty, even though the docs said
  propose takes "params as `create`". Propose now stores `description` as
  given, falling back to `resolution`, and needs at least one of the two.
  `problem` is optional. `supersede` takes `description` the same way, and
  accepts a null `problem`/`resolution` as the tool schema always advertised.
  A whitespace-only `description` counts as absent.
- **`cortex decision propose` matches the MCP contract.** It takes
  `--description`, and needs it or `--resolution` instead of always requiring
  `--problem` and `--resolution`. It also records the branch and commit it was
  proposed from, as every other mutating CLI command already did.
- **`todo` docs describe the real tool.** They documented params the tool does
  not have (`title`, `status`, `references`, `limit`/`offset`, `todo_id`,
  `note`) and called `link`'s required `relation` optional. Every action's
  params are now listed from its schema.

### Changed

- **One required-field check across `decision`, `pr`, `todo` and `show`.**
  `todo` and `show` already refused missing fields, but through their own
  throw-and-match path with different wording (`todo(get) requires 'id'`).
  They now use the same per-action schema check, so every tool refuses with
  `<tool> action '<action>': <field>: Required`.
- **Now enforced:** `pr({action:"open"})` requires `author` and
  `pr({action:"touch"})` requires `pr_number`, `frame_id`, `node_name` and
  `change`, as documented. Calls that omitted them used to succeed with
  missing values.

## [2.4.6] — 2026-11-04

### Fixed

- **`cortex index status` says an indexed repo is indexed.** It asked the
  indexer by project name with no store pinned, which only looked in the
  legacy shared cache — and `cortex index` clears that cache once it has
  written the repo's own `.cortex/db`. So in any repo indexed the current way
  it answered "project not found or not indexed", while `code find` and
  `index list` saw the index in the same directory. It now reads the store
  every other command reads (`.cortex/db`, else the legacy `.cortex/graph.db`
  or shared cache), through the same check the MCP `index_status` tool now
  makes, so the two cannot disagree.

### Changed

- **`index status` / `index_status` report counts and identity.** Both print
  `Indexed: <name> at <root> (<n> nodes, <m> edges, last: <ts>)`, so the
  CLI's answer is a line rather than the indexer's JSON, and the MCP tool's
  gains the counts. When the store carries another checkout's identity —
  copied in, or left behind by a checkout that has moved — a `Warning:` line
  now says so; previously both reported it as this checkout's index.
  `index_status` also resolves the legacy stores and answers for the
  enclosing checkout when given a subdirectory.
- **`cortex index status` exit codes.** Not indexed (or an empty store) exits
  3 with `cortex index .` as the next step; outside a git repository it is a
  usage error (exit 2) rather than a query about a project with no name.

## [2.4.5] — 2026-10-18

### Added

- **`engine.setPresenceLabeler(fn)` — an embedder can name presence sessions.**
  `fn(sessionId) → string | null` is read at draw time for each cursor's name
  pill, so a name that changes after a session's last beacon (a rename, an
  identity that resolves late) shows on the next frame. `null` keeps
  `@{workspace}`. Mesh uses it to name a session by the thread that spawned it.

### Fixed

- **Presence's Bash parsing, after review of 2.4.4.**
  - **Heredoc bodies** are stripped before parsing. A script written with
    `cat > x.sh <<EOF` no longer reports the commands inside it as reads or
    edits.
  - **In-place edits** are recognised however the flag is spelled (`-Ei`,
    `-ni`, `-i.bak`, a trailing `-i`) and for `gawk -i inplace`.
  - **A relative `cd`** also resolves against the cwd the hook receives, which
    may already be where the `cd` left the shell.
  - **The beacon's checkout** comes from the session's cwd, so an operand in
    another repo can no longer claim it and drop the session's own files.
  - **Fd redirects** (`2>&1`, `>&2`, `&>`) no longer cut a command short.
  - **Refs** are de-duplicated and capped at 50 as they are collected.
  - **Lighter hook:** one `jq` call for the envelope, and a word-boundary
    pre-filter, so `based` or `concat` no longer pass it.
  - **MCP refs** containing a newline are no longer split into several refs.

## [2.4.4] — 2026-10-18

### Added

- **Presence sees files read through the shell.** An agent that reads with
  `cat`, `sed` or `awk` instead of `Read` was invisible on the canvas: the
  `show-presence` hook was never even matched on `Bash`. It now is, and every
  existing file operand of a `cat`/`sed`/`awk` call beacons as `studied` —
  `sed -i` as `edited`, posted as a separate beacon when a command does both.
  The command is tokenized with shell quoting (`xargs`), follows `cd`, finds
  the reader past `&&` / `;` / pipes, and skips options and `>` redirect
  targets; files outside the first file's repo are dropped. Anything it cannot
  parse, and every other command, is a silent `exit 0` as before.

## [2.4.3] — 2026-10-07

### Added

- **`CORTEX_PROG_NAME` — the CLI names the command you actually typed.** Every
  usage line, example and hint the CLI prints is written as `cortex …`, which is
  wrong for a launcher that embeds it under another name: Mesh ships this CLI as
  `mesh ctx`, where `cortex` is not a command at all, so `mesh ctx code nope`
  answered `Run: cortex code --help`. A launcher now exports
  `CORTEX_PROG_NAME="mesh ctx"`, and the help, tour, help topics, error
  messages and hints, and empty-listing notes say `mesh ctx code --help`
  instead. Only command-shaped text is rewritten — `cortex` followed by a
  subcommand, a flag or a `<placeholder>` — so prose naming the product
  ("cortex indexes your codebase", `cortex 2.4.3`) reads the same, and command
  *output* (source, search hits) is never touched. Under a program name, the
  top-level help also drops `cortex install`, which links a `cortex` onto PATH
  and means nothing to a launcher that is already there. Unset, output is
  byte-for-byte what it was.

## [2.4.2] — 2026-09-21

### Fixed

- **`search_code` truncated its results before ranking them, and said nothing.**
  It kept the first 50 lines ripgrep emitted and stopped. ripgrep's parallel
  walker emits in nondeterministic order, so those 50 were an arbitrary sample
  that differed between identical runs — and the output carried no indication
  that anything had been dropped, so a partial answer read as a complete one.
  Measured on a consuming repo: `parseClaudeLine`, 150 matches across 32 files,
  and the file that DEFINES it sat at emission index 68, 82, 90, 137 and 137
  across five identical runs — never once inside the window. Agents concluded
  the symbol was absent from its own definition site, and reached for raw
  `grep`, which is the one thing the tool exists to make unnecessary.

  Three changes, together:

  - **Ranking now runs over every match, before the window is taken.** Whole
    files are ordered `definition → source → test → docs → fixture`, then by
    path, then by line, and a file's hits stay together. "Definition" is a graph
    fact — a symbol of that exact name declared in that file — so a search for a
    symbol now leads with the file that declares it.
  - **A per-file cap of 5** in the MCP window, with `… +N more in this file`. One
    test file held 52 of those 150 matches; at any budget, a single chatty file
    otherwise crowds out every other file that matched.
  - **A truncation footer** — `⚠ showing 50 of 150 matches` — so a partial result
    can never again be mistaken for an exhaustive one.

  The previous ranker (`rankSearchHits`, kind-weight × path) is gone. It scored
  a hit by its enclosing symbol's `KIND_WEIGHT`, which reads as "is this code" —
  but a vitest `it()` callback is a `function` node, so every match in a test
  file tied with the line defining the symbol and an alphabetical tiebreak
  decided which survived. Tests and docs are not low-value because of what kind
  of node encloses them. The CLI (`cortex code search`) keeps its 500-hit window
  and gains the same ordering, no per-file cap (it paginates), and a footer that
  reports the true match count rather than the size of its own window.

- **A `search_code` pattern beginning with a dash returned "No results".**
  Neither argv builder terminated its options, so `search_code("--max-count")`
  handed the pattern to ripgrep as a flag; it exited 2 with a usage error, which
  the exec classifier — seeing no output and no regex parse error — reported as
  `empty`. A false negative shaped exactly like a genuine "no matches", which is
  the one failure mode a caller cannot tell from an answer. Both builders now
  pass `--` immediately before the pattern.

## [2.4.1] — 2026-09-17

### Fixed

- **Viewer id pills show the canonical short id, not the sequence number.** The
  drawer header pill, records list, ref pills, command-palette entries, floating
  decision/todo dot labels and frame marginalia all rendered `D-<seq>`/`T-<seq>`
  (`D-101`), a per-repo counter that appears nowhere else. Every other surface —
  MCP tools, CLI, decision prose, docs — uses the canonical short id (`D-vd9z`),
  so an id read off the viewer could not be pasted into
  `decision({action:"get"})`. `decisionDisplayId`/`todoDisplayId` now return the
  canonical id, in both `app/display.ts` and the canvas engine's copy. Spotlight
  refs still resolve in **either** form: the seq match moved out of the display
  helper into an explicit `spotlightHas`, so an existing
  `show({action:"focus", refs:["D-12"]})` keeps lighting its dot.
- The decision/todo drawer provenance line no longer repeats the id (`id D-vd9z ·
  proposed by …`) — it existed only because the pill above it wasn't showing the
  real one.
- **The viewer has never rendered in its own typeface.** The non-blocking font
  pattern shipped in 1.7.0 swapped the stylesheet from `media="print"` to `"all"`
  via an inline `onload` attribute — which the server's own `script-src 'self'`
  CSP blocks. The handler never ran, so the sheet stayed `print` and every load
  since 1.7.0 fell back to system fonts, announced by nothing but a console CSP
  error. The swap now happens in the bundle (`app/fonts.ts`
  `activateFontStylesheets`, called from `main.tsx`), promoting each link on its
  `load` event — or immediately, when the sheet already loaded before the
  deferred entry module ran. The CSP is untouched, first paint still cannot stall
  on an unreachable font host, and the `<noscript>` fallback is unchanged. The
  guard test had been asserting the inline handler was *present*; it now asserts
  no inline event handler exists anywhere in the document. (`T-aap4`, `D-7fqb`)

## [2.4.0] — 2026-09-11

### Added

- **Source drift — a second staleness axis.** Cortex measured index↔checkout and
  nothing else, so a perfectly fresh index over a worktree 170 commits behind
  `origin/main` reported stale answers as current state with every indicator
  green. A `⚠ cortex source drift` line now fires when the **checkout itself**
  is behind its base ref, on the eight freshness-aware read tools (as a
  `source_drift` field plus the line), the new `cortex source-drift` command,
  and the SessionStart hook.
- **Base ref resolves as `@{upstream}` → `origin/HEAD` → a *verified* probe** of
  `origin/main`/`origin/master`. The probe asks git whether the ref exists
  rather than assuming a default branch name: `origin/HEAD` is set only by
  `git clone` or an explicit `git remote set-head`, so a locally-created repo
  legitimately lacks it. (`@{upstream}` alone would have been silent on every
  Mesh worktree — those branches are never pushed.) An upstream that is merely
  this branch's **own published copy** is skipped: `git push -u` makes
  `feature/x` track `origin/feature/x`, which reports 0 behind however far
  `origin/main` has moved.
- **Two thresholds, OR'd:** ≥25 commits behind **or** a fork point ≥7 days old
  (`CORTEX_SOURCE_DRIFT_COMMITS` / `CORTEX_SOURCE_DRIFT_DAYS`). Either alone
  calibrates to one repo's commit rate. When the base ref is itself stale the
  line says how long ago it was fetched, since an unfetched ref makes the count
  a floor rather than a measurement — read from `FETCH_HEAD`'s mtime, which is
  genuinely when the remote was last consulted, rather than the base tip's
  commit age. Both axes additionally require being behind at all, so a quiet
  repo level with its base never warns. Gate off with `CORTEX_SOURCE_DRIFT=0`.
- **The hook emits it on unindexed checkouts too.** The signal is pure git and
  needs no graph, so it is the one staleness signal available to a checkout that
  has never been indexed — which is the likeliest dead tree of all.
- **`source_drift` on `/api/freshness`** — additive and optional, so existing
  consumers stay valid and no `CONTRACT_VERSION` bump is owed. Not folded into
  the ETag: that is the index baseline, and source drift can change after a
  `git fetch` that republishes nothing. Also stamped as an
  **`X-Cortex-Source-Drift`** header, mirroring `X-Cortex-Freshness`, so a
  consumer sending `If-None-Match` still observes drift across a bodiless 304.
- New [`docs/architecture/source-drift.md`](docs/architecture/source-drift.md),
  which names Cortex's three staleness axes (freshness, knowledge drift, source
  drift) explicitly for the first time.

### Notes

- **Silence is never a reassurance.** Every state git cannot determine is
  `unknown` and emits nothing; the signal never reports "current" off a failed
  git call. An absent line is *not* a clean bill of health.
- The `reconcile` verdict enum value `drift` is deliberately **not** renamed —
  it is a live wire contract. "Knowledge drift" is prose only.
- Day counts floor rather than round, so they can read one lower than
  `git log --format=%cr`; that direction makes the signal fire less readily.

## [2.3.3] — 2026-09-01

### Added

- **Transient `{type:'index'}` message on `/ws`** — `started` / `completed` /
  `failed`, carrying `repo_path`, `project`, `branch`, and best-effort `stats`
  (`nodes`, `edges`, `frames`, `elapsed_ms`; only `elapsed_ms` is guaranteed —
  a cache import knows no node/edge counts and a detached background index
  reports none at all). Emitted from the `index_repository` handler and from
  the child `kickBackgroundIndex` spawns, so a consumer learns an index
  finished instead of polling for it. Never persisted: no ULID, no `events.db`
  row, no backfill or catch-up participation, and it carries `repo_path`
  because index runs concern arbitrary checkouts while the socket binds one
  project. `connectLiveSync` gains an `onIndex` callback; older clients ignore
  the message through their existing `default:` branch.

## [2.3.2] — 2026-08-31

### Changed

- **Show-your-work ingest accepts a beacon from any registered checkout.** The
  three ingest routes — `POST /api/presence`, `/api/show-focus` and
  `/api/show-advance` — used to accept only when
  `canonicalRepoPath(repo_path) === presence.homeRoot`, where `homeRoot` was the
  server's own working directory. That encodes one home repo per viewer, which
  holds only when the server was started inside the repo being watched. A host
  running **one** server for many workspaces could therefore never have a beacon
  accepted, and had no way to find out: the ack is a deliberate
  `200 {accepted:false}` rather than an error, so every presence dot, spotlight
  and story step was dropped in silence.

  Acceptance is now registry membership. `resolveBeaconTarget`
  (`src/mcp-server/beacon-target.ts`) resolves the posted path on the **checkout
  axis** first — a linked worktree is a first-class registry row, so a worktree
  resolves to itself and its own graph, which is what its repo-relative refs
  were resolved against — then falls back to `canonicalRepoPath` for a
  subdirectory or a worktree with no row of its own. A path no registered
  checkout owns still resolves to null and is still dropped quietly, so a stray
  beacon from a repo Cortex has never indexed behaves exactly as before.

  Nothing about the wire moved: the three POST body schemas and the
  `{version, accepted}` ack are untouched, and `CONTRACT_VERSION` stays at `1`.
  Both senders already posted the checkout root, so no client changed either.

- **The event names the checkout it belongs to.** `presence.activity`,
  `show.focus` and `show.advance` envelopes now stamp `project_id` with the
  **resolved registry name** rather than the server's bound `indexerProject`,
  and their payloads carry the resolved checkout root as an optional
  `repo_path`. Without this an accepted beacon still could not be routed: two
  worktrees of one repo were indistinguishable downstream, and each would have
  painted on the other's canvas. The three envelope builders moved out of
  `src/index.ts` into pure functions in `src/events/show-events.ts`.

  `repo_path` is **optional** on all three payloads, so events already inside
  the 24 h retention window replay through the backfill without it.

### Fixed

- **The viewer drops a show-your-work event for a project it is not showing.**
  `CanvasHost`'s `onEvent` guarded each of the three kinds with
  `isLiveProject()`, which asks whether the *server* is bound to the project on
  screen. That was only ever a working proxy because the single-home-repo gate
  meant one repo's beacons could exist at all; with acceptance widened it would
  have dropped every newly-accepted event. It is replaced by one hoisted
  `belongsToProject(event, currentProject)`
  (`src/viewer/app/event-routing.ts`), which asks which project the *event* is
  for. The predicate stays permissive for an empty `project_id` (pre-upgrade
  backfill) and for a null `currentProject` (pre-boot, where presence is
  buffered rather than dropped). `isLiveProject` itself is unchanged and still
  filters `projection` deltas inside ws-client.

- **`show({action:"focus"/"advance"})`'s rejection text no longer claims a
  different repo owns the viewer.** It now reads *"Viewer rejected (this repo is
  not in the viewer's registry)"*, which is what a rejection means once the
  viewer is no longer owned by one repo.

### Added

- **`Registry.findByRootPath(root_path)`** — a point lookup on the `repos`
  table's UNIQUE `root_path` column, backing the beacon resolver's hot path.

- **Guidance for embedding hosts: pin the target with `CORTEX_PRESENCE_URL`.**
  `hooks/show-presence.sh` probes `CORTEX_VIEWER_PORT`, then `3333`, then
  `3334`. A beacon that fell through to an unrelated personally-run viewer used
  to be rejected there by that viewer's home-repo gate; now it would be
  accepted. A host that runs its own server should set `CORTEX_PRESENCE_URL`,
  which the hook uses as-is with no probing, so a beacon reaches that host's
  viewer or nowhere — server down means presence goes dark, never that it goes
  somewhere else. See `docs/architecture/show-your-work.md`.

## [2.3.1] — 2026-08-30

### Fixed

- **The store cache is keyed on repo identity, not the git tree alone.** A
  cached store is a whole SQLite file — it carries its writer's `ctx_projects`
  row, its `root_path`, and its project name baked into every `qualified_name`.
  The key was `sha256(indexerVersion, grammarPackHash, gitTreeHash)` with no
  repo identity in it, so any two checkouts sitting on the same tree shared one
  entry and a hit handed the second checkout the first's identity entire. Its
  canvas then queried by its own name, matched nothing and drew nothing; every
  search result came back annotated with the stranger's name; snippets resolved
  to paths that need not still exist.

  Two checkouts of one repo on the same commit have the same tree *by
  definition* — the normal state of a worktree just branched from main — so this
  was a certainty rather than a risk. Observed 2026-08-30: an index run replaced
  a worktree's own store with another worktree's, wholesale, eighteen seconds
  after an unrelated commit had given the two the same tree. Every node in the
  result carried the other checkout's index timestamp; it had never seen that
  branch's work.

  The adjacent hazard was already guarded at the call site — no `.git` means no
  tree to key on, "which would let an unrelated repo serve stale results". This
  is the same hazard one step over: same tree, different repo.

- **`indexerVersion()` no longer degrades to a constant.** It resolved
  `bin/cortex-indexer` relative to `process.cwd()` and answered `"unknown"` when
  that failed. For an embedded sidecar the cwd is never the install root, so it
  failed on *every* call and indexer-version invalidation was silently absent
  from the key for those deployments. It now resolves via `indexerBinPath()` —
  the rule `cliVersion()` states one function over — and returns null, so
  `computeCacheKey` declines to build a key at all. Serving no cache is safe;
  keying on a constant is not.

- **`readCacheEntry` verifies the entry's declared identity** and drops it on a
  mismatch, and the call site now honours that answer instead of discarding it.
  Discarding it is why the mislabel was silent — the import reported success.
  Identity is in the key now, so a mismatch should be impossible, which is
  exactly why it is worth asserting where it costs one `SELECT` on a file about
  to be copied anyway. It also disposes of entries written by an older build.

  Adding identity changes every key, so the cache misses once and refills. A
  miss costs one index; a wrong hit is silent.

## [2.3.0] — 2026-08-30

Adds language-agnostic indexing-quality metrics to the eval harness. Before
this, `evals/` could only answer "is Nuxt extraction still right?" on a handful
of Nuxt targets. It can now answer "did indexing get worse on THIS repo?" for any
repository in any language, against a 17-repo multi-language corpus.

The design turns on one constraint: a universal metric has **no** meaningful
fixed threshold. 40% call attribution may be terrible for one language and
expected for another, so "is this number good?" is unanswerable. Only "did it
move the wrong way against this repo's own baseline?" can be asked — so
universal metrics carry no predicate at all, and their verdict comes solely
from a ratchet against that repo's recorded baseline.

**Proven, not asserted.** The metrics were measured across a pair of indexer
builds differing by a known fix (0.3.2, which attributes calls nested in
function bodies, vs 0.3.1, which does not). Removing the fix drove
`file_sourced_calls` from 0 to 563 on trpc, 233 on vueuse and 53 on elk, with
attribution rates falling 5-18 points — every one flagged as a regression.

### Added

- **Six universal metrics** (`evals/src/assertions/universal.ts`):
  `file_sourced_calls`, `call_attribution_rate`, `qn_collisions`,
  `orphan_definition_rate`, `per_language_function_density`, and an opt-in
  determinism check.
- **Ratchet comparison** (`evals/src/assertions/ratchet.ts`,
  `verdicts.ts`): a metric fails only when it moves the wrong way against its
  own baseline by more than epsilon — 0.5 percentage points for the two
  percentage metrics, exact for counts, and **proportional (10% of that
  language's own baseline)** for per-language density, whose magnitude varies
  too much for any fixed tolerance.
- **A 17-repo multi-language corpus** behind `--suite=corpus` (Go, Python,
  Ruby, Rust, Java, C++, PHP, C, Swift, C#, Kotlin, TypeScript). The default
  `npm run eval` is unchanged.
- **`--determinism`**: index a repo twice and compare graph shape.
  `SEMANTICALLY_RELATED` is excluded as known-nondeterministic.
- **`--accept-improvements`**: adopt ratchet-confirmed gains into baselines.
  Adoption is never automatic — a normal run never rewrites its own reference,
  and only metrics the ratchet confirmed as improved are written.
- Baselines for all four default targets (`nuxt-ui`, `nuxthub-starter`, `elk`,
  `open-pencil`) plus `trpc` and `vueuse`, captured on indexer 0.3.2.

### Changed

- `Assertion.predicate` is now optional and `AssertionResult.passed` is
  `boolean | null`, where `null` means **not judged**. An unmeasurable metric
  (a rate over zero rows) surfaces as `observed: null` and a `not_measured`
  outcome rather than being coerced to a number — on a lower-is-better metric
  a bogus low value reads as excellent and could be adopted as an improvement.
- Assertions are scoped into packs (`universal` / `nuxt`) and selected per
  target, so ecosystem-specific and portable checks coexist in one runner.
- **The fourth default target is now `open-pencil`**, replacing the private
  `anthill-cloud` checkout. The old entry pointed at a proprietary repository
  through a machine-specific `local_path`, so nobody else could run the default
  suite and the numbers it produced were unreproducible. `open-pencil`
  (Vue 3 + Tauri, ~2,400 TS and ~240 Vue files) fills the same
  large-real-world-application role from a public URL, and runs the `universal`
  pack only — it is not a Nuxt app, and the Nuxt assertions would measure zero
  against it. `targets.json` now carries no absolute paths at all.
- **`nuxt-ui` is repinned from `main` to `v4`.** Upstream deleted `main` when
  v4 became the default branch, so the clone failed and the default suite could
  not complete. All eight of its ecosystem assertions pass on v4.

### Fixed

- `vitest` no longer collects the eval harness's corpus checkouts under
  `evals/cache/`. Those are whole third-party repositories carrying their own
  test suites, which fail for want of their own dependencies — so after a
  corpus run, `npm test` reported 400 failing files that had nothing to do
  with this project.
## [2.2.3] — 2026-08-29

Reworks the frame map's layout for large repositories. On a 120-frame index it
read as a narrow, bottom-heavy column using a fraction of the viewport; the map
now fills a stage sized to the repo, and re-indexing animates between layouts
instead of cutting.

### Added

- **The stage scales with frame count.** `stageFor()` sizes it from total frame
  area at a 25% target occupancy, floored at the reference 1000x800. It was
  fixed at the reference size regardless of how many frames it held, so a large
  repo was laid out in the space sized for ten and clamped together. The stage
  is a function of the frame set only — never the viewport — so the determinism
  contract holds unchanged: the same index yields the same map for every viewer,
  at any window size.

- **Every frame goes through the force simulation** (`applyFullSim`).
  `ambientBudget` caps the simulation at ten frames; the rest took the satellite
  path, which places on a perimeter — a 1-D curve, which is why frames landed at
  near-identical lateral positions. That cap was editorial rather than
  performance-driven (a full simulation over 120 frames measures ~170ms), and
  `frame-layout-design.md` already resolves "no hard cap". Ambient becomes an
  *emphasis* flag rather than a synonym for "has a position".

- **A tertiary governance force** (`governance-rollup.ts`) pulls frames sharing a
  governing decision together — layout force 4 in the design's table, and the one
  force never implemented. Frame extraction still has no dependency on the
  decisions store: `api.ts` loads governance and injects opaque refs into
  `buildFrameMap`, which stays pure. Amends **D-bj3n**, whose "position is
  governance-blind" clause this contradicts.

- **Layouts morph on re-index** (`layout-morph.js`). Re-indexing swapped one
  layout for another between frames; the old geometry now eases into the new over
  900ms, honouring `prefers-reduced-motion`.

### Changed

- **Frame size tracks `member_count` across all frames**, over a widened 70–220
  band, instead of tracking the ambient cut. Size was doing double duty as
  emphasis, which discarded member count below the cut and could invert it — a
  74-member frame drawn at 84px beside a 6-member frame at 110px. Emphasis keeps
  its own channel (opacity). Distinct sizes on a 120-frame index: 10 → 28.

- **Recentring corrects both axes.** It was x-only, which is what left the map's
  mass sitting low; D-vmhy specifies both.

- **Aggregates anchor to every positioned frame**, not just the ambient cut, and
  inherit the frame map's stage. The ambient filter dates from when only ambient
  frames had coordinates, so an aggregate tied to a below-the-cut frame had no
  eligible anchor and fell to the margin — placed nowhere near the thing it
  relates to.

### Fixed

- **Opening a frame no longer snaps everything into a rectangle.** The focus
  displacement computed its push as `max(targetDistX/|dx|, targetDistY/|dy|)`,
  demanding clearance on *both* axes at once; for a ray near horizontal or
  vertical one component approaches zero and the ratio explodes, so the clamp
  pinned it to the canvas edge (at 0°, x=66410; at 90°, y=95860 — six of nine
  sample angles clamped). A ray exits a box on one axis, so this is `min`.
  `pushOutsideCloud` had already been corrected for the same mistake. The bug
  predates this release but was invisible with ten frames on screen.

- **A tie-less aggregate no longer strands below the map.** The margin slot —
  last resort in D-bj3n's edge→path→margin cascade — measured its gutter from
  `stage.h`, which sat just under the content at the reference size but left the
  dot far below it on a scaled stage. It is now measured from the content
  bounding box. The satellite-path fallback is byte-identical to before.

- **Light-mode edge contrast.** Inter-frame edges drew white ink over a light
  background, near imperceptible at low weights. Ink is now zinc-700 at a 1.6x
  alpha, tuned for parity with dark mode rather than maximum boost — a heavier
  setting brought back the dominating edge web the original alpha comment warns
  about.

### Notes

- The layout is computed per request in `/api/frames`, so existing indexes pick
  this up on the next viewer load. **No re-index is required** — but every map
  will look different, by design.
- Layout still reseeds wholesale when any member count changes, so the morph
  animates a larger delta than it needs to. Seed stability is untouched here.

## [2.2.2] — 2026-08-29

Closes the last open bullet of the git-provenance spec's read surface (B3):
every `governs` entry now carries a resolution state, so a decision governing
code that never landed stops looking identical to one that governs nothing.

### Added

- **Per-ref resolution state on `decision({action:"pending"})`.** Each
  `governed` entry gains `state` (`resolved` / `missing` / `unresolvable`) and
  `path`. `hashGovernedSource` already performed exactly this `existsSync` walk
  and discarded the result, folding every ref into one opaque digest. A caller
  judging a decision needs to know *which* ref failed — especially since a
  `match` verdict is refused while any ref is unresolved, so previously the
  refusal arrived with no way to have seen it coming.

### Changed

- **`governs` entries the graph cannot resolve are surfaced instead of dropped.**
  `resolveGovernsRef` silently discarded any GOVERNS link whose path had no
  node, so a decision governing deleted or never-landed code rendered as
  governing *nothing* — indistinguishable from a declarative decision, and the
  row most likely to be quietly wrong was the one that showed least. Such refs
  now appear as a new `unresolved` variant carrying `ref`, `path` and
  `reason: "not-in-graph"`. Non-code targets (decision / PR) are still excluded,
  since they surface through their own relations.

  The `reason` is deliberately narrow: the HTTP adapter has no repo path, so
  *"the index has no node for this"* is all it can honestly claim. Filesystem
  truth lives on the `pending` surface, which has a checkout root to stat.

### Notes

- `CONTRACT_VERSION` stays **1** — a new discriminated-union member is additive
  under the v1 policy. Generated item schemas are `additionalProperties: false`,
  so a consumer that *validates* against a stale schema copy would reject
  responses carrying an `unresolved` ref. **Mesh is not such a consumer**
  (checked, 2026-08-29): it vendors no schema files and validates nothing at
  runtime — its only reference to `docs/api/*.schema.json` is a prose comment.
- **Consumers that filter `governs` by the presence of a `path`, rather than by
  `kind`, will render unresolved refs as if they were ordinary files.** Mesh's
  `DecisionCard.tsx` does exactly this, so an unresolved ref shows there as a
  plain path pill with nothing marking it missing — worse than the old silence.
  Consumers should either skip `kind === "unresolved"` or render it distinctly.
  Mesh's other two consumers (`adapt.js`, `engine.js`) guard on `kind` and are
  unaffected.
- The viewer needs no change: `RefPill`'s default branch already renders an
  unknown kind, and its click handler no-ops without a resolvable frame.

## [2.2.1] — 2026-08-28

### Changed

- **The marketplace moved out of this repo into a `ruevu/plugins` catalog.**
  It was previously self-hosted here as `cortex-local`, which made cortex's own
  repo the namespace for every future ruevu plugin — adding a second tool would
  have forced it either into this repo or into a catalog confusingly named after
  cortex. The catalog is now a small standalone repo carrying no plugin code,
  pointing at each plugin's own repository, so the install source stays correct
  however many tools are added:

  ```bash
  claude plugin marketplace add ruevu/plugins
  claude plugin install cortex@ruevu
  ```

  **Existing installs must be re-pointed once** — a marketplace move is not
  migrated automatically:

  ```bash
  claude plugin uninstall cortex@cortex-local
  claude plugin marketplace remove cortex-local
  claude plugin marketplace add ruevu/plugins
  claude plugin install cortex@ruevu
  ```

  The plugin cache moves with it, to `~/.claude/plugins/cache/ruevu/cortex/<ver>/`.

- **The in-repo manifest is now the *development* marketplace, `cortex-dev`.**
  A directory-source marketplace needs a manifest in the checkout, so
  `.claude-plugin/marketplace.json` stays — but it is explicitly the local
  install that reads the working tree live (`claude plugin install
  cortex@cortex-dev`), held distinct from the published `cortex@ruevu` so
  `claude plugin list` shows which one a session is running.

- **The dev manifest no longer carries a version field**, and the merge protocol
  drops from three version fields to two. A marketplace entry's `version` is
  optional and resolves from the plugin's own `plugin.json`, so the third copy
  was pure drift surface. The published catalog omits it for the same reason.

### Added

- **`scripts/check-release-consistency.mjs`, wired into the required CI gate.**
  The merge protocol's release rules were prose in `.claude/rules/workflow.md`
  and enforced only by the author remembering them — and they had already
  drifted twice: 1.1.1–1.2.1 merged untagged (leaving GitHub advertising v1.1.0
  while `main` was five versions ahead), and this very branch was authored at
  2.1.1 while 2.2.0 landed on `main` underneath it, leaving it proposing a
  version *behind* its own base. Neither was caught by anything.

  The check now runs on every PR and fails the gate when: version fields
  disagree; a non-docs diff carries no bump; a bumped version is not strictly
  ahead of the base's; or a release has no CHANGELOG section and link
  reference. Run it locally with
  `node scripts/check-release-consistency.mjs main`.

### Fixed

- **README documented a `claude plugin add` command that does not exist.**
  Installing from a GitHub repo is two steps — `claude plugin marketplace add`
  followed by `claude plugin install <plugin>@<marketplace>` — so the README's
  one-liner would have failed for anyone following it. Corrected, along with the
  cache-path and `plugin update` references naming the old marketplace, and the
  source-vs-name distinction (`ruevu/plugins` is *where to fetch*; `ruevu` is the
  marketplace's declared *name*) that the one-liner had obscured.

## [2.2.0] — 2026-08-28

Every index now **checks whether authored content still describes the code it
governs**, and says so where it will actually be read. Decisions and todos
carry a reference point captured when they were written (2.1.0); this release
compares that reference point against the tree that was just indexed, and
surfaces what moved.

### Added

- **Index-time staleness sweep** over decisions and todos, running TS-side
  beside the existing post-index passes at all three index sites (the CLI path
  and both MCP paths). Three populations, three treatments: rows with **no
  reference point** (`basis_hash IS NULL`) are **counted and never itemized**;
  rows whose **basis moved** or whose **verdict went stale** are itemized — but
  only when their governed files changed since the last index. Everything else
  is counted as `outstanding`. With no previous index, or when git cannot
  answer, nothing is itemized at all. The first sweep on a real store must not
  dump the backlog: a channel that cries wolf once is ignored permanently.
- **`cortex staleness [--json]`** prints the last sweep's headline from the
  checkout's own `.cortex/staleness.json`, and is silent (exit 0) when there is
  no news. A linked worktree reads its own report, never the main checkout's.
- **`⚠ basis moved` on the study-time briefing** — the surface that changes
  agent behaviour, because it fires at the moment the governed symbol is read
  and re-fires until the row is judged. A `match` verdict whose basis has moved
  still escalates: that row is precisely the one that reads clean while being
  wrong.
- **Branch-conclusion detection**: a set difference between the branches the
  store remembers and the branches git still knows (local heads plus
  remote-tracking refs). Needs no event hook — `git worktree remove`, `prune`
  and `rm -rf` are all unobservable. Weak alone (a concluded branch usually
  means the work landed); combined with unresolvable governed refs it marks a
  row as orphaned.
- **`gitChangedFiles` / `gitKnownBranches`** helpers, both returning `null` for
  "git could not answer" — which callers must treat as *cannot scope*, never as
  *nothing changed*.

### Changed

- **The SessionStart banner no longer prints the raw drifted-decision count.**
  That line counted the never-reconciled backlog every session with no delta —
  it read the same number for weeks. It is replaced by the staleness headline,
  which appears only when the last index actually flagged something and carries
  the backlog as a trailing count behind it.

### Fixed

- Nothing — this release adds a signal rather than correcting one.

### Notes

- **The sweep is triage-only.** It performs no state changes and no deletions,
  for any entity type, including rows whose branch is gone and whose governed
  refs no longer resolve. A decision from abandoned work is still true history;
  a stale todo's remedy is a state transition a human ratifies. This is
  enforced structurally: the sweep takes rows as data, not repositories.
- **What the hash proves is asymmetric.** `equal` is sound — the governed code
  is byte-identical to the reference point. `differs` proves nothing: a reformat
  fires exactly as hard as a real basis shift. The output is a queue of
  questions, never of findings.
- **`NULL` means unknowable, never unchanged**, and is never backfilled. Rows
  authored before 2.1.0 have no reference point and none can be manufactured,
  so they are counted forever and itemized never. In practice this means the
  signal only starts working for content authored or updated after 2.1.0 —
  including after any long-running MCP server has been restarted onto it.
- Gate: `CORTEX_STALENESS=0` disables the sweep, the CLI, and the briefing line.
  `CORTEX_BRIEF=0` independently silences the whole briefing.

## [2.1.0] — 2026-08-26

Authored content — decisions, todos and stories — now carries **git identity**.
Until now it lived in one flat per-repo store with no branch or worktree
identity, while the code it governs is branch-scoped: there was no way to ask
which checkout a decision was written on, or whether the code it describes has
moved since.

### Added

- **Nine provenance columns on authored content**, with a deliberate asymmetry.
  All three entities carry `origin_branch`/`origin_commit`/`origin_thread` (the
  checkout a row was *created* on) and `last_touched_branch`/`_commit`/`_thread`
  (the checkout that last *mutated* it). `basis_hash` is on decisions and todos
  only — a story governs nothing, so it has no basis to hash — and
  `reconciled_branch`/`reconciled_commit` on decisions only, since todos and
  stories are never reconciled. Existing rows read `NULL` on every new column
  and are **never backfilled**: a null `basis_hash` means *unknowable*, not
  *unchanged*, and fabricating one from the current tree would silently certify
  every pre-existing row as clean.
- **`captureOrigin(path, thread?)`** (`src/git/origin.ts`) — best-effort git
  identity that **never throws**. Provenance is metadata attached to a write,
  not the write itself, so a non-git path, a commit-less repo, a detached HEAD
  or a missing `git` binary degrade to nulls rather than failing a caller's
  create. Branch and commit degrade independently: a detached HEAD records a
  commit with no branch.
- **`basis_hash`, always anchored to the checkout root.** Anchoring to the
  canonical root would compare against a tree that never moves, so every row
  would read clean forever. Stamped at create and recomputed whenever the
  `GOVERNS` set changes; on reconcile it moves only for a `match` verdict, since
  `partial` and `drift` assert the opposite and re-stamping there would adopt
  divergent code as the new baseline.
- **`branch` / `thread` filters** on `GET /api/decisions|todos|stories` and on
  `decision({action:"search"})` / `todo({action:"list"|"search"})`. Exact match
  against the row's origin; an absent filter preserves previous behaviour
  exactly, and **a filter never matches a NULL origin** — a row with no recorded
  origin is not "on" any branch. Empty filter values are rejected rather than
  silently ignored, and `branch`/`thread` cannot be combined with `cross_repo`
  (an origin branch names a checkout of one repo).
- **Provenance on the read surfaces** — HTTP adapters carry camelCase
  `originBranch`, `lastTouchedCommit`, `basisHash` and friends; the MCP read
  shapes carry the snake_case equivalents. `CONTRACT_VERSION` stays **1**: every
  new field is additive and `.nullable().optional()`.
- **`resolveGovernedRefs`** — per-ref resolution state (`resolved` / `missing` /
  `unresolvable`), the information `hashGovernedSource` already computed and
  discarded.

### Changed

- **Reconciliation annotations are always on.** The `CORTEX_RECONCILE` opt-in
  flag is removed: an opt-in flag on the only detector that exists is
  incompatible with detecting anything reliably, and it had never been switched
  on. (Recording verdicts and the pending queue were always live; this widens
  surfacing, not writing.)
- **`decision({action:"reconcile", verdict:"match"})` is refused while any
  governed ref is missing or unresolvable**, naming the offending refs.
  Accepting a match in that state freezes the `<missing>` sentinel into the
  stored hash, so the row compares equal forever and goes permanently quiet
  while governing code that does not exist. `partial` and `drift` stay open.

### Fixed

- **`supersede` minted a decision with no git identity at all.** The replacement
  is authored now, but was created with no origin threaded and no basis
  computed, leaving it permanently unknowable and never drift-detectable
  despite accepting `governs`.
- **`cortex reconcile status` anchored to the cwd**, so running it from a
  subdirectory resolved every governed ref to `<missing>` and reported a clean
  store as entirely drifted. Harmless while the flag gated it; always-on now.
- **`captureOrigin("")` reported the calling process's own branch and commit** —
  `git -C ""` is treated by git as if no `-C` were given — attributing a row to
  a checkout it never came from.
- **Adding a link never bumped the owning row's `updated_at`.**

## [2.0.4] — 2026-08-26

### Fixed

- **The SessionStart routing text named the ladder but never the reason its top
  rung goes unused.** Cortex's MCP tools arrive *deferred* — name only, no
  parameter schema — so reaching the first rung costs a `ToolSearch` call
  before the first real call, while the text-search fallback it exists to
  displace costs none. An agent does not weigh that trade-off and choose
  wrongly; it follows the cheaper path, and `prefer-cortex` then fires *after*
  the reach, which is what an operator experiences as an agent fighting its own
  routing. Advisory prose cannot beat a structural gradient, so the indexed
  branch now opens with the one call that closes it, paid at session start
  instead of remembered mid-task. The directive is keyword-form
  (`ToolSearch(query="+cortex …")`), never an exact-name `select:` — this
  plugin registers the server as `cortex`, but an embedding host may register
  it under another name (Mesh injects its bundled sidecar as `mesh-cortex`)
  and an exact-name select would silently match nothing there. It self-cancels
  when the schemas are already loaded. This *narrows* the gradient rather than
  removing it: the directive is still context text competing with harness
  instructions that point the other way.

## [2.0.3] — 2026-08-25

### Fixed

- **Nothing ever created the Python venv that frame extraction needs, so a
  bundled sidecar could not produce frames at all.** `cortex install` creates
  it and `cortex setup frames` creates it — and an embedding host unpacks the
  tarball and runs neither, so every index returned `{skipped, venv_missing}`
  forever while a host whose only surface is a viewer drew an empty canvas
  with nothing anywhere to say why. This is the third defect in the same
  blank-canvas investigation, after the missing clusterer (2.0.1) and the
  discarded publish (2.0.2); it outlived both because it fails the same silent
  way. `ensureVenv` now provisions on demand from `runFrameExtraction`, guarded
  because it spends minutes and a network: `CORTEX_FRAMES_SETUP=0` opts out, a
  failure is marked and not retried for 24h (`cortex setup frames` bypasses the
  marker and clears it), and a lock file stops two concurrent indexes from
  pip-installing into one venv.
- **`python3` was resolved from `PATH` alone.** A sidecar spawned by a GUI app
  inherits that app's environment rather than a login shell's, so the lookup
  could fail on a machine with a perfectly good interpreter — which would have
  made the change above a no-op in exactly the case it exists for. Resolution
  is now `CORTEX_PYTHON`, then `PATH`, then the usual absolute locations, and
  the resolved interpreter's directory is prepended to the setup script's own
  `PATH`.

- **A half-built venv read as a working one.** `python3 -m venv` writes
  `bin/python` before pip installs anything, so a creation that died partway
  left a venv that existed and could not cluster: `hasVenv()` returned true
  forever, the on-demand guard was short-circuited, and every index failed with
  `ModuleNotFoundError` rather than skipping and being retried. `setup-venv.sh`
  now removes the venv if creation fails (creation only — a failed *upgrade*
  still leaves a working venv alone), and `hasVenv()` requires
  `site-packages/numpy` rather than just the interpreter, so a half-venv from
  any source reads as absent and is rebuilt.

### Changed

- **Frame extraction checks for file nodes before it checks for the venv.**
  Provisioning one only to discover the repo has nothing to cluster is pure
  cost, and `no_files` is the honest answer for an empty repo — which it was
  not while a missing venv could mask it.

## [2.0.2] — 2026-08-25

### Fixed

- **Indexing a store older than the indexer's schema built the whole graph,
  reported it, and then threw it away.** `publishStagedDb` created each live
  table with `CREATE TABLE IF NOT EXISTS` — a no-op when the table already
  exists — so a live `.cortex/db` written before `cortex-indexer` grew
  `ctx_projects.extract_schema` never gained the column, and the row copy died
  on `table main.ctx_projects has no column named extract_schema`. The
  transaction rolled back, so nothing was corrupted; the freshly built index
  was simply discarded and the stale graph stayed live, which is the harder
  failure to notice. `reconcileSchema` now widens the live table before the
  copy — additively via `ALTER TABLE … ADD COLUMN`, so its indexes and any
  live-only column a lazy migration added both survive, and by rebuilding from
  staging's DDL (index DDL replayed) for the columns SQLite refuses to add in
  place. Closes [#81](https://github.com/ruevu/cortex/issues/81).
- **`cortex index` printed its node and frame counts before the publish that
  could discard them.** `status: "indexed"`, the node/edge counts and the
  `frames:` line all describe the *staging* database, and were written several
  steps before it was published — so a failed publish emitted a detailed
  success report and then an error, with the report describing a database that
  no longer existed. `kickBackgroundIndex` compounds it: it spawns the index
  detached behind a 60-minute sentinel, with output going to a log nobody
  opens. The report is now held until the publish commits, so it only ever
  describes the graph a reader will actually get.
- **`tests/hooks/brief-edit.test.ts` tested the wrong binary whenever
  `CORTEX_BIN` was set.** `runHook` inherited `process.env` and prepended a
  fake `cortex` to PATH, but the hook resolves `CORTEX_BIN` *ahead* of PATH —
  so the real CLI briefed a throwaway temp repo, returned nothing, and the hook
  allowed. Only the two deny-expecting cases failed; the other ten pass either
  way. Mesh exports `CORTEX_BIN` into every agent session it spawns, so this
  was red on a developer machine and green in CI, which is why it lasted. The
  three variables the hook reads are now scrubbed before `opts.env` is applied.

## [2.0.1] — 2026-08-25

### Fixed

- **The sidecar tarball never carried frame extraction's Python clusterer, so
  every packaged canvas drew nothing.** `cluster-tfidf-hdbscan.ts` opens
  `scripts/frame-extraction/python/tfidf_hdbscan.py` by path under the package
  root, and the tarball's staging step copied `dist`, `src/viewer/dist`,
  `bin`, `skills` and `hooks` — never `scripts`. Nothing failed loudly:
  python exits 2 on a missing file, `runFrameExtraction` is contractually
  never-throws and returns `{status:"failed"}`, and the index reports success
  anyway. The result is an index with zero `frame_id`s, `/api/frames`
  answering an empty `200`, and a viewer that renders a blank stage — in every
  sidecar release to date, 1.9.0 through 2.0.0. `scripts/frame-extraction/python`
  is now staged, asserted in the smoke test, and added to the tar allowlist;
  `setup-venv.sh` ships with it, since `venv.ts` execs it by that same path.

## [2.0.0] — 2026-08-25

**Reads are strict: a checkout is served its own graph, or none.** This
completes per-worktree indexing — v1.11.0 split root derivation into two axes
and gave every checkout its own store, v1.12.0 made indexing automatic, and
this release removes the transitional fallback that let a not-yet-indexed
checkout read another checkout's graph. Decision
[`D-d5k3`](docs/architecture/graph-storage.md#two-axes) supersedes `D-b248`.

### Breaking

- **A checkout with no graph store of its own is refused, not served the
  canonical repo's graph.** `RepoContextResolver.resolve` now throws rather
  than falling back:

  | Condition | Error | What to do |
  |---|---|---|
  | No store; a background index is in flight | `WorktreeIndexPendingError` | Retry in a few seconds, or pass `repo_path` = the main checkout to read it deliberately |
  | No store; no index in flight | `RepoNotIndexedError` | Run `cortex index . <path>` |

  Both carry `path`, `branch` and `canonical`. Reading the main checkout from
  inside a worktree is still possible — it is now an **explicit** choice
  rather than a silent one.

  *Why breaking rather than a warning:* a silent fallback is indistinguishable
  from a correct answer at the call site. A worktree served the main
  checkout's graph returns confident results about the wrong branch, which is
  worse than an error, and is exactly what an always-visible viewer must never
  do.

- **`servedFrom` is removed** from `RepoContext`. It annotated the fallback
  this release deletes; v1.11.0 introduced it as explicitly temporary. It was
  never part of the HTTP/MCP wire contract, so `CONTRACT_VERSION` stays `1`
  and no `docs/api/*.schema.json` changed.

- **The retrieval gate resolves on the checkout axis.** `repo_indexed` in
  `hooks/prefer-cortex.sh` no longer reads through to the canonical root, and
  `canonical_root()` is gone. A worktree with no store of its own now reads as
  unindexed, so plain `grep` **passes through** instead of being denied.

  This is paired with strict reads and must stay paired: refusing reads while
  the gate still denied greps on the main checkout's index would leave an
  agent in a fresh worktree with neither a working read nor a permitted
  search.

### Added

- **Self-healing refusals.** Before raising `WorktreeIndexPendingError`,
  `resolve` starts a detached index via `kickBackgroundIndex`, which mirrors
  `maybe_bg_index` in `hooks/prefer-cortex.sh` — same
  `<checkout>/.cortex/.auto-index-attempted` sentinel, same 60-minute backoff,
  same `CORTEX_AUTO_INDEX=0` opt-out — and never throws. Strictness costs
  latency, not usability.
- **A diagnostic trail for failed index spawns.** The spawned index's output
  goes to `<checkout>/.cortex/auto-index.log`, and a spawn that fails outright
  (an unresolvable `cortex` — reachable when Cortex runs as a sidecar from a
  tarball) records `[auto-index] failed to spawn '<bin>': <message>` there.
  Previously such a failure was silent, leaving every read to report "retry
  shortly" for a full sentinel window with nothing explaining why retries
  never resolved. Truncates per attempt, matching the shell twin.

### Migration

Most users are unaffected: a main checkout that is indexed behaves exactly as
before, and an unindexed one now self-heals instead of returning an empty
graph.

If you work inside linked worktrees:

- A fresh worktree refuses reads for as long as its first index takes, then
  serves its own graph. No action needed.
- To read the main checkout from inside a worktree, pass its path as
  `repo_path` explicitly.
- Tooling that inspected `servedFrom` should drop it; the distinction it
  encoded no longer exists.
- `CORTEX_AUTO_INDEX=0` disables the background kick, in which case an
  unindexed checkout returns `RepoNotIndexedError` immediately rather than
  pending.

## [1.12.1] — 2026-08-24

### Fixed

- **Addressing a decision by its sequence form returned a silently degraded
  record.** `decision({action:"get", id:"D-40"})` resolved the decision itself
  but came back with empty `governs`, `references`, `related_decisions`,
  `depends_on`, and all four PR link kinds, plus null reconciliation state —
  while the same decision addressed as `D-sq61` returned everything. The tool
  handler passed the caller's *raw* ref to `decisionsRepo.get` and
  `findByDecision`, which key on the canonical id only; a seq-form ref matched
  nothing and returned empty rather than erroring. Composition now happens once
  in `DecisionService.getWithRefs()`, keyed on the resolved canonical id —
  mirroring the pattern `TodoService` already used, which is why the todo path
  never had this bug. Canonical-form responses are byte-identical to before.
- **`decision({action:"reconcile"})` rejected the sequence form outright**,
  falling through to the not-found guard, so a decision could not be reconciled
  by that ref.
- **`changes_since(since:"D-40")` reported `unresolvable since`** for decisions
  that exist.
- **`GET /api/decisions/D-40` returned 404.** The route now resolves the
  sequence form; the response schema is unchanged and the HTTP contract stays
  at v1.

A new parity sweep (`tests/mcp-server/decision-ref-parity.test.ts`) pins the
invariant by asserting byte-identical output for both ref forms, and
`docs/architecture/decisions-storage.md` documents the resolve-before-use rule.

## [1.12.0] — 2026-08-24

Stage 2 of per-worktree indexing: a fresh checkout becomes usable **without a
manual indexing step**. Stage 1 gave every checkout its own store; this stage
fills that store automatically and reclaims the registry row when the checkout
goes away.

### Added

- **SessionStart indexes an unindexed checkout.** `hooks/check-index.sh` starts
  a first index for a checkout that has no `.cortex/db`, instead of reporting
  `not-indexed` and waiting for the agent to run `index_repository`. A sentinel
  (`<checkout>/.cortex/.auto-index-attempted`) gives a ~60-minute backoff, and
  the spawn is skipped entirely when the sentinel cannot be written — an
  unrecorded spawn has nothing to back off against and would re-fire every
  session. Opt out with `CORTEX_AUTO_INDEX=0`, which now covers **both**
  auto-index points (this one and the retrieval gate's).
- **Automatic reclamation of registry rows for removed checkouts.** The
  SessionStart sweep (`cortex index sweep`) prunes registry rows whose
  `root_path` no longer exists, so `git worktree remove` no longer strands a row
  that outlives the directory. Scoped to the **current repo family** — this
  checkout's own row plus rows whose `worktree_of` points at this repo's
  main-worktree root. Other repos' rows are never touched: a repo sitting on an
  unmounted volume or a detached share must not lose its registry entry because
  a session happened to start somewhere else. `cortex doctor --fix` remains the
  machine-wide backstop and is still dry-run by default. Inherits the
  `CORTEX_GC=0` opt-out, now checked inside `sweepCurrentRepo` itself rather
  than only by its caller, so the destructive step sits behind the gate for
  every caller.
- **Shared auto-index denylist** (`hooks/lib/auto-index-denylist.sh`), sourced
  by both hooks so the two auto-index enforcement points cannot drift apart.
  Fail-closed by construction: if the file cannot be loaded the pattern is
  empty, an empty `grep -E` matches every path, and auto-index skips rather
  than indexing everything.

### Fixed

- **The retrieval gate's background indexer targets the checkout**, not its
  canonical main-worktree root (`maybe_bg_index` in `hooks/prefer-cortex.sh`).
  Before the checkout-axis work an index collapsed onto the main checkout
  regardless, so pointing it at a worktree wrote a sentinel that could never be
  satisfied; now that `cortex index` indexes the checkout it is pointed at, the
  sentinel is satisfied and the worktree genuinely gets its own store.
- **SessionStart resolves the checkout root before index-state detection.**
  `REPO` was only reassigned to the git root inside the branches where a store
  was *found*, so a session started in a **subdirectory** of an unindexed repo
  left `REPO` as that subdirectory: the index landed correctly, but the state
  check kept reading a `.cortex/db` path that would never exist — so the banner
  reported `not-indexed` forever and the hook re-indexed every 60 minutes in
  perpetuity.
- **The SessionStart auto-index honors the denylist.** It previously had no
  guard of its own, so opening a session with cwd inside `.tmp/`,
  `node_modules/`, `vendor/`, `dist/`, `build/` or `.cache/` spawned a full
  index and wrote a `.cortex/` into a tree that should never be indexed. The
  retrieval gate already refused those paths; both now read one shared
  definition.
- **`maybe_bg_index` no longer spawns an index it cannot record.** It wrote its
  sentinel best-effort and spawned regardless, so an unwritable sentinel meant
  no backoff at all — measured at 3 spawns over 3 searches. It now matches
  `check-index.sh`'s stricter discipline.
- **The registry prune re-checks each path immediately before removing its
  row.** `Registry.list()` and a batched prune are not atomic; a path that goes
  absent then present in that window (a worktree re-created, a flaky mount
  returning) now survives on its current state instead of being removed on a
  stale snapshot.
## [1.11.2] — 2026-08-24

Pins [cortex-indexer v0.3.2](https://github.com/ruevu/cortex-indexer/releases/tag/v0.3.2),
which indexes definitions nested inside function and method bodies.

**This bump forces one full reindex.** The indexer stores an `extract_schema` in
`ctx_projects` and rebuilds rather than incrementally patching when it changes,
so the first `index_repository` after upgrading is a full pass. `ensureIndexer`
(`src/indexer/binary.ts`) also refetches the binary, since a cached `0.3.1`
reports a version the pin no longer matches.

### Changed

- **`CORTEX_INDEXER_VERSION` 0.3.1 → 0.3.2** (`src/indexer/version.ts`, mirrored
  in `scripts/fetch-indexer.mjs`).

### Fixed

- **Definitions nested in function and method bodies are now indexed** (all
  languages). `walk_defs` called `extract_func_def` then `continue`d, so the AST
  walk never entered a function body — and class methods survived only because
  `extract_class_methods` pulls them out separately, which meant method bodies
  went unwalked too.

  Missing nodes were the visible half. The worse half: `push_boundary_scopes`
  models nesting correctly at any depth, so a call inside a *named* closure got
  a qualified name no node matched, and `calls_find_source` silently fell back
  to the `__file__` node — making `trace_path(X, mode="callers")` answer with a
  **file**. A wrong answer, not an empty one, on ~4.5–4.8% of all CALLS edges.
  Counterintuitively, *naming* a closure is what broke it: anonymous callbacks
  push no scope and correctly inherit the enclosing function.

  Nested definitions get a dotted QN chain (`proj.file.outer.inner`), a
  `parent_function` field, and a new `ENCLOSES` edge, and are kept out of the
  project-wide symbol registry — a closure is never callable cross-file, so
  registering one only adds wrong resolution candidates.

  Verified against a fresh index of this repo on the published binary:
  file-sourced CALLS **0**, `ENCLOSES` **252**, 252 nodes carrying
  `parent_function`, and `search_graph(name_pattern="broadcast")` now resolves
  `startWsServer.broadcast` — a closure that 0.3.1 could not see at all.

  Known limitation, tracked upstream: calls inside a named closure still
  attribute to the enclosing named function for languages whose
  anonymous-closure node type is conventionally named by assignment (Go
  `func_literal`, PHP anonymous/arrow functions, C# lambdas, Kotlin
  `anonymous_function`, Rust `closure_expression`) — `resolve_func_name_node`
  only special-cases JS/TS `arrow_function`.

## [1.11.1] — 2026-08-23

A `search_graph` miss no longer reads as "the index is stale".

### Fixed

- **Symbol-lookup misses route to `search_code`** — `search_graph`,
  `get_code_snippet`, `context_pack`, and `trace_path`'s name-resolution step
  now append `symbolMissHint()`
  (`src/mcp-server/tools/search-format.ts`) to their empty response: it names
  `search_code` as the next call and points at the `⚠ cortex freshness` line as
  the actual staleness signal. Attached only to a *targeted* lookup — a
  `kinds`/`label`-only enumeration gives `search_code` no pattern to take.
  Under `CORTEX_FRESHNESS=0` the currency claim is dropped and only the routing
  half is emitted, since the gate makes freshness report `fresh`
  unconditionally; and because the verdict is best-effort even when live
  (`git status --porcelain` is byte-identical when an already-modified file is
  re-edited, and it is memoized for 2s), the claim is hedged rather than
  absolute. A bare `No results` was ambiguous between *no such
  symbol*, *the graph carries no node for this shape*, and *the index is
  behind* — and agents resolved that ambiguity the expensive way. Observed
  twice on 2026-08-10: both read the miss as a stale index, offered to re-run
  `index_repository` (which could not have changed the result), and fell back
  to grep, when `search_code` answered directly. The hint is deliberately not
  attached where the symbol resolved and only the edges came back empty
  (`trace_path` finding no callers) — there the graph is answering, not
  failing. (T-ghza)
- **SessionStart routing text is a ladder, not a flat list** —
  `hooks/check-index.sh` and the `CLAUDE.md` routing section now spell out
  `search_graph`/`trace_path`/`get_code_snippet` → `search_code` →
  `Grep`/`Glob`/`Read`, and drop the old "fall back to Grep when Cortex returns
  no results on a current index" line that licensed the grep detour. (T-ghza)

### Changed

- **`empty(queryDesc, hint?)`** (`src/mcp-server/response.ts`) takes optional
  routing prose, appended below the stable `No results: <queryDesc>` line. The
  prefix contract — and so `NoResultsResponse` — is unchanged, and every
  existing call site is byte-identical.

## [1.11.0] — 2026-08-23

Stage 1 of per-worktree indexing: root derivation splits into a **checkout
axis** and a **repo-identity axis** instead of collapsing every path through
one canonicalizer. See
[graph-storage.md#two-axes](docs/architecture/graph-storage.md#two-axes).

### Added

- **`worktreeRoot()`** (`src/db/git-root.ts`) — the checkout axis of root
  derivation (`git rev-parse --show-toplevel`). A linked worktree resolves to
  itself; a subdirectory still collapses to its enclosing checkout. Graph
  paths (`resolveCortexDbPath`, `resolveGraphDbForRead`, staging, the index
  lock, the freshness baseline, the registry row) now resolve on this axis.
  `mainWorktreeRoot()` (`--git-common-dir`) remains the repo-identity axis:
  `repoId` and the shared decisions/todos/stories store still collapse a
  worktree onto its main checkout, so one repo keeps one durable knowledge
  store across all its worktrees.
- **Both index write paths build and publish into the checkout's own
  `.cortex/db`.** `cortex index` (CLI) and the MCP `index_repository` tool
  each index the checkout they're run from, not the canonical main-worktree
  root — a linked worktree gets a real store of its own for the first time.
- **Registry `worktree_of` + `branch` columns**, written by both index paths,
  so a linked checkout's registry row can be told apart from — and grouped
  under — its canonical parent.
- **`cortex doctor` orphan-audit carve-out**: a worktree row that holds its
  own populated `.cortex/db` is kept as a legitimate registry entry instead of
  being pruned as a stale collapse target (`src/db/registry-audit.ts`).
- **`list_projects` / `/api/projects` group linked checkouts under their
  parent** (`src/graph/group-checkouts.ts`), so the project switcher shows one
  entry per repo — with its worktrees nested — instead of one row per
  worktree slug.
- **Viewer label reads `"<name> @ <branch>"`** for a served checkout.

### Changed

- `RepoContextResolver.resolve` (`src/mcp-server/repo-context.ts`) now resolves
  `ctx.repoPath` on the checkout axis, so **every** `hashGovernedSource` anchor
  (decision reconciliation drift-hashing) rides the checkout the caller is
  actually standing in, not the main checkout.
- **Transitional fallback, called out explicitly:** a checkout with no store of
  its own is still served from the canonical repo's graph, annotated
  `servedFrom: "canonical"` on `RepoContext`. This is deliberate — it keeps a
  not-yet-indexed worktree usable — and temporary: a later stage makes reads
  strict and removes both the fallback and the annotation.

### Fixed

- **A linked worktree's `search_code` and freshness results no longer come
  from the main checkout's graph.** Before this stage, every root derivation
  collapsed through `mainWorktreeRoot` alone, so a worktree had no index of
  its own: `search_code` run from inside it silently returned results from
  the main checkout's branch, and its freshness verdict described the main
  checkout's HEAD rather than the worktree's own.

## [1.10.0] — 2026-08-23

### Fixed

- **The prefer-cortex gate silently switched itself off inside every git
  worktree.** `repo_indexed()` tested the literal `<dir>/.cortex/db`, but under
  `D-b248` a linked worktree never has one: every root derivation — index write
  path, read resolver, registry — canonicalizes through `mainWorktreeRoot`
  (`git --git-common-dir`), so `cortex index` run from a worktree writes the
  *main checkout's* store. The hook was the one code path still re-deriving its
  own notion of root, contradicting D-b248's "no code path re-derives its own
  notion of root". Result: on an indexed repo the gate denied code greps in the
  main checkout while allowing them in every worktree — precisely where
  [the workflow rules](.claude/rules/workflow.md) mandate that feature work
  happen. Reproduced across three repos, including Mesh's own thread worktrees
  under `~/.mesh/worktrees/`. The gate now checks the literal checkout first,
  then the canonical root, degrading to previous behavior whenever git cannot
  answer. This also stops `maybe_bg_index` re-indexing worktrees that could
  never look indexed — the observed symptom was an hourly reindex that never
  changed the verdict.

### Changed

- **`cortex:grep-ok` requests a raw grep; it no longer grants one.** The token is
  written by the model, so auto-allowing it made the gate advisory rather than
  enforcing: in an observed session a denied `grep … version.ts` was re-issued
  verbatim with the token seconds later, with no Cortex call in between. It now
  returns `permissionDecision: "ask"`, so the user is the only party who can
  authorize it, and it only ever converts a would-be denial — a command merely
  containing the string is untouched. Denial text no longer mentions the token
  at all; advertising the bypass at the moment of denial is what taught the
  habit.

## [1.9.1] — 2026-08-10

### Fixed

- **`cortex --version` reported the wrong version — usually another project's.**
  The CLI read `package.json` from `process.cwd()` rather than from its install
  root. Since `cortex` lives on `PATH` and is normally invoked from some other
  repo, it printed `cortex 0.0.0` from any directory without a `package.json`,
  and, worse, printed *that directory's* version when one was present (running
  it inside an unrelated repo at `1.0.0` reported `cortex 1.0.0`). Version
  resolution now goes through `repoRoot()` — the same `CORTEX_REPO_ROOT`-first
  resolution the indexer path already used — as `cliVersion()` in
  `src/cli/paths.ts`, covered by a cwd-independence regression test.
- **Plugin manifest versions had drifted from `package.json`.** The `1.9.0`
  release bumped only `package.json`, leaving `plugin.json` and
  `.claude-plugin/marketplace.json` pinned at `1.8.1`, so plugin installs
  advertised a version two releases behind the code. All three fields are
  realigned at `1.9.1`.

## [1.9.0] — 2026-08-05

Transport release: the sidecar now serves its MCP tool surface over HTTP, and
the sidecar tarball carries the plugin assets Mesh injects into its spawned
agents (mesh spec `2026-08-04-agent-cortex-injection-design.md`).

### Added

- **Streamable-HTTP `/mcp` endpoint on the viewer server.** The full MCP tool
  surface is now reachable over HTTP: stateless (a fresh server + transport
  per POST — tools are `repo_path`-parameterized per call), POST-only, and
  auth-gated exactly like `/api/*` when `CORTEX_API_TOKEN` is set. The stdio
  transport is unchanged; the sidecar entry serves both.
- **Sidecar tarball ships the plugin assets.** `skills/`, `hooks/`, and a
  staged `plugin.json` named `mesh-cortex` that declares skills + hooks only —
  MCP transport is injected by the host over HTTP, so the variant deliberately
  carries no `mcpServers`. The tarball smoke test now proves `/mcp` answers
  `initialize` from the staged tree and asserts the plugin assets' shape.
- **Guard test for the presence-hook matchers**: `mcp__.*cortex.*__…` must keep
  matching `mcp__mesh-cortex__*` tool names — Mesh's injected server name makes
  that matcher load-bearing.

### Fixed

- **`RepoContextResolver` disposal.** `createServer()` now wires the MCP
  server's `onclose` to `resolver.shutdown()`, so per-request servers (the
  `/mcp` stateless path) release their pooled `better-sqlite3` handles instead
  of leaking one per `repo_path` tool call. Process-lifetime stdio behavior is
  unchanged.
- **`/mcp` handler rejection guard.** `server.connect` / `handleRequest`
  failures answer a JSON-RPC 500 instead of becoming an unhandled rejection
  that would take down the sidecar.

## [1.8.2] — 2026-08-03

Packaging release: makes Cortex embeddable as the Mesh app's sidecar. No
tool or API behavior changes.

### Added

- **`sidecar-tarball` release workflow.** On every release publish (or manual
  dispatch for an existing tag), CI builds and uploads
  `cortex-sidecar-<version>-darwin-arm64.tar.gz` (+ `.sha256`) — a
  self-contained sidecar tree (`dist/`, viewer assets, production
  `node_modules`, and the prebuilt `cortex-indexer` at `bin/`) that downstream
  apps (Mesh) pin by version + checksum and embed. The tarball is smoke-tested
  (extract → serve → healthy) before upload; the tar step ships an explicit
  five-entry allowlist so runtime state can never leak into the artifact.

### Fixed

- **`d3-force` was a devDependency but is imported at runtime** (viewer API →
  frame layout) — a production-only install could never serve. Moved to
  `dependencies`; caught by the sidecar smoke test.
- **`better-sqlite3` bumped 11 → 12.** 11.x cannot compile against Electron
  43's V8, which blocked Mesh's Electron-ABI rebuild of the embedded sidecar;
  12.11.1 is drop-in (full suite green) and matches what Mesh itself ships.

## [1.8.1] — 2026-07-29

The last items from the 2026-06-12 agentic-experience field report, each
re-verified against the current codebase before implementation.

### Added

- **`changes_since` MCP tool (field-report P8, lean v1).** The temporal
  layer: `since` accepts a git ref, an ISO date, or a **decision id**
  (`D-xxxx` opens the window at that decision's capture time — "what moved
  since D-x was decided, and does it still hold?"). Returns a bounded commit
  window (`scope` path-prefix filter, `max_commits` cap + `truncated` flag),
  the changed files, the graph nodes they define, and the decision layer in
  the window: decisions created, reconciled, and governing the changed code
  (with reconciliation display state). Computed TS-side like the hotspots
  aspect — no indexer round-trip. An unresolvable `since` is
  `malformed_input`, never a silent unbounded window.
- **Cross-repo decision search (field-report P5).**
  `decision({action:"search", cross_repo:true})` fans out over every repo
  the server knows (pool + master registry) and returns hits grouped per
  repo — addressed repo first — plus a `skipped` list for registry rows that
  no longer resolve. Results deliberately stay grouped (FTS5 rank values are
  not comparable across databases); `scope` cannot combine with
  `cross_repo`. CLI parity: `cortex decision list --cross-repo [--query=…]`
  prints flat rows with a `repo` column (addressed repo first, unreachable
  registry rows noted on stderr) — deliberately lighter than the MCP path:
  it opens only each repo's decisions sidecar, no graph DB or indexed-repo
  requirement.
- **Branch-scoped decision candidates (field-report P4).**
  `decision({action:"candidates", base})` / `cortex decision candidates
  --base=<ref>` scope the manifest to `base..HEAD` commit clusters and
  markdown touched in `base...HEAD` — turning the cold-start seed machinery
  into the warm-path drafting input. Invalid refs error
  (`malformed_input` / `UsageError`) instead of silently returning the
  whole-history manifest.

### Changed

- **suggest-capture hook is now a drafting trigger on merges.** A local
  merge commit (HEAD^2 present, e.g. after `git merge`) turns the
  post-commit nudge into an active warm-path instruction: run branch-scoped
  candidates (`base:"HEAD^1"`), propose `author:"cortex:draft"` drafts
  (proposed-only per `D-vz80`), and present them for one-tap ratification
  via `decision({action:"promote"})`. A `gh pr merge` (remote merge — local
  HEAD unmoved, squash/rebase merges never create a HEAD^2) gets its own
  sync-then-draft instruction anchored to the pre-merge `origin/<default>`
  sha. Ordinary commits keep the original reminder.

### Closed without code (field-report P7 b/c)

- **Tool-description tightening (P7b)** — measured as already done by the
  1.0.0 consolidation (every tool description is a one-liner deferring to
  `docs/mcp-tools.md`). **Lazy-loading the schema long tail (P7c)** —
  obsoleted upstream: Claude Code now defers MCP tool schemas host-side
  (ToolSearch), and no MCP server-side mechanism exists to influence it.
  Todo `T-v9w3` cancelled with rationale.

## [1.8.0] — 2026-07-25

### Added

- **`show` MCP tool — durable stories (show-your-work slice 2b).** New verbs
  `story | advance | get | list | close | delete` beside 2a's `focus`. A
  story is an agent-curated walkthrough — ordered steps of caption + refs —
  minted atomically as an `S-xxxx` entity in the decisions.db sidecar
  (durable across reindex, shared by worktrees/clones), returned with a
  `viewer_url` deep link. `advance` pages every live viewer tab via the 2a
  delivery path (`POST /api/show-advance` → `show.advance` event, live-only,
  reaped with the `show.%` sweep). Steps are 1-based everywhere.
- **Viewer story mode.** Entry via `?story=S-xxxx` deep link, the ⌘K
  palette's new stories group, or a live advance — the viewer never
  auto-opens a story on load. Each step drives the held spotlight (lit refs,
  dimmed rest), animates a camera fit to the step's frames, and pulses
  `emphasis_edges` between frames. Bottom-center story card with title,
  relative age, caption, `‹ n/m ›` paging (arrow keys work), and Esc chain
  placement palette → drawer → story → spotlight → frame focus. **User-wins
  pacing:** a live advance moves the view only while you're following; if
  you paged away, an "agent is on step N →" chip appears and one click
  re-syncs. Decision `D-wn74`.
- **Clickable ref chips on caption cards (`T-bty4`).** Both the focus
  spotlight card and the story card now render their resolved refs as chips —
  frame chips move the camera, decision/todo chips open the drawer — without
  clearing the held spotlight.
- **HTTP contract:** `GET /api/stories`, `GET /api/stories/:id`,
  `POST /api/show-advance` (Zod schemas + generated docs).
- **Skills:** `show-your-work` gains story-authoring guidance;
  `explain-architecture` now always emits its explanation as an
  already-closed story and hands back the `viewer_url`.

### Fixed

- **`T-a1kg`:** the boot-time indexed-project lookup now canonicalizes the
  launch directory, so a server started from a linked worktree resolves its
  project instead of showing "(no projects)".
- **`T-7e5b`:** `show` dispatcher hardening — per-element ref bounds matching
  the endpoint schema, and a default arm for unknown actions.

## [1.7.0] — 2026-07-24

### Added

- **`show` MCP tool — held focus spotlight (show-your-work slice 2a).** A
  `focus` verb holds a spotlight on refs (paths, qualified names, `D-`/`T-`
  ids) in the live viewer: the targeted frames/decisions/todos stay lit while
  everything else dims, with a caption card describing the held state.
  Clears on `Esc`, on a replacing `focus` call, or on `refs: []`. Delivery is
  live-only (no persistence) and gated to the canonical repo, so a stray
  worktree/clone can't paint someone else's viewer. Decision `D-aqt6`
  (spotlight is held presentation state delivered via the existing presence
  transport — explanations can't ride decaying telemetry).
- **Skills:** new `show-your-work` skill (drives the `show` tool while
  narrating a change); `explain-architecture` gains a "spotlight while you
  explain" step so architecture walkthroughs highlight the relevant frames
  live instead of describing them blind.

## [1.6.0] — 2026-07-23

### Added

- **Live presence in the viewer** (show-your-work slice 1): a `PostToolUse`
  hook streams agent activity (files studied/edited, symbols traced,
  decisions consulted) to `POST /api/presence`; sessions render as colored
  avatars traversing the frame map with session-colored heat. Multi-session
  aware (worktrees canonicalize to one project); layers-menu toggle; 30-min
  backfill for late-joining tabs; `presence.activity` events reaped after
  24 h. Epoch-guard hardening on the viewer's frame/backfill/live loaders
  closes a boot-vs-backfill race so late-arriving frames can't stomp a
  since-superseded load. Opt out: `CORTEX_PRESENCE=0`. Decision: `D-zwrt`.
- **Presence visual fidelity — ported 1:1 from the refined v5 prototype.**
  - _Avatar strip + presence-tip._ The toolbar roster is now the prototype
    `.presence` strip: 28px overlapping session-colored avatar rings with the
    claude provider glyph, hover-lift, and a `presence-tip` showing `@handle`
    (workspace) + provider line. Idle sessions dim to neutral grey.
  - _Edge-riding synapses._ A traversal pulse now rides the **actual drawn
    inter-frame edge**'s geometry when one exists between the segment's frame
    pair (prototype `drawSynapses`), falling back to center-to-center only
    when no edge is drawn.
  - _Dot-level cursor approach._ When a session's ref resolves to a file whose
    dot is currently drawn (LOD budget + culling), the cursor targets that
    **dot**, not the frame center; it falls back to frame center when dots are
    shed at low zoom. The cursor itself is the prototype's breathing dot with
    a post-arrival `colorAmount` fade (~3.5 s) from hue to neutral ink.
  - _Two-tier heat (fixes the wide-border storm)._ Presence heat splits into a
    prominent **FLASH** tier applied on arrival (wide session-colored border,
    6 s decay — only the frame a session is on / just reached) and a faint
    **TRAIL** tier applied at event time (thin outline, 90 s decay — the
    reload-backfill trail). Backfill / reduced-motion applies TRAIL only, so a
    reload never lights every touched frame's wide border at once.
## [1.5.1] — 2026-07-12

### Added

- **Viewer camera — pan & zoom.** The graph canvas gains a camera composed as
  a pure post-transform on the fit-to-content view (identity renders exactly
  the previous scene): cursor-anchored wheel zoom (up to 4×), drag-to-pan with
  a 4px threshold that keeps click/dblclick/hover semantics intact, dblclick
  on empty canvas to animate back to fit, and an elastic below-fit overscroll
  that springs home. New engine API: `getCamera()` / `setCamera()` /
  `callbacks.onCameraChange`.
- **Screen-area LOD.** Per-frame dot budgets driven by on-screen frame area
  (`canvas/lod.js`, ~the old 22-dot look at fit on normal frames, fewer on
  squeezed ones — the dense-project fit view finally breathes; all members
  reveal as you zoom), with a deterministic scattered reveal order, per-file
  labels past 64px dot spacing, inter-frame edges receding at high zoom, and
  sub-frame detail shedding during overscroll.
- **Viewport culling + per-tick geometry cache** — large graphs (activator)
  hold ~120fps at fit and deep zoom.
- **Embeddable engine unit.** `adaptProjectData` moved into `canvas/adapt.js`
  (re-exported from `app/data.ts`), and `createEngine` accepts optional
  `isLight` and `storagePrefix` — the `canvas/` modules +
  `app/{entity-store,ws-client}.js` now form a dependency-free unit an
  embedder (Mesh) can vendor. Documented in
  `docs/architecture/viewer-sync-engine.md`.

### Changed

- Frame-member adaptation no longer pre-slices to 22 nodes (`MAX_FRAME_NODES`
  removed); the LOD budget decides draw-time counts.

## [1.5.0] — 2026-07-10

### Added

- **Self-maintaining storage garbage collection.** Three complementary,
  `CORTEX_GC`-gated passes (default on) reap what's provably regenerable and
  archive — never delete — what might be irreplaceable user data:
  - **Reap-after-publish** — a successful `cortex index` / `index_repository`
    now deletes its just-consumed `~/.cache/cortex-indexer/<slug>.db` slug
    cache, guarded by `isReapableSlugCache` (only when the repo's canonical
    `.cortex/db` provably has ≥1 node, or the repo path is gone).
  - **SessionStart current-repo sweep** — the SessionStart hook now runs
    `cortex index sweep`, clearing this repo's slug cache plus stale
    `db.stage-*`/`tmp-ctx_incr_*` staging leftovers (24h age guard).
  - **`cortex doctor` all-stores audit** — `--fix` now reaps regenerable
    copies (slug caches, stale staging, empty `~/.cortex/<repoId>` decision
    dirs) across the whole machine and **archives** (moves, never deletes)
    content-bearing orphan decision dirs to `~/.cortex/_archive/<repoId>/`.
  - New `src/db/store-paths.ts` (centralized cache/store path derivation) and
    `src/db/store-gc.ts` / `src/db/store-gc-audit.ts` (classification
    predicates + reap/archive/sweep + the all-stores audit) back all three.

### Changed

- **`cortex index list`/`delete` now read the TS `Registry`**, not the
  indexer's cache-dir scan — the same authoritative source `cortex doctor`
  and the MCP `list_projects` tool already use, so the CLI no longer surfaces
  phantom `.tmp` corpus entries or diverges from what's actually registered.

### Fixed

- **Eval/corpus indexing leaked slug caches and empty `~/.cortex/<repoId>`
  decision dirs** into the real `~/.cache/cortex-indexer` and `~/.cortex` on
  every ephemeral-clone run. Eval/corpus indexing now runs under a scratch
  `CTX_CACHE_DIR`/`CORTEX_HOME` (`evalIndexerEnv`), stopping the leak at the
  source; the `cortex doctor` audit is the backstop for anything that still
  slips through.

## [1.4.8] — 2026-07-08

### Fixed

- **Plugin MCP server never launched for plugin-install users (T-mskp).** The
  bundled `.mcp.json` wired the server with `${CLAUDE_PLUGIN_ROOT:-$PWD}`, but
  Claude Code neither exports `CLAUDE_PLUGIN_ROOT` into the MCP child's
  environment nor substitutes the defaulted form — it only string-substitutes
  the **exact bare `${CLAUDE_PLUGIN_ROOT}` token**. The expression collapsed to
  `$PWD`, so in any repo other than the cortex checkout the server exec'd a
  nonexistent `<cwd>/bin/cortex-mcp.sh` and died with `MCP error -32000:
  Connection closed`. `.mcp.json` now uses the bare token with a bash `$PWD`
  fallback for the repo's own project-scoped load, and `bin/cortex-mcp.sh`
  self-locates the repo root from `BASH_SOURCE` rather than trusting an env
  var. Decision `D-b2wf`.
- **`better-sqlite3` native binding missing in the plugin cache crashed boot.**
  Some plugin install/update paths copy `node_modules` without rebuilding the
  compiled binding for the platform, so `GraphStore`'s `new Database()` threw
  "Could not locate the bindings file" on startup. `bin/cortex-mcp.sh` now runs
  a stderr-only, non-fatal self-heal that probes the binding and rebuilds it
  once if missing.

## [1.4.7] — 2026-07-08

### Added

- **`cortex doctor` CLI command** — audits the project registry and flags
  (dry-run) or removes (`--fix`) orphan entries (subdirs/worktrees that
  collapse elsewhere) and dead entries (paths that no longer exist).
- Genuinely non-git directories are now readable end-to-end — `resolve()`
  serves a registered non-git project's store instead of throwing.

### Fixed

- **Canonical repo rooting (T-119)** — `index_repository` (MCP handler and
  the `cortex index` CLI) and the read resolver `resolve()` now canonicalize
  any path to its worktree-aware git root before deriving name/db/registry.
  A subdirectory or linked worktree passed to indexing no longer creates an
  orphan sub-project rooted at that path — it collapses to the canonical
  repo root. Built on a new `canonicalRepoPath` helper and unifying
  `resolve-path.ts` on `mainWorktreeRoot`.

### Changed

- `resolve()` no longer throws `NotAGitRepoError` for a subdir/worktree (they
  canonicalize to the repo root); a genuinely non-git, unindexed path now
  yields `RepoNotIndexedError` instead of `NotAGitRepoError`.

## [1.4.6] — 2026-07-08

### Fixed

- **`cortex tour` (and CLI index-state detection) misreported canonically-indexed
  repos as unindexed** — `src/cli/context.ts` carried its own graph-DB resolver
  that only probed the two *legacy* locations (`<repo>/.cortex/graph.db` and the
  `~/.cache/cortex-indexer/<slug>.db` cache). Since the canonical store became
  `<repo>/.cortex/db` (D-2ke5), a repo indexed solely there — the norm — resolved
  to no DB, so `loadContext` returned `unindexed-repo` and `cortex tour` told the
  user to index an already-indexed repo (seen in `../cortex-indexer`). The CLI now
  delegates to `resolveGraphDbForRead`, the single graph-path chokepoint the
  MCP/viewer/code-query paths already share (prefers `.cortex/db`, keeps the legacy
  paths as fallback), removing the divergent second resolver.

## [1.4.5] — 2026-07-07

### Fixed

- **Human-readable record timestamps in the viewer** — decision/todo
  `proposedAt` values rendered as raw ISO strings in the records list, the
  decision drawer, and the todo drawer. A shared `formatRelativeDate` helper
  now shows relative time for recent records (`1 min ago`, `2 days ago`) and
  falls back to an absolute clock (`January 21, 2026 2:34pm`) once the gap
  reaches 3 days. The list still sorts on the raw ISO, so newest-first order is
  unchanged; the drawer provenance drops its awkward `on ` prefix
  (`proposed by @agent · 2 days ago`).

## [1.4.4] — 2026-07-04

### Fixed

- **Light-mode contrast for tinted frames** — the 1.4.2 light-mode contrast
  pass only reached the untinted (neutral) draw path; the layer-lens tint
  branches divided the same light-mode boosts back out of their alpha math, so
  with the layer tint on the layer hues washed out to near-invisible on the
  light page. Light mode now keeps the true layer hue and raises the rest-state
  tint alpha to roughly the old hover level (so the resting frame reads the way
  hovering used to). The untinted (neutral) light-mode frame contrast was eased
  down a notch to match — pure-black borders/ink read heavier per unit alpha
  than the lighter coloured hues, so tint-on and tint-off now sit at the same
  perceived weight. Dark-mode tint is unchanged.
- **Uniform toolbar button height** — the viewer's toolbar controls (project
  switcher, search, records, layers, theme toggle) are now a fixed 28px with
  flex-centered content, so the `◐` theme toggle's taller glyph line box no
  longer left it ~2.5px taller than the text buttons.

## [1.4.3] — 2026-07-04

### Fixed

- **Stale graph reads in `query_graph`/`search_graph`/`get_graph_schema`** —
  the pinned indexer is bumped to
  [cortex-indexer v0.3.1](https://github.com/ruevu/cortex-indexer/releases/tag/v0.3.1),
  whose query routing now honors the `CORTEX_DB` env var Cortex sets per call.
  Previously the C binary always read the shared cache copy
  (`~/.cache/cortex-indexer/<project>.db`), which could be arbitrarily stale
  relative to the repo's canonical `.cortex/db` — queries missed anything
  indexed since the cache was last written. Routing falls back to the cache
  when the env-named DB doesn't contain the requested project, so
  cross-project queries keep working.
- **`n.kind` in Cypher queries** — the indexer's Cypher engine now resolves
  `kind` (the documented NodeSchema property and SQL column name) as an alias
  of the internal `label` field, in both `WHERE` and `RETURN`; it previously
  returned an empty string.
- **Double-wrapped bridged-tool responses** — successful `query_graph`/
  `get_architecture`/`ingest_traces`/`detect_changes` calls returned the
  indexer CLI's MCP envelope re-wrapped inside `content[0].text`;
  `invokeIndexer` now unwraps the envelope so clients get the payload
  directly. This was masked because the success path never executed against
  fixture repos before the routing fix; it also silently broke the
  hotspots-aspect merge and the `index_status` cache fallback.

## [1.4.2] — 2026-07-04

### Added

- **Marginalia "View all" overflow** — a focused frame's decision/todo pill
  columns stop at the frame's bottom edge; overflow folds into a `View all (N)`
  pill that opens the records drawer scoped to that frame (new `onViewAll`
  engine callback, `frameId` on the drawer's list view). The scoped list
  header names the frame and offers a `×` to widen back to all records.

### Changed

- **Edges render as the lowest canvas layer** — frames, nodes, and marginalia
  now draw on top of the connectivity web (marginalia could previously be
  painted over by edges). Light-mode edges use a mid gray at reduced alpha
  instead of near-black, so dense hubs no longer dominate the scene.
- **Light-mode frame contrast raised** — frames get a visible soft-gray fill
  (the old white-on-white fill was invisible on the light page), a stronger
  border floor, and brighter labels/counts.
- **UI buttons speak Geist Sans** — toolbar buttons, drawer nav (back/close),
  and records-list tabs switch from Geist Mono to Sans; Mono stays for
  data/ids.
- **Marginalia pills are width-locked** — long summaries truncate at the end
  (the leading `D-…`/`T-…` id stays visible) so pills never run past the
  viewport.
- **Todo marginalia moved to the frame's left edge** — decisions keep the
  right column, todos get their own left column with the same width, overflow,
  and View-all rules.

### Fixed

- **File-governed decisions now surface at load** — decision file-kind
  `governs` refs fold into the frame-governance rollup at data-adapt time
  (mirroring todos), so their marginalia pills, anchors, and promoted frames
  appear on load instead of only after the first live update; the
  frame-scoped records list resolves open AND closed records through one
  shared membership predicate.

## [1.4.1] — 2026-07-04

### Fixed

- **Command palette accessibility** — the palette panel now carries
  `role="dialog"`/`aria-modal` with a labelled input, traps Tab (modified
  combos like Ctrl/Cmd+Tab stay with the browser), keeps focus pinned to the
  search input so arrow/Enter navigation survives clicks in the results area,
  and restores focus to the opener element on close.
- **Project switcher keyboard support** — the previously mouse-only dropdown
  is now a proper select-only combobox (`role="combobox"` +
  `aria-activedescendant`): ArrowUp/Down open and move the highlight,
  Home/End jump, Enter/Space select, Escape closes without disturbing the
  drawer or canvas focus, and clicks on menu chrome no longer strand the
  menu in a keyboard-dead state.

## [1.4.0] — 2026-07-04

### Added

- **⌘K command palette** — a fuzzy-searched jump-to for frames, files,
  symbols, decisions, and todos, plus quick actions (browse records, switch
  project, toggle layers/theme).
- **File knowledge card in the drawer** — opening a file shows its layer,
  owning frame, fan-in/out, co-change neighbors, symbols, and the
  decisions/todos that govern it.
- **Records list** — a `records` drawer view with all/decisions/todos tabs;
  closed todos are muted to the bottom instead of being hidden.
- **Project switcher** showing the project's real display name and root
  path, not just its slug.
- **Drawer navigation stack with back** — in-drawer links (co-change files,
  connections, decision/todo references) push a new view instead of
  replacing the current one, with a back button to retrace.

### Changed

- **Viewer chrome rebuilt as a Vite + React 18 + TypeScript app** (toolbar,
  drawer, palette, project switcher) around the preserved imperative canvas
  rendering engine, wrapped behind a `createEngine(...)` boundary — the
  canvas draw loop is unchanged.
- **Viewer is served from a committed build** (`src/viewer/dist`); CI gates
  bundle freshness (a rebuild must match the committed output) and
  typechecks the viewer app independently of the server build.

## [1.3.2] — 2026-07-03

### Changed

- **Verbosity/layering cleanup from the 2026-07-03 field report** (net −145 LOC,
  behavior-preserving):
  - **MCP tool layer**: single shared `RepoPathField` + `AlternativeSchema`/
    `ProvenanceSchema` (`src/mcp-server/tools/shared-fields.ts`, was copy-pasted
    across 9 modules) and a shared `execAction()` catch/normalize wrapper
    applied to 12 verbatim handlers (handlers with materially different catch
    logic keep their own).
  - **Layering**: the pure viewer-layout math moved out of `src/mcp-server/`
    into `src/frame-extraction/positioning/` (`floating-placement`,
    `frame-layout`, `frame-map`, `frame-pair-rollup`, `frame-flow-rollup`,
    `aggregate-ties`, `aggregate-positioning`) — consumed only by the HTTP
    viewer routes and depending entirely on frame-extraction internals.
  - **Entity stores**: one canonical `toDecision` mapper (`src/decisions/map.ts`,
    was three byte-identical copies); `classifyTarget()` passthrough inlined.

### Removed

- Dead code: `src/connectors/types.ts` (Phase-2 stub, zero importers), the
  viewer's no-op `findRecentToucher()` stub, and the inert `.card-scrim`
  CSS/HTML/JS remnants.

## [1.3.1] — 2026-07-03

### Fixed

- **Decision/todo `update` is now atomic** (field report 2026-07-03 §3). Link
  replacement in `DecisionService`/`TodoService` deleted old GOVERNS/REFERENCES
  links and inserted replacements as separate statements — a crash mid-update
  could leave an entity with a half-replaced governance set (the contract
  briefing, reconciliation, and `why` all key off). The record patch and both
  link-replacement passes now land in one `db.transaction()` (nested passes are
  savepoints), with fault-injection tests covering rollback of removals,
  partial inserts, and the record patch.
- **CI can no longer silently skip the binary-backed MCP-contract suites.**
  `tests/mcp-contract/globalSetup.ts` now throws under CI (`CI` set and not
  `"false"`) when `bin/cortex-indexer` is missing, instead of setting the
  skip flag — a missing binary previously skipped 3 suites while the run
  reported green (the fetch step gates the common path; this closes the rest).

## [1.3.0] — 2026-07-03

### Added

- **Architecture hotspots — a `computeHotspots` primitive ranking source
  modules by a composite `score` (0–100)** blending three max-normalized,
  weighted-summed signals: external inbound fan-in (`in_edges` — distinct
  CALLS/IMPORTS callers from outside the module, dependency risk),
  `governing_decisions` (distinct active decisions governing refs in the module),
  and `open_todos` (distinct non-terminal todos governing refs in the module).
  Weights default to equal and are caller-tunable. `nodes` is a display
  annotation only, not scored. Deterministic, computed TS-side against the graph
  store — no indexer round-trip. Surfaces both *dependency* hotspots (much
  depends on it) and *attention* hotspots (much governance / open work lives
  there), bridging the global `get_architecture` histogram and per-symbol
  `blastRadius`.
- **`get_architecture(aspects=["hotspots"])`** — new aspect returning
  `{ project, hotspots: HotspotArea[] }`. When combined with other aspects
  (e.g. `["all", "hotspots"]`), the indexer-routed payload for the other
  aspects is merged with `hotspots` rather than dropped; `hotspots`-only
  calls skip the indexer round-trip entirely.
- **`cortex code arch --hotspots`** — prints the ranked hotspot table.
  **`cortex code arch --headline`** — prints the bounded (≤8-line) onboarding
  headline (scale + top hotspots + entrypoints), or nothing on an empty
  graph.
- **Sentinel-gated SessionStart onboarding headline.** `hooks/check-index.sh`
  emits the headline once per session — gated by a session-id sentinel
  (`<repo>/.cortex/.oriented`) so it fires on a genuinely new session but not
  on resume/compact — inside the existing `CORTEX_BRIEF` block. Set
  `CORTEX_ONBOARD=0` to disable it.

## [1.2.6] — 2026-07-02

### Changed

- **Design deliberation moved out of the public tree into private `.superpowers/`.**
  The `docs/superpowers/` plans + specs (raw brainstorming/deliberation) are no
  longer tracked. The one in-flight topic (reflex layer) was consolidated into a
  single private `.superpowers/reflex-layer.md`; all shipped topics were dropped
  (their record lives in this CHANGELOG, the architecture docs, and decisions).

### Added

- **Architecture-doc coverage for shipped subsystems that only lived in deleted
  specs.** `docs/architecture/frame-extraction.md` gains a consolidated
  "Frame ranking, layout & layers" section (ranker formula/budget, deterministic
  d3-force layout, HDBSCAN `min_samples` tuning, label-quality F1, the six-layer
  agreement-based taxonomy + kind-weight table, earnable-domain, diversity
  selection, and the "import graph is the wrong signal" negative result).
  `docs/architecture/graph-storage.md` gains a "Per-call repo routing
  (RepoContext)" subsection and a "why not `backup()`/`VACUUM INTO`" page-size
  note. `docs/architecture/decisions-storage.md` gains ID-scheme, Reconciliation,
  TODO-entity, and Schema-migrations subsections (and the stale `-- UUID` schema
  comment is corrected).

### Fixed

- **Repointed tracked references off the removed specs onto active docs** — five
  source-comment citations (`src/db/resolve-path.ts`, `src/events/types.ts`,
  `src/frame-extraction/frame-kind.ts`, `src/mcp-server/frame-flow-rollup.ts`,
  `src/mcp-server/repo-context.ts`), `CLAUDE.md`, `HANDOFF.md` (also de-staled:
  reflex Plan 2 shipped in 1.2.3), several architecture docs, and six CHANGELOG
  links now point at architecture docs. Seven stale decision governs/reference
  links to the removed spec paths were dropped from the durable decisions store.

## [1.2.5] — 2026-07-02

### Added

- **Reactive read-path sync engine — the viewer adapts live, no reload.**
  Decision and TODO changes now stream to the frames viewer as **projection
  deltas** over `/ws` and the canvas updates in place:
  - **`todo.*` events**: `TodoService` write paths (propose / update /
    transition / link) now emit events, closing the last silent write path.
  - **Projection channel**: a server-side deriver maps each event to the
    entity's full adapted shape (the same `buildAdaptedDecision` /
    `buildAdaptedTodo` that serve `/api/decisions` and `/api/todos` — one
    adapter, two transports), keyed by the source event's ULID (the sync
    cursor). New `projection` / `catchup` / `catchup_result` WS messages;
    `hello` now carries `head_ulid`.
  - **Catch-up protocol**: reconnecting clients replay deltas past their
    cursor (window: 500) or fall back to a snapshot; deltas are derived at
    read time, so replay is state-converging and overlap is harmless.
  - **Client reactive store** (`src/viewer/store.js`): id-keyed entity maps
    with identity-stable objects, coalesced rAF flush (a burst of deltas is
    one repaint), and silent catch-up (no stale animations after a wake).
  - **Live change treatments** (`src/viewer/live-effects.js`): the v5
    prototype's live-activity grammar, pulse-free — outline→fill births,
    synapse leader fires + draining halos on update, drain-to-outline
    removals, frame-border heat residue, and presence pills (agent `✳` on
    `#60a5fa`, user base-white) with attribution always on — one pill per
    actor, riding the latest change, so bursts don't stack pills.
  - **Sync indicator**: quiet toolbar `live / syncing / offline` state,
    shown for the server-bound project.
- **Architecture page**: [`docs/architecture/viewer-sync-engine.md`](docs/architecture/viewer-sync-engine.md),
  cross-linked from `graph-ui.md`.

## [1.2.4] — 2026-07-01

### Fixed

- **Viewer: ghost marginalia made decision nodes light up on hover far from the
  cursor.** After focusing a frame and unfocusing it, `computeFocusProgress`
  never dropped the from-state, so the defocused frame's marginalia pills kept
  rendering at alpha 0 on every frame — invisible, but still registering hover
  and click hit rects. Hovering that empty strip expanded the decision's
  floating dot pill and leader lines anywhere on the canvas, and clicking empty
  space opened its drawer. The from-state is now cleared the moment the focus
  transition completes, and `drawMarginaliaForFrame` skips fully-faded pills so
  invisible marginalia can never register hit rects.

## [1.2.3] — 2026-07-01

### Added

- **Edit-time block-once backstop (reflex layer, Plan 2).** A `PreToolUse`
  hook (`hooks/brief-edit.sh`, on `Edit`/`Write`/`MultiEdit`) now catches the
  case where you edit a *gated* file (governed by an active decision, or with a
  blast radius above `CORTEX_BRIEF_FANOUT`) **without having studied it first**.
  On the first such edit it denies once with the same briefing headline
  `cortex brief` produces — naming the governing decision, its verdict, and the
  caller count — then records the file so a re-issue proceeds. Studying the file
  in the same session (`get_code_snippet`/`trace_path`) disarms the backstop:
  study-time enrichment records both the studied qualified-name **and its file
  path** in a session **briefed-ledger** (`.cortex/.briefed`), which the hook
  keys on. A `cortex brief --build-gate-cache` step (run at SessionStart)
  precomputes the gated-path set (`.cortex/.brief-gate-cache`) so the hook
  answers most edits with no CLI spawn. Gated-path selection is **active-only**
  (superseded decisions never gate).

### Notes

- Additive and degrade-safe: the hook exits **allow** on any failure (missing
  `jq`, unresolvable CLI, empty payload, non-edit tool) and is gated off with
  `CORTEX_BRIEF=0` (whole reflex layer) or `CORTEX_BRIEF_BLOCK=0` (backstop
  only). It intervenes at most once per file per session — silence by default.
  The SessionStart onboarding headline remains deferred to reflex-layer Plan 3.

## [1.2.2] — 2026-06-27

### Added

- **Study-time pre-edit briefing (reflex layer, Plan 1).** `get_code_snippet`
  and `trace_path` now carry a **briefing headline** when the fetched symbol is
  *gated* — governed by an active decision, or with a blast radius above
  `CORTEX_BRIEF_FANOUT` (default 12). The headline names the governing decision
  and its reconciliation verdict, the caller count, and points to `context_pack`
  for the full body; a `partial`/`drift`/`unreconciled` verdict flags the area as
  drifting before you edit. The same briefing is available on demand via the new
  `cortex brief <path-or-qn>` CLI command. Built as a shared `composeBriefing`
  keystone surfaced through an `attachBriefing` enricher wired into the central
  `registerTool` wrapper (mirroring the freshness signal via a `briefAware`
  flag) plus the CLI. Gate off with `CORTEX_BRIEF=0`. Briefs only on
  **active** decisions and surfaces the **worst** reconciliation verdict among
  those governing a target (`drift` > `partial` > `unreconciled` > `match`), so a
  superseded decision never drives a briefing and a drifting one is never masked
  by a clean one.

### Notes

- Additive and degrade-safe: the enricher never alters a tool's structured
  payload and never throws (any failure returns the result unchanged). The
  edit-time block-once backstop and the SessionStart onboarding headline are
  deferred to reflex-layer Plans 2 and 3.

## [1.2.1] — 2026-06-27

### Added

- **Durable-store migration runner.** The primitives DB
  (`~/.cortex/<repoId>/decisions.db`) now converges through a single,
  name-tracked migration runner (`src/db/migrate.ts`) instead of flag-gated
  self-heal scattered across store-openers. Applied migrations are recorded by
  **name** in a `_cortex_migrations` ledger (the simonw/sqlite-migrate pattern,
  not `PRAGMA user_version`), so the scheme is safe across parallel branches and
  append-only. A store carrying a migration name this binary doesn't recognize
  (written by a newer Cortex) is **hard-refused** — `MigrationError` →
  CLI exit 4 — rather than silently misread. `openDecisionsDb` is the single
  chokepoint: ensure schema → relocate legacy → snapshot-if-pending-and-non-empty
  → run migrations → restore-on-failure. The one existing data migration
  (legacy UUID → `D-` short ids) becomes the first ledger entry; its scattered
  call sites are removed. (Decision `D-b0kp`, TODO `T-21`.)
- **Pre-migration snapshots.** Before applying a pending migration to a
  non-empty store, the runner takes a consistent `VACUUM INTO` snapshot under
  `<storeDir>/backups/` (retaining the last 3) and restores from it if the
  migration throws — so a failed upgrade never leaves a half-migrated store.

### Fixed

- **Graph-import decision ids stay canonical.** With the id migration moved into
  the open-time runner, the legacy graph→sidecar import path
  (`migrateDecisionsFromGraphDb`, which inserts UUID-keyed rows *after* the
  runner has already recorded the id migration) would have left those imported
  decisions un-converted. The import path now force-re-runs the id converter
  when it actually imports rows, keeping all decision ids in `D-` short form.
- **`MigrationError` CLI hint is now kind-specific.** `store-too-new` advises
  upgrading the plugin; `migration-failed` (where the store was already restored
  from its snapshot) advises re-running and reporting, instead of the misleading
  "upgrade the plugin".

## [1.2.0] — 2026-06-27

### Added

- **`cortex todo` CLI namespace.** The TODO primitive (storage + MCP `todo`
  tool + `/api/todos`, shipped in 1.0.0/1.1.1) is now driveable from the
  terminal at full parity with the MCP tool: `list`, `show`, `search`,
  `propose`, `update`, `transition`, `link`. The prose-heavy `propose` and
  `update` open `$EDITOR` (git-commit style) when run without inline flags —
  the buffer's first non-comment line is the summary, the rest the
  description; an empty summary aborts; a non-interactive context (no TTY)
  requires the summary inline instead. Link fields (`--governs`,
  `--spawns-from`, `--blocked-by`) stay flags. `todo link` validates
  `--relation` against the five relation types. New `src/cli/editor.ts`
  (`openEditor`) is a small reusable editor helper (aborts on a signal-killed
  editor). Wired into `cortex --help` / `cortex todo --help`.

### Fixed

- **`cortex decision` now reads the live durable decisions store.** The
  `decision` CLI's `openService` opened the stale legacy in-repo
  `.cortex/decisions.db`, while the MCP server (and the new `todo` CLI) use
  the durable `~/.cortex/<repoId>/decisions.db` via `resolveDecisionsDbPath`.
  The CLI is repointed to the live store, so `cortex decision list`/`show`/etc.
  see the same decisions the MCP tools write. (`rehome` was already correct and
  is unchanged.)

## [1.1.3] — 2026-06-27

### Changed

- **Aggregate dots are calmer and reveal detail on hover.** Dots are a uniform
  size (no longer scaled by `member_count`); the title + file count are hidden by
  default and shown only on hover, using the **same hover pill** as the file /
  decision / todo node dots (the pill chrome is now a shared `renderInfoPill`).
- **Decision / TODO node labels show only the sequenced id** (`D-<seq>` /
  `T-<seq>`) — the title was redundant with the focused-frame marginalia. The
  **canonical id** (e.g. `D-p8bg`) is now surfaced in the record card's metadata
  line.
- **Hovering a decision/TODO highlights its connection edges** — the leader lines
  from the floating dot AND from its marginalia pill to the nodes it governs
  brighten together (plus decision→child-TODO leaders). The highlight **persists
  while that record's drawer is open**, so the connection stays visible without
  holding the hover.

### Fixed

- **Frames viewer is now visually centered (fit-to-content), and auxiliary items
  ring the cloud instead of sitting inside it.** The viewer used to map the fixed
  1000×800 virtual stage edge-to-edge onto the canvas, so any layout imbalance —
  the residual left/right lean, bottom-heaviness — showed directly, and the prior
  server-side recenter (`D-vmhy`) only balanced the *ambient* cloud, never the
  satellites/aggregates that actually skewed the picture. Two changes:
  - **Viewer fit-to-content centering** (`src/viewer/viewer.js`): a new
    `computeViewTransform` centers the frames' **area-weighted center of mass**
    in the canvas (both axes) and scales to fit the frame extent (capped at 1 so
    sparse graphs aren't magnified, floored so a tiny canvas can't invert the
    scene), with extra top headroom for frame labels. It centers the *mass*, not
    the bounding-box center, so a few sparse outliers can't skew the framing; the
    small auxiliary aggregate dots annotate the cloud and don't drive the fit
    (they're clamped on-canvas so they stay visible). Baked into the shared
    px-mapping (`framePxBase`, `drawAggregates`) so hit-testing, tooltips, and
    focus mode stay consistent. The frame mass now sits at the canvas center
    (measured within ~12px on the cortex project) regardless of layout lean, and
    re-centers on resize.
  - **Cloud keep-out** (`src/mcp-server/floating-placement.ts`): `ambientCloud` +
    `pushOutsideCloud` push any non-ambient frame or aggregate whose gravity
    centroid landed inside the ambient cloud out to the cloud's outskirts before
    separation, so auxiliaries never sit in the cloud's visual middle. The
    keep-out is an **axis-aware box** (per-axis half-extents), not a single
    radius: a uniform radius is sized by the furthest frame in any direction, so
    an item pushed along the cloud's short axis (e.g. straight up when the spread
    is sideways) got flung far past the cloud into empty space; bounding the push
    per-axis keeps each auxiliary hugging the cloud in its own direction. Pure
    and deterministic (no trig). Decision `D-p8bg`.

## [1.1.2] — 2026-06-26

### Fixed

- **Frames viewer no longer leans left/right (deterministic horizontal recenter).**
  The default layer-adjacency (stratify) layout replaces d3 `forceCenter` with a
  weak `forceX` so the vertical sink force owns the y-axis — but `forceX` never
  recenters the cloud's mean, so the equilibrium could settle off-center and read
  as a left/right "lean" that varied per layout seed. After the simulation, the
  ambient frame cloud is now translated on x so its bounding box is centered on
  the stage. Applied **only** in the stratify path, so the `CORTEX_LAYER_LAYOUT=0`
  path stays byte-identical to pre-slice output. Decision `D-vmhy`. (Separate,
  not addressed here: any change to a frame's id/label/member-count reseeds the
  layout and reshuffles it — force-directed layout is chaotic w.r.t. input
  changes; deferred.)

## [1.1.1] — 2026-06-26

### Added

- **TODO viewer slice — TODO entities now render on the frames canvas.** The
  TODO entity foundation shipped in 1.0.0 (storage + tools + `/api/todos`
  contract) but TODOs were invisible on the canvas; this renders them, mirroring
  the decision pipeline:
  - Ambient yellow TODO dots (open = solid yellow, blocked = yellow + amber
    ring, in-progress = yellow base; done/cancelled excluded from the canvas),
    with hover pills (`T-NN · summary`).
  - TODO marginalia pills stacked beside decision pills on the focused frame,
    with leader lines to anchor dots.
  - Decision → TODO leader lines for `spawnsFrom` children when a decision is
    selected.
  - A TODO record drawer (reusing the decision-card chrome) with in-place
    decision ↔ TODO ref-pill pivoting, and a new **Tasks** section on the
    decision drawer listing its `spawnsFrom` children.
- **Unified layers menu.** The viewer's `layers` menu is now one flat list of
  toggleable layers — **frames / decisions / todos / layer tint** (with the
  six-tier architectural legend nested under the tint toggle) — each persisted to
  `localStorage`. Hiding `frames` suppresses only the box chrome; file dots,
  edges, and layout are untouched, so decisions and TODOs stay anchorable.

### Fixed

- **GOVERNS qualified-name classification (decisions + todos).** A real
  qualified name (`dir/file.ts::sym`, which always contains `/`) was
  misclassified as a `path` and silently dropped by `resolveGovernsRef`. Both
  the decisions and todos services now share a `classifyGovernsTarget` helper
  (`src/shared/classify-ref.ts`) that checks the `::` marker before `/`.

## [1.1.0] — 2026-06-25

### Added

- **Visual polish for the `cortex` CLI.** A new zero-dependency styling layer
  (`src/cli/style.ts`) brings color and glyphs to interactive output:
  - **Tables/lists** (`code find`/`search`/`where`/`calls`, `index list`,
    `schema`): bold-cyan headers with a dim rule, dimmed secondary columns
    (`file_path`/`kind`/`depth`/`line`), and cell truncation sized to the
    terminal.
  - **Errors**: a red `✗` label and a dim `→` hint line.
  - **Help** (`--help`, per-namespace, per-command): bold headings, cyan
    command names, green example commands.
  - **Progress spinner** for `cortex index` — an animated braille spinner on
    stderr while the indexer runs (the indexer call moved from sync to async
    `execFile` so the spinner can animate), resolving to `✓ indexed <project>`.
- **`--color=always` / `--color=never` / `--no-color` flags**, plus the
  `NO_COLOR`, `CORTEX_NO_COLOR`, `CORTEX_COLOR`, and `CORTEX_ASCII` environment
  gates. Color auto-detects an interactive TTY otherwise.

### Notes

- **Non-interactive output is unchanged.** When the target stream isn't a TTY
  (pipes, redirection, `--format json`/`plain`, `NO_COLOR`), output contains
  zero ANSI bytes and is byte-for-byte identical to before — machine consumers
  and scripts are unaffected. A non-UTF-8 locale falls back to ASCII glyphs.

## [1.0.3] — 2026-06-25

### Fixed

- **CLI no longer runs stale compiled code after a pull.** `bin/cortex` prefers a
  compiled `dist/` over `src/` when present, but `dist/` is a gitignored local
  artifact that `git pull` never rebuilt — so `cortex index` silently ran
  out-of-date code (e.g. the 1.0.2 `cluster:N` label recovery didn't reach the
  CLI until a manual `npm run build`). Added committed git hooks
  (`.githooks/post-merge`, `post-checkout`) that rebuild `dist/` after a ref move
  **only when** `dist/` already exists and compiled inputs (`src/`, `tsconfig*`,
  `package.json`) actually changed; wired via `core.hooksPath` from `postinstall`
  (`scripts/install-git-hooks.mjs`, guarded to git work trees, best-effort). When
  `dist/` is absent the CLI already falls back to `tsx src/` (always current), so
  the hook is a no-op there.

## [1.0.2] — 2026-06-25

### Changed

- **`cluster:N` label recovery** — the frame labeler no longer drops straight to
  the opaque `cluster:N` after its strict passes. Three deterministic recovery
  steps run first: (1) a directory-aware short-token rule (a 2-char token that
  names a real subsystem directory like `ws`/`io`/`db` is eligible; 1-char and
  filename-stem tokens stay rejected); (2) a last-resort relaxed pass that
  accepts the best TF-IDF top-token at a 0.3 salience floor, allowing soft
  generics (`index`/`meta`/`ids`) but never route-params, dynamic segments,
  repo-ubiquitous terms, or org-root/layout conventions; (3) an honest directory
  descriptor (dominant informative dir(s) shared by 2+ members, e.g.
  `decisions/todos` — no file count) before the `cluster:N` floor. On cortex this
  takes opaque `cluster:N` labels from 5 to 0 (real labels: `ws`, `allocator`,
  `todos`, `graph/capture`, …); measured ≤2 on the OO corpus repos with no
  garbage labels across TS/Python/Go.

## [1.0.1] — 2026-06-24

### Added

- **Class-hierarchy affinity clustering signal** — files whose classes share an
  in-repo (domain) base class are pulled together during frame clustering
  (deterministic, gated by `CORTEX_FRAME_HIERARCHY`, γ=0.3; a modest OO-only
  frame-quality lift; inert on functional repos).

### Removed

- Embedding-signal spike code removed (negative result evaluated and discarded).
  Code embeddings collapsed files into unnameable mega-blobs (96% of pairs within
  0.05 cosine distance); no dense AND topical graph signal was found. See
  `docs/research/2026-06-24-embedding-cluster-signal.md` for the full write-up.

## [1.0.0] — 2026-06-24

> **Breaking release.** The MCP primitive tool surface is consolidated from 17
> separately-named tools into 3 action-dispatched tools (`decision` / `pr` /
> `todo`). Old tool names are removed (clean break). External MCP consumers
> (e.g. mesh) must migrate per the table below. The HTTP API contract is
> unaffected (still `version: 1`; `/api/todos` is purely additive).

### Added

- **TODO entity** — storage layer, `todo` MCP tool (action-dispatched: `propose` /
  `get` / `list` / `search` / `update` / `link` / `transition`), `/api/todos`
  HTTP endpoint, and `AdaptedTodo` contract. TODOs live in the durable decisions
  sidecar alongside decisions, linked to code and decisions via the same
  qualified-name / file-path edges.

### Changed

- **Consolidated 17 decision / PR tools into 3 action-dispatched tools.**
  `decision`, `pr`, and `todo` replace the 17 separately-named tools. Every
  caller passes `action` to select the operation; all other parameters are
  unchanged. See the Migration table below.

### Removed

- Individual tool names `create_decision`, `update_decision`, `delete_decision`,
  `get_decision`, `search_decisions`, `why_was_this_built`, `decision_candidates`,
  `link_decision`, `promote_decision`, `propose_decision`, `supersede_decision`,
  `record_reconciliation`, `pending_reconciliations`, `open_pr`, `add_pr_touch`,
  `merge_pr`, `get_pr` — all removed from the MCP surface; replaced by the
  `decision` / `pr` / `todo` dispatchers below.

### Migration

| Old tool name | New call form |
|---|---|
| `create_decision(…)` | `decision({action:"create", …})` |
| `update_decision({id, …})` | `decision({action:"update", id, …})` |
| `delete_decision({id})` | `decision({action:"delete", id})` |
| `get_decision({id})` | `decision({action:"get", id})` |
| `search_decisions({query, …})` | `decision({action:"search", query, …})` |
| `why_was_this_built({qualified_name})` | `decision({action:"why", qualified_name})` ⚠️ external consumers (e.g. mesh) must update |
| `decision_candidates({…})` | `decision({action:"candidates", …})` |
| `link_decision({decision_id, target, …})` | `decision({action:"link", decision_id, target, …})` |
| `promote_decision({id, tier})` | `decision({action:"promote", id, tier})` |
| `propose_decision(…)` | `decision({action:"propose", …})` |
| `supersede_decision({old_decision_id, …})` | `decision({action:"supersede", old_decision_id, …})` |
| `record_reconciliation({decision_id, verdict, …})` | `decision({action:"reconcile", decision_id, verdict, …})` |
| `pending_reconciliations({…})` | `decision({action:"pending", …})` |
| `open_pr({title, author, …})` | `pr({action:"open", title, author, …})` |
| `add_pr_touch({pr_number, …, action:"added"\|"modified"})` | `pr({action:"touch", pr_number, …, change:"added"\|"modified"})` — inner field renamed `action`→`change` |
| `merge_pr({pr_number})` | `pr({action:"merge", pr_number})` |
| `get_pr({pr_number})` | `pr({action:"get", pr_number})` |

## [0.9.0] — 2026-06-16

### Added

- **Versioned, Zod-enforced HTTP contract for the viewer endpoints (P6).** The
  seven viewer endpoints plus new `GET /api/health` and `GET /api/freshness` are
  now a versioned contract (contract `version: 1`, decoupled from the package
  semver). One Zod schema per response in
  [`src/mcp-server/api-schemas.ts`](src/mcp-server/api-schemas.ts) is the single
  source of truth: it validates at runtime, derives the TS type via `z.infer`, and
  generates the committed JSON Schema docs under [`docs/api/`](docs/api/) (via
  [`scripts/gen-api-schemas.ts`](scripts/gen-api-schemas.ts), `npm run gen:api-schemas`),
  guarded by a byte-identity drift test. A `respond()` chokepoint
  ([`src/mcp-server/api-respond.ts`](src/mcp-server/api-respond.ts)) validates every
  payload (throw in test/CI or under `CORTEX_API_STRICT=1`, else log-and-send) and
  stamps the version/freshness/ETag headers. Decision `D-tszm`;
  [design](docs/architecture/http-api-contract.md).
- **Freshness over HTTP** — a two-signal model: an `ETag` derived from the index
  baseline drives `If-None-Match` → `304` conditional revalidation on the data
  endpoints, while an `X-Cortex-Freshness` header + a lightweight `GET /api/freshness`
  carry the live staleness verdict (reusing `freshnessForContext`). Lets a consumer
  (Mesh) replace its blind TTL cache with verdict-keyed revalidation.
- **HTTP hardening, env-gated and inert by default** — loopback-default bind
  (`CORTEX_BIND_HOST`), GET/HEAD method gate, CORS origin allowlist
  (`CORTEX_CORS_ORIGINS`), opt-in constant-time bearer auth (`CORTEX_API_TOKEN`,
  `/api/health` exempt), traversal-safe static serving, security headers
  (CSP / `X-Frame-Options` / `nosniff` / `Referrer-Policy`), oversized-request-target
  → `414`, and request/headers timeouts. The CSP permits the viewer's Geist web
  fonts while keeping `script-src 'self'`.

### Changed

- All viewer endpoint responses now carry a top-level `version` field (additive —
  Mesh M1's existing reads are unaffected); `GET /api/decisions/:id` is wrapped as
  `{ version, decision }`. The viewer HTTP server now binds `127.0.0.1` by default
  (was all interfaces).
- The hand-written `AdaptedDecision` / `GovernsRef` / `FileEdge` TypeScript
  interfaces are now derived from the Zod schemas via `z.infer` (single source of
  truth). New env vars: `CORTEX_BIND_HOST`, `CORTEX_API_TOKEN`, `CORTEX_CORS_ORIGINS`,
  `CORTEX_API_STRICT`.

## [0.8.24] — 2026-06-16

### Fixed

- **Floating frames/aggregates no longer overlap each other or ambient frames.**
  0.8.23 positioned each satellite independently (`repelFromBoxes` against ambient
  boxes only), so co-anchored satellites resolved to the same centroid and
  **stacked** — and pushing one off an ambient frame could drop it onto another.
  Placement now runs through `separateMovables` in
  [`src/mcp-server/floating-placement.ts`](src/mcp-server/floating-placement.ts):
  a deterministic **greedy free-slot** placer that keeps a satellite's seed if
  free, else takes the nearest unoccupied spot found by scanning outward in
  expanding integer grid rings (no trig → cross-platform deterministic), treating
  ambient frames **and already-placed satellites** as occupied. The "frames never
  sit on top of each other" invariant now holds by construction whenever the
  stage has room (a force-relaxation approach was tried first and rejected — it
  deadlocked in dense ambient clusters). New tests assert zero satellite/ambient
  and satellite/satellite overlap, plus determinism and the saturated-stage
  fallback. (Known follow-up: aggregate dots and non-ambient frames are placed in
  separate endpoints, so a dot can still land on a satellite frame — a dot can
  overlap a box across the two passes; not addressed here.)

## [0.8.23] — 2026-06-16

### Added

- **Floating-entity placement (taxonomy layout slice, part 2)** — non-ambient
  frames and auxiliary aggregates are now positioned by a deterministic
  server-side **gravity centroid** near the ambient frames they relate to,
  replacing the viewer's two fixed strips. A new pure module
  [`src/mcp-server/floating-placement.ts`](src/mcp-server/floating-placement.ts)
  runs *after* the (unchanged, byte-identical) ambient force-sim: each
  non-ambient frame settles at the pair-weighted centroid of the ambient frames
  it connects to (`rollupFramePairs`), and each aggregate via an
  **edge → path → margin** tie cascade ([`src/mcp-server/aggregate-ties.ts`](src/mcp-server/aggregate-ties.ts):
  CALLS/USAGE/IMPORTS edges to frames, else shared directory ancestry, else a
  de-emphasized margin slot), with one-directional frame-repulsion so a satellite
  never lands inside an unrelated frame. The placement pass depends only on the
  final ambient positions + ties — never on *how* those positions were produced —
  so a future network/layered layout mode composes on top unchanged. Positions
  are emitted in `/api/frames` (non-ambient frames) and `/api/aggregates`
  (positioned aggregates); the viewer renders satellites at those positions,
  visually de-emphasized.
  [Design](docs/architecture/graph-ui.md).

### Changed

- **The viewer's two fixed strips are gone** — the auxiliary-aggregate bottom
  strip and the decision-governed-frame top strip are replaced by the
  gravity-centroid placement above. Governance *selection* stays client-side
  (the viewer still chooses which non-ambient frames to render from
  `FRAME_GOVERNANCE`), but their *position* now comes from the server. This
  **supersedes the `D-xwxj` governed-frame promotion stopgap**.

## [0.8.22] — 2026-06-16

### Changed

- **Layer-adjacency layout force is now ON by default** (taxonomy layout slice,
  the default-on flip). `CORTEX_LAYER_LAYOUT` is now an **opt-out**: set it to
  `"0"` to restore the pre-slice `forceCenter` layout (positions byte-identical
  to the unstratified base). Backs the positive corpus observe verdict (decision
  `D-marq`): across the eval-layers corpus, every successful repo stratifies
  positively on Spearman(y, sink) — mean ≈ 0.77, median ≈ 0.74, range 0.51–0.95
  (vueuse 0.95, TanStack/table 0.95, trpc 0.83, rubygems 0.78, cortex 0.74,
  saleor 0.72, peft 0.71, click 0.70, anthill 0.58, nuxt/ui 0.51), with no
  negative or near-zero result on any archetype (vue/react/ts-monorepo/nuxt/
  go/python/django/rails). The metric under-states the real effect (it uses
  `0.5` for flowless frames where the layout uses per-layer `NOMINAL_SINK`). The
  layout force and its mechanism shipped in 0.8.21; this release only flips the
  default. Gate 0 confirmed a clean default-on render on cortex (vertical spread
  y 118→593 over an 800-tall stage, ceremony at the substrate, zero console
  errors).

## [0.8.21] — 2026-06-16

### Added

- **Layer-adjacency layout force (taxonomy layout slice, part 1)** — a vertical
  stratification force in [`src/mcp-server/frame-layout.ts`](src/mcp-server/frame-layout.ts):
  ambient frames settle into a surface→substrate slice (sources high, sinks low)
  via a new `forceY(yTarget(sink))` on the existing d3-force base (pair-link
  clustering, charge, collide/AABB tail unchanged). The position is **measured**,
  not categorical — each frame's target `y` comes from its sink ratio
  `fanIn/(fanIn+fanOut)` (the same flow signal the classifier uses), with a
  per-layer `NOMINAL_SINK` fallback only for flowless frames. The layout module
  stays layer-agnostic (it receives a plain `sink` number); `frame-map.ts`
  computes the effective sink and reads the flag. Gated behind
  `CORTEX_LAYER_LAYOUT`, **default off** (inert — positions byte-identical when
  off, golden-tested; `forceCenter` is swapped for a horizontal-only `forceX`
  only when stratifying). `eval-layers` gained a Spearman(y, sink) stratification
  metric for the observe pass. Decision `D-marq`; relates to `D-wvsz` / `D-g4qb`.
  [Design](docs/architecture/graph-ui.md).
  Floating-entity placement (replacing the fixed bottom strip; subsuming the
  `D-xwxj` governed-frame promotion) is a separate follow-on slice.

## [0.8.20] — 2026-06-15

### Changed

- **Layer-diversity ambient selection is now ON by default** (taxonomy slice 3b,
  the default-on flip). `CORTEX_LAYER_DIVERSITY` is now an **opt-out**: set it to
  `"0"` to restore the kind-weighted-only ambient set (the ranker's top-budget).
  Backs the positive corpus observe verdict (decision `D-wvsz`): across the
  eval-layers corpus, diversity collapses redundant interface frames and surfaces
  domain/data on interface-heavy repos (vueuse interface 7→4 / data 1→3, nuxt/ui
  2 layers → 5, saleor interface 7→3 +data, rubygems re-surfaces a domain frame),
  with the ceremony cap holding everywhere (≤1), no junk promoted on coverage
  alone (the `0.5×` floor), and no churn on already-diverse/tiny repos. The
  diversity selector and its mechanism shipped in 0.8.19; this release only flips
  the default. Gate 0 confirmed a clean default-on render on cortex.

## [0.8.19] — 2026-06-15

### Added

- **Layer-diversity ambient selection (taxonomy step 3b)** — the `× diversity`
  term of the frame-ranking formula. A new pure module
  [`src/frame-extraction/frame-diversity.ts`](src/frame-extraction/frame-diversity.ts)
  (`selectAmbientByDiversity`) makes the viewer's ambient frame-set selection
  layer-aware via a deterministic two-phase greedy: Phase 1 fills the budget by
  effective score `score × DECAY^k` (geometric repeat-decay, `DECAY=0.6`) with a
  ceremony cap (≤1, relaxed only to avoid an empty canvas); Phase 2 does
  **bounded coverage repair** — guarantees ≥1 of domain/interface/data when the
  repo has them by promoting the missing layer's best frame over the weakest
  safely-displaceable one, but only if it clears `0.5 × displaced score` (refuses
  weak promotions — the D-qn7z junk-leapfrogging guard). Wired into
  [`src/mcp-server/frame-map.ts`](src/mcp-server/frame-map.ts) behind
  `CORTEX_LAYER_DIVERSITY`, **default off** (inert — ambient set byte-identical
  to pre-slice when off). `eval-layers` gained a diversity off-vs-on ambient
  delta for the observe pass. Decision `D-wvsz`; relates to `D-g4qb` (kind-weight)
  and `D-qn7z`.
  [Design](docs/architecture/frame-extraction.md#diversity--ambient-selection).
  Measured on cortex (flag on): ceremony correctly capped 2→1, over-represented
  domain yields a slot, interface gains a second frame, ambient held at budget.

## [0.8.18] — 2026-06-15

### Fixed

- **CI: sibling auto-index denylist was too broad** — the `prefer-cortex` hook's
  auto-index denylist matched a bare `tmp` path segment, so on Linux (where
  `os.tmpdir()` is `/tmp`) it silently excluded **every** temp-dir git repo —
  including the test fixtures, which failed only on the Linux CI runner (macOS
  temp is `/var/folders/…`, so it passed locally and hid the gap). Dropped bare
  `tmp` from the denylist; `.tmp` (cortex's eval-clone convention) and
  `node_modules`/`vendor`/`dist`/`build`/`.cache` remain. A git repo a user
  actively greps under `/tmp` is now a legitimate auto-index target. Added a
  regression test that exercises a sibling under system `/tmp`. Decision `D-mmtb`
  updated.

## [0.8.17] — 2026-06-15

Agentic-experience field report §5 items **P1** and **P3**, shipped together.

### Added

- **`context_pack` MCP tool (P1)** — one call returns a symbol's full context
  bundle as five labeled text sections: `## SNIPPET`, `## CALLERS` (direct,
  cap 10), `## CALLEES` (direct, cap 10), `## GOVERNING DECISIONS` (cap 5), and
  `## RECENT COMMITS` (last 5 touching the file). Capped lists show
  `(showing N of M)` when truncated. It resolves the `qualified_name` **once**
  and composes existing reads (`get_code_snippet` + `trace_path` ×2 +
  `why_was_this_built` + `git log`); each section is best-effort, so one failing
  source degrades to `- (none)` / `(unavailable)` rather than sinking the pack.
  Collapses the 4-roundtrip symbol-exploration loop into one turn. Freshness-aware.
  New [`src/mcp-server/tools/context-pack.ts`](src/mcp-server/tools/context-pack.ts);
  `readSnippet`/`projectFromCtx` lifted into
  [`code-tools-shared.ts`](src/mcp-server/tools/code-tools-shared.ts). Decision `D-bptf`.

### Changed

- **`prefer-cortex` hook is target-aware (P3)** — the index gate now keys on the
  **search target** repo (resolved from the `Grep`/`Glob` `path` arg or the
  first path-like token of a `Bash` command; cwd for bare patterns), not the cwd
  repo. A code grep against an **unindexed sibling** is no longer wrongly denied
  because the cwd repo happened to be indexed; a grep against a *second indexed*
  repo still redirects. Decision `D-mmtb`.
- **Sibling auto-index (P3)** — when a code search targets an unindexed
  high-certainty git repo (real root, not under `.tmp`/`tmp`/`node_modules`/
  `vendor`/`dist`/`build`/`.cache`), the hook fires a **detached background
  `cortex index . <path>`** for it and allows the grep immediately. Deduped by a
  60-min sentinel (`<root>/.cortex/.auto-index-attempted`, fails toward retry),
  logged to `<root>/.cortex/auto-index.log`, CLI resolved via `CORTEX_BIN` →
  `command -v cortex` (no-op if unresolvable). Opt out with `CORTEX_AUTO_INDEX=0`.
  Degrade-safe: any failure still allows the grep.

### Fixed

- **Stale "index a repo" CLI hint** — corrected the non-existent
  `cortex index repository --path=<path>` form (which the CLI rejects as an
  unknown subcommand) to the supported `cortex index . <path>` in the
  `RepoNotIndexedError` hint ([`repo-context.ts`](src/mcp-server/repo-context.ts)),
  the `decision rehome` not-indexed errors
  ([`decision-rehome.ts`](src/cli/commands/decision-rehome.ts)), and the
  CLAUDE.md MCP-routing docs. These had been misdirecting agents/users to a
  command that errors out.

## [0.8.16] — 2026-06-14

### Changed

- **Docs** — rewrote [`HANDOFF.md`](HANDOFF.md) NEXT-STEP point 7 (the
  field-report P1–P8 agentic-experience plan) as a status table: P2 shipped;
  P3/P1/P6/P4/P5/P7/P8 outlined with what-it-is + effort, in suggested sequence,
  plus the reaffirmed ⏩ operational items. No code change.

## [0.8.15] — 2026-06-14

### Changed

- **Docs sync** — refreshed [`HANDOFF.md`](HANDOFF.md) and
  [`docs/specs/progress.md`](docs/specs/progress.md) to record the 0.8.11–0.8.14
  search-noise line (field-report P2 + follow-ons), and corrected the stale
  "search ranking (P2) — future" references now that P2 has shipped. No code
  change.

## [0.8.14] — 2026-06-14

### Fixed

- **`prefer-cortex` hook no longer denies commands that merely mention a search
  word in a quoted argument** ([hooks/prefer-cortex.sh](hooks/prefer-cortex.sh)).
  A `git commit -m "…grep…"` (or `echo "rg …"`) was misread as a code search and
  blocked. The Bash branch now strips quoted string literals before probing for a
  command-position search tool; a real code search keeps its tool word unquoted
  so it still redirects, and scope detection still runs against the original
  command (quoted non-code globs like `--glob '*.md'` are preserved). +4 tests.

## [0.8.13] — 2026-06-14

### Fixed

- **`cortex code search` now finds code, not just docs** (decision `D-qfz9`).
  The CLI's full-text search was routed through the indexer binary's
  `search_code`, which caps at ~10 results and orders doc-first — a common term
  like `extract` (91 code files) returned only `.md` files. It now runs the same
  ripgrep engine as the MCP `search_code` tool and ranks **code-first**, so code
  hits lead.

### Added

- **Shared `src/graph/code-search.ts` engine** — `runCodeSearch` (ripgrep →
  grep fallback → parse → enclosing-symbol annotation) and `rankSearchHits`
  (orders by `KIND_WEIGHT[enclosing.kind]`; Markdown/doc hits enclose to a
  `module` node or nothing and sink below real code). The rg helpers moved here
  from `code-tools.ts` (re-exported there for compatibility). The MCP
  `search_code` tool is now a thin wrapper over it — **output byte-identical**.
- **`cortex code search` structured output + flags** — results render as ranked
  rows (`file`, `line`, `symbol`, `text`) via `writeRows` (respects
  `--format json|plain|table`), with `--limit`/`--offset` pagination and a
  `# showing A–B of N` stderr status line. A misused `--kind` on `search` now
  prints a redirect to `cortex code find` instead of being silently ignored;
  the `search` help entry is corrected.

## [0.8.12] — 2026-06-14

### Added

- **`cortex code find` reaches parity with the `search_graph` tool**
  ([`src/cli/commands/code.ts`](src/cli/commands/code.ts)). Results are now
  ranked (`rankNodes`), doc/plan `section` nodes are excluded by default with a
  stderr note reporting how many were hidden and how to opt in, and the command
  gains `--kind`/`--kinds` (comma-separated), `--limit`, and `--offset` flags.
  This also honors the `--kind` flag that the help text already advertised but
  the command ignored. Structured output (`--format json|plain|table`) is
  preserved; the status line goes to stderr so stdout stays pipe-clean.
- **`clampLimit`/`clampOffset` relocated to**
  [`src/graph/search-params.ts`](src/graph/search-params.ts) so both the CLI and
  the MCP tool share them without the CLI depending on the mcp-server layer.

### Fixed

- **`search_graph` suppression note no longer fires under an explicit filter**
  ([`src/mcp-server/tools/code-tools.ts`](src/mcp-server/tools/code-tools.ts)).
  The `K section nodes suppressed` hint now appears **only when the default
  filter is in effect** (no `kinds`/`label`). Previously a scoped query like
  `kinds: ["route"]` still reported suppressed sections — misleading, since the
  caller chose the scope rather than accepting a section-hiding default.

### Changed

- **Documented `search_graph` search syntax**
  ([`docs/mcp-tools.md`](docs/mcp-tools.md)): `name_pattern` is a
  case-insensitive substring (`LIKE '%…%'`, `%`/`_` wildcards); `qn_pattern` is
  a non-auto-wrapped `LIKE` against the normalized qualified name (add `%`
  yourself); `kinds`/`label` are exact kind matches; params are AND-ed.

## [0.8.11] — 2026-06-14

### Added

- **`search_graph` result ranking, section exclusion & pagination** — field
  report P2 (decision `D-fq9g`). Results are now ranked by a pure scorer
  ([`src/graph/node-ranker.ts`](src/graph/node-ranker.ts)) — `KIND_WEIGHT[kind] ×
  nameMatchQuality` (exact > prefix > substring), with a deterministic tie-break
  (score → shorter name → qualified-name) so pagination is stable. Doc/plan
  `section` nodes (the largest, noisiest kind — 1771 vs 528 functions in this
  repo) are **excluded from name/qn results by default**; the response header
  reports `K section nodes suppressed (pass kinds=["section"])`. New `kinds`
  (string[]), `limit` (default 30, max 100) and `offset` params; the legacy
  `label` param is folded into the `kinds` union. A query matching only sections
  returns the header-only opt-in hint instead of a bare "no results".
- **Pure render/clamp helpers**
  ([`src/mcp-server/tools/search-format.ts`](src/mcp-server/tools/search-format.ts))
  and `countSuppressedSections`
  ([`src/graph/code-queries.ts`](src/graph/code-queries.ts)).

### Changed

- `search_graph` output now leads with a `showing A–B of N · offset M` header.
  `searchGraph` keeps its `IndexerNode[]` return shape, so `get_code_snippet`
  and other callers are unaffected. Frame/layer-aware ranking is deferred to a
  follow-on (P2.1), gated on frame-coverage quality.

## [0.8.10] — 2026-06-13

### Changed

- **Kind-weight frame ranking is now ON by default**
  ([`src/mcp-server/frame-map.ts`](src/mcp-server/frame-map.ts)). The taxonomy
  enable slice's kind-weighted ambient set (decision `D-g4qb`) is the default
  user-visible ranking after a positive corpus observe verdict. `CORTEX_KIND_WEIGHT`
  flips from an opt-in to an **opt-out** — set it to `"0"` to restore the
  pre-slice `nameability × structural_weight` ranking. The pure ranker is
  unchanged; `opts.applyKindWeight` still overrides for tests. Gate 0 visual
  confirmed a clean render with the new default.

## [0.8.9] — 2026-06-13

### Added

- **Kind-weight frame ranking** — taxonomy enable slice 3a
  ([`src/frame-extraction/frame-ranker.ts`](src/frame-extraction/frame-ranker.ts),
  [`frame-kind.ts`](src/frame-extraction/frame-kind.ts),
  [`frame-map.ts`](src/mcp-server/frame-map.ts); decision `D-g4qb`). Frame
  ranking score gains a per-layer `kind_weight` multiplier (earned domain 1.00,
  interface 0.90, orchestration 0.85, data 0.75, infrastructure 0.55,
  fallback-domain 0.50, ceremony 0.20) so the ambient set tilts toward narrative
  layers and away from substrate/ceremony. Gated behind `CORTEX_KIND_WEIGHT`,
  **default off** — with the flag off, ranking is byte-identical to before (an
  enforced test guarantee). The ranker stays pure: `kind_weight` is threaded as a
  plain number on `FrameRecord` (omitted ≡ 1); the weights table + env flag live
  at the call site (`frame-map` classifies before ranking and reads the
  `fallback` flag only to pick the weight — never serialized).
- **Corpus ambient-diff in the layer eval**
  ([`scripts/frame-extraction/eval-layers.ts`](scripts/frame-extraction/eval-layers.ts)):
  reports the ambient set flag-off vs flag-on per repo. Observe over 11 repos
  confirmed kind-weight evicts ceremony/config noise (eslint-config,
  playwright-config, tsconfig, training/scripts, test cassettes, json-schemas),
  tilts toward interface/domain/data, and demotes fallback-domain to interface —
  with no junk leapfrogging into the ambient set.

## [0.8.8] — 2026-06-13

### Added

- **Earnable `domain` layer** — frame-layer taxonomy step 2
  ([`src/frame-extraction/frame-kind.ts`](src/frame-extraction/frame-kind.ts),
  decision `D-8vbv`). Runtime code in the classifier's previously-silent middle
  sink band now *earns* `domain` instead of only ever falling into it. The
  residual (`W_DOMAIN_RUNTIME = 0.5 × runtimeFrac`, ~80% runtime bar) is an
  **earned fallback** — held aside and applied only when no layer-specific
  source cleared `MIN_SIGNAL`, so any real path/label/content signal still wins.
  Earned vs fallback domain are distinguished by the internal `fallback` flag
  (production `/api/frames` still serializes only `{ frame_id, layer }`).
- **Corpus-wide layer eval** ([`scripts/frame-extraction/eval-layers.ts`](scripts/frame-extraction/eval-layers.ts)):
  clone→index→cluster→classify across `corpus.json`, reporting per-repo + corpus
  layer distributions and the mid-band `runtimeFrac` distribution. Validated the
  signal across 11 repos (TS/Vue/React/Nuxt/Python/Django): earns domain on 8/11,
  with the 0.8 runtime bar sitting in a natural distributional gap (fallback
  frames cluster at 0.5–0.7 runtime, earned at 0.9–1.0).

### Changed

- **Enable-slice weights settled** for the future kind-weight ranking
  (`HANDOFF.md`): earned domain `1.00`, fallback domain `0.50`. The domain
  question that gated the enable slice is resolved; step 3 is unblocked.

## [0.8.7] — 2026-06-13

### Added

- **Handler-suffix orchestration signal** in the frame-layer classifier
  ([`src/frame-extraction/frame-kind.ts`](src/frame-extraction/frame-kind.ts)):
  Nitro/h3 method-suffixed route files (`*.{get,post,put,patch,delete,head,options}.{ts,js,…}`,
  case-insensitive) whose path contains an `api`/`routes` segment now contribute
  to **orchestration**. Observe-phase measurement on anthill-cloud found these
  handler frames are pure sources (sink 0.0), so the surface pair tied and the
  canonical tie-break starved orchestration to zero frames. Weight is aliased to
  `W_PATH` (not a restated literal) so the documented "same weight as a path
  token" intent survives tuning. Route-dir scoping prevents the typed-accessor
  idiom (`cache.get.ts`) outside route dirs from flipping substrate frames.
  Decision `D-gbqj`.

### Changed

- **Ceremony layer tint → warm taupe** `rgb(125, 110, 93)`
  ([`src/viewer/viewer.js`](src/viewer/viewer.js)): the former cool gray
  `rgb(99, 105, 121)` was indistinguishable from infrastructure's slate at lens
  alphas (a correct `infrastructure` frame read as `ceremony` to the eye).
  Warm-vs-cool hue separates where lightness alone washed out.
- **Legend swatches single-sourced from `LAYER_RGB`**: the six per-layer
  swatch colors are now injected from the viewer's palette constant at init
  rather than hand-synced in CSS — collapsing three copies of the palette to
  one runtime source.
- **`FrameKindInternal` distinguishes fallback from tie**: the internal eval
  shape gained a `fallback` flag so the agreement report separates a pure
  `MIN_SIGNAL` fallback from a within-pair tie (both previously printed
  `conf=0.00`). Production `/api/frames` still serializes only `{ frame_id,
  layer }` (negative test extended to the new field).
- **Observe-phase findings + verdict recorded** ([`HANDOFF.md`](HANDOFF.md),
  [frame-layers design](docs/architecture/frame-extraction.md#layer-taxonomy)):
  cross-repo measurement shows `domain` is only ever reached by fallback (never
  earned), orchestration starved on framework idioms, and frame quality is the
  ceiling. Verdict: **do not enable kind-weight** until the domain question is
  resolved. The stale "restart the MCP server" handoff step was removed (the
  server already serves the `layer` field).

### Fixed

- **Frame-layer regression net blind spot**: the layer fixture was regenerated
  against the current 17-frame graph (was 15) with hand labels for the new
  frames, and the test now **fails if a named fixture frame lacks an `EXPECTED`
  entry** (`Object.hasOwn`, not `in`) — previously, new frames passed silently
  by being skipped. Unnamed `cluster:*` blobs remain exempt by prefix.

## [0.8.6] — 2026-06-13

### Changed

- **Progress assessment + session handoff refreshed**
  ([`docs/specs/progress.md`](docs/specs/progress.md), [`HANDOFF.md`](HANDOFF.md)):
  frame-layers milestone 1 and deterministic rendering recorded as shipped; the
  taxonomy follow-up re-staged as classify → observe → enable with **observe as
  the current phase**; the former "0.8.5" feature line (TODO entity,
  floating-entity placement, record drawer for TODOs) renumbered **0.8.6+**;
  long-resolved known issues (stale `graph.db` shadowing, contracts
  `database disk image is malformed`) marked resolved per decision `D-47xb`.

## [0.8.5] — 2026-06-12

### Fixed

- **Viewer dots could render as one dot, faking duplicate edges**: file-dot
  placement inside frames was `Math.random()` per load, so dense frames
  reliably produced dot pairs within ~5px that read as a single dot — making
  a hub file's distinct edges look like multiple edges to the same target.
  Dots now sit on a jitter-bounded grid (cell from member index, jitter
  seeded from the file path via fnv1a + mulberry32 — the frame layout's
  seeding approach), so neighbors can never coincide and the same graph
  renders identical dot positions on every load. Decision anchor dots take
  the same seeded treatment, removing the last `Math.random()` from the
  render data path. Verified by byte-identical screenshots across reloads.

## [0.8.4] — 2026-06-12

### Added

- **Frame layer lens (taxonomy milestone 1: classify + observe)** — every frame
  now carries a deterministic architectural `layer`
  (`interface | orchestration | domain | data | infrastructure | ceremony`),
  classified at read time behind `/api/frames` by
  [`frame-kind.ts`](src/frame-extraction/frame-kind.ts): an agreement-based
  combination of directed graph position (new
  [`frame-flow-rollup.ts`](src/mcp-server/frame-flow-rollup.ts) fan-in/fan-out),
  curated path patterns, and content signals. The viewer gains a `layers`
  toolbar menu (show-layers switch + the only legend); on = quiet per-layer
  tint of frame fill/border/label, off (default) = pixel-identical to the
  lens-less viewer. Classifier internals (confidence, contributions) are never
  serialized or rendered — enforced by a negative serialization test. Ranking
  and layout are deliberately untouched (classify → observe → enable; the
  kind-weight, layer-adjacency layout, and floating-entity slices come later).
  Regression net: frozen cortex fixture + hand-labeled `anyOf` expectations
  ([`expected-layers.test.ts`](tests/frame-extraction/expected-layers.test.ts)),
  which already caught and fixed two classifier bugs pre-merge (ceremony
  leakage via test-path tokens; weak-plurality override at MIN_SIGNAL 0.25).
  Decisions `D-qn7z`, `D-24p0`, `D-b1gd`; design spec
  [frame-layers taxonomy](docs/architecture/frame-extraction.md#layer-taxonomy).

## [0.8.3] — 2026-06-12

### Added

- **Field report: Mesh M1 platform-consumer perspective**
  ([`docs/field-reports/field-report-2026-06-12-mesh-m1-platform-consumer.md`](docs/field-reports/field-report-2026-06-12-mesh-m1-platform-consumer.md)):
  the first report written from the seat of a product *built on* Cortex (Mesh
  consumes the HTTP API as a managed sidecar). Documents the decision layer as
  the behavioral moat, an honest token-economics ledger (roughly neutral for a
  build-elsewhere session; the fixed per-turn schema tax is the largest single
  item), search-noise and grep-hook cross-repo friction, and the undocumented
  HTTP surface — with a prioritized P1–P8 mitigation plan (`context_pack`
  composite tool, search ranking, target-repo-aware hook, warm-path decision
  drafting, cross-repo decision search, versioned HTTP contract + freshness
  over HTTP, token-tax reduction, temporal layer).

## [0.8.2] — 2026-06-11

### Fixed

- **Clean builds produced a `dist/` that crashed at startup**: `npm run build`
  (`tsc` alone) copied neither `src/events/worker/schema.sql` (read by
  `EventPersister` at boot) nor `src/events/worker-bootstrap.mjs` (spawned by
  the worker supervisor) into `dist/`. The build script now copies both.
  Surfaced by Mesh, which spawns `node dist/index.js` as its substrate
  sidecar; verified by a clean-build spawn + `/api/projects` health check +
  stdin-EOF shutdown.

## [0.8.1] — 2026-06-11

A reliability + enforcement patch: make `search_code` robust to bad patterns and
timed-out searches, and **enforce** the Cortex-over-grep routing at the harness
instead of merely documenting it — plus a complete MCP tool reference.

### Added

- **Cortex-over-grep enforcement hook** (`hooks/prefer-cortex.sh`): a `PreToolUse`
  hook on `Grep` / `Glob` / `Bash` that, on an indexed repo, **denies
  code-targeted searches** and redirects to `search_code` / `search_graph` (the
  redirect rides back as the denial reason). Policy: _block code, allow non-code_
  — non-code-scoped searches, pipe-filter greps (`ps aux | grep`), and unindexed
  repos pass; a `cortex:grep-ok` token escapes a deliberate code grep. Catches
  `git grep` / `xargs grep` / path-prefixed greps. Degrade-safe (any failure →
  allow). Replaces the prior no-op `echo` hint. (decision `D-sq61`)
- **MCP tools reference** ([`docs/mcp-tools.md`](docs/mcp-tools.md)): every tool's
  purpose, params, return shape, the `repo_path` routing contract, and error
  shapes; linked from `CLAUDE.md` and the architecture index. Synced the
  `CLAUDE.md` tool list (added the previously-omitted PR/contract tools:
  `open_pr`, `add_pr_touch`, `merge_pr`, `get_pr`, `ingest_traces`,
  `check_contracts`).

### Fixed

- **`search_code` returned opaque `internal_error`** mid-traversal on invalid
  regex patterns (rg exit 2) and timed-out searches (SIGTERM). A pure
  `classifySearchExec` now maps rg/grep failures to
  `output | empty | missing | invalid_pattern | error`, routed through by both
  binaries: bad patterns return an actionable `invalid_pattern`; timeouts and
  `maxBuffer` overflows degrade to partial-output-or-empty; only genuinely
  unexpected, output-less failures are errors. `REGEX_ERROR_RE` is anchored to
  phrases the engines actually emit (verified live against rg + GNU/BSD grep).
  (decision `D-2exa`)

### Changed

- **Workflow rule**: every merge to `main` now requires a semver bump (default
  **patch** unless stated minor/major) across `package.json`, `plugin.json`, and
  `.claude-plugin/marketplace.json`, **plus a `CHANGELOG.md` entry**.

## [0.8.0] — 2026-06-10

The v0.3 cycle: Cortex grows from a code-graph MCP server into a **decision-provenance
system** with a **2D frames viewer**, and the native indexer is **split into its own
repository** and consumed as a prebuilt binary. This is the structural / data /
provenance half of the v0.3 design; the "multiplayer canvas" half is descoped (see
_Removed_), and the remaining single-player items (TODO entity, floating-entity
placement, record drawer for TODOs) are deferred to 0.8.5.

### Added

**Decision provenance**
- Durable decision store (`.cortex/decisions.db`, relocated to the per-repo durable
  store under `~/.cortex/<repo-id>/`) that survives every reindex — decisions are
  never overwritten by the derived graph.
- Decision tools: `create_decision`, `update_decision`, `propose_decision`,
  `promote_decision`, `supersede_decision`, `link_decision`, `get_decision`,
  `search_decisions`, `why_was_this_built`, `decision_candidates`, `delete_decision`.
- Decision links key on **stable string qualified-names / file paths / PR numbers**,
  not graph node IDs, so they survive re-indexing.
- **Reconciliation engine** (flag-gated behind `CORTEX_RECONCILE`): hashes the
  working-tree source a decision governs, lets the agent judge match/partial/drift,
  and projects a derived `display_state` (`active` / `active · drifting` / `stale`).
  Tools `record_reconciliation`, `pending_reconciliations`; on-read drift block.
- **Cold-start seeding** (`seed-decisions` skill + `decision_candidates`): frames
  decision candidates from git history + docs for human ratification on a freshly
  indexed repo.

**Frames**
- Frame-extraction pipeline: tf-idf + HDBSCAN clustering, co-change signal,
  framework-aware tokenisation, auxiliary-content detection, two content streams,
  and graph integration.
- **Frame ranking — Path 1**: a deterministic, taxonomy-free budget-cut ranker
  (`score = nameability × structural_weight`) plus a seeded d3-force gravity layout
  behind `/api/frames`.
- **Frame coverage**: HDBSCAN `min_samples` retune + graph-reclamation of residual
  noise to its most-connected cluster — measured semantic-file coverage **29% → 88%**
  on the Cortex graph.

**2D frames viewer**
- Live viewer (`/viewer`) wired to `/api/graph`, `/api/projects`, `/api/decisions`,
  `/api/frames`, with a project switcher, force-directed frame layout, and
  decision **governance pills + record drawer** (decision card / marginalia) on the
  focused frame.

**Native indexer (now a separate project)**
- The indexer ships as a **prebuilt binary** fetched at `postinstall`
  (`scripts/fetch-indexer.mjs`) from a `cortex-indexer` GitHub release, pinned by
  `CORTEX_INDEXER_VERSION`, checksum-verified and cached, with a lazy runtime
  version guard (`ensureIndexer`). `CORTEX_INDEXER_PATH` overrides for local dev.
- Cross-repo binary contract (`--version` JSON, `cli <tool> <json>`, `CORTEX_DB`
  staging target, release asset naming) recorded as a decision in `cortex-indexer`.

**PR data model**
- PR schema + tools (`open_pr`, `add_pr_touch`, `merge_pr`, `get_pr`); data only,
  not yet rendered on canvas.

**Graph storage & multi-project**
- Per-repo canonical graph store `.cortex/db` + a machine-wide project **registry**
  under the XDG data home; durable metadata separated from regenerable cache.
- **MCP multi-project routing**: every tool takes an absolute `repo_path`; decisions
  and graph reads/writes route to the addressed repo instead of pooling into the
  server's home repo.

### Changed

- **Indexer distribution**: replaced the in-tree C build (`internal/indexer/` +
  `scripts/build-indexer.sh`, postinstall compile) with the prebuilt-binary fetch.
  Cortex is now pure TypeScript/MCP and needs no C toolchain to install.
- **Graph publish path**: reindex now builds into a private staging DB and publishes
  into `.cortex/db` via a single libsqlite3 WAL transaction (`publishStagedDb`),
  so the long-lived MCP handle never sees a corrupt/out-of-band rewrite
  (supersedes the former in-place truncate).
- cortex git history was rewritten to sever the `codebase-memory-mcp`/CBM fork
  lineage; that lineage is preserved in `cortex-indexer`.

### Fixed

- **Viewer decisions were not project-scoped**: `/api/decisions` (list + `:id`) read
  from the server's startup-bound home repo, so the viewer showed the home project's
  decisions for every project. Now resolves the requested project's own decisions
  store (`openProjectDecisions`).
- **Decision-governed frames could be invisible**: a decision governing a frame the
  ranker left non-ambient had no on-screen frame to attach to. Such frames are now
  promoted into the render set (`withGovernedFramesRendered`) so their decisions
  always surface. _(Stopgap ahead of the 0.8.5 floating-entity work.)_
- Removed the legacy `CBM_BINARY_PATH` alias and all `cbm` naming residue from the
  cortex tree.

### Removed

- **Multiplayer scenario DSL** (spec §9.3) and the **multiplayer canvas chrome**
  (merge animation, agent cursors) are not being pursued.
- `codebase-memory-mcp` MIT attribution moved out of cortex (into `cortex-indexer`,
  where the derived code now lives); cortex is wholly proprietary.

### Deferred to 0.8.5

- **TODO entity** (schema, state machine, tools, external bridge) — the headline
  0.8.5 feature.
- **Floating-entity placement** of post-reclamation residual nodes + aggregates.
- **Record drawer adoption for TODOs** (the drawer already ships for decisions).

[2.4.16]: https://github.com/ruevu/cortex/releases/tag/v2.4.16
[2.4.15]: https://github.com/ruevu/cortex/releases/tag/v2.4.15
[2.4.14]: https://github.com/ruevu/cortex/releases/tag/v2.4.14
[2.4.13]: https://github.com/ruevu/cortex/releases/tag/v2.4.13
[2.4.12]: https://github.com/ruevu/cortex/releases/tag/v2.4.12
[2.4.11]: https://github.com/ruevu/cortex/releases/tag/v2.4.11
[2.4.10]: https://github.com/ruevu/cortex/releases/tag/v2.4.10
[2.4.9]: https://github.com/ruevu/cortex/releases/tag/v2.4.9
[2.4.8]: https://github.com/ruevu/cortex/releases/tag/v2.4.8
[2.4.6]: https://github.com/ruevu/cortex/releases/tag/v2.4.6
[2.4.5]: https://github.com/ruevu/cortex/releases/tag/v2.4.5
[2.4.4]: https://github.com/ruevu/cortex/releases/tag/v2.4.4
[2.4.3]: https://github.com/ruevu/cortex/releases/tag/v2.4.3
[2.4.2]: https://github.com/ruevu/cortex/releases/tag/v2.4.2
[2.4.1]: https://github.com/ruevu/cortex/releases/tag/v2.4.1
[2.4.0]: https://github.com/ruevu/cortex/releases/tag/v2.4.0
[2.3.3]: https://github.com/ruevu/cortex/releases/tag/v2.3.3
[2.3.2]: https://github.com/ruevu/cortex/releases/tag/v2.3.2
[2.3.1]: https://github.com/ruevu/cortex/releases/tag/v2.3.1
[2.3.0]: https://github.com/ruevu/cortex/releases/tag/v2.3.0
[2.2.3]: https://github.com/ruevu/cortex/releases/tag/v2.2.3
[2.2.2]: https://github.com/ruevu/cortex/releases/tag/v2.2.2
[2.2.1]: https://github.com/ruevu/cortex/releases/tag/v2.2.1
[2.2.0]: https://github.com/ruevu/cortex/releases/tag/v2.2.0
[2.1.0]: https://github.com/ruevu/cortex/releases/tag/v2.1.0
[2.0.4]: https://github.com/ruevu/cortex/releases/tag/v2.0.4
[2.0.3]: https://github.com/ruevu/cortex/releases/tag/v2.0.3
[2.0.2]: https://github.com/ruevu/cortex/releases/tag/v2.0.2
[2.0.1]: https://github.com/ruevu/cortex/releases/tag/v2.0.1
[2.0.0]: https://github.com/ruevu/cortex/releases/tag/v2.0.0
[1.12.1]: https://github.com/ruevu/cortex/releases/tag/v1.12.1
[1.12.0]: https://github.com/ruevu/cortex/releases/tag/v1.12.0
[1.11.2]: https://github.com/ruevu/cortex/releases/tag/v1.11.2
[1.11.1]: https://github.com/ruevu/cortex/releases/tag/v1.11.1
[1.11.0]: https://github.com/ruevu/cortex/releases/tag/v1.11.0
[1.10.0]: https://github.com/ruevu/cortex/releases/tag/v1.10.0
[1.9.1]: https://github.com/ruevu/cortex/releases/tag/v1.9.1
[1.9.0]: https://github.com/ruevu/cortex/releases/tag/v1.9.0
[1.8.2]: https://github.com/ruevu/cortex/releases/tag/v1.8.2
[1.8.1]: https://github.com/ruevu/cortex/releases/tag/v1.8.1
[1.8.0]: https://github.com/ruevu/cortex/releases/tag/v1.8.0
[1.7.0]: https://github.com/ruevu/cortex/releases/tag/v1.7.0
[1.6.0]: https://github.com/ruevu/cortex/releases/tag/v1.6.0
[1.5.1]: https://github.com/ruevu/cortex/releases/tag/v1.5.1
[1.5.0]: https://github.com/ruevu/cortex/releases/tag/v1.5.0
[1.4.8]: https://github.com/ruevu/cortex/releases/tag/v1.4.8
[1.4.7]: https://github.com/ruevu/cortex/releases/tag/v1.4.7
[1.4.6]: https://github.com/ruevu/cortex/releases/tag/v1.4.6
[1.4.5]: https://github.com/ruevu/cortex/releases/tag/v1.4.5
[1.4.4]: https://github.com/ruevu/cortex/releases/tag/v1.4.4
[1.4.3]: https://github.com/ruevu/cortex/releases/tag/v1.4.3
[1.4.2]: https://github.com/ruevu/cortex/releases/tag/v1.4.2
[1.4.1]: https://github.com/ruevu/cortex/releases/tag/v1.4.1
[1.4.0]: https://github.com/ruevu/cortex/releases/tag/v1.4.0
[1.3.2]: https://github.com/ruevu/cortex/releases/tag/v1.3.2
[1.3.1]: https://github.com/ruevu/cortex/releases/tag/v1.3.1
[1.3.0]: https://github.com/ruevu/cortex/releases/tag/v1.3.0
[1.2.6]: https://github.com/ruevu/cortex/releases/tag/v1.2.6
[1.2.5]: https://github.com/ruevu/cortex/releases/tag/v1.2.5
[1.2.4]: https://github.com/ruevu/cortex/releases/tag/v1.2.4
[1.2.3]: https://github.com/ruevu/cortex/releases/tag/v1.2.3
[1.2.2]: https://github.com/ruevu/cortex/releases/tag/v1.2.2
[1.2.1]: https://github.com/ruevu/cortex/releases/tag/v1.2.1
[1.2.0]: https://github.com/ruevu/cortex/releases/tag/v1.2.0
[1.1.3]: https://github.com/ruevu/cortex/releases/tag/v1.1.3
[1.1.2]: https://github.com/ruevu/cortex/releases/tag/v1.1.2
[1.1.1]: https://github.com/ruevu/cortex/releases/tag/v1.1.1
[1.1.0]: https://github.com/ruevu/cortex/releases/tag/v1.1.0
[1.0.3]: https://github.com/ruevu/cortex/releases/tag/v1.0.3
[1.0.2]: https://github.com/ruevu/cortex/releases/tag/v1.0.2
[1.0.1]: https://github.com/ruevu/cortex/releases/tag/v1.0.1
[1.0.0]: https://github.com/ruevu/cortex/releases/tag/v1.0.0
[0.9.0]: https://github.com/ruevu/cortex/releases/tag/v0.9.0
[0.8.24]: https://github.com/ruevu/cortex/releases/tag/v0.8.24
[0.8.23]: https://github.com/ruevu/cortex/releases/tag/v0.8.23
[0.8.22]: https://github.com/ruevu/cortex/releases/tag/v0.8.22
[0.8.21]: https://github.com/ruevu/cortex/releases/tag/v0.8.21
[0.8.20]: https://github.com/ruevu/cortex/releases/tag/v0.8.20
[0.8.19]: https://github.com/ruevu/cortex/releases/tag/v0.8.19
[0.8.18]: https://github.com/ruevu/cortex/releases/tag/v0.8.18
[0.8.17]: https://github.com/ruevu/cortex/releases/tag/v0.8.17
[0.8.16]: https://github.com/ruevu/cortex/releases/tag/v0.8.16
[0.8.15]: https://github.com/ruevu/cortex/releases/tag/v0.8.15
[0.8.14]: https://github.com/ruevu/cortex/releases/tag/v0.8.14
[0.8.13]: https://github.com/ruevu/cortex/releases/tag/v0.8.13
[0.8.12]: https://github.com/ruevu/cortex/releases/tag/v0.8.12
[0.8.11]: https://github.com/ruevu/cortex/releases/tag/v0.8.11
[0.8.10]: https://github.com/ruevu/cortex/releases/tag/v0.8.10
[0.8.9]: https://github.com/ruevu/cortex/releases/tag/v0.8.9
[0.8.8]: https://github.com/ruevu/cortex/releases/tag/v0.8.8
[0.8.7]: https://github.com/ruevu/cortex/releases/tag/v0.8.7
[0.8.6]: https://github.com/ruevu/cortex/releases/tag/v0.8.6
[0.8.5]: https://github.com/ruevu/cortex/releases/tag/v0.8.5
[0.8.4]: https://github.com/ruevu/cortex/releases/tag/v0.8.4
[0.8.3]: https://github.com/ruevu/cortex/releases/tag/v0.8.3
[0.8.2]: https://github.com/ruevu/cortex/releases/tag/v0.8.2
[0.8.1]: https://github.com/ruevu/cortex/releases/tag/v0.8.1
[0.8.0]: https://github.com/ruevu/cortex/releases/tag/v0.8.0
[0.2.0]: https://github.com/ruevu/cortex/releases/tag/v0.2.0
