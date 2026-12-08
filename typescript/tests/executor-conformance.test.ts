/**
 * runExecutorConformance: the default executor passes every case, and an
 * executor that breaks one promise fails that case by name. Ported from
 * basecamp-sdk's tests of the same suite, without the notModified half of
 * revalidation (not part of this SDK yet).
 */
import { describe, it, expect } from "vitest";
import { CacheMissError, FizzyError, defaultExecutor, type RequestExecutor } from "../src/index.js";
import {
  runExecutorConformance,
  EXECUTOR_CONFORMANCE_CASES,
  type ExecutorConformanceCaseName,
} from "../src/executor-conformance/index.js";

const base = defaultExecutor({ accessToken: "tok" });

const board = JSON.stringify({ id: "1", name: "B", all_access: true, created_at: "2025-01-01T00:00:00Z", url: "x" });

describe("runExecutorConformance", () => {
  it("the default executor passes all eight cases", async () => {
    const report = await runExecutorConformance(base);
    expect(report.cases.map((c) => c.name)).toEqual([...EXECUTOR_CONFORMANCE_CASES]);
    expect(report.cases.filter((c) => !c.passed)).toEqual([]);
    expect(report.passed).toHaveLength(8);
  }, 60_000);

  it("errors-pass-through comes after cancellation and checks the SDK, never calling the given executor", async () => {
    expect(EXECUTOR_CONFORMANCE_CASES.slice(-2)).toEqual(["cancellation", "errors-pass-through"]);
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
});
