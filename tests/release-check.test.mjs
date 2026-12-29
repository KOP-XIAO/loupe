// The release gate is a bash script: it is exercised as a black box, in a
// throwaway git repository that holds the script and the smallest tree the gate
// accepts. It is never pointed at the real checkout, because the gate's own
// Tests section would run this file again, forever.
import test from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { copyFileSync, existsSync, lstatSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { delimiter, join } from "node:path";
import { fileURLToPath } from "node:url";

const rootPath = (file) => fileURLToPath(new URL(file, import.meta.url));

// The gate also looks for herdr-app in ~/.local/bin, /opt/homebrew/bin and
// /usr/local/bin. HOME is ours in every run below, but a machine that keeps
// Herdr in one of the two system directories cannot exercise the branch where
// herdr-app is missing at all.
const herdrHidden = !existsSync("/opt/homebrew/bin/herdr-app") && !existsSync("/usr/local/bin/herdr-app");

function git(dir, args) {
  const r = spawnSync("git", args, { cwd: dir, encoding: "utf8" });
  assert.equal(r.status, 0, `git ${args.join(" ")}: ${r.stderr}`);
  return r.stdout;
}

// --no-verify: the fixture commits are not this repository's history, and the
// host's global hooks (Conventional Commits, pre-commit) must not decide
// whether these tests can run.
function commit(dir, message) {
  git(dir, ["add", "-A"]);
  git(dir, ["-c", "user.email=gate@test", "-c", "user.name=gate", "commit", "-q", "--no-verify", "-m", message]);
}

// One temp dir per test: `repo` is the checkout the gate runs in, `home` is a
// HOME with nothing in it, `dist` is where --out writes.
function makeFixture(base) {
  const dir = join(base, "repo");
  const home = join(base, "home");
  mkdirSync(join(dir, "scripts"), { recursive: true });
  mkdirSync(home, { recursive: true });
  const write = (rel, body, mode) => {
    const file = join(dir, rel);
    mkdirSync(join(file, ".."), { recursive: true });
    writeFileSync(file, body, mode ? { mode } : undefined);
  };
  copyFileSync(rootPath("../scripts/release-check.sh"), join(dir, "scripts/release-check.sh"));
  write("VERSION", "0.3.4\n");
  write("mods/loupe/VERSION", "0.3.4\n");
  write("mods/loupe/mod.json", '{"id":"loupe","version":"0.3.4"}\n');
  write("mods/loupe/main.js", "export const panel = 1;\n");
  write("CHANGELOG.md", "# Changelog\n\n## [Unreleased]\n\n## [0.3.4] - 2026-12-26\n\n### Fixed\n\n- a fix\n");
  write("README.md", "# loupe\n\nInstall: https://github.com/dorokuma/loupe/releases/latest\n");
  // The two generated editor artifacts are gitignored, so a gate that packs the
  // working tree would ship them without ever dirtying the tree.
  write(".gitignore", "mods/*/gpui-kit.d.ts\nmods/*/jsconfig.json\n");
  // install.ps1 is CRLF in the working tree and LF in the object store, the way
  // .gitattributes declares it in the real repository: the two forms are
  // distinguishable, so the export can be told apart from a plain copy.
  write(".gitattributes", "* text=auto eol=lf\n*.sh text eol=lf\n*.ps1 text eol=crlf\n");
  write("install.sh", "#!/usr/bin/env bash\necho loupe-install\n", 0o755);
  write("install.ps1", "Write-Output 'loupe-install'\r\n");
  write("tests/smoke.test.mjs",
    'import test from "node:test";\nimport assert from "node:assert/strict";\ntest("smoke", () => assert.equal(1, 1));\n');
  git(dir, ["init", "-q", "-b", "main"]);
  git(dir, ["add", "-A"]);
  commit(dir, "chore: the v0.3.4 tree");
  git(dir, ["tag", "v0.3.4"]);
  assert.equal(git(dir, ["status", "--porcelain"]), "", "the fixture starts clean");
  return { base, dir, home };
}

// The bash gate is a POSIX script: on windows-gate CI it cannot run at all.
const POSIX_ONLY = { skip: process.platform === "win32" ? "POSIX release-check.sh gate" : false };

// Every run gets a PATH with no herdr-app in it and an empty HOME, so which
// branch the gate takes is decided by the test and not by this machine.
// NODE_TEST_CONTEXT is dropped because this file itself runs under node --test:
// inherited, the gate's own nested `node --test` would report through the
// parent's channel instead of printing the summary the gate parses.
function gate({ dir, home }, args, env = {}) {
  const path = (process.env.PATH || "").split(delimiter)
    .filter((d) => d && !existsSync(join(d, "herdr-app"))).join(delimiter);
  // a LOUPE_REQUIRE_HERDR_APP set OUTSIDE this file must not leak into the
  // gate runs below: only the test that wants it passes it through `env`,
  // which is spread in last and therefore wins.
  const baseEnv = { ...process.env };
  delete baseEnv.LOUPE_REQUIRE_HERDR_APP;
  const child = { ...baseEnv, PATH: path, HOME: home, ...env };
  delete child.NODE_TEST_CONTEXT;
  delete child.NODE_OPTIONS;
  const r = spawnSync("bash", [join(dir, "scripts/release-check.sh"), ...args],
    { cwd: dir, env: child, encoding: "utf8", timeout: 120_000 });
  assert.ifError(r.error);
  return r;
}

// The temp dir is made here and removed in the finally, so a fixture that
// throws half way through still leaves nothing behind.
function withRepo(fn) {
  const base = mkdtempSync(join(tmpdir(), "loupe-gate-"));
  try {
    fn(makeFixture(base));
  } finally {
    rmSync(base, { force: true, recursive: true });
  }
}

test("release gate refuses to combine --ci with --published or --out", POSIX_ONLY, () => {
  withRepo((fx) => {
    const cases = [
      ["--ci", "--published"],
      ["--ci", "--out", "dist"],
      ["--published", "--out", "dist"],
      ["--published", "--require-herdr-app"],
    ];
    for (const args of cases) {
      const r = gate(fx, args);
      assert.equal(r.status, 2, `${args.join(" ")} must exit 2\n${r.stdout}${r.stderr}`);
      assert.match(r.stderr, /cannot be combined|does not take --out|does not take --require-herdr-app/, args.join(" "));
      assert.equal(r.stdout, "", `${args.join(" ")} must not run a single gate section`);
    }
  });
});

test("release gate skips a missing herdr-app, and fails on it when the requirement is switched on", POSIX_ONLY, () => {
  withRepo((fx) => {
    const base = gate(fx, []);
    assert.equal(base.status, 0, base.stdout + base.stderr);
    if (!herdrHidden) {
      assert.match(base.stdout, /^\s+ok\s+herdr-app check mods\/loupe/m, base.stdout);
      return;
    }
    assert.match(base.stdout, /^\s+skip\s+herdr-app check/m, base.stdout);
    assert.doesNotMatch(base.stdout, /FAIL\s+herdr-app check/, base.stdout);
    for (const [args, env] of [[[], { LOUPE_REQUIRE_HERDR_APP: "1" }], [["--require-herdr-app"], {}]]) {
      const r = gate(fx, args, env);
      assert.equal(r.status, 1, `${args.join(" ") || "env"}: ${r.stdout}${r.stderr}`);
      assert.match(r.stdout, /^\s+FAIL\s+herdr-app check mods\/loupe/m, r.stdout);
      assert.doesNotMatch(r.stdout, /^\s+skip\s+herdr-app check/m, r.stdout);
      assert.match(r.stdout, /^NOT READY: /m, r.stdout);
    }
  });
});

test("release gate fails on a dirty working tree", POSIX_ONLY, () => {
  withRepo((fx) => {
    writeFileSync(join(fx.dir, "mods/loupe/main.js"), "export const panel = 2;\n");
    const r = gate(fx, []);
    assert.equal(r.status, 1, r.stdout + r.stderr);
    assert.match(r.stdout, /^\s+FAIL\s+the working tree is clean/m, r.stdout);
    assert.match(r.stdout, /mods\/loupe\/main\.js/, r.stdout);
    assert.match(r.stdout, /^NOT READY: /m, r.stdout);
  });
});

test("release gate fails when CHANGELOG.md has no section for the current version", POSIX_ONLY, () => {
  withRepo((fx) => {
    writeFileSync(join(fx.dir, "CHANGELOG.md"), "# Changelog\n\n## [0.3.3] - 2026-12-21\n\n### Fixed\n\n- an older fix\n");
    commit(fx.dir, "docs: changelog without a 0.3.4 section");
    const r = gate(fx, []);
    assert.equal(r.status, 1, r.stdout + r.stderr);
    assert.match(r.stdout, /^\s+FAIL\s+CHANGELOG\.md has a '## \[0\.3\.4\]' section/m, r.stdout);
    assert.doesNotMatch(r.stdout, /FAIL\s+the working tree is clean/, r.stdout);
    // only CHANGELOG.md moved since the tag, and CHANGELOG.md does not ship
    assert.match(r.stdout, /^\s+ok\s+v0\.3\.4 is tagged, and nothing in mods install\.sh install\.ps1 changed since/m, r.stdout);
  });
});

test("release gate fails when what ships changed since the tag without a version bump", POSIX_ONLY, () => {
  withRepo((fx) => {
    writeFileSync(join(fx.dir, "mods/loupe/main.js"), "export const panel = 2;\n");
    commit(fx.dir, "feat: change the mod without bumping VERSION");
    const r = gate(fx, []);
    assert.equal(r.status, 1, r.stdout + r.stderr);
    assert.match(r.stdout, /^\s+FAIL\s+VERSION was bumped for what changed/m, r.stdout);
    assert.match(r.stdout, /mods\/loupe\/main\.js/, r.stdout);
    assert.match(r.stdout, /^NOT READY: /m, r.stdout);
  });
});

test("release gate --out packs HEAD and exports the installers out of the commit", POSIX_ONLY, () => {
  withRepo((fx) => {
    // gitignored, so the tree stays clean while they sit in the working tree:
    // a gate that packed the working tree would ship them.
    writeFileSync(join(fx.dir, "mods/loupe/gpui-kit.d.ts"), "export declare const generated: 1;\n");
    writeFileSync(join(fx.dir, "mods/loupe/jsconfig.json"), "{}\n");
    const out = join(fx.base, "dist");
    const r = gate(fx, ["--out", out]);
    assert.equal(r.status, 0, r.stdout + r.stderr);
    assert.match(r.stdout, /^READY: /m, r.stdout);

    const archive = join(out, "loupe-0.3.4.tar.gz");
    for (const name of ["loupe-0.3.4.tar.gz", "loupe-0.3.4.tar.gz.sha256", "install.sh", "install.ps1"]) {
      assert.ok(existsSync(join(out, name)), `${name} is exported to --out`);
    }
    const sha = createHash("sha256").update(readFileSync(archive)).digest("hex");
    assert.equal(readFileSync(join(out, "loupe-0.3.4.tar.gz.sha256"), "utf8").trim(),
      `${sha}  loupe-0.3.4.tar.gz`, "the .sha256 describes the packed archive");

    const list = spawnSync("tar", ["tzf", archive], { encoding: "utf8" });
    assert.equal(list.status, 0, list.stderr);
    assert.ok(list.stdout.includes("loupe-0.3.4/mods/loupe/VERSION"), list.stdout);
    assert.ok(!/gpui-kit\.d\.ts|jsconfig\.json/.test(list.stdout),
      "generated editor artifacts stay out of the archive:\n" + list.stdout);

    // The working tree keeps CRLF (see .gitattributes); the exported installer
    // is extracted from the packed archive, so it is byte for byte the archive
    // member loupe-0.3.4/install.ps1 — the CRLF form .gitattributes declares —
    // and a plain copy of the working file would not match.
    assert.equal(readFileSync(join(fx.dir, "install.ps1"), "utf8"), "Write-Output 'loupe-install'\r\n");
    const exported = readFileSync(join(out, "install.ps1"), "utf8");
    const member = spawnSync("tar", ["xzOf", archive, "loupe-0.3.4/install.ps1"], { encoding: "utf8" });
    assert.equal(member.status, 0, member.stderr);
    assert.equal(exported, member.stdout,
      "the exported install.ps1 is byte for byte the archive member");
    assert.match(exported, /\r\n/,
      ".gitattributes declares *.ps1 text eol=crlf: the export must carry CRLF");
    assert.equal(/(?<!\r)\n/.test(exported), false,
      "every line ending in the exported install.ps1 is CRLF");
    assert.equal(readFileSync(join(out, "install.sh"), "utf8"), "#!/usr/bin/env bash\necho loupe-install\n");
  });
});

test("release gate --out exports nothing and still exits 0 when only unshipped files changed", POSIX_ONLY, () => {
  withRepo((fx) => {
    writeFileSync(join(fx.dir, "README.md"), "# loupe\n\nOnly docs moved since the tag.\n");
    commit(fx.dir, "docs: only docs moved since the tag");
    const out = join(fx.base, "dist");
    const r = gate(fx, ["--out", out]);
    assert.equal(r.status, 0, r.stdout + r.stderr);
    assert.match(r.stdout, /^\s+ok\s+v0\.3\.4 is tagged, and nothing in mods install\.sh install\.ps1 changed since/m, r.stdout);
    assert.match(r.stdout, /Skipping export to /, r.stdout);
    assert.match(r.stdout, /^NOTHING TO DO: /m, r.stdout);
    assert.ok(!existsSync(out), "nothing is exported when nothing that ships changed");
  });
});

// A local stand-in for GitHub: `origin` is a bare repository holding the same
// tag as the checkout, and a fake `curl` on PATH serves the release assets from
// a folder the test fills in. `serve` maps download URL -> local file, and
// `api` is the one release-API document it answers with.
function fakeOrigin(fx) {
  const origin = join(fx.base, "origin.git");
  git(fx.dir, ["clone", "-q", "--bare", ".", origin]);
  // origin stays the real github.com URL: the gate's origin check must pass
  // unchanged. Only the network subcommands (ls-remote/fetch) are pointed at
  // the local bare clone by a `git` wrapper on PATH.
  git(fx.dir, ["remote", "add", "origin", "https://github.com/dorokuma/loupe.git"]);
  const serve = join(fx.base, "serve");
  const bin = join(fx.base, "bin");
  mkdirSync(serve, { recursive: true });
  mkdirSync(bin, { recursive: true });
  const realGit = git(fx.dir, ["--exec-path"]).trim() + "/git";
  writeFileSync(join(bin, "git"), [
    "#!/usr/bin/env bash",
    'net=0; args=()',
    'for a in "$@"; do case "$a" in ls-remote|fetch) net=1 ;; esac; done',
    'if [ "$net" = 1 ]; then',
    '  for a in "$@"; do if [ "$a" = origin ]; then args+=("$LOCAL_ORIGIN"); else args+=("$a"); fi; done',
    '  exec "$REAL_GIT" "${args[@]}"',
    'fi',
    'exec "$REAL_GIT" "$@"',
    "",
  ].join("\n"), { mode: 0o755 });
  writeFileSync(join(bin, "curl"), [
    "#!/usr/bin/env bash",
    'out=""; url=""',
    'while [ $# -gt 0 ]; do case "$1" in -o) out="$2"; shift 2 ;; --) url="$2"; shift 2 ;; *) shift ;; esac; done',
    '[ -n "$out" ] && [ -n "$url" ] || exit 2',
    'if [ "$url" = "$API_URL" ]; then cp "$SERVE_DIR/api.json" "$out"; exit 0; fi',
    'name="${url##*/}"',
    'if [ -f "$SERVE_DIR/$name" ]; then cp "$SERVE_DIR/$name" "$out"; exit 0; fi',
    "exit 22",
    "",
  ].join("\n"), { mode: 0o755 });
  return { origin, serve, bin, realGit };
}

function serveRelease(fx, { fake, tamper = false }) {
  writeFileSync(join(fake.serve, "api.json"),
    JSON.stringify({ draft: false, prerelease: false }) + "\n");
  const pack = join(fake.serve, "loupe-0.3.4.tar.gz");
  git(fx.dir, ["-c", "core.autocrlf=false", "archive", "--format=tar.gz", "--prefix=loupe-0.3.4/",
    "-o", pack, "v0.3.4", "--", "mods", "install.sh", "install.ps1", "VERSION"]);
  if (tamper) {
    const stage = join(fx.base, "tamper-stage");
    mkdirSync(stage, { recursive: true });
    spawnSync("tar", ["xzf", pack, "-C", stage], { encoding: "utf8" });
    writeFileSync(join(stage, "loupe-0.3.4/mods/loupe/main.js"), "export const panel = 666;\n");
    rmSync(pack);
    const t = spawnSync("tar", ["-czf", pack, "-C", stage, "loupe-0.3.4"], { encoding: "utf8" });
    assert.equal(t.status, 0, t.stderr);
  }
  const sha = createHash("sha256").update(readFileSync(pack)).digest("hex");
  writeFileSync(`${pack}.sha256`, `${sha}  loupe-0.3.4.tar.gz\n`);
  // the published loose installers are byte for byte the archive members
  for (const name of ["install.sh", "install.ps1"]) {
    const member = spawnSync("tar", ["xzOf", pack, `loupe-0.3.4/${name}`], { encoding: "utf8" });
    assert.equal(member.status, 0, member.stderr);
    writeFileSync(join(fake.serve, name), member.stdout);
  }
}

function publishedGate(fx, { fake, args = ["--published", "0.3.4"] }) {
  const child = { ...(process.env ?? {}),
    PATH: `${fake.bin}${delimiter}${process.env.PATH || ""}`,
    HOME: fx.home,
    XDG_RUNTIME_DIR: "/run/user/0",
    SERVE_DIR: fake.serve,
    LOCAL_ORIGIN: fake.origin,
    REAL_GIT: fake.realGit,
    API_URL: "https://api.github.com/repos/dorokuma/loupe/releases/tags/v0.3.4",
  };
  delete child.NODE_TEST_CONTEXT;
  delete child.NODE_OPTIONS;
  delete child.LOUPE_REQUIRE_HERDR_APP;
  const r = spawnSync("bash", [join(fx.dir, "scripts/release-check.sh"), ...args],
    { cwd: fx.dir, env: child, encoding: "utf8", timeout: 120_000 });
  assert.ifError(r.error);
  return r;
}

test("release gate --published rejects a tampered archive whose .sha256 was regenerated to match", POSIX_ONLY, () => {
  withRepo((fx) => {
    const fake = fakeOrigin(fx);

    serveRelease(fx, { fake });
    const good = publishedGate(fx, { fake });
    assert.equal(good.status, 0, `a faithful v0.3.4 must pass:\n${good.stdout}${good.stderr}`);
    assert.match(good.stdout, /^PUBLISHED: /m, good.stdout);
    assert.match(good.stdout, /\s+ok\s+the archive's shipped payload matches the tagged tree v0\.3\.4 byte for byte/m, good.stdout);
    assert.doesNotMatch(good.stdout, /\s+FAIL\s/m, good.stdout);

    serveRelease(fx, { fake, tamper: true });
    const tampered = publishedGate(fx, { fake });
    assert.equal(tampered.status, 1, `a tampered archive must fail:\n${tampered.stdout}${tampered.stderr}`);
    assert.match(tampered.stdout, /^NOT READY: /m, tampered.stdout);
    assert.match(tampered.stdout,
      /\s+FAIL\s+the archive's shipped payload matches the tagged tree v0\.3\.4 byte for byte/m, tampered.stdout);

    // the oracle R2 hole: main.js swapped for a relative symlink into the tag
    // tree. Plain `diff -r --brief` follows links, so it would call the payload
    // equal and print PUBLISHED even with a regenerated .sha256.
    serveRelease(fx, { fake });
    const stage = join(fx.base, "symlink-stage");
    mkdirSync(stage, { recursive: true });
    spawnSync("tar", ["xzf", join(fake.serve, "loupe-0.3.4.tar.gz"), "-C", stage], { encoding: "utf8" });
    const mainJs = join(stage, "loupe-0.3.4/mods/loupe/main.js");
    rmSync(mainJs);
    spawnSync("ln", ["-s", "../../../../tag-tree/mods/loupe/main.js", mainJs]);
    assert.ok(lstatSync(mainJs).isSymbolicLink(), "the fixture's main.js must be a symlink");
    rmSync(join(fake.serve, "loupe-0.3.4.tar.gz"));
    const repack = spawnSync("tar", ["-czf", join(fake.serve, "loupe-0.3.4.tar.gz"), "-C", stage, "loupe-0.3.4"], { encoding: "utf8" });
    assert.equal(repack.status, 0, repack.stderr);
    const symlinkSha = createHash("sha256").update(readFileSync(join(fake.serve, "loupe-0.3.4.tar.gz"))).digest("hex");
    writeFileSync(`${join(fake.serve, "loupe-0.3.4.tar.gz")}.sha256`, `${symlinkSha}  loupe-0.3.4.tar.gz\n`);
    const linked = publishedGate(fx, { fake });
    assert.equal(linked.status, 1, `a symlinked main.js must fail:\n${linked.stdout}${linked.stderr}`);
    assert.match(linked.stdout, /^NOT READY: /m, linked.stdout);
    assert.match(linked.stdout,
      /\s+FAIL\s+the archive's shipped payload matches the tagged tree v0\.3\.4 byte for byte/m, linked.stdout);
    assert.doesNotMatch(linked.stdout, /^PUBLISHED: /m, linked.stdout);
  });
});
