# One image for the API, the seeder and the load generator (the command differs per service).
FROM python:3.12-slim
ENV PYTHONUNBUFFERED=1 PYTHONDONTWRITEBYTECODE=1
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY shop ./shop
EXPOSE 8000 9100
CMD ["uvicorn", "shop.api:app", "--host", "0.0.0.0", "--port", "8000", "--no-access-log"]
