-- To roll back if an unexpected regression escapes CI: recreate each original public view
-- (CREATE OR REPLACE, same columns/OIDs) from pg_get_viewdef(guard projection,false)
-- under pg_catalog search_path, restoring its original reloptions; then remove only the
-- four guard projections, these ten policies and this dedicated role's explicit grants.
-- Never broadly grant browser roles SELECT on the source tables or drop dependencies CASCADE.
-- Harden the 4 storefront projections WITHOUT granting raw drafts/snapshots to API roles.
-- One atomic statement. Existing public view OIDs, columns, ACLs and dependent objects are retained.
-- CI: public_content_projection_security_test, published_help_audience_security_test,
-- published_help_expiration_test, homepage_direct_publication_test, and the grant contract.
do $migration$
declare
  v record;
  old_def text; cols text; is17 boolean;
  names constant text[] := array['current_store_promotion_messages','published_help_contents','published_homepage_sections','published_legal_documents'];
begin
  perform pg_catalog.set_config('search_path','pg_catalog',true);
  perform pg_catalog.set_config('lock_timeout','2s',true);
  if current_user <> 'postgres' then raise exception 'Run as the inspected migration owner (postgres)'; end if;
  if current_setting('server_version_num')::int < 150000 then raise exception 'security_invoker requires PostgreSQL 15+'; end if;
  is17 := current_setting('server_version_num')::int between 170000 and 179999;
  if to_regrole('curtiz_publication_reader') is not null or to_regnamespace('curtiz_publication_guard') is not null then
    raise exception 'Reserved projection role/schema already exists; do not reuse unexpected privileges';
  end if;
  if (select count(*) from pg_catalog.pg_class c where c.relnamespace='public'::regnamespace and
      c.relname=any(names) and c.relkind='v' and c.relowner='postgres'::regrole
      and not (coalesce(c.reloptions,'{}') && array['security_invoker=true','security_invoker=on'])
      and has_table_privilege('anon',c.oid,'SELECT') and has_table_privilege('authenticated',c.oid,'SELECT')) <> 4 then
    raise exception 'Unexpected original public views; review rather than migrating';
  end if;
  if (select count(*) from pg_catalog.pg_class c where c.relnamespace='public'::regnamespace and c.relkind='r'
      and c.relname=any(array['store_campaign_messages','help_content_versions','help_contents','support_categories',
      'home_page_versions','home_pages','homepage_section_versions','homepage_sections','legal_document_versions','legal_documents'])
      and c.relrowsecurity and c.relforcerowsecurity and not has_any_column_privilege('anon',c.oid,'SELECT')) <> 10 then
    raise exception 'Raw source ACL or RLS changed; review before migrating';
  end if;

  create role curtiz_publication_reader nologin noinherit nocreatedb nocreaterole;
  if current_setting('server_version_num')::int >= 160000 then
    execute 'grant curtiz_publication_reader to postgres with set true, inherit true';
  else
    grant curtiz_publication_reader to postgres;
  end if;
  create schema curtiz_publication_guard authorization postgres;
  revoke all on schema curtiz_publication_guard from public, anon, authenticated, service_role;
  grant usage, create on schema curtiz_publication_guard to curtiz_publication_reader;
  if not has_schema_privilege('curtiz_publication_reader','public','USAGE') then
    raise exception 'Public schema USAGE is required by the dedicated reader';
  end if;
  grant execute on function private.help_audience_allowed(jsonb,boolean) to curtiz_publication_reader;

  -- Only columns used by the original SQL. This never grants raw editor tables to clients.
  grant select (active,cta_label,ends_at,id,link_path,message_text,placement,sort_order,starts_at)
    on public.store_campaign_messages to curtiz_publication_reader;
  grant select (created_at,id,snapshot,version) on public.help_content_versions to curtiz_publication_reader;
  grant select (category_id,expires_at,helpful_count,id,published_version_id,scheduled_at,scheduled_version_id,slug,unhelpful_count,views_count)
    on public.help_contents to curtiz_publication_reader;
  grant select (active,id,public_visible) on public.support_categories to curtiz_publication_reader;
  grant select (home_page_id,id,manifest,scheduled_at,status) on public.home_page_versions to curtiz_publication_reader;
  grant select (id,published_version_id,slug) on public.home_pages to curtiz_publication_reader;
  grant select (id,section_id,snapshot) on public.homepage_section_versions to curtiz_publication_reader;
  grant select (active,id,internal_name,status) on public.homepage_sections to curtiz_publication_reader;
  grant select (document_id,effective_from,effective_until,id,published_at,snapshot,version)
    on public.legal_document_versions to curtiz_publication_reader;
  grant select (document_type,id,language,public_title,public_visible,slug,summary)
    on public.legal_documents to curtiz_publication_reader;

  -- This role is not a member of any application role. Only published/eligible source rows
  -- are needed; the original projections also enforce field filtering, CURRENT audience
  -- (including internal MFA), the single selected homepage manifest, schedules and expiry.
  create policy curtiz_projection_read on public.store_campaign_messages for select to curtiz_publication_reader
    using (active and placement='top_bar' and (starts_at is null or starts_at<=now()) and (ends_at is null or ends_at>now()));
  create policy curtiz_projection_read on public.help_contents for select to curtiz_publication_reader
    using ((published_version_id is not null or (scheduled_version_id is not null and scheduled_at<=now()))
      and (expires_at is null or expires_at>now()));
  create policy curtiz_projection_read on public.help_content_versions for select to curtiz_publication_reader
    using (exists (select 1 from public.help_contents h where help_content_versions.id =
      case when h.scheduled_version_id is not null and h.scheduled_at<=now() then h.scheduled_version_id else h.published_version_id end));
  create policy curtiz_projection_read on public.support_categories for select to curtiz_publication_reader
    using (exists (select 1 from public.help_contents h where h.category_id=support_categories.id));
  create policy curtiz_projection_read on public.legal_documents for select to curtiz_publication_reader using (public_visible);
  create policy curtiz_projection_read on public.legal_document_versions for select to curtiz_publication_reader
    using (published_at is not null and effective_from<=now() and (effective_until is null or effective_until>now())
      and exists (select 1 from public.legal_documents d where d.id=legal_document_versions.document_id));
  create policy curtiz_projection_read on public.home_pages for select to curtiz_publication_reader using (slug='principal');
  create policy curtiz_projection_read on public.home_page_versions for select to curtiz_publication_reader
    using (exists (select 1 from public.home_pages h where h.published_version_id=home_page_versions.id
      or (h.id=home_page_versions.home_page_id and home_page_versions.status='scheduled' and home_page_versions.scheduled_at<=now())));
  create policy curtiz_projection_read on public.homepage_section_versions for select to curtiz_publication_reader
    using (exists (select 1 from public.home_page_versions pv
      cross join lateral jsonb_array_elements(case when jsonb_typeof(pv.manifest->'sections')='array'
        then pv.manifest->'sections' else '[]'::jsonb end) e(item)
      where translate(lower(e.item->>'versionId'),'-{}','')=replace(homepage_section_versions.id::text,'-','')));
  create policy curtiz_projection_read on public.homepage_sections for select to curtiz_publication_reader
    using (not (internal_name like 'xlsx:%' and (status in ('hidden','archived') or not active))
      and exists (select 1 from public.homepage_section_versions sv where sv.section_id=homepage_sections.id));

  for v in
    select c.oid,c.relname,h.digest from pg_catalog.pg_class c join (values
      ('current_store_promotion_messages','3c895965ea551cf2a93b1ca627e6e3c3'),
      ('published_help_contents','2ec6b43711f2475d4a95456729ad0a3c'),
      ('published_homepage_sections','9c571fdc293e5f86b455b54243726b42'),
      ('published_legal_documents','da4b6b282ba7032fd01d1f7080697af8')
    ) h(relname,digest) on h.relname=c.relname where c.relnamespace='public'::regnamespace order by c.relname
  loop
    old_def := pg_catalog.pg_get_viewdef(v.oid,false);
    if is17 and md5(old_def) <> v.digest then raise exception 'Unexpected current definition of %',v.relname; end if;
    select string_agg(quote_ident(a.attname),', ' order by a.attnum) into strict cols
      from pg_catalog.pg_attribute a where a.attrelid=v.oid and a.attnum>0 and not a.attisdropped;
    execute format('create view curtiz_publication_guard.%I with (security_barrier=true,security_invoker=false) as %s',v.relname,old_def);
    execute format('revoke all on curtiz_publication_guard.%I from public, anon, authenticated, service_role',v.relname);
    execute format('grant select on curtiz_publication_guard.%I to anon, authenticated, service_role',v.relname);
    execute format('alter view curtiz_publication_guard.%I owner to curtiz_publication_reader',v.relname);
    -- Invokers need SELECT on the pre-resolved inner object but NO schema USAGE.
    execute format('create or replace view public.%I with (security_invoker=true,security_barrier=true) as select %s from curtiz_publication_guard.%I',v.relname,cols,v.relname);
  end loop;
  revoke create on schema curtiz_publication_guard from curtiz_publication_reader;
  if (select count(*) from pg_catalog.pg_class c where c.relnamespace='public'::regnamespace and c.relname=any(names)
    and c.reloptions @> array['security_invoker=true','security_barrier=true']
    and has_table_privilege('anon',c.oid,'SELECT') and has_table_privilege('authenticated',c.oid,'SELECT')) <> 4 then
    raise exception 'Public projection options/reads not preserved';
  end if;
  if exists (select 1 from pg_catalog.pg_roles where rolname='curtiz_publication_reader'
        and (rolsuper or rolbypassrls or rolcanlogin or rolcreaterole or rolcreatedb or rolreplication))
    or exists (select 1 from pg_catalog.pg_auth_members where member='curtiz_publication_reader'::regrole)
    or pg_has_role('anon','curtiz_publication_reader','MEMBER') or pg_has_role('authenticated','curtiz_publication_reader','MEMBER')
    or has_schema_privilege('anon','curtiz_publication_guard','usage')
    or has_schema_privilege('authenticated','curtiz_publication_guard','usage') then
    raise exception 'Unsafe publication role/schema; migration rolled back';
  end if;
end
$migration$;
