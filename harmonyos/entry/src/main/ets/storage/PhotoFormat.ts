export type PhotoExtension = 'jpg' | 'png' | 'heic'

export interface PhotoBytes {
  readonly size: number
  readAt(offset: number, length: number): Promise<Uint8Array>
}

const BLOCK_SIZE = 64 * 1024

class PhotoCursor {
  position: number = 0
  private source: PhotoBytes
  private windowOffset: number = -1
  private window: Uint8Array = new Uint8Array(0)

  constructor(source: PhotoBytes) {
    this.source = source
  }

  get remaining(): number {
    return this.source.size - this.position
  }

  jump(length: number): boolean {
    if (length < 0 || length > this.remaining) {
      return false
    }
    this.position += length
    return true
  }

  async take(length: number): Promise<Uint8Array> {
    const out = new Uint8Array(Math.min(length, this.remaining))
    let copied = 0
    while (copied < out.length) {
      const bytes = await this.windowAtPosition()
      const index = this.position - this.windowOffset
      const count = Math.min(bytes.length - index, out.length - copied)
      if (count <= 0) {
        break
      }
      out.set(bytes.subarray(index, index + count), copied)
      copied += count
      this.position += count
    }
    return copied === out.length ? out : out.subarray(0, copied)
  }

  async jpegMarker(): Promise<number> {
    while (this.remaining > 0) {
      const bytes = await this.windowAtPosition()
      const index = this.position - this.windowOffset
      if (index >= bytes.length) {
        return -1
      }
      const marker = bytes.indexOf(0xff, index)
      this.position = this.windowOffset + (marker < 0 ? bytes.length : marker + 1)
      if (marker >= 0) {
        let next = await this.take(1)
        while (next.length === 1 && next[0] === 0xff) {
          next = await this.take(1)
        }
        return next.length === 1 ? next[0] : -1
      }
    }
    return -1
  }

  private async windowAtPosition(): Promise<Uint8Array> {
    const offset = Math.floor(this.position / BLOCK_SIZE) * BLOCK_SIZE
    if (offset !== this.windowOffset) {
      this.window = await this.source.readAt(offset, Math.min(BLOCK_SIZE, this.source.size - offset))
      this.windowOffset = offset
    }
    return this.window
  }
}

function uint32(bytes: Uint8Array, offset: number): number {
  return bytes[offset] * 0x1000000 + bytes[offset + 1] * 0x10000 + bytes[offset + 2] * 0x100 + bytes[offset + 3]
}

async function jpeg(cursor: PhotoCursor): Promise<boolean> {
  cursor.jump(2)
  let hasDimensions = false
  let hasScan = false
  while (cursor.remaining > 0) {
    const marker = await cursor.jpegMarker()
    if (marker === -1 || marker === 0xd8) {
      return false
    }
    if (marker === 0xd9) {
      return hasDimensions && hasScan
    }
    if (marker === 0 || marker === 1 || (marker >= 0xd0 && marker <= 0xd7)) {
      continue
    }
    const encodedLength = await cursor.take(2)
    const length = encodedLength.length === 2 ? encodedLength[0] * 256 + encodedLength[1] : 0
    if (length < 2 || length - 2 > cursor.remaining) {
      return false
    }
    if (marker >= 0xc0 && marker <= 0xcf && marker !== 0xc4 && marker !== 0xc8 && marker !== 0xcc) {
      if (length < 8) {
        return false
      }
      const dimensions = await cursor.take(5)
      hasDimensions = dimensions.length === 5 && (dimensions[1] !== 0 || dimensions[2] !== 0)
        && (dimensions[3] !== 0 || dimensions[4] !== 0)
      if (!hasDimensions || !cursor.jump(length - 7)) {
        return false
      }
    } else if (!cursor.jump(length - 2)) {
      return false
    }
    if (marker === 0xda) {
      hasScan = true
    }
  }
  return false
}

async function png(cursor: PhotoCursor): Promise<boolean> {
  cursor.jump(8)
  const header = await cursor.take(25)
  if (header.length !== 25 || uint32(header, 0) !== 13 || uint32(header, 4) !== 0x49484452
    || uint32(header, 8) === 0 || uint32(header, 12) === 0) {
    return false
  }
  let hasData = false
  while (cursor.remaining >= 12) {
    const chunk = await cursor.take(8)
    if (chunk.length !== 8) {
      return false
    }
    const length = uint32(chunk, 0)
    const type = uint32(chunk, 4)
    if (type === 0x49454e44) {
      const crc = await cursor.take(4)
      return hasData && length === 0 && crc.length === 4 && uint32(crc, 0) === 0xae426082 && cursor.remaining === 0
    }
    if (type === 0x49444154 && length > 0) {
      hasData = true
    }
    if (!cursor.jump(length + 4)) {
      return false
    }
  }
  return false
}

function isHeicBrand(brand: number): boolean {
  return brand === 0x68656963 || brand === 0x68656978 || brand === 0x6865696d || brand === 0x68656973
}

async function heic(cursor: PhotoCursor, brandSize: number): Promise<boolean> {
  if (brandSize < 16 || brandSize > 4096 || brandSize > cursor.remaining || (brandSize - 16) % 4 !== 0) {
    return false
  }
  const brands = await cursor.take(brandSize)
  if (brands.length !== brandSize) {
    return false
  }
  let identified = isHeicBrand(uint32(brands, 8))
  for (let offset = 16; !identified && offset < brands.length; offset += 4) {
    identified = isHeicBrand(uint32(brands, offset))
  }
  if (!identified) {
    return false
  }
  let hasMetadata = false
  while (cursor.remaining > 0) {
    const available = cursor.remaining
    const header = await cursor.take(8)
    if (header.length !== 8) {
      return false
    }
    let size = uint32(header, 0)
    let headerSize = 8
    if (size === 1) {
      const extended = await cursor.take(8)
      if (extended.length !== 8) {
        return false
      }
      size = uint32(extended, 0) * 0x100000000 + uint32(extended, 4)
      headerSize = 16
    } else if (size === 0) {
      size = available
    }
    if (!Number.isSafeInteger(size) || size < headerSize || size > available) {
      return false
    }
    if (uint32(header, 4) === 0x6d657461 && size >= headerSize + 4) {
      hasMetadata = true
    }
    cursor.jump(size - headerSize)
  }
  return hasMetadata
}

export function isPngSignature(bytes: Uint8Array): boolean {
  return bytes.length >= 8 && uint32(bytes, 0) === 0x89504e47 && uint32(bytes, 4) === 0x0d0a1a0a
}

/** Recognizes supported static image containers and rejects truncated images. */
export async function identifyPhoto(source: PhotoBytes): Promise<PhotoExtension | undefined> {
  const magic = await source.readAt(0, Math.min(source.size, 12))
  if (magic.length < 8) {
    return undefined
  }
  const cursor = new PhotoCursor(source)
  if (magic[0] === 0xff && magic[1] === 0xd8) {
    return await jpeg(cursor) ? 'jpg' : undefined
  }
  if (isPngSignature(magic)) {
    return await png(cursor) ? 'png' : undefined
  }
  if (uint32(magic, 4) === 0x66747970) {
    return await heic(cursor, uint32(magic, 0)) ? 'heic' : undefined
  }
  return undefined
}
