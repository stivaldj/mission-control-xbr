#!/usr/bin/env python3
"""Bridge OpenClaw OpenAI-TTS calls to a local Voicebox server."""

from __future__ import annotations

import json
import os
import subprocess
import tempfile
from pathlib import Path
from typing import Any
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen

from fastapi import FastAPI, Header, HTTPException
from fastapi.responses import Response
from pydantic import BaseModel, Field


VOICEBOX_BASE_URL = os.getenv("VOICEBOX_BASE_URL", "http://127.0.0.1:17493").rstrip("/")
DEFAULT_PROFILE_ID = os.getenv("VOICEBOX_PROFILE_ID", "").strip()
DEFAULT_LANGUAGE = os.getenv("VOICEBOX_LANGUAGE", "pt").strip() or "pt"


class OpenAITtsRequest(BaseModel):
    model: str
    input: str = Field(min_length=1)
    voice: str = "alloy"
    response_format: str = "mp3"


app = FastAPI(
    title="Voicebox OpenAI TTS Adapter",
    version="0.1.0",
)


def _json_request(method: str, url: str, payload: dict[str, Any] | None = None) -> Any:
    req = Request(
        url=url,
        data=json.dumps(payload).encode("utf-8") if payload is not None else None,
        headers={"Content-Type": "application/json"},
        method=method,
    )
    try:
        with urlopen(req, timeout=120) as resp:
            return json.loads(resp.read().decode("utf-8"))
    except HTTPError as exc:
        body = exc.read().decode("utf-8", errors="ignore")
        raise HTTPException(
            status_code=502,
            detail=f"Voicebox error {exc.code}: {body[:400]}",
        ) from exc
    except URLError as exc:
        raise HTTPException(status_code=502, detail=f"Voicebox unreachable: {exc.reason}") from exc


def _bytes_request(url: str) -> bytes:
    req = Request(url=url, method="GET")
    try:
        with urlopen(req, timeout=120) as resp:
            return resp.read()
    except HTTPError as exc:
        body = exc.read().decode("utf-8", errors="ignore")
        raise HTTPException(
            status_code=502,
            detail=f"Voicebox audio error {exc.code}: {body[:400]}",
        ) from exc
    except URLError as exc:
        raise HTTPException(status_code=502, detail=f"Voicebox unreachable: {exc.reason}") from exc


def _resolve_profile_id(voice: str) -> str:
    if DEFAULT_PROFILE_ID:
        return DEFAULT_PROFILE_ID
    try:
        profiles = _json_request("GET", f"{VOICEBOX_BASE_URL}/profiles")
    except HTTPException:
        raise
    except Exception as exc:
        raise HTTPException(status_code=500, detail=f"Failed to list profiles: {exc}") from exc
    if isinstance(profiles, list) and profiles:
        return str(profiles[0].get("id", "")).strip()
    raise HTTPException(
        status_code=400,
        detail="No Voicebox profile available. Configure VOICEBOX_PROFILE_ID or create a profile/sample first.",
    )


def _convert_wav(audio_wav: bytes, response_format: str) -> tuple[bytes, str]:
    fmt = response_format.lower().strip()
    if fmt in {"wav", "pcm"}:
        return audio_wav, "audio/wav"
    suffix = ".mp3"
    mime = "audio/mpeg"
    if fmt == "flac":
        suffix = ".flac"
        mime = "audio/flac"
    elif fmt in {"ogg", "opus"}:
        suffix = ".ogg"
        mime = "audio/ogg"
    elif fmt == "aac":
        suffix = ".aac"
        mime = "audio/aac"
    with tempfile.TemporaryDirectory(prefix="voicebox-tts-") as tmpdir:
        input_wav = Path(tmpdir) / "in.wav"
        output_file = Path(tmpdir) / f"out{suffix}"
        input_wav.write_bytes(audio_wav)
        cmd = ["sox", str(input_wav), str(output_file)]
        proc = subprocess.run(cmd, capture_output=True, text=True, check=False)
        if proc.returncode != 0:
            raise HTTPException(
                status_code=500,
                detail=f"Audio conversion failed (sox): {proc.stderr.strip()[:400]}",
            )
        return output_file.read_bytes(), mime


@app.get("/health")
def health() -> dict[str, str]:
    return {"status": "ok"}


@app.post("/v1/audio/speech")
def openai_audio_speech(
    payload: OpenAITtsRequest,
    authorization: str | None = Header(default=None),
) -> Response:
    _ = authorization  # OpenClaw always sends Bearer; adapter does not validate token.
    profile_id = _resolve_profile_id(payload.voice)
    generation = _json_request(
        "POST",
        f"{VOICEBOX_BASE_URL}/generate",
        {
            "profile_id": profile_id,
            "text": payload.input,
            "language": DEFAULT_LANGUAGE,
        },
    )
    generation_id = str(generation.get("id", "")).strip()
    if not generation_id:
        raise HTTPException(status_code=502, detail="Voicebox returned generation without id.")
    wav_bytes = _bytes_request(f"{VOICEBOX_BASE_URL}/audio/{generation_id}")
    out_bytes, mime = _convert_wav(wav_bytes, payload.response_format)
    return Response(content=out_bytes, media_type=mime)
