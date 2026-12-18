"use strict";
const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { differences, accept, walk, parseCredentials } = require("./filen_backup.js");

const entry = (size, mtime) => ({ cloud: size, local: [size, mtime] });

function run({ local = {}, manifest = {}, cloud = {}, symlinks = [] }) {
  return differences({
    local: new Map(Object.entries(local)),
    manifest: new Map(Object.entries(manifest)),
    cloud: new Map(Object.entries(cloud)),
    symlinks: new Set(symlinks),
  });
}

test("in sync: nothing to upload, nothing to report", () => {
  const r = run({ local: { "/a": [1, 10] }, manifest: { "/a": entry(1, 10) }, cloud: { "/a": 1 } });
  assert.deepEqual(r, { upload: [], adopt: [], report: [] });
});

test.describe("reports without propagating", () => {
  const cases = [
    ["changed-locally", { local: { "/a": [2, 11] }, manifest: { "/a": entry(1, 10) }, cloud: { "/a": 1 } }],
    ["missing-locally", { local: {}, manifest: { "/a": entry(1, 10) }, cloud: { "/a": 1 } }],
    ["changed-in-cloud", { local: { "/a": [1, 10] }, manifest: { "/a": entry(1, 10) }, cloud: { "/a": 5 } }],
    ["missing-in-cloud", { local: { "/a": [1, 10] }, manifest: { "/a": entry(1, 10) }, cloud: {} }],
    ["only-in-cloud", { local: {}, manifest: {}, cloud: { "/a": 1 } }],
    ["differs-from-cloud", { local: { "/a": [2, 10] }, manifest: {}, cloud: { "/a": 1 } }],
  ];
  for (const [kind, state] of cases) {
    test(kind, () => {
      const r = run(state);
      assert.deepEqual(r.report, [[kind, "/a"]]);
      assert.deepEqual(r.upload, []);
    });
  }
});

test("new local file is uploaded", () => {
  assert.deepEqual(run({ local: { "/a": [1, 10] } }).upload, ["/a"]);
});

test("file already in the cloud with the same size is adopted", () => {
  assert.deepEqual(run({ local: { "/a": [1, 10] }, cloud: { "/a": 1 } }).adopt, ["/a"]);
});

test("cloud files under a local symlink are not only-in-cloud", () => {
  assert.deepEqual(run({ cloud: { "/l/x": 1 }, symlinks: ["/l"] }).report, []);
});

test("rotated state archives may vanish locally", () => {
  const r = run({ manifest: { "/ahiru-state/x": entry(1, 10) }, cloud: { "/ahiru-state/x": 1 } });
  assert.deepEqual(r.report, []);
});

test("accepted local change is no longer reported, cloud copy still compared", () => {
  const manifest = new Map([["/d/a", entry(1, 10)]]);
  const local = new Map([["/d/a", [2, 11]]]);
  assert.deepEqual(accept(manifest, local, "/d"), ["/d/a"]);
  const r = differences({ local, manifest, cloud: new Map([["/d/a", 1]]), symlinks: new Set() });
  assert.deepEqual(r, { upload: [], adopt: [], report: [] });
});

test("accepted local deletion is no longer reported", () => {
  const manifest = new Map([["/d/a", entry(1, 10)]]);
  accept(manifest, new Map(), "/d");
  const r = differences({ local: new Map(), manifest, cloud: new Map([["/d/a", 1]]), symlinks: new Set() });
  assert.deepEqual(r.report, []);
});

test.describe("accept scope", () => {
  const cases = [
    ["/d", ["/d/a"]],
    ["/d/", ["/d/a"]],
    ["--all", ["/d/a", "/de/b"]],
    ["/x", []],
  ];
  for (const [arg, expected] of cases) {
    test(arg, () => {
      const manifest = new Map([["/d/a", entry(1, 10)], ["/de/b", entry(1, 10)], ["/same", entry(1, 10)]]);
      const local = new Map([["/d/a", [2, 11]], ["/de/b", [3, 12]], ["/same", [1, 10]]]);
      assert.deepEqual(accept(manifest, local, arg), expected);
    });
  }
});

test("walk skips .staging dirs anywhere, so half-written files are never seen", () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "filen-walk-"));
  for (const f of ["ahiru-state/.staging/x.tar.gz", "dan/repos/github/.staging/r.bundle", "dan/repos/github/r.bundle"]) {
    fs.mkdirSync(path.dirname(path.join(root, f)), { recursive: true });
    fs.writeFileSync(path.join(root, f), "x");
  }
  assert.deepEqual([...walk(root).files.keys()], ["/dan/repos/github/r.bundle"]);
  fs.rmSync(root, { recursive: true });
});

test.describe("parseCredentials", () => {
  const cases = [
    ["filen_user: a@b.c # me\nfilen_password: p#w:d\n", "p#w:d"],
    ["filen_password: 'it''s'\nfilen_user: \"a@b.c\"\n", "it's"],
    ['filen_user: a@b.c\nfilen_password: "q\\"x"\n', 'q"x'],
  ];
  for (const [yaml, password] of cases) {
    test(JSON.stringify(yaml), () => assert.deepEqual(parseCredentials(yaml), { email: "a@b.c", password }));
  }
  test("missing key", () => assert.throws(() => parseCredentials("filen_user: a@b.c\n"), /filen_password/));
  test("bad value: error names the key, never the value", () => {
    for (const bad of ['"hunter2', '"hunter2" # c', '"hunter\\q2"', "'hunter2"]) {
      assert.throws(() => parseCredentials(`filen_user: a@b.c\nfilen_password: ${bad}\n`),
        (err) => /filen_password/.test(err.message) && !err.message.includes("hunter"));
    }
  });
});
