import type { common } from '@kit.AbilityKit'
import { util } from '@kit.ArkTS'
import type { BusinessError } from '@kit.BasicServicesKit'
import { fileIo, fileUri, picker } from '@kit.CoreFileKit'
import { cryptoFramework } from '@kit.CryptoArchitectureKit'
import { image } from '@kit.ImageKit'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { photoAccessHelper } from '@kit.MediaLibraryKit'
import { isValidDescriptor, PhotoError } from '../protocol/Session'
import type { BackupLibrary, IncomingPhoto, PhotoDescriptor, PhotoReader, PreparedPhoto } from '../protocol/Session'
import { identifyPhoto, isPngSignature } from './PhotoFormat'
import type { PhotoBytes, PhotoExtension } from './PhotoFormat'

const BLOCK_SIZE = 64 * 1024
const METADATA_LIMIT = 16 * 1024
const NOT_FOUND = 13900002
const ALREADY_EXISTS = 13900015
const FORMAT_MARKER = '1\n'
const MAX_PHOTO_SELECTION = 500
const RECOVERY_AGE_SECONDS = 24 * 60 * 60
const DIGEST_PATTERN = /^[0-9a-f]{64}$/
const STAGE_FILES = new Set<string>(['payload', 'marker', 'metadata.json', 'photo.jpg', 'photo.png', 'photo.heic'])
const activeStages = new Set<string>()
const PRIVATE_READ = fileIo.OpenMode.READ_ONLY | fileIo.OpenMode.NOFOLLOW | fileIo.OpenMode.NONBLOCK
const PRIVATE_WRITE = fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.NOFOLLOW

interface StoredPhoto {
  photo: PhotoDescriptor
  fileExtension: PhotoExtension
}

export interface LibraryPhoto {
  id: string
  displayName: string
  byteCount: number
  uri: string
  fileExtension: PhotoExtension
}

export async function selectPhotos(context: common.UIAbilityContext, useFiles: boolean): Promise<string[]> {
  if (useFiles) {
    const options = new picker.DocumentSelectOptions()
    options.fileSuffixFilters = ['照片|.jpg,.jpeg,.png,.heic,.heif']
    options.maxSelectNumber = MAX_PHOTO_SELECTION
    return new picker.DocumentViewPicker(context).select(options)
  }
  const options = new photoAccessHelper.PhotoSelectOptions()
  options.MIMEType = photoAccessHelper.PhotoViewMIMETypes.IMAGE_TYPE
  options.maxSelectNumber = MAX_PHOTO_SELECTION
  const result = await new photoAccessHelper.PhotoViewPicker().select(options)
  return result.photoUris
}

function encode(text: string): Uint8Array {
  return new util.TextEncoder().encodeInto(text)
}

function hex(bytes: Uint8Array): string {
  const alphabet = '0123456789abcdef'
  let out = ''
  for (let i = 0; i < bytes.length; i++) {
    out += alphabet.charAt(bytes[i] >>> 4) + alphabet.charAt(bytes[i] & 15)
  }
  return out
}

function isPhotoExtension(value: string): boolean {
  return value === 'jpg' || value === 'png' || value === 'heic'
}

async function status(path: string): Promise<fileIo.Stat | undefined> {
  try {
    return await fileIo.lstat(path)
  } catch (error) {
    if ((error as BusinessError).code === NOT_FOUND) {
      return undefined
    }
    throw error as Error
  }
}

async function closeFile(file: fileIo.File | undefined): Promise<void> {
  if (file !== undefined) {
    await fileIo.close(file)
  }
}

async function createStage(template: string): Promise<string> {
  const stage = await fileIo.mkdtemp(template)
  activeStages.add(stage)
  return stage
}

async function removeStage(path: string): Promise<void> {
  try {
    for (const name of await fileIo.listFile(path)) {
      if (STAGE_FILES.has(name)) {
        await fileIo.unlink(path + '/' + name)
      }
    }
    await fileIo.rmdir(path)
  } catch {
    // A committed stage was renamed out of this path; other cleanup errors leave only private staging data.
  } finally {
    activeStages.delete(path)
  }
}

async function recoverStages(root: string, pattern: RegExp): Promise<void> {
  const cutoff = Date.now() / 1000 - RECOVERY_AGE_SECONDS
  for (const name of await fileIo.listFile(root)) {
    if (!pattern.test(name)) continue
    const path = root + '/' + name
    if (activeStages.has(path)) continue
    const directory = await status(path)
    if (directory === undefined || !directory.isDirectory() || directory.mtime >= cutoff) continue
    let idle = true
    for (const file of await fileIo.listFile(path)) {
      const info = await status(path + '/' + file)
      if (!STAGE_FILES.has(file) || info === undefined || !info.isFile() || info.mtime >= cutoff) {
        idle = false
        break
      }
    }
    if (idle && !activeStages.has(path)) await removeStage(path)
  }
}

async function readBlock(file: fileIo.File, length: number): Promise<Uint8Array | null> {
  const buffer = new ArrayBuffer(length)
  const count = await fileIo.read(file.fd, buffer)
  if (!Number.isInteger(count) || count < 0 || count > length) {
    throw new PhotoError('storage')
  }
  return count === 0 ? null : new Uint8Array(buffer, 0, count)
}

async function writeBlock(file: fileIo.File, bytes: Uint8Array): Promise<void> {
  // A copied typed array can still expose the full backing buffer on ArkTS.
  // Keep the caller's view intact for hashing, including after short writes.
  const buffer = bytes.buffer as ArrayBuffer
  const end = bytes.byteOffset + bytes.byteLength
  let offset = bytes.byteOffset
  while (offset < end) {
    const remaining = end - offset
    const count = await fileIo.write(file.fd, buffer.slice(offset, end), { length: remaining })
    if (!Number.isInteger(count) || count <= 0 || count > remaining) {
      throw new PhotoError('storage')
    }
    offset += count
  }
}

async function writeDurably(path: string, bytes: Uint8Array): Promise<void> {
  const file = await fileIo.open(path, PRIVATE_WRITE)
  try {
    await writeBlock(file, bytes)
    await fileIo.fsync(file.fd)
  } finally {
    await closeFile(file)
  }
}

async function syncDirectory(path: string): Promise<void> {
  const dir = await fileIo.open(path, fileIo.OpenMode.READ_ONLY | fileIo.OpenMode.DIR | fileIo.OpenMode.NOFOLLOW)
  try {
    await fileIo.fsync(dir.fd)
  } finally {
    await closeFile(dir)
  }
}

async function readMetadata(path: string, bound: number): Promise<string> {
  const info = await status(path)
  if (info === undefined || !info.isFile() || info.size < 1 || info.size > bound) {
    throw new PhotoError('corruptBackup')
  }
  return await fileIo.readText(path, { length: bound + 1 })
}

function displayNameOf(uri: string): string {
  try {
    const name = new fileUri.FileUri(uri).name
    if (name.length > 0 && encode(name).length <= 1024) {
      return name
    }
  } catch {
    // Name lookup does not affect the read permission or the photo contents.
  }
  return '照片'
}

class FilePhotoReader implements PhotoReader {
  private file: fileIo.File | undefined

  constructor(file: fileIo.File) {
    this.file = file
  }

  async read(maxBytes: number): Promise<Uint8Array | null> {
    const file = this.file
    if (file === undefined || !Number.isInteger(maxBytes) || maxBytes <= 0) {
      throw new PhotoError('sourceUnavailable')
    }
    try {
      return await readBlock(file, Math.min(maxBytes, BLOCK_SIZE))
    } catch {
      throw new PhotoError('sourceUnavailable')
    }
  }

  async close(): Promise<void> {
    const file = this.file
    this.file = undefined
    await closeFile(file)
  }
}

class StagedPhoto implements PreparedPhoto {
  readonly descriptor: PhotoDescriptor
  private stage: string
  private disposed: boolean = false

  constructor(descriptor: PhotoDescriptor, stage: string) {
    this.descriptor = descriptor
    this.stage = stage
  }

  async open(): Promise<PhotoReader> {
    if (this.disposed) {
      throw new PhotoError('sourceUnavailable')
    }
    try {
      return new FilePhotoReader(await fileIo.open(this.stage + '/payload', PRIVATE_READ))
    } catch {
      throw new PhotoError('sourceUnavailable')
    }
  }

  async dispose(): Promise<void> {
    this.disposed = true
    await removeStage(this.stage)
  }
}

class FilePhotoBytes implements PhotoBytes {
  readonly size: number
  private file: fileIo.File

  constructor(file: fileIo.File, size: number) {
    this.file = file
    this.size = size
  }

  async readAt(offset: number, length: number): Promise<Uint8Array> {
    fileIo.lseek(this.file.fd, offset, fileIo.WhenceType.SEEK_SET)
    const out = new Uint8Array(length)
    let copied = 0
    while (copied < length) {
      const bytes = await readBlock(this.file, length - copied)
      if (bytes === null) {
        break
      }
      out.set(bytes, copied)
      copied += bytes.length
    }
    return out.subarray(0, copied)
  }
}

async function verifiedFormat(file: fileIo.File, size: number): Promise<PhotoExtension> {
  const format = await identifyPhoto(new FilePhotoBytes(file, size))
  if (format === undefined) {
    throw new PhotoError('unsupportedFormat')
  }
  fileIo.lseek(file.fd, 0, fileIo.WhenceType.SEEK_SET)
  let source: image.ImageSource | undefined
  try {
    source = image.createImageSource(file.fd)
    const info = await source.getImageInfo()
    if (info.size.width <= 0 || info.size.height <= 0) {
      throw new PhotoError('unsupportedFormat')
    }
    return format
  } catch {
    throw new PhotoError('unsupportedFormat')
  } finally {
    if (source !== undefined) {
      await source.release()
    }
  }
}

async function validatePrior(path: string, descriptor: PhotoDescriptor, extension: PhotoExtension): Promise<void> {
  const file = await fileIo.open(path, PRIVATE_READ)
  try {
    const info = await fileIo.stat(file.fd)
    if (!info.isFile() || info.size !== descriptor.byteCount) {
      throw new PhotoError('corruptBackup')
    }
    const digest = cryptoFramework.createMd('SHA256')
    let count = 0
    while (true) {
      const bytes = await readBlock(file, BLOCK_SIZE)
      if (bytes === null) {
        break
      }
      count += bytes.length
      if (count > descriptor.byteCount) {
        throw new PhotoError('corruptBackup')
      }
      await digest.update({ data: bytes })
    }
    if (count !== descriptor.byteCount || hex((await digest.digest()).data) !== descriptor.digest
      || await verifiedFormat(file, count) !== extension) {
      throw new PhotoError('corruptBackup')
    }
  } finally {
    await closeFile(file)
  }
}

class StagedIncomingPhoto implements IncomingPhoto {
  private descriptor: PhotoDescriptor
  private stage: string
  private file: fileIo.File | undefined
  private publish: (stage: string, photo: StoredPhoto) => Promise<boolean>
  private digest: cryptoFramework.Md = cryptoFramework.createMd('SHA256')
  private count: number = 0

  constructor(descriptor: PhotoDescriptor, stage: string, file: fileIo.File,
    publish: (stage: string, photo: StoredPhoto) => Promise<boolean>) {
    this.descriptor = descriptor
    this.stage = stage
    this.file = file
    this.publish = publish
  }

  async write(bytes: Uint8Array): Promise<void> {
    const file = this.file
    if (file === undefined || bytes.length === 0 || bytes.length > BLOCK_SIZE
      || bytes.length > this.descriptor.byteCount - this.count) {
      throw new PhotoError('integrity')
    }
    try {
      await writeBlock(file, bytes)
      await this.digest.update({ data: bytes })
      this.count += bytes.length
    } catch {
      throw new PhotoError('storage')
    }
  }

  async commit(): Promise<boolean> {
    const file = this.file
    if (file === undefined) {
      throw new PhotoError('storage')
    }
    this.file = undefined
    try {
      try {
        await fileIo.fsync(file.fd)
      } finally {
        await closeFile(file)
      }
      if (this.count !== this.descriptor.byteCount || hex((await this.digest.digest()).data) !== this.descriptor.digest) {
        throw new PhotoError('integrity')
      }
      const payload = this.stage + '/payload'
      const readFile = await fileIo.open(payload, PRIVATE_READ)
      let extension: PhotoExtension
      try {
        extension = await verifiedFormat(readFile, this.count)
      } finally {
        await closeFile(readFile)
      }
      await fileIo.rename(payload, this.stage + '/photo.' + extension)
      const metadata: StoredPhoto = { photo: this.descriptor, fileExtension: extension }
      await writeDurably(this.stage + '/metadata.json', encode(JSON.stringify(metadata)))
      await syncDirectory(this.stage)
      return await this.publish(this.stage, metadata)
    } catch (error) {
      if (error instanceof PhotoError) {
        throw error
      }
      throw new PhotoError('storage')
    } finally {
      await removeStage(this.stage)
    }
  }

  async abort(): Promise<void> {
    const file = this.file
    if (file === undefined) {
      return
    }
    this.file = undefined
    try {
      await closeFile(file)
    } finally {
      await removeStage(this.stage)
    }
  }
}

// Windows sharing one sandbox library share a read and the commits made during that read.
// A single scan always completes, even when writes continue throughout the scan.
class LibraryInventory {
  users: number = 0
  reading?: Promise<void>
  records?: LibraryPhoto[]
  unreadable = new Set<string>()
  additions = new Map<string, LibraryPhoto>()
  invalidated: boolean = false

  merge(): void {
    if (this.records === undefined || this.additions.size === 0) return
    const records = this.records.filter((photo: LibraryPhoto) => !this.additions.has(photo.id))
    for (const photo of this.additions.values()) {
      this.unreadable.delete(photo.id)
      records.push(photo)
    }
    this.additions.clear()
    this.records = records.sort(byName)
  }
}

function byName(a: LibraryPhoto, b: LibraryPhoto): number {
  return a.displayName.localeCompare(b.displayName)
}

const openInventories = new Map<string, LibraryInventory>()

export class HarmonyPhotoLibrary implements BackupLibrary {
  private root: string
  private readonly stagingDirs: string[]
  private readonly reportedStages = new Set<string>()
  private initialization: Promise<void> | undefined
  private originalRecovery: Promise<void> | undefined
  private inventory?: LibraryInventory
  private closed: boolean = false

  get unreadableCount(): number { return this.inventory?.unreadable.size ?? 0 }

  close(): void {
    this.closed = true
    if (this.inventory !== undefined) {
      this.inventory.users--
      if (this.inventory.users === 0) openInventories.delete(this.root)
      this.inventory = undefined
    }
  }

  constructor(filesDir: string, cacheDir: string, tempDir: string = cacheDir) {
    this.root = filesDir + '/Memolight'
    this.stagingDirs = cacheDir === tempDir ? [cacheDir] : [cacheDir, tempDir]
  }

  // One entry per failing step and library. Platform messages may contain photo URIs.
  private reportStageFailure(step: string, error: BusinessError): void {
    if (this.reportedStages.has(step)) return
    this.reportedStages.add(step)
    const code = Number.isInteger(error?.code) ? error.code : 0
    hilog.warn(0x0000, 'Memolight', 'snapshot %{public}s code=%{public}d', step, code)
  }

  private async createOriginalStage(): Promise<string> {
    for (const directory of this.stagingDirs) {
      if (!directory) continue
      try {
        return await createStage(directory + '/.original-XXXXXX')
      } catch (error) {
        this.reportStageFailure(directory === this.stagingDirs[0] ? 'cache' : 'temp', error as BusinessError)
      }
    }
    throw new PhotoError('sourceStorage')
  }

  private async recoverOriginals(): Promise<void> {
    for (const directory of this.stagingDirs) {
      if (directory) await recoverStages(directory, /^\.original-[A-Za-z0-9]{6}$/).catch(() => {})
    }
  }

  async prepare(uri: string, cancelled: () => boolean = () => false): Promise<PreparedPhoto> {
    if (this.originalRecovery === undefined) this.originalRecovery = this.recoverOriginals()
    await this.originalRecovery
    if (cancelled()) throw new PhotoError('sourceUnavailable')
    const stage = await this.createOriginalStage()
    let source: fileIo.File | undefined
    let target: fileIo.File | undefined
    let completed = false
    try {
      source = await fileIo.open(uri, fileIo.OpenMode.READ_ONLY)
      try {
        target = await fileIo.open(stage + '/payload', PRIVATE_WRITE)
      } catch (error) {
        this.reportStageFailure('open', error as BusinessError)
        throw new PhotoError('sourceStorage')
      }
      const digest = cryptoFramework.createMd('SHA256')
      let byteCount = 0
      const prefix = new Uint8Array(8)
      while (!cancelled()) {
        const bytes = await readBlock(source, BLOCK_SIZE)
        if (bytes === null) {
          break
        }
        if (byteCount < prefix.length) {
          prefix.set(bytes.subarray(0, prefix.length - byteCount), byteCount)
        }
        byteCount += bytes.length
        if (!Number.isSafeInteger(byteCount)) {
          throw new PhotoError('sourceUnavailable')
        }
        try {
          await writeBlock(target, bytes)
        } catch (error) {
          this.reportStageFailure('write', error as BusinessError)
          throw new PhotoError('sourceStorage')
        }
        await digest.update({ data: bytes })
      }
      if (cancelled() || byteCount <= 0) {
        throw new PhotoError('sourceUnavailable')
      }
      const descriptor: PhotoDescriptor = { digest: hex((await digest.digest()).data), byteCount: byteCount,
        displayName: displayNameOf(uri) }
      const output = target
      target = undefined
      await closeFile(output)
      const input = source
      source = undefined
      await closeFile(input)
      // Some gallery imports are decodable but contain unrelated bytes after
      // IEND. Reject before the first probe. Never truncate or re-encode them.
      if (isPngSignature(prefix)) {
        const snapshot = await fileIo.open(stage + '/payload', PRIVATE_READ)
        try {
          if (await identifyPhoto(new FilePhotoBytes(snapshot, byteCount)) !== 'png') {
            throw new PhotoError('unsupportedFormat')
          }
        } finally {
          await closeFile(snapshot)
        }
      }
      const prepared = new StagedPhoto(descriptor, stage)
      completed = true
      return prepared
    } catch (error) {
      if (error instanceof PhotoError && error.code !== 'storage') throw error
      this.reportStageFailure('original', error as BusinessError)
      throw new PhotoError('sourceUnavailable')
    } finally {
      try {
        await closeFile(source)
      } finally {
        try {
          await closeFile(target)
        } finally {
          if (!completed) {
            await removeStage(stage)
          }
        }
      }
    }
  }

  async contains(photo: PhotoDescriptor): Promise<boolean> {
    if (!isValidDescriptor(photo)) {
      throw new PhotoError('invalidDescriptor')
    }
    await this.ensureReady()
    const entry = this.root + '/' + photo.digest
    if (await status(entry) === undefined) {
      return false
    }
    try {
      const prior = await this.metadata(photo.digest)
      if (prior.photo.byteCount !== photo.byteCount) {
        throw new PhotoError('corruptBackup')
      }
      await validatePrior(entry + '/photo.' + prior.fileExtension, photo, prior.fileExtension)
      return true
    } catch {
      throw new PhotoError('corruptBackup')
    }
  }

  async begin(photo: PhotoDescriptor): Promise<IncomingPhoto> {
    if (!isValidDescriptor(photo)) {
      throw new PhotoError('invalidDescriptor')
    }
    await this.ensureReady()
    let stage: string | undefined
    let file: fileIo.File | undefined
    try {
      stage = await createStage(this.root + '/.pending-XXXXXX')
      file = await fileIo.open(stage + '/payload', PRIVATE_WRITE)
      return new StagedIncomingPhoto(photo, stage, file,
        (directory: string, metadata: StoredPhoto): Promise<boolean> => this.finishStagedPhoto(directory, metadata))
    } catch {
      try {
        await closeFile(file)
      } finally {
        if (stage !== undefined) {
          await removeStage(stage)
        }
      }
      throw new PhotoError('storage')
    }
  }

  async list(refresh: boolean = false): Promise<LibraryPhoto[]> {
    await this.ensureReady()
    if (this.closed) throw new PhotoError('storage')
    if (this.inventory === undefined) {
      this.inventory = openInventories.get(this.root) ?? new LibraryInventory()
      this.inventory.users++
      openInventories.set(this.root, this.inventory)
    }
    const inventory = this.inventory
    if (inventory.reading === undefined && (refresh || inventory.records === undefined || inventory.invalidated)) {
      // Keep the prior readable list intact if an explicit refresh fails.
      inventory.merge()
      const invalidated = inventory.invalidated
      inventory.invalidated = false
      inventory.reading = this.scanInventory(inventory).catch((error: Error) => {
        inventory.invalidated = inventory.invalidated || invalidated
        throw error
      }).finally(() => { inventory.reading = undefined })
    }
    if (inventory.reading !== undefined) await inventory.reading
    inventory.merge()
    if (inventory.records === undefined || this.closed) throw new PhotoError('storage')
    return inventory.records
  }

  private record(metadata: StoredPhoto): LibraryPhoto {
    const photo = metadata.photo
    const path = this.root + '/' + photo.digest + '/photo.' + metadata.fileExtension
    return {
      id: photo.digest, displayName: photo.displayName, byteCount: photo.byteCount,
      uri: fileUri.getUriFromPath(path), fileExtension: metadata.fileExtension
    }
  }

  private async scanInventory(inventory: LibraryInventory): Promise<void> {
    const unreadable = new Set<string>()
    const records: LibraryPhoto[] = []
    for (const id of await fileIo.listFile(this.root)) {
      if (inventory.users === 0) throw new PhotoError('storage')
      if (!DIGEST_PATTERN.test(id)) continue
      try {
        const metadata = await this.metadata(id)
        const info = await status(this.root + '/' + id + '/photo.' + metadata.fileExtension)
        if (info !== undefined && info.isFile() && info.size === metadata.photo.byteCount) {
          records.push(this.record(metadata))
        } else unreadable.add(id)
      } catch {
        unreadable.add(id)
      }
    }
    inventory.records = records.sort(byName)
    inventory.unreadable = unreadable
  }

  async exportPhoto(record: LibraryPhoto, context: common.UIAbilityContext): Promise<boolean> {
    if (!DIGEST_PATTERN.test(record.id) || !isPhotoExtension(record.fileExtension)) {
      throw new PhotoError('corruptBackup')
    }
    const dot = record.displayName.lastIndexOf('.')
    const name = (dot > 0 ? record.displayName.slice(0, dot) : record.displayName).replace(/[\\/\u0000-\u001f]/g, '-')
    const options = new picker.DocumentSaveOptions()
    options.newFileNames = [name + '.' + record.fileExtension]
    const destinations = await new picker.DocumentViewPicker(context).save(options)
    if (destinations.length === 0) {
      return false
    }
    const source = await fileIo.open(this.root + '/' + record.id + '/photo.' + record.fileExtension, PRIVATE_READ)
    try {
      // The system picker pre-creates the user-approved output. The source stays read-only.
      const output = await fileIo.open(destinations[0], fileIo.OpenMode.READ_WRITE)
      try {
        const info = await fileIo.stat(output.fd)
        if (!info.isFile() || info.size !== 0) {
          throw new PhotoError('storage')
        }
        while (true) {
          const bytes = await readBlock(source, BLOCK_SIZE)
          if (bytes === null) {
            break
          }
          await writeBlock(output, bytes)
        }
        await fileIo.fsync(output.fd)
      } finally {
        await closeFile(output)
      }
    } finally {
      await closeFile(source)
    }
    return true
  }

  private async finishStagedPhoto(stage: string, metadata: StoredPhoto): Promise<boolean> {
    const photo = metadata.photo
    let published: boolean
    try {
      published = await this.publishIfAbsent(stage, this.root + '/' + photo.digest)
      if (!published) await this.contains(photo)
    } catch (error) {
      // A rename may have succeeded even when directory sync failed.
      const inventory = openInventories.get(this.root)
      if (inventory !== undefined) inventory.invalidated = true
      throw error as Error
    }
    const inventory = openInventories.get(this.root)
    if (published && inventory !== undefined) {
      // Already verified and durably published. A display error cannot undo this receipt.
      try { inventory.additions.set(photo.digest, this.record(metadata)) }
      catch { inventory.invalidated = true }
    }
    return published
  }

  private async metadata(digest: string): Promise<StoredPhoto> {
    const dir = this.root + '/' + digest
    const info = await status(dir)
    if (info === undefined || !info.isDirectory()) {
      throw new PhotoError('corruptBackup')
    }
    const metadata = JSON.parse(await readMetadata(dir + '/metadata.json', METADATA_LIMIT)) as StoredPhoto
    if (metadata === null || metadata.photo === undefined || metadata.photo === null
      || typeof metadata.photo.digest !== 'string' || typeof metadata.photo.byteCount !== 'number'
      || typeof metadata.photo.displayName !== 'string' || !isValidDescriptor(metadata.photo)
      || metadata.photo.digest !== digest || !isPhotoExtension(metadata.fileExtension)) {
      throw new PhotoError('corruptBackup')
    }
    return metadata
  }

  private async ensureReady(): Promise<void> {
    if (this.initialization === undefined) {
      this.initialization = this.initialize()
    }
    const current = this.initialization
    try {
      await current
    } catch (error) {
      if (this.initialization === current) {
        this.initialization = undefined
      }
      throw error as Error
    }
  }

  private async initialize(): Promise<void> {
    try {
      try {
        await fileIo.mkdir(this.root)
      } catch (error) {
        if ((error as BusinessError).code !== ALREADY_EXISTS) {
          throw error as Error
        }
      }
      const info = await status(this.root)
      if (info === undefined || !info.isDirectory()) {
        throw new PhotoError('incompatibleLibrary')
      }
      const marker = this.root + '/.memolight-format'
      if (await status(marker) === undefined) {
        const stage = await createStage(this.root + '/.pending-XXXXXX')
        try {
          await writeDurably(stage + '/marker', encode(FORMAT_MARKER))
          await this.publishIfAbsent(stage + '/marker', marker)
        } finally {
          await removeStage(stage)
        }
      }
      if (await readMetadata(marker, FORMAT_MARKER.length) !== FORMAT_MARKER) {
        throw new PhotoError('incompatibleLibrary')
      }
      await recoverStages(this.root, /^\.pending-[A-Za-z0-9]{6}$/).catch(() => {})
    } catch (error) {
      if (error instanceof PhotoError) {
        throw new PhotoError('incompatibleLibrary')
      }
      throw new PhotoError('storage')
    }
  }

  private async publishIfAbsent(source: string, destination: string): Promise<boolean> {
    const lock = await fileIo.open(this.root + '/.publish-lock',
      fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.NOFOLLOW)
    try {
      // All writers use this persistent lock file. Both paths live inside the private library volume.
      await lock.lock(true)
      if (await status(destination) !== undefined) {
        return false
      }
      await fileIo.rename(source, destination)
      await syncDirectory(this.root)
      return true
    } finally {
      await closeFile(lock)
    }
  }
}
