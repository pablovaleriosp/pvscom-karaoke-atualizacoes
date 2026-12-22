#!/bin/bash
# PVSCOM Karaokê - instala a "ponte" do QR Code na máquina da Oracle.
# Uso (no SSH da máquina):
#   curl -fsSL https://pablovaleriosp.github.io/pvscom-karaoke-atualizacoes/ponte/instalar.sh | sudo bash
# Pode rodar de novo a qualquer momento (atualiza a ponte).
set -e
cd /
DOMINIO="karaoke.openmart.ia.br"
ORIGEM="https://pablovaleriosp.github.io/pvscom-karaoke-atualizacoes/ponte"
DIR=/opt/pvscom-ponte

[ "$(id -u)" = 0 ] || { echo "Rode com sudo:  curl -fsSL $ORIGEM/instalar.sh | sudo bash"; exit 1; }
echo "=== PVSCOM Karaokê: instalando a ponte do QR Code ($DOMINIO) ==="

# 1) O endereço precisa apontar para esta máquina (registro na Cloudflare, nuvem cinza).
IP=$(curl -fsS4 https://api.ipify.org || true)
DNS=$(getent ahostsv4 "$DOMINIO" | awk 'NR==1{print $1}')
echo "IP desta máquina: ${IP:-?}  |  $DOMINIO aponta para: ${DNS:-(nada ainda)}"
if [ -n "$IP" ] && [ "$DNS" != "$IP" ]; then
    echo "*** Atenção: $DOMINIO ainda não aponta para $IP."
    echo "    Na Cloudflare: registro A, nome 'karaoke', conteúdo $IP, proxy DESLIGADO (nuvem cinza)."
    echo "    A instalação continua; o cadeado (HTTPS) sai sozinho quando o endereço estiver certo."
fi

# 2) Libera as portas 80 e 443: para o NetBird (sem apagar nada; dá para religar depois).
if command -v docker >/dev/null 2>&1; then
    for c in $(docker ps -q --filter publish=443) $(docker ps -q --filter publish=80); do
        echo "Parando o container $(docker inspect -f '{{.Name}}' "$c") (usava a porta 80/443)..."
        docker update --restart=no "$c" >/dev/null || true
        docker stop "$c" >/dev/null || true
    done
    for c in $(docker ps -q --filter name=netbird); do
        docker update --restart=no "$c" >/dev/null || true; docker stop "$c" >/dev/null || true
    done
fi
for s in caddy nginx apache2 httpd traefik netbird; do
    if systemctl is-active --quiet "$s" 2>/dev/null; then echo "Parando o serviço $s..."; systemctl disable --now "$s" || true; fi
done
systemctl stop pvscom-caddy 2>/dev/null || true   # a própria ponte (reinstalação)
if ss -ltnH '( sport = :443 or sport = :80 )' 2>/dev/null | grep -q .; then
    echo "*** Ainda tem outro programa usando a porta 80 ou 443:"; ss -ltnp '( sport = :443 or sport = :80 )'
    echo "    Mande uma foto desta tela para o suporte."; exit 1
fi

# 3) Python (a ponte) e o Caddy (cadeado HTTPS automático).
if command -v apt-get >/dev/null 2>&1; then
    apt-get update -q && apt-get install -y -q python3 python3-venv curl ca-certificates >/dev/null
elif command -v dnf >/dev/null 2>&1; then
    dnf install -y -q python3 curl ca-certificates >/dev/null
fi
mkdir -p "$DIR"
curl -fsSL "$ORIGEM/ponte.py" -o "$DIR/ponte.py.novo" && mv "$DIR/ponte.py.novo" "$DIR/ponte.py"
[ -x "$DIR/venv/bin/python" ] || python3 -m venv "$DIR/venv"
"$DIR/venv/bin/pip" install -q --upgrade aiohttp

case "$(uname -m)" in aarch64|arm64) ARQ=arm64 ;; *) ARQ=amd64 ;; esac
if [ ! -x "$DIR/caddy" ]; then
    echo "Baixando o Caddy ($ARQ)..."
    curl -fsSL "https://caddyserver.com/api/download?os=linux&arch=$ARQ" -o "$DIR/caddy.novo"
    chmod +x "$DIR/caddy.novo" && mv "$DIR/caddy.novo" "$DIR/caddy"
fi
cat > "$DIR/Caddyfile" <<EOF
$DOMINIO {
	encode gzip
	reverse_proxy 127.0.0.1:8090
}
EOF

# 4) Serviços que ligam sozinhos com a máquina.
cat > /etc/systemd/system/pvscom-ponte.service <<EOF
[Unit]
Description=PVSCOM Karaokê - ponte do QR Code
After=network-online.target
[Service]
DynamicUser=yes
StateDirectory=pvscom-ponte
Environment=PONTE_REGISTRO=/var/lib/pvscom-ponte/registro.json
ExecStart=$DIR/venv/bin/python $DIR/ponte.py
Restart=always
RestartSec=3
[Install]
WantedBy=multi-user.target
EOF
cat > /etc/systemd/system/pvscom-caddy.service <<EOF
[Unit]
Description=PVSCOM Karaokê - Caddy (HTTPS da ponte)
After=network-online.target
[Service]
DynamicUser=yes
StateDirectory=pvscom-caddy
Environment=XDG_DATA_HOME=/var/lib/pvscom-caddy XDG_CONFIG_HOME=/var/lib/pvscom-caddy HOME=/var/lib/pvscom-caddy
AmbientCapabilities=CAP_NET_BIND_SERVICE
ExecStart=$DIR/caddy run --config $DIR/Caddyfile --adapter caddyfile
Restart=always
RestartSec=3
[Install]
WantedBy=multi-user.target
EOF

# 5) Firewall da própria máquina (imagens da Oracle bloqueiam tudo menos o SSH).
if command -v iptables >/dev/null 2>&1; then
    for p in 80 443; do
        iptables -C INPUT -p tcp --dport $p -j ACCEPT 2>/dev/null || iptables -I INPUT 1 -p tcp --dport $p -j ACCEPT
    done
    command -v netfilter-persistent >/dev/null 2>&1 && netfilter-persistent save >/dev/null 2>&1 || true
fi
if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    firewall-cmd -q --permanent --add-service=http --add-service=https && firewall-cmd -q --reload || true
fi

systemctl daemon-reload
systemctl enable -q --now pvscom-ponte pvscom-caddy
systemctl restart pvscom-ponte pvscom-caddy

# 6) Confere.
echo "Esperando o cadeado (HTTPS) ficar pronto..."
for i in $(seq 1 30); do
    if curl -fsS "https://$DOMINIO/" 2>/dev/null | grep -q "ponte ativa"; then
        echo; echo "=== Pronto! A ponte está funcionando: https://$DOMINIO/ ==="
        echo "Agora é só abrir o karaokê (Windows ou Pi): o QR Code passa a usar este endereço fixo."
        exit 0
    fi
    sleep 4
done
echo
echo "A ponte foi instalada, mas o endereço https://$DOMINIO ainda não respondeu."
echo "Confira o registro na Cloudflare (nuvem cinza) e se as portas 80 e 443 estão liberadas na Oracle."
echo "Para ver o que aconteceu:  sudo journalctl -u pvscom-caddy -n 30 --no-pager"
