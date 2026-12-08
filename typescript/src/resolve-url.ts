/**
 * URL resolution (spec/url-resolution.md).
 *
 * `client.resolveUrl(url)` answers one question about a Fizzy URL from outside
 * the program (a pasted card link, a notification's target, a url in a
 * response): which modeled read does it address? It is offline and never
 * guesses. The paths it knows come from the generated route table
 * (resource-routes.gen.ts, emitted from the spec's @fizzyResourceRoute traits);
 * this file is only the matching algorithm, a port of Go's resolve.go. It sends
 * nothing, reads nothing and calls no hook.
 */

import { FizzyError } from "./errors.js";
import { isLocalhost } from "./security.js";
import {
  RESOURCE_ORIGIN_FAMILIES,
  RESOURCE_ROUTES,
  type ResourceKind,
  type ResourceReads,
  type ResourceRouteLabel,
} from "./resource-routes.gen.js";

export type { ResourceKind, ResourceReads };

/**
 * The URL addresses a modeled read: `operation` names the generated operation
 * and `params` its arguments, in order, as the generated service method takes
 * them. Narrowing on `kind` types each param. It is the address the URL
 * spells, not a promise that the record exists: the read finds out.
 */
export type ResolvedResource = {
  [K in ResourceKind]: {
    readonly outcome: "resource";
    /** The account the path names, in decimal with no leading zeros. */
    readonly accountId: string;
    readonly kind: K;
    readonly operation: ResourceReads[K]["operation"];
    readonly params: ResourceReads[K]["params"];
    /**
     * The comment a card page was opened scrolled to (`#comment_<id>`): an
     * unverified comment id, which `comments.get(cardNumber, anchor)` reads.
     * Absent when the URL has none.
     */
    readonly anchor?: string;
  };
}[ResourceKind];

/** An address in an account other than this client's; `accountId` names it. */
export interface ResolvedOtherAccount {
  readonly outcome: "other_account";
  readonly accountId: string;
}

/**
 * This client's Fizzy, but no modeled read. `accountId` is present when the
 * path named this client's account.
 */
export interface ResolvedUnrecognized {
  readonly outcome: "unrecognized";
  readonly accountId?: string;
}

/** Not one of this client's Fizzy origins. */
export interface ResolvedForeign {
  readonly outcome: "foreign";
}

/** Not a URL the resolver will read. */
export interface ResolvedInvalid {
  readonly outcome: "invalid";
}

/** The result of `resolveUrl`. Every outcome is a value; only bad `origins` throw. */
export type ResolvedUrl =
  | ResolvedResource
  | ResolvedOtherAccount
  | ResolvedUnrecognized
  | ResolvedForeign
  | ResolvedInvalid;

/** One param of a resolved resource: a card number as a number, a Fizzy id as a string. */
export interface ResourceParam {
  readonly name: string;
  readonly value: number | string;
}

export interface ResolveUrlOptions {
  /**
   * Origins whose URLs count as this client's Fizzy, beyond the base URL's
   * origin family: a development or staging Fizzy, say. Each must be a scheme
   * and an authority with no path, and use https unless its host is localhost
   * (localhost, a .localhost name, 127.0.0.1). A bad one throws a `usage`
   * FizzyError.
   */
  readonly origins?: readonly string[];
}

/** The length of every id Fizzy writes: a UUID in base 36, padded to 25. */
const FIZZY_ID_LENGTH = 25;

const INVALID: ResolvedInvalid = Object.freeze({ outcome: "invalid" });
const FOREIGN: ResolvedForeign = Object.freeze({ outcome: "foreign" });

/** The origin and account a client sends its requests with, as the resolver reads them. */
export interface ResolverBinding {
  readonly origin: string;
  readonly accountId: string;
}

/**
 * Reads the binding from the base URL the client sends requests with. The
 * TypeScript client carries its account as that URL's path (`https://fizzy.do/123`;
 * generated paths have no account segment), so the account is the path's one
 * segment. A base URL with no path, or any other path, names no account, and
 * every account path then resolves to `other_account`.
 */
export function resolverBinding(baseUrl: string): ResolverBinding {
  const base = new URL(baseUrl);
  const path = base.pathname.endsWith("/") ? base.pathname.slice(0, -1) : base.pathname;
  const segment = path.slice(1);
  return {
    origin: originKey(base.protocol.slice(0, -1), base.hostname, base.port),
    // A base URL with a query or fragment builds no request path this table
    // describes, so it names no account.
    // Read from the string as written, as the request builder appends paths to
    // it: only a bare origin plus one account segment builds the table's paths.
    accountId: /^https?:\/\/[^/?#\s]+\/[^/?#\s]+\/?$/i.test(baseUrl) && !segment.includes("/") ? segment : "",
  };
}

/** Steps 0 to 8 of the algorithm, for a client bound as `binding`. */
export function resolveFizzyUrl(binding: ResolverBinding, url: string, options?: ResolveUrlOptions): ResolvedUrl {
  const accepted = acceptedOrigins(binding.origin, options?.origins);
  return typeof url === "string" ? resolveRaw(url, accepted, binding.accountId) : INVALID;
}

function usage(message: string): FizzyError {
  return new FizzyError("usage", `resolver origin refused: ${message}`);
}

/** acceptedOrigins: the base URL's origin, its origin family, and the caller's origins, each validated. */
function acceptedOrigins(baseOrigin: string, extra: readonly string[] | undefined): Set<string> {
  const accepted = new Set<string>([baseOrigin]);
  for (const family of RESOURCE_ORIGIN_FAMILIES) {
    const members = family.map(familyOrigin);
    if (members.includes(baseOrigin)) members.forEach((m) => accepted.add(m));
  }
  if (extra !== undefined && !Array.isArray(extra)) {
    throw new FizzyError("usage", "resolver origins must be an array of origin strings");
  }
  for (const raw of extra ?? []) {
    const split = typeof raw === "string" && !hasForbiddenChar(raw) ? splitAuthority(raw) : undefined;
    if (!split || (split.rest !== "" && split.rest !== "/")) {
      throw usage("it is not a scheme and authority with no path");
    }
    if (split.scheme !== "https" && !isLocalhost(split.host)) {
      throw usage("plain http is allowed only for localhost");
    }
    accepted.add(originKey(split.scheme, split.host, split.port));
  }
  return accepted;
}

function familyOrigin(member: string): string {
  const u = new URL(member);
  return originKey(u.protocol.slice(0, -1), u.hostname, u.port);
}

/** An origin with its scheme and host lowercased and its port always written. */
function originKey(scheme: string, host: string, port: string): string {
  const s = scheme.toLowerCase();
  const p = port === "" ? (s === "https" ? "443" : s === "http" ? "80" : "") : port;
  return `${s}://${host.toLowerCase()}:${/^\d+$/.test(p) ? String(Number(p)) : p}`;
}

function hasForbiddenChar(s: string): boolean {
  for (let i = 0; i < s.length; i++) {
    const c = s.charCodeAt(i);
    if (c <= 0x20 || c >= 0x7f || c === 0x5c) return true;
  }
  return false;
}

interface Authority {
  scheme: string;
  host: string;
  port: string;
  rest: string;
}

/** Step 1b: the scheme, host and optional port of a string as written, and what follows the authority. */
function splitAuthority(s: string): Authority | undefined {
  const lower = s.toLowerCase();
  const scheme = lower.startsWith("https://") ? "https" : lower.startsWith("http://") ? "http" : undefined;
  if (scheme === undefined) return undefined;
  const after = s.slice(scheme.length + 3);
  const end = after.search(/[/?#]/);
  const authority = end >= 0 ? after.slice(0, end) : after;
  const rest = end >= 0 ? after.slice(end) : "";
  const colon = authority.indexOf(":");
  const host = colon >= 0 ? authority.slice(0, colon) : authority;
  const port = colon >= 0 ? authority.slice(colon + 1) : "";
  if (colon >= 0 && !validPort(port)) return undefined;
  return validHost(host) ? { scheme, host, port, rest } : undefined;
}

function validPort(p: string): boolean {
  return p.length >= 1 && p.length <= 5 && isDigits(p) && Number(p) >= 1 && Number(p) <= 65535;
}

function validHost(h: string): boolean {
  return h !== "" && h.split(".").every((label) => /^[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?$/.test(label));
}

function isDigits(s: string): boolean {
  return /^[0-9]+$/.test(s);
}

/** Steps 1 to 8. */
function resolveRaw(raw: string, accepted: Set<string>, clientAccountId: string): ResolvedUrl {
  // Step 1.
  if (hasForbiddenChar(raw)) return INVALID;
  const split = splitAuthority(raw);
  if (!split) return INVALID;
  let path = split.rest;
  let fragment = "";
  const hash = path.indexOf("#");
  if (hash >= 0) {
    fragment = path.slice(hash + 1);
    path = path.slice(0, hash);
  }
  const query = path.indexOf("?");
  if (query >= 0) path = path.slice(0, query);
  if (/%(?![0-9A-Fa-f]{2})/.test(path)) return INVALID;

  // Step 2.
  if (!accepted.has(originKey(split.scheme, split.host, split.port))) return FOREIGN;

  // Step 3.
  if (path === "" || path === "/") return { outcome: "unrecognized" };
  if (path.endsWith("/")) path = path.slice(0, -1);
  const segments = path.slice(1).split("/");
  for (const seg of segments) {
    const lower = seg.toLowerCase();
    const dots = lower.replaceAll("%2e", ".");
    if (seg === "" || dots === "." || dots === ".." || lower.includes("%2f") || lower.includes("%5c")) {
      return INVALID;
    }
  }

  // Step 4: Fizzy's AccountSlug reads any digit run and writes it with to_s.
  // Account ids compare as decimal strings, never as numbers: a slug can be
  // longer than any integer holds.
  const slug = segments[0] ?? "";
  if (!isDigits(slug)) return { outcome: "unrecognized" };
  const accountId = slug.replace(/^0+/, "");
  if (accountId === "") return { outcome: "unrecognized" };
  if (!isDigits(clientAccountId) || accountId !== clientAccountId.replace(/^0+/, "")) {
    return { outcome: "other_account", accountId };
  }

  // Step 5.
  const rest = segments.slice(1);
  const last = rest.length - 1;
  if (last >= 0 && rest[last]!.endsWith(".json")) rest[last] = rest[last]!.slice(0, -".json".length);

  // Step 6. The table is unambiguous, so the first match is the only one.
  for (const route of RESOURCE_ROUTES) {
    for (const pattern of route.paths) {
      const values = matchResourcePath(pattern, rest, route.labels);
      if (!values) continue;
      const params: ResourceParam[] = route.labels.map((l) => ({ name: l.name, value: values.get(l.name)! }));
      // Step 7. The cast is sound by construction: RESOURCE_ROUTES and
      // ResourceReads are emitted from one table, labels in the same order.
      const anchor = fragment.startsWith("comment_") ? fragment.slice("comment_".length) : "";
      return {
        outcome: "resource",
        accountId,
        kind: route.kind,
        operation: route.operation,
        params,
        ...(isFizzyId(anchor) ? { anchor } : {}),
      } as unknown as ResolvedResource;
    }
  }
  return { outcome: "unrecognized", accountId };
}

/** Matches segments against one table path (step 6), returning each label's value by name. */
function matchResourcePath(
  pattern: string,
  segments: readonly string[],
  labels: readonly ResourceRouteLabel[],
): Map<string, number | string> | undefined {
  const parts = pattern.split("/");
  if (parts.length !== segments.length) return undefined;
  const values = new Map<string, number | string>();
  for (let i = 0; i < parts.length; i++) {
    const part = parts[i]!;
    const seg = segments[i]!;
    if (!part.startsWith("{")) {
      if (part !== seg) return undefined;
      continue;
    }
    const label = labels.find((l) => l.name === part.slice(1, -1));
    if (!label) return undefined;
    if (label.type === "id") {
      if (!isFizzyId(seg)) return undefined;
      values.set(label.name, seg);
    } else {
      if (!isResolvedInt(seg, label.max)) return undefined;
      values.set(label.name, Number(seg));
    }
  }
  return values;
}

/**
 * Reads an integer label: ASCII digits, no leading zero, 1 to max. The bound is
 * compared as a decimal string, so a value past it is refused before it could
 * round.
 */
function isResolvedInt(s: string, max: number): boolean {
  const bound = String(max);
  return (
    isDigits(s) &&
    s[0] !== "0" &&
    (s.length < bound.length || (s.length === bound.length && s <= bound))
  );
}

/** Reads an id label: exactly 25 characters of [0-9a-z]. */
function isFizzyId(s: string): boolean {
  return s.length === FIZZY_ID_LENGTH && /^[0-9a-z]+$/.test(s);
}
