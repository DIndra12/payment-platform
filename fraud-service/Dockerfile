# Build from the repository root (the parent pom.xml must be in the build context):
#   docker build -f fraud-service/Dockerfile -t fraud-service .

# Multi-stage build
FROM eclipse-temurin:21-jdk-alpine AS builder
WORKDIR /build

COPY .mvn .mvn
COPY mvnw pom.xml ./
COPY fraud-service/pom.xml fraud-service/pom.xml
RUN ./mvnw -f fraud-service/pom.xml dependency:go-offline -B

COPY fraud-service/src fraud-service/src
RUN ./mvnw -f fraud-service/pom.xml clean package -DskipTests -q

# Runtime stage
FROM eclipse-temurin:21-jre-alpine
WORKDIR /app

COPY --from=builder /build/fraud-service/target/fraud-service*.jar app.jar

HEALTHCHECK --interval=30s --timeout=3s --start-period=10s --retries=3 \
  CMD wget --no-verbose --tries=1 --spider http://localhost:8082/actuator/health || exit 1

RUN addgroup -g 1000 fraud && adduser -D -u 1000 -G fraud fraud
USER fraud

EXPOSE 8082
ENTRYPOINT ["java", "-jar", "app.jar"]
