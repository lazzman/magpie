import { createPrivateKey, createPublicKey, sign, verify } from "node:crypto";
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const [versionArg, sumsPath, sigPath] = process.argv.slice(2);
if (!versionArg || !sumsPath || !sigPath) {
  console.error("Usage: node scripts/personal-release-sign.mjs <version> <SHA256SUMS> <SHA256SUMS.sig>");
  process.exit(1);
}

const version = versionArg.replace(/^v/, "").trim();
if (!/^\d+\.\d+\.\d+$/.test(version)) {
  throw new Error(`Invalid release version: ${versionArg}`);
}

const defaultKeyPath = join(homedir(), ".config", "magpie", "personal-release-signing-key.pem");
const keyFile = process.env.PERSONAL_UPDATE_SIGNING_KEY_FILE?.trim() || defaultKeyPath;
let privatePem = process.env.PERSONAL_UPDATE_SIGNING_KEY?.trim() || "";
if (!privatePem && existsSync(keyFile)) {
  privatePem = readFileSync(keyFile, "utf8").trim();
}
if (!privatePem) {
  throw new Error("Missing PERSONAL_UPDATE_SIGNING_KEY env var or key file at " + keyFile);
}

const root = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const trustFile = readFileSync(join(root, "internal/update/personal_trust.go"), "utf8");
const embeddedKey = trustFile.match(/var personalSigningKey = "([^"]+)"/)?.[1];
const rawPub = Buffer.from(embeddedKey || "", "base64");
if (rawPub.length !== 32) {
  throw new Error("Embedded personalSigningKey in internal/update/personal_trust.go is invalid");
}

const publicKey = createPublicKey({
  key: Buffer.concat([Buffer.from("302a300506032b6570032100", "hex"), rawPub]),
  format: "der",
  type: "spki",
});
const privateKey = createPrivateKey({ key: privatePem, format: "pem", type: "pkcs8" });

const sums = readFileSync(sumsPath, "utf8");
const payload = Buffer.from("magpie release " + version + "\n" + sums, "utf8");
const signature = sign(null, payload, privateKey);

if (!verify(null, payload, publicKey, signature)) {
  throw new Error("PERSONAL_UPDATE_SIGNING_KEY does not match embedded personalSigningKey");
}

writeFileSync(sigPath, signature.toString("base64") + "\n", "utf8");
console.log("Signed " + sumsPath + " for magpie " + version + " -> " + sigPath);
