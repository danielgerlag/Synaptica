FROM eclipse-temurin:21-jre-alpine

ARG TLA_VERSION=v1.8.0
RUN mkdir -p /opt/tla && \
    wget -q -O /opt/tla/tla2tools.jar \
      "https://github.com/tlaplus/tlaplus/releases/download/${TLA_VERSION}/tla2tools.jar"

WORKDIR /specs
ENTRYPOINT ["java", "-XX:+UseParallelGC", "-cp", "/opt/tla/tla2tools.jar", "tlc2.TLC", "-cleanup", "-note", "-metadir", "/tmp/tlc-states"]
