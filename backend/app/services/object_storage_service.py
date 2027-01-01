from datetime import datetime, timezone
import hashlib
import hmac
from urllib.parse import quote, urlparse
import httpx


def _sign(key: bytes, msg: str) -> bytes:
    return hmac.new(key, msg.encode("utf-8"), hashlib.sha256).digest()


def _get_signature_key(secret_key: str, date_stamp: str, region: str, service: str) -> bytes:
    k_date = _sign(("AWS4" + secret_key).encode("utf-8"), date_stamp)
    k_region = _sign(k_date, region)
    k_service = _sign(k_region, service)
    return _sign(k_service, "aws4_request")


async def upload_object(
    *,
    provider: str,
    endpoint: str,
    bucket: str,
    region: str,
    access_key: str,
    secret_key: str,
    object_key: str,
    data: bytes,
    content_type: str = "application/octet-stream",
) -> dict:
    clean_endpoint = endpoint.strip().rstrip("/")
    clean_bucket = bucket.strip()
    clean_key = object_key.lstrip("/")
    if not clean_endpoint or not clean_bucket:
        raise ValueError("请先配置对象存储 Endpoint 与 Bucket")

    if provider == "supabase_storage":
        if not access_key.strip():
            raise ValueError("Supabase Storage 需填写 Service/Anon Key")
        url = f"{clean_endpoint}/storage/v1/object/{clean_bucket}/{quote(clean_key, safe='/')}"
        headers = {
            "Authorization": f"Bearer {access_key.strip()}",
            "apikey": access_key.strip(),
            "Content-Type": content_type,
            "x-upsert": "true",
        }
        async with httpx.AsyncClient(timeout=120.0) as client:
            res = await client.post(url, content=data, headers=headers)
        if res.status_code not in (200, 201):
            raise RuntimeError(f"Supabase Storage 上传失败 ({res.status_code}): {res.text}")
        return {"ok": True, "url": url, "key": clean_key, "size": len(data), "etag": (res.headers.get("etag") or "").strip()}

    # S3-compatible (MinIO / Cloudflare R2 / Aliyun OSS S3 / Tencent COS S3 / AWS S3)
    if not access_key.strip() or not secret_key.strip():
        raise ValueError("S3 兼容存储需填写 Access Key 与 Secret Key")

    parsed = urlparse(clean_endpoint)
    host = parsed.netloc
    base_path = parsed.path.rstrip("/")
    canonical_uri = f"{base_path}/{clean_bucket}/{quote(clean_key, safe='/')}"
    target_url = f"{parsed.scheme}://{host}{canonical_uri}"

    now = datetime.now(timezone.utc)
    amz_date = now.strftime("%Y%m%dT%H%M%SZ")
    date_stamp = now.strftime("%Y%m%d")
    payload_hash = hashlib.sha256(data).hexdigest()
    eff_region = region.strip() or "auto"

    canonical_headers = (
        f"content-type:{content_type}\n"
        f"host:{host}\n"
        f"x-amz-content-sha256:{payload_hash}\n"
        f"x-amz-date:{amz_date}\n"
    )
    signed_headers = "content-type;host;x-amz-content-sha256;x-amz-date"
    canonical_request = (
        f"PUT\n{canonical_uri}\n\n{canonical_headers}\n{signed_headers}\n{payload_hash}"
    )
    credential_scope = f"{date_stamp}/{eff_region}/s3/aws4_request"
    string_to_sign = (
        f"AWS4-HMAC-SHA256\n{amz_date}\n{credential_scope}\n"
        f"{hashlib.sha256(canonical_request.encode('utf-8')).hexdigest()}"
    )
    signing_key = _get_signature_key(secret_key.strip(), date_stamp, eff_region, "s3")
    signature = hmac.new(signing_key, string_to_sign.encode("utf-8"), hashlib.sha256).hexdigest()

    auth_header = (
        f"AWS4-HMAC-SHA256 Credential={access_key.strip()}/{credential_scope}, "
        f"SignedHeaders={signed_headers}, Signature={signature}"
    )
    headers = {
        "Content-Type": content_type,
        "x-amz-content-sha256": payload_hash,
        "x-amz-date": amz_date,
        "Authorization": auth_header,
    }
    async with httpx.AsyncClient(timeout=120.0) as client:
        res = await client.put(target_url, content=data, headers=headers)
    if res.status_code not in (200, 201, 204):
        raise RuntimeError(f"对象存储上传失败 ({res.status_code}): {res.text}")
    return {"ok": True, "url": target_url, "key": clean_key, "size": len(data), "etag": (res.headers.get("etag") or "").strip()}


async def download_object(
    *,
    provider: str,
    endpoint: str,
    bucket: str,
    region: str,
    access_key: str,
    secret_key: str,
    object_key: str,
) -> bytes:
    clean_endpoint = endpoint.strip().rstrip("/")
    clean_bucket = bucket.strip()
    clean_key = object_key.lstrip("/")
    if not clean_endpoint or not clean_bucket:
        raise ValueError("请先配置对象存储 Endpoint 与 Bucket")

    if provider == "supabase_storage":
        if not access_key.strip():
            raise ValueError("Supabase Storage 需填写 Service/Anon Key")
        url = f"{clean_endpoint}/storage/v1/object/{clean_bucket}/{quote(clean_key, safe='/')}"
        headers = {
            "Authorization": f"Bearer {access_key.strip()}",
            "apikey": access_key.strip(),
        }
        async with httpx.AsyncClient(timeout=120.0) as client:
            res = await client.get(url, headers=headers)
        if res.status_code != 200:
            raise RuntimeError(f"Supabase Storage 下载失败 ({res.status_code}): {res.text}")
        return res.content

    if not access_key.strip() or not secret_key.strip():
        raise ValueError("S3 兼容存储需填写 Access Key 与 Secret Key")

    parsed = urlparse(clean_endpoint)
    host = parsed.netloc
    base_path = parsed.path.rstrip("/")
    canonical_uri = f"{base_path}/{clean_bucket}/{quote(clean_key, safe='/')}"
    target_url = f"{parsed.scheme}://{host}{canonical_uri}"

    now = datetime.now(timezone.utc)
    amz_date = now.strftime("%Y%m%dT%H%M%SZ")
    date_stamp = now.strftime("%Y%m%d")
    payload_hash = hashlib.sha256(b"").hexdigest()
    eff_region = region.strip() or "auto"

    canonical_headers = (
        f"host:{host}\n"
        f"x-amz-content-sha256:{payload_hash}\n"
        f"x-amz-date:{amz_date}\n"
    )
    signed_headers = "host;x-amz-content-sha256;x-amz-date"
    canonical_request = (
        f"GET\n{canonical_uri}\n\n{canonical_headers}\n{signed_headers}\n{payload_hash}"
    )
    credential_scope = f"{date_stamp}/{eff_region}/s3/aws4_request"
    string_to_sign = (
        f"AWS4-HMAC-SHA256\n{amz_date}\n{credential_scope}\n"
        f"{hashlib.sha256(canonical_request.encode('utf-8')).hexdigest()}"
    )
    signing_key = _get_signature_key(secret_key.strip(), date_stamp, eff_region, "s3")
    signature = hmac.new(signing_key, string_to_sign.encode("utf-8"), hashlib.sha256).hexdigest()

    headers = {
        "x-amz-content-sha256": payload_hash,
        "x-amz-date": amz_date,
        "Authorization": (
            f"AWS4-HMAC-SHA256 Credential={access_key.strip()}/{credential_scope}, "
            f"SignedHeaders={signed_headers}, Signature={signature}"
        ),
    }
    async with httpx.AsyncClient(timeout=120.0) as client:
        res = await client.get(target_url, headers=headers)
    if res.status_code != 200:
        raise RuntimeError(f"对象存储下载失败 ({res.status_code}): {res.text}")
    return res.content


async def download_object_conditional(
    *,
    provider: str,
    endpoint: str,
    bucket: str,
    region: str,
    access_key: str,
    secret_key: str,
    object_key: str,
    if_none_match: str = "",
):
    clean_endpoint = endpoint.strip().rstrip("/")
    clean_bucket = bucket.strip()
    clean_key = object_key.lstrip("/")
    if not clean_endpoint or not clean_bucket:
        raise ValueError("请先配置对象存储 Endpoint 与 Bucket")
    etag_req = str(if_none_match or "").strip()
    if provider == "supabase_storage":
        if not access_key.strip():
            raise ValueError("Supabase Storage 需填写 Service/Anon Key")
        url = f"{clean_endpoint}/storage/v1/object/{clean_bucket}/{quote(clean_key, safe='/')}"
        headers = {"Authorization": f"Bearer {access_key.strip()}", "apikey": access_key.strip()}
        if etag_req:
            headers["If-None-Match"] = etag_req
        async with httpx.AsyncClient(timeout=120.0) as client:
            res = await client.get(url, headers=headers)
        if res.status_code == 304:
            return {"not_modified": True, "etag": (res.headers.get("etag") or etag_req).strip(), "data": b""}
        if res.status_code != 200:
            raise RuntimeError(f"Supabase Storage 下载失败 ({res.status_code}): {res.text}")
        return {"not_modified": False, "etag": (res.headers.get("etag") or "").strip(), "data": res.content}
    if not access_key.strip() or not secret_key.strip():
        raise ValueError("S3 兼容存储需填写 Access Key 与 Secret Key")
    parsed = urlparse(clean_endpoint)
    host = parsed.netloc
    base_path = parsed.path.rstrip("/")
    canonical_uri = f"{base_path}/{clean_bucket}/{quote(clean_key, safe='/')}"
    target_url = f"{parsed.scheme}://{host}{canonical_uri}"
    now = datetime.now(timezone.utc)
    amz_date = now.strftime("%Y%m%dT%H%M%SZ")
    date_stamp = now.strftime("%Y%m%d")
    payload_hash = hashlib.sha256(b"").hexdigest()
    eff_region = region.strip() or "auto"
    canonical_headers = f"host:{host}\nx-amz-content-sha256:{payload_hash}\nx-amz-date:{amz_date}\n"
    signed_headers = "host;x-amz-content-sha256;x-amz-date"
    canonical_request = f"GET\n{canonical_uri}\n\n{canonical_headers}\n{signed_headers}\n{payload_hash}"
    credential_scope = f"{date_stamp}/{eff_region}/s3/aws4_request"
    string_to_sign = f"AWS4-HMAC-SHA256\n{amz_date}\n{credential_scope}\n{hashlib.sha256(canonical_request.encode('utf-8')).hexdigest()}"
    signing_key = _get_signature_key(secret_key.strip(), date_stamp, eff_region, "s3")
    signature = hmac.new(signing_key, string_to_sign.encode('utf-8'), hashlib.sha256).hexdigest()
    headers = {"x-amz-content-sha256": payload_hash, "x-amz-date": amz_date, "Authorization": f"AWS4-HMAC-SHA256 Credential={access_key.strip()}/{credential_scope}, SignedHeaders={signed_headers}, Signature={signature}"}
    if etag_req:
        headers["If-None-Match"] = etag_req
    async with httpx.AsyncClient(timeout=120.0) as client:
        res = await client.get(target_url, headers=headers)
    if res.status_code == 304:
        return {"not_modified": True, "etag": (res.headers.get("etag") or etag_req).strip(), "data": b""}
    if res.status_code != 200:
        raise RuntimeError(f"对象存储下载失败 ({res.status_code}): {res.text}")
    return {"not_modified": False, "etag": (res.headers.get("etag") or "").strip(), "data": res.content}
