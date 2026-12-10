-- ============================================================
--  CAMON · QUANTE PERSONE STASERA AL TAVOLO CONDIVISO
--
--  Nella pagina Prenota, sotto "Tavolo condiviso", l'app mostra
--  "N persone stasera al tavolo condiviso" con i numeri VERI.
--  Questa funzione restituisce solo il totale (nessun nome, nessun
--  dato personale), quindi la puo' chiamare anche chi non e'
--  loggato. Conta le prenotazioni attive di oggi (ora di Roma).
--
--  Lancialo in Supabase > SQL Editor.
-- ============================================================

create or replace function public.condivisi_stasera()
returns integer
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(sum(coalesce(people, 1)), 0)::integer
    from public.bookings
   where booking_type = 'shared'
     and status = 'attiva'
     and booking_date = (now() at time zone 'Europe/Rome')::date;
$$;

revoke all on function public.condivisi_stasera() from public;
grant execute on function public.condivisi_stasera() to anon, authenticated;

select public.condivisi_stasera() as persone_stasera;
