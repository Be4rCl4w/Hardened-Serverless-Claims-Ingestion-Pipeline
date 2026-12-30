Set-Content -Path "$PWD\make-test-pdf.ps1" -Encoding UTF8 -Value @'
$stream = @"
BT
/F1 12 Tf
50 700 Td (Claim ID: CLM-101 | Policy: POL-500 | Amount: 450.00) Tj
0 -24 Td (Claim ID: CLM-102 | Policy: POL-501 | Amount: -25.00) Tj
ET
"@ -replace "`r`n", "`n"

$enc = [System.Text.Encoding]::ASCII
$streamBytes = $enc.GetBytes($stream)

$objs = @(
    "1 0 obj`n<< /Type /Catalog /Pages 2 0 R >>`nendobj`n",
    "2 0 obj`n<< /Type /Pages /Kids [3 0 R] /Count 1 >>`nendobj`n",
    "3 0 obj`n<< /Type /Page /Parent 2 0 R /Resources << /Font << /F1 4 0 R >> >> /MediaBox [0 0 612 792] /Contents 5 0 R >>`nendobj`n",
    "4 0 obj`n<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>`nendobj`n",
    "5 0 obj`n<< /Length $($streamBytes.Length) >>`nstream`n$stream`nendstream`nendobj`n"
)

$ms = New-Object System.IO.MemoryStream
$headerBytes = $enc.GetBytes("%PDF-1.4`n")
$ms.Write($headerBytes, 0, $headerBytes.Length)

$offsets = @(0)
foreach ($obj in $objs) {
    $offsets += [int64]$ms.Position
    $bytes = $enc.GetBytes($obj)
    $ms.Write($bytes, 0, $bytes.Length)
}

$xrefPos = [int64]$ms.Position
$sb = New-Object System.Text.StringBuilder
[void]$sb.Append("xref`n0 $($objs.Count + 1)`n")
[void]$sb.Append("0000000000 65535 f `n")
for ($i = 1; $i -lt $offsets.Count; $i++) {
    [void]$sb.Append(("{0:D10} 00000 n `n" -f $offsets[$i]))
}
[void]$sb.Append("trailer`n<< /Size $($objs.Count + 1) /Root 1 0 R >>`nstartxref`n$xrefPos`n%%EOF`n")

$trailerBytes = $enc.GetBytes($sb.ToString())
$ms.Write($trailerBytes, 0, $trailerBytes.Length)

[System.IO.File]::WriteAllBytes("$PWD\test-claims.pdf", $ms.ToArray())
'@

