import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterAll, inject } from "vitest";

/**
 * `setupFiles`: gives each test file its own TMPDIR, and deletes it when the
 * file is done. Paired with the run-level root in `isolate-tmpdir.global.ts`.
 *
 * Tests make fixtures with `mkdtempSync(join(tmpdir(), …))` and most never
 * remove them: one run left 226 directories (43 MB) behind, and by
 * 2026-12-04 about 1,700 of them had piled up. `os.tmpdir()` reads TMPDIR on
 * every call and child processes (the hooks' `mktemp`, git, the indexer)
 * inherit it, so a per-file directory collects every fixture, including ones
 * written later, with no test changed. Fixtures made under an explicit `/tmp`
 * are outside it, and need their own cleanup.
 *
 * A file that leaves something undeletable warns instead of failing; the run
 * root's teardown tries again.
 */
const outer = process.env.TMPDIR;
const dir = mkdtempSync(join(inject("isolateTmpdirRoot") ?? tmpdir(), "file-"));
process.env.TMPDIR = dir;

afterAll(() => {
  if (outer === undefined) delete process.env.TMPDIR;
  else process.env.TMPDIR = outer;
  try {
    rmSync(dir, { recursive: true, force: true, maxRetries: 3 });
  } catch (err) {
    console.warn(`isolate-tmpdir: could not remove ${dir}: ${String(err)}`);
  }
});
