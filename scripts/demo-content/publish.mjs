// Publishes the demo content (content.mjs) the same way the Google Sheet does:
// content-publish "media-plan" -> upload each file -> "publish".
// TEST DATA ONLY: refuses to run against a project that is not local or dev.
//
//   npm run demo:publish -- local
//   npm run demo:publish -- cloud      (the linked dev project; uses supabase/.env.cloud)
//
// Media is generated with ffmpeg into a temp folder (needs ffmpeg on PATH).

import { execFileSync, execSync } from "node:child_process";
import { createHash } from "node:crypto";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { categories, sections } from "./content.mjs";

const target = process.argv[2];
const DEV_REF = "dtyqroezsxgozmipbbmv"; // hatl3ab-dev (never production)
if (!["local", "cloud"].includes(target)) {
  console.error("usage: npm run demo:publish -- local|cloud");
  process.exit(1);
}

const readEnv = (file) => Object.fromEntries(
  readFileSync(file, "utf8").split(/\r?\n/).filter((l) => /^\w+=/.test(l))
    .map((l) => [l.slice(0, l.indexOf("=")), l.slice(l.indexOf("=") + 1).replace(/^"|"$/g, "")]),
);
const base = target === "local"
  ? JSON.parse(execSync("npx supabase status -o json", { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] }).replace(/^[^{]*/, "")).API_URL
  : `https://${DEV_REF}.supabase.co`;
const secret = readEnv(target === "local" ? "supabase/.env" : "supabase/.env.cloud").CONTENT_PUBLISH_SECRET;
if (!secret) throw new Error("CONTENT_PUBLISH_SECRET missing");

// ---------------------------------------------------------------------------
// Media generation (ffmpeg)
// ---------------------------------------------------------------------------
const dir = mkdtempSync(join(tmpdir(), "hatl3ab-demo-"));
const FONT = "C\\:/Windows/Fonts/arialbd.ttf";
const HEX = { red: "0xE53935", blue: "0x1E88E5", green: "0x43A047", yellow: "0xFDD835" };
const ffmpeg = (args) => execFileSync("ffmpeg", ["-hide_banner", "-loglevel", "error", "-y", ...args]);
let counter = 0;

function textFilter(lines, size, color = "white") {
  const step = size * 1.5;
  const top = `(h-${step * lines.length})/2`;
  return lines.map((line, i) => {
    const file = join(dir, `t${counter}_${i}.txt`);
    writeFileSync(file, line);
    return `drawtext=fontfile='${FONT}':textfile='${file.replace(/\\/g, "/").replace(":", "\\:")}':fontcolor=${color}` +
      `:fontsize=${size}:x=(w-text_w)/2:y=${top}+${i * step}`;
  }).join(",");
}

function render(media, bg) {
  counter++;
  if (media.type === "image") {
    const file = join(dir, `m${counter}.png`);
    const size = media.big ? 96 : 54;
    ffmpeg(["-f", "lavfi", "-i", `color=c=${bg}:s=1280x720`, "-vf", textFilter(media.lines, size), "-frames:v", "1", file]);
    return { file, ext: "png" };
  }
  if (media.type === "audio") {
    const file = join(dir, `m${counter}.mp3`);
    const end = Math.max(...media.tones.map(([, s, d]) => s + d)) + 0.8;
    const expr = media.tones.map(([hz, s, d]) => `0.6*sin(2*PI*${hz}*t)*between(t,${s},${(s + d).toFixed(3)})`).join("+");
    ffmpeg(["-f", "lavfi", "-i", `aevalsrc='${expr}':s=44100:d=${end.toFixed(2)}`, "-c:a", "libmp3lame", "-b:a", "96k", file]);
    return { file, ext: "mp3" };
  }
  // video: colored squares appearing one after another
  const file = join(dir, `m${counter}.mp4`);
  const end = Math.max(...media.boxes.map(([, s, d]) => s + d)) + 0.8;
  const boxes = media.boxes.map(([c, s, d]) =>
    `drawbox=x=(iw-200)/2:y=(ih-200)/2:w=200:h=200:color=${HEX[c]}:t=fill:enable='between(t,${s},${(s + d).toFixed(3)})'`).join(",");
  ffmpeg(["-f", "lavfi", "-i", `color=c=0x202124:s=640x360:r=30:d=${end.toFixed(2)}`, "-vf", boxes,
    "-c:v", "libx264", "-pix_fmt", "yuv420p", "-preset", "veryfast", "-crf", "28", "-movflags", "+faststart", file]);
  return { file, ext: "mp4" };
}

// ---------------------------------------------------------------------------
// Build the payload like the sheet does
// ---------------------------------------------------------------------------
const uploads = new Map(); // "source|version|bucket" -> { item, file }
function mediaRef(media, bg, bucket) {
  if (!media) return null;
  const { file, ext } = render(media, bg);
  const version = createHash("sha256").update(readFileSync(file)).digest("hex").slice(0, 16);
  const source = `demo:${version}.${ext}`;
  uploads.set(`${source}|${version}|${bucket}`, {
    item: { source, version, bucket, ext, size: readFileSync(file).length }, file,
  });
  return { source, version };
}

const payload = { sections: [], categories: [], questions: [] };
sections.forEach((s, i) => payload.sections.push({ row: i + 2, ...s, is_active: true }));
let questionNo = 90001;
categories.forEach((c, i) => {
  const { questions, color, ...category } = c;
  payload.categories.push({
    row: i + 2, ...category, sort: i + 1, is_active: true,
    image: mediaRef({ type: "image", lines: [c.name_ar] }, color, "category-images"),
  });
  for (const [kind, value, question, answer, qMedia, aMedia] of questions) {
    payload.questions.push({
      row: payload.questions.length + 2,
      code: `Q-${questionNo++}`, category_code: c.code, kind, value,
      question_text: question, answer_text: answer, is_active: true,
      question_media: mediaRef(qMedia, color, "question-media"),
      answer_media: mediaRef(aMedia, "0x2E7D32", "question-media"),
    });
  }
});

// ---------------------------------------------------------------------------
// Publish
// ---------------------------------------------------------------------------
const call = async (body) => {
  const res = await fetch(`${base}/functions/v1/content-publish`, {
    method: "POST", headers: { "Content-Type": "application/json", "x-publish-secret": secret }, body: JSON.stringify(body),
  });
  const json = await res.json();
  if (!res.ok) throw new Error(`content-publish ${res.status}: ${JSON.stringify(json)}`);
  return json;
};

try {
  const entries = [...uploads.values()];
  let uploaded = 0;
  for (let i = 0; i < entries.length; i += 50) {
    const chunk = entries.slice(i, i + 50);
    const plan = await call({ action: "media-plan", items: chunk.map((e) => e.item) });
    for (const [j, planned] of plan.items.entries()) {
      if (planned.error) throw new Error(`media ${chunk[j].item.source}: ${planned.error}`);
      if (!planned.needs_upload) continue;
      const types = { png: "image/png", mp3: "audio/mpeg", mp4: "video/mp4" };
      const res = await fetch(base + planned.upload_url, {
        method: "PUT", headers: { "Content-Type": types[chunk[j].item.ext] }, body: readFileSync(chunk[j].file),
      });
      if (!res.ok) throw new Error(`upload ${chunk[j].item.source}: ${res.status} ${await res.text()}`);
      uploaded++;
    }
  }
  const result = await call({ action: "publish", payload });
  console.log(`target: ${target} (${base})`);
  console.log(`media files: ${entries.length}, uploaded now: ${uploaded}`);
  console.log(`sections ${payload.sections.length}, categories ${payload.categories.length}, questions ${payload.questions.length}`);
  console.log(`changed: ${JSON.stringify(result.changed)}`);
  if (result.errors?.length) {
    console.error("errors:", JSON.stringify(result.errors, null, 2));
    process.exitCode = 1;
  }
} finally {
  rmSync(dir, { recursive: true, force: true });
}
