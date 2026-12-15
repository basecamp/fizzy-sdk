/**
 * Pagination utility functions.
 *
 * Extracted to its own module to avoid circular dependencies between
 * client.ts (which imports generated services) and base.ts (which
 * generated services extend).
 */

/**
 * Parses the next URL from a Link header.
 * Looks for rel="next" in the header value.
 */
export function parseNextLink(linkHeader: string | null): string | null {
  if (!linkHeader) return null;

  for (const part of linkHeader.split(",")) {
    const trimmed = part.trim();
    if (trimmed.includes('rel="next"')) {
      const start = trimmed.indexOf("<");
      const end = trimmed.indexOf(">", start);
      if (start !== -1 && end !== -1) return trimmed.slice(start + 1, end);
      return null;
    }
  }

  return null;
}

/**
 * Resolves a possibly-relative URL against a base URL.
 * If target is already absolute, it is returned unchanged.
 */
export function resolveURL(base: string, target: string): string {
  try {
    return new URL(target, base).href;
  } catch {
    return target;
  }
}

/**
 * The `rel="next"` target of a response's Link header, resolved.
 *
 * `url` is the target resolved against `answeredUrl`, the URL the response
 * answered (after any redirect), so a relative target lands where RFC 3986
 * reference resolution puts it. `sameOrigin` says whether it shares
 * `originUrl`'s origin: a next link off that origin must never be followed or
 * handed out, since it would carry the caller's credentials elsewhere.
 */
export interface NextLink {
  readonly url: string;
  readonly sameOrigin: boolean;
}

/**
 * Resolves the next page of a Link-paginated response, or returns null when
 * the response names none.
 *
 * The one next-link step the SDK has: the walking methods' follow loop and
 * the page siblings both call it, so they cannot disagree about what the next
 * page is. Each decides what a cross-origin link means for it: the walk stops,
 * a page read refuses.
 */
export function resolveNextLink(
  linkHeader: string | null,
  answeredUrl: string,
  originUrl: string,
): NextLink | null {
  const raw = parseNextLink(linkHeader);
  if (!raw) return null;
  const url = resolveURL(answeredUrl, raw);
  return { url, sameOrigin: isSameOrigin(url, originUrl) };
}

/**
 * What an error about a refused URL (a Link, or where a transport's answer
 * came from) names: its origin, never its path or query, which can be signed
 * (as a refused redirect names its Location).
 */
export function linkOrigin(url: string): string {
  let parsed: URL;
  try {
    parsed = new URL(url);
  } catch {
    return "an unparsable URL";
  }
  return parsed.protocol === "http:" || parsed.protocol === "https:" ? parsed.origin : `a ${parsed.protocol} URL`;
}

/**
 * Checks whether two absolute URLs share the same origin (scheme + host + port).
 */
export function isSameOrigin(a: string, b: string): boolean {
  try {
    const urlA = new URL(a);
    const urlB = new URL(b);
    return urlA.origin === urlB.origin;
  } catch {
    return false;
  }
}
