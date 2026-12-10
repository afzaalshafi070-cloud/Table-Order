-- Run ONLY after the updated frontend has been deployed and the Rider Portal
-- PIN entry flow has been verified on a test delivery.
-- This makes every newly created delivery order require server-side PIN use.
insert into app_settings(key, value)
values ('delivery_pin_enforced', 'true')
on conflict (key) do update set value = 'true';

-- Existing orders are intentionally not backfilled. They keep their current
-- delivery_verification_required value so in-flight deliveries are not blocked.
