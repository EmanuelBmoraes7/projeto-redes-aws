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
