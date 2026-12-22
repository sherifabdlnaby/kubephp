# ---------------------------------------------- Build Time Arguments --------------------------------------------------
ARG PHP_VERSION="8.5"
ARG PHP_ALPINE_VERSION="3.25"
ARG NGINX_VERSION="1.30"
ARG COMPOSER_VERSION="2"
ARG XDEBUG_VERSION="3.5.3"
ARG APP_BASE_DIR="."
ARG OS_PACKAGE_UPGRADE_TRIGGER="4"
# Alpine security backports the base image may not ship yet (openssl family, busybox, musl, …).
ARG SECURITY_UPGRADES="curl openssl libssl3 libcrypto3 c-ares libxml2 musl-utils busybox ssl_client libsodium"

# Target platform for multi-arch builds (set by buildx)
ARG TARGETPLATFORM
ARG BUILDPLATFORM

# -------------------------------------------------- Composer Image ----------------------------------------------------

FROM composer:${COMPOSER_VERSION} AS composer

# ======================================================================================================================
#                                                   --- Base ---
# ---------------  This stage install needed extensions, plugins and add all needed configurations  -------------------
# ======================================================================================================================

FROM php:${PHP_VERSION}-fpm-alpine${PHP_ALPINE_VERSION} AS base

# Required Args ( inherited from start of file, or passed at build )
ARG XDEBUG_VERSION
ARG OS_PACKAGE_UPGRADE_TRIGGER
ARG SECURITY_UPGRADES

# Maintainer label
LABEL maintainer="sherifabdlnaby@gmail.com"

# Set SHELL flags for RUN commands to allow -e and pipefail
# Rationale: https://github.com/hadolint/hadolint/wiki/DL4006
SHELL ["/bin/ash", "-eo", "pipefail", "-c"]

# ------------------------------------- Install Packages Needed Inside Base Image --------------------------------------
# OS_PACKAGE_UPGRADE_TRIGGER busts cache so installed packages and SECURITY_UPGRADES re-resolve against Alpine indexes.
RUN : "${OS_PACKAGE_UPGRADE_TRIGGER}" && \
    RUNTIME_DEPS="tini fcgi"; \
    apk update && \
    apk upgrade --no-cache && \
    apk add --no-cache --upgrade ${RUNTIME_DEPS} ${SECURITY_UPGRADES}

# ---------------------------------------- Install / Enable PHP Extensions ---------------------------------------------

# apcu takes the newest release on each build, as the apk packages do (DL3018)
# hadolint ignore=DL3068
RUN apk add --no-cache --virtual .build-deps \
      $PHPIZE_DEPS  \
      icu-dev       \
      libzip-dev    \
      linux-headers \
 # PHP Extensions --------------------------------- \
 && docker-php-ext-install -j$(nproc) \
      intl          \
      pdo_mysql     \
      zip           \
 # PHP 8.5+ builds OPcache into the binary; older versions need the extension. \
 && { php -m | grep -qx 'Zend OPcache' || docker-php-ext-install -j$(nproc) opcache; } \
 # Pecl Extensions -------------------------------- \
 && pecl install apcu \
 && docker-php-ext-enable apcu \
 # Install Xdebug at this step to make editing dev image cache-friendly, we delete xdebug from production image later
 && pecl install xdebug-${XDEBUG_VERSION} \
 # Verify PECL extensions are installed ---------- \
 # pecl install can fail silently (e.g., network issues, missing deps, compilation errors) \
 # yet still return exit code 0. We verify the .so files exist to catch these failures. \
 && { \
      EXT_DIR=$(php -r 'echo ini_get("extension_dir");'); \
      for ext in apcu xdebug; do \
        test -f "$EXT_DIR/${ext}.so" || { echo "ERROR: ${ext}.so not found in $EXT_DIR"; exit 1; }; \
      done; \
    } \
 # Cleanup ---------------------------------------- \
 # set -e ignores a failure inside an && chain, so end the chain with an explicit exit. \
 && rm -r /tmp/pear || exit 1; \
 # - Detect Runtime Dependencies of the installed extensions. \
 # - src: https://github.com/docker-library/wordpress/blob/master/latest/php8.0/fpm-alpine/Dockerfile \
    out="$(php -r 'exit(0);')"; \
		[ -z "$out" ]; err="$(php -r 'exit(0);' 3>&1 1>&2 2>&3)"; \
		[ -z "$err" ]; extDir="$(php -r 'echo ini_get("extension_dir");')"; \
		[ -d "$extDir" ]; \
		runDeps="$( \
			scanelf --needed --nobanner --format '%n#p' --recursive "$extDir" \
				| tr ',' '\n' | sort -u | awk 'system("[ -e /usr/local/lib/" $1 " ]") == 0 { next } { print "so:" $1 }' \
		)"; \
		# Save Runtime Deps in a virtual deps
		apk add --no-network --virtual .php-extensions-rundeps $runDeps; \
		# Uninstall Everything we Installed (minus the runtime Deps)
		apk del --no-network .build-deps; \
		# check for output like "PHP Warning:  PHP Startup: Unable to load dynamic library 'foo' (tried: ...)
		err="$(php --version 3>&1 1>&2 2>&3)"; 	[ -z "$err" ]
# -----------------------------------------------

# ------------------------------------------------- Permissions --------------------------------------------------------

# - Clean bundled config/users & recreate them with UID 1000 for docker compatibility in dev container.
# - Create composer directories (since we run as non-root later)
# - Add Default Config
RUN deluser --remove-home www-data && adduser -u1000 -D www-data && rm -rf /var/www /usr/local/etc/php-fpm.d/* && \
    mkdir -p /var/www/.composer /app && chown -R www-data:www-data /app /var/www/.composer; \
# ------------------------------------------------ PHP Configuration ---------------------------------------------------
    mv "$PHP_INI_DIR/php.ini-production" "$PHP_INI_DIR/php.ini"

# Add in Base PHP Config
COPY docker/php/base-*   $PHP_INI_DIR/conf.d

# ---------------------------------------------- PHP FPM Configuration -------------------------------------------------

# PHP-FPM config
COPY docker/fpm/*.conf  /usr/local/etc/php-fpm.d/


# --------------------------------------------------- Scripts ----------------------------------------------------------

COPY docker/entrypoint/*-base docker/post-build/*-base docker/pre-run/*-base \
     docker/fpm/healthcheck-fpm		\
     docker/scripts/command-loop*	\
     # to
     /usr/local/bin/

RUN  chmod +x /usr/local/bin/*-base /usr/local/bin/healthcheck-fpm /usr/local/bin/command-loop*

# ---------------------------------------------------- Composer --------------------------------------------------------

COPY --from=composer /usr/bin/composer /usr/bin/composer

# ----------------------------------------------------- MISC -----------------------------------------------------------

WORKDIR /app
USER www-data

# Common PHP Frameworks Env Variables
ENV APP_ENV=prod
ENV APP_DEBUG=0

# Validate FPM config (must use the non-root user)
RUN php-fpm -t

# ---------------------------------------------------- HEALTH ----------------------------------------------------------

HEALTHCHECK CMD ["healthcheck-fpm"]

# -------------------------------------------------- ENTRYPOINT --------------------------------------------------------

ENTRYPOINT ["entrypoint-base"]
CMD ["php-fpm"]

# ======================================================================================================================
#                                                  --- Vendor ---
# ---------------  This stage will install composer runtime dependinces and install app dependinces.  ------------------
# ======================================================================================================================

FROM composer AS vendor

ARG PHP_VERSION
ARG APP_BASE_DIR

WORKDIR /app

# Copy Dependencies files
COPY $APP_BASE_DIR/composer.json composer.json
COPY $APP_BASE_DIR/composer.lock composer.lock

# COMPOSER_AUTH via BuildKit secret (not ARG/ENV) so tokens never land in image layers.
# Pass with: docker build --secret id=composer_auth,env=COMPOSER_AUTH
# Reference: https://getcomposer.org/doc/03-cli.md#composer-auth
RUN --mount=type=secret,id=composer_auth,required=false \
    composer config platform.php ${PHP_VERSION}; \
    if [ -f /run/secrets/composer_auth ]; then \
      COMPOSER_AUTH="$(cat /run/secrets/composer_auth)"; \
      export COMPOSER_AUTH; \
    fi; \
    composer install -n --no-progress --ignore-platform-reqs --no-dev --prefer-dist --no-scripts --no-autoloader

# ======================================================================================================================
# ==============================================  PRODUCTION IMAGE  ====================================================
#                                                   --- PROD ---
# ======================================================================================================================

FROM base AS app

ARG APP_BASE_DIR
USER root

# Copy PHP Production Configuration
COPY docker/php/prod-*   $PHP_INI_DIR/conf.d/

# Copy Prod Scripts && delete xdebug
COPY docker/entrypoint/*-prod docker/post-build/*-prod docker/pre-run/*-prod \
     # to
     /usr/local/bin/

RUN  chmod +x /usr/local/bin/*-prod && pecl uninstall xdebug

USER www-data

# ----------------------------------------------- Production Config -----------------------------------------------------

# Copy Vendor
COPY --chown=www-data:www-data --from=vendor /app/vendor /app/vendor

# Copy App Code
COPY --chown=www-data:www-data $APP_BASE_DIR/ .

## Run Composer Install again
## ( this time to run post-install scripts, autoloader, and post-autoload scripts using one command )
RUN composer install --optimize-autoloader --apcu-autoloader --no-dev -n --no-progress && \
    composer check-platform-reqs && \
    post-build-base && post-build-prod

ENTRYPOINT ["entrypoint-prod"]
CMD ["php-fpm"]

# ======================================================================================================================
# ==============================================  DEVELOPMENT IMAGE  ===================================================
#                                                   --- DEV ---
# ======================================================================================================================

FROM base AS app-dev


ENV APP_ENV=dev
ENV APP_DEBUG=1

# Switch root to install stuff
USER root

# For Composer Installs
RUN apk --no-cache add git openssh bash; \
 # Enable Xdebug
 docker-php-ext-enable xdebug

# For Xdebuger to work, it needs the docker host IP
# - in Mac AND Windows, `host.docker.internal` resolve to Docker host IP
# - in Linux, `172.17.0.1` is the host IP
# By default, `host.docker.internal` is set as extra host in docker-compose.yml, so it also works in Linux without any
# additional setting. This env is reserved for people who want to customize their own compose configuration.
ENV XDEBUG_CLIENT_HOST="host.docker.internal"

# ---------------------------------------------------- Scripts ---------------------------------------------------------

# Copy Dev Scripts
COPY docker/php/dev-*   $PHP_INI_DIR/conf.d/
COPY docker/entrypoint/*-dev  docker/post-build/*-dev docker/pre-run/*-dev \
     # to
     /usr/local/bin/

RUN chmod +x /usr/local/bin/*-dev; \
    mv "$PHP_INI_DIR/php.ini-development" "$PHP_INI_DIR/php.ini"

USER www-data
# ------------------------------------------------- Entry Point --------------------------------------------------------

# Entrypoints
ENTRYPOINT ["entrypoint-dev"]
CMD ["php-fpm"]


# ======================================================================================================================
# ======================================================================================================================
#                                                  --- NGINX ---
# ======================================================================================================================
# ======================================================================================================================
FROM nginx:${NGINX_VERSION}-alpine AS nginx

# Required Args ( inherited from start of file, or passed at build )
ARG OS_PACKAGE_UPGRADE_TRIGGER
ARG SECURITY_UPGRADES

# OS_PACKAGE_UPGRADE_TRIGGER busts cache so installed packages and SECURITY_UPGRADES re-resolve against Alpine indexes.
RUN : "${OS_PACKAGE_UPGRADE_TRIGGER}" && \
    apk update && \
    apk upgrade --no-cache && \
    apk add --no-cache --upgrade ${SECURITY_UPGRADES}

RUN rm -rf /var/www/* /etc/nginx/conf.d/* && adduser -u 1000 -D -S -G www-data www-data
COPY docker/nginx/nginx-*   /usr/local/bin/
COPY docker/nginx/          /etc/nginx/
RUN chown -R www-data /etc/nginx/ && chmod +x /usr/local/bin/nginx-*

# The PHP-FPM Host
## Localhost is the sensible default assuming image run on a k8S Pod
ENV PHP_FPM_HOST="localhost"
ENV PHP_FPM_PORT="9000"
ENV NGINX_LOG_FORMAT="json"

# For Documentation
EXPOSE 8080

# Switch User
USER www-data

# Add Healthcheck
HEALTHCHECK CMD ["nginx-healthcheck"]

# Add Entrypoint
ENTRYPOINT ["nginx-entrypoint"]

# ======================================================================================================================
#                                                 --- NGINX PROD ---
# ======================================================================================================================

FROM nginx AS web

USER www-data

# Copy Public folder + Assets that's going to be served from Nginx
COPY --chown=www-data:www-data --from=app /app/public /app/public

# ======================================================================================================================
#                                                 --- NGINX DEV ---
# ======================================================================================================================
FROM nginx AS web-dev

ENV NGINX_LOG_FORMAT="combined"

COPY --chown=www-data:www-data docker/nginx/dev/*.conf   /etc/nginx/conf.d/
COPY --chown=www-data:www-data docker/nginx/dev/certs/   /etc/nginx/certs/
