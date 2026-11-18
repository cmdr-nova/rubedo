"""Route Astral release requests in daemon subprocesses to the loopback fixture."""

from urllib.request import build_opener, install_opener

from uv_release_support import UvRelease

install_opener(build_opener(UvRelease()))
