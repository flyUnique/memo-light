/** Single-owner TLS 1.3 state machine. Network input and output use the already authorized transport. */
export interface TlsServer {
  handshake(): boolean;
  /** Feeds at most 65,536 ciphertext bytes. */
  feed(ciphertext: ArrayBuffer): void;
  /** Returns the next plaintext block, or null while waiting for input. */
  read(): ArrayBuffer | null;
  /** Accepts at most 65,536 plaintext bytes. Retry an unchanged buffer after a zero result. */
  write(plaintext: ArrayBuffer): number;
  /** Drain until null after each handshake, read or write step. */
  takeOutput(): ArrayBuffer | null;
  isClosed(): boolean;
  close(): void;
}

export interface MemolightTlsModule {
  createServer(certificatePem: string, privateKeyPem: string): TlsServer;
  /** Verifies the invitation's canonical Base64 SHA-256 of leaf DER before completing TLS. */
  createPinnedClient(fingerprint: string): TlsServer;
}

declare const tls: MemolightTlsModule;
export default tls;
