-- ============================================================
--  SOLO PER LA DEMO (spine-prova.html): persone e tessere finte
-- ============================================================
insert into auth.users (id, email) values
  ('11111111-1111-1111-1111-111111111111', 'giulia@prova'),
  ('22222222-2222-2222-2222-222222222222', 'luca@prova'),
  ('33333333-3333-3333-3333-333333333333', 'marco@prova');
update public.profiles set first_name = 'Giulia', last_name = 'Rossi', eta_verificata = true
 where id = '11111111-1111-1111-1111-111111111111';
update public.profiles set first_name = 'Luca', last_name = 'Bianchi'
 where id = '22222222-2222-2222-2222-222222222222';
update public.profiles set first_name = 'Marco', last_name = '(staff)', is_staff = true, eta_verificata = true
 where id = '33333333-3333-3333-3333-333333333333';
update public.wallets set balance_cents = 1000000 where user_id = '11111111-1111-1111-1111-111111111111';
update public.wallets set balance_cents = 1000000 where user_id = '22222222-2222-2222-2222-222222222222';
insert into public.nfc_cards (uid, user_id, active) values ('04CCDD', '22222222-2222-2222-2222-222222222222', true);
insert into public.nfc_cards (uid, user_id, active, saldo_cents, eta_verificata, etichetta)
values ('04AABB', null, true, 1000000, true, 'Braccialetto 12');
