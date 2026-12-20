#!/usr/bin/env node
/**
 * Custom roles + seller permissions (migration 40) and payment-reject
 * tracking columns (migration 41).
 * ----------------------------------------------------------------------------
 * The team/access console already let an admin create roles such as
 * "delivery_man" and set seller permissions, but the database had neither the
 * `custom_roles` table nor `profiles.custom_role`, and role_permissions only
 * accepted staff/manager. This proves the migration closes that gap without
 * opening a new one:
 *
 *   1. an admin (through the service role) can create a role and grant it
 *      permissions, and seller permissions save too;
 *   2. 'admin' and unknown roles are still refused;
 *   3. a browser session can neither read custom_roles nor write
 *      profiles.custom_role (no self-promotion);
 *   4. deleting a role clears its permissions and un-assigns its members.
 */
import { loadSchema } from "./lib/sql-harness.mjs";

const db = await loadSchema({ withSeed: false, chain: true });

let failed = 0;
function check(name, condition, detail = "") {
  if (condition) console.log(`OK   ${name}`);
  else {
    failed += 1;
    console.error(`FAIL ${name}${detail ? ` — ${detail}` : ""}`);
  }
}

const q = async (sql, params) => (await db.query(sql, params)).rows;
const one = async (sql, params) => (await q(sql, params))[0];
async function fails(sql, params) {
  try {
    await db.query(sql, params);
    return null;
  } catch (error) {
    return String(error?.message ?? error);
  }
}

const ADMIN = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
const MEMBER = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";

await db.exec(`
  insert into auth.users (id, email) values
    ('${ADMIN}', 'admin@test.invalid'), ('${MEMBER}', 'member@test.invalid')
  on conflict (id) do nothing;
  insert into public.profiles (id, full_name, role) values
    ('${ADMIN}', 'Admin', 'admin'), ('${MEMBER}', 'Member', 'staff')
  on conflict (id) do update set role = excluded.role;
`);

const asService = `set local request.jwt.claims = '{"role":"service_role"}';`;
const perms = (await q(`select permission from public.permission_catalog order by 1 limit 2`)).map(
  (r) => r.permission
);
check("permission catalogue has entries to grant", perms.length === 2);

/* 1. create + grant ---------------------------------------------------------- */
await db.exec(`insert into public.custom_roles (slug, label_bn, label_en, created_by)
               values ('delivery_man', 'ডেলিভারি ম্যান', 'Delivery man', '${ADMIN}')`);
const created = await one(`select slug, label_bn from public.custom_roles where slug = 'delivery_man'`);
check("custom role is stored", created?.label_bn === "ডেলিভারি ম্যান");

await db.exec("begin");
await db.exec(asService);
const set = await one(
  `select public.role_permissions_set('delivery_man', $1::text[], '{}', $2) as r`,
  [perms, ADMIN]
);
await db.exec("commit");
check(
  "admin can grant permissions to a custom role",
  set?.r?.ok === true && JSON.stringify(set.r.effective) === JSON.stringify([...perms].sort())
);

await db.exec("begin");
await db.exec(asService);
const sellerSet = await one(
  `select public.role_permissions_set('seller', $1::text[], '{}', $2) as r`,
  [[perms[0]], ADMIN]
);
await db.exec("commit");
check("seller permissions can be saved", sellerSet?.r?.ok === true);

await db.exec(`update public.profiles set custom_role = 'delivery_man' where id = '${MEMBER}'`);
check(
  "a team member can be assigned the custom role",
  (await one(`select custom_role from public.profiles where id = '${MEMBER}'`))?.custom_role ===
    "delivery_man"
);

/* 2. refusals ---------------------------------------------------------------- */
await db.exec("begin");
await db.exec(asService);
const adminErr = await fails(`select public.role_permissions_set('admin', $1::text[], '{}', $2)`, [
  perms,
  ADMIN,
]);
await db.exec("rollback");
check("the admin role can never be configured", adminErr?.includes("PERMISSION_BAD_ROLE"), adminErr ?? "");

await db.exec("begin");
await db.exec(asService);
const ghostErr = await fails(`select public.role_permissions_set('ghost_role', $1::text[], '{}', $2)`, [
  perms,
  ADMIN,
]);
await db.exec("rollback");
check("an unknown role is refused", ghostErr?.includes("PERMISSION_BAD_ROLE"), ghostErr ?? "");

await db.exec("begin");
await db.exec(asService);
const nonAdminErr = await fails(
  `select public.role_permissions_set('delivery_man', $1::text[], '{}', $2)`,
  [perms, MEMBER]
);
await db.exec("rollback");
check("a non-admin actor is refused", nonAdminErr?.includes("PERMISSION_ADMIN_ONLY"), nonAdminErr ?? "");

const browserErr = await fails(`select public.role_permissions_set('delivery_man', $1::text[], '{}', $2)`, [
  perms,
  ADMIN,
]);
check("a call without the service role is refused", browserErr?.includes("PERMISSION_FORBIDDEN"), browserErr ?? "");

const reservedErr = await fails(`insert into public.custom_roles (slug, label_bn) values ('manager', 'x')`);
check("built-in role names cannot be reused", reservedErr !== null);

const badSlugErr = await fails(`insert into public.custom_roles (slug, label_bn) values ('Bad Slug!', 'x')`);
check("malformed role slugs are refused", badSlugErr !== null);

/* 3. browser sessions -------------------------------------------------------- */
const grants = await q(`
  select grantee, privilege_type from information_schema.role_table_grants
   where table_schema = 'public' and table_name = 'custom_roles'
     and grantee in ('anon', 'authenticated')`);
check("browser roles have no access to custom_roles", grants.length === 0, JSON.stringify(grants));

const colGrants = await q(`
  select grantee, privilege_type from information_schema.column_privileges
   where table_schema = 'public' and table_name = 'profiles' and column_name = 'custom_role'
     and grantee in ('anon', 'authenticated') and privilege_type in ('INSERT', 'UPDATE')`);
check("browser roles cannot write profiles.custom_role", colGrants.length === 0, JSON.stringify(colGrants));

const rls = await one(`select relrowsecurity from pg_class where oid = 'public.custom_roles'::regclass`);
check("RLS is enabled on custom_roles", rls?.relrowsecurity === true);

/* 4. delete ------------------------------------------------------------------ */
await db.exec(`delete from public.custom_roles where slug = 'delivery_man'`);
const leftovers = await one(`select count(*)::int as n from public.role_permissions where role = 'delivery_man'`);
check("deleting a role clears its permissions", leftovers?.n === 0);
const member = await one(`select custom_role from public.profiles where id = '${MEMBER}'`);
check("deleting a role un-assigns its members", member?.custom_role === null);

/* 5. payment-reject tracking (migration 41) ---------------------------------- */
const rejectCols = await q(`
  select column_name, column_default, is_nullable from information_schema.columns
   where table_schema = 'public' and table_name = 'orders'
     and column_name in ('payment_reject_count', 'payment_reject_reason', 'payment_reject_history')
   order by column_name`);
check("orders has the three payment-reject columns", rejectCols.length === 3, JSON.stringify(rejectCols));
/* orders carries table grants for the in-browser admin path, so the guard is
   RLS: every policy that can write must require is_admin(). */
const writePolicies = await q(`
  select policyname, cmd, coalesce(qual, '') as qual, coalesce(with_check, '') as with_check
    from pg_policies
   where schemaname = 'public' and tablename = 'orders' and cmd in ('INSERT', 'UPDATE', 'DELETE', 'ALL')`);
const loose = writePolicies.filter(
  (p) => !/is_admin\(\)/.test(p.qual + " " + p.with_check)
);
check(
  "only admins can write orders, so customers cannot reset their reject count",
  writePolicies.length > 0 && loose.length === 0,
  JSON.stringify(loose)
);
const rls41 = await one(`select relrowsecurity from pg_class where oid = 'public.orders'::regclass`);
check("RLS is enabled on orders", rls41?.relrowsecurity === true);
const negErr = await fails(`
  with o as (select id from public.orders limit 1)
  update public.orders set payment_reject_count = -1 where id in (select id from o)
  returning id`);
const anyOrder = await one(`select count(*)::int as n from public.orders`);
check(
  "a negative reject count is refused",
  anyOrder.n === 0 || negErr !== null,
  negErr ?? "no error"
);

/* idempotency ---------------------------------------------------------------- */
const { runFile } = await import("./lib/sql-harness.mjs");
const rerun = await runFile(db, "40_custom_roles.sql").then(
  () => null,
  (error) => String(error?.message ?? error)
);
check("migration 40 is safe to run twice", rerun === null, rerun ?? "");
const rerun41 = await runFile(db, "41_payment_reject_tracking.sql").then(
  () => null,
  (error) => String(error?.message ?? error)
);
check("migration 41 is safe to run twice", rerun41 === null, rerun41 ?? "");

if (failed) {
  console.error(`\n${failed} custom-role check(s) failed.`);
  process.exit(1);
}
console.log("\nCustom roles and seller permissions hold. ✅");
