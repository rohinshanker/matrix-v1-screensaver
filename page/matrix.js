// Matrix v1: digital rain after Jahobr's "Digital rain animation" generator
// (Wikimedia Commons, CC0). Characters stay in their cells; drops light them.
const MatrixV1 = (() => {
  'use strict';

  const DEFAULTS = {
    size: 8, glow: 100, speed: 100, mirror: true, colour: '#00ff00', preview: false,
  };
  const LIMITS = {size: [8, 56], glow: [0, 150], speed: [25, 300]};
  const FONT = 'Menlo, Monaco, "Courier New", monospace';
  const ASPECT = 0.72;  // cell width over cell height
  const FONT_SCALE = 1.08;
  const MAX_SCALE = 2;
  const TICKS_PER_SECOND = 10;

  const range = (from, to) =>
    Array.from({length: to - from + 1}, (_, i) => String.fromCodePoint(from + i)).join('');

  /** Scripts in the rain, each with the share of cells it should get. */
  const SCRIPTS = [
    {id: 'latin', weight: 2, chars: 'ABCDEFGHIJKLMNOPQRSTUVWXYZ'},
    {id: 'digits', weight: 1.2, chars: '0123456789-><=*|":+'},
    {id: 'katakana', weight: 3, chars: 'ｦ' + range(0xFF71, 0xFF9D)},  // half-width katakana
    {id: 'cyrillic', weight: 1.2, chars: 'Ё' + range(0x0410, 0x042F)},  // Cyrillic capitals
    {id: 'greek', weight: 1, chars: range(0x0391, 0x03A1) + range(0x03A3, 0x03A9)},  // Greek capitals
    {id: 'kanji', weight: 1, chars: '日月火水木金土山川田天気電脳光闇夢幻影龍風雷空海'},
    {id: 'hangul', weight: 1, chars: range(0x3131, 0x3163)},
    {id: 'devanagari', weight: 1, chars: range(0x0915, 0x0939)},
    {id: 'hebrew', weight: 1, chars: range(0x05D0, 0x05EA)},
  ];

  DEFAULTS.scripts = SCRIPTS.map(script => script.id);

  const clamp = (value, lo, hi) => Math.min(hi, Math.max(lo, value));
  const randInt = (random, lo, hi) => lo + Math.floor(random() * (hi - lo + 1));

  /** Piecewise-linear interpolation; extrapolates along the end segments. */
  function interp(x, xs, ys) {
    let i = 1;
    while (i < xs.length - 1 && x > xs[i]) i++;
    const t = (x - xs[i - 1]) / (xs[i] - xs[i - 1]);
    return ys[i - 1] + t * (ys[i] - ys[i - 1]);
  }

  /** Validates what the native host passes in; anything unusable falls back. */
  function readSettings(raw) {
    const given = raw && typeof raw === 'object' ? raw : {};
    const settings = {...DEFAULTS};
    for (const key of Object.keys(LIMITS)) {
      if (Number.isFinite(given[key])) settings[key] = clamp(given[key], ...LIMITS[key]);
    }
    if (typeof given.mirror === 'boolean') settings.mirror = given.mirror;
    if (typeof given.preview === 'boolean') settings.preview = given.preview;
    if (typeof given.colour === 'string' && /^#[0-9a-f]{6}$/i.test(given.colour)) {
      settings.colour = given.colour;
    }
    const scripts = Array.isArray(given.scripts) ?
      [...new Set(given.scripts.filter(id => DEFAULTS.scripts.includes(id)))] : [];
    settings.scripts = scripts.length ? scripts : [...DEFAULTS.scripts];
    return settings;
  }

  /**
   * The weighted character bag. Cells hold an index into `bag`; a column's
   * second drop reads it back to front, as the generator does.
   */
  function buildBag(ids = DEFAULTS.scripts) {
    const bag = [];
    for (const script of SCRIPTS) {
      if (!ids.includes(script.id)) continue;
      const chars = [...script.chars];
      const repeats = Math.max(1, Math.round(60 * script.weight / chars.length));
      for (let r = 0; r < repeats; r++) bag.push(...chars);
    }
    return {bag, unique: [...new Set(bag)]};
  }

  /**
   * Splits the glow into blur levels. Level k is a 1/2^k-size copy, which
   * blurs by about 0.5 * 2^k device pixels. The close glow, far glow and
   * white-tip glare have radii of 1/12, 1/3 and 1/2 of a cell.
   *
   * @param {number} unit cell height in device pixels
   * @param {number} glow 0 to 150, where 100 is the generator's mix
   * @return {{levels: number, clear: number, bloom: number[], glare: number[]}}
   *     `clear` weights the sharp frame; levels below 2 are never used.
   */
  function glowLevels(unit, glow) {
    const strength = glow / 100;
    const levels = clamp(Math.ceil(Math.log2(unit)), 3, 7);
    const bloom = new Array(levels + 1).fill(0);
    const glare = new Array(levels + 1).fill(0);
    const spread = (weights, sigma, gain) => {
      const at = Math.log2(Math.max(4, 2 * sigma));
      const lo = clamp(Math.floor(at), 2, levels);
      const hi = Math.min(levels, lo + 1);
      const part = clamp(at - lo, 0, 1);
      weights[lo] += gain * (1 - part);
      weights[hi] += gain * part;
    };
    // The generator's mix: 0.8 * (1.5 far + 0.7 close + 1.5 glare) + 0.5 * sharp.
    spread(bloom, unit / 12, 0.56 * strength);
    spread(bloom, unit / 3, 1.2 * strength);
    spread(glare, unit / 2, 1.2 * strength);
    return {levels, clear: 1 - 0.5 * Math.min(1, strength), bloom, glare};
  }

  /**
   * The falling drops. Each column carries two drops per cycle; a drop lights
   * one more row per tick and its trail fades over `dropLength` rows. Drop
   * length and cycle follow the generator's big, medium and small presets.
   */
  class Rain {
    constructor({cols, rows, random, bagSize}) {
      Object.assign(this, {cols, rows, random, bagSize});
      this.flipRate = 0.04;  // character changes per cell per tick
      this.dropLength = Math.max(6, Math.round(interp(rows, [6, 12, 25], [15, 25, 35])));
      this.cycle = Math.max(2 * this.dropLength,
                            Math.round(interp(rows, [6, 12, 25], [60, 150, 250])));

      // Brightness by distance behind the tip: white, bright, steady, fade out.
      this.rampLum = new Float32Array(this.dropLength);
      this.rampWhite = new Float32Array(this.dropLength);
      this.rampLum[0] = this.rampWhite[0] = 1;
      for (let d = 1; d < this.dropLength; d++) {
        const percent = 100 * (d - 1) / (this.dropLength - 2);
        this.rampLum[d] = interp(percent, [0, 15, 40, 100], [1, 0.8, 0.8, 0]);
        this.rampWhite[d] = Math.max(0, interp(percent, [0, 15, 40, 100], [0.4, 0, 0, 0]));
      }

      const cells = cols * rows;
      this.glyph = new Uint16Array(cells);
      for (let i = 0; i < cells; i++) this.glyph[i] = randInt(random, 0, bagSize - 1);
      this.distance = new Uint16Array(cells);
      this.second = new Uint8Array(cells);
      this.flipDebt = 0;
      this.t = 0;
      this.columns = Array.from({length: cols}, () => ({
        drops: [], next: randInt(random, 1, this.cycle), rest: 0,
      }));
      // Start mid-rain, as the generator's loop does.
      for (let i = 0; i < this.cycle + this.dropLength + rows; i++) this.tick();
    }

    tick() {
      const {random, cycle, rows, dropLength} = this;
      this.t++;
      for (const column of this.columns) {
        let kept = 0;
        for (const drop of column.drops) {
          drop.head++;
          if (drop.head - dropLength < rows) column.drops[kept++] = drop;
        }
        column.drops.length = kept;
        if (this.t < column.next) continue;
        if (column.rest) {
          column.drops.push({head: 0, second: 1});
          column.next = this.t + column.rest;
          column.rest = 0;
        } else {
          const gap = randInt(random, 1, Math.round(cycle / 3)) +
                      randInt(random, 1, Math.round(cycle / 5));
          column.drops.push({head: 0, second: 0});
          column.next = this.t + gap;
          column.rest = cycle - gap;
        }
      }
      this.flipDebt += this.glyph.length * this.flipRate;
      for (; this.flipDebt >= 1; this.flipDebt--) {
        const cell = randInt(random, 0, this.glyph.length - 1);
        this.glyph[cell] = randInt(random, 0, this.bagSize - 1);
      }
    }

    /** Writes each cell's green level, white level and bag index into `frame`. */
    paint(frame) {
      const {cols, rows, dropLength, distance, second} = this;
      distance.fill(0xFFFF);
      this.columns.forEach((column, c) => {
        // Drops are kept oldest first, so a newer drop's trail overwrites the
        // older one above its tip: the tip that passed last owns the cell.
        for (const drop of column.drops) {
          const bottom = Math.min(rows - 1, drop.head);
          for (let r = Math.max(0, drop.head - dropLength + 1); r <= bottom; r++) {
            distance[r * cols + c] = drop.head - r;
            second[r * cols + c] = drop.second;
          }
        }
      });
      for (let i = 0; i < distance.length; i++) {
        const lit = distance[i] !== 0xFFFF;
        frame.lum[i] = lit ? this.rampLum[distance[i]] : 0;
        frame.white[i] = lit ? this.rampWhite[distance[i]] : 0;
        frame.index[i] = second[i] ? this.bagSize - 1 - this.glyph[i] : this.glyph[i];
      }
    }
  }

  /** White character tiles, tinted later by the renderer. */
  class Atlas {
    constructor({doc, chars, cellW, cellH, scale, mirror}) {
      this.pad = Math.ceil(cellH * scale * 0.18);
      this.tileW = Math.ceil(cellW * scale) + 2 * this.pad;
      this.tileH = Math.ceil(cellH * scale) + 2 * this.pad;
      const perRow = Math.max(1, Math.floor(2048 / this.tileW));
      this.canvas = doc.createElement('canvas');
      this.canvas.width = perRow * this.tileW;
      this.canvas.height = Math.ceil(chars.length / perRow) * this.tileH;
      this.index = new Map();
      this.xs = new Uint16Array(chars.length);
      this.ys = new Uint16Array(chars.length);

      const pen = this.canvas.getContext('2d');
      pen.font = `bold ${cellH * FONT_SCALE * scale}px ${FONT}`;
      pen.textAlign = 'center';
      pen.textBaseline = 'middle';
      pen.fillStyle = '#fff';
      const widest = cellW * scale * 0.94;
      chars.forEach((char, id) => {
        const x = this.xs[id] = (id % perRow) * this.tileW;
        const y = this.ys[id] = Math.floor(id / perRow) * this.tileH;
        pen.save();
        pen.translate(x + this.tileW / 2, y + this.tileH / 2);
        // Wide characters are squeezed into the cell, like the film's narrow ones.
        pen.scale((mirror ? -1 : 1) * Math.min(1, widest / pen.measureText(char).width), 1);
        pen.fillText(char, 0, 0);
        pen.restore();
        this.index.set(char, id);
      });
    }
  }

  /** Adds `source` into `ctx` at `gain` times its brightness. */
  function addScaled(ctx, source, gain, width, height) {
    for (let left = gain; left > 0.004; left -= 1) {
      ctx.globalAlpha = Math.min(1, left);
      ctx.drawImage(source, 0, 0, source.width, source.height, 0, 0, width, height);
    }
  }

  /**
   * Draws a frame straight onto the visible canvas. Tiles are white, so the
   * frame is drawn in grey, multiplied by the colour, then given its white
   * tips. Glow is a chain of half-size copies added back, which needs no
   * canvas filter and keeps the only full-size buffer the canvas itself.
   */
  class Renderer {
    constructor(canvas, doc) {
      this.canvas = canvas;
      this.doc = doc;
      this.ctx = canvas.getContext('2d');
    }

    layer(level) {
      const canvas = this.doc.createElement('canvas');
      canvas.width = Math.ceil(this.W / 2 ** level);
      canvas.height = Math.ceil(this.H / 2 ** level);
      return {canvas, ctx: canvas.getContext('2d')};
    }

    resize({width, height, scale, cols, rows, cellW, cellH, settings, bag}) {
      Object.assign(this, {cols, rows, colour: settings.colour});
      this.W = this.canvas.width = Math.round(width * scale);
      this.H = this.canvas.height = Math.round(height * scale);
      this.atlas = new Atlas({
        doc: this.doc, chars: bag.unique, cellW, cellH, scale, mirror: settings.mirror,
      });
      this.tileOf = Uint16Array.from(bag.bag, char => this.atlas.index.get(char));
      this.dx = Int32Array.from({length: cols}, (_, c) =>
        Math.round((c + 0.5) * cellW * scale - this.atlas.tileW / 2));
      this.dy = Int32Array.from({length: rows}, (_, r) =>
        Math.round((r + 0.5) * cellH * scale - this.atlas.tileH / 2));

      this.glow = glowLevels(cellH * scale, settings.glow);
      this.glowing = settings.glow > 0;
      this.mips = [];
      this.sums = [];
      this.glares = [];
      if (!this.glowing) return;
      for (let k = 1; k <= this.glow.levels; k++) {
        this.mips[k] = this.layer(k);
        if (k >= 2) this.sums[k] = this.layer(k);
        if (k >= 2) this.glares[k] = this.layer(k);
      }
    }

    draw({lum, white, index}) {
      const {W, H, cols, rows, atlas, tileOf, dx, dy, glowing} = this;
      const g = this.ctx;
      const {tileW: tw, tileH: th, xs, ys} = atlas;
      const sheet = atlas.canvas;

      g.globalCompositeOperation = 'source-over';
      g.globalAlpha = 1;
      g.fillStyle = '#000';
      g.fillRect(0, 0, W, H);
      for (let r = 0, i = 0; r < rows; r++) {
        for (let c = 0; c < cols; c++, i++) {
          if (lum[i] < 0.01) continue;
          const tile = tileOf[index[i]];
          g.globalAlpha = lum[i];
          g.drawImage(sheet, xs[tile], ys[tile], tw, th, dx[c], dy[r], tw, th);
        }
      }
      g.globalAlpha = 1;
      g.globalCompositeOperation = 'multiply';
      g.fillStyle = this.colour;
      g.fillRect(0, 0, W, H);

      // White tips, also collected at quarter size as the source of the glare.
      const q = glowing ? this.glares[2].ctx : null;
      if (q) {
        q.globalCompositeOperation = 'source-over';
        q.globalAlpha = 1;
        q.fillStyle = '#000';
        q.fillRect(0, 0, q.canvas.width, q.canvas.height);
        q.globalCompositeOperation = 'lighter';
      }
      g.globalCompositeOperation = 'lighter';
      for (let r = 0, i = 0; r < rows; r++) {
        for (let c = 0; c < cols; c++, i++) {
          if (white[i] < 0.01) continue;
          const tile = tileOf[index[i]];
          g.globalAlpha = white[i];
          g.drawImage(sheet, xs[tile], ys[tile], tw, th, dx[c], dy[r], tw, th);
          if (q && white[i] >= 0.99) {
            q.drawImage(sheet, xs[tile], ys[tile], tw, th, dx[c] / 4, dy[r] / 4, tw / 4, th / 4);
          }
        }
      }
      if (!glowing) return;

      const {levels, clear, bloom, glare} = this.glow;
      const copy = (to, from) => {
        to.ctx.globalCompositeOperation = 'copy';
        to.ctx.globalAlpha = 1;
        const {width, height} = to.canvas;
        to.ctx.drawImage(from, 0, 0, from.width, from.height, 0, 0, width, height);
      };
      for (let k = 1; k <= levels; k++) {
        copy(this.mips[k], k === 1 ? this.canvas : this.mips[k - 1].canvas);
        if (k >= 3) copy(this.glares[k], this.glares[k - 1].canvas);
      }
      // Walk back up, adding each level's share to the enlarged level below it.
      for (let k = levels; k >= 2; k--) {
        const sum = this.sums[k];
        const {width, height} = sum.canvas;
        sum.ctx.globalCompositeOperation = 'source-over';
        sum.ctx.globalAlpha = 1;
        sum.ctx.fillStyle = '#000';
        sum.ctx.fillRect(0, 0, width, height);
        sum.ctx.globalCompositeOperation = 'lighter';
        addScaled(sum.ctx, this.mips[k].canvas, bloom[k], width, height);
        addScaled(sum.ctx, this.glares[k].canvas, glare[k], width, height);
        if (k < levels) addScaled(sum.ctx, this.sums[k + 1].canvas, 1, width, height);
      }
      // Dim the sharp frame to its share, then add the glow on top.
      g.globalCompositeOperation = 'source-over';
      g.globalAlpha = 1 - clear;
      g.fillStyle = '#000';
      g.fillRect(0, 0, W, H);
      g.globalCompositeOperation = 'lighter';
      addScaled(g, this.sums[2].canvas, 1, W, H);
    }
  }

  /**
   * Runs the rain in `page` (a window). The native host sets
   * `page.matrixNative` and calls `page.advanceMatrix()` once per tick,
   * because WebKit throttles timers in the saver's window. A plain browser
   * gets its own timer. `page.matrixGrid` reports the layout as {cols, rows}.
   */
  function start(page) {
    const settings = readSettings(page.matrixSettings);
    const bag = buildBag(settings.scripts);
    const renderer = new Renderer(page.document.getElementById('matrix'), page.document);
    const scaleNow = () => Math.min(page.devicePixelRatio || 1, MAX_SCALE);
    let rain = null;
    let frame = null;
    let scale = 0;

    function resize() {
      const width = page.innerWidth;
      const height = page.innerHeight;
      scale = scaleNow();
      rain = null;
      page.matrixGrid = {cols: 0, rows: 0};
      // The preview host creates the view with an empty frame first.
      if (!(width >= 1 && height >= 1)) return;
      // A preview shows the full-screen look in miniature: the same grid,
      // however small that makes the glyphs.
      const screenHeight = page.screen && page.screen.height >= 1 ? page.screen.height : height;
      const cellH = settings.preview ? settings.size * height / screenHeight : settings.size;
      const cols = Math.max(1, Math.round(width / (cellH * ASPECT)));
      const rows = Math.max(1, Math.ceil(height / cellH));
      page.matrixGrid = {cols, rows};
      const cellW = width / cols;
      renderer.resize({width, height, scale, cols, rows, cellW, cellH, settings, bag});
      rain = new Rain({cols, rows, random: () => Math.random(), bagSize: bag.bag.length});
      frame = {
        lum: new Float32Array(cols * rows), white: new Float32Array(cols * rows),
        index: new Uint16Array(cols * rows),
      };
      rain.paint(frame);
      renderer.draw(frame);
    }

    function advance() {
      if (scale !== scaleNow()) resize();
      if (!rain) return;
      rain.tick();
      rain.paint(frame);
      renderer.draw(frame);
    }

    page.addEventListener('resize', resize);
    resize();
    if (page.matrixNative) {
      page.advanceMatrix = advance;
    } else {
      page.setInterval(advance, 1000 * 100 / (TICKS_PER_SECOND * settings.speed));
    }
  }

  return {DEFAULTS, readSettings, buildBag, interp, glowLevels, Rain, start};
})();

if (typeof module === 'object') module.exports = MatrixV1;
else MatrixV1.start(window);
