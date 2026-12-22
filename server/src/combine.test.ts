import assert from "node:assert/strict";
import test from "node:test";
import Fastify from "fastify";
import { transactionRoutes } from "./transactions.js";
import { pool } from "./db.js";

test("combining locks owned source charges, creates one aggregate and is idempotent", async (t) => {
  const ids = ["abcdefab-0000-4000-8000-000000000001", "abcdefab-0000-4000-8000-000000000002"];
  const aggregate = "abcdefab-0000-4000-8000-000000000003";
  const user = "00000000-0000-4000-8000-000000000004";
  const app = Fastify();
  t.after(() => app.close());
  t.mock.method(pool, "query", async (sql: string) => {
    assert.match(sql, /FROM sessions/);
    return { rows: [{ user_id: user }] };
  });
  let inserted = 0, linked = 0, available = true;
  const client = {
    async query(sql: string, values: unknown[] = []) {
      if (["BEGIN","COMMIT","ROLLBACK"].includes(sql)) return { rows: [], rowCount: 0 };
      if (sql.includes("pg_advisory_xact_lock")) { assert.ok(String(values[0]).startsWith(user)); return { rows: [], rowCount: 1 }; }
      if (sql.startsWith("SELECT id FROM transactions WHERE id=")) return { rows: inserted ? [{id:aggregate}] : [], rowCount: inserted };
      if (sql.startsWith("SELECT id FROM transactions WHERE user_id")) return { rows: ids.map(id => ({id})), rowCount: 2 };
      if (sql.includes("SELECT t.id,t.amount_minor")) {
        assert.equal(values[0], user);
        assert.deepEqual(values[1], ids);
        return { rows: available ? ids.map((id,index) => ({id,amount_minor:String(100+index),currency_code:"USD",merchant:"Cafe",transaction_date:"2026-12-19"})) : [], rowCount: available ? 2 : 0 };
      }
      if (sql.includes("INSERT INTO transactions")) {
        assert.equal(values[0], aggregate); assert.equal(values[1], user); assert.equal(values[2], "Trip"); assert.equal(values[5], 201);
        inserted++; return { rows: [], rowCount: 1 };
      }
      if (sql.includes("UPDATE transactions SET combined_into=")) {
        assert.deepEqual(values, [aggregate,user,ids]); linked++; return { rows: [], rowCount: 2 };
      }
      if (sql.includes("UPDATE outbox_backups SET retired=true")) { assert.deepEqual(values, [user,ids]); return {rows:[],rowCount:2}; }
      throw new Error("Unexpected query");
    },
    release() {}
  };
  t.mock.method(pool, "connect", async () => client);
  await app.register(transactionRoutes);
  const body = { id:aggregate.toUpperCase(), name:"Trip", transactionIDs:ids.map(id=>id.toUpperCase()) };
  const invoke = () => app.inject({ method:"POST", url:"/v1/transactions/combine", headers:{ authorization:"Bearer owner" }, payload:body });
  available = false;
  const rejected = await invoke();
  assert.equal(rejected.statusCode, 409);
  assert.equal(inserted, 0);
  available = true;
  const first = await invoke();
  assert.equal(first.statusCode, 200);
  assert.deepEqual(first.json(), {id:aggregate});
  assert.equal(inserted, 1); assert.equal(linked, 1);
  const retry = await invoke();
  assert.equal(retry.statusCode, 200);
  assert.equal(inserted, 1); assert.equal(linked, 1);
});
