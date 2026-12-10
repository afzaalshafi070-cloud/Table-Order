-- TEST-ONLY stub of the production tables/functions that the payment migration
-- depends on. Not part of the release. Real schema lives in supabase/*.sql.
create extension if not exists pgcrypto;
do $$ begin create role authenticated nologin; exception when duplicate_object then null; end $$;
do $$ begin create role anon nologin; exception when duplicate_object then null; end $$;
create schema if not exists auth;
create table if not exists auth.users(id uuid primary key default gen_random_uuid());
create or replace function auth.uid() returns uuid language sql stable as $$
  select nullif(current_setting('request.jwt.claim.sub', true),'')::uuid $$;
grant usage on schema public, auth to authenticated, anon;

create table if not exists sessions(id uuid primary key default gen_random_uuid(), restaurant_id text not null,
  restaurant_name text, is_active boolean not null default true, tax_percent numeric default 0, theme jsonb not null default '{}'::jsonb);
create table if not exists customer_access(session_id uuid references sessions(id), table_id text, user_id uuid);
create table if not exists staff_access(id uuid primary key default gen_random_uuid(), session_id uuid not null unique references sessions(id),
  user_id uuid not null references auth.users(id), tab_secret text not null);
create table if not exists riders(id uuid primary key default gen_random_uuid(), restaurant_id text, duty_status text default 'OFF_DUTY',
  last_delivered_at timestamptz, last_available_at timestamptz, last_seen_at timestamptz, deliveries_completed_count int default 0, updated_at timestamptz);
create table if not exists orders(id uuid primary key default gen_random_uuid(), session_id uuid not null references sessions(id),
  table_id text not null default 'T05', items jsonb not null default '[]', total numeric(10,2) not null default 0, delivery_charge numeric(10,2) default 0,
  status text not null default 'pending', fulfillment text, customer_name text, customer_phone text, customer_address text, area_name text,
  customer_user_id uuid, assigned_rider_id uuid references riders(id), assignment_status text, created_at timestamptz not null default now(), updated_at timestamptz not null default now());
create table if not exists rider_portal_sessions(id uuid primary key default gen_random_uuid(), rider_id uuid references riders(id), restaurant_id text,
  auth_user_id uuid, token_hash text unique, last_seen_at timestamptz default now(), revoked_at timestamptz);
create table if not exists rider_assignment_history(id uuid primary key default gen_random_uuid(), order_id uuid, rider_id uuid, status text, completed_at timestamptz);

-- Mirrors production assert_staff_for_session (PHASE1_RIDER_FOUNDATION.sql):
-- null/blank tab secret accepted for any staff user of an active session.
create or replace function assert_staff_for_session(p_session_id uuid, p_tab_secret text default null)
returns sessions language plpgsql security definer set search_path = public, pg_temp as $$
declare v_session sessions%rowtype; v_uid uuid := auth.uid();
begin
  if v_uid is null then raise exception 'Authentication required'; end if;
  select * into v_session from sessions where id = p_session_id and is_active = true;
  if not found then raise exception 'Session closed'; end if;
  if not exists (select 1 from staff_access where session_id = p_session_id and user_id = v_uid
      and (p_tab_secret is null or trim(p_tab_secret) = '' or tab_secret = trim(p_tab_secret))) then
    raise exception 'Unauthorized';
  end if;
  return v_session;
end $$;
create table if not exists app_settings(key text primary key, value text);
create schema if not exists storage;
create table if not exists storage.buckets(id text primary key, name text, public boolean);
create table if not exists storage.objects(id uuid primary key default gen_random_uuid(), bucket_id text, name text);
alter table storage.objects enable row level security;
grant select, insert, update, delete on storage.objects to authenticated;
grant select, insert, update, delete on storage.buckets to authenticated;
create or replace function storage.foldername(name text) returns text[] language sql immutable as $$
  select (string_to_array(name,'/'))[1:array_length(string_to_array(name,'/'),1)-1] $$;
create or replace function dispatch_waiting_deliveries(p_restaurant_id text, p_limit int) returns void language sql as $$ select $$;
do $$ begin create publication supabase_realtime; exception when duplicate_object then null; end $$;
grant usage on schema storage to authenticated, anon;
-- TEST-ONLY stub of Supabase Vault (real one: extension supabase_vault).
create schema if not exists vault;
create table if not exists vault.secrets(id uuid primary key default gen_random_uuid(), name text unique, description text, secret text);
create or replace view vault.decrypted_secrets as select id, name, description, secret as decrypted_secret from vault.secrets;
create or replace function vault.create_secret(new_secret text, new_name text, new_description text default '')
returns uuid language sql as $$ insert into vault.secrets(name,description,secret) values(new_name,new_description,new_secret) returning id $$;
