FROM python:3.12-slim

WORKDIR /app
RUN pip install --no-cache-dir gunicorn==27.0.1 \
    && mkdir -p /app/pace /var/lib/pace \
    && chown 10001:10001 /var/lib/pace
COPY --from=pacecode __init__.py cloud.py cloud_accounts.py cloud_attachments.py cloud_export.py cloud_export_data.py cloud_project_groups.py cloud_schedule.py cloud_sync.py cloud_sync_store.py /app/pace/
COPY backup.py restore.py /app/
USER 10001:10001
ENV PACE_CLOUD_DB=/var/lib/pace/cloud.sqlite3
CMD ["gunicorn", "--bind", "0.0.0.0:8080", "--workers", "1", "--threads", "4", "pace.cloud:create_app()"]
