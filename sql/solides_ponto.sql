-- ============================================================
-- Integração Sólides Ponto (antigo Tangerino) → ADM TudoMix · Ponto
-- O n8n puxa todo dia as marcações de cada colaborador na Sólides
-- e grava aqui como "Marcações do dia" (origem = solides).
-- Rodar uma vez no SQL Editor do Supabase.
-- ============================================================

alter table adm_funcionarios add column if not exists solides_id bigint;
alter table adm_funcionarios add column if not exists solides_nome text;
create unique index if not exists adm_func_solides_id on adm_funcionarios(solides_id) where solides_id is not null;

alter table adm_ponto add column if not exists origem text;
alter table adm_ponto add column if not exists solides_dados jsonb;
alter table adm_ponto add column if not exists solides_sinc_em timestamptz;
create index if not exists adm_ponto_func_dia on adm_ponto(funcionario_id, data_operacao);

-- Configuração (token fica só no banco; ninguém lê pela tela, só o n8n com a chave)
create table if not exists solides_config(
  id int primary key default 1 check (id=1),
  token text, webhook_url text, ativo boolean not null default true,
  colaboradores jsonb, alterado_em timestamptz);
insert into solides_config(id) values (1) on conflict do nothing;

create table if not exists solides_sinc(
  id bigserial primary key, em timestamptz not null default now(), origem text default 'n8n',
  ok boolean not null default true, de date, ate date, colaboradores int, dias int,
  inseridos int default 0, atualizados int default 0, ignorados int default 0,
  nao_vinculados jsonb, erro text);

alter table solides_config enable row level security;
alter table solides_sinc enable row level security;
revoke all on solides_config from anon, authenticated;
revoke all on solides_sinc from anon, authenticated;

-- nome sem acento e minúsculo, para casar os nomes da Sólides com os do sistema
create or replace function sol_norm(t text) returns text language sql immutable as $$
 select trim(regexp_replace(lower(translate(coalesce(t,''),
  'ÁÀÂÃÄáàâãäÉÈÊËéèêëÍÌÎÏíìîïÓÒÔÕÖóòôõöÚÙÛÜúùûüÇçÑñ',
  'AAAAAaaaaaEEEEeeeeIIIIiiiiOOOOOoooooUUUUuuuuCcNn')), '\s+', ' ', 'g')) $$;

-- ---------- tela (só o Iago) ----------
create or replace function adm_solides_status() returns jsonb language plpgsql stable security definer set search_path to 'public' as $$
declare c solides_config;
begin
 if not adm_master() then raise exception 'Só o gestor acessa a integração com a Sólides.'; end if;
 select * into c from solides_config where id=1;
 return jsonb_build_object(
  'token_ok', coalesce(c.token,'')<>'',
  'token_fim', case when coalesce(c.token,'')<>'' then right(c.token,4) end,
  'webhook_url', c.webhook_url, 'ativo', c.ativo, 'alterado_em', c.alterado_em,
  'colaboradores', coalesce(c.colaboradores,'[]'::jsonb),
  'sinc', coalesce((select jsonb_agg(to_jsonb(s) order by s.id desc) from (select * from solides_sinc order by id desc limit 15) s),'[]'::jsonb));
end $$;

create or replace function adm_solides_salvar(p_token text, p_webhook text, p_ativo boolean) returns void language plpgsql security definer set search_path to 'public' as $$
begin
 if not adm_master() then raise exception 'Só o gestor altera a integração com a Sólides.'; end if;
 update solides_config set
   token=case when nullif(trim(coalesce(p_token,'')),'') is null then token else trim(p_token) end,
   webhook_url=nullif(trim(coalesce(p_webhook,'')),''), ativo=coalesce(p_ativo,ativo), alterado_em=now() where id=1;
end $$;

-- vincular manualmente um funcionário do sistema a um colaborador da Sólides (null = desvincular)
create or replace function adm_solides_vincular(p_func bigint, p_solides bigint, p_nome text) returns void language plpgsql security definer set search_path to 'public' as $$
begin
 if not adm_master() then raise exception 'Só o gestor vincula colaboradores.'; end if;
 if p_solides is not null then update adm_funcionarios set solides_id=null, solides_nome=null where solides_id=p_solides and id<>p_func; end if;
 update adm_funcionarios set solides_id=p_solides, solides_nome=case when p_solides is null then null else p_nome end where id=p_func;
end $$;

-- ---------- n8n ----------
create or replace function solides_n8n_config(p_chave text) returns jsonb language plpgsql stable security definer set search_path to 'public' as $$
declare c solides_config;
begin
 perform rot_chave_ok(p_chave);
 select * into c from solides_config where id=1;
 return jsonb_build_object('token', c.token, 'ativo', c.ativo);
end $$;

-- p_colabs: [{"id":123,"nome":"Fulano"}]   (todos os colaboradores ativos da Sólides)
-- p_dias:   [{"solides_id":123,"data":"2026-12-02","marcas":["08:01","12:00","13:02","18:05"],"bruto":[...]}]
create or replace function solides_n8n_importar(p_chave text, p_de date, p_ate date, p_colabs jsonb, p_dias jsonb, p_erro text default null)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare
 c jsonb; d jsonb; v_f adm_funcionarios; v_p adm_ponto; v_emp bigint; v_m text[]; v_n int;
 h1 time; h2 time; h3 time; h4 time; v_extra text;
 n_ins int:=0; n_upd int:=0; n_ign int:=0; v_sem jsonb:='[]'::jsonb; v_ids bigint[]; v_cand bigint[];
begin
 perform rot_chave_ok(p_chave);
 if p_erro is not null then
   insert into solides_sinc(ok,de,ate,erro) values (false,p_de,p_ate,left(p_erro,2000));
   return jsonb_build_object('ok',false);
 end if;

 update solides_config set colaboradores=coalesce(p_colabs,'[]'::jsonb) where id=1;
 select id into v_emp from adm_empresas where sol_norm(nome)='tudo mix' order by id limit 1;

 -- 1) vínculo automático pelo nome (nome completo igual; senão primeiro nome único dos dois lados)
 for c in select * from jsonb_array_elements(coalesce(p_colabs,'[]'::jsonb)) loop
   if exists(select 1 from adm_funcionarios where solides_id=(c->>'id')::bigint) then continue; end if;
   select array_agg(id) into v_cand from adm_funcionarios where solides_id is null and ativo and sol_norm(nome)=sol_norm(c->>'nome');
   if coalesce(array_length(v_cand,1),0)<>1 then
     select array_agg(id) into v_cand from adm_funcionarios where solides_id is null and ativo
       and split_part(sol_norm(nome),' ',1)=split_part(sol_norm(c->>'nome'),' ',1)
       and (select count(*) from jsonb_array_elements(p_colabs) x where split_part(sol_norm(x->>'nome'),' ',1)=split_part(sol_norm(c->>'nome'),' ',1))=1;
   end if;
   if coalesce(array_length(v_cand,1),0)=1 then
     update adm_funcionarios set solides_id=(c->>'id')::bigint, solides_nome=c->>'nome' where id=v_cand[1];
   end if;
 end loop;

 -- 2) marcações do dia
 for d in select * from jsonb_array_elements(coalesce(p_dias,'[]'::jsonb)) loop
   select * into v_f from adm_funcionarios where solides_id=(d->>'solides_id')::bigint;
   if v_f.id is null then
     if not v_sem @> jsonb_build_array(d->'solides_id') then v_sem:=v_sem||jsonb_build_array(d->'solides_id'); end if;
     n_ign:=n_ign+1; continue;
   end if;
   select array_agg(x order by x) into v_m from jsonb_array_elements_text(coalesce(d->'marcas','[]'::jsonb)) x;
   v_n:=coalesce(array_length(v_m,1),0);
   if v_n=0 then continue; end if;
   h1:=v_m[1]::time; h2:=null; h3:=null; h4:=null; v_extra:=null;
   if v_n=2 then h4:=v_m[2]::time;
   elsif v_n=3 then h2:=v_m[2]::time; h3:=v_m[3]::time;
   elsif v_n>=4 then h2:=v_m[2]::time; h3:=v_m[3]::time; h4:=v_m[v_n]::time;
     if v_n>4 then v_extra:='Marcações na Sólides: '||array_to_string(v_m,', '); end if;
   end if;

   select * into v_p from adm_ponto where funcionario_id=v_f.id and data_operacao=(d->>'data')::date and tipo='marcacao' and status<>'cancelado'
     order by (origem='solides') desc nulls last, id limit 1;

   if v_p.id is null then
     insert into adm_ponto(funcionario_id, empresa_id, unidade_id, tipo, data_operacao, entrada, saida_intervalo, retorno, saida, obs, origem, solides_dados, solides_sinc_em, lancado_por)
     values (v_f.id, coalesce(v_f.empresa_id, v_emp), v_f.unidade_id, 'marcacao', (d->>'data')::date, h1, h2, h3, h4, v_extra, 'solides', d, now(), null);
     n_ins:=n_ins+1;
   elsif v_p.status='aprovado' or v_p.correcao_status in ('pendente','aprovada') then
     -- já conferido ou com correção em andamento: só guarda o espelho da Sólides, não mexe nos horários
     update adm_ponto set solides_dados=d, solides_sinc_em=now() where id=v_p.id; n_ign:=n_ign+1;
   elsif v_p.origem='solides' then
     if v_p.entrada is distinct from h1 or v_p.saida_intervalo is distinct from h2 or v_p.retorno is distinct from h3 or v_p.saida is distinct from h4 then
       update adm_ponto set entrada=h1, saida_intervalo=h2, retorno=h3, saida=h4, obs=v_extra, solides_dados=d, solides_sinc_em=now(), alterado_em=now() where id=v_p.id;
       n_upd:=n_upd+1;
     else update adm_ponto set solides_dados=d, solides_sinc_em=now() where id=v_p.id; end if;
   else
     -- lançado à mão pela Juliana: completa só o que está em branco
     update adm_ponto set entrada=coalesce(entrada,h1), saida_intervalo=coalesce(saida_intervalo,h2), retorno=coalesce(retorno,h3), saida=coalesce(saida,h4),
       solides_dados=d, solides_sinc_em=now(), alterado_em=now() where id=v_p.id;
     n_upd:=n_upd+1;
   end if;
 end loop;

 insert into solides_sinc(ok,de,ate,colaboradores,dias,inseridos,atualizados,ignorados,nao_vinculados)
 values (true,p_de,p_ate,jsonb_array_length(coalesce(p_colabs,'[]'::jsonb)),jsonb_array_length(coalesce(p_dias,'[]'::jsonb)),n_ins,n_upd,n_ign,
   (select coalesce(jsonb_agg(c2),'[]'::jsonb) from jsonb_array_elements(coalesce(p_colabs,'[]'::jsonb)) c2 where v_sem @> jsonb_build_array(c2->'id')));
 return jsonb_build_object('ok',true,'inseridos',n_ins,'atualizados',n_upd,'ignorados',n_ign,'nao_vinculados',v_sem);
end $$;

grant execute on function solides_n8n_config(text), solides_n8n_importar(text,date,date,jsonb,jsonb,text) to anon, authenticated;
grant execute on function adm_solides_status(), adm_solides_salvar(text,text,boolean), adm_solides_vincular(bigint,bigint,text) to authenticated;
revoke execute on function adm_solides_status(), adm_solides_salvar(text,text,boolean), adm_solides_vincular(bigint,bigint,text) from anon;
