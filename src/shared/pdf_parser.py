import io
import re
from typing import Any, Dict, List, Optional
from azure.ai.documentintelligence import DocumentIntelligenceClient
from azure.ai.documentintelligence.models import AnalyzeResult
from azure.identity import DefaultAzureCredential


def _parse_amount(raw_value: Optional[str]) -> Optional[float]:
    if not raw_value:
        return None
    cleaned = re.sub(r"[^0-9.-]", "", raw_value)
    if not cleaned or cleaned in {"-", "."}:
        return None
    try:
        return float(cleaned)
    except ValueError:
        return None


def _extract_claims_from_lines(lines: List[str]) -> List[Dict[str, Any]]:
    """
    Parses lines formatted like:
      Claim ID: CLM-101 | Policy: POL-500 | Amount: 450.00
    or key-value lines across a block.
    """
    claims: List[Dict[str, Any]] = []
    current: Dict[str, Any] = {}

    claim_re = re.compile(r"claim(?:\s*id)?\s*[:#]\s*([A-Za-z0-9_-]+)", re.IGNORECASE)
    policy_re = re.compile(r"policy(?:\s*(?:no|number|#))?\s*[:#]\s*([A-Za-z0-9_-]+)", re.IGNORECASE)
    amount_re = re.compile(r"(?:amount|total|charge)\s*[:#]\s*([$€£]?\s*-?[0-9,]+(?:\.[0-9]+)?)", re.IGNORECASE)

    def flush_current() -> None:
        if current:
            claims.append(current.copy())
            current.clear()

    for line in lines:
        text = line.strip()
        if not text:
            continue

        c_match = claim_re.search(text)
        p_match = policy_re.search(text)
        a_match = amount_re.search(text)

        # If a new claim ID appears and we already have one in progress, flush first
        if c_match and "claim_id" in current:
            flush_current()

        if c_match:
            current["claim_id"] = c_match.group(1).strip()
        if p_match:
            current["policy_number"] = p_match.group(1).strip()
        if a_match:
            parsed = _parse_amount(a_match.group(1))
            if parsed is not None:
                current["amount"] = parsed

    flush_current()
    return claims


def extract_claims_from_pdf_bytes(pdf_bytes: bytes, endpoint: str) -> List[Dict[str, Any]]:
    if not pdf_bytes.startswith(b"%PDF-"):
        return [{"_parse_error": "NOT_A_VALID_PDF_HEADER"}]

    client = DocumentIntelligenceClient(
        endpoint=endpoint,
        credential=DefaultAzureCredential(),
    )

    poller = client.begin_analyze_document(
        model_id="prebuilt-layout",
        body=io.BytesIO(pdf_bytes),
        content_type="application/pdf",
    )
    result: AnalyzeResult = poller.result()

    lines: List[str] = []
    if result.pages:
        for page in result.pages:
            if page.lines:
                for line in page.lines:
                    if line.content:
                        lines.append(line.content)

    extracted = _extract_claims_from_lines(lines)
    if not extracted:
        return [{"_parse_error": "NO_CLAIM_FIELDS_EXTRACTED", "raw_line_count": len(lines)}]

    return extracted
