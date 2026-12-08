#!/bin/bash

# ==================================================
# КОНФИГУРАЦИЯ ПЕРЕМЕННЫХ (ИЗМЕНИТЬ ПЕРЕД ЗАПУСКОМ)
# ==================================================
DISK1="/dev/sdb"                # Первый диск для RAID 0
DISK2="/dev/sdc"                # Второй диск для RAID 0
ISO_MOUNT="/mnt/additional"     # Точка монтирования диска Additional.iso
DB_PASS="P@ssw0rd"              # Пароль пользователя web для БД webdb
# ==================================================

# Выход при любой ошибке выполнения
set -e

echo "=================================================="
echo "   СТАРТ НАСТРОЙКИ МОДУЛЯ 2 ДЛЯ МАШИНЫ HQ-SRV     "
echo "=================================================="

# 1. ОБНОВЛЕНИЕ DNS ДЛЯ РАБОТЫ ДОМЕНА SAMBA AD (SRV-ЗАПИСИ)
echo "[*] Добавление SRV-записей контроллера домена Samba AD (BR-SRV) в DNS..."
if ! grep -q "_msdcs" /var/lib/bind/etc/bind/zone/au-team.irpo; then
cat << 'EOF' >> /var/lib/bind/etc/bind/zone/au-team.irpo

; Записи контроллера домена Samba AD (BR-SRV)
_msdcs                  IN  NS      br-srv.au-team.irpo.
_ldap._tcp              IN  SRV     0 100 389 br-srv.au-team.irpo.
_kerberos._tcp          IN  SRV     0 100 88  br-srv.au-team.irpo.
_kerberos._udp          IN  SRV     0 100 88  br-srv.au-team.irpo.
_kpasswd._tcp           IN  SRV     0 100 464 br-srv.au-team.irpo.
_kpasswd._udp           IN  SRV     0 100 464 br-srv.au-team.irpo.
_gc._tcp                IN  SRV     0 100 3268 br-srv.au-team.irpo.
EOF
fi

sed -i 's/2026120301/2026120302/' /var/lib/bind/etc/bind/zone/au-team.irpo
chown -R root:named /var/lib/bind/etc/bind/zone
chmod 640 /var/lib/bind/etc/bind/zone/*
systemctl restart bind

# 2. НАСТРОЙКА МАССИВА RAID 0 (MDADM)
echo "[*] Установка mdadm и сборка массива RAID 0 ($DISK1 + $DISK2)..."
apt-get update && apt-get install mdadm -y

mdadm --zero-superblock "$DISK1" "$DISK2" 2>/dev/null || true
mdadm --create --verbose /dev/md0 --level=0 --raid-devices=2 "$DISK1" "$DISK2" --run

mdadm --detail --scan > /etc/mdadm.conf
mkfs.ext4 -F /dev/md0

mkdir -p /raid
sed -i '/\/raid/d' /etc/fstab
echo "UUID=$(blkid -s UUID -o value /dev/md0) /raid ext4 defaults 0 2" >> /etc/fstab

mount -a
df -h | grep raid

# 3. СЕТЕВОЙ ФАЙЛООБМЕННИК (NFS СЕРВЕР)
echo "[*] Настройка NFS-сервера (/raid/nfs для подсети 192.168.200.0/28)..."
apt-get install nfs-utils -y

mkdir -p /raid/nfs
chmod 777 /raid/nfs

echo "/raid/nfs 192.168.200.0/28(rw,sync,no_subtree_check,no_root_squash)" > /etc/exports

systemctl enable --now rpcbind nfs-server
exportfs -ra
exportfs -v

# 4. КЛАССИЧЕСКИЙ ВЕБ-СТЕК (LAMP)
echo "[*] Установка Apache2, PHP 8.1 и MariaDB..."
apt-get install apache2 apache2-mod_php8.1 php8.1-mysqli php8.1-pdo_mysql mariadb-server -y

systemctl enable --now httpd2 mariadb
sleep 2

echo "[*] Настройка базы данных webdb и пользователя web..."
mysql -u root -e "CREATE DATABASE IF NOT EXISTS webdb CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;"
mysql -u root -e "CREATE USER IF NOT EXISTS 'web'@'localhost' IDENTIFIED BY '$DB_PASS';"
mysql -u root -e "GRANT ALL PRIVILEGES ON webdb.* TO 'web'@'localhost';"
mysql -u root -e "FLUSH PRIVILEGES;"

echo "[*] Монтирование диска Additional.iso, импорт дампа и копирование файлов сайта..."
mkdir -p "$ISO_MOUNT"
mount /dev/sr0 "$ISO_MOUNT" 2>/dev/null || mount /dev/cdrom "$ISO_MOUNT" 2>/dev/null || true

SQL_DUMP=$(find "$ISO_MOUNT" -maxdepth 3 -name "*.sql" | head -n 1)
if [ -n "$SQL_DUMP" ]; then
    mysql -u root webdb < "$SQL_DUMP"
    echo "[+] Импортирован дамп БД: $SQL_DUMP"
else
    echo "[!] Файл дампа .sql на диске $ISO_MOUNT не найден."
fi

WEB_SRC=$(find "$ISO_MOUNT" -maxdepth 3 -name "index.php" -exec dirname {} \; | head -n 1)
if [ -n "$WEB_SRC" ]; then
    rm -rf /var/www/html/*
    cp -rf "$WEB_SRC"/* /var/www/html/
    chown -R apache2:apache2 /var/www/html/
    echo "[+] Скопированы файлы сайта из: $WEB_SRC"
else
    echo "[!] Файлы сайта (index.php) на диске $ISO_MOUNT не найдены."
fi

systemctl restart httpd2

# 5. СИНХРОНИЗАЦИЯ ВРЕМЕНИ (NTP КЛИЕНТ)
echo "[*] Установка и настройка клиента времени chrony (сервер 172.16.1.1)..."
apt-get install chrony -y

cat << 'EOF' > /etc/chrony.conf
server 172.16.1.1 iburst
driftfile /var/lib/chrony/drift
rtcsync
EOF

systemctl enable --now chronyd
systemctl restart chronyd
sleep 3
chronyc makestep

echo "=================================================="
echo "   НАСТРОЙКА HQ-SRV (МОДУЛЬ 2) ЗАВЕРШЕНА! ЧЕК:    "
echo "=================================================="
echo "1. Статус массива RAID 0 и монтирование /raid:"
cat /proc/mdstat && df -h | grep raid
echo ""
echo "2. Активные NFS-шары для 192.168.200.0/28:"
exportfs -v
echo ""
echo "3. Проверка веб-сервера Apache2 (порт 80) и БД webdb:"
ss -ltnp | grep :80 || echo "Ошибка: Apache не слушает порт 80!"
mysql -u web -p"$DB_PASS" -e "SHOW DATABASES; USE webdb; SHOW TABLES;"
curl -I http://127.0.0.1
echo ""
echo "4. Статус синхронизации времени с ISP (должен быть символ ^* у 172.16.1.1):"
chronyc sources && chronyc tracking

# Обновляем окружение консоли
exec bash

