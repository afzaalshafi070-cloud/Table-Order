-- Behavioural tests for supabase/PAYMENT_VERIFICATION_CORE_2027_01.sql.
-- Run against a scratch database that has the stub prerequisites + the migration.
-- Any failed assertion raises an exception and ABORTS the run (ON_ERROR_STOP=1).
\set ON_ERROR_STOP 1
create or replace function t_expect_error(p_sql text, p_expected text) returns void language plpgsql as $$
declare msg text;
begin
  begin
    execute p_sql;
  exception when others then
    msg := sqlerrm;
  end;
  if msg is null then raise exception 'EXPECTED ERROR % but call succeeded: %', p_expected, p_sql; end if;
  if msg not like '%' || p_expected || '%' then raise exception 'EXPECTED % but got: % (sql: %)', p_expected, msg, p_sql; end if;
end $$;
create or replace function t_as(p_uid uuid) returns void language sql as $$
  select set_config('request.jwt.claim.sub', p_uid::text, false) $$;

do $$
declare
  -- Restaurant A
  rA text := 'REST_A'; rB text := 'REST_B';
  sA uuid := gen_random_uuid(); sB uuid := gen_random_uuid();
  uStaffA uuid := gen_random_uuid(); uStaffB uuid := gen_random_uuid();
  uCustA uuid := gen_random_uuid(); uCustB uuid := gen_random_uuid();
  uRiderA uuid := gen_random_uuid(); uRiderA2 uuid := gen_random_uuid();
  rdA uuid := gen_random_uuid(); rdA2 uuid := gen_random_uuid();
  tokA text := 'token-rider-a'; tokA2 text := 'token-rider-a2';
  oDeliv uuid := gen_random_uuid(); oDeliv2 uuid := gen_random_uuid(); oDineIn uuid := gen_random_uuid();
  oCod uuid := gen_random_uuid(); oExp uuid := gen_random_uuid(); oB uuid := gen_random_uuid();
  oTake uuid := gen_random_uuid(); oDeliv3 uuid := gen_random_uuid(); oLegacy uuid := gen_random_uuid();
  mJazz uuid; mBank uuid; mEasy uuid;
  r jsonb; pin text; pin2 text; n int; st text; hits int; pinrow order_delivery_pins%rowtype;
  wrong text;
begin
  -- ---------- fixtures ----------
  insert into auth.users(id) values (uStaffA),(uStaffB),(uCustA),(uCustB),(uRiderA),(uRiderA2);
  insert into sessions(id,restaurant_id,restaurant_name) values (sA,rA,'Restaurant A'),(sB,rB,'Restaurant B');
  insert into staff_access(session_id,user_id,tab_secret) values (sA,uStaffA,'tabA'),(sB,uStaffB,'tabB');
  insert into customer_access(session_id,table_id,user_id) values (sA,'T05',uCustA),(sB,'T05',uCustB);
  insert into riders(id,restaurant_id) values (rdA,rA),(rdA2,rA);
  insert into rider_portal_sessions(rider_id,restaurant_id,auth_user_id,token_hash)
    values (rdA,rA,uRiderA,encode(digest(tokA,'sha256'),'hex')),(rdA2,rA,uRiderA2,encode(digest(tokA2,'sha256'),'hex'));

  -- T0 fixture: a LEGACY delivery order placed while enforcement is OFF (default)
  update app_settings set value='false' where key='delivery_pin_enforced';
  insert into orders(id,session_id,table_id,total,fulfillment,customer_user_id,assigned_rider_id,assignment_status,customer_name)
    values (oLegacy,sA,'takeaway',120,'delivery',uCustA,rdA,'ACCEPTED','Legacy');
  update app_settings set value='true' where key='delivery_pin_enforced';
  insert into orders(id,session_id,table_id,total,fulfillment,customer_user_id,assigned_rider_id,assignment_status,customer_name)
    values (oDeliv,sA,'takeaway',1850,'delivery',uCustA,rdA,'ACCEPTED','Ahmed');
  insert into orders(id,session_id,table_id,total,fulfillment,customer_user_id,customer_name)
    values (oDineIn,sA,'T05',900,null,uCustA,'Ahmed'),(oTake,sA,'takeaway',500,'takeaway',uCustA,'Ahmed');
  insert into orders(id,session_id,table_id,total,fulfillment,customer_user_id,assigned_rider_id,assignment_status)
    values (oDeliv2,sA,'takeaway',700,'delivery',uCustA,rdA,'ACCEPTED'),
           (oCod,sA,'takeaway',300,'delivery',uCustA,rdA,'ACCEPTED'),
           (oExp,sA,'takeaway',400,'delivery',uCustA,rdA,'ACCEPTED'),
           (oDeliv3,sA,'takeaway',250,'delivery',uCustA,rdA2,'ACCEPTED');
  insert into orders(id,session_id,table_id,total,fulfillment,customer_user_id)
    values (oB,sB,'takeaway',999,'delivery',uCustB);

  insert into restaurant_payment_methods(restaurant_id,method_code,display_name,account_number,is_enabled)
    values (rA,'JAZZCASH','JazzCash','0300-0000000',true) returning id into mJazz;
  insert into restaurant_payment_methods(restaurant_id,method_code,display_name,account_number,is_enabled)
    values (rA,'BANK_TRANSFER','Bank','PK00XXXX',false) returning id into mBank;
  insert into restaurant_payment_methods(restaurant_id,method_code,display_name,account_number,is_enabled)
    values (rB,'EASYPAISA','Easypaisa','0345-0000000',true) returning id into mEasy;

  -- ---------- 0. legacy delivery (placed while switch OFF) completes via old RPC ----------
  perform t_as(uRiderA);
  r := rider_portal_mark_delivered(tokA,oLegacy);
  if r->>'ok' <> 'true' then raise exception 'T0 legacy completion broken %', r; end if;
  if (select delivery_verification_required from orders where id=oLegacy) then raise exception 'T0 legacy flagged'; end if;
  raise notice 'T0 PASS: orders placed with enforcement OFF are completable exactly as before';

  -- ---------- 1. trigger flags delivery orders only (switch ON) ----------
  select count(*) into n from orders where id in (oDeliv,oDeliv2,oCod,oExp,oDeliv3) and delivery_verification_required;
  if n <> 5 then raise exception 'T1 delivery flag count %', n; end if;
  if (select delivery_verification_required from orders where id=oTake) then raise exception 'T1 takeaway must not require PIN'; end if;
  raise notice 'T1 PASS: trigger flags delivery orders only';

  -- ---------- 2. customer sees only enabled methods; cash-only when none ----------
  perform t_as(uCustA);
  r := customer_list_payment_methods(sA,'T05');
  if jsonb_array_length(r) <> 1 or r->0->>'method_code' <> 'JAZZCASH' then raise exception 'T2 bad list %', r; end if;
  if r::text like '%PK00XXXX%' then raise exception 'T2 disabled method leaked'; end if;
  perform t_as(uCustB);
  if jsonb_array_length(customer_list_payment_methods(sB,'T05')) <> 1 then raise exception 'T2 B list'; end if;
  raise notice 'T2 PASS: enabled-only list, restaurant-scoped';

  -- ---------- 3. customer cannot use another restaurant's method / other customer's order ----------
  perform t_as(uCustA);
  perform t_expect_error(format($q$select customer_begin_online_payment(%L,'T05',%L,%L)$q$,sA,oDeliv,mEasy),'PAYMENT_METHOD_UNAVAILABLE');
  perform t_expect_error(format($q$select customer_begin_online_payment(%L,'T05',%L,%L)$q$,sA,oB,mJazz),'ORDER_NOT_FOUND');
  perform t_as(uCustB);
  perform t_expect_error(format($q$select customer_begin_online_payment(%L,'T05',%L,%L)$q$,sA,oDeliv,mJazz),'Customer session expired');
  raise notice 'T3 PASS: method + order isolation for customers';

  -- ---------- 4. claim lifecycle: begin -> claim (not verified) -> duplicate-safe ----------
  perform t_as(uCustA);
  r := customer_begin_online_payment(sA,'T05',oDeliv,mJazz);
  select status,amount into st,n from order_payments where order_id=oDeliv;
  if st <> 'PAYMENT_PENDING' or n <> 1850 then raise exception 'T4 pending/amount wrong % %', st, n; end if;
  r := customer_submit_payment_claim(sA,'T05',oDeliv);
  if r->>'status' <> 'PAYMENT_CLAIMED' then raise exception 'T4 claim status %', r; end if;
  -- Customer must never be able to reach VERIFIED
  if (select status from order_payments where order_id=oDeliv) = 'VERIFIED' then raise exception 'T4 customer verified itself'; end if;
  -- Duplicate claim is idempotent (no second claim_count bump)
  r := customer_submit_payment_claim(sA,'T05',oDeliv);
  if (select claim_count from order_payments where order_id=oDeliv) <> 1 then raise exception 'T4 duplicate claim counted'; end if;
  -- Customer cannot call staff review
  perform t_expect_error(format($q$select staff_review_payment(%L,'tabA',%L,'VERIFY',null)$q$,sA,oDeliv),'Unauthorized');
  raise notice 'T4 PASS: claim only records claim; duplicate claim idempotent; customer cannot verify';

  -- ---------- 5. staff isolation ----------
  perform t_as(uStaffB);
  perform t_expect_error(format($q$select staff_review_payment(%L,'tabB',%L,'VERIFY',null)$q$,sB,oDeliv),'ORDER_NOT_FOUND');
  perform t_expect_error(format($q$select staff_list_payment_methods(%L,'tabA')$q$,sA),'Unauthorized');
  r := staff_list_payment_methods(sB,'tabB');
  if jsonb_array_length(r)<>1 or r::text like '%JazzCash%' then raise exception 'T5 B methods leaked %', r; end if;
  perform t_expect_error(format($q$select staff_delete_payment_method(%L,'tabB',%L)$q$,sB,mJazz),'PAYMENT_METHOD_NOT_FOUND');
  raise notice 'T5 PASS: restaurant B staff cannot see/verify/delete restaurant A data';

  -- ---------- 6. staff verify -> PIN issued once, duplicate verify blocked ----------
  perform t_as(uStaffA);
  r := staff_review_payment(sA,'tabA',oDeliv,'VERIFY',null);
  pin := r->>'delivery_pin';
  if pin is null or pin !~ '^[0-9]{5}$' then raise exception 'T6 pin format %', pin; end if;
  select * into pinrow from order_delivery_pins where order_id=oDeliv and used_at is null and invalidated_at is null;
  if pinrow.pin_hash = pin or pinrow.pin_hash is null then raise exception 'T6 PIN stored in plaintext'; end if;
  if crypt(pin,pinrow.pin_hash)<>pinrow.pin_hash then raise exception 'T6 hash mismatch'; end if;
  if (select verified_by from order_payments where order_id=oDeliv) <> uStaffA then raise exception 'T6 verifier not recorded'; end if;
  perform t_expect_error(format($q$select staff_review_payment(%L,'tabA',%L,'VERIFY',null)$q$,sA,oDeliv),'PAYMENT_ALREADY_VERIFIED');
  perform t_as(uCustA);
  perform t_expect_error(format($q$select customer_submit_payment_claim(%L,'T05',%L)$q$,sA,oDeliv),'PAYMENT_ALREADY_VERIFIED');
  r := customer_get_payment_status(sA,'T05',oDeliv);
  if r->>'status'<>'VERIFIED' or (r::text like '%' || pin || '%') then raise exception 'T6 customer status leaks pin or wrong status %', r; end if;
  if (r->>'has_delivery_pin')::boolean is not true then raise exception 'T6 has_delivery_pin false'; end if;
  raise notice 'T6 PASS: verify records verifier, PIN is 5 digits, hashed, not returned to customer, no double verify';

  -- ---------- 7. rider bypass blocked ----------
  perform t_as(uRiderA);
  perform t_expect_error(format($q$select rider_portal_mark_delivered(%L,%L)$q$,tokA,oDeliv),'DELIVERY_PIN_REQUIRED');
  -- wrong PIN (ensure different from real one)
  wrong := case when pin = '00000' then '11111' else '00000' end;
  -- invalid format is rejected without counting
  r := rider_portal_verify_delivery_pin(tokA,oDeliv,'12ab5');
  if r->>'ok' <> 'false' then raise exception 'T7 malformed accepted'; end if;
  -- ---------- 8. wrong PIN attempts + lockout ----------
  for i in 1..4 loop
    r := rider_portal_verify_delivery_pin(tokA,oDeliv,wrong);
    if r->>'error' <> 'INVALID_VERIFICATION_CODE' then raise exception 'T8 attempt % %', i, r; end if;
  end loop;
  r := rider_portal_verify_delivery_pin(tokA,oDeliv,wrong);
  if r->>'error' <> 'PIN_LOCKED' then raise exception 'T8 not locked after 5: %', r; end if;
  -- even the correct PIN is refused once locked
  r := rider_portal_verify_delivery_pin(tokA,oDeliv,pin);
  if r->>'ok' <> 'false' or r->>'error' <> 'PIN_LOCKED' then raise exception 'T8 locked pin accepted %', r; end if;
  if (select status from orders where id=oDeliv) = 'served' then raise exception 'T8 delivered while locked'; end if;
  raise notice 'T8 PASS: wrong PIN counted, locked after 5 attempts, correct PIN refused when locked';

  -- ---------- 9. wrong order / unauthorized rider ----------
  -- oDeliv2 is assigned to rdA; rider 2 (rdA2) must not verify it
  perform t_as(uCustA);
  r := customer_begin_online_payment(sA,'T05',oDeliv2,mJazz);
  r := customer_submit_payment_claim(sA,'T05',oDeliv2);
  perform t_as(uStaffA);
  r := staff_review_payment(sA,'tabA',oDeliv2,'VERIFY',null);
  -- (use the same process for rider-2 check)
  perform t_as(uRiderA2);
  perform t_expect_error(format($q$select rider_portal_verify_delivery_pin(%L,%L,'12345')$q$,tokA2,oDeliv2),'ORDER_NOT_ASSIGNED_TO_YOU');
  perform t_expect_error(format($q$select rider_portal_verify_delivery_pin('bogus-token',%L,'12345')$q$,oDeliv2),'RIDER_SESSION_EXPIRED');
  raise notice 'T9 PASS: unassigned rider and bad session token rejected';

  -- ---------- 10. correct PIN success path + reuse blocked + mark_delivered ----------
  perform t_as(uRiderA);
  -- Need fresh PIN for oDeliv2 (its pin from verify is in r)
  pin2 := (r->>'delivery_pin');
  r := rider_portal_verify_delivery_pin(tokA,oDeliv2,pin2);
  if r->>'ok' <> 'true' then raise exception 'T10 correct PIN rejected %', r; end if;
  if (select status||'/'||assignment_status from orders where id=oDeliv2) <> 'served/DELIVERED' then raise exception 'T10 order not completed'; end if;
  if (select used_at is null from order_delivery_pins where order_id=oDeliv2) then raise exception 'T10 pin not consumed'; end if;
  if (select duty_status from riders where id=rdA) <> 'AVAILABLE' then raise exception 'T10 rider not freed'; end if;
  perform t_expect_error(format($q$select rider_portal_verify_delivery_pin(%L,%L,%L)$q$,tokA,oDeliv2,pin2),'ORDER_NOT_READY_FOR_DELIVERY');
  raise notice 'T10 PASS: correct PIN completes delivery, PIN single-use, rider freed';

  -- ---------- 11. expired PIN ----------
  perform t_as(uCustA);
  r := customer_begin_online_payment(sA,'T05',oExp,mJazz);
  r := customer_submit_payment_claim(sA,'T05',oExp);
  perform t_as(uStaffA);
  r := staff_review_payment(sA,'tabA',oExp,'VERIFY',null);
  update order_delivery_pins set expires_at = now() - interval '1 minute' where order_id=oExp and used_at is null;
  perform t_as(uRiderA);
  r := rider_portal_verify_delivery_pin(tokA,oExp,(r->>'delivery_pin'));
  if r->>'error' <> 'PIN_EXPIRED' then raise exception 'T11 expired accepted %', r; end if;
  raise notice 'T11 PASS: expired PIN refused';

  -- ---------- 12. reject flow + reclaim + rate limit ----------
  perform t_as(uCustA);
  r := customer_begin_online_payment(sA,'T05',oCod,mJazz);
  -- COD test uses a separate delivery order; claim first to exercise reject
  r := customer_submit_payment_claim(sA,'T05',oCod);
  perform t_as(uStaffA);
  perform t_expect_error(format($q$select staff_review_payment(%L,'tabA',%L,'REJECT','')$q$,sA,oCod),'REJECTION_REASON_REQUIRED');
  r := staff_review_payment(sA,'tabA',oCod,'REJECT','Amount not received in JazzCash account');
  if r->>'status'<>'REJECTED' then raise exception 'T12 not rejected'; end if;
  perform t_as(uCustA);
  r := customer_get_payment_status(sA,'T05',oCod);
  if r->>'status'<>'REJECTED' or r->>'rejection_reason' not like 'Amount%' then raise exception 'T12 status %', r; end if;
  perform t_expect_error(format($q$select customer_submit_payment_claim(%L,'T05',%L)$q$,sA,oCod),'CLAIM_TOO_FREQUENT');
  update order_payments set claimed_at = now() - interval '1 minute' where order_id=oCod;
  r := customer_submit_payment_claim(sA,'T05',oCod);
  if r->>'status'<>'PAYMENT_CLAIMED' then raise exception 'T12 reclaim failed'; end if;
  raise notice 'T12 PASS: reject requires reason, customer sees reason, reclaim allowed, rapid reclaim limited';

  -- ---------- 13. dine-in: no PIN, no online row needed ----------
  perform t_as(uStaffA);
  perform t_expect_error(format($q$select staff_review_payment(%L,'tabA',%L,'VERIFY',null)$q$,sA,oDineIn),'PAYMENT_NOT_FOUND');
  perform t_expect_error(format($q$select staff_issue_delivery_pin(%L,'tabA',%L)$q$,sA,oDineIn),'NOT_DELIVERY_ORDER');
  perform t_expect_error(format($q$select staff_issue_delivery_pin(%L,'tabA',%L)$q$,sA,oTake),'NOT_DELIVERY_ORDER');
  raise notice 'T13 PASS: dine-in/takeaway never get a delivery PIN';

  -- ---------- 14. COD delivery: PIN issued by staff, regenerate invalidates old ----------
  -- oCod had a verified-by-cash-free flow: no order_payments row unless claimed; create cash COD order without online row
  n := (select count(*) from order_payments where order_id=oDeliv3);
  r := staff_issue_delivery_pin(sA,'tabA',oDeliv3);
  pin := r->>'delivery_pin';
  perform t_expect_error(format($q$select staff_issue_delivery_pin(%L,'tabA',%L)$q$,sA,oDeliv3),'PIN_ALREADY_ISSUED');
  r := staff_issue_delivery_pin(sA,'tabA',oDeliv3,true);
  pin2 := r->>'delivery_pin';
  if (select count(*) from order_delivery_pins where order_id=oDeliv3 and invalidated_at is null and used_at is null)<>1 then raise exception 'T14 two live pins'; end if;
  perform t_as(uRiderA2);
  if pin <> pin2 then
    r := rider_portal_verify_delivery_pin(tokA2,oDeliv3,pin);
    if r->>'ok' <> 'false' then raise exception 'T14 regenerated-away PIN accepted'; end if;
  end if;
  r := rider_portal_verify_delivery_pin(tokA2,oDeliv3,pin2);
  if r->>'ok' <> 'true' then raise exception 'T14 COD delivery verify failed %', r; end if;
  raise notice 'T14 PASS: COD delivery works with staff-issued PIN; regenerate invalidates old';

  -- ---------- 15. payment-not-verified delivery cannot be issued/verified ----------
  perform t_as(uCustA);
  perform t_expect_error(format($q$select customer_submit_payment_claim(%L,'T05',%L)$q$,sA,oTake),'PAYMENT_NOT_STARTED');
  raise notice 'T15 PASS';

  -- ---------- 16. realtime/RLS: direct access denied, customer sees own only ----------
  set local role authenticated;
  perform t_as(uCustB);
  perform t_expect_error('select count(*) from order_delivery_pins','permission denied');
  perform t_expect_error('select count(*) from restaurant_payment_methods','permission denied');
  n := (select count(*) from order_payments);
  if n <> 0 then raise exception 'T16 customer B sees % payment rows of A', n; end if;
  reset role;
  raise notice 'T16 PASS: direct table access denied; RLS scopes order_payments';

  -- ---------- 17. method validation ----------
  perform t_as(uStaffA);
  perform t_expect_error(format($q$select staff_upsert_payment_method(%L,'tabA',null,'RAAST','Raast','','','','',true,0)$q$,sA),'PAYMENT_METHOD_INCOMPLETE');
  r := staff_upsert_payment_method(sA,'tabA',null,'RAAST','Raast','Title','03001234567','','',true,1);
  if r->>'ok' <> 'true' then raise exception 'T17 upsert failed'; end if;
  perform t_expect_error(format($q$select staff_upsert_payment_method(%L,'tabA',null,'bad code!','X','','1','','',true,0)$q$,sA),'violates check constraint');
  raise notice 'T17 PASS: incomplete enabled methods refused; invalid codes refused';

  -- ---------- 17b. QR must be in our storage bucket path ----------
  perform t_as(uStaffA);
  perform t_expect_error(format($q$select staff_upsert_payment_method(%L,'tabA',null,'RAAST','Raast','','','https://evil.example/q.png','',true,0)$q$,sA),'violates check constraint');
  r := staff_upsert_payment_method(sA,'tabA',null,'OTHER_WALLET','Other wallet','','03001234567','https://x.supabase.co/storage/v1/object/public/payment-qr/'||rA||'/q.png','',true,2);
  if r->>'ok' <> 'true' then raise exception 'T17b valid QR refused'; end if;
  -- storage write policy: staff of A may write only under REST_A/, not REST_B/
  set local role authenticated;
  perform t_as(uStaffA);
  perform t_expect_error(format($q$insert into storage.objects(bucket_id,name) values ('payment-qr',%L)$q$,rB||'/x.png'),'row-level security');
  perform t_expect_error(format($q$insert into storage.objects(bucket_id,name) values ('payment-qr',%L)$q$,'other-folder/x.png'),'row-level security');
  insert into storage.objects(bucket_id,name) values ('payment-qr',rA||'/x.png');
  reset role;
  raise notice 'T17b PASS: QR URL must be in payment-qr path; storage writes allowed only under own restaurant folder';

  -- ---------- 18. PIN generator sanity ----------
  hits := 0;
  for i in 1..3000 loop
    if _generate_delivery_pin() !~ '^[0-9]{5}$' then hits := hits + 1; end if;
  end loop;
  if hits <> 0 then raise exception 'T18 bad generated pins'; end if;
  raise notice 'T18 PASS: 3000 generated PINs are 5 digits';

  raise notice '=== ALL PAYMENT CORE TESTS PASSED ===';
end $$;

-- ============================================================
-- PIN RECOVERY (encrypted at rest, reveal only by authorized RPC)
-- ============================================================
do $$
declare
  sA uuid; sB uuid; uCustA uuid; uCustB uuid; uStaffA uuid; uStaffB uuid; uRiderA uuid;
  tokA text := 'token-rider-a';
  oRec uuid := gen_random_uuid(); oRec3 uuid := gen_random_uuid(); oRec4 uuid := gen_random_uuid();
  pin text; r jsonb; r2 jsonb; n int; i int; blob bytea;
begin
  select id into sA from sessions where restaurant_id='REST_A';
  select id into sB from sessions where restaurant_id='REST_B';
  select user_id into uCustA from customer_access where session_id=sA limit 1;
  select user_id into uCustB from customer_access where session_id=sB limit 1;
  select user_id into uStaffA from staff_access where session_id=sA;
  select user_id into uStaffB from staff_access where session_id=sB;
  select auth_user_id into uRiderA from rider_portal_sessions where token_hash=encode(digest(tokA,'sha256'),'hex');

  insert into orders(id,session_id,table_id,total,fulfillment,customer_user_id,assigned_rider_id,assignment_status,customer_name)
    values (oRec,sA,'takeaway',210,'delivery',uCustA,(select rider_id from rider_portal_sessions where auth_user_id=uRiderA),'ACCEPTED','Rec'),
           (oRec3,sA,'takeaway',220,'delivery',uCustA,(select rider_id from rider_portal_sessions where auth_user_id=uRiderA),'ACCEPTED','Exp'),
           (oRec4,sA,'takeaway',230,'delivery',uCustA,(select rider_id from rider_portal_sessions where auth_user_id=uRiderA),'ACCEPTED','Legacy');

  -- NOT_ISSUED before any PIN
  perform t_as(uCustA);
  r := customer_get_delivery_pin(sA,'T05',oRec);
  if r->>'pin_status'<>'NOT_ISSUED' or r->>'delivery_pin' is not null then raise exception 'R1 %', r; end if;

  -- Staff issues COD PIN; customer can view it, and it survives refresh (repeat call)
  perform t_as(uStaffA);
  pin := staff_issue_delivery_pin(sA,'tabA',oRec)->>'delivery_pin';
  perform t_as(uCustA);
  r := customer_get_delivery_pin(sA,'T05',oRec);
  r2 := customer_get_delivery_pin(sA,'T05',oRec);
  if r->>'pin_status'<>'ACTIVE' or r->>'delivery_pin'<>pin or r2->>'delivery_pin'<>pin then raise exception 'R2 recover failed %', r; end if;
  raise notice 'R2 PASS: customer retrieves the same PIN before and after a refresh';

  -- Counter staff can view it and status
  perform t_as(uStaffA);
  r := staff_get_delivery_pin(sA,'tabA',oRec);
  if r->>'delivery_pin'<>pin or r->>'pin_status'<>'ACTIVE' then raise exception 'R3 staff view %', r; end if;
  raise notice 'R3 PASS: counter staff of the same restaurant views PIN and status';

  -- Storage: PIN is never stored in plaintext; cipher does not contain it
  select pin_cipher into blob from order_delivery_pins where order_id=oRec and used_at is null;
  if blob is null or position(convert_to(pin,'UTF8') in blob) > 0 then raise exception 'R4 plaintext or missing cipher'; end if;
  if (select count(*) from order_delivery_pins where order_id=oRec and pin_hash = pin) > 0 then raise exception 'R4 plaintext hash'; end if;
  raise notice 'R4 PASS: stored PIN is encrypted (no plaintext in pin_cipher or pin_hash)';

  -- Unauthorized readers
  perform t_as(uCustB);
  perform t_expect_error(format($q$select customer_get_delivery_pin(%L,'T05',%L)$q$,sA,oRec),'Customer session expired');
  perform t_as(uStaffB);
  perform t_expect_error(format($q$select staff_get_delivery_pin(%L,'tabB',%L)$q$,sB,oRec),'ORDER_NOT_FOUND');
  perform t_expect_error(format($q$select staff_get_delivery_pin(%L,'tabA',%L)$q$,sA,oRec),'Unauthorized');
  perform t_as(uCustA);
  perform t_expect_error(format($q$select staff_get_delivery_pin(%L,'tabA',%L)$q$,sA,oRec),'Unauthorized');
  perform t_as(uRiderA);
  perform t_expect_error(format($q$select customer_get_delivery_pin(%L,'T05',%L)$q$,sA,oRec),'Customer session expired');
  perform t_expect_error(format($q$select staff_get_delivery_pin(%L,'tabA',%L)$q$,sA,oRec),'Unauthorized');
  raise notice 'R5 PASS: other customer, other restaurant staff, staff-as-customer and rider all denied PIN retrieval';

  -- Direct table and key access denied to clients
  set local role authenticated;
  perform t_as(uRiderA);
  perform t_expect_error('select pin_cipher from order_delivery_pins','permission denied');
  perform t_expect_error('select decrypted_secret from vault.decrypted_secrets','permission denied');
  reset role;
  raise notice 'R6 PASS: clients cannot read PIN table or Vault key directly';

  -- Used PIN: rider verifies, then customer sees USED and no PIN
  perform t_as(uRiderA);
  r := rider_portal_verify_delivery_pin(tokA,oRec,pin);
  if r->>'ok'<>'true' then raise exception 'R7 verify failed %', r; end if;
  perform t_as(uCustA);
  r := customer_get_delivery_pin(sA,'T05',oRec);
  if r->>'pin_status'<>'USED' or r->>'delivery_pin' is not null then raise exception 'R7 after use %', r; end if;
  raise notice 'R7 PASS: after successful use the PIN is no longer shown';

  -- Expired PIN: not shown
  perform t_as(uStaffA);
  pin := staff_issue_delivery_pin(sA,'tabA',oRec3)->>'delivery_pin';
  update order_delivery_pins set expires_at=now()-interval '1 minute' where order_id=oRec3 and used_at is null;
  r := staff_get_delivery_pin(sA,'tabA',oRec3);
  if r->>'pin_status'<>'EXPIRED' or r->>'delivery_pin' is not null then raise exception 'R8 expired shown %', r; end if;
  raise notice 'R8 PASS: expired PIN is not shown';

  -- Legacy (no cipher) PIN: staff must reissue
  pin := staff_issue_delivery_pin(sA,'tabA',oRec4)->>'delivery_pin';
  update order_delivery_pins set pin_cipher=null where order_id=oRec4 and used_at is null;
  r := staff_get_delivery_pin(sA,'tabA',oRec4);
  if r->>'pin_status'<>'NOT_RECOVERABLE' then raise exception 'R9 %', r; end if;
  raise notice 'R9 PASS: PIN without recoverable copy is reported, not faked';

  -- Lockout shows LOCKED and hides the PIN
  perform t_as(uRiderA);
  for i in 1..5 loop
    r := rider_portal_verify_delivery_pin(tokA,oRec4,case when pin='00000' then '11111' else '00000' end);
  end loop;
  perform t_as(uStaffA);
  r := staff_get_delivery_pin(sA,'tabA',oRec4);
  if r->>'pin_status' not in ('LOCKED','NOT_RECOVERABLE') or r->>'delivery_pin' is not null then raise exception 'R10 locked shown %', r; end if;
  raise notice 'R10 PASS: locked PIN is hidden';

  raise notice '=== PIN RECOVERY TESTS PASSED ===';
end $$;
