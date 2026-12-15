/**
 * How an object holding a credential renders (basecamp-sdk SPEC.md §9 "Bearer
 * Members Render Redacted"): the secret as `[REDACTED]` under `util.inspect`
 * (and so `console.log` and `%o`), `String()` and `JSON.stringify`. The value
 * itself is held in a `#private` field, which no rendering reaches, so the
 * holder's public accessors still answer it. An unset or empty value renders
 * as it is: whether one is held is not the secret.
 */

/** What a secret renders as. */
export const REDACTED = "[REDACTED]";

/**
 * Node's `util.inspect.custom`, by its registered name, so the SDK imports no
 * Node module and runs as it is in a browser, where nothing reads it.
 */
export const INSPECT = Symbol.for("nodejs.util.inspect.custom");

/** A secret's stand-in: `[REDACTED]` when it is set, else the value as it is. */
export function redactedMember<T>(value: T): T | typeof REDACTED {
  return value === undefined || value === null || value === "" ? value : REDACTED;
}

/** `Name { key: '[REDACTED]', ... }`, the shape util.inspect gives a class instance. */
export function redactedRendering(name: string, members: Record<string, unknown>): string {
  const parts = Object.entries(members).map(([key, value]) =>
    `${key}: ${typeof value === "string" ? `'${value}'` : String(value)}`,
  );
  return parts.length === 0 ? `${name} {}` : `${name} { ${parts.join(", ")} }`;
}

/**
 * `value`, rendering under util.inspect as `name` with `members` in place of
 * its own (each secret already `[REDACTED]`): for a plain result object whose
 * fields callers read. The rendering is a non-enumerable property, so
 * spreading, comparing and JSON-encoding the object are unchanged.
 */
export function withRedactedInspect<T extends object>(value: T, name: string, members: Record<string, unknown>): T {
  Object.defineProperty(value, INSPECT, {
    value: () => redactedRendering(name, members),
    enumerable: false,
  });
  return value;
}
