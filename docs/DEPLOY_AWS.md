# Deploy EDIS on AWS with ECR, ECS and IAM (Free plan)

EDIS runs on **Amazon ECS** using the **EC2 launch type**: one `t3.small` instance runs one copy of the app. **GitHub Actions** builds the Docker image, pushes it to **Amazon ECR** and tells ECS to run it. **IAM** roles control who may do what, and the API keys live in **SSM Parameter Store**. [Caddy](https://caddyserver.com/) runs next to the app and gets a free HTTPS certificate.

```mermaid
flowchart LR
    Dev["git push to main"] --> CI["GitHub Actions<br/>Python CI"]
    CI -- "tests pass" --> D["Deploy to AWS workflow<br/>signs in via OIDC (IAM role)"]
    D -- "docker push" --> ECR[("ECR<br/>edis images")]
    D -- "new task definition" --> ECS["ECS service 'edis'<br/>1 copy"]
    subgraph EC2["EC2 t3.small (ECS cluster 'edis')"]
        C["caddy container<br/>:80 / :443, HTTPS"] -- "http :8080" --> A["edis container"]
        A --> V[("/srv/edis on the<br/>instance disk")]
    end
    ECS -- "pulls image" --> ECR
    ECS --> EC2
    SSM[("SSM Parameter Store<br/>/edis/* keys")] -. "injected at start" .-> A
    U["Browser"] -- "https" --> C
    A -- "API calls" --> O["OpenAI<br/>Hugging Face"]
```

## What each AWS service does here

| Service | What it does in EDIS |
|---|---|
| **ECR** (Elastic Container Registry) | Private store for the EDIS Docker images. GitHub Actions pushes one per deploy; only the 3 newest are kept. |
| **ECS** (Elastic Container Service) | Runs the containers. The **task definition** ([deploy/ecs/task-definition.json](../deploy/ecs/task-definition.json)) says what to run: the `edis` and `caddy` containers, memory, ports, environment variables, keys and folders. The **service** keeps exactly one copy running and replaces it on each deploy. |
| **EC2** | The `t3.small` machine ECS runs the containers on ("EC2 launch type"). It uses AWS's ECS-optimized Amazon Linux 2023 image. |
| **IAM** (Identity and Access Management) | Three roles, described below. |
| **SSM Parameter Store** | Holds `OPENAI_API_KEY` and `HF_TOKEN` (encrypted), plus the site address. ECS passes them to the containers as environment variables when they start. |
| **CloudWatch Logs** | Container logs, in log group `/ecs/edis`, kept 14 days. |

### The three IAM roles

| Role | Used by | Allowed to |
|---|---|---|
| `edis-github-deploy` | GitHub Actions, through OpenID Connect (OIDC), so no AWS keys are stored in GitHub. Only workflows on this repo's `main` branch can use it. | Push images to the `edis` ECR repository, register task definitions, and update the `edis` service. |
| `edis-task-execution-role` | ECS, when it starts the containers | Pull the image from ECR, write logs, read the `/edis/*` parameters. |
| `edis-ecs-instance-role` | The EC2 instance | Join the ECS cluster. Also allows a browser shell through **Session Manager**, so no SSH key or open SSH port is needed. |

## Why ECS on EC2 instead of Fargate

| EDIS needs | This setup |
|---|---|
| Exactly one running copy, because background-job status lives in memory | ECS service with 1 copy. `minimumHealthyPercent=0` and `maximumPercent=100` make ECS stop the old copy before starting the new one. |
| A disk that survives redeploys | Folders under `/srv/edis` on the instance's disk, mounted into the containers |
| About 2 GB of memory | `t3.small` (2 GB) plus 2 GB of swap |
| HTTPS, so login cookies are secure and the same-origin check passes | Caddy container with a free Let's Encrypt certificate |
| Low cost on the Free plan | No load balancer, EFS or NAT gateway |

The setup taught most often is **Fargate + an Application Load Balancer + EFS**. It uses the same ECR, ECS and IAM ideas, but costs roughly $60–80 a month of credits, against roughly $25–30 for this setup. The load balancer alone is about $16+ a month. Switching later mainly means changing the launch type and adding the load balancer and EFS.

| | Docker Compose on one server | **ECS on EC2 (this guide)** | Fargate + ALB + EFS |
|---|---|---|---|
| AWS services to learn | EC2 | EC2, ECR, ECS, IAM, SSM | ECR, ECS, Fargate, IAM, SSM, ALB, EFS, VPC |
| How a new version goes live | `git pull` and `docker compose up` on the server | Automatic: push to `main` → CI → ECR → ECS | Automatic |
| Approximate cost | $25–30 a month | $25–30 a month | $60–80 a month |

**Cost:** roughly $25–30 a month of credits for the instance, its 30 GB disk and the Elastic IP. ECR storage, Parameter Store (standard parameters) and a small amount of CloudWatch Logs cost cents or nothing. The Free plan gives $100–200 of credits and lasts 6 months. OpenAI usage is billed separately by OpenAI.

**When the Free plan ends**, after 6 months or when the credits run out, AWS closes the account unless you upgrade. The instance and all its data go with it. Back up first (step 7).

---

## Files

| File | Purpose |
|---|---|
| [deploy/ecs/check-permissions.sh](../deploy/ecs/check-permissions.sh) | Optional check, run in CloudShell before setup. Confirms the account allows everything `setup-aws.sh` does, for example in an account inside an AWS Organization whose rules (service control policies) block some actions. Leaves nothing behind. |
| [deploy/ecs/setup-aws.sh](../deploy/ecs/setup-aws.sh) | One-time setup, run in AWS CloudShell. Creates everything below; safe to run again. |
| [deploy/ecs/task-definition.json](../deploy/ecs/task-definition.json) | The ECS task definition. `__ACCOUNT_ID__`, `__REGION__` and `__IMAGE__` are filled in when it is registered. |
| [deploy/ecs/instance-user-data.sh](../deploy/ecs/instance-user-data.sh) | Runs once when the instance first boots: joins the cluster, creates `/srv/edis`, adds swap. |
| [.github/workflows/deploy.yml](../.github/workflows/deploy.yml) | "Deploy to AWS": after CI passes on `main`, builds and pushes the image and updates the ECS service. |

## 1. Set a budget alert (do this first)

1. AWS console → **Billing and Cost Management** → **Budgets** → **Create budget**.
2. Choose **Use a template** → **Monthly cost budget**, set an amount (e.g. `$10`) and your email.

Also set a monthly spending limit in your OpenAI account (**Settings → Limits**).

## 2. Pick a region and open CloudShell

1. In the AWS console, choose a region near you (top right), e.g. **US East (N. Virginia)** `us-east-1`. Everything is created in this region.
2. Open **CloudShell**: the `>_` icon in the top bar. It's a free terminal in the browser, already signed in to your account.

## 3. Run the setup script

In CloudShell:

```bash
git clone https://github.com/mannyiyer380/proj-01-enterprise-document-intelligence-system.git edis
cd edis/deploy/ecs
bash check-permissions.sh     # optional: confirms nothing the setup needs is blocked
bash setup-aws.sh mannyiyer380/proj-01-enterprise-document-intelligence-system
```

If `check-permissions.sh` reports anything as BLOCKED, the account has a rule against it (usually an AWS Organizations service control policy). Fix that before running the setup.

The script prints each step as it goes:

1. ECR repository `edis`
2. CloudWatch log group `/ecs/edis`
3. The three IAM roles, and the GitHub OIDC provider
4. Security group `edis-web` (ports 80 and 443 open; no SSH)
5. An Elastic IP. Your site address is that IP with dashes plus `.sslip.io`, e.g. `203-0-113-10.sslip.io`. [sslip.io](https://sslip.io) is a free service that points that name at your IP, so Caddy can get a certificate without you buying a domain.
6. Parameters `/edis/EDIS_SITE` and `/edis/CORS_ORIGINS`. **It asks you to paste `OPENAI_API_KEY` and `HF_TOKEN`**; typing is hidden. They are stored encrypted as `/edis/OPENAI_API_KEY` and `/edis/HF_TOKEN`.
7. ECS cluster `edis`
8. The `t3.small` instance, with the Elastic IP attached
9. The task definition, and the ECS service `edis` with 0 copies. There's no image to run yet.

At the end it prints two values for GitHub. Keep that output.

To see what was created, open each service in the console: **ECR**, **ECS → Clusters → edis**, **IAM → Roles**, **Systems Manager → Parameter Store**, **EC2 → Instances**.

## 4. Connect GitHub to AWS

1. On GitHub, open your repo → **Settings** → **Secrets and variables** → **Actions** → **Variables** tab → **New repository variable**.
2. Add the two values the script printed:

| Name | Example value |
|---|---|
| `AWS_REGION` | `us-east-1` |
| `AWS_ROLE_ARN` | `arn:aws:iam::123456789012:role/edis-github-deploy` |

These are not secrets: the role can only be used by workflows on this repo's `main` branch.

## 5. Deploy

The deploy workflow only exists on GitHub once it is on `main`, so merge this branch into `main` first. After that, every push to `main` deploys automatically once **Python CI** passes.

To deploy by hand: GitHub → **Actions** → **Deploy to AWS** → **Run workflow** → branch `main`.

The first deploy takes about 10 minutes: building the image, pushing it, then ECS pulling and starting it. Watch it in:

- GitHub → **Actions** → **Deploy to AWS**
- AWS console → **ECS** → **Clusters** → `edis` → **Services** → `edis` → **Deployments** and **Events**
- AWS console → **CloudWatch** → **Log groups** → `/ecs/edis`: the `caddy/...` stream should show "certificate obtained successfully"

Then open **https://203-0-113-10.sslip.io** (your address), sign up and try it.

**Anyone who finds the address can sign up**, and their questions use your OpenAI key. Each account is limited to 30 requests a minute and 100 a day, but there is no limit on the number of accounts. Keep the address to yourself, and keep the OpenAI spending limit on.

## 6. Everyday tasks

| Task | How |
|---|---|
| Release a new version | Push to `main`. CI runs, then **Deploy to AWS**. The site is down for a minute or two while the old copy stops and the new one starts. |
| Read logs | CloudWatch → Log groups → `/ecs/edis` |
| Change an API key | CloudShell: `aws ssm put-parameter --name /edis/OPENAI_API_KEY --type SecureString --overwrite --value 'sk-...'`, then ECS → `edis` service → **Update** → tick **Force new deployment** |
| Open a shell on the instance | EC2 → Instances → `edis` → **Connect** → **Session Manager** → **Connect**. Data is in `/srv/edis/output`. |
| Roll back | ECS → `edis` service → **Update** → choose an earlier task definition revision |

## 7. Back up your data

Accounts, knowledge bases, chats and reports live in `/srv/edis/output` on the instance's disk. Take a snapshot of the disk:

EC2 → **Instances** → `edis` → **Storage** tab → click the volume ID → **Actions** → **Create snapshot**.

Snapshots cost about $0.05 per GB a month and survive the instance being deleted, but not the AWS account being closed.

## 8. Save credits when you're not using it

- **Pause:** ECS → `edis` service → **Update** → **Desired tasks** `0`, then EC2 → Instances → `edis` → **Stop**. The disk and the Elastic IP still cost a little.
- **Resume:** **Start** the instance, wait a minute, then set **Desired tasks** back to `1`.
- **Remove everything** (deletes all data):
  1. In ECS, set the service to `0` and delete it, then delete the cluster.
  2. Terminate the instance, and release the Elastic IP.
  3. Delete the ECR repository, the `/edis/*` parameters, the log group, the `edis-web` security group and the three `edis-*` IAM roles.

## Troubleshooting

| Symptom | Likely cause and fix |
|---|---|
| **Deploy to AWS** is skipped | `AWS_ROLE_ARN` isn't set as a repository *variable* (not a secret), or CI failed. |
| "Not authorized to perform sts:AssumeRoleWithWebIdentity" | The GitHub identity didn't match the `edis-github-deploy` role. Either the workflow ran on a branch other than `main`, or the repo name passed to `setup-aws.sh` was wrong. Re-run the script with the right `owner/repo`. The script allows both GitHub identity formats: the classic `repo:owner/name:...` and the newer immutable `repo:owner@id/name@id:...`, which it looks up from GitHub. |
| ECS event: "unable to place a task… no container instance met all of its requirements" | The instance hasn't joined the cluster yet: ECS → `edis` → **Infrastructure** should list 1 container instance. Wait a few minutes after launch. If it never appears, check the instance is running and has the `edis-ecs-instance-role`. |
| Task stops with "ResourceInitializationError… ssm" | A `/edis/...` parameter is missing. Re-run `setup-aws.sh`. |
| `edis` container keeps restarting | CloudWatch `/ecs/edis`, stream `edis/...`. Usually a missing or wrong key (e.g. `OPENAI_API_KEY required`). |
| Browser can't connect | The task isn't running (ECS → Tasks), or the Elastic IP isn't attached to the instance. |
| Caddy log shows certificate errors | `/edis/EDIS_SITE` doesn't match the Elastic IP, or port 80 is closed. Let's Encrypt needs port 80 to verify. |
| "Use EDIS from the same origin" (403) on login | The app thinks the request came over http while the browser used https. Open the `https://` address, and check `FORWARDED_ALLOW_IPS` is still `*` in the task definition. |
| Browser console shows CORS errors | `/edis/CORS_ORIGINS` doesn't exactly match the address in the browser, including `https://`. |
| `aws ecs wait services-stable` times out in the workflow | The first start can take longer than its 10-minute limit. Check ECS → Deployments: if it finishes, nothing else is needed. |
