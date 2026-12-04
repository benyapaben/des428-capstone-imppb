// Gap G6: every pooled connection carries a Postgres statement_timeout, so one stuck query cannot hold a
// connection (and the consumer or request waiting on it) forever. A short limit keeps the test fast.
import { test, after } from "node:test";
import assert from "node:assert/strict";

process.env.NODE_ENV = "test";
process.env.DATABASE_URL ||= "postgres://postgres:postgres@localhost:5432/notif_test";
process.env.DB_STATEMENT_TIMEOUT_MS = "300";
const { query, closePool } = await import("../src/db.js");
const { config } = await import("../src/config.js");

after(closePool);

test("the pool sets statement_timeout on its connections", async () => {
  assert.equal(config.dbStatementTimeoutMs, 300);
  const { rows } = await query("SHOW statement_timeout");
  assert.equal(rows[0].statement_timeout, "300ms");
});

test("a statement longer than the limit is cancelled, and the pool still works afterwards", async () => {
  await assert.rejects(query("SELECT pg_sleep(2)"), (err) => err.code === "57014");
  const { rows } = await query("SELECT 1 AS ok");
  assert.equal(rows[0].ok, 1);
});
