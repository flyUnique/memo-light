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

  async function fits(stage) {
    const overflow = await read(`[...document.querySelectorAll("button, input")].filter(el =>
      !el.closest('[hidden],[inert]') && el.getClientRects().length &&
      (el.scrollWidth > el.clientWidth + 1 || el.getBoundingClientRect().right > innerWidth + 1))
      .map(el => el.dataset.action || el.dataset.setting || el.innerText)`);
    assert.deepEqual(overflow, [], stage);
    assert.ok(await read('document.documentElement.scrollWidth <= innerWidth'), stage);
  }

  async function checkPairingAndSettings() {
    await click('device', 'phone');
    assert.match(await text('#phone-body .photo-hero'), /加入对方[\s\S]+扫描配对码[\s\S]+使用配对码连接[\s\S]+查找附近设备/);
    assert.match(await text('#phone-body .join-panel'), /邀请对方[\s\S]+创建配对邀请/);
    assert.ok(!await read('document.querySelector("#phone-body details").open'));
    await fits('Mobile join');
    await click('phone-create');
    await click('phone-route', 'bluetooth');
    await click('phone-host');
    assert.match(await text('#phone-body'), /请在另一台设备点「查找附近设备」，选择设备 [A-F0-9]{6}/);
    await fits('Waiting for nearby device');
    await click('cancel-code');
    await click('tab', 'phone-settings');
    async function input(name, value) {
      await read(`(() => {
        const el = document.querySelector('#phone-body [data-setting="${name}"]');
        el.value = '${value}';
        el.dispatchEvent(new Event('input', { bubbles: true }));
      })()`);
    }
    await input('tailscaleHost', 'invalid');
    await input('relayHost', 'relay.example.org');
    for (const port of ['0', '65536']) {
      await input('port', port);
      assert.match(await text('#phone-port-error'), /1 至 65535/);
    }
    await input('port', '65535');
    await input('accessKey', '01'.repeat(32));
    await click('save-settings', 'relay');
    assert.match(await text('#phone-tailscaleHost-error'), /Tailscale/);
    await input('relayHost', 'new.example.org');
    assert.match(await text('#phone-accessKey-error'), /重新输入/);
    await input('port', '0');
    assert.match(await text('#phone-port-error'), /1 至 65535/);
    await fits('Field errors');
    await click('discard-settings', 'relay');
    await click('discard-settings', 'tailscale');
    await click('tab', 'phone-work');
    await click('device', 'mac');
    assert.match(await text('#mac-content .photo-hero'), /邀请对方/);
    assert.match(await text('#mac-content .join-panel'), /加入对方/);
    const size = await read('document.querySelector(".pair-slot").offsetHeight');
    await click('make-code', 'nearby');
    assert.equal(await read('document.querySelector(".pair-slot").offsetHeight'), size);
    const id = await read('state.primaryId');
    await click('device', 'phone');
    await click('discover-nearby', '');
    assert.ok((await text('dialog[open]')).includes(id));
    await click('select-nearby');
    await click('disconnect');
    await click('scenario');
    assert.match(await text('#mac-content .photo-hero'), /加入对方/);
    await click('device', 'phone');
    await click('phone-create');
    await click('phone-route', 'lan');
    await click('phone-host', '');
    await click('device', 'mac');
    await click('scan');
    assert.match(await text('#mac-content'), /确认配对/);
    await click('disconnect');
    await click('scenario');
  }

  async function inspectRequest() {
    const body = await read('state.device === "mac" ? "#mac-content" : "#phone-body"');
    const deadline = await read('currentRequest().reviewDeadline');
    assert.match(await text(body + ' .device-list'), /待确认接收/);
    assert.match(await text(body + ' .device-list'), /管理连接/);
    await click('manage-connection');
    assert.match(await text(body + ' .device-list'), /取消等待并断开/);
    await click('manage-connection');
    assert.doesNotMatch(await text(body), /确认接收 [0-9]|拒绝本批/);
    await click('view-request');
    assert.match(await text(body), /拒绝本批/);
    assert.equal(await read('currentRequest().reviewDeadline'), deadline);
    await fits('Request review');
  }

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
    await read('expireNearby()');
    await click('mac-join', 'code');
    await read('document.querySelector("#demo-join-code").value = ' + JSON.stringify(originalCode));
    await click('mac-connect', 'code');
    assert.match(await text('#demo-join-feedback'), /配对码已过期.*新的配对码/);
    assert.equal(await read('document.activeElement.id'), 'demo-join-code');
    await click('cancel-join');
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
    assert.match(await text('#mac-content [data-targets]'), /请先勾选接收设备/);
    assert.doesNotMatch(await text('#mac-content'), /128 MiB/);
    await click('group-recipient', 'phone');
    await select('lake');
    await click('review');
    await click('device', 'phone');
    await inspectRequest();
    await read('window.oldDecision = document.querySelector("#phone-body [data-request-id]").cloneNode(true), true');
    await click('accept', 'phone');
    await click('full-cache', 'mac-phone');
    assert.equal(await read('webDownloads.phone.size'), 0);
    assert.match(await text('#phone-body .batch-card'), /网页暂存空间不足/);
    assert.doesNotMatch(await text('#phone-body .batch-card'), /网页已校验|已备份|备份完成/);
    await click('device', 'mac');
    assert.match(await text('#mac-content .batch-card'), /重试这一批/);
    await click('replay');
    await click('device', 'phone');
    await inspectRequest();
    await read('document.body.append(oldDecision), oldDecision.querySelector("button").click(), oldDecision.remove()');
    assert.equal(await read('state.job.phase'), 'review');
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
    await inspectRequest();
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
    assert.match(await text('#mac-content [data-targets]'), /发给 2 台设备 · [A-F0-9]{6}、[A-F0-9]{6}/);
    await fits('Selected targets');
    await read('window.extraId = state.extraPeer.displayId, state.extraPeer.displayId = state.primaryId, render()');
    assert.match(await text('#mac-content [data-targets]'), /（设备 1）.*（设备 2）/);
    await click('group-recipient', 'phone');
    assert.match(await text('#mac-content [data-targets]'), /（设备 2）/);
    await read('state.extraPeer.displayId = window.extraId, render()');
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
    await inspectRequest();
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
    await inspectRequest();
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
    assert.equal(await read('getComputedStyle(document.querySelector("#mac-content .library-view img")).objectFit'), 'contain');
    await click('preview', 'coast');
    assert.match(await text('dialog[open]'), /IMG_2041/);
    await read('document.querySelector("dialog[open] .close-modal").click()');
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
    await inspectRequest();
    await click('group-decline', 'phone-mac');
    await select('lake', 'hills');
    await click('group-recipient', 'extra');
    await click('group-recipient', 'phone');
    await click('group-send');
    assert.match(await text('#mac-content [data-recipient=extra]'), /湖面倒影/);
    assert.match(await text('#mac-content [data-recipient=phone]'), /暮色山脊/);
    await click('device', 'extra');
    await inspectRequest();
    await click('group-accept', 'mac-extra');
    assert.equal(await read('document.activeElement.tagName'), 'SPAN');
    await click('fail-photo', 'mac-extra');
    assert.match(await text('#phone-body'), /本批照片备份失败/);
    await click('device', 'mac');
    await click('group-retry', 'mac-extra');
    await click('confirm-resend');
    assert.match(await text('#mac-content [data-recipient=extra]'), /湖面倒影/);
    assert.match(await text('#mac-content [data-recipient=phone]'), /等待接收端确认/);
    await click('device', 'extra');
    await click('tab', 'extra-settings');
    assert.match(await text('#phone-body .pending-request'), /剩余/);
    assert.equal(await read('state.tabs.extra'), 'settings');
    await click('view-request');
    assert.equal(await read('state.tabs.extra'), 'work');
    await read('currentRequest().reviewDeadline = performance.now() - 1, document.querySelector("#phone-body [data-action=group-accept]").click()');
    assert.equal(await read('state.groupJobs.get("mac-extra").phase'), 'interrupted');
    assert.equal(await read('state.groupJobs.get("mac-phone").phase'), 'review');
    assert.ok(await read('paired()'));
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
    await checkPairingAndSettings();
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
