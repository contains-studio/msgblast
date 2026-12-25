#!/usr/bin/env python3
"""Classify changed paths for Validate's macOS jobs."""
import sys


MOBILE_DIRECTORIES = (
    "msgblastMobile/",
    "msgblastMobileTests/",
    "msgblast/RemoteProtocol/",
    "msgblast.xcodeproj/",
    "msgblast/AppIcon.icon/",
)
MOBILE_FILES = {
    ".github/workflows/validate.yml",
    "Package.resolved",
    "Package.swift",
    "scripts/ci_changed_paths.py",
    "scripts/generate_project.py",
    "msgblast/Core/WantListStart.swift",
    "msgblast/Core/WantMCPClient.swift",
    "msgblast/Core/WantOAuth.swift",
    "msgblast/Core/Wants.swift",
    "msgblast/Windows/StartWantListSheet.swift",
}


def is_documentation(path):
    if path.startswith(("release-notes/", "msgblast")):
        return False
    return path.startswith("docs/") or path.endswith(".md")


def affects_mobile(path):
    return path in MOBILE_FILES or path.startswith(MOBILE_DIRECTORIES)


def main():
    paths = [line.rstrip("\n") for line in sys.stdin if line.rstrip("\n")]
    code = not paths or any(not is_documentation(path) for path in paths)
    mobile = code and any(affects_mobile(path) for path in paths)
    print(f"code={'true' if code else 'false'}")
    print(f"mobile={'true' if mobile else 'false'}")


if __name__ == "__main__":
    main()
