# BOLOLó · Deployment View

| | |
|---|---|
| View type | Allocation view, **deployment structure** (Bass, Clements, Kazman) |
| Notation | Software elements outside the infrastructure with `«deployed_in»` arrows to their execution environment; UML-style nodes and communication paths labelled with the channel only (`«internet»`, `«edge network»`, `«services network»`, `«<store>-data network»`, `«messaging network»`, `«local socket»`), as in Bass et al. |
| Network segmentation | Scenario 3 (Network Segmentation): the shared `internal` network is replaced by `services`, one data network per store and `messaging` (section 3.1) |
| Editable diagram | [`deployment-view.drawio`](deployment-view.drawio) (draw.io / diagrams.net or the VS Code "Draw.io Integration" extension); PNG export: [`deployment-view.png`](deployment-view.png). **Pending update:** both still show Docker DNS as the Service Discovery component and do not show `registry` |
| Prototype 4 elements from the C&C view | `bololo_ratings_read` with a read-only replica of `bololo_ratings_db` (Replication pattern). Its two containers, `ratings-read` and `ratings-postgres-replica`, are **planned: not yet in `docker-compose.yml`**. Until then `frontend` reads the leaderboard from the `ratings-service` replicas. Their image, port and settings follow `ratings-service` and `ratings-postgres` and must be checked when that branch is merged |
| Description for the deliverable (Spanish) | [`deployment-view-descripcion.md`](deployment-view-descripcion.md): elements, relations and architectural patterns |
| Source of truth | `docker-compose.yml`, `reverse-proxy/`, `api-gateway/traefik.yml`, `rabbitmq/topology.json`, `rabbitmq/cluster.conf`, `rabbitmq/haproxy.cfg`, every component's `Dockerfile`, `pom.xml`, `go.mod`, `mix.lock`, `requirements.txt`, on `main` @ `ba16418` (Cluster Pattern, [`p4/cluster_tested.md`](p4/cluster_tested.md); Load Balancer and horizontal scaling, [`p4/load-balancer.md`](p4/load-balancer.md); Service Discovery, [`p4/service-discovery.md`](p4/service-discovery.md)), plus the Prototype 4 C&C view (connectors C1 to C22) |
| Related views | C&C view and layered view (software element names `bololo_*`) |

## Contents

1. [What a deployment view shows](#1-what-a-deployment-view-shows)
2. [Primary presentation](#2-primary-presentation)
3. [Element catalog](#3-element-catalog)
4. [Allocation relation and communication paths](#4-allocation-relation-and-communication-paths)
5. [Port mapping](#5-port-mapping)
6. [Startup order and health](#6-startup-order-and-health)
7. [Variability](#7-variability)
8. [Rationale](#8-rationale)
9. [Findings](#9-findings)
10. [Revision history](#10-revision-history)
11. [Sources](#11-sources)

---

## 1. What a deployment view shows

In Bass, Clements and Kazman, the deployment structure belongs to the **allocation structures**: it maps software elements onto the environment in which they execute.

| | Deployment view (this document) | C&C view |
|---|---|---|
| Question it answers | *Where* does each software element run, and which nodes are connected to which? | *How* do the components interact at runtime? |
| Elements | Software elements (taken from the C&C view) and **environmental elements**: devices, execution environments, containers, networks, storage | Components and connectors |
| Relations | **allocated-to** (`«deployed_in»`) and **communication paths** between nodes, plus port mappings and storage mounts | Attachment of components to connectors (HTTP, WebSocket, AMQP, SQL…) |
| Properties | Images, runtime versions, ports, networks, users, volumes, secrets, hardening, healthchecks | Protocols, endpoints, messages, payloads |

Consequences for this view:

- **`«deployed_in»`** goes from each software element to the execution environment that runs it, inside its container. Every software element has exactly one target, except `bololo_mq`, which is allocated to a `«cluster»` of three nodes (one replica in each node's execution environment), `bololo_lobby` and `bololo_ratings`, which run in each of the N replicas of `lobby-manager` and `ratings-service`, and `bololo_ratings_db`, which will be allocated to a primary and a planned read-only replica (section 4).
- **Communication paths, not connectors.** A line between two nodes means they exchange data at runtime. As in the Bass figure (`«internet»`, `«intranet»`), the line is labelled only with the channel it travels over: `«internet»`, `«edge network»`, `«services network»`, a data network (`«auth-data network»`, `«lobby-data network»`, `«ratings-data network»`, `«game-data network»`), `«messaging network»`, `«local socket»` or `«embedded DNS»`. It has no arrowhead, protocol or message: the direction, the protocol and the content of each interaction are the connectors of the C&C view.
- **The browser is an external element, not an execution environment.** It belongs to the player, not to BOLOLó, and lets the player interact with the system. As in the C&C view of Prototype 4, `bololo_web_ssr` is the only presentation component: it renders the pages and serves the p5.js files from the `frontend` container (`bololo_lobby_fe` and `bololo_game_fe` were retired from the C&C view).
- **Docker DNS is a software element provided by the platform.** It is the embedded DNS server of Docker Engine (`127.0.0.11` inside every container). It is allocated to Docker Engine, and the two balancers have an `«embedded DNS»` path to it: `rabbitmq-lb` to find the broker nodes and `lobby-lb` only as backup. The Service Discovery component is `bololo_registry` (Consul), which knows the health of each instance ([`p4/service-discovery.md`](p4/service-discovery.md)).

## 2. Primary presentation

The draw.io file is the main deliverable. The Mermaid diagram below renders on GitHub and already includes `registry`, which is still missing in the draw.io file.

```mermaid
flowchart TB
  subgraph SW["SOFTWARE ELEMENTS · outside the infrastructure"]
    direction LR
    BRW["«external component»<br/>Web browser"]
    RPSPEC["«deployment spec»<br/>TLS certificate"]
    RPS["bololo_reverse_proxy"]
    GAT["bololo_gat"]
    WEBS["bololo_web_ssr"]
    RRS["bololo_ratings_read"]
    RATS["bololo_ratings"]
    MQS["bololo_mq"]
    MQLBS["bololo_mq_lb"]
    LOBS["bololo_lobby"]
    LBS["bololo_lobby_lb"]
    GAMS["bololo_game"]
    BOTS["bololo_bots"]
    AUTHS["bololo_auth"]
    REGS["bololo_registry<br/>(service discovery)"]
  end

  subgraph INFRA["Infrastructure"]
    subgraph USER["USER ZONE · outside BOLOLó"]
      PC["«device» (external)<br/>Player PC / laptop / phone"]
    end
    subgraph HOST["«device» Docker host · Docker Engine + Compose v2"]
      DOCK["«executionEnvironment»<br/>Docker Engine<br/>(embedded DNS 127.0.0.11)"]
      subgraph PUB["NETWORK public"]
        subgraph RPC["«container» reverse-proxy · 80:80, 443:443"]
          RPX["Nginx 1.30.5"]
        end
      end
      subgraph EDGE["NETWORK edge · internal: true"]
        subgraph TRC["«container» traefik"]
          TRX["Traefik 3.7.14"]
        end
      end
      subgraph SVC["NETWORK services · internal: true · 10.251.0.0/24"]
        subgraph FEC["«container» frontend"]
          FEX["Node.js 22.14.0"]
        end
        subgraph RRC["«container» ratings-read (planned)"]
          RRX["CPython 3.12 + Uvicorn"]
        end
        subgraph RATC["«container» ratings-service ×N replicas"]
          RATX["CPython 3.12 + Uvicorn"]
        end
        subgraph REGC["«container» registry · 10.251.0.4"]
          REGX["Consul 1.22.7"]
        end
        subgraph LBC["«container» lobby-lb · 10.251.0.3"]
          LBX["HAProxy 3.2.28"]
        end
        subgraph LOBC["«container» lobby-manager ×N replicas"]
          LOBX["CPython 3.12 + Uvicorn"]
        end
        subgraph GAMC["«container» game-logic"]
          GAMX["Go 1.27.2 runtime"]
        end
        subgraph BOTC["«container» bot-service"]
          BOTX["Erlang/OTP 27.1.2"]
        end
        subgraph AUTHC["«container» auth"]
          AUTHX["JVM · Temurin JRE 21"]
        end
      end
      subgraph MSG["NETWORK messaging · internal: true"]
        subgraph MQLBC["«container» rabbitmq-lb · alias rabbitmq"]
          MQLBX["HAProxy 3.2.28"]
        end
        subgraph MQCL["«cluster» bololo_mq · Active/Active · 3 nodes"]
          subgraph MQ1["«container» rabbitmq-1"]
            MQ1X["Erlang/OTP 26 + RabbitMQ 3.13.7"]
          end
          subgraph MQ2["«container» rabbitmq-2"]
            MQ2X["Erlang/OTP 26 + RabbitMQ 3.13.7"]
          end
          subgraph MQ3["«container» rabbitmq-3"]
            MQ3X["Erlang/OTP 26 + RabbitMQ 3.13.7"]
          end
        end
      end
      subgraph RDATA["NETWORK ratings-data · internal: true"]
        subgraph RPGC["«container» ratings-postgres · primary"]
          RPGX["PostgreSQL 16.15"]
        end
        subgraph RRPC["«container» ratings-postgres-replica · hot standby (planned)"]
          RRPX["PostgreSQL 16.15 (read-only)"]
        end
      end
      subgraph LDATA["NETWORK lobby-data · internal: true"]
        subgraph PGC["«container» postgres"]
          PGX["PostgreSQL 16.15"]
        end
      end
      subgraph GDATA["NETWORK game-data · internal: true"]
        subgraph RDC["«container» redis"]
          RDX["Redis 7.4.11"]
        end
      end
      subgraph ADATA["NETWORK auth-data · internal: true"]
        subgraph APGC["«container» auth-postgres"]
          APGX["PostgreSQL 16.15"]
        end
      end
    end
  end

  subgraph SWDB["SOFTWARE ELEMENTS · data stores, Docker DNS and deployment spec"]
    direction LR
    RDBS[("bololo_ratings_db<br/>primary + read-only replica (planned)")]
    LDBS[("bololo_lobby_db")]
    GDBS[("bololo_game_db")]
    ADBS[("bololo_auth_db")]
    DNSS["Docker DNS<br/>(platform, backup)"]
    SPEC["«deployment spec»<br/>docker-compose.yml + .env + secrets"]
  end

  RPSPEC -.->|«deployed_in»| RPX
  RPS -.->|«deployed_in»| RPX
  GAT -.->|«deployed_in»| TRX
  WEBS -.->|«deployed_in»| FEX
  RRS -.->|«deployed_in»| RRX
  RATS -.->|«deployed_in»| RATX
  MQS -.->|«deployed_in» ×3, one replica per node| MQCL
  MQLBS -.->|«deployed_in»| MQLBX
  LOBS -.->|«deployed_in»| LOBX
  LBS -.->|«deployed_in»| LBX
  GAMS -.->|«deployed_in»| GAMX
  BOTS -.->|«deployed_in»| BOTX
  AUTHS -.->|«deployed_in»| AUTHX
  REGS -.->|«deployed_in»| REGX
  RDBS -.->|«deployed_in» primary| RPGX
  RDBS -.->|«deployed_in» read-only replica| RRPX
  LDBS -.->|«deployed_in»| PGX
  GDBS -.->|«deployed_in»| RDX
  ADBS -.->|«deployed_in»| APGX
  DNSS -.->|«deployed_in»| DOCK
  SPEC -.->|«deployed_in»| DOCK
  BRW -.->|runs on, external| PC

  PC ---|"«internet» · * to 1"| RPC
  RPC ---|«edge network»| TRC
  TRC ---|«services network»| FEC
  TRC ---|«services network»| RATC
  TRC ---|«services network»| LBC
  TRC ---|«services network»| GAMC
  TRC ---|«services network»| BOTC
  TRC ---|«services network»| AUTHC
  FEC ---|«services network» · 1 to N| RATC
  FEC ---|"«services network» · planned"| RRC
  FEC ---|«services network»| REGC
  LBC ---|«services network»| REGC
  LOBC ---|«services network» · N to 1| REGC
  RATC ---|«services network» · N to 1| REGC
  LBC ---|«services network» · 1 to N| LOBC
  LOBC ---|«services network»| GAMC
  BOTC ---|«services network»| LBC
  BOTC ---|«services network»| GAMC
  BOTC ---|«services network»| AUTHC
  RATC ---|«messaging network»| MQLBC
  LOBC ---|«messaging network»| MQLBC
  GAMC ---|«messaging network»| MQLBC
  MQLBC ---|«messaging network» · 1 to 3| MQCL
  RATC ---|«ratings-data network»| RPGC
  RRC ---|«ratings-data network»| RRPC
  RPGC ---|«ratings-data network» · replication| RRPC
  LOBC ---|«lobby-data network»| PGC
  GAMC ---|«game-data network»| RDC
  AUTHC ---|«auth-data network»| APGC
  TRC -.-|«local socket»| DOCK
  LBC -.-|«embedded DNS»| DOCK
  MQLBC -.-|«embedded DNS»| DOCK

  classDef comp fill:#FFFFFF,stroke:#7F7F7F,stroke-width:2px,color:#000
  classDef ext fill:#EDEDED,stroke:#A6A6A6,stroke-width:2px,stroke-dasharray:4 3,color:#404040
  classDef exec fill:#FFFFFF,stroke:#595959,color:#000

  class RPSPEC,RPS,GAT,WEBS,RRS,RATS,MQS,MQLBS,LOBS,LBS,GAMS,BOTS,AUTHS,REGS,RDBS,LDBS,GDBS,ADBS,DNSS,SPEC comp
  class BRW,PC ext
  class DOCK,RPX,TRX,FEX,RRX,RATX,MQLBX,MQ1X,MQ2X,MQ3X,LOBX,LBX,GAMX,BOTX,AUTHX,REGX,RPGX,RRPX,PGX,RDX,APGX exec

  style SW fill:#FFFFFF,stroke:#BFBFBF,stroke-dasharray:4 4
  style SWDB fill:#FFFFFF,stroke:#BFBFBF,stroke-dasharray:4 4
  style INFRA fill:#E2F0D9,stroke:#00A651,stroke-width:2px
  style USER fill:#F5F5F5,stroke:#666666,stroke-dasharray:8 4
  style HOST fill:#F7FBF4,stroke:#548235,stroke-width:2px
  style PUB fill:#FFF2CC,stroke:#D6B656,stroke-dasharray:8 4
  style EDGE fill:#F3EEF7,stroke:#9673A6,stroke-dasharray:8 4
  style SVC fill:#DAE8FC,stroke:#6C8EBF,stroke-dasharray:8 4
  style MSG fill:#FFF5E6,stroke:#D79B00,stroke-dasharray:8 4
  style MQCL fill:#FFF0DB,stroke:#D79B00,stroke-width:2px,stroke-dasharray:6 3
  style RDATA fill:#EAF5E4,stroke:#548235,stroke-dasharray:8 4
  style LDATA fill:#EAF5E4,stroke:#548235,stroke-dasharray:8 4
  style GDATA fill:#EAF5E4,stroke:#548235,stroke-dasharray:8 4
  style ADATA fill:#EAF5E4,stroke:#548235,stroke-dasharray:8 4
  style RPC fill:#E1D5E7,stroke:#9673A6,stroke-width:2px
  style TRC fill:#F8CECC,stroke:#B85450,stroke-width:2px
  style MQLBC fill:#FFE6CC,stroke:#D79B00
  style MQ1 fill:#C9DAF8,stroke:#2F5597
  style MQ2 fill:#C9DAF8,stroke:#2F5597
  style MQ3 fill:#C9DAF8,stroke:#2F5597
  style FEC fill:#C9DAF8,stroke:#2F5597
  style RRC fill:#C9DAF8,stroke:#2F5597
  style RATC fill:#C9DAF8,stroke:#2F5597
  style LOBC fill:#C9DAF8,stroke:#2F5597,stroke-width:4px
  style LBC fill:#C9DAF8,stroke:#2F5597
  style GAMC fill:#C9DAF8,stroke:#2F5597
  style BOTC fill:#C9DAF8,stroke:#2F5597
  style AUTHC fill:#C9DAF8,stroke:#2F5597
  style RPGC fill:#D5E8D4,stroke:#548235
  style RRPC fill:#D5E8D4,stroke:#548235
  style PGC fill:#D5E8D4,stroke:#548235
  style RDC fill:#D5E8D4,stroke:#548235
  style APGC fill:#D5E8D4,stroke:#548235

  linkStyle 0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19 stroke:#E06666,stroke-width:2px
  linkStyle 20 stroke:#A6A6A6,stroke-width:2px
  linkStyle 21 stroke:#000000,stroke-width:3px
  linkStyle 22 stroke:#7B4FA0,stroke-width:2.5px
  linkStyle 23,24,25,26,27,28,29,30,31,32,33,34 stroke:#1F4E79,stroke-width:2px
  linkStyle 35,36,37,38 stroke:#D79B00,stroke-width:2px
  linkStyle 39,40,41,42,43,44 stroke:#548235,stroke-width:2px
  linkStyle 45 stroke:#7F7F7F,stroke-width:2px
  linkStyle 46,47 stroke:#7F7F7F,stroke-width:2px,stroke-dasharray:2 4
```

The Mermaid version shows elements and relations only; ports, volumes and properties are in the draw.io file and in sections 3 and 5. It carries the Prototype 4 elements: the broker `«cluster»` behind `rabbitmq-lb`, `lobby-lb` in front of the `lobby-manager` replicas, `registry` with the replicas that register in it, the planned read side of Ratings with the replica of `bololo_ratings_db`, and Docker DNS. The draw.io file has all of them except `registry` and the replicas of `ratings-service`.

**Key.** White boxes outside the infrastructure are **software elements**: C&C components, C&C data stores (cylinders) and deployment specifications. The grey dashed box is an **external component** (web browser); its grey "runs on" arrow is context only. Inside the infrastructure, `«device»` and `«container»` are **nodes**, and the white `«executionEnvironment»` inside each container is what executes the software element. Red dashed `«deployed_in»` arrows are the allocated-to relation. Solid lines without arrowheads are **communication paths** between nodes, labelled with the channel only: black `«internet»` (multiplicity `*` player devices to `1` host), purple `«edge network»`, blue `«services network»`, orange `«messaging network»`, green `«<store>-data network»`, grey dashed `«local socket»`, grey dotted `«embedded DNS»` (the two balancers to the Docker Engine DNS). Inside the host every path is 1 to 1 unless its label says otherwise. In the draw.io file the paths from `traefik` share one line that branches to each container. Black arrows are port mappings; yellow dashed lines are volume mounts. In the draw.io file, the dashed orange box inside `messaging` is the `«cluster»` of the three RabbitMQ nodes (Prototype 4, Cluster Pattern); `bololo_mq` is `«deployed_in»` the cluster (one replica per node) and `bololo_mq_lb` in the balancer that the clients reach as `rabbitmq`. A stack of three container boxes is a node with **replicas ×N** (Load Balancer pattern): `lobby-manager` runs N identical copies, `bololo_lobby` is `«deployed_in»` each of them, and `traefik` and `bot-service` reach them only through `lobby-lb`, where `bololo_lobby_lb` is deployed. `ratings-service` also runs as replicas ×N; they and the `lobby-manager` replicas register in `registry` (Service Discovery pattern), where `lobby-lb` and `frontend` look them up. In `ratings-data`, `bololo_ratings_db` has two `«deployed_in»` arrows (Replication pattern, planned): the primary in `ratings-postgres`, written by `bololo_ratings`, and a read-only hot standby in `ratings-postgres-replica`, read by `bololo_ratings_read`. Dashed zones are Docker networks; `reverse-proxy` and `traefik` sit on the boundary of two networks. Mermaid cannot draw a container inside several zones, so each service is drawn in `services` and its links to `messaging` and to its data network show the other attachments (full membership in section 3.1).

## 3. Element catalog

### 3.1 Nodes and communication channels

| Element | Type | Properties |
|---|---|---|
| Player PC / laptop / phone | «device», external | Any OS, any machine on the Internet or the LAN. Not provided by BOLOLó |
| Internet / LAN | Physical communication channel | TCP/IP between the player's device and the Docker host's ports 80 and 443 |
| Docker host | «device» | One machine with Docker Engine + Docker Compose v2, Linux containers, project `bololo-integrado`. CPU and RAM are shared; no limits are set |
| `public` network | Docker bridge | `bololo-integrado_public`. Only `reverse-proxy` is attached; host ports 80 and 443 are mapped to it |
| `edge` network | Docker bridge, `internal: true` | `bololo-integrado_edge`, subnet `10.250.0.0/28`. Only `reverse-proxy` (`10.250.0.2`) and `traefik` (`10.250.0.3`), both with fixed IPs |
| `services` network | Docker bridge, `internal: true` | `bololo-integrado_services`, subnet `10.251.0.0/24`, dynamic range `10.251.0.128/25`. Members: `traefik` (fixed at `10.251.0.2`, outside the dynamic range), `lobby-lb` (fixed at `10.251.0.3`), `registry` (fixed at `10.251.0.4`), `frontend`, `auth`, the `lobby-manager` replicas, `game-logic`, `bot-service`, the `ratings-service` replicas and, when it is integrated, `ratings-read` (planned). Gateway traffic and service-to-service calls. `ratings-service` trusts forwarded headers only from `10.251.0.2`, the `lobby-manager` replicas only from `10.251.0.3` |
| `auth-data` network | Docker bridge, `internal: true` | `auth`, `auth-postgres` |
| `lobby-data` network | Docker bridge, `internal: true` | `lobby-manager` (every replica), `postgres` |
| `ratings-data` network | Docker bridge, `internal: true` | `ratings-service` (every replica), `ratings-postgres`. Planned: `ratings-read` and `ratings-postgres-replica`, with the read-only queries and the replication stream (WAL) |
| `game-data` network | Docker bridge, `internal: true` | `game-logic`, `redis` |
| `messaging` network | Docker bridge, `internal: true` | `lobby-manager`, `game-logic`, `ratings-service` (clients), `rabbitmq-lb` (network alias `rabbitmq`) and the nodes `rabbitmq-1`, `rabbitmq-2`, `rabbitmq-3`. Clients, balancer and node-to-node traffic (Erlang distribution, Raft replication) |
| 21 containers | «container» | Table below; 18 services, `lobby-manager` with 3 replicas and `ratings-service` with 2 by default. `init` runs once and exits, so it is not counted. With the planned `ratings-read` and `ratings-postgres-replica`: 20 services, 23 containers |
| `«cluster»` bololo_mq | Group of 3 containers | `rabbitmq-1..3`: Active/Active, 3 symmetric nodes, quorum queues (each message is confirmed after 2 of 3 nodes wrote it). Tolerates 1 node down. `pause_minority` on partitions. Details in [`p4/cluster_tested.md`](p4/cluster_tested.md) |
| 7 named volumes | Docker volume | `auth-pg-data`, `pg-data`, `ratings-pg-data`, `redis-data`, `rabbitmq-1-data`, `rabbitmq-2-data`, `rabbitmq-3-data`. Planned: `ratings-pg-replica-data` |
| Docker DNS | Embedded DNS server of Docker Engine (`127.0.0.11`) | Resolves service names per network, without knowing the health of each instance. `rabbitmq-lb` re-resolves the broker nodes through it, and it is the backup of `lobby-lb` and `frontend` when `registry` has no answer |
| 8 Docker secrets | Files mounted at `/run/secrets` | `session_private_key`, `session_public_key`, `game_private_key`, `game_public_key` from `secrets/jwt/*.pem` (RSA 2048, `scripts/gen-jwt-keys.sh`); `rabbitmq_erlang_cookie` from `secrets/rabbitmq/erlang.cookie` (generated by `bootstrap/init.sh`, mounted only in the three nodes); `registry_management`, `registry_lobby`, `registry_ratings` from `secrets/registry/*.token` (same script; each service mounts only its own token) |

All networks except `public` have `internal: true`: no Internet egress and no port can be mapped to the host. Docker DNS resolves a name only inside a shared network, so a container cannot even resolve a store that is not on one of its networks. None of these networks is encrypted; TLS ends at `reverse-proxy`. Scenario 3 removed the former shared `internal` network. Service-to-service paths such as `/internal/*` (Lobby ↔ Game Logic) are not in the `reverse-proxy` allowlist: any path outside it gets `404` at the proxy, so they are only reachable from inside the `services` network. Traefik publishes only the six services labelled `traefik.enable=true` (`exposedByDefault: false`), so the stores and the broker (`rabbitmq-lb` and its nodes) are never routed.

| Container | Image (runtime) | Build | Networks | User | Storage and secrets |
|---|---|---|---|---|---|
| `reverse-proxy` | `nginx:1.30.5-alpine` | pulled | public, edge (`10.250.0.2`) | `nginx` workers | Bind mounts (ro): `nginx.conf`, `snippets/`, `templates/`, `certs/`. Read-only root filesystem with tmpfs `/run`, `/tmp`, `/var/cache/nginx`, `/etc/nginx/conf.d` |
| `traefik` | `traefik:v3.7.14` | pulled | edge (`10.250.0.3`), services (`10.251.0.2`) | image default | Bind mounts (ro): `traefik.yml`, `/var/run/docker.sock` |
| `frontend` | `node:22.14.0-alpine` | `presentation-ssr/Dockerfile`, context = repo root | services | `app` | none |
| `auth` | `eclipse-temurin:21-jre-alpine` | `./auth-service`, built in `maven:3.9.9-eclipse-temurin-21-alpine` | services, auth-data | `app` | Secrets `session_private_key`, `session_public_key` |
| `lobby-manager` ×N (`deploy.replicas: ${LOBBY_REPLICAS:-3}`) | `python:3.12-slim` | `./lobby-manager` | services, lobby-data, messaging | `nobody` | Secrets `session_public_key`, `game_private_key`, `registry_lobby` (same in every replica) |
| `game-logic` | `gcr.io/distroless/static-debian12:nonroot` | `./game-logic`, `APP=server`, built in `golang:1.27.2-bookworm` | services, game-data, messaging | `nonroot` | Secret `game_public_key` |
| `bot-service` | `alpine:3.20.3` | `./bot-service`, built in `hexpm/elixir:1.17.3-erlang-27.1.2-alpine-3.20.3` | services | `bot` | none |
| `ratings-service` ×N (`deploy.replicas: ${RATINGS_REPLICAS:-2}`) | `python:3.12-slim` | `./ratings-service` | services, ratings-data, messaging | `nobody` | Secret `registry_ratings` |
| `registry` | `hashicorp/consul:1.22.7` | pulled | services (`10.251.0.4`) | `consul` (100:1000) | Bind mounts (ro): `consul.hcl`, `entrypoint.sh`; tmpfs `/consul/data`, `/tmp`; the three registry secrets. Read-only root filesystem, `cap_drop: ALL`, `no-new-privileges` |
| `ratings-read` (planned) | `python:3.12-slim` | read side of Ratings | services, ratings-data | `nobody` | none; connects to `ratings-postgres-replica` with a read-only database user |
| `lobby-lb` | `haproxy:3.2.28-alpine` | pulled | services (`10.251.0.3`) | `haproxy` | Bind mount (ro) `lobby-manager/haproxy.cfg`. Read-only root filesystem, `cap_drop: ALL`, `no-new-privileges` |
| `rabbitmq-lb` | `haproxy:3.2.28-alpine` | pulled | messaging, alias `rabbitmq` | `haproxy` | Bind mount (ro) `rabbitmq/haproxy.cfg`. Read-only root filesystem, `cap_drop: ALL`, `no-new-privileges` |
| `rabbitmq-1`, `rabbitmq-2`, `rabbitmq-3` | `rabbitmq:3.13.7-management-alpine` | pulled | messaging | `rabbitmq` (the entrypoint starts as root to install the cookie) | `rabbitmq-N-data` → `/var/lib/rabbitmq`; bind mounts (ro) `cluster-entrypoint.sh`, `cluster.conf` → `conf.d/20-cluster.conf`, `topology.json`; secret `rabbitmq_erlang_cookie` |
| `auth-postgres` | `postgres:16.15-alpine` | pulled | auth-data | image default | `auth-pg-data` → `/var/lib/postgresql/data` |
| `postgres` | `postgres:16.15-alpine` | pulled | lobby-data | image default | `pg-data` → `/var/lib/postgresql/data` |
| `ratings-postgres` | `postgres:16.15-alpine` | pulled | ratings-data | image default | `ratings-pg-data` → `/var/lib/postgresql/data`. Primary (read-write) |
| `ratings-postgres-replica` (planned) | `postgres:16.15-alpine` | pulled | ratings-data | image default | `ratings-pg-replica-data` → `/var/lib/postgresql/data`. Hot standby (read-only), streaming replication from `ratings-postgres` |
| `redis` | `redis:7.4.11-alpine` | pulled | game-data | image default | `redis-data` → `/data` (AOF) |

`reverse-proxy` hardening: `cap_drop: ALL` and only `NET_BIND_SERVICE`, `CHOWN`, `SETUID`, `SETGID`, `DAC_OVERRIDE` added back; `no-new-privileges`; `nofile` 16384.

### 3.2 Execution environments

| Execution environment | Inside | Properties |
|---|---|---|
| Docker Engine (dockerd) | Docker host | Runs the containers, healthchecks, `restart: unless-stopped`, `depends_on: service_healthy`, Docker secrets; exposes `/var/run/docker.sock`; embedded DNS server at `127.0.0.11` in every container (runs Docker DNS) |
| Nginx 1.30.5 | `reverse-proxy` | `worker_processes auto`, 4096 connections per worker; :80 redirects to 443; :443 TLS 1.2 / 1.3 with HTTP/2; per-IP rate and connection limits (`RATE_LIMIT`); HSTS (`HSTS_MAX_AGE`) |
| Traefik 3.7.14 (Go binary) | `traefik` | entryPoint `web` :8000; trusts `X-Forwarded-*` only from `10.250.0.2`; Docker provider on network `bololo-integrado_services`; read/write timeout 0 |
| Node.js 22.14.0 (V8) | `frontend` | `node server.js`; static files of the pages stored in `/app/public` |
| CPython 3.12 + Uvicorn | `ratings-read` (planned) | ASGI server; read-only queries |
| CPython 3.12 + Uvicorn 0.54.0 | each `lobby-manager` replica | ASGI server, 1 worker per replica |
| CPython 3.12 + Uvicorn 0.54.0 | each `ratings-service` replica | ASGI server |
| Consul 1.22.7 | `registry` | Single server, in-memory catalog. `:8500` HTTP, `:8600` DNS (only passing instances); ACL `default_policy = deny` |
| Go 1.27.2 runtime | `game-logic` | Linked into the static binary `/app` (`CGO_ENABLED=0`); image has no shell |
| Erlang/OTP 27.1.2 VM (BEAM) | `bot-service` | ERTS embedded in the `mix release` |
| JVM · Eclipse Temurin JRE 21 | `auth` | `java -jar app.jar`, embedded Tomcat |
| HAProxy 3.2.28 | `lobby-lb` | HTTP mode. `:8000` → the `lobby-manager` replicas (`leastconn`, `server-template` of 10 slots filled from the `registry` DNS, with the Docker DNS as backup, `GET /healthz` every 1 s with 3 s to answer, 3 failures mark a replica down and close its sessions, `option http-no-delay` for SSE); `127.0.0.1:8404` health and stats. The access log drops the query string |
| HAProxy 3.2.28 | `rabbitmq-lb` | TCP mode. `:5672` → the 3 nodes (`leastconn`, health check every 1 s, 2 failures mark a node down and close its sessions); `:15672` → management API; `127.0.0.1:8404` health and stats. Re-resolves node names through the Docker DNS |
| Erlang/OTP 26 VM + RabbitMQ 3.13.7 server (×3) | `rabbitmq-1..3` | Management plugin; one cluster (`classic_config` peer discovery, `rabbitmq-1` is the seed on first boot); quorum queues with 3 replicas; continuous membership reconciliation; imports `topology.json` once the node is running |
| PostgreSQL 16.15 server (×3) | `auth-postgres`, `postgres`, `ratings-postgres` | One DBMS per data store; `ratings-postgres` will be the primary of `bololo_ratings_db` and stream its WAL to the planned replica |
| PostgreSQL 16.15 server, hot standby | `ratings-postgres-replica` (planned) | `hot_standby = on`: read-only copy of `bololo_ratings_db`, kept up to date by streaming replication |
| Redis 7.4.11 server | `redis` | AOF `everysec`, `requirepass` |

### 3.3 Software elements

| Software element | Kind | Technology and versions |
|---|---|---|
| Web browser | External component | Chrome / Firefox / Edge, owned by the player; must trust the local CA `bololo-dev-ca` |
| `bololo_reverse_proxy` | Component | Nginx configuration: `nginx.conf`, `templates/bololo.conf.template`, `snippets/` |
| `bololo_gat` | Component | Traefik configuration: `traefik.yml` + Docker labels |
| `bololo_web_ssr` | Component | JavaScript on Node.js; no runtime npm dependencies (vitest and jsdom are test-only). Serves the pages and the p5.js 1.10.0 bundles of the lobby and the game table |
| `bololo_auth` 1.0.0 | Component | `auth-service-1.0.0.jar`, Java 21, Spring Boot 3.5.5, Spring Security, PostgreSQL JDBC driver |
| `bololo_lobby` | Component | Python 3.12, FastAPI 0.143.0, asyncpg 0.32.0, PyJWT 2.15.1, cryptography 46.0.3, httpx 0.28.1, aio-pika 10.2.1 |
| `bololo_game` | Component | Go (module `go 1.26.0`), gorilla/websocket 1.5.3, go-redis/v9 9.7.3, amqp091-go 1.16.0 |
| `bololo_bots` 1.0.0 | Component | Elixir 1.17.3, Bandit 1.14.0, Plug 1.20.3, Req 0.7.5, Mint 1.11.0, mint_web_socket 1.0.6, Jason 1.4.5 |
| `bololo_ratings` | Component | Python 3.12, FastAPI 0.143.0, asyncpg 0.32.0, aio-pika 10.2.1. Write side: consumes `game.finished` and updates the primary |
| `bololo_ratings_read` (planned) | Component | Read side of Ratings (leaderboard and profiles for `bololo_web_ssr`); read-only queries on the replica of `bololo_ratings_db` |
| Docker DNS | Component (platform) | Embedded DNS server of Docker Engine; resolves service names and is the backup of `bololo_registry` |
| `bololo_mq` | Component | RabbitMQ 3.13.7 cluster; exchanges, quorum queues and bindings in `rabbitmq/topology.json`; cluster settings in `rabbitmq/cluster.conf` |
| `bololo_mq_lb` | Component | HAProxy configuration `rabbitmq/haproxy.cfg`: the single entry point of the broker cluster |
| `bololo_lobby_lb` | Component | HAProxy configuration `lobby-manager/haproxy.cfg`: the single entry point of the `lobby-manager` replicas |
| `bololo_auth_db`, `bololo_lobby_db`, `bololo_ratings_db` | Data store | Databases `bololo_auth`, `bololo`, `bololo_ratings`; a read-only replica of `bololo_ratings_db` is planned |
| `bololo_game_db` | Data store | Redis keyspace `bololo:*` |
| TLS certificate | Deployment spec | `certs/bololo.crt` + `.key` (ECDSA P-256, signed by the local CA from `scripts/gen-certs.sh`) |
| `docker-compose.yml` + `.env` + secrets | Deployment spec | 18 services (plus `init`, which runs once), 8 networks, 7 volumes, 8 secrets. With the planned `ratings-read` and `ratings-postgres-replica`: 20 services and 8 volumes |

## 4. Allocation relation and communication paths

### 4.1 `«deployed_in»`

| Software element (C&C) | `«deployed_in»` execution environment | Node («container») | Docker networks |
|---|---|---|---|
| `bololo_reverse_proxy` | Nginx 1.30.5 | `reverse-proxy` | public + edge |
| TLS certificate (deployment spec) | Nginx 1.30.5 | `reverse-proxy` | public + edge |
| `bololo_gat` | Traefik 3.7.14 | `traefik` | edge + services |
| `bololo_web_ssr` | Node.js 22.14.0 | `frontend` | services |
| `bololo_ratings` (replicated) | CPython 3.12 + Uvicorn 0.54.0, in each replica | `ratings-service` ×N | services + ratings-data + messaging |
| `bololo_ratings_read` (planned) | CPython 3.12 + Uvicorn | `ratings-read` | services + ratings-data |
| `bololo_mq` (replicated) | Erlang/OTP 26 + RabbitMQ 3.13.7, in each node | `rabbitmq-1`, `rabbitmq-2`, `rabbitmq-3` (`«cluster»`) | messaging |
| `bololo_mq_lb` | HAProxy 3.2.28 | `rabbitmq-lb` | messaging |
| `bololo_lobby` (replicated) | CPython 3.12 + Uvicorn 0.54.0, in each replica | `lobby-manager` ×N | services + lobby-data + messaging |
| `bololo_lobby_lb` | HAProxy 3.2.28 | `lobby-lb` | services |
| `bololo_registry` | Consul 1.22.7 | `registry` | services |
| `bololo_game` | Go 1.27.2 runtime | `game-logic` | services + game-data + messaging |
| `bololo_bots` | Erlang/OTP 27.1.2 | `bot-service` | services |
| `bololo_auth` | JVM · Temurin JRE 21 | `auth` | services + auth-data |
| `bololo_ratings_db` | PostgreSQL 16.15; hot standby planned | `ratings-postgres` (read-write); planned: `ratings-postgres-replica` (read-only) | ratings-data |
| `bololo_lobby_db` | PostgreSQL 16.15 | `postgres` | lobby-data |
| `bololo_game_db` | Redis 7.4.11 | `redis` | game-data |
| `bololo_auth_db` | PostgreSQL 16.15 | `auth-postgres` | auth-data |
| Docker DNS | Docker Engine | Docker host | every network (`127.0.0.11`) |
| `docker-compose.yml` + `.env` + secrets (deployment spec) | Docker Engine | Docker host | — |
| Web browser (external, context only) | — | Player device (external) | — |

Every software element has exactly one target except `bololo_mq`, which runs as one logical broker replicated in the three nodes of its cluster, `bololo_lobby` and `bololo_ratings`, which run as N identical copies, one per `lobby-manager` and `ratings-service` replica, and, once the Replication pattern is integrated, `bololo_ratings_db`, with a read-write primary and a read-only hot standby. The allocation is static: no element migrates between nodes at runtime. What moves inside the cluster is the leadership of each queue: if a node fails, a replica on another node becomes leader. The number of `lobby-manager` and `ratings-service` replicas can change at runtime (`docker compose up --scale`); each one registers in `registry`, where `lobby-lb` and `frontend` find them.

### 4.2 Communication paths

Each path joins two nodes that exchange data at runtime. Only the channel is given; the protocol, direction and content of each interaction are the connectors of the C&C view.

| Node | Node | Stereotype | Multiplicity |
|---|---|---|---|
| Player PC / laptop / phone | `reverse-proxy` (through host ports 80, 443) | `«internet»` | `*` to `1` |
| `reverse-proxy` | `traefik` | `«edge network»` | 1 to 1 |
| `traefik` | `frontend`, `ratings-service`, `lobby-lb`, `game-logic`, `bot-service`, `auth` | `«services network»` | 1 to 1 each |
| `lobby-lb` | `lobby-manager` replicas | `«services network»` | 1 to N (balanced, only healthy replicas) |
| `frontend` | `ratings-service` replicas | `«services network»` | 1 to N (only healthy replicas) |
| `frontend`, `lobby-lb` | `registry` | `«services network»` (HTTP and DNS lookup) | 1 to 1 each |
| `lobby-manager` and `ratings-service` replicas | `registry` | `«services network»` (registration and health check) | N to 1 |
| `frontend` | `ratings-read` (planned) | `«services network»` | 1 to 1 (C11: `bololo_web_ssr` will read the leaderboard from the read side) |
| `bot-service` | `lobby-lb`, `game-logic`, `auth` | `«services network»` | 1 to 1 each |
| `lobby-manager` replicas | `game-logic` | `«services network»` | N to 1 |
| `game-logic`, `lobby-manager` replicas, `ratings-service` | `rabbitmq-lb` (as `rabbitmq`) | `«messaging network»` | 1 to 1 each (N to 1 for the replicas) |
| `rabbitmq-lb` | `rabbitmq-1`, `rabbitmq-2`, `rabbitmq-3` | `«messaging network»` | 1 to 3 (balanced, only healthy nodes) |
| `rabbitmq-1`, `rabbitmq-2`, `rabbitmq-3` | each other | `«messaging network»` (Erlang distribution :25672, epmd :4369) | full mesh |
| `ratings-service` replicas | `ratings-postgres` | `«ratings-data network»` | N to 1 |
| `ratings-read` (planned) | `ratings-postgres-replica` (planned) | `«ratings-data network»` | 1 to 1 |
| `ratings-postgres` | `ratings-postgres-replica` (planned) | `«ratings-data network»` (streaming replication) | 1 to 1 |
| `lobby-manager` replicas | `postgres` | `«lobby-data network»` | N to 1 |
| `game-logic` | `redis` | `«game-data network»` | 1 to 1 |
| `auth` | `auth-postgres` | `«auth-data network»` | 1 to 1 |
| `traefik` | Docker Engine | `«local socket»` (`/var/run/docker.sock`, bind mount read-only) | 1 to 1 |
| `lobby-lb`, `rabbitmq-lb` | Docker Engine | `«embedded DNS»` (`127.0.0.11`; broker nodes for `rabbitmq-lb`, backup of `registry` for `lobby-lb`) | 1 to 1 each |

No other pair shares a network. For example, `frontend` and `bot-service` are only on `services`, so they cannot resolve any data store, `rabbitmq` or its nodes, and `lobby-manager` cannot resolve `redis`.

The pairs come from the deployment configuration: the service URLs in each container's environment (`GAME_LOGIC_URL`, `RABBITMQ_URL`, `RATINGS_URL`, `AUTH_URL`, `LOBBY_URL`, database URLs), the Traefik routes, and the `upstream` of the reverse proxy.

## 5. Port mapping

Only `reverse-proxy` has a `ports:` section. Every other network has `internal: true`, so Docker cannot map their ports to the host. Each port is reachable only from the containers that share the listed network.

| Container | Container port | Host port | Docker networks | Note |
|---|---|---|---|---|
| `reverse-proxy` | 80/tcp | **80** | public, edge | Redirects to 443 |
| `reverse-proxy` | 443/tcp | **443** | public, edge | TLS 1.2 / 1.3, HTTP/2, certificate from `certs/` |
| `reverse-proxy` | 8080/tcp | — | loopback only | Healthcheck |
| `traefik` | 8000/tcp | — | edge, services | entryPoint `web` |
| `traefik` | 8080/tcp | — | — | `ping`, healthcheck only |
| `frontend` | 3000/tcp | — | services | |
| `auth` | 8080/tcp | — | services | |
| `lobby-lb` | 8000/tcp | — | services | HTTP, balanced to the `lobby-manager` replicas |
| `lobby-lb` | 8404/tcp | — | loopback only | Healthcheck and stats |
| `lobby-manager` ×N | 8000/tcp | — | services | Reached through `lobby-lb` |
| `game-logic` | 8081/tcp | — | services | |
| `bot-service` | 8090/tcp | — | services | |
| `ratings-service` | 8000/tcp | — | services | |
| `registry` | 8500/tcp, 8600/tcp and udp | — | services | HTTP API and DNS |
| `ratings-read` (planned) | 8000/tcp | — | services, ratings-data | Read-only queries for `frontend`, on the replica |
| `rabbitmq-lb` (alias `rabbitmq`) | 5672/tcp | — | messaging | AMQP, balanced to the 3 nodes |
| `rabbitmq-lb` | 15672/tcp | — | messaging | Management API of any node |
| `rabbitmq-lb` | 8404/tcp | — | loopback only | Healthcheck and stats |
| `rabbitmq-1..3` | 5672/tcp | — | messaging | AMQP; clients go through `rabbitmq-lb` |
| `rabbitmq-1..3` | 15672/tcp | — | messaging | Management UI |
| `rabbitmq-1..3` | 4369, 25672/tcp | — | messaging | epmd and Erlang distribution between nodes |
| `auth-postgres` | 5432/tcp | — | auth-data | |
| `postgres` | 5432/tcp | — | lobby-data | |
| `ratings-postgres` | 5432/tcp | — | ratings-data | Primary (read-write) |
| `ratings-postgres-replica` (planned) | 5432/tcp | — | ratings-data | Hot standby (read-only), streaming replication from `ratings-postgres` |
| `redis` | 6379/tcp | — | game-data | Never routed (`exposedByDefault: false` in Traefik) |

— = not mapped to the host.

## 6. Startup order and health

```mermaid
flowchart LR
  TR[traefik] --> RP[reverse-proxy]
  APG[auth-postgres] --> AUTH[auth]
  PG[postgres] --> LOBBY[lobby-manager]
  MQ1[rabbitmq-1] --> MQLB[rabbitmq-lb]
  MQ2[rabbitmq-2] --> MQLB
  MQ3[rabbitmq-3] --> MQLB
  MQLB --> LOBBY
  RD[redis] --> GAME[game-logic]
  MQLB --> GAME
  AUTH --> BOT[bot-service]
  LOBBY --> LB[lobby-lb]
  LB --> BOT
  GAME --> BOT
  RPG[ratings-postgres] --> RAT[ratings-service]
  MQLB --> RAT
  RPG -.-> RREP[ratings-postgres-replica · planned]
  RREP -.-> RREAD[ratings-read · planned]
  FE[frontend]
```

Arrows are `depends_on: condition: service_healthy` in `docker-compose.yml` (start order, not communication). `init` runs before the services that need keys, the certificate or the Erlang cookie and is left out. Dashed arrows are the expected order of the two Ratings containers that come from the C&C view and are not yet in the compose file.

| Container | Healthcheck |
|---|---|
| `reverse-proxy` | `wget --spider http://127.0.0.1:8080/healthz` |
| `traefik` | `traefik healthcheck --ping` |
| `frontend` | `wget --spider http://127.0.0.1:3000/healthz` |
| `auth` | `wget --spider http://127.0.0.1:8080/healthz` |
| `lobby-manager`, `ratings-service`, `ratings-read` (planned) | `python -c "urllib.request.urlopen('http://127.0.0.1:8000/healthz')"` |
| `game-logic` | `/app -healthcheck` |
| `bot-service` | `wget --spider http://127.0.0.1:8090/healthz` |
| PostgreSQL ×3 and `ratings-postgres-replica` (planned) | `pg_isready` |
| `redis` | `redis-cli ping` |
| `rabbitmq-1..3` | `rabbitmqctl list_queues` must list `lobby.game-ended` and `ratings.game-finished` (healthy only when the node runs in the cluster and sees the imported topology; a node paused by `pause_minority` fails) |
| `rabbitmq-lb` | `wget --spider http://127.0.0.1:8404/healthz` (503 when no AMQP node is up) |
| `lobby-lb` | `wget --spider http://127.0.0.1:8404/healthz` (503 when no `lobby-manager` replica is up) |
| `registry` | ACLs created and `GET /v1/status/leader` answers |

## 7. Variability

- **Host ports**: change `"80:80"` / `"443:443"` on `reverse-proxy`.
- **Certificate**: `scripts/gen-certs.sh` writes `api-gateway/certs/`; it can be replaced by an ACME or mkcert certificate.
- **Signing keys**: `scripts/gen-jwt-keys.sh` writes `secrets/jwt/` (`KEY_BITS`, default 2048).
- **HSTS**: `HSTS_MAX_AGE` (300 s locally; 31536000 in production).
- **Rate limiting**: `RATE_LIMIT=off` disables the per-IP limits (only for load tests from a single IP).
- **Replicas**: `lobby-manager` runs `LOBBY_REPLICAS` replicas (3 by default, up to the 10 slots of `lobby-lb`) and can be scaled at runtime with `docker compose up -d --no-recreate --scale lobby-manager=N lobby-manager`; each replica opens up to `DB_POOL_MAX` (5) PostgreSQL connections. `game-logic` must run as one replica (games in process memory). `frontend` is stateless and could be replicated. The broker runs as a cluster of 3 nodes; a fourth or fifth node only needs another service with the same anchor and its name in `cluster.conf` and `haproxy.cfg` (5 nodes tolerate 2 failures).
- **Ratings read side (planned)**: more read-only replicas of `bololo_ratings_db` can be added with the same settings as `ratings-postgres-replica`; `ratings-read` keeps no state and can be scaled like the Lobby.
- **Resources**: no CPU or memory limits are set; they could be added per container with `deploy.resources`.

## 8. Rationale

- **Two-node edge.** `reverse-proxy` is the only container with host ports and has no access to the Docker socket. `traefik`, which mounts the socket, has no host ports and sits behind it on the `edge` network. A compromised edge container cannot reach the Docker API.
- **Isolated internal networks.** Every network except `public` has `internal: true`: no Internet egress and no port mapping. `edge` uses fixed IPs so Traefik trusts forwarded headers only from the reverse proxy.
- **Networks by communication need (scenario 3).** `services` carries the gateway traffic and the calls between services. Each data store has a network shared only with its owner, and `rabbitmq` a network shared only with its three clients. Compromising one service no longer exposes the stores or the broker it does not use. `services` has the fixed subnet `10.251.0.0/24` so that `lobby-manager` and `ratings-service` trust forwarded headers only from Traefik (`10.251.0.2`).
- **Hardened edge container.** Read-only root filesystem, dropped capabilities and `no-new-privileges` on `reverse-proxy`.
- **Keys as Docker secrets.** Each container receives only the keys it needs, mounted as files instead of environment variables.
- **One storage container per data store**, each with its own named volume.
- **Broker cluster (Prototype 4, Cluster Pattern).** The broker is the only stateful element shared by three services, so it is the one that is clustered instead of only load balanced: three symmetric RabbitMQ nodes, quorum queues and an HAProxy in front that keeps the clients' `RABBITMQ_URL`. Details and evidence in [`p4/cluster_tested.md`](p4/cluster_tested.md).
- **Lobby replicas behind a balancer (Prototype 4, Load Balancer pattern).** `lobby-manager` keeps its domain state in PostgreSQL, its room events on the `lobby.sse` fanout of the broker and its presence in the database, so its replicas are interchangeable. `lobby-lb` (HAProxy) is the only entry point for `traefik` and `bot-service` and has a fixed IP so the replicas trust forwarded headers only from it. Details in [`p4/load-balancer.md`](p4/load-balancer.md) and [`p4/escalamiento-horizontal.md`](p4/escalamiento-horizontal.md).
- **Read replica of the Ratings store (Prototype 4, Replication pattern, from the C&C view; planned, not yet in `docker-compose.yml`).** `bololo_ratings_db` gets a hot standby in its own container and volume, on the same `ratings-data` network as its primary. `bololo_ratings` keeps writing to the primary; `bololo_ratings_read` answers the reads of `bololo_web_ssr` from the replica. If the primary fails, the replica keeps the leaderboard readable and can be promoted. The replica stays on `ratings-data`, so Network Segmentation (scenario 3) is unchanged.
- **Service registry (Prototype 4, Service Discovery pattern).** The embedded DNS of Docker Engine knows which containers exist but not whether their application answers: with one `ratings-service` replica frozen it kept returning both addresses. `registry` (Consul) adds that knowledge. The `lobby-manager` and `ratings-service` replicas register themselves, Consul checks `/healthz` every second and only returns healthy instances. `lobby-lb` asks it by DNS (SRV) and `frontend` by HTTP, so a replica added with `--scale` receives traffic without changing any configuration. `rabbitmq-lb` still resolves the broker nodes through the Docker DNS, which is also the backup of `lobby-lb` and `frontend`. It stays on `services` with a fixed IP, so Network Segmentation (scenario 3) is unchanged. Details and evidence in [`p4/service-discovery.md`](p4/service-discovery.md).
- **Pinned versions.** Every pulled or base image uses an exact tag, except `python:3.12-slim` and `eclipse-temurin:21-jre-alpine`.

## 9. Findings

Found while reading the code; nothing was changed.

1. **Build context is the repo root without a `.dockerignore`.** Building `frontend` sends `.env`, `.git`, `secrets/jwt/*.pem` (private signing keys), `api-gateway/ca/` and the 2 021 files of `presentation-ssr/node_modules` to the Docker daemon. None of them end up in the image (the `COPY` lines are selective), but the keys leave the working folder on every build.
2. **`presentation-ssr/node_modules` is committed to git.** It holds only test dependencies (vitest, jsdom); it should be in `.gitignore`.
3. **Floating tags.** `python:3.12-slim` and `eclipse-temurin:21-jre-alpine` can change between builds.
4. **Dead files.** `presentation/Dockerfile`, `presentation/nginx.conf` and `presentation/game/index.html` are not used by `frontend`.
5. **The Docker socket** bind-mounted read-only into `traefik` still gives access to the Docker API; the edge split limits who can reach that container but not what it can do.

## 10. Revision history

| Date | Changes |
|---|---|
| 2026-11-02 | First version and alignment with the C&C names; results over RabbitMQ |
| 2026-11-02 | Software elements drawn outside the infrastructure with `deployed_in` arrows |
| 2026-11-12 | TLS at the gateway; execution environments; port mapping table |
| 2026-11-12 | Professor's review: component-to-component protocol lines removed; Docker networks as communication channels; browser as external component; front elements allocated to `frontend`; section 1 on the Bass deployment structure |
| 2026-11-23 | `main` @ `53c479d`: new `reverse-proxy` container (Nginx 1.30.5) holds TLS and the host ports; new `edge` network; `traefik` moved behind it (no host ports, entryPoint :8000, no certificate); 4 Docker secrets for RS256 keys; `rabbitmq/topology.json` bind mount and queue-based healthcheck; new `depends_on` order; `cryptography` added to `bololo_lobby` |
| 2026-11-23 | Back to `«deployed_in»` arrows without artifacts. Communication paths restored between the nodes that exchange data, labelled only with the channel (`«internet»`, `«edge network»`, `«internal network»`, `«local socket»`) and without protocols or arrowheads; multiplicity `*` to `1` on the Internet path. Section 4 lists the allocation and the communication paths |
| 2026-11-24 | Scenario 3 (Network Segmentation): the shared `internal` network is replaced by `services` (`10.251.0.0/24`, Traefik `10.251.0.2`), `auth-data`, `lobby-data`, `ratings-data`, `game-data` and `messaging`. Networks per container, communication-path stereotypes, port table and rationale updated. Compose now declares 8 networks |
| 2026-12-02 | Prototype 4, Cluster Pattern (`feature/p4-cluster`): `rabbitmq` replaced by `rabbitmq-lb` (HAProxy, alias `rabbitmq`) and the `«cluster»` `rabbitmq-1..3` with quorum queues; `bololo_mq_lb`; per-node volumes; secret `rabbitmq_erlang_cookie`; 16 containers, 7 volumes, 5 secrets |
| 2026-12-10 | Prototype 4, Load Balancer pattern (`feature/p4-load-balancer`): new `lobby-lb` (HAProxy, `10.251.0.3`) with `bololo_lobby_lb`; `lobby-manager` drawn as replicas ×N; `traefik` and `bot-service` reach the Lobby only through `lobby-lb`; 17 services, 19 containers with 3 replicas |
| 2026-12-12 | Aligned with the Prototype 4 C&C view (`main` @ `ba16418`): `bololo_lobby_fe` and `bololo_game_fe` removed (`bololo_web_ssr` is the only presentation component); new `bololo_ratings_read` in `ratings-read` (services + ratings-data); `bololo_ratings_db` allocated to the primary `ratings-postgres` and the hot standby `ratings-postgres-replica` (volume `ratings-pg-replica-data`); `frontend` now pairs with `ratings-read` (C11); Docker DNS as a software element in Docker Engine with `«embedded DNS»` paths from `lobby-lb` and `rabbitmq-lb`. Mermaid diagram now shows the broker cluster. 19 services, 21 containers, 8 volumes. The two Ratings containers are not yet in `docker-compose.yml`. PNG export added |
| 2026-12-13 | Merge of `feature/p4-service-discovery`: new `registry` (Consul, `10.251.0.4`) with `bololo_registry`, which replaces the Docker DNS as the Service Discovery component; `ratings-service` runs as replicas ×N; 3 registry secrets. Docker DNS stays for `rabbitmq-lb` and as backup. `ratings-read` and `ratings-postgres-replica` are marked as planned. 18 services, 21 containers, 7 volumes, 8 secrets. The draw.io diagram and its PNG still show the previous design |

## 11. Sources

- Bass, Clements, Kazman, *Software Architecture in Practice*, 4th ed., ch. 1 (allocation structures: deployment structure) and ch. 22 (documenting allocation views): [O'Reilly](https://www.oreilly.com/library/view/software-architecture-in/9780136885979/)
- Clements et al., *Documenting Software Architectures: Views and Beyond*, 2nd ed., ch. 5 (allocation views, deployment style): [O'Reilly](https://www.oreilly.com/library/view/documenting-software-architectures/9780132488617/ch05.html)
- RabbitMQ 3.13 requires Erlang 26: [RabbitMQ docs](https://www.rabbitmq.com/docs/3.13/which-erlang)
