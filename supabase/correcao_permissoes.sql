-- =====================================================================
-- Correção: "Sem permissão" ao criar um evento ou um equipamento novo
--
-- Correr UMA vez no Supabase: SQL Editor > New query > colar > Run.
-- Pode ser corrido de novo sem problema.
--
-- Causa: a app grava com "upsert" (inserir ou atualizar). Nesse caso o
-- Postgres exige que a linha nova passe também a regra de leitura, e essa
-- regra procurava o registo na própria tabela, onde ele ainda não existe.
-- Agora a regra aceita logo quem é o dono da linha.
-- =====================================================================

drop policy if exists eventos_ver     on public.eventos;
drop policy if exists eventos_alterar on public.eventos;
create policy eventos_ver     on public.eventos for select to authenticated
  using (dono_id = auth.uid() or public.bt_ve_evento(id::text));
create policy eventos_alterar on public.eventos for update to authenticated
  using (dono_id = auth.uid() or public.bt_ve_evento(id::text))
  with check (dono_id = auth.uid() or public.bt_ve_evento(id::text));

do $$
begin
  if to_regclass('public.equipamentos') is not null then
    execute 'drop policy if exists equipamentos_ver on public.equipamentos';
    execute 'drop policy if exists equipamentos_alterar on public.equipamentos';
    execute 'create policy equipamentos_ver on public.equipamentos for select to authenticated
      using (dono_id = auth.uid() or public.bt_ve_equipamento(id))';
    execute 'create policy equipamentos_alterar on public.equipamentos for update to authenticated
      using (dono_id = auth.uid() or public.bt_ve_equipamento(id))
      with check (dono_id = auth.uid() or public.bt_ve_equipamento(id))';
  end if;
end $$;

notify pgrst, 'reload schema';
