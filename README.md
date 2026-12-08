# alt-infra-scripts
# Развертывание распределенной корпоративной инфраструктуры на базе Альт Линукс

Данное руководство описывает поэтапное развертывание отказоустойчивой распределенной сети предприятия (центральный офис и филиал) под управлением операционных систем семейства **Альт Линукс**. Конфигурация разделена на два логических этапа: построение базовой сетевой связности с динамической маршрутизацией и последующее развертывание прикладных и инфраструктурных сервисов.

## Архитектура сети и план IP-адресации

Инфраструктура объединяет два сегмента (центральный офис и удаленный филиал), подключенных к внешнему каналу через пограничный шлюз провайдера и связанных между собой защищенным туннелем поверх публичной сети.

| Роль узла в архитектуре | Сетевое имя (FQDN) | Сетевые интерфейсы и адресация | Основные функции и службы |
| --- | --- | --- | --- |
| **Шлюз провайдера** | `ISP.au-team.irpo` | Внешний порт: DHCP<br>Сегмент ЦО: `172.16.1.1/28`<br>Сегмент филиала: `172.16.2.1/28` | Выход в интернет (NAT/Masquerade), маршрутизация между сегментами, эталонный сервер точного времени (NTP Stratum 5) |
| **Пограничный маршрутизатор центрального офиса** | `hq-rtr.au-team.irpo` | Внешний порт: `172.16.1.2/28`<br>VLAN 100 (серверы): `192.168.100.1/27`<br>VLAN 200 (клиенты): `192.168.200.1/28`<br>VLAN 999 (управление): `192.168.99.1/29`<br>Туннель GRE: `10.10.10.1/30` | Маршрутизация VLAN, GRE-туннель до филиала, OSPF (MD5), DHCP-сервер (dnsmasq), PAT и проброс портов (DNAT) |
| **Пограничный маршрутизатор филиала** | `br-rtr.au-team.irpo` | Внешний порт: `172.16.2.2/28`<br>Канал к МЭ: `192.168.0.1/30`<br>Туннель GRE: `10.10.10.2/30` | Периметровая маршрутизация филиала, GRE-туннель до ЦО, OSPF (MD5), NAT и проброс портов (DNAT) |
| **Межсетевой экран филиала** | `br-fw.au-team.irpo` | Внешний порт: `192.168.0.2/30`<br>Внутренний сегмент: `192.168.1.17/28` (или `.1/28`) | Транзитная фильтрация трафика (nftables), анонсирование внутренней подсети в OSPF |
| **Инфраструктурный сервер центрального офиса** | `hq-srv.au-team.irpo` | VLAN 100: `192.168.100.2/27` | Авторитативный DNS (BIND в chroot), SSH (порт 2027), массив RAID 0 (mdadm), файловый сервер NFS, веб-стек LAMP (Apache2 + MariaDB) |
| **Сервер каталогов и приложений филиала** | `br-srv.au-team.irpo` | Внутренний порт: `192.168.1.18/28` | Контроллер домена Samba Active Directory, управляющий узел Ansible, контейнеризация Docker (веб-приложение и БД), SSH (порт 2027) |
| **Рабочая станция пользователя** | `hq-cli.au-team.irpo` | VLAN 200: динамический адрес (DHCP) из `192.168.200.0/28` | Клиент домена Active Directory (SSSD), делегирование прав sudo, автомонтирование общих папок NFS (autofs) |

## Этап 1. Построение базовой сетевой инфраструктуры

### 1.1. Настройка шлюза провайдера

Шлюз провайдера обеспечивает транзит пакетов между площадками, трансляцию сетевых адресов (NAT) для доступа локальных подсетей во внешнюю сеть и выступает точкой отсчета сетевой топологии.

#### 1.1.1. Объявление переменных среды, имени хоста и часового пояса

Перед выполнением команд определите актуальные имена сетевых интерфейсов с помощью `ip -br a` и при необходимости скорректируйте значения переменных окружения:

```bash
IFACE_INET="ens3"               # Внешний интерфейс в сторону сети Интернет (DHCP)
IFACE_TO_HQ="ens9"              # Внутренний интерфейс в сторону центрального офиса (172.16.1.0/28)
IFACE_TO_BR="ens8"              # Внутренний интерфейс в сторону филиала (172.16.2.0/28)
TIMEZONE="Europe/Moscow"        # Локальный часовой пояс

# Установка полного доменного имени (FQDN) и часового пояса
hostnamectl hostname ISP.au-team.irpo
timedatectl set-timezone "$TIMEZONE"
```

#### 1.1.2. Настройка сетевых интерфейсов и адресации в ETCnet

Настроим статическую IP-адресацию на внутренних сегментах и динамическое получение параметров на внешнем интерфейсе:

```bash
# Очистка и подготовка каталогов конфигурации интерфейсов
rm -rf /etc/net/ifaces/"$IFACE_TO_HQ" /etc/net/ifaces/"$IFACE_TO_BR"
mkdir -p /etc/net/ifaces/"$IFACE_TO_HQ" /etc/net/ifaces/"$IFACE_TO_BR" /etc/net/ifaces/"$IFACE_INET"

# Параметры внутренних статических интерфейсов
echo -e "BOOTPROTO=static\nTYPE=eth\nONBOOT=yes\nDISABLED=no\nCONFIG_IPV4=yes" > /etc/net/ifaces/"$IFACE_TO_HQ"/options
echo -e "BOOTPROTO=static\nTYPE=eth\nONBOOT=yes\nDISABLED=no\nCONFIG_IPV4=yes" > /etc/net/ifaces/"$IFACE_TO_BR"/options

# Назначение IP-адресов шлюза для сегментов ЦО и филиала
echo '172.16.1.1/28' > /etc/net/ifaces/"$IFACE_TO_HQ"/ipv4address
echo '172.16.2.1/28' > /etc/net/ifaces/"$IFACE_TO_BR"/ipv4address

# Настройка внешнего интерфейса на получение адреса по DHCP и резервных DNS
echo -e "BOOTPROTO=dhcp\nTYPE=eth\nONBOOT=yes\nDISABLED=no\nCONFIG_IPV4=yes" > /etc/net/ifaces/"$IFACE_INET"/options
echo 'NAMESERVERS="77.88.8.8 8.8.8.8"' >> /etc/net/options

# Применение сетевых настроек
systemctl restart network
```

#### 1.1.3. Включение маршрутизации пакетов в ядре (IP Forwarding)

Разрешим пересылку транзитного IPv4-трафика между сетевыми адаптерами и зафиксируем параметр в конфигурации ядра:

```bash
echo 1 > /proc/sys/net/ipv4/ip_forward
sed -i '/net.ipv4.ip_forward/d' /etc/net/sysctl.conf
echo "net.ipv4.ip_forward = 1" >> /etc/net/sysctl.conf
sysctl -p /etc/net/sysctl.conf
```

#### 1.1.4. Настройка трансляции адресов (NAT)

Для выхода подсетей центрального офиса и филиала во внешнюю сеть настраивается динамический NAT (Masquerade). Рекомендуется использовать современный пакетный фильтр **nftables** (либо классический **iptables** при его отсутствии).

**Вариант А: настройка через nftables (рекомендуемый)**

```bash
apt-get update && apt-get install nftables -y

cat << EOF > /etc/nftables/nftables.nft
#!/usr/sbin/nft -f
flush ruleset
table ip nat {
  chain postrouting {
    type nat hook postrouting priority srcnat;
    ip saddr { 172.16.1.0/28, 172.16.2.0/28 } oifname "$IFACE_INET" masquerade
  }
}
EOF

systemctl enable --now nftables
```

**Вариант Б: настройка через iptables (альтернативный)**

```bash
apt-get install iptables -y

iptables -t nat -F
iptables -t nat -A POSTROUTING -s 172.16.1.0/28 -o "$IFACE_INET" -j MASQUERADE
iptables -t nat -A POSTROUTING -s 172.16.2.0/28 -o "$IFACE_INET" -j MASQUERADE

iptables-save > /etc/sysconfig/iptables
systemctl enable --now iptables
```

#### 1.1.5. Гарантированный перезапуск сетевой подсистемы при загрузке

Чтобы исключить гонку инициализации виртуальных сетевых адаптеров при холодном старте системы, добавим задачу перезапуска службы `network` в планировщик `cron`:

```bash
(crontab -l 2>/dev/null | grep -v "systemctl restart network"; echo "@reboot /bin/systemctl restart network") | crontab -
```

### 1.2. Пограничный маршрутизатор центрального офиса

Маршрутизатор центрального офиса объединяет внутренние сегменты серверов (`VLAN 100`), пользовательских рабочих станций (`VLAN 200`) и управления (`VLAN 999`), поднимает туннель `gre1` до филиала, обменивается маршрутами по протоколу `OSPF` и выдает IP-адреса клиентским устройствам по `DHCP`.

#### 1.2.1. Переменные окружения, имя хоста и часовой пояс

```bash
IFACE_TO_ISP="ens8"             # Внешний интерфейс в сторону шлюза провайдера (172.16.1.0/28)
IFACE_TO_SW="ens9"              # Внутренний транковый интерфейс к коммутатору центрального офиса
TIMEZONE="Europe/Moscow"        # Локальный часовой пояс

hostnamectl hostname hq-rtr.au-team.irpo
timedatectl set-timezone "$TIMEZONE"
```

#### 1.2.2. Базовые интерфейсы, тегированные VLAN и туннель GRE

Настроим внешний интерфейс (`172.16.1.2/28`, шлюз `172.16.1.1`), транковый порт без IP-адреса, виртуальные интерфейсы `VLAN 100`, `VLAN 200`, `VLAN 999` и туннель `gre1` (`10.10.10.1/30` до `172.16.2.2`):

```bash
# Очистка старых каталогов и создание актуальной структуры ETCnet
rm -rf /etc/net/ifaces/"$IFACE_TO_ISP" /etc/net/ifaces/"$IFACE_TO_SW" /etc/net/ifaces/vlan{100,200,999} /etc/net/ifaces/gre1
mkdir -p /etc/net/ifaces/{"$IFACE_TO_ISP","$IFACE_TO_SW",vlan100,vlan200,vlan999,gre1}

# Внешний интерфейс (L3) и внутренний транковый порт (чистый L2 без IPv4)
echo -e "BOOTPROTO=static\nTYPE=eth\nONBOOT=yes\nDISABLED=no\nCONFIG_IPV4=yes" > /etc/net/ifaces/"$IFACE_TO_ISP"/options
echo -e "BOOTPROTO=static\nTYPE=eth\nONBOOT=yes\nDISABLED=no\nCONFIG_IPV4=no" > /etc/net/ifaces/"$IFACE_TO_SW"/options

echo '172.16.1.2/28' > /etc/net/ifaces/"$IFACE_TO_ISP"/ipv4address
echo 'default via 172.16.1.1' > /etc/net/ifaces/"$IFACE_TO_ISP"/ipv4route
echo -e "nameserver 77.88.8.8\nnameserver 8.8.8.8" > /etc/net/ifaces/"$IFACE_TO_ISP"/resolv.conf

# VLAN 100 (сегмент серверов ЦО — 192.168.100.1/27)
echo -e "TYPE=vlan\nHOST=$IFACE_TO_SW\nVID=100\nBOOTPROTO=static\nONBOOT=yes\nDISABLED=no\nCONFIG_IPV4=yes" > /etc/net/ifaces/vlan100/options
echo '192.168.100.1/27' > /etc/net/ifaces/vlan100/ipv4address

# VLAN 200 (сегмент рабочих станций ЦО — 192.168.200.1/28)
echo -e "TYPE=vlan\nHOST=$IFACE_TO_SW\nVID=200\nBOOTPROTO=static\nONBOOT=yes\nDISABLED=no\nCONFIG_IPV4=yes" > /etc/net/ifaces/vlan200/options
echo '192.168.200.1/28' > /etc/net/ifaces/vlan200/ipv4address

# VLAN 999 (сегмент управления — 192.168.99.1/29)
echo -e "TYPE=vlan\nHOST=$IFACE_TO_SW\nVID=999\nBOOTPROTO=static\nONBOOT=yes\nDISABLED=no\nCONFIG_IPV4=yes" > /etc/net/ifaces/vlan999/options
echo '192.168.99.1/29' > /etc/net/ifaces/vlan999/ipv4address

# Параметры GRE-туннеля до маршрутизатора филиала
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
```

#### 1.2.3. Установка пакетов, включение форвардинга и запуск сети

```bash
apt-get update && apt-get install sudo frr dnsmasq nftables -y

echo 1 > /proc/sys/net/ipv4/ip_forward
sed -i '/net.ipv4.ip_forward/d' /etc/net/sysctl.conf
echo "net.ipv4.ip_forward = 1" >> /etc/net/sysctl.conf
sysctl -p /etc/net/sysctl.conf

systemctl restart network
```

#### 1.2.4. Переключение резолвера на внутренний сервер каталогов и имен

После запуска центрального сервера каталогов и имен (`192.168.100.2`) перенаправим запросы на него с сохранением резервного внешнего резолвера:

```bash
rm -f /etc/net/ifaces/"$IFACE_TO_ISP"/resolv.conf
cat << 'EOF' > /etc/net/ifaces/vlan100/resolv.conf
search au-team.irpo
nameserver 192.168.100.2
nameserver 77.88.8.8
EOF
resolvconf -u 2>/dev/null || systemctl restart network
```

#### 1.2.5. Межсетевой экран и динамическая трансляция адресов (nftables)

```bash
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
```

#### 1.2.6. Учетная запись администратора net_admin и права sudo

```bash
useradd -m net_admin 2>/dev/null || true
echo "net_admin:P@ssw0rd" | chpasswd
usermod -aG wheel net_admin

mkdir -p /etc/sudoers.d
echo "net_admin ALL=(ALL:ALL) NOPASSWD: ALL" > /etc/sudoers.d/net_admin
chmod 440 /etc/sudoers.d/net_admin
```

#### 1.2.7. Динамическая маршрутизация OSPF (FRR)

Настроим `OSPF` с активным интерфейсом `gre1` (аутентификация MD5 по ключу `P@ssw0rd`) и пассивным режимом по умолчанию для остальных интерфейсов:

```bash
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
```

#### 1.2.8. Служба динамической выдачи адресов DHCP (dnsmasq)

Настроим раздачу адресов в сегменте `VLAN 200` (`192.168.200.2`–`192.168.200.14`, маска `/28`, шлюз `192.168.200.1`, DNS `192.168.100.2`, доменный суффикс `au-team.irpo`):

```bash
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
```

#### 1.2.9. Автозапуск сети и служб маршрутизации/DHCP при перезагрузке

```bash
(crontab -l 2>/dev/null | grep -v "systemctl restart network"; echo "@reboot /bin/sleep 5 && /bin/systemctl restart network frr dnsmasq") | crontab -

systemctl restart network frr dnsmasq
```

### 1.3. Пограничный маршрутизатор филиала

Маршрутизатор филиала связывает внешний сегмент провайдера (`172.16.2.0/28`), межсетевой экран филиала (`192.168.0.0/30`) и туннель `gre1` (`10.10.10.2/30`) до центрального офиса.

#### 1.3.1. Переменные окружения, имя хоста и часовой пояс

```bash
IFACE_TO_ISP="ens8"             # Внешний интерфейс в сторону шлюза провайдера (172.16.2.0/28)
IFACE_TO_FW="ens9"              # Внутренний интерфейс в сторону межсетевого экрана филиала (192.168.0.0/30)
TIMEZONE="Europe/Moscow"        # Локальный часовой пояс

hostnamectl hostname br-rtr.au-team.irpo
timedatectl set-timezone "$TIMEZONE"
```

#### 1.3.2. Сетевые интерфейсы и вторая сторона GRE-туннеля

```bash
rm -rf /etc/net/ifaces/"$IFACE_TO_ISP" /etc/net/ifaces/"$IFACE_TO_FW" /etc/net/ifaces/gre1
mkdir -p /etc/net/ifaces/{"$IFACE_TO_ISP","$IFACE_TO_FW",gre1}

echo -e "BOOTPROTO=static\nTYPE=eth\nONBOOT=yes\nDISABLED=no\nCONFIG_IPV4=yes" > /etc/net/ifaces/"$IFACE_TO_ISP"/options
echo -e "BOOTPROTO=static\nTYPE=eth\nONBOOT=yes\nDISABLED=no\nCONFIG_IPV4=yes" > /etc/net/ifaces/"$IFACE_TO_FW"/options

echo '172.16.2.2/28' > /etc/net/ifaces/"$IFACE_TO_ISP"/ipv4address
echo 'default via 172.16.2.1' > /etc/net/ifaces/"$IFACE_TO_ISP"/ipv4route
echo -e "nameserver 77.88.8.8\nnameserver 8.8.8.8" > /etc/net/ifaces/"$IFACE_TO_ISP"/resolv.conf

echo '192.168.0.1/30' > /etc/net/ifaces/"$IFACE_TO_FW"/ipv4address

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
```

#### 1.3.3. Форвардинг, запуск сети, установка пакетов и DNS

```bash
echo 1 > /proc/sys/net/ipv4/ip_forward
sed -i '/net.ipv4.ip_forward/d' /etc/net/sysctl.conf
echo "net.ipv4.ip_forward = 1" >> /etc/net/sysctl.conf
sysctl -p /etc/net/sysctl.conf

systemctl restart network

apt-get update && apt-get install sudo frr nftables -y

rm -f /etc/net/ifaces/"$IFACE_TO_ISP"/resolv.conf
cat << 'EOF' > /etc/net/ifaces/"$IFACE_TO_FW"/resolv.conf
search au-team.irpo
nameserver 192.168.100.2
nameserver 77.88.8.8
EOF
resolvconf -u 2>/dev/null || systemctl restart network
```

#### 1.3.4. Межсетевой экран, NAT (nftables) и учетная запись net_admin

```bash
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
        ip saddr { 192.168.0.0/30, 192.168.1.0/28, 192.168.1.16/28 } oifname "$IFACE_TO_ISP" masquerade
    }
}
EOF

systemctl enable --now nftables
systemctl restart nftables

useradd -m net_admin 2>/dev/null || true
echo "net_admin:P@ssw0rd" | chpasswd
usermod -aG wheel net_admin

mkdir -p /etc/sudoers.d
echo "net_admin ALL=(ALL:ALL) NOPASSWD: ALL" > /etc/sudoers.d/net_admin
chmod 440 /etc/sudoers.d/net_admin
```

#### 1.3.5. Динамическая маршрутизация OSPF (FRR) и перезапуск при загрузке

```bash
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

(crontab -l 2>/dev/null | grep -v "systemctl restart network"; echo "@reboot /bin/sleep 5 && /bin/systemctl restart network frr") | crontab -

systemctl restart network frr
```

### 1.4. Межсетевой экран филиала

Межсетевой экран филиала разделяет канал от маршрутизатора филиала (`192.168.0.0/30`) и внутренний серверный сегмент (`192.168.1.16/28`), обеспечивая маршрутизацию и обмен маршрутами по протоколу `OSPF`.

#### 1.4.1. Переменные окружения, имя хоста и часовой пояс

```bash
IFACE_TO_RTR="ens8"             # Внешний интерфейс в сторону маршрутизатора филиала (192.168.0.0/30)
IFACE_TO_SRV="ens9"             # Внутренний интерфейс в сторону сервера филиала (192.168.1.16/28)
TIMEZONE="Europe/Moscow"        # Локальный часовой пояс

hostnamectl hostname br-fw.au-team.irpo
timedatectl set-timezone "$TIMEZONE"
```

#### 1.4.2. Сетевые интерфейсы, адресация и запуск сети

```bash
rm -rf /etc/net/ifaces/"$IFACE_TO_RTR" /etc/net/ifaces/"$IFACE_TO_SRV"
mkdir -p /etc/net/ifaces/{"$IFACE_TO_RTR","$IFACE_TO_SRV"}

# Интерфейс к маршрутизатору филиала с временным внешним DNS на этап установки пакетов
echo -e "BOOTPROTO=static\nTYPE=eth\nONBOOT=yes\nDISABLED=no\nCONFIG_IPV4=yes" > /etc/net/ifaces/"$IFACE_TO_RTR"/options
echo '192.168.0.2/30' > /etc/net/ifaces/"$IFACE_TO_RTR"/ipv4address
echo 'default via 192.168.0.1' > /etc/net/ifaces/"$IFACE_TO_RTR"/ipv4route
echo -e "nameserver 77.88.8.8\nnameserver 8.8.8.8" > /etc/net/ifaces/"$IFACE_TO_RTR"/resolv.conf

# Внутренний интерфейс сегмента филиала
echo -e "BOOTPROTO=static\nTYPE=eth\nONBOOT=yes\nDISABLED=no\nCONFIG_IPV4=yes" > /etc/net/ifaces/"$IFACE_TO_SRV"/options
echo '192.168.1.17/28' > /etc/net/ifaces/"$IFACE_TO_SRV"/ipv4address

systemctl restart network
```

#### 1.4.3. Форвардинг пакетов и установка базовых утилит

```bash
echo 1 > /proc/sys/net/ipv4/ip_forward
sed -i '/net.ipv4.ip_forward/d' /etc/net/sysctl.conf
echo "net.ipv4.ip_forward = 1" >> /etc/net/sysctl.conf
sysctl -p /etc/net/sysctl.conf

apt-get update && apt-get install sudo frr nftables -y
```

#### 1.4.4. Динамическая маршрутизация OSPF (FRR)

Анонсируем подключенные сегменты через `redistribute connected` и оставляем активным в `OSPF` только интерфейс в сторону маршрутизатора филиала:

```bash
sed -i 's/^zebra=.*/zebra=yes/' /etc/frr/daemons
sed -i 's/^ospfd=.*/ospfd=yes/' /etc/frr/daemons

cat << EOF > /etc/frr/frr.conf
frr defaults traditional
hostname br-fw.au-team.irpo
!
interface $IFACE_TO_RTR
 ip ospf area 0
 ip ospf network point-to-point
exit
!
router ospf
 ospf router-id 3.3.3.3
 passive-interface default
 no passive-interface $IFACE_TO_RTR
 redistribute connected
exit
!
line vty
!
EOF

chown frr:frr /etc/frr/frr.conf
chmod 640 /etc/frr/frr.conf

systemctl enable --now frr
systemctl restart frr
```

#### 1.4.5. Переключение на корпоративный DNS, фильтр nftables, net_admin и автозапуск

```bash
cat << 'EOF' > /etc/net/ifaces/"$IFACE_TO_RTR"/resolv.conf
search au-team.irpo
nameserver 192.168.100.2
nameserver 77.88.8.8
EOF
resolvconf -u 2>/dev/null || systemctl restart network

cat << 'EOF' > /etc/nftables/nftables.nft
#!/usr/sbin/nft -f
flush ruleset

table ip filter {
    chain forward {
        type filter hook forward priority filter; policy accept;
    }
}
EOF
systemctl enable --now nftables
systemctl restart nftables

useradd -m net_admin 2>/dev/null || true
echo "net_admin:P@ssw0rd" | chpasswd
usermod -aG wheel net_admin

mkdir -p /etc/sudoers.d
echo "net_admin ALL=(ALL:ALL) NOPASSWD: ALL" > /etc/sudoers.d/net_admin
chmod 440 /etc/sudoers.d/net_admin

(crontab -l 2>/dev/null | grep -v "systemctl restart network"; echo "@reboot /bin/sleep 5 && /bin/systemctl restart network frr") | crontab -
```

### 1.5. Инфраструктурный сервер центрального офиса

Сервер центрального офиса работает в `VLAN 100`, предоставляет защищенный удаленный доступ по `SSH` на нестандартном порту и обслуживает прямую и обратную зоны домена имен.

#### 1.5.1. Переменные окружения, имя хоста, часовой пояс и сеть VLAN 100

```bash
IFACE_TO_SW="ens8"              # Физический транковый интерфейс к коммутатору центрального офиса
TIMEZONE="Europe/Moscow"        # Локальный часовой пояс

hostnamectl hostname hq-srv.au-team.irpo
timedatectl set-timezone "$TIMEZONE"

rm -rf /etc/net/ifaces/"$IFACE_TO_SW" /etc/net/ifaces/vlan100
mkdir -p /etc/net/ifaces/{"$IFACE_TO_SW",vlan100}

echo -e "BOOTPROTO=static\nTYPE=eth\nONBOOT=yes\nDISABLED=no\nCONFIG_IPV4=no" > /etc/net/ifaces/"$IFACE_TO_SW"/options
echo -e "TYPE=vlan\nHOST=$IFACE_TO_SW\nVID=100\nBOOTPROTO=static\nONBOOT=yes\nDISABLED=no\nCONFIG_IPV4=yes" > /etc/net/ifaces/vlan100/options

echo '192.168.100.2/27' > /etc/net/ifaces/vlan100/ipv4address
echo 'default via 192.168.100.1' > /etc/net/ifaces/vlan100/ipv4route
echo -e "nameserver 77.88.8.8\nnameserver 8.8.8.8" > /etc/net/ifaces/vlan100/resolv.conf

systemctl restart network
```

#### 1.5.2. Учетная запись sshuser и настройка службы SSH на порту 2027

```bash
useradd -u 2027 -m sshuser 2>/dev/null || true
echo "sshuser:P@ssw0rd" | chpasswd
usermod -aG wheel sshuser

mkdir -p /etc/sudoers.d
echo "sshuser ALL=(ALL:ALL) NOPASSWD: ALL" > /etc/sudoers.d/sshuser
chmod 440 /etc/sudoers.d/sshuser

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
```

#### 1.5.3. Установка BIND, переключение резолвера и базовая конфигурация в chroot

В **Альт Линукс** служба `BIND` исполняется в изолированном каталоге `/var/lib/bind`, поэтому конфигурационные файлы и файлы зон размещаются внутри `chroot`:

```bash
apt-get update && apt-get install bind bind-utils -y

cat << 'EOF' > /etc/net/ifaces/vlan100/resolv.conf
search au-team.irpo
nameserver 127.0.0.1
EOF
systemctl restart network

rndc-confgen -a -c /var/lib/bind/etc/bind/rndc.key
chown root:named /var/lib/bind/etc/bind/rndc.key
chmod 640 /var/lib/bind/etc/bind/rndc.key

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
```

#### 1.5.4. Файлы прямой и обратной зон и запуск службы имен

```bash
mkdir -p /var/lib/bind/etc/bind/zone

cat << 'EOF' > /var/lib/bind/etc/bind/zone/au-team.irpo
$TTL 1D
@ IN SOA au-team.irpo. root.au-team.irpo. (
                 2026120301 ; Serial
                 12H ; Refresh
                 1H  ; Retry
                 1W  ; Expire
                 1H ); Minimum
@ IN NS hq-srv.au-team.irpo.
hq-rtr IN A 192.168.100.1
hq-srv IN A 192.168.100.2
hq-cli IN A 192.168.200.2
br-rtr IN A 192.168.0.1
br-fw IN A 192.168.0.2
br-srv IN A 192.168.1.18
docker IN A 172.16.1.1
web IN A 172.16.2.1
EOF

cat << 'EOF' > /var/lib/bind/etc/bind/zone/168.192.in-addr.arpa
$TTL 1D
@ IN SOA au-team.irpo. root.au-team.irpo. (
                 2026120301 ; Serial
                 12H ; Refresh
                 1H  ; Retry
                 1W  ; Expire
                 1H ); Minimum
@ IN NS hq-srv.au-team.irpo.
1.100 IN PTR hq-rtr.au-team.irpo.
2.100 IN PTR hq-srv.au-team.irpo.
2.200 IN PTR hq-cli.au-team.irpo.
1.0 IN PTR br-rtr.au-team.irpo.
2.0 IN PTR br-fw.au-team.irpo.
18.1 IN PTR br-srv.au-team.irpo.
EOF

chown -R root:named /var/lib/bind/etc/bind
chmod 755 /var/lib/bind /var/lib/bind/etc /var/lib/bind/etc/bind /var/lib/bind/etc/bind/zone
chmod 644 /var/lib/bind/etc/bind/zone/*

named-checkconf -t /var/lib/bind /etc/bind/named.conf
named-checkzone au-team.irpo /var/lib/bind/etc/bind/zone/au-team.irpo
named-checkzone 168.192.in-addr.arpa /var/lib/bind/etc/bind/zone/168.192.in-addr.arpa

systemctl enable --now bind
systemctl restart bind


(crontab -l 2>/dev/null | grep -v "systemctl restart network"; echo "@reboot /bin/sleep 5 && /bin/systemctl restart network") | crontab -
```

### 1.6. Сервер каталогов и приложений филиала

На данном этапе выполняется базовая сетевая настройка узла филиала, создается пользователь удаленного доступа и настраивается служба `SSH` на порту `2027` (дальнейшие роли этого узла описываются на втором этапе).

#### 1.6.1. Переменные окружения, имя хоста и часовой пояс

```bash
IFACE_TO_FW="ens8"              # Физический интерфейс в сторону межсетевого экрана филиала (192.168.1.0/28)
TIMEZONE="Europe/Moscow"        # Локальный часовой пояс

hostnamectl hostname br-srv.au-team.irpo
timedatectl set-timezone "$TIMEZONE"
```

#### 1.6.2. Сетевые настройки, шлюз по умолчанию и корпоративный DNS

```bash
rm -rf /etc/net/ifaces/"$IFACE_TO_FW"
mkdir -p /etc/net/ifaces/"$IFACE_TO_FW"

echo -e "BOOTPROTO=static\nTYPE=eth\nONBOOT=yes\nDISABLED=no\nCONFIG_IPV4=yes" > /etc/net/ifaces/"$IFACE_TO_FW"/options
echo '192.168.1.18/28' > /etc/net/ifaces/"$IFACE_TO_FW"/ipv4address
echo 'default via 192.168.1.17' > /etc/net/ifaces/"$IFACE_TO_FW"/ipv4route

cat << 'EOF' > /etc/net/ifaces/"$IFACE_TO_FW"/resolv.conf
search au-team.irpo
nameserver 192.168.100.2
nameserver 77.88.8.8
EOF

systemctl restart network
```

#### 1.6.3. Учетная запись sshuser и конфигурация SSH

```bash
useradd -u 2027 -m sshuser 2>/dev/null || true
echo "sshuser:P@ssw0rd" | chpasswd
usermod -aG wheel sshuser

mkdir -p /etc/sudoers.d
echo "sshuser ALL=(ALL:ALL) NOPASSWD: ALL" > /etc/sudoers.d/sshuser
chmod 440 /etc/sudoers.d/sshuser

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

systemctl enable --now sshd
systemctl restart sshd
```

### 1.7. Рабочая станция пользователя

Клиентская машина подключается к сегменту `VLAN 200` центрального офиса и получает параметры сети по протоколу `DHCP` средствами `NetworkManager`.

#### 1.7.1. Переменные окружения, имя хоста и часовой пояс

```bash
IFACE_TO_SW="ens8"              # Физический интерфейс в сторону коммутатора центрального офиса
TIMEZONE="Europe/Moscow"        # Локальный часовой пояс

hostnamectl hostname hq-cli.au-team.irpo
timedatectl set-timezone "$TIMEZONE"
```

#### 1.7.2. Настройка интерфейса VLAN 200 и получения адреса по DHCP (NetworkManager)

```bash
# Удаление старых конфигов ETCnet во избежание конфликтов с NetworkManager
rm -rf /etc/net/ifaces/"$IFACE_TO_SW" /etc/net/ifaces/vlan200

# Удаление прежних профилей подключений NetworkManager для целевых устройств
nmcli -t -f UUID,DEVICE connection show | grep -E ":$IFACE_TO_SW$|:vlan200$" | cut -d: -f1 | xargs -r nmcli connection delete

# Создание родительского транкового профиля без IP-адреса и интерфейса VLAN 200 по DHCP
nmcli connection add type ethernet con-name "trunk-$IFACE_TO_SW" ifname "$IFACE_TO_SW" ipv4.method disabled ipv6.method ignore autoconnect yes
nmcli connection add type vlan con-name "vlan200" dev "$IFACE_TO_SW" id 200 ipv4.method auto ipv6.method ignore autoconnect yes

nmcli connection up "trunk-$IFACE_TO_SW"
nmcli connection up "vlan200"
```

## Этап 2. Развертывание прикладных и инфраструктурных сервисов

На втором этапе поверх готовой сетевой связности настраиваются служба синхронизации времени, проброс портов на пограничных узлах, фильтрация транзитного трафика, контроллер каталогов, хранилища данных, веб-приложения и средства автоматизации.

### 2.1. Эталонный сервер точного времени на шлюзе провайдера

#### 2.1.1. Параметры службы chrony и конфигурация сервера времени

Настроим `chronyd` на работу с вышестоящим источником времени и локальным уровнем `Stratum 5` для автономной раздачи времени в сегменты сети:

```bash
UPSTREAM_NTP="pool.ntp.org"     # Вышестоящий сервер точного времени
NTP_STRATUM="5"                 # Локальный уровень стратума сервера времени

apt-get update && apt-get install chrony -y

cat << EOF > /etc/chrony.conf
server $UPSTREAM_NTP iburst
driftfile /var/lib/chrony/drift
rtcsync

allow 172.16.1.0/28
allow 172.16.2.0/28
allow 192.168.0.0/30
allow 192.168.1.0/28
allow 192.168.99.0/29
allow 192.168.100.0/27
allow 192.168.200.0/28

local stratum $NTP_STRATUM
EOF

systemctl enable --now chronyd
systemctl restart chronyd
```

### 2.2. Проброс портов (DNAT) и NTP на пограничном маршрутизаторе центрального офиса

#### 2.2.1. Правила DNAT и маскарадинга в nftables

Перенаправим внешние подключения с портов `2027` и `8080` на сервер центрального офиса (`192.168.100.2`, порты `2027` и `80` соответственно):

```bash
IFACE_TO_ISP="ens8"             # Внешний интерфейс в сторону шлюза провайдера (172.16.1.2/28)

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
        
        # Проброс порта SSH (2027) на сервер центрального офиса
        iifname "$IFACE_TO_ISP" tcp dport 2027 dnat to 192.168.100.2:2027
        
        # Проброс веб-порта (8080) на порт 80 сервера центрального офиса
        iifname "$IFACE_TO_ISP" tcp dport 8080 dnat to 192.168.100.2:80
    }

    chain postrouting {
        type nat hook postrouting priority srcnat;
        ip saddr { 192.168.100.0/27, 192.168.200.0/28, 192.168.99.0/29 } oifname "$IFACE_TO_ISP" masquerade
    }
}
EOF

systemctl enable --now nftables
systemctl restart nftables
```

#### 2.2.2. Настройка клиента chrony с синхронизацией от шлюза провайдера

```bash
apt-get update && apt-get install chrony -y

cat << 'EOF' > /etc/chrony.conf
server 172.16.1.1 iburst
driftfile /var/lib/chrony/drift
rtcsync
EOF

systemctl enable --now chronyd
systemctl restart chronyd
sleep 3
chronyc makestep
```

### 2.3. Проброс портов (DNAT) и NTP на пограничном маршрутизаторе филиала

#### 2.3.1. Правила DNAT и NAT в nftables

Перенаправим входящий трафик с внешнего интерфейса филиала по портам `2027` и `8080` на внутренний сервер филиала (`192.168.1.2`):

```bash
IFACE_TO_ISP="ens8"             # Внешний интерфейс в сторону шлюза провайдера (172.16.2.2/28)
BR_SRV_IP="192.168.1.2"         # Внутренний IP-адрес сервера филиала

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
        
        # Проброс порта SSH (2027) на сервер филиала
        iifname "$IFACE_TO_ISP" tcp dport 2027 dnat to $BR_SRV_IP:2027
        
        # Проброс порта веб-приложения (8080) на сервер филиала
        iifname "$IFACE_TO_ISP" tcp dport 8080 dnat to $BR_SRV_IP:8080
    }

    chain postrouting {
        type nat hook postrouting priority srcnat;
        ip saddr { 192.168.0.0/30, 192.168.1.0/28 } oifname "$IFACE_TO_ISP" masquerade
    }
}
EOF

systemctl enable --now nftables
systemctl restart nftables
```

#### 2.3.2. Настройка клиента chrony с синхронизацией от шлюза провайдера

```bash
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
```

### 2.4. Правила транзитной фильтрации и NTP на межсетевом экране филиала

#### 2.4.1. Политика фильтрации транзитного трафика в nftables

```bash
BR_SRV_IP="192.168.1.2"         # IP-адрес сервера филиала за межсетевым экраном
NTP_SERVER_IP="172.16.2.1"      # IP-адрес сервера точного времени со стороны филиала

cat << EOF > /etc/nftables/nftables.nft
#!/usr/sbin/nft -f
flush ruleset

table ip filter {
    chain forward {
        type filter hook forward priority filter; policy accept;
        
        # Разрешение установленных и связанных соединений
        ct state established,related accept
        
        # Пропуск трафика на порт управления (2027) и веб-приложение (8080) узла филиала
        ip daddr $BR_SRV_IP tcp dport { 2027, 8080 } accept
    }
}
EOF

systemctl enable --now nftables
systemctl restart nftables
```

#### 2.4.2. Настройка клиента chrony на межсетевом экране филиала

```bash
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
```

### 2.5. Сервер каталогов и приложений филиала (Samba AD, Ansible, Docker)

На узле филиала разворачивается контроллер домена каталогов `Samba AD` для домена `au-team.irpo`, настраиваются учетные политики и группы, подготавливается узел автоматизации `Ansible` и запускаются контейнеры приложения и базы данных.

#### 2.5.1. Переменные окружения и развертывание контроллера домена Samba AD

```bash
IFACE_TO_FW="ens8"              # Интерфейс в сторону межсетевого экрана филиала (192.168.1.2/28)
ISO_MOUNT="/mnt/additional"     # Точка монтирования дополнительного диска с образами и материалами
DOMAIN_PASS="P@ssw0rd"          # Пароль администратора и доменных учетных записей

apt-get update && apt-get install samba-dc krb5-kinit bind-utils -y

systemctl stop samba smb nmb winbind 2>/dev/null || true
rm -f /etc/samba/smb.conf
rm -rf /var/lib/samba/private/* /var/lib/samba/sysvol/* /var/cache/samba/*

samba-tool domain provision \
  --use-rfc2307 \
  --realm=AU-TEAM.IRPO \
  --domain=AU-TEAM \
  --server-role=dc \
  --dns-backend=SAMBA_INTERNAL \
  --adminpass="$DOMAIN_PASS"

sed -i 's/dns forwarder = .*/dns forwarder = 192.168.100.2/' /etc/samba/smb.conf
cp -f /var/lib/samba/private/krb5.conf /etc/krb5.conf

cat << 'EOF' > /etc/net/ifaces/"$IFACE_TO_FW"/resolv.conf
search au-team.irpo
nameserver 127.0.0.1
nameserver 192.168.100.2
EOF
systemctl restart network

systemctl disable smb nmb winbind 2>/dev/null || true
systemctl enable --now samba
systemctl restart samba
```

#### 2.5.2. Политики паролей, блокировка учетных записей, группа и пользователи домена

```bash
samba-tool domain passwordsettings set --min-pwd-length=8
samba-tool domain passwordsettings set --complexity=off

samba-tool domain passwordsettings set --account-lockout-threshold=5
samba-tool domain passwordsettings set --account-lockout-duration=30
samba-tool domain passwordsettings set --account-lockout-window=30

samba-tool group add hq

for i in 1 2 3 4 5; do
    samba-tool user add "hquser$i" "$DOMAIN_PASS"
done

samba-tool group addmembers hq hquser1,hquser2,hquser3,hquser4,hquser5
```

#### 2.5.3. Настройка узла автоматизации Ansible и файла инвентаря

```bash
apt-get install ansible -y

mkdir -p /etc/ansible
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

# Для беспарольного подключения выполните раскладку открытого ключа на целевые узлы:
# ssh-copy-id net_admin@10.10.10.1
# ssh-copy-id net_admin@10.10.10.2
# ssh-copy-id net_admin@192.168.0.2
# ssh-copy-id -p 2027 sshuser@192.168.100.2
```

#### 2.5.4. Запуск контейнеров веб-приложения и базы данных (Docker)

```bash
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

cd /opt/web-app && docker compose up -d
```

#### 2.5.5. Синхронизация времени на сервере филиала (chrony)

```bash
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
```

### 2.6. Инфраструктурный сервер центрального офиса (RAID 0, NFS, LAMP)

На сервере центрального офиса добавляются записи служб каталогов в зону `au-team.irpo`, собирается массив `RAID 0`, публикуется сетевой каталог `NFS` для клиентского сегмента и разворачивается связка веб-сервера `Apache2` и `MariaDB`.

#### 2.6.1. Переменные окружения и обновление зоны DNS записями служб каталогов

Перед запуском убедитесь через `lsblk`, что указанные блочные устройства (`DISK1`, `DISK2`) свободны и соответствуют подготовленным дискам:

```bash
DISK1="/dev/sdb"                # Первый блочный диск для массива RAID 0
DISK2="/dev/sdc"                # Второй блочный диск для массива RAID 0
ISO_MOUNT="/mnt/additional"     # Точка монтирования диска с дистрибутивом приложения и дампом БД
DB_PASS="P@ssw0rd"              # Пароль пользователя базы данных webdb

cat << 'EOF' >> /var/lib/bind/etc/bind/zone/au-team.irpo

; Записи контроллера домена каталогов (br-srv.au-team.irpo)
_msdcs                  IN  NS      br-srv.au-team.irpo.
_ldap._tcp              IN  SRV     0 100 389 br-srv.au-team.irpo.
_kerberos._tcp          IN  SRV     0 100 88  br-srv.au-team.irpo.
_kerberos._udp          IN  SRV     0 100 88  br-srv.au-team.irpo.
_kpasswd._tcp           IN  SRV     0 100 464 br-srv.au-team.irpo.
_kpasswd._udp           IN  SRV     0 100 464 br-srv.au-team.irpo.
_gc._tcp                IN  SRV     0 100 3268 br-srv.au-team.irpo.
EOF

sed -i 's/2026120301/2026120302/' /var/lib/bind/etc/bind/zone/au-team.irpo
chown -R root:named /var/lib/bind/etc/bind/zone
chmod 640 /var/lib/bind/etc/bind/zone/*
systemctl restart bind
```

#### 2.6.2. Сборка массива RAID 0 (mdadm) и монтирование в /raid

```bash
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
```

#### 2.6.3. Публикация сетевого каталога NFS для клиентской подсети

```bash
apt-get install nfs-utils -y

mkdir -p /raid/nfs
chmod 777 /raid/nfs

echo "/raid/nfs 192.168.200.0/28(rw,sync,no_subtree_check,no_root_squash)" > /etc/exports

systemctl enable --now rpcbind nfs-server
exportfs -ra
exportfs -v
```

#### 2.6.4. Развертывание веб-приложения на стеке Apache2 и MariaDB

```bash
apt-get install apache2 apache2-mod_php8.1 php8.1-mysqli php8.1-pdo_mysql mariadb-server -y
systemctl enable --now httpd2 mariadb

mysql -u root -e "CREATE DATABASE IF NOT EXISTS webdb CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;"
mysql -u root -e "CREATE USER IF NOT EXISTS 'web'@'localhost' IDENTIFIED BY '$DB_PASS';"
mysql -u root -e "GRANT ALL PRIVILEGES ON webdb.* TO 'web'@'localhost';"
mysql -u root -e "FLUSH PRIVILEGES;"

mkdir -p "$ISO_MOUNT"
mount /dev/sr0 "$ISO_MOUNT" 2>/dev/null || mount /dev/cdrom "$ISO_MOUNT" 2>/dev/null || true

SQL_DUMP=$(find "$ISO_MOUNT" -maxdepth 3 -name "*.sql" | head -n 1)
[ -n "$SQL_DUMP" ] && mysql -u root webdb < "$SQL_DUMP" && echo "Импортирован дамп: $SQL_DUMP"

WEB_SRC=$(find "$ISO_MOUNT" -maxdepth 3 -name "index.php" -exec dirname {} \; | head -n 1)
if [ -n "$WEB_SRC" ]; then
    rm -rf /var/www/html/*
    cp -rf "$WEB_SRC"/* /var/www/html/
    chown -R apache2:apache2 /var/www/html/
    echo "Скопированы файлы сайта из: $WEB_SRC"
fi

systemctl restart httpd2
```

#### 2.6.5. Синхронизация времени на сервере центрального офиса (chrony)

```bash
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
```

### 2.7. Интеграция рабочей станции в домен и автомонтирование NFS

На клиентском узле настраивается синхронизация времени, выполняется ввод в домен каталогов `au-team.irpo` через `SSSD`, задаются ограниченные права `sudo` для группы `hq` и настраивается автоматическое монтирование каталога `NFS` через `autofs`.

#### 2.7.1. Переменные окружения и синхронизация времени (chrony)

```bash
HQ_SRV_IP="192.168.100.2"       # IP-адрес сервера центрального офиса (DNS и NFS)
NTP_SERVER_IP="172.16.1.1"      # IP-адрес сервера точного времени со стороны центрального офиса
DOMAIN_PASS="P@ssw0rd"          # Пароль учетной записи администратора домена au-team.irpo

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
```

#### 2.7.2. Ввод рабочей станции в домен каталогов через SSSD

```bash
apt-get install task-auth-ad-sssd krb5-kinit sudo -y

host -t SRV _ldap._tcp.au-team.irpo

system-auth write ad au-team.irpo hq-cli AU-TEAM Administrator "$DOMAIN_PASS"

systemctl enable --now oddjobd sssd
systemctl restart sssd
```

#### 2.7.3. Делегирование ограниченных прав sudo для доменной группы hq

Членам группы `hq` разрешается запускать без пароля только команды `cat`, `grep` и `id`:

```bash
CMD_CAT=$(which cat)
CMD_GREP=$(which grep)
CMD_ID=$(which id)

mkdir -p /etc/sudoers.d
cat << EOF > /etc/sudoers.d/domain_hq
%hq ALL=(ALL:ALL) NOPASSWD: $CMD_CAT, $CMD_GREP, $CMD_ID
%hq@au-team.irpo ALL=(ALL:ALL) NOPASSWD: $CMD_CAT, $CMD_GREP, $CMD_ID
EOF

chmod 440 /etc/sudoers.d/domain_hq
```

#### 2.7.4. Настройка автоматического монтирования NFS через autofs

```bash
apt-get install nfs-utils autofs -y

grep -q "/etc/auto.nfs" /etc/auto.master || echo "/mnt /etc/auto.nfs --timeout=60" >> /etc/auto.master
echo "nfs -fstype=nfs,rw,soft,intr $HQ_SRV_IP:/raid/nfs" > /etc/auto.nfs

systemctl enable --now autofs
systemctl restart autofs
ls -la /mnt/nfs
```

## Диагностика и проверка работоспособности

После завершения настройки узлов на первом и втором этапах выполните контрольные проверки состояния интерфейсов, маршрутизации, служб времени, каталогов, хранилищ и веб-приложений.

### Проверка шлюза провайдера

```bash
hostnamectl && timedatectl
sysctl net.ipv4.ip_forward
ip -br a && ip route show
ping 77.88.8.8 -c 3

# Проверка службы точного времени (после настройки NTP на втором этапе)
ss -lunp | grep 123
chronyc tracking
chronyc clients
```

### Проверка пограничного маршрутизатора центрального офиса

```bash
hostnamectl && timedatectl
ip -br a
vtysh -c "show ip ospf neighbor"
ip route show
su - net_admin -c "sudo id"

# Проверка правил DNAT и синхронизации времени (на втором этапе)
nft list ruleset | grep dnat
chronyc sources && chronyc tracking
```

### Проверка пограничного маршрутизатора филиала

```bash
ip -br -c a
ping 10.10.10.1 -c 3
vtysh -c "show ip ospf neighbor"
ip route show | grep ospf
su - net_admin -c "sudo id"

# Проверка правил DNAT и синхронизации времени (на втором этапе)
nft list ruleset | grep dnat
chronyc sources && chronyc tracking
```

### Проверка межсетевого экрана филиала

```bash
hostnamectl && timedatectl && ip -br a
vtysh -c "show ip ospf neighbor"
ip route show | grep ospf
ping 192.168.100.2 -c 3

# Проверка правил фильтрации и синхронизации времени (на втором этапе)
nft list ruleset
chronyc sources && chronyc tracking
```

### Проверка инфраструктурного сервера центрального офиса

```bash
hostnamectl && timedatectl && ip -br a
ss -ltnp | grep 2027
su - sshuser -c "sudo id"
host hq-rtr.au-team.irpo
host br-fw.au-team.irpo
host br-srv.au-team.irpo
host web.au-team.irpo
host 192.168.100.2
host 192.168.1.2

# Проверка RAID 0, NFS, веб-стека и синхронизации времени (на втором этапе)
cat /proc/mdstat && df -h | grep raid
exportfs -v
ss -ltnp | grep :80
curl -I http://127.0.0.1
chronyc sources && chronyc tracking
```

### Проверка сервера каталогов и приложений филиала

```bash
hostnamectl && timedatectl && ip -br -c a
ss -ltnp | grep 2027
su - sshuser -c "sudo id"
ping 192.168.100.2 -c 3
host hq-srv.au-team.irpo

# Проверка домена каталогов, контейнеров и синхронизации времени (на втором этапе)
samba-tool domain passwordsettings show
samba-tool group listmembers hq
host -t SRV _ldap._tcp.au-team.irpo 127.0.0.1
docker ps
ss -ltnp | grep -E "8080|3306"
chronyc sources && chronyc tracking
```

### Проверка рабочей станции пользователя

```bash
ip -br -c a
ip route show && cat /etc/resolv.conf
host hq-srv.au-team.irpo
host br-srv.au-team.irpo
ping 192.168.1.2 -c 3
ping 77.88.8.8 -c 3

# Проверка времени, доменной учетной записи, прав sudo и NFS (на втором этапе)
chronyc sources && chronyc tracking
id hquser1
getent passwd hquser1
su - hquser1 -c "sudo -l"
touch /mnt/nfs/test_cli.txt && ls -la /mnt/nfs && df -h | grep nfs
```

## Готовые сценарии автоматизации

Для ускорения первичного развертывания описанной конфигурации подготовлены типовые сценарии автоматизации (Bash-скрипты), вынесенные на отдельные подстраницы.

> [!NOTE]
> **Внимание:** Приведенные сценарии носят ознакомительный и базовый характер и рассчитаны исключительно на эталонную схему адресации и имена интерфейсов, указанные в данной статье. Перед запуском на реальном или тестовом оборудовании обязательно ознакомьтесь с содержимым каждого файла и адаптируйте переменные в шапке скрипта под вашу сетевую топологию.

### Сценарии для Этапа 1 (Базовая сеть)

* [Скрипт 1.1 — Шлюз провайдера](stage1-provider.md)
* [Скрипт 1.2 — Пограничный маршрутизатор центрального офиса](stage1-rtr-main.md)
* [Скрипт 1.3 — Пограничный маршрутизатор филиала](stage1-rtr-branch.md)
* [Скрипт 1.4 — Межсетевой экран филиала](stage1-fw-branch.md)
* [Скрипт 1.5 — Инфраструктурный сервер центрального офиса](stage1-srv-main.md)
* [Скрипт 1.6 — Сервер каталогов и приложений филиала](stage1-srv-branch.md)
* [Скрипт 1.7 — Рабочая станция пользователя](stage1-ws-user01.md)

### Сценарии для Этапа 2 (Прикладные сервисы)

* [Скрипт 2.1 — Эталонный сервер времени на шлюзе провайдера](stage2-provider.md)
* [Скрипт 2.2 — Маршрутизатор центрального офиса (DNAT и NTP)](stage2-rtr-main.md)
* [Скрипт 2.3 — Маршрутизатор филиала (DNAT и NTP)](stage2-rtr-branch.md)
* [Скрипт 2.4 — Межсетевой экран филиала (Фильтрация и NTP)](stage2-fw-branch.md)
* [Скрипт 2.5 — Сервер филиала (Samba AD, Ansible, Docker)](stage2-srv-branch.md)
* [Скрипт 2.6 — Сервер центрального офиса (RAID 0, NFS, LAMP)](stage2-srv-main.md)
* [Скрипт 2.7 — Рабочая станция пользователя (Ввод в домен и Autofs)](stage2-ws-user01.md)
