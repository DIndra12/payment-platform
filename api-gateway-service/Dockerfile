# Build from the repository root (the parent pom.xml must be in the build context):
#   docker build -f api-gateway-service/Dockerfile -t api-gateway-service .

# Multi-stage build
FROM eclipse-temurin:21-jdk-alpine AS builder
WORKDIR /build

COPY .mvn .mvn
COPY mvnw pom.xml ./
COPY api-gateway-service/pom.xml api-gateway-service/pom.xml
RUN ./mvnw -f api-gateway-service/pom.xml dependency:go-offline -B

COPY api-gateway-service/src api-gateway-service/src
RUN ./mvnw -f api-gateway-service/pom.xml clean package -DskipTests -q

# Runtime stage
FROM eclipse-temurin:21-jre-alpine
WORKDIR /app

COPY --from=builder /build/api-gateway-service/target/api-gateway-service*.jar app.jar

HEALTHCHECK --interval=30s --timeout=3s --start-period=10s --retries=3 \
  CMD wget --no-verbose --tries=1 --spider http://localhost:8080/actuator/health || exit 1

RUN addgroup -g 1000 gateway && adduser -D -u 1000 -G gateway gateway
USER gateway

EXPOSE 8080
ENTRYPOINT ["java", "-jar", "app.jar"]
