# Shared service maps for the MoNA build and deploy scripts
# Sourced by dev_redeploy.sh, prod_deploy.sh and prod_pull_restart_images.sh, so every script agrees on
# which service keys exist and what their module, image and compose names are

# Maven module paths, relative to backend/
declare -A MODULE_PATHS=(
  [persistence]="core/rest/persistence-server"
  [auth]="core/rest/auth-server"
  [proxy]="app/server/proxy"
  [discovery]="core/discovery"
  [config]="core/config"
  [bootstrap]="core/bootstrap"
  [webhooks]="services/webhooks-server"
  [statistics]="services/statistics-server"
  [similarity]="services/similarity"
  [downloader]="services/download-scheduler"
  [curation-runner]="services/curation-runner"
  [curation-scheduler]="services/curation-scheduler"
)

# Docker image names: public.ecr.aws/fiehnlab/mona-{artifactId}:<tag>
declare -A IMAGE_NAMES=(
  [persistence]="public.ecr.aws/fiehnlab/mona-persistence-server"
  [auth]="public.ecr.aws/fiehnlab/mona-auth-server"
  [proxy]="public.ecr.aws/fiehnlab/mona-proxy"
  [discovery]="public.ecr.aws/fiehnlab/mona-discovery"
  [config]="public.ecr.aws/fiehnlab/mona-config"
  [bootstrap]="public.ecr.aws/fiehnlab/mona-bootstrap"
  [webhooks]="public.ecr.aws/fiehnlab/mona-webhooks-server"
  [statistics]="public.ecr.aws/fiehnlab/mona-statistics-server"
  [similarity]="public.ecr.aws/fiehnlab/mona-similarity"
  [downloader]="public.ecr.aws/fiehnlab/mona-download-scheduler"
  [curation-runner]="public.ecr.aws/fiehnlab/mona-curation-runner"
  [curation-scheduler]="public.ecr.aws/fiehnlab/mona-curation-scheduler"
)

# Compose service names (mostly match, but a few differ)
declare -A COMPOSE_NAMES=(
  [persistence]="persistence"
  [auth]="auth"
  [proxy]="proxy"
  [discovery]="discovery"
  [config]="config-server"
  [bootstrap]="bootstrap"
  [webhooks]="webhooks"
  [statistics]="statistics"
  [similarity]="similarity"
  [downloader]="downloader"
  [curation-runner]="curationRunner"
  [curation-scheduler]="curationScheduler"
)
