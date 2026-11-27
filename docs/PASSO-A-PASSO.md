# Projeto Final Redes II — Passo a passo (jeito mais fácil)

Tempo total: ~20 minutos. Você só edita 2 linhas e roda 1 comando.

**Aplicação escolhida:** *Portal de Notícias* — site em Python (Flask) com página inicial (manchete + cards), filtro por categoria (Tecnologia, Redes, Cloud, Segurança, Educação), página de leitura de cada notícia e formulário para publicar notícias protegido por senha. As notícias ficam gravadas no PostgreSQL da VM 01. O site já sobe com 4 notícias de exemplo, e o rodapé mostra qual servidor atendeu, o IP do banco e o seu IP visto pelo proxy (ótimo para a demonstração).

| VM | Função | IP privado | Porta |
|---|---|---|---|
| vm01-db | PostgreSQL | 10.0.1.10 | 5432 (só da VM 03) |
| vm02-proxy | Nginx + TLS | 10.0.1.20 + Elastic IP | 8443 (internet) |
| vm03-app | Flask + Gunicorn (systemd) | 10.0.1.30 | 8000 (só da VM 02) |

---

## 1. Criar o domínio no DuckDNS (2 min)

1. Entre em **https://www.duckdns.org** com sua conta Google/GitHub.
2. Crie um subdomínio, ex.: `emanuel-redes` → vira `emanuel-redes.duckdns.org`.
3. Copie o **token** que aparece no topo da página.

## 2. Editar o script (1 min)

Abra `criar_infra.sh` e troque só estas linhas:

```bash
DUCKDNS_SUB="emanuel-redes"
DUCKDNS_TOKEN="seu-token-copiado"
```

## 3. Rodar no AWS CloudShell (5 min)

1. No Console AWS, escolha a região (ex.: **us-east-1**) e clique no ícone **CloudShell** (`>_`, na barra de cima).
2. **Actions → Upload file** → envie o `criar_infra.sh`.
3. Rode:

```bash
bash criar_infra.sh
```

4. No final aparecem todos os IDs, IPs, a senha do banco e a URL. Baixe pelo menu **Actions → Download file**:
   - `/home/cloudshell-user/projeto-redes-chave.pem`
   - `/home/cloudshell-user/infos-projeto.txt`  ← guarde, é metade do seu documento

> Rode **uma vez só**. Se der erro no meio, apague o que foi criado (passo 7) antes de rodar de novo.

## 4. Esperar ~5 minutos e abrir

```
https://SEU-SUBDOMINIO.duckdns.org:8443
https://SEU-SUBDOMINIO.duckdns.org:8443/health
https://SEU-SUBDOMINIO.duckdns.org:8443/publicar   ← senha no infos-projeto.txt
```

## 5. Acessar por SSH

No Windows Terminal / PowerShell, na pasta onde baixou a chave:

```powershell
icacls projeto-redes-chave.pem /inheritance:r /grant:r "$($env:USERNAME):R"
ssh -i projeto-redes-chave.pem ubuntu@IP_PUBLICO
```

(Os 3 comandos com os IPs certos estão no `infos-projeto.txt`. Para VS Code Remote SSH, use o mesmo usuário `ubuntu` e a mesma chave.)

**Se algo não abrir**, veja o log de instalação da VM:

```bash
sudo tail -50 /var/log/cloud-init-output.log
```

A última linha deve ser `VM01 PRONTA` / `VM02 PRONTA` / `VM03 PRONTA`.

---

## 6. Evidências (tire um print de cada uma)

**VM 01 — banco**
```bash
hostname; ip -4 addr show | grep 10.0.1
sudo systemctl status postgresql --no-pager
sudo ss -tlnp | grep 5432                        # escutando em 10.0.1.10:5432
sudo -u postgres psql -c "\l" | grep appdb
sudo -u postgres psql -d appdb -c "SELECT id, titulo, categoria, publicado_em FROM noticias;"   # notícias gravadas pelo site
```

**VM 03 — aplicação**
```bash
sudo systemctl status app --no-pager             # serviço systemd rodando
sudo ss -tlnp | grep 8000
psql -h 10.0.1.10 -U appuser -d appdb -c "SELECT version();"   # conexão pelo IP privado (senha no infos-projeto.txt)
curl -s localhost:8000/health
```

**VM 02 — proxy**
```bash
sudo nginx -t
sudo ss -tlnp | grep 8443                        # só 8443, nada na 80
curl -s http://10.0.1.30:8000/health             # proxy alcança a app pelo IP privado
sudo certbot certificates                        # certificado válido para o domínio
sudo tail -5 /var/log/nginx/app_access.log       # requisições passando pelo proxy
```

**Do seu computador**
```bash
curl -v https://SEU-SUBDOMINIO.duckdns.org:8443/health   # mostra TLS + resposta
```
+ print do navegador com o cadeado e a página funcionando.
+ **Demonstração ao vivo:** publique uma notícia em `/publicar` e mostre ela aparecendo no site e no `SELECT` da VM 01 — prova o caminho completo usuário → Nginx → app → banco.

**Prova de segurança (bônus na apresentação)** — da VM 02, tentar o banco direto **deve falhar**:
```bash
timeout 5 bash -c "</dev/tcp/10.0.1.10/5432" && echo aberto || echo BLOQUEADO
```

**No console AWS:** prints de VPC, Subnet, Route table, Security Groups (aba Inbound rules) e lista das 3 instâncias.

---

## O que explicar na apresentação

- **Uma sub-rede pública** com Internet Gateway: as 3 VMs precisam baixar pacotes (`apt`) e isso evita NAT Gateway (pago). A proteção fica nos **Security Groups**.
- **Security Groups encadeados:** a porta 8000 da app só aceita o SG do proxy (proxy-sg); a 5432 do banco só aceita o SG da app (app-sg). Ninguém da internet chega no banco ou na app direto.
- **Defesa em profundidade no banco:** além do SG, o `pg_hba.conf` só aceita o IP `10.0.1.30`, usuário `appuser`, com senha `scram-sha-256`.
- **Elastic IP no proxy:** o IP público não muda se a VM reiniciar, então o DNS continua válido.
- **Certificado sem porta 80:** Let's Encrypt com validação **DNS-01** — o Certbot grava um registro TXT no DuckDNS para provar que o domínio é seu. Renovação automática pelo `certbot.timer`.
- **Porta externa ≠ interna:** usuário acessa `:8443`, Nginx encaminha para `10.0.1.30:8000`.
- **App independente do terminal:** roda como serviço **systemd** (`Restart=always`, sobe no boot).
- **SSH:** aberto para qualquer IP (exigência do projeto), mas só com **chave**, sem senha e sem login root (`/etc/ssh/sshd_config.d/99-projeto.conf`).
- **Sem containers:** tudo instalado com `apt` direto no Ubuntu 26.04.

## Registro de IA (item 15)

Ferramenta: Claude (Anthropic). Usado para: gerar o script de provisionamento AWS CLI, os scripts de instalação (user-data) das 3 VMs, a configuração do Nginx/TLS, o código do Portal de Notícias e este roteiro de testes. Também executou o deploy pelo AWS CloudShell e coletou as evidências por SSH.

---

## 7. Depois da apresentação — apagar tudo (evita cobrança)

1. EC2 → Instances → selecione as 3 → **Terminate**.
2. EC2 → Elastic IPs → **Release** o IP `projeto-redes-eip-proxy`.
3. VPC → Your VPCs → `projeto-redes-vpc` → **Delete VPC** (apaga sub-rede, rotas, SGs e gateway juntos).
4. EC2 → Key pairs → apague `projeto-redes-chave`.
