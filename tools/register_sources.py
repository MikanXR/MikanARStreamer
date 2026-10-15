#!/usr/bin/env python3
"""Register new Swift files in the hand-authored project.pbxproj.

usage: register_sources.py <file.swift>[:test|:app] ...

Each app source gets a file reference, a build file for the app target and one
for the test target (which compiles the app sources directly), a group entry,
and an entry in both sources build phases. A name tagged ":test" is a test
source: one build file, the test group, the test sources phase. A name tagged
":app" is an app source the test target does not compile, because it reaches
into ARKit, SwiftUI or the session: app build file and app phase only. IDs
continue the file's sequential A1000xxx scheme.
"""
import re
import sys

PROJECT = "/Users/bwalker/Documents/GitHub/MikanARStreamer/MikanARStreamer.xcodeproj/project.pbxproj"

with open(PROJECT, encoding="utf-8") as f:
    text = f.read()

ids = sorted(set(re.findall(r"\bA1(0000[0-9A-F]{2}|0001[0-9A-F]{2})\b", text)))
ref_ids = [int(i, 16) for i in ids if i.startswith("0000")]
build_ids = [int(i, 16) for i in ids if i.startswith("0001")]
next_ref = max(ref_ids) + 1
next_build = max(build_ids) + 1


def ref_id():
    global next_ref
    value = f"A1{next_ref:06X}"
    next_ref += 1
    return value


def build_id():
    global next_build
    value = f"A1{next_build:06X}"
    next_build += 1
    return value


build_lines = []
ref_lines = []
app_group = []
test_group = []
app_phase = []
test_phase = []

for arg in sys.argv[1:]:
    name, _, tag = arg.partition(":")
    is_test = tag == "test"
    app_only = tag == "app"
    if f"/* {name} */" in text:
        print(f"{name}: already registered")
        continue
    ref = ref_id()
    ref_lines.append(
        f"\t\t{ref} /* {name} */ = {{isa = PBXFileReference; lastKnownFileType = sourcecode.swift; "
        f"path = {name}; sourceTree = \"<group>\"; }};\n")
    if is_test:
        bid = build_id()
        build_lines.append(f"\t\t{bid} /* {name} in Sources */ = {{isa = PBXBuildFile; fileRef = {ref} /* {name} */; }};\n")
        test_group.append(f"\t\t\t\t{ref} /* {name} */,\n")
        test_phase.append(f"\t\t\t\t{bid} /* {name} in Sources */,\n")
    else:
        app_bid = build_id()
        build_lines.append(f"\t\t{app_bid} /* {name} in Sources */ = {{isa = PBXBuildFile; fileRef = {ref} /* {name} */; }};\n")
        app_group.append(f"\t\t\t\t{ref} /* {name} */,\n")
        app_phase.append(f"\t\t\t\t{app_bid} /* {name} in Sources */,\n")
        if not app_only:
            test_bid = build_id()
            build_lines.append(f"\t\t{test_bid} /* {name} in Sources */ = {{isa = PBXBuildFile; fileRef = {ref} /* {name} */; }};\n")
            test_phase.append(f"\t\t\t\t{test_bid} /* {name} in Sources */,\n")
    print(f"{name}: registered as {ref}")


def insert_before(marker, lines):
    global text
    assert marker in text, marker
    text = text.replace(marker, "".join(lines) + marker, 1)


def insert_after(marker, lines):
    global text
    assert marker in text, marker
    text = text.replace(marker, marker + "".join(lines), 1)


insert_before("/* End PBXBuildFile section */", build_lines)
insert_before("/* End PBXFileReference section */", ref_lines)
insert_after("\t\t\t\tA1000045 /* DepthTrack.swift */,\n", app_group)
insert_after("\t\t\t\tA1000046 /* DepthTrackTests.swift */,\n", test_group)
insert_after("\t\t\t\tA1000155 /* DepthTrack.swift in Sources */,\n", app_phase)
insert_after("\t\t\t\tA1000157 /* DepthTrackTests.swift in Sources */,\n", test_phase)

with open(PROJECT, "w", encoding="utf-8") as f:
    f.write(text)

opens = text.count("{") - text.count("}")
parens = text.count("(") - text.count(")")
print(f"brace balance {opens}, paren balance {parens}")
