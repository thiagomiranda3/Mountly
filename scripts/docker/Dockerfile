FROM docker.io/library/python:3.13-alpine3.25@sha256:2dafa4c95926379dcc636436837cce19e084c7c42cf65f141e011529febca06e
WORKDIR /app
RUN python -m pip --disable-pip-version-check install --no-cache-dir \
    asyncssh==2.25.0 pyftpdlib==2.2.0 pyOpenSSL==26.5.1
COPY files.py tls_peer.py /app/
USER 65534:65534
ENTRYPOINT ["python", "-B", "-u", "/app/files.py"]
