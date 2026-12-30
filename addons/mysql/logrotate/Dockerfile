ARG BASE_IMAGE=mysql:8.4
FROM ${BASE_IMAGE}
USER 0
RUN microdnf install -y logrotate gzip util-linux && \
    microdnf clean all && \
    for tool in bash mysqladmin timeout flock logrotate gzip; do command -v "$tool" || exit 1; done
USER mysql
ENTRYPOINT ["/bin/bash"]
