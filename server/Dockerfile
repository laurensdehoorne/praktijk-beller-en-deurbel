# Praktijk Beller & Deurbel — SIP-server
# Bouwt PJSIP (met de pjsua2 Python-bindings) en draait deurbel_server.py.

ARG PYTHON_IMAGE=python:3.11-slim-bookworm

# ---------------------------------------------------------------------------
# Build: pjproject + pjsua2
# ---------------------------------------------------------------------------
FROM ${PYTHON_IMAGE} AS build
ARG PJSIP_VERSION=2.14.1

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      build-essential swig curl ca-certificates libssl-dev \
 && rm -rf /var/lib/apt/lists/*
RUN pip install --no-cache-dir setuptools

WORKDIR /src
RUN curl -fsSL "https://github.com/pjsip/pjproject/archive/refs/tags/${PJSIP_VERSION}.tar.gz" | tar xz
WORKDIR /src/pjproject-${PJSIP_VERSION}

# Geen audio/video-hardware nodig: we nemen enkel aan en hangen op.
RUN CFLAGS="-fPIC -O2" ./configure \
      --prefix=/usr/local \
      --enable-shared \
      --disable-video \
      --disable-sound \
      --disable-libwebrtc \
      --disable-opencore-amr \
      --disable-sdl \
      --disable-ffmpeg \
      --disable-v4l2 \
      --disable-openh264 \
      --disable-libyuv \
 && make dep \
 && make -j"$(nproc)" \
 && make install \
 && ldconfig

RUN cd pjsip-apps/src/swig/python \
 && make \
 && python setup.py install

# ---------------------------------------------------------------------------
# Runtime
# ---------------------------------------------------------------------------
FROM ${PYTHON_IMAGE}

COPY --from=build /usr/local /usr/local
RUN ldconfig \
 && pip install --no-cache-dir aiohttp==3.10.11 pymssql==2.4.6 tzdata \
 && useradd --system --no-create-home deurbel

WORKDIR /app
COPY deurbel_server.py patient_lookup.py ./

# Faalt de build als pjsua2 niet werkt (geen registratie, enkel de stack).
RUN python deurbel_server.py --self-test

USER deurbel
ENV PYTHONUNBUFFERED=1
EXPOSE 8099 5060/udp

HEALTHCHECK --interval=30s --timeout=5s --start-period=30s --retries=3 \
  CMD python -c "import urllib.request,os; urllib.request.urlopen('http://127.0.0.1:%s/api/health' % os.environ.get('HTTP_PORT','8099'), timeout=4)"

CMD ["python", "deurbel_server.py"]
