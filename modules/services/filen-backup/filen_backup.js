// Upload-only backup of a local tree to Filen. Uploads files the cloud has
// never had and nothing else: no overwrites, no deletes, no downloads.
// Anything that changed or vanished on either side is written to the report
// (one "kind<TAB>path" line each) for the health check to alert on.
//
// usage: node filen_backup.js sync <local root> <cloud root> <state dir>
//        node filen_backup.js ls [cloud path, default /backups]
//          Both log in with $CREDENTIALS_DIRECTORY/filen (systemd LoadCredential=,
//          YAML with filen_user and filen_password), never argv or env.
//        node filen_backup.js accept <local root> <state dir> <path prefix | --all>
//          Marks the current local state of matching files as seen, so their
//          local change/deletion stops being reported. Uploads nothing: the
//          cloud keeps the original.
//
// Manifest entry per path: { cloud: size uploaded, local: [size, mtime] last
// seen/accepted locally, or null once a local deletion was accepted }.
"use strict";
const fs = require("fs");
const path = require("path");

// The state job rotates its dated archives locally; the cloud keeps them all.
const rotatedPrefix = "/ahiru-state/";

function walk(dir, rel = "", out = { files: new Map(), symlinks: new Set() }) {
  let entries;
  try {
    entries = fs.readdirSync(dir, { withFileTypes: true });
  } catch (err) {
    // Not ours to read (e.g. other users' dirs in old disk images); never was backed up.
    console.error(`skipping ${dir}: ${err.code}`);
    return out;
  }
  for (const entry of entries) {
    const abs = path.join(dir, entry.name);
    const r = `${rel}/${entry.name}`;
    // .filenignore*: left behind by the old `filen sync`. .staging: backup
    // jobs build files there and rename them out only when complete.
    if (entry.name.startsWith(".filenignore") || (entry.name === ".staging" && entry.isDirectory())) continue;
    // Not uploaded, but the old two-way sync put symlink targets in the cloud.
    if (entry.isSymbolicLink()) out.symlinks.add(r);
    else if (entry.isDirectory()) walk(abs, r, out);
    else if (entry.isFile()) {
      const st = fs.statSync(abs);
      out.files.set(r, [st.size, Math.floor(st.mtimeMs)]);
    }
  }
  return out;
}

const sameLocal = (a, b) => a[0] === b[0] && a[1] === b[1];

// local: path -> [size, mtime]; manifest: path -> entry; cloud: path -> size.
function differences({ local, manifest, cloud, symlinks }) {
  const upload = [];
  const adopt = [];
  const report = [];
  const note = (kind, p) => report.push([kind, p]);

  for (const [p, stat] of local) {
    const known = manifest.get(p);
    if (known) {
      if (!known.local || !sameLocal(known.local, stat)) note("changed-locally", p);
    } else if (!cloud.has(p)) upload.push(p);
    // Already up there (e.g. from the old two-way sync): adopt it if it matches.
    else if (cloud.get(p) === stat[0]) adopt.push(p);
    else note("differs-from-cloud", p);
  }
  for (const [p, known] of manifest) {
    if (known.local && !local.has(p) && !p.startsWith(rotatedPrefix)) note("missing-locally", p);
    if (!cloud.has(p)) note("missing-in-cloud", p);
    else if (cloud.get(p) !== known.cloud) note("changed-in-cloud", p);
  }
  const viaSymlink = (p) => [...symlinks].some((l) => p === l || p.startsWith(`${l}/`));
  for (const p of cloud.keys()) {
    if (!manifest.has(p) && !local.has(p) && !viaSymlink(p)) note("only-in-cloud", p);
  }
  return { upload, adopt, report };
}

// Returns the paths whose local state was newly accepted.
function accept(manifest, local, prefix) {
  const dir = prefix.replace(/\/+$/, "");
  const matches = (p) => prefix === "--all" || p === dir || p.startsWith(`${dir}/`);
  const accepted = [];
  for (const [p, known] of manifest) {
    if (!matches(p)) continue;
    const now = local.get(p) || null;
    if (now === known.local || (now && known.local && sameLocal(now, known.local))) continue;
    known.local = now;
    accepted.push(p);
  }
  return accepted;
}

function writeAtomic(file, data) {
  fs.writeFileSync(`${file}.tmp`, data);
  fs.renameSync(`${file}.tmp`, file);
}

const readManifest = (file) =>
  fs.existsSync(file) ? new Map(Object.entries(JSON.parse(fs.readFileSync(file, "utf8")))) : new Map();
const writeManifest = (file, manifest) => writeAtomic(file, JSON.stringify(Object.fromEntries(manifest)));

// Just the flat `key: value` subset secrets/filen.yaml uses.
function parseCredentials(text) {
  const values = {};
  for (const line of text.split("\n")) {
    const m = line.match(/^(\w+):\s*(.*?)\s*$/);
    if (!m) continue;
    const [, key, raw] = m;
    // Parse errors may quote their input, and they end up in the journal.
    const bad = () => new Error(`credential file: can't parse ${key} (supported: plain, '...' or "..." without trailing comment)`);
    if (raw.startsWith('"')) {
      try {
        values[key] = JSON.parse(raw);
      } catch {
        throw bad();
      }
    } else if (raw.startsWith("'")) {
      if (raw.length < 2 || !raw.endsWith("'")) throw bad();
      values[key] = raw.slice(1, -1).replaceAll("''", "'");
    } else values[key] = raw.replace(/\s+#.*$/, "");
  }
  for (const key of ["filen_user", "filen_password"]) {
    if (!values[key]) throw new Error(`credential file has no ${key}`);
  }
  return { email: values.filen_user, password: values.filen_password };
}

async function login(options = {}) {
  // Lazy: the pure functions below are tested without the SDK installed.
  const { FilenSDK } = require("@filen/sdk");
  const dir = process.env.CREDENTIALS_DIRECTORY;
  if (!dir) throw new Error("no $CREDENTIALS_DIRECTORY: run under systemd with LoadCredential=filen:...");
  const sdk = new FilenSDK(options);
  await sdk.login(parseCredentials(fs.readFileSync(path.join(dir, "filen"), "utf8")));
  return sdk;
}

async function cloudTree(sdk, cloudRoot) {
  const root = await sdk.fs().stat({ path: cloudRoot });
  return sdk.cloud().getDirectoryTree({ uuid: root.uuid, skipCache: true });
}

async function sync(localRoot, cloudRoot, stateDir) {
  const manifestPath = path.join(stateDir, "manifest.json");
  const { files: local, symlinks } = walk(localRoot);
  const manifest = readManifest(manifestPath);

  const sdk = await login({ metadataCache: true });
  const tree = await cloudTree(sdk, cloudRoot);
  const cloud = new Map(
    Object.entries(tree).filter(([, item]) => item.type === "file").map(([p, item]) => [p, item.size]),
  );

  const { upload, adopt, report } = differences({ local, manifest, cloud, symlinks });
  const record = (p) => manifest.set(p, { cloud: local.get(p)[0], local: local.get(p) });
  adopt.forEach(record);
  let uploaded = 0;
  for (const p of upload) {
    try {
      await sdk.fs().upload({ path: `${cloudRoot}${p}`, source: path.join(localRoot, p) });
      record(p);
      uploaded += 1;
      if (uploaded % 50 === 0) writeManifest(manifestPath, manifest);
    } catch (err) {
      report.push(["upload-failed", p]);
      console.error(`upload failed: ${p}: ${err.message}`);
    }
  }
  writeManifest(manifestPath, manifest);
  writeAtomic(path.join(stateDir, "report.tsv"), report.map(([k, p]) => `${k}\t${p}\n`).join(""));
  console.log(`uploaded ${uploaded}, adopted ${adopt.length}, ${report.length} differences reported`);
}

async function ls(cloudRoot = "/backups") {
  const tree = await cloudTree(await login(), cloudRoot);
  const lines = Object.entries(tree)
    .filter(([p]) => p && p !== "/")
    .map(([p, item]) => (item.type === "file" ? `${p}\t${item.size}` : `${p}/`));
  lines.sort().forEach((l) => console.log(l));
}

function acceptCmd(localRoot, stateDir, prefix) {
  const manifestPath = path.join(stateDir, "manifest.json");
  const manifest = readManifest(manifestPath);
  const accepted = accept(manifest, walk(localRoot).files, prefix);
  writeManifest(manifestPath, manifest);
  accepted.forEach((p) => console.log(`accepted ${p}`));
  console.log(`accepted ${accepted.length} local change(s) under ${prefix}; the cloud copies are unchanged`);
}

if (require.main === module) {
  const [cmd, ...args] = process.argv.slice(2);
  const run = { sync, ls, accept: acceptCmd }[cmd];
  if (!run) {
    console.error("usage: filen_backup.js sync|ls|accept ...");
    process.exit(2);
  }
  Promise.resolve(run(...args)).then(
    () => process.exit(0),
    (err) => {
      console.error(err);
      process.exit(1);
    },
  );
}

module.exports = { differences, accept, walk, parseCredentials };
