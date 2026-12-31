FROM docker.io/rclone/rclone:1.76.1@sha256:62dae32d3bf7a5d665b6bdb184ae8a154f94a4ef3481de0172d9f25768166134 AS rclone
FROM docker.io/library/python:3.13-alpine3.25@sha256:2dafa4c95926379dcc636436837cce19e084c7c42cf65f141e011529febca06e AS lab
WORKDIR /app
RUN python -m pip --disable-pip-version-check install --no-cache-dir \
    asyncssh==2.25.0 pyftpdlib==2.2.0 pyOpenSSL==26.5.1
COPY files.py tls_peer.py /app/
USER 65534:65534
ENTRYPOINT ["python", "-B", "-u", "/app/files.py"]

FROM lab AS rclone-ftp
COPY --from=rclone /usr/local/bin/rclone /usr/local/bin/rclone

FROM lab AS proftpd
USER root
RUN apk add --no-cache proftpd=1.3.9g-r1 proftpd-mod_tls=1.3.9g-r1 proftpd-mod_vroot=1.3.9g-r1 openssl
USER 65534:65534

FROM lab AS fixtures
