FROM python:3.12-slim-bookworm

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        openssh-client \
        ca-certificates \
    && rm -rf /var/lib/apt/lists/*

RUN pip install --no-cache-dir "ansible-core==2.20.*"

ENV PYTHONWARNINGS="ignore:DSA is deprecated"
ENV PYTHONUNBUFFERED=1
ENV ANSIBLE_NOCOLOR=1
ENV ANSIBLE_CONFIG=/workspace/ansible/ansible.cfg

WORKDIR /workspace

COPY --chmod=0755 docker-entrypoint.sh /usr/local/bin/gpu-entrypoint
RUN sed -i 's/\r$//' /usr/local/bin/gpu-entrypoint

ENTRYPOINT ["/usr/local/bin/gpu-entrypoint"]
CMD ["bash"]
