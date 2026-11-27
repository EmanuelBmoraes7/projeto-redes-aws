#!/bin/bash
# =====================================================================
#  PROJETO FINAL - Redes II | Infraestrutura completa na AWS
#  Rode no AWS CloudShell:  bash criar_infra.sh
#
#  Cria: VPC, sub-rede, Internet Gateway, tabela de rotas,
#        3 Security Groups, par de chaves, Elastic IP e 3 VMs Ubuntu 26.04
#        (cada VM se instala sozinha via user-data).
#  RODE APENAS UMA VEZ.
# =====================================================================
set -euo pipefail

# ---------------------- EDITE SÓ ESTAS 2 LINHAS ----------------------
DUCKDNS_SUB="seunome-redes"          # só o nome, sem ".duckdns.org"
DUCKDNS_TOKEN="cole-seu-token-aqui"  # token mostrado no topo de duckdns.org
# ---------------------------------------------------------------------

PREFIXO="projeto-redes"
TIPO="t3.micro"
VPC_CIDR="10.0.0.0/16"
SUBNET_CIDR="10.0.1.0/24"
IP_DB="10.0.1.10"
IP_PROXY="10.0.1.20"
IP_APP="10.0.1.30"
APP_PORTA="8000"
DOMINIO="${DUCKDNS_SUB}.duckdns.org"
CHAVE="${PREFIXO}-chave"

if [[ "$DUCKDNS_TOKEN" == "cole-seu-token-aqui" ]]; then
  echo "ERRO: edite DUCKDNS_SUB e DUCKDNS_TOKEN no topo do script."; exit 1
fi

REGIAO="${AWS_REGION:-$(aws configure get region)}"
export AWS_DEFAULT_REGION="$REGIAO"
DB_SENHA="$(openssl rand -hex 16)"
ADMIN_SENHA="$(openssl rand -hex 5)"
tag() { echo "ResourceType=$1,Tags=[{Key=Name,Value=$2}]"; }
passo() { echo; echo ">>> $*"; }

passo "Região: $REGIAO | Domínio: $DOMINIO"

# ---------------------- Imagem Ubuntu 26.04 --------------------------
AMI=$(aws ssm get-parameter \
  --name /aws/service/canonical/ubuntu/server/26.04/stable/current/amd64/hvm/ebs-gp3/ami-id \
  --query Parameter.Value --output text)
passo "AMI Ubuntu Server 26.04: $AMI"

# ---------------------- Rede -----------------------------------------
passo "Criando VPC $VPC_CIDR"
VPC_ID=$(aws ec2 create-vpc --cidr-block "$VPC_CIDR" \
  --tag-specifications "$(tag vpc ${PREFIXO}-vpc)" --query Vpc.VpcId --output text)
aws ec2 wait vpc-available --vpc-ids "$VPC_ID"
aws ec2 modify-vpc-attribute --vpc-id "$VPC_ID" --enable-dns-hostnames

passo "Criando Internet Gateway"
IGW_ID=$(aws ec2 create-internet-gateway \
  --tag-specifications "$(tag internet-gateway ${PREFIXO}-igw)" \
  --query InternetGateway.InternetGatewayId --output text)
aws ec2 attach-internet-gateway --internet-gateway-id "$IGW_ID" --vpc-id "$VPC_ID"

AZ=$(aws ec2 describe-availability-zones --query 'AvailabilityZones[0].ZoneName' --output text)
passo "Criando sub-rede $SUBNET_CIDR em $AZ"
SUBNET_ID=$(aws ec2 create-subnet --vpc-id "$VPC_ID" --cidr-block "$SUBNET_CIDR" \
  --availability-zone "$AZ" --tag-specifications "$(tag subnet ${PREFIXO}-subnet)" \
  --query Subnet.SubnetId --output text)
aws ec2 modify-subnet-attribute --subnet-id "$SUBNET_ID" --map-public-ip-on-launch

passo "Criando tabela de rotas (0.0.0.0/0 -> Internet Gateway)"
RT_ID=$(aws ec2 create-route-table --vpc-id "$VPC_ID" \
  --tag-specifications "$(tag route-table ${PREFIXO}-rt)" \
  --query RouteTable.RouteTableId --output text)
aws ec2 create-route --route-table-id "$RT_ID" --destination-cidr-block 0.0.0.0/0 \
  --gateway-id "$IGW_ID" > /dev/null
aws ec2 associate-route-table --route-table-id "$RT_ID" --subnet-id "$SUBNET_ID" > /dev/null

# ---------------------- Security Groups ------------------------------
novo_sg() {
  aws ec2 create-security-group --group-name "$1" --description "$2" --vpc-id "$VPC_ID" \
    --tag-specifications "$(tag security-group $1)" --query GroupId --output text
}
passo "Criando Security Groups"
SG_PROXY=$(novo_sg proxy-sg "VM02 Nginx: SSH e HTTPS 8443")
SG_APP=$(novo_sg app-sg "VM03 App: SSH e porta $APP_PORTA so do proxy")
SG_DB=$(novo_sg db-sg "VM01 Banco: SSH e 5432 so da app")

aws ec2 authorize-security-group-ingress --group-id "$SG_PROXY" --protocol tcp --port 22   --cidr 0.0.0.0/0 > /dev/null
aws ec2 authorize-security-group-ingress --group-id "$SG_PROXY" --protocol tcp --port 8443 --cidr 0.0.0.0/0 > /dev/null
aws ec2 authorize-security-group-ingress --group-id "$SG_APP"   --protocol tcp --port 22   --cidr 0.0.0.0/0 > /dev/null
aws ec2 authorize-security-group-ingress --group-id "$SG_APP"   --protocol tcp --port "$APP_PORTA" --source-group "$SG_PROXY" > /dev/null
aws ec2 authorize-security-group-ingress --group-id "$SG_DB"    --protocol tcp --port 22   --cidr 0.0.0.0/0 > /dev/null
aws ec2 authorize-security-group-ingress --group-id "$SG_DB"    --protocol tcp --port 5432 --source-group "$SG_APP" > /dev/null

# ---------------------- Chave SSH ------------------------------------
passo "Criando par de chaves $CHAVE"
aws ec2 create-key-pair --key-name "$CHAVE" --key-type ed25519 \
  --query KeyMaterial --output text > "${CHAVE}.pem"
chmod 400 "${CHAVE}.pem"

# ---------------------- Scripts de instalação (user-data) ------------
mkdir -p user-data

# Endurecimento do SSH (igual nas 3 VMs)
SSH_HARDEN='cat > /etc/ssh/sshd_config.d/99-projeto.conf <<EOF
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
EOF
systemctl restart ssh || true'

# ===== VM 01 - BANCO DE DADOS =====
cat > user-data/vm01-db.sh <<'EOF_DB'
#!/bin/bash
set -eux
hostnamectl set-hostname vm01-db
__SSH_HARDEN__
apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y postgresql

PGCONF=$(ls -d /etc/postgresql/*/main | head -1)
# Escuta no localhost e no IP privado da VPC
sed -i "s/^#\?listen_addresses.*/listen_addresses = 'localhost,__IP_DB__'/" "$PGCONF/postgresql.conf"
# Só a VM 03 (aplicação) pode se conectar, com senha (scram-sha-256)
echo "host  appdb  appuser  __IP_APP__/32  scram-sha-256" >> "$PGCONF/pg_hba.conf"
systemctl restart postgresql

runuser -u postgres -- psql -v ON_ERROR_STOP=1 -c "CREATE USER appuser WITH PASSWORD '__DB_SENHA__';"
runuser -u postgres -- psql -v ON_ERROR_STOP=1 -c "CREATE DATABASE appdb OWNER appuser;"
echo "VM01 PRONTA"
EOF_DB

# ===== VM 02 - PROXY REVERSO (Nginx + TLS) =====
cat > user-data/vm02-proxy.sh <<'EOF_PROXY'
#!/bin/bash
set -eux
hostnamectl set-hostname vm02-proxy
__SSH_HARDEN__
apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y nginx certbot curl

# Hooks do Certbot: validação DNS-01 gravando o TXT no DuckDNS (sem porta 80)
cat > /usr/local/bin/duckdns-auth.sh <<'EOF'
#!/bin/bash
curl -fsS "https://www.duckdns.org/update?domains=__SUB__&token=__TOKEN__&txt=${CERTBOT_VALIDATION}"
sleep 60
EOF
cat > /usr/local/bin/duckdns-clean.sh <<'EOF'
#!/bin/bash
curl -fsS "https://www.duckdns.org/update?domains=__SUB__&token=__TOKEN__&txt=removed&clear=true"
EOF
chmod 700 /usr/local/bin/duckdns-auth.sh /usr/local/bin/duckdns-clean.sh

# Remove o site padrão (porta 80) - não usamos HTTP
rm -f /etc/nginx/sites-enabled/default
systemctl reload nginx || true

# Emite o certificado Let's Encrypt (renovação automática pelo certbot.timer)
for tentativa in 1 2 3; do
  certbot certonly --manual --preferred-challenges dns \
    --manual-auth-hook /usr/local/bin/duckdns-auth.sh \
    --manual-cleanup-hook /usr/local/bin/duckdns-clean.sh \
    --deploy-hook "systemctl reload nginx" \
    -d __DOMINIO__ --agree-tos --register-unsafely-without-email --non-interactive && break
  sleep 30
done

cat > /etc/nginx/sites-available/app <<'EOF'
server {
    listen 8443 ssl;
    server_name __DOMINIO__;

    ssl_certificate     /etc/letsencrypt/live/__DOMINIO__/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/__DOMINIO__/privkey.pem;
    ssl_protocols       TLSv1.2 TLSv1.3;

    # Se alguém tentar http:// na 8443, redireciona para https://
    error_page 497 https://$host:8443$request_uri;

    access_log /var/log/nginx/app_access.log;
    error_log  /var/log/nginx/app_error.log;

    location / {
        proxy_pass http://__IP_APP__:__APP_PORTA__;
        proxy_set_header Host              $http_host;
        proxy_set_header X-Real-IP         $remote_addr;
        proxy_set_header X-Forwarded-For   $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
    }
}
EOF
ln -sf /etc/nginx/sites-available/app /etc/nginx/sites-enabled/app
nginx -t
systemctl reload nginx
echo "VM02 PRONTA"
EOF_PROXY

# ===== VM 03 - APLICAÇÃO (Python Flask + Gunicorn + systemd) =====
cat > user-data/vm03-app.sh <<'EOF_APP'
#!/bin/bash
set -eux
hostnamectl set-hostname vm03-app
__SSH_HARDEN__
apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y python3-flask python3-psycopg2 gunicorn postgresql-client

useradd --system --home /opt/app --shell /usr/sbin/nologin app || true
mkdir -p /opt/app

cat > /opt/app/app.py <<'PYEOF'
__APP_PY__
PYEOF

cat > /opt/app/.env <<'EOF'
DB_HOST=__IP_DB__
DB_PORT=5432
DB_NAME=appdb
DB_USER=appuser
DB_PASSWORD=__DB_SENHA__
ADMIN_SENHA=__ADMIN_SENHA__
EOF
chown -R app:app /opt/app
chmod 600 /opt/app/.env

cat > /etc/systemd/system/app.service <<'EOF'
[Unit]
Description=Portal de Noticias (Flask + Gunicorn)
After=network-online.target
Wants=network-online.target

[Service]
User=app
Group=app
WorkingDirectory=/opt/app
EnvironmentFile=/opt/app/.env
ExecStart=/usr/bin/gunicorn --workers 2 --bind 0.0.0.0:__APP_PORTA__ app:app
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable --now app
echo "VM03 PRONTA"
EOF_APP

# ---------- Código da aplicação (inserido no user-data da VM 03) ----------
cat > user-data/app.py <<'PYEOF'
import hmac
import os
import socket

import psycopg2
from flask import Flask, abort, jsonify, redirect, render_template, request
from jinja2 import DictLoader

app = Flask(__name__)

CATEGORIAS = ["Tecnologia", "Redes", "Cloud", "Segurança", "Educação"]

SQL_TABELA = """
CREATE TABLE IF NOT EXISTS noticias (
    id         SERIAL PRIMARY KEY,
    titulo     VARCHAR(160) NOT NULL,
    resumo     VARCHAR(300) NOT NULL,
    conteudo   TEXT         NOT NULL,
    categoria  VARCHAR(40)  NOT NULL,
    autor      VARCHAR(80)  NOT NULL,
    publicado_em TIMESTAMPTZ NOT NULL DEFAULT now()
)
"""

NOTICIAS_INICIAIS = [
    ("Aplicação do projeto de Redes II entra no ar na AWS",
     "Portal roda em três máquinas EC2 com Ubuntu 26.04, separadas em banco de dados, proxy reverso e aplicação.",
     "O portal que você está lendo foi publicado como projeto final da disciplina de Redes II.\n\n"
     "A infraestrutura usa três máquinas virtuais na mesma VPC: a VM 01 guarda as notícias no PostgreSQL, "
     "a VM 02 recebe os acessos da internet pelo Nginx e a VM 03 executa a aplicação em Python.\n\n"
     "A comunicação interna acontece apenas pelos endereços IP privados da rede 10.0.1.0/24.",
     "Redes", "Redação"),
    ("Como funciona um proxy reverso",
     "O Nginx recebe a conexão HTTPS na porta 8443 e repassa a requisição para a aplicação na rede privada.",
     "Um proxy reverso fica entre o usuário e o servidor de aplicação. O usuário nunca fala direto com a aplicação.\n\n"
     "Neste projeto, o Nginx termina a conexão TLS, adiciona cabeçalhos como X-Forwarded-For e encaminha a "
     "requisição para 10.0.1.30:8000. Assim, a porta interna da aplicação não fica exposta na internet.",
     "Tecnologia", "Redação"),
    ("Certificado HTTPS emitido sem abrir a porta 80",
     "A validação DNS-01 do Let's Encrypt prova a posse do domínio por meio de um registro TXT.",
     "Normalmente o Let's Encrypt valida o domínio acessando o servidor pela porta 80. Como o projeto proíbe "
     "acesso HTTP sem criptografia, foi usada a validação DNS-01.\n\n"
     "O Certbot grava um registro TXT temporário no DuckDNS, o Let's Encrypt confere esse registro e emite o "
     "certificado. A renovação é automática.",
     "Segurança", "Redação"),
    ("Security Groups funcionam como firewall de cada máquina",
     "Cada VM só aceita as portas necessárias, e apenas das origens autorizadas.",
     "O banco de dados aceita a porta 5432 somente da máquina de aplicação. A aplicação aceita a porta 8000 "
     "somente do proxy. Apenas o proxy recebe conexões da internet, na porta 8443.\n\n"
     "Essa separação reduz a superfície de ataque: mesmo que alguém descubra o IP do banco, não consegue se conectar.",
     "Cloud", "Redação"),
]

TEMPLATES = {
    "base.html": """<!doctype html>
<html lang="pt-br"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>{% block titulo %}Portal de Notícias{% endblock %} - Redes II</title>
<style>
 *{box-sizing:border-box} body{margin:0;font-family:Georgia,'Times New Roman',serif;background:#fafafa;color:#1a1a1a}
 header{background:#111;color:#fff;padding:18px 0;border-bottom:4px solid #c8102e}
 html,body{height:100%} body{display:flex;flex-direction:column;min-height:100vh}
 .wrap{max-width:960px;margin:0 auto;padding-left:18px;padding-right:18px;width:100%}
 header a{color:#fff;text-decoration:none} .logo{font-size:1.9em;font-weight:bold;letter-spacing:-.5px}
 nav{margin-top:10px;font-family:system-ui,sans-serif;font-size:.9em;display:flex;flex-wrap:wrap;gap:8px 16px}
 nav a{color:#ddd;white-space:nowrap} nav a.ativo,nav a:hover{color:#fff;border-bottom:2px solid #c8102e}
 main.wrap{flex:1;padding-top:32px;padding-bottom:48px} a{color:inherit}
 .tag{display:inline-block;font-family:system-ui,sans-serif;font-size:.72em;font-weight:600;text-transform:uppercase;
      letter-spacing:.06em;color:#c8102e;margin-bottom:6px;text-decoration:none}
 .meta{font-family:system-ui,sans-serif;font-size:.8em;color:#777}
 .destaque{border-bottom:1px solid #ddd;padding-bottom:22px;margin-bottom:22px}
 .destaque h2{font-size:2.1em;margin:4px 0 10px;line-height:1.15}
 .destaque p{font-size:1.15em;color:#444}
 .grade{display:grid;grid-template-columns:repeat(auto-fill,minmax(280px,1fr));gap:22px}
 .card{background:#fff;padding:18px;border-top:3px solid #111}
 .card h3{margin:2px 0 8px;font-size:1.2em;line-height:1.25} .card p{color:#555;margin:0 0 10px}
 h2 a,h3 a{text-decoration:none} h2 a:hover,h3 a:hover{text-decoration:underline}
 article{max-width:700px} article h1{font-size:2.3em;line-height:1.15;margin:6px 0 12px}
 article .resumo{font-size:1.2em;color:#444} article p{font-size:1.12em;line-height:1.7}
 form{background:#fff;padding:22px;max-width:700px;font-family:system-ui,sans-serif}
 label{display:block;font-weight:600;margin-top:12px;font-size:.9em}
 input,select,textarea{width:100%;padding:10px;margin-top:4px;border:1px solid #ccc;border-radius:4px;font:inherit}
 button{margin-top:16px;background:#c8102e;color:#fff;border:0;padding:11px 22px;border-radius:4px;font:inherit;cursor:pointer}
 .erro{background:#fde8eb;color:#8a0c22;padding:10px;border-radius:4px}
 footer{border-top:1px solid #ddd;background:#fff;font-family:system-ui,sans-serif;font-size:.8em;color:#666}
 footer .wrap{padding-top:18px;padding-bottom:18px}
</style></head><body>
<header><div class="wrap">
 <a class="logo" href="/">Portal de Notícias</a>
 <nav>
  <a href="/" class="{{ 'ativo' if not categoria_atual }}">Início</a>
  {% for c in categorias %}<a href="/?categoria={{ c|urlencode }}" class="{{ 'ativo' if c == categoria_atual }}">{{ c }}</a>{% endfor %}
  <a href="/publicar">+ Publicar</a>
 </nav>
</div></header>
<main class="wrap">{% block conteudo %}{% endblock %}</main>
<footer><div class="wrap">Projeto Final Redes II &middot; atendido por <b>{{ servidor }}</b> &middot;
 banco em <b>{{ db_host }}</b> &middot; seu IP visto pelo proxy: <b>{{ ip_cliente }}</b></div></footer>
</body></html>""",

    "index.html": """{% extends "base.html" %}
{% block conteudo %}
{% if noticias %}
 {% set d = noticias[0] %}
 <div class="destaque">
  <a class="tag" href="/?categoria={{ d[4]|urlencode }}">{{ d[4] }}</a>
  <h2><a href="/noticia/{{ d[0] }}">{{ d[1] }}</a></h2>
  <p>{{ d[2] }}</p>
  <div class="meta">Por {{ d[3] }} &middot; {{ d[5].strftime('%d/%m/%Y %H:%M') }} UTC</div>
 </div>
 <div class="grade">
 {% for n in noticias[1:] %}
  <div class="card">
   <a class="tag" href="/?categoria={{ n[4]|urlencode }}">{{ n[4] }}</a>
   <h3><a href="/noticia/{{ n[0] }}">{{ n[1] }}</a></h3>
   <p>{{ n[2] }}</p>
   <div class="meta">{{ n[5].strftime('%d/%m/%Y') }}</div>
  </div>
 {% endfor %}
 </div>
{% else %}
 <p>Nenhuma notícia nesta categoria ainda.</p>
{% endif %}
{% endblock %}""",

    "noticia.html": """{% extends "base.html" %}
{% block titulo %}{{ n[1] }}{% endblock %}
{% block conteudo %}
<article>
 <a class="tag" href="/?categoria={{ n[4]|urlencode }}">{{ n[4] }}</a>
 <h1>{{ n[1] }}</h1>
 <p class="resumo">{{ n[2] }}</p>
 <div class="meta">Por {{ n[3] }} &middot; {{ n[6].strftime('%d/%m/%Y %H:%M') }} UTC</div>
 {% for paragrafo in n[5].split('\\n\\n') %}<p>{{ paragrafo }}</p>{% endfor %}
 <p><a href="/">&larr; Voltar para o início</a></p>
</article>
{% endblock %}""",

    "publicar.html": """{% extends "base.html" %}
{% block titulo %}Publicar notícia{% endblock %}
{% block conteudo %}
<h1>Publicar notícia</h1>
<form method="post">
 {% if erro %}<div class="erro">{{ erro }}</div>{% endif %}
 <label>Título<input name="titulo" maxlength="160" required value="{{ f.get('titulo','') }}"></label>
 <label>Resumo<input name="resumo" maxlength="300" required value="{{ f.get('resumo','') }}"></label>
 <label>Categoria<select name="categoria">
  {% for c in categorias %}<option {{ 'selected' if f.get('categoria') == c }}>{{ c }}</option>{% endfor %}
 </select></label>
 <label>Autor<input name="autor" maxlength="80" required value="{{ f.get('autor','') }}"></label>
 <label>Texto (separe os parágrafos com uma linha em branco)
  <textarea name="conteudo" rows="10" required>{{ f.get('conteudo','') }}</textarea></label>
 <label>Senha de publicação<input name="senha" type="password" required></label>
 <button type="submit">Publicar</button>
</form>
{% endblock %}""",
}
app.jinja_loader = DictLoader(TEMPLATES)

_banco_pronto = False


def conectar():
    return psycopg2.connect(
        host=os.environ["DB_HOST"],
        port=os.environ.get("DB_PORT", "5432"),
        dbname=os.environ["DB_NAME"],
        user=os.environ["DB_USER"],
        password=os.environ["DB_PASSWORD"],
        connect_timeout=5,
    )


def preparar_banco(conn):
    """Cria a tabela e insere as notícias iniciais (uma única vez)."""
    global _banco_pronto
    if _banco_pronto:
        return
    with conn, conn.cursor() as cur:
        cur.execute("SELECT pg_advisory_xact_lock(4242)")  # evita corrida entre workers
        cur.execute(SQL_TABELA)
        cur.execute("SELECT count(*) FROM noticias")
        if cur.fetchone()[0] == 0:
            cur.executemany(
                "INSERT INTO noticias (titulo, resumo, conteudo, categoria, autor) "
                "VALUES (%s, %s, %s, %s, %s)",
                list(reversed(NOTICIAS_INICIAIS)),
            )
    _banco_pronto = True


def consultar(sql, params=(), um=False):
    conn = conectar()
    try:
        preparar_banco(conn)
        with conn, conn.cursor() as cur:
            cur.execute(sql, params)
            if cur.description is None:
                return None
            return cur.fetchone() if um else cur.fetchall()
    finally:
        conn.close()


def ip_cliente():
    return request.headers.get("X-Real-IP", request.remote_addr)


def pagina(nome, **ctx):
    return render_template(
        nome,
        categorias=CATEGORIAS,
        categoria_atual=ctx.pop("categoria_atual", None),
        servidor=socket.gethostname(),
        db_host=os.environ["DB_HOST"],
        ip_cliente=ip_cliente(),
        **ctx,
    )


@app.route("/")
def index():
    categoria = request.args.get("categoria")
    if categoria in CATEGORIAS:
        noticias = consultar(
            "SELECT id, titulo, resumo, autor, categoria, publicado_em FROM noticias "
            "WHERE categoria = %s ORDER BY publicado_em DESC, id DESC LIMIT 30",
            (categoria,),
        )
    else:
        categoria = None
        noticias = consultar(
            "SELECT id, titulo, resumo, autor, categoria, publicado_em FROM noticias "
            "ORDER BY publicado_em DESC, id DESC LIMIT 30"
        )
    return pagina("index.html", noticias=noticias, categoria_atual=categoria)


@app.route("/noticia/<int:noticia_id>")
def noticia(noticia_id):
    n = consultar(
        "SELECT id, titulo, resumo, autor, categoria, conteudo, publicado_em "
        "FROM noticias WHERE id = %s",
        (noticia_id,),
        um=True,
    )
    if n is None:
        abort(404)
    return pagina("noticia.html", n=n, categoria_atual=n[4])


@app.route("/publicar", methods=["GET", "POST"])
def publicar():
    if request.method == "GET":
        return pagina("publicar.html", f={}, erro=None)

    f = {k: request.form.get(k, "").strip() for k in ("titulo", "resumo", "conteudo", "categoria", "autor")}
    senha = request.form.get("senha", "")
    erro = None
    senha_correta = os.environ.get("ADMIN_SENHA", "")
    if not senha_correta or not hmac.compare_digest(senha.encode(), senha_correta.encode()):
        erro = "Senha de publicação incorreta."
    elif f["categoria"] not in CATEGORIAS:
        erro = "Categoria inválida."
    elif not all(f[k] for k in ("titulo", "resumo", "conteudo", "autor")):
        erro = "Preencha todos os campos."
    if erro:
        return pagina("publicar.html", f=f, erro=erro), 400

    novo = consultar(
        "INSERT INTO noticias (titulo, resumo, conteudo, categoria, autor) "
        "VALUES (%s, %s, %s, %s, %s) RETURNING id",
        (f["titulo"][:160], f["resumo"][:300], f["conteudo"].replace("\r\n", "\n"),
         f["categoria"], f["autor"][:80]),
        um=True,
    )
    return redirect(f"/noticia/{novo[0]}")


@app.route("/health")
def health():
    resposta = {
        "aplicacao": "ok",
        "servidor": socket.gethostname(),
        "db_host": os.environ["DB_HOST"],
        "ip_cliente": ip_cliente(),
        "x_forwarded_for": request.headers.get("X-Forwarded-For"),
        "x_forwarded_proto": request.headers.get("X-Forwarded-Proto"),
    }
    try:
        resposta["postgres"] = consultar("SELECT version()", um=True)[0]
        resposta["total_noticias"] = consultar("SELECT count(*) FROM noticias", um=True)[0]
        resposta["banco"] = "ok"
        return jsonify(resposta)
    except Exception as erro:  # noqa: BLE001
        resposta["banco"] = f"erro: {erro}"
        return jsonify(resposta), 503
PYEOF

# ---------- Preenche os marcadores nos scripts ----------
python3 - "$IP_DB" "$IP_APP" "$APP_PORTA" "$DB_SENHA" "$DOMINIO" "$DUCKDNS_SUB" "$DUCKDNS_TOKEN" "$SSH_HARDEN" "$ADMIN_SENHA" <<'PY'
import sys, pathlib
ip_db, ip_app, porta, senha, dominio, sub, token, ssh, admin = sys.argv[1:]
app_py = pathlib.Path("user-data/app.py").read_text()
trocas = {"__SSH_HARDEN__": ssh, "__APP_PY__": app_py, "__IP_DB__": ip_db,
          "__IP_APP__": ip_app, "__APP_PORTA__": porta, "__DB_SENHA__": senha,
          "__DOMINIO__": dominio, "__SUB__": sub, "__TOKEN__": token, "__ADMIN_SENHA__": admin}
for nome in ("vm01-db.sh", "vm02-proxy.sh", "vm03-app.sh"):
    p = pathlib.Path("user-data") / nome
    txt = p.read_text()
    for k, v in trocas.items():
        txt = txt.replace(k, v)
    p.write_text(txt)
PY

# ---------------------- Elastic IP + DNS do proxy --------------------
passo "Reservando Elastic IP (IP público fixo) para a VM 02"
ENI_PROXY=$(aws ec2 create-network-interface --subnet-id "$SUBNET_ID" \
  --private-ip-address "$IP_PROXY" --groups "$SG_PROXY" \
  --query NetworkInterface.NetworkInterfaceId --output text)
EIP_ALLOC=$(aws ec2 allocate-address --domain vpc \
  --tag-specifications "$(tag elastic-ip ${PREFIXO}-eip-proxy)" --query AllocationId --output text)
aws ec2 associate-address --allocation-id "$EIP_ALLOC" --network-interface-id "$ENI_PROXY" > /dev/null
EIP=$(aws ec2 describe-addresses --allocation-ids "$EIP_ALLOC" --query 'Addresses[0].PublicIp' --output text)

passo "Apontando $DOMINIO -> $EIP no DuckDNS"
RESP=$(curl -fsS "https://www.duckdns.org/update?domains=${DUCKDNS_SUB}&token=${DUCKDNS_TOKEN}&ip=${EIP}")
if [[ "$RESP" != "OK" ]]; then
  echo "ERRO: DuckDNS respondeu '$RESP'. Confira o subdomínio e o token."; exit 1
fi

# ---------------------- Instâncias EC2 -------------------------------
passo "Criando VM 01 (banco) - $IP_DB"
VM_DB=$(aws ec2 run-instances --image-id "$AMI" --instance-type "$TIPO" --key-name "$CHAVE" \
  --subnet-id "$SUBNET_ID" --private-ip-address "$IP_DB" --security-group-ids "$SG_DB" \
  --user-data file://user-data/vm01-db.sh \
  --tag-specifications "$(tag instance vm01-db)" --query 'Instances[0].InstanceId' --output text)

passo "Criando VM 03 (aplicação) - $IP_APP"
VM_APP=$(aws ec2 run-instances --image-id "$AMI" --instance-type "$TIPO" --key-name "$CHAVE" \
  --subnet-id "$SUBNET_ID" --private-ip-address "$IP_APP" --security-group-ids "$SG_APP" \
  --user-data file://user-data/vm03-app.sh \
  --tag-specifications "$(tag instance vm03-app)" --query 'Instances[0].InstanceId' --output text)

passo "Criando VM 02 (proxy) - $IP_PROXY / $EIP"
VM_PROXY=$(aws ec2 run-instances --image-id "$AMI" --instance-type "$TIPO" --key-name "$CHAVE" \
  --network-interfaces "NetworkInterfaceId=${ENI_PROXY},DeviceIndex=0" \
  --user-data file://user-data/vm02-proxy.sh \
  --tag-specifications "$(tag instance vm02-proxy)" --query 'Instances[0].InstanceId' --output text)

passo "Aguardando as 3 VMs ficarem 'running'..."
aws ec2 wait instance-running --instance-ids "$VM_DB" "$VM_APP" "$VM_PROXY"

pub() { aws ec2 describe-instances --instance-ids "$1" \
  --query 'Reservations[0].Instances[0].PublicIpAddress' --output text; }
PUB_DB=$(pub "$VM_DB"); PUB_APP=$(pub "$VM_APP")

cat > infos-projeto.txt <<EOF
==================== PROJETO REDES II - DADOS ====================
Região ............ $REGIAO   (zona $AZ)
VPC ............... $VPC_ID  ($VPC_CIDR)
Sub-rede .......... $SUBNET_ID  ($SUBNET_CIDR)
Internet Gateway .. $IGW_ID
Tabela de rotas ... $RT_ID  (0.0.0.0/0 -> $IGW_ID)
AMI ............... $AMI  (Ubuntu Server 26.04)

VM 01 banco ...... $VM_DB   privado $IP_DB     público $PUB_DB   SG $SG_DB
VM 02 proxy ...... $VM_PROXY   privado $IP_PROXY     público $EIP (Elastic IP)   SG $SG_PROXY
VM 03 aplicação .. $VM_APP   privado $IP_APP     público $PUB_APP   SG $SG_APP

Security Groups:
  proxy-sg : 22/tcp de 0.0.0.0/0 | 8443/tcp de 0.0.0.0/0
  app-sg   : 22/tcp de 0.0.0.0/0 | ${APP_PORTA}/tcp somente de proxy-sg
  db-sg    : 22/tcp de 0.0.0.0/0 | 5432/tcp somente de app-sg
  Saída    : liberada (padrão AWS) - necessária para apt e Let's Encrypt

Banco: PostgreSQL | banco appdb | usuário appuser | senha $DB_SENHA

ACESSO EXTERNO:  https://${DOMINIO}:8443
Publicar notícia: https://${DOMINIO}:8443/publicar   (senha: $ADMIN_SENHA)
Health check:    https://${DOMINIO}:8443/health

SSH (chave: ${CHAVE}.pem, usuário ubuntu):
  ssh -i ${CHAVE}.pem ubuntu@$PUB_DB      # VM 01 banco
  ssh -i ${CHAVE}.pem ubuntu@$EIP      # VM 02 proxy
  ssh -i ${CHAVE}.pem ubuntu@$PUB_APP      # VM 03 aplicação
===================================================================
EOF
cat infos-projeto.txt
echo
echo "PRONTO! Aguarde ~5 minutos para as VMs terminarem de instalar (o certificado leva ~1-2 min)."
echo "Baixe pelo menu Actions > Download file:"
echo "   /home/cloudshell-user/${CHAVE}.pem"
echo "   /home/cloudshell-user/infos-projeto.txt"
