# Changelog: Payment + Delivery Verification Integration

## Added
- Multi-method restaurant payment settings manager.
- Customer payment method chooser and QR/account detail display.
- Customer online payment claim and retry flow.
- Customer WhatsApp payment assistance link.
- Customer payment status and delivery PIN display panel.
- Counter payment claim queue with polling and Supabase Realtime refresh.
- Staff confirm/reject actions with rejection reason.
- Counter delivery PIN display and COD PIN issuance.
- Rider five-digit PIN entry and server-side verification.
- Separate post-deployment activation script for mandatory PIN enforcement.

## Updated
- Customer Portal now starts online payment after successful order creation.
- Payment migration imports compatible legacy single-method theme settings.
- Rider PIN RPC accepts ACCEPTED, PICKING_UP and OUT_FOR_DELIVERY states.
- Customer-safe payment status returns the configured payment method ID for retry.
- Test prerequisite stub includes the production sessions.theme column.

## Preserved
- Existing order creation RPC and customer cart behavior.
- Existing table, takeaway and delivery order models.
- Existing SaaS subscription payment system.
- Existing staff authentication and restaurant-scoped RPC authorization.
- Existing cash/COD path; COD PIN issuance remains a separate staff action.
