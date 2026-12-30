-- =====================================================================
-- Budget Tracker: links em cada orçamento das rubricas
--
-- Correr UMA vez no Supabase: SQL Editor > New query > colar tudo > Run.
-- Precisa do supabase/evento_orcamentos.sql.
-- Pode ser corrido de novo sem problema (não duplica nada).
--
-- Guarda os links como lista: [{"url":"https://…","nome":"…"}].
-- Os orçamentos que já existem ficam sem links; nada mais muda.
-- =====================================================================
alter table public.evento_pedidos
  add column if not exists links jsonb default '[]'::jsonb
  check (links is null or jsonb_typeof(links) = 'array');

notify pgrst, 'reload schema';
