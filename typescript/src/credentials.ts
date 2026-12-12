/**
 * Running an auth strategy on a request's headers, refusing any value it
 * writes that Headers cannot carry without quoting that value (fizzy #269).
 * Shared by the client's auth middleware, its walk pages and the default
 * executor.
 */

import { FizzyError } from "./errors.js";
import type { AuthStrategy } from "./auth-strategy.js";

/** The headers the auth strategy owns: a request's own value never replaces them. */
export const CREDENTIAL_HEADERS: ReadonlySet<string> = new Set(["authorization", "cookie"]);

/**
 * Refuses a header value Headers cannot carry without the value. Headers refuses
 * CR, LF or NUL with a TypeError that quotes the whole value, and a credential is
 * exactly what is written here, so the value is tried on a scratch Headers first
 * and refused as an `auth_required` error that names no value and keeps no cause.
 * An invalid name is left to Headers' own error, which quotes only the name.
 */
export function assertSendable(name: string, value: string): void {
  const scratch = new Headers();
  scratch.set(name, "");
  try {
    scratch.set(name, value);
  } catch {
    throw new FizzyError("auth_required", "auth strategy set a header that is not a valid header value");
  }
}

/**
 * The Headers an auth strategy writes into. Its own `set` and `append` refuse a
 * value Headers cannot carry without the value, and since the strategy holds this
 * object and nothing else (a `forEach` callback's third argument and `valueOf()`
 * are this object too), every write the strategy makes is judged.
 */
class CredentialHeaders extends Headers {
  constructor(init: Headers, written?: Set<string>) {
    super(init);
    const { set, append } = Headers.prototype;
    Object.defineProperties(this, {
      set: {
        value: (name: string, value: string) => {
          assertSendable(name, value);
          set.call(this, name, value);
          written?.add(name.toLowerCase());
        },
      },
      append: {
        value: (name: string, value: string) => {
          assertSendable(name, value);
          append.call(this, name, value);
          written?.add(name.toLowerCase());
        },
      },
    });
  }
}

/**
 * Runs the auth strategy on a request's headers. The strategy writes into a
 * CredentialHeaders copy, and what it leaves there is copied back. Only its header
 * writes are judged: anything else the strategy throws, such as a token provider's
 * failed fetch, reaches the caller as it was.
 *
 * `credentialNames`, when given, collects the (lower-cased) name of every
 * header the strategy writes: the ETag store keys its entries on each of them
 * (basecamp-sdk SPEC §17 "Cache Key"), whatever the strategy authenticates with.
 */
export async function authenticate(
  authStrategy: AuthStrategy,
  headers: Headers,
  credentialNames?: Set<string>,
): Promise<void> {
  const written = new CredentialHeaders(headers, credentialNames);
  await authStrategy.authenticate(written);
  // Collected first: deleting while iterating a Headers skips entries.
  for (const name of Array.from(headers.keys())) {
    if (!written.has(name)) headers.delete(name);
  }
  for (const [name, value] of written) headers.set(name, value);
}
