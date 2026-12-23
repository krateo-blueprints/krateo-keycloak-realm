-- Who of a group could give a second factor today: NUMBERS ONLY, no names of people. Read-only, for Keycloak's PostgreSQL database.
--
--   psql -X -qAt -v ON_ERROR_STOP=1 -v realm=<realm> -v group=<top-level group> -v oldflow=<alias of the old sign-in steps> -v aliases=<alias,alias> -f second-factor-count.sql
--
--   group_exists       1 when the named top-level group exists: with 0 the next lines say nothing
--   people             enabled people in that group or any group below it (each counted once; no service accounts)
--   people_no_factor   of these, how many have NEITHER a code app NOR a security key
--   people_code_app    of these, how many have a code app
--   people_key         people of the whole realm with a security key
--   people_password    people of the whole realm with a password: at least 1, which shows that the query sees credentials
--   clients_old_flow   clients whose browser sign-in is still bound to the old steps (expected 0 before security keys are switched on)
--   clients_bound      clients with any browser flow of their own: at least 1, which shows that the query sees bindings
--   accounts           accounts of the whole realm, service accounts left out: at least 1, which shows that the next line sees names
--   names_like_alias   of these, how many have a name that begins with one of the aliases and a hyphen, also after everything except
--                      letters, digits and hyphens is left out (expected 0 before names from a provider get its alias as a prefix)
begin transaction read only;
set local statement_timeout = '30s';
with recursive
r as (select id from realm where name = :'realm'),
named as (select k.id from keycloak_group k join r on k.realm_id = r.id where trim(coalesce(k.parent_group, '')) = '' and k.name = :'group'),
tree(id) as (select id from named union select k.id from keycloak_group k join tree on k.parent_group = tree.id),
person as (
  select distinct u.id from user_entity u join r on u.realm_id = r.id join user_group_membership m on m.user_id = u.id join tree on tree.id = m.group_id
  where u.enabled and u.service_account_client_link is null
),
cred as (select k.user_id, k.type from credential k join user_entity u on u.id = k.user_id join r on u.realm_id = r.id),
account as (
  select regexp_replace(lower(u.username), '[^a-z0-9-]', '', 'g') as short from user_entity u join r on u.realm_id = r.id where u.service_account_client_link is null
),
alias as (select trim(a) as name from unnest(string_to_array(:'aliases', ',')) a where trim(a) <> ''),
bound as (
  select c.id, f.alias from client_auth_flow_bindings b join client c on c.id = b.client_id join r on c.realm_id = r.id
  join authentication_flow f on f.id = b.flow_id where b.binding_name = 'browser'
)
select * from (values
  (1, 'group_exists', (select count(*) from named)),
  (2, 'people', (select count(*) from person)),
  (3, 'people_no_factor', (select count(*) from person p where not exists (select 1 from cred c where c.user_id = p.id and c.type in ('otp', 'webauthn')))),
  (4, 'people_code_app', (select count(*) from person p where exists (select 1 from cred c where c.user_id = p.id and c.type = 'otp'))),
  (5, 'people_key', (select count(distinct user_id) from cred where type in ('webauthn', 'webauthn-passwordless'))),
  (6, 'people_password', (select count(distinct user_id) from cred where type = 'password')),
  (7, 'clients_old_flow', (select count(*) from bound where alias = :'oldflow')),
  (8, 'clients_bound', (select count(*) from bound)),
  (9, 'accounts', (select count(*) from account)),
  (10, 'names_like_alias', (select count(*) from account where exists (select 1 from alias where starts_with(account.short, alias.name || '-'))))
) as t(n, what, number) order by n;
rollback;
