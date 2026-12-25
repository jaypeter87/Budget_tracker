-- =====================================================================
-- Budget Tracker: contratos/acordos nos anexos dos custos dos eventos
--
-- Correr UMA vez no Supabase: SQL Editor > New query > colar tudo > Run.
-- Precisa do supabase/anexos.sql. Pode ser corrido de novo.
--
-- O que faz: a tabela anexos passa a aceitar também o tipo "contrato".
-- Os anexos que já existem e as regras de acesso não mudam.
-- =====================================================================

alter table public.anexos drop constraint if exists anexos_tipo_check;
alter table public.anexos add constraint anexos_tipo_check
  check (tipo in ('orcamento','contrato','fatura','comprovativo'));

-- Para confirmar: a regra deve incluir 'contrato'
-- select pg_get_constraintdef(oid) from pg_constraint where conname = 'anexos_tipo_check';
