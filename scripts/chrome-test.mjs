// Run with Node 22+ and Chrome. CHROME_BIN may point to a Chromium executable.
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';

export async function withChrome(test, flags = []) {
  const executable = process.env.CHROME_BIN ?? (process.platform === 'darwin'
    ? '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome' : 'google-chrome');
  const profile = await mkdtemp(join(tmpdir(), 'memolight-browser-'));
  const browser = spawn(executable, [
    '--headless=new', '--no-first-run', '--no-default-browser-check', '--remote-debugging-pipe',
    '--user-data-dir=' + profile, ...flags, 'about:blank',
  ], { stdio: ['ignore', 'ignore', 'inherit', 'pipe', 'pipe'] });
  const closed = new Promise(resolve => browser.once('close', resolve));
  const commands = new Map();
  const exceptions = [];
  let sequence = 0;
  let sessionId;
  let buffer = '';

  function command(method, params = {}) {
    return new Promise((resolve, reject) => {
      const id = ++sequence;
      const timeout = setTimeout(() => {
        commands.delete(id);
        reject(new Error('Timed out waiting for ' + method));
      }, 10000);
      commands.set(id, message => {
        clearTimeout(timeout);
        if (message.error) reject(new Error(message.error.message));
        else resolve(message.result);
      });
      browser.stdio[3].write(JSON.stringify({ id, method, params, sessionId }) + '\0');
    });
  }

  browser.stdio[4].setEncoding('utf8').on('data', chunk => {
    const messages = (buffer + chunk).split('\0');
    buffer = messages.pop();
    for (const json of messages) {
      const message = JSON.parse(json);
      if (message.method === 'Runtime.exceptionThrown') exceptions.push(message.params.exceptionDetails);
      commands.get(message.id)?.(message);
      commands.delete(message.id);
    }
  });
  browser.on('close', () => {
    for (const finish of commands.values()) finish({ error: { message: 'Chrome exited during a test' } });
  });

  async function read(expression) {
    const { result, exceptionDetails } = await command('Runtime.evaluate', { expression, returnByValue: true });
    assert.ok(!exceptionDetails, exceptionDetails?.exception?.description);
    return result.value;
  }

  async function waitFor(expression) {
    for (let count = 0; count < 120; count++) {
      if (await read(expression)) return;
      await delay(50);
    }
    assert.fail('Did not reach ' + expression);
  }

  try {
    await once(browser, 'spawn');
    console.error('Isolated browser PID', browser.pid);
    const { targetInfos } = await command('Target.getTargets');
    const { targetId } = targetInfos.find(target => target.type === 'page');
    sessionId = (await command('Target.attachToTarget', { targetId, flatten: true })).sessionId;
    await command('Runtime.enable');
    await test({ command, read, waitFor, profile });
    assert.deepEqual(exceptions, []);
    assert.equal(browser.exitCode, null);
    assert.equal(browser.signalCode, null);
    await command('Browser.close');
    await closed;
    assert.equal(browser.exitCode, 0);
    assert.equal(browser.signalCode, null);
  } finally {
    if (browser.pid && browser.exitCode === null && !browser.signalCode) browser.kill();
    await closed;
    await rm(profile, { recursive: true, force: true, maxRetries: 3 });
  }
}
