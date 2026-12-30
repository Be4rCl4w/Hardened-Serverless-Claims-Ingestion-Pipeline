import pytest
import function_app


@pytest.mark.parametrize(
    ("subject", "container", "expected_blob_name"),
    [
        (
            "/blobServices/default/containers/quarantine/blobs/batch-001.pdf",
            "quarantine",
            "batch-001.pdf",
        ),
        (
            "/blobServices/default/containers/quarantine/blobs/partner-a/2026/12/claims_01.PDF",
            "quarantine",
            "partner-a/2026/12/claims_01.PDF",
        ),
    ],
)
def test_extract_blob_name_from_subject_valid_pdf(
    subject: str,
    container: str,
    expected_blob_name: str,
) -> None:
    assert function_app._extract_blob_name_from_subject(subject, container) == expected_blob_name


@pytest.mark.parametrize(
    ("subject", "container"),
    [
        ("/blobServices/default/containers/other-container/blobs/file.pdf", "quarantine"),
        ("/blobServices/default/containers/quarantine/blobs/", "quarantine"),
        ("/blobServices/default/containers/quarantine/blobs/.pdf", "quarantine"),
        ("/blobServices/default/containers/quarantine/blobs/../secret.pdf", "quarantine"),
        ("/blobServices/default/containers/quarantine/blobs/partner-a/../../etc/passwd.pdf", "quarantine"),
        ("/blobServices/default/containers/quarantine/blobs/batch-001.json", "quarantine"),
        ("/blobServices/default/containers/quarantine/blobs/notes.txt", "quarantine"),
    ],
)
def test_extract_blob_name_from_subject_rejects_invalid_or_non_pdf(
    subject: str,
    container: str,
) -> None:
    with pytest.raises(ValueError):
        function_app._extract_blob_name_from_subject(subject, container)


def test_sanitize_instance_id_is_deterministic() -> None:
    key = "quarantine/partner-a/claims_batch_10.pdf"

    id_first = function_app._sanitize_instance_id(key)
    id_second = function_app._sanitize_instance_id(key)

    assert id_first == id_second
    assert id_first.startswith("claims-")


def test_sanitize_instance_id_differs_for_different_blobs() -> None:
    id_a = function_app._sanitize_instance_id("quarantine/claims_batch_10.pdf")
    id_b = function_app._sanitize_instance_id("quarantine/claims_batch_11.pdf")

    assert id_a != id_b


def test_sanitize_instance_id_strips_unsafe_slug_chars_and_bounds_length() -> None:
    raw_key = "quarantine/partner@acme.com/2026:12:15/very_long_blob_name_that_exceeds_forty_characters_easily.pdf"

    instance_id = function_app._sanitize_instance_id(raw_key)

    assert "@" not in instance_id
    assert ":" not in instance_id
    assert "/" not in instance_id
    assert len(instance_id) <= 72
