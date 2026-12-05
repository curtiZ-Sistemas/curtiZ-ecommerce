begin;
create extension if not exists pgtap with schema extensions;
select plan(10);
select ok((select count(*)=4 from pg_catalog.pg_class where relnamespace='public'::regnamespace
  and relname in ('current_store_promotion_messages','published_help_contents','published_homepage_sections','published_legal_documents')
  and reloptions @> array['security_invoker=true','security_barrier=true']
  and has_table_privilege('anon',oid,'SELECT') and has_table_privilege('authenticated',oid,'SELECT')),
  'Four existing public reads use invoker permissions and barriers');
select ok((select count(*)=4 from pg_catalog.pg_class where relnamespace='curtiz_publication_guard'::regnamespace
  and relkind='v' and relowner='curtiz_publication_reader'::regrole and reloptions @> array['security_barrier=true']),
  'Private projections use the restricted reader, not postgres');
select ok((select not (rolsuper or rolbypassrls or rolcanlogin or rolcreaterole or rolcreatedb or rolreplication)
  from pg_catalog.pg_roles where rolname='curtiz_publication_reader'),'Reader cannot log in or bypass RLS');
select ok(not pg_has_role('anon','curtiz_publication_reader','MEMBER') and
  not pg_has_role('authenticated','curtiz_publication_reader','MEMBER') and
  not exists(select 1 from pg_catalog.pg_auth_members where member='curtiz_publication_reader'::regrole),
  'Clients cannot become the reader; reader has no inherited roles');
select ok(not has_schema_privilege('anon','curtiz_publication_guard','USAGE') and
  not has_schema_privilege('authenticated','curtiz_publication_guard','USAGE') and
  not has_schema_privilege('curtiz_publication_reader','curtiz_publication_guard','CREATE'),
  'Public callers cannot address internals and the reader cannot create objects');
select ok((select count(*)=10 from pg_catalog.pg_policies where schemaname='public' and
  policyname='curtiz_projection_read' and roles=array['curtiz_publication_reader']::name[] and cmd='SELECT'),
  'Exactly ten projection-only RLS policies target the isolated reader');
select ok(not exists(select 1 from pg_catalog.pg_class where relnamespace='public'::regnamespace and
  relname in ('store_campaign_messages','help_content_versions','help_contents','support_categories','home_page_versions','home_pages',
  'homepage_section_versions','homepage_sections','legal_document_versions','legal_documents')
  and (not relrowsecurity or not relforcerowsecurity or has_any_column_privilege('anon',oid,'SELECT')
   or has_table_privilege('curtiz_publication_reader',oid,'SELECT'))),
  'No raw source reads granted to anon or full table grants to the reader; RLS forced');
select ok(not has_column_privilege('curtiz_publication_reader','public.legal_documents','internal_notes','SELECT')
  and not has_column_privilege('curtiz_publication_reader','public.help_contents','attachments','SELECT')
  and not has_column_privilege('curtiz_publication_reader','public.homepage_sections','created_by','SELECT')
  and not has_column_privilege('curtiz_publication_reader','public.store_campaign_messages','created_by','SELECT'),
  'Representative editorial and author fields are not readable by the projection role');
set local role anon;
select lives_ok('select version_id from public.published_legal_documents where slug in (''termos-de-uso'',''aviso-de-privacidade'')',
  'The legal-version lookup used by email and Google signup compiles for a visitor');
reset role;
set local role authenticated;
select lives_ok('select section_version_id,section_id,position,snapshot from public.published_homepage_sections order by position limit 1',
  'Storefront homepage query works for authenticated callers without broad table access');
reset role;
select * from finish();
rollback;
