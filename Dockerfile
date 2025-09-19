FROM php:8.2.24-fpm-alpine

# Dependencias
RUN apk add --no-cache \
    nginx supervisor unzip curl \
    libzip-dev libpng-dev libjpeg-turbo-dev freetype-dev \
    icu-dev icu-data-full oniguruma-dev \
 && docker-php-ext-configure gd --with-freetype --with-jpeg \
 && docker-php-ext-install pdo_mysql zip gd intl mbstring opcache

# Composer
COPY --from=composer:2 /usr/bin/composer /usr/bin/composer

# Configuración PHP
COPY config/php.ini /usr/local/etc/php/conf.d/custom.ini

# Desactivar preload solo en CLI
RUN mkdir -p /usr/local/etc/php/cli/conf.d \
 && printf "opcache.preload=\nopcache.preload_user=\nopcache.enable_cli=0\n" \
    > /usr/local/etc/php/cli/conf.d/99-disable-preload.ini

# Nginx y Supervisor
COPY config/nginx.conf /etc/nginx/nginx.conf
COPY config/supervisord.conf /etc/supervisor/conf.d/supervisord.conf
# Pool FPM tuning
COPY config/zz-www-tuning.conf /usr/local/etc/php-fpm.d/zz-www-tuning.conf


# Directorios y permisos
# Directorios y permisos (seguro y compatible con Alpine)
RUN set -eux; \
  mkdir -p \
    /var/log/nginx \
    /var/log/supervisor \
    /run/nginx \
    /var/lib/nginx/logs \
    /var/lib/nginx/tmp/client_body \
    /var/lib/nginx/tmp/proxy \
    /var/lib/nginx/tmp/fastcgi \
    /var/lib/nginx/tmp/uwsgi \
    /var/lib/nginx/tmp/scgi \
    /var/www/html/var/cache \
    /var/www/html/var/log \
  && chown -R nginx:nginx /var/lib/nginx /var/log/nginx /run/nginx \
  && chown -R www-data:www-data /var/www/html \
  && chmod -R 755 /var/lib/nginx /var/log/nginx /run/nginx /var/www/html \
  && chmod 755 /var/log/supervisor


# (Opcional) límites de subida
RUN { \
      echo "file_uploads = On"; \
      echo "upload_max_filesize = 50M"; \
      echo "post_max_size = 50M"; \
    } > /usr/local/etc/php/conf.d/uploads.ini

# Quitar herramientas no necesarias en runtime (dejamos git si haces composer en runtime)
# RUN apk del git   # ← mantén git si el deploy hace composer install dentro

WORKDIR /var/www/html
EXPOSE 80

HEALTHCHECK --interval=30s --timeout=3s --start-period=5s --retries=3 \
  CMD curl -fsS http://localhost/health || exit 1


CMD ["/usr/bin/supervisord", "-c", "/etc/supervisor/conf.d/supervisord.conf"]