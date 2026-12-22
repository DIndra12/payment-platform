# Build from the repository root (the parent pom.xml must be in the build context):
#   docker build -f account-service/Dockerfile -t account-service .

# Multi-stage build
FROM eclipse-temurin:21-jdk-alpine AS builder
WORKDIR /build

COPY .mvn .mvn
COPY mvnw pom.xml ./
COPY account-service/pom.xml account-service/pom.xml
RUN ./mvnw -f account-service/pom.xml dependency:go-offline -B

COPY account-service/src account-service/src
RUN ./mvnw -f account-service/pom.xml clean package -DskipTests -q

# Runtime stage
FROM eclipse-temurin:21-jre-alpine
WORKDIR /app

COPY --from=builder /build/account-service/target/account-service*.jar app.jar

HEALTHCHECK --interval=30s --timeout=3s --start-period=10s --retries=3 \
  CMD wget --no-verbose --tries=1 --spider http://localhost:8081/actuator/health || exit 1

RUN addgroup -g 1000 account && adduser -D -u 1000 -G account account
USER account

EXPOSE 8081
ENTRYPOINT ["java", "-jar", "app.jar"]
