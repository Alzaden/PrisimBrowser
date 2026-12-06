FROM python:3.11-slim

RUN apt-get update && apt-get install -y --no-install-recommends \
    curl \
    ca-certificates \
    && rm -rf /var/lib/apt/lists/*

# Create non-root user (required by Hugging Face Spaces)
RUN useradd -m -u 1000 user
USER user
ENV HOME=/home/user \
    PATH="/home/user/.local/bin:${PATH}" \
    PORT=7860

WORKDIR /home/user/app

COPY --chown=user:user ag_bridge.py /home/user/app/ag_bridge.py

EXPOSE 7860

CMD ["python3", "ag_bridge.py"]
