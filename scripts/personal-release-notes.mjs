import { spawnSync } from "node:child_process";
import { existsSync, readFileSync, writeFileSync } from "node:fs";

const UPSTREAM_SOURCE_REPO = "yetone/magpie";
const UPSTREAM_RELEASES_REPO = "yetone/magpie-releases";
const ZH_MARKER = "<!-- lang:zh -->";
const INSTALL_HEADINGS = new Set(["install", "安装", "安裝", "インストール"]);

function parseArgs(argv) {
  const args = {};
  for (let index = 0; index < argv.length; index++) {
    const key = argv[index];
    if (!key.startsWith("--")) continue;
    const value = argv[index + 1];
    if (!value || value.startsWith("--")) {
      args[key.slice(2)] = true;
    } else {
      args[key.slice(2)] = value;
      index++;
    }
  }
  return args;
}

function run(command, args, allowFail = false) {
  const result = spawnSync(command, args, { encoding: "utf8", maxBuffer: 32 << 20 });
  if (result.error) {
    if (allowFail) return { ok: false, stdout: "", stderr: String(result.error) };
    throw result.error;
  }
  if (result.status !== 0) {
    if (allowFail) return { ok: false, stdout: result.stdout || "", stderr: result.stderr || "" };
    throw new Error(command + " " + args.join(" ") + ": " + (result.stderr || result.stdout).trim());
  }
  return { ok: true, stdout: result.stdout || "", stderr: result.stderr || "" };
}

function parseSemver(raw) {
  const cleaned = String(raw || "").trim().replace(/^v/, "").split("+")[0].split("-")[0];
  const parts = cleaned.split(".");
  if (parts.length !== 3) return null;
  const nums = parts.map((part) => Number(part));
  if (nums.some((num) => !Number.isInteger(num) || num < 0)) return null;
  return nums;
}

function compareSemver(left, right) {
  const first = parseSemver(left);
  const second = parseSemver(right);
  if (!first || !second) return 0;
  for (let index = 0; index < 3; index++) {
    if (first[index] !== second[index]) return first[index] - second[index];
  }
  return 0;
}

async function fetchGitHubJSON(path) {
  const token = process.env.GITHUB_TOKEN || process.env.GH_TOKEN || "";
  const headers = {
    Accept: "application/vnd.github+json",
    "User-Agent": "magpie-personal-release-notes",
  };
  if (token) headers.Authorization = "Bearer " + token;
  const response = await fetch("https://api.github.com/" + path.replace(/^\//, ""), { headers });
  if (!response.ok) {
    throw new Error("GitHub API " + path + " returned " + response.status);
  }
  return response.json();
}

function isAncestor(sha, ref = "HEAD") {
  if (!sha) return false;
  return run("git", ["merge-base", "--is-ancestor", sha, ref], true).ok;
}

function getGitLog(rangeArgs, limit = 40) {
  const result = run(
    "git",
    ["log", "--no-merges", "--pretty=format:%H\t%h\t%s", "-n", String(limit), ...rangeArgs],
    true
  );
  if (!result.ok || !result.stdout.trim()) return [];
  return result.stdout
    .trim()
    .split("\n")
    .filter(Boolean)
    .map((line) => {
      const [sha, shortSha, ...rest] = line.split("\t");
      return { sha, shortSha, subject: rest.join("\t").trim() };
    });
}

async function detectCurrentUpstreamTag() {
  let best = null;
  for (let page = 1; page <= 3; page++) {
    const tags = await fetchGitHubJSON("repos/" + UPSTREAM_SOURCE_REPO + "/tags?per_page=100&page=" + page);
    if (!Array.isArray(tags) || tags.length === 0) break;
    for (const entry of tags) {
      const name = String(entry?.name || "");
      const sha = String(entry?.commit?.sha || "");
      if (!/^v0\.1\.\d+$/.test(name) || !sha) continue;
      if (isAncestor(sha, "HEAD")) {
        if (!best || compareSemver(name, best.tag) > 0) {
          best = { tag: name, sha };
        }
      }
    }
    if (best) break;
    if (tags.length < 100) break;
  }
  return best;
}

function stripInstallSection(markdown) {
  const lines = String(markdown || "").replace(/\r\n/g, "\n").split("\n");
  const kept = [];
  let skipLevel = 0;
  for (const line of lines) {
    const match = line.match(/^(#{1,6})\s+(.*?)\s*#*\s*$/);
    if (match) {
      const level = match[1].length;
      const heading = match[2].trim();
      if (skipLevel > 0 && level <= skipLevel) skipLevel = 0;
      if (INSTALL_HEADINGS.has(heading.toLowerCase())) skipLevel = level;
    }
    if (skipLevel === 0) kept.push(line);
  }
  return kept.join("\n").trim();
}

function splitBilingual(body) {
  const text = String(body || "").replace(/\r\n/g, "\n");
  const markerIndex = text.indexOf(ZH_MARKER);
  if (markerIndex < 0) {
    const en = stripInstallSection(text);
    return { en, zh: en };
  }
  const en = stripInstallSection(text.slice(0, markerIndex));
  const zhRaw = stripInstallSection(text.slice(markerIndex + ZH_MARKER.length));
  return { en, zh: zhRaw || en };
}

function parseSections(markdown) {
  const sections = [];
  let currentSection = null;
  let currentArea = null;
  const ensureSection = (title) => {
    if (!currentSection || currentSection.title !== title) {
      currentSection = { title, areas: [] };
      sections.push(currentSection);
      currentArea = null;
    }
  };
  const ensureArea = (title) => {
    if (!currentSection) ensureSection("");
    if (!currentArea || currentArea.title !== title) {
      currentArea = { title, lines: [] };
      currentSection.areas.push(currentArea);
    }
  };
  for (const rawLine of String(markdown || "").split("\n")) {
    const line = rawLine.trimEnd();
    const h2 = line.match(/^##\s+(.*?)\s*#*\s*$/);
    if (h2) {
      ensureSection(h2[1].trim());
      continue;
    }
    const h3 = line.match(/^###\s+(.*?)\s*#*\s*$/);
    if (h3) {
      ensureArea(h3[1].trim());
      continue;
    }
    if (!line.trim()) continue;
    ensureArea(currentArea ? currentArea.title : "");
    currentArea.lines.push(line);
  }
  return sections;
}

function mergeBilingualSections(releaseBodies, lang) {
  const sectionOrder = [];
  const sectionMap = new Map();

  for (const body of releaseBodies) {
    const parsed = parseSections(body);
    for (const sec of parsed) {
      const secTitle = sec.title || (lang === "zh" ? "上游更新" : "Upstream Changes");
      if (!sectionMap.has(secTitle)) {
        const entry = { title: secTitle, areaOrder: [], areas: new Map() };
        sectionMap.set(secTitle, entry);
        sectionOrder.push(secTitle);
      }
      const targetSec = sectionMap.get(secTitle);
      for (const area of sec.areas) {
        const areaTitle = area.title || "";
        if (!targetSec.areas.has(areaTitle)) {
          targetSec.areas.set(areaTitle, { title: areaTitle, seen: new Set(), lines: [] });
          targetSec.areaOrder.push(areaTitle);
        }
        const targetArea = targetSec.areas.get(areaTitle);
        for (const line of area.lines) {
          const normalized = line.trim();
          if (!normalized || targetArea.seen.has(normalized)) continue;
          targetArea.seen.add(normalized);
          targetArea.lines.push(line);
        }
      }
    }
  }

  const priority = lang === "zh"
    ? ["新功能", "功能", "改进", "优化", "错误修复", "修复", "其他"]
    : ["Features", "Improvements", "Bug Fixes", "Fixes", "Other"];
  const rankOf = (title) => {
    const idx = priority.findIndex((item) => item.toLowerCase() === title.toLowerCase());
    return idx === -1 ? priority.length : idx;
  };
  sectionOrder.sort((left, right) => rankOf(left) - rankOf(right));

  const chunks = [];
  for (const secTitle of sectionOrder) {
    const sec = sectionMap.get(secTitle);
    const areaChunks = [];
    for (const areaTitle of sec.areaOrder) {
      const area = sec.areas.get(areaTitle);
      if (area.lines.length === 0) continue;
      if (areaTitle) {
        areaChunks.push("### " + areaTitle + "\n" + area.lines.join("\n"));
      } else {
        areaChunks.push(area.lines.join("\n"));
      }
    }
    if (areaChunks.length > 0) {
      chunks.push("## " + secTitle + "\n\n" + areaChunks.join("\n\n"));
    }
  }
  return chunks.join("\n\n");
}

async function fetchUpstreamReleases(prevUpstreamTag, currentUpstreamTag) {
  if (!currentUpstreamTag) return [];
  const collected = [];
  const maxInitialCount = 5;
  for (let page = 1; page <= 3; page++) {
    const list = await fetchGitHubJSON("repos/" + UPSTREAM_RELEASES_REPO + "/releases?per_page=100&page=" + page);
    if (!Array.isArray(list) || list.length === 0) break;
    let reachedOlder = false;
    for (const rel of list) {
      if (rel?.draft || rel?.prerelease) continue;
      const tag = String(rel?.tag_name || "").trim();
      if (!/^v0\.1\.\d+$/.test(tag)) continue;
      if (compareSemver(tag, currentUpstreamTag) > 0) continue;
      if (prevUpstreamTag && compareSemver(tag, prevUpstreamTag) <= 0) {
        reachedOlder = true;
        break;
      }
      collected.push({ tag, body: String(rel?.body || "") });
      if (!prevUpstreamTag && collected.length >= maxInitialCount) {
        reachedOlder = true;
        break;
      }
    }
    if (reachedOlder || list.length < 100) break;
  }
  return collected;
}

async function main() {
  const args = parseArgs(process.argv.slice(2));
  const version = String(args.version || "").replace(/^v/, "").trim();
  const outNotes = args["out-notes"] || "dist/notes.md";
  const outMeta = args["out-meta"] || "dist/personal-meta.json";
  const prevMetaPath = args["prev-meta"] || "";

  if (!parseSemver(version)) {
    throw new Error("Invalid --version: " + version);
  }

  let prevMeta = null;
  if (prevMetaPath && existsSync(prevMetaPath)) {
    try {
      prevMeta = JSON.parse(readFileSync(prevMetaPath, "utf8"));
    } catch {
      prevMeta = null;
    }
  }

  const headSha = run("git", ["rev-parse", "HEAD"]).stdout.trim();
  const headShort = headSha.slice(0, 8);

  let upstream = null;
  let upstreamReleases = [];
  try {
    upstream = await detectCurrentUpstreamTag();
    if (upstream) {
      upstreamReleases = await fetchUpstreamReleases(prevMeta?.upstream_tag || "", upstream.tag);
    }
  } catch (err) {
    console.warn("Warning: failed to load upstream release notes:", err.message || err);
  }

  let upstreamBaseSha = upstream?.sha || "";
  if (!upstreamBaseSha) {
    const mergeBase = run("git", ["merge-base", "HEAD", "origin/main"], true);
    if (mergeBase.ok) upstreamBaseSha = mergeBase.stdout.trim();
  }

  const allPersonalCommits = upstreamBaseSha
    ? getGitLog([upstreamBaseSha + "..HEAD"], 40)
    : getGitLog(["HEAD"], 15);
  const allPersonalSubjects = allPersonalCommits.map((commit) => commit.subject);

  let newPersonalCommits = [];
  if (prevMeta?.source_sha && isAncestor(prevMeta.source_sha, "HEAD")) {
    newPersonalCommits = getGitLog([prevMeta.source_sha + "..HEAD"], 40);
  } else if (Array.isArray(prevMeta?.personal_subjects) && prevMeta.personal_subjects.length > 0) {
    const previousSet = new Set(prevMeta.personal_subjects);
    newPersonalCommits = allPersonalCommits.filter((commit) => !previousSet.has(commit.subject));
  } else {
    newPersonalCommits = allPersonalCommits;
  }

  const formatCommits = (commits) => commits.map((commit) => "- " + commit.subject + " (" + "`" + commit.shortSha + "`" + ")");

  const personalEnLines = [];
  const personalZhLines = [];
  if (upstream?.tag) {
    const oldestIncluded = upstreamReleases.length > 0 ? upstreamReleases[upstreamReleases.length - 1].tag : "";
    if (prevMeta?.upstream_tag && compareSemver(upstream.tag, prevMeta.upstream_tag) > 0 && oldestIncluded) {
      personalEnLines.push("- Synced upstream through " + upstream.tag + " (includes " + oldestIncluded + ".." + upstream.tag + ")");
      personalZhLines.push("- 上游已同步至 " + upstream.tag + "（包含 " + oldestIncluded + ".." + upstream.tag + "）");
    } else if (!prevMeta?.upstream_tag) {
      personalEnLines.push("- Based on upstream " + upstream.tag);
      personalZhLines.push("- 基于上游 " + upstream.tag + " 构建");
    }
  }

  if (newPersonalCommits.length > 0) {
    const formatted = formatCommits(newPersonalCommits);
    personalEnLines.push(...formatted);
    personalZhLines.push(...formatted);
  } else if (upstream?.tag) {
    personalEnLines.push("- Rebased personal patches onto upstream " + upstream.tag + " (" + "`" + headShort + "`" + ")");
    personalZhLines.push("- 已将个人定制补丁变基同步至上游 " + upstream.tag + "（" + "`" + headShort + "`" + "）");
  } else {
    personalEnLines.push("- Rebuild from " + "`" + headShort + "`");
    personalZhLines.push("- 基于提交 " + "`" + headShort + "`" + " 重新构建");
  }

  const splitUpstream = upstreamReleases.map((rel) => splitBilingual(rel.body));
  const mergedEnUpstream = mergeBilingualSections(splitUpstream.map((item) => item.en).filter(Boolean), "en");
  const mergedZhUpstream = mergeBilingualSections(splitUpstream.map((item) => item.zh).filter(Boolean), "zh");

  const enParts = ["## Personal Changes\n\n" + personalEnLines.join("\n")];
  if (mergedEnUpstream) enParts.push(mergedEnUpstream);

  const zhParts = ["## 个人定制改动\n\n" + personalZhLines.join("\n")];
  if (mergedZhUpstream) zhParts.push(mergedZhUpstream);

  const notes = enParts.join("\n\n") + "\n\n" + ZH_MARKER + "\n\n" + zhParts.join("\n\n") + "\n";
  writeFileSync(outNotes, notes, "utf8");

  const meta = {
    version,
    source_repo: "lazzman/magpie",
    source_sha: headSha,
    upstream_base_sha: upstreamBaseSha,
    upstream_tag: upstream?.tag || prevMeta?.upstream_tag || "",
    upstream_releases_included: upstreamReleases.map((rel) => rel.tag),
    personal_subjects: allPersonalSubjects,
    generated_at: new Date().toISOString(),
  };
  writeFileSync(outMeta, JSON.stringify(meta, null, 2) + "\n", "utf8");
  console.log("Generated notes -> " + outNotes + " (upstream releases merged: " + upstreamReleases.length + ")");
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
