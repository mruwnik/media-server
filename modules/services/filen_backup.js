// Upload-only backup of a local tree to Filen. Uploads files the cloud has
// never had and nothing else: no overwrites, no deletes, no downloads.
// Anything that changed or vanished on either side is written to the report
// (one "kind<TAB>path" line each) for the health check to alert on.
//
// usage: node filen_backup.js <sdk dir> <local root> <cloud root> <state dir>
// env:   FILEN_EMAIL, FILEN_PASSWORD
"use strict";
const fs = require("fs");
const path = require("path");

const [sdkDir, localRoot, cloudRoot, stateDir] = process.argv.slice(2);
const { FilenSDK } = require(path.join(sdkDir, "@filen/sdk"));
const manifestPath = path.join(stateDir, "manifest.json");
const reportPath = path.join(stateDir, "report.tsv");
// The state job rotates its dated archives locally; the cloud keeps them all.
const rotatedPrefix = "/ahiru-state/";

// Local symlinks: not uploaded, but the old two-way sync put their targets in
// the cloud, so they must not count as "only in cloud".
const symlinks = new Set();

function walk(dir, rel = "", out = new Map()) {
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
    // Left behind by the old `filen sync`.
    if (entry.name.startsWith(".filenignore")) continue;
    if (entry.isSymbolicLink()) symlinks.add(r);
    else if (entry.isDirectory()) walk(abs, r, out);
    else if (entry.isFile()) {
      const st = fs.statSync(abs);
      out.set(r, [st.size, Math.floor(st.mtimeMs)]);
    }
  }
  return out;
}

function writeAtomic(file, data) {
  fs.writeFileSync(`${file}.tmp`, data);
  fs.renameSync(`${file}.tmp`, file);
}

async function main() {
  const local = walk(localRoot);
  const manifest = fs.existsSync(manifestPath)
    ? new Map(Object.entries(JSON.parse(fs.readFileSync(manifestPath, "utf8"))))
    : new Map();
  const save = () => writeAtomic(manifestPath, JSON.stringify(Object.fromEntries(manifest)));

  const sdk = new FilenSDK({ metadataCache: true });
  await sdk.login({ email: process.env.FILEN_EMAIL, password: process.env.FILEN_PASSWORD });
  const root = await sdk.fs().stat({ path: cloudRoot });
  const tree = await sdk.cloud().getDirectoryTree({ uuid: root.uuid, skipCache: true });
  const cloud = new Map(
    Object.entries(tree).filter(([, item]) => item.type === "file").map(([p, item]) => [p, item.size]),
  );

  const report = [];
  const note = (kind, p) => report.push(`${kind}\t${p}`);
  const uploaded = new Set();

  for (const [p, [size, mtime]] of local) {
    const known = manifest.get(p);
    if (known) {
      if (known[0] !== size || known[1] !== mtime) note("changed-locally", p);
      continue;
    }
    if (cloud.has(p)) {
      // Already up there (e.g. from the old two-way sync): adopt it if it matches.
      if (cloud.get(p) === size) manifest.set(p, [size, mtime]);
      else note("differs-from-cloud", p);
      continue;
    }
    try {
      await sdk.fs().upload({ path: `${cloudRoot}${p}`, source: path.join(localRoot, p) });
      manifest.set(p, [size, mtime]);
      uploaded.add(p);
      if (uploaded.size % 50 === 0) save();
    } catch (err) {
      note("upload-failed", p);
      console.error(`upload failed: ${p}: ${err.message}`);
    }
  }
  save();

  for (const [p, [size]] of manifest) {
    if (!local.has(p) && !p.startsWith(rotatedPrefix)) note("missing-locally", p);
    if (!cloud.has(p)) {
      if (!uploaded.has(p)) note("missing-in-cloud", p);
    } else if (cloud.get(p) !== size) note("changed-in-cloud", p);
  }
  for (const p of cloud.keys()) {
    const viaSymlink = [...symlinks].some((l) => p === l || p.startsWith(`${l}/`));
    if (!manifest.has(p) && !local.has(p) && !viaSymlink) note("only-in-cloud", p);
  }

  writeAtomic(reportPath, report.map((l) => `${l}\n`).join(""));
  console.log(`uploaded ${uploaded.size}, ${report.length} differences reported`);
  process.exit(0);
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
