-- ============ Cobrança automática (n8n a cada 30 min) ============
-- Lista quem está na rotina, tem WhatsApp e ainda não enviou o questionário inicial (ou teve o questionário devolvido).
alter table rot_links add column if not exists ult_cobranca timestamptz;
alter table rot_links add column if not exists cobrancas int not null default 0;

create or replace function rot_n8n_pendentes(p_chave text) returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare v jsonb;
begin
  perform rot_chave_ok(p_chave);
  select coalesce(jsonb_agg(jsonb_build_object('funcionario_id', a.id, 'nome', split_part(trim(a.nome),' ',1), 'whatsapp', l.whatsapp,
           'link', 'https://tudomixestoque.com.br/rotina.html?t='||l.token, 'cobrancas', l.cobrancas) order by a.nome), '[]')
    into v
    from adm_funcionarios a join rot_links l on l.funcionario_id=a.id
   where a.ativo and l.ativo and l.whatsapp is not null
     and not exists(select 1 from rot_perfis p where p.funcionario_id=a.id and p.status<>'devolvido');
  return v;
end $$;

create or replace function rot_n8n_cobrado(p_chave text, p_func bigint) returns void language plpgsql security definer set search_path to 'public' as $$
begin
  perform rot_chave_ok(p_chave);
  update rot_links set ult_cobranca=now(), cobrancas=cobrancas+1 where funcionario_id=p_func;
end $$;

grant execute on function rot_n8n_pendentes(text), rot_n8n_cobrado(text,bigint) to anon, authenticated;
