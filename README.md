# PlantSuite Kubernetes

[Português (pt)](README.md) | [English (en)](README.en.md)

## Canais de versão

| Canal | Ref Git | Quem usa |
|-------|---------|----------|
| **Atual (v2)** | branch `main`, tag `v2` | Novas instalações e o template vigente |
| **Legado (v1)** | branch `v1.x`, tag `v1` | Instalações já existentes; o suporte continua neste canal |

Clientes que já usam o repositório público devem permanecer em v1 até planejarem a migração:

```bash
git clone https://github.com/plantsuite/kubernetes.git
cd kubernetes
git checkout v1.x
# equivalente: git checkout v1
```

Novas instalações usam o canal v2 (`main`):

```bash
git clone https://github.com/plantsuite/kubernetes.git
cd kubernetes
./tools/install.sh
```

> **Fonte:** o template é mantido no monorepo PlantSuite em `deploy/onprem/` e publicado na raiz de `github.com/plantsuite/kubernetes`. No monorepo, execute `bash tools/install.sh` a partir de `deploy/onprem/`. Neste repositório público, execute `./tools/install.sh` na raiz.

## Visão geral

Manifestos [Kustomize](https://kustomize.io/) para instalar, atualizar e remover o stack [PlantSuite](https://www.plantsuite.com) em Kubernetes, com overlays para diferentes cenários (base, demo, produção). Inclui scripts automatizados, configuração de dependências, certificados e instruções para acesso seguro aos serviços.

> **Importante**: Estes manifestos servem como **template de referência**. Você provavelmente precisará ajustá-los conforme as necessidades específicas do seu ambiente, como: tamanho de PVCs, limites de recursos, configurações de rede, estratégias de backup, políticas de segurança e integrações com sistemas existentes.

> 📚 Para guias detalhados sobre personalização, observabilidade e outros tópicos, consulte a [pasta docs](docs/).

## Camadas
- **base** (k8s/base): HA com recursos enxutos; bom para testes próximos a produção com menos hardware.
- **demo** (k8s/overlays/demo): perfil agressivo para demonstrações/labs; 1 réplica e remoção ampla de requests/limits de CPU/memória.
- **production** (k8s/overlays/production): ponto de partida para produção; ajuste conforme tráfego/SLAs.

## Sizing sugerido para o cluster

| Overlay     | Nós | vCPU | RAM  | Disco  |   | **Total vCPU** | **Total RAM** | **Total Disco** |
|-------------|-----|------|------|--------|---|----------------|---------------|-----------------|
| demo        | 1   | 4    | 16Gi | 150Gi  |   | **4**          | **16Gi**      | **150Gi**       |
| base        | 3   | 4    | 16Gi | 200Gi  |   | **12**         | **48Gi**      | **600Gi**       |
| production  | 3   | 8    | 32Gi | 500Gi  |   | **24**         | **96Gi**      | **1500Gi**      |

Valores em vCPU/RAM/Disco são por nó; colunas em negrito indicam o somatório por cluster. Recomendações mínimas; ajuste CPU/Mem/PVCs conforme tráfego, dados e SLOs observados.

## Instalação e Desinstalação

### Componentes Instalados

O stack PlantSuite é composto pelos seguintes componentes, organizados por categoria:

| Categoria | Componente | Descrição |
|-----------|------------|-----------|
| **Bancos de Dados** | MongoDB | Banco de dados NoSQL para dados não-estruturados e timeseries |
| | PostgreSQL | Banco de dados relacional para dados transacionais |
| | Redis | Armazenamento em memória para cache e filas |
| **Mensageria** | RabbitMQ | Message broker para comunicação assíncrona entre serviços |
| | VerneMQ | Broker MQTT para comunicação com dispositivos IoT |
| **Infraestrutura** | Istio | Service mesh para gerenciamento de tráfego, segurança e observabilidade |
| | Cert-Manager | Gerenciamento automático de certificados SSL/TLS |
| | Metrics Server | Coleta de métricas de recursos do cluster Kubernetes |
| **Autenticação** | Keycloak | Gerenciamento de identidade e controle de acesso (IAM) |
| **Observabilidade** | Aspire Dashboard | Dashboard de observabilidade distribuída para .NET |
| **Aplicações** | PlantSuite Portal | Interface web principal do PlantSuite |
| | PlantSuite WD | Aplicação de pesagem (API + UI) |
| | PlantSuite MES | Interface MES |
| | PlantSuite Production | API de produção |
| | PlantSuite APIs | Microserviços (Devices, Entities, Queries, Tenants, Dashboards, Notifications, Alarms, SPC, Timeseries, Workflows, Control Stations) |
| | PlantSuite Gateway | Gateway IoT para aquisição de dados OPC-UA/MQTT. Pode ser instalado de forma standalone sem bancos de dados (usa SQLite + autenticação local). |

### Pré-requisitos

Antes de instalar, é necessário **obter o arquivo de licença `license.crt`** e **as credenciais de acesso ao registry `plantsuite.azurecr.io`**.

Solicite ambos ao suporte PlantSuite em [https://support.plantsuite.com](https://support.plantsuite.com). 

O arquivo de licença deve ser colocado em `k8s/base/plantsuite/license.crt` e as credenciais (usuário e senha) devem ser inseridas no arquivo `k8s/base/plantsuite/dockerconfig.json` e `k8s/base/vernemq/dockerconfig.json`.

Como alternativa, execute `docker login plantsuite.azurecr.io` antes de iniciar o instalador. O pré-check sincroniza o Docker config autenticado de `~/.docker/config.json` para os dois arquivos locais quando eles estiverem vazios. Use `PLANTSUITE_ACR_DOCKERCONFIG=/caminho/config.json` para indicar outro arquivo.

Além dos arquivos acima, verifique também as ferramentas abaixo instaladas e disponíveis no `PATH`:

- `kubectl`: necessário para interagir com o cluster Kubernetes e configurar o contexto desejado. Instruções oficiais de instalação: https://kubernetes.io/docs/tasks/tools/
- `helm`: necessário para o uso de `--enable-helm` com `kubectl kustomize` — confirme que está usando uma versão compatível, atualmente é a versão 3. Instruções oficiais de instalação: https://helm.sh/docs/intro/install/
- `openssl` e `jq`: usados pelo pré-check para validar o certificado de licença e as credenciais ACR antes de aplicar qualquer recurso.

Em uma nova instalação, o instalador bloqueia a execução antes do primeiro apply quando a licença está ausente, inválida ou expirada, ou quando qualquer Docker config não possui uma autenticação válida para `plantsuite.azurecr.io`.

### Ferramentas

- **Instalar**: `./tools/install.sh`
	- Aplica o stack na ordem correta, espera prontidão dos serviços e preenche secrets/configs necessários.
	- Como usar: rode a partir da raiz, escolha o overlay (base/demo/production) e confirme com `sim`.
- **Desinstalar / remover**: via `./tools/install.sh` (modo atualização)
	- Com o stack já instalado, o instalador abre a TUI de atualização; selecione componentes para remover (`r`) ou remover tudo (`d`) e confirme.

Notas:
- Precisa de `kubectl` configurado para o contexto desejado.
- Se o stack já estiver instalado, o install entra em modo atualização para reaplicar componentes específicos.
- Em modo atualização, selecionar pelo menos um serviço PlantSuite para aplicar (por exemplo `dashboards`, `timeseries-buffer` ou `timeseries-mqtt`) faz o instalador incluir `plantsuite-base`, o que atualiza o Secret `plantsuite-env` antes de reaplicar/reiniciar os serviços selecionados.
- **Ambiente recomendado**: Linux e macOS são os ambientes recomendados para executar o instalador. No Windows, use WSL2 (Windows Subsystem for Linux) para melhor performance da interface TUI. Git Bash (MSYS2) é suportado, mas a renderização da TUI pode ser mais lenta devido às limitações de emulação de terminal.

### Atualização de instalações com o Workflows antigo (Elsa)

O serviço `workflows` foi substituído por um motor novo, aberto no portal em **Fluxos**. Os fluxos antigos não são migrados. Antes de atualizar:

1. Se o `git pull` recusar por causa de `k8s/base/plantsuite/workflows/appsettings.json` (alterado pelo instalador antigo), descarte a alteração local: `git checkout -- k8s/base/plantsuite/workflows/appsettings.json`.
2. No modo atualização, aplique `redis` junto com `workflows`: o motor novo precisa da nova política de memória do Redis.
3. Confira se o pod tem só o container `workflows`: `kubectl -n plantsuite get deploy workflows -o jsonpath='{.spec.template.spec.containers[*].name}'`. Se aparecer também o Studio, remova o Deployment (`kubectl -n plantsuite delete deploy workflows`) e aplique `workflows` de novo.
4. Em tenants que já existiam, só o proprietário abre Fluxos até que os papéis "Visualização de Fluxos" e "Edição de Fluxos" sejam criados no Keycloak. Peça ao suporte da PlantSuite.

O instalador não remove o que o Elsa deixou: o VirtualService `workflows-ui`, o banco Mongo `ps-workflows` e as filas RabbitMQ `plantsuite-workflows_*`. As filas continuam acumulando mensagens até serem removidas. Não remova as filas `plantsuite-workflow-engine_*`: elas são do motor novo.

## Acesso aos Serviços

Após a instalação, os serviços são expostos via Istio Gateway com os seguintes domínios:
### URLs HTTP/HTTPS
- **Gateway API**: `gateway.plantsuite.local`
- **Gateway UI**: `gateway-ui.plantsuite.local`
- **WD API**: `wd.plantsuite.local`
- **WD UI**: `wd-ui.plantsuite.local`
- **MES**: `mes.plantsuite.local`
- **Production API**: `production.plantsuite.local`
- **Portal**: `portal.plantsuite.local`
- **Keycloak**: `account.plantsuite.local`
- **Aspire Dashboard**: `aspire-dashboard.plantsuite.local`
- **API Devices**: `devices.plantsuite.local`
- **API Entities**: `entities.plantsuite.local`
- **API Queries**: `queries.plantsuite.local`
- **API Tenants**: `tenants.plantsuite.local`
- **API Dashboards**: `dashboards.plantsuite.local`
- **API Notifications**: `notifications.plantsuite.local`
- **API Alarms**: `alarms.plantsuite.local`
- **API SPC**: `spc.plantsuite.local`
- **API Golden Batch**: `gb.plantsuite.local`
- **API Timeseries**: `timeseries.plantsuite.local`
- **API Workflows (Fluxos)**: `workflows.plantsuite.local`
- **API Control Stations**: `controlstations.plantsuite.local`

### Serviços MQTT
- **VerneMQ (MQTT)**: `mqtt.plantsuite.local` (portas 1883/8883)
- **VerneMQ WebSocket**: `mqtt.plantsuite.local/mqtt`

### Obter o IP do Istio Ingress Gateway

```bash
kubectl get svc -n istio-ingress gateway -o jsonpath='{.status.loadBalancer.ingress[0].ip}'
```

Se estiver usando um cluster local (kind, minikube, etc.) sem LoadBalancer, use NodePort:

```bash
kubectl get svc -n istio-ingress gateway
```

### Configurar DNS Local

Adicione as entradas no arquivo `/etc/hosts` (Linux/macOS) ou `C:\Windows\System32\drivers\etc\hosts` (Windows), substituindo `<INGRESS_IP>` pelo IP obtido acima:

```
<INGRESS_IP> gateway.plantsuite.local
<INGRESS_IP> gateway-ui.plantsuite.local
<INGRESS_IP> account.plantsuite.local
<INGRESS_IP> alarms.plantsuite.local
<INGRESS_IP> aspire-dashboard.plantsuite.local
<INGRESS_IP> controlstations.plantsuite.local
<INGRESS_IP> dashboards.plantsuite.local
<INGRESS_IP> devices.plantsuite.local
<INGRESS_IP> entities.plantsuite.local
<INGRESS_IP> gb.plantsuite.local
<INGRESS_IP> mes.plantsuite.local
<INGRESS_IP> mqtt.plantsuite.local
<INGRESS_IP> notifications.plantsuite.local
<INGRESS_IP> portal.plantsuite.local
<INGRESS_IP> production.plantsuite.local
<INGRESS_IP> queries.plantsuite.local
<INGRESS_IP> spc.plantsuite.local
<INGRESS_IP> tenants.plantsuite.local
<INGRESS_IP> timeseries.plantsuite.local
<INGRESS_IP> wd.plantsuite.local
<INGRESS_IP> wd-ui.plantsuite.local
<INGRESS_IP> workflows.plantsuite.local
```

### Confiar no Certificado SSL

Os certificados são gerados automaticamente pelo [cert-manager](https://cert-manager.io) usando um ClusterIssuer self-signed. Para acessar os serviços via HTTPS sem erros de segurança, é necessário extrair o certificado CA e adicioná-lo como confiável:

**Extrair o certificado CA:**
```bash
kubectl get secret plantsuite-wildcard-cert -n istio-ingress -o jsonpath='{.data.ca\.crt}' | base64 -d > plantsuite-ca.crt
```

**Importar no navegador/sistema:**

- **Linux (Chrome, Chromium, Edge)**: Estes navegadores usam a lista de confiança do sistema operacional.
  <ol type="1">
  <li>Copie o certificado e atualize a lista de confiança:
     ```bash
     sudo cp plantsuite-ca.crt /usr/local/share/ca-certificates/plantsuite-ca.crt
     sudo update-ca-certificates
     ```
     Confirmar com `1 added, 0 removed; done.`.</li>
  <li>Feche e reabra o navegador.</li>
  </ol>

- **macOS**:
  <ol type="1">
  <li>Abra `plantsuite-ca.crt`.</li>
  <li>Adicione ao Keychain Access, marcando como "Sempre confiar".</li>
  </ol>

- **Windows (Chrome, Edge)**:
  <ol type="1">
  <li>Dê um duplo clique no arquivo `plantsuite-ca.crt`.</li>
  <li>Clique em "Instalar Certificado...".</li>
  <li>Escolha "Máquina Local" (requer administrador) → Avançar.</li>
  <li>Escolha "Colocar todos os certificados no repositório a seguir".</li>
  <li>Clique em "Procurar" e selecione "Autoridades Raiz Confiáveis" (Trusted Root Certification Authorities).</li>
  <li>Avançar → Concluir. Confirme o aviso de segurança com "Sim".</li>
  <li>Feche e reabra o navegador.</li>
  </ol>

- **Firefox (qualquer SO)**: O Firefox mantém lista própria de certificados, separada do sistema.
  <ol type="1">
  <li>Abra o Firefox e digite `about:preferences` na barra de endereços.</li>
  <li>Vá em "Privacy & Security" → "Certificates" → "View Certificates".</li>
  <li>Na aba "Authorities", clique em "Import".</li>
  <li>Selecione o arquivo `plantsuite-ca.crt`.</li>
  <li>Marque "Trust this CA to identify websites" e clique em OK.</li>
  </ol>

> **Ambiente de produção**: em produção configurar um certificado válido na rede (ex.: Let's Encrypt ou CA corporativa) para que os navegadores confiem no certificado sem necessidade de importação manual em cada máquina. Esta etapa de importação manual é necessária apenas para ambientes de demonstração/homologação.

Após configurar, acesse os serviços diretamente pelo navegador ou ferramentas de API:
- Portal: `https://portal.plantsuite.local`
- Keycloak Admin: `https://account.plantsuite.local`
- Aspire Dashboard: `https://aspire-dashboard.plantsuite.local`
