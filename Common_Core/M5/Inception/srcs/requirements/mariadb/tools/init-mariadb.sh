#!/usr/bin/env bash
set -e

mkdir -p /run/mysqld
chown mysql:mysql /run/mysqld

if [ ! -d "/var/lib/mysql/mysql" ]; then
  echo "Initializing MariaDB..."
  mysql_install_db --user=mysql --datadir=/var/lib/mysql

  export MYSQL_ROOT_PASSWORD="$(cat /run/secrets/db_root_password)"
  export MYSQL_PASSWORD="$(cat /run/secrets/db_password)"

  envsubst < /tmp/init.sql.template > /tmp/init.sql
  unset MYSQL_ROOT_PASSWORD MYSQL_PASSWORD

  # Bootstrap mode runs the SQL and exits, so no server is left in the background
  if ! mysqld --user=mysql --bootstrap < /tmp/init.sql; then
    rm -f /tmp/init.sql
    echo "MariaDB initialization failed" >&2
    exit 1
  fi
  rm -f /tmp/init.sql /tmp/init.sql.template
  chown -R mysql:mysql /var/lib/mysql /run/mysqld
fi

# exec replaces this shell, so mysqld is PID 1 and receives docker's SIGTERM
exec mysqld --user=mysql --bind-address=0.0.0.0