FROM rust:1-bookworm AS profile
WORKDIR /src
COPY rules-profile/ ./
RUN cargo build --release --locked
FROM python:3.12-slim
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt && useradd --uid 10001 --no-create-home runtime && mkdir /data && chown runtime /data
COPY --from=profile /src/target/release/livefire-rules-profile /usr/local/bin/
COPY executor.py server.py jobs.py launch.py authority.py referee.py operator_api.py tool.py simulation.py room_server.py ./
RUN chmod -R a+rX /app
USER runtime
ENV WORKER_DATA=/data PYTHONDONTWRITEBYTECODE=1
EXPOSE 8080 8081
CMD ["python","launch.py"]
