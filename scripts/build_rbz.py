import os
import re
import zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
LOADER = os.path.join(ROOT, "exd_power_bar.rb")
PLUGIN_DIR = os.path.join(ROOT, "exd_power_bar")
DIST_DIR = os.path.join(ROOT, "dist")


def detect_version():
    with open(LOADER, "r", encoding="utf-8") as f:
        m = re.search(r"VERSION\s*=\s*['\"]([^'\"]+)['\"]", f.read())
    return m.group(1) if m else "1.0.0"


def main():
    os.makedirs(DIST_DIR, exist_ok=True)
    ver = detect_version()
    rbz_path = os.path.join(DIST_DIR, f"EXD_Power_Bar_v{ver}.rbz")

    with zipfile.ZipFile(rbz_path, "w", zipfile.ZIP_DEFLATED) as z:
        z.write(LOADER, "exd_power_bar.rb")
        for root, _, files in os.walk(PLUGIN_DIR):
            for fn in sorted(files):
                full = os.path.join(root, fn)
                rel = os.path.relpath(full, ROOT).replace("\\", "/")
                z.write(full, rel)

    print(f"Built {rbz_path} ({os.path.getsize(rbz_path)} bytes)")


if __name__ == "__main__":
    main()
