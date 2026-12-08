/**
 * Security utilities for the Fizzy SDK.
 *
 * Provides helpers for safely logging HTTP requests without exposing
 * sensitive information like tokens and cookies.
 */

import { FizzyError } from "./errors.js";

const SENSITIVE_HEADERS = [
  "authorization",
  "cookie",
  "set-cookie",
  "x-csrf-token",
];

/**
 * Returns a copy of the headers with sensitive values replaced by "[REDACTED]".
 */
export function redactHeaders(headers: Headers): Record<string, string> {
  const result: Record<string, string> = {};

  headers.forEach((value, key) => {
    const lowerKey = key.toLowerCase();
    if (SENSITIVE_HEADERS.includes(lowerKey)) {
      result[key] = "[REDACTED]";
    } else {
      result[key] = value;
    }
  });

  return result;
}

/**
 * Returns a copy of the header record with sensitive values replaced by "[REDACTED]".
 */
export function redactHeadersRecord(
  headers: Record<string, string>
): Record<string, string> {
  const result: Record<string, string> = {};

  for (const [key, value] of Object.entries(headers)) {
    const lowerKey = key.toLowerCase();
    if (SENSITIVE_HEADERS.includes(lowerKey)) {
      result[key] = "[REDACTED]";
    } else {
      result[key] = value;
    }
  }

  return result;
}

/**
 * Checks if a hostname represents localhost for development/testing purposes.
 */
export function isLocalhost(hostname: string): boolean {
  const normalized = hostname.toLowerCase();
  return (
    normalized === "localhost" ||
    normalized === "127.0.0.1" ||
    normalized === "::1" ||
    normalized.endsWith(".localhost")
  );
}

/**
 * The validated, normalized form of a `developmentHttpHosts` option: each
 * entry lowercased, as `URL.hostname` (the parser fetch dials with) spells it.
 */
export type DevelopmentHttpHosts = ReadonlySet<string>;

const NO_DEVELOPMENT_HOSTS: DevelopmentHttpHosts = new Set();

/**
 * Validates a `developmentHttpHosts` option and returns its normalized set.
 * Each entry must be a bare host: no scheme, port, path, query, fragment,
 * userinfo or wildcard, and not empty. IPv4 literals are accepted. A malformed
 * entry is refused with `usage`, never ignored.
 */
export function normalizeDevelopmentHttpHosts(hosts: unknown): DevelopmentHttpHosts {
  if (hosts === undefined) return NO_DEVELOPMENT_HOSTS;
  if (!Array.isArray(hosts)) {
    throw new FizzyError("usage", "'developmentHttpHosts' must be an array of host names");
  }
  const normalized = new Set<string>();
  for (const entry of hosts as unknown[]) {
    if (typeof entry !== "string") {
      throw new FizzyError("usage", "'developmentHttpHosts' entries must be strings");
    }
    const host = entry.toLowerCase();
    // Checked before parsing: the URL parser would read these as a port,
    // userinfo, path, query or fragment, or (a "*") accept it as a host.
    const malformed = host === "" || /[\s/\\:@?#*[\]]/.test(host);
    let parsed: URL | undefined;
    if (!malformed) {
      try {
        parsed = new URL(`http://${host}/`);
      } catch {
        parsed = undefined;
      }
    }
    if (malformed || parsed === undefined || parsed.hostname !== host) {
      throw new FizzyError(
        "usage",
        `Invalid development HTTP host ${JSON.stringify(entry)}: give a bare host name, with no scheme, port, path or wildcard`,
      );
    }
    normalized.add(host);
  }
  return normalized;
}

/**
 * The one cleartext predicate: true iff `url` is http(s) and its host is
 * localhost-class or exactly (case-insensitively) a listed development host.
 * This waives the HTTPS requirement only; it never waives an origin check.
 */
export function permitsCleartext(url: URL, developmentHosts: DevelopmentHttpHosts = NO_DEVELOPMENT_HOSTS): boolean {
  return (
    (url.protocol === "http:" || url.protocol === "https:") &&
    (isLocalhost(url.hostname) || developmentHosts.has(url.hostname.toLowerCase()))
  );
}

/**
 * Parses a base URL a client may send credentials to, refusing it with
 * `usage` when it is unparseable or not HTTPS off localhost (a dev or test
 * server) or a listed development host. Returns its origin.
 */
export function assertCredentialBaseUrl(baseUrl: string, developmentHosts?: DevelopmentHttpHosts): string {
  let parsed: URL;
  try {
    parsed = new URL(baseUrl);
  } catch {
    throw new FizzyError("usage", `Invalid base URL: ${baseUrl}`);
  }
  // Localhost keeps its long-standing waiver as it was (any scheme); a listed
  // development host gets only the http(s) one permitsCleartext grants.
  if (parsed.protocol !== "https:" && !isLocalhost(parsed.hostname) && !permitsCleartext(parsed, developmentHosts)) {
    throw new FizzyError("usage", `Base URL must use HTTPS: ${baseUrl}`);
  }
  return parsed.origin;
}
