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

  async function capture(name) {
    const dir = process.env.MEMOLIGHT_WEB_PREVIEW;
    if (!dir) return;
    const { data } = await command('Page.captureScreenshot', { format: 'png' });
    await writeFile(join(dir, name + '.png'), Buffer.from(data, 'base64'));
  }
  const visible = selector => `(() => {
    const el = document.querySelector(${JSON.stringify(selector)});
    return !!el && !el.matches(':disabled') && !!el.getClientRects().length;
  })()`;
  async function click(selector) {
    await waitFor(visible(selector));
    await read('document.querySelector(' + JSON.stringify(selector) + ').click()');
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
  await command('Emulation.setDeviceMetricsOverride', {width: 320, height: 568, deviceScaleFactor: 1, mobile: true});
  await command('Emulation.setEmulatedMedia', {features: [{name: 'prefers-color-scheme', value: 'dark'}]});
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
  assert.equal(await read('location.hash.length'), 0);
  const fits = () => read('document.documentElement.scrollWidth <= window.innerWidth');
  assert.ok(await fits(), 'Narrow pairing page overflow');
  if (!interrupted) await capture('web-pairing');
  await click('#connect');
  await click('#confirm');
  const {root} = await command('DOM.getDocument');
  const {nodeId} = await command('DOM.querySelector', {nodeId: root.nodeId, selector: '#files'});
  const select = files => command('DOM.setFileInputFiles', {nodeId, files});
  if (interrupted) {
    await waitFor(visible('#pick'));
    // First and last share a name but differ in content. The third is a renamed duplicate.
    const different = join(profile, 'lake.jpg');
    const broken = join(profile, 'broken.jpg');
    const duplicate = join(profile, 'renamed.jpg');
    await writeFile(different, await readFile(photo('coast.jpg')));
    await writeFile(broken, Buffer.from('not an image'));
    await writeFile(duplicate, await readFile(photo('lake.jpg')));
    await select([photo('lake.jpg'), broken, duplicate, different]);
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
    await capture('web-interrupted');
    // A completed download must still work after the host has gone away.
  } else {
    await click('#review');
    await click('#decline');
    await click('#review');
    if (exercise) {
      assert.ok(await fits(), 'Narrow incoming request overflow');
      await capture('web-incoming');
      assert.ok(await read('document.querySelector("#accept").click(), document.querySelector("#clear").disabled'));
      await click('#viewDownloads');
      assert.ok(await read('document.activeElement.matches("#downloads a")'));
    } else await measure('#accept');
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
  await command('Emulation.setDeviceMetricsOverride', {width: 1200, height: 820, deviceScaleFactor: 1, mobile: false});
  await command('Emulation.setEmulatedMedia', {features: [{name: 'prefers-color-scheme', value: 'light'}]});
  if (exercise) {
    await select([photo('lake.jpg'), photo('coast.jpg')]);
    await click('#send');
    await click('#retry');
    assert.ok(await read(visible('#replayCancel')), 'An unread selection requires review');
    assert.ok(!await read(visible('#send')));
    assert.ok(await read('document.querySelector("#replayHint").innerText.includes("未能读取")'));
    await read("document.activeElement.dispatchEvent(new KeyboardEvent('keydown', {key:'Escape',bubbles:true}))");
    assert.equal(await read('document.activeElement.id'), 'retry');
    await click('#list li:last-child button');
    assert.equal(await read('document.querySelectorAll("#list li").length'), 1);
  } else await select([sample ?? photo('lake.jpg')]);
  await measure('#send');
  if (exercise) {
    await waitFor(visible('#retry'));
    await select([photo('coast.jpg')]);
    await click('#retry');
    assert.ok(await read('document.querySelector("#originals").innerText.includes("lake.jpg")'));
    assert.ok(!await read(visible('#send')), 'Draft must be disabled while reviewing the old batch');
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
  await read('window.scrollTo(0,0)');
  await capture('web-result');
  if (exercise) {
    await command('Emulation.setDeviceMetricsOverride', {width: 320, height: 568, deviceScaleFactor: 1, mobile: true});
    await command('Emulation.setEmulatedMedia', {features: [{name: 'prefers-color-scheme', value: 'dark'}]});
    await read("document.documentElement.style.fontSize='21px'");
    await select(Array.from({length: 33}, () => photo('coast.jpg')));
    await click('#more');
    assert.equal(await read('document.querySelectorAll("#list li").length'), 33);
    assert.ok(await fits(), 'Large text result page overflow');
    await click('#retry');
    assert.ok(await fits(), 'Review overflow');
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
