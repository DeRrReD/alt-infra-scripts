#!/bin/bash

# ==================================================
# КОНФИГУРАЦИЯ ИНТЕРФЕЙСОВ И ПАРАМЕТРОВ (ИЗМЕНИТЬ ПЕРЕД ЗАПУСКОМ)
# ==================================================
IFACE_TO_SW="ens8"              # Физический транковый интерфейс в сторону коммутатора HQ-SW
TIMEZONE="Europe/Moscow"        # Часовой пояс согласно месту проведения экзамена
# ==================================================

# Выход при любой ошибке выполнения
set -e

echo "=================================================="
echo "    СТАРТ АВТОМАТИЧЕСКОЙ НАСТРОЙКИ HQ-SRV         "
echo "=================================================="

# 1. ИМЯ ХОСТА И ЧАСОВОЙ ПОЯС
echo "[*] Настройка hostname и часового пояса ($TIMEZONE)..."
hostnamectl hostname hq-srv.au-team.irpo
timedatectl set-timezone "$TIMEZONE"

# 2. СЕТЕВОЙ ИНТЕРФЕЙС ЧЕРЕЗ VLAN 100 (ETCNET)
echo "[*] Очистка старых папок и настройка $IFACE_TO_SW и vlan100..."
rm -rf "/etc/net/ifaces/$IFACE_TO_SW" /etc/net/ifaces/vlan100
mkdir -p "/etc/net/ifaces/$IFACE_TO_SW" /etc/net/ifaces/vlan100

# Настройка физического порта $IFACE_TO_SW (чистый транк БЕЗ IP-адреса)
cat << EOF > "/etc/net/ifaces/$IFACE_TO_SW/options"
BOOTPROTO=static
TYPE=eth
ONBOOT=yes
DISABLED=no
CONFIG_IPV4=no
EOF

# Нарезка и привязка VLAN 100
cat << EOF > /etc/net/ifaces/vlan100/options
TYPE=vlan
HOST=$IFACE_TO_SW
VID=100
BOOTPROTO=static
ONBOOT=yes
DISABLED=no
CONFIG_IPV4=yes
EOF

# Запись сетевых адресов и временного DNS для скачивания пакетов
echo '192.168.100.2/27' > /etc/net/ifaces/vlan100/ipv4address
echo 'default via 192.168.100.1' > /etc/net/ifaces/vlan100/ipv4route
echo -e "nameserver 77.88.8.8\nnameserver 8.8.8.8" > /etc/net/ifaces/vlan100/resolv.conf

echo "[*] Перезапуск сетевой службы ETCnet..."
systemctl restart network

# 3. ПОЛЬЗОВАТЕЛЬ УДАЛЕННОГО ДОСТУПА (SSHUSER)
echo "[*] Создание пользователя sshuser (UID 2027) и настройка sudo..."
useradd -u 2027 -m sshuser 2>/dev/null || true
echo "sshuser:P@ssw0rd" | chpasswd
usermod -aG wheel sshuser

mkdir -p /etc/sudoers.d
echo "sshuser ALL=(ALL:ALL) NOPASSWD: ALL" > /etc/sudoers.d/sshuser
chmod 440 /etc/sudoers.d/sshuser

# 4. ЗАЩИТА И НАСТРОЙКА СЛУЖБЫ SSH (ПОРТ 2027)
echo "[*] Настройка безопасности SSHD (порт 2027)..."
echo "Authorized access only" > /etc/openssh/banner

cat << 'EOF' > /etc/openssh/sshd_config
Port 2027
PermitRootLogin no
PasswordAuthentication yes
MaxAuthTries 2
AllowUsers sshuser
Banner /etc/openssh/banner
Subsystem sftp /usr/libexec/openssh/sftp-server
EOF

systemctl restart sshd

# 5. УСТАНОВКА BIND9 И ЗАКОЛЬЦОВЫВАНИЕ DNS НА СЕБЯ
echo "[*] Обновление репозиториев и установка DNS-сервера (bind, bind-utils)..."
apt-get update && apt-get install bind bind-utils -y

echo "[*] Переключение сетевой карты на обслуживание локальным DNS..."
cat << 'EOF' > /etc/net/ifaces/vlan100/resolv.conf
search au-team.irpo
nameserver 127.0.0.1
EOF

systemctl restart network

# 6. ГЛОБАЛЬНАЯ КОНФИГУРАЦИЯ DNS (BIND9 В CHROOT)
echo "[*] Настройка Bind9 внутри chroot (/var/lib/bind/etc/bind)..."
rndc-confgen -a -c /var/lib/bind/etc/bind/rndc.key
chown root:named /var/lib/bind/etc/bind/rndc.key
chmod 640 /var/lib/bind/etc/bind/rndc.key

# Глобальные опции с форвардерами Яндекс.DNS
cat << 'EOF' > /var/lib/bind/etc/bind/options.conf
options {
  version "unknown";
  directory "/etc/bind/zone";
  dump-file "/var/run/named/named_dump.db";
  statistics-file "/var/run/named/named.stats";
  pid-file "/var/run/named/named.pid";

  listen-on { any; };
  forwarders { 77.88.8.7; 77.88.8.3; };
  recursion yes;
  allow-recursion { any; };
  allow-query { any; };
  dnssec-validation no;
};
EOF

# Подключение прямой и обратной зон в local.conf
cat << 'EOF' > /var/lib/bind/etc/bind/local.conf
zone "au-team.irpo" {
  type master;
  file "au-team.irpo";
};

zone "168.192.in-addr.arpa" {
  type master;
  file "168.192.in-addr.arpa";
};
EOF

# 7. НАСТРОЙКА ФАЙЛОВ БАЗ ДАННЫХ ЗОН DNS
echo "[*] Создание файлов прямой и обратной зон DNS..."
mkdir -p /var/lib/bind/etc/bind/zone

# Прямая зона (au-team.irpo)
cat << 'EOF' > /var/lib/bind/etc/bind/zone/au-team.irpo
$TTL	1D
@	IN	SOA	au-team.irpo. root.au-team.irpo. (
                	2026120301 ; Serial
                	12H ; Refresh
                	1H  ; Retry
                	1W  ; Expire
                	1H ); Minimum
@	IN	NS	hq-srv.au-team.irpo.
hq-rtr	IN	A	192.168.100.1
hq-srv	IN	A	192.168.100.2
hq-cli	IN	A	192.168.200.2
br-rtr	IN	A	192.168.0.1
br-fw	IN	A	192.168.0.2
br-srv	IN	A	192.168.1.18
docker	IN	A	172.16.1.1
web	IN	A	172.16.2.1
EOF

# Обратная зона (168.192.in-addr.arpa)
cat << 'EOF' > /var/lib/bind/etc/bind/zone/168.192.in-addr.arpa
$TTL	1D
@	IN	SOA	au-team.irpo. root.au-team.irpo. (
                	2026120301 ; Serial
                	12H ; Refresh
                	1H  ; Retry
                	1W  ; Expire
                	1H ); Minimum
@	IN	NS	hq-srv.au-team.irpo.
1.100	IN	PTR	hq-rtr.au-team.irpo.
2.100	IN	PTR	hq-srv.au-team.irpo.
2.200	IN	PTR	hq-cli.au-team.irpo.
1.0	IN	PTR	br-rtr.au-team.irpo.
2.0	IN	PTR	br-fw.au-team.irpo.
18.1	IN	PTR	br-srv.au-team.irpo.
EOF

# 8. НАЗНАЧЕНИЕ ПРАВ И ЗАПУСК DNS
echo "[*] Проверка синтаксиса зон и запуск службы bind..."
chown -R root:named /var/lib/bind/etc/bind
chmod 755 /var/lib/bind /var/lib/bind/etc /var/lib/bind/etc/bind /var/lib/bind/etc/bind/zone
chmod 644 /var/lib/bind/etc/bind/zone/*

named-checkconf -t /var/lib/bind /etc/bind/named.conf
named-checkzone au-team.irpo /var/lib/bind/etc/bind/zone/au-team.irpo
named-checkzone 168.192.in-addr.arpa /var/lib/bind/etc/bind/zone/168.192.in-addr.arpa

systemctl enable --now bind
systemctl restart bind


# 9. АВТОЗАПУСК СЕТИ ПОСЛЕ ПЕРЕЗАГРУЗКИ (CRON)
echo "[*] Добавление задачи @reboot в crontab..."
(crontab -l 2>/dev/null | grep -v "systemctl restart network"; echo "@reboot /bin/sleep 5 && /bin/systemctl restart network") | crontab -

echo "=================================================="
echo "   НАСТРОЙКА HQ-SRV УСПЕШНО ЗАВЕРШЕНА! ЧЕК:      "
echo "=================================================="
echo "1. Имя хоста, время и IP-адрес на vlan100:"
hostnamectl && timedatectl && ip -br a
echo ""
echo "2. Статус порта SSH (должен слушать порт 2027):"
ss -ltnp | grep 2027
echo ""
echo "3. Проверка прав sudo для sshuser:"
su - sshuser -c "sudo id"
echo ""
echo "4. Проверка прямой зоны DNS (все записи):"
host hq-rtr.au-team.irpo
host br-fw.au-team.irpo
host br-srv.au-team.irpo
host web.au-team.irpo
echo ""
echo "5. Проверка обратной зоны DNS (PTR-записи):"
host 192.168.100.2
host 192.168.1.18

# Обновляем окружение консоли для применения нового имени хоста
exec bash
