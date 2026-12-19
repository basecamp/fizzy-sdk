/**
 * Fizzy TypeScript SDK
 *
 * Type-safe client for the Fizzy API.
 *
 * @example
 * ```ts
 * import { createFizzyClient } from "@37signals/fizzy";
 *
 * const client = createFizzyClient({
 *   accessToken: process.env.FIZZY_TOKEN!,
 * });
 *
 * // High-level service methods
 * const boards = await client.boards.list();
 * const card = await client.cards.create(boardId, {
 *   title: "Ship the feature",
 * });
 *
 * // Or use low-level typed API calls
 * const { data, error } = await client.GET("/boards.json");
 *
 * if (data) {
 *   console.log(data.map(b => b.name));
 * }
 * ```
 *
 * @packageDocumentation
 */

// Main client factory
export {
  createFizzyClient,
  VERSION,
  API_VERSION,
  type FizzyClient,
  type FizzyClientOptions,
  type TokenProvider,
  type RawClient,
} from "./client.js";

// Authentication strategies
export { type AuthStrategy, BearerAuth, bearerAuth } from "./auth-strategy.js";
export { CookieAuth, cookieAuth, type CookieProvider } from "./auth/cookie-auth.js";
export { MagicLinkFlow, type MagicLinkFlowOptions, type MagicLinkRequestResult, type MagicLinkRedeemResult } from "./auth/magic-link.js";

// Pagination helpers
export { fetchAllPages, paginateAll } from "./client.js";

// URL resolution (client.resolveUrl)
export type {
  ResolvedUrl,
  ResolvedResource,
  ResolvedOtherAccount,
  ResolvedUnrecognized,
  ResolvedForeign,
  ResolvedInvalid,
  ResolveUrlOptions,
  ResourceKind,
  ResourceParam,
  ResourceReads,
} from "./resolve-url.js";

// Per-call request options
export { requestOptionsFor, type RequestOptions } from "./request-options.js";

// Request executor (the seam above the SDK's auth, retry and cache loop)
export {
  defaultExecutor,
  isNotModified,
  markNotModified,
  retryPolicyFor,
  CacheMissError,
  TimeoutError,
  type DefaultExecutorOptions,
  type ExecutorRequest,
  type ExecutorRequestBody,
  type RequestBody,
  type RequestBodySource,
  type RequestExecutor,
  type RetryPolicy,
} from "./executor.js";

// Pagination types and utilities
export { ListResult, type ListMeta, type PaginationOptions, type Page, type PageReadOptions } from "./pagination.js";
export { parseNextLink, resolveURL, isSameOrigin } from "./pagination-utils.js";

// Errors
export {
  FizzyError,
  OutcomeUnknownError,
  Errors,
  errorFromResponse,
  isFizzyError,
  isErrorCode,
  type ErrorCode,
  type FizzyErrorOptions,
} from "./errors.js";

// Hooks
export {
  chainHooks,
  consoleHooks,
  noopHooks,
  safeInvoke,
  type FizzyHooks,
  type OperationInfo,
  type RequestInfo,
  type RequestResult,
  type OperationResult,
  type ConsoleHooksOptions,
} from "./hooks.js";

// =============================================================================
// Services - Generated from OpenAPI spec (spec-driven)
// =============================================================================

// Base service (for extending)
export { BaseService, type FetchResponse } from "./services/base.js";

// Identity service
export {
  IdentityService,
  type Identity,
} from "./generated/services/identity.js";

// Core services
export {
  BoardsService,
  type Board,
  type CreateBoardRequest,
  type UpdateBoardRequest,
} from "./generated/services/boards.js";

export {
  ColumnsService,
  type Column,
  type CreateColumnRequest,
  type UpdateColumnRequest,
} from "./generated/services/columns.js";

export {
  CardsService,
  type Card,
  type CreateCardRequest,
  type UpdateCardRequest,
  type MoveCardRequest,
  type AssignCardRequest,
  type TagCardRequest,
  type ListActivitiesPageActivitiesOptions,
  type ListPageCardsOptions,
  type SearchCardsPageSearchcardsOptions,
} from "./generated/services/cards.js";

export {
  CommentsService,
  type Comment,
  type CreateCommentRequest,
  type UpdateCommentRequest,
} from "./generated/services/comments.js";

export {
  StepsService,
  type Step,
  type CreateStepRequest,
  type UpdateStepRequest,
} from "./generated/services/steps.js";

export {
  ReactionsService,
  type Reaction,
  type CreateCardReactionRequest,
  type CreateCommentReactionRequest,
} from "./generated/services/reactions.js";

export {
  NotificationsService,
  type Notification,
} from "./generated/services/notifications.js";

export {
  TagsService,
  type Tag,
} from "./generated/services/tags.js";

export {
  UsersService,
  type User,
  type UpdateUserRequest,
} from "./generated/services/users.js";

export {
  PinsService,
} from "./generated/services/pins.js";

export {
  type DirectUpload,
  type CreateDirectUploadRequest,
} from "./generated/services/uploads.js";

// The generated UploadsService plus the one-call upload composite (README "Uploads")
export {
  UploadsService,
  UploadedFile,
  UPLOAD_HINTS,
  contentTypeForFilename,
  type UploadOptions,
  type UploadSource,
  type UploadStreamSource,
} from "./services/uploads-extensions.js";

// Webhooks management service
export {
  WebhooksService,
  type Webhook,
  type CreateWebhookRequest,
  type UpdateWebhookRequest,
} from "./generated/services/webhooks.js";

// Sessions service
export {
  SessionsService,
  type CreateSessionRequest,
  type RedeemMagicLinkRequest,
  type CompleteSignupRequest,
} from "./generated/services/sessions.js";

// Devices service
export {
  DevicesService,
  type RegisterDeviceRequest,
} from "./generated/services/devices.js";

// Miscellaneous service (access tokens, account/board settings, entropy, etc.)
export {
  MiscellaneousService,
  type CreateAccessTokenRequest,
  type UpdateAccountEntropyRequest,
  type UpdateJoinCodeRequest,
  type UpdateAccountSettingsRequest,
  type UpdateBoardEntropyRequest,
  type UpdateBoardInvolvementRequest,
  type UpdateNotificationSettingsRequest,
  type CreatePushSubscriptionRequest,
  type UpdateUserRoleRequest,
} from "./generated/services/miscellaneous.js";

// =============================================================================
// Webhook Receiving Infrastructure (hand-written, framework-agnostic)
// =============================================================================

export {
  WebhookReceiver,
  WebhookVerificationError,
  type WebhookEvent,
  type WebhookEventHandler,
  type WebhookMiddleware,
  type WebhookReceiverOptions,
  type HeaderAccessor,
} from "./webhooks/handler.js";
export { verifyWebhookSignature, signWebhookPayload } from "./webhooks/verify.js";

// =============================================================================
// Cache
// =============================================================================

export { ETagCache, type ETagCacheOptions } from "./cache/etag-cache.js";
export { CACHE_POLICY, type CachePolicy, type Observed, type ObservedPages } from "./cache/cache-policy.js";
// Read-your-writes tokens (basecamp-sdk SPEC §13): the freshness mode's key
// and its error, and the jar's handle type (client.freshAfter).
export {
  FRESHNESS_MODE,
  NotConfirmedError,
  type FreshnessMode,
  type Freshness,
  type FreshAfterJar,
} from "./fresh-after.js";

// =============================================================================
// Resilience
// =============================================================================

export {
  CircuitBreaker,
  type CircuitBreakerOptions,
  Bulkhead,
  type BulkheadOptions,
  RateLimiter,
  type RateLimiterOptions,
  type ResilienceConfig,
  createResilienceComponents,
  resilienceHooks,
} from "./resilience/index.js";

// =============================================================================
// Gating hooks (circuit breaker, rate limiter integration)
// =============================================================================

export {
  gatingHooks,
  type GatingHooks,
} from "./hooks/gating.js";

// =============================================================================
// OpenTelemetry hooks
// =============================================================================

export {
  otelHooks,
  type OtelHooksOptions,
} from "./hooks/otel.js";

// =============================================================================
// Security Utilities
// =============================================================================

export {
  redactHeaders,
  redactHeadersRecord,
} from "./security.js";

// Re-export generated types
export type { paths } from "./generated/schema.js";

// The operation map the raw client is typed with: `paths` with open enums as plain string (see wire-paths.ts).
export type { WirePaths, WidenOpenEnums } from "./wire-paths.js";

// Open enums: each name is both a value object of the known values
// (`CardStatus.Published === "published"`) and the type of the field, which
// admits any string so a value Fizzy adds later still reads and re-sends.
export {
  AccessTokenPermission,
  BoardInvolvement,
  BundleEmailFrequency,
  CardStatus,
  ExportStatus,
  UserRole,
  WebhookDeliveryState,
} from "./generated/enums.js";
