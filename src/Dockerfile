FROM mcr.microsoft.com/azure-functions/python:4-python3.12

ENV AzureWebJobsScriptRoot=/home/site/wwwroot \
    AzureFunctionsJobHost__Logging__Console__IsEnabled=true \
    FUNCTIONS_WORKER_RUNTIME=python \
    PYTHONPATH=/home/site/wwwroot \
    PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1 \
    PIP_PROGRESS_BAR=off

WORKDIR /home/site/wwwroot

COPY requirements.txt /tmp/requirements.txt
RUN pip install --no-deps --require-hashes -r /tmp/requirements.txt \
    && rm -f /tmp/requirements.txt

COPY --chown=root:root . /home/site/wwwroot/
RUN rm -f /home/site/wwwroot/requirements.txt /home/site/wwwroot/Dockerfile


# Fail the build early if shared modules or function_app have syntax/import errors.
RUN DOCUMENT_INTELLIGENCE_ENDPOINT="https://azure.com" \
    DATA_STORAGE_BLOB_ENDPOINT="https://windows.net" \
    KEY_VAULT_URI="https://azure.net" \
    QUARANTINE_CONTAINER="quarantine" \
    CURATED_CONTAINER="curated" \
    REJECTED_CONTAINER="rejected" \
    python -c "import function_app, shared.validator, shared.storage_client, shared.pdf_parser; print('Imports OK')"

# Listen on an unprivileged port and run as a non-root user
ENV ASPNETCORE_URLS=http://+:8080

RUN groupadd --system funcuser \
    && useradd --system --gid funcuser --create-home --home-dir /home/funcuser funcuser \
    && chown -R funcuser:funcuser /azure-functions-host

ENV HOME=/home/funcuser
EXPOSE 8080
USER funcuser