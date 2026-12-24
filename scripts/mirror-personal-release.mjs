import { spawnSync } from "node:child_process";
import { createHash, createPublicKey, verify } from "node:crypto";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { basename, dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const upstream = "yetone/magpie-releases";
const personal = "lazzman/magpie-releases";
const root = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const args = process.argv.slice(2);
const pinned = args.filter((arg) => arg.startsWith("--tag="));
const options = new Set(args.filter((arg) => !arg.startsWith("--tag=")));
if ([...options].some((option) => !["--publish", "--channels"].includes(option))) {
  throw new Error("Usage: node scripts/mirror-personal-release.mjs [--channels] [--publish] [--tag=v0.1.N]");
}
const cache = resolve(root, "../release-mirror");
const trustRoot = join(root, "internal/update/attest_root.json");
const identity = "^https://github\\.com/yetone/magpie-releases/\\.github/workflows/release\\.yml@refs/(heads/main|tags/v[0-9A-Za-z.+-]+)$";
const keyText = readFileSync(join(root, "internal/update/signed.go"), "utf8").match(/var signingKey = "([^"]+)"/)?.[1];
const keyBytes = Buffer.from(keyText || "", "base64");
if (keyBytes.length !== 32) throw new Error("The embedded Ed25519 public key is invalid");
const publicKey = createPublicKey({ key: Buffer.concat([Buffer.from("302a300506032b6570032100", "hex"), keyBytes]), format: "der", type: "spki" });

function gh(...args) {
  const result = spawnSync("gh", args, { encoding: "utf8", maxBuffer: 32 << 20 });
  if (result.error) throw result.error;
  if (result.status !== 0) throw new Error(`gh ${args.join(" ")}: ${result.stderr.trim()}`);
  return result.stdout;
}
const api = (path) => JSON.parse(gh("api", path));
const hashFile = (file) => createHash("sha256").update(readFileSync(file)).digest("hex");
const validTag = (tag) => /^v[0-9]+\.[0-9]+\.[0-9]+(?:[-+][0-9A-Za-z.-]+)?$/.test(tag);
const listPersonalReleases = () => gh("api", "--paginate", `repos/${personal}/releases?per_page=100`, "--jq", ".[] | {id,tag_name,draft,prerelease,assets:[.assets[]|{name,size,digest}]} | @json")
  .trim().split("\n").filter(Boolean).map((line) => JSON.parse(line));
function compareTags(left, right) {
  const first = left.slice(1).split(/[.+-]/).slice(0, 3).map(Number);
  const second = right.slice(1).split(/[.+-]/).slice(0, 3).map(Number);
  for (let index = 0; index < 3; index++) {
    if (first[index] !== second[index]) return Math.sign(first[index] - second[index]);
  }
  return 0;
}
if (pinned.length > 1 || pinned.length === 1 && !validTag(pinned[0].slice(6))) throw new Error("--tag must name one version tag");

const repo = api(`repos/${personal}`);
if (repo.full_name !== personal || repo.owner?.login !== "lazzman" || !repo.fork || repo.parent?.full_name !== upstream || !repo.permissions?.push) {
  throw new Error(`The writable personal fork is not ${personal}`);
}
const target = api(`repos/${personal}/commits/${repo.default_branch}`).sha;
const newest = api(`repos/${upstream}/releases/${pinned.length ? "tags/" + pinned[0].slice(6) : "latest"}`);
if (!validTag(newest.tag_name) || newest.draft || newest.prerelease) throw new Error("The newest release is not a public version");
const picks = {};
if (options.has("--channels")) {
  for (const channel of ["stable", "daily"]) {
    const file = api(`repos/yetone/magpie/contents/${channel}.json?ref=channels`);
    const text = Buffer.from(file.content, "base64").toString("utf8");
    const pick = JSON.parse(text);
    const tag = `v${String(pick.version).replace(/^v/, "")}`;
    if (!validTag(tag)) throw new Error(`${channel} has no valid version`);
    picks[channel] = { tag, text };
  }
}
const tags = [...new Set([...Object.values(picks).map((pick) => pick.tag), newest.tag_name])];
const prepared = [];
for (const tag of tags) {
  const release = tag === newest.tag_name ? newest : api(`repos/${upstream}/releases/tags/${tag}`);
  if (release.tag_name !== tag || release.draft || release.prerelease) throw new Error(`${tag} is not a public release`);
  const dir = join(cache, tag, "assets");
  mkdirSync(dir, { recursive: true });
  writeFileSync(join(cache, tag, "upstream.json"), JSON.stringify(release, null, 2) + "\n");
  for (const asset of release.assets) {
    if (basename(asset.name) !== asset.name || !/^[0-9A-Za-z_.+-]+$/.test(asset.name)) throw new Error(`Unsafe release asset: ${asset.name}`);
  }
  console.log(`${tag}: fetching signed checksums`);
  gh("release", "download", tag, "--repo", upstream, "--dir", dir, "--pattern", "SHA256SUMS", "--pattern", "SHA256SUMS.sig", "--skip-existing");
  const sums = readFileSync(join(dir, "SHA256SUMS"), "utf8");
  const signatureText = readFileSync(join(dir, "SHA256SUMS.sig"), "utf8").trim();
  const signature = Buffer.from(signatureText, "base64");
  if (signatureText !== signature.toString("base64") || signature.length !== 64 || !verify(null, Buffer.from(`magpie release ${tag.slice(1)}\n${sums}`), publicKey, signature)) {
    throw new Error(`${tag}: the Ed25519 signature does not hold`);
  }
  const signed = new Map(sums.trim().split("\n").map((line) => {
    const match = line.match(/^([0-9a-fA-F]{64})\s+\*?([^\s]+)$/);
    if (!match) throw new Error(`${tag}: invalid checksum line`);
    return [match[2], match[1].toLowerCase()];
  }));
  console.log(`${tag}: downloading ${release.assets.length} original assets`);
  gh("release", "download", tag, "--repo", upstream, "--dir", dir, "--skip-existing");
  const files = new Map();
  for (const asset of release.assets) {
    const file = join(dir, asset.name);
    const bytes = readFileSync(file);
    const digest = createHash("sha256").update(bytes).digest("hex");
    if (bytes.length !== asset.size || asset.digest !== `sha256:${digest}`) throw new Error(`${tag}: ${asset.name} differs from GitHub's asset`);
    if (!["SHA256SUMS", "SHA256SUMS.sig"].includes(asset.name) && signed.get(asset.name) !== digest) {
      throw new Error(`${tag}: ${asset.name} differs from the signed checksum`);
    }
    files.set(asset.name, { file, digest, size: bytes.length });
  }
  for (const name of signed.keys()) {
    if (!files.has(name)) throw new Error(`${tag}: signed asset ${name} is missing`);
  }
  const sumsDigest = files.get("SHA256SUMS").digest;
  const response = api(`repos/${upstream}/attestations/sha256:${sumsDigest}`);
  const bundles = response.attestations?.map((attestation) => attestation.bundle).filter(Boolean);
  if (!bundles?.length) throw new Error(`${tag}: no build attestation`);
  const bundleFile = join(dir, "attestations.jsonl");
  writeFileSync(bundleFile, bundles.map((bundle) => JSON.stringify(bundle)).join("\n") + "\n");
  console.log(`${tag}: verifying original workflow identity and every asset's build proof`);
  for (const { file } of files.values()) {
    gh("attestation", "verify", file, "--repo", upstream, "--bundle", bundleFile, "--custom-trusted-root", trustRoot, "--cert-identity-regex", identity);
  }
  files.set("attestations.jsonl", { file: bundleFile, digest: hashFile(bundleFile), size: readFileSync(bundleFile).length });
  if (tag === newest.tag_name) {
    for (const [channel, pick] of Object.entries(picks)) {
      const file = join(dir, `${channel}.json`);
      writeFileSync(file, pick.text);
      files.set(`${channel}.json`, { file, digest: hashFile(file), size: Buffer.byteLength(pick.text) });
    }
  }
  prepared.push({ tag, release, files });
  console.log(`${tag}: all ${release.assets.length} original assets verified`);
}

for (const { tag, release, files } of prepared) {
  if (!options.has("--publish")) {
    console.log(`${tag}: verified locally; --publish is required to write ${personal}`);
    continue;
  }
  const listing = listPersonalReleases();
  let existing = listing.find((item) => item.tag_name === tag);
  if (!existing) {
    const notes = join(cache, tag, "notes.md");
    writeFileSync(notes, `${release.body || ""}\n\n---\nByte-for-byte mirror of ${release.html_url}. Original Ed25519 signatures and Sigstore build attestations are preserved; these are not custom fork builds.\n`);
    console.log(`${tag}: creating a draft in ${personal}`);
    gh("release", "create", tag, "--repo", personal, "--target", target, "--title", release.name || tag, "--notes-file", notes, "--draft", "--latest=false");
    existing = listPersonalReleases().find((item) => item.tag_name === tag);
    if (!existing) throw new Error(`${personal} ${tag}: the created draft could not be read`);
  }
  const missing = [];
  for (const [name, item] of files) {
    const present = existing.assets.find((asset) => asset.name === name);
    if (present) {
      if (present.digest !== `sha256:${item.digest}` || present.size !== item.size) throw new Error(`${personal} ${tag}: existing asset ${name} differs; not overwritten`);
    } else {
      missing.push(item.file);
    }
  }
  if (missing.length) {
    console.log(`${tag}: uploading ${missing.length} missing assets`);
    gh("release", "upload", tag, ...missing, "--repo", personal);
  }
  const uploaded = api(`repos/${personal}/releases/${existing.id}`);
  for (const [name, item] of files) {
    const present = uploaded.assets.find((asset) => asset.name === name);
    if (!present || present.digest !== `sha256:${item.digest}` || present.size !== item.size) throw new Error(`${tag}: uploaded asset ${name} did not verify`);
  }
  if (uploaded.draft) {
    const publicReleases = listPersonalReleases().filter((item) => !item.draft && !item.prerelease && validTag(item.tag_name));
    const latest = tag === newest.tag_name && publicReleases.every((item) => compareTags(tag, item.tag_name) >= 0);
    gh("release", "edit", tag, "--repo", personal, "--draft=false", `--latest=${latest}`);
  }
  console.log(`${tag}: verified and published at https://github.com/${personal}/releases/tag/${tag}`);
}
