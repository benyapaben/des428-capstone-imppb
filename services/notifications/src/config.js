// All environment configuration for the notifications service, in one grep-able place.
const NODE_ENV = process.env.NODE_ENV || "development";

// A secret, or a setting that carries one. The running stack gets it from the environment (.env, made by
// scripts/init-env.sh and never committed). The fixed value is only a fixture for the tests and local
// runs: in production (the image sets NODE_ENV=production) a missing value stops the service at start.
const secretEnv = (name, devOnly) => {
  if (process.env[name]) return process.env[name];
  if (NODE_ENV === "production") throw new Error(`${name} is not set: run bash scripts/init-env.sh`);
  return devOnly;
};

export const config = Object.freeze({
  serviceName: "notifications",
  nodeEnv: NODE_ENV,
  port: parseInt(process.env.PORT, 10) || 4001,
  databaseUrl: secretEnv("DATABASE_URL", "postgres://postgres:postgres@localhost:5432/notif_db"),
  // Postgres cancels any one statement (lock waits included) that runs longer than this, so a stuck query
  // fails and frees its pooled connection instead of holding it forever. 0 = no limit.
  dbStatementTimeoutMs: /^\d+$/.test(process.env.DB_STATEMENT_TIMEOUT_MS ?? "") ? Number(process.env.DB_STATEMENT_TIMEOUT_MS) : 5000,
  // Step 3: user tokens are issued by Keycloak (RS256) and verified here against its JWKS: signature,
  // iss, aud, exp. The issuer is the same string inside and outside docker (KC_HOSTNAME is pinned).
  keycloakIssuer: process.env.KEYCLOAK_ISSUER || "http://localhost:8081/realms/edemand",
  jwksUrl: process.env.JWKS_URL ||
    `${process.env.KEYCLOAK_ISSUER || "http://localhost:8081/realms/edemand"}/protocol/openid-connect/certs`,
  jwtAudience: process.env.JWT_AUDIENCE || "notifications-api",
  internalToken: secretEnv("INTERNAL_TOKEN", "edemand-internal-token"),
  logLevel: process.env.LOG_LEVEL || (NODE_ENV === "test" ? "silent" : "info"),
  // Step 4: the consumer reads notification-worthy events from RabbitMQ.
  amqpUrl: secretEnv("AMQP_URL", "amqp://guest:guest@localhost:5672"),
  // RabbitMQ resilience: a publish with no broker confirm after publishTimeoutMs fails (the relay retries
  // it next tick); a consumer retries a failing handler consumerRetries times, waiting consumerRetryBaseMs
  // doubled each time (~15.5 s with the defaults), before handing the message back to the broker.
  publishTimeoutMs: parseInt(process.env.PUBLISH_TIMEOUT_MS, 10) || 5000,
  // 0 is allowed (no in-process retry); empty or invalid falls back to 5 rather than silently to 0.
  consumerRetries: /^\d+$/.test(process.env.CONSUMER_RETRIES ?? "") ? Number(process.env.CONSUMER_RETRIES) : 5,
  consumerRetryBaseMs: parseInt(process.env.CONSUMER_RETRY_BASE_MS, 10) || 500,
});
