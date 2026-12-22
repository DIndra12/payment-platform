# Build from the repository root (the parent pom.xml must be in the build context):
#   docker build -f notification-service/Dockerfile -t notification-service .

# Multi-stage build
FROM eclipse-temurin:21-jdk-alpine AS builder
WORKDIR /build

COPY .mvn .mvn
COPY mvnw pom.xml ./
COPY notification-service/pom.xml notification-service/pom.xml
RUN ./mvnw -f notification-service/pom.xml dependency:go-offline -B

COPY notification-service/src notification-service/src
RUN ./mvnw -f notification-service/pom.xml clean package -DskipTests -q

# Runtime stage
FROM eclipse-temurin:21-jre-alpine
WORKDIR /app

COPY --from=builder /build/notification-service/target/notification-service*.jar app.jar

HEALTHCHECK --interval=30s --timeout=3s --start-period=10s --retries=3 \
  CMD wget --no-verbose --tries=1 --spider http://localhost:8084/actuator/health || exit 1

RUN addgroup -g 1000 notif && adduser -D -u 1000 -G notif notif
USER notif

EXPOSE 8084
ENTRYPOINT ["java", "-jar", "app.jar"]
