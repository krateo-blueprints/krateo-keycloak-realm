-- Who holds administration rights in a realm: numbers only, no names of people. Read-only, for Keycloak's PostgreSQL database.
-- The chart gives an administration role to programs only (identityLifecycle, groupsClient), and nothing compares the roles of groups and people
-- with a declaration, so a role given by hand is seen only here.
--
--   psql -X -qAt -v ON_ERROR_STOP=1 -v realm=<realm> -v group=<top-level group> -f hack/admin-roles.sql
--
-- An administration role is a role of the realm's own client realm-management, or any role that contains one, at any depth.
--   group_exists         1 when the named top-level group exists: with 0 the next line says nothing
--   group_admin_roles    administration roles given to that group
--   groups_with_role     groups of the realm that hold one (their subgroups and members inherit it)
--   people_with_role     people who hold one directly (not through a group)
--   programs_with_role   service accounts that hold one: at least 1 with identityLifecycle.enabled, which shows that the query sees roles
--   default_role         1 when the realm's default role contains one: everybody has it then
--   fine_grained         1 when fine-grained admin permissions are switched on: rights can then exist without any role, look at them there
--   master_people        people in the realm master, which administers every realm
begin transaction read only;
set local statement_timeout = '30s';
with recursive
r as (select id, default_role from realm where name = :'realm'),
carrier(id) as (
  select k.id from keycloak_role k join client c on c.id = k.client join r on c.realm_id = r.id where c.client_id = 'realm-management'
  union
  select x.composite from composite_role x join carrier on x.child_role = carrier.id
),
g as (select k.id, k.name, trim(coalesce(k.parent_group, '')) = '' as top from keycloak_group k join r on k.realm_id = r.id),
named as (select id from g where top and name = :'group'),
holder as (
  select distinct u.id, u.service_account_client_link is not null as program
  from user_entity u join r on u.realm_id = r.id join user_role_mapping m on m.user_id = u.id join carrier on carrier.id = m.role_id
)
select * from (values
  (1, 'group_exists', (select count(*) from named)),
  (2, 'group_admin_roles', (select count(*) from group_role_mapping m join named on named.id = m.group_id join carrier on carrier.id = m.role_id)),
  (3, 'groups_with_role', (select count(distinct g.id) from g join group_role_mapping m on m.group_id = g.id join carrier on carrier.id = m.role_id)),
  (4, 'people_with_role', (select count(*) from holder where not program)),
  (5, 'programs_with_role', (select count(*) from holder where program)),
  (6, 'default_role', (select count(*) from r join carrier on carrier.id = r.default_role)),
  (7, 'fine_grained', (select count(*) from realm_attribute a join r on a.realm_id = r.id where a.name = 'adminPermissionsEnabled' and a.value = 'true')),
  (8, 'master_people', (select count(*) from user_entity u join realm m on u.realm_id = m.id where m.name = 'master' and u.service_account_client_link is null))
) as t(n, what, number) order by n;
rollback;
