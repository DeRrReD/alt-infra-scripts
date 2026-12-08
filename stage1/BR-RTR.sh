#!/bin/bash

# ==================================================
# КОНФИГУРАЦИЯ ИНТЕРФЕЙСОВ И ПАРАМЕТРОВ (ИЗМЕНИТЬ ПЕРЕД ЗАПУСКОМ)
# ==================================================
IFACE_TO_ISP="ens8"             # Внешний интерфейс в сторону ISP (сеть 172.16.2.0/28)
IFACE_TO_FW="ens9"              # Внутренний интерфейс в сторону межсетевого экрана BR-FW (сеть 192.168.0.0/30)
TIMEZONE="Europe/Moscow"        # Часовой пояс согласно месту проведения экзамена
# ==================================================

# Выход при любой ошибке выполнения
set -e

echo "=================================================="
echo "    СТАРТ АВТОМАТИЧЕСКОЙ НАСТРОЙКИ BR-RTR         "
echo "=================================================="

# 1. ИМЯ ХОСТА И ЧАСОВОЙ ПОЯС
echo "[*] Настройка hostname и часового пояса ($TIMEZONE)..."
hostnamectl hostname br-rtr.au-team.irpo
timedatectl set-timezone "$TIMEZONE"

# 2. СЕТЕВЫЕ ИНТЕРФЕЙСЫ И АДРЕСАЦИЯ (ETCNET)
echo "[*] Очистка старых папок и настройка интерфейсов ($IFACE_TO_ISP, $IFACE_TO_FW)..."
rm -rf "/etc/net/ifaces/$IFACE_TO_ISP" "/etc/net/ifaces/$IFACE_TO_FW" /etc/net/ifaces/gre1
mkdir -p "/etc/net/ifaces/$IFACE_TO_ISP" "/etc/net/ifaces/$IFACE_TO_FW" /etc/net/ifaces/gre1

# Внешний порт (к ISP)
cat << EOF > "/etc/net/ifaces/$IFACE_TO_ISP/options"
BOOTPROTO=static
TYPE=eth
ONBOOT=yes
DISABLED=no
CONFIG_IPV4=yes
EOF

echo '172.16.2.2/28' > "/etc/net/ifaces/$IFACE_TO_ISP/ipv4address"
echo 'default via 172.16.2.1' > "/etc/net/ifaces/$IFACE_TO_ISP/ipv4route"
echo -e "nameserver 77.88.8.8\nnameserver 8.8.8.8" > "/etc/net/ifaces/$IFACE_TO_ISP/resolv.conf"

# Внутренний порт (к BR-FW, минимальная маска /30)
cat << EOF > "/etc/net/ifaces/$IFACE_TO_FW/options"
BOOTPROTO=static
TYPE=eth
ONBOOT=yes
DISABLED=no
CONFIG_IPV4=yes
EOF

echo '192.168.0.1/30' > "/etc/net/ifaces/$IFACE_TO_FW/ipv4address"

# 3. ВТОРАЯ СТОРОНА GRE-ТУННЕЛЯ
echo "[*] Настройка туннеля gre1 до HQ-RTR..."
cat << EOF > /etc/net/ifaces/gre1/options
TYPE=iptun
TUNTYPE=gre
TUNLOCAL=172.16.2.2
TUNREMOTE=172.16.1.2
TUNOPTIONS='ttl 64'
ONBOOT=yes
DISABLED=no
CONFIG_IPV4=yes
EOF

echo "10.10.10.2/30" > /etc/net/ifaces/gre1/ipv4address

# 4. МАРШРУТИЗАЦИЯ И ЗАПУСК СЕТИ
echo "[*] Включение маршрутизации IPv4 в ядре и перезапуск ETCnet..."
echo 1 > /proc/sys/net/ipv4/ip_forward
sed -i '/net.ipv4.ip_forward/d' /etc/net/sysctl.conf
echo "net.ipv4.ip_forward = 1" >> /etc/net/sysctl.conf
sysctl -p /etc/net/sysctl.conf

systemctl restart network

# 5. ПАКЕТЫ И ПЕРЕНАПРАВЛЕНИЕ DNS НА ГОЛОВНОЙ ОФИС
echo "[*] Обновление кэша пакетов и установка ПО (sudo, frr, nftables)..."
apt-get update && apt-get install sudo frr nftables -y

echo "[*] Переключение DNS на корпоративный сервер HQ-SRV (192.168.100.2)..."
rm -f "/etc/net/ifaces/$IFACE_TO_ISP/resolv.conf"
cat << 'EOF' > "/etc/net/ifaces/$IFACE_TO_FW/resolv.conf"
search au-team.irpo
nameserver 192.168.100.2
nameserver 77.88.8.8
EOF
resolvconf -u 2>/dev/null || systemctl restart network

# 6. МЕЖСЕТЕВОЙ ЭКРАН И NAT (NFTABLES)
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
        ip saddr { 192.168.0.0/30, 192.168.1.0/28 } oifname "$IFACE_TO_ISP" masquerade
    }
}
EOF

systemctl enable --now nftables
systemctl restart nftables

# 7. СОЗДАНИЕ СИСТЕМНОГО АДМИНИСТРАТОРА (NET_ADMIN)
echo "[*] Создание пользователя net_admin и настройка sudo..."
useradd -m net_admin 2>/dev/null || true
echo "net_admin:P@ssw0rd" | chpasswd
usermod -aG wheel net_admin

mkdir -p /etc/sudoers.d
echo "net_admin ALL=(ALL:ALL) NOPASSWD: ALL" > /etc/sudoers.d/net_admin
chmod 440 /etc/sudoers.d/net_admin

# 8. ДИНАМИЧЕСКАЯ МАРШРУТИЗАЦИЯ OSPF (ЧЕРЕЗ FRR)
echo "[*] Конфигурация FRR OSPF (gre1 с MD5 и соседство с BR-FW)..."
sed -i 's/^zebra=.*/zebra=yes/' /etc/frr/daemons
sed -i 's/^ospfd=.*/ospfd=yes/' /etc/frr/daemons

cat << EOF > /etc/frr/frr.conf
frr defaults traditional
hostname br-rtr.au-team.irpo
!
interface gre1
 ip ospf area 0
 ip ospf network point-to-point
 ip ospf authentication message-digest
 ip ospf message-digest-key 1 md5 P@ssw0rd
exit
!
interface $IFACE_TO_FW
 ip ospf area 0
 ip ospf network point-to-point
exit
!
router ospf
 ospf router-id 2.2.2.2
 passive-interface default
 no passive-interface gre1
 no passive-interface $IFACE_TO_FW
exit
!
line vty
!
EOF

chown frr:frr /etc/frr/frr.conf
chmod 640 /etc/frr/frr.conf

systemctl enable --now frr
systemctl restart frr

# 9. АВТОЗАПУСК СЕТИ И СЛУЖБ ПОСЛЕ ПЕРЕЗАГРУЗКИ (CRON)
echo "[*] Добавление задачи @reboot в crontab и финальный рестарт служб..."
(crontab -l 2>/dev/null | grep -v "systemctl restart network"; echo "@reboot /bin/sleep 5 && /bin/systemctl restart network frr") | crontab -

systemctl restart network frr

echo "=================================================="
echo "   НАСТРОЙКА BR-RTR УСПЕШНО ЗАВЕРШЕНА! ЧЕК:      "
echo "=================================================="
echo "1. Состояние интерфейсов ($IFACE_TO_ISP, $IFACE_TO_FW, gre1 должны быть UP):"
ip -br -c a
echo ""
echo "2. Доступность соседа (HQ-RTR) по туннелю (10.10.10.1):"
ping 10.10.10.1 -c 3 || echo "Ошибка: Туннель GRE не отвечает!"
echo ""
echo "3. Соседи OSPF (должны быть HQ-RTR 1.1.1.1 и BR-FW в состоянии Full):"
vtysh -c "show ip ospf neighbor"
echo ""
echo "4. Маршруты от OSPF (192.168.100.0/27, 192.168.200.0/28, 192.168.1.0/28):"
ip route show | grep ospf || echo "Маршруты OSPF еще не построились. Проверь статус FRR и BR-FW."
echo ""
echo "5. Проверка прав sudo для net_admin:"
su - net_admin -c "sudo id"

# Обновляем окружение консоли для применения нового имени хоста
exec bash

