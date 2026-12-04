import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { TestProject } from "vitest/node";

declare module "vitest" {
  export interface ProvidedContext {
    /** The run's temp root. Each test file works in its own directory under it. */
    isolateTmpdirRoot: string;
  }
}

/**
 * `globalSetup`: one temp root per run, removed when the run ends.
 * `isolate-tmpdir.ts` points each test file's TMPDIR at its own directory
 * under it.
 *
 * TMPDIR is set here as well, so the fixtures the other global setups make
 * land in the run root. The run root is also what catches a file whose tests
 * were all skipped: vitest runs its setup file but never its `afterAll`.
 */
export default function setup(project: TestProject): () => void {
  const outer = process.env.TMPDIR;
  const root = mkdtempSync(join(tmpdir(), "vitest-"));
  process.env.TMPDIR = root;
  project.provide("isolateTmpdirRoot", root);
  return () => {
    if (outer === undefined) delete process.env.TMPDIR;
    else process.env.TMPDIR = outer;
    rmSync(root, { recursive: true, force: true, maxRetries: 3 });
  };
}
