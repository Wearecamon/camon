-- ============================================================
--  CAMON · SBLOCCO DEI GIOCHI CON L'AI
--  L'argomento libero del Trivial chiama l'AI, che si paga a
--  richiesta. Non deve essere blindato: basta tenere fuori il
--  grosso di chi gioca da casa senza essere cliente.
--
--  Si gioca se vale una delle due:
--   1. stasera hai consumato con la tessera (spina, ordine, totem);
--   2. hai il codice della serata, che lo staff vede nell'area
--      titolare (scheda Giochi) e cambia da solo ogni mattina
--      alle 8:00, come lo shot omaggio.
--
--  Da eseguire nel SQL Editor DOPO 07 e 08 (usa is_staff e
--  shot_reset_point).
-- ============================================================

-- segreto da cui nasce il codice: nessuna policy, quindi dal
-- telefono non si legge; lo usano solo le funzioni qui sotto
create table if not exists public.ai_segreto (
  id      boolean primary key default true check (id),
  segreto text not null
);
alter table public.ai_segreto enable row level security;
insert into public.ai_segreto (segreto)
  values (md5(random()::text || clock_timestamp()::text))
  on conflict (id) do nothing;

-- ------------------------------------------------------------
--  Codice della serata: 4 cifre, cambia alle 8:00 di Torino
-- ------------------------------------------------------------
create or replace function public.ai_codice_serata()
returns text
language sql stable security definer set search_path = public as $$
  select lpad((abs(hashtext(s.segreto || (public.shot_reset_point() at time zone 'Europe/Rome')::date::text)) % 10000)::text, 4, '0')
    from public.ai_segreto s;
$$;
revoke all on function public.ai_codice_serata() from public, anon, authenticated;

-- ------------------------------------------------------------
--  Lo staff legge il codice da mostrare o dire ai clienti
-- ------------------------------------------------------------
create or replace function public.ai_codice_staff()
returns text
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_staff() then
    raise exception 'Solo lo staff';
  end if;
  return public.ai_codice_serata();
end $$;
revoke all on function public.ai_codice_staff() from public;
grant execute on function public.ai_codice_staff() to authenticated;

-- ------------------------------------------------------------
--  Controllo usato dal server del Trivial prima di chiamare l'AI
-- ------------------------------------------------------------
create or replace function public.ai_sblocco(p_codice text default null)
returns boolean
language plpgsql stable security definer set search_path = public as $$
begin
  if p_codice is not null and trim(p_codice) = public.ai_codice_serata() then
    return true;
  end if;
  return auth.uid() is not null and exists (
    select 1 from public.transactions
     where user_id = auth.uid()
       and type = 'spend'
       and created_at >= public.shot_reset_point()
  );
end $$;
revoke all on function public.ai_sblocco(text) from public;
grant execute on function public.ai_sblocco(text) to anon, authenticated;

-- controllo: il codice di stasera
select public.ai_codice_serata() as codice_di_stasera;
