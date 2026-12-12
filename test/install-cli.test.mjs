import { strict as assert } from "node:assert";
import { spawnSync } from "node:child_process";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { after, before, describe, it } from "node:test";
import { fileURLToPath } from "node:url";
import { sha256File } from "../scripts/lib.mjs";

// site/nexa-dl/install.sh (the npm-based CLI) against a file:// index and tarball store and a
// fake `npm` that records its calls, so no network and no real install (N-08).
const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");
const INSTALL = join(ROOT, "site", "nexa-dl", "install.sh");
const posix = process.platform === "linux" || process.platform === "darwin";

describe("nexa-dl/install.sh", { skip: !posix && "install.sh is for macOS and Linux" }, () => {
  let tmp;
  let base;
  let tgzBase;
  let bin;
  let log;

  /** A fake npm: `-v`, `rm -g`, and `install -g <file>`, which drops a `nexa` printing the file's version. */
  const fakeNpm = () => {
    writeFileSync(
      join(bin, "npm"),
      `#!/usr/bin/env bash
printf '%s|token=%s\\n' "$*" "\${NEXA_NPM_TOKEN-unset}" >> "${log}"
case "$1" in
  -v) echo 10.9.0 ;;
  install)
    f="$3"; v="$(basename "$f" .tgz)"; v="\${v#nexa-}"
    [ -f "$f" ] || { echo "not a local file: $f" >&2; exit 9; }
    printf '#!/bin/sh\\necho %s\\n' "$v" > "${bin}/nexa"; chmod +x "${bin}/nexa" ;;
esac
`,
    );
    chmodSync(join(bin, "npm"), 0o755);
  };

  const run = (args = [], env = {}) =>
    spawnSync("bash", [INSTALL, ...args], {
      encoding: "utf8",
      env: { PATH: `${bin}:${process.env.PATH}`, HOME: join(tmp, "home"), NEXA_DL_BASE_URL: `file://${base}`, NEXA_DL_TGZ_BASE: `file://${tgzBase}`, ...env },
    });
  const npmCalls = () => (existsSync(log) ? readFileSync(log, "utf8").trim().split("\n") : []);
  const installs = () => npmCalls().filter((l) => l.startsWith("install "));

  const publish = (version, { sha } = {}) => {
    const file = join(tgzBase, `nexa-${version}.tgz`);
    writeFileSync(file, `tarball ${version}`);
    return { version, url: `https://dl.agilekit.cc/nexa-${version}.tgz`, sha256: sha ?? sha256File(file), date: "2026-12-12" };
  };
  const index = (latest, versions) => writeFileSync(join(base, "versions.json"), JSON.stringify({ latest, url: "ignored", versions }, null, 2));

  before(() => {
    tmp = mkdtempSync(join(tmpdir(), "nexa-dl-install-"));
    base = join(tmp, "pages");
    tgzBase = join(tmp, "r2");
    bin = join(tmp, "bin");
    log = join(tmp, "npm.log");
    for (const d of [base, tgzBase, bin, join(tmp, "home")]) mkdirSync(d, { recursive: true });
    fakeNpm();
    index("3.14.0", [publish("3.14.0"), publish("3.13.0")]);
  });
  after(() => rmSync(tmp, { recursive: true, force: true }));

  it("installs the latest version from a checked local file, with no token in the environment", () => {
    rmSync(log, { force: true });
    rmSync(join(bin, "nexa"), { force: true });
    const res = run();
    assert.equal(res.status, 0, res.stderr);
    assert.match(res.stdout, /sha256 verified/);
    assert.match(res.stdout, /NEXA CLI 3\.14\.0 installed/);
    const [install] = installs();
    assert.match(install, /^install -g \/.*\/nexa-3\.14\.0\.tgz\|token=unset$/, "npm installs the downloaded file, never a URL, without NEXA_NPM_TOKEN");
    assert.equal(installs().length, 1);
  });

  it("pins a version with --version and with --version=", () => {
    for (const args of [["--version", "3.13.0"], ["--version=v3.13.0"]]) {
      rmSync(log, { force: true });
      const res = run(args);
      assert.equal(res.status, 0, res.stderr);
      assert.match(installs()[0], /nexa-3\.13\.0\.tgz/);
    }
  });

  it("refuses a tarball whose sha256 differs from versions.json: exit 1, npm never installs or removes", () => {
    const saved = readFileSync(join(base, "versions.json"), "utf8");
    index("3.15.0", [publish("3.15.0", { sha: "0".repeat(64) }), publish("3.14.0")]);
    try {
      rmSync(log, { force: true });
      const res = run();
      assert.equal(res.status, 1);
      assert.match(res.stderr, /checksum mismatch for nexa-3\.15\.0\.tgz.*Nothing was installed/);
      assert.deepEqual(installs(), []);
      assert.equal(npmCalls().some((l) => l.startsWith("rm ")), false, "an existing install is never removed for a bad tarball");
    } finally {
      writeFileSync(join(base, "versions.json"), saved);
    }
  });

  it("refuses a version the index does not list, and an unreachable index", () => {
    rmSync(log, { force: true });
    const missing = run(["--version", "9.9.9"]);
    assert.equal(missing.status, 1);
    assert.match(missing.stderr, /version 9\.9\.9 is not listed in versions\.json/);
    const offline = run([], { NEXA_DL_BASE_URL: `file://${join(tmp, "nowhere")}` });
    assert.equal(offline.status, 1);
    assert.match(offline.stderr, /cannot read .*versions\.json.*nothing was installed/);
    assert.deepEqual(installs(), []);
  });
});
