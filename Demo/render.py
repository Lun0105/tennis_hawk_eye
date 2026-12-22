"""把 DemoExport 測試輸出的模擬比賽繪成影片。

用法：python3 render.py demo.json 輸出資料夾
需要 numpy、opencv-python-headless、imageio-ffmpeg。
"""
import json, multiprocessing, os, subprocess, sys
import cv2
import imageio_ffmpeg
import numpy as np

data = json.load(open(sys.argv[1]))
out = sys.argv[2]
W, H = int(data["width"]), int(data["height"])
F, POS = data["focal"], np.array(data["position"])
fwd = np.array(data["target"]) - POS
fwd /= np.linalg.norm(fwd)
right = np.cross(fwd, [0, 0, 1]); right /= np.linalg.norm(right)
down = np.cross(fwd, right)
AA = cv2.LINE_AA


def project(p):
    q = np.asarray(p, float) - POS
    d = q @ fwd
    return np.array([W / 2 + F * (q @ right) / d, H / 2 + F * (q @ down) / d]), d


def poly(img, pts, color, k=1):
    p = np.array([project(p)[0] * k for p in pts])
    cv2.fillPoly(img, [np.round(p * 16).astype(np.int32)], color, AA, 4)


def background():
    k = 2
    img = np.zeros((H * k, W * k, 3), np.uint8)
    horizon = int((H / 2 - F * fwd[2] / np.hypot(fwd[0], fwd[1]) * 1) * k) if fwd[2] else H
    for y in range(H * k):  # 天空漸層
        a = min(y / max(horizon, 1), 1)
        img[y] = (np.array([214, 178, 140]) * (1 - a) + np.array([228, 214, 196]) * a)
    rng = np.random.default_rng(3)
    for x in np.arange(-34, 34, 0.7):  # 遠方樹叢
        c, d = project([x, 30, rng.uniform(1.5, 3.2)])
        r = int(F * rng.uniform(1.4, 2.4) / d * k)
        g = rng.uniform(0.75, 1.1)
        cv2.circle(img, tuple(int(v * k) for v in c), r, (int(58 * g), int(92 * g), int(66 * g)), -1, AA)
    poly(img, [(-40, 24, 0), (40, 24, 0), (40, -16, 0), (-40, -16, 0)], (92, 116, 78), k)      # 場外
    poly(img, [(-14, 19, 0), (14, 19, 0), (14, -17, 0), (-14, -17, 0)], (88, 124, 74), k)
    poly(img, [(-15, 19, 0), (15, 19, 0), (15, 19, 3.0), (-15, 19, 3.0)], (70, 84, 52), k)      # 圍網布幕
    poly(img, [(-15, 19, 2.9), (15, 19, 2.9), (15, 19, 3.02), (-15, 19, 3.02)], (120, 128, 112), k)
    L, S, D, V, w = 11.885, 4.115, 5.485, 6.40, 0.05
    poly(img, [(-D, L, 0), (D, L, 0), (D, -L, 0), (-D, -L, 0)], (150, 98, 52), k)               # 藍色球場
    white = (238, 240, 240)

    def rect(x0, y0, x1, y1): poly(img, [(x0, y0, 0), (x1, y0, 0), (x1, y1, 0), (x0, y1, 0)], white, k)
    for s in (-1, 1):
        rect(-D, s * L, D, s * (L - w)); rect(-S, s * V, S, s * (V - w))
        rect(s * D, -L, s * (D - w), L); rect(s * S, -L, s * (S - w), L)
        rect(-w / 2, s * L, w / 2, s * (L - 0.1))
    rect(-w / 2, -V, w / 2, V)
    return cv2.resize(img, (W, H), interpolation=cv2.INTER_AREA)


def net_layer():
    top = lambda x: 0.914 + 0.156 * min(abs(x) / 6.4, 1) ** 2
    xs = np.linspace(-6.4, 6.4, 40)
    mask, tape = np.zeros((H, W), np.uint8), np.zeros((H, W), np.uint8)
    line = lambda zf: [project([x, 0, zf(x)])[0] for x in xs]
    a, b, c = line(lambda x: 0), line(top), line(lambda x: top(x) - 0.06)
    fill = lambda m, up, lo: cv2.fillPoly(m, [np.round(np.array(up + lo[::-1]) * 16).astype(np.int32)], 255, AA, 4)
    fill(mask, b, a); fill(tape, b, c)
    for x in (-6.4, 6.4):
        p, q = project([x, 0, 0])[0], project([x, 0, 1.12])[0]
        cv2.line(tape, tuple(p.astype(int)), tuple(q.astype(int)), 150, 5, AA)
    return mask[..., None] / 255 * 0.30, tape[..., None] / 255 * 0.95


BG = background()
MESH, TAPE = net_layer()
SKIN, HAIR = (120, 160, 205), (38, 42, 52)


def player(img, box, swing, near, t, moving):
    x0, y0, x1, y1 = box
    h, cx = y1 - y0, (x0 + x1) / 2
    shirt, shorts = ((232, 232, 236), (70, 52, 40)) if near else ((60, 70, 205), (235, 235, 235))
    P = lambda u, v: (cx + u * h, y0 + v * h)

    def limb(a, b, r, c):
        a, b = P(*a), P(*b)
        cv2.line(img, tuple(int(v * 16) for v in a), tuple(int(v * 16) for v in b), c, max(int(r * h), 1), AA, 4)

    cv2.ellipse(img, (int(cx), int(y1)), (int(h * 0.24), int(h * 0.045)), 0, 0, 360, (74, 58, 34), -1, AA)
    step = 0.06 * np.sin(t * 11) if moving else 0.0
    for s in (-1, 1):
        knee, foot = (s * 0.075 + s * step, 0.76), (s * 0.095 - s * step * 0.6, 0.965)
        limb((s * 0.045, 0.54), knee, 0.075, SKIN); limb(knee, foot, 0.055, SKIN)
        limb(foot, (foot[0] + s * 0.02, 0.985), 0.045, (245, 245, 245))
    limb((-0.045, 0.52), (-0.07, 0.65), 0.10, shorts); limb((0.045, 0.52), (0.07, 0.65), 0.10, shorts)
    limb((-0.055, 0.24), (-0.04, 0.50), 0.13, shirt); limb((0.055, 0.24), (0.04, 0.50), 0.13, shirt)
    limb((0, 0.23), (0, 0.50), 0.15, shirt)
    # 持拍手：擊球前後由下往上揮。
    k = np.clip((swing + 0.28) / 0.5, 0, 1)
    serve = near and t_serve
    if serve:
        ang = np.interp(k, [0, .55, 1], [-2.4, -1.45, 0.5])
    else:
        ang = np.interp(k, [0, .5, 1], [2.0, 0.35, -1.9]) if 0 < k < 1 else 0.9
    sx = 1 if near else -1
    sh = (sx * 0.10, 0.24)
    el = (sh[0] + sx * 0.14 * np.cos(ang), sh[1] + 0.14 * np.sin(ang))
    hd = (el[0] + sx * 0.13 * np.cos(ang - 0.25), el[1] + 0.13 * np.sin(ang - 0.25))
    tip = (hd[0] + sx * 0.17 * np.cos(ang - 0.35), hd[1] + 0.17 * np.sin(ang - 0.35))
    head = (hd[0] + sx * 0.27 * np.cos(ang - 0.35), hd[1] + 0.27 * np.sin(ang - 0.35))
    limb(sh, el, 0.055, shirt); limb(el, hd, 0.042, SKIN); limb(hd, tip, 0.016, (40, 40, 40))
    c, ax = P(*head), (max(int(h * 0.10), 1), max(int(h * 0.075), 1))
    cv2.ellipse(img, tuple(int(v) for v in c), ax, np.degrees(sx * (ang - 0.35)), 0, 360, (40, 40, 48), max(int(h * 0.014), 1), AA)
    limb((-sx * 0.10, 0.24), (-sx * 0.17, 0.37), 0.05, shirt); limb((-sx * 0.17, 0.37), (-sx * 0.10, 0.46), 0.04, SKIN)
    limb((0, 0.13), (0, 0.2), 0.055, SKIN)
    cv2.circle(img, tuple(int(v) for v in P(0, 0.085)), max(int(h * 0.062), 1), HAIR if near else SKIN, -1, AA)
    cv2.ellipse(img, tuple(int(v) for v in P(0, 0.07)), (max(int(h * 0.066), 1), max(int(h * 0.056), 1)), 0, 180, 360, (235, 235, 235) if near else HAIR, -1, AA)


def ball(img, p, q):
    (a, d), (b, _) = project(p), project(q)
    r = max(F * 0.034 / d, 1.5)
    if p[2] < 3:
        s, _ = project([p[0], p[1], 0])
        cv2.ellipse(img, tuple(int(v) for v in s), (max(int(r * 1.1), 1), max(int(r * 0.4), 1)), 0, 0, 360, (96, 62, 34), -1, AA)
    cv2.line(img, tuple(int(v * 16) for v in b), tuple(int(v * 16) for v in a), (70, 240, 225), max(int(round(2 * r)), 2), AA, 4)


def encode(job):
    """繪製一段影格；各段分開編碼，最後直接串接。"""
    global t_serve
    part, a, z = job
    ff = subprocess.Popen([FFMPEG, "-y", "-loglevel", "error", "-f", "rawvideo", "-pix_fmt", "bgr24", "-s", f"{W}x{H}", "-r", "60",
                           "-i", "-", "-vf", "scale=out_color_matrix=bt709:out_range=tv", "-c:v", "libx264", "-threads", "1", "-preset", "medium", "-crf", "21",
                           "-pix_fmt", "yuv420p", "-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709", "-g", "30", "-bf", "0",
                           f"{out}/part{part:03}.mp4"], stdin=subprocess.PIPE)
    for i in range(a, z):
        f, prev = data["frames"][i], data["frames"][max(i - 1, 0)]
        img = BG.copy()
        near, far = f["boxes"]
        t, b = f["t"], f.get("ball")
        q = f.get("previous") or b
        moving = [np.hypot(*np.subtract(f["feet"][k], prev["feet"][k])) > 0.012 for k in (0, 1)]
        near_y = f["feet"][0][1]
        t_serve = b is not None and b[2] > 1.6 and near_y < -11 and abs(b[1] + 11.9) < 3 or (abs(f["swing"][0]) < 0.3 and near_y < -12.0)
        player(img, far, f["swing"][1], False, t, moving[1])
        if b and b[1] > 0: ball(img, b, q)
        img = img * (1 - MESH) + 40 * MESH
        img = (img * (1 - TAPE) + 240 * TAPE).astype(np.uint8)
        if b and near_y < b[1] <= 0: ball(img, b, q)
        player(img, near, f["swing"][0], True, t, moving[0])
        if b and b[1] <= near_y: ball(img, b, q)
        ff.stdin.write(np.clip(img.astype(np.int16) + NOISE[i % 6], 0, 255).astype(np.uint8).tobytes())
    ff.stdin.close()
    ff.wait()


FFMPEG = imageio_ffmpeg.get_ffmpeg_exe()
rng = np.random.default_rng(1)
NOISE = [rng.normal(0, 1.6, (H, W, 1)).astype(np.int16) for _ in range(6)]
total = len(data["frames"])
jobs = [(k, a, min(a + 120, total)) for k, a in enumerate(range(0, total, 120))]
with multiprocessing.Pool() as pool:
    pool.map(encode, jobs, chunksize=1)
with open(f"{out}/parts.txt", "w") as f:
    f.writelines(f"file 'part{k:03}.mp4'\n" for k, _, _ in jobs)
subprocess.run([FFMPEG, "-y", "-loglevel", "error", "-f", "concat", "-i", f"{out}/parts.txt", "-c", "copy", "-movflags", "+faststart", f"{out}/demo.mp4"], check=True)
for name in ["parts.txt"] + [f"part{k:03}.mp4" for k, _, _ in jobs]:
    os.remove(f"{out}/{name}")
json.dump({"landmarks": data["landmarks"], "times": [round(f["t"], 4) for f in data["frames"]],
           "boxes": [[[round(v, 1) for v in b] for b in f["boxes"]] for f in data["frames"]]},
          open(f"{out}/demo.json", "w"), separators=(",", ":"))
