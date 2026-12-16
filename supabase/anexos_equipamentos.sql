-- =====================================================================
-- Budget Tracker: anexos extra nos equipamentos (tab Anexos)
--
-- Correr UMA vez no Supabase: SQL Editor > New query > colar tudo > Run.
-- Precisa do supabase/equipamentos.sql. Pode ser corrido de novo.
--
-- O que faz:
--   * equipamento_anexos aceita novos tipos: seguro, contrato (de
--     assistência), comprovativo (de pagamento), fotografia e outro;
--   * cada anexo ganha uma descrição e notas livres.
-- As regras de acesso não mudam: quem vê o equipamento vê, acrescenta,
-- edita e elimina os seus anexos.
-- =====================================================================

alter table public.equipamento_anexos add column if not exists descricao text;
alter table public.equipamento_anexos add column if not exists notas     text;

alter table public.equipamento_anexos drop constraint if exists equipamento_anexos_tipo_check;
alter table public.equipamento_anexos add constraint equipamento_anexos_tipo_check
  check (tipo in ('fatura','garantia','manual','seguro','contrato','comprovativo','fotografia','outro'));

-- Para confirmar: deve mostrar as colunas descricao e notas
-- select column_name from information_schema.columns
--  where table_schema = 'public' and table_name = 'equipamento_anexos' order by ordinal_position;
