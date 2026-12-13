// Turns content.mjs into rows to paste in the DEV content sheet.
// Every media item is resolved to a direct file link the sheet accepts
// (jpg / png / mp3 / mp4) and checked against the sheet's size limits.
//
//   node scripts/sheet-demo/build.mjs
//
// Writes scripts/sheet-demo/out/: sections.tsv, categories.tsv, questions.tsv,
// media.json (what each item resolved to, reused on the next run) and
// report.txt. TEST DATA ONLY.

import { existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { categories, sections } from './content.mjs';

const here = dirname(fileURLToPath(import.meta.url));
const out = join(here, 'out');
mkdirSync(out, { recursive: true });
const cacheFile = join(out, 'media.json');
const cache = existsSync(cacheFile) ? JSON.parse(readFileSync(cacheFile, 'utf8')) : {};

const UA = { 'User-Agent': 'hatl3ab-dev-content-script/1.0 (test data)' };
const KB = 1024;
const MB = 1024 * KB;
// Same limits as the server (app_settings.media_max_bytes).
const LIMIT = { category: 500 * KB, image: 2 * MB, audio: 5 * MB, video: 15 * MB };

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
// Wikimedia answers 429 to fast anonymous clients: one request every 1.5 s,
// and wait as long as it asks when it still says 429.
let last = 0;
async function politeFetch(url, init = {}) {
  for (let i = 0; i < 6; i++) {
    await sleep(Math.max(0, last + 1500 - Date.now()));
    last = Date.now();
    let res;
    try {
      res = await fetch(url, { ...init, headers: UA, redirect: 'follow' });
    } catch {
      await sleep(10000); // dropped connection: try again
      continue;
    }
    if (res.status !== 429 && res.status < 500) return res;
    await sleep(1000 * (Number(res.headers.get('retry-after')) || 30));
  }
  throw new Error('request failed: ' + url);
}
async function getJson(url) {
  const res = await politeFetch(url);
  if (!res.ok) throw new Error(`request failed (${res.status}): ${url}`);
  return res.json();
}

/** Size of a file behind a link (follows redirects; thumbs are made on the first GET). */
async function sizeOf(url) {
  let res = await politeFetch(url, { method: 'HEAD' });
  if (!res.ok || !res.headers.get('content-length')) {
    res = await politeFetch(url);
    if (!res.ok) return null;
    return (await res.arrayBuffer()).byteLength;
  }
  return Number(res.headers.get('content-length'));
}

const COMMONS = 'https://commons.wikimedia.org/w/api.php?format=json&formatversion=2&';
const used = new Set();
const missing = [];

async function commonsPages(params) {
  const data = await getJson(COMMONS + new URLSearchParams(params));
  const pages = data.query?.pages ?? [];
  return pages.sort((a, b) => (a.index ?? 0) - (b.index ?? 0));
}

async function imageFrom(pages, width, limit) {
  for (const p of pages) {
    const info = p.imageinfo?.[0];
    if (!info || used.has(p.title)) continue;
    if (!/image\/(jpeg|png|svg|tiff|webp)/.test(info.mime ?? '')) continue;
    const link = (info.thumburl ?? info.url).replace(/^http:/, 'https:').split('?')[0];
    if (!/\.(jpe?g|png|webp)$/i.test(link.split('?')[0])) continue;
    const size = await sizeOf(link);
    if (!size || size > limit) continue;
    used.add(p.title);
    return { link, size, source: p.title, license: info.extmetadata?.LicenseShortName?.value ?? '' };
  }
  return null;
}

async function audioFrom(pages) {
  for (const p of pages) {
    const info = p.videoinfo?.[0];
    if (!info || used.has(p.title)) continue;
    // Recordings of someone saying a word (En-uk-donkey.ogg, LL-Q...), not the sound itself.
    if (/^File:([A-Za-z]{2,3}-|LL-)/.test(p.title)) continue;
    const duration = Number(info.duration ?? 0);
    if (duration && (duration < 1 || duration > 240)) continue;
    const mp3 = /\.mp3$/i.test(info.url)
      ? info.url
      : (info.derivatives ?? []).find((d) => /audio\/mpeg/.test(d.type ?? '') || /\.mp3$/i.test(d.src))?.src;
    if (!mp3) continue;
    const link = mp3.replace(/^http:/, 'https:').split('?')[0];
    const size = await sizeOf(link);
    if (!size || size > LIMIT.audio) continue;
    used.add(p.title);
    return { link, size, source: p.title, seconds: Math.round(duration), license: info.extmetadata?.LicenseShortName?.value ?? '' };
  }
  return null;
}

async function nasaVideo(words) {
  const data = await getJson('https://images-api.nasa.gov/search?' + new URLSearchParams({ q: words, media_type: 'video', page_size: '25' }));
  for (const item of data.collection.items) {
    const found = await nasaAsset(item.data[0].nasa_id, item.data[0].title);
    if (found) return found;
  }
  return null;
}

/** One NASA video by its id: its small mp4, if under 12 MB. */
async function nasaAsset(id, title = id) {
  {
    if (used.has(id)) return null;
    let files;
    try {
      files = (await getJson(`https://images-api.nasa.gov/asset/${encodeURIComponent(id)}`)).collection.items.map((i) => i.href);
    } catch {
      return null;
    }
    for (const kind of ['~mobile.mp4', '~small.mp4', '~preview.mp4']) {
      const href = files.find((f) => f.endsWith(kind));
      if (!href) continue;
      const link = encodeURI(decodeURI(href.replace(/^http:/, 'https:')));
      const size = await sizeOf(link);
      if (!size || size > 12 * MB) continue;
      used.add(id);
      return { link, size, source: `NASA ${id}: ${title}`, license: 'NASA (public domain)' };
    }
  }
  return null;
}

async function resolve(media, { category = false } = {}) {
  if (!media) return null;
  const key = JSON.stringify(media);
  if (cache[key]) {
    used.add(cache[key].source.startsWith('NASA ') ? cache[key].source.slice(5).split(':')[0] : cache[key].source);
    return cache[key];
  }
  const width = String(media.width ?? 1280);
  const imageLimit = category ? LIMIT.category : LIMIT.image;
  let found = null;
  if (media.commons) {
    const pages = await commonsPages({
      action: 'query', titles: 'File:' + media.commons, prop: 'imageinfo|videoinfo',
      iiprop: 'url|mime|size|extmetadata', iiurlwidth: width, viprop: 'url|size|derivatives|extmetadata',
    });
    found = media.type === 'audio' ? await audioFrom(pages) : await imageFrom(pages, width, imageLimit);
  } else if (media.search) {
    const filter = media.type === 'audio' ? 'filetype:audio' : 'filetype:bitmap';
    const pages = await commonsPages({
      action: 'query', generator: 'search', gsrnamespace: '6', gsrlimit: '15',
      gsrsearch: `${media.search} ${filter}`, prop: 'imageinfo|videoinfo',
      iiprop: 'url|mime|size|extmetadata', iiurlwidth: width, viprop: 'url|size|derivatives|extmetadata',
    });
    found = media.type === 'audio' ? await audioFrom(pages) : await imageFrom(pages, width, imageLimit);
  } else if (media.nasaId) {
    found = await nasaAsset(media.nasaId);
  } else if (media.nasa) {
    found = await nasaVideo(media.nasa);
  }
  if (!found) {
    missing.push(key);
    return null;
  }
  cache[key] = found;
  writeFileSync(cacheFile, JSON.stringify(cache, null, 2));
  return found;
}

// ---------------------------------------------------------------------------

const tsv = (rows) => rows.map((r) => r.map((c) => String(c ?? '').replace(/[\t\r\n]+/g, ' ')).join('\t')).join('\r\n') + '\r\n';
const report = [];
const size = (b) => (b >= MB ? (b / MB).toFixed(1) + ' MB' : Math.ceil(b / KB) + ' KB');

const sectionRows = sections.map((s) => [s.code, s.ar, s.franco, s.sort, 'TRUE']);

const categoryRows = [];
const questionRows = [];
let next = 1001;
const KIND = { paid: 'مدفوع', free: 'مجاني', trial: 'تجريبي' };

for (const [i, c] of categories.entries()) {
  const image = await resolve(c.image, { category: true });
  categoryRows.push([c.code, c.section, c.ar, c.franco, c.desc, '', image?.link ?? '', i + 1, 'TRUE']);
  report.push(`\n${c.code} ${c.ar}${c.mode ? ' (' + c.mode + ')' : ''}${image ? `  image: ${image.source} ${size(image.size)}` : '  (no image)'}`);
  const add = async (kind, value, item) => {
    const media = await resolve(item.media);
    const answerMedia = await resolve(item.answerMedia);
    const code = 'Q-' + String(next++).padStart(5, '0');
    questionRows.push([code, `${c.code} · ${c.ar}`, KIND[kind], value, item.text, media?.link ?? '', item.answer, answerMedia?.link ?? '', 'TRUE']);
    report.push(`  ${code} ${KIND[kind]} ${value || '-'}  ${item.answer}` + (media ? `  <- ${media.source} ${size(media.size)}${media.seconds ? ' ' + media.seconds + 's' : ''}` : ''));
  };
  for (const kind of ['paid', 'free']) {
    for (const value of [200, 400, 600]) {
      for (const item of c[kind][value]) await add(kind, value, item);
    }
  }
  await add('trial', '', c.trial);
  process.stdout.write('.');
}

writeFileSync(join(out, 'sections.tsv'), tsv(sectionRows));
writeFileSync(join(out, 'categories.tsv'), tsv(categoryRows));
writeFileSync(join(out, 'questions.tsv'), tsv(questionRows));
writeFileSync(join(out, 'report.txt'), report.join('\n') + '\n');
if (missing.length) console.log('\nMISSING (no file found):\n' + missing.join('\n'));
console.log(`\n${sectionRows.length} sections, ${categoryRows.length} categories, ${questionRows.length} questions`);
