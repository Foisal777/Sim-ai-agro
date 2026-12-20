-- ============================================================================
-- 40_custom_roles.sql
-- ----------------------------------------------------------------------------
-- কী করে
--   অ্যাডমিন প্যানেলের "অ্যাক্সেস" পাতা থেকে নিজের রোল (যেমন delivery_man)
--   বানানো, আর seller / কাস্টম রোলের permission ঠিক করা — যা কোডে আগে থেকেই
--   ছিল (lib/role-access.ts, app/api/foisal/access, app/api/foisal/team), কিন্তু
--   ডেটাবেসে ছিল না।
--
-- কেন দরকার (5D audit, `npm run db:columns`)
--   • `public.custom_roles` টেবিল আর `profiles.custom_role` কলাম কোনো SQL ফাইলে
--     ছিল না। ফলে কাস্টম রোল বানানো ব্যর্থ হতো, আর প্রতিটি রিকোয়েস্টে proxy
--     আগে ভুল কলাম পড়ে error খেয়ে তারপর retry করত (দুটো DB round-trip)।
--   • `role_permissions.role` আর role_permissions_set/reset() শুধু
--     'staff' / 'manager' মানত — seller ও কাস্টম রোলের permission সেভ হতো না।
--
-- নিরাপত্তা
--   • custom_roles: RLS চালু, anon/authenticated-এর কোনো অধিকার নেই — শুধু
--     সার্ভার (service role) পড়ে/লেখে।
--   • profiles.custom_role: ক্লায়েন্ট কখনো লিখতে পারবে না (column-level
--     revoke)। নইলে কেউ নিজেকে বেশি ক্ষমতার রোলে বসাতে পারত।
--   • 'admin' কখনো কনফিগারযোগ্য নয় — ফাংশনেই আটকানো।
--
-- দুইবার চালালেও নিরাপদ। কোনো ডেটা মুছি না।
-- ============================================================================


-- ============================================================================
-- 1. custom_roles — অ্যাডমিনের বানানো রোল
-- ============================================================================
create table if not exists public.custom_roles (
  slug           text primary key,
  label_bn       text not null,
  label_en       text,
  description_bn text,
  sort_order     integer not null default 100,
  created_by     uuid references public.profiles (id) on delete set null,
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now(),
  constraint custom_roles_slug_format
    check (slug ~ '^[a-z][a-z0-9_]{1,31}$'),
  constraint custom_roles_slug_not_reserved
    check (slug not in ('admin', 'customer', 'premium', 'staff', 'manager', 'seller')),
  constraint custom_roles_label_bn_len
    check (char_length(btrim(label_bn)) between 1 and 60),
  constraint custom_roles_label_en_len
    check (label_en is null or char_length(label_en) <= 60),
  constraint custom_roles_description_len
    check (description_bn is null or char_length(description_bn) <= 300)
);

comment on table public.custom_roles is
  'Admin-defined panel roles (e.g. delivery_man). Permissions live in role_permissions under the same slug. Server-only: no client grants.';

alter table public.custom_roles enable row level security;
revoke all on public.custom_roles from anon, authenticated;
grant select, insert, update, delete on public.custom_roles to service_role;


-- ============================================================================
-- 2. profiles.custom_role — কোন কাস্টম রোল এই টিম-মেম্বারের
-- ============================================================================
alter table public.profiles
  add column if not exists custom_role text;

do $$
begin
  if not exists (
    select 1 from pg_constraint
     where conname = 'profiles_custom_role_fkey'
       and conrelid = 'public.profiles'::regclass
  ) then
    alter table public.profiles
      add constraint profiles_custom_role_fkey
      foreign key (custom_role) references public.custom_roles (slug)
      on update cascade on delete set null;
  end if;
end $$;

create index if not exists profiles_custom_role_idx
  on public.profiles (custom_role) where custom_role is not null;

/* ক্লায়েন্ট কখনো নিজের custom_role লিখতে পারবে না। 36_lock_client_writes
   আগেই টেবিল-লেভেল UPDATE তুলে দিয়েছে; এটা কলাম-লেভেলেও নিশ্চিত করে। */
revoke update (custom_role) on public.profiles from anon, authenticated;
revoke insert (custom_role) on public.profiles from anon, authenticated;


-- ============================================================================
-- 3. role_permissions — seller ও কাস্টম রোলও রাখা যাবে
-- ============================================================================
alter table public.role_permissions
  drop constraint if exists role_permissions_role_check;

alter table public.role_permissions
  add constraint role_permissions_role_check
  check (
    role ~ '^[a-z][a-z0-9_]{1,31}$'
    and role not in ('admin', 'customer', 'premium')
  );

/** রোলটা কনফিগার করা যায় কি না: বিল্ট-ইন staff/manager/seller, অথবা
    custom_roles-এ আছে এমন slug। 'admin' কখনো না। */
create or replace function public.is_configurable_role(p_role text)
returns boolean
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select p_role is not null
     and p_role <> 'admin'
     and (
       p_role in ('staff', 'manager', 'seller')
       or exists (select 1 from public.custom_roles c where c.slug = p_role)
     );
$$;

revoke all on function public.is_configurable_role(text) from public, anon, authenticated;
grant execute on function public.is_configurable_role(text) to service_role;

/* কাস্টম রোল মুছলে তার permission-সারিগুলোও যায় — পরে একই নামে নতুন রোল
   বানালে পুরোনো ক্ষমতা যেন ফিরে না আসে। */
create or replace function public.custom_roles_cleanup_permissions()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  delete from public.role_permissions where role = old.slug;
  return old;
end;
$$;

revoke all on function public.custom_roles_cleanup_permissions() from public, anon, authenticated;

drop trigger if exists custom_roles_cleanup_permissions on public.custom_roles;
create trigger custom_roles_cleanup_permissions
  after delete on public.custom_roles
  for each row execute function public.custom_roles_cleanup_permissions();

create or replace function public.custom_roles_touch_updated_at()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $$
begin
  new.updated_at := now();
  return new;
end;
$$;

drop trigger if exists custom_roles_touch_updated_at on public.custom_roles;
create trigger custom_roles_touch_updated_at
  before update on public.custom_roles
  for each row execute function public.custom_roles_touch_updated_at();


-- ============================================================================
-- 4. role_permissions_set() / reset() — 32-এর মতোই, শুধু রোল-যাচাই চওড়া
-- ============================================================================
create or replace function public.role_permissions_set(
  p_role     text,
  p_grants   text[] default '{}',
  p_revokes  text[] default '{}',
  p_actor    uuid default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_actor_role text;
  v_effective  text[];
  v_unknown    text[];
begin
  if not public.is_service_request() then
    raise exception 'PERMISSION_FORBIDDEN' using
      hint = 'role_permissions_set() may only be called by the server (service role).';
  end if;

  if not public.is_configurable_role(p_role) then
    raise exception 'PERMISSION_BAD_ROLE:%', coalesce(p_role, '(null)');
  end if;

  if p_actor is null then
    raise exception 'PERMISSION_NO_ACTOR';
  end if;

  select role into v_actor_role from public.profiles where id = p_actor;
  if v_actor_role is distinct from 'admin' then
    raise exception 'PERMISSION_ADMIN_ONLY';
  end if;

  select array_agg(x) into v_unknown
    from unnest(coalesce(p_grants, '{}') || coalesce(p_revokes, '{}')) x
   where x not in (select permission from public.permission_catalog);
  if v_unknown is not null then
    raise exception 'PERMISSION_UNKNOWN:%', array_to_string(v_unknown, ',');
  end if;

  select array_agg(x) into v_unknown
    from (select unnest(coalesce(p_grants, '{}')) intersect select unnest(coalesce(p_revokes, '{}'))) x;
  if v_unknown is not null then
    raise exception 'PERMISSION_CONFLICT:%', array_to_string(v_unknown, ',');
  end if;

  delete from public.role_permissions where role = p_role;

  /* ডিফল্টে নেই এমন grant → সারি রাখি (seller/কাস্টম রোলের ডিফল্ট ফাঁকা,
     তাই তাদের প্রতিটি grant-ই সারি)। */
  insert into public.role_permissions (role, permission, is_granted, updated_by, updated_at)
  select p_role, g, true, p_actor, now()
    from unnest(coalesce(p_grants, '{}')) g
   where g not in (select permission from public.role_permission_defaults() d
                    where d.role = p_role)
  on conflict (role, permission) do update
    set is_granted = true, updated_by = excluded.updated_by, updated_at = excluded.updated_at;

  insert into public.role_permissions (role, permission, is_granted, updated_by, updated_at)
  select p_role, r, false, p_actor, now()
    from unnest(coalesce(p_revokes, '{}')) r
   where r in (select permission from public.role_permission_defaults() d
                where d.role = p_role)
  on conflict (role, permission) do update
    set is_granted = false, updated_by = excluded.updated_by, updated_at = excluded.updated_at;

  v_effective := public.role_permissions_effective(p_role);

  return jsonb_build_object(
    'ok', true,
    'role', p_role,
    'effective', to_jsonb(v_effective),
    'count', coalesce(array_length(v_effective, 1), 0)
  );
end;
$$;

revoke all on function public.role_permissions_set(text, text[], text[], uuid)
  from public, anon, authenticated;
grant execute on function public.role_permissions_set(text, text[], text[], uuid)
  to service_role;

create or replace function public.role_permissions_reset(
  p_role text,
  p_actor uuid default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_actor_role text;
begin
  if not public.is_service_request() then
    raise exception 'PERMISSION_FORBIDDEN';
  end if;
  if not public.is_configurable_role(p_role) then
    raise exception 'PERMISSION_BAD_ROLE:%', coalesce(p_role, '(null)');
  end if;

  select role into v_actor_role from public.profiles where id = p_actor;
  if v_actor_role is distinct from 'admin' then
    raise exception 'PERMISSION_ADMIN_ONLY';
  end if;

  delete from public.role_permissions where role = p_role;

  return jsonb_build_object(
    'ok', true,
    'role', p_role,
    'effective', to_jsonb(public.role_permissions_effective(p_role))
  );
end;
$$;

revoke all on function public.role_permissions_reset(text, uuid)
  from public, anon, authenticated;
grant execute on function public.role_permissions_reset(text, uuid) to service_role;


-- ============================================================================
-- 5. যাচাই
-- ----------------------------------------------------------------------------
--   select * from public.custom_roles order by sort_order;
--   select id, role, custom_role from public.profiles where custom_role is not null;
--   select public.role_permissions_effective('delivery_man');
--
-- ROLLBACK (কোডের retry পথ আবার চালু হবে, কিছু ভাঙবে না):
--   alter table public.profiles drop column if exists custom_role;
--   drop table if exists public.custom_roles;
--   -- তারপর 32_team_permission_console.sql আবার চালান।
--
-- DONE.
