# Portal de Notícias na AWS — 3 camadas com proxy reverso e TLS

Projeto final da disciplina **Redes** (Engenharia de Software — UniCatólica).
Um portal de notícias publicado na AWS em **três máquinas EC2 com Ubuntu Server 26.04**: banco de dados, proxy reverso e aplicação ficam em VMs separadas, na mesma VPC, conversando só por IP privado. O acesso externo é feito só por **HTTPS na porta 8443**, com domínio próprio e certificado Let's Encrypt.

Toda a infraestrutura sobe com **um único script** (`criar_infra.sh`) rodado no AWS CloudShell, sem containers.

![Portal de Notícias no ar](docs/portal-no-ar.jpg)

## Arquitetura

```mermaid
flowchart TB
    U([Usuário na internet]) -. "1. resolve o domínio" .-> DNS[("DuckDNS<br/>registro A → Elastic IP")]
    U -- "2. HTTPS :8443" --> IGW[Internet Gateway]
    subgraph VPC["VPC 10.0.0.0/16 · sub-rede 10.0.1.0/24"]
        IGW --> P["VM 02 · Proxy reverso<br/>Nginx + TLS · 10.0.1.20<br/>Elastic IP"]
        P -- "HTTP :8000" --> A["VM 03 · Aplicação<br/>Flask + Gunicorn · 10.0.1.30"]
        A -- "TCP :5432" --> D["VM 01 · Banco<br/>PostgreSQL · 10.0.1.10"]
    end
```

| VM | Função | IP privado | Entrada permitida |
|---|---|---|---|
| vm02-proxy | Nginx, termina o TLS e repassa | 10.0.1.20 + Elastic IP | 8443 e 22 de qualquer lugar |
| vm03-app | Portal em Python (Flask + Gunicorn) | 10.0.1.30 | 8000 **só do `proxy-sg`**, 22 |
| vm01-db | PostgreSQL | 10.0.1.10 | 5432 **só do `app-sg`**, 22 |

## Decisões técnicas

- **Security Groups encadeados.** A origem de cada regra interna é o Security Group da camada anterior, não um IP. Da internet só se chega ao proxy. O proxy não consegue abrir conexão com o banco (testado).
- **Defesa em profundidade no banco.** Além do Security Group, o `pg_hba.conf` só aceita `appuser` vindo de `10.0.1.30/32`, com `scram-sha-256`.
- **Certificado sem abrir a porta 80.** Let's Encrypt com validação **DNS-01**: hooks do Certbot gravam o registro TXT pela API do DuckDNS. A renovação é automática pelo `certbot.timer`.
- **Elastic IP no proxy.** O IP público não muda quando a VM reinicia, então o registro DNS continua válido. O Elastic IP é associado a uma ENI criada antes da instância, e assim a VM já sobe com ele.
- **Uma sub-rede pública.** Todas as VMs precisam do `apt`, e esse desenho dispensa o NAT Gateway (pago). O isolamento fica por conta dos Security Groups.
- **SSH endurecido.** Só chave (ed25519), sem senha e sem login de root (`/etc/ssh/sshd_config.d/99-projeto.conf`).
- **Aplicação como serviço.** O Gunicorn roda via `systemd` com `Restart=always` e um usuário de sistema próprio, e os segredos ficam em `.env` com permissão 600.

## Aplicação

Portal de notícias em Flask: manchete e cartões, filtro por categoria, página de leitura, publicação protegida por senha e `/health` em JSON, que checa a aplicação e o banco. O rodapé mostra qual VM atendeu, o IP do banco e o IP do cliente visto pelo proxy (`X-Real-IP`), o que ajuda a demonstrar o caminho da requisição. Os templates usam escape automático do Jinja contra injeção de HTML.

```json
GET /health
{"aplicacao":"ok","banco":"ok","servidor":"vm03-app","db_host":"10.0.1.10",
 "postgres":"PostgreSQL 18.6 ...","x_forwarded_proto":"https","total_noticias":4}
```

## Como reproduzir

1. Crie um subdomínio grátis em [duckdns.org](https://www.duckdns.org) e copie o token.
2. Em `criar_infra.sh`, preencha `DUCKDNS_SUB` e `DUCKDNS_TOKEN`.
3. No **AWS CloudShell**: `bash criar_infra.sh`
4. Espere uns 5 minutos e acesse `https://SEU-SUBDOMINIO.duckdns.org:8443`.

O script gera `infos-projeto.txt`, com IDs, IPs e senhas, e a chave `projeto-redes-chave.pem`. **Nenhum dos dois deve ir para o Git** (já estão no `.gitignore`). O guia completo, com comandos de evidência e como apagar tudo depois, está em [`docs/PASSO-A-PASSO.md`](docs/PASSO-A-PASSO.md).

## Estrutura

```
criar_infra.sh          # provisiona VPC, sub-rede, rotas, SGs, chave, Elastic IP e as 3 VMs (user-data)
apagar_infra.sh         # remove tudo que o criar_infra.sh criou (cobrança zero)
app/app.py              # código do portal (o mesmo embutido no user-data da VM 03)
docs/PASSO-A-PASSO.md   # roteiro de deploy, evidências e limpeza
```

## Tecnologias

AWS (EC2, VPC, Security Groups, Elastic IP, CloudShell) · Ubuntu Server 26.04 · Nginx · Let's Encrypt / Certbot (DNS-01) · DuckDNS · PostgreSQL · Python · Flask · Gunicorn · systemd · Bash / AWS CLI

## Uso de IA

O projeto foi desenvolvido com apoio do Claude (Anthropic) no planejamento, na geração dos scripts e da aplicação e na execução do deploy. O registro completo está no documento técnico entregue à disciplina.

---

**Emanuel Borges Moraes** · [GitHub](https://github.com/EmanuelBmoraes7) · [Portfólio](https://portfolioemanuelbmoraesdev.netlify.app)
