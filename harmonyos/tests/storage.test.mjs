import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import { test } from 'node:test'
import { identifyPhoto } from '../entry/src/main/ets/storage/PhotoFormat.ts'

function inspect(bytes) {
  return identifyPhoto({
    size: bytes.byteLength,
    async readAt(offset, length) {
      assert.ok(length <= 64 * 1024)
      return bytes.subarray(offset, offset + length)
    },
  })
}

test('checks a JPEG main image and rejects the missing end marker', async () => {
  const jpeg = await readFile(new URL('../../Prototype/assets/magnolia.jpg', import.meta.url))
  assert.equal(await inspect(jpeg), 'jpg')
  assert.equal(await inspect(jpeg.subarray(0, jpeg.lastIndexOf(Buffer.from([0xff, 0xd9])))), undefined)
})

test('checks PNG dimensions and data and requires the full IEND chunk', async () => {
  const png = Buffer.from('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+fmRkAAAAASUVORK5CYII=', 'base64')
  assert.equal(await inspect(png), 'png')
  assert.equal(await inspect(png.subarray(0, -1)), undefined)
})

test('recognizes HEIC brands and rejects truncated top-level boxes', async () => {
  const heic = Buffer.from('000000146674797068656963000000006d6966310000000c6d65746100000000', 'hex')
  assert.equal(await inspect(heic), 'heic')
  assert.equal(await inspect(heic.subarray(0, -1)), undefined)
  heic.write('avif', 8)
  assert.equal(await inspect(heic), undefined)
})

test('publishes one verified copy under competing commits and preserves a damaged prior file', async () => {
  const [{ createHash }, { constants, readFileSync }, fs, { registerHooks, stripTypeScriptTypes }, path] =
    await Promise.all([import('node:crypto'), import('node:fs'), import('node:fs/promises'),
      import('node:module'), import('node:path')])
  const fixtureKey = Symbol.for('memolight.test.storage')
  const files = new Map()
  const locks = new Map()
  const scans = new Map()
  const diagnostics = []
  const errors = new Map([['ENOENT', 13900002], ['EEXIST', 13900015]])

  async function native(action) {
    try {
      return await action()
    } catch (error) {
      if (errors.has(error.code)) {
        error.code = errors.get(error.code)
      }
      throw error
    }
  }

  const facade = {
    log: (...fields) => diagnostics.push(fields),
    OpenMode: {
      READ_ONLY: constants.O_RDONLY, READ_WRITE: constants.O_RDWR, WRITE_ONLY: constants.O_WRONLY,
      DIR: constants.O_DIRECTORY, NOFOLLOW: constants.O_NOFOLLOW, NONBLOCK: constants.O_NONBLOCK,
      CREATE: constants.O_CREAT,
    },
    WhenceType: { SEEK_SET: 0 },
    async open(name, flags) {
      const handle = await native(() => fs.open(name, flags))
      const file = { handle, fd: handle.fd, position: 0 }
      file.lock = async () => {
        const waitFor = locks.get(name)
        let unlock
        const locked = new Promise(resolve => { unlock = resolve })
        locks.set(name, locked)
        file.unlock = () => {
          if (locks.get(name) === locked) locks.delete(name)
          unlock()
        }
        await waitFor
      }
      files.set(file.fd, file)
      return file
    },
    async close(file) {
      files.delete(file.fd)
      file.unlock?.()
      await file.handle.close()
    },
    lseek(fd, offset) { files.get(fd).position = offset },
    async read(fd, bytes) {
      const file = files.get(fd)
      const { bytesRead } = await file.handle.read(Buffer.from(bytes), 0, bytes.byteLength, file.position)
      file.position += bytesRead
      return bytesRead
    },
    async write(fd, bytes) {
      const file = files.get(fd)
      const { bytesWritten } = await file.handle.write(Buffer.from(bytes), 0, bytes.byteLength, file.position)
      file.position += bytesWritten
      return bytesWritten
    },
    fsync: fd => files.get(fd).handle.sync(),
    stat: fd => files.get(fd).handle.stat(),
    lstat: name => native(async () => {
      const result = await fs.lstat(name)
      return Object.assign(result, { mtime: result.mtimeMs / 1000 })
    }),
    mkdir: name => native(() => fs.mkdir(name)),
    rmdir: name => fs.rmdir(name),
    unlink: name => fs.unlink(name),
    listFile: name => {
      scans.set(name, (scans.get(name) ?? 0) + 1)
      return fs.readdir(name)
    },
    mkdtemp: template => fs.mkdtemp(template.slice(0, -6)),
    rename: (...args) => fs.rename(...args),
    readText: (name, options) => fs.readFile(name).then(bytes => bytes.subarray(0, options.length).toString('utf8')),
  }
  globalThis[fixtureKey] = facade
  const nativeModules = new Map([
    ['@kit.PerformanceAnalysisKit', `export const hilog = { warn: globalThis[Symbol.for('memolight.test.storage')].log };`],
    ['@kit.ArkTS', 'export const util = { TextEncoder: class { encodeInto(text) { return new TextEncoder().encode(text); } } };'],
    ['@kit.CoreFileKit', `export const fileIo = globalThis[Symbol.for('memolight.test.storage')];
      export const fileUri = { getUriFromPath: path => path, FileUri: class { constructor(path) {
        this.name = path.split('/').pop();
      } } }; export const picker = {};`],
    ['@kit.CryptoArchitectureKit', `import { createHash } from 'node:crypto';
      export const cryptoFramework = { createMd(algorithm) { const hash = createHash(algorithm);
        return { async update(blob) { hash.update(blob.data); }, async digest() { return { data: hash.digest() }; } };
      } };`],
    ['@kit.ImageKit', 'export const image = { createImageSource: () => ({ async getImageInfo() { return { size: { width: 1, height: 1 } }; }, async release() {} }) };'],
    ['@kit.MediaLibraryKit', 'export const photoAccessHelper = {};'],
  ])
  const hooks = registerHooks({
    resolve(specifier, context, next) {
      const source = nativeModules.get(specifier)
      if (source) return { url: `data:text/javascript,${encodeURIComponent(source)}`, shortCircuit: true }
      if (['../protocol/Session', './Wire', './PhotoFormat'].includes(specifier)) {
        return next(specifier + '.ts', context)
      }
      return next(specifier, context)
    },
    load(url, context, next) {
      if (!url.endsWith('/PhotoStorage.ets')) return next(url, context)
      return { source: stripTypeScriptTypes(readFileSync(new URL(url), 'utf8')), format: 'module', shortCircuit: true }
    },
  })

  const scratch = path.resolve('.build/harmonyos-storage-tests')
  await fs.mkdir(scratch, { recursive: true })
  const work = await fs.mkdtemp(path.join(scratch, 'repository-'))
  try {
    const { HarmonyPhotoLibrary } = await import('../entry/src/main/ets/storage/PhotoStorage.ets')
    const first = new HarmonyPhotoLibrary(work, work)
    const second = new HarmonyPhotoLibrary(work, work)
    const root = path.join(work, 'Memolight')
    await fs.mkdir(root)
    const old = Date.now() / 1000 - 2 * 86400
    const staleStage = async (parent, name, child = 'payload') => {
      const stage = path.join(parent, name)
      await fs.mkdir(stage)
      await fs.writeFile(path.join(stage, child), 'orphan')
      await fs.utimes(path.join(stage, child), old, old)
      await fs.utimes(stage, old, old)
      return stage
    }
    const pending = await staleStage(root, '.pending-Oldone')
    const original = await staleStage(work, '.original-Oldone')
    const foreign = await staleStage(root, '.pending-Other1', 'keep')
    const recent = await staleStage(root, '.pending-Other2')
    await fs.utimes(path.join(recent, 'payload'), new Date(), new Date())
    const source = new URL('../../Prototype/assets/magnolia.jpg', import.meta.url)
    const bytes = await readFile(source)
    // A cache can be reclaimed between selection and the user's confirmation.
    const tempDir = path.join(work, 'temporary')
    await fs.mkdir(tempDir)
    // Cloud image injection kept extra bytes beyond a complete PNG. Never
    // trim the source or pass that extra data to a peer.
    const pngSource = path.join(work, 'selected.png')
    const png = await readFile(new URL('../../docs/guide-images/iphone-backup-result.png', import.meta.url))
    const padded = Buffer.concat([png, Buffer.alloc(1306102, 0x5b)])
    await fs.writeFile(pngSource, padded)
    await assert.rejects(first.prepare(pngSource), { code: 'unsupportedFormat' })
    assert.deepEqual(await fs.readFile(pngSource), padded)
    assert.deepEqual((await fs.readdir(work)).filter(name => name.startsWith('.original-')), [])
    await fs.writeFile(pngSource, png)
    const exact = await first.prepare(pngSource)
    assert.equal(exact.descriptor.digest, createHash('sha256').update(png).digest('hex'))
    await exact.dispose()
    const missingCache = path.join(work, 'reclaimed')
    const recovering = new HarmonyPhotoLibrary(work, missingCache, tempDir)
    const staged = await recovering.prepare(source.pathname)
    assert.equal(staged.descriptor.digest, createHash('sha256').update(bytes).digest('hex'))
    await staged.dispose()
    assert.deepEqual(await fs.readdir(tempDir), [])
    const unavailable = new HarmonyPhotoLibrary(work, missingCache)
    await assert.rejects(unavailable.prepare(source.pathname), { code: 'sourceStorage' })
    const originalWrite = facade.write
    try {
      // On a Mate 90 Pro the 43,295-byte tail of a 239,903-byte PNG was
      // submitted as a full 64 KiB buffer. Exercise the native write contract.
      const tailSource = path.join(work, 'partial.png')
      const payload = Buffer.alloc(239903, 0x4a)
      payload[payload.length - 1] = 0x7b
      await fs.writeFile(tailSource, payload)
      const requests = []
      facade.write = async (fd, block, options) => {
        requests.push([block.byteLength, options?.length])
        // Force a short write and a retry from a nonzero offset on the last block.
        return originalWrite(fd, block.byteLength === 43295 ? block.slice(0, 7) : block)
      }
      const partial = await recovering.prepare(tailSource)
      try {
        assert.deepEqual(requests, [65536, 65536, 65536, 43295, 43288].map(n => [n, n]))
        const reader = await partial.open()
        try {
          const chunks = []
          for (let part = await reader.read(65536); part; part = await reader.read(65536)) chunks.push(part)
          assert.deepEqual(Buffer.concat(chunks), payload)
        } finally {
          await reader.close()
        }
      } finally {
        await partial.dispose()
      }
      facade.write = async () => { throw Object.assign(new Error(source.pathname), { code: 13900025 }) }
      await assert.rejects(recovering.prepare(source.pathname), { code: 'sourceStorage' })
      assert.deepEqual(diagnostics.at(-1)?.slice(-2), ['write', 13900025])
      assert.ok(!JSON.stringify(diagnostics).includes(source.pathname))
      facade.write = async () => 0
      await assert.rejects(recovering.prepare(source.pathname), { code: 'sourceStorage' })
      assert.deepEqual(await fs.readdir(tempDir), [])
      // The native write owns the submitted copy until completion.
      facade.write = async (fd, block) => {
        const count = await originalWrite(fd, block)
        structuredClone(block, { transfer: [block] })
        return count
      }
      const detached = await recovering.prepare(source.pathname)
      assert.equal(detached.descriptor.digest, createHash('sha256').update(bytes).digest('hex'))
      await detached.dispose()
      assert.deepEqual(await fs.readdir(tempDir), [])
    } finally {
      facade.write = originalWrite
      recovering.close()
      unavailable.close()
    }
    const prepared = await first.prepare(source.pathname)
    const { descriptor } = prepared
    assert.equal(descriptor.digest, createHash('sha256').update(bytes).digest('hex'))
    assert.equal(await first.contains(descriptor), false)
    await assert.rejects(() => fs.stat(original), { code: 'ENOENT' })
    await assert.rejects(() => fs.stat(pending), { code: 'ENOENT' })
    assert.equal(await fs.readFile(path.join(recent, 'payload'), 'utf8'), 'orphan')
    assert.equal(await fs.readFile(path.join(foreign, 'keep'), 'utf8'), 'orphan')
    await fs.rm(recent, { recursive: true })
    await fs.rm(foreign, { recursive: true })
    const activeOriginal = path.join(work, (await fs.readdir(work)).find(name => name.startsWith('.original-')))
    await fs.utimes(path.join(activeOriginal, 'payload'), old, old)
    await fs.utimes(activeOriginal, old, old)
    const otherOriginal = await second.prepare(source.pathname)
    assert.ok((await fs.stat(path.join(activeOriginal, 'payload'))).isFile())
    await otherOriginal.dispose()

    const firstWriter = await first.begin(descriptor)
    const activePending = path.join(root, (await fs.readdir(root)).find(name => name.startsWith('.pending-')))
    await fs.utimes(path.join(activePending, 'payload'), old, old)
    await fs.utimes(activePending, old, old)
    const writers = [firstWriter, await second.begin(descriptor)]
    assert.ok((await fs.stat(path.join(activePending, 'payload'))).isFile())
    for (const writer of writers) {
      const reader = await prepared.open()
      for (let block = await reader.read(64 * 1024); block !== null; block = await reader.read(64 * 1024)) {
        assert.ok(block.length <= 64 * 1024)
        await writer.write(block)
      }
      await reader.close()
    }
    await prepared.dispose()
    assert.deepEqual((await Promise.all(writers.map(writer => writer.commit()))).sort(), [false, true])
    assert.equal(await second.contains({ ...descriptor, displayName: '改名.jpg' }), true)
    const scansBefore = scans.get(root)
    const [inventory, sameInventory] = await Promise.all([first.list(), first.list()])
    assert.equal(inventory, sameInventory)
    assert.equal(await first.list(), inventory)
    assert.equal(scans.get(root), scansBefore + 1)
    const [copy] = inventory
    assert.equal(copy.displayName, 'magnolia.jpg')
    assert.deepEqual(await fs.readFile(copy.uri), bytes)
    const unreadable = path.join(root, '0'.repeat(64))
    await fs.mkdir(unreadable)
    assert.equal((await first.list(true)).length, 1)
    assert.equal(first.unreadableCount, 1)
    await fs.writeFile(copy.uri, bytes.subarray(0, 10))
    assert.equal((await first.list(true)).length, 0)
    assert.equal(first.unreadableCount, 2)
    await fs.rmdir(unreadable)
    await fs.writeFile(copy.uri, bytes)
    assert.equal((await first.list(true)).length, 1)
    assert.equal(first.unreadableCount, 0)
    const damaged = Buffer.from(bytes)
    damaged[10] ^= 1
    await fs.writeFile(copy.uri, damaged)
    await assert.rejects(() => second.contains(descriptor), { code: 'corruptBackup' })
    const replacement = await second.begin(descriptor)
    for (let offset = 0; offset < bytes.length; offset += 64 * 1024) {
      await replacement.write(bytes.subarray(offset, offset + 64 * 1024))
    }
    await assert.rejects(() => replacement.commit(), { code: 'corruptBackup' })
    assert.deepEqual(await fs.readFile(copy.uri), damaged)
    await fs.writeFile(copy.uri, bytes)
    // Inject two real commits inside a metadata read, including one from another workspace.
    const store = async (library, name) => {
      const photo = await readFile(new URL('../../Prototype/assets/' + name, import.meta.url))
      const writer = await library.begin({
        displayName: name, byteCount: photo.length, digest: createHash('sha256').update(photo).digest('hex'),
      })
      for (let offset = 0; offset < photo.length; offset += 64 * 1024) {
        await writer.write(photo.subarray(offset, offset + 64 * 1024))
      }
      assert.ok(await writer.commit())
    }
    await fs.mkdir(unreadable)
    let injected = false
    const readText = facade.readText
    facade.readText = async (file, options) => {
      if (file.endsWith('/metadata.json') && !injected) {
        injected = true
        await store(first, 'lake.jpg')
        await store(second, 'coast.jpg')
      }
      return readText(file, options)
    }
    const beforeRefresh = scans.get(root)
    const [updates, concurrent] = await Promise.all([first.list(true), first.list(true)])
    assert.deepEqual(updates.map(item => item.displayName), ['coast.jpg', 'lake.jpg', 'magnolia.jpg'])
    assert.equal(concurrent, updates)
    assert.equal(first.unreadableCount, 1)
    assert.equal(scans.get(root), beforeRefresh + 1)
    assert.deepEqual(inventory.map(item => item.displayName), ['magnolia.jpg'])
    await store(second, 'hills.jpg')
    const downstream = await first.list()
    assert.deepEqual(downstream.map(item => item.displayName), ['coast.jpg', 'hills.jpg', 'lake.jpg', 'magnolia.jpg'])
    assert.equal(scans.get(root), beforeRefresh + 1)
    assert.equal(updates.length, 3)
    const listFile = facade.listFile
    facade.listFile = () => Promise.reject(new Error('temporary storage failure'))
    await assert.rejects(first.list(true), /temporary storage failure/)
    assert.equal(await first.list(), downstream)
    assert.equal(first.unreadableCount, 1)
    facade.listFile = listFile
    await fs.rmdir(unreadable)
    assert.equal((await first.list(true)).length, 4)
    assert.equal(first.unreadableCount, 0)
    assert.equal((await fs.readdir(path.join(work, 'Memolight'))).some(name => name.startsWith('.pending-')), false)
    assert.equal((await fs.readdir(work)).some(name => name.startsWith('.original-')), false)
    assert.equal(files.size, 0)
  } finally {
    hooks.deregister()
    delete globalThis[fixtureKey]
    await fs.rm(work, { recursive: true, force: true })
  }
})
