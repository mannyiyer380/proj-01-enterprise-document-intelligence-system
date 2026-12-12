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

> **No AWS account yet, or prefer to click through every piece yourself instead of running the setup script?** See the [Appendix: Doing it all by hand, starting with no AWS account](#appendix-doing-it-all-by-hand-starting-with-no-aws-account) at the end.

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

---

## Appendix: Doing it all by hand, starting with no AWS account

This appendix is for someone starting from nothing who wants to see and click every piece, instead of letting `setup-aws.sh` create it. It follows exactly what this project uses, in the same order as the script. When you're done, the result is identical, and steps 4–8 of this guide apply as normal.

The AWS console changes its layout from time to time, so a button may be worded slightly differently from what's written here. Look for the nearest match.

**Before you start, you need:**

- An email address (or a Google account, if you choose to sign in with Google).
- A phone and a payment card. AWS asks for them to verify you, even on the Free plan.
- A GitHub account, with your own copy of this repository (fork it, or push it to a new repo). Wherever this appendix says `OWNER/REPO`, use yours, e.g. `mannyiyer380/proj-01-enterprise-document-intelligence-system`.
- An **OpenAI API key** (platform.openai.com → API keys) and a **Hugging Face token** (huggingface.co → Settings → Access Tokens, "Read" is enough).
- An authenticator app on your phone (Google Authenticator, 1Password, Authy…) for two-step sign-in.

### A1. Create the AWS account

1. Go to **aws.amazon.com** and choose **Create an AWS account** (or **Sign in → Create a new account**).
2. Sign up with your email and a password, or with **Sign in with Google** if it's offered. This project's account was created with Google sign-in.
3. When asked to choose a plan, pick the **Free plan**. New accounts (since 15 July 2025) get $100 of credits, plus up to $100 more for completing starter tasks. The plan lasts **6 months or until the credits run out**, whichever comes first. After that, AWS closes the account unless you upgrade to a paid plan.
4. Enter your contact details, then a payment card. The card is only for verification while you're on the Free plan.
5. Verify your phone number with the code AWS sends.
6. If asked for a support plan, choose **Basic support (free)**.
7. Sign in to the **AWS Management Console**.

**Check what kind of account you have.** Click your name in the top-right corner:

- **If the menu shows "Free plan status", "Switch project", "Projects" and "Team"** (this project's case), you're in AWS's newer console. Each **project** is its own AWS account inside an AWS Organization that you own. You sign in through your email or Google account, so there's no separate root password to manage.
  - Skip creating an IAM user. The organization's rules block IAM users from signing in to the console, and you don't need one.
  - Turn on **2-step verification** for the Google or email account you sign in with, because that now protects your AWS access.
  - Optional: create a dedicated project for EDIS under **Projects**, so deleting it later removes everything at once.
- **If the menu shows "Account", "Organization", "Service Quotas", "Billing and Cost Management" and "Security credentials"**, you have a classic account, and you're signed in as the **root user**. Protect it:
  1. Account menu → **Security credentials** → **Assign MFA device** → **Authenticator app** → scan the QR code → enter two codes in a row.
  2. **IAM → Users → Create user**, e.g. `admin`. Tick **Provide user access to the AWS Management Console**, choose **I want to create an IAM user**, and set a password. On the permissions step, choose **Attach policies directly** → **AdministratorAccess**. Create the user and save the **console sign-in URL**.
  3. Open the new user → **Security credentials** → **Assign MFA device**, the same way as for root.
  4. Sign out, and from now on sign in as that user with the sign-in URL.

### A2. Protect your wallet

1. **Billing and Cost Management → Budgets → Create budget → Use a template → Monthly cost budget.** Set e.g. `$10` and your email.
2. In OpenAI: **Settings → Limits**, and set a monthly spending limit.

### A3. Pick a region

Choose one region and use it for **everything** below. The region selector is at the top right of the console. This project uses **US East (Ohio) `us-east-2`**.

If your console has no region selector (the newer console can hide it), open **CloudShell** (the `>_` icon) and run `echo $AWS_REGION` to see which region you're in.

Below, `<REGION>` means your region and `<ACCOUNT_ID>` means your 12-digit account number. CloudShell shows it with `aws sts get-caller-identity --query Account --output text`, or the account menu shows it.

### A4. Optional: check the account allows everything

If your account is inside an AWS Organization (the newer console always is), its rules might block some steps. In CloudShell:

```bash
git clone https://github.com/OWNER/REPO.git edis
cd edis/deploy/ecs
bash check-permissions.sh
```

Every line should say **OK**. The check creates nothing that stays.

### A5. ECR repository (where the Docker images are stored)

1. Open **Elastic Container Registry (ECR)** → **Private registry → Repositories → Create repository**.
2. **Repository name:** `edis`. Visibility **Private**. Turn on **Scan on push**. Click **Create**.
3. Open `edis` → **Lifecycle policy** → **Create rule**:
   - **Rule priority:** `1`, **Description:** `Keep the 3 newest images`
   - **Image status:** Any
   - **Match criteria:** Image count more than `3`
   - Click **Save**. Older images are deleted automatically, so storage stays almost free.

### A6. CloudWatch log group (where the container logs go)

1. Open **CloudWatch → Logs → Log groups → Create log group**.
2. **Name:** `/ecs/edis`. **Retention:** 14 days. Click **Create**.

### A7. IAM: the three roles and the GitHub connection

#### A7a. Connect GitHub to AWS (OIDC identity provider)

This lets GitHub Actions sign in to AWS with a signed ID card instead of a stored password.

1. Open **IAM → Identity providers → Add provider**.
2. **Provider type:** OpenID Connect.
3. **Provider URL:** `https://token.actions.githubusercontent.com`
4. **Audience:** `sts.amazonaws.com`
5. Click **Add provider**.

#### A7b. Role `edis-task-execution-role` (used by ECS to start the containers)

1. **IAM → Roles → Create role.**
2. **Trusted entity type:** AWS service. **Use case:** **Elastic Container Service** → **Elastic Container Service Task**. Click **Next**.
3. Tick the policy **AmazonECSTaskExecutionRolePolicy** (lets it pull images and write logs). Click **Next**.
4. **Role name:** `edis-task-execution-role`. Click **Create role**.
5. Open the role → **Add permissions → Create inline policy → JSON**, paste this (fill in `<REGION>` and `<ACCOUNT_ID>`), then name it `read-edis-parameters` and create it:

```json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Action": "ssm:GetParameters",
    "Resource": "arn:aws:ssm:<REGION>:<ACCOUNT_ID>:parameter/edis/*"
  }]
}
```

This lets ECS read the API keys stored under `/edis/`, and nothing else.

#### A7c. Role `edis-ecs-instance-role` (used by the EC2 computer)

1. **IAM → Roles → Create role.**
2. **Trusted entity type:** AWS service. **Use case:** **EC2**. Click **Next**.
3. Tick both policies:
   - **AmazonEC2ContainerServiceforEC2Role**: lets the computer join the ECS cluster.
   - **AmazonSSMManagedInstanceCore**: lets you open a shell on it from the browser (Session Manager), so no SSH key is needed.
4. **Role name:** `edis-ecs-instance-role`. Click **Create role**.

The console automatically creates an **instance profile** with the same name, which is what EC2 uses.

#### A7d. Role `edis-github-deploy` (used by GitHub Actions)

1. **Find your repo's GitHub identity format.** Open this address in your browser, with your own `OWNER/REPO`:
   `https://api.github.com/repos/OWNER/REPO/actions/oidc/customization/sub`
   - If `use_immutable_subject` is `true`, the answer contains a `sub_claim_prefix` such as `repo:mannyiyer380@224665615/proj-01-...@1467496021`. Your identity is that prefix plus `:ref:refs/heads/main`.
   - Otherwise your identity is `repo:OWNER/REPO:ref:refs/heads/main`.

   This project's repo uses the immutable format. Getting this wrong causes the "Not authorized to perform sts:AssumeRoleWithWebIdentity" error.
2. **IAM → Roles → Create role → Trusted entity type: Custom trust policy**, and paste this. Fill in `<ACCOUNT_ID>`; the list includes both formats, so use your prefix in the second line:

```json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": { "Federated": "arn:aws:iam::<ACCOUNT_ID>:oidc-provider/token.actions.githubusercontent.com" },
    "Action": "sts:AssumeRoleWithWebIdentity",
    "Condition": {
      "StringEquals": {
        "token.actions.githubusercontent.com:aud": "sts.amazonaws.com",
        "token.actions.githubusercontent.com:sub": [
          "repo:OWNER/REPO:ref:refs/heads/main",
          "<SUB_CLAIM_PREFIX>:ref:refs/heads/main"
        ]
      }
    }
  }]
}
```

   If your repo doesn't use the immutable format, delete the second `sub` line (and the comma before it).
3. Click **Next**. Skip the permissions page (click **Next** again).
4. **Role name:** `edis-github-deploy`. Click **Create role**.
5. Open the role → **Add permissions → Create inline policy → JSON**, paste this (fill in `<REGION>` and `<ACCOUNT_ID>`), name it `deploy-edis`, and create it:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    { "Effect": "Allow", "Action": "ecr:GetAuthorizationToken", "Resource": "*" },
    { "Effect": "Allow",
      "Action": ["ecr:BatchCheckLayerAvailability", "ecr:InitiateLayerUpload", "ecr:UploadLayerPart",
                 "ecr:CompleteLayerUpload", "ecr:PutImage", "ecr:BatchGetImage"],
      "Resource": "arn:aws:ecr:<REGION>:<ACCOUNT_ID>:repository/edis" },
    { "Effect": "Allow", "Action": ["ecs:RegisterTaskDefinition", "ecs:DescribeTaskDefinition"], "Resource": "*" },
    { "Effect": "Allow", "Action": ["ecs:UpdateService", "ecs:DescribeServices"],
      "Resource": "arn:aws:ecs:<REGION>:<ACCOUNT_ID>:service/edis/edis" },
    { "Effect": "Allow", "Action": "iam:PassRole",
      "Resource": "arn:aws:iam::<ACCOUNT_ID>:role/edis-task-execution-role" }
  ]
}
```

These are only the permissions the deploy workflow needs: push images to `edis`, register task definitions, update the `edis` service, and hand the execution role to ECS.

### A8. Security group (the firewall)

1. Open **EC2 → Network & Security → Security groups → Create security group**.
2. **Name:** `edis-web`. **Description:** `EDIS HTTP and HTTPS`. **VPC:** the default VPC.
3. **Inbound rules → Add rule**, twice:
   - Type **HTTP**, port 80, source **Anywhere-IPv4** (`0.0.0.0/0`)
   - Type **HTTPS**, port 443, source **Anywhere-IPv4** (`0.0.0.0/0`)
4. Leave outbound rules as they are (all traffic allowed). No SSH rule is needed. Click **Create security group**.

### A9. Elastic IP (a fixed address)

1. **EC2 → Network & Security → Elastic IPs → Allocate Elastic IP address → Allocate.**
2. Select it → **Actions → Manage tags**, and add `Name` = `edis` (so it's easy to find; `setup-aws.sh` also looks for this tag).
3. Write down the IP, e.g. `3.128.128.94`. Your **site address** is that IP with dashes plus `.sslip.io`, e.g. `3-128-128-94.sslip.io`. (If you own a domain, point an `A` record at the IP and use that name instead.)

You'll attach the IP to the computer in step A13.

### A10. Settings and API keys (SSM Parameter Store)

Open **Systems Manager → Application Tools → Parameter Store → Create parameter**, and create these four. Use the **Standard** tier, which is free.

| Name | Type | Value |
|---|---|---|
| `/edis/EDIS_SITE` | String | your site address, without `https://` (e.g. `3-128-128-94.sslip.io`) |
| `/edis/CORS_ORIGINS` | String | the same with `https://` (e.g. `https://3-128-128-94.sslip.io`) |
| `/edis/OPENAI_API_KEY` | **SecureString** (KMS key: `alias/aws/ssm`, the default) | your OpenAI key |
| `/edis/HF_TOKEN` | **SecureString** (default key) | your Hugging Face token |

SecureString values are encrypted, and only the `edis-task-execution-role` can read them.

### A11. ECS cluster

1. Open **Elastic Container Service (ECS) → Clusters → Create cluster**.
2. **Cluster name:** `edis`.
3. **Infrastructure:** if the form asks, choose the option that lets you add your **own EC2 instances** later. Don't let the wizard create an Auto Scaling group or Fargate capacity; the instance is launched separately in the next step.
4. Click **Create**.

If the console only offers wizard options that create instances for you, create the cluster from CloudShell instead: `aws ecs create-cluster --cluster-name edis`.

### A12. Launch the EC2 computer

1. **Find the ECS-optimized Amazon Linux 2023 image ID.** In CloudShell:

   ```bash
   aws ssm get-parameter --name /aws/service/ecs/optimized-ami/amazon-linux-2023/recommended/image_id --query Parameter.Value --output text
   ```

   This prints an ID like `ami-06dc58749d5542cf2`. It's different in each region, and AWS updates it regularly.
2. **EC2 → Instances → Launch instances**, then fill in:

| Setting | Value |
|---|---|
| Name | `edis` |
| Application and OS image | **Browse more AMIs**, paste the `ami-...` ID into the search box, then select it (it's under Community AMIs, owner Amazon) |
| Instance type | `t3.small` (check it shows *Free tier eligible*) |
| Key pair | **Proceed without a key pair** (you'll use Session Manager instead of SSH) |
| Network settings → Edit | VPC: default. Auto-assign public IP: Enable. Firewall: **Select existing security group** → `edis-web` |
| Configure storage | `30` GiB, **gp3** |
| Advanced details → IAM instance profile | `edis-ecs-instance-role` |
| Advanced details → Metadata version | **V2 only (token required)** |
| Advanced details → User data | paste the whole content of [deploy/ecs/instance-user-data.sh](../deploy/ecs/instance-user-data.sh) |

3. Click **Launch instance**.

The user data runs once at first boot. It:
- tells the computer to join the cluster named `edis`,
- creates the `/srv/edis/...` folders the containers use (owned by user 1000 for the app), and
- adds 2 GB of swap.

### A13. Attach the Elastic IP

**EC2 → Elastic IPs →** select the `edis` IP **→ Actions → Associate Elastic IP address**. Choose **Instance** → `edis` → **Associate**.

After a minute or two, check **ECS → Clusters → edis → Infrastructure** (or **ECS instances**). It should list **1 container instance**. If it doesn't appear after 5 minutes, check the instance is running and has the `edis-ecs-instance-role` (EC2 → Instances → edis → **Security** tab).

### A14. Register the task definition

1. Open [deploy/ecs/task-definition.json](../deploy/ecs/task-definition.json) and copy it.
2. Replace the placeholders everywhere they appear:
   - `__ACCOUNT_ID__` → your account number
   - `__REGION__` → your region
   - `__IMAGE__` → `<ACCOUNT_ID>.dkr.ecr.<REGION>.amazonaws.com/edis:latest`

   Nothing exists at that image address yet; the first GitHub deploy pushes a real image and registers a new revision that points to it.
3. **ECS → Task definitions → Create new task definition → Create new task definition with JSON**, paste the edited JSON, and click **Create**.

It shows up as `edis:1`.

### A15. Create the ECS service

1. **ECS → Clusters → edis → Services → Create.**
2. Fill in:

| Setting | Value |
|---|---|
| Compute options | **Launch type** → **EC2** |
| Application type | Service |
| Task definition | Family `edis`, latest revision |
| Service name | `edis` |
| Desired tasks | `0`. There's no image yet; the GitHub deploy sets it to 1. |
| Deployment options → Min running tasks % | `0` |
| Deployment options → Max running tasks % | `100` |
| Deployment failure detection | Tick **Use the Amazon ECS deployment circuit breaker** and **Rollback on failures** |
| Load balancing | None |

3. Click **Create**.

Why `0` and `100`: ECS stops the old copy before starting the new one. EDIS must only ever run one copy, and ports 80/443 can only belong to one container at a time.

### A16. Connect GitHub and deploy

Continue with the main guide:

- **Step 4:** add the repository variables `AWS_REGION` = `<REGION>` and `AWS_ROLE_ARN` = `arn:aws:iam::<ACCOUNT_ID>:role/edis-github-deploy`.
- **Step 5:** push to `main`, or use **Actions → Deploy to AWS → Run workflow**.

The first deploy builds the image, pushes it to ECR, registers task definition revision `edis:2` with the real image, and sets the service to 1 copy. After about 10 minutes, open `https://<your site address>` and sign up.

### A17. What you've built (checklist)

| # | Resource | Name |
|---|---|---|
| 1 | ECR repository (keeps 3 images) | `edis` |
| 2 | CloudWatch log group (14 days) | `/ecs/edis` |
| 3 | IAM OIDC identity provider | `token.actions.githubusercontent.com` |
| 4 | IAM role for ECS tasks | `edis-task-execution-role` |
| 5 | IAM role + instance profile for EC2 | `edis-ecs-instance-role` |
| 6 | IAM role for GitHub Actions | `edis-github-deploy` |
| 7 | Security group (80, 443 open) | `edis-web` |
| 8 | Elastic IP | tag `Name=edis` |
| 9 | SSM parameters | `/edis/EDIS_SITE`, `/edis/CORS_ORIGINS`, `/edis/OPENAI_API_KEY`, `/edis/HF_TOKEN` |
| 10 | ECS cluster | `edis` |
| 11 | EC2 instance (t3.small, ECS-optimized AL2023) | `edis` |
| 12 | ECS task definition | `edis` |
| 13 | ECS service (1 copy, stop-before-start, rollback) | `edis` |
| 14 | GitHub repository variables | `AWS_REGION`, `AWS_ROLE_ARN` |

To remove it all later, follow **step 8 → Remove everything**, or delete the whole project if you created a dedicated one.
