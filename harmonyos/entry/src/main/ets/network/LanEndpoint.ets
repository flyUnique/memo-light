import { connection } from '@kit.NetworkKit';

// A version 8 UUID keeps the four-field LAN invitation readable by v1 peers.
// The last 48 bits describe the same private endpoint advertised by DNS-SD.
// This public service ID is never a credential. The token and TLS pin are independent.
const DIRECT_TAG = '8d01';
const MIN_PORT = 32768;

interface LocalLink {
  ip: number;
  size: number;
}

function privateIPv4(text: string): number | undefined {
  const octets = text.split('.');
  if (octets.length !== 4 || octets.some((x: string) => !/^(0|[1-9][0-9]{0,2})$/.test(x) || Number(x) > 255)) {
    return undefined;
  }
  const a = Number(octets[0]);
  const b = Number(octets[1]);
  if (a !== 10 && !(a === 172 && b >= 16 && b <= 31) && !(a === 192 && b === 168)) return undefined;
  return ((a * 256 + b) * 256 + Number(octets[2])) * 256 + Number(octets[3]);
}

function address(ip: number): string {
  return [ip >>> 24, ip >>> 16 & 255, ip >>> 8 & 255, ip & 255].join('.');
}

function usable(ip: number, size: number): boolean {
  return ip % size !== 0 && ip % size !== size - 1;
}

async function currentLink(): Promise<LocalLink | undefined> {
  try {
    const net = await connection.getDefaultNet();
    const types = (await connection.getNetCapabilities(net)).bearerTypes;
    if (types.includes(connection.NetBearType.BEARER_VPN) ||
      !(types.includes(connection.NetBearType.BEARER_WIFI) || types.includes(connection.NetBearType.BEARER_ETHERNET))) {
      return undefined;
    }
    const properties = await connection.getConnectionProperties(net);
    for (const link of properties.linkAddresses) {
      const prefix = link.prefixLength;
      const ip = privateIPv4(link.address.address);
      if (ip === undefined || !Number.isInteger(prefix) || prefix < 8 || prefix > 30) continue;
      const size = Math.pow(2, 32 - prefix);
      if (usable(ip, size)) return { ip, size };
    }
  } catch (_) {
    // Missing network details must not prevent standard DNS-SD pairing.
  }
  return undefined;
}

export async function lanServiceId(uuid: string, port: number): Promise<string> {
  if (!Number.isInteger(port) || port < MIN_PORT || port > 65535) return uuid;
  const link = await currentLink();
  if (!link) return uuid;
  return uuid.slice(0, 14) + DIRECT_TAG + uuid.slice(18, 24) +
    link.ip.toString(16).padStart(8, '0') + port.toString(16);
}

export function hasLanEndpoint(uuid: string): boolean {
  return uuid.slice(14, 18) === DIRECT_TAG &&
    /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(uuid);
}

export async function localDestination(uuid: string): Promise<connection.NetAddress | undefined> {
  if (!hasLanEndpoint(uuid)) return undefined;
  const port = Number.parseInt(uuid.slice(32), 16);
  const ip = Number.parseInt(uuid.slice(24, 32), 16);
  const host = address(ip);
  if (port < MIN_PORT || privateIPv4(host) !== ip) return undefined;
  const link = await currentLink();
  if (!link || link.ip === ip || !usable(ip, link.size) ||
    Math.floor(link.ip / link.size) !== Math.floor(ip / link.size)) return undefined;
  return { address: host, family: 1, port };
}
