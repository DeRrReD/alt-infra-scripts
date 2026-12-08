#!/bin/bash

# ==================================================
# КОНФИГУРАЦИЯ ИНТЕРФЕЙСОВ И ПАРАМЕТРОВ (ИЗМЕНИТЬ ПЕРЕД ЗАПУСКОМ)
# ==================================================
IFACE_TO_ISP="ens8"             # Внешний интерфейс в сторону ISP (сеть 172.16.1.0/28)
IFACE_TO_SW="ens9"              # Внутренний транковый интерфейс в сторону коммутатора HQ-SW
TIMEZONE="Europe/Moscow"        # Часовой пояс согласно месту проведения экзамена
# ==================================================

# Выход при любой ошибке выполнения
set -e

echo "=================================================="
echo "    СТАРТ АВТОМАТИЧЕСКОЙ НАСТРОЙКИ HQ-RTR         "
echo "=================================================="

# 1. ИМЯ ХОСТА И ЧАСОВОЙ ПОЯС
echo "[*] Настройка hostname и часового пояса ($TIMEZONE)..."
hostnamectl hostname hq-rtr.au-team.irpo
timedatectl set-timezone "$TIMEZONE"

# 2. СЕТЕВЫЕ ИНТЕРФЕЙСЫ (ETCNET)
echo "[*] Очистка старых папок и настройка физических интерфейсов ($IFACE_TO_ISP, $IFACE_TO_SW)..."
rm -rf "/etc/net/ifaces/$IFACE_TO_ISP" "/etc/net/ifaces/$IFACE_TO_SW" /etc/net/ifaces/vlan{100,200,999}
mkdir -p "/etc/net/ifaces/$IFACE_TO_ISP" "/etc/net/ifaces/$IFACE_TO_SW" /etc/net/ifaces/vlan{100,200,999}

# Настройка внешнего порта (к ISP)
cat << EOF > "/etc/net/ifaces/$IFACE_TO_ISP/options"
BOOTPROTO=static
TYPE=eth
ONBOOT=yes
DISABLED=no
CONFIG_IPV4=yes
EOF

echo '172.16.1.2/28' > "/etc/net/ifaces/$IFACE_TO_ISP/ipv4address"
echo 'default via 172.16.1.1' > "/etc/net/ifaces/$IFACE_TO_ISP/ipv4route"
echo -e "nameserver 77.88.8.8\nnameserver 8.8.8.8" > "/etc/net/ifaces/$IFACE_TO_ISP/resolv.conf"

# Настройка транкового порта (к HQ-SW, чистый транк БЕЗ IP-адреса)
cat << EOF > "/etc/net/ifaces/$IFACE_TO_SW/options"
BOOTPROTO=static
TYPE=eth
ONBOOT=yes
DISABLED=no
CONFIG_IPV4=no
EOF

# 3. СОЗДАНИЕ И НАСТРОЙКА ТЕГИРОВАННЫХ VLAN
echo "[*] Настройка VLAN 100, 200, 999 на интерфейсе $IFACE_TO_SW..."

# vlan100 (HQ-SRV)
cat << EOF > /etc/net/ifaces/vlan100/options
TYPE=vlan
HOST=$IFACE_TO_SW
VID=100
BOOTPROTO=static
ONBOOT=yes
DISABLED=no
CONFIG_IPV4=yes
EOF
echo '192.168.100.1/27' > /etc/net/ifaces/vlan100/ipv4address

# vlan200 (HQ-CLI)
cat << EOF > /etc/net/ifaces/vlan200/options
TYPE=vlan
HOST=$IFACE_TO_SW
VID=200
BOOTPROTO=static
ONBOOT=yes
DISABLED=no
CONFIG_IPV4=yes
EOF
echo '192.168.200.1/28' > /etc/net/ifaces/vlan200/ipv4address

# vlan999 (Management)
cat << EOF > /etc/net/ifaces/vlan999/options
TYPE=vlan
HOST=$IFACE_TO_SW
VID=999
BOOTPROTO=static
ONBOOT=yes
DISABLED=no
CONFIG_IPV4=yes
EOF
echo '192.168.99.1/29' > /etc/net/ifaces/vlan999/ipv4address

# Перезапуск сетевой службы для подъема физических интерфейсов и VLAN
systemctl restart network

# 4. УСТАНОВКА ПАКЕТОВ
echo "[*] Установка необходимого ПО (sudo, frr, dnsmasq, nftables)..."
apt-get update && apt-get install sudo frr dnsmasq nftables -y

# 5. НАСТРОЙКА GRE-ТУННЕЛЯ
echo "[*] Настройка туннеля gre1 до филиала BR-RTR..."
rm -rf /etc/net/ifaces/gre1
mkdir -p /etc/net/ifaces/gre1

cat << EOF > /etc/net/ifaces/gre1/options
TYPE=iptun
TUNTYPE=gre
TUNLOCAL=172.16.1.2
TUNREMOTE=172.16.2.2
TUNOPTIONS='ttl 64'
ONBOOT=yes
DISABLED=no
CONFIG_IPV4=yes
EOF

echo "10.10.10.1/30" > /etc/net/ifaces/gre1/ipv4address

# 6. ФОРВАРДИНГ И ЗАПУСК СЕТИ
echo "[*] Включение маршрутизации IPv4 в ядре и перезапуск сети..."
echo 1 > /proc/sys/net/ipv4/ip_forward
sed -i '/net.ipv4.ip_forward/d' /etc/net/sysctl.conf
echo "net.ipv4.ip_forward = 1" >> /etc/net/sysctl.conf
sysctl -p /etc/net/sysctl.conf

systemctl restart network

# 7. СМЕНА DNS НА КОРПОРАТИВНЫЙ
echo "[*] Перенос DNS на внутренний сервер HQ-SRV (192.168.100.2)..."
rm -f "/etc/net/ifaces/$IFACE_TO_ISP/resolv.conf"
cat << 'EOF' > /etc/net/ifaces/vlan100/resolv.conf
search au-team.irpo
nameserver 192.168.100.2
nameserver 77.88.8.8
EOF
resolvconf -u 2>/dev/null || systemctl restart network

# 8. МЕЖСЕТЕВОЙ ЭКРАН И NAT (NFTABLES)
echo "[*] Настройка правил фильтрации и PAT в nftables..."
cat << EOF > /etc/nftables/nftables.nft
#!/usr/sbin/nft -f
flush ruleset

table ip filter {
    chain forward {
        type filter hook forward priority filter; policy accept;
    }
}

table ip nat {
    chain postrouting {
        type nat hook postrouting priority srcnat;
        ip saddr { 192.168.100.0/27, 192.168.200.0/28, 192.168.99.0/29 } oifname "$IFACE_TO_ISP" masquerade
    }
}
EOF

systemctl enable --now nftables

# 9. ПОЛЬЗОВАТЕЛЬ NET_ADMIN (С SUDO БЕЗ ПАРОЛЯ)
echo "[*] Создание пользователя net_admin и настройка sudo..."
useradd -m net_admin 2>/dev/null || true
echo "net_admin:P@ssw0rd" | chpasswd
usermod -aG wheel net_admin

mkdir -p /etc/sudoers.d
echo "net_admin ALL=(ALL:ALL) NOPASSWD: ALL" > /etc/sudoers.d/net_admin
chmod 440 /etc/sudoers.d/net_admin

# 10. ДИНАМИЧЕСКАЯ МАРШРУТИЗАЦИЯ (FRR OSPF)
echo "[*] Конфигурация FRR OSPF с MD5-аутентификацией..."
sed -i 's/^zebra=.*/zebra=yes/' /etc/frr/daemons
sed -i 's/^ospfd=.*/ospfd=yes/' /etc/frr/daemons

cat << 'EOF' > /etc/frr/frr.conf
frr defaults traditional
hostname hq-rtr.au-team.irpo
!
interface gre1
 ip ospf area 0
 ip ospf network point-to-point
 ip ospf authentication message-digest
 ip ospf message-digest-key 1 md5 P@ssw0rd
exit
!
interface vlan100
 ip ospf area 0
exit
!
interface vlan200
 ip ospf area 0
exit
!
interface vlan999
 ip ospf area 0
exit
!
router ospf
 ospf router-id 1.1.1.1
 passive-interface default
 no passive-interface gre1
exit
!
line vty
!
EOF

chown frr:frr /etc/frr/frr.conf
chmod 640 /etc/frr/frr.conf
systemctl enable --now frr

# 11. DHCP-СЕРВЕР ДЛЯ HQ-CLI (DNSMASQ)
echo "[*] Настройка DHCP-сервера dnsmasq для vlan200..."
echo "AUTO_LOCAL_RESOLVER=no" > /etc/sysconfig/dnsmasq

cat << 'EOF' > /etc/dnsmasq.conf
port=0
interface=vlan200
bind-interfaces
listen-address=192.168.200.1
dhcp-authoritative
domain=au-team.irpo
dhcp-range=interface:vlan200,192.168.200.2,192.168.200.14,255.255.255.240,6h
dhcp-option=3,192.168.200.1
dhcp-option=6,192.168.100.2
dhcp-option=15,au-team.irpo
EOF

systemctl enable --now dnsmasq

# 12. АВТОЗАПУСК СЕТИ И СЛУЖБ ПОСЛЕ ПЕРЕЗАГРУЗКИ (CRON)
echo "[*] Добавление задачи @reboot в crontab и финальный рестарт служб..."
(crontab -l 2>/dev/null | grep -v "systemctl restart network"; echo "@reboot /bin/sleep 5 && /bin/systemctl restart network frr dnsmasq") | crontab -

systemctl restart network frr dnsmasq

echo "=================================================="
echo "   НАСТРОЙКА HQ-RTR УСПЕШНО ЗАВЕРШЕНА! ЧЕК:      "
echo "=================================================="
echo "1. Имя хоста и время:"
hostnamectl && timedatectl
echo ""
echo "2. IP-адреса на всех интерфейсах, VLAN и GRE-туннеле:"
ip -br a
echo ""
echo "3. Соседство OSPF (после настройки BR-RTR должно быть состояние Full):"
vtysh -c "show ip ospf neighbor"
echo ""
echo "4. Таблица маршрутизации:"
ip route show
echo ""
echo "5. Проверка прав sudo для net_admin:"
su - net_admin -c "sudo id"

# Обновляем окружение консоли для применения нового имени хоста
exec bash

