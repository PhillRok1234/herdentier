// Draws the link preview (og.png) and app icons as pixel art. No dependencies: writes PNG with node:zlib.
import { deflateSync } from 'node:zlib';
import { writeFileSync } from 'node:fs';

const crcTable = Array.from({ length: 256 }, (_, n) => { let c = n; for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1; return c >>> 0; });
const crc = b => { let c = ~0; for (const x of b) c = crcTable[(c ^ x) & 255] ^ (c >>> 8); return ~c >>> 0; };
function png(w, h, px) {
  const chunk = (type, data) => { const b = Buffer.alloc(12 + data.length); b.writeUInt32BE(data.length); b.write(type, 4); data.copy(b, 8); b.writeUInt32BE(crc(b.subarray(4, 8 + data.length)), 8 + data.length); return b; };
  const raw = Buffer.alloc((w * 3 + 1) * h);
  for (let y = 0; y < h; y++) for (let x = 0; x < w; x++) { const c = px[y * w + x]; raw.set([c >> 16, (c >> 8) & 255, c & 255], y * (w * 3 + 1) + 1 + x * 3); }
  const ihdr = Buffer.alloc(13); ihdr.writeUInt32BE(w); ihdr.writeUInt32BE(h, 4); ihdr.set([8, 2, 0, 0, 0], 8);
  return Buffer.concat([Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]), chunk('IHDR', ihdr), chunk('IDAT', deflateSync(raw, { level: 9 })), chunk('IEND', Buffer.alloc(0))]);
}
const hex = s => parseInt(s.slice(1), 16);
function seeded(n) { let a = n; return () => { a = (a + 0x6d2b79f5) | 0; let t = Math.imul(a ^ (a >>> 15), 1 | a); t ^= t + Math.imul(t ^ (t >>> 7), 61 | t); return ((t ^ (t >>> 14)) >>> 0) / 4294967296; }; }

// Canvas in "art pixels"; each art pixel becomes S×S real pixels.
function art(W, H, S, paint) {
  const a = new Array(W * H).fill(0);
  const rect = (x, y, w, h, c) => { for (let j = Math.max(0, y | 0); j < Math.min(H, (y | 0) + h); j++) for (let i = Math.max(0, x | 0); i < Math.min(W, (x | 0) + w); i++) a[j * W + i] = hex(c); };
  paint(rect, W, H);
  const out = new Array(W * S * H * S);
  for (let y = 0; y < H * S; y++) for (let x = 0; x < W * S; x++) out[y * W * S + x] = a[(y / S | 0) * W + (x / S | 0)];
  return png(W * S, H * S, out);
}
const SHEEP = ['.wwww..', 'wwwwwhh', 'swwwwhe', '.ssss..', '.l..l..'];
const PAL = { w: '#fffdf5', s: '#d8cdb8', h: '#24152b', e: '#24152b', l: '#24152b' };
const YOU = { ...PAL, s: '#e3cf8a', e: '#ffcf3a' }, BLACK = { w: '#3d2f45', s: '#24152b', h: '#120a16', e: '#9a8aa0', l: '#120a16' };
const sheep = (rect, x, y, k = 1, pal = PAL, flip = false) => SHEEP.forEach((row, j) => [...row].forEach((ch, i) => pal[ch] && rect(x + (flip ? 6 - i : i) * k, y + j * k, k, k, pal[ch])));
// 5×7 pixel letters
const G = { S: ['.####', '#....', '#....', '.###.', '....#', '....#', '####.'], H: ['#...#', '#...#', '#...#', '#####', '#...#', '#...#', '#...#'],
  E: ['#####', '#....', '#....', '####.', '#....', '#....', '#####'], P: ['####.', '#...#', '#...#', '####.', '#....', '#....', '#....'],
  L: ['#....', '#....', '#....', '#....', '#....', '#....', '#####'], T: ['#####', '..#..', '..#..', '..#..', '..#..', '..#..', '..#..'],
  D: ['####.', '#...#', '#...#', '#...#', '#...#', '#...#', '####.'], A: ['.###.', '#...#', '#...#', '#####', '#...#', '#...#', '#...#'],
  I: ['#####', '..#..', '..#..', '..#..', '..#..', '..#..', '#####'], Y: ['#...#', '#...#', '.#.#.', '..#..', '..#..', '..#..', '..#..'],
  F: ['#####', '#....', '#....', '####.', '#....', '#....', '#....'], O: ['.###.', '#...#', '#...#', '#...#', '#...#', '#...#', '.###.'],
  C: ['.####', '#....', '#....', '#....', '#....', '#....', '.####'], K: ['#...#', '#..#.', '#.#..', '##...', '#.#..', '#..#.', '#...#'], ' ': Array(7).fill('.....') };
function text(rect, str, x, y, k, col, outline) {
  const draw = (dx, dy, c) => [...str].forEach((ch, n) => G[ch].forEach((row, j) => [...row].forEach((b, i) => b === '#' && rect(x + dx + (n * 6 + i) * k, y + dy + j * k, k, k, c))));
  if (outline) { for (const [dx, dy] of [[-1, 0], [1, 0], [0, -1], [0, 1], [-1, -1], [1, -1], [-1, 1], [1, 1], [2, 2], [1, 2], [2, 1]]) draw(dx * Math.max(1, k / 2), dy * Math.max(1, k / 2), outline); }
  draw(0, 0, col);
}
const textW = (str, k) => (str.length * 6 - 1) * k;
function meadow(rect, W, H, sky, seed) {
  const r = seeded(seed);
  rect(0, 0, W, sky, '#7cb2d2'); rect(0, sky - 6, W, 6, '#8fc0db');
  const hill = (base, amp, f, ph, c) => { for (let x = 0; x < W; x++) { const y = Math.round(base - amp * (.5 + .5 * Math.sin(x * f + ph))); rect(x, y, 1, sky - y + 1, c); } };
  hill(sky - 1, 6, .07, 1.3, '#6a9a83'); hill(sky + 1, 4, .11, 4, '#3f7d34');
  rect(0, sky, W, H - sky, '#4e9139');
  for (let i = 0; i < W * (H - sky) / 6; i++) rect(r() * W, sky + r() * (H - sky), 1, 1, r() < .55 ? '#447f32' : '#5ea447');
  for (let i = 0; i < W * (H - sky) / 150; i++) { const x = r() * W, y = sky + 2 + r() * (H - sky - 2); rect(x, y, 1, 1, ['#efe8d6', '#e9bf3f', '#e58ea0', '#b39ae0'][r() * 4 | 0]); }
  return r;
}

// Link preview 1200×630 = 200×105 art pixels at 6×
writeFileSync(new URL('../docs/og.png', import.meta.url), art(200, 105, 6, (rect, W, H) => {
  const SKY = 46, r = meadow(rect, W, H, SKY, 5);
  rect(170, 8, 8, 8, '#f2d27a'); rect(169, 9, 10, 6, '#f2d27a'); rect(171, 7, 6, 10, '#f2d27a');
  for (const [cx, cy, cw] of [[14, 10, 20], [120, 6, 16], [60, 30, 12]]) { rect(cx, cy + 2, cw, 3, '#f2f4f2'); rect(cx + 3, cy, cw - 8, 3, '#f2f4f2'); rect(cx + 2, cy + 5, cw - 4, 1, '#c3d9e6'); }
  text(rect, 'SHEEPLE', (W - textW('SHEEPLE', 3)) / 2 | 0, 6, 3, '#fffdf5', '#24152b');
  text(rect, 'THE DAILY FLOCK', (W - textW('THE DAILY FLOCK', 1)) / 2 | 0, 31, 1, '#24152b');
  const fence = (x, y, w, h) => { rect(x, y, w, 1, '#c98a4b'); rect(x, y + 2, w, 1, '#c98a4b'); rect(x, y, 1, h, '#c98a4b'); rect(x + w - 1, y, 1, h, '#c98a4b'); rect(x, y + h, w / 2 - 4, 1, '#c98a4b'); rect(x + w / 2 + 4, y + h, w / 2 - 4, 1, '#c98a4b'); for (let i = x; i < x + w; i += 5) rect(i, y - 1, 1, 4, '#7a4320'); };
  fence(8, 52, 56, 22); fence(72, 52, 56, 22); fence(136, 52, 56, 22);
  for (let i = 0; i < 9; i++) sheep(rect, 12 + r() * 44, 58 + r() * 12, 1, PAL, r() < .5);
  for (let i = 0; i < 5; i++) sheep(rect, 76 + r() * 44, 58 + r() * 12, 1, PAL, r() < .5);
  for (let i = 0; i < 2; i++) sheep(rect, 140 + r() * 44, 58 + r() * 12, 1, PAL, r() < .5);
  sheep(rect, 168, 62, 1, BLACK);
  for (let i = 0; i < 26; i++) sheep(rect, 6 + r() * 180, 80 + r() * 18, 1, PAL, r() < .5);
  sheep(rect, 92, 84, 2, YOU, true);
  rect(97, 76, 5, 1, '#24152b'); rect(98, 77, 3, 1, '#ffcf3a'); rect(97, 77, 1, 1, '#24152b'); rect(101, 77, 1, 1, '#24152b'); rect(99, 78, 1, 1, '#ffcf3a');
}));
// App icon: one sheep on the meadow
const icon = (S, file) => writeFileSync(new URL('../docs/' + file, import.meta.url), art(30, 30, S, (rect, W, H) => {
  meadow(rect, W, H, 11, 9); rect(22, 3, 4, 4, '#f2d27a');
  sheep(rect, 4, 12, 3, PAL, false);
}));
icon(6, 'icon-180.png'); icon(17, 'icon-512.png');
// Tab icon: on a small tab the meadow scene is mush. Plain green tile with rounded corners and one big sheep (sprite at 2×).
const TAB = (rect, W, H) => {
  rect(0, 0, W, H, '#4e9139'); rect(0, H - 2, W, 2, '#3f7d34');
  sheep(rect, 1, 3, 2, PAL, false);
};
const corners = (W, H) => [[0, 0], [W - 1, 0], [0, H - 1], [W - 1, H - 1]];
writeFileSync(new URL('../docs/icon-32.png', import.meta.url), art(16, 16, 2, TAB));
{ // same picture as SVG, crisp at every size
  const cells = []; TAB((x, y, w, h, c) => cells.push([x, y, w, h, c]), 16, 16);
  const cut = new Set(corners(16, 16).map(p => p.join()));
  const px = new Map(); for (const [x, y, w, h, c] of cells) for (let j = y; j < y + h; j++) for (let i = x; i < x + w; i++) if (!cut.has(i + ',' + j)) px.set(i + ',' + j, c);
  const byColor = {}; for (const [k, c] of px) (byColor[c] ??= []).push(k.split(',').map(Number));
  const paths = Object.entries(byColor).map(([c, ps]) => `<path fill="${c}" d="${ps.map(([x, y]) => `M${x} ${y}h1v1h-1z`).join('')}"/>`).join('');
  writeFileSync(new URL('../docs/favicon.svg', import.meta.url), `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16" shape-rendering="crispEdges">${paths}</svg>\n`);
}
console.log('og.png, icon-180.png, icon-512.png, icon-32.png, favicon.svg');
