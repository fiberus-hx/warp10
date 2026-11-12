import w10.*;
import w10.types.HttpStatus;

/** A server with tight request limits, for limits_test.sh. */
class Main {
	static function main() {
		final app = new Warp10({
			maxBodySize: 1024 * 1024,
			readTimeout: 2000,
		});

		app.get("/", ctx -> ctx.text("ok"));

		app.post("/echo", (ctx) -> {
			final body = ctx.req.body;
			if (body != null) {
				ctx.bytes(body, "application/octet-stream");
			} else {
				ctx.status(HttpStatus.BAD_REQUEST).text("No body");
			}
		});

		app.listen({port: 8097, host: "localhost"}, () -> {
			Sys.stderr().writeString("limits server ready\n");
		});
	}
}
