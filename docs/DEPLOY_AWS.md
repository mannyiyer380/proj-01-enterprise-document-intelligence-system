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
