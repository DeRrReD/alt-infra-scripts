#!/bin/bash

# ==================================================
# КОНФИГУРАЦИЯ ПЕРЕМЕННЫХ (ИЗМЕНИТЬ ПЕРЕД ЗАПУСКОМ)
# ==================================================
IFACE_TO_FW="ens8"              # Интерфейс в сторону BR-FW (IP: 192.168.1.2/28)
ISO_MOUNT="/mnt/additional"     # Точка монтирования диска Additional.iso
DOMAIN_PASS="P@ssw0rd"          # Единый пароль администратора и доменных пользователей
# ==================================================

# Выход при любой ошибке выполнения
set -e

echo "=================================================="
echo "   СТАРТ НАСТРОЙКИ МОДУЛЯ 2 ДЛЯ МАШИНЫ BR-SRV     "
echo "=================================================="

# 1. СЛУЖБА КАТАЛОГОВ (SAMBA ACTIVE DIRECTORY)
echo "[*] Установка пакетов Samba AD, Kerberos и DNS-утилит..."
apt-get update && apt-get install samba-dc krb5-kinit bind-utils -y

echo "[*] Очистка старых конфигураций и баз Samba..."
systemctl stop samba smb nmb winbind 2>/dev/null || true
rm -f /etc/samba/smb.conf
rm -rf /var/lib/samba/private/* /var/lib/samba/sysvol/* /var/cache/samba/*

echo "[*] Неинтерактивное развертывание контроллера домена au-team.irpo..."
samba-tool domain provision \
  --use-rfc2307 \
  --realm=AU-TEAM.IRPO \
  --domain=AU-TEAM \
  --server-role=dc \
  --dns-backend=SAMBA_INTERNAL \
  --adminpass="$DOMAIN_PASS"

sed -i 's/dns forwarder = .*/dns forwarder = 192.168.100.2/' /etc/samba/smb.conf
cp -f /var/lib/samba/private/krb5.conf /etc/krb5.conf

echo "[*] Переключение DNS BR-SRV на локальный SAMBA_INTERNAL (127.0.0.1)..."
cat << 'EOF' > "/etc/net/ifaces/$IFACE_TO_FW/resolv.conf"
search au-team.irpo
nameserver 127.0.0.1
nameserver 192.168.100.2
EOF
systemctl restart network

systemctl disable smb nmb winbind 2>/dev/null || true
systemctl enable --now samba
systemctl restart samba
sleep 3

# 2. НАСТРОЙКА КОРПОРАТИВНОЙ ПОЛИТИКИ ПАРОЛЕЙ
echo "[*] Настройка корпоративной политики паролей (длина 8, блокировка после 5 попыток)..."
samba-tool domain passwordsettings set --min-pwd-length=8
samba-tool domain passwordsettings set --complexity=off
samba-tool domain passwordsettings set --account-lockout-threshold=5
samba-tool domain passwordsettings set --account-lockout-duration=30
samba-tool domain passwordsettings set --account-lockout-window=30

# 3. ПОЛЬЗОВАТЕЛИ И ГРУППЫ ДОМЕНА
echo "[*] Создание доменной группы hq и пользователей hquser1..5..."
samba-tool group add hq

for i in 1 2 3 4 5; do
    samba-tool user add "hquser$i" "$DOMAIN_PASS"
done

samba-tool group addmembers hq hquser1,hquser2,hquser3,hquser4,hquser5

# 4. АВТОМАТИЗАЦИЯ И СВЯЗНОСТЬ (ANSIBLE)
echo "[*] Установка и настройка управляющего узла Ansible..."
apt-get install ansible -y

mkdir -p /etc/ansible /root/.ssh
[ -f /root/.ssh/id_rsa ] || ssh-keygen -t rsa -N "" -f /root/.ssh/id_rsa

cat << 'EOF' > /etc/ansible/ansible.cfg
[defaults]
inventory = /etc/ansible/hosts
host_key_checking = False
EOF

cat << 'EOF' > /etc/ansible/hosts
[routers]
hq-rtr ansible_host=10.10.10.1 ansible_user=net_admin ansible_become=yes
br-rtr ansible_host=10.10.10.2 ansible_user=net_admin ansible_become=yes

[firewalls]
br-fw ansible_host=192.168.0.2 ansible_user=net_admin ansible_become=yes

[servers]
hq-srv ansible_host=192.168.100.2 ansible_port=2027 ansible_user=sshuser ansible_become=yes

[clients]
hq-cli ansible_host=192.168.200.2 ansible_user=root
EOF

# 5. РАЗВЕРТЫВАНИЕ ВЕБ-СТЕКА (DOCKER)
echo "[*] Установка Docker и импорт образов с диска Additional.iso..."
apt-get install docker-engine docker-compose-v2 -y 2>/dev/null || apt-get install docker-ce docker-compose-plugin -y
systemctl enable --now docker

mkdir -p "$ISO_MOUNT" /opt/web-app
mount /dev/sr0 "$ISO_MOUNT" 2>/dev/null || mount /dev/cdrom "$ISO_MOUNT" 2>/dev/null || true
find "$ISO_MOUNT" -maxdepth 2 -name "*.tar*" -exec docker load -i {} \;

docker images

cat << EOF > /opt/web-app/docker-compose.yml
services:
  db:
    image: mariadb:latest
    restart: always
    ports:
      - "3306:3306"
    environment:
      MYSQL_ROOT_PASSWORD: $DOMAIN_PASS
      MYSQL_DATABASE: testapp
    volumes:
      - db_data:/var/lib/mysql

  web:
    image: testapp:latest
    restart: always
    ports:
      - "8080:8080"
    depends_on:
      - db

volumes:
  db_data:
EOF

echo "[*] Запуск стека контейнеров (testapp и mariadb)..."
cd /opt/web-app && docker compose up -d

# 6. СИНХРОНИЗАЦИЯ ВРЕМЕНИ (NTP КЛИЕНТ)
echo "[*] Установка и настройка клиента времени chrony (сервер 172.16.2.1)..."
apt-get install chrony -y

cat << 'EOF' > /etc/chrony.conf
server 172.16.2.1 iburst
driftfile /var/lib/chrony/drift
rtcsync
EOF

systemctl enable --now chronyd
systemctl restart chronyd
sleep 3
chronyc makestep

echo "=================================================="
echo "   НАСТРОЙКА BR-SRV (МОДУЛЬ 2) ЗАВЕРШЕНА! ЧЕК:    "
echo "=================================================="
echo "1. Политика паролей и участники группы hq:"
samba-tool domain passwordsettings show
samba-tool group listmembers hq
echo ""
echo "2. Проверка SRV-записи контроллера домена в DNS:"
host -t SRV _ldap._tcp.au-team.irpo 127.0.0.1
echo ""
echo "3. Статус контейнеров Docker (порты 8080 и 3306):"
docker ps
ss -ltnp | grep -E "8080|3306"
echo ""
echo "4. Статус синхронизации времени с ISP (должен быть символ ^* у 172.16.2.1):"
chronyc sources && chronyc tracking
echo ""
echo "[!] НАПОМИНАНИЕ: Раскидай SSH-ключ на управляемые хосты вручную:"
echo "    ssh-copy-id net_admin@10.10.10.1"
echo "    ssh-copy-id net_admin@10.10.10.2"
echo "    ssh-copy-id net_admin@192.168.0.2"
echo "    ssh-copy-id -p 2027 sshuser@192.168.100.2"

# Обновляем окружение консоли
exec bash

