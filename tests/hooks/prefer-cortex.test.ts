import { describe, it, expect, afterAll } from "vitest";
import {
  mkdtempSync,
  mkdirSync,
  writeFileSync,
  existsSync,
  chmodSync,
  readFileSync,
  realpathSync,
  symlinkSync,
  rmSync,
  readdirSync,
} from "node:fs";
import { execFileSync, spawnSync } from "node:child_process";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { GraphStore } from "../../src/graph/store.js";

const HOOK = join(process.cwd(), "hooks/prefer-cortex.sh");

// Every fixture directory, removed once the file's tests are done.
const SCRATCH: string[] = [];
function scratch(prefix: string): string {
  const dir = mkdtempSync(prefix);
  SCRATCH.push(dir);
  return dir;
}
afterAll(() => {
  for (const dir of SCRATCH) rmSync(dir, { recursive: true, force: true });
});

// An indexed repo: non-empty .cortex/db (the hook uses `-s`, so a 0-byte file
// reads as not-indexed). Mirrors tests/hooks/check-index.test.ts.
function indexedRepo(): string {
  const root = scratch(join(tmpdir(), "cortex-prefer-"));
  mkdirSync(join(root, ".git"), { recursive: true });
  mkdirSync(join(root, ".cortex"), { recursive: true });
  writeFileSync(join(root, ".cortex", "db"), "SQLite format 3\0");
  return root;
}

function unindexedRepo(): string {
  const root = scratch(join(tmpdir(), "cortex-noidx-"));
  mkdirSync(join(root, ".git"), { recursive: true });
  return root;
}

type Decision = "deny" | "allow" | "ask";

/** Run the hook with a PreToolUse payload; return whether it denied.
 *  CORTEX_AUTO_INDEX=0 by default: an ALLOW on an unindexed target now kicks
 *  maybe_bg_index, which would otherwise spawn a REAL detached `cortex index`
 *  against whatever scratch fixture the payload targets. None of the tests
 *  that use this helper assert on that spawn (those use raw execFileSync
 *  with their own stubbed CORTEX_BIN) — only on the permission decision. */
function run(payload: object, env: Record<string, string> = {}): Decision {
  const out = execFileSync("bash", [HOOK], {
    input: JSON.stringify(payload),
    encoding: "utf-8",
    env: { ...process.env, CORTEX_AUTO_INDEX: "0", ...env },
  }).trim();
  if (out === "") return "allow";
  const parsed = JSON.parse(out);
  const d = parsed.hookSpecificOutput?.permissionDecision;
  return d === "deny" ? "deny" : d === "ask" ? "ask" : "allow";
}

describe("prefer-cortex.sh — block code, allow non-code", () => {
  const repo = indexedRepo();
  const grep = (tool_input: object) => run({ tool_name: "Grep", cwd: repo, tool_input });
  const bash = (command: string) => run({ tool_name: "Bash", cwd: repo, tool_input: { command } });
  const glob = (pattern: string) => run({ tool_name: "Glob", cwd: repo, tool_input: { pattern } });

  it("denies a bare (unscoped) Grep on an indexed repo", () => {
    expect(grep({ pattern: "registerCodeTools" })).toBe("deny");
  });

  it("denies a Grep scoped to a code type", () => {
    expect(grep({ pattern: "foo", type: "ts" })).toBe("deny");
  });

  it("denies a Grep scoped to a code glob", () => {
    expect(grep({ pattern: "foo", glob: "*.ts" })).toBe("deny");
  });

  it("allows a Grep scoped to a non-code glob", () => {
    expect(grep({ pattern: "frames", glob: "*.md" })).toBe("allow");
  });

  it("allows a Grep scoped to a non-code type", () => {
    expect(grep({ pattern: "foo", type: "json" })).toBe("allow");
  });

  it("denies a primary Bash rg/grep over code", () => {
    expect(bash("rg searchGraph src/")).toBe("deny");
    expect(bash("grep -rn TODO src/index.ts")).toBe("deny");
  });

  it("allows a Bash grep that only filters a pipe (not a file search)", () => {
    expect(bash("ps aux | grep node")).toBe("allow");
    expect(bash("git log --oneline | grep fix")).toBe("allow");
    expect(bash("ls | grep .ts")).toBe("allow");
    expect(bash("cat src/index.ts | grep foo")).toBe("allow");
  });

  it("catches common code-search idioms that aren't a bare `grep` first word", () => {
    expect(bash("git grep searchGraph -- src/index.ts")).toBe("deny");
    expect(bash("command grep -rn foo src/a.ts")).toBe("deny");
    expect(bash("/usr/bin/grep -rn foo src/a.ts")).toBe("deny");
    expect(bash("find src | xargs grep foo")).toBe("deny");
  });

  it("allows a Bash grep scoped to non-code files", () => {
    expect(bash("grep -rn version package.json")).toBe("allow");
    expect(bash("rg foo --glob '*.md'")).toBe("allow");
  });

  it("routes the cortex:grep-ok escape to the USER, never self-authorizing", () => {
    // The model writes this token itself, so auto-allowing it made the gate
    // advisory rather than enforcing.
    expect(bash("rg 'lookahead(?=x)' src/ # cortex:grep-ok")).toBe("ask");
  });

  it("ignores non-search Bash commands", () => {
    expect(bash("npm test")).toBe("allow");
    expect(bash("git status")).toBe("allow");
  });

  it("denies a Glob over code files, allows non-code / arbitrary file discovery", () => {
    expect(glob("**/*.ts")).toBe("deny");
    expect(glob("**/*.md")).toBe("allow");
    expect(glob("**/*.json")).toBe("allow");
  });

  it("does not touch MCP / Read / Edit tools", () => {
    expect(run({ tool_name: "mcp__cortex__search_graph", cwd: repo, tool_input: {} })).toBe("allow");
    expect(run({ tool_name: "Read", cwd: repo, tool_input: { file_path: "x.ts" } })).toBe("allow");
  });
});

describe("prefer-cortex.sh — quoted search words are not invocations", () => {
  const repo = indexedRepo();
  const bash = (command: string) => run({ tool_name: "Bash", cwd: repo, tool_input: { command } });

  it("allows a git commit whose message mentions grep/rg", () => {
    expect(bash('git commit -m "fix: grep over-match in search"')).toBe("allow");
    expect(bash("git commit -m 'refactor: move rg helpers to graph'")).toBe("allow");
  });

  it("allows echo/printf of a search word", () => {
    expect(bash('echo "use rg or grep here"')).toBe("allow");
  });

  it("still denies a real code grep that has a quoted pattern", () => {
    expect(bash('grep -rn "TODO" src/index.ts')).toBe("deny");
    expect(bash('rg "searchGraph" src/')).toBe("deny");
  });

  it("still honors a quoted non-code scope; the escape token asks", () => {
    expect(bash("rg foo --glob '*.md'")).toBe("allow");
    expect(bash("rg 'lookahead(?=x)' src/ # cortex:grep-ok")).toBe("ask");
  });
});

describe("prefer-cortex.sh — index gate", () => {
  it("allows everything on an unindexed repo (Cortex can't answer)", () => {
    const repo = unindexedRepo();
    const grepOut = execFileSync("bash", [HOOK], {
      input: JSON.stringify({ tool_name: "Grep", cwd: repo, tool_input: { pattern: "foo" } }),
      encoding: "utf-8",
      env: { ...process.env, CORTEX_AUTO_INDEX: "0" },
    }).trim();
    expect(grepOut).toBe("");
    const bashOut = execFileSync("bash", [HOOK], {
      input: JSON.stringify({ tool_name: "Bash", cwd: repo, tool_input: { command: "rg foo src/" } }),
      encoding: "utf-8",
      env: { ...process.env, CORTEX_AUTO_INDEX: "0" },
    }).trim();
    expect(bashOut).toBe("");
  });

  it("does NOT treat an unindexed cwd as indexed just because $CORTEX_DB is set", () => {
    const indexed = indexedRepo();
    const unindexed = unindexedRepo();
    const out = execFileSync("bash", [HOOK], {
      input: JSON.stringify({ tool_name: "Bash", cwd: unindexed, tool_input: { command: "rg foo src/a.ts" } }),
      encoding: "utf-8",
      // Point CORTEX_DB at a *different* repo's real DB — the gate must still
      // anchor on the searched cwd, not this env var.
      env: { ...process.env, CORTEX_DB: join(indexed, ".cortex", "db") },
    }).trim();
    expect(out).toBe("");
  });
});

describe("prefer-cortex.sh — target-repo-aware gate", () => {
  it("ALLOWS a code Grep whose path targets an UNINDEXED sibling (cwd is indexed)", () => {
    const cwd = indexedRepo();
    const sibling = unindexedRepo();
    const out = execFileSync("bash", [HOOK], {
      input: JSON.stringify({
        tool_name: "Grep",
        cwd,
        tool_input: { pattern: "foo", type: "ts", path: sibling },
      }),
      encoding: "utf-8",
      env: { ...process.env, CORTEX_AUTO_INDEX: "0" },
    }).trim();
    expect(out).toBe("");
  });

  it("DENIES a code Grep whose path targets a SECOND indexed repo", () => {
    const cwd = unindexedRepo();
    const target = indexedRepo();
    const out = execFileSync("bash", [HOOK], {
      input: JSON.stringify({
        tool_name: "Grep",
        cwd,
        tool_input: { pattern: "foo", type: "ts", path: target },
      }),
      encoding: "utf-8",
      env: { ...process.env, CORTEX_AUTO_INDEX: "0" },
    }).trim();
    const parsed = out === "" ? null : JSON.parse(out);
    expect(parsed?.hookSpecificOutput?.permissionDecision).toBe("deny");
  });

  it("ALLOWS a Bash code grep targeting an unindexed sibling by path arg", () => {
    const cwd = indexedRepo();
    const sibling = unindexedRepo();
    const out = execFileSync("bash", [HOOK], {
      input: JSON.stringify({
        tool_name: "Bash",
        cwd,
        tool_input: { command: `rg foo ${sibling}/src` },
      }),
      encoding: "utf-8",
      env: { ...process.env, CORTEX_AUTO_INDEX: "0" },
    }).trim();
    expect(out).toBe("");
  });
});

/** A fake `cortex` CLI that records its argv (one per line, to
 *  `${markerPath}.args`), touches the marker, and exits 0 — so tests can assert
 *  both that it spawned AND that the invocation form is one the real CLI
 *  accepts. */
function stubCortex(markerPath: string): string {
  const dir = scratch(join(tmpdir(), "cortex-stub-"));
  const bin = join(dir, "cortex");
  writeFileSync(bin, `#!/bin/sh\nprintf '%s\\n' "$@" > "${markerPath}.args"\ntouch "${markerPath}"\n`);
  chmodSync(bin, 0o755);
  return bin;
}

/** Poll for a file up to timeoutMs (detached spawn is async). */
function waitForFile(p: string, timeoutMs = 3000): boolean {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (existsSync(p)) return true;
    execFileSync("sleep", ["0.05"]);
  }
  return existsSync(p);
}

describe("prefer-cortex.sh — sibling auto-index", () => {
  it("background-indexes an unindexed high-certainty git sibling, then allows", () => {
    const cwd = indexedRepo();
    const sibling = unindexedRepo();
    const marker = join(sibling, ".index-fired");
    const bin = stubCortex(marker);
    const out = execFileSync("bash", [HOOK], {
      input: JSON.stringify({ tool_name: "Grep", cwd, tool_input: { pattern: "foo", type: "ts", path: sibling } }),
      encoding: "utf-8",
      env: { ...process.env, CORTEX_BIN: bin, CORTEX_AUTO_INDEX: "1" },
    }).trim();
    expect(out).toBe("");
    expect(waitForFile(marker)).toBe(true);
    expect(existsSync(join(sibling, ".cortex", ".auto-index-attempted"))).toBe(true);
    // The invocation MUST be a form the real `cortex` CLI supports: `index . <path>`
    // (the `.` makes "index" the command and <path> the positional target).
    // Guards against re-introducing the non-existent `index repository --path=` form.
    // Compared via realpath: the gate judges a target in its canonical form
    // (macOS /var -> /private/var), the form git's --show-toplevel reports for
    // a real repo too.
    const recordedArgs = readFileSync(`${marker}.args`, "utf-8").trim().split("\n");
    expect(recordedArgs).toEqual(["index", ".", realpathSync(sibling)]);
  });

  // Regression: a sibling under the SYSTEM temp dir (`/tmp` on Linux, where
  // `os.tmpdir()` lives) must still auto-index. Bare `tmp` was once in the
  // denylist, which silently blocked every Linux temp-dir repo (CI-only failure;
  // macOS temp is /var/folders so it slipped through). Build the repo under an
  // explicit `/tmp` path so the `tmp` path-segment is present on both platforms.
  it("background-indexes a sibling under system /tmp (bare tmp not denylisted)", () => {
    const cwd = indexedRepo();
    const sibling = scratch("/tmp/cortex-noidx-systmp-");
    mkdirSync(join(sibling, ".git"), { recursive: true });
    const marker = join(sibling, ".index-fired");
    const bin = stubCortex(marker);
    const out = execFileSync("bash", [HOOK], {
      input: JSON.stringify({ tool_name: "Grep", cwd, tool_input: { pattern: "foo", type: "ts", path: sibling } }),
      encoding: "utf-8",
      env: { ...process.env, CORTEX_BIN: bin, CORTEX_AUTO_INDEX: "1" },
    }).trim();
    expect(out).toBe("");
    expect(waitForFile(marker)).toBe(true);
  });

  it("does NOT spawn for a denylisted target (node_modules)", () => {
    const cwd = indexedRepo();
    const base = unindexedRepo();
    const nm = join(base, "node_modules", "pkg");
    mkdirSync(nm, { recursive: true });
    mkdirSync(join(nm, ".git"), { recursive: true });
    const marker = join(base, ".should-not-fire");
    const bin = stubCortex(marker);
    const out = execFileSync("bash", [HOOK], {
      input: JSON.stringify({ tool_name: "Grep", cwd, tool_input: { pattern: "foo", type: "ts", path: nm } }),
      encoding: "utf-8",
      env: { ...process.env, CORTEX_BIN: bin, CORTEX_AUTO_INDEX: "1" },
    }).trim();
    expect(out).toBe("");
    expect(waitForFile(marker, 600)).toBe(false);
  });

  it("does NOT spawn when CORTEX_AUTO_INDEX=0", () => {
    const cwd = indexedRepo();
    const sibling = unindexedRepo();
    const marker = join(sibling, ".should-not-fire");
    const bin = stubCortex(marker);
    execFileSync("bash", [HOOK], {
      input: JSON.stringify({ tool_name: "Grep", cwd, tool_input: { pattern: "foo", type: "ts", path: sibling } }),
      encoding: "utf-8",
      env: { ...process.env, CORTEX_BIN: bin, CORTEX_AUTO_INDEX: "0" },
    });
    expect(waitForFile(marker, 600)).toBe(false);
  });

  it("does NOT spawn when the sentinel is fresh", () => {
    const cwd = indexedRepo();
    const sibling = unindexedRepo();
    mkdirSync(join(sibling, ".cortex"), { recursive: true });
    writeFileSync(join(sibling, ".cortex", ".auto-index-attempted"), "");
    const marker = join(sibling, ".should-not-fire");
    const bin = stubCortex(marker);
    execFileSync("bash", [HOOK], {
      input: JSON.stringify({ tool_name: "Grep", cwd, tool_input: { pattern: "foo", type: "ts", path: sibling } }),
      encoding: "utf-8",
      env: { ...process.env, CORTEX_BIN: bin, CORTEX_AUTO_INDEX: "1" },
    });
    expect(waitForFile(marker, 600)).toBe(false);
  });

  it("does NOT spawn when the sentinel cannot be written (sentinel path unwritable, .cortex/ writable)", () => {
    // Regression: a prior version wrote the sentinel `: > "$sentinel" 2>/dev/null || true`
    // (swallowing the failure) and spawned the index regardless — an
    // unrecorded attempt has no recorded attempt to back off against, so it
    // re-fired on every subsequent grep instead of backing off for 60 minutes
    // (measured: 3 spawns over 3 greps with no backoff). check-index.sh has
    // always gated the spawn on the write succeeding; this asserts
    // maybe_bg_index now matches that discipline.
    //
    // "Sentinel unwritable" is reproduced by making the sentinel PATH itself
    // a directory (so `: > "$sentinel"` fails with "Is a directory") while
    // `.cortex/` stays a normal writable dir — chmod'ing `.cortex/` itself
    // read-only also blocks `mkdir -p "$root/.cortex"` (a no-op, since it
    // already exists, so that alone doesn't reproduce the bug) but more
    // importantly isn't the scenario the review measured.
    const cwd = indexedRepo();
    const sibling = unindexedRepo();
    mkdirSync(join(sibling, ".cortex", ".auto-index-attempted"), { recursive: true });
    const marker = join(sibling, ".should-not-fire");
    const bin = stubCortex(marker);
    execFileSync("bash", [HOOK], {
      input: JSON.stringify({ tool_name: "Grep", cwd, tool_input: { pattern: "foo", type: "ts", path: sibling } }),
      encoding: "utf-8",
      env: { ...process.env, CORTEX_BIN: bin, CORTEX_AUTO_INDEX: "1" },
    });
    expect(waitForFile(marker, 600)).toBe(false);
  });

  it("does NOT spawn when no cortex CLI is resolvable (degrade-safe allow)", () => {
    const cwd = indexedRepo();
    const sibling = unindexedRepo();
    const out = execFileSync("bash", [HOOK], {
      input: JSON.stringify({ tool_name: "Grep", cwd, tool_input: { pattern: "foo", type: "ts", path: sibling } }),
      encoding: "utf-8",
      env: { ...process.env, CORTEX_BIN: "", CORTEX_AUTO_INDEX: "1", PATH: "/usr/bin:/bin" },
    }).trim();
    expect(out).toBe("");
  });
});

// --- Real git repos, for worktree canonicalization ---------------------------
// The fake-`.git`-dir helpers above suffice for the path/index gates, but a
// worktree test needs git to actually answer `--git-common-dir`.
function gitInit(root: string): void {
  const git = (...args: string[]) => execFileSync("git", ["-C", root, ...args], { stdio: "pipe" });
  git("init", "-q");
  git("config", "user.email", "t@example.com");
  git("config", "user.name", "T");
  git("commit", "-q", "--allow-empty", "-m", "init");
}

/** An indexed MAIN checkout plus a linked worktree with no .cortex/ of its
 *  own — unless `indexWorktree` is set, in which case the worktree gets its
 *  own populated `.cortex/db` too. */
function indexedRepoWithWorktree(opts: { indexWorktree?: boolean } = {}): { main: string; worktree: string } {
  const main = scratch(join(tmpdir(), "cortex-wt-main-"));
  gitInit(main);
  mkdirSync(join(main, ".cortex"), { recursive: true });
  writeFileSync(join(main, ".cortex", "db"), "SQLite format 3\0");
  const worktree = join(scratch(join(tmpdir(), "cortex-wt-link-")), "wt");
  execFileSync("git", ["-C", main, "worktree", "add", "-q", "-b", "wt", worktree], { stdio: "pipe" });
  if (opts.indexWorktree) {
    mkdirSync(join(worktree, ".cortex"), { recursive: true });
    writeFileSync(join(worktree, ".cortex", "db"), "SQLite format 3\0");
  }
  return { main, worktree };
}

/**
 * Strict per-worktree indexing closed the "worktrees canonicalize to the
 * main checkout" behavior (D-b248) that this suite used to assert: with the
 * canonical fallback gone from BOTH `resolveGraphDbForRead` (Task 16) and
 * this hook's `repo_indexed()` (this task), a linked worktree with no store
 * of its own is a genuinely unindexed repo from the gate's point of view —
 * it must ALLOW (and kick a background index), not deny on the strength of
 * its main checkout being indexed. Denying here would leave an agent with
 * neither a working Cortex read (which now refuses to serve the canonical
 * checkout's graph) nor a permitted grep: no retrieval path at all.
 */
describe("prefer-cortex.sh — the index gate is checkout-scoped (no canonical fallback)", () => {
  const { main, worktree } = indexedRepoWithWorktree();

  it("sanity: the linked worktree has no .cortex/db of its own", () => {
    expect(existsSync(join(worktree, ".cortex", "db"))).toBe(false);
    expect(existsSync(join(main, ".cortex", "db"))).toBe(true);
  });

  it("ALLOWS a Bash code grep run from inside a linked worktree with no index of its own", () => {
    expect(run({ tool_name: "Bash", cwd: worktree, tool_input: { command: "rg foo src/" } })).toBe("allow");
  });

  it("ALLOWS a Grep from inside a linked worktree with no index of its own", () => {
    expect(run({ tool_name: "Grep", cwd: worktree, tool_input: { pattern: "foo", type: "ts" } })).toBe("allow");
  });

  it("ALLOWS a code grep whose PATH ARG points into a linked worktree with no index of its own", () => {
    expect(run({ tool_name: "Bash", cwd: main, tool_input: { command: `rg foo ${worktree}/src/` } })).toBe("allow");
  });

  it("still allows non-code searches inside a worktree", () => {
    expect(run({ tool_name: "Bash", cwd: worktree, tool_input: { command: "grep -n x README.md" } })).toBe("allow");
  });
});

/**
 * The two cases the strict-reads deadlock hinges on: with main indexed and
 * the worktree not, the gate must ALLOW (closing the deadlock — Cortex reads
 * refuse, so the gate must let a plain grep through); once the worktree gets
 * its OWN index, the gate goes back to denying it, same as any indexed repo.
 */
describe("prefer-cortex.sh — index gate is checkout-scoped, closing the strict-read deadlock", () => {
  it("allows a code search from a worktree that has no index of its own (main is indexed)", () => {
    const { worktree } = indexedRepoWithWorktree();
    expect(run({ tool_name: "Bash", cwd: worktree, tool_input: { command: `rg needle ${worktree}/src/a.ts` } })).toBe(
      "allow",
    );
  });

  it("still denies a code search in an indexed worktree", () => {
    const { worktree } = indexedRepoWithWorktree({ indexWorktree: true });
    expect(run({ tool_name: "Bash", cwd: worktree, tool_input: { command: `rg needle ${worktree}/src/a.ts` } })).toBe(
      "deny",
    );
  });
});

/** A linked worktree whose MAIN checkout is ALSO unindexed (neither has a
 *  `.cortex/db`). Used to test maybe_bg_index's checkout-axis targeting —
 *  kept as its own fixture (rather than reusing indexedRepoWithWorktree)
 *  since it predates the strict-reads gate change and nothing about that
 *  change requires touching it: both checkouts being unindexed was always
 *  the scenario that exercises maybe_bg_index regardless of whether
 *  repo_indexed() reads through to canonical. */
function unindexedRepoWithWorktree(): { main: string; worktree: string } {
  const main = scratch(join(tmpdir(), "cortex-wt-uidx-main-"));
  gitInit(main);
  const worktree = join(scratch(join(tmpdir(), "cortex-wt-uidx-link-")), "wt");
  execFileSync("git", ["-C", main, "worktree", "add", "-q", "-b", "wt-uidx", worktree], { stdio: "pipe" });
  return { main, worktree };
}

describe("prefer-cortex.sh — maybe_bg_index targets the checkout, not the canonical root", () => {
  it("background-indexes the WORKTREE, not its main checkout, when both are unindexed", () => {
    const { main, worktree } = unindexedRepoWithWorktree();
    mkdirSync(join(worktree, "src"), { recursive: true });
    writeFileSync(join(worktree, "src", "a.ts"), "// test\n");
    const marker = join(worktree, ".index-fired");
    const bin = stubCortex(marker);
    const out = execFileSync("bash", [HOOK], {
      input: JSON.stringify({
        tool_name: "Bash",
        cwd: worktree,
        tool_input: { command: `rg needle ${worktree}/src/a.ts` },
      }),
      encoding: "utf-8",
      env: { ...process.env, CORTEX_BIN: bin, CORTEX_AUTO_INDEX: "1" },
    }).trim();
    expect(out).toBe("");
    expect(waitForFile(marker)).toBe(true);
    expect(existsSync(join(worktree, ".cortex", ".auto-index-attempted"))).toBe(true);
    expect(existsSync(join(main, ".cortex", ".auto-index-attempted"))).toBe(false);
    // The invocation must target the literal worktree checkout, not main.
    // Compare via realpath: git's `--show-toplevel` resolves symlinks (e.g.
    // macOS /tmp -> /private/tmp), while `worktree` here is the pre-resolution
    // path handed to `git worktree add`.
    const recordedArgs = readFileSync(`${marker}.args`, "utf-8").trim().split("\n");
    expect(recordedArgs).toEqual(["index", ".", realpathSync(worktree)]);
  });
});

describe("prefer-cortex.sh — the denial must not teach the bypass", () => {
  const repo = indexedRepo();
  function reason(command: string): string {
    const out = execFileSync("bash", [HOOK], {
      input: JSON.stringify({ tool_name: "Bash", cwd: repo, tool_input: { command } }),
      encoding: "utf-8",
    }).trim();
    return JSON.parse(out).hookSpecificOutput?.permissionDecisionReason ?? "";
  }

  it("the denial text never mentions the escape token", () => {
    // Advertising the escape at the moment of denial is what taught the model
    // to re-issue a denied grep with the token instead of using Cortex.
    expect(reason("rg foo src/")).not.toContain("cortex:grep-ok");
  });

  it("the escape only converts a DENY into an ask, never fires on its own", () => {
    const bash = (c: string) => run({ tool_name: "Bash", cwd: repo, tool_input: { command: c } });
    expect(bash('git commit -m "document cortex:grep-ok in the hook"')).toBe("allow");
    expect(bash("grep -n TODO README.md # cortex:grep-ok")).toBe("allow");
  });
});

// --- Paths outside the index --------------------------------------------------
// The gate redirects a search to Cortex, which is only right where Cortex can
// answer it. A gitignored or vendored tree (node_modules, a build output) is in
// neither the graph nor search_code's ripgrep walk, which honors .gitignore —
// so denying a grep there left no retrieval path at all but the user-approved
// escape. These fixtures are a REAL git repo (so `git check-ignore` answers) with
// a REAL graph DB built through GraphStore (so the hook's query is pinned to
// the store's actual schema, not a copy of it).
const HAS_SQLITE3 = spawnSync("sqlite3", ["-version"], { stdio: "ignore" }).status === 0;

function graphRepo(opts: { keepStoreOpen?: boolean } = {}): { repo: string; store: GraphStore | null } {
  const repo = scratch(join(tmpdir(), "cortex-outside-"));
  gitInit(repo);
  writeFileSync(join(repo, ".gitignore"), "node_modules/\nout/\n");
  const files: Record<string, string> = {
    "src/a.ts": "export const a = 1;\n",
    "src/b.ts": "export const b = 2;\n",
    "node_modules/pkg/index.js": "module.exports = 1;\n",
    "out/main.js": "console.log(1);\n",
    // Committed but never indexed (the indexer's skip-list, a .cortexignore, a
    // file newer than the last index): not gitignored, and not in the graph.
    "vendor/lib.ts": "export const v = 3;\n",
  };
  for (const [rel, body] of Object.entries(files)) {
    mkdirSync(join(repo, rel, ".."), { recursive: true });
    writeFileSync(join(repo, rel), body);
  }
  mkdirSync(join(repo, ".cortex"), { recursive: true });
  const store = new GraphStore(join(repo, ".cortex", "db"));
  for (const rel of ["src/a.ts", "src/b.ts"]) {
    store.createNode({ kind: "file", name: "__file__", qualified_name: `p.${rel}`, file_path: rel });
  }
  if (opts.keepStoreOpen) return { repo, store };
  store.close();
  return { repo, store: null };
}

function decide(repo: string, tool_name: string, tool_input: object, cwd = repo): Decision {
  return run({ tool_name, cwd, tool_input });
}

describe("prefer-cortex.sh — a path Cortex never indexed is greppable", () => {
  const { repo } = graphRepo();
  const bash = (command: string) => decide(repo, "Bash", { command });

  it("allows a Grep whose path is gitignored (node_modules, build output)", () => {
    expect(decide(repo, "Grep", { pattern: "exports", path: join(repo, "node_modules/pkg") })).toBe("allow");
    expect(decide(repo, "Grep", { pattern: "log", path: "out", type: "js" })).toBe("allow");
  });

  it("allows a Bash grep/rg whose targets are gitignored, in the shapes agents write", () => {
    expect(bash("rg exports node_modules/pkg")).toBe("allow");
    expect(bash('grep -rn "exports" node_modules')).toBe("allow");
    expect(bash(`grep -rn exports ${repo}/node_modules/pkg/index.js | head -20`)).toBe("allow");
    expect(bash("grep -rn exports node_modules/pkg 2>/dev/null")).toBe("allow");
    expect(bash("find node_modules/pkg -name '*.js' | xargs grep -l exports")).toBe("allow");
    expect(bash("find node_modules/pkg -name '*.js' -exec grep -l exports {} \\;")).toBe("allow");
  });

  it("resolves targets after a leading `cd`, and never counts the cd's own argument", () => {
    // The cd argument is the indexed checkout itself; the search is not.
    expect(bash(`cd ${repo} && grep -rn exports node_modules/pkg`)).toBe("allow");
    expect(bash(`cd ${repo}/node_modules && rg exports pkg`)).toBe("allow");
  });

  it.skipIf(!HAS_SQLITE3)("allows a committed path that holds no indexed file (graph says so)", () => {
    expect(bash("rg needle vendor")).toBe("allow");
    expect(decide(repo, "Grep", { pattern: "v", path: "vendor/lib.ts" })).toBe("allow");
  });

  it("allows a target outside every git repo", () => {
    const loose = scratch(join(tmpdir(), "cortex-loose-"));
    writeFileSync(join(loose, "x.ts"), "x\n");
    expect(bash(`rg needle ${loose}`)).toBe("allow");
    expect(decide(repo, "Grep", { pattern: "x", type: "ts", path: loose })).toBe("allow");
  });

  it("allows a code Glob rooted in an unindexed tree", () => {
    expect(decide(repo, "Glob", { pattern: "node_modules/pkg/**/*.js" })).toBe("allow");
    expect(decide(repo, "Glob", { pattern: "**/*.js", path: join(repo, "node_modules") })).toBe("allow");
  });

  it("does not ask the user to approve a search there is nothing to approve", () => {
    expect(bash("rg 'a(?=b)' node_modules/pkg # cortex:grep-ok")).toBe("allow");
  });
});

describe("prefer-cortex.sh — indexed code stays gated", () => {
  const { repo } = graphRepo();
  const bash = (command: string) => decide(repo, "Bash", { command });

  it("denies a search over indexed code", () => {
    expect(bash("rg needle src")).toBe("deny");
    expect(bash("grep -rn needle src/a.ts")).toBe("deny");
    expect(decide(repo, "Grep", { pattern: "needle", path: "src" })).toBe("deny");
    expect(decide(repo, "Glob", { pattern: "src/**/*.ts" })).toBe("deny");
  });

  it("denies the whole checkout, however it is named", () => {
    expect(bash("grep -rn needle .")).toBe("deny");
    expect(bash(`rg needle ${repo}`)).toBe("deny");
    expect(bash(`cd ${repo}/node_modules && rg needle ..`)).toBe("deny");
  });

  it("denies when ANY target is indexed, even alongside an unindexed one", () => {
    expect(bash("rg needle node_modules/pkg src")).toBe("deny");
    expect(bash("rg needle node_modules/pkg; rg needle")).toBe("deny");
  });

  it("reads the PATTERN as a pattern, not as a path, even when it names an ignored dir", () => {
    // `grep -rn node_modules` searches the cwd for the string "node_modules".
    expect(bash("grep -rn node_modules")).toBe("deny");
    expect(bash("rg node_modules")).toBe("deny");
  });

  it("follows a symlink into indexed code instead of trusting where it sits", () => {
    // A workspace package linked under node_modules is indexed code at its real path.
    mkdirSync(join(repo, "node_modules", "@ws"), { recursive: true });
    symlinkSync(join(repo, "src"), join(repo, "node_modules", "@ws", "core"));
    expect(bash("rg needle node_modules/@ws/core")).toBe("deny");
  });

  it("still routes the escape token to the user for indexed code", () => {
    expect(bash("rg 'a(?=b)' src # cortex:grep-ok")).toBe("ask");
  });

  it.skipIf(!HAS_SQLITE3)("sees file nodes still in the WAL of a store another process holds open", () => {
    // The MCP server keeps the graph open in WAL mode, so a fresh index can sit
    // uncheckpointed in db-wal. A reader that ignores the WAL would see an empty
    // graph here and wave every committed path through.
    const { repo: live, store } = graphRepo({ keepStoreOpen: true });
    try {
      store!.createNode({ kind: "file", name: "__file__", qualified_name: "p.vendor", file_path: "vendor/lib.ts" });
      expect(decide(live, "Bash", { command: "rg needle vendor" })).toBe("deny");
    } finally {
      store!.close();
    }
  });
});

// --- Review of #109: every construct the hook cannot read must gate -----------
// The first cut of the per-target gate failed OPEN: a word it skipped, a launcher
// option it ignored or a subshell it flattened turned into an allow. Each case
// below was a deny on 2.4.14 and an allow on that cut, unless marked otherwise.
// The rule they pin: the gate allows only when it has read the whole command and
// every place it can search lies outside the index.
describe("prefer-cortex.sh — fails closed on what it cannot read", () => {
  const { repo } = graphRepo();
  const bash = (command: string, cwd = repo) => decide(repo, "Bash", { command }, cwd);
  const loose = scratch(join(tmpdir(), "cortex-loose-cwd-"));

  it("gates a directory that contains an indexed checkout, though it is in no repo", () => {
    expect(bash("grep -rn needle ..")).toBe("deny");
    expect(bash(`rg needle ${join(repo, "..")}`)).toBe("deny");
    expect(decide(repo, "Grep", { pattern: "needle", path: join(repo, "..") })).toBe("deny");
  });

  it("never reads a quoted < or > as a redirection", () => {
    expect(bash('grep -rn "a->b" src out')).toBe("deny");
    expect(bash("rg -n 'Map<string' src node_modules/pkg")).toBe("deny");
    expect(bash('grep -rn "=>" node_modules/pkg')).toBe("allow");
  });

  it("gates a launcher that moves the search somewhere else (git -C)", () => {
    expect(bash(`git -C ${repo} grep -n needle`, loose)).toBe("deny");
  });

  it("judges a glob operand by its literal directory, not by the cwd", () => {
    expect(bash(`grep -n needle ${repo}/src/*.ts`, loose)).toBe("deny");
    expect(bash("grep -n exports node_modules/pkg/*.js")).toBe("allow");
  });

  it("gates a shell expansion it cannot resolve", () => {
    expect(bash("grep -rn needle $DIR")).toBe("deny");
    expect(bash('grep -rn needle "$HOME/x"')).toBe("deny");
  });

  it("only trusts xargs input that a judged find produced", () => {
    expect(bash(`ls ${repo}/src/*.ts | xargs grep -n needle`, loose)).toBe("deny");
    expect(bash("xargs grep -n needle < list.txt")).toBe("deny");
    expect(bash("find node_modules/pkg -name '*.js' | xargs grep -l exports")).toBe("allow");
  });

  it("scopes a cd inside ( ) to that subshell", () => {
    expect(bash("(cd node_modules && ls); grep -rn needle .")).toBe("deny");
    expect(bash("(cd node_modules && grep -rn exports pkg)")).toBe("allow");
  });

  it("skips the argument of every option that takes one", () => {
    // `--exclude-dir node_modules` takes `node_modules`; the pattern is "out",
    // and with no path grep searches the indexed cwd.
    expect(bash("grep -rn --exclude-dir node_modules out")).toBe("deny");
    expect(bash("rg --colors 'match:fg:red' exports node_modules/pkg")).toBe("allow");
  });

  it("judges a file under its on-disk name, whatever case it was typed in", () => {
    expect(bash("rg -n needle src/A.TS")).toBe("deny");
  });

  it("judges the operands of a search that find runs with -exec", () => {
    expect(bash("find node_modules -maxdepth 0 -exec grep -rn needle src \\;")).toBe("deny");
    expect(bash("find node_modules/pkg -name '*.js' -exec grep -l exports {} +")).toBe("allow");
  });

  it("gates an unindexed tree that a symlink leads out of, into indexed code", () => {
    const { repo: ws } = graphRepo();
    mkdirSync(join(ws, "node_modules", "@ws"), { recursive: true });
    symlinkSync(join(ws, "src"), join(ws, "node_modules", "@ws", "core"));
    const wsBash = (command: string) => decide(ws, "Bash", { command });
    expect(wsBash("grep -R needle node_modules/@ws")).toBe("deny");
    expect(wsBash("grep -rn needle node_modules")).toBe("deny");
    expect(wsBash("grep -rn exports node_modules/pkg")).toBe("allow");
  });

  it("gates an unindexed tree that holds an indexed checkout of its own", () => {
    const { repo: host } = graphRepo();
    // An agent worktree parked under a gitignored dir, indexed in its own right.
    const nested = join(host, "out", "wt");
    mkdirSync(join(nested, ".cortex"), { recursive: true });
    writeFileSync(join(nested, ".cortex", "db"), "SQLite format 3\0");
    expect(decide(host, "Bash", { command: "grep -rn needle out" })).toBe("deny");
  });

  it("gates a search that names an unindexed sibling AND indexed code", () => {
    const sibling = unindexedRepo();
    expect(bash(`rg needle ${sibling} src`)).toBe("deny");
  });

  it("reads scope from what the search names, not from anywhere in the command", () => {
    // Pre-existing on 2.4.14: a redirect target or an unrelated .md counted as
    // non-code scope and waved a code grep through.
    expect(bash("grep -rn needle src > /tmp/x.txt")).toBe("deny");
    expect(bash("cat README.md && grep -rn needle src")).toBe("deny");
    expect(bash("rg needle --glob '*.md'")).toBe("allow");
    expect(bash("grep -rn version package.json")).toBe("allow");
  });

  it("lets a hidden path through: search_code's ripgrep skips it even when indexed", () => {
    // Pre-existing on 2.4.14: .githooks is in the graph, search_code cannot see
    // it, and the gate denied the grep.
    const { repo: h } = graphRepo();
    mkdirSync(join(h, ".githooks"), { recursive: true });
    writeFileSync(join(h, ".githooks", "pre-commit.sh"), "echo hi\n");
    const s = new GraphStore(join(h, ".cortex", "db"));
    s.createNode({ kind: "file", name: "__file__", qualified_name: "p.hook", file_path: ".githooks/pre-commit.sh" });
    s.close();
    expect(decide(h, "Bash", { command: "grep -n hi .githooks/pre-commit.sh" })).toBe("allow");
  });

  it("never mistakes a filter's argument for a search (`| grep -v grep`)", () => {
    // Pre-existing on 2.4.14 (cortex T-1kpz).
    expect(bash("ps -ax | grep -- '--plugin-dir' | grep -v grep")).toBe("allow");
    expect(bash("rg needle src | grep -v test")).toBe("deny");
  });

  it.skipIf(!HAS_SQLITE3)("judges a path with an apostrophe in it", () => {
    mkdirSync(join(repo, "it's"), { recursive: true });
    writeFileSync(join(repo, "it's", "x.ts"), "x\n");
    expect(bash(`grep -rn needle "it's"`)).toBe("allow");
  });

  it.skipIf(!HAS_SQLITE3)("an empty graph proves nothing: it gates", () => {
    const empty = scratch(join(tmpdir(), "cortex-empty-graph-"));
    gitInit(empty);
    mkdirSync(join(empty, "vendor"), { recursive: true });
    writeFileSync(join(empty, "vendor", "lib.ts"), "x\n");
    mkdirSync(join(empty, ".cortex"), { recursive: true });
    new GraphStore(join(empty, ".cortex", "db")).close();
    expect(decide(empty, "Bash", { command: "rg needle vendor" })).toBe("deny");
  });

  it.skipIf(!HAS_SQLITE3)("never reads past a live WAL: a failed mode=ro read with WAL frames gates", () => {
    // Checkpoint src/ into the main file, then add vendor/ in a WAL another
    // connection holds open. A shim makes every mode=ro open fail, so only the
    // immutable fallback is left, and that read cannot see the WAL.
    const { repo: live } = graphRepo();
    const store = new GraphStore(join(live, ".cortex", "db"));
    try {
      store.createNode({ kind: "file", name: "__file__", qualified_name: "p.vendor", file_path: "vendor/lib.ts" });
      const shimDir = scratch(join(tmpdir(), "sqlite-shim-"));
      const real = execFileSync("sh", ["-c", "command -v sqlite3"], { encoding: "utf-8" }).trim();
      writeFileSync(
        join(shimDir, "sqlite3"),
        `#!/bin/sh\ncase "$*" in *immutable=1*) exec "${real}" "$@" ;; esac\nexit 1\n`,
      );
      chmodSync(join(shimDir, "sqlite3"), 0o755);
      const out = execFileSync("bash", [HOOK], {
        input: JSON.stringify({ tool_name: "Bash", cwd: live, tool_input: { command: "rg needle vendor" } }),
        encoding: "utf-8",
        env: { ...process.env, CORTEX_AUTO_INDEX: "0", PATH: `${shimDir}:${process.env.PATH}` },
      }).trim();
      expect(out === "" ? "allow" : JSON.parse(out).hookSpecificOutput.permissionDecision).toBe("deny");
    } finally {
      store.close();
    }
  });
});

// --- Review of #109, round two -------------------------------------------------
// The fail-closed rewrite still let some shapes through, each verified against
// the PR head: text the tokenizer skipped instead of reading (a here-doc fed to
// a shell, a substitution's inner command), a scope that returned before the
// rest of the search was judged, and inputs taken on trust (xargs stdin, a
// placeholder inside a longer word, a glob climbing out with `..`).
describe("prefer-cortex.sh — reads nested commands, and trusts no input it did not judge", () => {
  const { repo } = graphRepo();
  const bash = (command: string, cwd = repo) => decide(repo, "Bash", { command }, cwd);
  writeFileSync(join(repo, "dirlist"), "src\n");

  it("reads a here-doc fed to a shell as commands, and one written to a file as data", () => {
    expect(bash("bash <<'EOF'\ngrep -rn needle src\nEOF")).toBe("deny");
    expect(bash("cat <<EOF | sh\ngrep -rn needle src\nEOF")).toBe("deny");
    expect(bash("cat > notes.md <<'EOF'\nuse grep -rn needle src\nEOF")).toBe("allow");
    expect(bash("git commit -F - <<'EOF'\nfix: grep over-match\nEOF")).toBe("allow");
    // `<<` in arithmetic is no here-doc; the line after it is still a command.
    expect(bash("(( x = 1 << 2 ))\ngrep -rn needle src")).toBe("deny");
  });

  it("treats a cd inside an if, a loop or a function as one that may not run", () => {
    expect(bash("if false; then cd node_modules; fi; grep -rn needle .")).toBe("deny");
    expect(bash("while false; do cd node_modules; done; grep -rn needle .")).toBe("deny");
    expect(bash("f() { cd node_modules; }; grep -rn needle .")).toBe("deny");
  });

  it("reads inside a command substitution instead of gating on the word grep", () => {
    expect(bash("n=$(ps aux | grep node | wc -l)")).toBe("allow");
    expect(bash("for f in $(git ls-files | grep test); do echo $f; done")).toBe("allow");
    expect(bash("diff <(ls | grep a) <(ls | grep b)")).toBe("allow");
    expect(bash("RG=$(which rg)")).toBe("allow");
    expect(bash("echo $(rg needle src)")).toBe("deny");
    // Pre-existing on 2.4.14: a double-quoted substitution was never read.
    expect(bash('echo "$(grep -rn needle src)"')).toBe("deny");
  });

  it("takes git ls-files' pathspecs as the scope of what it feeds", () => {
    expect(bash("git ls-files '*.md' | xargs grep needle")).toBe("allow");
    expect(bash("git ls-files | xargs grep needle")).toBe("deny");
  });

  it("lets non-code scope through only what it actually limits", () => {
    expect(bash("ls src/*.ts | xargs grep -n needle package.json")).toBe("deny");
    expect(bash("grep -rn needle src README.md")).toBe("deny");
    expect(bash("grep -rn version package.json")).toBe("allow");
  });

  it("counts only a known non-code file type as non-code", () => {
    expect(bash("rg -t sh needle")).toBe("deny");
    expect(bash("rg --type=lua needle")).toBe("deny");
    expect(bash("rg -t md needle")).toBe("allow");
    expect(decide(repo, "Grep", { pattern: "needle", type: "sh" })).toBe("deny");
  });

  it("gates a glob that climbs out with ..", () => {
    expect(bash("grep -rn needle node_modules/*/../../src")).toBe("deny");
    expect(decide(repo, "Glob", { pattern: "node_modules/*/../../src/**/*.ts" })).toBe("deny");
  });

  it("judges a placeholder written inside a longer operand", () => {
    expect(bash("find node_modules -maxdepth 0 | xargs -I % grep -rn needle %/../src")).toBe("deny");
    expect(bash("find node_modules -maxdepth 0 -exec grep -rn needle {}/../src \\;")).toBe("deny");
  });

  it("trusts xargs only with a find's names on its stdin", () => {
    expect(bash("find node_modules -maxdepth 0 | xargs grep -rn needle < dirlist")).toBe("deny");
    expect(bash("find node_modules -maxdepth 0 | head -n 5 dirlist | xargs grep -rn needle")).toBe("deny");
    expect(bash("find node_modules -maxdepth 0 -exec echo src \\; | xargs grep -rn needle")).toBe("deny");
  });

  it("gates a find whose roots xargs supplies", () => {
    const loose = scratch(join(tmpdir(), "cortex-loose-xfind-"));
    writeFileSync(join(loose, "dirs.abs"), `${join(repo, "src")}\n`);
    expect(bash(`cat ${loose}/dirs.abs | xargs -I@ find @ -name '*.ts' -exec grep -n needle {} +`)).toBe("deny");
  });

  it("gates git grep pathspec magic that reaches the top of the tree", () => {
    expect(bash("cd node_modules && git grep -n needle -- ':/'")).toBe("deny");
  });

  it("gates an unquoted variable anywhere in a search: it may split into paths", () => {
    expect(bash('P="needle src"; grep -rn $P node_modules')).toBe("deny");
  });

  it("never counts an excluding glob or name test as non-code scope", () => {
    // Pre-existing on 2.4.14.
    expect(bash("rg -g '!*.json' needle src")).toBe("deny");
    expect(bash("rg needle --glob '!*.md'")).toBe("deny");
    expect(bash("find src ! -name '*.md' -exec grep -n needle {} +")).toBe("deny");
  });

  it("sees a tool name written with escapes or empty quotes", () => {
    // Pre-existing on 2.4.14.
    expect(bash("gr\\ep -rn needle src")).toBe("deny");
    expect(bash("g''rep -rn needle src")).toBe("deny");
  });

  it("still follows a symlink into indexed code when a tree holds thousands of links", () => {
    const { repo: big } = graphRepo();
    const bin = join(big, "node_modules", ".bin");
    mkdirSync(bin, { recursive: true });
    const name = "a-link-name-long-enough-to-overflow-a-single-exec-argument-list";
    for (let k = 0; k < 20000; k++) symlinkSync("../pkg/index.js", join(bin, `${name}-${k}`));
    mkdirSync(join(big, "node_modules", "@ws"), { recursive: true });
    symlinkSync(join(big, "src"), join(big, "node_modules", "@ws", "core"));
    expect(decide(big, "Bash", { command: "grep -rn needle node_modules" })).toBe("deny");
  }, 60000);

  it("never starts an index of a repo it only met through a symlink", () => {
    const { repo: host } = graphRepo();
    const lib = unindexedRepo();
    symlinkSync(lib, join(host, "node_modules", "libfoo"));
    const marker = join(lib, ".should-not-fire");
    const out = execFileSync("bash", [HOOK], {
      input: JSON.stringify({ tool_name: "Bash", cwd: host, tool_input: { command: "grep -rn needle node_modules" } }),
      encoding: "utf-8",
      env: { ...process.env, CORTEX_BIN: stubCortex(marker), CORTEX_AUTO_INDEX: "1" },
    }).trim();
    expect(out).toBe("");
    expect(waitForFile(marker, 600)).toBe(false);
  });

  it("runs the substitutions in a data here-doc whose delimiter is unquoted", () => {
    expect(bash("git commit -F - <<EOF\nfix: $(grep -rn needle src)\nEOF")).toBe("deny");
    expect(bash("git commit -F - <<'EOF'\nfix: $(grep -rn needle src)\nEOF")).toBe("allow");
    // Another language's script is data, not shell.
    expect(bash("python3 <<EOF\nprint('grep -rn needle src')\nEOF")).toBe("allow");
  });

  it("reads a sh -c script and an eval as commands", () => {
    expect(bash("bash -c 'grep -rn needle src'")).toBe("deny");
    expect(bash("sh -ec 'rg needle node_modules/pkg'")).toBe("allow");
    expect(bash("eval grep -rn needle src")).toBe("deny");
  });

  it("gates a program run from an expansion when the command names a search tool", () => {
    expect(bash("RG=rg; $RG needle src")).toBe("deny");
    expect(bash("$EDITOR notes.txt")).toBe("allow");
  });

  it("takes a find's name tests as scope only when every alternative is non-code", () => {
    expect(bash("find . \\( -name '*.md' -o -name '*.json' \\) -exec grep -l needle {} +")).toBe("allow");
    expect(bash("find src -name '*.md' -o -type f -exec grep -l needle {} +")).toBe("deny");
    expect(bash("find src -regex '.*\\.(md|ts)' -exec grep -l needle {} +")).toBe("deny");
  });

  it("does not trust names a filter rewrote, or a lister run from elsewhere", () => {
    expect(bash("find node_modules -maxdepth 1 | grep -o src | xargs grep -rn needle")).toBe("deny");
    expect(bash("find node_modules -maxdepth 1 | grep -v pkg | xargs grep -rn needle")).toBe("allow");
    expect(bash("git -C node_modules ls-files | xargs grep -n needle")).toBe("deny");
  });

  it("judges a non-code name only as a file it can reach", () => {
    writeFileSync(join(repo, "package.json"), "{}\n");
    expect(bash("grep -rn needle package.json/../src")).toBe("deny");
    expect(decide(repo, "Grep", { pattern: "needle", path: "package.json/../src" })).toBe("deny");
  });

  it("leaves a filter of piped input alone, expansion or not", () => {
    expect(bash("ps aux | grep $PID")).toBe("allow");
  });

  it("still kicks an index of an unindexed sibling a non-code search names", () => {
    const sibling = unindexedRepo();
    writeFileSync(join(sibling, "README.md"), "x\n");
    const marker = join(sibling, ".index-fired");
    execFileSync("bash", [HOOK], {
      input: JSON.stringify({ tool_name: "Bash", cwd: repo, tool_input: { command: `grep -n x ${sibling}/README.md` } }),
      encoding: "utf-8",
      env: { ...process.env, CORTEX_BIN: stubCortex(marker), CORTEX_AUTO_INDEX: "1" },
    });
    expect(waitForFile(marker)).toBe(true);
  });
});

describe("prefer-cortex.sh — judges what actually runs, not what it reads like", () => {
  const { repo } = graphRepo();
  const bash = (command: string, cwd = repo) => decide(repo, "Bash", { command }, cwd);
  writeFileSync(join(repo, "notes.txt"), "needle\n");
  writeFileSync(join(repo, "scan-pkg.sh"), "rg needle node_modules/pkg\n");
  writeFileSync(join(repo, "scan-src.sh"), "grep -rn needle src\n");

  it("judges the tree a recursive search walks, not the file on its stdin", () => {
    expect(bash("rg needle < /dev/null")).toBe("deny");
    expect(bash("rg -n needle </dev/null")).toBe("deny");
    expect(bash("grep -rn needle < notes.txt")).toBe("deny");
    // rg does read a regular file on its stdin.
    expect(bash("rg needle < node_modules/pkg/index.js")).toBe("allow");
  });

  it("reads a script a shell runs, and gates one it cannot read", () => {
    expect(bash("cat > s.sh <<'EOF'\ngrep -rn needle src\nEOF\nbash s.sh")).toBe("deny");
    expect(bash("echo 'grep -rn needle src' | bash")).toBe("deny");
    expect(bash("sh scan-src.sh")).toBe("deny");
    expect(bash("source scan-src.sh")).toBe("deny");
    expect(bash("bash scan-pkg.sh")).toBe("allow");
    // A here-doc piped into the shell was read.
    expect(bash("cat <<EOF | bash\nrg needle node_modules/pkg\nEOF")).toBe("allow");
  });

  it("keeps its place in the command past a quote inside a here-doc in $( )", () => {
    const commit = "git commit -m \"$(cat <<'EOF'\nfix: don't over-match\nEOF\n)\"";
    expect(bash(commit)).toBe("allow");
    expect(bash(`${commit} && grep -rn needle src`)).toBe("deny");
    expect(bash("echo $'it\\'s' && grep -rn needle src")).toBe("deny");
    // A quote that never closes hides the rest of the command: gated.
    expect(bash("echo 'oops && grep -rn needle src")).toBe("deny");
  });

  it("counts a grep whose arguments come from an expansion as a search", () => {
    expect(bash('args=(-rn needle src); grep "${args[@]}"')).toBe("deny");
    expect(bash('X="-rn needle src"; grep $X')).toBe("deny");
  });

  it("judges a file named outright, whatever the search's non-code filter", () => {
    expect(bash("rg -g '*.md' needle src/a.ts")).toBe("deny");
    expect(bash("rg -tmd needle src/a.ts")).toBe("deny");
    expect(bash("rg -g '*.md' needle src")).toBe("allow");
    expect(decide(repo, "Grep", { pattern: "needle", glob: "*.md", path: "src/a.ts" })).toBe("deny");
  });

  it("follows a file symlink into indexed code even without realpath", () => {
    // Its own fixture: the link would make every later node_modules search deny.
    const { repo } = graphRepo();
    symlinkSync("../src/a.ts", join(repo, "node_modules", "link.ts"));
    // The test's own PATH, first match wins, minus realpath — so jq, git and
    // sqlite3 resolve wherever this machine keeps them. Names are tracked in a
    // set: a dangling link reads as absent to existsSync, and /bin may be
    // /usr/bin.
    const shim = scratch(join(tmpdir(), "cortex-no-realpath-"));
    const linked = new Set<string>();
    for (const dir of (process.env.PATH ?? "").split(":")) {
      let names: string[];
      try {
        names = readdirSync(dir);
      } catch {
        continue;
      }
      for (const name of names) {
        if (name === "realpath" || linked.has(name)) continue;
        linked.add(name);
        symlinkSync(join(dir, name), join(shim, name));
      }
    }
    const payload = { tool_name: "Bash", cwd: repo, tool_input: { command: "grep -n needle node_modules/link.ts" } };
    expect(run(payload, { PATH: shim })).toBe("deny");
  });

  it("ends a find -exec only where find does", () => {
    expect(bash("find src -type f -exec grep -n + {} \\;")).toBe("deny");
  });

  it("keeps a cd that an eval runs in this shell", () => {
    expect(bash('cd node_modules; eval "cd ../src"; grep -rn needle .')).toBe("deny");
  });

  it("gates a brace expansion that climbs with ..", () => {
    expect(bash("grep -rn needle node_modules/{pkg,..}")).toBe("deny");
  });

  it("trusts head and tail to pass names on only when they count lines", () => {
    expect(bash(`find ${repo}/node_modules -maxdepth 0 | head -c ${repo.length} | xargs grep -rn needle`)).toBe("deny");
    expect(bash("find node_modules -maxdepth 1 | head -n 5 | xargs grep -rn needle")).toBe("allow");
  });

  it("takes a find's name test as scope only before its first action", () => {
    expect(bash("find src -exec grep -l needle {} + -name '*.md'")).toBe("deny");
    expect(bash("find src -print -name '*.md' | xargs grep -l needle")).toBe("deny");
  });

  it("reads the command a launcher runs from a string", () => {
    expect(bash("env -S 'grep -rn needle src'")).toBe("deny");
    expect(bash("env -S 'rg needle node_modules/pkg'")).toBe("allow");
    expect(bash("watch 'grep -rn needle src'")).toBe("deny");
  });
});

describe("prefer-cortex.sh — gates only where indexed code is, and reads only what runs", () => {
  const { repo } = graphRepo();
  const bash = (command: string, cwd = repo) => decide(repo, "Bash", { command }, cwd);
  writeFileSync(join(repo, "notes.txt"), "needle\n");
  writeFileSync(join(repo, "README.md"), "needle\n");
  writeFileSync(join(repo, "list"), "src/a.ts\n");

  it("lets a search it cannot place through where nothing is indexed", () => {
    const plain = unindexedRepo();
    const nowhere = scratch(join(tmpdir(), "cortex-norepo-"));
    for (const cwd of [plain, nowhere]) {
      mkdirSync(join(cwd, "src"), { recursive: true });
      writeFileSync(join(cwd, "src", "a.ts"), "needle\n");
      expect(bash('for f in *.ts; do grep -n x "$f"; done', cwd)).toBe("allow");
      expect(bash("cat list | xargs grep x", cwd)).toBe("allow");
      expect(bash("RG=rg; $RG x src", cwd)).toBe("allow");
      expect(bash("cd src || exit 1; rg x .", cwd)).toBe("allow");
      expect(decide(repo, "Grep", { pattern: "x", path: "~nobody/x" }, cwd)).toBe("allow");
      expect(decide(repo, "Glob", { pattern: "node_modules/*/../../src/**/*.ts" }, cwd)).toBe("allow");
    }
    // Where indexed code is, the same shapes stay gated.
    expect(bash('for f in *.ts; do grep -n x "$f"; done')).toBe("deny");
    expect(bash("cat list | xargs grep x")).toBe("deny");
    expect(decide(repo, "Grep", { pattern: "x", path: "~nobody/x" })).toBe("deny");
    expect(decide(repo, "Glob", { pattern: "node_modules/*/../../src/**/*.ts" })).toBe("deny");
  });

  it("reads a quoted argument as data, unless a launcher runs it", () => {
    expect(bash("sed -n '/grep foo/p' notes.txt")).toBe("allow");
    expect(bash("awk '/grep x/ {print}' notes.txt")).toBe("allow");
    expect(bash('gh pr create --title x --body "grep -rn foo now passes"')).toBe("allow");
    expect(bash('python3 -c "grep = 1; print(grep)"')).toBe("allow");
    expect(bash("jq -n --arg x \"grep -rn y\" '$x'")).toBe("allow");
    expect(bash("flock /tmp/cortex-test.lock -c 'grep -rn needle src'")).toBe("deny");
    expect(bash("flock /tmp/cortex-test.lock -c 'rg needle node_modules/pkg'")).toBe("allow");
    // A -c past the lock file belongs to the command flock runs.
    expect(bash("flock /tmp/cortex-test.lock rg -c needle src")).toBe("deny");
    expect(bash("su -lc 'grep -rn needle src' root")).toBe("deny");
    expect(bash("script -q -c 'grep -rn needle src' /dev/null")).toBe("deny");
    expect(bash("script -q /dev/null grep -rn needle src")).toBe("deny");
    expect(bash("trap 'grep -rn needle src' EXIT")).toBe("deny");
    expect(bash("parallel 'grep -n needle {}' ::: src/a.ts")).toBe("deny");
    expect(bash("sudo -i grep -rn needle node_modules/pkg")).toBe("deny");
  });

  it("takes the first operand for the pattern only until a -e or -f says otherwise", () => {
    expect(bash("grep -rn src node_modules -e needle")).toBe("deny");
    expect(bash("rg src node_modules --regexp needle")).toBe("deny");
    expect(bash("cd node_modules && grep -rn ../src -e needle")).toBe("deny");
    expect(bash("rg node_modules/pkg -e needle")).toBe("allow");
  });

  it("does not take a find's printed format for names", () => {
    expect(bash("find node_modules -maxdepth 0 -fprintf /dev/stdout '../src\\n' | xargs grep -rn needle")).toBe("deny");
    expect(bash("find node_modules -maxdepth 0 -fls /dev/stdout | xargs grep -rn needle")).toBe("deny");
  });

  it("counts a type as code once the command redefines types", () => {
    expect(bash("rg --type-add 'md:*.ts' -t md needle src")).toBe("deny");
    expect(bash("rg -t md --type-add=md:*.ts needle src")).toBe("deny");
    expect(bash("RIPGREP_CONFIG_PATH=x.rc rg -t md needle src")).toBe("deny");
    expect(bash("rg -t md needle src")).toBe("allow");
  });

  it("reads a here-doc as a script only when it is piped into a shell", () => {
    expect(bash("cat <<'EOF' | tee notes.md\nFixes the grep gate\nEOF")).toBe("allow");
    expect(bash("cat <<'EOF' | gh pr create --body-file -\nFixes the grep -rn src gate\nEOF")).toBe("allow");
    expect(bash("cat <<EOF | bash\ngrep -rn needle src\nEOF")).toBe("deny");
    // Not read as a script, but still a shell reading a pipe it cannot read.
    expect(bash("cat <<EOF | sudo bash\ngrep -rn needle src\nEOF")).toBe("deny");
  });

  it("does not read a case pattern's ) as the end of a subshell", () => {
    expect(bash("cd node_modules; (cd ..; case x in y) ;; esac; rg needle .)")).toBe("deny");
    expect(bash("cd node_modules; (cd ..; x=$(case y in a) echo 1;; esac); rg needle .)")).toBe("deny");
    expect(bash("case $1 in a) :;; esac; rg needle node_modules/pkg")).toBe("allow");
    expect(bash("case $1 in grep) echo hi;; esac")).toBe("allow");
  });

  it("judges a function body from wherever it may be called", () => {
    expect(bash("cd node_modules; f() { rg needle .; }; cd ..; f")).toBe("deny");
    expect(bash("cd node_modules; f() ( rg needle . ); cd ..; f")).toBe("deny");
    expect(bash("cd node_modules; eval 'f() { rg needle .; }'; cd ..; f")).toBe("deny");
    expect(bash("cd node_modules; trap 'rg needle .' EXIT; cd ..")).toBe("deny");
    // A cd inside a body happens at every call.
    expect(bash("cd node_modules; f() { cd ..; }; f; rg needle .")).toBe("deny");
    expect(bash("cd node_modules; function f { eval 'cd ..'; }; f; rg needle .")).toBe("deny");
    // Called where it was defined, it searches what it names.
    expect(bash("f() { rg needle node_modules/pkg; }; f")).toBe("allow");
    expect(bash("f() { :; }; f; rg needle node_modules/pkg")).toBe("allow");
  });

  it("expands a brace group before judging a pattern, and follows a glob that climbs", () => {
    expect(decide(repo, "Glob", { pattern: "src/**/*.{ts,tsx}" })).toBe("deny");
    expect(decide(repo, "Glob", { pattern: "node_modules/{pkg,..}/src/**/*.ts" })).toBe("deny");
    expect(decide(repo, "Glob", { pattern: "**/*.{md,json}" })).toBe("allow");
    expect(decide(repo, "Glob", { pattern: "node_modules/pkg/**/*.{js,ts}" })).toBe("allow");
    // `.*` globs to `..` as well.
    expect(bash("rg needle node_modules/.*/src")).toBe("deny");
  });

  it("never counts a non-code extension followed by a wildcard as non-code", () => {
    expect(bash("rg -g '*.conf*' needle src")).toBe("deny");
    expect(bash("find src -name '*.conf*' | xargs grep needle")).toBe("deny");
    expect(bash("grep -n needle src/*.conf*")).toBe("deny");
    expect(decide(repo, "Grep", { pattern: "needle", glob: "*.conf*", path: "src" })).toBe("deny");
  });

  it("reads several include globs as the union they are", () => {
    expect(bash("rg -g '*.md' -g '*' needle src")).toBe("deny");
    expect(bash("rg -g '*.md' -g '*.{ts,tsx}' needle src")).toBe("deny");
    expect(bash("rg -g '*.md' -g 'src/**' needle .")).toBe("deny");
    expect(decide(repo, "Grep", { pattern: "needle", glob: "{*.md,src/**}" })).toBe("deny");
    expect(bash("rg -g '*.md' -g '*.json' needle src")).toBe("allow");
    expect(decide(repo, "Grep", { pattern: "needle", glob: "*.{md,json}", path: "src" })).toBe("allow");
  });

  it("takes a non-code-scoped -l, --files or ls for a lister", () => {
    expect(bash("rg -l foo -g '*.json' | xargs grep -l bar")).toBe("allow");
    expect(bash("rg --files -g '*.md' | xargs grep needle")).toBe("allow");
    expect(bash("ls *.md | xargs grep needle")).toBe("allow");
    expect(bash("ls src | xargs grep needle")).toBe("deny");
  });
});
