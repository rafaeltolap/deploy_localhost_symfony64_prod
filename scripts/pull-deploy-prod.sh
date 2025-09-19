#!/bin/bash
set -Eeuo pipefail

# Cargar variables
set -a
source ../.env
set +a

echo "🏭 Deploying $CONTAINER_NAME ..."

cd "$ROOT_DIR"

# --- MySQL: crear DB/usuario si no existen ---
echo "🛠️ Verificando base de datos y usuario MySQL..."
MYSQL_ROOT_PASS="$(cat "$SRV_DIR/shared/mysql/secrets/mysql_root_password.txt")"
docker exec -i "$MYSQL_CONTAINER" mysql -uroot -p"$MYSQL_ROOT_PASS" <<EOF
CREATE DATABASE IF NOT EXISTS \`$MYSQL_DB\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER IF NOT EXISTS '$MYSQL_USER'@'%' IDENTIFIED BY '$MYSQL_PASS';
ALTER USER '$MYSQL_USER'@'%' IDENTIFIED BY '$MYSQL_PASS';
GRANT ALL PRIVILEGES ON \`$MYSQL_DB\`.* TO '$MYSQL_USER'@'%';
FLUSH PRIVILEGES;
EOF
echo "✅ DB/usuario OK."

# --- Código fuente ---
GIT_SAFE_DIR="$ROOT_DIR/app"
git config --global --add safe.directory "$GIT_SAFE_DIR"

if [ ! -d "app/.git" ]; then
  echo "📥 Clonando repositorio..."
  rm -rf app || true
  git clone "$GITHUB_REPO" app
  (cd app && git checkout "$GITHUB_BRANCH")
else
  echo "🔄 Actualizando repositorio..."
  (cd app && git fetch origin && git checkout "$GITHUB_BRANCH" && git reset --hard "origin/$GITHUB_BRANCH")
fi


# --- Construir y levantar ---
echo "🐳 Rebuild + up..."
docker compose --env-file "$ENV_FILE" -f "$DOCKER_COMPOSE_FILE" down
docker compose --env-file "$ENV_FILE" -f "$DOCKER_COMPOSE_FILE" build --pull --no-cache
docker compose --env-file "$ENV_FILE" -f "$DOCKER_COMPOSE_FILE" up -d

# --- Esperar healthcheck del contenedor ---
echo "⏳ Esperando healthcheck..."
for i in {1..20}; do
  if docker inspect --format='{{json .State.Health.Status}}' "$CONTAINER_NAME" 2>/dev/null | grep -q healthy; then
    echo "✅ Contenedor saludable."
    break
  fi
  sleep 3
  if [ "$i" -eq 20 ]; then
    echo "❌ El contenedor no pasó a healthy a tiempo." >&2
    docker compose --env-file "$ENV_FILE" -f "$DOCKER_COMPOSE_FILE" logs --no-color "$CONTAINER_NAME" | tail -n 200
    exit 1
  fi
done

# --- Permisos de Symfony var/cache ---
echo "🔐 Corrigiendo permisos de Symfony (var/cache)..."
docker compose --env-file "$ENV_FILE" -f "$DOCKER_COMPOSE_FILE" exec "$CONTAINER_NAME" chmod -R 777 /var/www/html/var/cache

# --- Dependencias + optimización Symfony ---
echo "🔐 Preparando permisos de Symfony (var/)..."
docker compose --env-file "$ENV_FILE" -f "$DOCKER_COMPOSE_FILE" exec -T "$CONTAINER_NAME" sh -lc '
  cd /var/www/html &&
  install -d -o www-data -g www-data -m 775 var var/cache var/log &&
  chown -R www-data:www-data var &&
  find var -type d -exec chmod 775 {} \; &&
  find var -type f -exec chmod 664 {} \;'

echo "📦 Composer (no-dev) dentro del contenedor..."
docker compose --env-file "$ENV_FILE" -f "$DOCKER_COMPOSE_FILE" exec -T -u www-data "$CONTAINER_NAME" \
  sh -lc 'cd /var/www/html && composer install --no-dev --optimize-autoloader --classmap-authoritative'

echo "⚡ Warmup cache prod..."
docker compose --env-file "$ENV_FILE" -f "$DOCKER_COMPOSE_FILE" exec -T -u www-data "$CONTAINER_NAME" \
  sh -lc "cd /var/www/html && php bin/console cache:clear --env=$APP_ENV --no-debug"
docker compose --env-file "$ENV_FILE" -f "$DOCKER_COMPOSE_FILE" exec -T -u www-data "$CONTAINER_NAME" \
  sh -lc "cd /var/www/html && php bin/console cache:warmup --env=$APP_ENV --no-debug"

docker compose --env-file "$ENV_FILE" -f "$DOCKER_COMPOSE_FILE" exec -T "$CONTAINER_NAME" \
  sh -lc 'chown www-data:www-data /var/www/html/var/cache/prod/App_KernelProdContainer.preload.php || true'

echo "🗄️ Migrations..."
docker compose --env-file "$ENV_FILE" -f "$DOCKER_COMPOSE_FILE" exec -T -u www-data "$CONTAINER_NAME" \
  sh -lc "cd /var/www/html && php bin/console doctrine:migrations:migrate --no-interaction --env=$APP_ENV"


echo "🔐 Permisos de var/"
docker compose --env-file "$ENV_FILE" -f "$DOCKER_COMPOSE_FILE" exec -T "$CONTAINER_NAME" \
  sh -lc 'cd /var/www/html && chown -R www-data:www-data var && chmod -R 775 var'


# Diagnósticos OPcache
echo "🔎 Validación OPCache:"
docker compose --env-file "$ENV_FILE" -f "$DOCKER_COMPOSE_FILE" exec -T "$CONTAINER_NAME" php -i | grep -E "opcache.preload|opcache.validate_timestamps" || true

# Reinicio de PHP-FPM
echo "♻️ Reiniciando PHP-FPM..."
docker compose --env-file "$ENV_FILE" -f "$DOCKER_COMPOSE_FILE" exec -T "$CONTAINER_NAME" \
  sh -lc 'if [ -f /var/www/html/var/cache/prod/App_KernelProdContainer.preload.php ]; then supervisorctl restart php-fpm; else echo "⚠️ preload no encontrado, no se reinicia FPM"; fi'

echo "✅ Deploy OK -> http://$APP_HOST"