# Build every supported CPython release for amd64 and arm64:
#
#   docker buildx bake                    # all versions, both platforms
#   docker buildx bake python-3_15        # one version
#   docker buildx bake test               # smoke tests, native platform
#
#   docker buildx bake python-3_15-shell     # same, with /bin/sh (dash)
#   docker buildx bake python-3_15-ft        # free-threaded (--disable-gil)
#   docker buildx bake python-3_15-ft-shell  # free-threaded, with /bin/sh
#
# C library versions are pinned in the Dockerfile and shared by every CPython
# version, so their stages are built once and reused across the matrix.

variable "IMAGE" {
  default = "python-from-source"
}

# One entry per supported minor version. Keep the 3.14 entry in sync with the
# PYTHON_VERSION / PYTHON_SHA256 defaults in the Dockerfile.
variable "PYTHON_RELEASES" {
  default = [
    { minor = "3.14", version = "3.14.10", sha256 = "de414a57119abef52784d8993e341d53aed635fc2b05c2607d9f98a2c5b72032" },
    { minor = "3.15", version = "3.15.2",  sha256 = "8b5536d280142ecf6cdfe15d12a21ba1c65e300bbf7b28a8d0cdb849575797de" },
  ]
}

group "default" {
  targets = ["python"]
}

# Every version is built twice: the default (GIL) build, and the
# free-threaded build (PEP 703), tagged -ft. Only the CPython and pip layers
# differ; every C library layer is shared.
variable "BUILDS" {
  default = [
    { name = "",    freethreaded = "false", suffix = "" },
    { name = "-ft", freethreaded = "true",  suffix = "-ft" },
  ]
}

# Each build comes as two images: the shell-less release image, and a -shell
# image that is the release image plus one layer with /bin/sh (dash).
variable "VARIANTS" {
  default = [
    { name = "",       variant = "release", target = "runtime",       suffix = "" },
    { name = "-shell", variant = "shell",   target = "runtime-shell", suffix = "-shell" },
  ]
}

target "python" {
  name      = "python-${replace(py.minor, ".", "_")}${b.name}${v.name}"
  matrix    = { py = PYTHON_RELEASES, b = BUILDS, v = VARIANTS }
  context   = "."
  target    = v.target
  platforms = ["linux/amd64", "linux/arm64"]
  args = {
    PYTHON_VERSION      = py.version
    PYTHON_SHA256       = py.sha256
    PYTHON_FREETHREADED = b.freethreaded
    RUNTIME_VARIANT     = v.variant
  }
  tags = ["${IMAGE}:${py.version}${b.suffix}${v.suffix}", "${IMAGE}:${py.minor}${b.suffix}${v.suffix}"]
  # Same layer compression as release.yml (applies with --push; --load
  # replaces the output).
  output = ["type=image,compression=zstd,compression-level=3,force-compression=true,oci-mediatypes=true"]
}

target "test" {
  name    = "test-${replace(py.minor, ".", "_")}${b.name}${v.name}"
  matrix  = { py = PYTHON_RELEASES, b = BUILDS, v = VARIANTS }
  context = "."
  target  = "test"
  args = {
    PYTHON_VERSION      = py.version
    PYTHON_SHA256       = py.sha256
    PYTHON_FREETHREADED = b.freethreaded
    RUNTIME_VARIANT     = v.variant
  }
  output = ["type=cacheonly"]
}
