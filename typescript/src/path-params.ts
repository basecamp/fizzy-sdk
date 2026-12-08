/**
 * Path parameters, each escaped as exactly one path segment.
 *
 * Every path the SDK builds goes through here: openapi-fetch's pathSerializer
 * for the generated operations, and the account segment of the base URL. A
 * value carrying "/", "?", "#", "%" or a space stays inside its own segment
 * instead of changing the request target. A value that cannot be one segment
 * at all is refused as a usage error before anything is sent: an empty value
 * collapses its segment, and "." and ".." are dot segments a server, proxy or
 * URL parser resolves against the rest of the path. Every Fizzy SDK refuses the
 * same three.
 */

import { FizzyError } from "./errors.js";

/**
 * Percent-encodes a value as one path segment: everything but RFC 3986's
 * unreserved characters. encodeURIComponent leaves !'()* as well, which are
 * legal in a segment but escaped here so every SDK sends the same bytes.
 */
export function encodePathSegment(value: string): string {
  // encodeURIComponent throws URIError on a lone surrogate; isWellFormed is
  // not in every runtime the SDK supports, so the check is by hand.
  if (/[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?<![\uD800-\uDBFF])[\uDC00-\uDFFF]/.test(value)) {
    throw new FizzyError("usage", "A path parameter is not well-formed Unicode (it has a lone surrogate)", {
      hint: "Pass the ID as the API returned it.",
    });
  }
  return encodeURIComponent(value).replace(
    /[!'()*]/g,
    (c) => `%${c.charCodeAt(0).toString(16).toUpperCase()}`,
  );
}

/**
 * Checks and escapes one path parameter. A missing value (undefined or null)
 * is refused too: openapi-fetch would otherwise leave the literal "{name}" in
 * the path.
 * @throws {FizzyError} `usage` for an absent, empty, "." or ".." value, or one
 *   with a lone surrogate
 */
export function pathParam(name: string, value: unknown): string {
  const text = value === undefined || value === null ? "" : String(value);
  if (text === "" || text === "." || text === "..") {
    throw new FizzyError("usage", `${name}: ${JSON.stringify(text)} is not a path parameter value`, {
      hint: "A path parameter must be one non-empty path segment other than \".\" or \"..\".",
    });
  }
  return encodePathSegment(text);
}

/**
 * openapi-fetch's pathSerializer for a client on `baseUrl`: fills each {name}
 * in the operation's path template from the call's path parameters, through
 * {@link pathParam}. openapi-fetch hands the serializer the whole URL, base
 * URL included, so the base URL is passed through as the caller wrote it and
 * only the operation's own path is filled.
 */
export function pathSerializerFor(
  baseUrl: string,
): (url: string, params: Record<string, unknown> | undefined) => string {
  // openapi-fetch joins the base URL without its trailing slashes.
  let base = baseUrl;
  while (base.endsWith("/")) base = base.slice(0, -1);
  return (url, params) => {
    const prefix = url.startsWith(base) ? base : "";
    return prefix + serializePath(url.slice(prefix.length), params);
  };
}

/**
 * Fills each {name} in an operation's path template through {@link pathParam};
 * a name the call passes no value for is refused, as an empty value is, so no
 * literal "{name}" is ever sent.
 */
export function serializePath(template: string, params: Record<string, unknown> | undefined): string {
  return template.replace(/\{([^{}]+)\}/g, (_match, name: string) => pathParam(name, params?.[name]));
}
