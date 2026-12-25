#!/usr/bin/env python3
# gen_pbxproj.py - XiaohaMon project generator
# Generates XiaohaMon.xcodeproj/project.pbxproj by scanning the source tree.
# Deterministic: re-running on the same tree produces byte-identical output.
#
# SPDX-License-Identifier: GPL-3.0-only

import hashlib
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
APP_DIR = os.path.join(ROOT, "XiaohaMon")
VENDOR_DIR = os.path.join(ROOT, "Vendor", "NinebotDash")
PROJECT_NAME = "XiaohaMon"
TARGET_NAME = "XiaohaMon"
BUNDLE_ID = "com.xiaohamon.battery"
TEAM = os.environ.get("DEVELOPMENT_TEAM", "")


def uuid_for(path: str) -> str:
    return hashlib.md5(path.encode("utf-8")).hexdigest()[:24].upper()


def rel(path: str) -> str:
    return os.path.relpath(path, ROOT).replace("\\", "/")


def collect_swift() -> list:
    files = []
    for base in (APP_DIR, VENDOR_DIR):
        for dirpath, _dirnames, filenames in os.walk(base):
            for fn in sorted(filenames):
                if fn.endswith(".swift"):
                    files.append(os.path.join(dirpath, fn))
    return sorted(files, key=rel)


def build_group(files: list, group_path: str) -> str:
    """Emit a PBXGroup (recursively for subdirectories)."""
    lines = []
    uid = uuid_for("group:" + group_path)
    name = group_path.rstrip("/").split("/")[-1]
    direct_files = []
    subdirs = {}
    for f in files:
        r = rel(f)
        if not r.startswith(group_path + "/"):
            continue
        rest = r[len(group_path) + 1:]
        if "/" in rest:
            sub_name = rest.split("/", 1)[0]
            subdirs.setdefault(sub_name, []).append(f)
        else:
            direct_files.append(f)

    lines.append(f"\t\t{uid} /* {name} */ = {{")
    lines.append("\t\t\tisa = PBXGroup;")
    lines.append("\t\t\tchildren = (")
    for sub_name in sorted(subdirs):
        sub_path = group_path + "/" + sub_name
        lines.append(f"\t\t\t\t{uuid_for('group:' + sub_path)} /* {sub_name} */,")
    for f in direct_files:
        lines.append(f"\t\t\t\t{uuid_for(f)} /* {os.path.basename(f)} */,")
    lines.append("\t\t\t);")
    lines.append(f"\t\t\tname = {name};")
    lines.append(f"\t\t\tpath = {name};")
    lines.append('\t\t\tsourceTree = "<group>";')
    lines.append("\t\t};")
    for sub_name in sorted(subdirs):
        sub_path = group_path + "/" + sub_name
        lines.append(build_group(sub_files := subdirs[sub_name], sub_path))
    return "\n".join(lines)


def settings_block(d: dict) -> str:
    out = []
    for k in sorted(d):
        out.append(f"\t\t\t\t{k} = {d[k]};")
    return "\n".join(out)


def build_config(uid: str, name: str, settings: dict) -> str:
    return (
        f"\t\t{uid} /* {name} */ = {{\n"
        f"\t\t\tisa = XCBuildConfiguration;\n"
        f"\t\t\tbuildSettings = {{\n"
        f"{settings_block(settings)}\n"
        f"\t\t\t}};\n"
        f"\t\t\tname = {name};\n"
        f"\t\t}};"
    )


def main():
    swift_files = collect_swift()
    info_plist = os.path.join(APP_DIR, "Info.plist")

    # ---- file refs ----
    file_refs = []
    for f in swift_files + [info_plist]:
        uid = uuid_for(f)
        name = os.path.basename(f)
        ftype = "sourcecode.swift" if f.endswith(".swift") else "text.plist.xml"
        file_refs.append(
            f"\t\t{uid} /* {name} */ = {{isa = PBXFileReference; lastKnownFileType = {ftype}; path = {name}; sourceTree = \"<group>\"; }};"
        )

    # ---- build files ----
    build_files = []
    for f in swift_files:
        uid = uuid_for("bf:" + rel(f))
        name = os.path.basename(f)
        build_files.append(
            f"\t\t{uid} /* {name} in Sources */ = {{isa = PBXBuildFile; fileRef = {uuid_for(f)} /* {name} */; }};"
        )

    # ---- groups ----
    app_files = [f for f in swift_files if rel(f).startswith("XiaohaMon/")]
    vendor_files = [f for f in swift_files if rel(f).startswith("Vendor/")]
    app_group = build_group(app_files, "XiaohaMon")
    vendor_group = build_group(vendor_files, "Vendor")

    product_uid = uuid_for("product:" + TARGET_NAME + ".app")
    target_uid = uuid_for("target:" + TARGET_NAME)
    project_uid = uuid_for("project:" + PROJECT_NAME)
    config_list_uid = uuid_for("configlist:target")
    proj_config_list_uid = uuid_for("configlist:project")
    sources_phase_uid = uuid_for("phase:sources")
    frameworks_phase_uid = uuid_for("phase:frameworks")
    resources_phase_uid = uuid_for("phase:resources")
    debug_cfg_uid = uuid_for("config:targetdebug")
    release_cfg_uid = uuid_for("config:targetrelease")
    proj_debug_cfg_uid = uuid_for("config:projdebug")
    proj_release_cfg_uid = uuid_for("config:projrelease")
    app_group_uid = uuid_for("group:XiaohaMon")
    vendor_group_uid = uuid_for("group:Vendor")
    products_group_uid = uuid_for("group:Products")
    main_group_uid = uuid_for("group:main")

    source_refs = ",\n".join(
        f"\t\t\t\t{uuid_for('bf:' + rel(f))} /* {os.path.basename(f)} in Sources */"
        for f in swift_files
    )

    common = {
        "ALWAYS_SEARCH_USER_PATHS": "NO",
        "CLANG_ENABLE_MODULES": "YES",
        "CLANG_ENABLE_OBJC_ARC": "YES",
        "COPY_PHASE_STRIP": "NO",
        "CURRENT_PROJECT_VERSION": "1",
        "DEVELOPMENT_TEAM": TEAM if TEAM else '""',
        "ENABLE_BITCODE": "NO",
        "ENABLE_STRICT_OBJC_MSGSEND": "YES",
        "GCC_C_LANGUAGE_STANDARD": "gnu11",
        "IPHONEOS_DEPLOYMENT_TARGET": "16.0",
        "MARKETING_VERSION": "1.0.0",
        "MTL_FAST_MATH": "YES",
        "PRODUCT_BUNDLE_IDENTIFIER": BUNDLE_ID,
        "PRODUCT_NAME": "$(TARGET_NAME)",
        "SDKROOT": "iphoneos",
        "SWIFT_STRICT_CONCURRENCY": "minimal",
        "SWIFT_VERSION": "5.0",
        "TARGETED_DEVICE_FAMILY": '"1,2"',
        "VERSIONING_SYSTEM": "apple-generic",
        "CODE_SIGN_STYLE": "Automatic",
    }
    debug_extra = {
        "DEBUG_INFORMATION_FORMAT": "dwarf",
        "ENABLE_TESTABILITY": "YES",
        "GCC_PREPROCESSOR_DEFINITIONS": '("DEBUG=1","$(inherited)")',
        "MTL_ENABLE_DEBUG_INFO": "INCLUDE_SOURCE",
        "ONLY_ACTIVE_ARCH": "YES",
        "SWIFT_ACTIVE_COMPILATION_CONDITIONS": "DEBUG",
        "SWIFT_OPTIMIZATION_LEVEL": "-Onone",
    }
    release_extra = {
        "DEBUG_INFORMATION_FORMAT": '"dwarf-with-dsym"',
        "ENABLE_NS_ASSERTIONS": "NO",
        "ENABLE_TESTABILITY": "NO",
        "GCC_PREPROCESSOR_DEFINITIONS": '"$(inherited)"',
        "MTL_ENABLE_DEBUG_INFO": "NO",
        "ONLY_ACTIVE_ARCH": "NO",
        "SWIFT_OPTIMIZATION_LEVEL": '"-Owholemodule"',
        "VALIDATE_PRODUCT": "YES",
    }
    target_extra = {
        "GENERATE_INFOPLIST_FILE": "NO",
        "INFOPLIST_FILE": "XiaohaMon/Info.plist",
        "SWIFT_EMIT_LOC_STRINGS": "YES",
    }

    def merged(name: str) -> dict:
        d = dict(common)
        d.update(debug_extra if name == "Debug" else release_extra)
        d.update(target_extra)
        return d

    pbxproj = (
        "// !$*UTF8*$!\n"
        "{\n"
        "\tarchiveVersion = 1;\n"
        "\tclasses = {\n"
        "\t};\n"
        "\tobjectVersion = 56;\n"
        "\tobjects = {\n"
        "\n"
        "/* Begin PBXBuildFile section */\n"
        + "\n".join(build_files) + "\n"
        "/* End PBXBuildFile section */\n"
        "\n"
        "/* Begin PBXFileReference section */\n"
        + "\n".join(file_refs) + "\n"
        f"\t\t{product_uid} /* XiaohaMon.app */ = {{isa = PBXFileReference; explicitFileType = wrapper.application; includeInIndex = 0; path = XiaohaMon.app; sourceTree = BUILT_PRODUCTS_DIR; }};\n"
        "/* End PBXFileReference section */\n"
        "\n"
        "/* Begin PBXFrameworksBuildPhase section */\n"
        f"\t\t{frameworks_phase_uid} /* Frameworks */ = {{\n"
        "\t\t\tisa = PBXFrameworksBuildPhase;\n"
        "\t\t\tbuildActionMask = 2147483647;\n"
        "\t\t\tfiles = (\n"
        "\t\t\t);\n"
        "\t\t\trunOnlyForDeploymentPostprocessing = 0;\n"
        "\t\t};\n"
        "/* End PBXFrameworksBuildPhase section */\n"
        "\n"
        "/* Begin PBXGroup section */\n"
        f"\t\t{main_group_uid} = {{\n"
        "\t\t\tisa = PBXGroup;\n"
        "\t\t\tchildren = (\n"
        f"\t\t\t\t{app_group_uid} /* XiaohaMon */,\n"
        f"\t\t\t\t{vendor_group_uid} /* Vendor */,\n"
        f"\t\t\t\t{products_group_uid} /* Products */,\n"
        "\t\t\t);\n"
        '\t\t\tsourceTree = "<group>";\n'
        "\t\t};\n"
        + app_group + "\n"
        + vendor_group + "\n"
        f"\t\t{products_group_uid} /* Products */ = {{\n"
        "\t\t\tisa = PBXGroup;\n"
        "\t\t\tchildren = (\n"
        f"\t\t\t\t{product_uid} /* XiaohaMon.app */,\n"
        "\t\t\t);\n"
        "\t\t\tname = Products;\n"
        '\t\t\tsourceTree = "<group>";\n'
        "\t\t};\n"
        "/* End PBXGroup section */\n"
        "\n"
        "/* Begin PBXNativeTarget section */\n"
        f"\t\t{target_uid} /* XiaohaMon */ = {{\n"
        "\t\t\tisa = PBXNativeTarget;\n"
        f"\t\t\tbuildConfigurationList = {config_list_uid} /* Build configuration list for PBXNativeTarget \"XiaohaMon\" */;\n"
        "\t\t\tbuildPhases = (\n"
        f"\t\t\t\t{sources_phase_uid} /* Sources */,\n"
        f"\t\t\t\t{frameworks_phase_uid} /* Frameworks */,\n"
        f"\t\t\t\t{resources_phase_uid} /* Resources */,\n"
        "\t\t\t);\n"
        "\t\t\tbuildRules = (\n"
        "\t\t\t);\n"
        "\t\t\tdependencies = (\n"
        "\t\t\t);\n"
        "\t\t\tname = XiaohaMon;\n"
        f"\t\t\tproductReference = {product_uid} /* XiaohaMon.app */;\n"
        "\t\t\tproductType = \"com.apple.product-type.application\";\n"
        "\t\t};\n"
        "/* End PBXNativeTarget section */\n"
        "\n"
        "/* Begin PBXProject section */\n"
        f"\t\t{project_uid} /* Project object */ = {{\n"
        "\t\t\tisa = PBXProject;\n"
        "\t\t\tattributes = {\n"
        "\t\t\t\tBuildIndependentTargetsInParallel = 1;\n"
        "\t\t\t\tLastSwiftUpdateCheck = 1500;\n"
        "\t\t\t\tLastUpgradeCheck = 1500;\n"
        "\t\t\t\tTargetAttributes = {\n"
        f"\t\t\t\t\t{target_uid} = {{\n"
        "\t\t\t\t\t\tCreatedOnToolsVersion = 15.0;\n"
        "\t\t\t\t\t};\n"
        "\t\t\t\t};\n"
        "\t\t\t};\n"
        f"\t\t\tbuildConfigurationList = {proj_config_list_uid} /* Build configuration list for PBXProject \"XiaohaMon\" */;\n"
        "\t\t\tcompatibilityVersion = \"Xcode 14.0\";\n"
        "\t\t\tdevelopmentRegion = en;\n"
        "\t\t\thasScannedForEncodings = 0;\n"
        "\t\t\tknownRegions = (\n"
        "\t\t\t\ten,\n"
        "\t\t\t\tBase,\n"
        "\t\t\t\t\"zh-Hans\",\n"
        "\t\t\t);\n"
        f"\t\t\tmainGroup = {main_group_uid};\n"
        f"\t\t\tproductRefGroup = {products_group_uid} /* Products */;\n"
        "\t\t\tprojectDirPath = \"\";\n"
        "\t\t\tprojectRoot = \"\";\n"
        "\t\t\ttargets = (\n"
        f"\t\t\t\t{target_uid} /* XiaohaMon */,\n"
        "\t\t\t);\n"
        "\t\t};\n"
        "/* End PBXProject section */\n"
        "\n"
        "/* Begin PBXResourcesBuildPhase section */\n"
        f"\t\t{resources_phase_uid} /* Resources */ = {{\n"
        "\t\t\tisa = PBXResourcesBuildPhase;\n"
        "\t\t\tbuildActionMask = 2147483647;\n"
        "\t\t\tfiles = (\n"
        "\t\t\t);\n"
        "\t\t\trunOnlyForDeploymentPostprocessing = 0;\n"
        "\t\t};\n"
        "/* End PBXResourcesBuildPhase section */\n"
        "\n"
        "/* Begin PBXSourcesBuildPhase section */\n"
        f"\t\t{sources_phase_uid} /* Sources */ = {{\n"
        "\t\t\tisa = PBXSourcesBuildPhase;\n"
        "\t\t\tbuildActionMask = 2147483647;\n"
        "\t\t\tfiles = (\n"
        + source_refs + ",\n"
        "\t\t\t);\n"
        "\t\t\trunOnlyForDeploymentPostprocessing = 0;\n"
        "\t\t};\n"
        "/* End PBXSourcesBuildPhase section */\n"
        "\n"
        "/* Begin XCBuildConfiguration section */\n"
        + build_config(proj_debug_cfg_uid, "Debug", merged("Debug")) + "\n"
        + build_config(proj_release_cfg_uid, "Release", merged("Release")) + "\n"
        + build_config(debug_cfg_uid, "Debug", merged("Debug")) + "\n"
        + build_config(release_cfg_uid, "Release", merged("Release")) + "\n"
        "/* End XCBuildConfiguration section */\n"
        "\n"
        "/* Begin XCConfigurationList section */\n"
        f"\t\t{proj_config_list_uid} /* Build configuration list for PBXProject \"XiaohaMon\" */ = {{\n"
        "\t\t\tisa = XCConfigurationList;\n"
        "\t\t\tbuildConfigurations = (\n"
        f"\t\t\t\t{proj_debug_cfg_uid} /* Debug */,\n"
        f"\t\t\t\t{proj_release_cfg_uid} /* Release */,\n"
        "\t\t\t);\n"
        "\t\t\tdefaultConfigurationIsVisible = 0;\n"
        "\t\t\tdefaultConfigurationName = Release;\n"
        "\t\t};\n"
        f"\t\t{config_list_uid} /* Build configuration list for PBXNativeTarget \"XiaohaMon\" */ = {{\n"
        "\t\t\tisa = XCConfigurationList;\n"
        "\t\t\tbuildConfigurations = (\n"
        f"\t\t\t\t{debug_cfg_uid} /* Debug */,\n"
        f"\t\t\t\t{release_cfg_uid} /* Release */,\n"
        "\t\t\t);\n"
        "\t\t\tdefaultConfigurationIsVisible = 0;\n"
        "\t\t\tdefaultConfigurationName = Release;\n"
        "\t\t};\n"
        "/* End XCConfigurationList section */\n"
        "\t};\n"
        f"\trootObject = {project_uid} /* Project object */;\n"
        "}\n"
    )

    out_dir = os.path.join(ROOT, PROJECT_NAME + ".xcodeproj")
    os.makedirs(out_dir, exist_ok=True)
    out_path = os.path.join(out_dir, "project.pbxproj")
    with open(out_path, "w", encoding="utf-8", newline="\n") as fh:
        fh.write(pbxproj)
    print(f"wrote {out_path} ({len(swift_files)} swift sources)")


if __name__ == "__main__":
    sys.exit(main())
