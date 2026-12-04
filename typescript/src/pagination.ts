/**
 * Pagination types and utilities for the Fizzy SDK.
 *
 * Provides ListResult (an Array subclass with metadata) and pagination options.
 * Fizzy does not emit X-Total-Count headers — totalCount is not available on
 * a ListResult. A single-page read's Page reports it when a response carries
 * one, and null otherwise.
 */

/**
 * Metadata about a paginated list response.
 * Note: Fizzy does not provide a total count header.
 */
export interface ListMeta {
  /** True when results were truncated (by maxItems or page safety cap). */
  readonly truncated: boolean;
}

/**
 * Options for controlling pagination behavior.
 */
export interface PaginationOptions {
  /**
   * Maximum number of items to return across all pages.
   * When undefined or 0, all pages are fetched.
   */
  maxItems?: number;
}

/**
 * An array of results with pagination metadata.
 *
 * Extends Array<T> so it's fully backwards-compatible: works with
 * .forEach(), .map(), spread, .length, indexing, and Array.isArray().
 * Additional metadata is accessible via the `.meta` property.
 */
export class ListResult<T> extends Array<T> {
  readonly meta: ListMeta;

  static get [Symbol.species](): ArrayConstructor {
    return Array;
  }

  constructor(items: T[], meta: ListMeta) {
    super(0);
    if (items.length > 0) {
      this.length = items.length;
      for (let i = 0; i < items.length; i++) {
        this[i] = items[i]!;
      }
    }
    this.meta = meta;
  }
}

/**
 * One page of a Link-paginated list, read by an operation's page sibling
 * (`listPage`, `listColumnCardsPage`, ...). See "Single-page reads" in the
 * repository README.
 *
 * A page read sends exactly one request and never follows `Link: rel="next"`.
 * To read the page after this one, pass `next` back as the sibling's
 * `continuation` option — now, or later from storage: it is a plain string.
 *
 * A Page is frozen, its items included.
 *
 * @example
 * ```ts
 * const first = await client.boards.listPage();
 * save(first.next); // string | null
 * const second = await client.boards.listPage({ continuation: load() ?? undefined });
 * ```
 */
export interface Page<T> {
  /** This page's items, decoded as the walking method decodes them. */
  readonly items: readonly T[];
  /**
   * The continuation for the page after this one: the absolute URL of this
   * response's `Link: rel="next"` target, resolved against the URL the
   * response answered. `null` on the last page. Opaque: persist it as is and
   * hand it back only to the page sibling of the operation that produced it.
   */
  readonly next: string | null;
  /**
   * X-Total-Count as an integer, or `null` when the header is absent or not a
   * non-negative integer. Fizzy sends none today, so expect `null`.
   */
  readonly totalCount: number | null;
  /** `next !== null`. */
  readonly hasNext: boolean;
}

/**
 * The option every page sibling adds to its walking method's options (less
 * `maxItems`: a page read takes no item cap, since trimming a page and then
 * handing out its continuation would skip the trimmed items for good).
 */
export interface PageReadOptions {
  /**
   * A `Page.next` from an earlier call. Absent or empty (`""`) reads the
   * first page. When set, the request is a GET to exactly this URL and the
   * other query options, required ones included, are ignored and need not be
   * given: the continuation carries the query of the read it continues. It
   * must be an absolute URL on the client's configured origin whose path is
   * the one this call's path parameters build (the account's included), or
   * the call fails with a `usage` FizzyError before any request is sent.
   */
  continuation?: string;
}

/**
 * Builds a frozen Page from one response's items and pagination headers.
 */
export function makePage<T>(items: T[], next: string | null, totalCount: number | null): Page<T> {
  return Object.freeze({
    items: Object.freeze([...items]),
    next,
    totalCount,
    hasNext: next !== null,
  });
}

/**
 * Parses X-Total-Count for a page read: the integer, or `null` when the
 * header is absent or not a non-negative integer.
 */
export function parseOptionalTotalCount(response: Response): number | null {
  const header = response.headers.get("X-Total-Count")?.trim();
  if (!header || !/^\d+$/.test(header)) return null;
  const parsed = Number(header);
  return Number.isSafeInteger(parsed) ? parsed : null;
}
