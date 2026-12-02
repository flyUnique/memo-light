import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import type { BusinessError } from '@kit.BasicServicesKit';
import { fileIo } from '@kit.CoreFileKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { cert } from '@kit.DeviceCertificateKit';

const FORMAT = 'memolight-identity:1';
const DIRECTORY = '/.memolight-identity';
const IDENTITY_FILE = '/identity';
const MAX_IDENTITY_BYTES = 4096;
const NOT_FOUND = 13900002;
const ECC_KEY = 'ECC256';
const ECC_SIGNATURE = 'ECC256|SHA256';
const PRIVATE_READ = fileIo.OpenMode.READ_ONLY | fileIo.OpenMode.NOFOLLOW | fileIo.OpenMode.NONBLOCK;

export interface HostIdentity {
  readonly certificatePem: string;
  readonly privateKeyPem: string;
  readonly fingerprint: string;
}

class IdentityMaterial {
  readonly certificate: Uint8Array;
  readonly privateKey: Uint8Array;

  constructor(certificate: Uint8Array, privateKey: Uint8Array) {
    this.certificate = certificate;
    this.privateKey = privateKey;
  }
}

export async function randomBytes(length: number): Promise<Uint8Array> {
  return (await cryptoFramework.createRandom().generateRandom(length)).data;
}

function der(tag: number, parts: Uint8Array[]): Uint8Array {
  let length = 0;
  for (const part of parts) length += part.byteLength;
  const header = length < 128 ? Uint8Array.of(tag, length) : length < 256 ? Uint8Array.of(tag, 0x81, length)
    : Uint8Array.of(tag, 0x82, length >> 8, length & 255);
  const result = new Uint8Array(header.byteLength + length);
  result.set(header);
  let offset = header.byteLength;
  for (const part of parts) {
    result.set(part, offset);
    offset += part.byteLength;
  }
  return result;
}

function sequence(parts: Uint8Array[]): Uint8Array { return der(0x30, parts); }

function timeString(date: Date): string {
  const full = date.toISOString().substring(0, 19).replace(/[-T:]/g, '') + 'Z';
  const year = date.getUTCFullYear();
  return year >= 1950 && year < 2050 ? full.substring(2) : full;
}

function certificateTime(date: Date): Uint8Array {
  const value = timeString(date);
  return der(value.length === 13 ? 0x17 : 0x18, [new util.TextEncoder().encodeInto(value)]);
}

async function makeIdentity(): Promise<IdentityMaterial> {
  const key = await cryptoFramework.createAsyKeyGenerator(ECC_KEY).generateKeyPair();
  const serial = await randomBytes(16);
  serial[0] = (serial[0] & 0x3f) | 0x40;
  // ecdsa-with-SHA256, commonName, basicConstraints, digitalSignature and serverAuth.
  const algorithm = sequence([Uint8Array.of(0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02)]);
  const name = sequence([der(0x31, [sequence([
    Uint8Array.of(0x06, 0x03, 0x55, 0x04, 0x03),
    der(0x0c, [new util.TextEncoder().encodeInto('Memolight')]),
  ])])]);
  const now = Date.now();
  const expiry = new Date(now);
  expiry.setUTCFullYear(expiry.getUTCFullYear() + 10);
  const validity = sequence([certificateTime(new Date(now - 24 * 60 * 60 * 1000)), certificateTime(expiry)]);
  const critical = Uint8Array.of(0x01, 0x01, 0xff);
  const extensions = der(0xa3, [sequence([
    sequence([Uint8Array.of(0x06, 0x03, 0x55, 0x1d, 0x13), critical, der(0x04, [sequence([])])]),
    sequence([Uint8Array.of(0x06, 0x03, 0x55, 0x1d, 0x0f), critical, der(0x04, [Uint8Array.of(0x03, 0x02, 0x07, 0x80)])]),
    sequence([Uint8Array.of(0x06, 0x03, 0x55, 0x1d, 0x25), der(0x04, [sequence([
      Uint8Array.of(0x06, 0x08, 0x2b, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x01),
    ])])]),
  ])]);
  const tbs = sequence([
    Uint8Array.of(0xa0, 0x03, 0x02, 0x01, 0x02), der(0x02, [serial]), algorithm, name, validity, name,
    key.pubKey.getEncoded().data, extensions,
  ]);
  const signer = cryptoFramework.createSign(ECC_SIGNATURE);
  await signer.init(key.priKey);
  const signature = await signer.sign({ data: tbs });
  return new IdentityMaterial(sequence([tbs, algorithm, der(0x03, [Uint8Array.of(0), signature.data])]),
    key.priKey.getEncoded().data);
}

function pem(label: string, encoded: string): string {
  let result = '-----BEGIN ' + label + '-----\n';
  for (let i = 0; i < encoded.length; i += 64) result += encoded.substring(i, i + 64) + '\n';
  return result + '-----END ' + label + '-----\n';
}

function sameBytes(left: Uint8Array, right: Uint8Array): boolean {
  if (left.byteLength !== right.byteLength) return false;
  for (let index = 0; index < left.byteLength; index++) if (left[index] !== right[index]) return false;
  return true;
}

async function verifiedIdentity(material: IdentityMaterial): Promise<HostIdentity> {
  const leaf = await cert.createX509Cert({ data: material.certificate, encodingFormat: cert.EncodingFormat.FORMAT_DER });
  leaf.checkValidityWithDate(timeString(new Date()));
  const publicKey = leaf.getPublicKey();
  await leaf.verify(publicKey);
  const key = await cryptoFramework.createAsyKeyGenerator(ECC_KEY).convertKey(publicKey.getEncoded(), {
    data: material.privateKey,
  });
  if (!sameBytes((await leaf.getEncoded()).data, material.certificate) ||
    !sameBytes(key.priKey.getEncoded().data, material.privateKey)) {
    throw new Error('Noncanonical identity');
  }
  const proof: cryptoFramework.DataBlob = { data: material.certificate };
  const signer = cryptoFramework.createSign(ECC_SIGNATURE);
  await signer.init(key.priKey);
  const signature = await signer.sign(proof);
  const verifier = cryptoFramework.createVerify(ECC_SIGNATURE);
  await verifier.init(key.pubKey);
  if (!await verifier.verify(proof, signature)) throw new Error('Identity keys do not match');
  const digest = cryptoFramework.createMd('SHA256');
  await digest.update(proof);
  const base64 = new util.Base64Helper();
  return {
    certificatePem: pem('CERTIFICATE', base64.encodeToStringSync(material.certificate)),
    privateKeyPem: pem('PRIVATE KEY', base64.encodeToStringSync(key.priKey.getEncodedDer('PKCS8').data)),
    fingerprint: base64.encodeToStringSync((await digest.digest()).data),
  };
}

async function status(path: string): Promise<fileIo.Stat | undefined> {
  try {
    return await fileIo.lstat(path);
  } catch (error) {
    if ((error as BusinessError).code === NOT_FOUND) return undefined;
    throw new Error('Identity file inaccessible');
  }
}

async function readIdentity(path: string): Promise<IdentityMaterial> {
  const file = await fileIo.open(path, PRIVATE_READ);
  try {
    const info = await fileIo.stat(file.fd);
    if (!info.isFile() || info.size < 1 || info.size > MAX_IDENTITY_BYTES) throw new Error('Invalid identity file');
    const bytes = new Uint8Array(info.size);
    let offset = 0;
    while (offset < bytes.byteLength) {
      const block = new ArrayBuffer(bytes.byteLength - offset);
      const count = await fileIo.read(file.fd, block, { offset });
      if (count <= 0 || count > block.byteLength) throw new Error('Incomplete identity file');
      bytes.set(new Uint8Array(block, 0, count), offset);
      offset += count;
    }
    const parts = util.TextDecoder.create('utf-8').decodeToString(bytes).split('\n');
    if (parts.length !== 4 || parts[0] !== FORMAT || parts[3] !== '') throw new Error('Unsupported identity file');
    const base64 = new util.Base64Helper();
    const certificate = base64.decodeSync(parts[1]);
    const key = base64.decodeSync(parts[2]);
    if (base64.encodeToStringSync(certificate) !== parts[1] || base64.encodeToStringSync(key) !== parts[2]) {
      throw new Error('Invalid identity data');
    }
    return new IdentityMaterial(certificate, key);
  } finally {
    await fileIo.close(file);
  }
}

async function syncDirectory(path: string): Promise<void> {
  const directory = await fileIo.open(path, fileIo.OpenMode.READ_ONLY | fileIo.OpenMode.DIR | fileIo.OpenMode.NOFOLLOW);
  try { await fileIo.fsync(directory.fd); }
  finally { await fileIo.close(directory); }
}

async function persistIdentity(filesDir: string, target: string, identity: IdentityMaterial): Promise<void> {
  const stage = await fileIo.mkdtemp(filesDir + '/.identity-XXXXXX');
  try {
    const info = await fileIo.lstat(stage);
    if (!info.isDirectory() || (info.mode & 0o077) !== 0) throw new Error('Identity stage is not private');
    const base64 = new util.Base64Helper();
    const encoded = FORMAT + '\n' + base64.encodeToStringSync(identity.certificate) + '\n' +
      base64.encodeToStringSync(identity.privateKey) + '\n';
    const bytes = new util.TextEncoder().encodeInto(encoded);
    const file = await fileIo.open(stage + IDENTITY_FILE,
      fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.NOFOLLOW);
    try {
      let offset = 0;
      while (offset < bytes.byteLength) {
        const block = bytes.slice(offset);
        const count = await fileIo.write(file.fd, block.buffer as ArrayBuffer);
        if (count <= 0 || count > block.byteLength) throw new Error('Incomplete identity write');
        offset += count;
      }
      await fileIo.fsync(file.fd);
    } finally {
      await fileIo.close(file);
    }
    await syncDirectory(stage);
    await fileIo.rename(stage, target);
    await syncDirectory(filesDir);
  } finally {
    try { await fileIo.unlink(stage + IDENTITY_FILE); } catch (_) { /* Already published or never written. */ }
    try { await fileIo.rmdir(stage); } catch (_) { /* Already published. */ }
  }
}

/** Loads the installation identity and leaves an existing damaged identity in place. */
export async function loadHostIdentity(context: common.Context): Promise<HostIdentity> {
  const filesDir = context.filesDir;
  const target = filesDir + DIRECTORY;
  try {
    const lock = await fileIo.open(filesDir + '/.memolight-identity-lock',
      fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.NOFOLLOW);
    try {
      await lock.lock(true);
      const existing = await status(target);
      if (existing !== undefined) {
        if (!existing.isDirectory() || (existing.mode & 0o077) !== 0) throw new Error('Identity directory is not private');
        return await verifiedIdentity(await readIdentity(target + IDENTITY_FILE));
      }
      const material = await makeIdentity();
      const identity = await verifiedIdentity(material);
      await persistIdentity(filesDir, target, material);
      return identity;
    } finally {
      await fileIo.close(lock);
    }
  } catch (_) {
    throw new Error('无法读取或创建本机配对身份。请检查设备存储后重试。');
  }
}
