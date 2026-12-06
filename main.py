"""
Cloud Backend for the 2D Magnet Assistive Gantry:
1. Receives a phone photo + user's spoken/text question.
2. Uses OpenCV (cv2.aruco) to find the 4 corner ArUco markers (IDs 0, 1, 2, 3)
   and perspective-warps the image into a flat top-down 1000x1200 grid.
3. Optionally finds a brightly colored ball (HSV mask) to re-lock the magnet.
4. Calls Gemini Flash with Structured Output to answer the user's question
   and return normalized (x, y) coordinates (0.0..1.0) if they asked where to sign/write.
"""

import json
import os
from typing import Optional

import cv2
import numpy as np
from fastapi import FastAPI, File, Form, UploadFile
from google import genai
from google.genai import types
from pydantic import BaseModel

app = FastAPI(title="Magnet Gantry AI Backend")

# Initialize Gemini client (expects GEMINI_API_KEY in environment)
client = genai.Client(api_key=os.environ.get("GEMINI_API_KEY", ""))

WARP_W = 1000
WARP_H = 1200


class GantryResponse(BaseModel):
    spoken_answer: str
    move_magnet: bool
    x: Optional[float] = None
    y: Optional[float] = None


def warp_with_aruco(img_bgr: np.ndarray) -> Optional[np.ndarray]:
    """Detect ArUco markers ID 0 (TL), 1 (TR), 2 (BR), 3 (BL) and warp to flat top-down view."""
    aruco_dict = cv2.aruco.getPredefinedDictionary(cv2.aruco.DICT_4X4_50)
    detector = cv2.aruco.ArucoDetector(aruco_dict, cv2.aruco.DetectorParameters())
    corners, ids, _ = detector.detectMarkers(img_bgr)
    if ids is None:
        return None

    id_map = {int(m_id): c[0] for m_id, c in zip(ids.flatten(), corners)}
    if not all(k in id_map for k in (0, 1, 2, 3)):
        return None

    # Use the center of each corner marker
    src_pts = np.array(
        [
            id_map[0].mean(axis=0),  # Top-Left
            id_map[1].mean(axis=0),  # Top-Right
            id_map[2].mean(axis=0),  # Bottom-Right
            id_map[3].mean(axis=0),  # Bottom-Left
        ],
        dtype=np.float32,
    )
    dst_pts = np.array(
        [[0, 0], [WARP_W, 0], [WARP_W, WARP_H], [0, WARP_H]],
        dtype=np.float32,
    )
    matrix = cv2.getPerspectiveTransform(src_pts, dst_pts)
    return cv2.warpPerspective(img_bgr, matrix, (WARP_W, WARP_H))


def find_colored_ball(warped_bgr: np.ndarray) -> Optional[tuple[float, float]]:
    """Find a bright orange/green ball in the warped image and return normalized (x, y)."""
    hsv = cv2.cvtColor(warped_bgr, cv2.COLOR_BGR2HSV)
    # Default: bright orange ball (adjust HSV range to match your ball color)
    mask = cv2.inRange(hsv, np.array([5, 140, 120]), np.array([22, 255, 255]))
    contours, _ = cv2.findContours(mask, cv2.RETR_EXTERNAL, cv2.CHAIN_APPROX_SIMPLE)
    if not contours:
        return None
    largest = max(contours, key=cv2.contourArea)
    if cv2.contourArea(largest) < 100:
        return None
    m = cv2.moments(largest)
    if m["m00"] == 0:
        return None
    cx = float(m["m10"] / m["m00"]) / WARP_W
    cy = float(m["m01"] / m["m00"]) / WARP_H
    return (round(cx, 4), round(cy, 4))


@app.post("/analyze", response_model=GantryResponse)
async def analyze_document(
    image: UploadFile = File(...),
    question: str = Form("Where do I sign?"),
    find_ball: bool = Form(False),
):
    raw_bytes = await image.read()
    np_arr = np.frombuffer(raw_bytes, np.uint8)
    img_bgr = cv2.imdecode(np_arr, cv2.IMREAD_COLOR)

    warped = warp_with_aruco(img_bgr)
    target_img = warped if warped is not None else img_bgr

    if find_ball:
        ball_pos = find_colored_ball(target_img)
        if ball_pos:
            return GantryResponse(
                spoken_answer="Found the ball. Moving the magnet underneath it now.",
                move_magnet=True,
                x=ball_pos[0],
                y=ball_pos[1],
            )
        return GantryResponse(
            spoken_answer="I could not see the colored ball on the board.",
            move_magnet=False,
        )

    _, jpg_buf = cv2.imencode(".jpg", target_img)
    prompt = (
        "You are an assistant helping a blind user read and sign a paper document. "
        "Answer their question briefly and clearly so it can be read aloud. "
        "If they ask where to sign, date, or write something, set move_magnet=true and "
        "return normalized (x, y) coordinates between 0.0 and 1.0 of that exact spot on the image. "
        f"User question: {question}"
    )

    resp = client.models.generate_content(
        model="gemini-3.5-flash-lite",
        contents=[
            types.Part.from_bytes(data=jpg_buf.tobytes(), mime_type="image/jpeg"),
            prompt,
        ],
        config=types.GenerateContentConfig(
            response_mime_type="application/json",
            response_schema=GantryResponse,
        ),
    )
    return GantryResponse(**json.loads(resp.text))
