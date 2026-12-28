FROM public.ecr.aws/docker/library/python:3.13-slim

# Amazon's CA bundle, used to verify the TLS connection to RDS.
ADD --chmod=644 https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem /etc/ssl/rds.pem

WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY app.py write_secret.py ./

ENV PYTHONUNBUFFERED=1 PYTHONDONTWRITEBYTECODE=1 DB_SSL_CA=/etc/ssl/rds.pem
USER 10001
EXPOSE 8080
CMD ["python", "app.py"]
