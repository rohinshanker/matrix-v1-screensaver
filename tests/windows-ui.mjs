// Run the generated WebView2 documents headlessly, with only the native
// postMessage endpoint substituted. No web server or project npm packages.
import {execFileSync} from 'node:child_process';
import {mkdirSync, readFileSync, writeFileSync} from 'node:fs';
import {resolve} from 'node:path';

const dir = resolve('build/windows/ui');
mkdirSync(dir, {recursive: true});
execFileSync('go', ['test', '-count=1', '-run', '^TestDocuments$', './windows'], {
  env: {...process.env, MATRIX_WINDOWS_HTML: dir}, stdio: 'inherit',
});
const pages = ['settings', 'show', 'preview'].map(name => readFileSync(dir + '/' + name + '.html', 'utf8'));

async function check(page, dir, [settings, show, preview]) {
  const issues = [];
  const assert = (ok, msg) => { if (!ok) throw new Error(msg); };
  page.on('pageerror', error => issues.push(error.message));
  page.on('console', message => {
    if (message.type() === 'error') issues.push(message.text());
  });
  page.on('requestfailed', request => issues.push(request.url()));
  await page.evaluate(() => {
    window.messages = [];
    window.chrome ??= {};
    window.chrome.webview = {postMessage: value => window.messages.push(value)};
  });
  await page.setContent(settings);
  const shot = name => page.screenshot({path: dir + '/' + name + '.png', fullPage: true});
  const waitForRain = async () => {
    await page.waitForFunction(() => document.querySelector('iframe').srcdoc.length > 0);
    await page.frameLocator('iframe').locator('canvas').waitFor({timeout: 3000});
    const frame = page.frames()[1];
    await frame.waitForFunction(() => ['webgl2', '2d'].includes(window.matrixRenderer), null, {timeout: 3000});
    return frame.evaluate(() => window.matrixSettings);
  };
  const initial = await waitForRain();
  assert(initial.size === 8 && initial.scripts.length === 9 && initial.colour === '#00ff00', 'defaults');
  for (const [width, height] of [[300,980],[301,800],[375,812],[485,800],[486,800],[590,660],[768,1024],[1280,800],[1440,900],[290,480]]) {
    await page.setViewportSize({width,height});
    const bad = await page.evaluate(() => {
      const bad = [...document.querySelectorAll('label,button,output,fieldset')].filter(el =>
        el.scrollWidth > el.clientWidth + 1 || el.getBoundingClientRect().right > innerWidth);
      if (document.documentElement.scrollWidth > innerWidth) bad.push(document.body);
      return bad.map(el => el.textContent.slice(0, 30));
    });
    assert(!bad.length, width + 'px overflow ' + bad);
    if (width === 290) {
      await page.getByText('Cancel', {exact:true}).scrollIntoViewIfNeeded();
      await page.screenshot({path: dir + '/settings-narrow-footer.png'});
      await page.evaluate(() => scrollTo(0, 0));
      await page.screenshot({path: dir + '/settings-narrow-header.png'});
    } else {
      await shot('settings-' + width);
    }
  }
  await page.setViewportSize({width:590,height:660});
  assert(await page.evaluate(() => document.documentElement.scrollHeight <= innerHeight), 'dialog clipped');
  for (const name of ['Glyph size','Glow','Speed']) {
    const slider = page.getByRole('slider', {name});
    await slider.focus();
    await slider.press('End');
  }
  await page.getByLabel('Mirror characters').uncheck();
  await page.getByLabel('Same colour on each screen').check();
  await page.getByLabel('Green', {exact:true}).click();
  assert(await page.getByLabel('Green', {exact:true}).isChecked(), 'empty colour selection');
  await page.getByLabel('Ultraviolet', {exact:true}).check();
  await page.getByLabel('Green', {exact:true}).uncheck();
  for (const box of await page.locator('#scripts input').all()) await box.click();
  assert(await page.locator('#scripts :checked').count() === 1, 'empty character selection');
  await page.waitForTimeout(250);
  const live = await waitForRain();
  assert(live.colour === '#ff4fa3' && live.size === 56 && live.glow === 150 && live.speed === 300 &&
         live.mirror === false && live.scripts.join() === 'hebrew', 'preview out of sync');
  await shot('settings-custom');
  await page.getByRole('button', {name:'OK',exact:true}).click();
  await page.getByText('Defaults', {exact:true}).click();
  await page.getByLabel('Glyph size').press('Home');
  await page.getByLabel('Glow').press('Home');
  await page.getByLabel('Speed').press('Home');
  await page.keyboard.press('Enter');
  await page.keyboard.press('Escape');
  await page.getByText('Cancel', {exact:true}).click();
  const events = await page.evaluate(() => window.messages);
  const [custom, minimum] = events.slice(0,2).map(value => JSON.parse(value.slice(5)));
  assert(events.length === 4 && events[0].startsWith('save:') && custom.sameColour && !custom.mirror &&
    custom.colours.join() === 'pink' && custom.scripts.join() === 'hebrew' && custom.size === 56 &&
    minimum.mirror && minimum.scripts.length === 9 && minimum.glow === 0 && minimum.speed === 25 &&
    minimum.size === 8 && events[2] === 'cancel' && events[3] === 'cancel', 'settings bridge');
  const tree = await page.locator('body').ariaSnapshot();
  assert((tree.match(/checkbox "/g) || []).length === 17, 'accessible checkbox count');
  // Check live settings and save messages. Save each script alone for visual inspection.
  await page.locator('#defaults').click();
  const scripts = ['latin','digits','katakana','cyrillic','greek','kanji','hangul','devanagari','hebrew'];
  const palette = [
    ['green','#00ff00'], ['amber','#ffb000'], ['ice','#59c8ff'],
    ['crimson','#ff3030'], ['violet','#b06cff'], ['pink','#ff4fa3'],
  ];
  const selectOnly = async (group, value) => {
    await page.locator('#' + group + ' input[value="' + value + '"]').check();
    const others = page.locator('#' + group + ' input:not([value="' + value + '"])');
    for (const box of await others.all()) await box.uncheck();
  };
  for (const [index, script] of scripts.entries()) {
    const [colour, hex] = palette[index % palette.length];
    await selectOnly('scripts', script);
    await selectOnly('colours', colour);
    // The preview replaces its frame document after a short debounce.
    await page.waitForFunction(({script, colour, hex}) => {
      const rain = document.getElementById('rain').contentWindow;
      return rain.matrixGrid?.rows > 0 && rain.matrixSettings.scripts.join() === script &&
        rain.matrixSettings.colours.join() === colour && rain.matrixSettings.colour === hex;
    }, {script, colour, hex}, {timeout: 5000});
    const rain = page.locator('#rain');
    const documentStart = () => rain.evaluate(el => el.contentWindow.performance.timeOrigin);
    const start = await documentStart();
    const first = await rain.screenshot();
    await page.waitForTimeout(460);
    const second = await rain.screenshot({path: dir + '/rain-' + script + '.png'});
    assert(start === await documentStart(), script + ' preview reloaded between frames');
    assert(!first.equals(second), script + ' preview did not animate');
    const before = await page.evaluate(() => window.messages.length);
    await page.locator('#ok').click();
    const saved = await page.evaluate(i => window.messages[i], before);
    assert(saved?.startsWith('save:'), script + ' missing save event');
    const values = JSON.parse(saved.slice(5));
    assert(values.scripts.join() === script && values.colours.join() === colour, script + ' save mismatch');
  }
  const renderers = [];
  for (const [name, html, width, height] of [['show',show,1280,800],['preview',preview,240,150]]) {
    await page.goto('about:blank');
    await page.setViewportSize({width,height});
    await page.setContent(html);
    await page.waitForFunction(() => window.matrixGrid?.rows > 0);
    const stats = await page.evaluate(() => ({
      renderer: window.matrixRenderer, preview: window.matrixSettings.preview,
      colour: window.matrixSettings.colour, cursor: getComputedStyle(document.body).cursor,
    }));
    assert(stats.preview === (name === 'preview') && stats.colour === '#59c8ff' &&
      stats.renderer !== 'none' && stats.cursor === 'none', name + ' settings');
    renderers.push(stats.renderer);
    const first = await page.screenshot({fullPage:true});
    await page.waitForTimeout(350);
    const second = await shot(name);
    assert(!first.equals(second), name + ' did not animate');
  }
  assert(!issues.length, issues.join('\n'));
  return {tree,renderers,issues};
}

const session = '-s=matrixwin-' + process.pid;
const cli = (...args) => execFileSync('playwright-cli', [session, '--raw', ...args], {
  cwd: dir, encoding: 'utf8', maxBuffer: 4 * 1024 * 1024,
});
const script = dir + '/inspect.js';
writeFileSync(script, 'async page => (' + check + ')(page,' + JSON.stringify(dir) + ',' + JSON.stringify(pages) + ')');
try {
  cli('open', 'about:blank');
  const output = cli('run-code', '--filename=' + script);
  const result = JSON.parse(output);
  writeFileSync(dir + '/accessibility.yml', result.tree);
  console.log('Settings, full-screen and preview pages passed.', result.renderers, dir);
} finally {
  cli('close');
}
