-- ============================================================
-- PAYMENT VERIFICATION + DELIVERY PIN CORE (backend)  — 2027-01
-- ============================================================
-- Additive and idempotent. Drops/alters no existing table or column
-- except ADDING orders.delivery_verification_required.
--
-- Scope: customer-facing restaurant payments (JazzCash, Easypaisa, bank,
-- Raast, custom). It is deliberately SEPARATE from the SaaS subscription
-- tables (subscription_payment_requests, admin payment accounts). Do not
-- merge them.
--
-- Requires already applied: schema.sql, PHASE1_RIDER_FOUNDATION.sql
-- (assert_staff_for_session), FINAL_PRODUCTION_2026_10_08.sql
-- (rider_portal_* functions, orders.assignment_status).
--
-- Customer claim  -> PAYMENT_CLAIMED (never VERIFIED by the customer).
-- Only an authenticated restaurant staff member can VERIFY or REJECT.
-- Delivery PIN is bcrypt-hashed for validation and AES-encrypted with a Supabase
-- Vault secret for authorized customer/staff display; riders never retrieve it.
-- ============================================================

create extension if not exists pgcrypto;

-- Supabase Vault holds the PIN encryption key. It must already be enabled
-- (Dashboard > Database > Extensions > supabase_vault). Fails closed otherwise.
do $$
begin
  if to_regnamespace('vault') is null then
    raise exception 'Supabase Vault (supabase_vault) must be enabled before running this migration';
  end if;
  if not exists (select 1 from vault.decrypted_secrets where name = 'delivery_pin_key') then
    perform vault.create_secret(encode(gen_random_bytes(32),'hex'),'delivery_pin_key','Delivery PIN encryption key (server-only, never sent to clients)');
  end if;
end $$;

-- ------------------------------------------------------------
-- 1. RESTAURANT CUSTOMER PAYMENT METHODS (multiple per restaurant)
-- ------------------------------------------------------------
create table if not exists restaurant_payment_methods (
  id uuid primary key default gen_random_uuid(),
  restaurant_id text not null,
  method_code text not null check (method_code ~ '^[A-Z][A-Z_]{1,29}$'),
  display_name text not null check (length(trim(display_name)) between 1 and 60),
  account_title text not null default '' check (length(account_title) <= 120),
  account_number text not null default '' check (length(account_number) <= 60),
  qr_url text not null default '' check (qr_url = '' or qr_url like '%/storage/v1/object/public/payment-qr/%' or qr_url like '%/storage/v1/object/public/restaurant-logos/%'),
  instructions text not null default '' check (length(instructions) <= 1000),
  is_enabled boolean not null default true,
  sort_order int not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists idx_rpm_restaurant on restaurant_payment_methods(restaurant_id, is_enabled);

-- Backward-compatible import of the older single-method theme configuration.
-- Existing legacy QR URLs may live in the restaurant-logos bucket; the check
-- above permits those historical public URLs while all new uploads use payment-qr.
insert into restaurant_payment_methods(restaurant_id, method_code, display_name, account_title, account_number, qr_url, instructions, is_enabled, sort_order)
select s.restaurant_id, 'LEGACY_ONLINE',
       coalesce(nullif(trim(s.theme->>'paymentMethodName'), ''), 'Online payment'),
       coalesce(s.theme->>'paymentAccountTitle', ''),
       coalesce(s.theme->>'paymentAccountNumber', ''),
       case when coalesce(s.theme->>'paymentQrUrl', '') like '%/storage/v1/object/public/payment-qr/%'
                  or coalesce(s.theme->>'paymentQrUrl', '') like '%/storage/v1/object/public/restaurant-logos/%'
            then coalesce(s.theme->>'paymentQrUrl', '') else '' end,
       coalesce(s.theme->>'paymentInstructions', ''),
       (coalesce(s.theme->>'paymentOnline', 'false') = 'true'
         and (coalesce(s.theme->>'paymentAccountNumber', '') <> ''
              or coalesce(s.theme->>'paymentQrUrl', '') like '%/storage/v1/object/public/payment-qr/%'
              or coalesce(s.theme->>'paymentQrUrl', '') like '%/storage/v1/object/public/restaurant-logos/%')),
       0
from sessions s
where coalesce(s.theme->>'paymentOnline', 'false') = 'true'
  and not exists (select 1 from restaurant_payment_methods m where m.restaurant_id=s.restaurant_id and m.method_code='LEGACY_ONLINE');
alter table restaurant_payment_methods enable row level security;
-- No direct policies: all access goes through SECURITY DEFINER RPCs below.
revoke all on restaurant_payment_methods from anon, authenticated;

-- ------------------------------------------------------------
-- 2. ORDER PAYMENT STATE (online payments only; cash has no row)
-- ------------------------------------------------------------
create table if not exists order_payments (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null unique references orders(id) on delete cascade,
  session_id uuid not null references sessions(id) on delete cascade,
  restaurant_id text not null,
  payment_method_id uuid references restaurant_payment_methods(id) on delete set null,
  method_code text not null,
  method_name text not null,
  amount numeric(10,2) not null check (amount >= 0),
  status text not null default 'PAYMENT_PENDING'
    check (status in ('PAYMENT_PENDING','PAYMENT_CLAIMED','VERIFIED','REJECTED','FAILED')),
  claim_count int not null default 0,
  claimed_at timestamptz,
  verified_by uuid references auth.users(id) on delete set null,
  verified_at timestamptz,
  rejected_at timestamptz,
  rejection_reason text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists idx_order_payments_restaurant_status on order_payments(restaurant_id, status, updated_at desc);

-- ------------------------------------------------------------
-- 3. APPEND-ONLY PAYMENT / DELIVERY AUDIT TRAIL
-- ------------------------------------------------------------
-- order_id intentionally has NO foreign key so that audit rows survive
-- existing order-delete/audit-delete admin tools.
create table if not exists payment_events (
  id bigint generated always as identity primary key,
  order_id uuid not null,
  restaurant_id text not null,
  event_type text not null,
  from_status text,
  to_status text,
  actor_type text not null check (actor_type in ('customer','staff','rider','system')),
  actor_user_id uuid,
  amount numeric(10,2),
  method_code text,
  reason text,
  created_at timestamptz not null default now()
);
create index if not exists idx_payment_events_order on payment_events(order_id, created_at);
alter table payment_events enable row level security;
revoke all on payment_events from anon, authenticated;

-- ------------------------------------------------------------
-- 4. DELIVERY PINS (hash only, expiring, single-use, attempt-limited)
-- ------------------------------------------------------------
create table if not exists order_delivery_pins (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references orders(id) on delete cascade,
  restaurant_id text not null,
  pin_hash text not null,
  expires_at timestamptz not null,
  attempts int not null default 0 check (attempts >= 0),
  max_attempts int not null default 5 check (max_attempts between 1 and 10),
  issued_by_user_id uuid,
  rider_id uuid references riders(id) on delete set null,
  used_at timestamptz,
  invalidated_at timestamptz,
  created_at timestamptz not null default now()
);
-- At most one live (unused, not invalidated) PIN per order.
create unique index if not exists uq_order_delivery_pins_active
  on order_delivery_pins(order_id) where used_at is null and invalidated_at is null;
alter table order_delivery_pins enable row level security;
revoke all on order_delivery_pins from anon, authenticated;

-- ------------------------------------------------------------
-- 5. ORDER FLAG: delivery orders require PIN verification
-- ------------------------------------------------------------
-- Recoverable copy of the PIN, encrypted with the Vault key (pgp_sym_encrypt, AES-256).
-- The bcrypt hash remains the only thing used for verification.
alter table order_delivery_pins add column if not exists pin_cipher bytea;

alter table orders add column if not exists delivery_verification_required boolean not null default false;

-- Enforcement switch. Stays 'false' until the Rider Portal PIN screen is deployed
-- and tested. While 'false', new delivery orders are NOT flagged and the rider
-- completion path behaves exactly as before. To enable (after frontend deploy):
--   update app_settings set value='true' where key='delivery_pin_enforced';
insert into app_settings(key,value) values('delivery_pin_enforced','false') on conflict (key) do nothing;

create or replace function _orders_set_delivery_verification()
returns trigger language plpgsql set search_path=public,pg_temp as $$
begin
  if new.fulfillment = 'delivery' and coalesce((select a.value from app_settings a where a.key='delivery_pin_enforced'),'false') = 'true' then
    new.delivery_verification_required := true;
  end if;
  return new;
end $$;

drop trigger if exists trg_orders_delivery_verification on orders;
create trigger trg_orders_delivery_verification
  before insert on orders for each row execute function _orders_set_delivery_verification();
-- Existing orders and orders placed while the switch is 'false' keep
-- delivery_verification_required = false, so their completion is unchanged.

-- ------------------------------------------------------------
-- 6. HELPERS (internal)
-- ------------------------------------------------------------
create or replace function _payment_audit(p_order_id uuid,p_restaurant_id text,p_event text,p_from text,p_to text,p_actor_type text,p_actor uuid,p_amount numeric,p_method text,p_reason text)
returns void language sql security definer set search_path=public,pg_temp as $$
  insert into payment_events(order_id,restaurant_id,event_type,from_status,to_status,actor_type,actor_user_id,amount,method_code,reason)
  values(p_order_id,p_restaurant_id,p_event,p_from,p_to,p_actor_type,p_actor,p_amount,p_method,p_reason);
$$;

create or replace function _pin_key()
returns text language sql stable security definer set search_path=public,vault,pg_temp as $$
  select d.decrypted_secret from vault.decrypted_secrets d where d.name='delivery_pin_key' limit 1;
$$;

-- Uniform 5-digit PIN from CSPRNG, rejection-sampled to avoid modulo bias.
create or replace function _generate_delivery_pin()
returns text language plpgsql volatile set search_path=public,pg_temp as $$
declare b bytea; n bigint; lim bigint := 4294967296 - (4294967296 % 100000);
begin
  loop
    b := gen_random_bytes(4);
    n := get_byte(b,0)::bigint*16777216 + get_byte(b,1)::bigint*65536 + get_byte(b,2)::bigint*256 + get_byte(b,3);
    if n < lim then return lpad((n % 100000)::text, 5, '0'); end if;
  end loop;
end $$;

-- Invalidates any live PIN for the order and issues a new one.
-- Returns the plaintext PIN ONCE to the calling staff RPC. Never stored.
create or replace function _issue_delivery_pin(p_order_id uuid,p_restaurant_id text,p_actor uuid)
returns text language plpgsql security definer set search_path=public,pg_temp as $$
declare v_pin text := _generate_delivery_pin();
begin
  update order_delivery_pins set invalidated_at = now()
   where order_id = p_order_id and used_at is null and invalidated_at is null;
  insert into order_delivery_pins(order_id,restaurant_id,pin_hash,pin_cipher,expires_at,issued_by_user_id)
  values(p_order_id,p_restaurant_id,crypt(v_pin,gen_salt('bf',10)),
         pgp_sym_encrypt(v_pin,_pin_key(),'cipher-algo=aes256'),now()+interval '2 hours',p_actor);
  perform _payment_audit(p_order_id,p_restaurant_id,'DELIVERY_PIN_ISSUED',null,null,'staff',p_actor,null,null,null);
  return v_pin;
end $$;

-- Customer session check (mirrors place_customer_order).
create or replace function _payment_assert_customer(p_session_id uuid,p_table_id text)
returns sessions language plpgsql security definer set search_path=public,pg_temp as $$
declare uid uuid := auth.uid(); s sessions%rowtype;
begin
  if uid is null then raise exception 'Authentication required'; end if;
  select * into s from sessions where id=p_session_id and is_active=true;
  if not found or not exists(select 1 from customer_access where session_id=p_session_id and table_id=trim(p_table_id) and user_id=uid) then
    raise exception 'Customer session expired';
  end if;
  return s;
end $$;

create or replace function _payment_load_customer_order(p_session_id uuid,p_order_id uuid)
returns orders language plpgsql security definer set search_path=public,pg_temp as $$
declare o orders%rowtype;
begin
  select * into o from orders where id=p_order_id and session_id=p_session_id and customer_user_id=auth.uid();
  if not found then raise exception 'ORDER_NOT_FOUND'; end if;
  return o;
end $$;

-- Restaurants a signed-in staff user belongs to (used by RLS policies).
create or replace function _payment_staff_restaurant_ids()
returns setof text language sql stable security definer set search_path=public,pg_temp as $$
  select s.restaurant_id from staff_access sa join sessions s on s.id=sa.session_id where sa.user_id=auth.uid();
$$;

-- Orders owned by the signed-in customer (used by RLS policies).
create or replace function _payment_customer_order_ids()
returns setof uuid language sql stable security definer set search_path=public,pg_temp as $$
  select o.id from orders o where o.customer_user_id=auth.uid();
$$;

revoke all on function _payment_audit(uuid,text,text,text,text,text,uuid,numeric,text,text) from public;
revoke all on function _generate_delivery_pin() from public;
revoke all on function _issue_delivery_pin(uuid,text,uuid) from public;
revoke all on function _payment_assert_customer(uuid,text) from public;
revoke all on function _payment_load_customer_order(uuid,uuid) from public;
revoke all on function _payment_staff_restaurant_ids() from public;
revoke all on function _payment_customer_order_ids() from public;
grant execute on function _payment_staff_restaurant_ids() to authenticated;

-- ------------------------------------------------------------
-- 7. ROW LEVEL SECURITY FOR REALTIME (read-only, scoped)
-- ------------------------------------------------------------
alter table order_payments enable row level security;
drop policy if exists order_payments_staff_read on order_payments;
create policy order_payments_staff_read on order_payments for select to authenticated
  using (restaurant_id in (select _payment_staff_restaurant_ids()));
drop policy if exists order_payments_customer_read on order_payments;
-- Customers read payment status only through customer_get_payment_status().
-- Do not grant direct row access: it would expose internal verifier columns.
revoke all on order_payments from anon, authenticated;
grant select on order_payments to authenticated;

drop policy if exists payment_events_staff_read on payment_events;
create policy payment_events_staff_read on payment_events for select to authenticated
  using (restaurant_id in (select _payment_staff_restaurant_ids()));
grant select on payment_events to authenticated;

do $$
begin
  begin alter publication supabase_realtime add table order_payments; exception when duplicate_object then null; end;
end $$;

-- ------------------------------------------------------------
-- 7b. STORAGE: payment QR images
-- ------------------------------------------------------------
-- Path convention: <restaurant_id>/<file>. Public read (customers must see the QR),
-- writes only by staff of that restaurant. Account numbers are NOT in storage.
insert into storage.buckets(id,name,public) values('payment-qr','payment-qr',true)
  on conflict(id) do update set public=true;
drop policy if exists payment_qr_public_read on storage.objects;
create policy payment_qr_public_read on storage.objects for select to public
  using (bucket_id='payment-qr');
drop policy if exists payment_qr_staff_insert on storage.objects;
create policy payment_qr_staff_insert on storage.objects for insert to authenticated
  with check (bucket_id='payment-qr' and (storage.foldername(name))[1] in (select _payment_staff_restaurant_ids()));
drop policy if exists payment_qr_staff_update on storage.objects;
create policy payment_qr_staff_update on storage.objects for update to authenticated
  using (bucket_id='payment-qr' and (storage.foldername(name))[1] in (select _payment_staff_restaurant_ids()))
  with check (bucket_id='payment-qr' and (storage.foldername(name))[1] in (select _payment_staff_restaurant_ids()));
drop policy if exists payment_qr_staff_delete on storage.objects;
create policy payment_qr_staff_delete on storage.objects for delete to authenticated
  using (bucket_id='payment-qr' and (storage.foldername(name))[1] in (select _payment_staff_restaurant_ids()));

-- ------------------------------------------------------------
-- 8. STAFF: MANAGE PAYMENT METHODS
-- ------------------------------------------------------------
create or replace function staff_list_payment_methods(p_session_id uuid,p_tab_secret text)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare s sessions%rowtype; result jsonb;
begin
  s := assert_staff_for_session(p_session_id,p_tab_secret);
  select coalesce(jsonb_agg(jsonb_build_object('id',m.id,'method_code',m.method_code,'display_name',m.display_name,
    'account_title',m.account_title,'account_number',m.account_number,'qr_url',m.qr_url,'instructions',m.instructions,
    'is_enabled',m.is_enabled,'sort_order',m.sort_order) order by m.sort_order,m.created_at),'[]'::jsonb)
    into result from restaurant_payment_methods m where m.restaurant_id=s.restaurant_id;
  return result;
end $$;

create or replace function staff_upsert_payment_method(
  p_session_id uuid,p_tab_secret text,p_id uuid,p_method_code text,p_display_name text,
  p_account_title text,p_account_number text,p_qr_url text,p_instructions text,
  p_is_enabled boolean default true,p_sort_order int default 0)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare s sessions%rowtype; m restaurant_payment_methods%rowtype;
begin
  s := assert_staff_for_session(p_session_id,p_tab_secret);
  -- A method may only be enabled when a customer can actually pay with it.
  if coalesce(p_is_enabled,true) and coalesce(trim(p_account_number),'')='' and coalesce(trim(p_qr_url),'')='' then
    raise exception 'PAYMENT_METHOD_INCOMPLETE';
  end if;
  if p_id is null then
    insert into restaurant_payment_methods(restaurant_id,method_code,display_name,account_title,account_number,qr_url,instructions,is_enabled,sort_order)
    values(s.restaurant_id,upper(trim(p_method_code)),trim(p_display_name),trim(coalesce(p_account_title,'')),trim(coalesce(p_account_number,'')),
           trim(coalesce(p_qr_url,'')),trim(coalesce(p_instructions,'')),coalesce(p_is_enabled,true),coalesce(p_sort_order,0))
    returning * into m;
  else
    update restaurant_payment_methods set method_code=upper(trim(p_method_code)),display_name=trim(p_display_name),
      account_title=trim(coalesce(p_account_title,'')),account_number=trim(coalesce(p_account_number,'')),
      qr_url=trim(coalesce(p_qr_url,'')),instructions=trim(coalesce(p_instructions,'')),
      is_enabled=coalesce(p_is_enabled,true),sort_order=coalesce(p_sort_order,0),updated_at=now()
    where id=p_id and restaurant_id=s.restaurant_id returning * into m;
    if not found then raise exception 'PAYMENT_METHOD_NOT_FOUND'; end if;
  end if;
  return jsonb_build_object('ok',true,'id',m.id,'is_enabled',m.is_enabled);
end $$;

create or replace function staff_delete_payment_method(p_session_id uuid,p_tab_secret text,p_id uuid)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare s sessions%rowtype;
begin
  s := assert_staff_for_session(p_session_id,p_tab_secret);
  delete from restaurant_payment_methods where id=p_id and restaurant_id=s.restaurant_id;
  if not found then raise exception 'PAYMENT_METHOD_NOT_FOUND'; end if;
  return jsonb_build_object('ok',true);
end $$;

-- ------------------------------------------------------------
-- 9. CUSTOMER: PAYMENT FLOW
-- ------------------------------------------------------------
-- Returns only ENABLED methods. Empty array => cash-only UI.
create or replace function customer_list_payment_methods(p_session_id uuid,p_table_id text)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare s sessions%rowtype; result jsonb;
begin
  s := _payment_assert_customer(p_session_id,p_table_id);
  select coalesce(jsonb_agg(jsonb_build_object('id',m.id,'method_code',m.method_code,'display_name',m.display_name,
    'account_title',m.account_title,'account_number',m.account_number,'qr_url',m.qr_url,'instructions',m.instructions)
    order by m.sort_order,m.created_at),'[]'::jsonb)
    into result from restaurant_payment_methods m where m.restaurant_id=s.restaurant_id and m.is_enabled;
  return result;
end $$;

-- Customer chose an online method for their own order. Amount is taken
-- from the server-side orders.total, never from the client.
create or replace function customer_begin_online_payment(p_session_id uuid,p_table_id text,p_order_id uuid,p_method_id uuid)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare s sessions%rowtype; o orders%rowtype; m restaurant_payment_methods%rowtype; op order_payments%rowtype;
begin
  s := _payment_assert_customer(p_session_id,p_table_id);
  o := _payment_load_customer_order(p_session_id,p_order_id);
  select * into m from restaurant_payment_methods where id=p_method_id and restaurant_id=s.restaurant_id and is_enabled;
  if not found then raise exception 'PAYMENT_METHOD_UNAVAILABLE'; end if;

  select * into op from order_payments where order_id=o.id for update;
  if found then
    if op.status='VERIFIED' then raise exception 'PAYMENT_ALREADY_VERIFIED'; end if;
    if op.status='PAYMENT_CLAIMED' then
      return jsonb_build_object('ok',true,'status',op.status);
    end if;
    update order_payments set payment_method_id=m.id,method_code=m.method_code,method_name=m.display_name,
      amount=o.total,status='PAYMENT_PENDING',updated_at=now() where id=op.id;
  else
    insert into order_payments(order_id,session_id,restaurant_id,payment_method_id,method_code,method_name,amount,status)
    values(o.id,s.id,s.restaurant_id,m.id,m.method_code,m.display_name,o.total,'PAYMENT_PENDING');
  end if;
  perform _payment_audit(o.id,s.restaurant_id,'PAYMENT_METHOD_SELECTED',op.status,'PAYMENT_PENDING','customer',auth.uid(),o.total,m.method_code,null);
  return jsonb_build_object('ok',true,'status','PAYMENT_PENDING');
end $$;

-- "I've Completed Payment": ONLY records a claim. Never verifies.
create or replace function customer_submit_payment_claim(p_session_id uuid,p_table_id text,p_order_id uuid)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare s sessions%rowtype; o orders%rowtype; op order_payments%rowtype;
begin
  s := _payment_assert_customer(p_session_id,p_table_id);
  o := _payment_load_customer_order(p_session_id,p_order_id);
  select * into op from order_payments where order_id=o.id for update;
  if not found then raise exception 'PAYMENT_NOT_STARTED'; end if;
  if op.status='VERIFIED' then raise exception 'PAYMENT_ALREADY_VERIFIED'; end if;
  -- Duplicate claim: idempotent, no new event, no new counter alert.
  if op.status='PAYMENT_CLAIMED' then return jsonb_build_object('ok',true,'status',op.status); end if;
  -- Rate limits: 20 seconds between claims, 10 claims per order.
  if op.claimed_at is not null and op.claimed_at > now()-interval '20 seconds' then raise exception 'CLAIM_TOO_FREQUENT'; end if;
  if op.claim_count >= 10 then raise exception 'CLAIM_LIMIT_REACHED'; end if;

  update order_payments set status='PAYMENT_CLAIMED',claimed_at=now(),claim_count=claim_count+1,
    rejection_reason=null,updated_at=now() where id=op.id;
  perform _payment_audit(o.id,s.restaurant_id,'PAYMENT_CLAIMED',op.status,'PAYMENT_CLAIMED','customer',auth.uid(),op.amount,op.method_code,null);
  return jsonb_build_object('ok',true,'status','PAYMENT_CLAIMED');
end $$;

-- Customer-safe status. Never exposes staff identity or PIN material.
create or replace function customer_get_payment_status(p_session_id uuid,p_table_id text,p_order_id uuid)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare o orders%rowtype; op order_payments%rowtype;
begin
  perform _payment_assert_customer(p_session_id,p_table_id);
  o := _payment_load_customer_order(p_session_id,p_order_id);
  select * into op from order_payments where order_id=o.id;
  if not found then return jsonb_build_object('ok',true,'status','NONE'); end if;
  return jsonb_build_object('ok',true,'status',op.status,'payment_method_id',op.payment_method_id,'method_name',op.method_name,'amount',op.amount,
    'rejection_reason',op.rejection_reason,'verified_at',op.verified_at,'claim_count',op.claim_count,
    'has_delivery_pin',exists(select 1 from order_delivery_pins p where p.order_id=o.id and p.used_at is null and p.invalidated_at is null and p.expires_at>now()));
end $$;

-- ------------------------------------------------------------
-- 10. STAFF: VERIFY / REJECT PAYMENT CLAIMS
-- ------------------------------------------------------------
create or replace function staff_list_payment_claims(p_session_id uuid,p_tab_secret text)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare s sessions%rowtype; result jsonb;
begin
  s := assert_staff_for_session(p_session_id,p_tab_secret);
  select coalesce(jsonb_agg(jsonb_build_object('order_id',op.order_id,'table_id',o.table_id,'fulfillment',o.fulfillment,
    'customer_name',o.customer_name,'amount',op.amount,'method_name',op.method_name,'method_code',op.method_code,
    'status',op.status,'claim_count',op.claim_count,'claimed_at',op.claimed_at,'verified_at',op.verified_at,
    'rejection_reason',op.rejection_reason) order by op.claimed_at desc nulls last),'[]'::jsonb)
    into result
    from order_payments op join orders o on o.id=op.order_id
    where op.restaurant_id=s.restaurant_id and op.updated_at > now()-interval '24 hours';
  return result;
end $$;

-- Staff decision. Row lock + status check = duplicate verification prevention.
-- VERIFY also issues the delivery PIN for delivery orders (returned once).
create or replace function staff_review_payment(p_session_id uuid,p_tab_secret text,p_order_id uuid,p_decision text,p_reason text default null)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare s sessions%rowtype; o orders%rowtype; op order_payments%rowtype; uid uuid := auth.uid();
  v_reason text := nullif(trim(coalesce(p_reason,'')),''); v_pin text := null;
begin
  s := assert_staff_for_session(p_session_id,p_tab_secret);
  if p_decision not in ('VERIFY','REJECT') then raise exception 'INVALID_DECISION'; end if;

  select * into o from orders where id=p_order_id for update;
  if not found or not exists(select 1 from sessions se where se.id=o.session_id and se.restaurant_id=s.restaurant_id) then
    raise exception 'ORDER_NOT_FOUND';
  end if;
  select * into op from order_payments where order_id=o.id for update;
  if not found then raise exception 'PAYMENT_NOT_FOUND'; end if;
  if op.status='VERIFIED' then raise exception 'PAYMENT_ALREADY_VERIFIED'; end if;
  if op.status<>'PAYMENT_CLAIMED' then raise exception 'PAYMENT_NOT_CLAIMED'; end if;

  if p_decision='VERIFY' then
    update order_payments set status='VERIFIED',verified_by=uid,verified_at=now(),
      rejected_at=null,rejection_reason=null,updated_at=now() where id=op.id;
    perform _payment_audit(o.id,s.restaurant_id,'PAYMENT_VERIFIED',op.status,'VERIFIED','staff',uid,op.amount,op.method_code,null);
    if o.fulfillment='delivery' then
      v_pin := _issue_delivery_pin(o.id,s.restaurant_id,uid);
    end if;
    return jsonb_build_object('ok',true,'order_id',o.id,'status','VERIFIED','delivery_pin',v_pin);
  end if;

  -- REJECT
  if v_reason is null or length(v_reason) < 3 or length(v_reason) > 300 then raise exception 'REJECTION_REASON_REQUIRED'; end if;
  update order_payments set status='REJECTED',rejected_at=now(),rejection_reason=v_reason,updated_at=now() where id=op.id;
  perform _payment_audit(o.id,s.restaurant_id,'PAYMENT_REJECTED',op.status,'REJECTED','staff',uid,op.amount,op.method_code,v_reason);
  return jsonb_build_object('ok',true,'order_id',o.id,'status','REJECTED');
end $$;

-- ------------------------------------------------------------
-- 11. STAFF: ISSUE / REGENERATE DELIVERY PIN (COD and manual cases)
-- ------------------------------------------------------------
create or replace function staff_issue_delivery_pin(p_session_id uuid,p_tab_secret text,p_order_id uuid,p_regenerate boolean default false)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare s sessions%rowtype; o orders%rowtype; op order_payments%rowtype; uid uuid := auth.uid(); v_pin text;
begin
  s := assert_staff_for_session(p_session_id,p_tab_secret);
  select * into o from orders where id=p_order_id for update;
  if not found or not exists(select 1 from sessions se where se.id=o.session_id and se.restaurant_id=s.restaurant_id) then
    raise exception 'ORDER_NOT_FOUND';
  end if;
  if o.fulfillment is distinct from 'delivery' then raise exception 'NOT_DELIVERY_ORDER'; end if;
  select * into op from order_payments where order_id=o.id;
  if found and op.status<>'VERIFIED' then raise exception 'PAYMENT_NOT_VERIFIED'; end if;
  if exists(select 1 from order_delivery_pins where order_id=o.id and used_at is not null) then
    raise exception 'DELIVERY_ALREADY_VERIFIED';
  end if;
  if exists(select 1 from order_delivery_pins where order_id=o.id and used_at is null and invalidated_at is null)
     and not coalesce(p_regenerate,false) then
    raise exception 'PIN_ALREADY_ISSUED';
  end if;
  v_pin := _issue_delivery_pin(o.id,s.restaurant_id,uid);
  return jsonb_build_object('ok',true,'order_id',o.id,'delivery_pin',v_pin,'expires_in_minutes',120);
end $$;

-- ------------------------------------------------------------
-- 12. RIDER: VERIFY DELIVERY PIN (server-side, rider must be assigned)
-- ------------------------------------------------------------
-- Wrong PIN returns ok=false instead of RAISE, so the attempt counter
-- is committed. Raising would roll the increment back.
create or replace function rider_portal_verify_delivery_pin(p_portal_token text,p_order_id uuid,p_pin text)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare ps rider_portal_sessions%rowtype; o orders%rowtype; op order_payments%rowtype; pin_row order_delivery_pins%rowtype;
  thash text := encode(digest(trim(p_portal_token),'sha256'),'hex'); v_pin text := trim(coalesce(p_pin,'')); v_left int;
begin
  select * into ps from rider_portal_sessions where token_hash=thash and auth_user_id=auth.uid() and revoked_at is null and last_seen_at>now()-interval '30 days';
  if not found then raise exception 'RIDER_SESSION_EXPIRED'; end if;
  if v_pin !~ '^[0-9]{5}$' then return jsonb_build_object('ok',false,'error','INVALID_VERIFICATION_CODE'); end if;

  select * into o from orders where id=p_order_id and assigned_rider_id=ps.rider_id for update;
  if not found then raise exception 'ORDER_NOT_ASSIGNED_TO_YOU'; end if;
  if o.fulfillment is distinct from 'delivery' then raise exception 'NOT_DELIVERY_ORDER'; end if;
  if o.assignment_status not in ('ACCEPTED','PICKING_UP','OUT_FOR_DELIVERY') then raise exception 'ORDER_NOT_READY_FOR_DELIVERY'; end if;

  select * into op from order_payments where order_id=o.id;
  if found and op.status<>'VERIFIED' then raise exception 'PAYMENT_NOT_VERIFIED'; end if;

  select * into pin_row from order_delivery_pins where order_id=o.id and used_at is null and invalidated_at is null for update;
  if not found then raise exception 'PIN_NOT_ISSUED'; end if;
  if pin_row.expires_at <= now() then return jsonb_build_object('ok',false,'error','PIN_EXPIRED'); end if;
  if pin_row.attempts >= pin_row.max_attempts then return jsonb_build_object('ok',false,'error','PIN_LOCKED'); end if;

  update order_delivery_pins set attempts=attempts+1 where id=pin_row.id;
  pin_row.attempts := pin_row.attempts + 1;

  if crypt(v_pin,pin_row.pin_hash) <> pin_row.pin_hash then
    perform _payment_audit(o.id,ps.restaurant_id,'DELIVERY_PIN_FAILED',null,null,'rider',auth.uid(),null,null,null);
    v_left := greatest(pin_row.max_attempts - pin_row.attempts, 0);
    return jsonb_build_object('ok',false,'error',case when v_left=0 then 'PIN_LOCKED' else 'INVALID_VERIFICATION_CODE' end,'attempts_remaining',v_left);
  end if;

  -- Correct PIN: single-use consume + secure delivery completion.
  update order_delivery_pins set used_at=now(),rider_id=ps.rider_id where id=pin_row.id;
  update orders set status='served',assignment_status='DELIVERED',updated_at=now() where id=o.id;
  update riders set duty_status='AVAILABLE',last_delivered_at=now(),last_available_at=now(),last_seen_at=now(),deliveries_completed_count=deliveries_completed_count+1,updated_at=now() where id=ps.rider_id;
  update rider_assignment_history set status='DELIVERED',completed_at=now() where order_id=o.id and rider_id=ps.rider_id and status not in('DELIVERED','CANCELLED');
  update rider_portal_sessions set last_seen_at=now() where id=ps.id;
  perform _payment_audit(o.id,ps.restaurant_id,'DELIVERY_VERIFIED',null,null,'rider',auth.uid(),null,null,null);
  perform dispatch_waiting_deliveries(ps.restaurant_id,50);
  return jsonb_build_object('ok',true,'order_id',o.id,'message','Delivery Successfully Verified');
end $$;

-- ------------------------------------------------------------
-- 13. HARDEN EXISTING RIDER COMPLETION (no PIN bypass for new deliveries)
-- ------------------------------------------------------------
-- Same logic as FINAL_PRODUCTION_2026_10_08.sql, plus one guard:
-- orders with delivery_verification_required must have a used PIN.
create or replace function rider_portal_mark_delivered(p_portal_token text,p_order_id uuid)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare ps rider_portal_sessions%rowtype; o orders%rowtype; thash text:=encode(digest(trim(p_portal_token),'sha256'),'hex');
begin
  select * into ps from rider_portal_sessions where token_hash=thash and auth_user_id=auth.uid() and revoked_at is null and last_seen_at>now()-interval '30 days';
  if not found then raise exception 'RIDER_SESSION_EXPIRED'; end if;
  select * into o from orders where id=p_order_id and assigned_rider_id=ps.rider_id for update;
  if not found then raise exception 'ORDER_NOT_ASSIGNED_TO_YOU'; end if;
  if o.delivery_verification_required and not exists(select 1 from order_delivery_pins where order_id=o.id and used_at is not null) then
    raise exception 'DELIVERY_PIN_REQUIRED';
  end if;
  update orders set status='served',assignment_status='DELIVERED',updated_at=now() where id=o.id;
  update riders set duty_status='AVAILABLE',last_delivered_at=now(),last_available_at=now(),last_seen_at=now(),deliveries_completed_count=deliveries_completed_count+1,updated_at=now() where id=ps.rider_id;
  update rider_assignment_history set status='DELIVERED',completed_at=now() where order_id=o.id and rider_id=ps.rider_id and status not in('DELIVERED','CANCELLED');
  update rider_portal_sessions set last_seen_at=now() where id=ps.id;
  perform dispatch_waiting_deliveries(ps.restaurant_id,50);
  return jsonb_build_object('ok',true,'order_id',o.id);
end $$;

-- ------------------------------------------------------------
-- 13b. RECOVERABLE PIN DISPLAY (customer owner and restaurant staff only)
-- ------------------------------------------------------------
-- Returns the live PIN only when it is ACTIVE (issued, unused, unexpired,
-- not locked). Rider has no route here: riders have no customer_access or
-- staff_access row, so both functions reject them.
create or replace function _pin_view(p_order_id uuid)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare pr order_delivery_pins%rowtype; v_status text; v_pin text := null;
begin
  select * into pr from order_delivery_pins where order_id=p_order_id and used_at is null and invalidated_at is null;
  if not found then
    if exists(select 1 from order_delivery_pins where order_id=p_order_id and used_at is not null) then
      v_status := 'USED';
    else
      v_status := 'NOT_ISSUED';
    end if;
  elsif pr.expires_at <= now() then
    v_status := 'EXPIRED';
  elsif pr.attempts >= pr.max_attempts then
    v_status := 'LOCKED';
  elsif pr.pin_cipher is null then
    v_status := 'NOT_RECOVERABLE';   -- issued before encryption was enabled: staff must reissue
  else
    v_status := 'ACTIVE';
    v_pin := pgp_sym_decrypt(pr.pin_cipher,_pin_key());
  end if;
  return jsonb_build_object('pin_status',v_status,'delivery_pin',v_pin,
    'expires_at',pr.expires_at,'attempts_used',pr.attempts,'max_attempts',pr.max_attempts,
    'used_at',(select max(used_at) from order_delivery_pins where order_id=p_order_id));
end $$;

create or replace function customer_get_delivery_pin(p_session_id uuid,p_table_id text,p_order_id uuid)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare o orders%rowtype;
begin
  perform _payment_assert_customer(p_session_id,p_table_id);
  o := _payment_load_customer_order(p_session_id,p_order_id);
  if o.fulfillment is distinct from 'delivery' then raise exception 'NOT_DELIVERY_ORDER'; end if;
  return jsonb_build_object('ok',true,'order_id',o.id) || _pin_view(o.id);
end $$;

create or replace function staff_get_delivery_pin(p_session_id uuid,p_tab_secret text,p_order_id uuid)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare s sessions%rowtype; o orders%rowtype;
begin
  s := assert_staff_for_session(p_session_id,p_tab_secret);
  select * into o from orders where id=p_order_id;
  if not found or not exists(select 1 from sessions se where se.id=o.session_id and se.restaurant_id=s.restaurant_id) then
    raise exception 'ORDER_NOT_FOUND';
  end if;
  if o.fulfillment is distinct from 'delivery' then raise exception 'NOT_DELIVERY_ORDER'; end if;
  return jsonb_build_object('ok',true,'order_id',o.id,'delivery_verification',
    case when o.assignment_status='DELIVERED' then 'DELIVERED' else 'PENDING' end) || _pin_view(o.id);
end $$;

-- ------------------------------------------------------------
-- 14. GRANTS (public-facing RPCs: authenticated only, no anon/public)
-- ------------------------------------------------------------
revoke all on function staff_list_payment_methods(uuid,text) from public;
revoke all on function staff_upsert_payment_method(uuid,text,uuid,text,text,text,text,text,text,boolean,int) from public;
revoke all on function staff_delete_payment_method(uuid,text,uuid) from public;
revoke all on function customer_list_payment_methods(uuid,text) from public;
revoke all on function customer_begin_online_payment(uuid,text,uuid,uuid) from public;
revoke all on function customer_submit_payment_claim(uuid,text,uuid) from public;
revoke all on function customer_get_payment_status(uuid,text,uuid) from public;
revoke all on function staff_list_payment_claims(uuid,text) from public;
revoke all on function staff_review_payment(uuid,text,uuid,text,text) from public;
revoke all on function staff_issue_delivery_pin(uuid,text,uuid,boolean) from public;
revoke all on function rider_portal_verify_delivery_pin(text,uuid,text) from public;
revoke all on function rider_portal_mark_delivered(text,uuid) from public;
revoke all on function customer_get_delivery_pin(uuid,text,uuid) from public;
revoke all on function staff_get_delivery_pin(uuid,text,uuid) from public;
revoke all on function _pin_view(uuid) from public;
revoke all on function _pin_key() from public;

grant execute on function staff_list_payment_methods(uuid,text) to authenticated;
grant execute on function staff_upsert_payment_method(uuid,text,uuid,text,text,text,text,text,text,boolean,int) to authenticated;
grant execute on function staff_delete_payment_method(uuid,text,uuid) to authenticated;
grant execute on function customer_list_payment_methods(uuid,text) to authenticated;
grant execute on function customer_begin_online_payment(uuid,text,uuid,uuid) to authenticated;
grant execute on function customer_submit_payment_claim(uuid,text,uuid) to authenticated;
grant execute on function customer_get_payment_status(uuid,text,uuid) to authenticated;
grant execute on function staff_list_payment_claims(uuid,text) to authenticated;
grant execute on function staff_review_payment(uuid,text,uuid,text,text) to authenticated;
grant execute on function staff_issue_delivery_pin(uuid,text,uuid,boolean) to authenticated;
grant execute on function rider_portal_verify_delivery_pin(text,uuid,text) to authenticated;
grant execute on function rider_portal_mark_delivered(text,uuid) to authenticated;
grant execute on function customer_get_delivery_pin(uuid,text,uuid) to authenticated;
grant execute on function staff_get_delivery_pin(uuid,text,uuid) to authenticated;

-- ============================================================
-- END PAYMENT VERIFICATION CORE
-- ============================================================
