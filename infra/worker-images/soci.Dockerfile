FROM python:3.12.12-slim-bookworm@sha256:2986c55feb36e6cae00fa1fefb454283e4b33f35e75ff8bdd123b134130be301
ADD --checksum=sha256:2ad05a0430042885a7b2ab4a707a85250117dd39f41adc097e83a00a83ae4bc7 https://github.com/awslabs/soci-snapshotter/releases/download/v0.16.1/soci-snapshotter-0.16.1-linux-amd64-static.tar.gz /tmp/soci.tar.gz
RUN tar -xzf /tmp/soci.tar.gz -C /usr/local/bin soci && rm /tmp/soci.tar.gz
ENTRYPOINT ["soci"]
