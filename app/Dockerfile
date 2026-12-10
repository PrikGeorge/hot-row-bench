# syntax=docker/dockerfile:1
# Hot-row bench app: Spring Boot 4.2 on JDK 25. JAVA_TOOL_OPTIONS (G1, heap %) come from compose.

FROM maven:3.9-eclipse-temurin-25 AS build
WORKDIR /src
COPY pom.xml .
# Dependencies in a separate step: a source-only change does not re-download them.
RUN --mount=type=cache,target=/root/.m2 mvn -q -B dependency:go-offline
COPY src ./src
RUN --mount=type=cache,target=/root/.m2 mvn -q -B -DskipTests package \
 && cp target/hot-row-bench-app.jar /app.jar

FROM eclipse-temurin:25-jre-noble
WORKDIR /app
COPY --from=build /app.jar /app/app.jar
EXPOSE 8080
ENTRYPOINT ["java", "-jar", "/app/app.jar"]
