FROM quay.io/fedora/fedora-minimal:45

WORKDIR /app
COPY server.py index.html ./
RUN dnf -y install --setopt=install_weak_deps=False python3 \
    && dnf clean all
ENV PYTHONDONTWRITEBYTECODE=1
EXPOSE 8080
CMD ["python3", "server.py"]
