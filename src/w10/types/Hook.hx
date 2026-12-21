package w10.types;

import w10.Context;

/**
 * Hook function signature.
 *
 * All hooks receive a Context and return Void.
 * To short-circuit the request lifecycle (e.g. early auth rejection,
 * static file response), send a response via ctx.text()/json()/etc.
 * The hook chain stops as soon as ctx.res.sent becomes true.
 */
typedef HookFn = (ctx:Context) -> Void;

/**
 * Supported hook points in the request lifecycle.
 *
 * Execution order for a matched route (after route lookup and param population):
 *   1. OnRequest  — first hook chain for the matched route (e.g. CORS, cookies, compression)
 *   2. PreHandler — after OnRequest, before the route handler (e.g. body parsing, CSRF, auth)
 *   3. OnResponse — after response sent (logging, metrics, cleanup)
 *
 * OnRequest and PreHandler can short-circuit by sending a response.
 * OnResponse always runs (cannot short-circuit).
 */
enum HookPoint {
	/** Runs first for a matched route (after route lookup and param population).
	 *  Useful for request setup such as CORS, cookies, and compression. */
	OnRequest;

	/** Runs after OnRequest hooks and before the route handler executes.
	 *  Useful for body parsing, CSRF checks, and route-level auth. */
	PreHandler;

	/** Runs after the response has been sent to the client.
	 *  Cannot modify the response. Useful for logging, metrics, cleanup. */
	OnResponse;
}
