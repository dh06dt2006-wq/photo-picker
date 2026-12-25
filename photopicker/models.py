"""Các model AI chạy tại máy. Mạng chỉ được dùng một lần, trong ensure_models()."""
import hashlib
import http.client
import os
import threading
import time
import urllib.error
import urllib.request
import zipfile
from pathlib import Path

import cv2
import numpy as np

from .netguard import allow_download

cv2.utils.logging.setLogLevel(cv2.utils.logging.LOG_LEVEL_ERROR)  # bỏ các cảnh báo vô hại

HOME = Path(os.environ.get("PHOTOPICKER_HOME", Path.home() / ".photopicker"))
MODEL_DIR = HOME / "models"
MAX_MODEL_BYTES = 600_000_000


def private_dir(path):
    """Thư mục chỉ chủ máy đọc được, vì trong đó có ảnh thu nhỏ."""
    path.mkdir(parents=True, exist_ok=True)
    try:
        path.chmod(0o700)
    except OSError:
        pass

# tên file: (địa chỉ, sha256, cỡ MB)
MODELS = {
    "clip_vitb32_visual.onnx": (
        "https://clip-as-service.s3.us-east-2.amazonaws.com/"
        "models-436c69702d61732d53657276696365/onnx/ViT-B-32/visual.onnx",
        "06395063c0a5c28b1a8d4bd585261501a878c8f52d1216db6c4cbb651f7c13f1", 352),
    "aesthetic_vitb32.pth": (
        "https://raw.githubusercontent.com/LAION-AI/aesthetic-predictor/main/sa_0_4_vit_b_32_linear.pth",
        "c7b14cead230694acc7b9447974d3cad78003c72da032e402a303b6c2429e85f", 1),
    "yunet.onnx": (
        "https://media.githubusercontent.com/media/opencv/opencv_zoo/main/models/"
        "face_detection_yunet/face_detection_yunet_2023mar.onnx",
        "8f2383e4dd3cfbb4553ea8718107fc0423210dc964f9f4280604804ed2552fa4", 1),
    "face_landmarker.task": (
        "https://storage.googleapis.com/mediapipe-models/face_landmarker/"
        "face_landmarker/float16/1/face_landmarker.task",
        "64184e229b263107bc2b804c6625db1341ff2bb731874b0bcc2fe6544e0bc9ff", 4),
}


def _sha256(path):
    with open(path, "rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()

# Chỉ tải khi người dùng bật nhận diện người.
PEOPLE_MODELS = {
    "sface.onnx": (
        "https://media.githubusercontent.com/media/opencv/opencv_zoo/main/models/"
        "face_recognition_sface/face_recognition_sface_2021dec.onnx",
        "0ba9fbfa01b5270c96627c4ef784da859931e02f04419c829e83484087c34e79", 39),
}


def onnx_bytes(name):
    """OpenCV trên Windows không mở được đường dẫn có dấu, nên đọc model bằng Python."""
    return np.fromfile(MODEL_DIR / name, np.uint8)


def face_detector():
    return cv2.FaceDetectorYN.create("onnx", onnx_bytes("yunet.onnx"), np.empty(0, np.uint8), (320, 320), 0.75, 0.3, 500)


class Cancelled(Exception):
    """Người dùng bấm Dừng."""


def _download(url, part, progress):
    """Tải tiếp từ chỗ dở nếu lần trước bị đứt."""
    have = part.stat().st_size if part.exists() else 0
    request = urllib.request.Request(url, headers={"Range": f"bytes={have}-"} if have else {})
    try:
        response = urllib.request.urlopen(request, timeout=30)  # nosec B310: địa chỉ cố định trong MODELS
    except urllib.error.HTTPError as e:
        if e.code == 416:  # phần dở không khớp với file trên máy chủ
            part.unlink()
        raise
    with response:
        if not response.url.startswith("https://"):
            raise RuntimeError("Máy chủ model chuyển sang kết nối không mã hoá, đã dừng tải.")
        resumed = response.status == 206
        expected = int(response.headers.get("Content-Length") or 0) + (have if resumed else 0)
        done = have if resumed else 0
        with open(part, "ab" if resumed else "wb") as out:
            while chunk := response.read1(1 << 18):
                done += len(chunk)
                if done > MAX_MODEL_BYTES:
                    raise RuntimeError("File model lớn bất thường, đã dừng tải.")
                out.write(chunk)
                progress(done)
    if done < expected:
        raise OSError("mất kết nối giữa chừng")


def ensure_models(progress=lambda text: None, retry_wait=2, models=None):
    """Tải các model còn thiếu. File nào không đúng mã băm thì không bao giờ được dùng."""
    private_dir(HOME)
    MODEL_DIR.mkdir(exist_ok=True)
    for name, (url, digest, mb) in (MODELS if models is None else models).items():
        dest, part = MODEL_DIR / name, MODEL_DIR / f"{name}.part"
        if dest.exists():
            if _sha256(dest) == digest:
                continue
            dest.unlink()  # hỏng hoặc bị thay
        for attempt in range(4):
            try:
                with allow_download():
                    _download(url, part, lambda done: progress(f"Đang tải model {name}: {done / 1e6:.0f}/{mb} MB"))
                if _sha256(part) == digest:
                    os.replace(part, dest)
                    break
                part.unlink()
                error = "file tải về không đúng mã kiểm tra"
            except (OSError, http.client.HTTPException) as e:  # gồm cả URLError và đứt mạng
                error = str(e) or type(e).__name__
            progress(f"Tải model bị gián đoạn, đang thử lại ({attempt + 1})…")
            time.sleep(retry_wait * (attempt + 1))
        else:
            raise RuntimeError(f"Không tải được model {name} ({error}). Phần đã tải được giữ lại, quét lại để tải tiếp. "
                               f"Hoặc tự tải {url} rồi đặt vào {dest}")


class Clip:
    """CLIP ViT-B/32: vector mô tả nội dung ảnh, kèm điểm thẩm mỹ LAION."""
    MEAN = np.array([0.48145466, 0.4578275, 0.40821073], np.float32)
    STD = np.array([0.26862954, 0.26130258, 0.27577711], np.float32)

    def __init__(self):
        import onnxruntime as ort
        ort.disable_telemetry_events()  # bản Windows có sẵn phần gửi thống kê cho Microsoft
        opts = ort.SessionOptions()
        opts.log_severity_level = 3
        self.session = ort.InferenceSession(
            str(MODEL_DIR / "clip_vitb32_visual.onnx"), opts, providers=["CPUExecutionProvider"])
        # Đọc thẳng số thực trong file .pth (là file zip), không cần PyTorch hay pickle.
        with zipfile.ZipFile(MODEL_DIR / "aesthetic_vitb32.pth") as z:
            self.weight = np.frombuffer(z.read("archive/data/0"), "<f4")
            self.bias = float(np.frombuffer(z.read("archive/data/1"), "<f4")[0])

    @classmethod
    def preprocess(cls, rgb):
        # Ép cả khung hình về ô vuông (không cắt giữa) để không bỏ sót phần rìa ảnh.
        x = cv2.resize(rgb, (224, 224), interpolation=cv2.INTER_AREA).astype(np.float32) / 255
        return ((x - cls.MEAN) / cls.STD).transpose(2, 0, 1)

    def __call__(self, batch):
        out = self.session.run(None, {"pixel_values": np.stack(batch)})[0]
        out = out / np.linalg.norm(out, axis=1, keepdims=True)
        return out.astype(np.float32), out @ self.weight + self.bias


# Các điểm mốc mà model biểu cảm của MediaPipe cần (face_blendshapes_graph.cc).
_SUBSET = np.array([
    0, 1, 4, 5, 6, 7, 8, 10, 13, 14, 17, 21, 33, 37, 39, 40, 46, 52, 53, 54, 55, 58, 61, 63, 65,
    66, 67, 70, 78, 80, 81, 82, 84, 87, 88, 91, 93, 95, 103, 105, 107, 109, 127, 132, 133, 136,
    144, 145, 146, 148, 149, 150, 152, 153, 154, 155, 157, 158, 159, 160, 161, 162, 163, 168, 172,
    173, 176, 178, 181, 185, 191, 195, 197, 234, 246, 249, 251, 263, 267, 269, 270, 276, 282, 283,
    284, 285, 288, 291, 293, 295, 296, 297, 300, 308, 310, 311, 312, 314, 317, 318, 321, 323, 324,
    332, 334, 336, 338, 356, 361, 362, 365, 373, 374, 375, 377, 378, 379, 380, 381, 382, 384, 385,
    386, 387, 388, 389, 390, 397, 398, 400, 402, 405, 409, 415, 454, 466, 468, 469, 470, 471, 472,
    473, 474, 475, 476, 477])
_BLINK, _SMILE = [9, 10], [44, 45]


def _eyes_hidden(crop, points):
    """Kính râm hoặc bóng đổ: vùng mắt tối hơn má quá nhiều thì không đoán mắt mở hay nhắm."""
    gray = cv2.cvtColor(crop, cv2.COLOR_RGB2GRAY)

    def median(centers, r):
        values = [gray[max(0, y - r):y + r, max(0, x - r):x + r].ravel() for x, y in centers]
        values = np.concatenate(values)
        return float(np.median(values)) if values.size else 0.0

    eyes = [points[i, :2].mean(0).astype(int) for i in ([33, 133, 159, 145], [263, 362, 386, 374])]
    cheeks = [points[i, :2].astype(int) for i in (50, 280, 117, 346)]
    return median(eyes, 9) < 0.33 * median(cheeks, 6)


class Faces:
    """Tìm khuôn mặt (YuNet), rồi đo mức nhắm mắt và nụ cười (FaceMesh + blendshapes)."""

    def __init__(self):
        self.lock = threading.Lock()  # các bộ chạy model này không an toàn khi gọi song song
        self.detector = face_detector()
        self.mesh = self.shapes = None
        try:
            from ai_edge_litert.interpreter import Interpreter
        except ImportError:
            return
        with zipfile.ZipFile(MODEL_DIR / "face_landmarker.task") as z:
            self.mesh = Interpreter(model_content=z.read("face_landmarks_detector.tflite"), num_threads=2)
            self.shapes = Interpreter(model_content=z.read("face_blendshapes.tflite"), num_threads=1)
        self.mesh.allocate_tensors()
        self.shapes.allocate_tensors()

    @property
    def has_expressions(self):
        return self.mesh is not None

    @staticmethod
    def _run(net, x):
        net.set_tensor(net.get_input_details()[0]["index"], x.astype(np.float32))
        net.invoke()
        return [net.get_tensor(d["index"]).copy() for d in net.get_output_details()]

    def _expression(self, rgb, face):
        """(mức nhắm mắt, nụ cười) trong 0..1, hoặc (None, None) khi mặt quá nhỏ/không rõ."""
        x, y, w, h = face[:4]
        if self.mesh is None or min(w, h) < 32:
            return None, None
        eye_a, eye_b = face[4:6], face[6:8]  # mắt nằm bên trái ảnh, rồi bên phải ảnh
        angle = float(np.degrees(np.arctan2(eye_b[1] - eye_a[1], eye_b[0] - eye_a[0])))
        # Xoay cho hai mắt nằm ngang rồi cắt rộng hơn khung mặt 1,5 lần.
        cx, cy = float(x + w / 2), float(y + h / 2)
        m = cv2.getRotationMatrix2D((cx, cy), angle, 256 / (1.5 * float(max(w, h))))
        m[:, 2] += (128 - cx, 128 - cy)
        crop = cv2.warpAffine(rgb, m, (256, 256), flags=cv2.INTER_AREA)
        outputs = self._run(self.mesh, crop[None] / 255.0)
        points = next(o for o in outputs if o.size == 1434).reshape(478, 3)
        presence = outputs[1].item()
        if presence < 0.5:
            return None, None
        shapes = self._run(self.shapes, points[_SUBSET, :2][None])[0].ravel()
        blink = None if _eyes_hidden(crop, points) else float(shapes[_BLINK].mean())
        return blink, float(shapes[_SMILE].mean())

    def __call__(self, rgb):
        h, w = rgb.shape[:2]
        with self.lock:
            # Tìm mặt ở 1024 điểm ảnh nhanh hơn 2,4 lần so với 1600 mà không sót mặt đáng kể.
            s = min(1.0, 1024 / max(h, w))
            small = cv2.resize(rgb, None, fx=s, fy=s, interpolation=cv2.INTER_AREA) if s < 1 else rgb
            self.detector.setInputSize(small.shape[1::-1])
            found = self.detector.detect(cv2.cvtColor(small, cv2.COLOR_RGB2BGR))[1]
            if found is None:
                return []
            found[:, :14] /= s
            found = sorted(found, key=lambda f: -f[2] * f[3])
            # Chỉ giữ các mặt chính, bỏ người đi ngang qua ở xa.
            main = [f for f in found if f[2] * f[3] >= 0.25 * found[0][2] * found[0][3]][:12]
            faces = []
            for f in main:
                blink, smile = self._expression(rgb, f)
                x0, y0 = max(0, int(f[0])), max(0, int(f[1]))
                x1, y1 = min(w, int(f[0] + f[2])), min(h, int(f[1] + f[3]))
                if x1 - x0 < 8 or y1 - y0 < 8:
                    continue
                faces.append({"box": [x0, y0, x1, y1], "blink": blink, "smile": smile})
            return faces
