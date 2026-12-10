# Rollback Guide: Payment Verification + Delivery PIN

## If the frontend has a problem

1. Roll back the Vercel deployment to the previous working frontend.
2. Keep the database migration in place initially. It is additive and the enforcement switch remains separate.
3. If the activation script was run, disable enforcement for newly created delivery orders:

```sql
update app_settings set value = 'false' where key = 'delivery_pin_enforced';
```

4. Existing orders with `delivery_verification_required = true` remain flagged. Do not force-complete them through the old RPC. Complete or safely reconcile those orders using an authorized staff process and the PIN RPC.

## If the SQL migration fails

- Do not continue deployment.
- Save the full SQL error output.
- Restore from the pre-migration backup if the database is in an inconsistent state.
- Do not manually drop the new tables or functions without reviewing dependencies.

## Important

Do not delete Vault secrets, payment records, payment audit events, PIN records, or the `payment-qr` bucket as an improvised rollback. They may be needed for audit and recovery. If full schema removal is required, prepare a reviewed reverse migration against the actual live schema first.
