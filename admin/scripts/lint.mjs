import fs from "node:fs";
import path from "node:path";

const rootDir = path.resolve(import.meta.dirname, "..");

const forbiddenPatterns = [
  { name: "localStorage access", regex: /\blocalStorage\b/ },
  { name: "sessionStorage access", regex: /\bsessionStorage\b/ },
  { name: "document.cookie mutation", regex: /\bdocument\.cookie\b/ },
  { name: "livekit-client import", regex: /\blivekit-client\b/ },
  { name: "dangerouslySetInnerHTML", regex: /\bdangerouslySetInnerHTML\b/ },
  { name: "eval usage", regex: /\beval\s*\(/ },
  { name: "Function constructor", regex: /\bnew\s+Function\s*\(/ },
];

const externalUrlRegex = /(?:src|href|url\s*\()\s*=?["']?\s*https?:\/\//i;

function walk(dir) {
  const results = [];
  if (!fs.existsSync(dir)) return results;
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const full = path.join(dir, entry.name);
    if (entry.isDirectory()) {
      results.push(...walk(full));
    } else {
      results.push(full);
    }
  }
  return results;
}

const errors = [];

const pkg = JSON.parse(fs.readFileSync(path.join(rootDir, "package.json"), "utf8"));
for (const section of ["dependencies", "devDependencies", "optionalDependencies"]) {
  if (pkg[section] && Object.prototype.hasOwnProperty.call(pkg[section], "livekit-client")) {
    errors.push(`package.json ${section} must not include livekit-client`);
  }
}

const sourceFiles = [
  path.join(rootDir, "index.html"),
  ...walk(path.join(rootDir, "src")).filter((f) => /\.(ts|tsx|css|html)$/.test(f)),
];

for (const file of sourceFiles) {
  const rel = path.relative(rootDir, file);
  const content = fs.readFileSync(file, "utf8");
  for (const rule of forbiddenPatterns) {
    if (rule.regex.test(content)) {
      errors.push(`${rel}: forbidden ${rule.name}`);
    }
  }
  if (externalUrlRegex.test(content)) {
    errors.push(`${rel}: external http(s) URL reference detected`);
  }
}

const distIndex = path.join(rootDir, "dist", "index.html");
if (fs.existsSync(distIndex)) {
  const distHtml = fs.readFileSync(distIndex, "utf8");
  if (/https?:\/\//i.test(distHtml)) {
    errors.push("dist/index.html: must not contain external http:// or https:// references");
  }
}

if (errors.length > 0) {
  for (const err of errors) {
    console.error(`LINT ERROR: ${err}`);
  }
  process.exit(1);
}

console.log(`lint ok (${sourceFiles.length} files checked)`);
