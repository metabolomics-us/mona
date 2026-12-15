# MassBank of North America (MoNA)

The MoNA website can be found at https://mona.fiehnlab.ucdavis.edu/ or https://massbank.us/

---

## Table of Contents

1. [Getting Started](#getting-started)
2. [Starting Development](#starting-development)
3. [Architecture & Services](#architecture--services)
4. [Running Tests](#running-tests)
5. [Building Docker Images](#building-docker-images)
6. [Backups](#backups)
7. [Production Deployment](#production-deployment)
8. [Development Notes](#development-notes)

---

## Getting Started

It is highly recommended to use Linux for development (preferably Ubuntu LTS 18.04 or later).

### Prerequisites

| Tool | Version | Notes |
|---|---|---|
| Java (JDK) | 17 | Set as project SDK in IntelliJ |
| Scala | 2.13 | Install via IntelliJ plugin |
| Maven | 3.x | Should come with IntelliJ; requires custom `settings.xml` |
| IntelliJ IDEA | Ultimate | Required for Scala support |
| Angular CLI | 10.2.3 | — |
| NVM | — | Node Version Manager |
| NPM | — | Node Package Manager |
| Docker & Docker Compose | — | — |
| AWS CLI | — | Required for ECR image push/pull |

### Access Requirements

**Private `mona-config` repo**

You'll need a GitHub Personal Access Token with access to the repo (https://github.com/settings/tokens). Then open your `~/.bashrc` and set `GIT_USER` and `GIT_PASS` to your GitHub username and personal access token — this allows the discovery service to work as intended. Tokens expire yearly and will need to be reconfigured each time.

**AWS credentials**

You'll need an AWS account with permissions to push and pull from ECR. Store credentials under `~/.aws/`.

**Maven `settings.xml`**

You'll need a `settings.xml` for your Maven User Settings File — this includes the Nexus profile and all necessary repos for pulling down libraries. Ask a developer on the team for this config and store it under `~/.m2/`.

---

## Starting Development

There are three scripts in the `./scripts/` dir to easily get you started with development:

**1. Start all necessary Docker microservices:**
```bash
./start_docker.sh
```

**2. Start the Angular frontend with live reload at `localhost:9090`:**
```bash
./start_frontend.sh
```

**3. Rebuild and redeploy microservices during dev:**
```bash
./dev_redeploy.sh   # see usage
```

### AWS CloudWatch logging

To use the `awslogs` driver in the Docker Compose files, configure your Docker installation with AWS credentials that have CloudWatch permissions.

For Docker installed with apt:
```bash
sudo systemctl edit docker
```

For Docker installed with snap:
```bash
sudo systemctl edit snap.docker.dockerd.service
```

Then add the credentials:
```ini
[Service]
Environment="AWS_ACCESS_KEY_ID=<id>"
Environment="AWS_SECRET_ACCESS_KEY=<secret>"
```

### Admin diagnostics page (reading CloudWatch logs)

The admin diagnostics page (`webhooks-server`, `/rest/diagnostics/**`) reads error logs from CloudWatch, which needs its own credentials, separate from the Docker daemon credentials above, since those only cover the `awslogs` driver and aren't visible inside any container. Open your `~/.bashrc` or `~/.bash_profile` and set:

```bash
export MONA_AWS_ACCESS_KEY_ID=<id>
export MONA_AWS_SECRET_ACCESS_KEY=<secret>
```

The IAM role requires `logs:FilterLogEvents` and `logs:DescribeLogStreams` on the `mona-logs`/`mona-dev-logs`/`mona-local-logs` groups. The existing "mona-cloudwatch-logger" IAM role has all permissions needed for both the awslogs driver and the diagnostics page. Credentials can be found in the YouTrack knowledgebase.

---

## Architecture & Services

MoNA is a microservices application. All services run as Docker containers.

| Service | ECR image | Port | Notes |
|---|---|---|---|
| proxy | mona-proxy | 8080 | Entry point; also serves the frontend build |
| discovery | mona-discovery | 8761 | Eureka service registry |
| config-server | mona-config | 1111 | Spring Cloud Config; reads from GitHub |
| webhooks | mona-webhooks-server | 4444 | — |
| curationScheduler | mona-curation-scheduler | 5555 | — |
| similarity | mona-similarity | 9999 | — |
| downloader | mona-download-scheduler | 7777 | — |
| postgresql | postgres:13.4 | 5432 | Primary database |
| rabbitmq | rabbitmq:3.10-management | 15672 / 5672 | Management UI / AMQP |
| bootstrap | mona-bootstrap | internal | Data initialization |
| persistence | mona-persistence-server | internal | Core data persistence |
| auth | mona-auth-server | internal | Authentication & token issuance |
| statistics | mona-statistics-server | internal | — |
| curationRunner | mona-curation-runner | internal | — |

> **Frontend changes** only require rebuilding and redeploying the `proxy` image.

> In production, an `nginx` service handles SSL termination on ports 80/443. In dev, `postgresql-hero` (PgHero) is available on port 8081.

---

## Backups

The `./scripts/generate_backup.sh` script is used to generate backups of the postgres database on Gose. It is run monthly with cron. See the script for more details.

---

## Running Tests

**Maven profiles required:** `nexus`, `scala`, `scala-test`

1. Start the test environment:
   ```bash
   ./scripts/start_docker.sh test
   OR
   docker compose -f docker-compose-test.yml up -d
   ```

2. Using the built-in Maven tab in IntelliJ (right-hand side by default), run `mvn clean install` on the `backend` folder.

OR

2. From the terminal, run `mvn clean install -P '!docker'` inside the `backend/` folder. Ensure you are using Java 17.

**Frontend tests:**

1. cd into `./backend/app/server/proxy`
2. nvm use 14.16.1
3. ng test --watch=false --browsers=ChromeHeadless

---

## Building Docker Images

**Maven profiles required:** `nexus`, `scala`, `docker`

The following services can be built into Docker images: `discovery`, `config`, `bootstrap`, `webhooks-server`, `curation-scheduler`, `persistence-server`, `auth-server`, `similarity`, `proxy`, `download-scheduler`, `curation-runner`, and `statistics-server`.

Select the module to build using the folder dropdown in IntelliJ's Maven build wizard.

| Command | What it does |
|---|---|
| `mvn clean install` | Builds a local Docker image tagged `test` (configurable via `<docker.tag>` in root `pom.xml`, or `-Ddocker.tag=<tag>`) |
| `docker push <image_name>:<tag>` | Pushes a single image to ECR |

Ensure you have logged in to the AWS CLI before pushing to ECR.

---

## Production Deployment

MoNA's production instance is hosted on the Gose server using Docker Compose. Ask a team member for access to Gose.

There is a maintenance mode available that can be triggered manually via `./scripts/maintenance_mode.sh on|off|status` (run on Gose). Maintenance mode is enabled automatically by the nginx container when the proxy service is unreachable.

### Deploying with `prod_deploy.sh`

`./scripts/prod_deploy.sh` builds every module from your committed `HEAD` in one Maven run, pushes all 12 service images as `:<commit sha>` and `:prod`, then SSHs to Gose and runs `scripts/prod_pull_restart_images.sh`, which pulls and restarts them with `up -d --no-deps`. Postgres, RabbitMQ and nginx keep running, unlike a full `down`/`up`.

```bash
./scripts/prod_deploy.sh --dry-run          # build plan + read-only check of Gose (ssh, env file, compose file) + ECR login
./scripts/prod_deploy.sh --build-only       # the deploy's exact build, local images only, nothing pushed or deployed
./scripts/prod_deploy.sh                    # build, push, restart all services at this commit
./scripts/prod_deploy.sh --rollback <sha>   # point :prod back at an earlier deploy's images
./scripts/prod_deploy.sh proxy              # partial deploy, only for self-contained changes (warns)
```

All services ship at the same commit by default because they share `core/domain` and the RabbitMQ event formats, so a partial deploy can leave prod running two versions of the same message. Name services only for a change known to be self-contained, such as a frontend-only fix in `proxy`.

It refuses to run with uncommitted changes (a dry run only warns), warns when `HEAD` is not on `origin/master`, and asks for confirmation (`--yes` skips it). Service names are the same keys `dev_redeploy.sh` uses.

### Automatic deploys (Woodpecker CI)

Every push to master deploys to production: the Woodpecker workflow (`.woodpecker.yaml`, at ci.metabolomics.us) runs `prod_deploy.sh --yes` on a CI agent. To push to master without deploying, put `nodeploy` or `nobuild` in the commit message, including merge commits.

A manual run ("Run pipeline" in Woodpecker) works on any branch. Set the variable `DEPLOY_MODE` to check CI without touching production:

| `DEPLOY_MODE` | What it does |
|---|---|
| unset or `deploy` | The real deploy. Refused on any branch but master |
| `build-only` | Builds all 12 images on the agent, nothing pushed, no ssh |
| `dry-run` | Read-only check of Gose over ssh, then the ECR login with the CI keys |
| `test` | `build-only`, then `dry-run` |

**Gose runs its own checkout.** A deploy only pushes images. The pull and restart run from the mona checkout on Gose (`/home/jvogel/mona`), using its copies of `scripts/prod_pull_restart_images.sh`, `scripts/services.sh` and `backend/docker-compose-prod.yml`. After a change to any of those reaches master, run `git pull` in that checkout on Gose before the next deploy, or the old versions are used.

---

## Development Notes

- Make sure the project SDK/JDK is set to Java 17 inside IntelliJ
- Make sure Maven in IntelliJ is using the same project JDK (Java 17)
- Make sure you have added framework support for Scala 2.13 in IntelliJ for the MoNA project
- Branch naming convention: follow YouTrack or GitHub issue numbers (e.g. `FIEHNLAB-3825`)
- If you're having issues pulling packages with Maven, try deleting your `~/.m2/repository/` directory. Ensure you have the correct `settings.xml` in `~/.m2/`. If problems persist, try **File → Invalidate Caches** in IntelliJ.
- The JWT token used for curation expires every 10 years. It can be found in the private `mona-config` repo in `application-prod.yml`. The current one expires May 23rd 2036. Curation will throw a 401 error if the token expires. It is planned to refactor the implementation so that manually refreshing the token is no longer required. If it was not refactored, generate a new token by following the steps below:
```
  # Step 1: Login to get a short-lived token
  TOKEN=$(curl -s -X POST https://mona.fiehnlab.ucdavis.edu/rest/auth/login \
    -H 'Content-Type: application/json' \
    -d '{"emailAddress":"<admin-email>","password":"<admin-password>"}' | python3 -c "import sys,json;
  print(json.load(sys.stdin)['token'])")

  # Step 2: Extend it to a 10-year token (this will print another token, this is the one we need)
  curl -s -X POST https://mona.fiehnlab.ucdavis.edu/rest/auth/extend \
    -H 'Content-Type: application/json' \
    -H "Authorization: Bearer $TOKEN" \
    -d "{\"token\":\"$TOKEN\"}"

  # Step 3: Replace the token in the config file and restart the curationRunner container
```

---

More documentation for team members can be found in the YouTrack Knowledge Base.
