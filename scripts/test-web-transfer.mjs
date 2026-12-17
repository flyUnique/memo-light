// Input on stdin only. Pin the test host's public key inside an isolated, temporary Chrome profile.
import assert from 'node:assert/strict';
import { createHash, X509Certificate } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { readFile, writeFile } from 'node:fs/promises';
import { basename, join } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { fileURLToPath } from 'node:url';
import { withChrome } from './chrome-test.mjs';

const photo = name => fileURLToPath(new URL('../Prototype/assets/' + name, import.meta.url));
const selfTest = process.argv.includes('--self-test');
const flags = [];
let link, sample, exercise;
if (!selfTest) {
  const setup = JSON.parse(readFileSync(0, 'utf8'));
  const { url, certificate } = setup;
  ({sample, exercise} = setup);
  link = new URL(url);
  assert.equal(link.protocol, 'https:');
  assert.equal(link.hostname, '127.0.0.1');
  const leaf = new X509Certificate(Buffer.from(certificate, 'base64'));
  assert.ok(link.hash.endsWith('.' + createHash('sha256').update(leaf.raw).digest('hex')));
  const spki = leaf.publicKey.export({ type: 'spki', format: 'der' });
  flags.push('--ignore-certificate-errors-spki-list=' + createHash('sha256').update(spki).digest('base64'));
}

await withChrome(async ({command, read, waitFor, profile}) => {
  if (selfTest) {
    assert.equal(await read('location.href'), 'about:blank');
    return;
  }

  async function capture(name, section) {
    const dir = process.env.MEMOLIGHT_WEB_PREVIEW;
    if (!dir) return;
    if (section) {
      await read(`document.querySelector(${JSON.stringify(section)}).scrollIntoView({block: 'center', behavior: 'instant'})`);
    } else await read("window.scrollTo({top: 0, behavior: 'instant'})");
    await command('Runtime.evaluate', {
      expression: 'document.fonts.ready.then(() => new Promise(resolve => requestAnimationFrame(() => resolve())))',
      awaitPromise: true,
    });
    const { data } = await command('Page.captureScreenshot', { format: 'png' });
    await writeFile(join(dir, name + '.png'), Buffer.from(data, 'base64'));
  }
  async function viewport(width, height, theme, fontSize = '') {
    await command('Emulation.setDeviceMetricsOverride', {width, height, deviceScaleFactor: 1, mobile: width < 600});
    await command('Emulation.setEmulatedMedia', {features: [{name: 'prefers-color-scheme', value: theme}]});
    await read(`document.documentElement.style.fontSize = ${JSON.stringify(fontSize)}`);
  }
  const phone = () => viewport(390, 844, 'light');
  const narrow = () => viewport(320, 568, 'dark', '21px');
  const desktop = () => viewport(1200, 820, 'light');
  const fits = () => read('document.documentElement.scrollWidth <= document.documentElement.clientWidth');
  const visible = selector => `(() => {
    const el = document.querySelector(${JSON.stringify(selector)});
    return !!el && !el.matches(':disabled') && !!el.getClientRects().length;
  })()`;
  async function click(selector) {
    await waitFor(visible(selector));
    await read('document.querySelector(' + JSON.stringify(selector) + ').click()');
  }
  // Programmatic clicks alone would succeed even when a control is covered or outside the screen.
  async function reachable(selector) {
    await waitFor(visible(selector));
    assert.ok(await read(`(() => {
      const el = document.querySelector(${JSON.stringify(selector)});
      el.scrollIntoView({block: 'center', behavior: 'instant'});
      const r = el.getBoundingClientRect();
      const hit = document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2);
      return el.tabIndex >= 0 && r.width > 0 && r.height > 0 && r.left >= -0.5 &&
        r.right <= innerWidth + 0.5 && r.top >= -0.5 && r.bottom <= innerHeight + 0.5 &&
        el.contains(hit) && !!(el.getAttribute('aria-label') || el.innerText.trim());
    })()`), selector + ' is not reachable');
  }
  async function thumbnails(selector, count) {
    await waitFor(`(() => {
      const images = Array.from(document.querySelectorAll(${JSON.stringify(selector)}));
      return images.length === ${count} && images.every(img =>
        img.complete && img.naturalWidth && img.naturalHeight && img.getClientRects().length);
    })()`);
  }
  // Observe the actual completion in the page, independently of the driver's polling interval.
  async function measure(selector) {
    if (!sample) return click(selector);
    await waitFor(visible(selector));
    await read(`(() => {
      const progress = document.getElementById('progress');
      const history = window.timings ??= [];
      const observer = new MutationObserver(() => {
        if (progress.hidden) {
          history.push(Math.round(performance.now() - start));
          observer.disconnect();
        }
      });
      observer.observe(progress, {attributes: true, attributeFilter: ['hidden']});
      const start = performance.now();
      document.querySelector('${selector}').click();
    })()`);
  }
  await command('Browser.setDownloadBehavior', {behavior: 'allow', downloadPath: profile});
  await viewport(320, 568, 'dark');
  const interrupted = exercise === 'interrupted';
  if (interrupted) {
    // Opening the bare home page must neither pair nor consume the one-time link.
    await command('Page.navigate', {url: link.origin});
    await waitFor('document.querySelector("#state")?.innerText === "未连接"');
    assert.ok(!await read(visible('#connect')));
    await command('Page.navigate', {url: 'about:blank'});
    await waitFor('location.href === "about:blank"');
  }
  await command('Page.navigate', {url: link.href});
  await waitFor(visible('#connect'));
  await waitFor('document.querySelector(".hero img").naturalWidth > 0 && document.querySelector(".brand img").naturalWidth > 0');
  assert.equal(await read('location.hash.length'), 0);
  assert.ok(await fits(), 'Narrow pairing page overflow');
  if (!interrupted) await capture('web-pairing');
  if (exercise === 'review') {
    await phone();
    await reachable('#connect');
    assert.ok(await fits(), 'Light pairing page overflow');
    await capture('web-pairing-light');
    await desktop();
    await capture('web-pairing-desktop');
    await narrow();
    await click('#certificate summary');
    assert.ok(await fits(), 'Large text fingerprint overflow');
    await click('#certificate summary');
    await reachable('#connect');
  }
  await click('#connect');
  if (exercise === 'review') {
    await reachable('#confirm');
    await reachable('#cancel');
    assert.ok(await fits(), 'Large text pairing confirmation overflow');
  }
  await click('#confirm');
  const {root} = await command('DOM.getDocument');
  const {nodeId} = await command('DOM.querySelector', {nodeId: root.nodeId, selector: '#files'});
  const select = files => command('DOM.setFileInputFiles', {nodeId, files});
  if (interrupted) {
    await waitFor(visible('#pick'));
    await waitFor('Array.from(document.querySelectorAll(".stack img")).every(img => img.naturalWidth > 0)');
    await phone();
    await reachable('#pick');
    assert.ok(!await read(visible('#send')), 'No photos should be ready yet');
    assert.ok(await fits(), 'Paired page overflow');
    await capture('web-ready');

    // Supply real fixture Files through a separate input, leaving the application's picker untouched.
    await desktop();
    await capture('web-ready-desktop');
    await read(`document.body.append(Object.assign(document.createElement('input'),
      {id: 'dropSource', type: 'file', multiple: true, hidden: true}))`);
    const source = await command('DOM.querySelector', {nodeId: root.nodeId, selector: '#dropSource'});
    await command('DOM.setFileInputFiles', {nodeId: source.nodeId, files: [photo('lake.jpg'), photo('coast.jpg')]});
    await read(`(() => {
      const input = document.querySelector('#dropSource');
      const files = [...input.files];
      input.remove();
      // A second drop appends to the unsubmitted selection.
      for (const file of files) {
        const dataTransfer = new DataTransfer();
        dataTransfer.items.add(file);
        for (const type of ['dragenter', 'dragover', 'drop']) {
          document.querySelector('#selection').dispatchEvent(
            new DragEvent(type, {bubbles: true, cancelable: true, dataTransfer}));
        }
      }
    })()`);
    await reachable('#send');
    await thumbnails('#list img', 2);
    assert.match(await read('document.querySelector("#list").innerText'), /lake\.jpg[\s\S]*coast\.jpg/);
    assert.ok(await fits(), 'Dropped selection overflow');
    await capture('web-selected-desktop');
    await phone();
    await reachable('#send');
    await reachable('#list li:last-child button[data-index]');
    assert.ok(await fits(), 'Phone selection overflow');
    await capture('web-selected', '#selection');
    await read('document.querySelector("#list li:first-child .preview").focus()');
    await click('#list li:first-child .preview');
    await waitFor('document.querySelector("#viewer[open] img")?.naturalWidth > 0');
    assert.ok(await fits());
    await capture('web-viewer');
    await command('Input.dispatchKeyEvent', {type: 'keyDown', key: 'Escape', code: 'Escape', windowsVirtualKeyCode: 27});
    await command('Input.dispatchKeyEvent', {type: 'keyUp', key: 'Escape', code: 'Escape', windowsVirtualKeyCode: 27});
    await waitFor('!document.querySelector("#viewer").open');
    await waitFor('!document.querySelector("#viewer img").hasAttribute("src")');
    assert.equal(await read('document.activeElement.matches("#list li:first-child .preview")'), true);
    assert.equal(await read('document.querySelectorAll("#list li").length'), 2);
    await click('#list li:last-child button[data-index]');
    await click('#list li:last-child button[data-index]');
    assert.equal(await read('document.querySelectorAll("#list li").length'), 0);
    assert.ok(!await read(visible('#send')));
    await narrow();
    // First and last share a name but differ in content. The third is a renamed duplicate.
    const different = join(profile, 'lake.jpg');
    const broken = join(profile, 'broken.jpg');
    const duplicate = join(profile, 'renamed.jpg');
    await writeFile(different, await readFile(photo('coast.jpg')));
    await writeFile(broken, Buffer.from('not an image'));
    await writeFile(duplicate, await readFile(photo('lake.jpg')));
    await select([photo('lake.jpg'), broken, duplicate, different]);
    await reachable('#send');
    assert.ok(await fits(), 'Large text mixed selection overflow');
    await click('#send');
    await waitFor(visible('#retry'));
    const result = () => read('document.querySelector("#outcome").innerText');
    assert.match(await result(), /新增 2 张，已备份 1 张，失败 1 张/);
    assert.match(await result(), /第 2 张失败/);
    await click('#retry');
    await click('#review');
    assert.match(await result(), /新增 0 张，已备份 3 张，失败 1 张/);
    await click('#accept');
    await waitFor(visible('#closedResult'));
    const history = await read('document.querySelector("#closedResult").innerText');
    assert.match(history, /已备份 3 张，失败 1 张/);
    assert.match(history, /已中断，未完成 1 张/);
    assert.match(history, /本页接收 1 张/);
    assert.equal(await read('document.querySelectorAll("#downloads a").length'), 1);
    await capture('web-interrupted', '#closedResult');
    // A completed download must still work after the host has gone away.
  } else {
    await waitFor(visible('#review'));
    assert.ok(!await read(visible('#accept')));
    assert.ok(!await read(visible('#decline')));
    assert.match(await read('document.querySelector("#route").innerText'), /待确认接收/);
    assert.ok(!await read(visible('#disconnect')));
    assert.ok(!await read(visible('#endConnection')));
    await click('#manageConnection');
    assert.ok(await read(visible('#endConnection')));
    await read('window.oldDisconnect = document.querySelector("#endConnection"), true');
    await click('#review');
    await read('window.oldAccept = document.querySelector("#accept"), true');
    await click('#decline');
    if (exercise) {
      await phone();
      await waitFor(visible('#review'));
      await capture('web-request');
      await narrow();
    }
    await click('#review');
    assert.ok(!await read(visible('#endConnection')));
    await read('window.oldDisconnect.click()');
    await read('window.oldAccept.click()');
    assert.ok(await read(visible('#accept')), 'Delayed consent must not accept a new request');
    if (exercise) {
      assert.equal(await read('document.activeElement.id'), 'accept');
      await reachable('#decline');
      await reachable('#accept');
      assert.ok(await fits(), 'Narrow incoming request overflow');
      await capture('web-incoming', '#incoming');
      assert.ok(await read('document.querySelector("#accept").click(), document.querySelector("#clear").disabled'));
      await click('#viewDownloads');
      assert.ok(await read('document.activeElement.matches("#downloads a")'));
    } else await measure('#accept');
  }
  if (exercise) {
    await reachable('#downloads a[download]');
    await thumbnails('#downloads img', 1);
    await click('#downloads .preview');
    await waitFor('document.querySelector("#viewer[open] img")?.naturalWidth > 0');
    await reachable('#closeViewer');
    await click('#closeViewer');
    assert.ok(await fits(), 'Large text downloads overflow');
    if (!interrupted) {
      await phone();
      await reachable('#clear');
      await reachable('#downloads a[download]');
      await capture('web-downloads', '#inbox');
    }
  }
  await click('#downloads a[download]');
  assert.ok(await fits(), 'Narrow receipt page overflow');
  const source = sample ?? photo('lighthouse.jpg');
  const expected = await readFile(source);
  let downloaded;
  for (let i = 0; i < 100; i++) {
    downloaded = await readFile(join(profile, basename(source))).catch(() => null);
    if (downloaded?.length === expected.length) break;
    await delay(50);
  }
  assert.ok(expected.equals(downloaded ?? Buffer.alloc(0)), 'Downloaded bytes differ');
  if (interrupted) return;
  if (sample) {
    await click('#review');
    await measure('#accept');
    await waitFor('window.timings.length === 2');
    assert.equal(await read('document.querySelectorAll("#downloads a").length'), 1);
  }
  await desktop();
  if (exercise) {
    await select([photo('lake.jpg'), photo('coast.jpg')]);
    await click('#send');
    await click('#retry');
    assert.ok(await read(visible('#replayCancel')), 'An unread selection requires review');
    assert.ok(!await read(visible('#send')));
    assert.ok(await read('document.querySelector("#replayHint").innerText.includes("未能读取")'));
    await read("document.activeElement.dispatchEvent(new KeyboardEvent('keydown', {key:'Escape',bubbles:true}))");
    assert.equal(await read('document.activeElement.id'), 'retry');
    await click('#list li:last-child button[data-index]');
    assert.equal(await read('document.querySelectorAll("#list li").length'), 1);
  } else await select([sample ?? photo('lake.jpg')]);
  await measure('#send');
  if (exercise) {
    await waitFor(visible('#retry'));
    await select([photo('coast.jpg')]);
    await click('#retry');
    assert.ok(await read('document.querySelector("#originals").innerText.includes("lake.jpg")'));
    assert.ok(!await read(visible('#send')), 'Draft must be disabled while reviewing the old batch');
    assert.equal(await read('document.activeElement.id'), 'replayCancel');
    await reachable('#replayConfirm');
    await capture('web-replay-desktop', '#replayCheck');
    await phone();
    await reachable('#replayCancel');
    await reachable('#replayConfirm');
    assert.ok(await fits(), 'Phone review overflow');
    await capture('web-replay', '#replayCheck');
    await desktop();
    await click('#replayConfirm');
    await click('#review');
    await click('#decline');
    await waitFor(visible('#retry'));
    assert.ok(await read('document.querySelector("#list").innerText.includes("coast.jpg")'));
    assert.ok(await read('document.querySelector("#previous").innerText.includes("lake.jpg")'));
    assert.ok(await read('document.querySelector("#inbound").innerText.includes("上次接收")'));
    assert.ok(await read('document.querySelector("#inbound").innerText.includes("拒绝")'));
  } else await measure('#retry');
  await waitFor('/已备份\\s*1/.test(document.querySelector("#outcome").innerText)');
  if (sample) {
    await waitFor('window.timings.length === 4');
    console.log('Web timing ' + (await read('window.timings')).join(' '));
  }
  assert.ok(await fits(), 'Wide result page overflow');
  await capture('web-result');
  if (exercise) {
    await narrow();
    await select(Array.from({length: 33}, () => photo('coast.jpg')));
    await reachable('#more');
    await waitFor('document.querySelectorAll("#list img[src]").length > 0');
    assert.ok(await read('document.querySelectorAll("#list img[src]").length < 20'), 'Off-screen rows should not keep images loaded');
    await click('#more');
    assert.equal(await read('document.querySelectorAll("#list li").length'), 33);
    assert.ok(await read('document.activeElement.matches("#list li button")'));
    await reachable('#send');
    assert.ok(await fits(), 'Large text result page overflow');
    await reachable('#retry');
    await click('#retry');
    await reachable('#replayConfirm');
    await reachable('#replayCancel');
    assert.ok(await fits(), 'Review overflow');
    await capture('web-replay-large-text', '#replayCheck');
    await click('#replayCancel');
  }
  await click('#disconnect');
  await waitFor('document.querySelector("#workspace").hidden');
  assert.ok(await read(visible('#downloads a[download]')));
  if (exercise) {
    assert.ok(await read('document.querySelector("#closedResult").innerText.includes("已备份 1")'));
    assert.ok(await read('document.querySelector("#closedResult").innerText.includes("上次接收")'));
    await read('window.confirm = () => false');
    await click('#clear');
    assert.ok(await read(visible('#downloads a[download]')));
    await read('window.confirm = () => true');
    await click('#clear');
    assert.ok(!await read(visible('#downloads a[download]')));
  }
}, flags);
console.log(selfTest ? 'Chrome driver ready' : 'Browser transfer passed');
