const assert = require('node:assert/strict');
const {readFileSync} = require('node:fs');
const path = require('node:path');
const {test} = require('node:test');
const {runInNewContext} = require('node:vm');

const file = path.join(__dirname, '..', 'page', 'matrix.js');
const MatrixV1 = require(file);
const {DEFAULTS, readSettings, buildBag, interp, glowLevels, Rain, start} = MatrixV1;

/** Deterministic random numbers in [0, 1). */
function seeded(seed) {
  return () => {
    seed = (seed + 0x6D2B79F5) | 0;
    let t = Math.imul(seed ^ (seed >>> 15), 1 | seed);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

// start() takes its randomness from Math.random. Every run sees the same rain.
Math.random = seeded(8);

/** A canvas that records what is drawn on it, with the pen state at the time. */
function fakeCanvas() {
  const canvas = {width: 0, height: 0, ops: []};
  const pen = {
    canvas, globalAlpha: 1, globalCompositeOperation: 'source-over', fillStyle: '', font: '',
    flip: 1,
    // Non-Latin scripts are drawn wider than a cell; Latin fits.
    measureText(text) {
      const size = parseFloat(/([\d.]+)px/.exec(this.font)[1]);
      return {width: size * (text.codePointAt(0) >= 0x0391 ? 1 : 0.6)};
    },
    save() {}, restore() {}, translate() {},
    scale(x) { this.flip = x; },
    record(op, extra) {
      canvas.ops.push({
        op, mode: this.globalCompositeOperation, alpha: this.globalAlpha, fill: this.fillStyle,
        ...extra,
      });
    },
    fillText(char) { this.record('text', {char, flip: this.flip, font: this.font}); },
    fillRect(x, y, w, h) { this.record('rect', {x, y, w, h}); },
    drawImage(source, ...args) { this.record('image', {source, args}); },
  };
  canvas.getContext = kind => (assert.equal(kind, '2d'), pen);
  return canvas;
}

/** A window with one `matrix` canvas, 720 by 340 points at 2x unless told otherwise. */
function fakePage(overrides = {}) {
  const main = fakeCanvas();
  const made = [];
  const timers = [];
  const listeners = {};
  const page = {
    innerWidth: 720, innerHeight: 340, devicePixelRatio: 2,
    document: {
      getElementById: id => (assert.equal(id, 'matrix'), main),
      createElement(tag) {
        assert.equal(tag, 'canvas');
        made.push(fakeCanvas());
        return made.at(-1);
      },
    },
    addEventListener: (event, fn) => { listeners[event] = fn; },
    setInterval: (fn, delay) => { timers.push({fn, delay}); },
    ...overrides,
  };
  return {page, main, made, timers, listeners};
}

/** Splits the main canvas's record into frames; each starts with a black fill. */
function frames(main) {
  const result = [];
  for (const op of main.ops) {
    if (op.op === 'rect' && op.mode === 'source-over' && op.alpha === 1) result.push([]);
    result.at(-1).push(op);
  }
  return result;
}

test('settings fall back to the defaults unless valid', () => {
  for (const raw of [undefined, null, 'x', 7, {}]) assert.deepEqual(readSettings(raw), DEFAULTS);
  const all = {size: 20, glow: 0, speed: 250, mirror: false, colour: '#59C8ff', preview: true};
  assert.deepEqual(readSettings(all), {...all, scripts: DEFAULTS.scripts});
  assert.deepEqual(readSettings({size: 2, glow: 900, speed: -5}),
                   {...DEFAULTS, size: 8, glow: 150, speed: 25});
  assert.deepEqual(readSettings({size: 99, glow: -1, speed: 1e9}),
                   {...DEFAULTS, size: 56, glow: 0, speed: 300});
  assert.deepEqual(
      readSettings({size: '20', glow: NaN, speed: Infinity, mirror: 0, preview: 'yes',
                    colour: 'red; background: url(x)'}),
      DEFAULTS);
  assert.deepEqual(readSettings({colour: '#fff'}), DEFAULTS);
  assert.deepEqual(readSettings({colour: 5}), DEFAULTS);
});

test('the bag mixes Latin with other scripts, katakana most of all', () => {
  const {bag, unique} = buildBag();
  assert.equal(new Set(unique).size, unique.length);
  assert.deepEqual([...new Set(bag)], unique);
  const share = test => bag.filter(char => test.test(char)).length / bag.length;
  const shares = {
    latin: share(/[A-Z]/), digits: share(/[0-9\-><=*|":+]/), kana: share(/[ｦ-ﾝ]/),
    cyrillic: share(/[ЁА-Я]/), greek: share(/[Α-Ω]/),
    kanji: share(/[日月火水木金土山川田天気電脳光闇夢幻影龍風雷空海]/),
    hangul: share(/[ㄱ-ㅣ]/), devanagari: share(/[क-ह]/), hebrew: share(/[א-ת]/),
  };
  assert.ok(Math.abs(Object.values(shares).reduce((a, b) => a + b) - 1) < 1e-9);
  // Each script's share follows its weight, whatever the size of its alphabet.
  const weights = {latin: 2, digits: 1.2, kana: 3, cyrillic: 1.2, greek: 1,
    kanji: 1, hangul: 1, devanagari: 1, hebrew: 1};
  for (const [name, weight] of Object.entries(weights)) {
    assert.ok(Math.abs(shares[name] - weight / 12.4) < 0.03, `${name}: ${shares[name]}`);
  }
  for (const char of ['A', 'Z', '7', '+', 'ｱ', 'ﾝ', 'Ж', 'Ё', 'Ω']) {
    assert.ok(unique.includes(char), char);
  }
  assert.ok(!unique.includes('΢'));  // unassigned code point between rho and sigma
});

test('interp is linear between knots and beyond the ends', () => {
  const xs = [0, 10, 30];
  const ys = [0, 100, 0];
  assert.equal(interp(0, xs, ys), 0);
  assert.equal(interp(5, xs, ys), 50);
  assert.equal(interp(10, xs, ys), 100);
  assert.equal(interp(20, xs, ys), 50);
  assert.equal(interp(30, xs, ys), 0);
  assert.equal(interp(-5, xs, ys), -50);
  assert.equal(interp(40, xs, ys), -50);
});

test('glow strength scales the blur weights and dims the sharp frame', () => {
  const sum = list => list.reduce((a, b) => a + b, 0);
  const off = glowLevels(68, 0);
  assert.equal(off.clear, 1);
  assert.equal(sum(off.bloom) + sum(off.glare), 0);

  const full = glowLevels(68, 100);
  assert.equal(full.levels, 7);
  assert.equal(full.clear, 0.5);
  assert.ok(Math.abs(sum(full.bloom) - 1.76) < 1e-9);
  assert.ok(Math.abs(sum(full.glare) - 1.2) < 1e-9);
  // Close glow near level 3.5, far glow near 5.5, glare just past 6.
  assert.ok(full.bloom[3] > 0 && full.bloom[4] > 0 && full.bloom[5] > 0 && full.bloom[6] > 0);
  assert.ok(full.glare[6] > 1 && full.glare[7] > 0 && full.glare[5] === 0);

  const strong = glowLevels(68, 150);
  assert.equal(strong.clear, 0.5);
  assert.ok(Math.abs(sum(strong.bloom) - 1.5 * 1.76) < 1e-9);
  assert.equal(glowLevels(68, 50).clear, 0.75);

  // Small glyphs keep at least three levels and never use the two sharpest.
  const small = glowLevels(8, 100);
  assert.equal(small.levels, 3);
  assert.equal(small.bloom.length, 4);
  assert.equal(small.bloom[0] + small.bloom[1] + small.glare[0] + small.glare[1], 0);
  assert.ok(Math.abs(sum(small.bloom) - 1.76) < 1e-9 && Math.abs(small.glare[3] - 1.2) < 1e-9);
  assert.equal(glowLevels(400, 100).levels, 7);
  for (const weights of [full, strong, small, glowLevels(400, 100)]) {
    assert.ok([...weights.bloom, ...weights.glare].every(w => w >= 0));
  }
});

test('drop length and cycle follow the generator presets', () => {
  const sizes = rows => {
    const rain = new Rain({cols: 2, rows, random: seeded(1), bagSize: 50});
    return [rain.dropLength, rain.cycle];
  };
  assert.deepEqual(sizes(6), [15, 60]);
  assert.deepEqual(sizes(12), [25, 150]);
  assert.deepEqual(sizes(25), [35, 250]);
  assert.deepEqual(sizes(1), [7, 14]);
  assert.deepEqual(sizes(135), [120, 1096]);
});

test('the rain starts mid-fall with a steady share of lit cells', () => {
  const [cols, rows] = [80, 32];
  const rain = new Rain({cols, rows, random: seeded(2), bagSize: 500});
  assert.equal(rain.t, rain.cycle + rain.dropLength + rows);
  const frame = {
    lum: new Float32Array(cols * rows), white: new Float32Array(cols * rows),
    index: new Uint16Array(cols * rows),
  };
  for (let i = 0; i < 40; i++) {
    rain.tick();
    rain.paint(frame);
    const lit = frame.lum.filter(v => v > 0).length / frame.lum.length;
    assert.ok(lit > 0.1 && lit < 0.5, `lit share ${lit}`);
    assert.ok(frame.white.some(v => v === 1));
    assert.ok(frame.index.every(v => v < 500));
  }
});

test('each column starts two drops per cycle', () => {
  const rain = new Rain({cols: 30, rows: 12, random: seeded(3), bagSize: 50});
  const starts = new Array(30).fill(0);
  const seconds = new Array(30).fill(0);
  for (let i = 0; i < 10 * rain.cycle; i++) {
    rain.tick();
    rain.columns.forEach((column, c) => {
      const drop = column.drops.at(-1);
      if (drop && drop.head === 0) {
        starts[c]++;
        seconds[c] += drop.second;
      }
    });
  }
  for (let c = 0; c < 30; c++) {
    assert.ok(starts[c] >= 19 && starts[c] <= 21, `column ${c}: ${starts[c]} drops`);
    assert.ok(seconds[c] >= 9 && seconds[c] <= 11);
  }
});

test('a drop falls a row per tick behind a white tip and leaves when its tail does', () => {
  const rows = 25;
  const rain = new Rain({cols: 1, rows, random: seeded(4), bagSize: 50});
  const frame = {
    lum: new Float32Array(rows), white: new Float32Array(rows), index: new Uint16Array(rows),
  };
  const column = rain.columns[0];
  column.next = Infinity;
  column.drops = [{head: 20, second: 0}];
  rain.paint(frame);
  assert.equal(frame.lum[20], 1);
  assert.equal(frame.white[20], 1);
  assert.equal(frame.lum[19], 1);
  assert.ok(Math.abs(frame.white[19] - 0.4) < 1e-6);
  assert.ok(Math.abs(frame.lum[10] - 0.8) < 1e-6);  // steady part of the trail
  assert.equal(frame.white[10], 0);
  assert.equal(frame.lum[21], 0);  // nothing below the tip
  for (let r = 0; r < 20; r++) assert.ok(frame.lum[r] <= frame.lum[r + 1]);
  assert.ok(frame.lum[0] > 0 && frame.lum[0] < 0.6);

  rain.tick();
  assert.equal(column.drops[0].head, 21);

  // The trail's last row is dark, so the drop is gone once that row leaves.
  column.drops = [{head: rows + rain.dropLength - 2, second: 0}];
  rain.paint(frame);
  assert.equal(frame.lum[rows - 1], 0);
  assert.ok(frame.lum[rows - 2] === 0 && frame.lum[rows - 3] === 0);
  rain.tick();
  assert.equal(column.drops.length, 1);
  rain.tick();
  assert.equal(column.drops.length, 0);
  rain.paint(frame);
  assert.ok(frame.lum.every(v => v === 0) && frame.white.every(v => v === 0));
});

test('the tip that passed last owns a cell and second drops read the bag backwards', () => {
  const rows = 25;
  const bagSize = 50;
  const rain = new Rain({cols: 1, rows, random: seeded(5), bagSize});
  const frame = {
    lum: new Float32Array(rows), white: new Float32Array(rows), index: new Uint16Array(rows),
  };
  rain.columns[0].drops = [{head: 20, second: 0}, {head: 12, second: 1}];
  rain.paint(frame);
  for (let r = 0; r <= 12; r++) assert.equal(frame.index[r], bagSize - 1 - rain.glyph[r]);
  for (let r = 13; r <= 20; r++) assert.equal(frame.index[r], rain.glyph[r]);
  assert.equal(frame.white[12], 1);
  assert.equal(frame.white[20], 1);
  assert.ok(frame.lum[13] < 1 && frame.lum[12] === 1);
});

test('about four cells in a hundred change character each tick', () => {
  const rain = new Rain({cols: 40, rows: 25, random: seeded(6), bagSize: 500});
  const before = rain.glyph.slice();
  rain.tick();
  const changed = before.filter((glyph, i) => glyph !== rain.glyph[i]).length;
  assert.ok(changed > 30 && changed <= 40, `${changed} changes`);

  // Five cells earn a change every five ticks.
  const tiny = new Rain({cols: 1, rows: 5, random: seeded(7), bagSize: 500});
  let ticksWithChange = 0;
  for (let i = 0; i < 50; i++) {
    const old = tiny.glyph.slice();
    tiny.tick();
    if (old.some((glyph, j) => glyph !== tiny.glyph[j])) ticksWithChange++;
  }
  assert.ok(ticksWithChange >= 8 && ticksWithChange <= 10, `${ticksWithChange} ticks`);
});

test('the native host owns the clock: one tick per call and no page timer', () => {
  const {page, main, timers, listeners} = fakePage({matrixNative: true});
  start(page);
  assert.equal(timers.length, 0);
  assert.equal(typeof listeners.resize, 'function');
  assert.deepEqual([main.width, main.height], [1440, 680]);
  assert.equal(frames(main).length, 1);
  page.advanceMatrix();
  page.advanceMatrix();
  assert.equal(frames(main).length, 3);
});

test('a browser gets a timer at the speed setting', () => {
  for (const [speed, delay] of [[undefined, 100], [200, 50], [25, 400]]) {
    const {page, main, timers} = fakePage({matrixSettings: {speed}});
    start(page);
    assert.equal(page.advanceMatrix, undefined);
    assert.deepEqual(timers.map(timer => timer.delay), [delay]);
    timers[0].fn();
    assert.equal(frames(main).length, 2);
  }
});

test('the script starts itself in a page and exports in Node', () => {
  const {page, main, timers} = fakePage();
  page.window = page;
  runInNewContext(readFileSync(file, 'utf8'), page);
  assert.equal(frames(main).length, 1);
  assert.equal(timers.length, 1);
  assert.equal(typeof MatrixV1.start, 'function');
});

test('a frame is grey glyphs, the colour, white tips, then the glow', () => {
  const {page, main, made} = fakePage({matrixNative: true, matrixSettings: {colour: '#ffb000'}});
  start(page);
  const atlas = made[0];
  const [frame] = frames(main);
  assert.deepEqual(
      {fill: frame[0].fill, w: frame[0].w, h: frame[0].h}, {fill: '#000', w: 1440, h: 680});

  const tint = frame.findIndex(op => op.mode === 'multiply');
  const {op, fill, alpha, w} = frame[tint];
  assert.deepEqual({op, fill, alpha, w}, {op: 'rect', fill: '#ffb000', alpha: 1, w: 1440});
  const grey = frame.slice(1, tint);
  assert.ok(grey.length > 50);
  assert.ok(grey.every(op => op.op === 'image' && op.source === atlas &&
                             op.mode === 'source-over' && op.alpha >= 0.01 && op.alpha <= 1));
  // Each glyph is drawn at its brightness: mostly the steady 0.8, fading to nothing.
  const levels = grey.map(op => op.alpha);
  assert.ok(new Set(levels).size > 10 && Math.min(...levels) < 0.2);
  assert.ok(levels.filter(alpha => Math.abs(alpha - 0.8) < 1e-6).length > grey.length / 5);

  const dim = frame.findIndex((op, i) => i > tint && op.op === 'rect');
  const tips = frame.slice(tint + 1, dim);
  assert.ok(tips.length > 5 && tips.length < grey.length);
  assert.ok(tips.every(op => op.source === atlas && op.mode === 'lighter'));
  assert.ok(tips.some(op => op.alpha === 1) && tips.some(op => Math.abs(op.alpha - 0.4) < 1e-6));

  // Glyphs keep their atlas size and stay inside the padded canvas.
  for (const op of [...grey, ...tips]) {
    const [sx, sy, sw, sh, dx, dy, dw, dh] = op.args;
    assert.ok(sw === dw && sh === dh && sx + sw <= atlas.width && sy + sh <= atlas.height);
    assert.ok(Number.isInteger(dx) && Number.isInteger(dy));
    assert.ok(dx > -sw && dx < 1440 && dy > -sh && dy < 680);
  }

  // The sharp frame is dimmed to half, then the quarter-size glow is added.
  assert.deepEqual({mode: frame[dim].mode, alpha: frame[dim].alpha, fill: frame[dim].fill},
                   {mode: 'source-over', alpha: 0.5, fill: '#000'});
  const glow = frame.slice(dim + 1);
  assert.equal(glow.length, 1);
  assert.deepEqual({mode: glow[0].mode, alpha: glow[0].alpha, size: glow[0].args.slice(4)},
                   {mode: 'lighter', alpha: 1, size: [0, 0, 1440, 680]});
  assert.deepEqual([glow[0].source.width, glow[0].source.height], [360, 170]);
});

test('glow layers halve in size, and glare comes only from the white tips', () => {
  const {page, main, made} = fakePage({matrixNative: true});
  start(page);
  const atlas = made[0];
  const layers = made.slice(1);
  // Level 1 has only a copy; levels 2 to 4 have a copy, a sum and a glare layer.
  assert.equal(layers.length, 1 + 3 * 3);
  const sizes = [...new Set(layers.map(layer => `${layer.width}x${layer.height}`))];
  assert.deepEqual(sizes, ['720x340', '360x170', '180x85', '90x43']);

  const halfCopy = layers[0];
  assert.deepEqual(halfCopy.ops.map(op => [op.mode, op.source === main]), [['copy', true]]);
  const tipLayer = layers.find(layer => layer.ops.some(op => op.source === atlas));
  const tips = tipLayer.ops.filter(op => op.source === atlas);
  assert.deepEqual([tipLayer.width, tipLayer.height], [360, 170]);
  assert.ok(tips.every(op => op.mode === 'lighter' && op.alpha === 1));
  const whiteTips = frames(main)[0].filter(op => op.mode === 'lighter' && op.alpha === 1 &&
                                                 op.source === atlas);
  assert.equal(tips.length, whiteTips.length);
  assert.deepEqual(tips[0].args.slice(4), whiteTips[0].args.slice(4).map(v => v / 4));

  // Every sum layer is cleared, then only added to.
  const sums = layers.filter(layer => layer.ops[0].op === 'rect' && layer !== tipLayer);
  assert.equal(sums.length, 3);
  for (const sum of sums) {
    assert.ok(sum.ops.slice(1).every(op => op.op === 'image' && op.mode === 'lighter' &&
                                           op.alpha > 0.004 && op.alpha <= 1));
  }

  // The sums take 1.76 of the blurred frame and 1.2 of the blurred white tips
  // between them, and each passes its total up to the next sharper level.
  const copies = layers.filter(layer => layer.ops[0].mode === 'copy');
  const chain = from => {
    const next = copies.find(layer => layer.ops[0].source === from);
    return next ? [next, ...chain(next)] : [];
  };
  const frameCopies = chain(main);
  const glares = [tipLayer, ...chain(tipLayer)];
  assert.deepEqual([frameCopies.length, glares.length], [4, 3]);
  assert.equal(copies.length, 4 + 2);
  const gain = sources => sums.flatMap(sum => sum.ops)
      .filter(op => sources.includes(op.source)).reduce((total, op) => total + op.alpha, 0);
  assert.ok(Math.abs(gain(frameCopies) - 1.76) < 1e-9);
  assert.ok(Math.abs(gain(glares) - 1.2) < 1e-9);
  assert.equal(gain(sums), 2);
  for (const sum of sums) {
    for (const op of sum.ops.slice(1)) {
      const same = op.source.width === sum.width && op.source.height === sum.height;
      assert.ok(sums.includes(op.source) ? op.source.width < sum.width : same);
    }
  }
});

test('no glow means no extra layers and no dimming', () => {
  const {page, main, made} = fakePage({matrixNative: true, matrixSettings: {glow: 0}});
  start(page);
  assert.equal(made.length, 1);
  const [frame] = frames(main);
  assert.equal(frame.filter(op => op.op === 'rect').length, 2);
  assert.equal(frame.at(-1).mode, 'lighter');
  assert.equal(frame.at(-1).source, made[0]);
  page.advanceMatrix();
  assert.equal(made.length, 1);
});

test('the atlas holds each character once, mirrored on request and squeezed to fit', () => {
  const {unique} = buildBag();
  for (const mirror of [true, false]) {
    const {page, made} = fakePage({matrixNative: true, matrixSettings: {mirror}});
    start(page);
    const atlas = made[0];
    const drawn = atlas.ops.filter(op => op.op === 'text');
    assert.deepEqual(drawn.map(op => op.char), unique);
    assert.ok(atlas.width <= 2048 && atlas.height > 0);
    assert.ok(drawn.every(op => op.fill === '#fff' && /^bold 17\.28px Menlo/.test(op.font)));
    const sign = mirror ? -1 : 1;
    assert.equal(drawn.find(op => op.char === 'A').flip, sign);
    const kana = drawn.find(op => op.char === 'ｱ').flip;
    assert.ok(Math.sign(kana) === sign && Math.abs(kana) < 0.7 && Math.abs(kana) > 0.5);
  }
});

test('an empty frame draws nothing until it gets a size', () => {
  for (const [width, height] of [[0, 0], [0, 340], [720, 0], [undefined, undefined]]) {
    const {page, main, made, listeners} = fakePage(
        {matrixNative: true, innerWidth: width, innerHeight: height});
    start(page);
    page.advanceMatrix();
    assert.equal(main.ops.length + made.length, 0);
    assert.deepEqual(page.matrixGrid, {cols: 0, rows: 0});
    page.innerWidth = 720;
    page.innerHeight = 340;
    listeners.resize();
    assert.equal(frames(main).length, 1);
    assert.deepEqual(page.matrixGrid, {cols: 125, rows: 43});
    page.advanceMatrix();
    assert.equal(frames(main).length, 2);
    page.innerWidth = 0;
    listeners.resize();
    page.advanceMatrix();
    assert.equal(frames(main).length, 2);
    assert.deepEqual(page.matrixGrid, {cols: 0, rows: 0});
  }
});

test('the canvas follows the display scale, up to 2x', () => {
  const {page, main} = fakePage({matrixNative: true, devicePixelRatio: 3});
  start(page);
  assert.deepEqual([main.width, main.height], [1440, 680]);
  page.devicePixelRatio = 1;
  page.advanceMatrix();
  assert.deepEqual([main.width, main.height], [720, 340]);
  // The change of scale redrew the layout and then ticked once.
  assert.equal(frames(main).length, 3);
  page.devicePixelRatio = undefined;
  page.advanceMatrix();
  assert.deepEqual([main.width, main.height], [720, 340]);
  assert.equal(frames(main).length, 4);
});

test('a preview is the full-screen look in miniature', () => {
  const tileHeight = overrides => {
    const {page, main} = fakePage({matrixNative: true, ...overrides});
    start(page);
    return frames(main)[0][1].args[3];
  };
  const preview = {preview: true};
  // Tile height is the cell at 2x plus padding of 18% on each side.
  assert.equal(tileHeight({}), 16 + 2 * 3);
  assert.equal(tileHeight({matrixSettings: preview, innerHeight: 491, screen: {height: 982}}),
               8 + 2 * 2);
  assert.equal(tileHeight({matrixSettings: preview, innerHeight: 170, screen: {height: 982}}),
               3 + 2 * 1);
  for (const screen of [undefined, {}, {height: 0}]) {
    assert.equal(tileHeight({matrixSettings: preview, screen}), 16 + 2 * 3);
  }
  // A 262 by 170 preview of a 1512 by 982 display keeps that display's grid
  // at every glyph size, so each setting looks different in it.
  for (const [size, cols, rows] of [[8, 263, 123], [20, 105, 50], [34, 62, 29], [56, 38, 18]]) {
    const {page} = fakePage({
      matrixSettings: {preview: true, size}, innerWidth: 262, innerHeight: 170,
      screen: {height: 982},
    });
    start(page);
    assert.deepEqual(page.matrixGrid, {cols, rows});
  }
  assert.equal(tileHeight({innerHeight: 170, screen: {height: 982}}), 16 + 2 * 3);
});

test('the grid fills the frame with cells about 0.72 wide', () => {
  const {page, main} = fakePage({matrixNative: true, matrixSettings: {size: 20, glow: 0}});
  start(page);
  assert.deepEqual(page.matrixGrid, {cols: 50, rows: 17});
  for (let i = 0; i < 300; i++) page.advanceMatrix();
  const xs = new Set();
  const ys = new Set();
  for (const op of main.ops) {
    if (op.op !== 'image') continue;
    xs.add(op.args[4]);
    ys.add(op.args[5]);
  }
  assert.equal(xs.size, 50);  // 720 / (20 * 0.72)
  assert.equal(ys.size, 17);  // 340 / 20
});

test('script selection filters bad ids and draws only the chosen alphabets', () => {
  assert.equal(DEFAULTS.size, 8);
  const alphabets = {
    latin: 'ABCDEFGHIJKLMNOPQRSTUVWXYZ',
    digits: '0123456789-><=*|":+',
    katakana: 'ｦ' + Array.from({length: 45}, (_, i) => String.fromCodePoint(0xFF71 + i)).join(''),
    cyrillic: 'Ё' + Array.from({length: 32}, (_, i) => String.fromCodePoint(0x0410 + i)).join(''),
    greek: 'ΑΒΓΔΕΖΗΘΙΚΛΜΝΞΟΠΡΣΤΥΦΧΨΩ',
    kanji: '日月火水木金土山川田天気電脳光闇夢幻影龍風雷空海',
    hangul: Array.from({length: 51}, (_, i) => String.fromCodePoint(0x3131 + i)).join(''),
    devanagari: Array.from({length: 37}, (_, i) => String.fromCodePoint(0x0915 + i)).join(''),
    hebrew: Array.from({length: 27}, (_, i) => String.fromCodePoint(0x05D0 + i)).join(''),
  };
  assert.deepEqual(DEFAULTS.scripts, Object.keys(alphabets));
  for (const scripts of [undefined, null, 7, 'latin', [], ['bad', null, 5], {}]) {
    assert.deepEqual(readSettings({scripts}).scripts, DEFAULTS.scripts);
  }
  assert.deepEqual(readSettings({scripts: ['hebrew', 'latin', 'bad', 'hebrew', 7]}).scripts,
                   ['hebrew', 'latin']);
  for (const [id, chars] of Object.entries(alphabets)) {
    const {bag, unique} = buildBag([id]);
    assert.deepEqual(unique, [...chars]);
    assert.ok(bag.every(char => chars.includes(char)));
    const {page, made} = fakePage({matrixNative: true, matrixSettings: {scripts: [id]}});
    start(page);
    const glyphs = made[0].ops.filter(op => op.op === 'text');
    assert.deepEqual(glyphs.map(op => op.char), unique);
    for (const glyph of glyphs) {
      const width = 17.28 * (glyph.char.codePointAt(0) >= 0x0391 ? 1 : 0.6);
      assert.ok(Math.abs(glyph.flip) * width <= 8 * 0.72 * 2 * 0.94 + 1e-9);
    }
  }
});
