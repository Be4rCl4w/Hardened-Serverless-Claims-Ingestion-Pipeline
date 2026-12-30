from types import SimpleNamespace
from unittest.mock import MagicMock
import pytest

from shared.pdf_parser import (
    _extract_claims_from_lines,
    _parse_amount,
    extract_claims_from_pdf_bytes,
)


@pytest.mark.parametrize(
    ("raw_value", "expected"),
    [
        ("450.00", 450.0),
        ("$1,250.75", 1250.75),
        ("€ 89.5", 89.5),
        ("-25.00", -25.0),
        ("0", 0.0),
        (None, None),
        ("", None),
        ("   ", None),
        ("-", None),
        (".", None),
        ("N/A", None),
    ],
)
def test_parse_amount(raw_value: str | None, expected: float | None) -> None:
    assert _parse_amount(raw_value) == expected


def test_extract_claims_from_lines_single_and_multiple_claims() -> None:
    lines = [
        "Claim ID: CLM-101 | Policy: POL-500 | Amount: $450.00",
        "Claim ID: CLM-102 | Policy No: POL-501 | Total: €1,200.50",
        "",
        "Claim ID: CLM-103",
        "Policy #: POL-502",
        "Charge: 75.25",
    ]

    claims = _extract_claims_from_lines(lines)

    assert claims == [
        {"claim_id": "CLM-101", "policy_number": "POL-500", "amount": 450.0},
        {"claim_id": "CLM-102", "policy_number": "POL-501", "amount": 1200.5},
        {"claim_id": "CLM-103", "policy_number": "POL-502", "amount": 75.25},
    ]


def test_extract_claims_from_lines_returns_empty_when_no_fields_match() -> None:
    lines = ["Welcome to Partner Portal", "Page 1 of 2", "Thank you for your business"]

    assert _extract_claims_from_lines(lines) == []


def test_extract_claims_from_pdf_bytes_rejects_non_pdf_header(monkeypatch: pytest.MonkeyPatch) -> None:
    mock_client_cls = MagicMock()
    monkeypatch.setattr("shared.pdf_parser.DocumentIntelligenceClient", mock_client_cls)

    result = extract_claims_from_pdf_bytes(
        b"not a pdf file",
        "https://docintel-example.cognitiveservices.azure.com/",
    )

    assert result == [{"_parse_error": "NOT_A_VALID_PDF_HEADER"}]
    mock_client_cls.assert_not_called()


def test_extract_claims_from_pdf_bytes_parses_mocked_document_intelligence_pages(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    fake_result = SimpleNamespace(
        pages=[
            SimpleNamespace(
                lines=[
                    SimpleNamespace(content="Claim ID: CLM-701 | Policy: POL-901 | Amount: $310.00"),
                    SimpleNamespace(content="Claim ID: CLM-702 | Policy: POL-902 | Amount: -15.00"),
                ]
            )
        ]
    )
    fake_poller = MagicMock()
    fake_poller.result.return_value = fake_result

    fake_client = MagicMock()
    fake_client.begin_analyze_document.return_value = fake_poller

    mock_client_cls = MagicMock(return_value=fake_client)
    mock_credential = MagicMock()

    monkeypatch.setattr("shared.pdf_parser.DocumentIntelligenceClient", mock_client_cls)
    monkeypatch.setattr("shared.pdf_parser.DefaultAzureCredential", MagicMock(return_value=mock_credential))

    pdf_bytes = b"%PDF-1.4\n1 0 obj\n<< /Type /Catalog >>\nendobj\n%%EOF"
    endpoint = "https://docintel-example.cognitiveservices.azure.com/"

    records = extract_claims_from_pdf_bytes(pdf_bytes, endpoint)

    assert records == [
        {"claim_id": "CLM-701", "policy_number": "POL-901", "amount": 310.0},
        {"claim_id": "CLM-702", "policy_number": "POL-902", "amount": -15.0},
    ]
    mock_client_cls.assert_called_once_with(endpoint=endpoint, credential=mock_credential)
    fake_client.begin_analyze_document.assert_called_once()
    call_kwargs = fake_client.begin_analyze_document.call_args.kwargs
    assert call_kwargs["model_id"] == "prebuilt-layout"
    assert call_kwargs["content_type"] == "application/pdf"


def test_extract_claims_from_pdf_bytes_handles_empty_extracted_claims(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    fake_result = SimpleNamespace(
        pages=[
            SimpleNamespace(
                lines=[
                    SimpleNamespace(content="Unstructured cover sheet"),
                    SimpleNamespace(content="No claim numbers here"),
                ]
            )
        ]
    )
    fake_poller = MagicMock()
    fake_poller.result.return_value = fake_result
    fake_client = MagicMock()
    fake_client.begin_analyze_document.return_value = fake_poller

    monkeypatch.setattr("shared.pdf_parser.DocumentIntelligenceClient", MagicMock(return_value=fake_client))
    monkeypatch.setattr("shared.pdf_parser.DefaultAzureCredential", MagicMock())

    result = extract_claims_from_pdf_bytes(
        b"%PDF-1.4\n%%EOF",
        "https://docintel-example.cognitiveservices.azure.com/",
    )

    assert result == [{"_parse_error": "NO_CLAIM_FIELDS_EXTRACTED", "raw_line_count": 2}]
