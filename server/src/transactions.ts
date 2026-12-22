import { createHash } from "node:crypto";
import type { FastifyInstance } from "fastify";
import { z } from "zod";
import { requireUser } from "./auth.js";
import { pool, transaction } from "./db.js";

export const importedTransactionSchema = z.object({
  accountID: z.string().uuid().optional(),
  id: z.string().uuid(), accountName: z.string().min(1), accountMask: z.string().default(""), merchant: z.string().min(1),
  originalDescription: z.string().default(""), date: z.string().datetime(), amountMinor: z.number().int().positive(),
  currencyCode: z.string().length(3), fingerprint: z.string().min(1), isCredit: z.boolean().default(false)
});
export const manualAccountSchema = z.object({ id: z.string().uuid(), name: z.string().trim().min(1).max(80), mask: z.string().regex(/^(\d{4})?$/).default(""), currencyCode: z.enum(["USD", "CAD", "EUR", "GBP", "AUD", "INR", "SGD", "CHF"]) });
export const transactionListQuerySchema = z.object({
  state: z.string().optional(), account: z.string().uuid().optional(), before: z.string().optional(),
  cursor: z.string().uuid().optional(), limit: z.coerce.number().int().min(1).max(500).default(200),
  updatedAfter: z.string().datetime().optional(), updatedBefore: z.string().datetime().optional()
}).refine((value) => !value.updatedBefore || value.updatedAfter, { message: "updatedBefore requires updatedAfter" });
export const reviewUpdatesSchema = z.object({
  updates: z.array(z.object({ id: z.string().uuid(), state: z.enum(["needsReview", "personal", "sharedDraft", "queued"]) })).min(1).max(500)
});
export const combineSchema = z.object({
  id: z.string().uuid().transform(value => value.toLowerCase()), name: z.string().trim().min(1).max(200),
  transactionIDs: z.array(z.string().uuid().transform(value => value.toLowerCase())).min(2).max(100)
}).refine(({id, transactionIDs}) => new Set(transactionIDs).size === transactionIDs.length && !transactionIDs.includes(id), { message: "Choose distinct source charges." });

export function combinedAmount(rows: { amount_minor: string | number; currency_code: string }[]): { total: number; currency: string } {
  const currency = rows[0]?.currency_code;
  const amounts = rows.map(row => Number(row.amount_minor));
  const total = amounts.reduce((a, b) => a + b, 0);
  if (rows.length < 2 || !currency || rows.some(row => row.currency_code !== currency) ||
      amounts.some(amount => !Number.isSafeInteger(amount) || amount <= 0) || total > 2147483647) {
    throw Object.assign(new Error("Combine positive charges in one currency only."), { statusCode: 422 });
  }
  return { total, currency };
}

export async function transactionRoutes(app: FastifyInstance): Promise<void> {
  app.post("/v1/transactions/combine", { preHandler: requireUser }, async (request) => {
    const body = combineSchema.parse(request.body);
    return transaction(async client => {
      for (const id of [body.id, ...body.transactionIDs].sort()) {
        await client.query("SELECT pg_advisory_xact_lock(hashtextextended($1,0))", [request.userID + id]);
      }
      const existing = await client.query("SELECT id FROM transactions WHERE id=$1 AND user_id=$2 AND is_combined", [body.id, request.userID]);
      if (existing.rowCount) {
        const members = await client.query<{id: string}>("SELECT id FROM transactions WHERE user_id=$1 AND combined_into=$2", [request.userID, body.id]);
        if (members.rows.length === body.transactionIDs.length && members.rows.every(row => body.transactionIDs.includes(row.id))) return { id: body.id };
        throw Object.assign(new Error("This combination ID is already in use."), { statusCode: 409 });
      }
      const source = await client.query<{id: string; amount_minor: string; currency_code: string; merchant: string; transaction_date: Date}>(
        `SELECT t.id,t.amount_minor,t.currency_code,t.merchant,t.transaction_date FROM transactions t
         WHERE t.user_id=$1 AND t.id=ANY($2::uuid[]) AND t.deleted_at IS NULL AND t.combined_into IS NULL AND NOT t.is_combined
           AND NOT t.pending AND NOT t.is_credit AND t.review_state IN ('needsReview','sharedDraft','personal','queued')
           AND NOT EXISTS (SELECT 1 FROM split_drafts d WHERE d.user_id=t.user_id AND d.transaction_id=t.id)
         ORDER BY t.transaction_date DESC,t.id FOR UPDATE`, [request.userID, body.transactionIDs]);
      if (source.rows.length !== body.transactionIDs.length) throw Object.assign(new Error("Some charges are no longer eligible to combine."), { statusCode: 409 });
      const {total,currency} = combinedAmount(source.rows);
      await client.query(`INSERT INTO transactions(id,user_id,source,merchant,original_description,transaction_date,amount_minor,currency_code,review_state,fingerprint,is_combined)
        VALUES($1,$2,'csv',$3,$4,$5,$6,$7,'needsReview',$8,true)`,
        [body.id, request.userID, body.name, source.rows.map(row => row.merchant).join(" · "), source.rows[0]!.transaction_date, total, currency, "combined:" + body.id]);
      await client.query("UPDATE transactions SET combined_into=$1,updated_at=now() WHERE user_id=$2 AND id=ANY($3::uuid[])", [body.id, request.userID, body.transactionIDs]);
      await client.query("UPDATE outbox_backups SET retired=true,updated_at=now() WHERE user_id=$1 AND transaction_id=ANY($2::uuid[])", [request.userID, body.transactionIDs]);
      return { id: body.id };
    });
  });
  app.post("/v1/transactions/:id/uncombine", { preHandler: requireUser }, async (request) => {
    const { id } = z.object({ id: z.string().uuid() }).parse(request.params);
    return transaction(async client => {
      await client.query("SELECT pg_advisory_xact_lock(hashtextextended($1,0))", [request.userID + id.toLowerCase()]);
      const group = await client.query(
        `SELECT id FROM transactions t WHERE t.id=$1 AND t.user_id=$2 AND t.is_combined AND t.deleted_at IS NULL
          AND t.review_state IN ('needsReview','personal','sharedDraft')
          AND NOT EXISTS (SELECT 1 FROM split_drafts d WHERE d.user_id=t.user_id AND d.transaction_id=t.id) FOR UPDATE`, [id, request.userID]);
      if (!group.rowCount) throw Object.assign(new Error("Only an unpublished, unqueued combination can be separated."), { statusCode: 409 });
      await client.query("UPDATE transactions SET combined_into=NULL,review_state='needsReview',updated_at=now() WHERE user_id=$1 AND combined_into=$2", [request.userID, id]);
      await client.query("UPDATE transactions SET deleted_at=now(),updated_at=now() WHERE user_id=$1 AND id=$2", [request.userID, id]);
      return {};
    });
  });
  app.post("/v1/accounts", { preHandler: requireUser }, async (request) => {
    const body = manualAccountSchema.parse(request.body);
    return transaction(async (client) => {
      await client.query("SELECT pg_advisory_xact_lock(hashtextextended($1,0))", ["manual-account:" + request.userID]);
      const existing = await client.query<{ id: string; name: string; mask: string; currencyCode: string }>(
        `SELECT id,COALESCE(nickname,name) AS name,COALESCE(mask,'') AS mask,currency_code AS "currencyCode" FROM accounts
         WHERE user_id=$1 AND (id=$2 OR (connection_id IS NULL AND name=$3 AND COALESCE(mask,'')=$4 AND currency_code=$5)) LIMIT 1`,
        [request.userID, body.id, body.name, body.mask, body.currencyCode]);
      if (existing.rows[0]) return { account: existing.rows[0] };
      const created = await client.query(
        `INSERT INTO accounts(id,user_id,name,mask,currency_code) VALUES($1,$2,$3,$4,$5)
         RETURNING id,name,mask,currency_code AS "currencyCode"`, [body.id, request.userID, body.name, body.mask, body.currencyCode]);
      return { account: created.rows[0] };
    });
  });
  app.get("/v1/transactions", { preHandler: requireUser }, async (request) => {
    const query = transactionListQuerySchema.parse(request.query);
    const incremental = Boolean(query.updatedAfter);
    const syncTimestamp = query.updatedBefore ?? new Date().toISOString();
    const values: unknown[] = [request.userID]; let where = "t.user_id=$1";
    if (incremental) {
      values.push(query.updatedAfter); where += ` AND t.updated_at>$${values.length}`;
      values.push(syncTimestamp); where += ` AND t.updated_at<=$${values.length}`;
    } else {
      where += " AND t.deleted_at IS NULL AND t.combined_into IS NULL";
    }
    if (query.state) { values.push(query.state); where += ` AND t.review_state=$${values.length}`; }
    if (query.account) { values.push(query.account); where += ` AND t.account_id=$${values.length}`; }
    if (query.before) { values.push(query.before); where += ` AND t.transaction_date<$${values.length}`; }
    if (query.cursor) {
      values.push(query.cursor);
      where += incremental
        ? ` AND (t.updated_at,t.id) > (SELECT updated_at,id FROM transactions WHERE id=$${values.length} AND user_id=$1)`
        : ` AND (t.transaction_date,t.id) < (SELECT transaction_date,id FROM transactions WHERE id=$${values.length} AND user_id=$1)`;
    }
    values.push(query.limit);
    const result = await pool.query(
      `SELECT t.id,t.external_id AS "externalID",t.source,t.account_id AS "accountID",CASE WHEN t.is_combined THEN 'Combined charges' ELSE COALESCE(a.nickname,a.name,'Account') END AS "accountName",COALESCE(a.mask,'') AS "accountMask",
       t.merchant,COALESCE(t.original_description,'') AS "originalDescription",t.transaction_date AS date,
       t.amount_minor::integer AS "amountMinor",t.currency_code AS "currencyCode",t.review_state AS state,
       t.raw_category AS category,t.category_detail AS "categoryDetail",t.city,t.region,t.country,
       t.payment_channel AS "paymentChannel",t.is_credit AS "isCredit",t.fingerprint,t.possible_duplicate_id AS "possibleDuplicateID",
       t.is_combined AS "isCombined", (t.deleted_at IS NOT NULL OR t.combined_into IS NOT NULL) AS deleted
       FROM transactions t LEFT JOIN accounts a ON a.id=t.account_id WHERE ${where}
       ORDER BY ${incremental ? "t.updated_at ASC,t.id ASC" : "t.transaction_date DESC,t.id DESC"} LIMIT $${values.length}`, values);
    return { transactions: result.rows, nextCursor: result.rows.length === query.limit ? result.rows.at(-1)!.id : null, syncTimestamp };
  });

  app.patch("/v1/accounts/:id", { preHandler: requireUser }, async (request, reply) => {
    const { id } = z.object({ id: z.string().uuid() }).parse(request.params);
    const { nickname } = z.object({ nickname: z.string().trim().min(1).max(80).nullable() }).parse(request.body);
    const result = await pool.query("UPDATE accounts SET nickname=$1 WHERE id=$2 AND user_id=$3 RETURNING id", [nickname, id, request.userID]);
    if (!result.rowCount) return reply.code(404).send({ message: "Account not found." });
    return {};
  });

  app.post("/v1/transactions/import", { preHandler: requireUser }, async (request) => {
    const body = z.object({ idempotencyKey: z.string().min(8), transactions: z.array(importedTransactionSchema).max(10_000) }).parse(request.body);
    return transaction(async (client) => {
      await client.query("SELECT pg_advisory_xact_lock(hashtextextended($1,0))", ["import:" + request.userID]);
      const existingKey = await client.query<{ response: { inserted: number; duplicates: number } }>("SELECT response FROM idempotency_keys WHERE user_id=$1 AND idempotency_key=$2", [request.userID, body.idempotencyKey]);
      if (existingKey.rows[0]?.response) return existingKey.rows[0].response;
      let inserted = 0, duplicates = 0;
      for (const item of body.transactions) {
        let accountID = item.accountID;
        if (accountID) {
          const owned = await client.query<{ currency_code: string }>("SELECT currency_code FROM accounts WHERE id=$1 AND user_id=$2", [accountID, request.userID]);
          if (!owned.rows[0]) throw Object.assign(new Error("Account not found."), { statusCode: 404 });
          if (owned.rows[0].currency_code !== item.currencyCode) throw Object.assign(new Error("Statement currency must match the selected account."), { statusCode: 422 });
        } else {
          const found = await client.query<{ id: string }>("SELECT id FROM accounts WHERE user_id=$1 AND name=$2 AND COALESCE(mask,'')=$3 LIMIT 1", [request.userID, item.accountName, item.accountMask]);
          accountID = found.rows[0]?.id;
        }
        if (!accountID) {
          const created = await client.query<{ id: string }>("INSERT INTO accounts(user_id,name,mask,currency_code) VALUES($1,$2,$3,$4) RETURNING id", [request.userID, item.accountName, item.accountMask, item.currencyCode]);
          accountID = created.rows[0]!.id;
        }
        const fingerprint = item.accountID ? canonicalFingerprint(accountID, item.date, item.amountMinor, item.merchant) : item.fingerprint;
        const result = await client.query(
          `INSERT INTO transactions(id,user_id,account_id,source,merchant,original_description,transaction_date,amount_minor,currency_code,pending,review_state,fingerprint,is_credit)
           SELECT $1,$2,$3,'csv',$4,$5,$6,$7,$8,false,'needsReview',$9,$10
           WHERE NOT EXISTS (SELECT 1 FROM transactions WHERE user_id=$2 AND fingerprint=$9 AND is_credit=$10 AND deleted_at IS NULL)
           ON CONFLICT(id) DO NOTHING RETURNING id`,
          [item.id, request.userID, accountID, item.merchant, item.originalDescription, item.date.slice(0,10), item.amountMinor, item.currencyCode, fingerprint, item.isCredit]);
        result.rowCount ? inserted++ : duplicates++;
      }
      const response = { inserted, duplicates };
      await client.query("INSERT INTO idempotency_keys(user_id,idempotency_key,status_code,response) VALUES($1,$2,200,$3) ON CONFLICT DO NOTHING", [request.userID, body.idempotencyKey, response]);
      return response;
    });
  });

  app.patch("/v1/transactions/:id/review", { preHandler: requireUser }, async (request, reply) => {
    const params = z.object({ id: z.string().uuid() }).parse(request.params);
    const body = z.object({ state: z.enum(["needsReview", "personal", "sharedDraft", "queued"]) }).parse(request.body);
    return transaction(async (client) => {
      await client.query("SELECT pg_advisory_xact_lock(hashtextextended($1,0))", [request.userID + params.id.toLowerCase()]);
      const current = await client.query("SELECT pending FROM transactions WHERE id=$1 AND user_id=$2 AND deleted_at IS NULL AND combined_into IS NULL", [params.id, request.userID]);
      if (!current.rowCount) return reply.code(404).send({ message: "Transaction not found." });
      const published = await client.query("SELECT id FROM split_drafts WHERE transaction_id=$1 AND user_id=$2 AND state='published'", [params.id, request.userID]);
      if (published.rowCount || current.rows[0].pending) return reply.code(409).send({ message: "Pending or published transactions cannot be reclassified." });
      await client.query("UPDATE transactions SET review_state=$1,updated_at=now() WHERE id=$2 AND user_id=$3", [body.state, params.id, request.userID]);
      return {};
    });
  });

  app.patch("/v1/transactions/reviews", { preHandler: requireUser }, async (request) => {
    const body = reviewUpdatesSchema.parse(request.body);
    return transaction(async (client) => {
      const ids = body.updates.map((item) => item.id), states = body.updates.map((item) => item.state);
      const result = await client.query<{ id: string }>(
        `WITH updates AS (SELECT * FROM unnest($1::uuid[],$2::text[]) AS u(id,state))
         UPDATE transactions t SET review_state=u.state,updated_at=now() FROM updates u
         WHERE t.id=u.id AND t.user_id=$3 AND NOT t.pending AND t.deleted_at IS NULL AND t.combined_into IS NULL
           AND NOT EXISTS (SELECT 1 FROM split_drafts d WHERE d.transaction_id=t.id AND d.user_id=$3 AND d.state='published')
         RETURNING t.id`, [ids, states, request.userID]);
      if (result.rowCount !== ids.length) throw Object.assign(new Error("One or more transactions can no longer be classified."), { statusCode: 409 });
      return { updated: result.rowCount };
    });
  });

  app.get("/v1/coverage", { preHandler: requireUser }, async (request) => {
    const result = await pool.query(
      `SELECT a.id,a.name,a.mask,date_trunc('month',t.transaction_date)::date AS month,
       bool_or(t.source='plaid') AS plaid,bool_or(t.source='csv') AS csv,count(*)::integer AS count
       FROM accounts a LEFT JOIN transactions t ON t.account_id=a.id AND t.deleted_at IS NULL
       WHERE a.user_id=$1 GROUP BY a.id,a.name,a.mask,date_trunc('month',t.transaction_date) ORDER BY month`, [request.userID]);
    return { months: result.rows };
  });

  app.get("/v1/connections", { preHandler: requireUser }, async (request) => {
    const [providers, accounts] = await Promise.all([
      pool.query<{ provider: "plaid" | "splitwise"; count: number }>(
        `SELECT provider,count(*)::integer AS count FROM provider_connections
         WHERE user_id=$1 AND status='active' GROUP BY provider`, [request.userID]),
      pool.query(
        `SELECT a.id,COALESCE(a.nickname,a.name) AS name,a.name AS "providerName",COALESCE(a.mask,'') AS mask,a.currency_code AS "currencyCode",
         COALESCE(pc.provider='plaid' AND pc.status='active',false) AS connected,
         (a.connection_id IS NULL) AS "isManual",
         COALESCE(bool_or(t.source='plaid'),false) AS "hasPlaidHistory",
         COALESCE(bool_or(t.source='csv'),false) AS "hasStatementHistory",
         count(t.id)::integer AS "transactionCount",max(t.transaction_date)::date AS "lastTransactionDate"
         FROM accounts a
         LEFT JOIN provider_connections pc ON pc.id=a.connection_id
         LEFT JOIN transactions t ON t.account_id=a.id AND t.deleted_at IS NULL
         WHERE a.user_id=$1
         GROUP BY a.id,a.name,a.mask,a.currency_code,pc.provider,pc.status
         ORDER BY a.name,a.mask`, [request.userID])
    ]);
    const counts = new Map(providers.rows.map((row) => [row.provider, row.count]));
    return {
      plaidConnected: (counts.get("plaid") ?? 0) > 0,
      plaidConnectionCount: counts.get("plaid") ?? 0,
      splitwiseConnected: (counts.get("splitwise") ?? 0) > 0,
      accounts: accounts.rows
    };
  });
}

export function canonicalFingerprint(account: string, date: string, amountMinor: number, merchant: string): string {
  const normalized = merchant.normalize("NFKD").replace(/[^a-zA-Z0-9]/g, "").toLowerCase();
  return createHash("sha256").update(`${account.toLowerCase()}|${date.slice(0,10)}|${amountMinor}|${normalized}`).digest("hex");
}
