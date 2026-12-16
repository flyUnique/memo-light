// Run with Node 22+ and Chrome. CHROME_BIN may point to a Chromium executable.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { withChrome } from './chrome-test.mjs';

await withChrome(async ({ command, read, waitFor }) => {
  async function click(action, value) {
    const selector = '[data-action="' + action + '"]' + (value === undefined ? '' : '[data-value="' + value + '"]');
    const clicked = await read(`(() => {
      const button = [...document.querySelectorAll(${JSON.stringify(selector)})].find(el =>
        !el.disabled && !el.closest('[inert],[hidden]') && el.getClientRects().length);
      button?.click();
      return !!button;
    })()`);
    assert.ok(clicked, 'Missing or disabled ' + selector);
  }

  async function select(...ids) {
    await click('choose-photos');
    for (const id of ids) await click('select', id);
    await click('apply-selection');
  }

  const text = selector => read('document.querySelector(' + JSON.stringify(selector) + ').innerText');

  async function checkWebTransfer() {
    await click('device', 'mac');
    const initialHeight = await read('document.querySelector(".pair-slot").offsetHeight');
    await click('make-code', '');
    const originalCode = await read('state.code');
    await click('qr-mode', 'wechat');
    assert.equal(await read('state.code'), originalCode);
    assert.match(await text('#mac-content'), /微信小程序演示/);
    assert.equal(await read('document.querySelector(".pair-slot").offsetHeight'), initialHeight);
    await click('qr-mode', 'native');
    await click('cancel-code');
    await click('make-code', 'web');
    assert.match(await text('#connection-label'), /等待浏览器连接/);
    assert.equal(await read('document.querySelector(".pair-slot").offsetHeight'), initialHeight);
    assert.equal(await read('document.activeElement.dataset.action'), 'copy-link');
    assert.ok(await read('document.documentElement.scrollWidth <= innerWidth'));
    assert.equal(await read('document.querySelector(".pair-slot > :not([inert]) .fingerprint").textContent.replaceAll(" ","").length'), 64);
    await click('cancel-code');
    assert.equal(await read('document.activeElement.dataset.value'), 'web');
    await click('make-code', 'web');
    await click('channel', 'tailscale');
    assert.equal(await read('state.web || state.pairing !== "offline"'), false);
    await click('channel', 'lan');
    await click('make-code', 'web');
    await click('jump', 'phone-scan');
    assert.match(await text('#phone-body .web-connect'), /SHA-256/);
    await read('document.querySelector("#phone-body .web-check summary").click()');
    assert.equal(await read('document.querySelector("#phone-body details[open] .fingerprint").innerText.replaceAll(" ", "").length'), 64);
    assert.ok(await read('document.documentElement.scrollWidth <= innerWidth'));
    await click('scan');
    assert.match(await text('#connection-label'), /等待确认配对 · 局域网 · 网页/);
    await click('pair', 'phone');
    await click('pair', 'mac');
    assert.match(await text('#connection-label'), /局域网 · 网页/);
    assert.match(await text('#mac-content'), /128 MiB/);
    await click('group-recipient', 'phone');
    assert.doesNotMatch(await text('#mac-content'), /128 MiB/);
    await click('group-recipient', 'phone');
    await select('lake');
    await click('review');
    await click('device', 'phone');
    await click('accept', 'phone');
    await click('full-cache', 'mac-phone');
    assert.equal(await read('webDownloads.phone.size'), 0);
    assert.match(await text('#phone-body .batch-card'), /网页暂存空间不足/);
    assert.doesNotMatch(await text('#phone-body .batch-card'), /网页已校验|已备份|备份完成/);
    await click('device', 'mac');
    assert.match(await text('#mac-content .batch-card'), /重试这一批/);
    await click('replay');
    await click('device', 'phone');
    await click('accept', 'phone');
    await waitFor('state.job.phase === "done"');
    assert.match(await text('#phone-body .batch-card'), /网页已接收/);
    assert.match(await text('#phone-body .batch-card'), /刷新或关闭网页前下载保存/);
    await click('open-receiver');
    assert.ok(await read('document.querySelector("#phone-body a[download]")?.href.endsWith("lake.jpg")'));
    await waitFor('document.querySelector("#phone-body .web-downloads img")?.naturalWidth > 0');
    await read('document.querySelector("#phone-body .web-downloads button").click()');
    assert.match(await text('dialog[open]'), /演示样张/);
    await read('document.querySelector("dialog[open] .close-modal").click()');
    assert.equal(await read('library.phone.size'), 0);
    await click('clear-cache');
    assert.match(await text('dialog[open]'), /确认照片已经下载/);
    await click('cancel-clear');
    assert.equal(await read('webDownloads.phone.size'), 1);
    await click('tab', 'phone-work');
    await select('coast');
    assert.match(await text('#phone-body .web-sample'), /IMG_2041/);
    await click('review');
    await click('device', 'mac');
    await click('decline', 'mac');
    assert.match(await text('#mac-content'), /本批已拒绝/);
    await click('add-device');
    await click('extra-make-code', 'web');
    await click('group-jump', 'extra');
    await click('extra-scan');
    await click('extra-pair', 'extra');
    await click('device', 'mac');
    await click('extra-pair', 'mac');
    assert.match(await text('#connection-label'), /已配对 2 台设备/);
    assert.match(await text('#mac-content [data-recipient=extra]'), /网页/);
    assert.match(await text('#mac-content [data-targets]'), /发给 2 台设备/);
    await click('remove-peer', 'phone');
    assert.equal(await read('state.extraPeer.connected'), true);
    await click('device', 'phone');
    await click('tab', 'phone-library');
    assert.ok(await read('document.querySelector("#phone-body a[download]")?.href.endsWith("lake.jpg")'));
    await click('clear-cache');
    await click('confirm-clear');
    assert.equal(await read('webDownloads.phone.size'), 0);
    assert.equal(await read('library.phone.size'), 0);
    assert.match(await text('#phone-body'), /网页暂未收到照片/);
  }

  async function checkDraftAndFocus() {
    await click('device', 'phone');
    await click('phone-scan');
    await click('mac-connect', 'sample');
    await click('pair', 'phone');
    await click('pair', 'mac');
    await click('device', 'phone');
    await select('coast');
    await waitFor(`(() => {
      const el = document.activeElement;
      const rect = el.getBoundingClientRect();
      const nav = document.querySelector('#phone-nav');
      const bottom = getComputedStyle(nav).position === 'fixed' ? nav.getBoundingClientRect().top : innerHeight;
      return el.dataset.action === 'review' && rect.bottom + 6 < bottom &&
        rect.top >= 6 && el.contains(document.elementFromPoint(rect.x + rect.width / 2, rect.y + rect.height / 2));
    })()`);
    await click('review');
    await click('device', 'mac');
    await click('decline', 'mac');
    await click('device', 'phone');
    await select('coast', 'lane');
    assert.match(await text('#phone-body .batch-card'), /IMG_2041/);
    assert.match(await text('#phone-body .photo-grid'), /IMG_2043/);
    await click('replay');
    assert.match(await text('dialog[open]'), /核对上次选片/);
    await click('cancel-resend');
    assert.match(await text('#phone-body .batch-card'), /IMG_2041/);
    await click('replay');
    await click('confirm-resend');
    await click('device', 'mac');
    await click('choose-folder');
    await click('set-folder', 'standard');
    await click('accept', 'mac');
    assert.equal(await read('document.activeElement.tagName'), 'H3');
    assert.ok(await read('!!document.querySelector("#mac-content [data-action=add-device]:enabled")'));
    await click('add-device');
    await click('extra-cancel');
    await waitFor('document.querySelector("#mac-content .batch-card h3").innerText === "备份完成"');
    await click('tab', 'mac-library');
    assert.match(await text('#mac-content'), /IMG_2041/);
    assert.doesNotMatch(await text('#mac-content'), /IMG_2043/);
    await click('device', 'phone');
    await click('group-recipient', 'mac');
    assert.ok(await read('document.querySelector("#phone-body [data-action=replay]").disabled'));
  }

  async function checkMultipleTargets() {
    await click('device', 'mac');
    await click('tab', 'mac-work');
    await click('add-device');
    await click('extra-make-code', '');
    await click('device', 'extra');
    await click('extra-scan');
    await click('extra-pair', 'extra');
    await click('device', 'mac');
    await click('extra-pair', 'mac');
    await select('lake');
    await click('device', 'phone');
    await click('group-recipient', 'mac');
    await click('group-send');
    await click('device', 'mac');
    assert.ok(await read('document.querySelector("#mac-content [data-action=group-send]").disabled'));
    assert.match(await text('#mac-content [data-targets]'), /取消勾选/);
    await click('group-recipient', 'phone');
    await click('group-send');
    await click('group-decline', 'phone-mac');
    await select('lake', 'hills');
    await click('group-recipient', 'extra');
    await click('group-recipient', 'phone');
    await click('group-send');
    assert.match(await text('#mac-content [data-recipient=extra]'), /湖面倒影/);
    assert.match(await text('#mac-content [data-recipient=phone]'), /暮色山脊/);
    await click('device', 'extra');
    await click('group-accept', 'mac-extra');
    assert.equal(await read('document.activeElement.tagName'), 'SPAN');
    await click('fail-photo', 'mac-extra');
    assert.match(await text('#phone-body'), /本批照片备份失败/);
    await click('device', 'mac');
    await click('group-retry', 'mac-extra');
    await click('confirm-resend');
    assert.match(await text('#mac-content [data-recipient=extra]'), /湖面倒影/);
    assert.match(await text('#mac-content [data-recipient=phone]'), /等待接收端确认/);
  }

  const actions = await readFile(new URL('../Tests/Fixtures/device-actions.csv', import.meta.url), 'utf8');
  for (const [width, height, theme, fontSize] of [[320, 568, 'dark', '21px'], [1200, 820, 'light', '']]) {
    await command('Emulation.setDeviceMetricsOverride', { width, height, deviceScaleFactor: 1, mobile: false });
    await command('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-color-scheme', value: theme }] });
    await command('Page.navigate', { url: new URL('../Prototype/index.html', import.meta.url).href });
    await waitFor('document.readyState === "complete" && !!document.querySelector("#phone-body .photo-hero")');
    await read('document.body.style.fontSize = ' + JSON.stringify(fontSize));
    for (const row of actions.trim().split('\n').slice(1)) {
      const [connected, pairing, pending, , expected] = row.split(',');
      assert.equal(await read(`allowsAddingDevice(${connected},${pairing},${pending})`), expected === 'true', row);
    }
    await checkWebTransfer();
    await command('Page.reload');
    await waitFor('document.readyState === "complete" && !!document.querySelector("#phone-body .photo-hero")');
    await read('document.body.style.fontSize = ' + JSON.stringify(fontSize));
    await checkDraftAndFocus();
    await checkMultipleTargets();
    // The next viewport starts with an empty demo library in this temporary profile.
    await read('localStorage.clear()');
    console.log('Checked', width, height, theme, fontSize || 'default font');
  }
});
console.log('Prototype passed web transfer, focus, consent, selection, retry and multi-device checks.');
