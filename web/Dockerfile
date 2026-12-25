FROM alpine:3.20

RUN apk add --no-cache ca-certificates tzdata

WORKDIR /app

COPY fensy-server-linux-amd64 /app/fensy-backend
RUN chmod +x /app/fensy-backend && mkdir -p /app/data

EXPOSE 8090/tcp
EXPOSE 4244/udp

VOLUME ["/app/data"]

HEALTHCHECK --interval=30s --timeout=5s --start-period=5s --retries=3 \
  CMD wget -q --spider http://127.0.0.1:8090/health || exit 1

ENTRYPOINT ["/app/fensy-backend"]
