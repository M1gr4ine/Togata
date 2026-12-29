# Sourced from the repository root by the Apple build and verification scripts.
release=$(python3 tool/version.py)
version=${release%+*}
output=outputs
if [[ "$version" == *-beta.* ]]; then output=outputs/Beta; fi
