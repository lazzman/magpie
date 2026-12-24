import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { copyFileSync, existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const RELEASE_REPO = "lazzman/magpie-releases";
const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const DIST = join(ROOT, "dist");

function parseArgs(argv) {
  const args = { dryRun: false, allowDirty: false, version: "" };
  for (let index = 0; index < argv.length; index++) {
    const token = argv[index];
    if (token === "--dry-run") {
      args.dryRun = true;
    } else if (token === "--allow-dirty") {
      args.allowDirty = true;
    } else if (token.startsWith("--version=")) {
      args.version = token.slice("--version=".length);
    } else if (token === "--version" && argv[index + 1]) {
      args.version = argv[++index];
    } else {
      throw new Error("Usage: node scripts/personal-release-local.mjs [--version=0.2.x] [--dry-run] [--allow-dirty]");
    }
  }
  return args;
}

function run(command, args, opts = {}) {
  const result = spawnSync(command, args, {
    cwd: opts.cwd || ROOT,
    env: opts.env || process.env,
    encoding: "utf8",
    stdio: opts.inherit ? "inherit" : "pipe",
    maxBuffer: 32 << 20,
  });
  if (result.error) throw result.error;
  if (!opts.allowFail && result.status !== 0) {
    const detail = [result.stderr, result.stdout].filter(Boolean).join("\n").trim();
    throw new Error(command + " " + args.join(" ") + (detail ? ": " + detail : " failed with exit " + result.status));
  }
  return result;
}

function sha256File(filePath) {
  return createHash("sha256").update(readFileSync(filePath)).digest("hex");
}

function resolveVersion(overrideVersion) {
  const existingOut = run(
    "gh",
    ["api", "--paginate", "repos/" + RELEASE_REPO + "/releases?per_page=100", "--jq", ".[].tag_name"],
    { allowFail: true }
  );
  let maxPatch = 0;
  for (const line of (existingOut.stdout || "").split("\n")) {
    const match = line.trim().match(/^v0\.2\.(\d+)$/);
    if (match) {
      const patch = Number(match[1]);
      if (patch > maxPatch) maxPatch = patch;
    }
  }
  const prevTag = maxPatch > 0 ? "v0.2." + maxPatch : "";

  let version;
  if (overrideVersion) {
    version = overrideVersion.replace(/^v/, "").trim();
    if (!/^\d+\.\d+\.\d+$/.test(version)) {
      throw new Error("Invalid version: " + overrideVersion);
    }
  } else {
    version = "0.2." + (maxPatch + 1);
  }
  const tag = "v" + version;
  const check = run("gh", ["release", "view", tag, "-R", RELEASE_REPO], { allowFail: true });
  if (check.status === 0) {
    throw new Error("Release " + tag + " already exists in " + RELEASE_REPO);
  }
  return { version, tag, prevTag };
}

function main() {
  const args = parseArgs(process.argv.slice(2));
  if (process.platform !== "darwin" || process.arch !== "arm64") {
    throw new Error("personal-release-local.mjs requires macOS arm64 (got " + process.platform + "/" + process.arch + ")");
  }

  if (!args.allowDirty) {
    const dirty = run("git", ["status", "--porcelain"]).stdout.trim();
    if (dirty) {
      throw new Error("Working tree is dirty; commit changes first or pass --allow-dirty:\n" + dirty);
    }
  }

  const ghToken = run("gh", ["auth", "token"]).stdout.trim();
  if (!ghToken) throw new Error("gh auth token returned empty; sign in with gh auth login first");

  const { version, tag, prevTag } = resolveVersion(args.version);
  console.log("Publishing personal release " + tag + " to " + RELEASE_REPO + " (prev: " + (prevTag || "none") + ")");

  mkdirSync(DIST, { recursive: true });
  const prevMetaPath = join(DIST, "prev-meta.json");
  if (prevTag) {
    run("gh", ["release", "download", prevTag, "-R", RELEASE_REPO, "-p", "personal-meta.json", "-O", prevMetaPath, "--clobber"], {
      allowFail: true,
    });
  }

  console.log("1/5 Building macOS app (" + version + ")...");
  run("make", ["app", "VERSION=" + version], { inherit: true });
  run("codesign", ["--force", "--deep", "--sign", "-", "--entitlements", "build/darwin/magpie.entitlements", "magpie.app"], {
    inherit: true,
  });
  run("codesign", ["--verify", "--deep", "--strict", "magpie.app"], { inherit: true });
  const appVer = run("./magpie.app/Contents/MacOS/magpie", ["version"]).stdout.trim();
  console.log("Built app version:", appVer);
  if (!appVer.includes(version)) {
    throw new Error("Built app version mismatch: " + appVer + " (expected " + version + ")");
  }

  const zipPath = join(DIST, "magpie-darwin-arm64.zip");
  run("ditto", ["-c", "-k", "--sequesterRsrc", "--keepParent", "magpie.app", zipPath], { inherit: true });

  console.log("2/5 Building macOS arm64 CLI (" + version + ")...");
  const cliPath = join(DIST, "magpie-cli-darwin-arm64");
  const buildCliCmd = [
    "set -euo pipefail",
    "P=$(sh build/darwin/overlay-go.sh .overlay)",
    'export PATH="${P}${PATH}"',
    '[ -z "$P" ] || unset GOROOT',
    "F=$(sh build/darwin/footprint-overlay.sh .overlay)",
    'CGO_ENABLED=0 GOOS=darwin GOARCH=arm64 go build $F -tags "nogui packedassets packedhelper grpcnotrace" -trimpath -ldflags="-s -w -X main.version=' + version + '" -o dist/magpie-cli-darwin-arm64 .',
  ].join("\n");
  run("sh", ["-c", buildCliCmd], { inherit: true });

  console.log("3/5 Signing SHA256SUMS and writing channel picks...");
  const zipHash = sha256File(zipPath);
  const cliHash = sha256File(cliPath);
  const sumsPath = join(DIST, "SHA256SUMS");
  const sigPath = join(DIST, "SHA256SUMS.sig");
  writeFileSync(sumsPath, zipHash + "  magpie-darwin-arm64.zip\n" + cliHash + "  magpie-cli-darwin-arm64\n", "utf8");
  run("node", ["scripts/personal-release-sign.mjs", version, sumsPath, sigPath], { inherit: true });

  const dailyPath = join(DIST, "daily.json");
  const stablePath = join(DIST, "stable.json");
  writeFileSync(dailyPath, JSON.stringify({ version }) + "\n", "utf8");
  copyFileSync(dailyPath, stablePath);

  console.log("4/5 Generating merged bilingual release notes...");
  const notesPath = join(DIST, "notes.md");
  const metaPath = join(DIST, "personal-meta.json");
  const noteArgs = ["scripts/personal-release-notes.mjs", "--version", version, "--out-notes", notesPath, "--out-meta", metaPath];
  if (existsSync(prevMetaPath)) {
    noteArgs.push("--prev-meta", prevMetaPath);
  }
  run("node", noteArgs, { inherit: true, env: { ...process.env, GITHUB_TOKEN: ghToken } });

  if (args.dryRun) {
    console.log("Dry run complete; artifacts staged in " + DIST);
    return;
  }

  console.log("5/5 Publishing GitHub Release " + tag + " to " + RELEASE_REPO + "...");
  run(
    "gh",
    [
      "release",
      "create",
      tag,
      "-R",
      RELEASE_REPO,
      "--draft",
      "--title",
      "magpie " + tag,
      "--notes-file",
      notesPath,
      zipPath,
      cliPath,
      sumsPath,
      sigPath,
      dailyPath,
      stablePath,
      metaPath,
    ],
    { inherit: true }
  );
  run("gh", ["release", "edit", tag, "-R", RELEASE_REPO, "--draft=false", "--latest"], { inherit: true });
  console.log("Published https://github.com/" + RELEASE_REPO + "/releases/tag/" + tag);
}

main();
