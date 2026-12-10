-- ============================================================
--  CAMON · DESCRIZIONE DELL'ACQUA
--
--  Nel menu l'acqua naturale aveva come descrizione
--  "Naturale Naturale" (parola ripetuta per errore).
--  Lancialo in Supabase > SQL Editor.
-- ============================================================

update public.products
   set description = 'Acqua naturale'
 where name = 'ACQUA' and description = 'Naturale Naturale';

select name, description from public.products where category = 'analcolico' order by sort;
