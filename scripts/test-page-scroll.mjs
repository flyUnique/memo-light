// Exercise scroll boundaries in a clean Chrome profile without a live transfer.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { setTimeout as delay } from 'node:timers/promises';
import { withChrome } from './chrome-test.mjs';

await withChrome(async ({command, read, waitFor}) => {
  const wheel = (x, y, deltaY) => command('Input.dispatchMouseEvent', {
    type: 'mouseWheel', x, y, deltaX: 0, deltaY
  });
  for (const path of ['../Sources/BackupLAN/Web/index.html', '../Prototype/index.html']) {
    await command('Emulation.setDeviceMetricsOverride', {width: 390, height: 720, deviceScaleFactor: 1, mobile: true});
    await command('Page.navigate', {url: new URL(path, import.meta.url).href});
    await waitFor('document.readyState === "complete" && !!document.querySelector("dialog")');
    // Leave room behind the modal in both directions, independent of the current task.
    await read('document.body.style.minHeight = "300vh"; window.scrollTo(0, 420)');
    await waitFor('scrollY === 420');
    if (path.includes('/Web/')) {
      // A short list should let the page scroll. A long list scrolls first, then hands off.
      const point = await read(`(() => {
        const list = document.querySelector('#downloads');
        list.parentElement.hidden = false;
        list.innerHTML = '<li>lake.jpg</li>';
        list.scrollIntoView({block: 'center'});
        const box = list.getBoundingClientRect();
        return [box.x + 12, box.y + 12, scrollY];
      })()`);
      await wheel(point[0], point[1], 150);
      await waitFor('scrollY > ' + point[2]);
      const [x, y, before] = await read(`(() => {
        const list = document.querySelector('#downloads');
        list.innerHTML = '<li>lake.jpg</li>'.repeat(30);
        list.scrollIntoView({block: 'center'});
        const box = list.getBoundingClientRect();
        return [box.x + 12, box.y + 12, scrollY];
      })()`);
      await wheel(x, y, 150);
      await waitFor('document.querySelector("#downloads").scrollTop > 0');
      assert.equal(await read('scrollY'), before);
      // End Chrome's wheel gesture before starting a new one at the list boundary.
      await delay(300);
      await wheel(x, y, 2000);
      await waitFor('document.querySelector("#downloads").scrollHeight - document.querySelector("#downloads").clientHeight <= document.querySelector("#downloads").scrollTop + 1');
      await delay(300);
      await wheel(x, y, 150);
      await waitFor('scrollY > ' + before);
    }
    const origin = await read('document.querySelector("dialog").showModal(); scrollY');
    await wheel(195, 360, 160);
    await delay(200);
    assert.equal(await read('scrollY'), origin, 'Scrolling in the dialog moved the underlying page');
    await read('document.querySelector("dialog").close()');
    await wheel(195, 360, 160);
    await waitFor('scrollY > ' + origin);
    assert.equal(await read('getComputedStyle(document.scrollingElement).overscrollBehaviorY'), 'contain',
      'Keep local edge feedback without pulling to reload the session');
    console.log('Passed scroll boundaries:', path);
  }

  // Render the Mini Program's page style and compare it with the native window exposed at each edge.
  const resource = name => readFile(new URL('../wechat/miniprogram/' + name, import.meta.url), 'utf8');
  const config = JSON.parse(await resource('app.json'));
  const themes = JSON.parse(await resource(config.themeLocation));
  const css = await resource('pages/backup/index.wxss');
  await command('Page.navigate', {url: 'about:blank'});
  await waitFor('location.href === "about:blank"');
  await read(`document.head.innerHTML = '<style></style>';
    document.querySelector('style').textContent = ${JSON.stringify(css)};
    document.body.innerHTML = '<page></page>'`);
  for (const mode of ['light', 'dark']) {
    await command('Emulation.setEmulatedMedia', {features: [{name: 'prefers-color-scheme', value: mode}]});
    const page = await read('getComputedStyle(document.querySelector("page")).backgroundColor');
    for (const edge of ['backgroundColor', 'backgroundColorTop', 'backgroundColorBottom']) {
      const color = config.window[edge] ?? config.window.backgroundColor;
      const value = color.startsWith('@') ? themes[mode][color.slice(1)] : color;
      assert.ok(value);
      const backdrop = await read(`document.body.style.backgroundColor = ${JSON.stringify(value)};
        getComputedStyle(document.body).backgroundColor`);
      assert.equal(backdrop, page, mode + ' ' + edge);
    }
  }
});
