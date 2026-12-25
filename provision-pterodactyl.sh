#!/usr/bin/env bash
# Aprovisionamiento de Pterodactyl Panel (y Wings opcional) en AlmaLinux 8/9.
# Para servidores NUEVOS. Ejecutar como root:
#
#   bash provision-pterodactyl.sh              (usa la IP detectada)
#   FQDN=203.0.113.10 bash provision-pterodactyl.sh   (IP manual)
#
# Opciones: SSL=1 (Let's Encrypt)  INSTALL_WINGS=1  TZ_APP=America/Montevideo
# Detiene el script ante un error, una variable sin definir o un fallo en una tubería
set -euo pipefail
# sudo no siempre incluye /usr/local/bin, que es donde queda Composer
export PATH="$PATH:/usr/local/bin"

# --- Configuración (se puede cambiar al ejecutar) ---
# Dirección del panel: por defecto, la primera IP del servidor
FQDN="${FQDN:-$(hostname -I | awk '{print $1}')}"  # IP del servidor
# Correo del administrador
EMAIL="${EMAIL:-diegolopez072004@gmail.com}"
# 1 = activar HTTPS (solo con dominio)
SSL="${SSL:-0}"
# 1 = instalar también Wings (ejecuta los servidores de juego)
INSTALL_WINGS="${INSTALL_WINGS:-0}"
# Zona horaria del panel
TZ_APP="${TZ_APP:-America/Montevideo}"
# Carpeta donde se instala el panel
DIR=/var/www/pterodactyl
# Archivo donde se guardan las claves generadas
CREDS=/root/pterodactyl-credenciales.txt

# Muestra el nombre de cada etapa
log() { echo -e "\n==> $*"; }
# Muestra un error y termina
die() { echo "ERROR: $*" >&2; exit 1; }

# --- Comprobaciones previas ---
# Se necesita ser root
[[ $EUID -eq 0 ]] || die "Ejecuta como root."
# Debe haber IP y correo
[[ -n $FQDN && -n $EMAIL ]] || die "No se detectó la IP. Ejecuta con FQDN=tu_IP."
# No permite SSL usando una IP
[[ $SSL != 1 || ! $FQDN =~ ^[0-9.]+$ ]] || die "Este script solo usa SSL con dominio. Con IP quita SSL=1."
# Lee la versión del sistema y confirma que sea AlmaLinux 8 o 9
. /etc/os-release
VER="${VERSION_ID%%.*}"
[[ $ID == almalinux && ( $VER == 8 || $VER == 9 ) ]] || die "Solo AlmaLinux 8 o 9."
# Evita sobrescribir un panel existente
! grep -qs "^APP_KEY=base64:" "$DIR/.env" || die "Ya existe un panel en $DIR. No se sobrescribe."

# --- Paquetes: EPEL, Remi (PHP 8.3), MariaDB, NGINX, Redis y Composer ---
log "Repositorios y dependencias"
dnf install -y epel-release dnf-plugins-core
dnf install -y "https://rpms.remirepo.net/enterprise/remi-release-${VER}.rpm"
dnf module reset -y php
dnf module enable -y php:remi-8.3
dnf install -y php php-{common,cli,fpm,gd,mysqlnd,pdo,mbstring,bcmath,xml,zip,process,intl,sodium,opcache} \
  mariadb-server nginx redis cronie tar unzip git curl openssl policycoreutils-python-utils
systemctl enable --now mariadb redis crond
curl -sS https://getcomposer.org/installer | php -- --install-dir=/usr/local/bin --filename=composer

# --- Base de datos ---
# Genera claves al azar, crea la base "panel" y su usuario
log "Base de datos"
DB_PASS="$(openssl rand -hex 16)"
ADMIN_PASS="Pt1$(openssl rand -hex 8)"
mysql <<SQL
CREATE DATABASE IF NOT EXISTS panel;
CREATE USER IF NOT EXISTS 'pterodactyl'@'127.0.0.1' IDENTIFIED BY '${DB_PASS}';
ALTER USER 'pterodactyl'@'127.0.0.1' IDENTIFIED BY '${DB_PASS}';
GRANT ALL PRIVILEGES ON panel.* TO 'pterodactyl'@'127.0.0.1' WITH GRANT OPTION;
FLUSH PRIVILEGES;
SQL
# Guarda las credenciales en un archivo que solo root puede leer
( umask 077; cat > "$CREDS" <<EOF
Usuario admin: admin
Email: $EMAIL
Clave admin: $ADMIN_PASS
Clave base de datos: $DB_PASS
EOF
)

# --- Panel ---
# Descarga la última versión, instala las librerías PHP y genera la clave de cifrado
log "Panel"
mkdir -p "$DIR"
cd "$DIR"
curl -fLo panel.tar.gz https://github.com/pterodactyl/panel/releases/latest/download/panel.tar.gz
tar -xzf panel.tar.gz
rm panel.tar.gz
chmod -R 755 storage/* bootstrap/cache/
cp .env.example .env
COMPOSER_ALLOW_SUPERUSER=1 composer install --no-dev --optimize-autoloader --no-interaction
php artisan key:generate --force

# Usa http, o https si SSL=1
SCHEME=http
[[ $SSL == 1 ]] && SCHEME=https
# Configura URL, zona horaria y Redis (caché, sesiones y cola)
php artisan p:environment:setup --no-interaction \
  --author="$EMAIL" --url="$SCHEME://$FQDN" --timezone="$TZ_APP" \
  --cache=redis --session=redis --queue=redis \
  --redis-host=127.0.0.1 --redis-port=6379 --settings-ui=true
# Conecta el panel con la base de datos
php artisan p:environment:database --no-interaction \
  --host=127.0.0.1 --port=3306 --database=panel \
  --username=pterodactyl --password="$DB_PASS"
# Crea las tablas y carga los datos iniciales
php artisan migrate --seed --force
# Crea el usuario administrador
php artisan p:user:make --no-interaction --email="$EMAIL" --username=admin \
  --name-first=Admin --name-last=Panel --password="$ADMIN_PASS" --admin=1
# Entrega los archivos al usuario del servidor web
chown -R nginx:nginx "$DIR"

# --- PHP-FPM: proceso que ejecuta el PHP del panel ---
log "PHP-FPM"
cat > /etc/php-fpm.d/pterodactyl.conf <<'EOF'
[pterodactyl]
user = nginx
group = nginx
listen = /run/php-fpm/pterodactyl.sock
listen.owner = nginx
listen.group = nginx
listen.mode = 0660
pm = ondemand
pm.max_children = 9
pm.process_idle_timeout = 10s
pm.max_requests = 200
EOF
systemctl enable php-fpm
systemctl restart php-fpm

# --- NGINX: servidor web que publica el panel en el puerto 80 ---
log "NGINX"
cat > /etc/nginx/conf.d/pterodactyl.conf <<EOF
server {
    listen 80;
    server_name ${FQDN};
    root ${DIR}/public;
    index index.php;
    client_max_body_size 100m;
    client_body_timeout 120s;

    location / {
        try_files \$uri \$uri/ /index.php?\$query_string;
    }

    location ~ \.php\$ {
        fastcgi_split_path_info ^(.+\.php)(/.+)\$;
        fastcgi_pass unix:/run/php-fpm/pterodactyl.sock;
        fastcgi_index index.php;
        include fastcgi_params;
        fastcgi_param PHP_VALUE "upload_max_filesize = 100M \n post_max_size=100M";
        fastcgi_param SCRIPT_FILENAME \$document_root\$fastcgi_script_name;
        fastcgi_param HTTP_PROXY "";
    }

    location ~ /\.ht {
        deny all;
    }
}
EOF

# --- SELinux: permisos para que la web funcione sin desactivar la protección ---
log "SELinux"
if selinuxenabled; then
  setsebool -P httpd_can_network_connect 1
  setsebool -P httpd_execmem 1
  setsebool -P httpd_unified 1
  semanage fcontext -a -t httpd_sys_rw_content_t "$DIR/storage(/.*)?" || true
  semanage fcontext -a -t httpd_sys_rw_content_t "$DIR/bootstrap/cache(/.*)?" || true
  restorecon -R "$DIR"
fi
# Valida la configuración de NGINX antes de reiniciarlo
nginx -t
systemctl enable nginx
systemctl restart nginx

# --- Tareas en segundo plano ---
# Cron ejecuta las tareas programadas cada minuto; pteroq procesa la cola
log "Cron y cola de trabajos"
echo "* * * * * nginx /usr/bin/php $DIR/artisan schedule:run >> /dev/null 2>&1" > /etc/cron.d/pterodactyl
cat > /etc/systemd/system/pteroq.service <<EOF
[Unit]
Description=Pterodactyl Queue Worker
After=redis.service

[Service]
User=nginx
Group=nginx
Restart=always
ExecStart=/usr/bin/php ${DIR}/artisan queue:work --queue=high,standard,low --sleep=3 --tries=3
StartLimitInterval=180
StartLimitBurst=30
RestartSec=5s

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable --now pteroq

# --- Firewall: abre los puertos solo si firewalld está activo ---
# 80/443 = web, 8080 = Wings, 2022 = SFTP
if systemctl is-active --quiet firewalld; then
  log "Firewall"
  firewall-cmd --permanent --add-service=http --add-service=https
  [[ $INSTALL_WINGS == 1 ]] && firewall-cmd --permanent --add-port=8080/tcp --add-port=2022/tcp
  firewall-cmd --reload
fi

# --- Certificado gratuito de Let's Encrypt (opcional) ---
if [[ $SSL == 1 ]]; then
  log "Certificado SSL"
  dnf install -y certbot python3-certbot-nginx
  certbot --nginx -d "$FQDN" -m "$EMAIL" --agree-tos --redirect --non-interactive
  systemctl enable --now certbot-renew.timer
fi

# --- Wings (opcional): instala Docker, el binario y su servicio ---
# Queda habilitado, pero se inicia después de copiar la configuración del nodo
if [[ $INSTALL_WINGS == 1 ]]; then
  log "Docker y Wings"
  dnf config-manager --add-repo https://download.docker.com/linux/centos/docker-ce.repo
  dnf install -y docker-ce docker-ce-cli containerd.io
  systemctl enable --now docker
  ARCH=amd64
  [[ $(uname -m) == aarch64 ]] && ARCH=arm64
  mkdir -p /etc/pterodactyl
  curl -fL -o /usr/local/bin/wings "https://github.com/pterodactyl/wings/releases/latest/download/wings_linux_${ARCH}"
  chmod u+x /usr/local/bin/wings
  cat > /etc/systemd/system/wings.service <<'EOF'
[Unit]
Description=Pterodactyl Wings Daemon
After=docker.service
Requires=docker.service
PartOf=docker.service

[Service]
User=root
WorkingDirectory=/etc/pterodactyl
LimitNOFILE=4096
PIDFile=/var/run/wings/daemon.pid
ExecStart=/usr/local/bin/wings
Restart=on-failure
StartLimitInterval=180
StartLimitBurst=30
RestartSec=5s

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable wings
fi

# --- Resumen final ---
log "Listo: $SCHEME://$FQDN"
echo "Credenciales en $CREDS"
echo "Guarda una copia de APP_KEY (en $DIR/.env) fuera del servidor."
if [[ $INSTALL_WINGS == 1 ]]; then
  echo "Wings: crea el nodo en el panel, copia su configuración a"
  echo "/etc/pterodactyl/config.yml y ejecuta: systemctl start wings"
fi
