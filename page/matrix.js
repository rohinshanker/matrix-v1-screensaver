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
  const FLIP_RATE = 0.04;  // character changes per cell per tick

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
   * second drop reads it back to front, as the generator does. `unique` lists
   * each character once, in atlas order, and `tiles` maps `bag` onto it.
   */
  function buildBag(ids = DEFAULTS.scripts) {
    const bag = [];
    for (const script of SCRIPTS) {
      if (!ids.includes(script.id)) continue;
      const chars = [...script.chars];
      const repeats = Math.max(1, Math.round(60 * script.weight / chars.length));
      for (let r = 0; r < repeats; r++) bag.push(...chars);
    }
    const unique = [...new Set(bag)];
    const tile = new Map(unique.map((char, id) => [char, id]));
    return {bag, unique, tiles: Uint16Array.from(bag, char => tile.get(char))};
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
      this.flipDebt += this.glyph.length * FLIP_RATE;
      for (; this.flipDebt >= 1; this.flipDebt--) {
        const cell = randInt(random, 0, this.glyph.length - 1);
        this.glyph[cell] = randInt(random, 0, this.bagSize - 1);
      }
    }

    /** Writes each cell's green level, white level and bag index into `frame`. */
    paint(frame) {
      const {cols, rows, dropLength, distance, second} = this;
      distance.fill(0xFFFF);
      for (let c = 0; c < cols; c++) {
        // Drops are kept oldest first, so a newer drop's trail overwrites the
        // older one above its tip: the tip that passed last owns the cell.
        for (const drop of this.columns[c].drops) {
          const bottom = Math.min(rows - 1, drop.head);
          for (let r = Math.max(0, drop.head - dropLength + 1); r <= bottom; r++) {
            distance[r * cols + c] = drop.head - r;
            second[r * cols + c] = drop.second;
          }
        }
      }
      for (let i = 0; i < distance.length; i++) {
        const lit = distance[i] !== 0xFFFF;
        frame.lum[i] = lit ? this.rampLum[distance[i]] : 0;
        frame.white[i] = lit ? this.rampWhite[distance[i]] : 0;
        frame.index[i] = second[i] ? this.bagSize - 1 - this.glyph[i] : this.glyph[i];
      }
    }
  }

  /** The 2D context of `canvas`; throws when the canvas refuses one. */
  function context2d(canvas) {
    const ctx = canvas.getContext('2d');
    if (!ctx) throw new Error('A canvas refused its 2D context');
    return ctx;
  }

  /** White character tiles, tinted later by the renderer. */
  class Atlas {
    constructor({doc, chars, cellW, cellH, scale, mirror}) {
      this.pad = Math.ceil(cellH * scale * 0.18);
      this.tileW = Math.ceil(cellW * scale) + 2 * this.pad;
      this.tileH = Math.ceil(cellH * scale) + 2 * this.pad;
      const perRow = this.perRow = Math.max(1, Math.floor(2048 / this.tileW));
      this.canvas = doc.createElement('canvas');
      this.canvas.width = perRow * this.tileW;
      this.canvas.height = Math.ceil(chars.length / perRow) * this.tileH;
      this.xs = new Uint16Array(chars.length);
      this.ys = new Uint16Array(chars.length);

      const pen = context2d(this.canvas);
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
      });
    }
  }

  /** Replaces the layer `to` with `from`, scaled to fit. */
  function copyInto(to, from) {
    to.ctx.globalCompositeOperation = 'copy';
    to.ctx.globalAlpha = 1;
    const {width, height} = to.canvas;
    to.ctx.drawImage(from, 0, 0, from.width, from.height, 0, 0, width, height);
  }

  /** Adds `source` into `ctx` at `gain` times its brightness. */
  function addScaled(ctx, source, gain, width, height) {
    for (let left = gain; left > 0.004; left -= 1) {
      ctx.globalAlpha = Math.min(1, left);
      ctx.drawImage(source, 0, 0, source.width, source.height, 0, 0, width, height);
    }
  }

  /**
   * The fallback without WebGL2: one canvas image per lit cell, drawn
   * straight onto the visible canvas. Tiles are white, so the frame is drawn
   * in grey, multiplied by the colour, then given its white tips. Glow is a
   * chain of half-size copies added back, which needs no canvas filter and
   * keeps the only full-size buffer the canvas itself.
   */
  class Renderer {
    constructor(canvas, doc) {
      this.canvas = canvas;
      this.doc = doc;
    }

    layer(level) {
      const canvas = this.doc.createElement('canvas');
      canvas.width = Math.ceil(this.W / 2 ** level);
      canvas.height = Math.ceil(this.H / 2 ** level);
      return {canvas, ctx: context2d(canvas)};
    }

    resize({width, height, scale, cols, rows, cellW, cellH, settings, bag}) {
      // Taken here, not at construction, so a refusal surfaces with the others.
      this.ctx = context2d(this.canvas);
      Object.assign(this, {cols, rows, colour: settings.colour});
      this.W = this.canvas.width = Math.round(width * scale);
      this.H = this.canvas.height = Math.round(height * scale);
      this.atlas = new Atlas({
        doc: this.doc, chars: bag.unique, cellW, cellH, scale, mirror: settings.mirror,
      });
      this.tileOf = bag.tiles;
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
        if (k < 2) continue;
        this.sums[k] = this.layer(k);
        this.glares[k] = this.layer(k);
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
      for (let k = 1; k <= levels; k++) {
        copyInto(this.mips[k], k === 1 ? this.canvas : this.mips[k - 1].canvas);
        if (k >= 3) copyInto(this.glares[k], this.glares[k - 1].canvas);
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

  // Every lit cell is one instanced quad of its atlas tile. `cell` is the
  // cell's brightness, white level and tile (low byte, high byte); `at` is
  // the tile's top-left corner in device pixels. Pass 0 draws the coloured
  // frame, 1 the white tips, 2 the full-white tips at a quarter size.
  const CELL_VERTEX = `#version 300 es
in uvec4 cell;
in vec2 at;
uniform vec2 tile, target;
uniform float shrink;
uniform int perRow, pass;
out vec2 texel;
flat out float level;
void main() {
  float value = float(pass == 0 ? cell.x : cell.y);
  vec2 corner = vec2(gl_VertexID & 1, gl_VertexID >> 1);
  int id = int(cell.z) | int(cell.w) << 8;
  texel = (vec2(id % perRow, id / perRow) + corner) * tile;
  level = value / 255.0;
  vec2 px = (at + corner * tile) / shrink / target;
  bool hidden = pass == 2 ? value < 252.5 : value == 0.0;
  gl_Position = hidden ? vec4(2.0, 2.0, 0.0, 1.0)
                      : vec4(2.0 * px.x - 1.0, 1.0 - 2.0 * px.y, 0.0, 1.0);
}`;
  const CELL_FRAGMENT = `#version 300 es
precision highp float;
precision highp int;
uniform sampler2D atlas;
uniform vec3 colour;
uniform int pass;
in vec2 texel;
flat in float level;
out vec4 color;
void main() {
  float a = pass == 2 ? textureLod(atlas, texel / vec2(textureSize(atlas, 0)), 2.0).a
                      : texelFetch(atlas, ivec2(texel), 0).a * level;
  color = pass == 0 ? vec4(colour * a, a) : vec4(a);
}`;
  // A full-target triangle adding up to three textures at their gains.
  const SUM_VERTEX = `#version 300 es
void main() {
  vec2 p = vec2((gl_VertexID << 1) & 2, gl_VertexID & 2);
  gl_Position = vec4(2.0 * p - 1.0, 0.0, 1.0);
}`;
  const SUM_FRAGMENT = `#version 300 es
precision highp float;
uniform sampler2D a, b, c;
uniform vec3 gain;
uniform vec2 size;
out vec4 color;
void main() {
  vec2 uv = gl_FragCoord.xy / size;
  color = gain.x * texture(a, uv);
  if (gain.y > 0.0) color += gain.y * texture(b, uv);
  if (gain.z > 0.0) color += gain.z * texture(c, uv);
}`;
  const GL_OPTIONS = {
    alpha: false, antialias: false, depth: false, stencil: false,
    preserveDrawingBuffer: false, powerPreference: 'low-power',
  };

  /**
   * The same frame as `Renderer`, drawn by the GPU: the CPU only packs one
   * 4-byte record per cell. The sharp frame goes straight to the canvas and
   * is shrunk from there into the glow chain.
   */
  class GLRenderer {
    /**
     * A renderer for `canvas`, or null without a working WebGL2. A canvas
     * whose shaders failed is replaced by a fresh one for the 2D renderer.
     */
    static create(canvas, doc) {
      const gl = canvas.getContext('webgl2', GL_OPTIONS);
      if (!gl) return null;
      try {
        return new GLRenderer(canvas, doc, gl);
      } catch {
        canvas.replaceWith(canvas.cloneNode(false));
        return null;
      }
    }

    constructor(canvas, doc, gl) {
      Object.assign(this, {canvas, doc, gl});
      this.setup();
    }

    /** Creates the programs and buffers, again after a lost context returns. */
    setup() {
      const gl = this.gl;
      const program = (vertex, fragment) => {
        const p = gl.createProgram();
        for (const [type, source] of [[gl.VERTEX_SHADER, vertex], [gl.FRAGMENT_SHADER, fragment]]) {
          const shader = gl.createShader(type);
          gl.shaderSource(shader, source);
          gl.compileShader(shader);
          gl.attachShader(p, shader);
        }
        gl.linkProgram(p);
        if (!gl.getProgramParameter(p, gl.LINK_STATUS)) {
          throw new Error(gl.getProgramInfoLog(p) + gl.getAttachedShaders(p)
              .map(shader => gl.getShaderInfoLog(shader)).join(' '));
        }
        const uniforms = {};
        for (let i = gl.getProgramParameter(p, gl.ACTIVE_UNIFORMS); i-- > 0;) {
          const name = gl.getActiveUniform(p, i).name;
          uniforms[name] = gl.getUniformLocation(p, name);
        }
        return {p, u: uniforms};
      };
      this.cells = program(CELL_VERTEX, CELL_FRAGMENT);
      this.sum = program(SUM_VERTEX, SUM_FRAGMENT);
      gl.useProgram(this.sum.p);
      gl.uniform1i(this.sum.u.a, 1);
      gl.uniform1i(this.sum.u.b, 2);
      gl.uniform1i(this.sum.u.c, 3);
      this.vao = gl.createVertexArray();
      gl.bindVertexArray(this.vao);
      this.cellBuffer = gl.createBuffer();
      this.atBuffer = gl.createBuffer();
      const cellAttr = gl.getAttribLocation(this.cells.p, 'cell');
      const atAttr = gl.getAttribLocation(this.cells.p, 'at');
      gl.bindBuffer(gl.ARRAY_BUFFER, this.cellBuffer);
      gl.enableVertexAttribArray(cellAttr);
      gl.vertexAttribIPointer(cellAttr, 4, gl.UNSIGNED_BYTE, 0, 0);
      gl.vertexAttribDivisor(cellAttr, 1);
      gl.bindBuffer(gl.ARRAY_BUFFER, this.atBuffer);
      gl.enableVertexAttribArray(atAttr);
      gl.vertexAttribPointer(atAttr, 2, gl.SHORT, false, 0, 0);
      gl.vertexAttribDivisor(atAttr, 1);
      this.atlasTexture = gl.createTexture();
      this.layers = [];
    }

    texture(width, height) {
      const gl = this.gl;
      const texture = gl.createTexture();
      gl.bindTexture(gl.TEXTURE_2D, texture);
      gl.texStorage2D(gl.TEXTURE_2D, 1, gl.RGBA8, width, height);
      for (const [key, value] of [[gl.TEXTURE_MIN_FILTER, gl.LINEAR],
                                  [gl.TEXTURE_MAG_FILTER, gl.LINEAR],
                                  [gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE],
                                  [gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE]]) {
        gl.texParameteri(gl.TEXTURE_2D, key, value);
      }
      const fbo = gl.createFramebuffer();
      gl.bindFramebuffer(gl.FRAMEBUFFER, fbo);
      gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, texture, 0);
      const complete = gl.checkFramebufferStatus(gl.FRAMEBUFFER) === gl.FRAMEBUFFER_COMPLETE;
      const layer = {texture, fbo, width, height, complete};
      this.layers.push(layer);
      return layer;
    }

    layer(level) {
      return this.texture(Math.ceil(this.W / 2 ** level), Math.ceil(this.H / 2 ** level));
    }

    resize({width, height, scale, cols, rows, cellW, cellH, settings, bag}) {
      const gl = this.gl;
      Object.assign(this, {cols, rows});
      this.W = this.canvas.width = Math.round(width * scale);
      this.H = this.canvas.height = Math.round(height * scale);
      const atlas = new Atlas({
        doc: this.doc, chars: bag.unique, cellW, cellH, scale, mirror: settings.mirror,
      });
      this.tileOf = bag.tiles;
      gl.bindTexture(gl.TEXTURE_2D, this.atlasTexture);
      gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, atlas.canvas);
      gl.generateMipmap(gl.TEXTURE_2D);
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR_MIPMAP_NEAREST);
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.NEAREST);
      const at = new Int16Array(2 * cols * rows);
      for (let r = 0, i = 0; r < rows; r++) {
        for (let c = 0; c < cols; c++, i += 2) {
          at[i] = Math.round((c + 0.5) * cellW * scale - atlas.tileW / 2);
          at[i + 1] = Math.round((r + 0.5) * cellH * scale - atlas.tileH / 2);
        }
      }
      gl.bindBuffer(gl.ARRAY_BUFFER, this.atBuffer);
      gl.bufferData(gl.ARRAY_BUFFER, at, gl.STATIC_DRAW);
      this.packed = new Uint8Array(4 * cols * rows);
      gl.bindBuffer(gl.ARRAY_BUFFER, this.cellBuffer);
      gl.bufferData(gl.ARRAY_BUFFER, this.packed.byteLength, gl.DYNAMIC_DRAW);

      const [r, g, b] = [1, 3, 5].map(i => parseInt(settings.colour.slice(i, i + 2), 16) / 255);
      gl.useProgram(this.cells.p);
      gl.uniform3f(this.cells.u.colour, r, g, b);
      gl.uniform2f(this.cells.u.tile, atlas.tileW, atlas.tileH);
      gl.uniform1i(this.cells.u.perRow, atlas.perRow);
      gl.uniform1i(this.cells.u.atlas, 0);

      for (const layer of this.layers) {
        gl.deleteTexture(layer.texture);
        gl.deleteFramebuffer(layer.fbo);
      }
      this.layers = [];
      this.glow = glowLevels(cellH * scale, settings.glow);
      this.glowing = settings.glow > 0;
      this.mips = [];
      this.sums = [];
      this.glares = [];
      const levels = this.glowing ? this.glow.levels : 0;
      for (let k = 1; k <= levels; k++) {
        this.mips[k] = this.layer(k);
        if (k < 2) continue;
        this.sums[k] = this.layer(k);
        this.glares[k] = this.layer(k);
      }
      // A failed allocation leaves nothing to draw with. A lost context is
      // excused: its restore builds everything again.
      if (gl.isContextLost()) return;
      const error = gl.getError();
      if (error !== gl.NO_ERROR || !this.layers.every(layer => layer.complete)) {
        throw new Error(`The GPU cannot draw the frame (${error})`);
      }
    }

    /** Draws the cells of `pass` into the bound target of `width` by `height`. */
    drawCells(pass, width, height, shrink) {
      const {gl, cells} = this;
      gl.uniform1i(cells.u.pass, pass);
      gl.uniform2f(cells.u.target, width, height);
      gl.uniform1f(cells.u.shrink, shrink);
      gl.drawArraysInstanced(gl.TRIANGLE_STRIP, 0, 4, this.cols * this.rows);
    }

    /** Writes `gain` times the layers `a`, `b` and `c` into `to` (null: the canvas). */
    addLayers(to, gain, a, b = a, c = a) {
      const {gl, sum} = this;
      const [width, height] = to ? [to.width, to.height] : [this.W, this.H];
      gl.bindFramebuffer(gl.FRAMEBUFFER, to ? to.fbo : null);
      gl.viewport(0, 0, width, height);
      [a, b, c].forEach((layer, i) => {
        gl.activeTexture(gl.TEXTURE1 + i);
        gl.bindTexture(gl.TEXTURE_2D, layer.texture);
      });
      gl.uniform3f(sum.u.gain, ...gain);
      gl.uniform2f(sum.u.size, width, height);
      gl.drawArrays(gl.TRIANGLES, 0, 3);
    }

    draw({lum, white, index}) {
      const {gl, W, H, packed, tileOf, glowing} = this;
      for (let i = 0, j = 0; i < lum.length; i++, j += 4) {
        const tile = tileOf[index[i]];
        packed[j] = lum[i] < 0.01 ? 0 : Math.max(1, Math.round(lum[i] * 255));
        packed[j + 1] = white[i] < 0.01 ? 0 : Math.max(1, Math.round(white[i] * 255));
        packed[j + 2] = tile & 255;
        packed[j + 3] = tile >> 8;
      }
      gl.bindBuffer(gl.ARRAY_BUFFER, this.cellBuffer);
      gl.bufferSubData(gl.ARRAY_BUFFER, 0, packed);
      gl.bindVertexArray(this.vao);
      gl.useProgram(this.cells.p);
      gl.activeTexture(gl.TEXTURE0);
      gl.bindTexture(gl.TEXTURE_2D, this.atlasTexture);

      gl.bindFramebuffer(gl.FRAMEBUFFER, null);
      gl.viewport(0, 0, W, H);
      gl.disable(gl.BLEND);
      gl.clearColor(0, 0, 0, 1);
      gl.clear(gl.COLOR_BUFFER_BIT);
      gl.enable(gl.BLEND);
      gl.blendFunc(gl.ONE, gl.ONE_MINUS_SRC_ALPHA);
      this.drawCells(0, W, H, 1);
      gl.blendFunc(gl.ONE, gl.ONE);
      this.drawCells(1, W, H, 1);
      if (!glowing) return;

      const {levels, clear, bloom, glare} = this.glow;
      const tips = this.glares[2];
      gl.bindFramebuffer(gl.FRAMEBUFFER, tips.fbo);
      gl.viewport(0, 0, tips.width, tips.height);
      gl.clear(gl.COLOR_BUFFER_BIT);
      this.drawCells(2, tips.width, tips.height, 4);

      gl.disable(gl.BLEND);
      const half = this.mips[1];
      gl.bindFramebuffer(gl.READ_FRAMEBUFFER, null);
      gl.bindFramebuffer(gl.DRAW_FRAMEBUFFER, half.fbo);
      gl.blitFramebuffer(0, 0, W, H, 0, 0, half.width, half.height, gl.COLOR_BUFFER_BIT,
                         gl.LINEAR);
      gl.useProgram(this.sum.p);
      for (let k = 2; k <= levels; k++) {
        this.addLayers(this.mips[k], [1, 0, 0], this.mips[k - 1]);
        if (k >= 3) this.addLayers(this.glares[k], [1, 0, 0], this.glares[k - 1]);
      }
      for (let k = levels; k >= 2; k--) {
        const up = k < levels ? this.sums[k + 1] : this.mips[k];
        this.addLayers(this.sums[k], [bloom[k], glare[k], k < levels ? 1 : 0],
                       this.mips[k], this.glares[k], up);
      }
      // Keep `clear` of the sharp frame and add the glow on top.
      gl.enable(gl.BLEND);
      gl.blendColor(0, 0, 0, clear);
      gl.blendFunc(gl.ONE, gl.CONSTANT_ALPHA);
      this.addLayers(null, [1, 0, 0], this.sums[2]);
    }
  }

  /**
   * Runs the rain in `page` (a window). The native host sets
   * `page.matrixNative` and calls `page.advanceMatrix()` once per tick,
   * because WebKit throttles timers in the saver's window. A plain browser
   * gets its own timer. `page.matrixGrid` reports the layout as {cols, rows}
   * and `page.matrixRenderer` names the renderer, 'webgl2' or '2d', or
   * 'none' while nothing can draw (yet): then each tick tries the set-up
   * again, once. A tick returns the name when it has changed since start or
   * the last report.
   */
  function start(page) {
    const settings = readSettings(page.matrixSettings);
    const bag = buildBag(settings.scripts);
    const canvas = () => page.document.getElementById('matrix');
    let gpu = GLRenderer.create(canvas(), page.document);
    let renderer = gpu || new Renderer(canvas(), page.document);
    page.matrixRenderer = gpu ? 'webgl2' : '2d';
    // Ticks a lost GPU context may stay away, about two seconds' worth.
    const patience = Math.ceil(2 * TICKS_PER_SECOND * settings.speed / 100);
    const scaleNow = () => Math.min(page.devicePixelRatio || 1, MAX_SCALE);
    let rain = null;
    let frame = null;
    let scale = 0;
    let lostTicks = -1;  // ticks since the GPU context was lost, or -1
    let reported = null;

    /**
     * Swaps in the 2D renderer on a fresh canvas when the GPU cannot draw. The
     * next resize check sets it up.
     */
    function fallBack() {
      canvas().replaceWith(canvas().cloneNode(false));
      gpu = null;
      lostTicks = -1;
      renderer = new Renderer(canvas(), page.document);
      page.matrixRenderer = '2d';
      scale = 0;
    }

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
      try {
        renderer.resize({width, height, scale, cols, rows, cellW, cellH, settings, bag});
      } catch {
        if (gpu) {
          fallBack();
          return resize();
        }
        // Nothing can draw: say so, and let the next tick try again.
        page.matrixRenderer = 'none';
        scale = 0;
        return;
      }
      rain = new Rain({cols, rows, random: () => Math.random(), bagSize: bag.bag.length});
      frame = {
        lum: new Float32Array(cols * rows), white: new Float32Array(cols * rows),
        index: new Uint16Array(cols * rows),
      };
      rain.paint(frame);
      renderer.draw(frame);
      page.matrixRenderer = gpu ? 'webgl2' : '2d';
    }

    function advance() {
      if (gpu && lostTicks >= 0 && ++lostTicks > patience) fallBack();
      if (scale !== scaleNow()) resize();
      if (rain) {
        rain.tick();
        rain.paint(frame);
        renderer.draw(frame);
      }
      if (page.matrixRenderer !== reported) return reported = page.matrixRenderer;
    }

    page.addEventListener('resize', resize);
    // The GPU canvas reads back only in the task that drew it, so a check
    // draws the current frame again, without a tick, before reading it.
    page.matrixRedraw = () => rain && renderer.draw(frame);
    if (gpu) {
      // Ask for a lost context back and rebuild on its return. Events from a
      // canvas the 2D renderer has replaced change nothing.
      canvas().addEventListener('webglcontextlost', event => {
        event.preventDefault();
        lostTicks = 0;
      });
      canvas().addEventListener('webglcontextrestored', () => {
        if (!gpu) return;
        lostTicks = -1;
        try {
          gpu.setup();
        } catch {
          fallBack();
        }
        resize();
      });
    }
    resize();
    reported = page.matrixRenderer;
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
