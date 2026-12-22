import type { FastifyInstance } from "fastify";
import { z } from "zod";
import { requireUser } from "./auth.js";
import { pool, transaction } from "./db.js";

const uuid = z.string().uuid().transform(value => value.toLowerCase());
const money = z.number().int().min(0).max(2147483647);
export const outboxSnapshotSchema = z.object({
  draftID: uuid, transactionID: uuid, attemptID: uuid,
  idempotencyKey: z.string().min(8).max(200),
  merchant: z.string().min(1).max(255), customDescription: z.string().max(255).nullish(),
  date: z.string().datetime(), createdAt: z.string().datetime(), attemptedAt: z.string().datetime(),
  amountMinor: money.positive(), currencyCode: z.string().regex(/^[A-Z]{3}$/),
  groupID: z.number().int().positive().nullish(), splitKind: z.enum(["equal", "exact", "parts"]),
  participants: z.array(z.object({ userID: z.number().int().positive(), displayName: z.string().max(500), owedMinor: money, paidMinor: money })).min(1).max(500),
  status: z.enum(["queued", "failed"])
}).refine(value => new Set(value.participants.map(p => p.userID)).size === value.participants.length &&
  value.participants.reduce((sum, p) => sum + p.owedMinor, 0) <= value.amountMinor && value.participants.every(p => p.paidMinor === 0),
  { message: "Invalid participant shares." });
const changeSchema = z.object({ snapshot: outboxSnapshotSchema, changeID: uuid, revision: z.number().int().nonnegative() });

export async function outboxRoutes(app: FastifyInstance): Promise<void> {
  app.get("/v1/outbox", { preHandler: requireUser }, async request => {
    const result = await pool.query(`SELECT b.snapshot,b.revision,b.change_id AS "changeID",
      CASE WHEN d.state='published' THEN 'published' WHEN b.retired OR t.combined_into IS NOT NULL THEN 'combined'
        WHEN t.deleted_at IS NOT NULL OR t.pending OR t.is_credit OR t.review_state='personal' THEN 'removed'
        WHEN d.state='publishing' THEN 'failed' ELSE b.snapshot->>'status' END AS status,
      d.splitwise_expense_id::text AS "expenseID"
      FROM outbox_backups b JOIN transactions t ON t.id=b.transaction_id AND t.user_id=b.user_id
      LEFT JOIN split_drafts d ON d.id=b.id AND d.user_id=b.user_id
      WHERE b.user_id=$1 ORDER BY b.id`, [request.userID]);
    return { drafts: result.rows.map(row => ({ ...row, expenseID: row.expenseID == null ? null : Number(row.expenseID) })) };
  });

  app.put("/v1/outbox", { preHandler: requireUser }, async request => {
    const { changes } = z.object({ changes: z.array(changeSchema).min(1).max(50) }).parse(request.body);
    const results = [];
    for (const change of changes) {
      const { snapshot: s, changeID, revision } = change;
      const result = await transaction(async client => {
        const reject = (message: string) => ({ draftID: s.draftID, error: message });
        await client.query("SELECT pg_advisory_xact_lock(hashtextextended($1,0))", [request.userID + s.transactionID]);
        const source = (await client.query(`SELECT currency_code,review_state,pending,is_credit,deleted_at,combined_into
          FROM transactions WHERE id=$1 AND user_id=$2 FOR UPDATE`, [s.transactionID, request.userID])).rows[0];
        if (!source || source.pending || source.is_credit || source.deleted_at || source.combined_into || source.currency_code !== s.currencyCode || source.review_state === "personal") return reject("Charge is not available for backup.");
        const existing = (await client.query(`SELECT id,revision,change_id,retired,transaction_id,snapshot FROM outbox_backups
          WHERE user_id=$1 AND (id=$2 OR (transaction_id=$3 AND NOT retired))`, [request.userID,s.draftID,s.transactionID])).rows[0];
        if (existing && (existing.id !== s.draftID || existing.transaction_id !== s.transactionID || existing.retired)) return reject("A different draft already exists for this charge.");
        if (existing && (existing.snapshot.attemptID !== s.attemptID || existing.snapshot.idempotencyKey !== s.idempotencyKey)) return reject("The draft's retry identity cannot change.");
        if (existing?.change_id === changeID) return { draftID:s.draftID, revision:existing.revision, changeID };
        if ((existing?.revision ?? 0) !== revision) return reject("Draft changed on another device. Your local copy was retained.");
        const attempted = (await client.query("SELECT id,state FROM split_drafts WHERE user_id=$1 AND transaction_id=$2", [request.userID,s.transactionID])).rows[0];
        if (attempted && (attempted.id !== s.draftID || existing)) return reject("This charge has already been attempted. Refresh its status.");
        const saved = await client.query(`INSERT INTO outbox_backups(id,user_id,transaction_id,snapshot,change_id)
          VALUES($1,$2,$3,$4::jsonb,$5) ON CONFLICT(id) DO UPDATE SET snapshot=EXCLUDED.snapshot,change_id=EXCLUDED.change_id,
          revision=outbox_backups.revision+1,updated_at=now() WHERE outbox_backups.user_id=EXCLUDED.user_id RETURNING revision`,
          [s.draftID,request.userID,s.transactionID,JSON.stringify(s),changeID]);
        if (!saved.rowCount) return reject("Draft is not available for backup.");
        if (!attempted || attempted.state !== "published") await client.query("UPDATE transactions SET review_state='queued',updated_at=now() WHERE id=$1 AND user_id=$2", [s.transactionID,request.userID]);
        return { draftID:s.draftID, revision:saved.rows[0].revision, changeID };
      });
      results.push(result);
    }
    return { results };
  });
}
