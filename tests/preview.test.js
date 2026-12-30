// Static checks on preview/index.html. No browser and no dependencies.
const assert = require('node:assert/strict');
const {readFileSync} = require('node:fs');
const path = require('node:path');
const {test} = require('node:test');
const {Script} = require('node:vm');

const REPO_URL = 'https://github.com/rohinshanker/matrix-v1-screensaver';
const CREDIT_URL =
    'https://commons.wikimedia.org/wiki/File:Digital_rain_animation_medium_letters_shine.gif';
const SCRIPT_IDS = [
  'latin', 'digits', 'kana', 'cyrillic', 'greek', 'kanji', 'hangul', 'devanagari', 'hebrew',
];

const html = readFileSync(path.join(__dirname, '..', 'preview', 'index.html'), 'utf8');
const style = html.match(/<style>([\s\S]*?)<\/style>/)[1];
const script = html.match(/<script>([\s\S]*?)<\/script>/)[1];
const markup = html.replace(/<style>[\s\S]*?<\/style>/, '').replace(/<script>[\s\S]*?<\/script>/, '');
const withoutComments = text => text.replace(/<!--[\s\S]*?-->/g, '').replace(/\/\*[\s\S]*?\*\//g, '');

/** Returns the tag text of the element with the given id. */
function tagWithId(id) {
  const tag = markup.match(new RegExp(`<[a-z]+[^>]*\\sid="${id}"[^>]*>`));
  assert.ok(tag, `no element with id "${id}"`);
  return tag[0];
}

test('the inline script is valid JavaScript', () => {
  assert.doesNotThrow(() => new Script(script));
});

test('the page is titled Matrix v1 and links to the repository', () => {
  assert.match(html, /<title>Matrix v1<\/title>/);
  assert.match(markup, /<h1[^>]*>Matrix v1<\/h1>/);
  assert.match(markup, /<meta name="viewport" content="width=device-width, initial-scale=1">/);
  const intro = markup.match(/<p class="intro">([\s\S]*?)<\/p>/)[1];
  assert.match(intro, /browser preview of the macOS screen saver/);
  assert.ok(intro.includes(`href="${REPO_URL}"`));
});

test('there is no tab system', () => {
  for (const pattern of [
    /role="tab/, /tablist/, /tabpanel/, /aria-selected/, /aria-controls/, /<menu/, /\[role=?"?tab/,
    /select\(tab|tabs\b/,
  ]) {
    assert.doesNotMatch(html, pattern);
  }
  assert.equal((markup.match(/<canvas/g) || []).length, 1);
  assert.equal((markup.match(/class="screen"/g) || []).length, 1);
});

test('nothing of the second variant is left', () => {
  for (const pattern of [
    /message/i, /Yifan/, /raining_code/, /MATLAB File Exchange/, /BSD/, /periodic/i, /finale/i,
    /tpl-/, /<template/, /type="radio"/, /<textarea/, /data-variant/, /VARIANTS/, /show-now/i,
  ]) {
    assert.doesNotMatch(html, pattern);
  }
});

test('the page does not describe its own making', () => {
  for (const pattern of [
    /mock-?up/i, /prototype/i, /variant/i, /\bagents?\b/i, /claude/i, /codex/i, /paseo/i,
    /personal-website/i, /\/Users\//, /\/tmp\//, /@[a-z0-9-]+\.[a-z]{2,}/i, /TODO|FIXME/,
  ]) {
    assert.doesNotMatch(html, pattern);
  }
});

test('the only outside addresses are the repository and the Wikimedia credit', () => {
  const addresses = withoutComments(html).match(/https?:\/\/[^\s"'<>)]+/g);
  assert.deepEqual([...addresses].sort(), [CREDIT_URL, REPO_URL].sort());

  // Every link and source attribute is one of the two anchors or an inline data address.
  const attributes = [...markup.matchAll(/\s(href|src|srcset|action|poster|data)="([^"]*)"/g)];
  for (const [, name, value] of attributes) {
    assert.ok([REPO_URL, CREDIT_URL, 'data:,'].includes(value), `${name}="${value}"`);
  }
  const anchors = [...markup.matchAll(/<a href="([^"]*)">/g)].map(match => match[1]);
  assert.deepEqual(anchors.sort(), [CREDIT_URL, REPO_URL].sort());
  assert.match(markup, /<link rel="icon" href="data:,">/);
  assert.equal((markup.match(/<link/g) || []).length, 1);
});

test('styles and script reach nothing outside the file', () => {
  for (const match of style.matchAll(/url\(\s*["']?([^)"']*)["']?\s*\)/g)) {
    assert.match(match[1], /^data:(font\/woff2|image\/svg\+xml);base64,/, match[1].slice(0, 40));
  }
  assert.doesNotMatch(style, /@import/);
  for (const pattern of [
    /\bimport\s*[({'"]/, /\bfetch\s*\(/, /XMLHttpRequest/, /WebSocket/, /EventSource/,
    /sendBeacon/, /new Worker/, /importScripts/, /serviceWorker/, /\.src\s*=/, /<script[^>]*\ssrc=/,
  ]) {
    assert.doesNotMatch(script, pattern);
    assert.doesNotMatch(markup, pattern);
  }
});

test('all nine character sets exist and are ticked by default', () => {
  const sets = script.match(/const SCRIPTS = \[([\s\S]*?)\n {2}\];/)[1];
  const ids = [...sets.matchAll(/\{id: '([a-z]+)'/g)].map(match => match[1]);
  assert.deepEqual(ids, SCRIPT_IDS);
  const labels = [...sets.matchAll(/label: '([^']+)'/g)].map(match => match[1]);
  assert.deepEqual(labels, [
    'Latin A–Z', 'Digits, symbols', 'Katakana', 'Cyrillic', 'Greek', 'Kanji', 'Hangul',
    'Devanagari', 'Hebrew',
  ]);
  assert.doesNotMatch(sets, /\bon:/);
  // Each set gets one checkbox, created ticked.
  assert.match(script, /for \(const script of SCRIPTS\) \{[\s\S]*?checked: true,[\s\S]*?\}\n/);
  assert.doesNotMatch(script, /checked: false/);
  assert.match(markup, /<div class="checks" id="characters"><\/div>/);
  // Clearing the last box puts Latin back.
  assert.match(script, /if \(!this\.boxes\.some\(other => other\.checked\)\) this\.boxes\[0\]\.checked = true;/);
});

test('the default look is size 8, glow 100, speed 100, green, mirror on', () => {
  assert.match(tagWithId('size'), /min="8" max="56" step="1" value="8"/);
  assert.match(tagWithId('glow'), /min="0" max="150" step="5" value="100"/);
  assert.match(tagWithId('speed'), /min="25" max="300" step="25" value="100"/);
  assert.match(tagWithId('mirror'), /type="checkbox"[^>]*\schecked>/);
  const colour = markup.match(/<select id="colour">([\s\S]*?)<\/select>/)[1];
  const options = [...colour.matchAll(/<option value="([a-z]+)"( selected)?>/g)];
  assert.deepEqual(options.map(match => match[1]), ['green', 'amber', 'ice', 'crimson', 'violet', 'ultraviolet']);
  assert.deepEqual(options.filter(match => match[2]).map(match => match[1]), ['green']);
  assert.match(script, /green: '#00ff00'/);
  assert.match(colour, /<option value="ultraviolet">Ultraviolet<\/option>/);
  assert.match(script, /ultraviolet: '#ff4fa3'/);
});

test('the controls, pause, preview and status bar are present', () => {
  assert.match(tagWithId('pause'), /<button type="button"/);
  assert.match(tagWithId('preview'), /<button type="button" class="default"/);
  assert.equal((markup.match(/class="status-bar-field"/g) || []).length, 3);
  for (const id of ['size', 'glow', 'speed']) {
    assert.match(markup, new RegExp(`<output id="${id}-readout" for="${id}">`));
  }
  assert.match(script, /document\.fullscreenElement/);
  assert.match(script, /addEventListener\('keydown'/);
});

test('reduced motion starts the page paused', () => {
  assert.match(script, /matchMedia\('\(prefers-reduced-motion: reduce\)'\)\.matches/);
  assert.match(script, /this\.paused = REDUCED_MOTION;/);
});

test('the layout fits a phone', () => {
  // Panels shrink instead of overflowing, and the settings wrap.
  assert.match(style, /\.settings \{[^}]*flex-wrap: wrap;/);
  assert.match(style, /\.settings fieldset \{[^}]*min-width: 0;/);
  assert.match(style, /\.screen canvas \{[^}]*width: 100%;/);
  assert.match(style, /\.app \{[^}]*max-width: 1180px;/);
});

test('the Jahobr credit is kept', () => {
  const credit = markup.match(/<p class="credit">([\s\S]*?)<\/p>/)[1];
  assert.match(credit, /Digital rain animation medium letters shine/);
  assert.match(credit, /Jahobr/);
  assert.match(credit, /CC0/);
  assert.ok(credit.includes(`href="${CREDIT_URL}"`));
});
