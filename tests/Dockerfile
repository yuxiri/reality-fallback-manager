ARG BASE_IMAGE
FROM ${BASE_IMAGE}
ENV DEBIAN_FRONTEND=noninteractive
RUN . /etc/os-release \
    && if [ "$ID:$VERSION_ID" = "debian:11" ]; then \
      printf '%s\n' 'deb [check-valid-until=no] http://archive.debian.org/debian bullseye main' \
        'deb [check-valid-until=no] http://archive.debian.org/debian-security bullseye-security main' > /etc/apt/sources.list; \
    fi \
    && apt-get update -qq \
    && apt-get install -y --no-install-recommends systemd-sysv dbus openssl ca-certificates python3 procps \
    && rm -f /usr/sbin/policy-rc.d \
    && touch /etc/rfm-test-environment
STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
