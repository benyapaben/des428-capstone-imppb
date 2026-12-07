// Next.js boot hook. Runs once when the server process starts (dev and production alike). This is
// where the monolith gets its deterministic behaviour: a fresh, migrated, seeded database on every
// boot, and the outbox relay delivering domain events to the extracted services in the background.
export async function register() {
  if (process.env.NEXT_RUNTIME === "nodejs") {
    // Secrets come only from the environment (.env). Refuse to start without them, so a missing one is a
    // clear failed health check, not a broken login or a silent 401 between services later.
    const { missingSecrets } = await import("./lib/config.js");
    const missing = missingSecrets();
    if (missing.length) {
      console.error(`FATAL: ${missing.join(", ")} not set: run bash scripts/init-env.sh`);
      process.exit(1);
    }
    // Step 6 (E3): register the OpenTelemetry tracer first, before any request can arrive.
    await import("./lib/otel.js");
    const { bootstrapDb } = await import("./lib/db/bootstrap.js");
    bootstrapDb();
    const { startRelay } = await import("./lib/outbox/relay.js");
    startRelay();
    const { startMonolithConsumer } = await import("./lib/outbox/consumer.js");
    startMonolithConsumer();
    const { startSagaTimeouts } = await import("./lib/outbox/saga.js");
    startSagaTimeouts();
  }
}
