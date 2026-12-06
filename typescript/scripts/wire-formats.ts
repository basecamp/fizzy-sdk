/**
 * The wire formats this generator maps, and a refusal for the ones it does not.
 *
 * openapi.json marks each Fizzy instant `format: date-time`
 * (spec/fizzy-traits.smithy `wireFormat`, projected by spec/smithy-bare-arrays
 * WireFormatSchemaMapper). The TypeScript SDK keeps an instant as the ISO 8601
 * string the server sent, so `date-time` needs no mapping beyond the doc hint
 * generate-services.ts writes.
 *
 * The trait has two more values, `date` (`format: date`) and
 * `date-or-date-time` (no format, `x-fizzy-date-or-date-time: true`). Fizzy
 * renders neither today. basecamp-sdk maps them (its calendar-date validation
 * for request dates); this SDK has no counterpart yet, so the generator refuses
 * either rather than emit a plain string a later reader would take for a
 * decision.
 */

export const DATE_OR_DATE_TIME = "x-fizzy-date-or-date-time";

const DATE_REFUSAL =
  "format: date has no TypeScript mapping yet; port basecamp-sdk's CalendarDate when Fizzy renders one";
const DATE_OR_DATE_TIME_REFUSAL =
  `${DATE_OR_DATE_TIME} has no TypeScript mapping yet; port basecamp-sdk's date-or-date-time handling when Fizzy renders one`;

function pointerToken(key: string): string {
  return key.replace(/~/g, "~0").replace(/\//g, "~1");
}

/** Every unmapped wire format in the document, as "<JSON pointer>: <why>". */
export function unmappedFormats(doc: unknown): string[] {
  const found: string[] = [];
  const walk = (node: unknown, at: string): void => {
    if (Array.isArray(node)) {
      node.forEach((item, i) => walk(item, `${at}/${i}`));
      return;
    }
    if (typeof node !== "object" || node === null) return;
    const o = node as Record<string, unknown>;
    if (o.format === "date") found.push(`${at || "/"}: ${DATE_REFUSAL}`);
    if (DATE_OR_DATE_TIME in o) found.push(`${at || "/"}: ${DATE_OR_DATE_TIME_REFUSAL}`);
    for (const [k, v] of Object.entries(o)) walk(v, `${at}/${pointerToken(k)}`);
  };
  walk(doc, "");
  return found;
}

/** Throws, naming every location, when the document carries a format this generator cannot map. */
export function refuseUnmappedFormats(doc: unknown): void {
  const found = unmappedFormats(doc);
  if (found.length > 0) {
    throw new Error(`openapi.json carries ${found.length} unmapped wire format(s):\n  ${found.join("\n  ")}`);
  }
}
