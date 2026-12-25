# syntax=docker/dockerfile:1
#
# Home Assistant Core - unofficial ARMv7 (32-bit) build
# HA dropped official armv7 images after 2025.11.3. This rebuilds the image
# from prebuilt armv7 wheels only (PyPI manylinux + community glibc index).
#
# Copyright (C) 2026 Andrew Youll
#
# This is the FAST half. It builds FROM ha-armv7-base (Python 3.14 + toolchain),
# which contains everything version-independent. A Home Assistant version bump
# only rebuilds the layers below. Build the base once:
#   docker buildx build --platform linux/arm/v7 -f Dockerfile.base \
#     --build-arg BUILD_JOBS=8 -t ha-armv7-base:1 --load .
#
ARG BASE=ghcr.io/jeynek/ha-armv7-base:1
FROM ${BASE}

# Prebuilt armv7 (glibc) wheels: PyPI is the main index; this community
# index (antonypauly/HADependencies) carries the packages PyPI does not
# build for armv7/cp314. Also used by HA at runtime for dep installs.
ENV PIP_EXTRA_INDEX_URL=https://antonypauly.github.io/HADependencies/simple/

ARG BUILD_JOBS=1

# HA_VERSION is the first thing that changes per build, so everything below this
# line rebuilds on a version bump - and nothing above it (all in the base image)
# does.
ARG HA_VERSION=2026.12.2

# Wheels-only: every package MUST come from a prebuilt armv7 wheel (PyPI
# manylinux + the community index above). --only-binary makes the build
# fail loudly instead of silently compiling from source under emulation.
RUN pip install --only-binary=:all: "homeassistant==${HA_VERSION}"

# --- integration requirements -------------------------------------------------
# pip install homeassistant gives you ONLY the core framework. Integrations
# declare their deps in manifest.json (hass_frontend, haffmpeg, async_upnp_client
# ...). The official image pre-installs these; we must too, or HA boots with a
# broken frontend. Doing it at build time also means the Pi never has to compile
# anything at runtime - which matters a lot on a 1 GB board.
#
# Override to add integrations you use, e.g.:
#   --build-arg INTEGRATIONS="default_config met radio_browser zha"
# When empty, the integration list is read from integrations.txt next to this
# Dockerfile. Pass --build-arg INTEGRATIONS="..." to override.
ARG INTEGRATIONS=""

# Version pins lifted from the OFFICIAL arm64 image (`pip freeze`). Used purely
# as a constraints file - no arm64 binaries are used, everything still compiles
# from source for armv7. This just guarantees we install the exact versions HA
# ships, instead of whatever pip happens to resolve.
#   docker run --rm --platform linux/arm64 --entrypoint python \
#     ghcr.io/home-assistant/home-assistant:${HA_VERSION} -m pip freeze > official-${HA_VERSION}.txt
ARG CONSTRAINTS=official-2026.12.2.txt
COPY ${CONSTRAINTS} /tmp/constraints.raw.txt
COPY integrations.txt /tmp/integrations.txt
COPY custom-requirements.txt /tmp/custom-requirements.txt

# pip rejects a constraints file containing editable/VCS/URL requirements:
#     ERROR: Editable requirements are not allowed as constraints
# pip freeze emits those for anything installed with -e or from a direct URL, so
# keep only plain name==version pins.
RUN grep -E '^[A-Za-z0-9][A-Za-z0-9._-]*==[A-Za-z0-9][A-Za-z0-9._+-]*$' \
      /tmp/constraints.raw.txt > /tmp/constraints.txt \
 && echo "constraints: $(wc -l < /tmp/constraints.txt) pins kept, \
$(( $(wc -l < /tmp/constraints.raw.txt) - $(wc -l < /tmp/constraints.txt) )) dropped"

COPY resolve_reqs.py /tmp/resolve_reqs.py
RUN INTEGRATIONS="${INTEGRATIONS:-$(grep -vE '^[[:space:]]*(#|$)' /tmp/integrations.txt | tr '\n' ' ')}" \
 && echo "--- integrations ---" && echo "$INTEGRATIONS" \
 && python /tmp/resolve_reqs.py $INTEGRATIONS > /tmp/reqs.txt \
 && echo "--- resolved requirements ---" && cat /tmp/reqs.txt \
 && ( pip install --only-binary=:all: -r /tmp/reqs.txt -c /tmp/constraints.txt \
      || ( echo "!!! batch install failed - retrying package-by-package" \
           && while read -r req; do \
                [ -z "$req" ] && continue; \
                pip install --only-binary=:all: "$req" -c /tmp/constraints.txt \
                  || echo "$req" >> /etc/ha-armv7-failed-requirements.txt; \
              done < /tmp/reqs.txt ) ) \
 && if [ -f /etc/ha-armv7-failed-requirements.txt ]; then \
      echo "!!! these requirements did NOT install on armv7:"; \
      cat /etc/ha-armv7-failed-requirements.txt; \
    fi

# --- custom_components requirements ------------------------------------------
# Requirements of the custom components kept in /config/custom_components on the
# target instance (HACS, localtuya, miio2, sonoff, viomi_vacuum_v8,
# xiaomi_cloud_map_extractor). Pre-installing them means the Pi never compiles
# native dependencies at runtime. miio2/viomi require construct>=2.10.70, so
# override the official 2.10.68 pin for this step.
RUN sed -i -E 's/^construct==.*/construct==2.10.70/' /tmp/constraints.txt \
 && echo "--- custom requirements ---" && cat /tmp/custom-requirements.txt \
 && pip install --only-binary=:all: -r /tmp/custom-requirements.txt -c /tmp/constraints.txt

# --- PyAV (av) --------------------------------------------------------------
# av==19.0.2 (HA 2026.12.2 pin) ships a PyPI manylinux armv7l wheel
# with bundled FFmpeg libraries, so it arrives with the batch install
# above. No source build / patch step needed (the old av-17.0.1
# Cython patch is obsolete). Import is hard-checked in the
# verification step at the end of this Dockerfile.

# --- C++ voice extensions ------------------------------------------------------
# pymicro-vad / pyspeex-noise now come from prebuilt wheels (community
# index) that link libstdc++ correctly - the old source-relink step
# is gone. MicroVad() construction is exercised in verification.

# --- pyatv / Apple TV ---------------------------------------------------------
# pyatv is pure Python and miniaudio has a PyPI manylinux armv7l wheel,
# so a plain binary install works (the ancient cffi pin problem is
# gone with the wheel). Non-fatal: logged, hard-checked later only
# if apple_tv is actually installed via the batch.
RUN pip install --only-binary=:all: "cffi>=1.17.1" -c /tmp/constraints.txt \
 && pip install --only-binary=:all: "pyatv==0.18.0" -c /tmp/constraints.txt \
 && python -c "import pyatv, miniaudio; from importlib.metadata import version; print('pyatv', version('pyatv'), '/ miniaudio', version('miniaudio'))" \
      || echo "pyatv/miniaudio" >> /etc/ha-armv7-failed-requirements.txt

# --- bleak-smlight (Bluetooth scanner backend) --------------------------------
# bleak-smlight==1.1.0 has a prebuilt wheel in the community index and
# arrives as a transitive dep of bluetooth-adapters in the batch
# install. Hard-checked in the verification step below.


# --- auth MFA modules ---------------------------------------------------------
# TOTP MFA requirements live in homeassistant/auth/mfa_modules/totp.py, NOT in
# any manifest.json, so resolve_reqs.py can't find them. HA installs them at
# runtime the first time an MFA-enabled account logs in. That runtime install
# fails on proot/Android (Termux), where /config can't do atomic rename:
#     Could not persist temporary file /config/.cache/uv/... : Operation not permitted
# Baking them in means HA never tries to install anything at runtime.
RUN pip install --only-binary=:all: pyotp==2.10.0 PyQRCode==1.2.1 -c /tmp/constraints.txt

# --- go2rtc -------------------------------------------------------------------
# HA's go2rtc integration shells out to a go2rtc binary that the official image
# bundles: "ERROR ... Could not find go2rtc docker binary". Upstream ships a
# 32-bit ARM build, so grab it.
RUN curl -fsSL -o /usr/local/bin/go2rtc \
      "https://github.com/AlexxIT/go2rtc/releases/latest/download/go2rtc_linux_arm" \
 && chmod +x /usr/local/bin/go2rtc \
 && /usr/local/bin/go2rtc --version || echo "!!! go2rtc unavailable - camera WebRTC will be degraded"

# --- verify the image before publishing ---------------------------------------
RUN python - <<'PY'
from importlib.metadata import version, PackageNotFoundError
from homeassistant.const import __version__
import av  # noqa: F401
import orjson  # noqa: F401
from pymicro_vad import MicroVad

MicroVad()
checks = [
    "homeassistant", "av", "orjson", "meteorjson", "meteorjson-orjson",
    "aiogithubapi", "construct", "python-miio", "pycryptodome", "pybase64",
    "pillow", "bleak-smlight", "pyatv", "miniaudio", "vacuum-map-parser-base", "vacuum-map-parser-roborock",
    "vacuum-map-parser-viomi", "vacuum-map-parser-roidmi",
    "vacuum-map-parser-dreame", "vacuum-map-parser-ijai",
    "vacuum-map-parser-xiaomi", "paho-mqtt", "go2rtc-client",
]
missing = []
for pkg in checks:
    try:
        print(f"{pkg}=={version(pkg)}")
    except PackageNotFoundError:
        missing.append(pkg)
if missing:
    raise SystemExit("MISSING PACKAGES: " + ", ".join(missing))
print("HA", __version__, "verification OK")
PY

LABEL org.opencontainers.image.title="home-assistant-armv7" \
      org.opencontainers.image.description="Unofficial ARMv7 build of Home Assistant Core" \
      org.opencontainers.image.version="${HA_VERSION}" \
      io.hass.type="homeassistant" \
      io.hass.arch="armv7" \
      io.hass.version="${HA_VERSION}" \
      io.hass.machine="raspberrypi3" \
      io.hass.name="Home Assistant" \
      io.hass.url="https://www.home-assistant.io/"

VOLUME /config
EXPOSE 8123

# Protocol-agnostic healthcheck. HA serves HTTPS on 8123 when `http:` has an
# ssl_certificate (e.g. DuckDNS certs), and plain HTTP otherwise - so a fixed
# http:// check fails on SSL setups. Try HTTPS (-k: 127.0.0.1 won't match the
# cert name) then fall back to HTTP. --start-period is generous because first
# boot on armv7 (and HACS dependency compiles) can take a long time.
HEALTHCHECK --interval=60s --timeout=10s --start-period=20m --retries=3 \
  CMD curl -fsSk https://127.0.0.1:8123/manifest.json \
   || curl -fsS  http://127.0.0.1:8123/manifest.json \
   || exit 1

CMD ["python", "-m", "homeassistant", "--config", "/config"]
