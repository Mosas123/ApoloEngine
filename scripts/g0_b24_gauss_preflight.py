#!/usr/bin/env python3
"""Source-only experiment. No build.sh top-level execution, no binary rebuild."""
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess as sp
import sys
import tempfile

A1 = "0760ac161498ced0c63d6057abf52cd3432c5086"
BUILD_BLOB = "38b82d40d50ed44d51a94e42512a52ef2cbcd57a"
BUILD_SHA = "33f3834b0621789ddbf04ed20cdca116857c8943016fd6d87a0ade0fed74b213"
BASE_DIFF = "9d1232767e32be6d07f4ee71235583836b217cd0bd40e250f52cab32b64f0045"
PINS = {
    "n8.1.3": "1041abdc962f4cc4f394aa8de9dc5236c0c3b9e7",
    "n8.1.4": "b591b1fc0f69af869a2462963b96ef8aeeb456b6",
    "n9.1": "74e4393595cf2b5857f0da925c4e0dd74ea306e5",
}
PATCHES = {
    "av1-delayed-rap.patch": "d37ecc92373491ce8d8b0d36dfb89e4ae281faeb",
    "dca-xll-x-heights.patch": "06266535ebd92251bffb50a5b9255178fa9c28f3",
    "matroska-byte-seek-done.patch": "9064e0b2a468a34935dd08a2644f82fd4d1b9643",
    "matroska-skip-attachments.patch": "064a1f17875841081c4c25418f1d4421a365bce2",
    "mpegts-dovi-descriptor.patch": "ca8e8d8a80e4aefe8f734eb1aa288700003beec7",
}
ORDER = [
    "patch_ffmpeg", "patch_ffmpeg_pgssub", "patch_ffmpeg_visionos",
    "patch_ffmpeg_matroska_tts", "patch_ffmpeg_vc1_parser", "patch_ffmpeg_dav1_tag",
    "patch_ffmpeg_mpegts_mpeg1_probe", "patch_ffmpeg_eac3_dec3",
    "patch_ffmpeg_movenc_fragment_end", "patch_ffmpeg_dca_x_heights",
    "patch_ffmpeg_av1_delayed_rap", "patch_ffmpeg_matroska_skip_attachments",
    "patch_ffmpeg_matroska_byte_seek_done", "patch_ffmpeg_mpegts_dovi_descriptor",
]
BASE_FILES = set("""libavcodec/av1_parser.c libavcodec/dca_xll.c libavcodec/dca_xll.h
libavcodec/dcadec.c libavcodec/dcadec.h libavcodec/pgssubdec.c
libavcodec/vc1_parser.c libavcodec/videotoolbox.c libavfilter/vf_yadif_videotoolbox.m
libavformat/Makefile libavformat/av1.c libavformat/av1.h libavformat/isom_tags.c
libavformat/matroskadec.c libavformat/movenc.c libavformat/mpegts.c
libavformat/mpegtsenc.c""".split())

def run(*args, cwd=None):
    return sp.check_output(args, cwd=cwd)

def sha(data):
    return hashlib.sha256(data).hexdigest()

def require(ok, msg):
    if not ok:
        raise RuntimeError(msg)

def main(tag, evidence):
    evidence.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="g0-gauss-") as directory:
        root = Path(directory)
        a1 = root / "a1"
        a1.mkdir()
        run("git", "init", "-q", cwd=a1)
        run("git", "remote", "add", "origin", "https://github.com/Mosas123/ApoloFFmpeg.git", cwd=a1)
        run("git", "fetch", "--depth=1", "--filter=blob:none", "origin", A1, cwd=a1)
        require(run("git", "rev-parse", "FETCH_HEAD", cwd=a1).decode().strip() == A1, "A1 pin")
        def extract(path, blob):
            data = run("git", "show", f"{A1}:{path}", cwd=a1)
            out = a1 / path
            out.parent.mkdir(parents=True, exist_ok=True)
            out.write_bytes(data)
            require(run("git", "hash-object", str(out)).decode().strip() == blob, path+" blob")
            return data
        build = extract("build.sh", BUILD_BLOB)
        require(sha(build) == BUILD_SHA, "A1 build.sh SHA256")
        for name, blob in PATCHES.items():
            extract("patches/"+name, blob)
        source = root / "ffmpeg"
        run("git", "clone", "--depth=1", "--branch", tag,
            "https://github.com/FFmpeg/FFmpeg.git", str(source))
        require(run("git", "rev-parse", "HEAD", cwd=source).decode().strip() == PINS[tag], "upstream pin")
        original = build.decode()
        # End at the closing brace preceding another top-level function or
        # the main banner. The VC1 function contains a C heredoc with its own
        # column-zero closing brace, so a naive first-brace regex is unsafe.
        functions = {}
        for match in re.finditer(r"^(patch_ffmpeg\w*)\(\) \{\n", original, re.M):
            start = match.start()
            tail = original[match.end():]
            end = re.search(r'^}\n\n(?=[A-Za-z_]\w*\(\) \{|echo "╔)', tail, re.M)
            require(end is not None, "function boundary "+match[1])
            functions[match[1]] = original[start:match.end()+end.start()+2]
        require(set(functions) == set(ORDER), "14 functions")
        main_order = re.search(r"^fetch_ffmpeg\n((?:patch_ffmpeg\w*\n)+)fetch_dav1d$", original, re.M)
        require(main_order is not None and main_order[1].splitlines() == ORDER, "original order")
        driver = root / "patch-functions.zsh"
        driver.write_text("set -eo pipefail\n"+"\n".join(functions[n] for n in ORDER)+'\n"$1"\n')
        run("zsh", "-n", str(driver))
        (evidence/"patch-functions.zsh").write_bytes(driver.read_bytes())
        env = dict(os.environ, FFMPEG_SRC=str(source), SCRIPT_DIR=str(a1),
                   DTSX_HEIGHTS="applied", FFMPEG_VERSION=tag, LC_ALL="C")
        def diff():
            return run("git", "diff", "HEAD", "--binary", cwd=source)
        def reset():
            run("git", "reset", "--hard", "HEAD", cwd=source)
            require(not run("git", "status", "--porcelain", cwd=source), "dirty source after reset")
        records = []
        def attempt(mode, name):
            before = diff()
            result = sp.run(["zsh", "-f", str(driver), name], env=env,
                            stdout=sp.PIPE, stderr=sp.STDOUT, timeout=120)
            after = diff()
            changed = run("git", "diff", "--name-only", "HEAD", cwd=source).decode().splitlines()
            untracked = run("git", "ls-files", "--others", "--exclude-standard", cwd=source)
            require(not untracked, "unexpected untracked files")
            status = "error" if result.returncode else ("changed" if after != before else "noop-review")
            record = dict(tag=tag, mode=mode, function=name, status=status,
                          rc=result.returncode, cumulative_paths=changed, diff_sha256=sha(after))
            records.append(record)
            key = mode+"-"+name
            (evidence/(key+".log")).write_bytes(result.stdout)
            (evidence/(key+".diff")).write_bytes(after)
            print("G0_B24_PATCH "+json.dumps(record), flush=True)
            return result.returncode == 0
        for name in ORDER:
            reset()
            attempt("isolated", name)
        reset()
        completed = 0
        for name in ORDER:
            if not attempt("sequence", name):
                break
            completed += 1
        final = diff()
        paths = set(run("git", "diff", "--name-only", "HEAD", cwd=source).decode().splitlines())
        summary = dict(tag=tag, pin=PINS[tag], a1=A1,
                       isolated_attempted=len([r for r in records if r["mode"]=="isolated"]),
                       isolated_errors=sum(r["mode"]=="isolated" and r["rc"]!=0 for r in records),
                       sequence_completed=completed, final_diff_sha256=sha(final),
                       final_paths=sorted(paths), baseline_hash_match=sha(final)==BASE_DIFF,
                       baseline_paths_match=paths==BASE_FILES)
        (evidence/"summary.json").write_text(json.dumps(summary, indent=2)+"\n")
        (evidence/"records.json").write_text(json.dumps(records, indent=2)+"\n")
        print("G0_B24_SUMMARY "+json.dumps(summary), flush=True)
        require(summary["isolated_attempted"]==14, "coverage")
        # Candidate conflicts are diagnostic observations, not CI failures.
        # The reference control must reproduce the original source edits.
        if tag=="n8.1.3":
            require(completed==14 and summary["isolated_errors"]==0 and
                    summary["baseline_hash_match"] and summary["baseline_paths_match"],
                    "reference provenance mismatch; inspect evidence before interpreting candidates")

if __name__=="__main__":
    require(len(sys.argv)==3 and sys.argv[1] in PINS, "tag evidence-dir")
    main(sys.argv[1], Path(sys.argv[2]))
