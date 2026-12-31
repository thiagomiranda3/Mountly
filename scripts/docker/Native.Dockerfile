FROM scratch AS fixture-arm64
ADD --chmod=0555 --checksum=sha256:1d78b667224d006683d526d334ba9bd6d8014414881b830e4378c3f72694be99 https://github.com/fiddyschmitt/portable-smb-server/releases/download/v0.4.2/portable-smb-server-linux-arm64 /server

FROM scratch AS fixture-amd64
ADD --chmod=0555 --checksum=sha256:81f46a86afd085e1d5dd0b037c29fbfed688c9e420381288b719f050ce4ead18 https://github.com/fiddyschmitt/portable-smb-server/releases/download/v0.4.2/portable-smb-server-linux-x64 /server

FROM fixture-${TARGETARCH} AS fixture
FROM docker.io/library/alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e
COPY --from=fixture /server /usr/bin/portable-smb-server
USER 65534:65534
ENTRYPOINT ["/usr/bin/portable-smb-server"]
