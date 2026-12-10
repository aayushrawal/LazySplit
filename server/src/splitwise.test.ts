import assert from "node:assert/strict";
import test from "node:test";
import Fastify from "fastify";
import { pool } from "./db.js";
import { hash } from "./crypto.js";
import { expenseNotes, splitwiseRoutes } from "./splitwise.js";

test("Splitwise notes contain only the transaction date and the unchanged retry marker", () => {
  const marker = "LazySplit:abcb46f5-468d-4b68-ab77-a2f22e5236e2";
  assert.equal(expenseNotes("2026-12-09", marker), `Transaction date: 2026-12-09\n${marker}`);
});

test("group directory is user scoped and strips self, non-groups, and private provider fields", async (t) => {
  const self = { id: 7, first_name: "Me" };
  const friend = { id: 8, first_name: "Alex", email: "private@example.test", balance: [] };
  const app = Fastify();
  t.after(() => app.close());
  t.mock.method(pool, "query", async (sql: string, values: unknown[]) => {
    if (sql.includes("FROM sessions")) {
      return { rows: [{ user_id: values[0] === hash("owner") ? "owner" : "other" }] };
    }
    assert.match(sql, /WHERE p.user_id=\$1/);
    if (values[0] !== "owner") return { rows: [] };
    return { rows: [{ self_id: "7", groups: [
      { id: 0, name: "Non-group", members: [self, friend] },
      { id: 11, name: "Trip", members: [self, friend], invite_link: "private" },
      { id: 12, name: "Former group", members: [friend] }
    ] }] };
  });
  await app.register(splitwiseRoutes);
  const url = "/v1/splitwise/groups";
  assert.equal((await app.inject({ url })).statusCode, 401);
  const owner = await app.inject({ url, headers: { authorization: "Bearer owner" } });
  assert.equal(owner.statusCode, 200);
  assert.deepEqual(owner.json(), { groups: [{ id: 11, name: "Trip", members: [{ id: 8, firstName: "Alex", lastName: null }] }] });
  const other = await app.inject({ url, headers: { authorization: "Bearer other" } });
  assert.deepEqual(other.json(), { groups: [] });
});
