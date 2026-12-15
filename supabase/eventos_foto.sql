-- =====================================================================
-- Foto do evento: coluna opcional "foto" na tabela eventos
-- Correr UMA vez no Supabase: SQL Editor > New query > colar > Run.
-- Pode ser corrido de novo sem problema (não duplica nada).
-- =====================================================================

alter table public.eventos add column if not exists foto text;

-- Faz a API do Supabase (PostgREST) reconhecer já a coluna nova.
-- Sem isto, o erro "Could not find the 'foto' column ... in the schema cache" pode continuar uns minutos.
notify pgrst, 'reload schema';
