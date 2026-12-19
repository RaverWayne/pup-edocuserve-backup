# Daily MySQL backup job for Railway (runs on a cron schedule, then exits).
# mysql:9 gives us a mysqldump that matches the server version; rclone is a
# single static binary copied from its official image.
FROM rclone/rclone:1.68.2 AS rclone

FROM mysql:9
USER root
RUN microdnf install -y gzip openssl && microdnf clean all
COPY --from=rclone /usr/local/bin/rclone /usr/local/bin/rclone
COPY backup.sh /app/backup.sh
RUN chmod +x /app/backup.sh
ENTRYPOINT ["/bin/bash", "/app/backup.sh"]
CMD []
