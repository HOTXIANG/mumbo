export interface ParsedIPCIDR {
  canonical: string;
  version: 4 | 6;
  bits: number;
  bytes: number[];
}

export interface IPCIDRValidationResult {
  valid: boolean;
  canonical?: string;
  version?: 4 | 6;
  bits?: number;
  errorCode?: "invalid_ip_cidr";
  error?: string;
}

function parseIPv4(input: string): number[] | null {
  if (!/^\d{1,3}(\.\d{1,3}){3}$/.test(input)) return null;
  const parts = input.split(".");
  const bytes: number[] = [];
  for (const part of parts) {
    if (part.length > 1 && part.startsWith("0")) return null;
    const n = Number.parseInt(part, 10);
    if (!Number.isInteger(n) || n < 0 || n > 255) return null;
    bytes.push(n);
  }
  return bytes;
}

function parseIPv6(input: string): number[] | null {
  if (!input || input.includes("%")) return null;
  const doubleColonParts = input.split("::");
  if (doubleColonParts.length > 2) return null;

  const parseSide = (side: string): number[] | null => {
    if (!side) return [];
    const tokens = side.split(":");
    const hextets: number[] = [];
    for (let i = 0; i < tokens.length; i += 1) {
      const token = tokens[i];
      if (!token) return null;
      if (token.includes(".")) {
        if (i !== tokens.length - 1) return null;
        const v4 = parseIPv4(token);
        if (!v4) return null;
        hextets.push((v4[0] << 8) | v4[1], (v4[2] << 8) | v4[3]);
      } else {
        if (!/^[0-9a-fA-F]{1,4}$/.test(token)) return null;
        hextets.push(Number.parseInt(token, 16));
      }
    }
    return hextets;
  };

  const left = parseSide(doubleColonParts[0]);
  if (!left) return null;

  let hextets: number[];
  if (doubleColonParts.length === 2) {
    const right = parseSide(doubleColonParts[1]);
    if (!right) return null;
    const missing = 8 - (left.length + right.length);
    if (missing < 1) return null;
    hextets = [...left, ...new Array<number>(missing).fill(0), ...right];
  } else {
    if (left.length !== 8) return null;
    hextets = left;
  }

  const bytes: number[] = [];
  for (const h of hextets) {
    bytes.push((h >> 8) & 0xff, h & 0xff);
  }
  return bytes;
}

function isIPv4MappedIPv6(bytes: ReadonlyArray<number>): boolean {
  if (bytes.length !== 16) return false;
  for (let i = 0; i < 10; i += 1) {
    if (bytes[i] !== 0) return false;
  }
  return bytes[10] === 0xff && bytes[11] === 0xff;
}

function maskBytes(bytes: ReadonlyArray<number>, bits: number): number[] {
  const out = [...bytes];
  for (let i = 0; i < out.length; i += 1) {
    const bitStart = i * 8;
    if (bits <= bitStart) {
      out[i] = 0;
    } else if (bits < bitStart + 8) {
      const keep = bits - bitStart;
      const mask = (0xff << (8 - keep)) & 0xff;
      out[i] &= mask;
    }
  }
  return out;
}

function formatIPv4(bytes: ReadonlyArray<number>): string {
  return `${bytes[0]}.${bytes[1]}.${bytes[2]}.${bytes[3]}`;
}

function formatIPv6(bytes: ReadonlyArray<number>): string {
  const hextets: number[] = [];
  for (let i = 0; i < 16; i += 2) {
    hextets.push((bytes[i] << 8) | bytes[i + 1]);
  }
  let bestStart = -1;
  let bestLen = 0;
  let curStart = -1;
  let curLen = 0;
  for (let i = 0; i < 8; i += 1) {
    if (hextets[i] === 0) {
      if (curStart === -1) {
        curStart = i;
        curLen = 1;
      } else {
        curLen += 1;
      }
      if (curLen > bestLen) {
        bestStart = curStart;
        bestLen = curLen;
      }
    } else {
      curStart = -1;
      curLen = 0;
    }
  }
  if (bestLen < 2) {
    return hextets.map((h) => h.toString(16)).join(":");
  }
  const left = hextets.slice(0, bestStart).map((h) => h.toString(16)).join(":");
  const right = hextets.slice(bestStart + bestLen).map((h) => h.toString(16)).join(":");
  return `${left}::${right}`;
}

export function parseIPCIDR(raw: string): ParsedIPCIDR | null {
  const result = validateIPCIDR(raw);
  if (!result.valid || !result.canonical || !result.version || result.bits === undefined) {
    return null;
  }
  const [addrPart] = result.canonical.split("/");
  const bytes = result.version === 4 ? parseIPv4(addrPart) : parseIPv6(addrPart);
  if (!bytes) return null;
  return {
    canonical: result.canonical,
    version: result.version,
    bits: result.bits,
    bytes,
  };
}

export function validateIPCIDR(raw: string): IPCIDRValidationResult {
  const trimmed = raw.trim();
  if (!trimmed) {
    return { valid: false, errorCode: "invalid_ip_cidr", error: "IP or CIDR is required" };
  }
  if (trimmed.includes("%")) {
    return {
      valid: false,
      errorCode: "invalid_ip_cidr",
      error: "IPv6 zone identifiers are not allowed",
    };
  }

  const slashParts = trimmed.split("/");
  if (slashParts.length > 2) {
    return {
      valid: false,
      errorCode: "invalid_ip_cidr",
      error: "Invalid CIDR notation",
    };
  }

  const addrRaw = slashParts[0];
  const hasPrefix = slashParts.length === 2;
  const prefixRaw = hasPrefix ? slashParts[1] : "";

  if (hasPrefix && !/^\d+$/.test(prefixRaw)) {
    return {
      valid: false,
      errorCode: "invalid_ip_cidr",
      error: "CIDR prefix length must be a non-negative integer",
    };
  }

  const v4 = parseIPv4(addrRaw);
  if (v4) {
    const bits = hasPrefix ? Number.parseInt(prefixRaw, 10) : 32;
    if (bits === 0) {
      return {
        valid: false,
        errorCode: "invalid_ip_cidr",
        error: "Wildcard /0 prefix is not allowed",
      };
    }
    if (bits < 1 || bits > 32) {
      return {
        valid: false,
        errorCode: "invalid_ip_cidr",
        error: "IPv4 prefix length must be between 1 and 32",
      };
    }
    const masked = maskBytes(v4, bits);
    return {
      valid: true,
      canonical: `${formatIPv4(masked)}/${bits}`,
      version: 4,
      bits,
    };
  }

  const v6 = parseIPv6(addrRaw);
  if (v6) {
    let bits = hasPrefix ? Number.parseInt(prefixRaw, 10) : 128;
    if (bits < 0 || bits > 128) {
      return {
        valid: false,
        errorCode: "invalid_ip_cidr",
        error: "IPv6 prefix length must be between 1 and 128",
      };
    }
    if (isIPv4MappedIPv6(v6)) {
      if (bits < 96) {
        return {
          valid: false,
          errorCode: "invalid_ip_cidr",
          error: "IPv4-mapped IPv6 prefix must be >= 96",
        };
      }
      const unmapped = v6.slice(12);
      bits -= 96;
      if (bits === 0) {
        return {
          valid: false,
          errorCode: "invalid_ip_cidr",
          error: "Wildcard /0 prefix is not allowed",
        };
      }
      const masked = maskBytes(unmapped, bits);
      return {
        valid: true,
        canonical: `${formatIPv4(masked)}/${bits}`,
        version: 4,
        bits,
      };
    }
    if (bits === 0) {
      return {
        valid: false,
        errorCode: "invalid_ip_cidr",
        error: "Wildcard /0 prefix is not allowed",
      };
    }
    const masked = maskBytes(v6, bits);
    return {
      valid: true,
      canonical: `${formatIPv6(masked)}/${bits}`,
      version: 6,
      bits,
    };
  }

  return {
    valid: false,
    errorCode: "invalid_ip_cidr",
    error: "Invalid IPv4 or IPv6 address / CIDR",
  };
}

export function maskIPCIDR(raw: string): string {
  const trimmed = raw.trim();
  if (!trimmed) return "";
  const parsed = parseIPCIDR(trimmed);
  if (!parsed) return "***";
  if (parsed.version === 4) {
    return `${parsed.bytes[0]}.${parsed.bytes[1]}.*.*/${parsed.bits}`;
  }
  const h0 = ((parsed.bytes[0] << 8) | parsed.bytes[1]).toString(16);
  const h1 = ((parsed.bytes[2] << 8) | parsed.bytes[3]).toString(16);
  return `${h0}:${h1}::*/${parsed.bits}`;
}

export function isBanExpired(expiresAt: string | null, nowMs = Date.now()): boolean {
  if (!expiresAt) return false;
  const parsed = Date.parse(expiresAt);
  if (!Number.isFinite(parsed)) return false;
  return parsed <= nowMs;
}
