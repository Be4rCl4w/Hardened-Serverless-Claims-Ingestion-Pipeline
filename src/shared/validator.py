import math
import re
from typing import Any, Dict, List, Tuple

_CLAIM_ID_RE = re.compile(r"^[A-Za-z0-9_-]{3,64}$")
_POLICY_NUMBER_RE = re.compile(r"^[A-Za-z0-9_-]{3,64}$")


def validate_claim_record(record: Dict[str, Any]) -> Tuple[bool, List[str]]:
    """Validate a single parsed claim dict and return (is_valid, errors)."""
    if not isinstance(record, dict):
        return False, ["INVALID_RECORD_TYPE"]

    errors: List[str] = []

    parse_error = record.get("_parse_error")
    if parse_error:
        errors.append(f"PARSE_ERROR:{parse_error}")
        return False, errors

    claim_id = record.get("claim_id")
    if not isinstance(claim_id, str) or not _CLAIM_ID_RE.match(claim_id.strip()):
        errors.append("MISSING_OR_INVALID_CLAIM_ID")

    policy_number = record.get("policy_number")
    if not isinstance(policy_number, str) or not _POLICY_NUMBER_RE.match(policy_number.strip()):
        errors.append("MISSING_OR_INVALID_POLICY_NUMBER")

    amount = record.get("amount")
    if (
        isinstance(amount, bool)
        or not isinstance(amount, (int, float))
        or not math.isfinite(amount)
        or amount <= 0
    ):
        errors.append("INVALID_OR_NON_POSITIVE_AMOUNT")

    return len(errors) == 0, errors
