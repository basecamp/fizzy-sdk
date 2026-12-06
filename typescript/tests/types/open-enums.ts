/**
 * Type-level coverage for open enums. Compiled (never run) by
 * `npm run typecheck` (tests/types/tsconfig.json). The @ts-expect-error lines
 * are the control: if this file were not typechecked, or the unions were closed
 * again, they would stop being errors and tsc would report the unused directive.
 */
import type { components } from "../../src/generated/schema.js";
import type { RawClient } from "../../src/client.js";
import {
  AccessTokenPermission,
  BoardInvolvement,
  BundleEmailFrequency,
  CardStatus,
  ExportStatus,
  UserRole,
  WebhookDeliveryState,
  type Card,
  type User,
} from "../../src/index.js";

type Expect<T extends true> = T;
type Same<A, B> = [A] extends [B] ? ([B] extends [A] ? true : false) : false;
type Includes<U, V> = V extends U ? true : false;
type Schemas = components["schemas"];
// Exclude, not NonNullable: NonNullable is `T & {}`, which folds the known literals
// into `string & {}` and would leave Extract nothing to find.
type Field<S extends keyof Schemas, F extends keyof Schemas[S]> = Exclude<Schemas[S][F], undefined | null>;

// A value Fizzy adds later is assignable on reads.
const unknownStatus: Card["status"] = "archived";
const unknownRole: User["role"] = "guest";

// A known value is still its literal, so an editor completes it.
const knownStatus: Card["status"] = CardStatus.Published;
const knownRole: User["role"] = UserRole.Admin;

// @ts-expect-error a number is not a status
const notAString: Card["status"] = 42;
// @ts-expect-error an unknown key is not a constant
void CardStatus.Archived;

// The raw openapi-fetch client sees an open enum as plain string (wire-paths.ts):
// (string & {}) does not survive openapi-fetch's Readable/Writable mapping.
declare const raw: RawClient;
export async function rawClientReads(): Promise<string[]> {
  const card = (await raw.GET("/cards/{cardNumber}", { params: { path: { cardNumber: 7 } } })).data!;
  const status: string | undefined = card.status;
  const creatorRole: string | undefined = card.creator?.role;
  // The raw result still satisfies the service layer's model, open unions and all.
  const model: Card = card;
  const user = (await raw.GET("/users/{userId}", { params: { path: { userId: "u1" } } })).data!;
  const role: string = user.role;
  const userModel: User = user;
  return [status ?? "", creatorRole ?? "", model.title ?? "", role, userModel.name];
}

export type OpenEnumAssertions = [
  Expect<Same<typeof CardStatus.Published, "published">>,
  Expect<Same<typeof UserRole.System, "system">>,
  Expect<Same<typeof BoardInvolvement.AccessOnly, "access_only">>,
  Expect<Same<typeof ExportStatus.Processing, "processing">>,
  Expect<Same<typeof WebhookDeliveryState.InProgress, "in_progress">>,
  Expect<Same<typeof AccessTokenPermission.Read, "read">>,
  Expect<Same<typeof BundleEmailFrequency.EveryFewHours, "every_few_hours">>,
  // Card.status is the open CardStatus: a known literal survives (a bare string has none), and any string is assignable.
  Expect<Same<Extract<Field<"Card", "status">, "published">, "published">>,
  Expect<Includes<Field<"Card", "status">, "some_future_value">>,
  Expect<Same<Field<"Card", "status">, CardStatus>>,
  // ActivityEventable.status is the open CardStatus: a known literal survives (a bare string has none), and any string is assignable.
  Expect<Same<Extract<Field<"ActivityEventable", "status">, "published">, "published">>,
  Expect<Includes<Field<"ActivityEventable", "status">, "some_future_value">>,
  Expect<Same<Field<"ActivityEventable", "status">, CardStatus>>,
  // NotificationCard.status is the open CardStatus: a known literal survives (a bare string has none), and any string is assignable.
  Expect<Same<Extract<Field<"NotificationCard", "status">, "published">, "published">>,
  Expect<Includes<Field<"NotificationCard", "status">, "some_future_value">>,
  Expect<Same<Field<"NotificationCard", "status">, CardStatus>>,
  // User.role is the open UserRole: a known literal survives (a bare string has none), and any string is assignable.
  Expect<Same<Extract<Field<"User", "role">, "admin">, "admin">>,
  Expect<Includes<Field<"User", "role">, "some_future_value">>,
  Expect<Same<Field<"User", "role">, UserRole>>,
  // BoardAccessUser.role is the open UserRole: a known literal survives (a bare string has none), and any string is assignable.
  Expect<Same<Extract<Field<"BoardAccessUser", "role">, "admin">, "admin">>,
  Expect<Includes<Field<"BoardAccessUser", "role">, "some_future_value">>,
  Expect<Same<Field<"BoardAccessUser", "role">, UserRole>>,
  // BoardAccessUser.involvement is the open BoardInvolvement: a known literal survives (a bare string has none), and any string is assignable.
  Expect<Same<Extract<Field<"BoardAccessUser", "involvement">, "watching">, "watching">>,
  Expect<Includes<Field<"BoardAccessUser", "involvement">, "some_future_value">>,
  Expect<Same<Field<"BoardAccessUser", "involvement">, BoardInvolvement>>,
  // DataExport.status is the open ExportStatus: a known literal survives (a bare string has none), and any string is assignable.
  Expect<Same<Extract<Field<"DataExport", "status">, "completed">, "completed">>,
  Expect<Includes<Field<"DataExport", "status">, "some_future_value">>,
  Expect<Same<Field<"DataExport", "status">, ExportStatus>>,
  // AccountExport.status is the open ExportStatus: a known literal survives (a bare string has none), and any string is assignable.
  Expect<Same<Extract<Field<"AccountExport", "status">, "completed">, "completed">>,
  Expect<Includes<Field<"AccountExport", "status">, "some_future_value">>,
  Expect<Same<Field<"AccountExport", "status">, ExportStatus>>,
  // WebhookDelivery.state is the open WebhookDeliveryState: a known literal survives (a bare string has none), and any string is assignable.
  Expect<Same<Extract<Field<"WebhookDelivery", "state">, "errored">, "errored">>,
  Expect<Includes<Field<"WebhookDelivery", "state">, "some_future_value">>,
  Expect<Same<Field<"WebhookDelivery", "state">, WebhookDeliveryState>>,
  // AccessToken.permission is the open AccessTokenPermission: a known literal survives (a bare string has none), and any string is assignable.
  Expect<Same<Extract<Field<"AccessToken", "permission">, "write">, "write">>,
  Expect<Includes<Field<"AccessToken", "permission">, "some_future_value">>,
  Expect<Same<Field<"AccessToken", "permission">, AccessTokenPermission>>,
  // NotificationSettings.bundle_email_frequency is the open BundleEmailFrequency: a known literal survives (a bare string has none), and any string is assignable.
  Expect<Same<Extract<Field<"NotificationSettings", "bundle_email_frequency">, "daily">, "daily">>,
  Expect<Includes<Field<"NotificationSettings", "bundle_email_frequency">, "some_future_value">>,
  Expect<Same<Field<"NotificationSettings", "bundle_email_frequency">, BundleEmailFrequency>>,
  // Instants stay strings.
  Expect<Same<Schemas["Card"]["created_at"], string>>,
  Expect<Same<Schemas["Notification"]["read_at"], string | undefined>>,
  Expect<Same<Schemas["User"]["created_at"], string>>,
];

export const used = [unknownStatus, unknownRole, knownStatus, knownRole, notAString];
