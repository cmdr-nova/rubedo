//// Browser callback pages shown when an OAuth sign-in redirect lands.
////
//// Styled with madoromi (natsu-yoru / natsu-hiru) and Pilot Iroshizuku
//// tsuyu-kusa. The completed page renders one of six abstract pixel-art
//// reflections chosen at random on load (click or press R to reroll).

/// The completed OAuth callback page as a self-contained HTML document.
pub fn completed() -> String {
  completed_html
}

/// The failed OAuth callback page as a self-contained HTML document.
pub fn failed() -> String {
  failed_html
}

const completed_html =
  "<!doctype html>
<html lang=\"en\">
<head>
<meta charset=\"utf-8\">
<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">
<title>albedo</title>
<style>
:root{color-scheme:dark light;--bg:#132227;--surface:#0e1a1f;--ink:#c0dde8;--dim:#97b3be;--faint:#5d737b;--hair:#23363d;--accent:#6cacff;--frame:rgba(108,172,255,.16);--shadow:0 18px 48px rgba(4,10,14,.42)}
@media(prefers-color-scheme:light){:root{--bg:#e9f4f8;--surface:#f4fafc;--ink:#2c434d;--dim:#57717a;--faint:#7d969f;--hair:#bed6df;--accent:#254ed7;--frame:rgba(37,78,215,.15);--shadow:0 16px 40px rgba(41,54,172,.10)}}
*{box-sizing:border-box}
html,body{margin:0;min-height:100%}
body{min-height:100svh;display:grid;place-items:center;padding:24px;background:var(--bg);color:var(--ink);font:15px/1.5 ui-sans-serif,-apple-system,BlinkMacSystemFont,\"Segoe UI\",sans-serif;-webkit-font-smoothing:antialiased}
main{width:100%;max-width:420px;display:flex;flex-direction:column;align-items:center;text-align:center}
.frame{width:100%;max-width:384px;padding:10px;border-radius:14px;background:var(--surface);border:1px solid var(--hair);box-shadow:var(--shadow)}
canvas{display:block;width:100%;height:auto;aspect-ratio:3/2;image-rendering:pixelated;image-rendering:crisp-edges;border-radius:7px;border:1px solid var(--frame);cursor:pointer}
.meta{margin-top:12px;display:inline-flex;align-items:center;gap:8px;font:11.5px/1 ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;color:var(--faint);letter-spacing:.02em}
.meta .num{color:var(--accent)}
.reroll{border:0;background:transparent;color:var(--faint);font:inherit;padding:2px 5px;border-radius:5px;cursor:pointer;transition:color .15s,background .15s}
.reroll:hover{color:var(--accent);background:var(--surface)}
h1{margin:20px 0 0;font-size:17px;font-weight:600;letter-spacing:-.015em;color:var(--ink)}
p{margin:6px 0 0;font-size:13.5px;color:var(--dim)}
.mark{margin-top:22px;font:11px/1 ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;letter-spacing:.16em;color:var(--faint)}
</style>
</head>
<body>
<main>
  <div class=\"frame\">
    <canvas id=\"c\" width=\"96\" height=\"64\" aria-label=\"Animated tsuyu-kusa pixel art reflection\"></canvas>
  </div>
  <div class=\"meta\">
    <span class=\"num\" id=\"num\"></span>
    <span id=\"name\"></span>
    <span id=\"alpha\"></span>
    <button class=\"reroll\" id=\"roll\" type=\"button\" title=\"roll another reflection (R)\">↻</button>
  </div>
  <h1>Authentication completed</h1>
  <p>You can close this window and return to albedo.</p>
  <div class=\"mark\">albedo</div>
</main>
<script>
(() => {
  const W = 96, H = 64, FPS = 16, STEP = 1 / FPS;
  const hex = (h) => { const n = parseInt(h.slice(1), 16); return [(n >> 16) & 255, (n >> 8) & 255, n & 255]; };
  const PAL_YORU = [\"#0f1922\",\"#152236\",\"#1e2658\",\"#2d2d8a\",\"#2936ac\",\"#254ed7\",\"#3176f7\",\"#4f94ff\",\"#6cacff\",\"#8ac3ff\",\"#a8daff\",\"#cceafe\",\"#e0f1fd\",\"#f4faff\"].map(hex);
  const PAL_HIRU = [\"#eef6fa\",\"#e2f1fa\",\"#d2ebfd\",\"#b8e1ff\",\"#a8daff\",\"#8ac3ff\",\"#6cacff\",\"#4f94ff\",\"#3176f7\",\"#245be5\",\"#254ed7\",\"#2936ac\",\"#2d2d8a\"].map(hex);
  const OBJ_Y = hex(\"#0c151d\"), EDGE_Y = hex(\"#3a3782\"), HAIR_Y = hex(\"#1e2e3d\"), GLINT_Y = hex(\"#f5fbff\");
  const OBJ_H = hex(\"#6f848d\"), EDGE_H = hex(\"#3b545e\"), HAIR_H = hex(\"#b3cdd9\"), GLINT_H = hex(\"#ffffff\");
  const SHEEN = hex(\"#41368a\");
  const BAYER = [0,8,2,10,12,4,14,6,3,11,1,9,15,7,13,5].map((v) => v / 16);
  const clamp = (v, lo = 0, hi = 1) => (v < lo ? lo : v > hi ? hi : v);
  const smooth = (a, b, x) => { const t = clamp((x - a) / (b - a)); return t * t * (3 - 2 * t); };

  function ink(v, x, y, hiru, sheen = 0) {
    const pal = hiru ? PAL_HIRU : PAL_YORU;
    const b = BAYER[((y & 3) << 2) | (x & 3)];
    const cv = clamp(v);
    const shaped = hiru ? Math.pow(cv, 0.94) : cv;
    const idx = Math.min(pal.length - 1, Math.max(0, Math.floor(shaped * (pal.length - 1) + b * 0.9)));
    if (!hiru && sheen > 0 && idx >= 2 && idx <= 4 && b < sheen) return SHEEN;
    if (hiru && sheen > 0 && idx >= 11 && b < sheen * 0.55) return SHEEN;
    return pal[idx];
  }

  function px(buf, x, y, rgb) {
    if (x < 0 || x >= W || y < 0 || y >= H) return;
    const i = (y * W + x) << 2;
    buf[i] = rgb[0]; buf[i + 1] = rgb[1]; buf[i + 2] = rgb[2]; buf[i + 3] = 255;
  }

  const STUDIES = [
    {
      num: \"01\", name: \"caustic drift · 水面\",
      draw(buf, t, arr, a, hiru) {
        const obj = hiru ? OBJ_H : OBJ_Y, edge = hiru ? EDGE_H : EDGE_Y;
        const rev = smooth(0, 1.35, arr);
        const pulse = Math.exp(-Math.pow((arr - 0.35) * 3.2, 2)) * 0.22;
        for (let y = 0; y < H; y++) for (let x = 0; x < W; x++) {
          if (y === 0) { px(buf, x, y, obj); continue; }
          if (y === 1) {
            const g = Math.sin(x * 0.22 + t * 1.6) * Math.cos(x * 0.11 - t * 0.9);
            px(buf, x, y, g > 0.65 ? ink(0.92 * a, x, y, hiru) : (x % 3 === 0 ? edge : obj));
            continue;
          }
          const nx = (x - W * 0.5) / (W * 0.5), ny = (y - 2) / (H - 2);
          const front = smooth(ny - 0.22, ny + 0.08, rev * 1.28);
          const u = x * 0.115, v0 = y * 0.135;
          const w1 = Math.sin(u * 1.15 + v0 * 0.85 + t * 0.95 + Math.sin(v0 * 0.7 - t * 0.6));
          const w2 = Math.sin(-u * 0.95 + v0 * 1.25 - t * 0.8 + Math.cos(u * 0.65 + t * 0.55));
          const w3 = Math.sin(u * 0.45 - v0 * 1.55 + t * 0.65);
          const r1 = 1 - Math.min(1, Math.abs(w1 + w2 * 0.75) * 1.15);
          const r2 = 1 - Math.min(1, Math.abs(w2 - w3 * 0.85) * 1.22);
          const fil = Math.pow(Math.max(0, r1), 2.6) * 0.85 + Math.pow(Math.max(0, r2), 2.9) * 0.68;
          const rad = Math.exp(-(nx * nx * 1.15 + Math.pow((ny - 0.36) * 1.45, 2)));
          let val = (fil * (0.48 + 0.62 * rad) + rad * 0.22 + Math.exp(-ny * 3.8) * 0.32 + pulse * (1 - ny)) * a * front;
          val *= 0.28 + 0.72 * smooth(1.05, 0.72, Math.abs(nx)) * smooth(1.02, 0.78, ny);
          px(buf, x, y, ink(val, x, y, hiru, 0.18));
        }
      },
    },
    {
      num: \"02\", name: \"specular fan · 光扇\",
      draw(buf, t, arr, a, hiru) {
        const obj = hiru ? OBJ_H : OBJ_Y, edge = hiru ? EDGE_H : EDGE_Y;
        const cx = 20, cy = 50, fx = 0.927, fy = 0.375;
        const beamIn = smooth(0, 0.42, arr), fanOut = smooth(0.32, 1.35, arr);
        const flash = Math.exp(-Math.pow((arr - 0.4) * 6.5, 2));
        const sway = Math.sin(t * 0.85) * 0.045;
        const arx = 0.835 * Math.cos(sway) + 0.55 * Math.sin(sway);
        const ary = 0.835 * Math.sin(sway) - 0.55 * Math.cos(sway);
        for (let y = 0; y < H; y++) for (let x = 0; x < W; x++) {
          const dx = x - cx, dy = y - cy, dist = Math.hypot(dx, dy);
          const af = dx * fx + dy * fy, pf = -dx * fy + dy * fx;
          if (Math.abs(af) <= 7.2 && Math.abs(pf) <= 1.15) {
            px(buf, x, y, Math.abs(af) < 1.8 && pf < 0.25 && arr > 0.32 ? ink(0.98 * a, x, y, hiru) : (pf < 0 ? edge : obj));
            continue;
          }
          let val = 0;
          const ai = dx * -0.36 + dy * -0.933, pi = Math.abs(-dx * -0.933 + dy * -0.36);
          if (ai > 1.5 && pi < 1.05 && clamp((58 - ai) / 56) <= beamIn) {
            val = Math.max(val, (1 - pi) * 0.34 * (0.72 + 0.28 * Math.sin(ai * 0.45 + t * 5.2)) * (0.5 + 0.5 * a));
          }
          if (dist > 1.2) {
            const ux = dx / dist, uy = dy / dist;
            const cosA = ux * arx + uy * ary, sinA = ux * -ary + uy * arx;
            if (dx * -fy + dy * fx < 0.5 && cosA > -0.15) {
              const reach = smooth(fanOut * 92 + 4, fanOut * 92 - 22, dist);
              const spec = Math.pow(Math.max(0, cosA), 14), mid = Math.pow(Math.max(0, cosA), 3.6);
              const diff = Math.pow(Math.max(0, cosA), 1.25) * 0.46;
              const ab = 0.82 + 0.18 * Math.sin(sinA * 22 + Math.sin(t * 1.1) * 1.2);
              const sw = 0.86 + 0.14 * Math.sin(dist * 0.22 - t * 2.4 + sinA * 5);
              const fall = Math.exp(-dist * 0.0145) * smooth(82, 54, dist);
              const lobe = (spec * 0.92 + mid * 0.56 * ab + diff * 0.5) * sw * fall * reach + flash * Math.exp(-dist * 0.06) * Math.max(0, cosA) * 0.55;
              val = Math.max(val, lobe * (0.25 + 0.92 * a));
            }
          }
          px(buf, x, y, ink(val, x, y, hiru, 0.22));
        }
        if (fanOut > 0.5) for (let i = 0; i < 14; i++) {
          const ph = (t * 0.16 + i * 0.173) % 1;
          const ang = Math.atan2(ary, arx) + Math.sin(i * 12.7) * 0.42;
          const r = 10 + ph * 64;
          const mx = Math.round(cx + Math.cos(ang) * r), my = Math.round(cy + Math.sin(ang) * r);
          const sp = (0.55 + 0.45 * Math.sin(t * 4.5 + i * 3.1)) * Math.sin(ph * Math.PI) * a;
          if (sp > 0.35) px(buf, mx, my, ink(0.65 + 0.35 * sp, mx, my, hiru));
        }
      },
    },
    {
      num: \"03\", name: \"dew column · 露光\",
      draw(buf, t, arr, a, hiru) {
        const hor = 7, settle = smooth(0, 1.3, arr), dropP = clamp(arr * 0.95, 0, 1.4);
        for (let y = 0; y < H; y++) for (let x = 0; x < W; x++) {
          if (y < hor) {
            const d = Math.hypot((x - 48) / 7, (y - 5.5) / 4.2);
            const orb = smooth(1.1, 0.15, d) * 0.52 * a * settle;
            const sg = Math.exp(-Math.abs(x - 48) * 0.045) * Math.exp(-(hor - y) * 0.55) * 0.22 * a;
            px(buf, x, y, ink(Math.max(orb, sg), x, y, hiru));
            continue;
          }
          if (y === hor) {
            const dc = Math.abs(x - 48);
            if (dc < 15) px(buf, x, y, ink((0.35 + 0.58 * (1 - dc / 15)) * a * settle, x, y, hiru));
            else if (dc < 40) {
              const b = BAYER[((y & 3) << 2) | (x & 3)];
              px(buf, x, y, 1 - (dc - 15) / 25 > b * 0.75 ? (hiru ? HAIR_H : HAIR_Y) : ink(0, x, y, hiru));
            } else px(buf, x, y, ink(0, x, y, hiru));
            continue;
          }
          const wy = (y - hor) / (H - hor);
          const w1 = Math.sin(wy * 26 - t * 2.1 + Math.sin(x * 0.08 + t * 0.7) * 0.9);
          const w2 = Math.sin(wy * 43 + t * 1.45 - x * 0.06);
          const dx = (x - 48) + (w1 * 3.8 + w2 * 1.7) * (0.4 + wy * 1.25) + (1 - settle) * 8 * Math.sin(y * 0.9 + t * 6);
          const cw = 6.5 + wy * 15;
          const core = Math.exp(-(dx * dx) / (cw * cw * 0.55));
          const halo = Math.exp(-(dx * dx) / (cw * cw * 2.6)) * 0.34;
          const bar = smooth(-0.25, 0.75, Math.sin(wy * 38 - t * 2.5 + Math.cos(x * 0.14) * 0.8));
          const fine = smooth(0.1, 0.9, Math.sin(wy * 74 + t * 3.1 + x * 0.18));
          const rt = (t * 0.28) % 1, rd = Math.hypot((x - 48) / 26, (y - 31) / 11);
          const ring = Math.exp(-Math.pow((rd - rt * 2.1) * 9, 2)) * (1 - rt) * 0.35;
          const ar = Math.exp(-Math.pow((rd - dropP * 1.8) * 7, 2)) * Math.max(0, 1 - dropP * 0.85) * 0.52;
          const val = (core * (0.42 + 0.62 * bar + 0.22 * fine) + halo * (0.5 + 0.5 * bar) + ring + ar) * smooth(1.04, 0.2, wy * 0.85) * a * (0.3 + 0.7 * settle);
          px(buf, x, y, ink(val, x, y, hiru, 0.15));
        }
      },
    },
    {
      num: \"04\", name: \"lambertian bloom · 拡散光\",
      draw(buf, t, arr, a, hiru) {
        const sy = 53, cx = 48, dropT = clamp(arr / 0.42), bloom = smooth(0.36, 1.42, arr);
        const br = 1 + Math.sin(t * 1.35) * 0.045;
        for (let y = 0; y < H; y++) for (let x = 0; x < W; x++) {
          if (y === sy && x >= 20 && x <= 76) {
            const dl = Math.abs(x - cx) / 28;
            if (dl < 0.16 && bloom > 0.05) px(buf, x, y, ink(0.92 * a * bloom, x, y, hiru));
            else px(buf, x, y, dl < 0.78 ? (hiru ? OBJ_H : HAIR_Y) : (hiru ? HAIR_H : OBJ_Y));
            continue;
          }
          const dx = x - cx, dy = sy - y;
          let val = 0;
          if (dy > 0) {
            const dist = Math.hypot(dx, dy), cosT = dy / Math.max(0.001, dist);
            const maxR = (14 + 34 * a) * bloom * br;
            const lamb = Math.pow(Math.max(0, cosT), 0.85);
            const sw = 0.82 + 0.18 * Math.sin(dist * 0.34 - t * 2);
            const pet = 0.88 + 0.12 * Math.cos(Math.atan2(dx, dy) * 6 + Math.sin(t * 0.7) * 0.5);
            val = (smooth(maxR + 10, 0, dist) * lamb * sw * pet * 0.86 + Math.exp(-dist * 0.11) * 0.55 * bloom) * (0.28 + 0.86 * a);
            val = Math.max(val, Math.exp(-Math.pow((dist - maxR * 0.86) * 0.55, 2)) * lamb * 0.36 * bloom * a);
          } else {
            val = Math.exp(-Math.hypot(dx * 0.65, -dy * 2.4) * 0.22) * 0.24 * bloom * a;
          }
          if (arr < 0.46) {
            const dropY = 6 + dropT * dropT * (sy - 6);
            if (Math.abs(x - cx) <= 0.5 && y <= dropY && y >= dropY - 7) val = Math.max(val, (1 - (dropY - y) / 7.5) * 0.95);
          }
          px(buf, x, y, ink(val, x, y, hiru, 0.16));
        }
        if (bloom > 0.35) for (let i = 0; i < 11; i++) {
          const ang = -1.25 + (i / 10) * 2.5 + Math.sin(i * 4.3) * 0.14;
          const r = (9 + ((i * 19) % 28)) * (0.6 + 0.4 * a) * bloom;
          const sx = Math.round(cx + Math.sin(ang) * r), sy2 = Math.round(sy - Math.cos(ang) * r);
          const tw = Math.pow(Math.max(0, Math.sin(t * 2.2 + i * 1.9)), 4);
          if (tw > 0.28) {
            const cb = hiru ? GLINT_H : GLINT_Y, cm = hiru ? PAL_HIRU[2] : PAL_YORU[10];
            px(buf, sx, sy2, cb);
            if (tw > 0.6) { px(buf, sx - 1, sy2, cm); px(buf, sx + 1, sy2, cm); px(buf, sx, sy2 - 1, cm); px(buf, sx, sy2 + 1, cm); }
          }
        }
      },
    },
    {
      num: \"05\", name: \"thrown patch · 移光\",
      draw(buf, t, arr, a, hiru) {
        const obj = hiru ? OBJ_H : OBJ_Y, edge = hiru ? EDGE_H : EDGE_Y;
        const settle = smooth(0, 1.35, arr), gs = Math.exp(-Math.pow((arr - 1.15) * 4.2, 2));
        const px0 = 43 + (1 - settle) * 18 + Math.sin(t * 0.72) * 2.6;
        const py0 = 29 + (1 - settle) * 11 + Math.cos(t * 0.56) * 1.8;
        const skew = -0.32 + Math.sin(t * 0.63) * 0.05, hw = 24.5, hh = 14.5;
        for (let y = 0; y < H; y++) for (let x = 0; x < W; x++) {
          const cl = (x - 85) * 0.58 + (y - 56);
          if (x >= 84 && y >= 55 && cl >= 3.2) {
            if (cl < 4.5) {
              const eg = 0.5 + 0.5 * Math.sin(t * 1.8 + x * 0.35);
              px(buf, x, y, eg > 0.68 ? ink(0.85 * a, x, y, hiru) : (hiru ? OBJ_H : edge));
            } else px(buf, x, y, hiru ? HAIR_H : obj);
            continue;
          }
          const dy = y - py0, dx = (x - px0) + dy * skew;
          const qx = Math.abs(dx) - hw, qy = Math.abs(dy) - hh;
          const sdf = Math.hypot(Math.max(qx, 0), Math.max(qy, 0)) + Math.min(Math.max(qx, qy), 0);
          const dy2 = y - (py0 - 4.2), dx2 = (x - (px0 - 5.5)) + dy2 * (skew - 0.04);
          const qx2 = Math.abs(dx2) - hw * 0.88, qy2 = Math.abs(dy2) - hh * 0.86;
          const sdf2 = Math.hypot(Math.max(qx2, 0), Math.max(qy2, 0)) + Math.min(Math.max(qx2, qy2), 0);
          const r1 = Math.sin(dx * 0.26 + dy * 0.18 - t * 1.55), r2 = Math.sin(dx * 0.12 - dy * 0.36 + t * 1.12);
          const ci = Math.pow(clamp(1 - Math.abs(r1 + r2 * 0.75) * 0.95), 2.1);
          const grad = clamp(0.46 - (dx / hw) * 0.22 - (dy / hh) * 0.18);
          const bev = Math.exp(-Math.pow((sdf + 1.2) * 0.72, 2)) * clamp(0.65 - dx * 0.028 - dy * 0.02) * 0.42;
          const swp = Math.exp(-Math.pow((dx + dy * 0.8 - ((arr - 0.75) * 75 - 20)) * 0.22, 2)) * gs * 0.45;
          let val = (smooth(2.4, -2, sdf) * (0.24 + 0.34 * grad + 0.4 * ci + swp) + bev + Math.exp(-Math.max(0, sdf) * 0.24) * 0.22 + smooth(2.8, -1.6, sdf2) * 0.24) * a * (0.35 + 0.65 * settle);
          const adx = x - 88, ady = y - 58, tp = adx * -0.79 + ady * -0.61, pa = Math.abs(adx * 0.61 - ady * 0.79);
          if (tp > 2 && tp < 46 && pa < 14) val = Math.max(val, smooth(14, 0, pa) * smooth(46, 8, tp) * 0.11 * a * settle);
          px(buf, x, y, ink(val, x, y, hiru, sdf > -3 && sdf < 2 && dx > 4 && dy > 2 ? 0.45 : 0.1));
        }
      },
    },
    {
      num: \"06\", name: \"decay echo · 残響\",
      draw(buf, t, arr, a, hiru) {
        const edge = hiru ? EDGE_H : EDGE_Y, cx = 48, cy = 32;
        for (let y = 0; y < H; y++) for (let x = 0; x < W; x++) {
          if ((x === 5 || x === 90) && y >= 14 && y <= 50) {
            const ef = Math.abs(y - cy) > 15;
            px(buf, x, y, hiru ? (ef ? HAIR_H : OBJ_H) : (ef ? HAIR_Y : edge));
            continue;
          }
          const dx = Math.abs(x - cx), dy = Math.abs(y - cy);
          let val = 0;
          for (let k = 0; k < 7; k++) {
            const ap = smooth(k * 0.13, k * 0.13 + 0.32, arr);
            if (ap <= 0.001) continue;
            const br = Math.sin(t * 1.45 - k * 0.62) * 0.9;
            const qx = dx - (37.5 * Math.pow(0.77, k) + br * 0.7);
            const qy = dy - (22.5 * Math.pow(0.79, k) + br * 0.45);
            const ed = Math.abs(Math.hypot(Math.max(qx, 0), Math.max(qy, 0)) + Math.min(Math.max(qx, qy), 0));
            const rp = Math.pow(clamp(a, 0.25, 0.99), k * 1.05 + 0.35);
            const wv = (0.78 + 0.22 * Math.sin(t * 2.1 - k * 0.85)) * (0.84 + 0.16 * Math.sin((x + y) * 0.28 - t * 2.6 + k));
            const th = k === 0 ? 1.65 : 1.35;
            val = Math.max(val, (Math.exp(-Math.pow(ed / th, 2)) * wv + Math.exp(-ed * 0.42) * 0.24) * rp * ap);
          }
          val = Math.max(val, Math.exp(-Math.hypot(dx * 0.9, dy * 1.2) * 0.24) * Math.pow(a, 2.2) * (0.72 + 0.28 * Math.sin(t * 1.9)) * smooth(0.6, 1.3, arr));
          px(buf, x, y, ink(val, x, y, hiru, 0.2));
        }
      },
    },
  ];

  const canvas = document.getElementById(\"c\"), ctx = canvas.getContext(\"2d\"), img = ctx.createImageData(W, H);
  const numEl = document.getElementById(\"num\"), nameEl = document.getElementById(\"name\"), alphaEl = document.getElementById(\"alpha\");
  const mqLight = window.matchMedia(\"(prefers-color-scheme: light)\");
  const mqReduced = window.matchMedia(\"(prefers-reduced-motion: reduce)\");

  let idx = -1, alpha = 0.86, sim = 0, arr0 = 0;
  function roll() {
    let next = Math.floor(Math.random() * STUDIES.length);
    if (STUDIES.length > 1 && next === idx) next = (next + 1 + Math.floor(Math.random() * (STUDIES.length - 1))) % STUDIES.length;
    idx = next;
    alpha = 0.80 + Math.floor(Math.random() * 15) * 0.01;
    arr0 = sim;
    const s = STUDIES[idx];
    numEl.textContent = s.num;
    nameEl.textContent = s.name;
    alphaEl.textContent = \"· α \" + alpha.toFixed(2);
    if (mqReduced.matches) render(2.4, 2.4);
  }

  function render(t, arr) {
    STUDIES[idx].draw(img.data, t, arr, alpha, mqLight.matches);
    ctx.putImageData(img, 0, 0);
  }

  canvas.addEventListener(\"click\", roll);
  document.getElementById(\"roll\").addEventListener(\"click\", roll);
  document.addEventListener(\"keydown\", (e) => { if (e.key === \"r\" || e.key === \"R\" || e.key === \" \") { e.preventDefault(); roll(); } });
  mqLight.addEventListener(\"change\", () => { if (mqReduced.matches) render(2.4, 2.4); });

  roll();
  if (mqReduced.matches) {
    render(2.4, 2.4);
  } else {
    let last = performance.now(), acc = 0;
    render(0, 0);
    function tick(now) {
      acc += Math.min(0.1, (now - last) / 1000);
      last = now;
      if (acc >= STEP) {
        const n = Math.floor(acc / STEP);
        sim += n * STEP;
        acc -= n * STEP;
        render(sim, Math.max(0, sim - arr0));
      }
      requestAnimationFrame(tick);
    }
    requestAnimationFrame(tick);
  }
})();
</script>
</body>
</html>
"

const failed_html =
  "<!doctype html>
<html lang=\"en\">
<head>
<meta charset=\"utf-8\">
<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">
<title>albedo</title>
<style>
:root{color-scheme:dark light;--bg:#132227;--surface:#0e1a1f;--ink:#c0dde8;--dim:#97b3be;--faint:#5d737b;--hair:#23363d}
@media(prefers-color-scheme:light){:root{--bg:#e9f4f8;--surface:#f4fafc;--ink:#2c434d;--dim:#57717a;--faint:#7d969f;--hair:#bed6df}}
*{box-sizing:border-box}
html,body{margin:0;min-height:100%}
body{min-height:100svh;display:grid;place-items:center;padding:24px;background:var(--bg);color:var(--ink);font:15px/1.5 ui-sans-serif,-apple-system,BlinkMacSystemFont,\"Segoe UI\",sans-serif;-webkit-font-smoothing:antialiased}
main{width:100%;max-width:380px;padding:28px 24px;border-radius:14px;background:var(--surface);border:1px solid var(--hair);text-align:center}
h1{margin:0;font-size:17px;font-weight:600;letter-spacing:-.015em}
p{margin:8px 0 0;font-size:13.5px;color:var(--dim)}
.mark{margin-top:20px;font:11px/1 ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;letter-spacing:.16em;color:var(--faint)}
</style>
</head>
<body>
<main>
  <h1>Authentication failed</h1>
  <p>Return to albedo for details.</p>
  <div class=\"mark\">albedo</div>
</main>
</body>
</html>
"
