FROM python:3.13-alpine
RUN pip install --no-cache-dir "psycopg[binary]==3.2.*" "httpx[http2]==0.28.*" "pyjwt[crypto]==2.10.*"
COPY worker.py /srv/worker.py
USER 1000:1000
CMD ["python", "-u", "/srv/worker.py"]
