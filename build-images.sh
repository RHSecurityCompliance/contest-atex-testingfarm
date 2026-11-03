#!/bin/bash

set -e -x

cat > Containerfile <<'EOF'
ARG BASE_IMAGE
FROM $BASE_IMAGE

# these need to be after the FROM above
ARG CONTENT_TO
ARG PACKAGES

# use reliable CentOS Stream mirrors
COPY centos-primary-mirror.sh /root/
RUN /root/centos-primary-mirror.sh
RUN dnf clean all

# install @core and Contest requirements
RUN dnf install -y --skip-broken --allowerasing \
  --setopt=install_weak_deps=False \
  --setopt=max_parallel_downloads=20 \
  @core python3 rsync git-core systemd dbus-broker $PACKAGES

# upgrade to latest packages (from what was already installed)
RUN dnf upgrade -y --skip-broken
RUN dnf clean packages

# from ATEX:
#
# on RHEL-8 (systemd 239), systemd sends out SIGTERM to all processes
# on reboot, but then waits for SIGCHLD, which does not arrive from
# non-children ... and since we use 'crun exec' in .cmd(), the exec'd
# process is never collected by PID 1 (systemd-shutdown), waiting for the
# 90sec for SIGKILL broadcast - over the 60sec of _wait_for_systemd()
# in SystemdPodmanConnection, ... so reduce the SIGKILL timer to 30sec
RUN mkdir -p /etc/systemd/system.conf.d && printf '[Manager]\nDefaultTimeoutStopSec=30s\n' > /etc/systemd/system.conf.d/container.conf

# copy built content over
COPY --from=content_from / $CONTENT_TO/
EOF

# build all stream images in parallel
trap 'kill $(jobs -p) 2>/dev/null || true; wait' EXIT
declare -A pids
for var in "${!CONTENT_DIR_@}"; do
  stream="${var#CONTENT_DIR_}"
  base_image="quay.io/centos/centos:stream$stream"
  content_dir=${!var}

  # all packages useful to Contest tests
  contest_packages=$(
    atex fmf \
      --root "$CONTEST_DIR" \
      -c arch=$(uname -m) -c distro="centos-stream-$stream" \
      --plan /plans/stabilization \
      requires
  )

  podman image build \
    -t "cs$stream" \
    --squash-all \
    --build-arg BASE_IMAGE="$base_image" \
    --build-context "content_from=$content_dir" \
    --build-arg CONTENT_TO="$CONTENT_IN_IMAGE" \
    --build-arg PACKAGES="$contest_packages" \
    -f Containerfile . \
    &> "/tmp/podman-build-cs${stream}.log" &
  pids[$!]="cs$stream"
done

failed=
while [[ ${#pids[@]} -gt 0 ]]; do
  if ! wait -fn -p pid; then
    failed=1
    name=${pids[$pid]}
    echo "error: '$name' image build failed:"
    grep -H '' "/tmp/podman-build-${name}.log"
  fi
  unset "pids[$pid]"
done
trap - EXIT

if [[ $failed ]]; then
  exit 1
fi

# create the containers user (needed for libsubid lookup in Podman 6+)
if ! id containers &>/dev/null; then
  useradd --system --no-create-home --shell /usr/sbin/nologin containers
fi
# necessary for rootful --userns=auto
sed -i '/^containers:/d' /etc/subuid /etc/subgid
echo "containers:2147483647:2147483648" >> /etc/subuid
echo "containers:2147483647:2147483648" >> /etc/subgid

# needed because the default is extremely low (128) and shared across ALL
# containers (children of the init user ns) - with one systemd taking up
# ~15-20 inotify instances, we wouldn't be able to run more than ~8 namespaces
sysctl -w fs.inotify.max_user_instances=65536
