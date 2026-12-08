#!/bin/bash

# ==================================================
# КОНФИГУРАЦИЯ ПЕРЕМЕННЫХ (ИЗМЕНИТЬ ПЕРЕД ЗАПУСКОМ)
# ==================================================
HQ_SRV_IP="192.168.100.2"       # IP-адрес сервера HQ-SRV (DNS и NFS-сервер)
NTP_SERVER_IP="172.16.1.1"      # IP-адрес эталонного NTP-сервера ISP (со стороны HQ)
DOMAIN_PASS="P@ssw0rd"          # Пароль учетной записи Administrator домена au-team.irpo
# ==================================================

# Выход при любой ошибке выполнения
set -e

echo "=================================================="
echo "   СТАРТ НАСТРОЙКИ МОДУЛЯ 2 ДЛЯ МАШИНЫ HQ-CLI     "
echo "=================================================="

# 1. СИНХРОНИЗАЦИЯ ВРЕМЕНИ (NTP КЛИЕНТ)
echo "[*] Установка и настройка клиента времени chrony (сервер $NTP_SERVER_IP)..."
apt-get update && apt-get install chrony -y

cat << EOF > /etc/chrony.conf
server $NTP_SERVER_IP iburst
driftfile /var/lib/chrony/drift
rtcsync
EOF

systemctl enable --now chronyd
systemctl restart chronyd
sleep 3
chronyc makestep

# 2. ИНТЕГРАЦИЯ В ДОМЕН ACTIVE DIRECTORY (SSSD)
echo "[*] Установка пакетов интеграции в AD (task-auth-ad-sssd, krb5-kinit, sudo)..."
apt-get install task-auth-ad-sssd krb5-kinit sudo -y

echo "[*] Проверка SRV-записей контроллера домена в DNS..."
host -t SRV _ldap._tcp.au-team.irpo

echo "[*] Ввод HQ-CLI в домен au-team.irpo через system-auth..."
system-auth write ad au-team.irpo hq-cli AU-TEAM Administrator "$DOMAIN_PASS"

systemctl enable --now oddjobd sssd
systemctl restart sssd
sleep 2

# 3. ДЕЛЕГИРОВАНИЕ ПРАВ SUDO ДЛЯ ГРУППЫ HQ
echo "[*] Настройка прав sudo для доменной группы hq (cat, grep, id)..."
CMD_CAT=$(which cat)
CMD_GREP=$(which grep)
CMD_ID=$(which id)

mkdir -p /etc/sudoers.d
cat << EOF > /etc/sudoers.d/domain_hq
%hq ALL=(ALL:ALL) NOPASSWD: $CMD_CAT, $CMD_GREP, $CMD_ID
%hq@au-team.irpo ALL=(ALL:ALL) NOPASSWD: $CMD_CAT, $CMD_GREP, $CMD_ID
EOF

chmod 440 /etc/sudoers.d/domain_hq

# 4. СЕТЕВОЙ ФАЙЛООБМЕННИК (КЛИЕНТ NFS И AUTOFS)
echo "[*] Установка nfs-utils и autofs, настройка монтирования /mnt/nfs..."
apt-get install nfs-utils autofs -y

grep -q "/etc/auto.nfs" /etc/auto.master || echo "/mnt /etc/auto.nfs --timeout=60" >> /etc/auto.master
echo "nfs -fstype=nfs,rw,soft,intr $HQ_SRV_IP:/raid/nfs" > /etc/auto.nfs

systemctl enable --now autofs
systemctl restart autofs
ls -la /mnt/nfs

echo "=================================================="
echo "   НАСТРОЙКА HQ-CLI (МОДУЛЬ 2) ЗАВЕРШЕНА! ЧЕК:    "
echo "=================================================="
echo "1. Статус синхронизации времени с ISP (должен быть символ ^* у $NTP_SERVER_IP):"
chronyc sources && chronyc tracking
echo ""
echo "2. Проверка видимости доменного пользователя hquser1 и группы hq:"
id hquser1 || echo "Ошибка: Доменный пользователь не найден, проверь SSSD и DNS!"
getent passwd hquser1 || true
echo ""
echo "3. Проверка прав sudo для пользователя hquser1 (должны быть только cat, grep, id):"
su - hquser1 -c "sudo -l" || true
echo ""
echo "4. Проверка автомонтирования NFS-шары (/mnt/nfs):"
touch /mnt/nfs/test_cli.txt && ls -la /mnt/nfs && df -h | grep nfs || echo "Ошибка: Шара /mnt/nfs не примонтировалась!"

# Обновляем окружение консоли
exec bash

