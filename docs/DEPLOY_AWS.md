# Deploy EDIS on AWS (Free plan)

This guide runs EDIS on **one EC2 server** with Docker. [Caddy](https://caddyserver.com/) sits in front of the app and gets a free HTTPS certificate.

```mermaid
flowchart LR
    U["Browser"] -- "https :443" --> C["Caddy container<br/>HTTPS certificate"]
    C -- "http :8080<br/>(internal only)" --> A["EDIS container<br/>uvicorn, 1 worker"]
    A --> V[("Docker volume<br/>/app/output: accounts,<br/>Chroma, chats, reports")]
    A -- "API calls" --> O["OpenAI<br/>Hugging Face"]
```

## Why this design

| EDIS needs | This setup |
|---|---|
| Exactly one running copy, because background-job status lives in memory | One server, one app container |
| A disk that survives redeploys | Docker volumes on the server's disk |
| About 2 GB of memory | `t3.small` (2 GB) plus 2 GB of swap |
| HTTPS, so login cookies are secure and the same-origin check passes | Caddy with a free Let's Encrypt certificate |
| Low cost on the Free plan | No load balancer, NAT gateway or managed database |

**Cost:** roughly $25–30 a month of AWS credits for the instance, a 20 GB disk and a public IP. The Free plan gives $100–200 of credits and lasts 6 months. OpenAI usage is billed separately by OpenAI.

**When the Free plan ends**, after 6 months or when the credits run out, AWS closes the account unless you upgrade. The server and all its data go with it. Back up first (step 9).

## How this compares to ECR, ECS and IAM

This guide and the usual ECR/ECS/IAM setup have the same goal: run the EDIS Docker image on AWS. This guide is the simplest version, "rent a computer and run Docker on it". ECR/ECS/IAM is the managed version, "hand AWS your image and tell it how to run it", which is closer to how companies deploy.

### What each service does

| AWS service | What it does | In this guide |
|---|---|---|
| **ECR** (Elastic Container Registry) | A private store for Docker images. You build the image once, push it to ECR, and servers pull it from there. | Not used. The server builds the image itself from the code on GitHub. |
| **ECS** (Elastic Container Service) | AWS's container manager. A **task definition** describes what to run: image, memory, ports, environment variables and secrets. ECS runs it, restarts it if it crashes, and replaces it with new versions. It runs tasks on **Fargate** (AWS manages the servers) or on **EC2** (your own instances). | Not used. Docker Compose does a small version of this job on one machine. |
| **IAM** (Identity and Access Management) | Permissions: who and what may do what. For example, "ECS may pull from ECR and read the OpenAI key", or "GitHub Actions may push images". | Barely used. You connect to the server over SSH. |

### The usual ECS setup and its cost

The setup most often taught is **Fargate + an Application Load Balancer (ALB) + EFS** for storage. It costs roughly $60–80 a month of credits, so $200 of Free plan credits lasts about 3 months. The load balancer alone is about $16+ a month.

### An ECS version that fits the Free plan

The same three services can be used for about the same cost as this guide, roughly $25–30 a month:

1. **ECR:** GitHub Actions builds the image and pushes it to ECR on every push to `main`. Storing a ~1.5 GB image costs a few cents a month.
2. **IAM:** two roles.
   - One lets GitHub Actions push to ECR without storing AWS keys in GitHub (OpenID Connect).
   - One lets ECS pull the image and read the API keys from **SSM Parameter Store**, which replaces `deploy/server.env`.
3. **ECS on EC2:** one `t3.small` runs one copy of a task with two containers, EDIS and Caddy (for HTTPS).
   - Data lives on that instance's disk.
   - The service needs `minimumHealthyPercent: 0` and `maximumPercent: 100`, so ECS stops the old copy before starting the new one. Otherwise two copies would fight over ports 80 and 443, and EDIS must only ever run one copy.

In that version, an ECS task definition and a GitHub Actions deploy job replace most of `deploy/`. Caddy and the production login setting (`AUTH_MODE=sqlite`) stay the same.

### Which to choose

| | This guide (EC2 + Docker Compose) | ECS on EC2 | Fargate + ALB + EFS |
|---|---|---|---|
| AWS services to learn | EC2 | EC2, ECR, ECS, IAM, SSM | ECR, ECS, Fargate, IAM, SSM, ALB, EFS, VPC |
| How a new version goes live | `git pull` and `docker compose up` on the server | Automatic: push to `main` → CI → ECR → ECS | Automatic, as for ECS on EC2 |
| Approximate cost | $25–30 a month | $25–30 a month | $60–80 a month |
| Best for | Getting online quickly | Learning ECR/ECS/IAM on the Free plan | Production with more users |

---

## 1. Set a budget alert (do this first)

1. AWS console → **Billing and Cost Management** → **Budgets** → **Create budget**.
2. Choose **Use a template** → **Monthly cost budget**, set an amount (e.g. `$10`) and your email.

Also set a monthly spending limit in your OpenAI account (**Settings → Limits**).

## 2. Launch the server

AWS console → **EC2** → pick a region near you (top right) → **Launch instance**:

| Setting | Value |
|---|---|
| Name | `edis` |
| Image (AMI) | **Ubuntu Server 24.04 LTS**, 64-bit (x86) |
| Instance type | **t3.small** (check it shows *Free tier eligible*) |
| Key pair | **Create new key pair** → name `edis-key`, type RSA, format `.pem`. Your browser downloads `edis-key.pem`; keep it safe |
| Network settings → Firewall | **Create security group**, tick: **Allow SSH from My IP**, **Allow HTTPS from the internet**, **Allow HTTP from the internet** |
| Storage | **20 GiB gp3** |

Click **Launch instance**.

## 3. Give it a fixed address (Elastic IP)

Without this, the IP changes every time the server is stopped and started.

1. EC2 → **Elastic IPs** → **Allocate Elastic IP address** → **Allocate**.
2. Select it → **Actions** → **Associate Elastic IP address** → choose the `edis` instance → **Associate**.

Write down the IP, e.g. `203.0.113.10`. Your site address will be the IP with dashes plus `.sslip.io`, e.g. **`203-0-113-10.sslip.io`**. [sslip.io](https://sslip.io) is a free service that points that name at your IP, which lets Caddy get an HTTPS certificate without buying a domain. If you own a domain, create an `A` record pointing to the IP and use that name instead.

## 4. Connect to the server

On your Mac:

```bash
chmod 400 ~/Downloads/edis-key.pem
ssh -i ~/Downloads/edis-key.pem ubuntu@203.0.113.10
```

(Or use **EC2 → Instances → edis → Connect → EC2 Instance Connect** in the browser.)

## 5. Install Docker and get the code

On the server:

```bash
git clone https://github.com/mannyiyer380/proj-01-enterprise-document-intelligence-system.git edis
cd edis/deploy
bash setup-server.sh
exit
```

Log back in with the same `ssh` command so the Docker group change takes effect.

If the GitHub repo is **private**, `git clone` asks for a username and password. Use your GitHub username and a [personal access token](https://github.com/settings/tokens) with read access to the repo, not your GitHub password.

## 6. Add your settings and keys

```bash
cd ~/edis/deploy
cp server.env.template server.env
nano server.env
```

Fill in:

- `EDIS_SITE`: your site address without `https://`, e.g. `203-0-113-10.sslip.io`
- `CORS_ORIGINS`: the same address with `https://`, e.g. `https://203-0-113-10.sslip.io`
- `OPENAI_API_KEY` and `HF_TOKEN`: the same values as in your local `.env`

Save with **Ctrl+O, Enter, Ctrl+X**, then lock the file so only you can read it:

```bash
chmod 600 server.env
```

`server.env` is git-ignored, so it is never committed.

## 7. Start EDIS

```bash
cd ~/edis/deploy
docker compose up -d --build
```

The first build takes several minutes. Then check:

```bash
docker compose ps                 # both containers "running"; edis turns "healthy" after ~30 s
docker compose logs -f caddy      # look for "certificate obtained successfully"; Ctrl+C to stop following
docker compose logs -f edis       # app logs
```

Open **https://203-0-113-10.sslip.io**, sign up and try it.

**Anyone who finds the address can sign up**, and their questions use your OpenAI key. Each account is limited to 30 requests a minute and 100 a day, but there is no limit on the number of accounts. Keep the address to yourself, and keep the OpenAI spending limit on.

## 8. Update to a new version

After pushing changes to GitHub:

```bash
cd ~/edis && git pull
cd deploy && docker compose up -d --build
```

Accounts, knowledge bases and reports are kept: they live in Docker volumes, not in the image.

## 9. Back up your data

On the server:

```bash
cd ~
docker run --rm -v edis_edis-output:/data -v "$PWD":/backup alpine \
  tar czf /backup/edis-output-$(date +%F).tgz -C /data .
```

Then on your Mac, copy it down:

```bash
scp -i ~/Downloads/edis-key.pem ubuntu@203.0.113.10:~/edis-output-*.tgz .
```

## 10. Save credits when you're not using it

- **Stop** the instance (EC2 → Instances → Instance state → **Stop**). Compute charges stop, data is kept. The disk and the Elastic IP still cost a little.
- **Start** it again later; Docker brings EDIS back up automatically.
- To remove everything, **Terminate** the instance and **Release** the Elastic IP. That deletes all data.

## Troubleshooting

| Symptom | Likely cause and fix |
|---|---|
| Browser can't connect | Security group is missing HTTP/HTTPS rules, or the containers aren't running (`docker compose ps`). |
| Caddy logs show certificate errors | `EDIS_SITE` doesn't match the Elastic IP, or port 80 is blocked. Let's Encrypt needs port 80 open to verify. |
| "Use EDIS from the same origin" (403) on login | The app thinks the request came over http while the browser used https. Open the site through Caddy (the `https://` address, not port 8080) and check `FORWARDED_ALLOW_IPS` is still set in `docker-compose.yml`. |
| `edis` container keeps restarting | `docker compose logs edis`. Usually a missing key in `server.env` (e.g. `OPENAI_API_KEY required`). |
| Browser console shows CORS errors | `CORS_ORIGINS` doesn't exactly match the address in the browser, including `https://`. |
| Build stops with "Killed" | Out of memory; check the swap exists (`swapon --show`) and re-run `setup-server.sh`. |
| Testing without HTTPS | Set `EDIS_SITE=:80` and `CORS_ORIGINS=http://203.0.113.10`, then `docker compose up -d`. Login cookies are not marked secure over plain http, so use this only briefly. |
