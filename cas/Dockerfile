FROM gradle:8.11-jdk21 AS builder
WORKDIR /workspace
COPY settings.gradle gradle.properties build.gradle ./
RUN gradle bootWar --no-daemon

FROM eclipse-temurin:21-jre
WORKDIR /app
COPY --from=builder /workspace/build/libs/cas.war /app/cas.war
EXPOSE 8085
ENTRYPOINT ["java", "-jar", "/app/cas.war"]
