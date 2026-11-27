# check=skip=InvalidDefaultArgInFrom
# (The directive above must be the first line. AWS_CLI_IMAGE_TAG has no default because
# config/settings.yaml is its only source; build.ps1 and the tests always pass it.)
#
# Token-refresher image: the AWS CLI image plus shell scripts. Each task runs it
# twice: as config-init (command write-config) and as token-refresher (command refresh,
# health check healthcheck). See the design's Container images section.
#
# Requirement 8.14: this image installs no packages. Any package added later from a
# language package registry (npm, PyPI, and so on) must be installed through the ODOT
# Socket Firewall, sfw.dot.state.oh.us, following the ODOT Socket package manager standard.

# Pinned in config/settings.yaml (images.aws_cli_image_tag); build.ps1 passes it.
ARG AWS_CLI_IMAGE_TAG
FROM public.ecr.aws/aws-cli/aws-cli:${AWS_CLI_IMAGE_TAG}

# All three containers in a task run as this user. It's distroless's nonroot user, so a
# gateway image built on distroless matches.
ARG UID=65532

# Fargate gives each task volume the ownership of the matching directory in the first
# image that mounts it, so /run/gateway and /run/gcp decide who can write the shared
# files. The library directory is made here, not by COPY: COPY --chmod would give the
# directory the file's mode, and without the execute bit no one but root could read it.
RUN mkdir -p /run/gateway /run/gcp /usr/local/lib/token-refresher \
 && chown "${UID}:${UID}" /run/gateway /run/gcp \
 && chmod 0750 /run/gateway /run/gcp

COPY --chmod=0644 common.sh /usr/local/lib/token-refresher/common.sh
COPY --chmod=0755 write-config.sh /usr/local/bin/write-config
COPY --chmod=0755 refresh-token.sh /usr/local/bin/refresh
COPY --chmod=0755 healthcheck.sh /usr/local/bin/healthcheck

USER ${UID}:${UID}
# The base image's entrypoint is aws; the task definition names the command instead.
ENTRYPOINT []
CMD ["refresh"]
