"""Run with the host-built NavigationJPEG library path (CMake, Python and Pillow)."""
import ctypes as c
from io import BytesIO
from pathlib import Path
import sys

from PIL import Image, JpegImagePlugin


def main(library):
    encode = c.CDLL(str(Path(library).resolve())).cw_navigation_jpeg
    encode.argtypes = [c.c_void_p, c.c_int, c.c_int, c.c_int, c.c_int, c.c_int,
                       c.c_void_p, c.c_int, c.POINTER(c.c_int), c.POINTER(c.c_int)]
    encode.restype = c.c_int
    assets = Path(__file__).resolve().parents[1] / "android/app/src/main/res/drawable-nodpi"
    for name in ("route", "brand", "rgb"):
        with Image.open(assets / f"carwithin_test_{name}.png") as source:
            rgba = source.convert("RGBA").tobytes()
            w, h = source.size

        def run(limit, hint, ceiling):
            out = c.create_string_buffer(9216)
            quality, attempts = c.c_int(), c.c_int()
            size = encode(rgba, w, h, w * 4, hint, ceiling, out, limit,
                          c.byref(quality), c.byref(attempts))
            if not size:
                return None
            assert 0 < size <= limit and 0 < attempts.value <= 9 and 0 < quality.value <= ceiling
            data = out.raw[:size]
            with Image.open(BytesIO(data)) as decoded:
                decoded.load()
                assert decoded.size == (w, h) and decoded.mode == "RGB"
                assert JpegImagePlugin.get_sampling(decoded) == 2
                assert not decoded.info.get("progressive") and b"\xff\xc0" in data
            return data, quality.value

        assert run(1, 30, 50) is None  # too small: the app must use the legacy path
        assert run(9217, 30, 50) is None
        for limit in (3500, 4096, 6144, 9216):
            frame, quality = run(limit, 30, 50)
            assert run(limit, quality, 50) == (frame, quality)
            assert run(limit, 50, 20)[1] <= 20
            print(name, limit, len(frame), quality)


if __name__ == "__main__":
    main(sys.argv[1])
