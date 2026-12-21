
![Warp10](./assets/header_wide.png "Warp10")

---
> [!CAUTION]
> This is alpha software. Things will change. This is not production ready.
---

**Blazing-fast web framework for Fiberus -- the fiber-native Haxe target**

Warp10 is a high-performance HTTP/1.1 framework designed from the ground up for the [Fiberus](https://github.com/fiberus-hx/fiberus) runtime. It lets you write clean, synchronous-style handlers while leveraging Fiberus' cooperative fibers and io_uring integration to handle thousands of concurrent connections with minimal overhead.

Inspired by **Go Fiber** (for its elegant, zero-async API) and **Fastify** (for its powerful plugin/hook system), Warp10 gives you the best of both worlds:
- **Go-like simplicity** -- handlers look blocking but suspend automatically on I/O
- **Fastify-like extensibility** -- lifecycle hooks, encapsulated plugins, and a per-request context store

## Features

- **Fiber-per-connection model** -- each connection runs in its own fiber on the accepting carrier thread via Fiberus + io_uring; no OS thread blocking
- **Synchronous-style API** -- no `async`/`await`, no callbacks, no promises
- **Multi-threaded accept** -- `SO_REUSEPORT` distributes connections across accept threads at the kernel level, binds all listeners before `onReady`, and rejects port conflicts at startup
- **HTTP/1.1 protocol support** -- keep-alive connections, request pipelining, `Transfer-Encoding: chunked` request decoding, chunked response streaming (`startChunked`/`writeChunk`/`endChunked`/`streamBody`), automatic split-writes for large bodies (> 256 KB), and `Date` headers on every response
- **Request validation and limits** -- native C header validator (`lib/w10_http.c`) for RFC 9112 smuggling checks, plus configurable header size, body size (`413`), read timeout (`408`), keep-alive timeout, and max-requests-per-connection limits
- **Radix-trie router** -- fast path matching with static, parametric (`:id`), and wildcard (`*`) segments, prefixed sub-routers (`route()`), all standard HTTP methods (`get`, `post`, `put`, `delete`, `patch`, `head`, `options`, `all`), and registration-time checks for conflicting parameter names
- **Compile-time typed parameters** -- Haxe macros extract route (`:param`) and query parameters (`String`, `Int`, `Float`, `Bool`, `Null<T>`) with automatic conversion, `400` validation, and compile-time typo detection
- **Plugin system and lifecycle hooks** -- Fastify-style encapsulated scoping (`register`), flat application (`use`), per-request `ctx.store`, and three lifecycle hooks: `OnRequest`, `PreHandler`, `OnResponse`
- **OpenAPI 3.0.3 generation** -- route parameter schemas are auto-generated from handler type signatures; enrich with `describe()` and serve interactive docs via `Swagger` and `SwaggerUI`
- **13 built-in plugins** -- Compress (`gzip`/`deflate`), CORS, Cookie, CSRF, FormBody, Htmx, Multipart, OAuth2, SSE, StaticFiles (with SPA fallback), Swagger, SwaggerUI, and ViewEngine
- **Structured logging** -- Pino-inspired JSON logger with pre-serialized child bindings, wall-clock timestamps, and monotonic duration timing



## Prerequisites

- **[Fiberus](https://github.com/fiberus-hx/fiberus)** runtime (custom Haxe target compiling to C)
- **[Haxe](https://github.com/fiberus-hx/haxe/tree/fiberus)** custom compiler branch that includes fiberus' codegen
- **Linux** with io_uring support (kernel 5.1+)
> [!IMPORTANT]
> fiberus is currently Linux-only! Other platforms will follow eventually

## Quick Start

```hxml
-D multithreaded
-D iouring
--fiberus bin
-cp path/to/warp10/src
-main Main
-dce full
```

```haxe
import w10.*;
import w10.types.HttpStatus;
import w10.types.Hook.HookPoint;
import w10.plugins.Cookie;
import w10.plugins.StaticFiles;

class Main {
    static function main() {
        final app = new Warp10({logging: true});

        // Static files from ./public under /static/
        final publicDir = sys.FileSystem.fullPath("public");
        app.register(StaticFiles.create({root: publicDir, prefix: "/static"}));

        // Simple text response
        app.get("/", ctx -> ctx.text("Welcome to Warp10"));

        // Typed route parameter -- macro extracts `name` from :name at compile time
        app.get("/hello/:name", (ctx:Context, name:String) -> {
            ctx.info("greeting user", {name: name});
            ctx.text('Hello $name!');
        });

        // JSON response with multiple typed params (Int conversion is automatic)
        app.get("/users/:userId/posts/:postId", (ctx:Context, userId:Int, postId:Int) -> {
            ctx.json({userId: userId, postId: postId});
        });

        // Query string params -- macro extracts `q` from ?q= automatically
        app.get("/search", (ctx:Context, q:String) -> {
            ctx.json({query: q});
        });

        // Nested routes with prefix
        final api = app.route("/api/v1");
        api.get("/status", ctx -> ctx.json({status: "running", version: "0.1.0"}));
        api.get("/users", ctx -> ctx.json({users: []}));

        // Scoped plugin -- admin routes with auth hook (only applies within this scope)
        app.register((admin) -> {
            admin.addHook(PreHandler, (ctx) -> {
                final token = ctx.getHeader("X-Admin-Token");
                if (token != "secret") {
                    ctx.status(HttpStatus.UNAUTHORIZED).json({error: "Admin token required"});
                }
            });

            final adminApi = admin.route("/admin");
            adminApi.get("/dashboard", ctx -> ctx.json({page: "admin dashboard"}));
        });

        // Cookie demo
        app.register((scope) -> {
            scope.use(Cookie.create({}));
            scope.get("/cookie/set", (ctx) -> {
                Cookie.set(ctx, "demo", "hello-warp10", {path: "/", maxAge: 3600});
                ctx.json({message: "Cookie set"});
            });
        });

        // Start server
        app.listen({port: 8080, host: "localhost"}, () -> {
            trace("Warp10 listening on http://localhost:8080");
        });
    }
}
```

> [!TIP]
> To reduce compilation time you can setup a compilation cache via `~/.fiberus_config.xml`, e.g:
> ```xml
>   <xml>
>       <section id="vars">
>           <set name="FIBERUS_COMPILE_CACHE" value="/home/<your user>/.fiberus-compile-cache" />
>       </section>
>   </xml>
> ```

## Plugins

| Plugin | Description |
|---|---|
| **Cookie** | Parses `Cookie` headers; provides `get()`, `set()`, `clear()` helpers with all standard cookie attributes |
| **Compress** | Response compression (`gzip` preferred, `deflate` fallback) with configurable threshold and compression level |
| **StaticFiles** | Serves static files from a directory under a configurable URL prefix with MIME detection, path-traversal protection, and optional SPA fallback (`spa: true`) |
| **CORS** | Cross-Origin Resource Sharing with preflight handling, origin whitelists, regex/function matchers, and credentials support |
| **CSRF** | Double Submit Cookie pattern with HMAC-SHA256 token generation and validation |
| **FormBody** | Parses `application/x-www-form-urlencoded` request bodies with URL decoding |
| **Multipart** | Full `multipart/form-data` boundary parser for file uploads with configurable size limits |
| **OAuth2** | Authorization Code flow with PKCE (S256); preset configs for GitHub, Google, Facebook, Discord |
| **Htmx** | htmx request detection (`HX-Request`, `HX-Target`, etc.) and response headers (`HX-Push-Url`, `HX-Trigger`, `HX-Reswap`, etc.) with optional pre-parsed header caching |
| **SSE** | Server-Sent Events streaming with managed `stream()` API, background heartbeat fibers, and connection state detection |
| **Swagger** | OpenAPI 3.0.3 spec generator; auto-discovers routes and merges schemas from `describe()` |
| **SwaggerUI** | Serves an interactive Swagger UI documentation page |
| **ViewEngine** | File-based template rendering via `haxe.Template` with pre-loading, layout support, and dev mode |

Plugins are applied via `register()` (encapsulated scope) or `use()` (flat, current scope):

```haxe
// Global -- applies to all routes
app.use(Cors.create({origin: "*"}));

// Encapsulated -- hooks only apply to routes inside this block
app.register(Swagger.create({path: "/docs/openapi.json", openapi: { ... }}));

// Flat -- hooks apply to all routes in the current scope
scope.use(Cookie.create({}));
scope.use(Csrf.create({}));
```

## Architecture

```
Request lifecycle:

  accept() ──> spawn fiber ──> recv + parse HTTP
                                     │
                                     v
                              Router.find()  (radix trie lookup)
                                     │
                           ┌─────────┴─────────┐
                           │  OnRequest hooks   │  ← can short-circuit
                           ├────────────────────┤
                           │  PreHandler hooks  │  ← can short-circuit
                           ├────────────────────┤
                           │  Route handler     │
                           ├────────────────────┤
                           │  OnResponse hooks  │  ← always runs
                           └────────────────────┘
                                     │
                              keep-alive? ──yes──> loop back to recv
                                     │
                                    no
                                     │
                                  close()
```

The server spawns multiple accept threads using `SO_REUSEPORT` for kernel-level load balancing. Each accepted connection gets its own lightweight fiber on the accepting carrier thread. All socket I/O (`accept`, `recv`, `send`, `poll`) fiber-suspends via io_uring rather than blocking an OS thread.

Hooks are **scoped**: routes registered inside a `register()` block carry exactly the hooks that were active in that scope at registration time, matching Fastify's encapsulation model.

> [!WARNING]
> Fibers can move across threads! Do not write to the same mutable data from multiple fibers or threads without synchronization.


## Configuration

Pass a `ServerConfig` to the `Warp10` constructor:

```haxe
final app = new Warp10({
    serviceName: "my-api",          // logger service name (default: "warp10")
    acceptThreads: 4,               // accept thread count (default: 4, capped by worker threads)
    maxHeaderSize: 8192,            // max header size in bytes (default: 8192)
    maxBodySize: 268435456,         // max request body size in bytes (default: 256 MiB)
    recvBufferSize: 4096,           // receive buffer size in bytes (default: 4096)
    keepAliveTimeout: 15000,        // keep-alive timeout in ms (default: 15000)
    readTimeout: 15000,             // header/body read timeout in ms (default: 15000)
    maxRequestsPerConnection: 1000, // max requests per connection (default: 1000)
    backlog: 4096,                  // listen backlog (default: 4096)
    logging: true,                  // enable structured JSON logging (default: false)
});
```

## Status
> [!CAUTION]
> This is **alpha** software. Core framework, router, plugin system, and all listed plugins are implemented and functional. The API surface may change before a stable release.

### What works today
- Multi-threaded HTTP/1.1 server with fiber-per-connection, keep-alive, pipelining, and chunked transfer encoding
- Native C RFC 9112 header validation and configurable request size/timeout limits
- Response chunked streaming and automatic split-writes for large payloads
- Radix-trie router with typed compile-time parameter extraction and validation
- Plugin/hook system with Fastify-style encapsulation
- All 13 built-in plugins (Compress, CORS, Cookie, CSRF, FormBody, Htmx, Multipart, OAuth2, SSE, StaticFiles, Swagger, SwaggerUI, ViewEngine)
- Structured JSON logging
- OpenAPI 3.0.3 spec generation with Swagger UI
![Warp10 OpenAPI / Swagger UI](./assets/openapi.webp "Warp10")


### Roadmap
- [ ] SQLite support
- [ ] Postgres support
- [ ] WebSocket support
- [ ] Request body streaming
- [ ] Rate limiting plugin
- [ ] Session management plugin
- [ ] Unit test suite
- [ ] Complete `haxelib.json` metadata and publish package
- [ ] Benchmarks and performance documentation
- [ ] CI/CD pipeline

