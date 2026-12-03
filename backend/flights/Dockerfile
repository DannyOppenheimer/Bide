FROM python:3.13-alpine
RUN pip install --no-cache-dir "psycopg[binary]==3.2.*" "httpx==0.28.*" "tzdata"
COPY flights.py worker.py /srv/
WORKDIR /srv
USER 1000:1000
CMD ["python", "-u", "/srv/worker.py"]
