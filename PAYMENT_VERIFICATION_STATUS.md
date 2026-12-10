# Payment Verification + Delivery PIN: Final Integrated Source Status

Status: **Frontend and backend integration added to this project source. Production deployment and live Supabase verification are still required.**

## Implemented in this revision

### Restaurant settings
- Added a multi-method payment manager in Settings > Payment.
- Supports JazzCash, Easypaisa, Bank Transfer, Raast and an Other method code.
- Supports account title, account number/IBAN, instructions, QR upload, enable/disable, edit and delete.
- QR uploads use the `payment-qr` bucket and `<restaurant_id>/...` object path.
- Existing legacy single-method theme settings are retained for backward compatibility.
- Migration imports valid legacy single-method configuration into the new payment-method table.

### Customer portal
- Loads enabled payment methods through `customer_list_payment_methods`.
- Shows configured method, account details, QR and instructions in checkout.
- Creates the order first, then starts the server-side online payment record.
- Adds a customer order payment panel with status, claim submission, retry after rejection, and WhatsApp assistance.
- Claim submission never confirms payment.
- Delivery customer panel retrieves the PIN through `customer_get_delivery_pin`, which checks customer ownership server-side.

### Counter dashboard
- Adds a payment claim queue with initial load, polling and Realtime refresh.
- Staff can confirm or reject claims through `staff_review_payment`.
- Rejection requires a reason.
- Displays active delivery PINs to authorized staff.
- Adds COD delivery PIN issuance and reissue for expired/locked PINs.

### Rider portal
- Replaces the old direct delivery-completion button with five-digit PIN entry.
- Calls `rider_portal_verify_delivery_pin` only.
- Displays invalid, expired, locked and success states.
- SQL verification now accepts normal active delivery states: ACCEPTED, PICKING_UP and OUT_FOR_DELIVERY.

### Database/security
- Retains the REV3 Vault-backed encrypted PIN display design plus bcrypt hash verification.
- Customer and staff PIN retrieval use separate authorization-checked RPCs.
- Riders do not receive a PIN retrieval RPC.
- Delivery PIN enforcement remains OFF in the core migration to preserve rollout safety.
- Added `ACTIVATE_DELIVERY_PIN_ENFORCEMENT.sql`, which must only be run after the updated frontend is deployed and tested.

## Required production order

1. Back up the Supabase database.
2. Confirm Supabase Vault is enabled.
3. Apply `supabase/PAYMENT_VERIFICATION_CORE_2027_01.sql` after its documented prerequisite migrations.
4. Deploy this updated frontend.
5. Test online table/takeaway/delivery, COD delivery, customer PIN display, rider PIN verification and restaurant isolation.
6. Only after successful tests, run `supabase/ACTIVATE_DELIVERY_PIN_ENFORCEMENT.sql`.

Do not run the activation script before the updated Rider Portal is live.

## Important limitations

- No live Supabase project credentials were available in this workspace. Live schema compatibility, RPC execution, Vault permissions, RLS, Storage and Realtime have not been verified here.
- The full Vite production build could not be run because `npm ci` did not finish in this environment and Vite was unavailable. Run `npm ci` and `npm run build` in a network-enabled environment before deployment.
- Browser/E2E tests and real multi-device tests were not run.
- SQL behavioral tests were not re-run in this workspace because PostgreSQL/psql is unavailable. The inherited REV3 report records 19 SQL test groups on a test-stub database, not a live Supabase database. The migration and test stub were updated in this revision, so rerun the SQL tests before production.
- Online payment is manual verification only. The application does not confirm JazzCash/Easypaisa/bank transfers automatically.
- COD PIN issuance is a staff action in the Counter Dashboard. Cash collection status remains separate from delivery completion.

This document intentionally distinguishes source implementation from production validation.
- Payment methods are configured immediately after restaurant registration in Settings > Payment. The existing self-registration RPC/form was deliberately left unchanged to avoid altering the established registration/authentication flow.
- Customer payment status is refreshed through an authorization-checked RPC poll every five seconds. Counter payment claims use Supabase Realtime plus a polling fallback. Customers are not granted direct SELECT access to `order_payments`, which prevents exposure of internal staff-verifier fields.
