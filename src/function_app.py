from dataclasses import dataclass
import hashlib
import json
import logging
import os
import re
from typing import Any, Dict, List
import azure.durable_functions as df
import azure.functions as func

from shared.pdf_parser import extract_claims_from_pdf_bytes
from shared.storage_client import download_blob_bytes, upload_json_artifact
from shared.validator import validate_claim_record

app = df.DFApp(http_auth_level=func.AuthLevel.FUNCTION)


@dataclass(frozen=True)
class AppSettings:
    quarantine_container: str
    curated_container: str
    rejected_container: str
    events_queue_name: str
    doc_intel_endpoint: str

    @classmethod
    def load(cls) -> "AppSettings":
        doc_intel_endpoint = os.getenv("DOCUMENT_INTELLIGENCE_ENDPOINT")
        if not doc_intel_endpoint:
            raise RuntimeError(
                "Missing required environment variable:"
                " DOCUMENT_INTELLIGENCE_ENDPOINT"
            )

        return cls(
            quarantine_container=os.getenv("QUARANTINE_CONTAINER", "quarantine"),
            curated_container=os.getenv("CURATED_CONTAINER", "curated"),
            rejected_container=os.getenv("REJECTED_CONTAINER", "rejected"),
            events_queue_name=os.getenv(
                "CLAIMS_EVENTS_QUEUE_NAME", "claims-blob-events"
            ),
            doc_intel_endpoint=doc_intel_endpoint,
        )


def _extract_blob_name_from_subject(subject: str, container: str) -> str:
    marker = f"/containers/{container}/blobs/"
    if marker not in subject:
        raise ValueError(f"Unexpected Event Grid subject: {subject}")
    blob_name = subject.split(marker, 1)[1]
    if not blob_name or ".." in blob_name.split("/"):
        raise ValueError(f"Invalid or unsafe blob name: {blob_name}")
    if not blob_name.lower().endswith(".pdf"):
        raise ValueError(f"Expected a .pdf file in quarantine, got: {blob_name}")
    if blob_name.rsplit("/", 1)[-1].lower() == ".pdf":
        raise ValueError(f"Blob has no file name: {blob_name}")
    return blob_name


def _sanitize_instance_id(raw_key: str) -> str:
    digest = hashlib.sha256(raw_key.encode("utf-8")).hexdigest()[:24]
    slug = re.sub(r"[^A-Za-z0-9_-]", "-", raw_key)[:40]
    return f"claims-{slug}-{digest}"


def _parse_event_grid_queue_message(msg: func.QueueMessage) -> Dict[str, Any]:
    raw_bytes = msg.get_body()
    if not raw_bytes:
        raise ValueError("Empty queue message body")

    decoded = json.loads(raw_bytes.decode("utf-8"))

    # Storage Queue Event Grid deliveries are normally a single-element list,
    # though a bare Event Grid object can also appear in tests.
    if isinstance(decoded, list):
        if not decoded:
            raise ValueError("Empty Event Grid event array in queue message")
        event = decoded[0]
    elif isinstance(decoded, dict):
        event = decoded
    else:
        raise ValueError(f"Unexpected queue payload type: {type(decoded).__name__}")

    if not isinstance(event, dict):
        raise ValueError("Event Grid entry must be a JSON object")

    return event


@app.queue_trigger(
    arg_name="msg",
    queue_name="%CLAIMS_EVENTS_QUEUE_NAME%",
    connection="AzureWebJobsStorage",
)
@app.durable_client_input(client_name="client")
async def fn_queue_starter(
    msg: func.QueueMessage, client: df.DurableOrchestrationClient
) -> None:
    settings = AppSettings.load()
    event = _parse_event_grid_queue_message(msg)

    event_data = event.get("data")
    if not isinstance(event_data, dict):
        event_data = {}

    subject = str(event.get("subject") or "")
    event_id = str(event.get("id") or msg.id or "")
    correlation_id = str(event_data.get("clientRequestId") or event_id)

    blob_name = _extract_blob_name_from_subject(
        subject, settings.quarantine_container
    )
    instance_id = _sanitize_instance_id(
        f"{settings.quarantine_container}/{blob_name}"
    )

    existing = await client.get_status(instance_id)
    if existing and existing.runtime_status in [
        df.OrchestrationRuntimeStatus.Running,
        df.OrchestrationRuntimeStatus.Pending,
        df.OrchestrationRuntimeStatus.Completed,
    ]:
        logging.info(
            "Skipping duplicate ingestion trigger: instance_id=%s status=%s"
            " correlation_id=%s",
            instance_id,
            existing.runtime_status,
            correlation_id,
        )
        return

    payload = {
        "container": settings.quarantine_container,
        "blob_name": blob_name,
        "correlation_id": correlation_id,
    }
    await client.start_new(
        "claims_ingestion_orchestrator",
        instance_id=instance_id,
        client_input=payload,
    )


@app.orchestration_trigger(context_name="context")
def claims_ingestion_orchestrator(context: df.DurableOrchestrationContext):
    input_data: Dict[str, Any] = context.get_input()
    blob_name: str = input_data["blob_name"]
    correlation_id: str = input_data["correlation_id"]

    retry_policy = df.RetryOptions(
        first_retry_interval_in_milliseconds=2000,
        max_number_of_attempts=3,
    )
    retry_policy.backoff_coefficient = 2.0

    records: List[Dict[str, Any]] = yield context.call_activity_with_retry(
        "parse_quarantine_blob",
        retry_policy,
        {"blob_name": blob_name, "correlation_id": correlation_id},
    )

    validation_tasks = [
        context.call_activity_with_retry(
            "validate_claim_item",
            retry_policy,
            {
                "record": record,
                "index": idx,
                "blob_name": blob_name,
                "correlation_id": correlation_id,
            },
        )
        for idx, record in enumerate(records)
    ]

    results: List[Dict[str, Any]] = yield context.task_all(validation_tasks)

    valid_records = [r["record"] for r in results if r["is_valid"]]
    rejected_records = [
        {
            "index": r["index"],
            "errors": r["errors"],
            "record": r["record"],
        }
        for r in results
        if not r["is_valid"]
    ]

    output_summary: Dict[str, Any] = yield context.call_activity_with_retry(
        "write_batch_outputs",
        retry_policy,
        {
            "source_blob_name": blob_name,
            "correlation_id": correlation_id,
            "instance_id": context.instance_id,
            "total_count": len(records),
            "valid_records": valid_records,
            "rejected_records": rejected_records,
        },
    )

    return output_summary


@app.activity_trigger(input_name="payload")
def parse_quarantine_blob(payload: Dict[str, Any]) -> List[Dict[str, Any]]:
    settings = AppSettings.load()
    blob_name = payload["blob_name"]
    correlation_id = payload["correlation_id"]
    pdf_bytes = download_blob_bytes(settings.quarantine_container, blob_name)
    records = extract_claims_from_pdf_bytes(
        pdf_bytes, settings.doc_intel_endpoint
    )
    logging.info(
        "Parsed quarantine PDF: blob_name=%s records=%d correlation_id=%s",
        blob_name,
        len(records),
        correlation_id,
    )
    return records


@app.activity_trigger(input_name="payload")
def validate_claim_item(payload: Dict[str, Any]) -> Dict[str, Any]:
    record = payload["record"]
    is_valid, errors = validate_claim_record(record)
    return {
        "index": payload["index"],
        "is_valid": is_valid,
        "errors": errors,
        "record": record,
    }


@app.activity_trigger(input_name="payload")
def write_batch_outputs(payload: Dict[str, Any]) -> Dict[str, Any]:
    settings = AppSettings.load()
    source_blob_name = payload["source_blob_name"]
    correlation_id = payload["correlation_id"]
    instance_id = payload["instance_id"]
    valid_records = payload["valid_records"]
    rejected_records = payload["rejected_records"]

    base_stem = source_blob_name.rsplit(".", 1)[0]
    metadata = {
        "correlation_id": correlation_id,
        "orchestration_id": instance_id,
        "source_blob": source_blob_name,
    }

    curated_url = None
    if valid_records:
        curated_blob_name = f"{base_stem}-curated-{instance_id}.json"
        curated_url = upload_json_artifact(
            settings.curated_container,
            curated_blob_name,
            {"correlation_id": correlation_id, "claims": valid_records},
            metadata=metadata,
        )

    rejected_url = None
    if rejected_records:
        rejected_blob_name = f"{base_stem}-rejected-{instance_id}.json"
        rejected_url = upload_json_artifact(
            settings.rejected_container,
            rejected_blob_name,
            {"correlation_id": correlation_id, "rejected": rejected_records},
            metadata=metadata,
        )

    return {
        "source_blob_name": source_blob_name,
        "correlation_id": correlation_id,
        "total_count": payload["total_count"],
        "valid_count": len(valid_records),
        "rejected_count": len(rejected_records),
        "curated_blob_url": curated_url,
        "rejected_blob_url": rejected_url,
    }