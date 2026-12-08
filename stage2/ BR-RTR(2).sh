#!/bin/bash

# ==================================================
# КОНФИГУРАЦИЯ ИНТЕРФЕЙСОВ И ПАРАМЕТРОВ (ИЗМЕНИТЬ ПЕРЕД ЗАПУСКОМ)
# ==================================================
IFACE_TO_ISP="ens8"             # Внешний интерфейс в сторону ISP (IP: 172.16.2.2/28)
BR_SRV_IP="192.168.1.2"         # Внутренний IP-адрес сервера BR-SRV (согласно Модулю 1 и DNS)
# ==================================================

# Выход при любой ошибке выполнения
set -e

echo "=================================================="
echo "   СТАРТ НАСТРОЙКИ МОДУЛЯ 2 ДЛЯ МАШИНЫ BR-RTR     "
echo "=================================================="

# 1. МЕЖСЕТЕВОЙ ЭКРАН И ПРОБРОС ПОРТОВ (DNAT)
echo "[*] Обновление правил nftables (SNAT и DNAT на $IFACE_TO_ISP -> $BR_SRV_IP)..."
cat << EOF > /etc/nftables/nftables.nft
#!/usr/sbin/nft -f
flush ruleset

table ip filter {
    chain forward {
        type filter hook forward priority filter; policy accept;
    }
}

table ip nat {
    chain prerouting {
        type nat hook prerouting priority dstnat;
        
        # Проброс порта SSH (2027) с внешнего $IFACE_TO_ISP на внутренний BR-SRV
        iifname "$IFACE_TO_ISP" tcp dport 2027 dnat to $BR_SRV_IP:2027
        
        # Проброс порта Web (8080) с внешнего $IFACE_TO_ISP на Docker-контейнер BR-SRV (порт 8080)
        iifname "$IFACE_TO_ISP" tcp dport 8080 dnat to $BR_SRV_IP:8080
    }

    chain postrouting {
        type nat hook postrouting priority srcnat;
        ip saddr { 192.168.0.0/30, 192.168.1.0/28 } oifname "$IFACE_TO_ISP" masquerade
    }
}
EOF

echo "[*] Применение правил межсетевого экрана..."
systemctl enable --now nftables
systemctl restart nftables

# 2. СИНХРОНИЗАЦИЯ ВРЕМЕНИ (NTP КЛИЕНТ)
echo "[*] Установка и настройка клиента времени chrony (сервер 172.16.2.1)..."
apt-get update && apt-get install chrony -y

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
echo "   НАСТРОЙКА BR-RTR (МОДУЛЬ 2) ЗАВЕРШЕНА! ЧЕК:    "
echo "=================================================="
echo "1. Проверка активных правил DNAT в nftables:"
nft list ruleset | grep dnat || echo "Ошибка: Правила DNAT не найдены!"
echo ""
echo "2. Источники синхронизации времени (должен быть символ ^* у 172.16.2.1):"
chronyc sources
echo ""
echo "3. Текущий статус синхронизации:"
chronyc tracking

# Обновляем окружение консоли
exec bash

