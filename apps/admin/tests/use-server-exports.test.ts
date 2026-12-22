import { readdirSync, readFileSync, statSync } from "node:fs";
import { join, relative } from "node:path";
import { describe, expect, it } from "vitest";

// A "use server" file may export only async functions. Anything else a client
// component imports from one arrives as a server reference, not the value:
// a list of engines exported from lib/topology-actions.ts made every server's
// Manage button throw "map is not a function", and the Servers page with it.
const root = join(__dirname, "..");

function sourceFiles(folder: string): string[] {
  return readdirSync(folder).flatMap((name) => {
    const path = join(folder, name);
    if (statSync(path).isDirectory()) {
      return sourceFiles(path);
    }
    return /\.tsx?$/.test(name) ? [path] : [];
  });
}

const serverFiles = ["app", "components", "lib"]
  .flatMap((folder) => sourceFiles(join(root, folder)))
  .filter((path) =>
    /^\s*["']use server["'];?/.test(readFileSync(path, "utf8")),
  );

describe('"use server" files', () => {
  it("are found", () => {
    expect(serverFiles.length).toBeGreaterThan(0);
  });

  it.each(serverFiles.map((path) => [relative(root, path), path]))(
    "%s exports only async functions and types",
    (_name, path) => {
      const exports = readFileSync(path, "utf8")
        .split("\n")
        .filter((line) => line.startsWith("export "));
      const allowed = /^export (async function|type |interface )/;
      expect(exports.filter((line) => !allowed.test(line))).toEqual([]);
    },
  );
});
