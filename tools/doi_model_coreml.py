"""Đổi model nhận diện khuôn mặt SFace (ONNX, giấy phép Apache 2.0) sang Core ML cho app iPhone.

    pip install coremltools onnx onnxruntime
    python tools/doi_model_coreml.py ~/.photopicker/models/sface.onnx

Tạo ios/App/SFace.mlpackage và đáp án mẫu ios/Core/Sources/PickerVision/FaceReference.swift.
App dùng đáp án đó để thử model ngay trên máy trước khi tin kết quả.
"""
import shutil
import sys
from pathlib import Path

import coremltools as ct
import numpy as np
import onnx
import onnxruntime as ort
from coremltools.converters.mil import Builder as mb

ROOT = Path(__file__).resolve().parent.parent


def convert(path):
    graph = onnx.load(path).graph
    w = {t.name: onnx.numpy_helper.to_array(t).astype(np.float32) for t in graph.initializer}

    @mb.program(input_specs=[mb.TensorSpec(shape=(1, 3, 112, 112))], opset_version=ct.target.iOS16)
    def net(face):
        v = {"data": face}
        for n in graph.node:
            a = {x.name: onnx.helper.get_attribute_value(x) for x in n.attribute}
            x = v[n.input[0]]
            p = [w.get(i) for i in n.input]
            if n.op_type == "Sub":
                y = mb.sub(x=x, y=p[1].reshape(-1)[0])
            elif n.op_type == "Mul":
                y = mb.mul(x=x, y=p[1].reshape(-1)[0])
            elif n.op_type == "Conv":
                t, l, b, r = a["pads"]
                y = mb.conv(x=x, weight=p[1], strides=a["strides"], dilations=a["dilations"], groups=a["group"],
                            pad_type="custom", pad=[t, b, l, r], **({"bias": p[2]} if len(p) > 2 else {}))
            elif n.op_type == "BatchNormalization" and len(x.shape) == 2:
                k = p[1] / np.sqrt(p[4] + a["epsilon"])
                y = mb.add(x=mb.mul(x=x, y=k.reshape(1, -1)), y=(p[2] - p[3] * k).reshape(1, -1))
            elif n.op_type == "BatchNormalization":
                y = mb.batch_norm(x=x, gamma=p[1], beta=p[2], mean=p[3], variance=p[4], epsilon=np.float32(a["epsilon"]))
            elif n.op_type == "PRelu":
                y = mb.prelu(x=x, alpha=np.broadcast_to(p[1].reshape(-1), (x.shape[1],)).copy())
            elif n.op_type == "Dropout":
                y = x
            elif n.op_type == "Flatten":
                y = mb.reshape(x=x, shape=[1, -1])
            elif n.op_type == "Gemm":
                assert a.get("transB") == 1 and not a.get("transA")
                y = mb.linear(x=x, weight=p[1], bias=p[2])
            else:
                raise NotImplementedError(n.op_type)
            v[n.output[0]] = y
        return mb.identity(x=v[graph.output[0].name], name="vector")

    model = ct.convert(net, minimum_deployment_target=ct.target.iOS16, compute_precision=ct.precision.FLOAT16)
    model.short_description = "SFace: đặc điểm khuôn mặt, 128 số"
    model.license = "Apache 2.0, OpenCV Zoo / Yaoyao Zhong"
    return model


def pattern():
    """Hình thử, tính bằng số nguyên nên máy nào cũng ra y hệt."""
    c, y, x = np.mgrid[0:3, 0:112, 0:112]
    return ((x * (c + 2) + y * 3 + x * y // 16) % 256).astype(np.float32)[None]


if __name__ == "__main__":
    source = sys.argv[1]
    out = ROOT / "ios/App/SFace.mlpackage"
    shutil.rmtree(out, ignore_errors=True)
    convert(source).save(str(out))
    session = ort.InferenceSession(source, providers=["CPUExecutionProvider"])
    vec = session.run(None, {session.get_inputs()[0].name: pattern()})[0].ravel()
    vec = np.rint(vec / np.linalg.norm(vec) * 10000).astype(int).tolist()
    rows = ",\n        ".join(", ".join(map(str, vec[i:i + 16])) for i in range(0, 128, 16))
    (ROOT / "ios/Core/Sources/PickerVision/FaceReference.swift").write_text(
        "/// Tạo bởi tools/doi_model_coreml.py. Đáp án của model gốc cho hình thử, nhân 10000.\n"
        f"enum FaceReference {{\n    static let vector: [Float] = [\n        {rows},\n    ]\n}}\n", encoding="utf-8")
