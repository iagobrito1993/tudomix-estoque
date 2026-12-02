-- ============ Equipe da Tudo Mix: cadastro + WhatsApp para a rotina diária ============
-- Rodar DEPOIS do rotina_funcionarios.sql. Não duplica quem já está cadastrado (procura pelo primeiro nome).
do $$
declare v_emp bigint; v_fid bigint; x record;
begin
  select id into v_emp from adm_empresas where lower(nome) like '%tudo%mix%' or lower(nome) like '%mixtudo%' order by id limit 1;
  if v_emp is null then insert into adm_empresas(nome) values ('Tudo Mix') returning id into v_emp; end if;
  for x in select * from (values
      ('Juliana','5511925627232'),
      ('Italo',  '5511975456882'),
      ('Bruno',  '5511947949358'),
      ('Marcos', '5573981970031'),
      ('Regina', '5511951699131'),
      ('Arlan',  '5511980925469')) t(nome, whatsapp)
  loop
    select id into v_fid from adm_funcionarios
     where empresa_id=v_emp and lower(translate(split_part(trim(nome),' ',1),'ÁÀÂÃÉÊÍÓÔÕÚÇáàâãéêíóôõúç','AAAAEEIOOOUCaaaaeeiooouc'))=lower(x.nome)
     order by ativo desc, id limit 1;
    if v_fid is null then insert into adm_funcionarios(nome, empresa_id) values (x.nome, v_emp) returning id into v_fid;
    else update adm_funcionarios set ativo=true where id=v_fid; end if;
    insert into rot_links(funcionario_id, whatsapp) values (v_fid, x.whatsapp)
    on conflict (funcionario_id) do update set whatsapp=coalesce(excluded.whatsapp, rot_links.whatsapp), alterado_em=now();
  end loop;
end $$;
