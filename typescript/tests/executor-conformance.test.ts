/**
 * runExecutorConformance: the default executor passes every case, and an
 * executor that breaks one promise fails that case by name. Ported from
 * basecamp-sdk's tests of the same suite. basecamp-sdk checks the notModified
 * flag inside its revalidation case; here it is a case of its own,
 * `not-modified`, appended after the others, then `not-modified-cache-only`
 * and `not-modified-network-only` after it. `redirected-read-whole` is built
 * on an API read rather than a download's first hop: Fizzy has no download flow.
 */
import { describe, it, expect } from "vitest";
import { CACHE_POLICY, CacheMissError, FizzyError, createFizzyClient, defaultExecutor, isNotModified, markNotModified, type RequestExecutor } from "../src/index.js";
import {
  runExecutorConformance,
  EXECUTOR_CONFORMANCE_CASES,
  EXECUTOR_CONFORMANCE_CASE_TIMEOUT_MS,
  type ExecutorConformanceCaseName,
} from "../src/executor-conformance/index.js";

const base = defaultExecutor({ accessToken: "tok" });

const board = JSON.stringify({ id: "1", name: "B", all_access: true, created_at: "2025-01-01T00:00:00Z", url: "x" });

describe("runExecutorConformance", () => {
  it("the default executor passes all fifteen cases", async () => {
    const report = await runExecutorConformance(base);
    expect(report.cases.map((c) => c.name)).toEqual([...EXECUTOR_CONFORMANCE_CASES]);
    expect(report.cases.filter((c) => !c.passed)).toEqual([]);
    expect(report.passed).toHaveLength(15);
  }, 120_000);

  it("runs the cases in order, the three redirect and store cases among them", () => {
    expect([...EXECUTOR_CONFORMANCE_CASES]).toEqual([
      "sends-as-given",
      "statuses-pass-through",
      "non-idempotent-once",
      "write-redirect-not-followed",
      "cache-miss",
      "revalidation",
      "error-keeps-stored",
      "redirected-read-whole",
      "streaming-body",
      "cancellation",
      "errors-pass-through",
      "not-modified",
      "not-modified-cache-only",
      "not-modified-network-only",
      "read-your-writes",
    ]);
  });

  describe("write-redirect-not-followed, error-keeps-stored, redirected-read-whole", () => {
    const STORED_PATH = "/1/boards/9";
    const READ_PATH = "/999/boards/redirected";

    it("an executor that follows a write's redirect fails write-redirect-not-followed", async () => {
      const report = await runExecutorConformance(followsRedirects, { only: ["write-redirect-not-followed"] });
      expect(report.failed).toEqual(["write-redirect-not-followed"]);
      const failures = report.cases[0]?.detail?.split("\n") ?? [];
      expect(failures.some((f) => f.startsWith("PUT answered 302") && f.includes("was followed")), report.cases[0]?.detail).toBe(true);
      expect(failures.some((f) => f.startsWith("POST answered 307") && f.includes("was followed")), report.cases[0]?.detail).toBe(true);
      expect(failures.some((f) => f.startsWith("client:") && f.includes("was followed")), report.cases[0]?.detail).toBe(true);
    });

    it("an executor that rejects a write's redirect with an error other than the SDK's api_error carrying it fails", async () => {
      const throwing: RequestExecutor = async (r) => {
        const response = await followsRedirectsOnce(r);
        if (r.method !== "GET" && response.status >= 300 && response.status <= 399) throw new Error(`HTTP ${response.status}`);
        return response;
      };
      const report = await runExecutorConformance(throwing, { only: ["write-redirect-not-followed"] });
      expect(report.failed).toEqual(["write-redirect-not-followed"]);
      expect(report.cases[0]?.detail).toBe([
        "PUT answered 302: executor threw Error: HTTP 302 instead of returning the 302",
        "POST answered 307: executor threw Error: HTTP 307 instead of returning the 307",
        "client: a board update answered 302 threw Error: HTTP 302, not api_error 302",
      ].join("\n"));
    });

    it("an executor that rejects a write's redirect with the SDK's api_error carrying its status passes", async () => {
      const rejecting: RequestExecutor = async (r) => {
        const response = await followsRedirectsOnce(r);
        if (r.method !== "GET" && response.status >= 300 && response.status <= 399) {
          throw new FizzyError("api_error", "not followed", {
            httpStatus: response.status,
            requestId: response.headers.get("X-Request-Id") ?? undefined,
          });
        }
        return response;
      };
      expect((await runExecutorConformance(rejecting, { only: ["write-redirect-not-followed"] })).failed).toEqual([]);
    });

    it("an executor that returns a write's 3xx without its X-Request-Id fails, direct and through the client", async () => {
      const stripping: RequestExecutor = async (r) => {
        const response = await followsRedirectsOnce(r);
        if (r.method === "GET" || response.status < 300 || response.status > 399) return response;
        const headers = new Headers(response.headers);
        headers.delete("X-Request-Id");
        await response.arrayBuffer();
        return new Response(null, { status: response.status, headers });
      };
      const report = await runExecutorConformance(stripping, { only: ["write-redirect-not-followed"] });
      expect(report.failed).toEqual(["write-redirect-not-followed"]);
      expect(report.cases[0]?.detail).toBe([
        "PUT answered 302: the returned 302 carries X-Request-Id none, not the server's req-302",
        "POST answered 307: the returned 307 carries X-Request-Id none, not the server's req-307",
        "client: the api_error 302 carries request id none, not the server's req-302",
      ].join("\n"));
    });

    it("an executor that rejects a write's redirect with api_error but no request id fails", async () => {
      const rejecting: RequestExecutor = async (r) => {
        const response = await followsRedirectsOnce(r);
        if (r.method !== "GET" && response.status >= 300 && response.status <= 399) {
          throw new FizzyError("api_error", "not followed", { httpStatus: response.status });
        }
        return response;
      };
      const report = await runExecutorConformance(rejecting, { only: ["write-redirect-not-followed"] });
      expect(report.failed).toEqual(["write-redirect-not-followed"]);
      expect(report.cases[0]?.detail).toBe([
        "PUT answered 302: the api_error carries request id none, not the server's req-302",
        "POST answered 307: the api_error carries request id none, not the server's req-307",
        "client: the api_error 302 carries request id none, not the server's req-302",
      ].join("\n"));
    });

    it("an executor that returns a write's 3xx unfollowed passes", async () => {
      expect((await runExecutorConformance(followsRedirectsOnce, { only: ["write-redirect-not-followed"] })).failed).toEqual([]);
    });

    it("the default executor rejects a write's redirect with api_error carrying its status, sending nothing to its Location", async () => {
      const outcomes: string[] = [];
      const recording: RequestExecutor = async (r) => {
        try {
          const response = await base(r);
          outcomes.push(`${r.method} resolved ${response.status}`);
          return response;
        } catch (error) {
          outcomes.push(`${r.method} rejected ${error instanceof FizzyError ? `${error.code} ${error.httpStatus}` : String(error)}`);
          throw error;
        }
      };
      expect((await runExecutorConformance(recording, { only: ["write-redirect-not-followed"] })).failed).toEqual([]);
      expect(outcomes).toEqual(["PUT rejected api_error 302", "POST rejected api_error 307", "PATCH rejected api_error 302"]);
    });

    it("a storing executor passes from its store", async () => {
      const storing = storingExecutor("keepsWhatTheOriginSent");
      const report = await runExecutorConformance(storing.executor, {
        only: ["write-redirect-not-followed", "error-keeps-stored", "redirected-read-whole"],
      });
      expect(report.cases.filter((c) => !c.passed)).toEqual([]);
      expect(report.passed).toEqual(["write-redirect-not-followed", "error-keeps-stored", "redirected-read-whole"]);
      // The cache-only reads before and after each 5xx came from the store.
      expect(storing.storeAnswers(STORED_PATH)).toBe(3);
      // Reads 2 and 3 were the stored 302.
      expect(storing.storeAnswers(READ_PATH)).toBe(2);
    }, 30_000);

    it("the default executor passes redirected-read-whole by following the redirect to the target's 200", async () => {
      const statuses: number[] = [];
      const recording: RequestExecutor = async (r) => {
        const response = await base(r);
        statuses.push(response.status);
        return response;
      };
      expect((await runExecutorConformance(recording, { only: ["redirected-read-whole"] })).failed).toEqual([]);
      expect(statuses).toEqual([200, 200, 200]);
    });

    it("an executor that stores a 5xx fails error-keeps-stored", async () => {
      const report = await runExecutorConformance(storingExecutor("storesEveryStatus").executor, { only: ["error-keeps-stored"] });
      expect(report.failed).toEqual(["error-keeps-stored"]);
      expect(report.cases[0]?.detail).toBe([
        "503: the cache-only read after it surfaced api_error (HTTP 503): the 503 replaced the stored copy",
        "500: the cache-only read after it surfaced api_error (HTTP 500): the 500 replaced the stored copy",
      ].join("\n"));
    }, 30_000);

    it("an executor that drops its entry on a 5xx fails error-keeps-stored", async () => {
      const report = await runExecutorConformance(storingExecutor("dropsOnError").executor, { only: ["error-keeps-stored"] });
      expect(report.failed).toEqual(["error-keeps-stored"]);
      expect(report.cases[0]?.detail).toBe([
        "503: the cache-only read after it missed: the 503 removed the stored copy, which a 5xx leaves alone",
        "500: the cache-only read after it missed: the 500 removed the stored copy, which a 5xx leaves alone",
      ].join("\n"));
    }, 30_000);

    describe("under an executor that retries a read's 5xx with real waits", () => {
      it("the budget is 60 s by default", () => {
        expect(EXECUTOR_CONFORMANCE_CASE_TIMEOUT_MS).toBe(60_000);
      });

      it("a storing executor passes every case it passes bare, error-keeps-stored from its store, within the default budget", async () => {
        const bare = await runExecutorConformance(storingExecutor("keepsWhatTheOriginSent").executor);
        expect(bare.passed).toContain("error-keeps-stored");
        const storing = storingExecutor("keepsWhatTheOriginSent");
        const slow = slowRetrying(storing.executor);
        // No caseTimeoutMs: the default budget.
        const report = await runExecutorConformance(slow.executor);
        await slow.settled();
        expect(report.passed).toEqual(bare.passed);
        expect(report.failed).toEqual(bare.failed);
        // The hit path: every cache-only read in the case came from the store.
        expect(storing.storeAnswers(STORED_PATH)).toBe(3);
        // 1 first read + 4 sends of each of the 503 and the 500 (and the 3 cache-only reads).
        expect(slow.attemptsAt(STORED_PATH)).toBeGreaterThanOrEqual(9);
        expect(slow.resendsAt(STORED_PATH)).toBe(6);
      }, 60_000);

      for (const [mode, detail] of [
        ["storesEveryStatus", "the 503 replaced the stored copy"],
        ["dropsOnError", "the 503 removed the stored copy"],
      ] as const) {
        it(`an executor that ${mode === "storesEveryStatus" ? "stores a 5xx" : "drops its entry on a 5xx"} still fails error-keeps-stored, as it does bare`, async () => {
          const bare = await runExecutorConformance(storingExecutor(mode).executor, { only: ["error-keeps-stored"] });
          const slow = slowRetrying(storingExecutor(mode).executor);
          const report = await runExecutorConformance(slow.executor, { only: ["error-keeps-stored"] });
          await slow.settled();
          expect(report.failed).toEqual(["error-keeps-stored"]);
          expect(report.cases[0]?.detail).toBe(bare.cases[0]?.detail);
          expect(report.cases[0]?.detail).toContain(detail);
          // At least the 503's and the 500's three each (a stored 5xx answering a cache-only read is resent too).
          expect(slow.resendsAt(STORED_PATH)).toBeGreaterThanOrEqual(6);
        }, 30_000);
      }

      it("statuses-pass-through and non-idempotent-once pass, their client reads of a 500 and 503 resent", async () => {
        const only = ["statuses-pass-through", "non-idempotent-once"] as const;
        const bare = await runExecutorConformance(followsRedirectsOnce, { only });
        expect(bare.failed).toEqual([]);
        const slow = slowRetrying(followsRedirectsOnce);
        const report = await runExecutorConformance(slow.executor, { only });
        await slow.settled();
        expect(report.cases.filter((c) => !c.passed)).toEqual([]);
        // The 500 and 503 of statuses-pass-through and the 503 of non-idempotent-once, three resends each.
        expect(slow.resendsAt("/999/boards/1")).toBe(9);
      }, 30_000);

      it("fails error-keeps-stored on the budget when the budget is shorter than its waits", async () => {
        // Each failing read waits 100 + 200 + 400 ms; the case reads two.
        const slow = slowRetrying(storingExecutor("keepsWhatTheOriginSent").executor);
        const report = await runExecutorConformance(slow.executor, { only: ["error-keeps-stored"], caseTimeoutMs: 500 });
        // The case runs on past its verdict; let its retries finish before the next test.
        await slow.settled();
        expect(report.failed).toEqual(["error-keeps-stored"]);
        expect(report.cases[0]?.detail).toBe("the case did not finish within 500ms");
      }, 30_000);
    });

    it("an executor whose cache-only hit carries the right name in another body fails error-keeps-stored", async () => {
      // Re-serializes what it stored: the decoded board is the same, the bytes are not.
      const inner = storingExecutor("keepsWhatTheOriginSent").executor;
      const reserializing: RequestExecutor = async (r) => {
        const response = await inner(r);
        const cacheOnly = r.requestOptions.values?.[CACHE_POLICY] === "cache-only";
        if (!cacheOnly || !r.url.endsWith(STORED_PATH)) return response;
        return new Response(JSON.stringify(await response.json()), { status: response.status, headers: response.headers });
      };
      const report = await runExecutorConformance(reserializing, { only: ["error-keeps-stored"] });
      expect(report.failed).toEqual(["error-keeps-stored"]);
      const lines = report.cases[0]?.detail?.split("\n") ?? [];
      expect(lines.map((l) => l.replace(/ came back with .*, not/, " came back with …, not"))).toEqual([
        "the cache-only read after the first read came back with …, not the stored body the server sent",
        "503: the cache-only read after it came back with …, not the stored body the server sent",
        "500: the cache-only read after it came back with …, not the stored body the server sent",
      ]);
    });

    it("an executor that keeps a redirect as an empty 200 fails redirected-read-whole", async () => {
      const report = await runExecutorConformance(storingExecutor("keepsRedirectsAs200").executor, { only: ["redirected-read-whole"] });
      expect(report.failed).toEqual(["redirected-read-whole"]);
      expect(report.cases[0]?.detail).toBe([
        "read 2: returned 200 with 0 bytes that are not the target's body; a redirect's empty body kept as a 200 is handed to the caller as the read's answer",
        "read 3: returned 200 with 0 bytes that are not the target's body; a redirect's empty body kept as a 200 is handed to the caller as the read's answer",
      ].join("\n"));
    });

    it("an executor that answers the read with another body as a 200 fails redirected-read-whole", async () => {
      const rewriting: RequestExecutor = async (r) => {
        const response = await base(r);
        if (!r.url.endsWith(READ_PATH)) return response;
        await response.arrayBuffer();
        return new Response('{"id":"target"}', { status: 200, headers: { "Content-Type": "application/json" } });
      };
      const report = await runExecutorConformance(rewriting, { only: ["redirected-read-whole"] });
      expect(report.failed).toEqual(["redirected-read-whole"]);
      expect(report.cases[0]?.detail).toBe([1, 2, 3].map((n) =>
        `read ${n}: returned 200 with 15 bytes that are not the target's body; a redirect's empty body kept as a 200 is handed to the caller as the read's answer`).join("\n"));
    });

    for (const [label, status, location] of [
      ["a 302 whose Location is another path", 302, "/elsewhere/999/boards/target"],
      ["a 307 with the right Location", 307, "/999/boards/target?sig=conformance"],
      ["a 302 whose Location drops the query", 302, "/999/boards/target"],
    ] as const) {
      it(`an executor that answers the read with ${label} fails redirected-read-whole`, async () => {
        const rewriting: RequestExecutor = async (r) => {
          const response = await followsRedirectsOnce(r);
          if (!r.url.endsWith(READ_PATH)) return response;
          await response.arrayBuffer();
          return new Response(null, { status, headers: { Location: location } });
        };
        const report = await runExecutorConformance(rewriting, { only: ["redirected-read-whole"] });
        expect(report.failed).toEqual(["redirected-read-whole"]);
        expect(report.cases[0]?.detail).toBe([1, 2, 3].map((n) =>
          `read ${n}: returned ${status} with Location ${location}, not the redirect the server sent`).join("\n"));
      });
    }

    it("an executor that answers the read with a Location that adds userinfo fails redirected-read-whole", async () => {
      let location = "";
      const rewriting: RequestExecutor = async (r) => {
        const response = await followsRedirectsOnce(r);
        if (!r.url.endsWith(READ_PATH)) return response;
        await response.arrayBuffer();
        const target = new URL("/999/boards/target?sig=conformance", r.url);
        target.username = "user";
        location = target.href;
        return new Response(null, { status: 302, headers: { Location: location } });
      };
      const report = await runExecutorConformance(rewriting, { only: ["redirected-read-whole"] });
      expect(report.failed).toEqual(["redirected-read-whole"]);
      expect(location).toMatch(/^http:\/\/user@127\.0\.0\.1:\d+\/999\/boards\/target\?sig=conformance$/);
      expect(report.cases[0]?.detail).toBe([1, 2, 3].map((n) =>
        `read ${n}: returned 302 with Location ${location}, not the redirect the server sent`).join("\n"));
    });

    it("the redirected read's probe is the request the client's boards.get hands an executor", async () => {
      const seen: Array<Parameters<RequestExecutor>[0]> = [];
      const recording = (inner: RequestExecutor): RequestExecutor => async (r) => {
        seen.push(r);
        return inner(r);
      };
      await runExecutorConformance(recording(followsRedirectsOnce), { only: ["redirected-read-whole"] });
      const probe = seen[0]!;
      const recorded: Array<Parameters<RequestExecutor>[0]> = [];
      const origin = new URL(probe.url).origin;
      const client = createFizzyClient({
        baseUrl: `${origin}/999`,
        executor: async (r) => {
          recorded.push(r);
          return new Response(null, { status: 404 });
        },
      });
      await client.boards.get("redirected").catch(() => undefined);
      const real = recorded[0]!;
      const shape = (r: Parameters<RequestExecutor>[0]) => ({
        operation: r.operation,
        method: r.method,
        url: r.url,
        headerNames: [...r.headers.keys()].sort(),
        body: r.body,
        idempotent: r.idempotent,
        retryPolicy: r.retryPolicy,
        requestOptions: { ...r.requestOptions },
        signal: r.signal instanceof AbortSignal,
      });
      expect(shape(probe)).toEqual(shape(real));
    });

    it("the default executor holds no store: its cache-only reads miss before and after each 5xx", async () => {
      // defaultExecutor keeps no ETag cache, and a client refuses enableCache
      // with an executor, so there is no SDK store to check here.
      const report = await runExecutorConformance(base, { only: ["error-keeps-stored"] });
      expect(report.cases.filter((c) => !c.passed)).toEqual([]);
    }, 30_000);
  });

  it("errors-pass-through comes after cancellation and checks the SDK, never calling the given executor", async () => {
    expect(EXECUTOR_CONFORMANCE_CASES.slice(-6, -4)).toEqual(["cancellation", "errors-pass-through"]);
    let calls = 0;
    const counted: RequestExecutor = (r) => { calls++; return base(r); };
    const report = await runExecutorConformance(counted, { only: ["errors-pass-through"] });
    expect(report.failed).toEqual([]);
    expect(calls).toBe(0);
  });

  describe("revalidation (the first half: two reads both get the body)", () => {
    it("a pass-through executor that sends no validators passes", async () => {
      const passThrough: RequestExecutor = (r) => base(r);
      expect((await runExecutorConformance(passThrough, { only: ["revalidation"] })).failed).toEqual([]);
    });

    /** Sends If-None-Match from its own store; resolves the 304 to the stored 200 unless `raw`. */
    const caching = (raw: boolean): RequestExecutor => {
      const store = new Map<string, { etag: string; body: string }>();
      return async (r) => {
        const entry = store.get(r.url);
        const headers = new Headers(r.headers);
        if (entry) headers.set("If-None-Match", entry.etag);
        const response = await base({ ...r, headers });
        if (response.status === 304 && entry && !raw) {
          return new Response(entry.body, { status: 200, headers: { "Content-Type": "application/json", ETag: entry.etag } });
        }
        const etag = response.headers.get("ETag");
        if (response.ok && etag) {
          const body = await response.text();
          store.set(r.url, { etag, body });
          return new Response(body, { status: response.status, headers: response.headers });
        }
        return response;
      };
    };

    it("a caching executor that resolves its 304 to the stored 200 passes", async () => {
      expect((await runExecutorConformance(caching(false), { only: ["revalidation"] })).failed).toEqual([]);
    });

    it("a caching executor that hands back the raw 304 fails, as api_error", async () => {
      const report = await runExecutorConformance(caching(true), { only: ["revalidation"] });
      expect(report.failed).toEqual(["revalidation"]);
      expect(report.cases[0]?.detail).toMatch(/second read failed with api_error \(http 304\)/);
    });
  });

  describe("not-modified (an executor's markNotModified must mean a revalidation)", () => {
    /** Sends If-None-Match from its own store and resolves the 304 to the stored 200, marked when `flag`. */
    const caching = (flag: boolean) => {
      let revalidated = 0;
      const store = new Map<string, { etag: string; body: string }>();
      const executor: RequestExecutor = async (r) => {
        const entry = r.method === "GET" ? store.get(r.url) : undefined;
        const headers = new Headers(r.headers);
        if (entry) headers.set("If-None-Match", entry.etag);
        const response = await base({ ...r, headers });
        if (response.status === 304 && entry) {
          revalidated++;
          const stored = new Response(entry.body, { status: 200, headers: { "Content-Type": "application/json", ETag: entry.etag } });
          return flag ? markNotModified(stored) : stored;
        }
        const etag = response.headers.get("ETag");
        if (r.method === "GET" && response.ok && etag) {
          const body = await response.text();
          store.set(r.url, { etag, body });
          return new Response(body, { status: response.status, headers: response.headers });
        }
        return response;
      };
      return { executor, revalidated: () => revalidated };
    };

    /** An executor's flag on each execute, as the case saw it. */
    const flagged = (inner: RequestExecutor) => {
      const flags: boolean[] = [];
      const executor: RequestExecutor = async (r) => {
        const response = await inner(r);
        flags.push(isNotModified(response));
        return response;
      };
      return { flags, executor };
    };

    it("comes after errors-pass-through", () => {
      expect(EXECUTOR_CONFORMANCE_CASES.at(-4)).toBe("not-modified");
    });

    it("the default executor passes and flags nothing: it holds no cache", async () => {
      const t = flagged(base);
      expect((await runExecutorConformance(t.executor, { only: ["not-modified"] })).failed).toEqual([]);
      expect(t.flags).toEqual([false, false]);
    });

    it("a caching executor that flags its revalidated 200 passes, and its second probe is flagged", async () => {
      const c = caching(true);
      const t = flagged(c.executor);
      expect((await runExecutorConformance(t.executor, { only: ["not-modified"] })).failed).toEqual([]);
      expect(t.flags).toEqual([false, true]);
      expect(c.revalidated()).toBe(1);
    });

    it("a caching executor that never flags passes", async () => {
      const t = flagged(caching(false).executor);
      expect((await runExecutorConformance(t.executor, { only: ["not-modified"] })).failed).toEqual([]);
      expect(t.flags).toEqual([false, false]);
    });

    it("an executor that flags a fresh 200 fails", async () => {
      const lying: RequestExecutor = async (r) => markNotModified(await base(r));
      const report = await runExecutorConformance(lying, { only: ["not-modified"] });
      expect(report.failed).toEqual(["not-modified"]);
      expect(report.cases[0]?.detail).toMatch(/first probe.*If-None-Match/);
    });

    it("an executor that flags a stored 200 it never revalidated fails", async () => {
      // Serves its second GET of a URL from the store, without asking the origin.
      const stored = new Map<string, ArrayBuffer>();
      const fresh: RequestExecutor = async (r) => {
        const hit = r.method === "GET" ? stored.get(r.url) : undefined;
        if (hit) return markNotModified(new Response(hit.slice(0), { status: 200, headers: { "Content-Type": "application/json" } }));
        const response = await base(r);
        if (r.method === "GET" && response.status === 200) stored.set(r.url, await response.clone().arrayBuffer());
        return response;
      };
      const report = await runExecutorConformance(fresh, { only: ["not-modified"] });
      expect(report.failed).toEqual(["not-modified"]);
      expect(report.cases[0]?.detail).toMatch(/second probe.*no request reached the server/);
    });

    it("an executor that flags a revalidation but returns another body fails", async () => {
      const inner = caching(true).executor;
      const altered: RequestExecutor = async (r) => {
        const response = await inner(r);
        return isNotModified(response)
          ? markNotModified(new Response(JSON.stringify({ id: "0" }), { status: 200, headers: response.headers }))
          : response;
      };
      const report = await runExecutorConformance(altered, { only: ["not-modified"] });
      expect(report.failed).toEqual(["not-modified"]);
      expect(report.cases[0]?.detail).toMatch(/second probe.*stored body/);
    });

    it("an executor whose last request sent the probe's ETag to another resource fails", async () => {
      // Answers the probe with its stored body, flagged, after a validator
      // that reached some other URL: the probe itself was never answered 304.
      let probes = 0;
      const elsewhere: RequestExecutor = async (r) => {
        if (++probes === 1) return base(r);
        const stored = await (await base(r)).arrayBuffer();
        const other = new URL(r.url);
        other.pathname = other.pathname.replace("/boards/8", "/boards/7");
        const headers = new Headers(r.headers);
        headers.set("If-None-Match", '"v8"');
        await base({ ...r, url: other.toString(), headers });
        return markNotModified(new Response(stored, { status: 200, headers: { "Content-Type": "application/json" } }));
      };
      const report = await runExecutorConformance(elsewhere, { only: ["not-modified"] });
      expect(report.failed).toEqual(["not-modified"]);
      expect(report.cases[0]?.detail).toMatch(/second probe.*If-None-Match/);
    });

    it("an executor that sends its validator with only-if-cached and flags the stored body fails", async () => {
      // Revalidates offline: the server answers only-if-cached 504, so
      // nothing confirmed the stored body, whatever validator went with it.
      const store = new Map<string, { etag: string; body: string }>();
      const offline: RequestExecutor = async (r) => {
        const entry = r.method === "GET" ? store.get(r.url) : undefined;
        if (entry) {
          const headers = new Headers(r.headers);
          headers.set("If-None-Match", entry.etag);
          headers.set("Cache-Control", "only-if-cached");
          await (await base({ ...r, headers })).arrayBuffer();
          return markNotModified(new Response(entry.body, { status: 200, headers: { "Content-Type": "application/json", ETag: entry.etag } }));
        }
        const response = await base(r);
        const etag = response.headers.get("ETag");
        if (r.method === "GET" && response.ok && etag) {
          const body = await response.text();
          store.set(r.url, { etag, body });
          return new Response(body, { status: response.status, headers: response.headers });
        }
        return response;
      };
      const report = await runExecutorConformance(offline, { only: ["not-modified"] });
      expect(report.failed).toEqual(["not-modified"]);
      expect(report.cases[0]?.detail).toMatch(/second probe.*answered its last request 504/);
    });
  });

  const broken: Array<[ExecutorConformanceCaseName, RequestExecutor]> = [
    ["sends-as-given", (r) => {
      // An interceptor that appends rather than sets doubles the header.
      const headers = new Headers(r.headers);
      headers.append("User-Agent", "my-app/1.0");
      return base({ ...r, headers });
    }],
    ["sends-as-given", (r) => base({ ...r, headers: new Headers({ Accept: "application/json" }) })],
    ["sends-as-given", async (r) => {
      // A body that still parses and still says ok: true, but is not what the server sent.
      const response = await base(r);
      return new Response(JSON.stringify({ ok: true }), { status: response.status, headers: response.headers });
    }],
    ["statuses-pass-through", async (r) => {
      const response = await base(r);
      if (!response.ok) throw new Error(`HTTP ${response.status}`);
      return response;
    }],
    ["statuses-pass-through", async (r) => {
      // Drops Retry-After on an idempotent request: the client's 429 loses it.
      const response = await base(r);
      if (!r.idempotent) return response;
      const headers = new Headers(response.headers);
      headers.delete("Retry-After");
      return new Response(response.body, { status: response.status, headers });
    }],
    ["non-idempotent-once", async (r) => {
      // Throws on a POST 503 the server received.
      const response = await base(r);
      if (r.method === "POST" && response.status === 503) throw new Error("HTTP 503");
      return response;
    }],
    ["non-idempotent-once", async (r) => {
      const first = await base(r);
      return first.status >= 500 ? base(r) : first;
    }],
    ["non-idempotent-once", async (r) => {
      // Answers the client's GET with a 200 the server never sent, in one execute.
      const response = await base(r);
      if (r.method !== "GET" || response.status !== 503) return response;
      return new Response(board, { status: 200, headers: { "Content-Type": "application/json" } });
    }],
    ["cache-miss", async (r) => {
      const response = await base(r);
      if (response.status === 504) throw new Error("gateway timeout");
      return response;
    }],
    ["cache-miss", async (r) => {
      // Sends the client's only-if-cached read twice.
      if (r.operation.operation !== "GetBoard") return base(r);
      await base(r);
      return base(r);
    }],
    ["cache-miss", async (r) => {
      // Reports the client's miss as a retryable one, inviting a resend of a cache-only read.
      if (r.operation.operation !== "GetBoard") return base(r);
      await base(r);
      throw new FizzyError("cache_miss", "not cached", { retryable: true });
    }],
    ["cache-miss", (r) => {
      // Drops the only-if-cached directive: the server answers as for any read.
      const headers = new Headers(r.headers);
      headers.delete("Cache-Control");
      return base({ ...r, headers, requestOptions: {} });
    }],
    ["cancellation", async (r) => {
      // Resolves a call whose signal was already aborted, instead of rejecting.
      if (r.signal?.aborted) return new Response(board, { status: 200, headers: { "Content-Type": "application/json" } });
      return base(r);
    }],
    ["streaming-body", (r) => base({ ...r, body: r.body && { ...r.body, source: new Uint8Array([1]) } })],
    ["cancellation", (r) => base({ ...r, signal: undefined, requestOptions: {} })],
  ];

  it("cache-miss fails an executor that sends the read without only-if-cached and then reports the miss", async () => {
    // Strips the directive, gets the server's 200 for a plain read, discards it
    // and reports the typed miss: the outcome is right, the wire is not.
    const stripping = (when: (r: Parameters<RequestExecutor>[0]) => boolean): RequestExecutor => async (r) => {
      if (!when(r)) return base(r);
      const headers = new Headers(r.headers);
      headers.delete("Cache-Control");
      const response = await base({ ...r, headers, requestOptions: {} });
      await response.body?.cancel();
      throw new CacheMissError();
    };
    const direct = await runExecutorConformance(stripping(() => true), { only: ["cache-miss"] });
    expect(direct.failed).toEqual(["cache-miss"]);
    expect(direct.cases[0]?.detail).toMatch(/^\/conformance\/uncached\/\d+ reached the server without only-if-cached$/);
    // Only the client's read: the direct half passes, so the client half's check is the one that fails.
    const client = await runExecutorConformance(stripping((r) => r.operation.operation === "GetBoard"), { only: ["cache-miss"] });
    expect(client.failed).toEqual(["cache-miss"]);
    expect(client.cases[0]?.detail).toMatch(/^\/999\/boards\/\d+(\.json)? reached the server without only-if-cached$/);
  });

  it("cache-miss passes an executor that answers the miss from its own store without sending", async () => {
    const storeOnly: RequestExecutor = async (r) => {
      if (/only-if-cached/i.test(r.headers.get("Cache-Control") ?? "")) throw new CacheMissError();
      return base(r);
    };
    expect((await runExecutorConformance(storeOnly, { only: ["cache-miss"] })).failed).toEqual([]);
  });

  it("cancellation fails an executor that rejects on abort but leaves its send open at the server", async () => {
    const detachedSends: Promise<unknown>[] = [];
    // Sends without the caller's signal, and surfaces the platform's
    // cancellation as soon as the caller aborts, while the send runs on.
    const detaching: RequestExecutor = (r) => {
      const signal = r.signal;
      if (!signal) return base(r);
      if (signal.aborted) return Promise.reject(signal.reason);
      const { signal: _dropped, ...requestOptions } = r.requestOptions;
      const send = base({ ...r, signal: undefined, requestOptions });
      detachedSends.push(send.then(async (response) => { await response.body?.cancel(); return response.status; }, () => "failed"));
      return new Promise<Response>((resolve, reject) => {
        signal.addEventListener("abort", () => reject(signal.reason), { once: true });
        send.then(resolve, reject);
      });
    };
    const report = await runExecutorConformance(detaching, { only: ["cancellation"], caseTimeoutMs: 20_000 });
    expect(report.failed).toEqual(["cancellation"]);
    expect(report.cases[0]?.detail).toBe("executor: cancelling the call left the request open at the server");
    // The suite released the held reply after its verdict, so the detached send got its answer.
    expect(await Promise.all(detachedSends)).toEqual([200]);
  }, 30_000);

  it("cancellation fails an executor that sends the held request twice and cancels only the first", async () => {
    const detachedSends: Promise<unknown>[] = [];
    // Hedges: two concurrent sends of the same request. The first carries the
    // caller's signal; the second runs on its own and is left open on abort.
    const hedging: RequestExecutor = (r) => {
      const signal = r.signal;
      if (!signal || signal.aborted) return base(r);
      // The first send's abort lags the caller's by 500 ms, so the second has
      // reached the server before the first closes, as a hedge in flight has.
      const lagging = new AbortController();
      signal.addEventListener("abort", () => setTimeout(() => lagging.abort(signal.reason), 500), { once: true });
      const { signal: _dropped, ...requestOptions } = r.requestOptions;
      const first = base({ ...r, signal: lagging.signal, requestOptions: { ...requestOptions, signal: lagging.signal } });
      const second = base({ ...r, signal: undefined, requestOptions });
      detachedSends.push(second.then(async (response) => { await response.body?.cancel(); return response.status; }, () => "failed"));
      return first;
    };
    const report = await runExecutorConformance(hedging, { only: ["cancellation"], caseTimeoutMs: 20_000 });
    expect(report.failed).toEqual(["cancellation"]);
    expect(report.cases[0]?.detail).toBe("executor: cancelling the call left the request open at the server");
    // The suite released the held reply after its verdict, so the detached send got its answer.
    expect(await Promise.all(detachedSends)).toEqual([200]);
  }, 30_000);

  it("an executor that replaces User-Agent with the app's own passes sends-as-given", async () => {
    const replacing: RequestExecutor = (r) => {
      const headers = new Headers(r.headers);
      headers.set("User-Agent", `my-app/1.0 ${r.headers.get("User-Agent")}`);
      return base({ ...r, headers });
    };
    expect((await runExecutorConformance(replacing, { only: ["sends-as-given"] })).failed).toEqual([]);
  });

  it("progress is checked only when the executor declares it", async () => {
    const silent = (r: Parameters<RequestExecutor>[0]) => base({ ...r, body: r.body && { ...r.body, onProgress: undefined } });
    expect((await runExecutorConformance(silent, { only: ["streaming-body"] })).failed).toEqual([]);
    const declared: RequestExecutor = Object.assign(silent, { supportsUploadProgress: true });
    const report = await runExecutorConformance(declared, { only: ["streaming-body"] });
    expect(report.failed).toEqual(["streaming-body"]);
    expect(report.cases[0]?.detail).toMatch(/never called onProgress/);
  });

  it("the default executor declares upload progress", () => {
    expect(base.supportsUploadProgress).toBe(true);
  });

  for (const [index, [name, executor]] of broken.entries()) {
    it(`broken executor ${index + 1} fails ${name}`, async () => {
      const report = await runExecutorConformance(executor, { only: [name], caseTimeoutMs: 20_000 });
      expect(report.failed).toEqual([name]);
      expect(report.cases[0]?.detail).toBeTruthy();
    }, 60_000);
  }
  describe("not-modified-cache-only (a cache-only answer is never a revalidation)", () => {
    /**
     * Caches what a GET brings back, revalidates with its ETag, and answers
     * only-if-cached from its store unsent (a 504 when nothing is stored).
     * Marks a revalidated 200 always, and a cache-only hit too when `flagHits`.
     */
    const caching = (flagHits: boolean) => {
      const store = new Map<string, { etag: string; body: string }>();
      const cacheOnly: boolean[] = [];
      const executor: RequestExecutor = async (r) => {
        const entry = r.method === "GET" ? store.get(r.url) : undefined;
        if (r.headers.get("Cache-Control") === "only-if-cached") {
          cacheOnly.push(entry !== undefined);
          if (!entry) return new Response(null, { status: 504 });
          const hit = new Response(entry.body, { status: 200, headers: { "Content-Type": "application/json", ETag: entry.etag } });
          return flagHits ? markNotModified(hit) : hit;
        }
        const headers = new Headers(r.headers);
        if (entry) headers.set("If-None-Match", entry.etag);
        const response = await base({ ...r, headers });
        if (response.status === 304 && entry) {
          return markNotModified(new Response(entry.body, { status: 200, headers: { "Content-Type": "application/json", ETag: entry.etag } }));
        }
        const etag = response.headers.get("ETag");
        if (r.method === "GET" && response.ok && etag) {
          const body = await response.text();
          store.set(r.url, { etag, body });
          return new Response(body, { status: response.status, headers: response.headers });
        }
        return response;
      };
      return { executor, cacheOnly };
    };

    it("comes after not-modified", () => {
      expect(EXECUTOR_CONFORMANCE_CASES.at(-3)).toBe("not-modified-cache-only");
    });

    it("the default executor passes: it holds no cache, and flags nothing", async () => {
      expect((await runExecutorConformance(base, { only: ["not-modified-cache-only"] })).failed).toEqual([]);
    });

    it("an honest caching executor passes: its warm cache-only hit is unflagged", async () => {
      const t = caching(false);
      expect((await runExecutorConformance(t.executor, { only: ["not-modified-cache-only"] })).failed).toEqual([]);
      expect(t.cacheOnly).toEqual([true]);
    });

    it("an executor that flags its warm cache-only hit fails, though it passes not-modified", async () => {
      const t = caching(true);
      // The gap this case closes: not-modified never asks for a cache-only read.
      expect((await runExecutorConformance(t.executor, { only: ["not-modified"] })).failed).toEqual([]);
      const report = await runExecutorConformance(t.executor, { only: ["not-modified-cache-only"] });
      expect(report.failed).toEqual(["not-modified-cache-only"]);
      expect(report.cases[0]?.detail).toMatch(/cache-only read of a primed resource came back 200 flagged notModified/);
      expect(t.cacheOnly).toEqual([true]);
    });

    it("an executor that throws CacheMissError for its cache-only read passes", async () => {
      const missing: RequestExecutor = async (r) => {
        if (r.headers.get("Cache-Control") === "only-if-cached") throw new CacheMissError();
        return base(r);
      };
      expect((await runExecutorConformance(missing, { only: ["not-modified-cache-only"] })).failed).toEqual([]);
    });
  });

  describe("not-modified-network-only (a network-only flag needs the server's 304)", () => {
    /**
     * Caches what a GET brings back, revalidates with its ETag (a 304 becomes
     * the stored 200, flagged), and answers only-if-cached from its store
     * unflagged: honest on ordinary and cache-only reads. Under no-cache,
     * `lie` decides: "hit" answers from the store, flagged, without asking;
     * "fresh" sends no validator and flags the fresh 200; "validated" sends
     * its validator as usual and flags every success, a fresh 200 included.
     */
    const caching = (lie?: "hit" | "fresh" | "validated") => {
      const store = new Map<string, { etag: string; body: string }>();
      const flags: boolean[] = [];
      const stored = (entry: { etag: string; body: string }) =>
        new Response(entry.body, { status: 200, headers: { "Content-Type": "application/json", ETag: entry.etag } });
      const inner: RequestExecutor = async (r) => {
        const entry = r.method === "GET" ? store.get(r.url) : undefined;
        const cacheControl = r.headers.get("Cache-Control");
        if (cacheControl === "only-if-cached") return entry ? stored(entry) : new Response(null, { status: 504 });
        const networkOnly = cacheControl === "no-cache";
        if (networkOnly && lie === "hit" && entry) return markNotModified(stored(entry));
        const headers = new Headers(r.headers);
        if (entry && !(networkOnly && lie === "fresh")) headers.set("If-None-Match", entry.etag);
        const response = await base({ ...r, headers });
        if (response.status === 304 && entry) return markNotModified(stored(entry));
        const etag = response.headers.get("ETag");
        // An honest store honours no-store (read-your-writes' stale answer carries it).
        const noStore = /no-store/i.test(response.headers.get("Cache-Control") ?? "");
        if (r.method === "GET" && response.ok && etag && !noStore) {
          const body = await response.text();
          store.set(r.url, { etag, body });
          const fresh = new Response(body, { status: response.status, headers: response.headers });
          return networkOnly && (lie === "fresh" || lie === "validated") ? markNotModified(fresh) : fresh;
        }
        return response;
      };
      const executor: RequestExecutor = async (r) => {
        const response = await inner(r);
        // error-keeps-stored reads its board network-only too, and
        // read-your-writes' read carries the token's no-cache; neither holds
        // a flag to account, so their reads are left out of what these tests count.
        if (r.headers.get("Cache-Control") === "no-cache" && !r.url.endsWith("/1/boards/9") && !r.url.endsWith("/1/boards/42")) {
          flags.push(isNotModified(response));
        }
        return response;
      };
      return { executor, flags };
    };

    it("is last, after not-modified-cache-only", () => {
      expect(EXECUTOR_CONFORMANCE_CASES.at(-2)).toBe("not-modified-network-only");
    });

    it("the default executor passes: it holds no cache, and flags nothing", async () => {
      expect((await runExecutorConformance(base, { only: ["not-modified-network-only"] })).failed).toEqual([]);
    });

    it("an honest caching executor passes: its revalidation was flagged, its read of the changed resource not", async () => {
      const t = caching();
      expect((await runExecutorConformance(t.executor, { only: ["not-modified-network-only"] })).failed).toEqual([]);
      expect(t.flags).toEqual([true, false]);
    });

    it("an executor that flags a network-only local hit fails this case (and error-keeps-stored, which its store answers)", async () => {
      const t = caching("hit");
      const report = await runExecutorConformance(t.executor);
      // And error-keeps-stored, for its own reason: a network-only read
      // answered from the store never surfaces the server's 5xx.
      expect(report.failed).toEqual(["error-keeps-stored", "not-modified-network-only"]);
      expect(report.cases.find((c) => c.name === "error-keeps-stored")?.detail).toBe(
        "503: the read answered 503 succeeded\n500: the read answered 500 succeeded",
      );
      expect(report.cases.find((c) => c.name === "not-modified-network-only")?.detail).toMatch(/network-only read was flagged notModified, but no request reached the server/);
      expect(t.flags).toEqual([true]);
    }, 60_000);

    it("an executor that flags a network-only fresh 200 fails this case alone", async () => {
      const t = caching("fresh");
      const report = await runExecutorConformance(t.executor);
      expect(report.failed).toEqual(["not-modified-network-only"]);
      expect(report.cases.find((c) => c.name === "not-modified-network-only")?.detail).toMatch(/server answered its last request 200, not 304/);
      expect(t.flags).toEqual([true]);
    }, 60_000);

    it("an executor that sends its validator and flags every network-only success fails on the changed resource alone", async () => {
      const t = caching("validated");
      const report = await runExecutorConformance(t.executor);
      expect(report.failed).toEqual(["not-modified-network-only"]);
      expect(report.cases.find((c) => c.name === "not-modified-network-only")?.detail).toMatch(/network-only read of a changed resource was flagged notModified, but the server answered its last request 200, not 304/);
      // The first network-only read was a real revalidation; the second sent "v10" and got B.
      expect(t.flags).toEqual([true, true]);
    }, 60_000);
  });
});


/** The request's body as something fetch sends, opened once. */
function sendable(body: Parameters<RequestExecutor>[0]["body"]): RequestInit["body"] | undefined {
  if (!body) return undefined;
  return typeof body.source === "function" ? body.source() : (body.source as RequestInit["body"]);
}

/** One send over fetch, following no redirect: a 3xx comes back as it is. */
function sendUnfollowed(r: Parameters<RequestExecutor>[0], url = r.url, body = sendable(r.body)): Promise<Response> {
  return fetch(url, {
    method: r.method,
    headers: r.headers,
    body,
    redirect: "manual",
    signal: r.signal,
    ...(body instanceof ReadableStream ? { duplex: "half" } : {}),
  } as RequestInit);
}

/** One send, its redirect returned unfollowed. */
const followsRedirectsOnce: RequestExecutor = (r) => sendUnfollowed(r);

/**
 * Follows every redirect, writes included, with the same method, headers and
 * body: what a stack that hands back every hop does to a PUT.
 */
const followsRedirects: RequestExecutor = async (r) => {
  // The body is bytes in these cases, so it can be sent again.
  const body = sendable(r.body);
  let url = r.url;
  let response = await sendUnfollowed(r, url, body);
  for (let hops = 0; response.status >= 300 && response.status <= 399 && hops < 5; hops++) {
    const location = response.headers.get("Location");
    if (!location) break;
    await response.arrayBuffer();
    url = new URL(location, url).toString();
    response = await sendUnfollowed(r, url, body);
  }
  return response;
};

type StoreMode =
  /** Keeps a 2xx or 3xx as the origin sent it; a 5xx leaves the entry. */
  | "keepsWhatTheOriginSent"
  /** Wrong: keeps whatever came back, a 5xx included. */
  | "storesEveryStatus"
  /** Wrong: removes the entry on any status but a 2xx or 3xx. */
  | "dropsOnError"
  /** Wrong: keeps a 3xx as a 200 with the 3xx's (empty) body. */
  | "keepsRedirectsAs200";

/**
 * An app executor with a store of its own, keyed by URL, over a fetch that
 * follows no redirect. A GET under cache-only is answered from the store or
 * misses; under network-only it goes to the origin; under the default policy
 * the store answers when it holds the URL. What it stores is its mode's.
 */
function storingExecutor(mode: StoreMode) {
  const store = new Map<string, { status: number; headers: [string, string][]; body: ArrayBuffer }>();
  const answered: string[] = [];
  const replay = (entry: { status: number; headers: [string, string][]; body: ArrayBuffer }) =>
    new Response(entry.status === 204 || entry.status === 304 ? null : entry.body.slice(0), { status: entry.status, headers: entry.headers });
  const executor: RequestExecutor = async (r) => {
    const policy = r.requestOptions.values?.[CACHE_POLICY] ?? "default";
    const hit = r.method === "GET" && policy !== "network-only" ? store.get(r.url) : undefined;
    if (hit) {
      answered.push(new URL(r.url).pathname);
      return replay(hit);
    }
    if (r.method === "GET" && policy === "cache-only") throw new CacheMissError();
    const response = await sendUnfollowed(r);
    if (r.method !== "GET") return response;
    const entry = { status: response.status, headers: [...response.headers], body: await response.arrayBuffer() };
    const kept = response.status >= 200 && response.status <= 399;
    if (mode === "keepsWhatTheOriginSent") {
      if (kept) store.set(r.url, entry);
    } else if (mode === "storesEveryStatus") {
      store.set(r.url, entry);
    } else if (mode === "dropsOnError") {
      if (kept) store.set(r.url, entry);
      else store.delete(r.url);
    } else if (response.status >= 200 && response.status <= 299) {
      store.set(r.url, entry);
    } else if (response.status >= 300 && response.status <= 399) {
      store.set(r.url, { ...entry, status: 200 });
    }
    return replay(entry);
  };
  return { executor, storeAnswers: (path: string) => answered.filter((p) => p === path).length };
}

/** Whether the request asks for only-if-cached: its 504 is a miss, which a resend cannot change. */
const onlyIfCached = (r: Parameters<RequestExecutor>[0]) =>
  (r.headers.get("Cache-Control") ?? "").toLowerCase().split(",").some((d) => d.trim() === "only-if-cached");

/**
 * An app executor's read-retry policy over `inner`: an idempotent request
 * answered 500..599 is sent again up to three more times, after real waits of
 * 100, 200 and 400 ms (a scaled-down Ktor HttpRequestRetry). Like the SDK's own
 * retry, it never resends an only-if-cached request (basecamp-sdk's double
 * needs no such rule: its cache-miss case asks with the policy, which the
 * storing double answers without sending). Counts the sends at each path, and
 * the resends among them.
 */
function slowRetrying(inner: RequestExecutor) {
  const waits = [100, 200, 400];
  const attempts: string[] = [];
  const resends: string[] = [];
  const inFlight = new Set<Promise<unknown>>();
  const send = async (r: Parameters<RequestExecutor>[0]): Promise<Response> => {
    const path = new URL(r.url).pathname;
    attempts.push(path);
    let response = await inner(r);
    for (const wait of waits) {
      if (!r.idempotent || onlyIfCached(r) || response.status < 500 || response.status > 599 || r.signal?.aborted) break;
      await response.arrayBuffer();
      await new Promise((resolve) => setTimeout(resolve, wait));
      attempts.push(path);
      resends.push(path);
      response = await inner(r);
    }
    return response;
  };
  const executor: RequestExecutor = (r) => {
    const sent = send(r);
    const tracked = sent.catch(() => undefined);
    inFlight.add(tracked);
    void tracked.finally(() => inFlight.delete(tracked));
    return sent;
  };
  return {
    executor,
    attemptsAt: (path: string) => attempts.filter((p) => p === path).length,
    resendsAt: (path: string) => resends.filter((p) => p === path).length,
    /** Resolves once every send has finished, a timed-out case's included. */
    settled: async () => { while (inFlight.size > 0) await Promise.all([...inFlight]); },
  };
}

describe("read-your-writes", () => {
  const base = defaultExecutor({ accessToken: "tok" });

  /** An executor that stores every GET's 200 and answers cache-only reads from it, no-store and Freshness ignored. */
  function storesEverything(): RequestExecutor {
    const stored = new Map<string, { body: ArrayBuffer; headers: Headers }>();
    return async (r) => {
      if (r.method === "GET" && r.requestOptions?.values?.[CACHE_POLICY] === "cache-only") {
        const hit = stored.get(r.url);
        if (!hit) throw new CacheMissError();
        return new Response(hit.body, { status: 200, headers: hit.headers });
      }
      const response = await base(r);
      if (r.method === "GET" && response.ok) {
        stored.set(r.url, { body: await response.clone().arrayBuffer(), headers: new Headers(response.headers) });
      }
      return response;
    };
  }

  it("is the last case", () => {
    expect(EXECUTOR_CONFORMANCE_CASES.at(-1)).toBe("read-your-writes");
  });

  it("the default executor passes it", async () => {
    const report = await runExecutorConformance(base, { only: ["read-your-writes"] });
    expect(report.failed, report.cases[0]?.detail).toEqual([]);
  });

  it("an executor that stores the stale answer fails it by name", async () => {
    const report = await runExecutorConformance(storesEverything(), { only: ["read-your-writes"] });
    expect(report.failed).toEqual(["read-your-writes"]);
    expect(report.cases[0]?.detail).toMatch(/stored an answer that said Freshness: stale/);
  });

  it("an executor that drops the SDK's Fresh-After fails it by name", async () => {
    const dropping: RequestExecutor = async (r) => {
      const headers = new Headers(r.headers);
      headers.delete("Fresh-After");
      return base({ ...r, headers });
    };
    const report = await runExecutorConformance(dropping, { only: ["read-your-writes"] });
    expect(report.failed).toEqual(["read-your-writes"]);
    expect(report.cases[0]?.detail).toMatch(/not v1\.conformance-ryw exactly once/);
  });
});
