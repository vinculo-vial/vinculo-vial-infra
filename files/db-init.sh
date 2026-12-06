set -eu

# Crea el usuario y la base de cada servicio en $SERVICES, o les actualiza la
# contraseña si ya existen. Se puede correr las veces que haga falta.
for svc in $SERVICES; do
  eval "pw=\${PW_$svc}"
  psql -X -q -v ON_ERROR_STOP=1 -v svc="$svc" -v pw="$pw" <<'SQL'
\set VERBOSITY terse
SELECT format('CREATE ROLE %I LOGIN', :'svc')
 WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = :'svc') \gexec
SELECT format('ALTER ROLE %I LOGIN PASSWORD %L', :'svc', :'pw') \gexec
-- PostgreSQL 16+: crear la base con OWNER exige poder hacer SET ROLE al dueño.
SELECT format('GRANT %I TO CURRENT_USER', :'svc')
 WHERE NOT pg_has_role(current_user, :'svc', 'SET') \gexec
SELECT format('CREATE DATABASE %I OWNER %I', :'svc', :'svc')
 WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = :'svc') \gexec
SELECT format('REVOKE ALL ON DATABASE %I FROM PUBLIC', :'svc') \gexec
SQL
  echo "ok: $svc"
done
