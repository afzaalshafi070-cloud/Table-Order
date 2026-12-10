# Deployment Guide: Payment Verification + Delivery PIN

## Before starting

- Keep a backup of the Supabase database.
- Do not deploy this feature to a live restaurant during peak service.
- Confirm that the existing Table Order prerequisite migrations have already been applied: `schema.sql`, `PHASE1_RIDER_FOUNDATION.sql`, and `FINAL_PRODUCTION_2026_10_08.sql` (plus the other migrations already used by your current production app).
- Enable the Supabase Vault extension before running the payment migration.
- Do not expose the Supabase service-role key in Vite/browser environment variables.

## Step 1: Apply the payment migration

Run this file in Supabase SQL Editor:

`supabase/PAYMENT_VERIFICATION_CORE_2027_01.sql`

The migration creates/uses the `payment-qr` Storage bucket, payment method/payment/audit tables, PIN tables, policies and RPC functions. It also creates the server-only Vault secret if it does not already exist.

The migration intentionally leaves `delivery_pin_enforced` set to `false` for a safe staged rollout.

## Step 2: Deploy the frontend

From the project root, run:

```bash
npm ci
npm run test:i18n
npm run test:print
npm run audit:i18n:release
npm run build
```

If the build succeeds, deploy the generated `dist/` directory using the existing Vercel/GitHub deployment workflow. Do not change environment variables unless your existing Supabase URL and anon key are missing.

## Step 3: Configure a test restaurant

1. Sign in to the Counter Dashboard.
2. Open Settings > Payment.
3. Add a payment method and supply an account number or QR image.
4. Save and confirm the method appears in the list.
5. Set the restaurant WhatsApp number in the existing WhatsApp settings.

If no new payment methods are enabled, customers are shown cash/COD only.

## Step 4: Test before enabling mandatory PIN enforcement

Use a test restaurant and test orders.

- Online payment: customer chooses method, sees account details/QR, places order, submits claim, counter receives claim, staff manually checks the actual transaction, then confirms or rejects.
- Online delivery: staff verification issues the PIN; customer sees it; counter can view it; rider enters it after delivery.
- COD delivery: counter issues the PIN from the payment verification panel; customer sees it; rider verifies it.
- Verify invalid, expired, used and repeated PIN attempts.
- Verify dine-in and takeaway workflows remain unchanged.

## Step 5: Enable PIN enforcement

Only after the updated Rider Portal is deployed and the test delivery succeeds, run:

`supabase/ACTIVATE_DELIVERY_PIN_ENFORCEMENT.sql`

This makes newly created delivery orders require server-side PIN verification. Existing orders are not backfilled, so in-flight deliveries are not unexpectedly blocked.

## Step 6: Final check

- Confirm a new delivery order has `delivery_verification_required = true`.
- Confirm the old `rider_portal_mark_delivered` RPC rejects completion for a newly flagged order until the PIN is consumed.
- Confirm `rider_portal_verify_delivery_pin` completes it with a valid PIN.
- Confirm customer/staff can retrieve PIN while rider cannot.
- Confirm restaurant A cannot view restaurant B payment methods, claims or PINs.

## Required secrets/configuration

No new Vite secret is introduced. The delivery PIN encryption key is stored in Supabase Vault and is never sent to the browser. Keep the existing `VITE_SUPABASE_URL` and `VITE_SUPABASE_ANON_KEY` configuration unchanged.

## Storage

The migration creates `payment-qr` as a public-read bucket because customers need to load QR images. Upload/update/delete are scoped to the restaurant's authenticated staff folder. Do not put account numbers or other sensitive text files in this bucket.

Note: payment methods are set up after registration from Settings > Payment. The existing restaurant self-registration RPC was not modified; this avoids changing the current registration and authentication contract.
