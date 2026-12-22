import assert from "node:assert/strict";
import test from "node:test";
import Fastify from "fastify";
import { pool } from "./db.js";
import { outboxRoutes, outboxSnapshotSchema } from "./outbox.js";

const id = (n: number) => `00000000-0000-4000-8000-${String(n).padStart(12,"0")}`;
const snapshot = { draftID:id(1), transactionID:id(2), attemptID:id(3), idempotencyKey:"stable-retry-key", merchant:"Weekend trip",
  date:"2026-12-20T00:00:00Z", createdAt:"2026-12-20T12:00:00Z", attemptedAt:"2026-12-20T12:00:00Z",
  amountMinor:12501, currencyCode:"USD", splitKind:"parts", groupID:42, customDescription:"Trip",
  participants:[{userID:99,displayName:"Friend",owedMinor:8334,paidMinor:0}],status:"queued" };

test("outbox snapshots preserve custom amounts, participant shares and stable retry identity", () => {
  assert.deepEqual(outboxSnapshotSchema.parse(snapshot), snapshot);
  assert.throws(() => outboxSnapshotSchema.parse({...snapshot,participants:[{...snapshot.participants[0],owedMinor:12502}]}));
  assert.throws(() => outboxSnapshotSchema.parse({...snapshot,participants:[...snapshot.participants,...snapshot.participants]}));
});

test("outbox backup is owner-scoped, idempotent, versioned and recoverable without publishing", async t => {
  const user = id(90), app = Fastify(); t.after(() => app.close());
  let backup: any, saves = 0, owned = true, retired = false, attempted = false;
  t.mock.method(pool,"query",async (sql:string, values:unknown[]) => {
    if (sql.includes("FROM sessions")) return {rows:[{user_id:user}]};
    assert.match(sql,/WHERE b.user_id=\$1/); assert.deepEqual(values,[user]);
    return {rows:backup ? [{snapshot:backup.snapshot,revision:backup.revision,changeID:backup.change_id,status:retired?"combined":"queued",expenseID:null}] : []};
  });
  const client = { async query(sql:string, values:unknown[] = []) {
    if (["BEGIN","COMMIT","ROLLBACK"].includes(sql)) return {rows:[]};
    if (sql.includes("pg_advisory_xact_lock")) { assert.deepEqual(values,[user+snapshot.transactionID]); return {rows:[]}; }
    if (sql.includes("FROM transactions WHERE")) { assert.deepEqual(values,[snapshot.transactionID,user]); return {rows:owned?[{currency_code:"USD",review_state:"needsReview"}]:[]}; }
    if (sql.includes("FROM outbox_backups")) { assert.equal(values[0],user); return {rows:backup?[{...backup,retired}]:[]}; }
    if (sql.includes("FROM split_drafts")) return {rows:attempted?[{id:snapshot.draftID,state:"publishing"}]:[]};
    if (sql.includes("INSERT INTO outbox_backups")) {
      assert.equal(values[1],user); saves++;
      backup = {id:values[0],transaction_id:values[2],snapshot:JSON.parse(String(values[3])),change_id:values[4],revision:saves};
      return {rows:[{revision:saves}],rowCount:1};
    }
    if (sql.includes("UPDATE transactions SET review_state='queued'")) return {rows:[]};
    throw new Error("Unexpected query");
  }, release() {} };
  t.mock.method(pool,"connect",async () => client);
  await app.register(outboxRoutes);
  const headers = {authorization:"Bearer owner"};
  const put = async (revision:number,changeID:string,merchant = snapshot.merchant) => (await app.inject({method:"PUT",url:"/v1/outbox",headers,payload:{changes:[{revision,changeID,snapshot:{...snapshot,merchant}}]}})).json().results[0];
  owned = false; assert.ok((await put(0,id(4))).error); assert.equal(saves,0);
  owned = true; assert.equal((await put(0,id(4))).revision,1); assert.equal((await put(0,id(4))).revision,1); assert.equal(saves,1);
  assert.ok((await put(0,id(5),"Stale edit")).error); assert.equal(saves,1);
  assert.equal((await put(1,id(5),"Renamed trip")).revision,2);
  const restored = (await app.inject({method:"GET",url:"/v1/outbox",headers})).json().drafts[0];
  assert.equal(restored.snapshot.merchant,"Renamed trip"); assert.equal(restored.snapshot.idempotencyKey,snapshot.idempotencyKey);
  assert.deepEqual(restored.snapshot.participants,snapshot.participants);
  attempted = true; assert.ok((await put(2,id(6))).error);
  retired = true; assert.ok((await put(2,id(7))).error); assert.equal(saves,2);
});
