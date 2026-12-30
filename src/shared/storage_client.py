from functools import lru_cache
import json
import os
from typing import Any, Dict
from azure.identity import DefaultAzureCredential
from azure.storage.blob import BlobServiceClient, ContentSettings


@lru_cache(maxsize=1)
def get_blob_service_client() -> BlobServiceClient:
    blob_endpoint = os.getenv("DATA_STORAGE_BLOB_ENDPOINT")
    if not blob_endpoint:
        raise RuntimeError(
            "Missing required environment variable: DATA_STORAGE_BLOB_ENDPOINT"
        )
    return BlobServiceClient(
        account_url=blob_endpoint, credential=DefaultAzureCredential()
    )


def download_blob_bytes(container_name: str, blob_name: str) -> bytes:
    service_client = get_blob_service_client()
    blob_client = service_client.get_blob_client(container=container_name, blob=blob_name)
    return blob_client.download_blob().readall()


def upload_json_artifact(
    container_name: str,
    blob_name: str,
    data: Any,
    metadata: Dict[str, str] | None = None,
) -> str:
    service_client = get_blob_service_client()
    blob_client = service_client.get_blob_client(container=container_name, blob=blob_name)
    body = json.dumps(data, indent=2).encode("utf-8")
    blob_client.upload_blob(
        body,
        overwrite=True,
        content_settings=ContentSettings(content_type="application/json"),
        metadata=metadata,
    )
    return blob_client.url
