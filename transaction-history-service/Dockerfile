# Build from the repository root (the parent pom.xml must be in the build context):
#   docker build -f transaction-history-service/Dockerfile -t transaction-history-service .

# Multi-stage build
FROM eclipse-temurin:21-jdk-alpine AS builder
WORKDIR /build

COPY .mvn .mvn
COPY mvnw pom.xml ./
COPY transaction-history-service/pom.xml transaction-history-service/pom.xml
RUN ./mvnw -f transaction-history-service/pom.xml dependency:go-offline -B

COPY transaction-history-service/src transaction-history-service/src
RUN ./mvnw -f transaction-history-service/pom.xml clean package -DskipTests -q

# Runtime stage
FROM eclipse-temurin:21-jre-alpine
WORKDIR /app

COPY --from=builder /build/transaction-history-service/target/transaction-history-service*.jar app.jar

HEALTHCHECK --interval=30s --timeout=3s --start-period=10s --retries=3 \
  CMD wget --no-verbose --tries=1 --spider http://localhost:8085/actuator/health || exit 1

RUN addgroup -g 1000 txnhist && adduser -D -u 1000 -G txnhist txnhist
USER txnhist

EXPOSE 8085
ENTRYPOINT ["java", "-jar", "app.jar"]
