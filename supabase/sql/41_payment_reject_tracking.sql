-- ============================================================================
-- 41_payment_reject_tracking.sql
-- ----------------------------------------------------------------------------
-- কী করে
--   অ্যাডমিন যখন কোনো bKash/Nagad পেমেন্টের তথ্য "মেলেনি" বলে ফেরত পাঠান,
--   তখন কতবার ফেরত গেছে, শেষ কারণ কী, আর পুরো ইতিহাস — এই তিনটে অর্ডারে
--   রাখা হয়। কোড (app/api/foisal/orders, app/api/payments/status,
--   /account/orders, /payment/[method]) এগুলো আগে থেকেই পড়ত/লিখত, কিন্তু
--   কোনো SQL ফাইলে কলামগুলো ছিল না (5D audit, `npm run db:columns`)।
--   ফলে "তথ্য মেলেনি" বোতাম ডেটাবেসে error দিত।
--
-- নিরাপত্তা
--   • orders-এ গ্রাহকের শুধু নিজের অর্ডার পড়ার পলিসি আছে; লেখার পলিসি শুধু
--     is_admin()। তাই গ্রাহক কখনো নিজের reject-count শূন্য করে বেশি চেষ্টা
--     নিতে পারবে না (scripts/test-custom-roles.mjs এটা যাচাই করে)।
--   • মাপের সীমা: কারণ ≤ ৫০০ অক্ষর, ইতিহাস JSON array (কোড শেষ ২০টা রাখে)।
--
-- দুইবার চালালেও নিরাপদ। কোনো ডেটা মুছি না।
-- ============================================================================

alter table public.orders
  add column if not exists payment_reject_count integer not null default 0;
alter table public.orders
  add column if not exists payment_reject_reason text;
alter table public.orders
  add column if not exists payment_reject_history jsonb not null default '[]'::jsonb;

alter table public.orders drop constraint if exists orders_payment_reject_count_range;
alter table public.orders add constraint orders_payment_reject_count_range
  check (payment_reject_count between 0 and 100);

alter table public.orders drop constraint if exists orders_payment_reject_reason_len;
alter table public.orders add constraint orders_payment_reject_reason_len
  check (payment_reject_reason is null or char_length(payment_reject_reason) <= 500);

alter table public.orders drop constraint if exists orders_payment_reject_history_array;
alter table public.orders add constraint orders_payment_reject_history_array
  check (jsonb_typeof(payment_reject_history) = 'array');

comment on column public.orders.payment_reject_count is
  'How many times an admin sent this order''s payment details back as not matching. Server-written only.';
comment on column public.orders.payment_reject_reason is
  'The latest reason the admin gave when sending the payment back. Shown to the customer.';
comment on column public.orders.payment_reject_history is
  'Every rejection as {reason, rejected_at, rejected_by}; the route keeps the last 20.';

-- ============================================================================
-- যাচাই
--   select order_no, payment_status, payment_reject_count, payment_reject_reason
--     from public.orders where payment_reject_count > 0 order by updated_at desc;
--
-- ROLLBACK:
--   alter table public.orders drop column if exists payment_reject_history,
--     drop column if exists payment_reject_reason, drop column if exists payment_reject_count;
--
-- DONE.
