-- Remove operações administrativas; mantém SELECT, INSERT, UPDATE e DELETE.
-- Não muda as regras de publicação, as views, ou os grants de funções.
do $hardening$
declare
  extra text := 'TRUNCATE, REFERENCES, TRIGGER';
  extra_array text[] := array['TRUNCATE','REFERENCES','TRIGGER'];
  before_acl jsonb;
  after_acl jsonb;
  relation_acl_sql constant text := $query$
    select coalesce(jsonb_agg(jsonb_build_array(c.oid,a.grantor,a.grantee,a.privilege_type,a.is_grantable)
                             order by c.oid,a.grantor,a.grantee,a.privilege_type,a.is_grantable),'[]'::jsonb)
    from pg_class c join pg_namespace n on n.oid=c.relnamespace
    cross join lateral aclexplode(coalesce(c.relacl,acldefault('r',c.relowner))) a
    where n.nspname='public' and c.relkind in ('r','p','v','m','f')
      and not (a.grantee in (select oid from pg_roles where rolname in ('anon','authenticated'))
               and a.privilege_type=any($1))
  $query$;
begin
  perform set_config('lock_timeout','2s',true);
  if current_setting('server_version_num')::int >= 170000 then
    extra := extra || ', MAINTAIN';
    extra_array := array_append(extra_array,'MAINTAIN');
  end if;
  execute relation_acl_sql into before_acl using extra_array;
  execute format('REVOKE %s ON ALL TABLES IN SCHEMA public FROM anon, authenticated',extra);
  execute format('ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public REVOKE %s ON TABLES FROM anon, authenticated',extra);
  execute relation_acl_sql into after_acl using extra_array;
  if before_acl is distinct from after_acl then
    raise exception 'Unexpected change to existing table grants; migration rolled back';
  end if;
  if exists (
    select 1
    from pg_class c join pg_namespace n on n.oid=c.relnamespace
    cross join (values ('anon'),('authenticated')) r(role_name)
    cross join unnest(extra_array) p(privilege)
    where n.nspname='public' and c.relkind in ('r','p','v','m','f')
      and has_table_privilege(r.role_name,c.oid,p.privilege)
  ) then
    raise exception 'Unexpected inherited non-CRUD grant; migration rolled back';
  end if;
end
$hardening$;
