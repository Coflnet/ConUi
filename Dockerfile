# syntax=docker/dockerfile:1
#
# Production image for "Relationship Manager" (Coflnet/ConUi): a single ASP.NET Core 10 process
# that serves the compiled Flutter web app from wwwroot and the REST API from the same port. See
# README.md ("Container image and deployment") for how to build and run this locally.

########################################################################################
# Stage: flutter-base - installs the exact Flutter SDK this project is developed with
########################################################################################
FROM debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0 AS flutter-base

# Minimal packages the `flutter` tool itself needs on Linux: git to fetch the SDK (and for
# `flutter --version` afterwards), curl/unzip/xz-utils/ca-certificates for the tool's own
# engine-artifact downloads during `pub get`/`build web`.
RUN apt-get update && apt-get install -y --no-install-recommends \
        git \
        ca-certificates \
        curl \
        unzip \
        xz-utils \
    && rm -rf /var/lib/apt/lists/*

# Verify the release tag against the immutable Flutter framework revision.
ARG FLUTTER_VERSION=3.50.3
ARG FLUTTER_REVISION=493b58a7f990b9f69491a0116208c713946ece77
RUN git clone --branch "${FLUTTER_VERSION}" --depth 1 https://github.com/flutter/flutter.git /opt/flutter \
    && cd /opt/flutter \
    && actual="$(git rev-parse HEAD)" \
    && if [ "$actual" != "${FLUTTER_REVISION}" ]; then \
        echo "Flutter tag ${FLUTTER_VERSION} resolved to commit ${actual}, expected ${FLUTTER_REVISION} - refusing to build with an unexpected SDK." >&2; \
        exit 1; \
    fi \
    && git config --global --add safe.directory /opt/flutter

ENV PATH="/opt/flutter/bin:${PATH}"

# Warm the tool's caches (engine artifacts for web) once, in its own layer, so it isn't repeated
# for every source change below.
RUN flutter config --no-analytics --no-cli-animations \
    && flutter precache --web \
    && flutter doctor -v

########################################################################################
# Stage: web - builds the Flutter web app
########################################################################################
FROM flutter-base AS web
WORKDIR /web

# Dependency resolution cached separately from the source: this layer only invalidates when
# pubspec.yaml/pubspec.lock change.
COPY flutter_app/pubspec.yaml flutter_app/pubspec.lock ./
RUN flutter pub get

COPY flutter_app/ .
# No API base URL is passed: the app is served from the same origin as the API in production, so
# it falls back to relative requests against the origin it was loaded from.
# --no-web-resources-cdn bundles the renderer (canvaskit) into the image instead of loading it
# from a Google server in every user's browser.
RUN flutter build web --release --no-web-resources-cdn

########################################################################################
# Stage: build - restores and publishes the ASP.NET Core backend
########################################################################################
FROM mcr.microsoft.com/dotnet/sdk:10.0@sha256:aff8e56307cc2389d1b07d60a2d9512402361d445be6e24630e1edf89ae50bcd AS build
WORKDIR /src

# Restore cached separately from the source: this layer only invalidates when the csproj changes.
COPY backend/RelationshipManager.Api/RelationshipManager.Api.csproj RelationshipManager.Api/RelationshipManager.Api.csproj
RUN dotnet restore RelationshipManager.Api/RelationshipManager.Api.csproj

COPY backend/RelationshipManager.Api/ RelationshipManager.Api/
RUN dotnet publish RelationshipManager.Api/RelationshipManager.Api.csproj -c Release -o /app/publish --no-restore

########################################################################################
# Stage: backend-test / flutter-test / test - run on pull requests only (see .github/workflows/ci.yml
# and fleet/argo-workflow/CI.md: PRs build the Dockerfile stage named "test" instead of the final
# image). `test` itself does no work beyond depending on both of these, so that a failing
# `dotnet test` or `flutter test` fails `docker build --target test` immediately, while `docker
# build` (no --target, i.e. every production build) never reaches these stages at all because the
# final stage below does not depend on them.
########################################################################################
FROM build AS backend-test
COPY backend/RelationshipManager.sln .
COPY backend/RelationshipManager.Api.Tests/RelationshipManager.Api.Tests.csproj RelationshipManager.Api.Tests/RelationshipManager.Api.Tests.csproj
RUN dotnet restore RelationshipManager.sln
COPY backend/RelationshipManager.Api.Tests/ RelationshipManager.Api.Tests/
RUN dotnet test RelationshipManager.sln -c Release --no-restore --logger "console;verbosity=normal"

FROM flutter-base AS flutter-test
WORKDIR /web
COPY flutter_app/pubspec.yaml flutter_app/pubspec.lock ./
RUN flutter pub get
COPY flutter_app/ .
RUN flutter gen-l10n && flutter test

FROM scratch AS test
COPY --from=backend-test /src/RelationshipManager.Api.Tests/RelationshipManager.Api.Tests.csproj /backend-test.ok
COPY --from=flutter-test /web/pubspec.yaml /flutter-test.ok

########################################################################################
# Final stage - ASP.NET Core 10 runtime + published backend + built web app
#
# Use package-managed Noble until the chiseled .NET 10 base includes the
# patched libc6. Keep the same non-root UID and globalization settings.
FROM mcr.microsoft.com/dotnet/aspnet:10.0-noble@sha256:e4f02c02f087efd118ac2d279306df7ef2c686945dd9e42e53a5666564830cd7 AS final
# CI passes the commit SHA. Refresh runtime packages for each release.
ARG APP_VERSION
RUN sed -i 's|http://|https://|g' /etc/apt/sources.list.d/ubuntu.sources \
    && apt-get update --error-on=any \
    && apt-get upgrade -y \
    && rm -rf /var/lib/apt/lists/*
ENV DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=true
WORKDIR /app

ENV ASPNETCORE_URLS=http://+:8000
EXPOSE 8000

COPY --from=build /app/publish .
COPY --from=web /web/build/web ./wwwroot

USER 1654:1654

ENTRYPOINT ["dotnet", "RelationshipManager.Api.dll"]
