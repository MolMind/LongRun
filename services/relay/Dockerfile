FROM python:3.12-slim
WORKDIR /app
COPY requirements.txt .
COPY wheelhouse /wheelhouse
RUN if find /wheelhouse -maxdepth 1 -type f -name '*.whl' -print -quit | grep -q .; then \
      pip install --no-cache-dir --no-index --find-links /wheelhouse -r requirements.txt; \
    else \
      pip install --no-cache-dir -r requirements.txt; \
    fi
COPY server.py releases.py distribution.py skins.py skin-admin.html ./
COPY skins ./skins
ENV LONGRUN_SKIN_DIR=/data/skins
VOLUME /data
EXPOSE 8765 8766
ENV LONGRUN_RELAY_DB=/data/relay.sqlite3
CMD ["python", "server.py", "--host", "0.0.0.0", "--port", "8765", "--health-port", "8766"]
