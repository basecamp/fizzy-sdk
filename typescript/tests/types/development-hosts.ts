/**
 * Type-level tests for developmentHttpHosts, compiled by `npm run typecheck`
 * and never run. The option is accepted wherever a base URL is: the client,
 * the default executor and the magic-link flow (whose client spreads its
 * options, so only the type can drop it).
 */
import type { FizzyClientOptions } from "../../src/client.js";
import type { DefaultExecutorOptions } from "../../src/executor.js";
import type { MagicLinkFlowOptions } from "../../src/auth/magic-link.js";

export const client: FizzyClientOptions = { baseUrl: "http://fizzy.test:3006", developmentHttpHosts: ["fizzy.test"] };
export const executor: DefaultExecutorOptions = { baseUrl: "http://fizzy.test:3006", developmentHttpHosts: ["fizzy.test"] };
export const flow: MagicLinkFlowOptions = { baseUrl: "http://fizzy.test:3006", developmentHttpHosts: ["fizzy.test"] };
// @ts-expect-error entries are host names
export const wrong: MagicLinkFlowOptions = { developmentHttpHosts: [42] };
