ARG PYTHON_IMAGE
FROM ${PYTHON_IMAGE}
WORKDIR /app
COPY proxy.py /app/proxy.py
USER 65534:65534
CMD ["python", "-B", "/app/proxy.py"]
