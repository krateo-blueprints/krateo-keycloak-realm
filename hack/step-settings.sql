-- The settings Keycloak holds for each sign-in step, for step-settings-compare.py. Read-only, for Keycloak's PostgreSQL database (11 or newer).
-- One JSON object per line. A setting's VALUE is never printed, only its SHA-256; nothing about people is read.
--
--   psql -X -qAt -v ON_ERROR_STOP=1 -f step-settings.sql > held.jsonl
begin transaction read only;
set local statement_timeout = '30s';
select json_build_object('realm', r.name, 'flow', f.alias, 'provider', e.authenticator, 'attached', e.auth_config is not null, 'key', c.name,
  'sha', case when coalesce(c.value, '') = '' then '' else encode(sha256(convert_to(c.value, 'UTF8')), 'hex') end)
from authentication_execution e
join authentication_flow f on f.id = e.flow_id
join realm r on r.id = f.realm_id
left join authenticator_config_entry c on c.authenticator_id = e.auth_config
where e.authenticator is not null
order by r.name, f.alias, e.authenticator, c.name;
rollback;
