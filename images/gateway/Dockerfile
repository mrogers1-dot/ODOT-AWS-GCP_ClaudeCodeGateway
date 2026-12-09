# Gateway image (task 8, design: Container images): distroless's glibc base with the
# claude binary and the RDS CA bundle, following Anthropic's container image requirements.
# build.ps1 verifies the binary against Anthropic's signed release manifest, downloads the
# bundle fresh, and builds from a folder holding only this file and those two. Nothing
# environment-specific goes in the image: the task writes /run/gateway/gateway.yaml at
# start (design D5).
#
# Requirement 8.14: this image installs no packages. Any package added later from a
# language package registry (npm, PyPI, and so on) must be installed through the ODOT
# Socket Firewall, sfw.dot.state.oh.us, following the ODOT Socket package manager standard.

# glibc, no shell, and the nonroot user 65532 that every container in the task runs as.
FROM gcr.io/distroless/cc-debian12:nonroot

# Only root can change the binary. The bundle is copied without --chmod, because
# COPY --chmod would give /etc/claude, which it creates, the file's mode, and without
# the execute bit user 65532 couldn't open the folder.
COPY --chmod=0755 claude /usr/local/bin/claude
COPY rds-global-bundle.pem /etc/claude/rds-global-bundle.pem

# The root filesystem is read-only in the task, so Claude Code's state goes under /tmp,
# the task's writable volume. The gateway reaches RDS over TLS with the RDS CA bundle.
# The task definition sets the same values (design: ECS service and task).
ENV CLAUDE_CONFIG_DIR=/tmp/.claude \
    HOME=/tmp \
    NODE_EXTRA_CA_CERTS=/etc/claude/rds-global-bundle.pem

USER 65532:65532
# The task definition names the entry point too, and passes
# gateway --config /run/gateway/gateway.yaml.
ENTRYPOINT ["/usr/local/bin/claude"]
